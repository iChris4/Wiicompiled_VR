// SPDX-License-Identifier: GPL-3.0-or-later

#include "vr/openxr_wii_remote.h"

#include <atomic>
#include <chrono>
#include <mutex>

namespace mkw::vr {
// Named rather than anonymous: runtime sources are unity-built in groups, and
// anonymous namespaces from other VR files would share this one's scope.
namespace wii_remote_bridge {

struct PublishedSample {
    std::mutex mutex;
    OpenXRWiiRemoteSample sample{};
    bool available = false;
};

PublishedSample& Published() {
    static PublishedSample published;
    return published;
}

// The window's pinch (OpenXRSetHostPointer), written on the app's main thread
// and read on the game's.
struct HostPointerState {
    std::mutex mutex;
    wii_remote::HostPointer pointer;
};

HostPointerState& Host() {
    static HostPointerState host;
    return host;
}

int64_t NowNanos() noexcept {
    return std::chrono::duration_cast<std::chrono::nanoseconds>(
               std::chrono::steady_clock::now().time_since_epoch())
        .count();
}

std::atomic<OpenXRControllerMode> g_mode{OpenXRControllerMode::WiiRemote};
// SDL_JoystickID of the virtual gamepad the samples belong to; 0 when none.
std::atomic<uint32_t> g_joystick_id{0};
std::atomic<bool> g_rumble{false};

} // namespace wii_remote_bridge

void OpenXRSetControllerMode(OpenXRControllerMode mode) noexcept {
    wii_remote_bridge::g_mode.store(mode, std::memory_order_relaxed);
    if (mode != OpenXRControllerMode::WiiRemote) {
        // The game stops addressing the remote's motor once it is gone.
        wii_remote_bridge::g_rumble.store(false, std::memory_order_relaxed);
    }
}

OpenXRControllerMode OpenXRGetControllerMode() noexcept {
    return wii_remote_bridge::g_mode.load(std::memory_order_relaxed);
}

bool OpenXRWiiRemoteOwnsGamepad(uint32_t sdl_joystick_id) noexcept {
    return sdl_joystick_id != 0 && OpenXRGetControllerMode() == OpenXRControllerMode::WiiRemote &&
           wii_remote_bridge::g_joystick_id.load(std::memory_order_relaxed) == sdl_joystick_id;
}

bool OpenXRIsControllerGamepad(uint32_t sdl_joystick_id) noexcept {
    return sdl_joystick_id != 0 && wii_remote_bridge::g_joystick_id.load(std::memory_order_relaxed) == sdl_joystick_id;
}

bool OpenXRReadWiiRemote(OpenXRWiiRemoteSample& sample) noexcept {
    {
        auto& published = wii_remote_bridge::Published();
        std::lock_guard lock(published.mutex);
        if (!published.available) {
            return false;
        }
        sample = published.sample;
    }
    if (!sample.pointer_valid) {
        // No pointer from the headset (no immersive space open): the window's pinch
        // aims, at the distance a remote is usually held from a television.
        auto& host = wii_remote_bridge::Host();
        std::lock_guard lock(host.mutex);
        if (host.pointer.Apply(sample.pointer_valid, sample.pointer, sample.hold, wii_remote_bridge::NowNanos())) {
            sample.horizon = {1.0f, 0.0f};
            sample.distance_meters = 2.0f;
        }
    }
    return true;
}

void OpenXRSetHostPointer(int phase, std::array<float, 2> position) noexcept {
    const auto value = phase == 1   ? wii_remote::HostPointer::Phase::Ended
                       : phase == 2 ? wii_remote::HostPointer::Phase::Cancelled
                                    : wii_remote::HostPointer::Phase::Touching;
    auto& host = wii_remote_bridge::Host();
    std::lock_guard lock(host.mutex);
    host.pointer.Update(value, position, wii_remote_bridge::NowNanos());
}

void OpenXRSetWiiRemoteRumble(bool active) noexcept {
    wii_remote_bridge::g_rumble.store(active, std::memory_order_relaxed);
}

void OpenXRPublishWiiRemote(uint32_t sdl_joystick_id, const OpenXRWiiRemoteSample& sample) noexcept {
    auto& published = wii_remote_bridge::Published();
    {
        std::lock_guard lock(published.mutex);
        published.sample = sample;
        published.available = true;
    }
    wii_remote_bridge::g_joystick_id.store(sdl_joystick_id, std::memory_order_relaxed);
}

void OpenXRWithdrawWiiRemote() noexcept {
    wii_remote_bridge::g_joystick_id.store(0, std::memory_order_relaxed);
    wii_remote_bridge::g_rumble.store(false, std::memory_order_relaxed);
    auto& published = wii_remote_bridge::Published();
    std::lock_guard lock(published.mutex);
    published.available = false;
}

bool OpenXRWiiRemoteRumbleRequested() noexcept {
    return OpenXRGetControllerMode() == OpenXRControllerMode::WiiRemote &&
           wii_remote_bridge::g_rumble.load(std::memory_order_relaxed);
}

} // namespace mkw::vr
