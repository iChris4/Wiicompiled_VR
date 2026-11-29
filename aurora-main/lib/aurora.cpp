#include <aurora/aurora.h>

#ifdef AURORA_ENABLE_GX
#include "gfx/common.hpp"
#include "gfx/efb_ram_copy.hpp"
#include "gfx/foveation.hpp"
#include "gfx/geometry_buffer.hpp"
#include "gx/geometry_cache.hpp"
#include "gfx/stereo_multiview.hpp"
#include "gfx/stereo_replay.hpp"
#include "gx/fifo.hpp"
#include "gx/shader_info.hpp"
#include "imgui.hpp"
#include "stereo.hpp"
#include "stereo_mirror.hpp"
#include "stereo_interpolation.hpp"
#include "scene_camera.hpp"
#include "stereo_overlay.hpp"
#include "webgpu/fdm.hpp"
#include "webgpu/gpu.hpp"
#include "webgpu/rrm.hpp"
#include "webgpu/metalfx.hpp"
#include <webgpu/webgpu_cpp.h>
#endif

#include "input.hpp"
#include "internal.hpp"
#include "window.hpp"

#include <SDL3/SDL_filesystem.h>
#include <SDL3/SDL_thread.h>
#include <magic_enum.hpp>

#include "android_debug.hpp"
#ifdef AURORA_ENABLE_GX
#include "gfx/pipeline_cache.hpp"
#endif
#if defined(__ANDROID__)
#include <pthread.h>
#include <unistd.h>
#endif
#if defined(__APPLE__)
#include <TargetConditionals.h>
#endif
#include "system_info.hpp"
#include "tracy/Tracy.hpp"

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#endif

#include <atomic>
#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <vector>

#ifdef AURORA_ENABLE_GX
namespace aurora::gx {
// Producer pacing feedback for the adaptive slot count, defined in lib/gx/shader_info.cpp;
// declared here so the C entry point at the bottom of this file can forward to it.
void report_producer_paced(bool paced) noexcept;
} // namespace aurora::gx
#endif

namespace aurora {
AuroraConfig g_config;
uint32_t g_sdlCustomEventsStart;
char g_gameName[4];
std::atomic<AuroraFrameWorkerWaitCallback> g_frameWorkerWaitCallback{nullptr};
// aurora_set_host_event_pump(): the host pumps SDL itself, from the window's thread.
std::atomic_bool g_hostEventPump{false};
std::atomic<AuroraFrameLogCallback> g_frameLogCallback{nullptr};
// Presentation schedule for the frame being sealed, set by the producer. Jobs carry absolute
// deadlines derived from it, so the presenter cannot drift. Zero means present when ready.
std::atomic<uint64_t> g_presentScheduleBaseNanos{0};
std::atomic<uint64_t> g_presentScheduleIntervalNanos{0};
std::atomic_bool g_stereoMotionLogging{false};
std::atomic<bool> g_metalfxRequested{false};
std::atomic<bool> g_metalfxSupported{false};
std::atomic<AuroraMetalFXStatus> g_metalfxStatus{AURORA_METALFX_DISABLED};

namespace {
Module Log("aurora");

std::atomic<uint32_t> g_captureFrame{UINT32_MAX};
std::string g_captureOutputPath;

struct StereoProviderRegistration {
  AuroraStereoFrameProvider callback = nullptr;
  void* userdata = nullptr;
};
#ifdef AURORA_ENABLE_GX
struct StereoSinkRegistration {
  stereo::SinkCallback callback = nullptr;
  stereo::SubmitCallback submitted = nullptr;
  void* userdata = nullptr;
};
#endif
std::mutex g_stereoRegistrationMutex;
StereoProviderRegistration g_stereoProvider;
std::atomic_bool g_stereoProviderActive{false};
// Apple Vision Pro (aurora_set_stereo_display_active, aurora_set_display_layer_visible): the
// headset is presenting, and the app's window hosting the display layer is on screen. Nothing is
// presented to the layer before the app says it is shown.
std::atomic_bool g_stereoDisplayActive{false};
std::atomic_bool g_displayLayerVisible{false};
#ifdef AURORA_ENABLE_GX
StereoSinkRegistration g_stereoSink;
#endif

// First-person camera relocation for one sealed frame: a row-major affine 3x4
// from the game's recorded view space into the space to render from. `active`
// false means the identity transform, i.e. render from the recorded camera.
struct StereoSceneAnchor {
  std::array<float, 12> anchorFromScene{
      1.f, 0.f, 0.f, 0.f, //
      0.f, 1.f, 0.f, 0.f, //
      0.f, 0.f, 1.f, 0.f,
  };
  bool active = false;
  uint32_t localPlayerCount = 1;
  // World units per metre the anchor was built with, or zero when the packet's
  // own scale applies (aurora_set_stereo_scene_anchor_scaled).
  float unitsPerMeter = 0.f;
  AuroraCockpitItem cockpitItem{};
  std::array<float, 12> viewFromWorld{};
  bool viewValid = false;
};
// Producer thread only, between aurora_set_stereo_scene_anchor() and the seal
// that consumes it. Cleared at every seal so a producer that stops publishing
// falls back to the recorded camera instead of freezing on a stale anchor.
StereoSceneAnchor g_pendingSceneAnchor;
uint32_t g_pendingStereoLocalPlayerCount = 1;

using PresentClock = std::chrono::steady_clock;

struct PresentTimingSample {
  PresentClock::time_point presentedAt{};
  std::chrono::nanoseconds interval{};
  // Slot carried a copy of the native image instead of replayed interpolation, so the present
  // counts toward the rate but shows no new motion.
  bool duplicated = false;
};

std::mutex g_presentTimingMutex;
std::array<PresentTimingSample, 512> g_presentTimingSamples{};
size_t g_presentTimingWriteIndex = 0;
size_t g_presentTimingSampleCount = 0;
std::optional<PresentClock::time_point> g_lastSuccessfulPresent;
uint64_t g_totalPresentCount = 0;

void wait_until_precise(PresentClock::time_point deadline) noexcept {
  // Busy-spin tail covering the waitable timer's wakeup jitter. 150 us was not enough in
  // practice; 400 us absorbs the observed overshoot, about 1.6 ms of one core at 240 Hz.
  constexpr auto kSpinWindow = std::chrono::microseconds(400);
  auto now = PresentClock::now();
  if (now >= deadline) {
    return;
  }

  const auto timerDeadline = deadline - now > kSpinWindow ? deadline - kSpinWindow : deadline;
#if defined(_WIN32)
#ifndef CREATE_WAITABLE_TIMER_HIGH_RESOLUTION
#define CREATE_WAITABLE_TIMER_HIGH_RESOLUTION 0x00000002
#endif
  struct HighResolutionTimer {
    HANDLE handle = ::CreateWaitableTimerExW(nullptr, nullptr, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION,
                                             TIMER_MODIFY_STATE | SYNCHRONIZE);
    ~HighResolutionTimer() {
      if (handle != nullptr) {
        ::CloseHandle(handle);
      }
    }
  };
  static thread_local HighResolutionTimer timer;
  if (timer.handle != nullptr && timerDeadline > now) {
    const auto remaining100ns =
        std::chrono::duration_cast<std::chrono::duration<int64_t, std::ratio<1, 10000000>>>(timerDeadline - now);
    LARGE_INTEGER due{};
    due.QuadPart = -std::max<int64_t>(remaining100ns.count(), 1);
    if (::SetWaitableTimerEx(timer.handle, &due, 0, nullptr, nullptr, nullptr, 0) != FALSE) {
      ::WaitForSingleObject(timer.handle, INFINITE);
    }
  } else
#endif
  {
    std::this_thread::sleep_until(timerDeadline);
  }

  while (PresentClock::now() < deadline) {
#if defined(_WIN32)
    YieldProcessor();
#else
    std::this_thread::yield();
#endif
  }
}

void record_successful_present(bool, uint32_t, std::chrono::nanoseconds, std::chrono::nanoseconds,
                               std::chrono::nanoseconds, std::chrono::nanoseconds, std::chrono::nanoseconds,
                               std::chrono::nanoseconds, bool duplicated, uint32_t, std::chrono::nanoseconds) noexcept {
  const auto now = PresentClock::now();
  std::chrono::nanoseconds interval{};
  {
    std::lock_guard lock(g_presentTimingMutex);
    if (g_lastSuccessfulPresent) {
      interval = std::chrono::duration_cast<std::chrono::nanoseconds>(now - *g_lastSuccessfulPresent);
    }
    g_lastSuccessfulPresent = now;
    g_presentTimingSamples[g_presentTimingWriteIndex] = {
        .presentedAt = now,
        .interval = interval,
        .duplicated = duplicated,
    };
    g_presentTimingWriteIndex = (g_presentTimingWriteIndex + 1) % g_presentTimingSamples.size();
    g_presentTimingSampleCount = std::min(g_presentTimingSampleCount + 1, g_presentTimingSamples.size());
    ++g_totalPresentCount;
  }
}

AuroraPresentTiming snapshot_present_timing() noexcept {
  constexpr auto kWindow = std::chrono::seconds(1);
  const auto cutoff = PresentClock::now() - kWindow;
  std::vector<double> milliseconds;
  uint64_t totalPresentCount = 0;
  size_t newMotionSamples = 0;
  {
    std::lock_guard lock(g_presentTimingMutex);
    totalPresentCount = g_totalPresentCount;
    milliseconds.reserve(g_presentTimingSampleCount);
    for (size_t i = 0; i < g_presentTimingSampleCount; ++i) {
      const auto& sample = g_presentTimingSamples[i];
      if (sample.presentedAt >= cutoff && sample.interval.count() > 0) {
        milliseconds.push_back(std::chrono::duration<double, std::milli>(sample.interval).count());
        if (!sample.duplicated) {
          ++newMotionSamples;
        }
      }
    }
  }

  AuroraPresentTiming result{
      .totalPresentCount = totalPresentCount,
      .sampleCount = static_cast<uint32_t>(milliseconds.size()),
  };
  if (milliseconds.empty()) {
    return result;
  }

  double totalMilliseconds = 0.0;
  for (const double value : milliseconds) {
    totalMilliseconds += value;
  }
  result.averageFrameTimeMs = totalMilliseconds / static_cast<double>(milliseconds.size());
  result.framesPerSecond = result.averageFrameTimeMs > 0.0 ? 1000.0 / result.averageFrameTimeMs : 0.0;
  // Duplicated presentation slots keep the presented cadence but carry no new
  // motion; scale them out so this reads as the rate the eye actually sees.
  result.effectiveFramesPerSecond =
      result.framesPerSecond * (static_cast<double>(newMotionSamples) / static_cast<double>(milliseconds.size()));
  for (const double value : milliseconds) {
    const double difference = value - result.averageFrameTimeMs;
    result.jitterMs += difference * difference;
  }
  result.jitterMs = std::sqrt(result.jitterMs / static_cast<double>(milliseconds.size()));
  std::sort(milliseconds.begin(), milliseconds.end());
  result.p95FrameTimeMs =
      milliseconds[static_cast<size_t>(std::floor(static_cast<double>(milliseconds.size() - 1) * 0.95))];
  return result;
}

// ImGui draw data lives in the shared context, so starting the next ImGui frame destroys draw
// lists the sealed slots still replay. That is why ImGui callers wait for DONE, not SEALED.
enum class ImGuiFramePolicy {
  // Start ImGui's next frame as part of renderer preparation, as the
  // synchronous path always has.
  Immediate,
  // Leave it unstarted; the caller owes an imgui::new_frame() once it has
  // finished replaying this frame's draw data.
  Deferred,
};

bool begin_frame_impl(bool pumpEvents, ImGuiFramePolicy imguiPolicy = ImGuiFramePolicy::Immediate,
                      bool* imguiNewFrameOwed = nullptr) noexcept;
bool begin_frame_render_state_impl(ImGuiFramePolicy imguiPolicy, bool* imguiNewFrameOwed) noexcept;
void end_frame_impl(bool pumpEvents, bool drainFifo, uint64_t contentTag, const StereoSceneAnchor& sceneAnchor,
                    imgui::HostFramePtr hostImGuiFrame);

// The two publication points of a frame-worker cycle, cleared together under `mutex`. Sealed:
// producer-shared renderer state is free again. Done: slots encoded, presented, ImGui restarted.
enum class FrameWorkerPhase {
  Sealed,
  Done,
};

struct FrameWorkerState {
  std::mutex mutex;
  std::condition_variable cv;
  std::thread thread;
  std::thread::id threadId{};
  bool started = false;
  bool stop = false;
  bool jobPending = false;
  bool stereoPending = false;
  // Written with jobPending and copied by the worker under this mutex. They
  // belong to that exact queued frame, not to the producer's next frame.
  uint64_t contentTag = AURORA_STEREO_CONTENT_TAG_UNKNOWN;
  StereoSceneAnchor sceneAnchor{};
  imgui::HostFramePtr hostImGuiFrame;
  // Readiness is polled thousands of times per frame, so these flags double as a publication
  // barrier. `sealed` is released before `ready`, and both are cleared under `mutex`.
  std::atomic_bool sealed{true};
  std::atomic_bool ready{true};
  bool framePrepared = false;
  bool prepareAllowed = false;
};

FrameWorkerState g_frameWorker;
// The worker's Linux thread id, published for the host's scheduling hints (Android).
std::atomic<uint32_t> g_frameWorkerNativeThreadId{0};

uint64_t steady_now_ns() noexcept {
  return static_cast<uint64_t>(
      std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now().time_since_epoch())
          .count());
}

void atomic_max(std::atomic<uint64_t>& target, uint64_t value) noexcept {
  uint64_t current = target.load(std::memory_order_relaxed);
  while (current < value && !target.compare_exchange_weak(current, value, std::memory_order_relaxed)) {
  }
}

// What a headset image waited on before the worker rendered it, for the [vr-worker] line logged
// with [vr-motion]: the worker finishing a game frame's cycle (or waking), the renderer lock
// (which a GX drain holds for its whole chunk), and the render itself. Maxima per log window.
struct WorkerTimings {
  // When the newest headset packet woke the worker; 0 once the worker has taken it.
  std::atomic<uint64_t> notifiedNs{0};
  // The longest a GX drain (gx::process) held the renderer lock: the producer's side.
  std::atomic<uint64_t> gxLockHoldMaxNs{0};
  // The worker's own, read and cleared on the worker.
  uint32_t images = 0;
  uint32_t imagesLate = 0; // taken more than 5 ms after their packet
  uint64_t imageWakeMaxNs = 0;
  uint64_t imageLockWaitMaxNs = 0;
  uint64_t imageRenderMaxNs = 0;
  uint32_t cycles = 0;
  uint32_t cyclesLong = 0; // over 5 ms, during which no headset image can start
  uint64_t cycleMaxNs = 0;
  // The longest cycle's stages.
  uint64_t cycleSealNs = 0;
  uint64_t cyclePermitNs = 0;
  uint64_t cyclePrepareNs = 0;
  uint64_t cycleEncodeNs = 0;
  // When scenes were sealed, relative to the retrace boundary they belong to (negative: before
  // it): the earliest and the latest. Scene playback tolerates a spread of a third of a display
  // period at 100 Hz, half of one at 90 Hz (stereo_interpolation.hpp).
  int64_t sealOffsetMinNs = std::numeric_limits<int64_t>::max();
  int64_t sealOffsetMaxNs = std::numeric_limits<int64_t>::min();
};
WorkerTimings g_workerTimings;
constexpr uint64_t kWorkerLateNs = 5'000'000;

// The headset image's wait for its packet to be taken: set by the worker as it takes a stereo-only
// wake, consumed by run_retained_stereo_frame.
uint64_t g_pendingImageWakeNs = 0;

bool frame_worker_requested() noexcept {
#ifdef AURORA_ENABLE_GX
  static const bool enabled = [] {
#if defined(__APPLE__) && !TARGET_OS_VISION
    // ImGui's SDL backend may raise an SDL window from ImGui::NewFrame(). On
    // macOS that reaches AppKit, whose window operations are main-thread-only;
    // doing it on the frame worker terminates the process with EXC_BREAKPOINT.
    // Keep all SDL/ImGui work on the calling thread until the worker no longer
    // owns frame preparation on Apple platforms. Apple Vision Pro is exempt: its
    // SDL window is the offscreen driver's, which has no AppKit or UIKit behind
    // it, and the headset's pacing (VR interpolation above all) wants the worker.
    return false;
#endif
#if defined(_WIN32)
    // RenderDoc's D3D12 layer is injected before Aurora starts and needs device and command
    // ownership on one thread, so keep frame submission synchronous there.
    if (::GetModuleHandleW(L"renderdoc.dll") != nullptr) {
      return false;
    }
#endif
    return true;
  }();
#if defined(_WIN32)
  static const bool renderDocLoaded = ::GetModuleHandleW(L"renderdoc.dll") != nullptr;
  if (renderDocLoaded) {
    static const bool logged = [] {
      Log.info("Disabled asynchronous frame submission worker for RenderDoc capture");
      return true;
    }();
    (void)logged;
  }
#endif
  return enabled;
#else
  return false;
#endif
}

#ifdef AURORA_ENABLE_GX
// Returns false when a stop request was observed mid-cycle.
bool run_frame_worker_cycle(gfx::SealedFrame& sealedFrame, uint64_t contentTag, imgui::HostFramePtr hostImGuiFrame,
                            const StereoSceneAnchor& sceneAnchor) noexcept;
void run_retained_stereo_frame(gfx::SealedFrame& sealedFrame) noexcept;
#endif

void frame_worker_main() noexcept {
  {
    std::lock_guard lock(g_frameWorker.mutex);
    g_frameWorker.threadId = std::this_thread::get_id();
  }
#if defined(__ANDROID__)
  g_frameWorkerNativeThreadId.store(static_cast<uint32_t>(gettid()), std::memory_order_release);
  // A thread inherits its creator's name, and the producer that starts this
  // worker may itself be a named thread; profiles should tell the two apart.
  pthread_setname_np(pthread_self(), "aurora worker");
#endif

#ifdef AURORA_ENABLE_GX
  // Owned by the worker for its whole lifetime so the sealed pass vector and
  // its pooled command lists keep their capacity across frames.
  gfx::SealedFrame sealedFrame;
#endif

  for (;;) {
    uint64_t contentTag = AURORA_STEREO_CONTENT_TAG_UNKNOWN;
    StereoSceneAnchor sceneAnchor{};
    imgui::HostFramePtr hostImGuiFrame;
    bool stereoOnly = false;
    {
      std::unique_lock lock(g_frameWorker.mutex);
      g_frameWorker.cv.wait(
          lock, [] { return g_frameWorker.stop || g_frameWorker.jobPending || g_frameWorker.stereoPending; });
      if (g_frameWorker.stop) {
        break;
      }
      stereoOnly = !g_frameWorker.jobPending;
      if (g_frameWorker.stereoPending) {
        const uint64_t notified = g_workerTimings.notifiedNs.exchange(0, std::memory_order_relaxed);
        g_pendingImageWakeNs = stereoOnly && notified != 0 ? steady_now_ns() - notified : 0;
      }
      g_frameWorker.stereoPending = false;
      if (stereoOnly)
        g_frameWorker.ready.store(false, std::memory_order_release);
      contentTag = g_frameWorker.contentTag;
      g_frameWorker.contentTag = AURORA_STEREO_CONTENT_TAG_UNKNOWN;
      sceneAnchor = g_frameWorker.sceneAnchor;
      g_frameWorker.sceneAnchor = {};
      hostImGuiFrame = std::move(g_frameWorker.hostImGuiFrame);
      g_frameWorker.jobPending = false;
    }

    // The CPU already decoded the sealed frame at its GX boundary; the worker only owns
    // encode/submit/present, so it never touches the producer's next FIFO buffer.
#ifdef AURORA_ENABLE_GX
    if (stereoOnly) {
      run_retained_stereo_frame(sealedFrame);
      {
        std::lock_guard lock(g_frameWorker.mutex);
        // The producer can queue its next seal after observing the preceding
        // DONE but before this idle replay claims the worker. Do not publish
        // that newer job as done before it has actually run.
        if (!g_frameWorker.jobPending)
          g_frameWorker.ready.store(true, std::memory_order_release);
      }
      g_frameWorker.cv.notify_all();
      continue;
    }
    if (!run_frame_worker_cycle(sealedFrame, contentTag, std::move(hostImGuiFrame), sceneAnchor)) {
      break;
    }
#else
    (void)contentTag;
    (void)sceneAnchor;
#endif
  }

  // A stop request can unblock either wait above mid-cycle, so release both phases before
  // stop_frame_worker() joins.
  {
    std::lock_guard lock(g_frameWorker.mutex);
    g_frameWorker.sealed.store(true, std::memory_order_release);
    g_frameWorker.ready.store(true, std::memory_order_release);
  }
  g_frameWorker.cv.notify_all();
}

void ensure_frame_worker_started() noexcept {
  if (!frame_worker_requested()) {
    return;
  }
  std::lock_guard lock(g_frameWorker.mutex);
  if (g_frameWorker.started) {
    return;
  }
  g_frameWorker.stop = false;
  g_frameWorker.jobPending = false;
  g_frameWorker.stereoPending = false;
  g_frameWorker.contentTag = AURORA_STEREO_CONTENT_TAG_UNKNOWN;
  g_frameWorker.sceneAnchor = {};
  g_frameWorker.sealed.store(true, std::memory_order_release);
  g_frameWorker.ready.store(true, std::memory_order_release);
  g_frameWorker.prepareAllowed = false;
  g_frameWorker.started = true;
  g_frameWorker.thread = std::thread(frame_worker_main);
  Log.info("Enabled bounded asynchronous frame submission worker");
}

bool frame_worker_phase_reached(FrameWorkerPhase phase) noexcept {
  return phase == FrameWorkerPhase::Sealed ? g_frameWorker.sealed.load(std::memory_order_acquire)
                                           : g_frameWorker.ready.load(std::memory_order_acquire);
}

bool wait_for_frame_worker_private_for(FrameWorkerPhase phase, std::chrono::microseconds timeout) noexcept;

// Where a frame's wall-clock time goes between the producer and the worker, summed in nanoseconds
// and reported with the frame-rate log: the producer's waits for each worker phase, and the
// worker cycle's four stretches: sealing, the wait for the producer's prepare permit, preparing
// the next frame (which includes waiting for a free staging buffer), and the overlapped encode.
std::atomic<uint64_t> g_producerWaitDoneNs{0};
std::atomic<uint64_t> g_producerWaitSealedNs{0};
std::atomic<uint64_t> g_workerSealNs{0};
std::atomic<uint64_t> g_workerEncodeNs{0};
std::atomic<uint64_t> g_workerPermitWaitNs{0};
std::atomic<uint64_t> g_workerPrepareNs{0};

void wait_for_frame_worker_private(FrameWorkerPhase phase) noexcept {
  constexpr auto kWaitServiceInterval = std::chrono::milliseconds(1);
  if (frame_worker_phase_reached(phase)) {
    return;
  }
  const auto started = std::chrono::steady_clock::now();
  while (!wait_for_frame_worker_private_for(phase, kWaitServiceInterval)) {}
  const auto waited = static_cast<uint64_t>(
      std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now() - started).count());
  (phase == FrameWorkerPhase::Sealed ? g_producerWaitSealedNs : g_producerWaitDoneNs)
      .fetch_add(waited, std::memory_order_relaxed);
}

