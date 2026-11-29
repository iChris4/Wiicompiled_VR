// SPDX-License-Identifier: GPL-3.0-or-later

#include "platform/visionos/visionos_host.h"

#include "runtime_config.h"
#include "vr/immersion_request.h"
#include "vr/openxr_integration.h"
#include "vr/mkw_vr_policy.h"
#include "vr/openxr_wii_remote.h"
#include "vr/visionos/xr_visionos.h"

#include <aurora/aurora.h>
#include <aurora/gfx.h>
#include <aurora/metal_interop.h>
#include <SDL3/SDL.h>
#include <SDL3/SDL_main.h>

#import <Foundation/Foundation.h>

#include <dlfcn.h>
#include <mach/mach.h>

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <mutex>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

#include <pthread.h>

// runtime/src/main.cpp on this platform.
extern "C" int mkw_runtime_main(int argc, char** argv);
// runtime/include/hle_stubs.h (hle/vi.cpp): the game's presentation sequences so far.
unsigned long long VI_HLE_PresentedFrameCount() noexcept;

namespace {

// The game thread's own stack. RuntimeMain runs the host side of the game
// (guest code runs on libco fibers with stacks of their own), but the desktop
// main thread it was written for has 8 MiB and a few deep host paths (shader
// compilation, the config parser) come close to it on the iOS family's default.
constexpr size_t kGameThreadStackSize = 64u << 20;

std::mutex g_mutex;
std::condition_variable g_exited;
std::atomic_bool g_running{false};
std::atomic_bool g_started{false};
int g_exit_code = 0;
std::string g_last_error;
std::string g_data_dir;
std::string g_resources_dir;
std::string g_game_dir_storage;
std::string g_config_path_storage;
std::string g_disc_dir_storage;

void SetError(std::string message) {
    std::lock_guard lock(g_mutex);
    g_last_error = std::move(message);
}

std::filesystem::path GameDirectory() {
    return RuntimeConfigFile::ApplicationDataDirectory();
}

void* GameThreadMain(void*) {
    pthread_setname_np("WiiCompiled game");
    static char program_name[] = "WiiCompiledVision";
    char* argv[] = {program_name, nullptr};
    const int code = mkw_runtime_main(1, argv);
    {
        std::lock_guard lock(g_mutex);
        g_exit_code = code;
        g_running.store(false, std::memory_order_release);
    }
    g_exited.notify_all();
    return nullptr;
}

// The stall detector. The headset has no debugger attached, so a game that stops
// presenting frames (a wait that never ends) would leave nothing to go on: when no
// frame is presented for kStallSeconds after the first one, every other thread's
// stack goes to the run log, once per stall. Each thread is suspended only to read
// its registers and frame-pointer chain; nothing allocates or takes dyld's lock then,
// since that thread may hold either.
constexpr int kStallSeconds = 8;
constexpr size_t kStallMaxFrames = 48;

uintptr_t StripPointer(uint64_t value) {
    return static_cast<uintptr_t>(value & 0x0000007FFFFFFFFFull);
}

bool ReadWord(uintptr_t address, uintptr_t& value) {
    vm_size_t size = 0;
    return vm_read_overwrite(mach_task_self(), address, sizeof(value), reinterpret_cast<vm_address_t>(&value),
                             &size) == KERN_SUCCESS &&
           size == sizeof(value);
}

std::string DescribeAddress(uintptr_t pc) {
    std::ostringstream out;
    out << "0x" << std::hex << pc;
    Dl_info info{};
    if (dladdr(reinterpret_cast<void*>(pc), &info) != 0 && info.dli_fname != nullptr) {
        const char* slash = std::strrchr(info.dli_fname, '/');
        out << " " << (slash != nullptr ? slash + 1 : info.dli_fname) << "+0x"
            << (pc - reinterpret_cast<uintptr_t>(info.dli_fbase));
        if (info.dli_sname != nullptr) {
            out << " " << info.dli_sname << "+0x" << (pc - reinterpret_cast<uintptr_t>(info.dli_saddr));
        }
    }
    return out.str();
}

void DumpAllThreadStacks(const char* why) {
    thread_act_array_t threads = nullptr;
    mach_msg_type_number_t count = 0;
    if (task_threads(mach_task_self(), &threads, &count) != KERN_SUCCESS) {
        return;
    }
    const thread_act_t self = mach_thread_self();
    std::ostringstream out;
    out << "[runtime] " << why << "; every thread's stack, most recent call first (name the game framework's "
           "frames with atos -o <that build's framework binary> -l 0 <offsets>):\n";
    std::vector<uintptr_t> frames;
    for (mach_msg_type_number_t i = 0; i < count; ++i) {
        const thread_act_t thread = threads[i];
        if (thread == self) {
            continue;
        }
        char name[64] = "";
        if (pthread_t handle = pthread_from_mach_thread_np(thread)) {
            pthread_getname_np(handle, name, sizeof(name));
        }
        frames.clear();
        frames.reserve(kStallMaxFrames + 2);
        if (thread_suspend(thread) != KERN_SUCCESS) {
            continue;
        }
        arm_thread_state64_t state{};
        mach_msg_type_number_t stateCount = ARM_THREAD_STATE64_COUNT;
        if (thread_get_state(thread, ARM_THREAD_STATE64, reinterpret_cast<thread_state_t>(&state), &stateCount) ==
            KERN_SUCCESS) {
            frames.push_back(StripPointer(arm_thread_state64_get_pc(state)));
            uintptr_t fp = StripPointer(arm_thread_state64_get_fp(state));
            while (fp != 0 && frames.size() < kStallMaxFrames) {
                uintptr_t next = 0;
                uintptr_t ret = 0;
                if (!ReadWord(fp, next) || !ReadWord(fp + sizeof(uintptr_t), ret) || ret == 0) {
                    break;
                }
                frames.push_back(StripPointer(ret));
                next = StripPointer(next);
                if (next <= fp) {
                    break;
                }
                fp = next;
            }
        }
        thread_resume(thread);
        out << "  thread " << i << " \"" << name << "\"\n";
        for (size_t f = 0; f < frames.size(); ++f) {
            out << "    [" << f << "] " << DescribeAddress(frames[f]) << "\n";
        }
    }
    for (mach_msg_type_number_t i = 0; i < count; ++i) {
        mach_port_deallocate(mach_task_self(), threads[i]);
    }
    mach_port_deallocate(mach_task_self(), self);
    vm_deallocate(mach_task_self(), reinterpret_cast<vm_address_t>(threads), count * sizeof(thread_act_t));
    const std::string text = out.str();
    std::fputs(text.c_str(), stderr);
    std::fflush(stderr);
}

void* StallWatchdogMain(void*) {
    pthread_setname_np("WiiCompiled stall watchdog");
    unsigned long long last = VI_HLE_PresentedFrameCount();
    int stillSeconds = 0;
    bool reported = false;
    while (g_running.load(std::memory_order_acquire)) {
        std::this_thread::sleep_for(std::chrono::seconds(1));
        const unsigned long long now = VI_HLE_PresentedFrameCount();
        if (now != last || now == 0) {
            // Progress, or still booting before the first frame.
            last = now;
            stillSeconds = 0;
            reported = false;
            continue;
        }
        if (++stillSeconds >= kStallSeconds && !reported) {
            reported = true;
            DumpAllThreadStacks("The game presented no frame for 8 s");
        }
    }
    return nullptr;
}

// SDL marks its window minimized when the app resigns active (the Digital Crown's
// Home View, say), which stops Aurora's frames, and restores it on the app's
// UIApplicationDidBecomeActive. In an app of several scenes that notification can
// come before the resignation of the scene that is leaving, and the window then
// stays minimized while the player looks at it: Aurora refused every frame and the
// game looked frozen. So the app also reports each scene it brings in front of the
// player, and SDL's own foreground path restores the window (its flags and focus,
// not just Aurora's state). The minimize itself stays SDL's: a backgrounded app may
// not use the GPU.
void ReturnToForeground(const char* why) {
    SDL_Window* window = aurora_get_window();
    if (window == nullptr || SDL_WasInit(SDL_INIT_VIDEO) == 0) {
        return;
    }
    if ((SDL_GetWindowFlags(window) & SDL_WINDOW_MINIMIZED) == 0) {
        return;
    }
    NSLog(@"[mkw-visionos] %s: the game's window was still minimized; restoring it", why);
    SDL_OnApplicationDidEnterForeground();
}

// A window pinch as the desktop mouse, for the in-game settings bar (ImGui reads
// SDL's mouse events for Aurora's window, in its window coordinates, which the
// displayed snapshot spans). `phase` as mkw_visionos_window_pointer's.
void PushWindowMouse(int phase, float u, float v) {
    SDL_Window* window = aurora_get_window();
    if (window == nullptr || SDL_WasInit(SDL_INIT_EVENTS) == 0) {
        return;
    }
    int width = 0;
    int height = 0;
    if (!SDL_GetWindowSize(window, &width, &height) || width <= 0 || height <= 0) {
        return;
    }
    const SDL_WindowID id = SDL_GetWindowID(window);
    const float x = u * static_cast<float>(width);
    const float y = v * static_cast<float>(height);
    SDL_Event motion{};
    motion.type = SDL_EVENT_MOUSE_MOTION;
    motion.motion.windowID = id;
    motion.motion.which = 1; // a mouse, not SDL_TOUCH_MOUSEID
    motion.motion.x = x;
    motion.motion.y = y;
    SDL_PushEvent(&motion);
    if (phase == 1) {
        return;
    }
    SDL_Event button{};
    button.type = phase == 0 ? SDL_EVENT_MOUSE_BUTTON_DOWN : SDL_EVENT_MOUSE_BUTTON_UP;
    button.button.windowID = id;
    button.button.which = 1;
    button.button.button = SDL_BUTTON_LEFT;
    button.button.down = phase == 0;
    button.button.clicks = 1;
    button.button.x = x;
    button.button.y = y;
    SDL_PushEvent(&button);
}

} // namespace