bool wait_for_frame_worker_private_for(FrameWorkerPhase phase, std::chrono::microseconds timeout) noexcept {
  // Each phase's state is published before its flag is set, which keeps the common
  // display-list path out of the worker control mutex.
  if (frame_worker_phase_reached(phase)) {
    return true;
  }

  std::unique_lock lock(g_frameWorker.mutex);
  if (!g_frameWorker.started || g_frameWorker.threadId == std::this_thread::get_id()) {
    return true;
  }
  if (timeout <= std::chrono::microseconds::zero()) {
    return frame_worker_phase_reached(phase);
  }

  const bool reached = g_frameWorker.cv.wait_for(lock, timeout, [phase] { return frame_worker_phase_reached(phase); });
  if (reached) {
    return true;
  }

  lock.unlock();
  // Both phases service the guest's alarm/retrace pump identically; the
  // producer must keep its own timing alive however long it waits.
  if (const auto callback = g_frameWorkerWaitCallback.load(std::memory_order_acquire)) {
    callback();
  }
  return false;
}

void stop_frame_worker() noexcept {
  {
    std::lock_guard lock(g_frameWorker.mutex);
    if (!g_frameWorker.started) {
      return;
    }
    g_frameWorker.stop = true;
    g_frameWorker.prepareAllowed = true;
  }
  g_frameWorker.cv.notify_all();
  if (g_frameWorker.thread.joinable()) {
    g_frameWorker.thread.join();
  }
  std::lock_guard lock(g_frameWorker.mutex);
  g_frameWorker.started = false;
  g_frameWorker.threadId = {};
  g_frameWorker.framePrepared = false;
  g_frameWorker.jobPending = false;
  g_frameWorker.contentTag = AURORA_STEREO_CONTENT_TAG_UNKNOWN;
  g_frameWorker.sceneAnchor = {};
}

uint32_t align_to(uint32_t value, uint32_t alignment) noexcept { return (value + alignment - 1) & ~(alignment - 1); }

void append_u16(std::ofstream& out, uint16_t value) {
  const char bytes[] = {static_cast<char>(value), static_cast<char>(value >> 8)};
  out.write(bytes, sizeof(bytes));
}

void append_u32(std::ofstream& out, uint32_t value) {
  const char bytes[] = {static_cast<char>(value), static_cast<char>(value >> 8), static_cast<char>(value >> 16),
                        static_cast<char>(value >> 24)};
  out.write(bytes, sizeof(bytes));
}

bool write_bmp(const char* path, const uint8_t* pixels, uint32_t width, uint32_t height, uint32_t bytesPerRow,
               bool bgra) {
  std::ofstream out(path, std::ios::binary | std::ios::trunc);
  if (!out)
    return false;
  constexpr uint32_t pixelOffset = 14 + 40;
  const uint32_t imageSize = width * height * 4;
  out.write("BM", 2);
  append_u32(out, pixelOffset + imageSize);
  append_u16(out, 0);
  append_u16(out, 0);
  append_u32(out, pixelOffset);
  append_u32(out, 40);
  append_u32(out, width);
  append_u32(out, height);
  append_u16(out, 1);
  append_u16(out, 32);
  append_u32(out, 0);
  append_u32(out, imageSize);
  append_u32(out, 2835);
  append_u32(out, 2835);
  append_u32(out, 0);
  append_u32(out, 0);
  std::vector<uint8_t> row(width * 4);
  for (uint32_t y = height; y-- > 0;) {
    const auto* source = pixels + static_cast<size_t>(y) * bytesPerRow;
    if (bgra) {
      out.write(reinterpret_cast<const char*>(source), row.size());
    } else {
      for (uint32_t x = 0; x < width; ++x) {
        row[x * 4 + 0] = source[x * 4 + 2];
        row[x * 4 + 1] = source[x * 4 + 1];
        row[x * 4 + 2] = source[x * 4 + 0];
        row[x * 4 + 3] = source[x * 4 + 3];
      }
      out.write(reinterpret_cast<const char*>(row.data()), row.size());
    }
  }
  return out.good();
}

#ifdef AURORA_ENABLE_GX
// GPU
using webgpu::g_device;
using webgpu::g_instance;
using webgpu::g_queue;
using webgpu::g_surface;
std::recursive_mutex g_rendererGpuMutex;
std::mutex g_queueSubmitMutex;
// Surface ownership, held apart from the renderer mutex: a presentation slot touches the surface,
// its image and the queue, nothing recorded. Lock order is surface then renderer.
std::mutex g_surfaceMutex;
std::atomic<bool> g_surfaceReconfigurePending{false};
std::atomic<bool> g_surfaceRecreatePending{false};

struct StereoEyeTarget {
  webgpu::TextureWithSampler color;
  webgpu::TextureWithSampler resolvedColor;
  webgpu::TextureWithSampler depth;
  uint32_t requestedWidth = 0;
  uint32_t requestedHeight = 0;
  uint32_t samples = 0;
  wgpu::TextureFormat colorFormat = wgpu::TextureFormat::Undefined;
  wgpu::TextureFormat depthFormat = wgpu::TextureFormat::Undefined;
  // Built on demand for the desktop mirror only, and dropped with the rest of
  // the target when ensure_stereo_eye_target replaces the textures.
  wgpu::BindGroup copyBindGroup;
  // Foveated rendering: a second view of `color` for the immersive eye passes,
  // which the patched Dawn binds to this eye's fragment density map
  // (webgpu/fdm.hpp), and what that map was built for.
  wgpu::TextureView foveatedView;
  uint64_t densityMap = 0;
  std::array<int32_t, 7> densityKey{};
  // The Apple Vision Pro's foveated eyes: a second view of `color`, which the patched Dawn draws
  // through each frame's rasterization rate map (webgpu/rrm.hpp). `color` itself is never bound, so
  // the uniform paths (the virtual screen, the immersive window) are untouched.
  wgpu::TextureView rateMapView;

  const webgpu::TextureWithSampler& output() const noexcept { return resolvedColor.texture ? resolvedColor : color; }
};
std::array<StereoEyeTarget, AURORA_STEREO_EYE_COUNT> g_stereoEyeTargets;
// Both eyes as the two layers of one texture (gfx/stereo_multiview.hpp): g_stereoEyeTargets then hold
// its per-layer views, and the multiview pass renders through these views of both layers.
struct MultiviewEyeTargets {
  bool active = false;
  wgpu::Texture color;
  wgpu::Texture depth;
  wgpu::TextureView colorView;
  wgpu::TextureView depthView;
  // Foveation: a second view of both layers, bound to a two-layer density map, one layer per eye.
  wgpu::TextureView foveatedView;
  uint64_t densityMap = 0;
  std::array<int32_t, 11> densityKey{};
};
MultiviewEyeTargets g_multiviewEyeTargets;
stereo::MirrorState g_stereoMirrorState;

// The map's binding holds the foveated view, and with it the eye texture, until it is released.
void release_eye_density_map(StereoEyeTarget& target) noexcept {
  if (target.densityMap != 0) {
    webgpu::fdm::release_map(target.densityMap);
    target.densityMap = 0;
  }
  target.densityKey = {};
  // Likewise a rate map's binding holds its view.
  if (target.rateMapView) {
    webgpu::rrm::bind(target.rateMapView, nullptr, 0, 0);
    target.rateMapView = {};
  }
}

// The eye targets outlive a frame, so the mirror samples them through a bind
// group cached beside them rather than one built per presentation slot.
wgpu::BindGroup stereo_eye_copy_bind_group(uint32_t eyeIndex) {
  auto& target = g_stereoEyeTargets[eyeIndex];
  if (!target.copyBindGroup && target.output().texture) {
    target.copyBindGroup = webgpu::create_copy_bind_group(target.output());
  }
  return target.copyBindGroup;
}

void release_multiview_eye_targets() noexcept {
  if (!g_multiviewEyeTargets.active) {
    return;
  }
  if (g_multiviewEyeTargets.densityMap != 0) {
    webgpu::fdm::release_map(g_multiviewEyeTargets.densityMap);
  }
  g_multiviewEyeTargets = {};
  for (auto& target : g_stereoEyeTargets) {
    target = {};
  }
}

// The eye targets as the two layers of one colour and one depth texture (gfx/stereo_multiview.hpp).
void ensure_multiview_eye_targets(uint32_t width, uint32_t height) {
  auto& shared = g_multiviewEyeTargets;
  const auto format = webgpu::g_graphicsConfig.surfaceConfiguration.format;
  const auto& left = g_stereoEyeTargets[0];
  if (shared.active && left.color.texture && left.requestedWidth == width && left.requestedHeight == height &&
      left.colorFormat == format) {
    return;
  }
  release_multiview_eye_targets();
  for (auto& target : g_stereoEyeTargets) {
    release_eye_density_map(target);
    target = {};
  }
  const auto layered = webgpu::create_layered_render_texture(width, height, AURORA_STEREO_EYE_COUNT);
  const wgpu::Extent3D layerSize{layered.size.width, layered.size.height, 1};
  shared.color = layered.texture;
  shared.colorView = layered.view;
  const wgpu::TextureDescriptor depthDescriptor{
      .label = "Stereo eye depth (multiview)",
      .usage = wgpu::TextureUsage::RenderAttachment,
      .dimension = wgpu::TextureDimension::e2D,
      .size = {layerSize.width, layerSize.height, AURORA_STEREO_EYE_COUNT},
      .format = wgpu::TextureFormat::Depth24PlusStencil8,
      .mipLevelCount = 1,
      .sampleCount = 1,
  };
  shared.depth = g_device.CreateTexture(&depthDescriptor);
  const wgpu::TextureViewDescriptor depthArrayDescriptor{
      .label = "Stereo eye depth (multiview)",
      .dimension = wgpu::TextureViewDimension::e2DArray,
      .arrayLayerCount = AURORA_STEREO_EYE_COUNT,
  };
  shared.depthView = shared.depth.CreateView(&depthArrayDescriptor);
  const auto layer_view = [](const wgpu::Texture& texture, uint32_t layer, const char* label) {
    const wgpu::TextureViewDescriptor descriptor{
        .label = label,
        .dimension = wgpu::TextureViewDimension::e2D,
        .baseArrayLayer = layer,
        .arrayLayerCount = 1,
    };
    return texture.CreateView(&descriptor);
  };
  for (uint32_t eye = 0; eye < AURORA_STEREO_EYE_COUNT; ++eye) {
    auto& target = g_stereoEyeTargets[eye];
    target.color = webgpu::TextureWithSampler{
        .texture = shared.color,
        .view = layer_view(shared.color, eye, eye == 0 ? "Stereo left eye layer" : "Stereo right eye layer"),
        .size = layerSize,
        .format = format,
        .sampler = layered.sampler,
    };
    target.depth.texture = shared.depth;
    target.depth.view = layer_view(shared.depth, eye, eye == 0 ? "Stereo left eye depth" : "Stereo right eye depth");
    target.depth.size = layerSize;
    target.depth.format = wgpu::TextureFormat::Depth24PlusStencil8;
    target.requestedWidth = width;
    target.requestedHeight = height;
    target.samples = 1;
    target.colorFormat = format;
    target.depthFormat = target.depth.format;
  }
  shared.active = true;
  Log.info("Stereo eye replay targets {}x{}, both eyes as layers (multiview)", layerSize.width, layerSize.height);
}

void ensure_stereo_eye_target(uint32_t eyeIndex, uint32_t width, uint32_t height) {
  // Separate targets again after multiview: the shared texture's views would pass the check below.
  release_multiview_eye_targets();
  auto& target = g_stereoEyeTargets[eyeIndex];
  const uint32_t samples = webgpu::g_graphicsConfig.msaaSamples;
  if (target.color.texture && target.requestedWidth == width && target.requestedHeight == height &&
      target.samples == samples && target.colorFormat == webgpu::g_graphicsConfig.surfaceConfiguration.format &&
      target.depthFormat == wgpu::TextureFormat::Depth24PlusStencil8) {
    return;
  }

  release_eye_density_map(target);
  target = {};
  target.color = webgpu::create_render_texture(width, height, samples > 1);
  if (samples > 1) {
    target.resolvedColor = webgpu::create_render_texture(target.color.size.width, target.color.size.height, false);
  }

  // The cockpit uses one stencil bit to survive later depth-disabled HUD draws.
  // Keep this attachment eye-only; native EFB depth sampling is unchanged.
  const wgpu::TextureDescriptor depthDescriptor{
      .label = eyeIndex == 0 ? "Stereo left eye depth" : "Stereo right eye depth",
      .usage = wgpu::TextureUsage::RenderAttachment,
      .dimension = wgpu::TextureDimension::e2D,
      .size = target.color.size,
      .format = wgpu::TextureFormat::Depth24PlusStencil8,
      .mipLevelCount = 1,
      .sampleCount = samples,
  };
  target.depth.texture = g_device.CreateTexture(&depthDescriptor);
  target.depth.view = target.depth.texture.CreateView();
  target.depth.size = target.color.size;
  target.depth.format = wgpu::TextureFormat::Depth24PlusStencil8;
  target.requestedWidth = width;
  target.requestedHeight = height;
  target.samples = samples;
  target.colorFormat = target.color.format;
  target.depthFormat = target.depth.format;
}

// The Apple Vision Pro's foveated eyes: when the host gave this eye's target of frameToken a
// rasterization rate map (a foveated layer, aurora/metal_interop.h), the eye is drawn through it in
// the map's logical screen, into the top-left physical size of its texture. Otherwise it stays
// uniform. The binding is taken again when the eye is encoded (gfx::render_stereo_eye).
void attach_eye_rate_map(uint32_t eyeIndex, uint64_t frameToken, gfx::ReplayTarget& replayTarget) {
  auto& target = g_stereoEyeTargets[eyeIndex];
  stereo::EyeRateMap map;
  if (target.samples > 1 || !webgpu::rrm::available() ||
      !stereo::pending_eye_rate_map(frameToken, eyeIndex, map)) {
    return;
  }
  const auto& size = target.color.size;
  static bool refusalLogged = false;
  if (map.physicalWidth > size.width || map.physicalHeight > size.height) {
    if (!std::exchange(refusalLogged, true)) {
      Log.error("{} eye: its {}x{} texture cannot hold the rate map's {}x{} physical size; drawing it uniform",
                eyeIndex == 0 ? "Left" : "Right", size.width, size.height, map.physicalWidth, map.physicalHeight);
    }
    return;
  }
  if (!target.rateMapView) {
    const wgpu::TextureViewDescriptor descriptor{
        .label = eyeIndex == 0 ? "Rate-mapped left eye" : "Rate-mapped right eye",
        .usage = wgpu::TextureUsage::RenderAttachment,
    };
    target.rateMapView = target.color.texture.CreateView(&descriptor);
  }
  if (!webgpu::rrm::bind(target.rateMapView, map.map.get(), map.logicalWidth, map.logicalHeight)) {
    if (!std::exchange(refusalLogged, true)) {
      Log.error("{} eye: Dawn refused its rate map ({}x{} in {}x{} of a {}x{} texture); drawing it uniform",
                eyeIndex == 0 ? "Left" : "Right", map.logicalWidth, map.logicalHeight, map.physicalWidth,
                map.physicalHeight, size.width, size.height);
    }
    return;
  }
  // Logged when the sizes change, at most once a second: a new render quality eases in over many
  // frames.
  static std::array<std::array<uint32_t, 4>, AURORA_STEREO_EYE_COUNT> logged{};
  static std::array<uint64_t, AURORA_STEREO_EYE_COUNT> loggedAt{};
  const std::array<uint32_t, 4> sizes{map.logicalWidth, map.logicalHeight, map.physicalWidth, map.physicalHeight};
  const uint64_t now = steady_now_ns();
  if (logged[eyeIndex] != sizes && (loggedAt[eyeIndex] == 0 || now - loggedAt[eyeIndex] >= 1'000'000'000ull)) {
    logged[eyeIndex] = sizes;
    loggedAt[eyeIndex] = now;
    Log.info("{} eye drawn through rate maps: a {}x{} logical screen in {}x{} of its {}x{} texture",
             eyeIndex == 0 ? "Left" : "Right", map.logicalWidth, map.logicalHeight, map.physicalWidth,
             map.physicalHeight, size.width, size.height);
  }
  replayTarget.colorView = target.rateMapView;
  replayTarget.size = {map.logicalWidth, map.logicalHeight, 1};
  replayTarget.rateMap = std::move(map.map);
}

// The view an immersive eye's passes render through while foveated, or none. The eye's fragment
// density map is rebuilt whenever its size, field of view or level changes (a map is immutable), and
// is used once its upload has completed.
wgpu::TextureView foveated_eye_view(uint32_t eyeIndex, const AuroraStereoEye& input) {
  auto& target = g_stereoEyeTargets[eyeIndex];
  const auto level = static_cast<gfx::foveation::Level>(gfx::get_stereo_foveation());
  if (level == gfx::foveation::Level::Off || target.samples > 1 || !webgpu::fdm::available()) {
    return {};
  }
  const auto fov = gfx::foveation::fov_from_projection(input.projection);
  // Hundredths of a tangent: finer than a map texel, coarse enough to ignore pose noise.
  const auto hundredths = [](float value) { return static_cast<int32_t>(std::lround(value * 100.0f)); };
  const std::array<int32_t, 7> key{static_cast<int32_t>(target.color.size.width),
                                   static_cast<int32_t>(target.color.size.height),
                                   static_cast<int32_t>(level),
                                   hundredths(fov.tanLeft),
                                   hundredths(fov.tanRight),
                                   hundredths(fov.tanDown),
                                   hundredths(fov.tanUp)};
  if (key != target.densityKey) {
    release_eye_density_map(target);
    target.densityKey = key;
    if (!target.foveatedView) {
      const wgpu::TextureViewDescriptor descriptor{
          .label = eyeIndex == 0 ? "Foveated left eye" : "Foveated right eye",
          .usage = wgpu::TextureUsage::RenderAttachment,
      };
      target.foveatedView = target.color.texture.CreateView(&descriptor);
    }
    gfx::foveation::Map map;
    gfx::foveation::build(target.color.size.width, target.color.size.height, webgpu::fdm::texel_size(), fov, level,
                          map);
    target.densityMap = webgpu::fdm::create_map(map.width, map.height, 1, map.rg8.data());
    if (target.densityMap != 0 && !webgpu::fdm::bind(target.foveatedView, target.densityMap)) {
      webgpu::fdm::release_map(target.densityMap);
      target.densityMap = 0;
    }
    static constexpr std::array<const char*, gfx::foveation::kLevelCount> kLevelNames{"off", "low", "medium", "high"};
    if (target.densityMap != 0) {
      Log.info("{} eye foveation {}: {}x{} density map, {} pixels per texel", eyeIndex == 0 ? "Left" : "Right",
               kLevelNames[static_cast<uint32_t>(level)], map.width, map.height, webgpu::fdm::texel_size());
    } else {
      Log.warn("{} eye foveation {}: the {}x{} density map could not be created", eyeIndex == 0 ? "Left" : "Right",
               kLevelNames[static_cast<uint32_t>(level)], map.width, map.height);
    }
  }
  return target.densityMap != 0 && webgpu::fdm::map_ready(target.densityMap) ? target.foveatedView
                                                                             : wgpu::TextureView{};
}

// The foveated view of both layers under multiview, bound to a two-layer density map (one layer per eye,
// each built for that eye's field of view), or none; rebuilt as foveated_eye_view's.
wgpu::TextureView foveated_multiview_view(const AuroraStereoFrame& input) {
  auto& shared = g_multiviewEyeTargets;
  const auto level = static_cast<gfx::foveation::Level>(gfx::get_stereo_foveation());
  if (!shared.active || level == gfx::foveation::Level::Off || !webgpu::fdm::available()) {
    return {};
  }
  const auto& size = g_stereoEyeTargets[0].color.size;
  const auto hundredths = [](float value) { return static_cast<int32_t>(std::lround(value * 100.0f)); };
  std::array<gfx::foveation::EyeFov, AURORA_STEREO_EYE_COUNT> fovs{};
  std::array<int32_t, 11> key{static_cast<int32_t>(size.width), static_cast<int32_t>(size.height),
                              static_cast<int32_t>(level)};
  for (uint32_t eye = 0; eye < AURORA_STEREO_EYE_COUNT; ++eye) {
    fovs[eye] = gfx::foveation::fov_from_projection(input.eyes[eye].projection);
    key[3 + eye * 4 + 0] = hundredths(fovs[eye].tanLeft);
    key[3 + eye * 4 + 1] = hundredths(fovs[eye].tanRight);
    key[3 + eye * 4 + 2] = hundredths(fovs[eye].tanDown);
    key[3 + eye * 4 + 3] = hundredths(fovs[eye].tanUp);
  }
  if (key != shared.densityKey) {
    if (shared.densityMap != 0) {
      webgpu::fdm::release_map(shared.densityMap);
      shared.densityMap = 0;
    }
    shared.densityKey = key;
    if (!shared.foveatedView) {
      const wgpu::TextureViewDescriptor descriptor{
          .label = "Foveated eyes (multiview)",
          .dimension = wgpu::TextureViewDimension::e2DArray,
          .arrayLayerCount = AURORA_STEREO_EYE_COUNT,
          .usage = wgpu::TextureUsage::RenderAttachment,
      };
      shared.foveatedView = shared.color.CreateView(&descriptor);
    }
    std::array<gfx::foveation::Map, AURORA_STEREO_EYE_COUNT> maps;
    std::vector<uint8_t> layers;
    for (uint32_t eye = 0; eye < AURORA_STEREO_EYE_COUNT; ++eye) {
      gfx::foveation::build(size.width, size.height, webgpu::fdm::texel_size(), fovs[eye], level, maps[eye]);
      layers.insert(layers.end(), maps[eye].rg8.begin(), maps[eye].rg8.end());
    }
    if (maps[0].width == maps[1].width && maps[0].height == maps[1].height) {
      shared.densityMap =
          webgpu::fdm::create_map(maps[0].width, maps[0].height, AURORA_STEREO_EYE_COUNT, layers.data());
    }
    if (shared.densityMap != 0 && !webgpu::fdm::bind(shared.foveatedView, shared.densityMap)) {
      webgpu::fdm::release_map(shared.densityMap);
      shared.densityMap = 0;
    }
    static constexpr std::array<const char*, gfx::foveation::kLevelCount> kLevelNames{"off", "low", "medium", "high"};
    if (shared.densityMap != 0) {
      Log.info("Multiview eye foveation {}: {}x{} density map, two layers, {} pixels per texel",
               kLevelNames[static_cast<uint32_t>(level)], maps[0].width, maps[0].height, webgpu::fdm::texel_size());
    } else {
      Log.warn("Multiview eye foveation {}: the {}x{} two-layer density map could not be created",
               kLevelNames[static_cast<uint32_t>(level)], maps[0].width, maps[0].height);
    }
  }
  return shared.densityMap != 0 && webgpu::fdm::map_ready(shared.densityMap) ? shared.foveatedView
                                                                            : wgpu::TextureView{};
}

std::optional<AuroraStereoFrame> request_stereo_frame(uint32_t logicalFrame, uint64_t contentTag) noexcept {
  StereoProviderRegistration registration;
  {
    std::lock_guard lock(g_stereoRegistrationMutex);
    registration = g_stereoProvider;
  }
  if (registration.callback == nullptr) {
    return std::nullopt;
  }

  AuroraStereoFrame frame{};
  bool provided = false;
  try {
    provided = registration.callback(logicalFrame, &frame, registration.userdata);
  } catch (...) {
    Log.error("Stereo frame provider threw an exception; rendering frame {} in mono", logicalFrame);
    return std::nullopt;
  }
  if (!provided) {
    return std::nullopt;
  }
  if (frame.mode != AURORA_STEREO_FRAME_IMMERSIVE_REPLAY && frame.mode != AURORA_STEREO_FRAME_VIRTUAL_SCREEN) {
    Log.warn("Stereo frame {} has invalid mode {}; rendering in mono", logicalFrame, static_cast<uint32_t>(frame.mode));
    return std::nullopt;
  }
  // A virtual-screen packet only copies the completed mono image and remains
  // a safe fallback across a transition. Immersive replay changes the GX
  // transforms, so it requires the exact tag latched for this sealed content.
  if (frame.mode == AURORA_STEREO_FRAME_IMMERSIVE_REPLAY &&
      (contentTag == AURORA_STEREO_CONTENT_TAG_UNKNOWN || frame.contentTag != contentTag)) {
    Log.debug("Stereo frame {} content tag does not match its sealed frame; rendering in mono", logicalFrame);
    return std::nullopt;
  }

  const auto finite = [](const float* values, size_t count) {
    // aurora_core is built with -ffast-math, so std::isfinite may be folded to
    // true. Inspecting the IEEE-754 exponent keeps the provider boundary safe
    // under the target's real release flags.
    return std::all_of(values, values + count, [](const float& value) {
      uint32_t bits = 0;
      std::memcpy(&bits, &value, sizeof(bits));
      return (bits & 0x7f800000u) != 0x7f800000u;
    });
  };
  for (uint32_t eye = 0; eye < AURORA_STEREO_EYE_COUNT; ++eye) {
    const auto& input = frame.eyes[eye];
    const bool transformsValid = frame.mode == AURORA_STEREO_FRAME_VIRTUAL_SCREEN ||
                                 (finite(input.projection, 16) && finite(input.viewFromCenter, 12));
    if (input.width == 0 || input.height == 0 || !transformsValid) {
      Log.warn("Stereo frame {} has invalid eye {} dimensions or transforms; rendering in mono", logicalFrame, eye);
      return std::nullopt;
    }
  }
  // The cockpit overlay is optional: a bad one is dropped, never the frame.
  if (frame.cockpit.active) {
    // A hand's tracked joints are optional too: non-finite ones only put that
    // hand back on its grip.
    for (auto& hand : frame.cockpit.hands) {
      if (hand.jointsValid && !(finite(&hand.seatFromJoint[0][0], AURORA_VR_HAND_JOINT_COUNT * 12) &&
                                finite(hand.jointRadii, AURORA_VR_HAND_JOINT_COUNT))) {
        hand.jointsValid = false;
        static bool jointRejectionLogged = false;
        if (!jointRejectionLogged) {
          jointRejectionLogged = true;
          Log.warn("Stereo frame {} carries non-finite VR hand joints; drawing that hand at its grip",
                   logicalFrame);
        }
      }
    }
    const auto& cockpit = frame.cockpit;
    bool valid = finite(&cockpit.wheelAngle, 1) && finite(&cockpit.handlebarRadius, 1) &&
                 finite(&cockpit.unitsPerMeter, 1) && cockpit.unitsPerMeter > 0.f &&
                 finite(cockpit.seatFromHandlebar, 12);
    for (uint32_t eye = 0; eye < AURORA_STEREO_EYE_COUNT; ++eye) {
      valid = valid && finite(cockpit.eyeFromSeat[eye], 12);
    }
    for (const auto& hand : cockpit.hands) {
      valid = valid && finite(&hand.squeeze, 1) && finite(hand.seatFromGrip, 12);
    }
    if (!valid) {
      static bool cockpitRejectionLogged = false;
      if (!cockpitRejectionLogged) {
        cockpitRejectionLogged = true;
        Log.warn("Stereo frame {} carries a non-finite VR cockpit; drawing it without the cockpit", logicalFrame);
      }
      frame.cockpit = {};
    }
  }
  return frame;
}

gfx::StereoReplayFrame make_stereo_replay_frame(const AuroraStereoFrame& input, const StereoSceneAnchor& sceneAnchor) {
  Mat3x4<float> anchorFromScene;
  std::memcpy(&anchorFromScene, sceneAnchor.anchorFromScene.data(), sizeof(anchorFromScene));
  gfx::StereoReplayFrame replay{};
  replay.cockpit = input.cockpit;
  replay.cockpitItem = sceneAnchor.cockpitItem;
  // The hands the character body drew in this sealed frame, not in whichever
  // guest frame is current when the packet was built.
  for (uint32_t side = 0; side < 2; ++side) {
    replay.cockpit.hands[side].characterHand = ((sceneAnchor.cockpitItem.characterHands >> side) & 1u) != 0;
  }
  replay.window = input.mode == AURORA_STEREO_FRAME_IMMERSIVE_REPLAY && input.window;
  // The sealed guest frame owns its scale. The packet may have been sampled
  // just before a change of scale (a character swap, a lightning strike), so
  // only its head/IPD translation is rescaled to the frame's.
  const float frameUnits = sceneAnchor.active && sceneAnchor.unitsPerMeter > 0.f ? sceneAnchor.unitsPerMeter
                                                                                  : input.cockpit.unitsPerMeter;
  const float unitRatio = input.cockpit.unitsPerMeter > 0.f && frameUnits > 0.f
                              ? frameUnits / input.cockpit.unitsPerMeter
                              : 1.f;
  replay.cockpit.unitsPerMeter = frameUnits;
  // Both eyes in one pass over two-layer targets when the device, the host and the eyes allow it.
  replay.multiview =
      gfx::stereo_multiview::usable(input.eyes[0].width, input.eyes[0].height, input.eyes[1].width,
                                    input.eyes[1].height, webgpu::g_graphicsConfig.msaaSamples);
  if (replay.multiview) {
    ensure_multiview_eye_targets(input.eyes[0].width, input.eyes[0].height);
    replay.multiviewColorView = g_multiviewEyeTargets.colorView;
    replay.multiviewDepthView = g_multiviewEyeTargets.depthView;
    if (input.mode == AURORA_STEREO_FRAME_IMMERSIVE_REPLAY && !input.window) {
      replay.multiviewFoveatedColorView = foveated_multiview_view(input);
    }
  }
  for (uint32_t eye = 0; eye < AURORA_STEREO_EYE_COUNT; ++eye) {
    if (!replay.multiview) {
      ensure_stereo_eye_target(eye, input.eyes[eye].width, input.eyes[eye].height);
    }
    const auto& owned = g_stereoEyeTargets[eye];
    const auto& output = owned.output();
    auto& view = replay.eyes[eye];
    view.target = {
        .colorView = owned.color.view,
        .resolveView = owned.resolvedColor.view,
        .depthView = owned.depth.view,
        .copySourceTexture = output.texture,
        .copySourceView = output.view,
        .copySourceDepthView = owned.depth.view,
        .size = owned.color.size,
        .msaaSamples = webgpu::g_graphicsConfig.msaaSamples,
        .depthFormat = owned.depth.format,
    };
    // Not the immersive window's eyes: the host may aim them through the window, whose field of
    // view then changes with every head movement and would rebuild the density map each frame.
    if (!replay.multiview && input.mode == AURORA_STEREO_FRAME_IMMERSIVE_REPLAY && !input.window) {
      view.target.foveatedColorView = foveated_eye_view(eye, input.eyes[eye]);
      attach_eye_rate_map(eye, input.frameToken, view.target);
    }
    std::memcpy(&view.projection, input.eyes[eye].projection, sizeof(view.projection));
    std::memcpy(&view.viewFromCenter, input.eyes[eye].viewFromCenter, sizeof(view.viewFromCenter));
    if (unitRatio != 1.f) {
      view.viewFromCenter.m0[3] *= unitRatio;
      view.viewFromCenter.m1[3] *= unitRatio;
      view.viewFromCenter.m2[3] *= unitRatio;
    }
    // World draws already carry the recorded camera, so they need the anchor
    // folded in; the virtual screen is authored in the anchored camera's space
    // and keeps viewFromCenter.
    view.viewFromScene = sceneAnchor.active
                             ? gfx::stereo_replay::compose_affine(view.viewFromCenter, anchorFromScene)
                             : view.viewFromCenter;
    // A mirror-mode draw takes the same route from the mirrored eye delta, so the
    // reflection its projection carries is taken in the anchored camera's space.
    const auto mirroredFromCenter = gfx::stereo_replay::mirror_view_delta_x(view.viewFromCenter);
    view.viewFromSceneMirrored = sceneAnchor.active
                                     ? gfx::stereo_replay::compose_affine(mirroredFromCenter, anchorFromScene)
                                     : mirroredFromCenter;
  }
  return replay;
}

// The view an immersive eye was drawn through, which the overlays then go into: the rate-mapped one
// (attach_eye_rate_map), whose passes draw in the map's logical screen, or the eye's output.
const wgpu::TextureView& drawn_eye_view(const gfx::StereoReplayFrame& replay, uint32_t eye) {
  const auto& target = replay.eyes[eye].target;
  return target.rateMap ? target.colorView : g_stereoEyeTargets[eye].output().view;
}

void encode_virtual_screen_eye(wgpu::CommandEncoder& encoder, const webgpu::PresentSource& source, uint32_t eyeIndex) {
  const auto& output = g_stereoEyeTargets[eyeIndex].output();
  const std::array attachments{
      wgpu::RenderPassColorAttachment{
          .view = output.view,
          .loadOp = wgpu::LoadOp::Clear,
          .storeOp = wgpu::StoreOp::Store,
          .clearValue = {.r = 0.0, .g = 0.0, .b = 0.0, .a = 1.0},
      },
  };
  const wgpu::RenderPassDescriptor descriptor{
      .label = eyeIndex == 0 ? "Virtual screen left eye" : "Virtual screen right eye",
      .colorAttachmentCount = attachments.size(),
      .colorAttachments = attachments.data(),
      .timestampWrites = gfx::gpu_timing_pass(gfx::GpuTimingCategory::VirtualScreen),
  };
  {
    const auto pass = encoder.BeginRenderPass(&descriptor);
    if (source.bindGroup && source.size.width != 0 && source.size.height != 0) {
      const auto viewport = webgpu::calculate_present_viewport(output.size.width, output.size.height, source.size.width,
                                                               source.size.height);
      pass.SetPipeline(webgpu::g_CopyPipeline);
      pass.SetBindGroup(0, source.bindGroup, 0, nullptr);
      pass.SetViewport(viewport.left, viewport.top, viewport.width, viewport.height, viewport.znear, viewport.zfar);
      pass.Draw(3);
    }
    pass.End();
  }
}

struct PendingStereoSink {
  stereo::SinkFrame frame;
  stereo::SubmitCallback submitted = nullptr;
  void* userdata = nullptr;
};

// `replay` is the immersive replay the eyes were just drawn from, if any: it says which were drawn
// through a rate map.
std::optional<PendingStereoSink> run_stereo_sink(wgpu::CommandEncoder& encoder, uint64_t frameToken,
                                                 uint32_t logicalFrame, AuroraStereoFrameMode mode,
                                                 const gfx::StereoReplayFrame* replay) noexcept {
  StereoSinkRegistration registration;
  {
    std::lock_guard lock(g_stereoRegistrationMutex);
    registration = g_stereoSink;
  }
  if (registration.callback == nullptr) {
    return std::nullopt;
  }

  stereo::SinkFrame frame{
      .frameToken = frameToken,
      .logicalFrame = logicalFrame,
      .mode = mode,
  };
  for (uint32_t eye = 0; eye < AURORA_STEREO_EYE_COUNT; ++eye) {
    const auto& output = g_stereoEyeTargets[eye].output();
    frame.eyes[eye] = {
        .texture = &output.texture,
        .view = &output.view,
        .size = output.size,
        .format = output.format,
        .layer = g_multiviewEyeTargets.active ? eye : 0u,
        .rateMapped = mode == AURORA_STEREO_FRAME_IMMERSIVE_REPLAY && replay != nullptr &&
                      static_cast<bool>(replay->eyes[eye].target.rateMap),
    };
  }
  if (!registration.callback(encoder, frame, registration.userdata)) {
    return std::nullopt;
  }
  return PendingStereoSink{
      .frame = frame,
      .submitted = registration.submitted,
      .userdata = registration.userdata,
  };
}

void request_surface_reconfigure() noexcept { g_surfaceReconfigurePending.store(true, std::memory_order_release); }

void request_surface_recreate() noexcept {
  g_surfaceRecreatePending.store(true, std::memory_order_release);
  g_surfaceReconfigurePending.store(true, std::memory_order_release);
}

struct PendingFrameCapture {
  wgpu::Buffer buffer;
  uint32_t width = 0;
  uint32_t height = 0;
  uint32_t bytesPerRow = 0;
  uint64_t bufferSize = 0;
  bool bgra = false;
  std::string path;
};

std::optional<PendingFrameCapture> encode_frame_capture(const wgpu::CommandEncoder& encoder,
                                                        const webgpu::PresentSource& source, bool sourceComplete) {
  const uint32_t requestedFrame = g_captureFrame.load(std::memory_order_acquire);
  const uint32_t currentFrame = gfx::current_frame();
  // A request stored after this frame's native render was cut short would read an older display
  // copy: leave it pending, and the next frame reports it missed.
  if (requestedFrame == UINT32_MAX || currentFrame < requestedFrame || !sourceComplete)
    return std::nullopt;
  g_captureFrame.store(UINT32_MAX, std::memory_order_release);
  if (currentFrame != requestedFrame) {
    Log.error("Missed requested frame capture {} (current frame {})", requestedFrame, currentFrame);
    return std::nullopt;
  }
  if (!source.texture || source.size.width == 0 || source.size.height == 0) {
    Log.error("Frame {} capture has no present-source texture", currentFrame);
    return std::nullopt;
  }
  const bool bgra =
      source.format == wgpu::TextureFormat::BGRA8Unorm || source.format == wgpu::TextureFormat::BGRA8UnormSrgb;
  const bool rgba =
      source.format == wgpu::TextureFormat::RGBA8Unorm || source.format == wgpu::TextureFormat::RGBA8UnormSrgb;
  if (!bgra && !rgba) {
    Log.error("Frame {} capture does not support texture format {}", currentFrame,
              magic_enum::enum_name(source.format));
    return std::nullopt;
  }
  const uint32_t bytesPerRow = align_to(source.size.width * 4, 256);
  const uint64_t bufferSize = static_cast<uint64_t>(bytesPerRow) * source.size.height;
  const wgpu::BufferDescriptor descriptor{
      .label = "Visual validation frame capture",
      .usage = wgpu::BufferUsage::CopyDst | wgpu::BufferUsage::MapRead,
      .size = bufferSize,
  };
  auto buffer = g_device.CreateBuffer(&descriptor);
  const wgpu::TexelCopyTextureInfo sourceInfo{
      .texture = source.texture,
      .mipLevel = 0,
      .origin = {0, 0, 0},
      .aspect = wgpu::TextureAspect::All,
  };
  const wgpu::TexelCopyBufferInfo destinationInfo{
      .layout = {.offset = 0, .bytesPerRow = bytesPerRow, .rowsPerImage = source.size.height},
      .buffer = buffer,
  };
  encoder.CopyTextureToBuffer(&sourceInfo, &destinationInfo, &source.size);
  return PendingFrameCapture{
      .buffer = std::move(buffer),
      .width = source.size.width,
      .height = source.size.height,
      .bytesPerRow = bytesPerRow,
      .bufferSize = bufferSize,
      .bgra = bgra,
      .path = g_captureOutputPath,
  };
}

void complete_frame_capture(PendingFrameCapture& capture) {
  wgpu::MapAsyncStatus mapStatus = wgpu::MapAsyncStatus::CallbackCancelled;
  wgpu::StringView mapMessage{};
  const auto future =
      capture.buffer.MapAsync(wgpu::MapMode::Read, 0, capture.bufferSize, wgpu::CallbackMode::WaitAnyOnly,
                              [&mapStatus, &mapMessage](wgpu::MapAsyncStatus status, wgpu::StringView message) {
                                mapStatus = status;
                                mapMessage = message;
                              });
  const auto waitStatus = g_instance.WaitAny(future, 5000000000);
  if (waitStatus != wgpu::WaitStatus::Success || mapStatus != wgpu::MapAsyncStatus::Success) {
    Log.error("Frame capture readback failed wait={} map={} message={}", magic_enum::enum_name(waitStatus),
              magic_enum::enum_name(mapStatus), mapMessage);
    return;
  }
  const auto* pixels = static_cast<const uint8_t*>(capture.buffer.GetConstMappedRange(0, capture.bufferSize));
  if (write_bmp(capture.path.c_str(), pixels, capture.width, capture.height, capture.bytesPerRow, capture.bgra)) {
    Log.info("Captured rendered frame to '{}' ({}x{})", capture.path, capture.width, capture.height);
  } else {
    Log.error("Failed to write rendered frame capture to '{}'", capture.path);
  }
  capture.buffer.Unmap();
}
#endif

// AuroraBackend is an anonymous C typedef enum, which magic_enum cannot
// reflect under this toolchain -- name it by hand for diagnostics.
constexpr const char* backend_name(AuroraBackend backend) noexcept {
  switch (backend) {
  case BACKEND_AUTO:
    return "Auto";
  case BACKEND_D3D11:
    return "D3D11";
  case BACKEND_D3D12:
    return "D3D12";
  case BACKEND_METAL:
    return "Metal";
  case BACKEND_VULKAN:
    return "Vulkan";
  case BACKEND_OPENGL:
    return "OpenGL";
  case BACKEND_OPENGLES:
    return "OpenGLES";
  case BACKEND_WEBGPU:
    return "WebGPU";
  case BACKEND_NULL:
    return "Null";
  }
  return "Unknown";
}

#ifdef AURORA_ENABLE_GX
constexpr std::array PreferredBackendOrder{
#ifdef ENABLE_BACKEND_WEBGPU
    BACKEND_WEBGPU,
#endif
#ifdef DAWN_ENABLE_BACKEND_D3D12
    BACKEND_D3D12,
#endif
#if defined(_WIN32) && defined(DAWN_ENABLE_BACKEND_D3D11)
    BACKEND_D3D11,
#endif
#ifdef DAWN_ENABLE_BACKEND_METAL
    BACKEND_METAL,
#endif
#ifdef DAWN_ENABLE_BACKEND_VULKAN
    BACKEND_VULKAN,
#endif
#if !defined(_WIN32) && defined(DAWN_ENABLE_BACKEND_D3D11)
    BACKEND_D3D11,
#endif
// #ifdef DAWN_ENABLE_BACKEND_DESKTOP_GL
//     BACKEND_OPENGL,
// #endif
// #ifdef DAWN_ENABLE_BACKEND_OPENGLES
//     BACKEND_OPENGLES,
// #endif
#ifdef DAWN_ENABLE_BACKEND_NULL
    BACKEND_NULL,
#endif
};
#else
constexpr std::array<AuroraBackend, 0> PreferredBackendOrder{};
#endif

bool g_initialFrame = false;

AuroraInfo initialize(int argc, char* argv[], const AuroraConfig& config) noexcept {
  g_config = config;
  Log.info("Aurora initializing");
  log_system_information();
  if (g_config.appName == nullptr) {
    g_config.appName = "Aurora";
  } else {
    g_config.appName = strdup(g_config.appName);
  }
  if (g_config.userPath == nullptr) {
    g_config.userPath = SDL_GetPrefPath(nullptr, g_config.appName);
  } else {
    g_config.userPath = strdup(g_config.userPath);
  }
  if (g_config.cachePath == nullptr) {
    g_config.cachePath = SDL_GetPrefPath(nullptr, g_config.appName);
  } else {
    g_config.cachePath = strdup(g_config.cachePath);
  }
  if (g_config.resourcesPath == nullptr) {
    g_config.resourcesPath = SDL_GetBasePath();
  } else {
    g_config.resourcesPath = strdup(g_config.resourcesPath);
  }
  if (g_config.pipelineCachePath == nullptr) {
    g_config.pipelineCachePath = g_config.cachePath;
  } else {
    g_config.pipelineCachePath = strdup(g_config.pipelineCachePath);
  }
  if (g_config.msaa == 0) {
    g_config.msaa = 1;
  }
  if (g_config.maxTextureAnisotropy == 0) {
    g_config.maxTextureAnisotropy = 16;
  }
  ASSERT(window::initialize(), "Error initializing window");

  g_sdlCustomEventsStart = SDL_RegisterEvents(2);
  ASSERT(g_sdlCustomEventsStart, "Failed to allocate user events: {}", SDL_GetError());
  ASSERT(window::initialize_event_watch(), "Error initializing SDL event watch");

#ifdef AURORA_ENABLE_GX
  /* Attempt to create a window using the calling application's desired backend */
  const AuroraBackend requestedBackend = config.desiredBackend;
  AuroraBackend selectedBackend = requestedBackend;
  bool windowCreated = false;
  std::string firstGraphicsError;
  const auto rememberGraphicsError = [&] {
    if (firstGraphicsError.empty() && SDL_GetError()[0] != '\0') {
      firstGraphicsError = SDL_GetError();
    }
  };
  if (selectedBackend != BACKEND_AUTO) {
    Log.info("Requested graphics backend: {}", backend_name(selectedBackend));
    if (window::create_window(selectedBackend)) {
      if (webgpu::initialize(selectedBackend)) {
        windowCreated = true;
      } else {
        rememberGraphicsError();
        window::destroy_window();
      }
    } else {
      rememberGraphicsError();
      Log.error("Failed to create a window for backend {}: {}", backend_name(selectedBackend), SDL_GetError());
    }
    if (!windowCreated) {
      /* An explicitly requested backend that cannot be brought up falls back to the BACKEND_AUTO
       * search instead of aborting, and the substitution is always reported. */
      Log.error(
          "Requested graphics backend {} is unavailable on this system; "
          "falling back to automatic selection",
          backend_name(requestedBackend));
    }
  }

  if (!windowCreated) {
    for (const auto backendType : PreferredBackendOrder) {
      selectedBackend = backendType;
      if (!window::create_window(selectedBackend)) {
        rememberGraphicsError();
        continue;
      }
      if (webgpu::initialize(selectedBackend)) {
        windowCreated = true;
        break;
      } else {
        rememberGraphicsError();
        window::destroy_window();
      }
    }
  }

  if (!windowCreated) {
    if (firstGraphicsError.empty()) firstGraphicsError = "No supported graphics backend is available";
    SDL_SetError("%s", firstGraphicsError.c_str());
    Log.error("Graphics initialization failed: {}", firstGraphicsError);
    return {
        .initializationStatus = AURORA_INITIALIZATION_GRAPHICS_UNAVAILABLE,
        .initializationError = SDL_GetError(),
    };
  }
  if (requestedBackend != BACKEND_AUTO && selectedBackend != requestedBackend) {
    Log.error(
        "Graphics backend fallback in effect: video.graphics_api requested {}, "
        "running on {}",
        backend_name(requestedBackend), backend_name(selectedBackend));
  }

  // Initialize SDL_Renderer for ImGui when we can't use a Dawn backend
  if (webgpu::g_backendType == wgpu::BackendType::Null) {
    ASSERT(window::create_renderer(), "Failed to initialize SDL renderer: {}", SDL_GetError());
  }
#else
  AuroraBackend selectedBackend = BACKEND_NULL;
  ASSERT(window::create_window(BACKEND_NULL), "Error creating window: {}", SDL_GetError());
  ASSERT(window::create_renderer(), "Failed to initialize SDL renderer: {}", SDL_GetError());
#endif

  if (!g_config.startHidden) {
    window::show_window();
  }

#ifdef AURORA_ENABLE_GX
  gfx::initialize();

  g_metalfxSupported.store(webgpu::metalfx::supported(g_device, webgpu::g_backendType));
  g_metalfxStatus.store(AURORA_METALFX_DISABLED);

  imgui::create_context();
#endif
  const auto size = window::get_window_size();
  Log.info("Using framebuffer size {}x{} scale {}", size.fb_width, size.fb_height, size.scale);
#ifdef AURORA_ENABLE_GX
  if (g_config.imGuiInitCallback != nullptr) {
    g_config.imGuiInitCallback(&size);
  }
  imgui::initialize();
#endif

  g_initialFrame = true;
  g_config.desiredBackend = selectedBackend;
  return {
      .backend = selectedBackend,
      .userPath = g_config.userPath,
      .cachePath = g_config.cachePath,
      .window = window::get_sdl_window(),
      .windowSize = size,
  };
}

#ifdef AURORA_ENABLE_GX
struct AcquiredSurfaceTexture {
  wgpu::Texture texture;
  wgpu::TextureView view;
};

std::optional<AcquiredSurfaceTexture> acquire_surface_texture() noexcept {
  if (!window::is_presentable()) {
    request_surface_reconfigure();
    return std::nullopt;
  }
  if (!g_surface) {
    request_surface_reconfigure();
    return std::nullopt;
  }

  wgpu::SurfaceTexture surfaceTexture;
  g_surface.GetCurrentTexture(&surfaceTexture);
  switch (surfaceTexture.status) {
  case wgpu::SurfaceGetCurrentTextureStatus::SuccessOptimal:
    return AcquiredSurfaceTexture{
        .texture = surfaceTexture.texture,
        .view = surfaceTexture.texture.CreateView(),
    };
  case wgpu::SurfaceGetCurrentTextureStatus::SuccessSuboptimal:
    Log.info("Surface texture is suboptimal, deferring swapchain reconfiguration");
    request_surface_reconfigure();
    return AcquiredSurfaceTexture{
        .texture = surfaceTexture.texture,
        .view = surfaceTexture.texture.CreateView(),
    };
  case wgpu::SurfaceGetCurrentTextureStatus::Timeout:
    Log.warn("Surface texture acquisition timed out");
    return std::nullopt;
  case wgpu::SurfaceGetCurrentTextureStatus::Outdated:
    Log.info("Surface texture is {}, reconfiguring swapchain", magic_enum::enum_name(surfaceTexture.status));
    request_surface_reconfigure();
    return std::nullopt;
  case wgpu::SurfaceGetCurrentTextureStatus::Lost:
    Log.warn("Surface texture is {}, requesting surface recreation", magic_enum::enum_name(surfaceTexture.status));
    request_surface_recreate();
    return std::nullopt;
  case wgpu::SurfaceGetCurrentTextureStatus::Error:
    Log.warn("Surface texture is {}, deferring surface recovery", magic_enum::enum_name(surfaceTexture.status));
    request_surface_reconfigure();
    return std::nullopt;
  default:
    Log.error("Failed to get surface texture: {}", magic_enum::enum_name(surfaceTexture.status));
    return std::nullopt;
  }
}

struct PresentationImage {
  webgpu::TextureWithSampler texture;
  wgpu::BindGroup bindGroup;
};

struct PresentationJob {
  std::shared_ptr<PresentationImage> image;
  uint32_t logicalFrame = 0;
  // Absolute deadline on PresentClock stamped by the producer's schedule.
  // Default (epoch) means "present as soon as ready" (no software pacing).
  PresentClock::time_point presentAt{};
  bool interpolated = false;
  // Slot carries a copy of the native image rather than a replayed interpolation. It counts as a
  // present but not toward effectiveFramesPerSecond.
  bool duplicated = false;
  // Whole display periods the group slid forward at encode time (late group).
  uint32_t slidPeriods = 0;
  // headset_owns_display() as the group was encoded: the snapshot was cleared for the headset, or
  // holds the image the window shows. Presenting decides from the same answer, so a change of
  // display between the two never puts a cleared image in the window.
  bool headsetOwnsDisplay = false;
};

std::array<std::vector<std::shared_ptr<PresentationImage>>, gx::MaxInterpolatedFrames + 1> g_presentationImagePools;

std::shared_ptr<PresentationImage> acquire_presentation_image(size_t slot, uint32_t width, uint32_t height) {
  auto& pool = g_presentationImagePools.at(slot);
  // A use count of one means only the pool holds the image, so no job can be reading it. Idle
  // images from an older surface size are dropped here instead of leaking for the run.
  for (auto it = pool.begin(); it != pool.end();) {
    const auto& image = *it;
    if (image->texture.size.width == width && image->texture.size.height == height) {
      if (image.use_count() == 1) {
        return image;
      }
      ++it;
      continue;
    }
    if (image.use_count() == 1) {
      it = pool.erase(it);
    } else {
      ++it;
    }
  }

  auto image = std::make_shared<PresentationImage>();
  image->texture = webgpu::create_render_texture(width, height, false);
  image->bindGroup = webgpu::create_copy_bind_group(image->texture);
  pool.emplace_back(image);
  return image;
}

// A standalone headset never shows the app's Android surface while OpenXR drives the display, so presenting to it
// (and copying the mirror image the desktop would show) is pure GPU cost there. Presentation snapshots are still
// encoded: in menus the virtual-screen eyes are built from them. Desktop keeps its window mirror.
bool headset_owns_display() noexcept {
#if defined(__ANDROID__)
  // The Quest's Android surface is an image nobody sees while the headset runs.
  return stereo_frame_provider_active();
#elif defined(__APPLE__) && TARGET_OS_VISION
  // The Vision Pro shows the game in the app's window until an immersive space
  // runs the session (aurora_set_stereo_display_active), and in it again once
  // that space closes.
  return stereo_frame_provider_active() && g_stereoDisplayActive.load(std::memory_order_acquire);
#else
  return false;
#endif
}

// The app's window is the display (Apple Vision Pro, headset not presenting): the snapshot is the
// whole mono image, whatever the mirror view, as if no headset were there.
bool window_is_display(bool headsetOwnsDisplay) noexcept {
#if defined(__APPLE__) && TARGET_OS_VISION
  return !headsetOwnsDisplay;
#else
  (void)headsetOwnsDisplay;
  return false;
#endif
}

// Whether a present can reach a screen: on the Vision Pro only while the window
// hosting the layer is shown, since a layer in no window would never hand back
// its drawables.
bool display_layer_visible() noexcept {
#if defined(__APPLE__) && TARGET_OS_VISION
  return g_displayLayerVisible.load(std::memory_order_acquire);
#else
  return true;
#endif
}

// V-Sync admission, presenter only. Fifo blocks in acquire and Present() once the display's queue
// is full, and Present() runs under g_queueSubmitMutex, so presenting faster than the display would
// stall every queue submit (the frame worker's, the eyes'). Admit about one present per refresh
// period and drop the rest instead. Credit is counted in refresh periods; the cap and the admit
// threshold absorb frame jitter.
constexpr double kMaxDisplayCredit = 2.0;
constexpr double kAdmitDisplayCredit = 0.75;
double g_displayCredit = kMaxDisplayCredit;
uint64_t g_displayCreditAtNanos = 0;

uint64_t present_clock_nanos(PresentClock::time_point time) noexcept {
  return static_cast<uint64_t>(
      std::chrono::duration_cast<std::chrono::nanoseconds>(time.time_since_epoch()).count());
}

bool admit_display_present(PresentClock::time_point at) noexcept {
  const uint64_t period = window::refresh_period_nanos();
  if (period == 0) {
    return true;
  }
  const uint64_t atNanos = present_clock_nanos(at);
  if (g_displayCreditAtNanos != 0 && atNanos > g_displayCreditAtNanos) {
    g_displayCredit += static_cast<double>(atNanos - g_displayCreditAtNanos) / static_cast<double>(period);
  }
  g_displayCreditAtNanos = std::max(g_displayCreditAtNanos, atNanos);
  g_displayCredit = std::min(g_displayCredit, kMaxDisplayCredit);
  if (g_displayCredit < kAdmitDisplayCredit) {
    return false;
  }
  g_displayCredit -= 1.0;
  return true;
}

// A present that waited for a vblank means the display queue is full: hold off a full period.
void report_display_present_wait(std::chrono::nanoseconds wait) noexcept {
  const uint64_t period = window::refresh_period_nanos();
  if (period != 0 && static_cast<uint64_t>(wait.count()) > period / 2) {
    g_displayCredit = std::min(g_displayCredit, kAdmitDisplayCredit - 1.0);
  }
}

bool present_presentation_job(const PresentationJob& job) {
  ZoneScoped;
  if (job.headsetOwnsDisplay || !display_layer_visible()) {
    return false;
  }
  const auto submissionStarted = PresentClock::now();
  // Keep the threshold far above compositor and scheduling jitter. The timings below separate a
  // real surface stall from a bad deadline, and only the former needs a rebuild.
  constexpr auto kSurfaceStallThreshold = std::chrono::milliseconds(250);
  std::chrono::nanoseconds surfaceLockDuration{};
  std::chrono::nanoseconds acquireDuration{};
  std::chrono::nanoseconds encodeDuration{};
  std::chrono::nanoseconds finishDuration{};
  std::chrono::nanoseconds submitDuration{};
  std::chrono::nanoseconds scheduleWaitDuration{};
  std::chrono::nanoseconds presentDuration{};
  bool presented = false;
  if (g_surfaceReconfigurePending.load(std::memory_order_acquire) || window::native_resize_pending() ||
      !window::is_presentable()) {
    return false;
  }
  // Read once: a reconfigure only happens while the presenter is idle (begin_frame_impl).
  const bool blockingPresent = webgpu::blocking_present_mode();
  if (blockingPresent && !admit_display_present(std::max(job.presentAt, PresentClock::now()))) {
    return false;
  }
  std::chrono::nanoseconds lateBy{};
  if (job.presentAt != PresentClock::time_point{}) {
    // How expired the deadline already is at dequeue. Positive values mean the
    // slot cannot be paced and fires immediately, which is a burst symptom.
    lateBy = std::chrono::duration_cast<std::chrono::nanoseconds>(PresentClock::now() - job.presentAt);
  }
  {
    window::SurfaceLock surfaceLock;
    // Acquire, encode, submit and present are one unit against a configured swapchain, so the
    // surface lock covers all of them. The renderer mutex is deliberately not taken.
    const auto surfaceLockStarted = PresentClock::now();
    std::unique_lock surfaceOwnership(g_surfaceMutex);
    surfaceLockDuration =
        std::chrono::duration_cast<std::chrono::nanoseconds>(PresentClock::now() - surfaceLockStarted);
    // Surface contention is waiting, not encoding, so keep it out of the encode timing where a
    // reconfigure would look like GPU command recording.
    const auto workStarted = PresentClock::now();
    bool surfaceSizeChanged = window::native_resize_pending();
    if (!surfaceSizeChanged && !g_surfaceReconfigurePending.load(std::memory_order_acquire) &&
        window::is_presentable() && g_surface) {
      // native_window_size_matches compares the OS client size with the configured swapchain, which is
      // what native_fb_* reports. One window query instead of SDL's per-call ones.
      surfaceSizeChanged = !window::native_window_size_matches(webgpu::g_graphicsConfig.surfaceConfiguration.width,
                                                               webgpu::g_graphicsConfig.surfaceConfiguration.height);
    }
    if (!surfaceSizeChanged && window::is_presentable()) {
      const auto acquireStarted = PresentClock::now();
      auto acquired = acquire_surface_texture();
      acquireDuration = std::chrono::duration_cast<std::chrono::nanoseconds>(PresentClock::now() - acquireStarted);
      if (acquired) {
        const wgpu::CommandEncoderDescriptor encoderDescriptor{
            .label = "Presentation encoder",
        };
        const auto encoder = g_device.CreateCommandEncoder(&encoderDescriptor);
        const std::array attachments{
            wgpu::RenderPassColorAttachment{
                .view = acquired->view,
                .loadOp = wgpu::LoadOp::Clear,
                .storeOp = wgpu::StoreOp::Store,
            },
        };
        const wgpu::RenderPassDescriptor renderPassDescriptor{
            .label = "Presentation copy pass",
            .colorAttachmentCount = attachments.size(),
            .colorAttachments = attachments.data(),
            .timestampWrites = gfx::gpu_timing_pass(gfx::GpuTimingCategory::Present),
        };
        const auto pass = encoder.BeginRenderPass(&renderPassDescriptor);
        pass.SetPipeline(webgpu::g_CopyPipeline);
        pass.SetBindGroup(0, job.image->bindGroup, 0, nullptr);
        pass.SetViewport(0.f, 0.f, static_cast<float>(webgpu::g_graphicsConfig.surfaceConfiguration.width),
                         static_cast<float>(webgpu::g_graphicsConfig.surfaceConfiguration.height), 0.f, 1.f);
        pass.Draw(3);
        pass.End();
        const auto encodeFinished = PresentClock::now();
        encodeDuration =
            std::chrono::duration_cast<std::chrono::nanoseconds>(encodeFinished - workStarted - acquireDuration);
        const wgpu::CommandBufferDescriptor cmdBufDescriptor{
            .label = "Presentation command buffer",
        };
        const auto finishStarted = PresentClock::now();
        const auto buffer = encoder.Finish(&cmdBufDescriptor);
        finishDuration = std::chrono::duration_cast<std::chrono::nanoseconds>(PresentClock::now() - finishStarted);
        const auto submitStarted = PresentClock::now();
        {
          std::lock_guard submitLock(g_queueSubmitMutex);
          g_queue.Submit(1, &buffer);
        }
        submitDuration = std::chrono::duration_cast<std::chrono::nanoseconds>(PresentClock::now() - submitStarted);
        // Pace the Present() call itself, not the whole unit, so acquire/encode/submit variance stays out
        // of the cadence. Holding the image across the wait is safe while the surface lock is held.
        if (job.presentAt != PresentClock::time_point{}) {
          const auto scheduleWaitStarted = PresentClock::now();
          wait_until_precise(job.presentAt);
          scheduleWaitDuration =
              std::chrono::duration_cast<std::chrono::nanoseconds>(PresentClock::now() - scheduleWaitStarted);
        }
        // A native resize can arrive after acquisition, so drop the obsolete image and let the render
        // worker reconfigure at its ordered frame boundary.
        if (!g_surfaceReconfigurePending.load(std::memory_order_acquire) && !window::native_resize_pending() &&
            window::is_presentable() &&
            window::native_window_size_matches(webgpu::g_graphicsConfig.surfaceConfiguration.width,
                                               webgpu::g_graphicsConfig.surfaceConfiguration.height)) {
          const auto presentStarted = PresentClock::now();
          wgpu::Status presentStatus;
          {
            std::lock_guard submitLock(g_queueSubmitMutex);
            presentStatus = g_surface.Present();
          }
          presentDuration = std::chrono::duration_cast<std::chrono::nanoseconds>(PresentClock::now() - presentStarted);
          if (presentStatus == wgpu::Status::Success) {
            presented = true;
            record_successful_present(
                job.interpolated, job.logicalFrame, acquireDuration, encodeDuration, finishDuration, submitDuration,
                presentDuration,
                std::chrono::duration_cast<std::chrono::nanoseconds>(PresentClock::now() - submissionStarted),
                job.duplicated, job.slidPeriods, lateBy);
          } else {
            Log.warn("Surface present failed: {}", static_cast<int>(presentStatus));
            request_surface_reconfigure();
          }
        }
        acquired.reset();
      }
    }
  }
  if (blockingPresent) {
    report_display_present_wait(acquireDuration + presentDuration);
  }
  const auto totalDuration =
      std::chrono::duration_cast<std::chrono::nanoseconds>(PresentClock::now() - submissionStarted);
  constexpr int kStallRebuildThreshold = 3;
  constexpr auto kStallRebuildCooldown = std::chrono::seconds(5);
  static int s_consecutiveStalledPresents = 0;
  static PresentClock::time_point s_lastStallRebuild{};
  if (totalDuration >= kSurfaceStallThreshold) {
    const auto surfaceWorkDuration =
        acquireDuration + encodeDuration + finishDuration + submitDuration + presentDuration;
    const bool surfaceStalled = surfaceWorkDuration >= kSurfaceStallThreshold;
    bool rebuildRequested = false;
    if (surfaceStalled) {
      ++s_consecutiveStalledPresents;
      const auto now = PresentClock::now();
      if (s_consecutiveStalledPresents >= kStallRebuildThreshold &&
          (s_lastStallRebuild == PresentClock::time_point{} || now - s_lastStallRebuild >= kStallRebuildCooldown)) {
        s_lastStallRebuild = now;
        s_consecutiveStalledPresents = 0;
        rebuildRequested = true;
      }
    } else {
      s_consecutiveStalledPresents = 0;
    }
    Log.warn(
        "Presentation job took {:.1f} ms (surface lock {:.1f}, acquire {:.1f}, encode {:.1f}, "
        "finish {:.1f}, submit {:.1f}, schedule wait {:.1f}, present {:.1f}){}",
        std::chrono::duration<double, std::milli>(totalDuration).count(),
        std::chrono::duration<double, std::milli>(surfaceLockDuration).count(),
        std::chrono::duration<double, std::milli>(acquireDuration).count(),
        std::chrono::duration<double, std::milli>(encodeDuration).count(),
        std::chrono::duration<double, std::milli>(finishDuration).count(),
        std::chrono::duration<double, std::milli>(submitDuration).count(),
        std::chrono::duration<double, std::milli>(scheduleWaitDuration).count(),
        std::chrono::duration<double, std::milli>(presentDuration).count(),
        rebuildRequested ? "; rebuilding the surface" : "");
    if (rebuildRequested) {
      request_surface_reconfigure();
    }
  } else {
    s_consecutiveStalledPresents = 0;
  }
  return presented;
}

struct PresenterState {
  std::mutex mutex;
  std::condition_variable cv;
  std::thread thread;
  std::deque<PresentationJob> jobs;
  bool started = false;
  bool stop = false;
  bool presenting = false;
};

PresenterState g_presenter;
std::atomic<bool> g_presenterStarted{false};

void presenter_main() noexcept {
  if (!SDL_SetCurrentThreadPriority(SDL_THREAD_PRIORITY_HIGH)) {
    Log.warn("Could not raise the asynchronous presenter thread priority: {}", SDL_GetError());
  }
  for (;;) {
    PresentationJob job;
    {
      std::unique_lock lock(g_presenter.mutex);
      g_presenter.cv.wait(lock, [] { return g_presenter.stop || !g_presenter.jobs.empty(); });
      if (g_presenter.stop && g_presenter.jobs.empty()) {
        break;
      }
      job = std::move(g_presenter.jobs.front());
      g_presenter.jobs.pop_front();
      g_presenter.presenting = true;
    }
    g_presenter.cv.notify_all();

    present_presentation_job(job);

    {
      std::lock_guard lock(g_presenter.mutex);
      g_presenter.presenting = false;
    }
    g_presenter.cv.notify_all();
  }
}

void ensure_presenter_started() {
  std::lock_guard lock(g_presenter.mutex);
  if (g_presenter.started) {
    return;
  }
  g_presenter.stop = false;
  g_presenter.presenting = false;
  g_presenter.thread = std::thread(presenter_main);
  g_presenter.started = true;
  g_presenterStarted.store(true, std::memory_order_release);
  Log.info("Enabled bounded asynchronous presentation worker");
}

void wait_for_presenter_idle() noexcept {
  if (!g_presenterStarted.load(std::memory_order_acquire)) {
    return;
  }
  std::unique_lock lock(g_presenter.mutex);
  g_presenter.cv.wait(lock, [] { return g_presenter.jobs.empty() && !g_presenter.presenting; });
}

void enqueue_presentations(std::vector<PresentationJob>&& jobs) {
  ensure_presenter_started();
  // Scale the bound with the group being handed over: a 240 Hz frame enqueues four jobs at once,
  // and a bound sized for two groups blocked the frame worker on a draining one.
  const size_t maximumQueuedJobs =
      (std::max)(static_cast<size_t>(2 * (gx::MaxInterpolatedFrames + 1)), 3 * jobs.size());
  std::unique_lock lock(g_presenter.mutex);
  if (g_presenter.stop) {
    return;
  }
  if (g_presenter.jobs.size() + jobs.size() > maximumQueuedJobs) {
    // Presentation is a real-time stream, not a lossless queue: waiting for room couples the guest
    // and audio clocks to a blocked Present(). Keep the newest group and drop obsolete images.
    const size_t dropped = g_presenter.jobs.size();
    g_presenter.jobs.clear();
    if (dropped != 0) {
      // A stuck Present can keep replacement mode active for a while.  Aggregate
      // the warning instead of turning a driver stall into a log flood.
      static size_t droppedSinceWarning = 0;
      static PresentClock::time_point lastWarning{};
      droppedSinceWarning += dropped;
      const auto now = PresentClock::now();
      if (lastWarning == PresentClock::time_point{} || now - lastWarning >= std::chrono::seconds(1)) {
        Log.warn("Presenter fell behind; dropped {} stale presentation jobs", droppedSinceWarning);
        droppedSinceWarning = 0;
        lastWarning = now;
      }
    }
  }
  for (auto& job : jobs) {
    g_presenter.jobs.emplace_back(std::move(job));
  }
  lock.unlock();
  g_presenter.cv.notify_all();
}

void stop_presenter() noexcept {
  if (!g_presenterStarted.load(std::memory_order_acquire)) {
    return;
  }
  {
    std::lock_guard lock(g_presenter.mutex);
    g_presenter.stop = true;
  }
  g_presenter.cv.notify_all();
  if (g_presenter.thread.joinable()) {
    g_presenter.thread.join();
  }
  {
    std::lock_guard lock(g_presenter.mutex);
    g_presenter.jobs.clear();
    g_presenter.started = false;
    g_presenter.presenting = false;
  }
  g_presenterStarted.store(false, std::memory_order_release);
}

// What a presentation slot draws under the image. Mono is the ordinary desktop
// view; the rest mirror the headset and are only ever chosen while a stereo
// provider is feeding one. ImGui is drawn over all of them alike, so the
// settings menu stays reachable even under Black.
using stereo::MirrorPlan;

// Places one eye inside `bounds`, keeping the eye's own aspect ratio rather
// than the game's presented one: an eye is already the shape the headset asked
// for, so letterboxing it to the game's aspect would crop the compositor's view.
void draw_mirror_eye(const wgpu::RenderPassEncoder& pass, uint32_t eyeIndex, const webgpu::Viewport& bounds) {
  const auto bindGroup = stereo_eye_copy_bind_group(eyeIndex);
  const auto& output = g_stereoEyeTargets[eyeIndex].output();
  if (!bindGroup || output.size.width == 0 || output.size.height == 0 || bounds.width <= 0.f ||
      bounds.height <= 0.f) {
    return;
  }
  const auto fitted = webgpu::calculate_present_viewport(static_cast<uint32_t>(bounds.width),
                                                         static_cast<uint32_t>(bounds.height), output.size.width,
                                                         output.size.height);
  // A window too small to hold a half still rounds down to nothing here.
  if (fitted.width <= 0.f || fitted.height <= 0.f) {
    return;
  }
  pass.SetBindGroup(0, bindGroup, 0, nullptr);
  pass.SetViewport(bounds.left + fitted.left, bounds.top + fitted.top, fitted.width, fitted.height, fitted.znear,
                   fitted.zfar);
  pass.Draw(3);
}

// Read by aurora_get_stereo_screen_aspects from the XR input thread.
std::atomic<float> g_stereoPictureAspect{0.f};
std::atomic<float> g_stereoSnapshotAspect{0.f};

// Records the geometry a headset frame's 2D content was laid out with: the picture aspect exactly as
// encode_presentation_snapshot fits it into the snapshot (and, for immersive replay, as
// stereo_hud_screen sizes the HUD screen), and the snapshot's own aspect.
void publish_stereo_screen_aspects(const webgpu::PresentSource& presentSource, const wgpu::Extent3D& snapshotSize,
                                   bool immersiveReplay) noexcept {
  float picture = 0.f;
  if (!window::get_present_aspect_ratio(picture) || !(picture > 0.f)) {
    if (immersiveReplay) {
      picture = 16.f / 9.f;
    } else if (presentSource.size.width != 0 && presentSource.size.height != 0) {
      picture = static_cast<float>(presentSource.size.width) / static_cast<float>(presentSource.size.height);
    }
  }
  const float snapshot = snapshotSize.width != 0 && snapshotSize.height != 0
                             ? static_cast<float>(snapshotSize.width) / static_cast<float>(snapshotSize.height)
                             : 0.f;
  g_stereoPictureAspect.store(picture, std::memory_order_relaxed);
  g_stereoSnapshotAspect.store(snapshot, std::memory_order_relaxed);
}

struct MetalFXSlot {
  webgpu::metalfx::Size size{};
  std::unique_ptr<webgpu::metalfx::SpatialScaler> scaler;
  wgpu::BindGroup bindGroup;
};
std::array<MetalFXSlot, gx::MaxInterpolatedFrames + 1> g_metalfxSlots;
size_t g_metalfxNextSlot = 0;
webgpu::metalfx::SpatialScaler* g_metalfxPendingOutput = nullptr;
bool g_metalfxFailed = false;

void metalfx_failed(const std::string& reason) {
  Log.warn("MetalFX spatial upscaling disabled: {}; using normal presentation", reason);
  g_metalfxFailed = true;
  g_metalfxStatus.store(AURORA_METALFX_ERROR);
  g_metalfxPendingOutput = nullptr;
  g_metalfxSlots = {};
}

wgpu::BindGroup upscale_presentation(wgpu::CommandEncoder& encoder,
                                     const webgpu::PresentSource& source,
                                     const webgpu::Viewport& viewport, bool enabled) {
  if (!enabled) {
    g_metalfxSlots = {};
    g_metalfxFailed = false;
    g_metalfxStatus.store(AURORA_METALFX_DISABLED);
    return {};
  }
  if (!g_metalfxSupported.load()) {
    g_metalfxStatus.store(AURORA_METALFX_UNSUPPORTED);
    return {};
  }
  if (g_metalfxFailed) return {};
  const webgpu::metalfx::Size size{
      source.size.width, source.size.height,
      static_cast<uint32_t>(viewport.width), static_cast<uint32_t>(viewport.height),
      webgpu::g_graphicsConfig.surfaceConfiguration.format,
  };
  // The existing copy path samples perceptual values from unorm game images.
  // Do not introduce implicit sRGB decoding or downscaling into MetalFX.
  if (!size.inputWidth || !size.inputHeight || size.inputWidth >= size.outputWidth ||
      size.inputHeight >= size.outputHeight ||
      (source.format != wgpu::TextureFormat::RGBA8Unorm && source.format != wgpu::TextureFormat::BGRA8Unorm)) {
    g_metalfxStatus.store(AURORA_METALFX_NOT_UPSCALING);
    return {};
  }
  auto& slot = g_metalfxSlots[g_metalfxNextSlot++ % g_metalfxSlots.size()];
  if (!slot.scaler || !(slot.size == size)) {
    slot = {};
    std::string error;
    slot.scaler = webgpu::metalfx::create(g_instance, g_device, size, error);
    if (!slot.scaler) {
      if (error.empty()) g_metalfxStatus.store(AURORA_METALFX_NOT_UPSCALING);
      else metalfx_failed(error);
      return {};
    }
    slot.size = size;
    wgpu::SamplerDescriptor samplerDescriptor{};
    samplerDescriptor.magFilter = wgpu::FilterMode::Linear;
    samplerDescriptor.minFilter = wgpu::FilterMode::Linear;
    slot.bindGroup = webgpu::create_copy_bind_group(slot.scaler->output_view(),
                                                   g_device.CreateSampler(&samplerDescriptor));
    Log.info("MetalFX spatial slot: {}x{} -> {}x{}", size.inputWidth, size.inputHeight,
             size.outputWidth, size.outputHeight);
  }
  if (!slot.scaler->begin_input()) {
    metalfx_failed(slot.scaler->error());
    return {};
  }
  const wgpu::RenderPassColorAttachment attachment{
      .view = slot.scaler->input_view(),
      .loadOp = wgpu::LoadOp::Clear,
      .storeOp = wgpu::StoreOp::Store,
  };
  const wgpu::RenderPassDescriptor descriptor{
      .label = "MetalFX input copy",
      .colorAttachmentCount = 1,
      .colorAttachments = &attachment,
  };
  auto pass = encoder.BeginRenderPass(&descriptor);
  pass.SetPipeline(webgpu::g_CopyPipeline);
  pass.SetBindGroup(0, source.bindGroup);
  pass.SetViewport(0, 0, static_cast<float>(size.inputWidth), static_cast<float>(size.inputHeight), 0, 1);
  pass.Draw(3);
  pass.End();
  // Submit the sealed scene and input copy before crossing to the native queue.
  // The replacement encoder composites the upscaled image and ImGui normally.
  auto buffer = encoder.Finish();
  {
    std::lock_guard submitLock(g_queueSubmitMutex);
    g_queue.Submit(1, &buffer);
  }
  encoder = g_device.CreateCommandEncoder();
  if (!slot.scaler->upscale()) {
    metalfx_failed(slot.scaler->error());
    return {};
  }
  g_metalfxPendingOutput = slot.scaler.get();
  g_metalfxStatus.store(AURORA_METALFX_ACTIVE);
  return slot.bindGroup;
}

// `presentSource` is latched in the seal prologue: by the time this encodes, the producer's next
// gfx::begin_frame() may already have cleared the display-copy override.
wgpu::BindGroup encode_presentation_snapshot(wgpu::CommandEncoder& encoder, const webgpu::PresentSource& presentSource,
                                             const PresentationImage& image, bool includeImGui, bool metalfxEnabled,
                                             MirrorPlan plan = MirrorPlan::Mono, const ImDrawData* hostImGuiData = nullptr,
                                             const wgpu::BindGroup* cachedMetalFXOutput = nullptr) {
  ZoneScoped;
  auto viewport = webgpu::calculate_present_viewport(image.texture.size.width, image.texture.size.height,
                                                     presentSource.size.width, presentSource.size.height);
  float presentAspect = 0.f;
  if (window::get_present_aspect_ratio(presentAspect)) {
    viewport = webgpu::calculate_present_viewport_for_aspect(image.texture.size.width, image.texture.size.height,
                                                             presentAspect);
  }
  wgpu::BindGroup presentBindGroup = presentSource.bindGroup;
  wgpu::BindGroup newMetalFXOutput;
  // Only the desktop's own view is upscaled; a headset mirror or Black draws no game image through it.
  if (plan != MirrorPlan::Mono) {
  } else if (cachedMetalFXOutput && *cachedMetalFXOutput) {
    presentBindGroup = *cachedMetalFXOutput;
  } else if (auto upscaled = upscale_presentation(encoder, presentSource, viewport, metalfxEnabled)) {
    presentBindGroup = std::move(upscaled);
    newMetalFXOutput = presentBindGroup;
  }
  {
    const std::array attachments{
        wgpu::RenderPassColorAttachment{
            .view = image.texture.view,
            .loadOp = wgpu::LoadOp::Clear,
            .storeOp = wgpu::StoreOp::Store,
        },
    };
    const wgpu::RenderPassDescriptor renderPassDescriptor{
        .label = "Interpolation snapshot pass",
        .colorAttachmentCount = attachments.size(),
        .colorAttachments = attachments.data(),
        .timestampWrites = gfx::gpu_timing_pass(gfx::GpuTimingCategory::Snapshot),
    };
    const auto pass = encoder.BeginRenderPass(&renderPassDescriptor);
    const auto imageWidth = static_cast<float>(image.texture.size.width);
    const auto imageHeight = static_cast<float>(image.texture.size.height);
    // Black needs nothing but the clear the attachment already performed.
    if (plan != MirrorPlan::Black) {
      pass.SetPipeline(webgpu::g_CopyPipeline);
    }
    switch (plan) {
    case MirrorPlan::Mono:
      pass.SetBindGroup(0, presentBindGroup, 0, nullptr);
      pass.SetViewport(viewport.left, viewport.top, viewport.width, viewport.height, viewport.znear, viewport.zfar);
      pass.Draw(3);
      break;
    case MirrorPlan::LeftEye:
    case MirrorPlan::RightEye:
      draw_mirror_eye(pass, plan == MirrorPlan::LeftEye ? 0u : 1u,
                      {.left = 0.f, .top = 0.f, .width = imageWidth, .height = imageHeight, .znear = 0.f, .zfar = 1.f});
      break;
    case MirrorPlan::BothEyes: {
      // Side by side in the window's two halves, in the order the compositor
      // receives them, so the pair reads the way the headset is wearing it.
      const float halfWidth = imageWidth * 0.5f;
      for (uint32_t eye = 0; eye < AURORA_STEREO_EYE_COUNT; ++eye) {
        draw_mirror_eye(pass, eye,
                        {.left = static_cast<float>(eye) * halfWidth,
                         .top = 0.f,
                         .width = halfWidth,
                         .height = imageHeight,
                         .znear = 0.f,
                         .zfar = 1.f});
      }
      break;
    }
    case MirrorPlan::Black:
      break;
    }
    pass.End();
  }
  if (includeImGui) {
    const std::array attachments{
        wgpu::RenderPassColorAttachment{
            .view = image.texture.view,
            .loadOp = wgpu::LoadOp::Load,
            .storeOp = wgpu::StoreOp::Store,
        },
    };
    const wgpu::RenderPassDescriptor renderPassDescriptor{
        .label = "Snapshot ImGui pass",
        .colorAttachmentCount = attachments.size(),
        .colorAttachments = attachments.data(),
        .timestampWrites = gfx::gpu_timing_pass(gfx::GpuTimingCategory::Snapshot),
    };
    const auto pass = encoder.BeginRenderPass(&renderPassDescriptor);
    pass.SetViewport(0.f, 0.f, static_cast<float>(image.texture.size.width),
                     static_cast<float>(image.texture.size.height), 0.f, 1.f);
    if (hostImGuiData != nullptr) {
      imgui::render(pass, hostImGuiData);
    } else {
      imgui::render(pass);
    }
    pass.End();
  }
  return newMetalFXOutput;
}
#endif

void shutdown() noexcept {
  stop_frame_worker();
#ifdef AURORA_ENABLE_GX
  stop_presenter();
  for (auto& target : g_stereoEyeTargets) {
    release_eye_density_map(target);
  }
  g_stereoEyeTargets = {};
  g_stereoMirrorState.Reset();
  g_presentationImagePools = {};
  stereo_overlay::shutdown();
  g_metalfxSlots = {};
  g_metalfxPendingOutput = nullptr;
  g_metalfxNextSlot = 0;
  g_metalfxFailed = false;
  g_metalfxRequested.store(false);
  g_metalfxSupported.store(false);
  g_metalfxStatus.store(AURORA_METALFX_DISABLED);
  imgui::shutdown();
  gfx::shutdown();
  webgpu::shutdown();
#endif
  {
    std::lock_guard lock(g_stereoRegistrationMutex);
    g_stereoProvider = {};
    g_stereoProviderActive.store(false, std::memory_order_release);
#ifdef AURORA_ENABLE_GX
    g_stereoSink = {};
#endif
  }
  input::shutdown();
  window::shutdown();
}

const AuroraEvent* update() noexcept {
  ZoneScoped;
  if (g_initialFrame) {
    g_initialFrame = false;
    input::initialize();
  }
  return window::poll_events();
}

bool begin_frame_impl(bool pumpEvents, ImGuiFramePolicy imguiPolicy, bool* imguiNewFrameOwed) noexcept {
  ZoneScoped;
#ifdef AURORA_ENABLE_GX
  webgpu::fail_if_device_lost();
  if (pumpEvents && !g_hostEventPump.load(std::memory_order_acquire)) {
    window::pump_events();
  }
  const bool surfaceReconfigurePending = g_surfaceReconfigurePending.load(std::memory_order_acquire);
  const bool surfaceMutationRequired =
      surfaceReconfigurePending || !window::is_presentable() || !g_surface || window::native_resize_pending() ||
      !window::native_window_size_matches(webgpu::g_graphicsConfig.surfaceConfiguration.width,
                                          webgpu::g_graphicsConfig.surfaceConfiguration.height);
  if (surfaceMutationRequired) {
    wait_for_presenter_idle();
    window::SurfaceLock surfaceLock;
    // Reconfiguring invalidates any image the presenter holds, so take the surface exclusively; a
    // drained queue does not stop a later job. Order is surface before renderer everywhere.
    std::lock_guard surfaceOwnership(g_surfaceMutex);
    std::lock_guard gpuLock(g_rendererGpuMutex);
    // Surface configuration belongs to the render thread; the SDL thread must not reconfigure Dawn
    // while this worker is acquiring or presenting.
    if (!window::is_presentable()) {
      webgpu::release_surface();
      return false;
    }
    if (window::is_paused()) {
      return false;
    }
    const bool consumeSurfaceReconfigure = g_surfaceReconfigurePending.exchange(false, std::memory_order_acq_rel);
    const bool consumeSurfaceRecreate = g_surfaceRecreatePending.exchange(false, std::memory_order_acq_rel);
    if (!g_surface || consumeSurfaceReconfigure) {
      // Reconfigure in place unless the surface was actually lost. See
      // g_surfaceRecreatePending for why destroying a live surface here is fatal
      // while a capture overlay is attached.
      webgpu::refresh_surface(consumeSurfaceRecreate);
      if (!g_surface) {
        return false;
      }
    }
    if (window::native_resize_pending() ||
        !window::native_window_size_matches(webgpu::g_graphicsConfig.surfaceConfiguration.width,
                                            webgpu::g_graphicsConfig.surfaceConfiguration.height)) {
      window::sync_frame_buffer_size();
    }
  } else if (window::is_paused()) {
    return false;
  }

  return begin_frame_render_state_impl(imguiPolicy, imguiNewFrameOwed);
#else
  (void)imguiPolicy;
  (void)imguiNewFrameOwed;
  return true;
#endif
}

bool begin_frame_render_state_impl(ImGuiFramePolicy imguiPolicy, bool* imguiNewFrameOwed) noexcept {
#ifdef AURORA_ENABLE_GX
  std::lock_guard gpuLock(g_rendererGpuMutex);
  // Note the debt before gfx::begin_frame() can fail: the synchronous path always started the
  // ImGui frame here, and the runtime's retry loop depends on that pairing.
  if (imgui::host_frames_active()) {
    // The host starts its own ImGui frames (imgui::host_frame_begin).
  } else if (imguiPolicy == ImGuiFramePolicy::Immediate) {
    imgui::new_frame(window::get_window_size());
  } else if (imguiNewFrameOwed != nullptr) {
    *imguiNewFrameOwed = true;
  }
  if (!gfx::begin_frame()) {
    return false;
  }
#else
  (void)imguiPolicy;
  (void)imguiNewFrameOwed;
#endif
  return true;
}

#ifdef AURORA_ENABLE_GX
// Everything the mutex-free encode phase needs, latched while the renderer GPU mutex is held.
// None of it may be re-read from a global later; the producer has already begun the next frame.
struct SealedFrameContext {
  wgpu::CommandEncoder encoder; // slot 0's encoder; already holds the staging copies
  webgpu::PresentSource presentSource{};
  std::optional<gfx::StereoReplayFrame> stereoReplay;
  uint64_t stereoFrameToken = 0;
  AuroraStereoFrameMode stereoFrameMode = AURORA_STEREO_FRAME_IMMERSIVE_REPLAY;
  bool immersiveStereoPrepared = false;
  uint64_t scheduleBaseNanos = 0;
  uint64_t scheduleIntervalNanos = 0;
  uint32_t interpolatedFrameCount = 0;
  uint32_t snapshotWidth = 1;
  uint32_t snapshotHeight = 1;
  uint32_t logicalFrame = 0;
  bool interpolationActive = false;
  bool replayInterpolatedFrames = false;
  std::optional<AuroraStereoFrame> stereoInput;
  bool retainStereo = false;
  imgui::StereoOverlay stereoOverlay;
  imgui::HostFramePtr imguiFrame;
  bool metalfxEnabled = false;
};

const ImDrawData* host_imgui_data(const SealedFrameContext& ctx) noexcept {
  return ctx.imguiFrame ? imgui::host_frame_draw_data(*ctx.imguiFrame) : nullptr;
}

// Worker-owned scene state. A separate buffer generation check protects against
// synchronous EFB submissions overwriting the retained frame's GPU data.
struct RetainedStereoContext {
  uint64_t contentTag = AURORA_STEREO_CONTENT_TAG_UNKNOWN;
  uint64_t boundary = 0;
  uint64_t interval = 0;
  uint32_t logicalFrame = 0;
  StereoSceneAnchor anchor;
  StereoSceneAnchor previousAnchor;
  bool continuous = false;
  stereo::SceneCameraMotion cameraMotion;
} g_retainedStereo;
stereo::ScenePlaybackClock g_stereoPlaybackClock;

void log_stereo_motion(const AuroraStereoFrame& input, uint64_t sampleTime, float weight) {
  // Environment switch also works for hosts using Aurora without OpenXR.
  static const bool forced = [] {
    const char* value = std::getenv("AURORA_VR_MOTION_LOG");
    bool enabled = value != nullptr && std::strcmp(value, "1") == 0;
#if defined(__ANDROID__)
    enabled = enabled || android_debug::property_int("debug.wiicompiled.fpslog", 0) == 1;
#endif
    return enabled;
  }();
  static stereo::MotionSamples samples;
  static uint32_t maxRejected = 0;
  static auto start = std::chrono::steady_clock::now();
  if (!forced && !g_stereoMotionLogging.load(std::memory_order_relaxed)) {
    samples = {};
    maxRejected = 0;
    start = std::chrono::steady_clock::now();
    g_stereoPlaybackClock.take_diagnostics();
    return;
  }
  const auto& retained = g_retainedStereo;
  AuroraFrameInterpolationDiagnostics draws{};
  gx::get_frame_interpolation_diagnostics(draws);
  maxRejected = std::max(maxRejected, draws.rejectedDraws);
  if (samples.samples == 0 && samples.lastSceneTime == 0)
    start = std::chrono::steady_clock::now();
  samples.record(sampleTime, retained.boundary, retained.interval, retained.continuous, weight);
  const auto now = std::chrono::steady_clock::now();
  const double seconds = std::chrono::duration<double>(now - start).count();
  if (seconds < 1.0)
    return;
  const auto deltaMs = [](uint64_t a, uint64_t b) {
    return a >= b ? static_cast<double>(a - b) / 1e6 : -static_cast<double>(b - a) / 1e6;
  };
  const uint64_t nowNs = std::chrono::duration_cast<std::chrono::nanoseconds>(now.time_since_epoch()).count();
  const auto playback = g_stereoPlaybackClock.take_diagnostics();
  Log.info("[vr-motion] {:.2f}s samples={} blended={} previous={} current={} discontinuous={} "
           "same-time={} backwards={} scene-step={:.2f}/{:.2f}ms max-rejected={} | playback "
           "room={:.2f}/{:.2f}ms delay={:.2f}ms shifted={} snapped={} display-irregular={} horizon-jumps={} | latest "
           "display-boundary={:.2f}ms prediction-lead={:.2f}ms sample-boundary={:.2f}ms weight={:.3f} | latest draws "
           "candidates={} matched={} prepared={} rejected={} replay-safe={} camera-separated={} "
           "vertex-motion={} vertex-held={} wrap-cuts={}",
           seconds, samples.samples, samples.blended, samples.atPrevious, samples.atCurrent,
           samples.discontinuous, samples.repeated, samples.backwards,
           samples.minStep == UINT64_MAX ? 0.0 : samples.minStep / 1e6, samples.maxStep / 1e6, maxRejected,
           playback.minFromStart == std::numeric_limits<int64_t>::max() ? 0.0 : playback.minFromStart / 1e6,
           playback.minToEnd == std::numeric_limits<int64_t>::max() ? 0.0 : playback.minToEnd / 1e6,
           playback.delay / 1e6, playback.shifted, playback.snapped, playback.displayIrregular, playback.horizonJumps,
           deltaMs(input.displayTimeNanos, retained.boundary), deltaMs(input.displayTimeNanos, nowNs),
           deltaMs(sampleTime, retained.boundary), weight,
           draws.candidates, draws.matches, draws.preparedDraws, draws.rejectedDraws, draws.replaySafe,
           retained.cameraMotion.active, draws.vertexMotionDraws, draws.vertexMotionHeld, draws.animationWrapCuts);
  // What the headset images of this window waited on (maxima): the worker taking their packet
  // (it cannot while it runs a game frame's cycle), the renderer lock (a GX drain holds it), and
  // their own render; the longest game-frame cycle with its stages, and the longest GX drain.
  auto& timings = g_workerTimings;
  const bool sealsSeen = timings.sealOffsetMinNs <= timings.sealOffsetMaxNs;
  Log.info("[vr-worker] images={} late={} wake={:.2f}ms lock-wait={:.2f}ms render={:.2f}ms | cycles={} long={} "
           "longest={:.2f}ms (seal {:.2f}, permit {:.2f}, prepare {:.2f}, encode {:.2f}) | gx-lock-hold={:.2f}ms | "
           "sealed {:.2f} to {:.2f}ms from the boundary",
           timings.images, timings.imagesLate, timings.imageWakeMaxNs / 1e6, timings.imageLockWaitMaxNs / 1e6,
           timings.imageRenderMaxNs / 1e6, timings.cycles, timings.cyclesLong, timings.cycleMaxNs / 1e6,
           timings.cycleSealNs / 1e6, timings.cyclePermitNs / 1e6, timings.cyclePrepareNs / 1e6,
           timings.cycleEncodeNs / 1e6, timings.gxLockHoldMaxNs.exchange(0, std::memory_order_relaxed) / 1e6,
           sealsSeen ? timings.sealOffsetMinNs / 1e6 : 0.0, sealsSeen ? timings.sealOffsetMaxNs / 1e6 : 0.0);
  timings.sealOffsetMinNs = std::numeric_limits<int64_t>::max();
  timings.sealOffsetMaxNs = std::numeric_limits<int64_t>::min();
  timings.images = timings.imagesLate = timings.cycles = timings.cyclesLong = 0;
  timings.imageWakeMaxNs = timings.imageLockWaitMaxNs = timings.imageRenderMaxNs = 0;
  timings.cycleMaxNs = timings.cycleSealNs = timings.cyclePermitNs = timings.cyclePrepareNs = timings.cycleEncodeNs = 0;
  samples.clear_window();
  maxRejected = 0;
  start = now;
}

gfx::StereoReplayFrame interpolated_stereo_frame(const AuroraStereoFrame& input, float& weight) {
  const auto& retained = g_retainedStereo;
  const uint64_t now = std::chrono::duration_cast<std::chrono::nanoseconds>(
                           std::chrono::steady_clock::now().time_since_epoch()).count();
  const uint64_t sampleTime =
      g_stereoPlaybackClock.sample_time(input.displayTimeNanos, input.displayPeriodNanos, now,
                                        input.exactDisplayTimes);
  weight = retained.continuous
               ? stereo::interpolation_weight(sampleTime, retained.boundary, retained.interval)
               : 1.0f;
  log_stereo_motion(input, sampleTime, weight);
  auto anchor = retained.anchor;
  if (weight < 1.0f && retained.cameraMotion.active) {
    Mat3x4<float> result;
    if (retained.cameraMotion.sample(weight, result)) {
      std::memcpy(anchor.anchorFromScene.data(), &result, sizeof(result));
      anchor.active = true;
    }
  } else if (weight < 1.0f && anchor.active && retained.previousAnchor.active) {
    Mat3x4<float> previous, current, result;
    std::memcpy(&previous, retained.previousAnchor.anchorFromScene.data(), sizeof(previous));
    std::memcpy(&current, anchor.anchorFromScene.data(), sizeof(current));
    if (gx::interpolate_transform(previous, current, weight, result)) {
      std::memcpy(anchor.anchorFromScene.data(), &result, sizeof(result));
    }
  }
  return make_stereo_replay_frame(input, anchor);
}

void run_retained_stereo_frame(gfx::SealedFrame& sealedFrame) noexcept {
  const uint64_t wake = std::exchange(g_pendingImageWakeNs, 0);
  const uint64_t lockRequested = steady_now_ns();
  std::lock_guard gpuLock(g_rendererGpuMutex);
  const uint64_t locked = steady_now_ns();
  if (!gx::stereo_frame_interpolation_active() || !gfx::has_late_stereo_replay(sealedFrame))
    return;
  const auto input = request_stereo_frame(g_retainedStereo.logicalFrame, g_retainedStereo.contentTag);
  if (!input || input->mode != AURORA_STEREO_FRAME_IMMERSIVE_REPLAY)
    return;
  float weight;
  auto replay = interpolated_stereo_frame(*input, weight);
  auto encoder = g_device.CreateCommandEncoder();
  if (!gfx::prepare_late_stereo_replay(sealedFrame, encoder, replay, weight))
    return;
  // With --fpslog the headset images are timed like the game frames: the eye passes, so one that
  // finishes late shows whether its passes ran slowly or started late.
  gfx::gpu_timing_begin_frame();
  if (replay.multiview) {
    gfx::render_stereo_eyes_multiview(sealedFrame, encoder, replay, false);
  }
  for (uint32_t eye = 0; eye < AURORA_STEREO_EYE_COUNT; ++eye) {
    if (!replay.multiview) {
      gfx::render_stereo_eye(sealedFrame, encoder, replay, eye, false);
    }
    // The panel texture from the last sealed frame; its draw data is not ours to touch here.
    stereo_overlay::composite_immersive(encoder, drawn_eye_view(replay, eye), replay.eyes[eye].projection,
                                        replay.eyes[eye].viewFromCenter, eye);
  }
  const auto sink =
      run_stereo_sink(encoder, input->frameToken, g_retainedStereo.logicalFrame, input->mode, &replay);
  gfx::gpu_timing_end_frame(encoder);
  const auto buffer = encoder.Finish();
  std::lock_guard submitLock(g_queueSubmitMutex);
  g_queue.Submit(1, &buffer);
  if (sink && sink->submitted)
    sink->submitted(sink->frame, sink->userdata);
  gfx::gpu_timing_after_submit();
  auto& timings = g_workerTimings;
  const uint64_t lockWait = locked - lockRequested;
  ++timings.images;
  timings.imagesLate += wake + lockWait > kWorkerLateNs;
  timings.imageWakeMaxNs = std::max(timings.imageWakeMaxNs, wake);
  timings.imageLockWaitMaxNs = std::max(timings.imageLockWaitMaxNs, lockWait);
  timings.imageRenderMaxNs = std::max(timings.imageRenderMaxNs, steady_now_ns() - locked);
}

// Phase 1: everything that touches producer-shared renderer state. Needs g_rendererGpuMutex and
// a FIFO already drained into the recorded pass list.
void seal_frame_locked(gfx::SealedFrame& sealedFrame, SealedFrameContext& ctx, uint64_t contentTag,
                       const StereoSceneAnchor& sceneAnchor, imgui::HostFramePtr hostImGuiFrame) {
  ZoneScopedN("Seal frame");
  // Every pass this cycle encodes, from the seal's probe blits to the final eye, is timed under
  // one frame; encode_sealed_frame resolves it on its last submission.
  gfx::gpu_timing_begin_frame();
  const auto encoderDescriptor = wgpu::CommandEncoderDescriptor{
      .label = "Redraw encoder",
  };
  ctx.encoder = g_device.CreateCommandEncoder(&encoderDescriptor);
  // Probe-sized CPU-consumed copies read back asynchronously. Their downscale blits push uniforms,
  // so prepare them while the producer's staging buffers are still mapped.
  gfx::efb_ram::seal_async_downloads();
  // current_frame() advances inside gfx::end_frame; unsigned wrap maps the
  // pre-first-frame UINT32_MAX value to logical frame zero.
  ctx.logicalFrame = gfx::current_frame() + 1;
  gfx::set_stereo_local_player_count(sceneAnchor.localPlayerCount);
  ctx.scheduleBaseNanos = g_presentScheduleBaseNanos.load(std::memory_order_acquire);
  ctx.scheduleIntervalNanos = g_presentScheduleIntervalNanos.load(std::memory_order_acquire);
  bool continuous = g_retainedStereo.contentTag == contentTag &&
                    g_retainedStereo.interval != 0 && ctx.scheduleIntervalNanos != 0 &&
                    ctx.scheduleBaseNanos > g_retainedStereo.boundary &&
                    ctx.scheduleBaseNanos - g_retainedStereo.boundary <= ctx.scheduleIntervalNanos * 3 / 2 &&
                    g_retainedStereo.anchor.active == sceneAnchor.active &&
                    g_retainedStereo.anchor.localPlayerCount == sceneAnchor.localPlayerCount;
  stereo::SceneCameraMotion cameraMotion;
  if (continuous && gx::stereo_frame_interpolation_active() && sceneAnchor.localPlayerCount == 1 &&
      sceneAnchor.viewValid && g_retainedStereo.anchor.viewValid) {
    Mat3x4<float> previousView, currentView, previousAnchor, currentAnchor;
    std::memcpy(static_cast<void*>(&previousView), g_retainedStereo.anchor.viewFromWorld.data(), sizeof(previousView));
    std::memcpy(static_cast<void*>(&currentView), sceneAnchor.viewFromWorld.data(), sizeof(currentView));
    std::memcpy(static_cast<void*>(&previousAnchor), g_retainedStereo.anchor.anchorFromScene.data(), sizeof(previousAnchor));
    std::memcpy(static_cast<void*>(&currentAnchor), sceneAnchor.anchorFromScene.data(), sizeof(currentAnchor));
    // A real camera cut uses current endpoints for the whole scene.
    continuous = cameraMotion.prepare(previousView, currentView, previousAnchor, currentAnchor);
  }
  gx::set_frame_interpolation_view_rebase(cameraMotion.active ? &cameraMotion.currentFromPrevious : nullptr,
                                         cameraMotion.active ? &cameraMotion.previousFromCurrent : nullptr);
  if (const auto stereoInput = request_stereo_frame(ctx.logicalFrame, contentTag)) {
    ctx.stereoInput = stereoInput;
    ctx.stereoFrameToken = stereoInput->frameToken;
    ctx.stereoFrameMode = stereoInput->mode;
    ctx.stereoReplay = make_stereo_replay_frame(*stereoInput, sceneAnchor);
  }
  if (ctx.stereoReplay && ctx.stereoFrameMode == AURORA_STEREO_FRAME_IMMERSIVE_REPLAY) {
    // Keep the accepted frame alive even if the additional eye-uniform copies
    // do not fit. The encode phase will duplicate the completed mono image to
    // both eyes, allowing the sink to release/end the already-acquired XR
    // frame instead of orphaning it indefinitely.
    ctx.immersiveStereoPrepared = gfx::end_frame(ctx.encoder, *ctx.stereoReplay);
    static bool immersiveReplaySuccessLogged = false;
    static bool immersiveReplayFallbackLogged = false;
    if (ctx.immersiveStereoPrepared && !immersiveReplaySuccessLogged) {
      immersiveReplaySuccessLogged = true;
      Log.info("Immersive stereo GX replay prepared successfully for both eyes");
    } else if (!ctx.immersiveStereoPrepared && !immersiveReplayFallbackLogged) {
      immersiveReplayFallbackLogged = true;
      Log.warn("Immersive stereo GX replay preparation failed; duplicating the mono image into the projection layer");
    }
  } else {
    gfx::end_frame(ctx.encoder);
  }
  gfx::g_stats.presentedFrameCount = 0;
  gfx::g_stats.interpolatedFrameCount = 0;
  // Latched before the producer's next gfx::begin_frame() calls
  // gx::begin_frame_interpolation(), which resets both of these.
  ctx.interpolatedFrameCount = gx::interpolated_frame_count();
  ctx.interpolationActive = ctx.interpolatedFrameCount != 0;
  ctx.replayInterpolatedFrames = ctx.interpolationActive && gx::frame_interpolation_replay_safe();
  ctx.scheduleBaseNanos = g_presentScheduleBaseNanos.load(std::memory_order_acquire);
  ctx.scheduleIntervalNanos = g_presentScheduleIntervalNanos.load(std::memory_order_acquire);
  const auto windowSize = window::get_window_size();
  ctx.snapshotWidth = (std::max)(windowSize.native_fb_width, 1u);
  ctx.snapshotHeight = (std::max)(windowSize.native_fb_height, 1u);
  ctx.logicalFrame = gfx::current_frame();
  ctx.metalfxEnabled = g_metalfxRequested.load();
  // Latched before webgpu::clear_present_source_override() in the producer's
  // next gfx::begin_frame().
  ctx.presentSource = webgpu::current_present_source();
  // ImGui draw lists are built once per frame and replayed by each slot's ImGui pass, which is why
  // the next ImGui frame cannot start until the encode phase is done.
  if (hostImGuiFrame) {
    // The host closed its own ImGui frame and handed over a copy of the draw data.
    ctx.imguiFrame = std::move(hostImGuiFrame);
  } else {
    imgui::render_frame_data();
  }
  // The headset panel's draw data follows the same rule on the host's side.
  ctx.stereoOverlay = imgui::latch_stereo_overlay();
  // Drop the sealed frame's lazy RAM-readback requests while the producer is still excluded; it
  // starts registering the next frame's as soon as SEALED is published.
  gfx::efb_ram::cancel();
  // Detach the recorded passes. From here the producer's list is empty and the
  // encode phase reads only worker-private state.
  gfx::seal_frame(sealedFrame);
  ctx.retainStereo = gx::stereo_frame_interpolation_active() && gfx::has_late_stereo_replay(sealedFrame);
  continuous = continuous && ctx.retainStereo;
  const auto previousAnchor = g_retainedStereo.anchor;
  g_retainedStereo = {contentTag,       ctx.scheduleBaseNanos, ctx.scheduleIntervalNanos,
                      ctx.logicalFrame, sceneAnchor,           previousAnchor,
                      continuous, cameraMotion};
  const uint64_t now = std::chrono::duration_cast<std::chrono::nanoseconds>(
                           std::chrono::steady_clock::now().time_since_epoch()).count();
  g_stereoPlaybackClock.begin_scene(ctx.scheduleBaseNanos, ctx.scheduleIntervalNanos, now, continuous);
  if (ctx.scheduleBaseNanos != 0) {
    const int64_t sealOffset = static_cast<int64_t>(now) - static_cast<int64_t>(ctx.scheduleBaseNanos);
    g_workerTimings.sealOffsetMinNs = std::min(g_workerTimings.sealOffsetMinNs, sealOffset);
    g_workerTimings.sealOffsetMaxNs = std::max(g_workerTimings.sealOffsetMaxNs, sealOffset);
  }
  gfx::expire_bind_group_cache();
}

// Phase 2: encode every presentation slot. Reads only `ctx` and the sealed passes, so it runs
// without the renderer GPU mutex while the producer records the next frame.
std::vector<PresentationJob> encode_sealed_frame(gfx::SealedFrame& sealedFrame, SealedFrameContext& ctx) {
  ZoneScopedN("Encode sealed frame");
  auto encoder = std::move(ctx.encoder);
  const auto encoderDescriptor = wgpu::CommandEncoderDescriptor{
      .label = "Redraw encoder",
  };
  // Absolute slot deadlines: slot k of jobCount presents at base + k * interval / jobCount. With
  // interpolation off, pace to the boundary that just passed plus 6.5 ms; late frames free-run.
  constexpr uint64_t kNativePresentOffsetNanos = 6'500'000;
  const uint32_t presentationJobCount = ctx.interpolatedFrameCount + 1;
  const auto slotPresentDeadline = [&](uint32_t slot) -> PresentClock::time_point {
    if (ctx.scheduleBaseNanos == 0 || ctx.scheduleIntervalNanos == 0) {
      return {};
    }
    if (!ctx.interpolationActive) {
      return PresentClock::time_point{
          std::chrono::nanoseconds{ctx.scheduleBaseNanos - ctx.scheduleIntervalNanos + kNativePresentOffsetNanos}};
    }
    const uint64_t offsetNanos = (ctx.scheduleIntervalNanos * static_cast<uint64_t>(slot)) / presentationJobCount;
    return PresentClock::time_point{std::chrono::nanoseconds{ctx.scheduleBaseNanos + offsetNanos}};
  };
  std::vector<PresentationJob> presentationJobs;
  presentationJobs.reserve(presentationJobCount);
  std::optional<PendingStereoSink> pendingStereoSink;
  const bool stereoOutput = ctx.stereoReplay.has_value();
  const bool immersiveReplay = stereoOutput && ctx.immersiveStereoPrepared;
  // One choice for the whole group: a slot showing the mono view next to slots
  // mirroring an eye would strobe between two different images.
  // Nothing presents the snapshot on a headset, so it only needs the clear (see headset_owns_display).
  const bool headsetOnly = headset_owns_display();
  // A window showing the game takes the mono image, as with no headset at all.
  const bool mirrorsHeadset = stereo_frame_provider_active() && !window_is_display(headsetOnly);
  const MirrorPlan mirrorPlan =
      headsetOnly ? MirrorPlan::Black
                  : g_stereoMirrorState.Resolve(gfx::get_stereo_mirror_view(), mirrorsHeadset,
                                                stereoOutput, immersiveReplay);
  // MetalFX upscaling (macOS) submits the encoder and continues in a new one, which would part the eye replays from
  // the stereo sink's submission below, so it only serves frames no headset takes.
  const bool metalfxEnabled = ctx.metalfxEnabled && !stereoOutput && !stereo_frame_provider_active();

  // Each slot is submitted as soon as it is encoded, so the GPU starts slot 0 while slot 1 is still
  // recording. Queue order preserves the ordering the single batched buffer gave.
  const wgpu::CommandBufferDescriptor cmdBufDescriptor{
      .label = "Presentation slot command buffer",
  };
  const auto submitEncodedSlot = [&](wgpu::CommandEncoder& target, const PendingStereoSink* stereoSubmission = nullptr,
                                     bool releaseMetalFXOutput = true) {
    const auto buffer = target.Finish(&cmdBufDescriptor);
    {
      std::lock_guard submitLock(g_queueSubmitMutex);
      g_queue.Submit(1, &buffer);
      // The native backend may enqueue follow-up work on Dawn's underlying
      // graphics queue. Keep it adjacent to this submission so presenter or
      // EFB work cannot interleave between the WebGPU copy and that handoff.
      if (stereoSubmission != nullptr && stereoSubmission->submitted != nullptr) {
        stereoSubmission->submitted(stereoSubmission->frame, stereoSubmission->userdata);
      }
      if (releaseMetalFXOutput && g_metalfxPendingOutput) {
        if (!g_metalfxPendingOutput->end_output()) metalfx_failed(g_metalfxPendingOutput->error());
        g_metalfxPendingOutput = nullptr;
      }
    }
  };

  // Ahead of every other ImGui pass of this frame: the ImGui backend keeps one projection uniform,
  // and the headset panel's canvas is not the desktop's size, so its pass has to reach the queue
  // before a desktop pass rewrites that uniform. The eyes below sample the texture it fills.
  if (const auto panel = stereo_overlay::prepare(stereo_frame_provider_active() ? ctx.stereoOverlay.drawData : nullptr,
                                                 ctx.stereoOverlay.widthFraction)) {
    std::lock_guard submitLock(g_queueSubmitMutex);
    g_queue.Submit(1, &panel);
  }
  // The badge's canvas has its own size too, so it gets its own submission.
  if (const auto badge =
          stereo_overlay::prepare_badge(stereo_frame_provider_active() ? ctx.stereoOverlay.badgeDrawData : nullptr,
                                        ctx.stereoOverlay.badgeWidthFraction, ctx.stereoOverlay.badgeCenterX,
                                        ctx.stereoOverlay.badgeCenterY)) {
    std::lock_guard submitLock(g_queueSubmitMutex);
    g_queue.Submit(1, &badge);
  }

  if (ctx.replayInterpolatedFrames) {
    for (uint32_t interpolatedFrame = 0; interpolatedFrame < ctx.interpolatedFrameCount; ++interpolatedFrame) {
      gfx::render(sealedFrame, encoder, static_cast<int32_t>(interpolatedFrame), false);
      auto image = acquire_presentation_image(interpolatedFrame, ctx.snapshotWidth, ctx.snapshotHeight);
      encode_presentation_snapshot(encoder, ctx.presentSource, *image, true, metalfxEnabled, mirrorPlan,
                                   host_imgui_data(ctx));
      presentationJobs.push_back({
          .image = std::move(image),
          .logicalFrame = ctx.logicalFrame,
          .presentAt = slotPresentDeadline(interpolatedFrame),
          .interpolated = true,
          .headsetOwnsDisplay = headsetOnly,
      });
      submitEncodedSlot(encoder);
      encoder = g_device.CreateCommandEncoder(&encoderDescriptor);
    }
  }

  // A demanded CPU-visible EFB readback submits a prefix of the frame, so replaying the resumed
  // stream would mutate an already-rendered EFB. Render once, then duplicate into the slots.
  //
  // An immersive frame's native render reaches no headset: the eyes replay the draws themselves
  // and only sample the EFB copies it resolves. Only the desktop window can show it, and only when
  // its plan is Mono: Desktop view Normal, or an eye view until a seal has taken an immersive
  // packet. None clears the window and the eye views otherwise copy the eyes.
  // Otherwise it stops after the last pass that produces an EFB copy (never the display copy),
  // which on a Quest 3, whose plan is always Black, was 4 to 6 ms of a 12 ms GPU frame spent on a
  // 1280x720 image nobody saw. A frame capture still gets the whole image (and a request that lands
  // after this check skips the cut frame, see encode_frame_capture). CPU readbacks never read
  // this render: the sealed frame's lazy requests were dropped at the seal, a demanded one renders
  // the producer's own frame, and the async ones read copies the cut keeps.
  //
  // With VR interpolation most frames are sealed without a stereo packet: their eyes are drawn
  // later, once per display slot, by run_retained_stereo_frame, which samples the same copies and
  // nothing else (about 2 ms of mono render a game frame on a Quest 3). A packet that arrives with
  // the seal and is not an immersive replay (the virtual screen across a transition) builds its eyes
  // from the whole image, so the retained case is only taken without one.
  const bool eyesFromRetainedReplay = ctx.retainStereo && !ctx.stereoReplay.has_value();
  int32_t nativeRenderLastPass = INT32_MAX;
  if (mirrorPlan != MirrorPlan::Mono && (immersiveReplay || eyesFromRetainedReplay) &&
      g_captureFrame.load(std::memory_order_acquire) == UINT32_MAX) {
    nativeRenderLastPass = gfx::last_pass_feeding_replay(sealedFrame);
  }
  gfx::render(sealedFrame, encoder, -1, !immersiveReplay && !ctx.retainStereo, nativeRenderLastPass);
  // The copy targets now hold this frame's resolves, so queue their readbacks on the same encoder;
  // completion is harvested in gfx::after_submit, never waited on here.
  gfx::efb_ram::encode_async_downloads(encoder);
  wgpu::BindGroup duplicatedMetalFXOutput;
  if (!ctx.replayInterpolatedFrames) {
    for (uint32_t interpolatedFrame = 0; interpolatedFrame < ctx.interpolatedFrameCount; ++interpolatedFrame) {
      auto image = acquire_presentation_image(interpolatedFrame, ctx.snapshotWidth, ctx.snapshotHeight);
      const auto newMetalFXOutput =
          encode_presentation_snapshot(encoder, ctx.presentSource, *image, true, metalfxEnabled, mirrorPlan,
                                       host_imgui_data(ctx), duplicatedMetalFXOutput ? &duplicatedMetalFXOutput : nullptr);
      if (!duplicatedMetalFXOutput && newMetalFXOutput) {
        duplicatedMetalFXOutput = newMetalFXOutput;
      }
      presentationJobs.push_back({
          .image = std::move(image),
          .logicalFrame = ctx.logicalFrame,
          .presentAt = slotPresentDeadline(interpolatedFrame),
          .interpolated = true,
          .duplicated = true,
          .headsetOwnsDisplay = headsetOnly,
      });
      submitEncodedSlot(encoder, nullptr, false);
      encoder = g_device.CreateCommandEncoder(&encoderDescriptor);
    }
  }
  // Keep both eye replays and the sink copy in the final submission. The
  // duplicate-slot path above may submit and rotate the encoder several
  // times, so encoding stereo before it would pair the post-submit callback
  // with the wrong command buffer. Within this last encoder the eyes come
  // first, so a mirroring final slot samples this frame's eyes rather than the
  // previous frame's; the interpolated slots above necessarily mirror the
  // previous frame, having been encoded before this replay.
  if (immersiveReplay) {
    if (ctx.retainStereo && ctx.stereoInput) {
      float weight;
      ctx.stereoReplay = interpolated_stereo_frame(*ctx.stereoInput, weight);
      gfx::prepare_late_stereo_replay(sealedFrame, encoder, *ctx.stereoReplay, weight);
    }
    if (ctx.stereoReplay->multiview) {
      gfx::render_stereo_eyes_multiview(sealedFrame, encoder, *ctx.stereoReplay, !ctx.retainStereo);
    }
    for (uint32_t eye = 0; eye < AURORA_STEREO_EYE_COUNT; ++eye) {
      if (!ctx.stereoReplay->multiview) {
        gfx::render_stereo_eye(sealedFrame, encoder, *ctx.stereoReplay, eye,
                               !ctx.retainStereo && eye + 1 == AURORA_STEREO_EYE_COUNT);
      }
      stereo_overlay::composite_immersive(encoder, drawn_eye_view(*ctx.stereoReplay, eye),
                                          ctx.stereoReplay->eyes[eye].projection,
                                          ctx.stereoReplay->eyes[eye].viewFromCenter, eye);
    }
  }

  auto finalImage = acquire_presentation_image(ctx.interpolatedFrameCount, ctx.snapshotWidth, ctx.snapshotHeight);
  // A virtual-screen frame builds its eyes out of the completed mono snapshot,
  // so that snapshot must hold the mono image whatever the desktop ends up
  // showing. Black re-clears it below, once the eyes have taken their copy.
  const bool virtualScreenNeedsMono = stereoOutput && !immersiveReplay;
  encode_presentation_snapshot(encoder, ctx.presentSource, *finalImage, true, metalfxEnabled,
                               virtualScreenNeedsMono ? MirrorPlan::Mono : mirrorPlan, host_imgui_data(ctx),
                               duplicatedMetalFXOutput ? &duplicatedMetalFXOutput : nullptr);
  // A window showing the game maps the app's pinches onto the picture with the same aspects.
  if (stereoOutput || window_is_display(headsetOnly)) {
    publish_stereo_screen_aspects(ctx.presentSource, finalImage->texture.size, immersiveReplay);
  }

  if (virtualScreenNeedsMono) {
    // Use the completed mono snapshot so virtual-screen XR includes ImGui at
    // the same scale and aspect as the desktop presentation. Rendering the
    // same ImGui draw data directly into differently-sized eye textures would
    // make the backend restore the desktop-sized viewport.
    const webgpu::PresentSource completedMono{
        .bindGroup = finalImage->bindGroup,
        .texture = finalImage->texture.texture,
        .size = finalImage->texture.size,
        .format = finalImage->texture.format,
    };
    for (uint32_t eye = 0; eye < AURORA_STEREO_EYE_COUNT; ++eye) {
      encode_virtual_screen_eye(encoder, completedMono, eye);
      const auto& output = g_stereoEyeTargets[eye].output();
      stereo_overlay::composite_flat(encoder, output.view, output.size, eye);
      // An immersive packet that could not be replayed still goes out as a windowed layer.
      if (ctx.stereoReplay->window) {
        gfx::mask_stereo_eye_output(sealedFrame, encoder, *ctx.stereoReplay, eye, output.view, output.size);
      }
    }
    if (mirrorPlan == MirrorPlan::Black && !headsetOnly) {
      encode_presentation_snapshot(encoder, ctx.presentSource, *finalImage, true, false, MirrorPlan::Black,
                                   host_imgui_data(ctx));
    }
  }
  if (stereoOutput) {
    pendingStereoSink = run_stereo_sink(encoder, ctx.stereoFrameToken, ctx.logicalFrame, ctx.stereoFrameMode,
                                        ctx.stereoReplay ? &*ctx.stereoReplay : nullptr);
  }
  auto pendingFrameCapture =
      encode_frame_capture(encoder, ctx.presentSource, nativeRenderLastPass == INT32_MAX);
  presentationJobs.push_back({
      .image = std::move(finalImage),
      .logicalFrame = ctx.logicalFrame,
      .presentAt = slotPresentDeadline(ctx.interpolatedFrameCount),
      .interpolated = false,
      .headsetOwnsDisplay = headsetOnly,
  });
  gfx::gpu_timing_end_frame(encoder);
  submitEncodedSlot(encoder, pendingStereoSink ? &*pendingStereoSink : nullptr);
  gfx::gpu_timing_after_submit();

  // A group that finished encoding past its anchor slides forward by whole display periods, never
  // per slot. The cursor keeps two groups off one anchor, which bursts then holds for a period.
  static PresentClock::time_point s_lastGroupAnchor{};
  if (ctx.interpolationActive && ctx.scheduleIntervalNanos != 0 && !presentationJobs.empty() &&
      presentationJobs.front().presentAt != PresentClock::time_point{}) {
    const std::chrono::nanoseconds interval{static_cast<int64_t>(ctx.scheduleIntervalNanos)};
    auto anchor = presentationJobs.front().presentAt;
    const auto now = PresentClock::now();
    if (now > anchor) {
      const auto behind = std::chrono::duration_cast<std::chrono::nanoseconds>(now - anchor);
      const uint64_t periods = static_cast<uint64_t>(behind.count()) / ctx.scheduleIntervalNanos + 1u;
      anchor += std::chrono::nanoseconds{static_cast<int64_t>(periods * ctx.scheduleIntervalNanos)};
    }
    if (s_lastGroupAnchor != PresentClock::time_point{} && anchor <= s_lastGroupAnchor) {
      anchor = s_lastGroupAnchor + interval;
    }
    const auto shift =
        std::chrono::duration_cast<std::chrono::nanoseconds>(anchor - presentationJobs.front().presentAt);
    if (shift.count() > 0) {
      const uint32_t slidPeriods = static_cast<uint32_t>(
          (static_cast<uint64_t>(shift.count()) + ctx.scheduleIntervalNanos - 1u) / ctx.scheduleIntervalNanos);
      for (auto& job : presentationJobs) {
        job.presentAt += shift;
        job.slidPeriods = slidPeriods;
      }
    }
    s_lastGroupAnchor = anchor;
  } else {
    // No schedule (interpolation off, boot/black presents): the grid is gone,
    // so the cursor must not constrain the next scheduled group.
    s_lastGroupAnchor = {};
  }

  if (pendingFrameCapture.has_value()) {
    complete_frame_capture(*pendingFrameCapture);
  }
  gfx::after_submit();
  gfx::g_stats.presentedFrameCount = static_cast<uint32_t>(presentationJobs.size());
  gfx::g_stats.interpolatedFrameCount = ctx.interpolatedFrameCount;
  return presentationJobs;
}

// Phase 3: hand the encoded group to whoever owns presentation.
void publish_presentations(std::vector<PresentationJob>&& presentationJobs, bool interpolationActive) {
#if defined(__APPLE__)
  (void)interpolationActive;
  // Presenting reaches SDL/AppKit, whose window operations must stay on the
  // main thread. Interpolation normally starts the presenter worker, so keep
  // its jobs synchronous on Apple platforms.
  for (const auto& job : presentationJobs) {
    present_presentation_job(job);
  }
#else
  // Keep presentation on the presenter whenever the async frame worker runs, even with
  // interpolation off, so every mode shares one surface/resize path. RenderDoc keeps the sync path.
  if (frame_worker_requested() || interpolationActive || g_presenterStarted.load(std::memory_order_acquire)) {
    enqueue_presentations(std::move(presentationJobs));
  } else {
    for (const auto& job : presentationJobs) {
      present_presentation_job(job);
    }
  }
#endif
}

void record_frame_telemetry() {
  TracyPlotConfig("aurora: lastVertSize", tracy::PlotFormatType::Memory, false, true, 0);
  TracyPlotConfig("aurora: lastUniformSize", tracy::PlotFormatType::Memory, false, true, 0);
  TracyPlotConfig("aurora: lastIndexSize", tracy::PlotFormatType::Memory, false, true, 0);
  TracyPlotConfig("aurora: lastStorageSize", tracy::PlotFormatType::Memory, false, true, 0);
  TracyPlotConfig("aurora: lastTextureUploadSize", tracy::PlotFormatType::Memory, false, true, 0);

  TracyPlot("aurora: queuedPipelines", static_cast<int64_t>(gfx::g_stats.queuedPipelines));
  TracyPlot("aurora: createdPipelines", static_cast<int64_t>(gfx::g_stats.createdPipelines));
  TracyPlot("aurora: drawCallCount", static_cast<int64_t>(gfx::g_stats.drawCallCount));
  TracyPlot("aurora: mergedDrawCallCount", static_cast<int64_t>(gfx::g_stats.mergedDrawCallCount));
  TracyPlot("aurora: lastVertSize", static_cast<int64_t>(gfx::g_stats.lastVertSize));
  TracyPlot("aurora: lastUniformSize", static_cast<int64_t>(gfx::g_stats.lastUniformSize));
  TracyPlot("aurora: lastIndexSize", static_cast<int64_t>(gfx::g_stats.lastIndexSize));
  TracyPlot("aurora: lastStorageSize", static_cast<int64_t>(gfx::g_stats.lastStorageSize));
  TracyPlot("aurora: lastTextureUploadSize", static_cast<int64_t>(gfx::g_stats.lastTextureUploadSize));
  TracyPlot("aurora: frameIndex", static_cast<int64_t>(gfx::current_frame()));
#if defined(TRACY_ENABLE) && defined(_WIN32)
  const auto fileTimeValue = [](const FILETIME& value) noexcept {
    ULARGE_INTEGER result{};
    result.LowPart = value.dwLowDateTime;
    result.HighPart = value.dwHighDateTime;
    return result.QuadPart;
  };
  FILETIME creation{}, exit{}, processKernel{}, processUser{}, threadKernel{}, threadUser{};
  const bool processTimesAvailable =
      GetProcessTimes(GetCurrentProcess(), &creation, &exit, &processKernel, &processUser) != FALSE;
  const bool threadTimesAvailable =
      GetThreadTimes(GetCurrentThread(), &creation, &exit, &threadKernel, &threadUser) != FALSE;
  const uint64_t processCpu100ns =
      processTimesAvailable ? fileTimeValue(processKernel) + fileTimeValue(processUser) : 0;
  const uint64_t threadCpu100ns = threadTimesAvailable ? fileTimeValue(threadKernel) + fileTimeValue(threadUser) : 0;
  static uint64_t previousProcessCpu100ns = processCpu100ns;
  static uint64_t previousThreadCpu100ns = threadCpu100ns;
  TracyPlot("aurora: processCpuUsPerFrame", static_cast<int64_t>((processCpu100ns - previousProcessCpu100ns) / 10));
  TracyPlot("aurora: mainThreadCpuUsPerFrame", static_cast<int64_t>((threadCpu100ns - previousThreadCpu100ns) / 10));
  previousProcessCpu100ns = processCpu100ns;
  previousThreadCpu100ns = threadCpu100ns;
#endif
#if defined(__ANDROID__) || defined(AURORA_VISIONOS)
  {
    // `adb shell setprop debug.wiicompiled.fpslog 1` before launch (on the Vision Pro: the app launched with
    // `--fpslog`, which sets MKW_FPSLOG=1) logs the game's rendered frame rate every five seconds. The headset
    // compositor's own log repeats frames, so it cannot show this.
    static const bool fpsLog = [] {
#if defined(__ANDROID__)
      const bool on = android_debug::property_int("debug.wiicompiled.fpslog", 0) == 1;
#else
      const char* value = std::getenv("MKW_FPSLOG");
      const bool on = value != nullptr && value[0] == '1';
#endif
      // The same switch turns on the per-pass GPU timestamps reported below the frame-rate line, and the
      // count of why draws did not merge.
      gfx::gpu_timing_set_enabled(on);
      gfx::g_countMergeBreaks.store(on, std::memory_order_relaxed);
      return on;
    }();
    if (fpsLog) {
      static auto windowStart = std::chrono::steady_clock::now();
      static uint32_t windowFrames = 0;
      // Draw calls are what a recorded frame costs three times over (mono and both eyes), so they belong beside the
      // GPU timings: an overlay that stops draws merging shows up here long before it shows up as a frame rate.
      static uint64_t windowDraws = 0;
      static uint64_t windowMerged = 0;
      static std::array<uint64_t, 8> windowBreaks{};
      ++windowFrames;
      windowDraws += gfx::g_stats.drawCallCount;
      windowMerged += gfx::g_stats.mergedDrawCallCount;
      {
        const auto& breaks = gfx::g_sealedMergeBreaks;
        windowBreaks[0] += breaks.stateDirty;
        windowBreaks[1] += breaks.particleMotion;
        windowBreaks[2] += breaks.orthographicStereo;
        windowBreaks[3] += breaks.noPreviousDraw;
        windowBreaks[4] += breaks.linesOrPoints;
        windowBreaks[5] += breaks.vertexMotion;
        windowBreaks[6] += breaks.instanced;
        windowBreaks[7] += breaks.nativeWheel;
      }
      const auto now = std::chrono::steady_clock::now();
      const std::chrono::duration<double> elapsed = now - windowStart;
      if (elapsed.count() >= 5.0) {
        // Per-frame averages of where the wall-clock time went (see the counters' definition).
        const auto msPerFrame = [&](std::atomic<uint64_t>& counter) {
          return static_cast<double>(counter.exchange(0, std::memory_order_relaxed)) / 1e6 / std::max(windowFrames, 1u);
        };
        const double waitDone = msPerFrame(g_producerWaitDoneNs);
        const double waitSealed = msPerFrame(g_producerWaitSealedNs);
        const double seal = msPerFrame(g_workerSealNs);
        const double permitWait = msPerFrame(g_workerPermitWaitNs);
        const double prepare = msPerFrame(g_workerPrepareNs);
        const double encode = msPerFrame(g_workerEncodeNs);
        Log.info("Game frame rate {:.1f} FPS ({} frames in {:.2f} s); per frame the producer waited {:.2f} ms for "
                 "DONE and {:.2f} ms for SEALED; the worker spent {:.2f} ms sealing, {:.2f} ms waiting for the "
                 "prepare permit, {:.2f} ms preparing the next frame and {:.2f} ms encoding; {:.0f} draw calls a "
                 "frame ({:.0f} primitives merged away)",
                 windowFrames / elapsed.count(), windowFrames, elapsed.count(), waitDone, waitSealed, seal,
                 permitWait, prepare, encode,
                 static_cast<double>(windowDraws) / std::max(windowFrames, 1u),
                 static_cast<double>(windowMerged) / std::max(windowFrames, 1u));
        // Why the frame's draws did not join the draw before them (gfx::MergeBreakCounts): what a
        // batching change could still win, and what it would have to preserve.
        const auto perFrame = [&](size_t i) { return static_cast<double>(windowBreaks[i]) / std::max(windowFrames, 1u); };
        Log.info("Draws a frame not merged into the one before: {:.0f} by a GX state change, {:.0f} particle "
                 "quads, {:.0f} 2D draws while stereo records, {:.0f} first of a pass, {:.0f} lines or points, "
                 "{:.0f} after a vertex-motion draw, {:.0f} after an instanced draw, {:.0f} by the wheel's arrays",
                 perFrame(0), perFrame(1), perFrame(2), perFrame(3), perFrame(4), perFrame(5), perFrame(6),
                 perFrame(7));
        windowBreaks = {};
        windowDraws = 0;
        windowMerged = 0;
        if (gfx::geometry_buffer_capacity() != 0) {
          // The geometry cache's window: lists drawn from it, resolved into it, and the ones it could not take.
          namespace cache = gx::geometry_cache;
          const auto take = [](std::atomic<uint32_t>& counter) {
            return static_cast<double>(counter.exchange(0, std::memory_order_relaxed)) / std::max(windowFrames, 1u);
          };
          const double hits = take(cache::g_hits);
          const double misses = take(cache::g_misses);
          const double revalidated = take(cache::g_revalidated);
          const double reresolved = take(cache::g_reresolved);
          const double unsupported = take(cache::g_inPlaceUnsupported);
          const double untracked = take(cache::g_inPlaceUntracked);
          const double full = take(cache::g_inPlaceFull);
          const double volatiles = take(cache::g_inPlaceVolatile);
          const double native = take(cache::g_nativeDraws);
          const auto stats = cache::stats();
          Log.info("Geometry cache a frame: {:.0f} lists drawn from it ({:.0f} through native vertex input, {:.1f} "
                   "after a re-digest), {:.1f} resolved into it ({:.1f} replacing changed bytes), in place {:.1f} "
                   "unsupported, {:.1f} untracked, {:.1f} for want of room, {:.1f} rewritten by the game; {} "
                   "entries, {:.1f} MiB of {} MiB resident",
                   hits, native, revalidated, misses, reresolved, unsupported, untracked, full, volatiles,
                   stats.entries, static_cast<double>(stats.residentBytes) / (1024.0 * 1024.0), stats.capacity >> 20);
        }
        {
          // The frames' staging high water (gfx::StagingStats): how close the frames came to the regions'
          // ends, and what did not fit.
          auto& staging = gfx::g_stagingStats;
          const auto take = [](std::atomic<uint32_t>& counter) {
            return counter.exchange(0, std::memory_order_relaxed);
          };
          const uint32_t peakVertices = take(staging.peakVertexBytes);
          const uint32_t peakIndices = take(staging.peakIndexBytes);
          const uint32_t stops = take(staging.deindexStops);
          const uint32_t skipped = take(staging.skippedDraws);
          Log.info("Frame staging high water: vertices {} of {} KiB, indices {} of {} KiB; de-indexing stopped "
                   "early on {} frames, {} draws skipped",
                   peakVertices >> 10, gfx::VertexBufferSize >> 10, peakIndices >> 10, gfx::IndexBufferSize >> 10,
                   stops, skipped);
        }
        if (const std::string gpuTiming = gfx::gpu_timing_report(); !gpuTiming.empty()) {
          Log.info("{}", gpuTiming);
        }
        if (const auto frameLog = g_frameLogCallback.load(std::memory_order_acquire)) {
          char extra[512];
          extra[0] = '\0';
          frameLog(extra, sizeof(extra), elapsed.count(), windowFrames);
          if (extra[0] != '\0') {
            Log.info("{}", extra);
          }
        }
        windowStart = now;
        windowFrames = 0;
      }
    }
  }
#endif
  FrameMarkNamed("Aurora frame");
}

// One complete frame-worker cycle. Desktop and headset interpolation both
// release the producer after sealing, before encoding their extra scene views.
bool run_frame_worker_cycle(gfx::SealedFrame& sealedFrame, uint64_t contentTag, imgui::HostFramePtr hostImGuiFrame,
                            const StereoSceneAnchor& sceneAnchor) noexcept {
  ZoneScopedN("Frame worker cycle");
  webgpu::fail_if_device_lost();
  SealedFrameContext ctx;
  const auto elapsedNs = [](std::chrono::steady_clock::time_point since) {
    return static_cast<uint64_t>(
        std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now() - since).count());
  };
  const auto cycleStarted = std::chrono::steady_clock::now();
  auto stretchStarted = cycleStarted;
  {
    std::lock_guard gpuLock(g_rendererGpuMutex);
    seal_frame_locked(sealedFrame, ctx, contentTag, sceneAnchor, std::move(hostImGuiFrame));
  }
  const uint64_t sealNs = elapsedNs(stretchStarted);
  g_workerSealNs.fetch_add(sealNs, std::memory_order_relaxed);
  stretchStarted = std::chrono::steady_clock::now();

  {
    std::unique_lock lock(g_frameWorker.mutex);
    g_frameWorker.cv.wait(lock, [] { return g_frameWorker.stop || g_frameWorker.prepareAllowed; });
    if (g_frameWorker.stop) {
      return false;
    }
    g_frameWorker.prepareAllowed = false;
  }
  const uint64_t permitNs = elapsedNs(stretchStarted);
  g_workerPermitWaitNs.fetch_add(permitNs, std::memory_order_relaxed);
  stretchStarted = std::chrono::steady_clock::now();

  // Preparing the next frame belongs to the SEALED phase: without a fresh pass 0 and mapped
  // staging buffers the producer's drain has nowhere to put its commands.
  bool imguiNewFrameOwed = false;
  const bool prepared = begin_frame_impl(false, ImGuiFramePolicy::Deferred, &imguiNewFrameOwed);
  const uint64_t prepareNs = elapsedNs(stretchStarted);
  g_workerPrepareNs.fetch_add(prepareNs, std::memory_order_relaxed);
  stretchStarted = std::chrono::steady_clock::now();

  // SEALED before the encode, always. The encode reads only `ctx` and the sealed passes, so it
  // runs while the producer records the next frame, which takes the renderer mutex per drain.
  // It used to be published after the encode unless interpolation was on, and the producer's
  // first drain of each frame then waited for the whole encode and submit: 3 to 4.5 ms of every
  // frame on a Quest 3, the difference between a twelve-kart race start at 50 and at 60 fps.
  {
    std::lock_guard lock(g_frameWorker.mutex);
    g_frameWorker.framePrepared = prepared;
    g_frameWorker.sealed.store(true, std::memory_order_release);
  }
  g_frameWorker.cv.notify_all();

  std::vector<PresentationJob> presentationJobs = encode_sealed_frame(sealedFrame, ctx);
  publish_presentations(std::move(presentationJobs), ctx.interpolationActive);
  if (imguiNewFrameOwed) {
    // Safe only now: every slot has replayed this frame's ImGui draw lists.
    std::lock_guard gpuLock(g_rendererGpuMutex);
    imgui::new_frame(window::get_window_size());
  }
  const uint64_t encodeNs = elapsedNs(stretchStarted);
  g_workerEncodeNs.fetch_add(encodeNs, std::memory_order_relaxed);
  {
    std::lock_guard lock(g_frameWorker.mutex);
    g_frameWorker.ready.store(true, std::memory_order_release);
  }
  g_frameWorker.cv.notify_all();

  auto& timings = g_workerTimings;
  const uint64_t cycleNs = elapsedNs(cycleStarted);
  ++timings.cycles;
  timings.cyclesLong += cycleNs > kWorkerLateNs;
  if (cycleNs > timings.cycleMaxNs) {
    timings.cycleMaxNs = cycleNs;
    timings.cycleSealNs = sealNs;
    timings.cyclePermitNs = permitNs;
    timings.cyclePrepareNs = prepareNs;
    timings.cycleEncodeNs = encodeNs;
  }
  record_frame_telemetry();
  return true;
}
#endif