extern "C" {

void mkw_visionos_set_directories(const char* data_dir, const char* resources_dir) {
    std::lock_guard lock(g_mutex);
    g_data_dir = data_dir != nullptr ? data_dir : "";
    g_resources_dir = resources_dir != nullptr ? resources_dir : "";
    if (!g_data_dir.empty()) {
        setenv("MKW_APPLE_DATA_DIR", g_data_dir.c_str(), 1);
    } else {
        unsetenv("MKW_APPLE_DATA_DIR");
    }
    if (!g_resources_dir.empty()) {
        setenv("MKW_APPLE_RESOURCES_DIR", g_resources_dir.c_str(), 1);
    } else {
        unsetenv("MKW_APPLE_RESOURCES_DIR");
    }
}

void mkw_visionos_set_layer_renderer(void* layer_renderer) {
    xr_visionos_set_layer_renderer(layer_renderer);
    if (layer_renderer != nullptr) {
        ReturnToForeground("immersive space opened");
    }
}

bool mkw_visionos_layer_invalidated(void) {
    return xr_visionos_layer_invalidated();
}

void mkw_visionos_spatial_event(uint64_t event_id, int phase, int chirality, bool has_ray, float origin_x,
                                float origin_y, float origin_z, float direction_x, float direction_y,
                                float direction_z, bool has_pose, float pose_x, float pose_y, float pose_z) {
    xr_visionos_spatial_event(event_id, phase, chirality, has_ray, origin_x, origin_y, origin_z, direction_x,
                              direction_y, direction_z, has_pose, pose_x, pose_y, pose_z);
}

void* mkw_visionos_display_layer(void) {
    return aurora_visionos_display_layer();
}

void mkw_visionos_set_window_visible(bool visible) {
    aurora_set_display_layer_visible(visible);
}

void mkw_visionos_scene_active(void) {
    ReturnToForeground("scene active");
}

void mkw_visionos_window_pointer(int phase, float u, float v) {
    // (u, v) is on the displayed image, which is Aurora's whole snapshot; the game
    // picture sits letterboxed inside it, as on the headset's virtual screen
    // (wii_remote::MenuPictureHalfExtents), so the pointer is scaled to the picture.
    float x = 2.0f * u - 1.0f;
    float y = 2.0f * v - 1.0f;
    float picture = 0.0f;
    float snapshot = 0.0f;
    if (aurora_get_stereo_screen_aspects(&picture, &snapshot)) {
        const std::array<float, 2> fit = mkw::vr::wii_remote::FitFraction(picture, snapshot);
        x /= fit[0];
        y /= fit[1];
    }
    // wii_remote::HostPointer's phases: touching, ended, cancelled.
    mkw::vr::OpenXRSetHostPointer(phase == 2 ? 1 : (phase == 3 ? 2 : 0), {x, y});
    PushWindowMouse(phase, u, v);
}

uint32_t mkw_visionos_presentation_state(uint32_t* race_serial) {
    // Polled from the main thread only, so the request needs no lock of its own.
    static mkw::vr::ImmersionRequest request;
    const mkw::vr::MkwVRPolicySnapshot snapshot = mkw::vr::MkwVRPolicyGetSnapshot();
    const int64_t now = std::chrono::duration_cast<std::chrono::nanoseconds>(
                            std::chrono::steady_clock::now().time_since_epoch())
                            .count();
    const bool open =
        request.Update(mkw::vr::MkwVRPolicyImmersiveWanted(snapshot), !snapshot.race_intro_pending, now);
    if (race_serial != nullptr) {
        *race_serial = snapshot.race_serial;
    }
    return (open ? 1u : 0u) | (snapshot.session_active ? 2u : 0u);
}

void mkw_visionos_recenter(void) {
    mkw::vr::OpenXRRequestRecenter();
}

void mkw_visionos_toggle_settings(void) {
    SDL_Window* window = aurora_get_window();
    if (window == nullptr || SDL_WasInit(SDL_INIT_EVENTS) == 0) {
        return;
    }
    // The desktop's F10 (settings_overlay.cpp, IsToggleKey).
    SDL_Event key{};
    key.type = SDL_EVENT_KEY_DOWN;
    key.key.windowID = SDL_GetWindowID(window);
    key.key.scancode = SDL_SCANCODE_F10;
    key.key.key = SDLK_F10;
    key.key.down = true;
    SDL_PushEvent(&key);
    key.type = SDL_EVENT_KEY_UP;
    key.key.down = false;
    SDL_PushEvent(&key);
}

bool mkw_visionos_start_game(void) {
    if (g_running.exchange(true, std::memory_order_acq_rel)) {
        SetError("the game is already running");
        return false;
    }
    if (g_started.exchange(true, std::memory_order_acq_rel)) {
        // The runtime keeps process-wide state (guest memory at a fixed address, HLE
        // singletons) that a second run in the same process would trip over.
        g_running.store(false, std::memory_order_release);
        SetError("the game already ran once in this process; relaunch the app to play again");
        return false;
    }
    // main() is SwiftUI's, so SDL is told the platform initialisation it would do
    // from SDL_main already happened. The offscreen video driver Aurora picks on
    // this platform (aurora-main/lib/window.cpp) needs nothing from UIKit.
    SDL_SetMainReady();
    {
        std::lock_guard lock(g_mutex);
        g_exit_code = 0;
    }
    pthread_attr_t attributes;
    pthread_attr_init(&attributes);
    pthread_attr_setstacksize(&attributes, kGameThreadStackSize);
    pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
    pthread_t thread;
    const int result = pthread_create(&thread, &attributes, &GameThreadMain, nullptr);
    pthread_attr_destroy(&attributes);
    if (result != 0) {
        g_running.store(false, std::memory_order_release);
        g_started.store(false, std::memory_order_release);
        SetError(std::string("could not create the game thread: ") + std::strerror(result));
        return false;
    }
    pthread_t watchdog;
    if (pthread_create(&watchdog, nullptr, &StallWatchdogMain, nullptr) == 0) {
        pthread_detach(watchdog);
    }
    return true;
}

bool mkw_visionos_game_running(void) {
    return g_running.load(std::memory_order_acquire);
}

int mkw_visionos_exit_code(void) {
    std::lock_guard lock(g_mutex);
    return g_exit_code;
}

bool mkw_visionos_real_arms(void) {
    // The settings panel writes it on the game's thread; one bool, read as the frame
    // thread reads the other live settings.
    return RuntimeConfigFile::VrRealArms();
}

bool mkw_visionos_foveation(void) {
    // The Quest's levels choose its own density rings; here the system decides the rates
    // and follows the wearer's gaze, so any level means on.
    return RuntimeConfigFile::VrFoveation() != "off";
}

float mkw_visionos_render_scale(void) {
    return RuntimeConfigFile::VrRenderScale();
}

void mkw_visionos_set_default_render_quality(float quality) {
    xr_visionos_set_default_render_quality(quality);
}

void mkw_visionos_request_quit(void) {
    if (!g_running.load(std::memory_order_acquire)) {
        return;
    }
    // Aurora turns SDL's quit into AURORA_EXIT (aurora-main/lib/window.cpp), the
    // same path a closed desktop window takes; the runtime then saves and shuts
    // down in order.
    if (SDL_WasInit(SDL_INIT_EVENTS) != 0) {
        SDL_Event event{};
        event.type = SDL_EVENT_QUIT;
        SDL_PushEvent(&event);
    }
}

bool mkw_visionos_wait_for_exit(uint32_t timeout_ms) {
    std::unique_lock lock(g_mutex);
    return g_exited.wait_for(lock, std::chrono::milliseconds(timeout_ms),
                             [] { return !g_running.load(std::memory_order_acquire); });
}

const char* mkw_visionos_game_directory(void) {
    std::lock_guard lock(g_mutex);
    g_game_dir_storage = RuntimeConfigFile::PathToUtf8(GameDirectory());
    return g_game_dir_storage.c_str();
}

const char* mkw_visionos_config_path(void) {
    std::lock_guard lock(g_mutex);
    g_config_path_storage = RuntimeConfigFile::PathToUtf8(GameDirectory() / RuntimeConfigFile::kConfigFileName);
    return g_config_path_storage.c_str();
}

const char* mkw_visionos_disc_directory(void) {
    std::lock_guard lock(g_mutex);
    g_disc_dir_storage = RuntimeConfigFile::PathToUtf8(GameDirectory() / "DATA");
    return g_disc_dir_storage.c_str();
}

bool mkw_visionos_prepare_game_directory(void) {
    const std::filesystem::path game = GameDirectory();
    std::error_code ec;
    std::filesystem::create_directories(game, ec);
    std::filesystem::create_directories(game / "DATA", ec);
    if (ec) {
        SetError("could not create " + RuntimeConfigFile::PathToUtf8(game) + ": " + ec.message());
        return false;
    }
    const std::filesystem::path config = game / RuntimeConfigFile::kConfigFileName;
    if (!std::filesystem::is_regular_file(config, ec)) {
        // The same first config the Quest launcher writes (android/.../GameStorage.kt),
        // with the paths relative to the config so the folder can move with the app.
        std::ofstream file(config, std::ios::binary | std::ios::trunc);
        if (!file) {
            SetError("could not write " + RuntimeConfigFile::PathToUtf8(config));
            return false;
        }
        file << "# WiiCompiled Apple Vision Pro configuration. Edit with the in-game panel, or here\n"
                "# through the Files app (On My Apple Vision Pro > WiiCompiled Vision > WiiCompiled).\n"
                "[paths]\n"
                "dvd_root = \"DATA\"\n"
                "retro_rewind_root = \"RetroRewind6\"\n"
                "\n"
                "[video]\n"
                "widescreen = true\n"
                "resolution_multiplier = 1.0\n"
                "\n"
                "[vr]\n"
                "enabled = true\n"
                "render_scale = " << std::fixed << std::setprecision(1)
             << RuntimeConfigFile::VrRenderScaleDefault() << std::defaultfloat << "\n"
                "# New players start in the cockpit: first person, following turns and climbs.\n"
                "first_person = true\n"
                "first_person_rotation = \"yaw_pitch\"\n"
                "first_person_seat = \"cockpit\"\n";
        if (!file) {
            SetError("could not write " + RuntimeConfigFile::PathToUtf8(config));
            return false;
        }
    }
    // In practice the runtime gets here first: globals of the settings overlay read the
    // config during static initialisation, before any Swift runs, so EnsureConfigFile has
    // already written the desktop template (dvd_root commented out) and cached it. The
    // paths this app decides for the player are therefore filled in after the fact, in the
    // file and in the cached config alike, the way the in-game panel's setters do.
    bool ok = true;
    if (RuntimeConfigFile::DvdRoot().empty()) {
        RuntimeConfigFile::Mutable().dvdRoot = "DATA";
        ok = RuntimeConfigFile::WriteSetting("paths", "dvd_root", "\"DATA\"") && ok;
    }
    if (RuntimeConfigFile::RetroRewindRoot().empty()) {
        RuntimeConfigFile::Mutable().retroRewindRoot = "RetroRewind6";
        ok = RuntimeConfigFile::WriteSetting("paths", "retro_rewind_root", "\"RetroRewind6\"") && ok;
    }
    if (!ok) {
        SetError("could not record the game paths in " + RuntimeConfigFile::PathToUtf8(config));
    }
    return ok;
}

bool mkw_visionos_disc_present(void) {
    const std::filesystem::path disc = GameDirectory() / "DATA";
    std::error_code ec;
    return std::filesystem::is_directory(disc / "files", ec) && std::filesystem::is_regular_file(disc / "sys" / "fst.bin", ec);
}

const char* mkw_visionos_last_error(void) {
    std::lock_guard lock(g_mutex);
    return g_last_error.c_str();
}

} // extern "C"