// Synchronous frame submission: seal, encode and present inline on the calling thread. Used when
// the frame worker is disabled (RenderDoc captures) and on the boot path.
void end_frame_impl(bool pumpEvents, bool drainFifo, uint64_t contentTag,
                    const StereoSceneAnchor& sceneAnchor, imgui::HostFramePtr hostImGuiFrame) {
  ZoneScoped;
#ifdef AURORA_ENABLE_GX
  webgpu::fail_if_device_lost();
  if (pumpEvents && !g_hostEventPump.load(std::memory_order_acquire)) {
    window::pump_events();
  }
  gfx::SealedFrame sealedFrame;
  SealedFrameContext ctx;
  std::vector<PresentationJob> presentationJobs;
  if (drainFifo) gx::fifo::drain();
  {
    std::lock_guard gpuLock(g_rendererGpuMutex);
    seal_frame_locked(sealedFrame, ctx, contentTag, sceneAnchor, std::move(hostImGuiFrame));
    presentationJobs = encode_sealed_frame(sealedFrame, ctx);
  }
  publish_presentations(std::move(presentationJobs), ctx.interpolationActive);
  record_frame_telemetry();
#else
  (void)pumpEvents;
  (void)drainFifo;
  (void)contentTag;
  (void)sceneAnchor;
#endif
}

bool begin_frame() noexcept {
#ifdef AURORA_ENABLE_GX
  // The asynchronous fast path below can return a logically prepared frame
  // without entering begin_frame_impl(), so loss must be checked before it.
  webgpu::fail_if_device_lost();
#endif
  if (!frame_worker_requested()) {
    return begin_frame_impl(true);
  }

  ensure_frame_worker_started();
  // SDL needs event pumping on the window-owning producer thread, and the worker passes
  // pumpEvents=false, so keep it here even when the fast path returns early.
  if (!g_hostEventPump.load(std::memory_order_acquire)) {
    window::pump_events();
  }
  bool waitForSurfacePreparation = false;
#ifdef AURORA_ENABLE_GX
  // A surface mutation can legitimately fail preparation, and optimistic success would let GX/ImGui
  // record into a frame that was never begun, so join this path and return its real result.
  waitForSurfacePreparation = !window::is_presentable() || !g_surface || window::native_resize_pending() ||
                              window::is_paused() ||
                              !window::native_window_size_matches(webgpu::g_graphicsConfig.surfaceConfiguration.width,
                                                                  webgpu::g_graphicsConfig.surfaceConfiguration.height);
#endif
  bool workerPreparationPending = false;
  {
    std::lock_guard lock(g_frameWorker.mutex);
    // The runtime begins right after an asynchronous end, so treat the worker's pending begin as an
    // active frame unless a resize needs the real preparation result.
    if (!g_frameWorker.ready.load(std::memory_order_acquire)) {
      g_frameWorker.prepareAllowed = true;
      g_frameWorker.cv.notify_one();
      if (!waitForSurfacePreparation) {
        return true;
      }
      workerPreparationPending = true;
    } else if (g_frameWorker.framePrepared) {
      return true;
    }
  }

  if (workerPreparationPending) {
    // DONE, not SEALED: this only runs while the window is changing and the caller is about to act on
    // the surface, so keep the resize path fully serialized.
    wait_for_frame_worker_private(FrameWorkerPhase::Done);
    std::lock_guard lock(g_frameWorker.mutex);
    return g_frameWorker.framePrepared;
  }

  {
    std::lock_guard lock(g_frameWorker.mutex);
    if (g_frameWorker.framePrepared) {
      return true;
    }
  }

  const bool prepared = begin_frame_impl(false);
  {
    std::lock_guard lock(g_frameWorker.mutex);
    g_frameWorker.framePrepared = prepared;
  }
  return prepared;
}

void end_frame(uint64_t contentTag, imgui::HostFramePtr hostImGuiFrame) {
#ifdef AURORA_ENABLE_GX
  webgpu::fail_if_device_lost();
#endif
  // Claim the anchor published for this frame. Clearing it here is what makes a
  // producer that stops publishing fall back to the recorded camera.
  StereoSceneAnchor sceneAnchor = g_pendingSceneAnchor;
  sceneAnchor.localPlayerCount = g_pendingStereoLocalPlayerCount;
  g_pendingStereoLocalPlayerCount = 1;
  g_pendingSceneAnchor = {};
  if (!frame_worker_requested()) {
    end_frame_impl(true, true, contentTag, sceneAnchor, std::move(hostImGuiFrame));
    return;
  }

  ensure_frame_worker_started();
  // DONE: this seals another frame, which means reusing the worker's encoder
  // state and its SealedFrame. The previous cycle must be completely finished.
  wait_for_frame_worker_private(FrameWorkerPhase::Done);

  // Seal all current GX work on the CPU while the renderer is known ready.
  // Later FIFO writes belong exclusively to the next frame.
  gx::fifo::drain();
  {
    std::lock_guard lock(g_frameWorker.mutex);
    g_frameWorker.framePrepared = false;
    g_frameWorker.sealed.store(false, std::memory_order_release);
    g_frameWorker.ready.store(false, std::memory_order_release);
    g_frameWorker.contentTag = contentTag;
    g_frameWorker.sceneAnchor = sceneAnchor;
    g_frameWorker.hostImGuiFrame = std::move(hostImGuiFrame);
    g_frameWorker.jobPending = true;
    g_frameWorker.prepareAllowed = false;
  }
  g_frameWorker.cv.notify_one();
}
} // namespace

void wait_for_frame_worker() noexcept { wait_for_frame_worker_private(FrameWorkerPhase::Done); }
std::chrono::nanoseconds wait_for_frame_worker_sealed() noexcept {
  if (g_frameWorker.sealed.load(std::memory_order_acquire)) {
    return std::chrono::nanoseconds::zero();
  }
  const auto started = std::chrono::steady_clock::now();
  wait_for_frame_worker_private(FrameWorkerPhase::Sealed);
  return std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now() - started);
}
bool wait_for_frame_worker_for(std::chrono::microseconds timeout) noexcept {
  return wait_for_frame_worker_private_for(FrameWorkerPhase::Done, timeout);
}
void quiesce_frame_worker() noexcept {
  {
    std::lock_guard lock(g_frameWorker.mutex);
    if (!g_frameWorker.started || g_frameWorker.threadId == std::this_thread::get_id() ||
        g_frameWorker.ready.load(std::memory_order_acquire)) {
      return;
    }
    // This may race the worker just after it passed the prepare wait. In that
    // case the permit is harmless and is cleared after DONE before another job
    // can be queued by this producer thread.
    g_frameWorker.prepareAllowed = true;
  }
  g_frameWorker.cv.notify_all();
  wait_for_frame_worker_private(FrameWorkerPhase::Done);
  {
    std::lock_guard lock(g_frameWorker.mutex);
    g_frameWorker.prepareAllowed = false;
  }
}
std::recursive_mutex& renderer_gpu_mutex() noexcept { return g_rendererGpuMutex; }
void note_renderer_lock_hold(uint64_t nanoseconds) noexcept {
  atomic_max(g_workerTimings.gxLockHoldMaxNs, nanoseconds);
}
uint64_t renderer_lock_clock_ns() noexcept { return steady_now_ns(); }
bool stereo_frame_provider_active() noexcept { return g_stereoProviderActive.load(std::memory_order_acquire); }

void set_stereo_frame_provider(AuroraStereoFrameProvider provider, void* userdata) noexcept {
  std::lock_guard lock(g_stereoRegistrationMutex);
#ifdef AURORA_ENABLE_GX
  // Registration changes require an idle frame worker, so its cached mirror
  // state can be reset here without racing texture use.
  g_stereoMirrorState.Reset();
#endif
  g_stereoProvider = {
      .callback = provider,
      .userdata = userdata,
  };
  const bool wasActive = g_stereoProviderActive.exchange(provider != nullptr, std::memory_order_acq_rel);
  // V-Sync never applies while a provider is registered (see best_present_mode): reconfigure the
  // surface's present mode at the next frame boundary when that changes.
  if (wasActive != (provider != nullptr) && webgpu::vsync_enabled()) {
    request_surface_reconfigure();
  }
}

void set_stereo_scene_anchor(const float anchorFromScene[12]) noexcept {
  if (anchorFromScene == nullptr) {
    g_pendingSceneAnchor = {};
    return;
  }
  // aurora_core is built with -ffast-math, so std::isfinite may be folded to
  // true. Inspect the IEEE-754 exponent, matching request_stereo_frame().
  for (size_t i = 0; i < 12; ++i) {
    uint32_t bits = 0;
    std::memcpy(&bits, &anchorFromScene[i], sizeof(bits));
    if ((bits & 0x7f800000u) == 0x7f800000u) {
      static bool rejectionLogged = false;
      if (!rejectionLogged) {
        rejectionLogged = true;
        Log.warn("Rejected a non-finite stereo scene anchor; keeping the recorded camera");
      }
      g_pendingSceneAnchor = {};
      return;
    }
  }
  StereoSceneAnchor anchor{};
  std::memcpy(anchor.anchorFromScene.data(), anchorFromScene, sizeof(anchor.anchorFromScene));
  anchor.active = true;
  g_pendingSceneAnchor = anchor;
}

void set_stereo_cockpit_item(const AuroraCockpitItem* item) noexcept {
  g_pendingSceneAnchor.cockpitItem = item != nullptr ? *item : AuroraCockpitItem{};
}

#ifdef AURORA_ENABLE_GX
namespace stereo {
void set_sink(SinkCallback callback, SubmitCallback submitted, void* userdata) noexcept {
  std::lock_guard lock(g_stereoRegistrationMutex);
  g_stereoSink = {
      .callback = callback,
      .submitted = submitted,
      .userdata = userdata,
  };
}
} // namespace stereo
#endif
void submit_staging_commands(const wgpu::CommandBuffer& commands) {
  std::lock_guard submitLock(g_queueSubmitMutex);
  webgpu::g_queue.Submit(1, &commands);
}
} // namespace aurora

// C API bindings
AuroraInfo aurora_initialize(int argc, char* argv[], const AuroraConfig* config) {
  return aurora::initialize(argc, argv, *config);
}
void aurora_shutdown() { aurora::shutdown(); }
const AuroraEvent* aurora_update() { return aurora::update(); }
bool aurora_begin_frame() { return aurora::begin_frame(); }
void aurora_end_frame() { aurora::end_frame(AURORA_STEREO_CONTENT_TAG_UNKNOWN, {}); }
void aurora_end_frame_tagged(uint64_t contentTag) { aurora::end_frame(contentTag, {}); }
void aurora_end_frame_ex(uint64_t contentTag, void* imguiFrame) {
  aurora::imgui::HostFramePtr frame;
  if (imguiFrame != nullptr) {
    auto* holder = static_cast<aurora::imgui::HostFramePtr*>(imguiFrame);
    frame = std::move(*holder);
    delete holder;
  }
  aurora::end_frame(contentTag, std::move(frame));
}
void aurora_set_host_event_pump(bool hostPumps) {
  aurora::g_hostEventPump.store(hostPumps, std::memory_order_release);
}
void aurora_set_frame_log_callback(AuroraFrameLogCallback callback) {
  aurora::g_frameLogCallback.store(callback, std::memory_order_release);
}
extern "C" void aurora_imgui_host_frame_begin(void) {
#ifdef AURORA_ENABLE_GX
  // ImGui's WebGPU backend creates its device objects lazily from new_frame.
  std::lock_guard gpuLock(aurora::g_rendererGpuMutex);
#endif
  aurora::imgui::host_frame_begin(aurora::window::get_window_size());
}
extern "C" void* aurora_imgui_host_frame_end(void) { return new aurora::imgui::HostFramePtr(aurora::imgui::host_frame_end()); }
extern "C" void aurora_imgui_host_frame_release(void* imguiFrame) {
  delete static_cast<aurora::imgui::HostFramePtr*>(imguiFrame);
}
void aurora_set_stereo_scene_anchor(const float anchorFromScene[12]) {
  aurora::set_stereo_scene_anchor(anchorFromScene);
}
void aurora_set_stereo_scene_anchor_scaled(const float anchorFromScene[12], float unitsPerMeter) {
  aurora::set_stereo_scene_anchor(anchorFromScene);
  uint32_t bits = 0;
  std::memcpy(&bits, &unitsPerMeter, sizeof(bits));
  if (aurora::g_pendingSceneAnchor.active && (bits & 0x7f800000u) != 0x7f800000u && unitsPerMeter > 0.f) {
    aurora::g_pendingSceneAnchor.unitsPerMeter = unitsPerMeter;
  }
}

void aurora_set_stereo_scene_view(const float viewFromWorld[12]) {
  auto& pending = aurora::g_pendingSceneAnchor;
  pending.viewValid = false;
  if (viewFromWorld == nullptr) return;
  for (size_t i = 0; i < 12; ++i) {
    uint32_t bits;
    std::memcpy(&bits, viewFromWorld + i, sizeof(bits));
    if ((bits & 0x7f800000u) == 0x7f800000u) return;
  }
  std::memcpy(pending.viewFromWorld.data(), viewFromWorld, sizeof(pending.viewFromWorld));
  pending.viewValid = true;
}

void aurora_set_stereo_cockpit_item(const AuroraCockpitItem* item) {
  aurora::set_stereo_cockpit_item(item);
}
void aurora_set_stereo_local_player_count(uint32_t count) {
  aurora::g_pendingStereoLocalPlayerCount = count >= 1 && count <= 4 ? count : 1;
}
void aurora_set_frame_worker_wait_callback(AuroraFrameWorkerWaitCallback callback) {
  aurora::g_frameWorkerWaitCallback.store(callback, std::memory_order_release);
}
void aurora_set_stereo_frame_provider(AuroraStereoFrameProvider provider, void* userdata) {
  aurora::set_stereo_frame_provider(provider, userdata);
}
void aurora_notify_stereo_frame() {
#ifdef AURORA_ENABLE_GX
  std::lock_guard lock(aurora::g_frameWorker.mutex);
  if (aurora::g_frameWorker.started && aurora::gx::stereo_frame_interpolation_active()) {
    if (!aurora::g_frameWorker.stereoPending)
      aurora::g_workerTimings.notifiedNs.store(aurora::steady_now_ns(), std::memory_order_relaxed);
    aurora::g_frameWorker.stereoPending = true;
    aurora::g_frameWorker.cv.notify_one();
  }
#endif
}
void aurora_set_stereo_frame_interpolation(bool enabled) {
#ifdef AURORA_ENABLE_GX
  std::lock_guard lock(aurora::g_frameWorker.mutex);
  aurora::gx::detail::g_stereoFrameInterpolation.store(enabled, std::memory_order_release);
  if (!enabled)
    aurora::g_frameWorker.stereoPending = false;
#endif
}
bool aurora_get_stereo_frame_interpolation() {
#ifdef AURORA_ENABLE_GX
  return aurora::gx::stereo_frame_interpolation_active();
#else
  return false;
#endif
}
void aurora_wait_for_frame_worker() { aurora::wait_for_frame_worker(); }
bool aurora_wait_for_frame_worker_for(uint32_t timeoutMicros) {
  return aurora::wait_for_frame_worker_for(std::chrono::microseconds(timeoutMicros));
}
void aurora_quiesce_frame_worker() { aurora::quiesce_frame_worker(); }
void aurora_store_pipeline_caches() {
#ifdef AURORA_ENABLE_GX
  aurora::gfx::store_pipeline_caches();
#endif
}
void aurora_request_pipeline_cache_store() {
#ifdef AURORA_ENABLE_GX
  aurora::gfx::request_pipeline_cache_store();
#endif
}
void aurora_set_pipeline_cache_idle_store(bool allowed) {
#ifdef AURORA_ENABLE_GX
  aurora::gfx::set_pipeline_cache_idle_store(allowed);
#else
  (void)allowed;
#endif
}
uint32_t aurora_get_frame_worker_native_thread_id(void) {
  return aurora::g_frameWorkerNativeThreadId.load(std::memory_order_acquire);
}
void aurora_set_present_schedule(uint64_t baseNanos, uint64_t intervalNanos) {
  aurora::g_presentScheduleBaseNanos.store(baseNanos, std::memory_order_release);
  aurora::g_presentScheduleIntervalNanos.store(intervalNanos, std::memory_order_release);
}
void aurora_report_producer_paced(bool paced) {
#ifdef AURORA_ENABLE_GX
  aurora::gx::report_producer_paced(paced);
#else
  (void)paced;
#endif
}
void aurora_get_frame_interpolation_diagnostics(AuroraFrameInterpolationDiagnostics* diagnostics) {
  if (diagnostics != nullptr) {
    aurora::gx::get_frame_interpolation_diagnostics(*diagnostics);
  }
}

void aurora_set_stereo_motion_logging(bool enabled) {
  aurora::g_stereoMotionLogging.store(enabled, std::memory_order_relaxed);
}

void aurora_get_present_timing(AuroraPresentTiming* timing) {
  if (timing != nullptr) {
    *timing = aurora::snapshot_present_timing();
  }
}
void aurora_set_frame_interpolation_fps(uint32_t targetFps) {
#ifdef AURORA_ENABLE_GX
  aurora::gx::set_frame_interpolation_fps(targetFps);
#else
  (void)targetFps;
#endif
}
uint32_t aurora_get_frame_interpolation_fps() {
#ifdef AURORA_ENABLE_GX
  return aurora::gx::frame_interpolation_fps();
#else
  return 0;
#endif
}
void aurora_request_frame_capture(uint32_t frame, const char* outputPath) {
  aurora::g_captureOutputPath = outputPath != nullptr ? outputPath : "frame_capture.bmp";
  aurora::g_captureFrame.store(frame, std::memory_order_release);
}
bool aurora_flush_efb_copies_to_ram() {
#ifdef AURORA_ENABLE_GX
  if (!aurora::gfx::efb_ram::has_pending()) {
    return true;
  }
  // This finalizes the frame still being recorded, on the producer thread, so join the whole cycle
  // first: the encode phase owns the previous passes, EFB targets and image pool.
  aurora::wait_for_frame_worker();
  // The renderer is about to submit a prefix of the active frame. Its resumed
  // suffix cannot safely be replayed against the same mutable EFB resources.
  aurora::gx::mark_frame_interpolation_replay_unsafe();
  aurora::gx::fifo::drain();
  if (!aurora::gfx::efb_ram::prepare_downloads()) return false;
  const wgpu::CommandEncoderDescriptor encoderDescriptor{
      .label = "GX CPU-visible EFB copy encoder",
  };
  auto encoder = aurora::webgpu::g_device.CreateCommandEncoder(&encoderDescriptor);
  aurora::gfx::end_batch(encoder);
  aurora::gfx::render(encoder);
  aurora::gfx::efb_ram::encode_downloads(encoder);
  const wgpu::CommandBufferDescriptor commandDescriptor{
      .label = "GX CPU-visible EFB copy command buffer",
  };
  const auto commandBuffer = encoder.Finish(&commandDescriptor);
  {
    std::lock_guard submitLock(aurora::g_queueSubmitMutex);
    aurora::webgpu::g_queue.Submit(1, &commandBuffer);
  }
  const bool copied = aurora::gfx::efb_ram::complete_downloads();
  aurora::gfx::after_submit();
  const bool resumed = aurora::gfx::resume_frame();
  return copied && resumed;
#else
  return true;
#endif
}
bool aurora_flush_efb_copy_to_ram(void* dest) {
#ifdef AURORA_ENABLE_GX
  if (dest == nullptr || !aurora::gfx::efb_ram::has_pending(dest)) {
    return false;
  }

  // See aurora_flush_efb_copies_to_ram: this encodes the in-progress frame on
  // the producer thread, so the worker's overlapped encode has to be finished.
  aurora::wait_for_frame_worker();
  // Preserve the requested output cadence by duplicating the completed native
  // image instead of replaying this split frame.
  aurora::gx::mark_frame_interpolation_replay_unsafe();
  aurora::gx::fifo::drain();
  if (!aurora::gfx::efb_ram::prepare_downloads(dest)) return false;
  const wgpu::CommandEncoderDescriptor encoderDescriptor{
      .label = "GX demanded EFB copy encoder",
  };
  auto encoder = aurora::webgpu::g_device.CreateCommandEncoder(&encoderDescriptor);
  aurora::gfx::end_batch(encoder);
  aurora::gfx::render(encoder);
  aurora::gfx::efb_ram::encode_downloads(encoder, dest);
  const wgpu::CommandBufferDescriptor commandDescriptor{
      .label = "GX demanded EFB copy command buffer",
  };
  const auto commandBuffer = encoder.Finish(&commandDescriptor);
  {
    std::lock_guard submitLock(aurora::g_queueSubmitMutex);
    aurora::webgpu::g_queue.Submit(1, &commandBuffer);
  }
  const bool copied = aurora::gfx::efb_ram::complete_downloads();
  aurora::gfx::after_submit();
  const bool resumed = aurora::gfx::resume_frame();
  return copied && resumed;
#else
  (void)dest;
  return true;
#endif
}
AuroraBackend aurora_get_backend() { return aurora::g_config.desiredBackend; }
const AuroraBackend* aurora_get_available_backends(size_t* count) {
  if (count != nullptr) {
    *count = aurora::PreferredBackendOrder.size();
  }
  return aurora::PreferredBackendOrder.data();
}
void aurora_set_log_level(AuroraLogLevel level) { aurora::g_config.logLevel = level; }
void aurora_set_pause_on_focus_lost(bool value) { aurora::g_config.pauseOnFocusLost = value; }
void aurora_set_disable_copy_filter(bool disabled) { aurora::g_config.disableCopyFilter = disabled; }
bool aurora_get_disable_copy_filter() { return aurora::g_config.disableCopyFilter; }
void aurora_set_stereo_stop_at_display_copy(bool enabled) { aurora::gfx::set_stereo_stop_at_display_copy(enabled); }
bool aurora_get_stereo_stop_at_display_copy() { return aurora::gfx::get_stereo_stop_at_display_copy(); }
void aurora_set_stereo_skip_copy_clears(bool enabled) { aurora::gfx::set_stereo_skip_copy_clears(enabled); }
bool aurora_get_stereo_skip_copy_clears() { return aurora::gfx::get_stereo_skip_copy_clears(); }
void aurora_set_stereo_single_pass_eyes(bool enabled) { aurora::gfx::set_stereo_single_pass_eyes(enabled); }
bool aurora_get_stereo_single_pass_eyes() { return aurora::gfx::get_stereo_single_pass_eyes(); }
void aurora_set_stereo_multiview(bool enabled) { aurora::gfx::stereo_multiview::set_requested(enabled); }
bool aurora_get_stereo_multiview() { return aurora::gfx::stereo_multiview::requested(); }
bool aurora_stereo_multiview_available() {
  return aurora::gfx::stereo_multiview::kApiAvailable && aurora::gfx::stereo_multiview::supported();
}
void aurora_set_gx_deindex_vertices(bool enabled) { aurora::gfx::set_gx_deindex_vertices(enabled); }
bool aurora_get_gx_deindex_vertices() { return aurora::gfx::get_gx_deindex_vertices(); }
void aurora_set_gx_geometry_cache_mb(uint32_t mb) { aurora::gfx::set_geometry_buffer_capacity_mb(mb); }
void aurora_request_geometry_cache_clear(void) { aurora::gx::geometry_cache::request_clear(); }
void aurora_set_gx_native_vertex_input(bool enabled) { aurora::gfx::set_gx_native_vertex_input(enabled); }
void aurora_set_stereo_foveation(uint32_t level) {
  aurora::gfx::set_stereo_foveation(std::min(level, aurora::gfx::foveation::kLevelCount - 1));
}
uint32_t aurora_get_stereo_foveation() { return aurora::gfx::get_stereo_foveation(); }
bool aurora_stereo_foveation_available() { return aurora::webgpu::fdm::available(); }
void aurora_set_stereo_hud_screen(bool enabled, float width, float distance) {
  aurora::gfx::set_stereo_hud_screen(enabled, width, distance);
}
bool aurora_get_stereo_hud_screen_enabled() { return aurora::gfx::get_stereo_hud_screen_enabled(); }
bool aurora_get_stereo_screen_aspects(float* pictureAspect, float* snapshotAspect) {
  const float picture = aurora::g_stereoPictureAspect.load(std::memory_order_relaxed);
  const float snapshot = aurora::g_stereoSnapshotAspect.load(std::memory_order_relaxed);
  if (pictureAspect == nullptr || snapshotAspect == nullptr || !(picture > 0.f) || !(snapshot > 0.f)) {
    return false;
  }
  *pictureAspect = picture;
  *snapshotAspect = snapshot;
  return true;
}
void aurora_set_stereo_mirror_view(AuroraStereoMirrorView view) { aurora::gfx::set_stereo_mirror_view(view); }
void aurora_set_stereo_display_active(bool active) {
  aurora::g_stereoDisplayActive.store(active, std::memory_order_release);
}
void aurora_set_display_layer_visible(bool visible) {
  aurora::g_displayLayerVisible.store(visible, std::memory_order_release);
}
AuroraStereoMirrorView aurora_get_stereo_mirror_view() { return aurora::gfx::get_stereo_mirror_view(); }
void aurora_set_background_input(bool value) {
  aurora::g_config.allowJoystickBackgroundEvents = value;
  aurora::window::set_background_input(value);
}
void aurora_set_display_mode(AuroraDisplayMode mode) { aurora::window::set_display_mode(mode); }
AuroraDisplayMode aurora_get_display_mode() { return aurora::window::get_display_mode(); }
void aurora_enable_vsync(bool enabled) {
  aurora::webgpu::set_vsync_enabled(enabled);
  // Applied by the render thread at its next frame boundary, with the presenter idle.
  aurora::request_surface_reconfigure();
}
SDL_Window* aurora_get_window() { return aurora::window::get_sdl_window(); }
void aurora_set_metalfx_spatial(bool enabled) { aurora::g_metalfxRequested.store(enabled); }
bool aurora_get_metalfx_spatial() { return aurora::g_metalfxRequested.load(); }
bool aurora_is_metalfx_spatial_supported() { return aurora::g_metalfxSupported.load(); }
AuroraMetalFXStatus aurora_get_metalfx_status() { return aurora::g_metalfxStatus.load(); }
