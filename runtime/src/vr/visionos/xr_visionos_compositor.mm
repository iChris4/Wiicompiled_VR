// SPDX-License-Identifier: GPL-3.0-or-later
//
// The CompositorServices, ARKit and Metal half of the visionOS OpenXR
// provider: frames and drawables, the device pose and hands, and the render
// passes that put the runtime's layers onto the compositor's drawable.
//
// CompositorServices composites exactly one thing: the drawable the app
// renders for the frame. There is no quad layer and no retained layer, so
// every OpenXR layer the runtime submits is drawn into the drawable here: a
// projection layer as a full-view textured triangle pair sampling the eye's
// swapchain image (the swapchain images are IOSurfaces, wrapped in an
// MTLTexture in the swapchain's sRGB format, so a UNORM image Aurora wrote is
// decoded exactly as an OpenXR runtime would decode an sRGB swapchain), and a
// quad layer as a textured rectangle placed in the world with the eye's
// projection. Depth is written too, a constant for a projection layer and the
// quad's own for a quad, so the compositor can reproject the image for the
// head's motion between render and display.

#include "xr_visionos_internal.h"

#include <mach/mach_time.h>
#include <time.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <functional>
#include <limits>
#include <memory>
#include <mutex>
#include <utility>

namespace mkw::vr::visionos {

// ---------------------------------------------------------------------------
// Time

int64_t NowNanos() noexcept {
    // mach_absolute_time in nanoseconds: the clock behind cp_time_t and the
    // CFTimeInterval timestamps ARKit and CACurrentMediaTime speak.
    return static_cast<int64_t>(clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
}

int64_t CpTimeToNanos(cp_time_t time) noexcept {
    return SecondsToNanos(cp_time_to_cf_time_interval(time));
}

int64_t MonotonicMinusXrTimeNanos() noexcept {
    // libc++'s steady_clock and the runtime's timespec conversions run on
    // CLOCK_MONOTONIC, which keeps counting through sleep where mach_absolute_time
    // does not; the two are related by an offset that only moves across a sleep.
    const int64_t monotonic = static_cast<int64_t>(clock_gettime_nsec_np(CLOCK_MONOTONIC));
    const int64_t xr = NowNanos();
    return monotonic - xr;
}

// ---------------------------------------------------------------------------
// Poses

XrPosef IdentityPose() noexcept { return {{0.0f, 0.0f, 0.0f, 1.0f}, {0.0f, 0.0f, 0.0f}}; }

XrPosef PoseFromMatrix(const simd_float4x4& matrix) noexcept {
    // Orthonormalize the rotation before extracting the quaternion: a tracked
    // pose may carry a little scale/skew from float error.
    simd_float3 x = simd_normalize(matrix.columns[0].xyz);
    simd_float3 y = matrix.columns[1].xyz;
    simd_float3 z = simd_normalize(simd_cross(x, y));
    y = simd_normalize(simd_cross(z, x));
    const simd_float3x3 rotation = simd_matrix(x, y, z);
    const simd_quatf q = simd_quaternion(rotation);
    XrPosef pose{};
    pose.orientation = {q.vector.x, q.vector.y, q.vector.z, q.vector.w};
    pose.position = {matrix.columns[3].x, matrix.columns[3].y, matrix.columns[3].z};
    return pose;
}

simd_float4x4 MatrixFromPose(const XrPosef& pose) noexcept {
    const simd_quatf q = simd_quaternion(pose.orientation.x, pose.orientation.y, pose.orientation.z, pose.orientation.w);
    simd_float4x4 matrix = simd_matrix4x4(simd_normalize(q));
    matrix.columns[3] = simd_make_float4(pose.position.x, pose.position.y, pose.position.z, 1.0f);
    return matrix;
}

simd_float4x4 Inverse(const simd_float4x4& matrix) noexcept { return simd_inverse(matrix); }

// ---------------------------------------------------------------------------
// Logging

namespace {
std::mutex g_errorMutex;
std::string g_lastError;

// The GPU's side of each composited frame, which neither the pacing thread's timings nor the
// frame timing CompositorServices hands out show: a frame the GPU finishes after its rendering
// deadline is shown a refresh late, the previous image reprojected for the head alone, so the
// race lurches while head tracking stays smooth. Written by Metal's completion handlers,
// logged by EndFrame (LogGpuDeadlines).
struct GpuDeadlines {
    std::atomic<uint32_t> frames{0};
    std::atomic<uint32_t> late{0};
    std::atomic<int64_t> worstLateNanos{0};
    std::atomic<int64_t> leastSpareNanos{std::numeric_limits<int64_t>::max()};
    std::atomic<int64_t> longestSpanNanos{0};
    // Sums over the frames, for means: the time left before the deadline (negative when late), the
    // window visionOS allows (deadline minus optimal input time), and the frame's work (submission
    // start to the GPU's end); with the shortest window and the longest work.
    std::atomic<int64_t> spareSumNanos{0};
    std::atomic<int64_t> windowSumNanos{0};
    std::atomic<int64_t> shortestWindowNanos{std::numeric_limits<int64_t>::max()};
    std::atomic<int64_t> workSumNanos{0};
    std::atomic<int64_t> longestWorkNanos{0};
    std::atomic<int64_t> leadNanos{0};
};
GpuDeadlines g_gpuDeadlines;
int64_t g_gpuLogStartNanos = 0; // the pacing thread's

template <typename Better>
void AtomicKeep(std::atomic<int64_t>& target, int64_t value, Better better) noexcept {
    int64_t current = target.load(std::memory_order_relaxed);
    while (better(value, current) && !target.compare_exchange_weak(current, value, std::memory_order_relaxed)) {
    }
}

// How long before the optimal input time a frame starts (BeginFrame), beyond the third of a display
// period every frame gets. The eyes' GPU time and the worker's pickup jitter by a few milliseconds
// (9 to 10 ms of GPU for a headset image that usually takes 6, a pickup behind a game frame's encode),
// which at 100 Hz is more than that third leaves. So the lead follows the frames: a frame that
// misses its deadline, or comes within kLeadNearMiss of it, adds a step, and it leaks away at
// kLeadLeakPerSecond while frames have room. A miss by more than half a period is a stall (loading,
// a shader compile), which no lead covers, and adds nothing. BeginFrame caps the lead at one period,
// where a frame starts as soon as the one before it has ended.
constexpr int64_t kLeadMissStep = 750'000;
constexpr int64_t kLeadNearMiss = 300'000;
constexpr int64_t kLeadNearMissStep = 250'000;
constexpr int64_t kLeadLeakPerSecond = 10'000;
constexpr int64_t kLeadExtraMax = 12'000'000;
std::atomic<int64_t> g_leadExtraNanos{0};

void AdjustFrameLead(int64_t past, int64_t period) noexcept {
    int64_t step = 0;
    if (past > 0 && past < period / 2) {
        step = kLeadMissStep;
    } else if (past <= 0 && -past < kLeadNearMiss) {
        step = kLeadNearMissStep;
    }
    if (step == 0) {
        return;
    }
    int64_t current = g_leadExtraNanos.load(std::memory_order_relaxed);
    while (!g_leadExtraNanos.compare_exchange_weak(current, std::min(current + step, kLeadExtraMax),
                                                   std::memory_order_relaxed)) {
    }
}

void NoteGpuFrame(CFTimeInterval start, CFTimeInterval end, CFTimeInterval deadline, CFTimeInterval optimalInput,
                  CFTimeInterval submissionStart) noexcept {
    auto& stats = g_gpuDeadlines;
    stats.frames.fetch_add(1, std::memory_order_relaxed);
    const int64_t past = SecondsToNanos(end - deadline);
    // The window from the optimal input time to the deadline is one display period.
    AdjustFrameLead(past, SecondsToNanos(deadline - optimalInput));
    if (past > 0) {
        stats.late.fetch_add(1, std::memory_order_relaxed);
        AtomicKeep(stats.worstLateNanos, past, std::greater<>());
    } else {
        AtomicKeep(stats.leastSpareNanos, -past, std::less<>());
    }
    AtomicKeep(stats.longestSpanNanos, SecondsToNanos(end - start), std::greater<>());
    stats.spareSumNanos.fetch_add(-past, std::memory_order_relaxed);
    const int64_t window = SecondsToNanos(deadline - optimalInput);
    stats.windowSumNanos.fetch_add(window, std::memory_order_relaxed);
    AtomicKeep(stats.shortestWindowNanos, window, std::less<>());
    const int64_t work = SecondsToNanos(end - submissionStart);
    stats.workSumNanos.fetch_add(work, std::memory_order_relaxed);
    AtomicKeep(stats.longestWorkNanos, work, std::greater<>());
}

// --fpslog (MKW_FPSLOG=1, GameStorage.swift): each frame's times, so the GPU line can say where its
// slowest frame lost them. On the NowNanos clock. The composite's completion handler and a listener
// on each eye image's release event (Aurora's copy into it done on the GPU) fill them in; the last
// of them to run records the frame.
struct FrameProbe {
    int64_t submissionStart = 0;
    int64_t committed = 0;
    int64_t deadline = 0;
    std::atomic<int64_t> eyesDone{0};
    std::atomic<int64_t> gpuStart{0};
    std::atomic<int64_t> gpuEnd{0};
    std::atomic<int> pending{0};
};
// The window's slowest frame, its times after its submission started.
struct SlowestFrame {
    int64_t work = 0;
    int64_t committed = 0;
    int64_t eyesDone = 0;
    int64_t gpuStart = 0;
    int64_t deadline = 0;
};
std::mutex g_slowestFrameMutex;
SlowestFrame g_slowestFrame;

bool FrameProbesEnabled() noexcept {
    static const bool enabled = [] {
        const char* value = std::getenv("MKW_FPSLOG");
        return value != nullptr && value[0] == '1';
    }();
    return enabled;
}

MTLSharedEventListener* FrameProbeListener() {
    static MTLSharedEventListener* listener = [] {
        dispatch_queue_attr_t attributes =
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        return [[MTLSharedEventListener alloc]
            initWithDispatchQueue:dispatch_queue_create("org.wiicompiled.frame-probe", attributes)];
    }();
    return listener;
}

void FinishFrameProbe(const std::shared_ptr<FrameProbe>& probe) noexcept {
    if (probe->pending.fetch_sub(1) != 1) {
        return;
    }
    const int64_t gpuEnd = probe->gpuEnd.load();
    if (gpuEnd == 0) {
        return; // the composite failed
    }
    const int64_t start = probe->submissionStart;
    const int64_t work = gpuEnd - start;
    std::lock_guard lock(g_slowestFrameMutex);
    if (work > g_slowestFrame.work) {
        const int64_t eyesDone = probe->eyesDone.load();
        g_slowestFrame = {
            .work = work,
            .committed = probe->committed - start,
            .eyesDone = eyesDone != 0 ? eyesDone - start : 0,
            .gpuStart = probe->gpuStart.load() - start,
            .deadline = probe->deadline - start,
        };
    }
}

// Every 5 s while frames come late, every minute otherwise.
void LogGpuDeadlines() noexcept {
    const int64_t now = NowNanos();
    if (g_gpuLogStartNanos == 0) {
        g_gpuLogStartNanos = now;
        return;
    }
    const int64_t elapsed = now - g_gpuLogStartNanos;
    auto& stats = g_gpuDeadlines;
    if (elapsed < 5'000'000'000 || (stats.late.load(std::memory_order_relaxed) == 0 && elapsed < 60'000'000'000)) {
        return;
    }
    g_gpuLogStartNanos = now;
    const uint32_t frames = stats.frames.exchange(0, std::memory_order_relaxed);
    const uint32_t late = stats.late.exchange(0, std::memory_order_relaxed);
    const int64_t worst = stats.worstLateNanos.exchange(0, std::memory_order_relaxed);
    const int64_t spare = stats.leastSpareNanos.exchange(std::numeric_limits<int64_t>::max(), std::memory_order_relaxed);
    const int64_t span = stats.longestSpanNanos.exchange(0, std::memory_order_relaxed);
    const int64_t spareSum = stats.spareSumNanos.exchange(0, std::memory_order_relaxed);
    const int64_t windowSum = stats.windowSumNanos.exchange(0, std::memory_order_relaxed);
    const int64_t shortestWindow =
        stats.shortestWindowNanos.exchange(std::numeric_limits<int64_t>::max(), std::memory_order_relaxed);
    const int64_t workSum = stats.workSumNanos.exchange(0, std::memory_order_relaxed);
    const int64_t longestWork = stats.longestWorkNanos.exchange(0, std::memory_order_relaxed);
    if (frames == 0) {
        return;
    }
    const auto ms = [](int64_t nanos) { return static_cast<double>(nanos) / 1e6; };
    if (FrameProbesEnabled()) {
        SlowestFrame slowest;
        {
            std::lock_guard lock(g_slowestFrameMutex);
            slowest = std::exchange(g_slowestFrame, SlowestFrame{});
        }
        if (slowest.work > 0) {
            Log("GPU slowest frame %.2f ms from its start: composite committed at %.2f ms, eyes done on the GPU at "
                "%.2f ms, composite on the GPU from %.2f ms, deadline at %.2f ms",
                ms(slowest.work), ms(slowest.committed), ms(slowest.eyesDone), ms(slowest.gpuStart),
                ms(slowest.deadline));
        }
    }
    Log("GPU %.1f s: %u frames, %u finished after their rendering deadline (worst %.2f ms past); closest on time "
        "%.2f ms before it, %.2f ms before it on average; longest composite %.2f ms | window from the optimal input "
        "time to the deadline %.2f ms on average, %.2f ms at least; frames started %.2f ms before the optimal input "
        "time and took %.2f ms on average to the GPU's end, %.2f ms at most",
        static_cast<double>(elapsed) / 1e9, frames, late, ms(worst),
        spare == std::numeric_limits<int64_t>::max() ? 0.0 : ms(spare), ms(spareSum / frames), ms(span),
        ms(windowSum / frames), shortestWindow == std::numeric_limits<int64_t>::max() ? 0.0 : ms(shortestWindow),
        ms(stats.leadNanos.load(std::memory_order_relaxed)), ms(workSum / frames), ms(longestWork));
}

// Nanoseconds as Mach absolute time ticks, the unit of cp_time_t.
uint64_t NanosToMachTicks(int64_t nanos) noexcept {
    static const mach_timebase_info_data_t timebase = [] {
        mach_timebase_info_data_t info{};
        mach_timebase_info(&info);
        return info;
    }();
    if (nanos <= 0 || timebase.numer == 0) {
        return 0;
    }
    return static_cast<uint64_t>(nanos) * timebase.denom / timebase.numer;
}
} // namespace

void Log(const char* format, ...) {
    char buffer[1024];
    va_list args;
    va_start(args, format);
    vsnprintf(buffer, sizeof(buffer), format, args);
    va_end(args);
    NSLog(@"[mkw-visionos] %s", buffer);
}

void SetLastError(const std::string& message) {
    std::lock_guard lock(g_errorMutex);
    g_lastError = message;
    Log("%s", message.c_str());
}

} // namespace mkw::vr::visionos

const char* xr_visionos_last_error(void) {
    static thread_local std::string copy;
    std::lock_guard lock(mkw::vr::visionos::g_errorMutex);
    copy = mkw::vr::visionos::g_lastError;
    return copy.c_str();
}

namespace mkw::vr::visionos {

// ---------------------------------------------------------------------------
// Shaders. Compiled at start-up from source: Metal's shading language is
// compiled by the system, so no metallib has to travel with the build.

namespace {

constexpr const char* kShaderSource = R"MSL(
#include <metal_stdlib>
using namespace metal;

struct Uniforms {
    float4x4 mvp;      // layer corner (-0.5..0.5, z 0) -> clip
    float4 uvRect;     // u0 v0 u1 v1 of the source rectangle
    float constantDepth; // NDC depth written when >= 0 (projection layers), else the transformed one
};

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

vertex VertexOut layer_vertex(uint vid [[vertex_id]], constant Uniforms& u [[buffer(0)]]) {
    const float2 corners[4] = { float2(-0.5, -0.5), float2(0.5, -0.5), float2(-0.5, 0.5), float2(0.5, 0.5) };
    const float2 c = corners[vid];
    VertexOut out;
    out.position = u.mvp * float4(c.x, c.y, 0.0, 1.0);
    if (u.constantDepth >= 0.0) {
        out.position.z = u.constantDepth * out.position.w;
    }
    // Texture rows run top to bottom; the layer's top edge (c.y = +0.5) samples v0.
    out.uv = float2(mix(u.uvRect.x, u.uvRect.z, c.x + 0.5), mix(u.uvRect.w, u.uvRect.y, c.y + 0.5));
    return out;
}

fragment float4 layer_fragment(VertexOut in [[stage_in]], texture2d<float> image [[texture(0)]],
                               sampler s [[sampler(0)]]) {
    return image.sample(s, in.uv);
}

// A layer without XR_COMPOSITION_LAYER_BLEND_TEXTURE_SOURCE_ALPHA_BIT is opaque: OpenXR ignores
// its texture's alpha. The eye images' alpha is whatever the game's TEV left there (the held
// Bullet Bill's body ends its alpha stages at zero), and the drawable's alpha is what a mixed
// immersion space blends the room through, so it is written as 1 here.
fragment float4 layer_fragment_opaque(VertexOut in [[stage_in]], texture2d<float> image [[texture(0)]],
                                      sampler s [[sampler(0)]]) {
    return float4(image.sample(s, in.uv).rgb, 1.0);
}

// An eye drawn through a rasterization rate map (a foveated layer) is warped: its texture holds
// the map's logical screen at full density where the wearer looked and coarser around it. The
// layer's coordinate (uvRect is the whole image, 0..1) is a point of that screen, which the map's
// decoder turns into the physical pixel holding it.
struct RateMapImage {
    float2 screenSize;  // the logical screen, in pixels
    float2 physicalMax; // the centre of the last physical pixel the map lays it out in
    float2 texelSize;   // 1 / the texture's size
};

static float2 rate_mapped_uv(float2 uv, constant rasterization_rate_map_data& map, constant RateMapImage& image) {
    rasterization_rate_map_decoder decoder(map);
    const float2 physical = decoder.map_screen_to_physical_coordinates(uv * image.screenSize);
    // Kept off the texels beyond the physical size, which the eye never draws.
    return clamp(physical, float2(0.5), image.physicalMax) * image.texelSize;
}

fragment float4 layer_fragment_mapped(VertexOut in [[stage_in]], texture2d<float> image [[texture(0)]],
                                      sampler s [[sampler(0)]],
                                      constant rasterization_rate_map_data& map [[buffer(0)]],
                                      constant RateMapImage& mapped [[buffer(1)]]) {
    return image.sample(s, rate_mapped_uv(in.uv, map, mapped));
}

fragment float4 layer_fragment_opaque_mapped(VertexOut in [[stage_in]], texture2d<float> image [[texture(0)]],
                                             sampler s [[sampler(0)]],
                                             constant rasterization_rate_map_data& map [[buffer(0)]],
                                             constant RateMapImage& mapped [[buffer(1)]]) {
    return float4(image.sample(s, rate_mapped_uv(in.uv, map, mapped)).rgb, 1.0);
}
)MSL";

struct RateMapImage {
    simd_float2 screenSize;
    simd_float2 physicalMax;
    simd_float2 texelSize;
};

struct Uniforms {
    simd_float4x4 mvp;
    simd_float4 uvRect;
    float constantDepth;
    float padding[3];
};

// Distance a projection layer's pixels are said to sit at, for the compositor's
// positional reprojection. OpenXR runtimes without a depth layer assume a fixed
// distance too; a diorama or a cockpit both live a few metres out.
constexpr float kProjectionLayerDepthMeters = 3.0f;

// Where the black around the layers is said to sit when the room is not shown
// ([vr] passthrough off). A mixed-immersion space shows the room wherever the
// drawable's depth is 0, the reverse-Z infinity, whatever its alpha (deciding in
// tiles, so a cleared margin around the layers was left as a staircase), so an
// opaque frame's backdrop is cleared to this distance's depth instead. The layers
// draw over it whatever their depth (m_depthState passes always).
constexpr float kOpaqueBackdropMeters = 100.0f;

// The depth to clear a view to: infinity (0) when the room shows through the
// cleared drawable, kOpaqueBackdropMeters through `projection` otherwise.
double ClearDepth(const simd_float4x4& projection, bool alphaBlend) noexcept {
    if (alphaBlend) {
        return 0.0;
    }
    const simd_float4 clip = simd_mul(projection, simd_make_float4(0.0f, 0.0f, -kOpaqueBackdropMeters, 1.0f));
    const float depth = clip.w > 0.0f ? clip.z / clip.w : 0.0f;
    // A far plane nearer than the backdrop would put it out of range: keep it just in front.
    return depth > 0.0f && depth <= 1.0f ? depth : 1e-6;
}

simd_float4x4 Scale(float x, float y, float z) noexcept {
    return simd_matrix(simd_make_float4(x, 0, 0, 0), simd_make_float4(0, y, 0, 0), simd_make_float4(0, 0, z, 0),
                       simd_make_float4(0, 0, 0, 1));
}

// The eye's frustum as OpenXR expresses it, read off the compositor's own
// projection so the two can never disagree about a sign or an order.
XrFovf FovFromProjection(const simd_float4x4& p) noexcept {
    // Column-major: p.columns[c][r]. For an off-axis perspective (right, up, back):
    //   p00 = 2/(r-l), p20 = (r+l)/(r-l), p11 = 2/(t-b), p21 = (t+b)/(t-b), tangents at unit depth.
    const float p00 = p.columns[0][0];
    const float p20 = p.columns[2][0];
    const float p11 = p.columns[1][1];
    const float p21 = p.columns[2][1];
    XrFovf fov{-0.785f, 0.785f, 0.785f, -0.785f};
    if (std::fabs(p00) > 1.0e-6f && std::fabs(p11) > 1.0e-6f) {
        const float width = 2.0f / p00;
        const float sum_x = p20 * width;
        const float height = 2.0f / p11;
        const float sum_y = p21 * height;
        const float left = (sum_x - width) * 0.5f;
        const float right = (sum_x + width) * 0.5f;
        const float bottom = (sum_y - height) * 0.5f;
        const float top = (sum_y + height) * 0.5f;
        fov.angleLeft = std::atan(left);
        fov.angleRight = std::atan(right);
        fov.angleUp = std::atan(top);
        fov.angleDown = std::atan(bottom);
    }
    return fov;
}

cp_drawable_t FirstDrawable(cp_frame_t frame) {
    if (@available(visionOS 26.0, *)) {
        cp_drawable_array_t drawables = cp_frame_query_drawables(frame);
        if (drawables == nullptr || cp_drawable_array_get_count(drawables) == 0) {
            return nullptr;
        }
        return cp_drawable_array_get_drawable(drawables, 0);
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return cp_frame_query_drawable(frame);
#pragma clang diagnostic pop
}

// ---------------------------------------------------------------------------
// Foveation. A foveated layer ([vr] foveation) hands out, with each drawable, one
// rasterization rate map per texture: the view is a larger logical screen drawn into a
// smaller texture, at full density where the wearer looks and coarser around it.

// The map of a drawable's texture, nil on an unfoveated layer.
id<MTLRasterizationRateMap> RateMapFor(cp_drawable_t drawable, size_t textureIndex) {
    return textureIndex < cp_drawable_get_rasterization_rate_map_count(drawable)
               ? cp_drawable_get_rasterization_rate_map(drawable, textureIndex)
               : nil;
}

// What the run log last said of each view's map, on the pacing thread: the sizes are logged
// when first seen and when they change (the physical size may follow the render quality).
struct FoveationSeen {
    NSUInteger textureWidth = 0, textureHeight = 0;
    NSUInteger screenWidth = 0, screenHeight = 0;
    NSUInteger physicalWidth = 0, physicalHeight = 0;
    uint32_t unloggedChanges = 0;
    int64_t loggedNanos = 0;
};
std::array<FoveationSeen, kViewCount> g_foveationSeen;

void NoteFoveation(size_t viewIndex, cp_drawable_t drawable, id<MTLTexture> color, const MTLViewport& viewport,
                   id<MTLRasterizationRateMap> map, id<MTLDevice> device) {
    if (viewIndex >= g_foveationSeen.size()) {
        return;
    }
    FoveationSeen& seen = g_foveationSeen[viewIndex];
    const MTLSize screen = map.screenSize;
    const MTLSize physical = [map physicalSizeForLayer:0];
    if (seen.textureWidth == color.width && seen.textureHeight == color.height && seen.screenWidth == screen.width &&
        seen.screenHeight == screen.height && seen.physicalWidth == physical.width &&
        seen.physicalHeight == physical.height) {
        return;
    }
    const bool first = seen.loggedNanos == 0;
    seen.textureWidth = color.width;
    seen.textureHeight = color.height;
    seen.screenWidth = screen.width;
    seen.screenHeight = screen.height;
    seen.physicalWidth = physical.width;
    seen.physicalHeight = physical.height;
    const int64_t now = NowNanos();
    if (!first && now - seen.loggedNanos < 1'000'000'000) {
        ++seen.unloggedChanges;
        return;
    }
    const MTLSize granularity = map.physicalGranularity;
    Log("foveation, view %zu: texture %lux%lu, viewport %.0fx%.0f at (%.0f, %.0f), %zu map(s) with %lu layer(s), "
        "screen %lux%lu, physical %lux%lu, granularity %lux%lu, map on the compositor's device: %s; %u change(s) "
        "not logged since the last line",
        viewIndex, static_cast<unsigned long>(color.width), static_cast<unsigned long>(color.height), viewport.width,
        viewport.height, viewport.originX, viewport.originY, cp_drawable_get_rasterization_rate_map_count(drawable),
        static_cast<unsigned long>(map.layerCount), static_cast<unsigned long>(screen.width),
        static_cast<unsigned long>(screen.height), static_cast<unsigned long>(physical.width),
        static_cast<unsigned long>(physical.height), static_cast<unsigned long>(granularity.width),
        static_cast<unsigned long>(granularity.height), map.device == device ? "yes" : "no", seen.unloggedChanges);
    seen.unloggedChanges = 0;
    seen.loggedNanos = now;
}

} // namespace

// ---------------------------------------------------------------------------

Compositor& Compositor::Get() {
    static Compositor compositor;
    return compositor;
}

Compositor::Compositor() = default;

void Compositor::SetLayerRenderer(cp_layer_renderer_t renderer) {
    std::lock_guard lock(m_mutex);
    if (renderer != m_renderer) {
        ++m_rendererGeneration;
    }
    m_renderer = renderer;
    m_viewsSeen = false;
    // The rate maps stay until the new space's first drawable replaces them, so the writer's eyes
    // keep their size from one race's space to the next; an older map still decodes what it drew.
}

id<MTLRasterizationRateMap> Compositor::NewestRateMap(size_t view) {
    std::lock_guard lock(m_mutex);
    return view < m_rateMaps.size() ? m_rateMaps[view] : nil;
}

bool Compositor::Foveated() {
    std::lock_guard lock(m_mutex);
    return m_rateMaps[0] != nil;
}

cp_layer_renderer_t Compositor::LayerRenderer() const noexcept {
    std::lock_guard lock(m_mutex);
    return m_renderer;
}

LayerState Compositor::State() const noexcept {
    cp_layer_renderer_t renderer;
    {
        std::lock_guard lock(m_mutex);
        renderer = m_renderer;
    }
    if (renderer == nullptr) {
        return LayerState::Invalidated;
    }
    switch (cp_layer_renderer_get_state(renderer)) {
    case cp_layer_renderer_state_running:
        return LayerState::Running;
    case cp_layer_renderer_state_paused:
        return LayerState::Paused;
    default:
        return LayerState::Invalidated;
    }
}

bool Compositor::EnsureMetal() {
    if (m_device != nil && m_queue != nil) {
        return true;
    }
    m_device = MTLCreateSystemDefaultDevice();
    if (m_device == nil) {
        SetLastError("no Metal device");
        return false;
    }
    m_queue = [m_device newCommandQueue];
    m_queue.label = @"WiiCompiled compositor";
    m_compositeEvent = [m_device newSharedEvent];
    m_compositeEvent.label = @"WiiCompiled composite done";
    MTLSamplerDescriptor* sampler = [MTLSamplerDescriptor new];
    sampler.minFilter = MTLSamplerMinMagFilterLinear;
    sampler.magFilter = MTLSamplerMinMagFilterLinear;
    sampler.sAddressMode = MTLSamplerAddressModeClampToEdge;
    sampler.tAddressMode = MTLSamplerAddressModeClampToEdge;
    m_sampler = [m_device newSamplerStateWithDescriptor:sampler];
    MTLDepthStencilDescriptor* depth = [MTLDepthStencilDescriptor new];
    depth.depthCompareFunction = MTLCompareFunctionAlways;
    depth.depthWriteEnabled = YES;
    m_depthState = [m_device newDepthStencilStateWithDescriptor:depth];
    return m_queue != nil;
}

bool Compositor::EnsurePipelines(MTLPixelFormat color, MTLPixelFormat depth) {
    if (m_opaquePipeline != nil && m_pipelineColor == color && m_pipelineDepth == depth) {
        return true;
    }
    NSError* error = nil;
    id<MTLLibrary> library = [m_device newLibraryWithSource:[NSString stringWithUTF8String:kShaderSource]
                                                    options:nil
                                                      error:&error];
    if (library == nil) {
        SetLastError(std::string("compositor shader compilation failed: ") +
                     (error != nil ? error.localizedDescription.UTF8String : "unknown"));
        return false;
    }
    MTLRenderPipelineDescriptor* descriptor = [MTLRenderPipelineDescriptor new];
    descriptor.vertexFunction = [library newFunctionWithName:@"layer_vertex"];
    descriptor.fragmentFunction = [library newFunctionWithName:@"layer_fragment_opaque"];
    descriptor.colorAttachments[0].pixelFormat = color;
    descriptor.depthAttachmentPixelFormat = depth;
    descriptor.label = @"WiiCompiled layer (opaque)";
    m_opaquePipeline = [m_device newRenderPipelineStateWithDescriptor:descriptor error:&error];
    if (m_opaquePipeline == nil) {
        SetLastError(std::string("compositor pipeline failed: ") +
                     (error != nil ? error.localizedDescription.UTF8String : "unknown"));
        return false;
    }
    descriptor.fragmentFunction = [library newFunctionWithName:@"layer_fragment_opaque_mapped"];
    descriptor.label = @"WiiCompiled rate-mapped layer (opaque)";
    m_opaqueMappedPipeline = [m_device newRenderPipelineStateWithDescriptor:descriptor error:&error];
    if (m_opaqueMappedPipeline == nil) {
        SetLastError(std::string("compositor rate-mapped pipeline failed: ") +
                     (error != nil ? error.localizedDescription.UTF8String : "unknown"));
        return false;
    }
    // Premultiplied source-alpha blending, the OpenXR layer flag's semantics.
    descriptor.fragmentFunction = [library newFunctionWithName:@"layer_fragment"];
    descriptor.colorAttachments[0].blendingEnabled = YES;
    descriptor.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
    descriptor.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
    descriptor.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    descriptor.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    descriptor.label = @"WiiCompiled layer (blended)";
    m_blendPipeline = [m_device newRenderPipelineStateWithDescriptor:descriptor error:&error];
    if (m_blendPipeline == nil) {
        SetLastError(std::string("compositor blend pipeline failed: ") +
                     (error != nil ? error.localizedDescription.UTF8String : "unknown"));
        return false;
    }
    descriptor.fragmentFunction = [library newFunctionWithName:@"layer_fragment_mapped"];
    descriptor.label = @"WiiCompiled rate-mapped layer (blended)";
    m_blendMappedPipeline = [m_device newRenderPipelineStateWithDescriptor:descriptor error:&error];
    if (m_blendMappedPipeline == nil) {
        SetLastError(std::string("compositor rate-mapped blend pipeline failed: ") +
                     (error != nil ? error.localizedDescription.UTF8String : "unknown"));
        return false;
    }
    m_pipelineColor = color;
    m_pipelineDepth = depth;
    return true;
}

// ---------------------------------------------------------------------------
// ARKit

bool Compositor::StartTracking() {
    if (m_trackingStarted.load()) {
        return true;
    }
    std::lock_guard lock(m_mutex);
    if (m_trackingStarted.load()) {
        return true;
    }
    if (m_renderer == nullptr) {
        SetLastError("no layer renderer: the immersive space is not open");
        return false;
    }
    m_arSession = ar_session_create();
    ar_data_providers_t providers = ar_data_providers_create();
    if (ar_world_tracking_provider_is_supported()) {
        ar_world_tracking_configuration_t config = ar_world_tracking_configuration_create();
        m_worldTracking = ar_world_tracking_provider_create(config);
        ar_data_providers_add_data_provider(providers, m_worldTracking);
    } else {
        SetLastError("world tracking is not supported here");
    }
    if (ar_hand_tracking_provider_is_supported()) {
        ar_hand_tracking_configuration_t config = ar_hand_tracking_configuration_create();
        m_handTracking = ar_hand_tracking_provider_create(config);
        ar_data_providers_add_data_provider(providers, m_handTracking);
        m_leftHand = ar_hand_anchor_create();
        m_rightHand = ar_hand_anchor_create();
        m_leftHandAt = ar_hand_anchor_create();
        m_rightHandAt = ar_hand_anchor_create();
    }
    m_deviceAnchor = ar_device_anchor_create();
    // Hand tracking asks the wearer once; the answer only decides whether the
    // hands reach the game. Running the session before the answer is fine: the
    // provider stays paused until it is allowed.
    std::atomic_bool* authorized = &m_handTrackingAuthorized;
    ar_session_request_authorization(m_arSession, ar_authorization_type_hand_tracking,
                                     ^(ar_authorization_results_t results, ar_error_t error) {
                                         if (error != nullptr || results == nullptr) {
                                             return;
                                         }
                                         ar_authorization_results_enumerate_results(
                                             results, ^bool(ar_authorization_result_t result) {
                                                 if (ar_authorization_result_get_authorization_type(result) ==
                                                         ar_authorization_type_hand_tracking &&
                                                     ar_authorization_result_get_status(result) ==
                                                         ar_authorization_status_allowed) {
                                                     authorized->store(true);
                                                 }
                                                 return true;
                                             });
                                     });
    ar_session_run(m_arSession, providers);
    m_trackingGeneration = m_rendererGeneration;
    m_trackingStarted.store(true);
    Log("ARKit session running (world tracking %s, hand tracking %s)", m_worldTracking ? "on" : "off",
        m_handTracking ? "requested" : "unsupported");
    return true;
}

bool Compositor::EnsureTracking() {
    bool current = false;
    {
        std::lock_guard lock(m_mutex);
        if (m_renderer == nullptr) {
            return false;
        }
        current = m_trackingStarted.load() && m_trackingGeneration == m_rendererGeneration;
    }
    if (current) {
        return true;
    }
    // A later space: the session ARKit ran for the last one ended with it.
    StopTracking();
    return StartTracking();
}

void Compositor::StopTracking() {
    std::lock_guard lock(m_mutex);
    if (m_arSession != nullptr) {
        ar_session_stop(m_arSession);
    }
    m_arSession = nullptr;
    m_worldTracking = nullptr;
    m_handTracking = nullptr;
    m_deviceAnchor = nullptr;
    m_leftHand = nullptr;
    m_rightHand = nullptr;
    m_leftHandAt = nullptr;
    m_rightHandAt = nullptr;
    m_trackingStarted.store(false);
}

bool Compositor::DevicePose(int64_t timeNanos, simd_float4x4& worldFromDevice) noexcept {
    std::lock_guard lock(m_mutex);
    if (m_worldTracking == nullptr || m_deviceAnchor == nullptr ||
        ar_data_provider_get_state(m_worldTracking) != ar_data_provider_state_running) {
        return false;
    }
    const ar_device_anchor_query_status_t status = ar_world_tracking_provider_query_device_anchor_at_timestamp(
        m_worldTracking, NanosToSeconds(timeNanos), m_deviceAnchor);
    if (status != ar_device_anchor_query_status_success || !ar_trackable_anchor_is_tracked(m_deviceAnchor)) {
        return false;
    }
    worldFromDevice = ar_anchor_get_origin_from_anchor_transform(m_deviceAnchor);
    return true;
}

namespace {
HandJointSample JointSample(ar_hand_skeleton_t skeleton, const simd_float4x4& worldFromAnchor,
                            ar_hand_skeleton_joint_name_t name) noexcept {
    HandJointSample sample{};
    if (skeleton == nullptr) {
        return sample;
    }
    ar_skeleton_joint_t joint = ar_hand_skeleton_get_joint_named(skeleton, name);
    if (joint == nullptr) {
        return sample;
    }
    const simd_float4x4 anchorFromJoint = ar_skeleton_joint_get_anchor_from_joint_transform(joint);
    const simd_float4x4 worldFromJoint = simd_mul(worldFromAnchor, anchorFromJoint);
    sample.position = worldFromJoint.columns[3].xyz;
    sample.orientation = simd_normalize(simd_quaternion(worldFromJoint));
    sample.tracked = ar_skeleton_joint_is_tracked(joint);
    return sample;
}

// ARKit's joint for each XR_HAND_JOINT_*_EXT slot but the palm, which ARKit
// does not have. ARKit's "knuckle" is the metacarpophalangeal joint (OpenXR's
// proximal), its "intermediate base" and "intermediate tip" the two
// interphalangeal ones (OpenXR's intermediate and distal); the thumb's chain
// starts at its knuckle, which stands for OpenXR's thumb metacarpal.
struct JointName {
    XrHandJointEXT slot;
    ar_hand_skeleton_joint_name_t name;
};
constexpr std::array<JointName, kHandJointCount - 1> kJointNames{{
    {XR_HAND_JOINT_WRIST_EXT, ar_hand_skeleton_joint_name_wrist},
    {XR_HAND_JOINT_THUMB_METACARPAL_EXT, ar_hand_skeleton_joint_name_thumb_knuckle},
    {XR_HAND_JOINT_THUMB_PROXIMAL_EXT, ar_hand_skeleton_joint_name_thumb_intermediate_base},
    {XR_HAND_JOINT_THUMB_DISTAL_EXT, ar_hand_skeleton_joint_name_thumb_intermediate_tip},
    {XR_HAND_JOINT_THUMB_TIP_EXT, ar_hand_skeleton_joint_name_thumb_tip},
    {XR_HAND_JOINT_INDEX_METACARPAL_EXT, ar_hand_skeleton_joint_name_index_finger_metacarpal},
    {XR_HAND_JOINT_INDEX_PROXIMAL_EXT, ar_hand_skeleton_joint_name_index_finger_knuckle},
    {XR_HAND_JOINT_INDEX_INTERMEDIATE_EXT, ar_hand_skeleton_joint_name_index_finger_intermediate_base},
    {XR_HAND_JOINT_INDEX_DISTAL_EXT, ar_hand_skeleton_joint_name_index_finger_intermediate_tip},
    {XR_HAND_JOINT_INDEX_TIP_EXT, ar_hand_skeleton_joint_name_index_finger_tip},
    {XR_HAND_JOINT_MIDDLE_METACARPAL_EXT, ar_hand_skeleton_joint_name_middle_finger_metacarpal},
    {XR_HAND_JOINT_MIDDLE_PROXIMAL_EXT, ar_hand_skeleton_joint_name_middle_finger_knuckle},
    {XR_HAND_JOINT_MIDDLE_INTERMEDIATE_EXT, ar_hand_skeleton_joint_name_middle_finger_intermediate_base},
    {XR_HAND_JOINT_MIDDLE_DISTAL_EXT, ar_hand_skeleton_joint_name_middle_finger_intermediate_tip},
    {XR_HAND_JOINT_MIDDLE_TIP_EXT, ar_hand_skeleton_joint_name_middle_finger_tip},
    {XR_HAND_JOINT_RING_METACARPAL_EXT, ar_hand_skeleton_joint_name_ring_finger_metacarpal},
    {XR_HAND_JOINT_RING_PROXIMAL_EXT, ar_hand_skeleton_joint_name_ring_finger_knuckle},
    {XR_HAND_JOINT_RING_INTERMEDIATE_EXT, ar_hand_skeleton_joint_name_ring_finger_intermediate_base},
    {XR_HAND_JOINT_RING_DISTAL_EXT, ar_hand_skeleton_joint_name_ring_finger_intermediate_tip},
    {XR_HAND_JOINT_RING_TIP_EXT, ar_hand_skeleton_joint_name_ring_finger_tip},
    {XR_HAND_JOINT_LITTLE_METACARPAL_EXT, ar_hand_skeleton_joint_name_little_finger_metacarpal},
    {XR_HAND_JOINT_LITTLE_PROXIMAL_EXT, ar_hand_skeleton_joint_name_little_finger_knuckle},
    {XR_HAND_JOINT_LITTLE_INTERMEDIATE_EXT, ar_hand_skeleton_joint_name_little_finger_intermediate_base},
    {XR_HAND_JOINT_LITTLE_DISTAL_EXT, ar_hand_skeleton_joint_name_little_finger_intermediate_tip},
    {XR_HAND_JOINT_LITTLE_TIP_EXT, ar_hand_skeleton_joint_name_little_finger_tip},
}};

void ReadHand(ar_hand_anchor_t anchor, uint32_t handIndex, HandSample& sample) noexcept {
    sample = {};
    if (anchor == nullptr || !ar_trackable_anchor_is_tracked(anchor)) {
        return;
    }
    sample.tracked = true;
    const CFTimeInterval stamp = ar_anchor_get_timestamp(anchor);
    sample.timeNanos = stamp > 0.0 ? SecondsToNanos(stamp) : NowNanos();
    sample.worldFromAnchor = ar_anchor_get_origin_from_anchor_transform(anchor);
    ar_hand_skeleton_t skeleton = ar_hand_anchor_get_hand_skeleton(anchor);
    for (const JointName& entry : kJointNames) {
        sample.joints[static_cast<size_t>(entry.slot)] = JointSample(skeleton, sample.worldFromAnchor, entry.name);
    }
    // The palm: the middle of the hand, between the wrist and the middle
    // finger's knuckle (where HandFrame puts the grip too), with HandAxes'
    // orientation: OpenXR's -Z towards the fingers and +Y out of the back of
    // the hand. Estimated joints serve too, as they do for every other joint.
    // The other joints keep ARKit's own axes (+X along the bone), which nothing
    // reads, but the held item faces along the palm's -Z.
    const HandJointSample& wrist = sample.wrist();
    const HandJointSample& knuckle = sample.middleKnuckle();
    HandJointSample& palm = sample.joints[XR_HAND_JOINT_PALM_EXT];
    palm.tracked = wrist.tracked && knuckle.tracked;
    palm.position = (wrist.position + knuckle.position) * 0.5f;
    simd_float3x3 worldFromHand;
    palm.orientation = HandAxes(sample, handIndex, worldFromHand) ? simd_normalize(simd_quaternion(worldFromHand))
                                                                  : wrist.orientation;
}
} // namespace

void Compositor::Hands(std::array<HandSample, 2>& hands) noexcept {
    std::lock_guard lock(m_mutex);
    hands = {};
    if (m_handTracking == nullptr || m_leftHand == nullptr || m_rightHand == nullptr ||
        ar_data_provider_get_state(m_handTracking) != ar_data_provider_state_running) {
        return;
    }
    // The latest anchors are consumed by this call; a frame without a new one
    // keeps the previous sample, which the caller holds.
    if (!ar_hand_tracking_provider_get_latest_anchors(m_handTracking, m_leftHand, m_rightHand)) {
        return;
    }
    ReadHand(m_leftHand, 0, hands[0]);
    ReadHand(m_rightHand, 1, hands[1]);
}

bool Compositor::HandsAt(int64_t timeNanos, std::array<HandSample, 2>& hands) noexcept {
    std::lock_guard lock(m_mutex);
    hands = {};
    if (m_handTracking == nullptr || m_leftHandAt == nullptr || m_rightHandAt == nullptr ||
        ar_data_provider_get_state(m_handTracking) != ar_data_provider_state_running) {
        return false;
    }
    if (ar_hand_tracking_provider_query_anchors_at_timestamp(m_handTracking, NanosToSeconds(timeNanos), m_leftHandAt,
                                                             m_rightHandAt) != ar_hand_anchor_query_status_success) {
        return false;
    }
    ReadHand(m_leftHandAt, 0, hands[0]);
    ReadHand(m_rightHandAt, 1, hands[1]);
    // The anchors carry the time they were measured at; the sample stands for
    // the time it was asked for.
    for (HandSample& hand : hands) {
        if (hand.tracked) {
            hand.timeNanos = timeNanos;
        }
    }
    return true;
}

// ---------------------------------------------------------------------------
// Frames

void Compositor::ReadViewGeometry(cp_drawable_t drawable) {
    const size_t count = std::min<size_t>(cp_drawable_get_view_count(drawable), kViewCount);
    for (size_t i = 0; i < count; ++i) {
        cp_view_t view = cp_drawable_get_view(drawable, i);
        ViewGeometry& geometry = m_views[i];
        geometry.deviceFromView = cp_view_get_transform(view);
        const simd_float4x4 projection =
            cp_drawable_compute_projection(drawable, cp_axis_direction_convention_right_up_back, i);
        geometry.fov = FovFromProjection(projection);
        cp_view_texture_map_t map = cp_view_get_view_texture_map(view);
        const MTLViewport viewport = cp_view_texture_map_get_viewport(map);
        const size_t textureIndex = cp_view_texture_map_get_texture_index(map);
        geometry.width = static_cast<uint32_t>(std::lround(viewport.width));
        geometry.height = static_cast<uint32_t>(std::lround(viewport.height));
        if (geometry.width == 0 || geometry.height == 0) {
            id<MTLTexture> texture = cp_drawable_get_color_texture(drawable, textureIndex);
            geometry.width = static_cast<uint32_t>(texture.width);
            geometry.height = static_cast<uint32_t>(texture.height);
        }
        id<MTLRasterizationRateMap> rateMap = RateMapFor(drawable, textureIndex);
        // The writer draws its next eyes through these (xr_visionos_view_rate_map).
        m_rateMaps[i] = rateMap;
        if (rateMap != nil) {
            // A foveated layer's viewport is the map's logical screen, more pixels than an eye
            // image should have. The eye is as large as the drawable's texture instead, which the
            // layer allocates for its maximum render quality: every physical size its maps can
            // take fits in it.
            id<MTLTexture> texture = cp_drawable_get_color_texture(drawable, textureIndex);
            const MTLSize physical = [rateMap physicalSizeForLayer:0];
            geometry.width = static_cast<uint32_t>(std::max<NSUInteger>(texture.width, physical.width));
            geometry.height = static_cast<uint32_t>(std::max<NSUInteger>(texture.height, physical.height));
        }
        geometry.valid = true;
    }
    if (count == 1) {
        m_views[1] = m_views[0];
        m_rateMaps[1] = m_rateMaps[0];
    }
    m_viewsSeen = true;
}

std::array<ViewGeometry, kViewCount> Compositor::ViewGeometries() {
    {
        std::lock_guard lock(m_mutex);
        if (m_viewsSeen) {
            return m_views;
        }
    }
    // Nothing has been drawn yet: take one frame, read its drawable, and present
    // it empty so the compositor's frame accounting stays whole.
    int64_t display = 0;
    int64_t period = 0;
    if (WaitFrame(display, period) && BeginFrame()) {
        EndFrame({}, true);
    }
    std::lock_guard lock(m_mutex);
    return m_views;
}

bool Compositor::WaitFrame(int64_t& predictedDisplayNanos, int64_t& predictedPeriodNanos) {
    cp_layer_renderer_t renderer;
    bool leftover = false;
    {
        std::lock_guard lock(m_mutex);
        renderer = m_renderer;
        leftover = m_frame != nullptr;
        predictedPeriodNanos = m_periodNanos;
    }
    if (leftover) {
        // A frame left open (the caller's protocol broke): present it empty first.
        Log("WaitFrame with a frame still open; presenting it empty");
        EndFrame({}, true);
    }
    if (renderer == nullptr || cp_layer_renderer_get_state(renderer) != cp_layer_renderer_state_running) {
        return false;
    }
    // Blocks until the compositor wants the next frame: this is the display pacing.
    cp_frame_t frame = cp_layer_renderer_query_next_frame(renderer);
    if (frame == nullptr) {
        return false;
    }
    cp_frame_timing_t timing = cp_frame_predict_timing(frame);
    if (timing == nullptr) {
        // No timing means the layer went away underneath us; the frame is dropped.
        return false;
    }
    cp_frame_start_update(frame);
    const int64_t presentation = CpTimeToNanos(cp_frame_timing_get_presentation_time(timing));
    std::lock_guard lock(m_mutex);
    if (m_lastPresentationNanos != 0 && presentation > m_lastPresentationNanos) {
        const int64_t delta = presentation - m_lastPresentationNanos;
        // One frame's worth of movement between two predicted deadlines, kept to the
        // headset's plausible refresh range (100 Hz to 45 Hz).
        if (delta >= 9'000'000 && delta <= 23'000'000) {
            m_periodNanos = delta;
        }
    }
    m_lastPresentationNanos = presentation;
    m_frameRenderer = renderer;
    m_frame = frame;
    m_timing = timing;
    predictedDisplayNanos = presentation;
    predictedPeriodNanos = m_periodNanos;
    return true;
}

bool Compositor::BeginFrame() {
    cp_frame_t frame;
    cp_frame_timing_t timing;
    {
        std::lock_guard lock(m_mutex);
        frame = m_frame;
        timing = m_timing;
    }
    if (frame == nullptr) {
        return false;
    }
    cp_frame_end_update(frame);
    // The compositor's advice for when to sample the pose and start submitting is placed so that a
    // frame of the usual length ends just at the rendering deadline: frames finished within a tenth of
    // a millisecond of it whatever the eyes cost (2026-11-29), and any jitter in the eyes' encode or
    // GPU time made one late, which the compositor then shows a refresh late. The frame starts a third
    // of a display period earlier, which leaves that much margin, for that much more pose prediction,
    // and earlier still while frames keep missing (g_leadExtraNanos), up to a whole period.
    const cp_time_t optimalInput = cp_frame_timing_get_optimal_input_time(timing);
    const int64_t leak = std::max<int64_t>(kLeadLeakPerSecond * m_periodNanos / 1'000'000'000, 1);
    int64_t extra = g_leadExtraNanos.load(std::memory_order_relaxed);
    while (extra > 0 && !g_leadExtraNanos.compare_exchange_weak(extra, std::max<int64_t>(extra - leak, 0),
                                                                std::memory_order_relaxed)) {
    }
    const int64_t lead = std::min(m_periodNanos / 3 + extra, m_periodNanos);
    const uint64_t leadTicks = NanosToMachTicks(lead);
    g_gpuDeadlines.leadNanos.store(lead, std::memory_order_relaxed);
    cp_time_wait_until(cp_time_t{optimalInput.cp_mach_abs_time > leadTicks ? optimalInput.cp_mach_abs_time - leadTicks
                                                                           : optimalInput.cp_mach_abs_time});
    m_submissionStartNanos = NowNanos();
    cp_frame_start_submission(frame);
    cp_drawable_t drawable = FirstDrawable(frame);
    std::lock_guard lock(m_mutex);
    m_drawable = drawable;
    if (drawable == nullptr) {
        // The layer paused or went away between the two calls (the Digital Crown closing
        // the space mid-race). A frame without a drawable is already over: ending its
        // submission is a CompositorServices assertion, which aborted the game, so it is
        // only dropped, as Apple's CompositorServices sample does.
        m_frame = nullptr;
        m_timing = nullptr;
        m_frameRenderer = nullptr;
        return false;
    }
    // The drawable's timing supersedes the prediction made at query time.
    m_timing = cp_drawable_get_frame_timing(drawable);
    m_lastPresentationNanos = CpTimeToNanos(cp_frame_timing_get_presentation_time(m_timing));
    ReadViewGeometry(drawable);
    ApplyRenderQuality(m_frameRenderer != nullptr ? m_frameRenderer : m_renderer);
    return true;
}

// A foveated layer's eyes are as large as its rate maps' physical size, which visionOS 26 sets from
// the layer's render quality. The render scale multiplies the system's default quality, so 1.0
// gives the size visionOS picks itself and lower values cheaper eyes, still at full density where
// the wearer looks relative to the rest. The layer's configured maximum (ImmersiveGameView.swift)
// caps it. Asked again for each new layer renderer (a new space) and whenever the scale changes.
void Compositor::ApplyRenderQuality(cp_layer_renderer_t renderer) {
    const float defaultQuality = m_defaultRenderQuality.load();
    if (renderer == nullptr || defaultQuality <= 0.0f || m_rateMaps[0] == nil) {
        return;
    }
    if (__builtin_available(visionOS 26.0, *)) {
        const float maxQuality =
            cp_layer_renderer_configuration_get_max_render_quality(cp_layer_renderer_get_configuration(renderer));
        const float ceiling = maxQuality > 0.0f ? std::min(maxQuality, 1.0f) : 1.0f;
        const float quality = std::clamp(defaultQuality * m_renderScale.load(), 0.0f, ceiling);
        if (renderer == m_qualityRenderer && std::fabs(quality - m_appliedRenderQuality) < 0.001f) {
            return;
        }
        m_qualityRenderer = renderer;
        m_appliedRenderQuality = quality;
        cp_layer_renderer_set_render_quality(renderer, quality);
        Log("render quality %.3f (the default %.3f times the render scale %.2f, at most %.3f)", quality,
            defaultQuality, m_renderScale.load(), ceiling);
    }
}

void Compositor::PresentEmpty(cp_frame_t frame, cp_drawable_t drawable, bool alphaBlend) {
    if (!EnsureMetal()) {
        cp_frame_end_submission(frame);
        return;
    }
    id<MTLCommandBuffer> commandBuffer = [m_queue commandBuffer];
    const size_t textures = cp_drawable_get_texture_count(drawable);
    // Both eyes share their near and far planes; the first view's projection serves.
    const double clearDepth =
        ClearDepth(cp_drawable_compute_projection(drawable, cp_axis_direction_convention_right_up_back, 0), alphaBlend);
    for (size_t i = 0; i < textures; ++i) {
        MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
        id<MTLTexture> color = cp_drawable_get_color_texture(drawable, i);
        id<MTLTexture> depth = cp_drawable_get_depth_texture(drawable, i);
        pass.colorAttachments[0].texture = color;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, alphaBlend ? 0 : 1);
        if (depth != nil) {
            pass.depthAttachment.texture = depth;
            pass.depthAttachment.loadAction = MTLLoadActionClear;
            pass.depthAttachment.storeAction = MTLStoreActionStore;
            pass.depthAttachment.clearDepth = clearDepth;
        }
        if (color.textureType == MTLTextureType2DArray) {
            pass.renderTargetArrayLength = color.arrayLength;
        }
        id<MTLRenderCommandEncoder> encoder = [commandBuffer renderCommandEncoderWithDescriptor:pass];
        [encoder endEncoding];
    }
    cp_drawable_encode_present(drawable, commandBuffer);
    [commandBuffer commit];
    cp_frame_end_submission(frame);
}

void Compositor::EndFrame(const std::vector<ComposedLayer>& layers, bool alphaBlend) {
    cp_frame_t frame;
    cp_drawable_t drawable;
    cp_frame_timing_t timing;
    // Keeps the frame's renderer alive until this function has ended its submission.
    cp_layer_renderer_t frameRenderer;
    {
        std::lock_guard lock(m_mutex);
        frame = m_frame;
        drawable = m_drawable;
        timing = m_timing;
        frameRenderer = m_frameRenderer;
        m_frame = nullptr;
        m_drawable = nullptr;
        m_timing = nullptr;
        m_frameRenderer = nullptr;
    }
    (void)frameRenderer;
    if (frame == nullptr) {
        return;
    }
    if (drawable == nullptr) {
        // BeginFrame never ran (WaitFrame alone, then EndFrame): open and close the
        // submission so the frame is consumed.
        cp_frame_end_update(frame);
        cp_frame_start_submission(frame);
        drawable = FirstDrawable(frame);
        if (drawable == nullptr) {
            // No drawable: the layer went away (the space closed). Such a frame is
            // already over; ending its submission is a CompositorServices assertion.
            return;
        }
        timing = cp_drawable_get_frame_timing(drawable);
    }
    // The pose the compositor should assume the frame was rendered for. Set even
    // for an empty frame: it is what lets the compositor keep the last image
    // steady in the world while nothing new arrives.
    simd_float4x4 worldFromDevice = matrix_identity_float4x4;
    const int64_t presentation = timing != nullptr ? CpTimeToNanos(cp_frame_timing_get_presentation_time(timing))
                                                   : NowNanos();
    const bool posed = DevicePose(presentation, worldFromDevice);
    {
        std::lock_guard lock(m_mutex);
        if (posed && m_deviceAnchor != nullptr) {
            cp_drawable_set_device_anchor(drawable, m_deviceAnchor);
        }
    }
    if (layers.empty() || !posed) {
        PresentEmpty(frame, drawable, alphaBlend);
        return;
    }
    if (!EnsureMetal()) {
        cp_frame_end_submission(frame);
        return;
    }
    id<MTLTexture> firstColor = cp_drawable_get_color_texture(drawable, 0);
    id<MTLTexture> firstDepth = cp_drawable_get_depth_texture(drawable, 0);
    if (!EnsurePipelines(firstColor.pixelFormat, firstDepth != nil ? firstDepth.pixelFormat : MTLPixelFormatInvalid)) {
        PresentEmpty(frame, drawable, alphaBlend);
        return;
    }
    id<MTLCommandBuffer> commandBuffer = [m_queue commandBuffer];
    commandBuffer.label = @"WiiCompiled frame";
    DrawLayers(drawable, commandBuffer, layers, alphaBlend, worldFromDevice);
    // The writer's next eyes wait on the GPU for this (xr_visionos_last_composite_fence): a
    // composite sharing the GPU with them, after eyes that ran late, took 5 to 7 ms instead of 1
    // and missed its deadline by that much. Should the buffer fail, its completion releases the
    // value from the CPU, so no waiter is held for good.
    const uint64_t compositeSerial = ++m_compositeSerial;
    id<MTLSharedEvent> compositeEvent = m_compositeEvent;
    if (compositeEvent != nil) {
        [commandBuffer encodeSignalEvent:compositeEvent value:compositeSerial];
        [commandBuffer addCompletedHandler:^(id<MTLCommandBuffer>) {
            if (compositeEvent.signaledValue < compositeSerial) {
                compositeEvent.signaledValue = compositeSerial;
            }
        }];
    }
    cp_drawable_encode_present(drawable, commandBuffer);
    if (timing != nullptr) {
        // This buffer waits for the eyes Aurora rendered (DrawLayers' event waits), so its end is
        // when the whole frame is done on the GPU.
        const CFTimeInterval deadline = cp_time_to_cf_time_interval(cp_frame_timing_get_rendering_deadline(timing));
        const CFTimeInterval optimalInput =
            cp_time_to_cf_time_interval(cp_frame_timing_get_optimal_input_time(timing));
        const CFTimeInterval submissionStart = static_cast<double>(m_submissionStartNanos) / 1e9;
        std::shared_ptr<FrameProbe> probe;
        if (FrameProbesEnabled()) {
            probe = std::make_shared<FrameProbe>();
            probe->submissionStart = m_submissionStartNanos;
            probe->deadline = CpTimeToNanos(cp_frame_timing_get_rendering_deadline(timing));
            int events = 0;
            for (const ComposedLayer& layer : layers) {
                if (layer.kind == ComposedLayer::Kind::Projection) {
                    for (const ComposedLayer::Image& image : layer.images) {
                        events += image.writeEvent != nil ? 1 : 0;
                    }
                }
            }
            probe->pending.store(events + 1);
            for (const ComposedLayer& layer : layers) {
                if (layer.kind != ComposedLayer::Kind::Projection) {
                    continue;
                }
                for (const ComposedLayer::Image& image : layer.images) {
                    if (image.writeEvent == nil) {
                        continue;
                    }
                    [image.writeEvent notifyListener:FrameProbeListener()
                                             atValue:image.writeValue
                                               block:^(id<MTLSharedEvent>, uint64_t) {
                                                   AtomicKeep(probe->eyesDone, NowNanos(), std::greater<>());
                                                   FinishFrameProbe(probe);
                                               }];
                }
            }
        }
        [commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> buffer) {
            if (buffer.status == MTLCommandBufferStatusCompleted) {
                NoteGpuFrame(buffer.GPUStartTime, buffer.GPUEndTime, deadline, optimalInput, submissionStart);
                if (probe) {
                    probe->gpuStart.store(SecondsToNanos(buffer.GPUStartTime));
                    probe->gpuEnd.store(SecondsToNanos(buffer.GPUEndTime));
                }
            }
            if (probe) {
                FinishFrameProbe(probe);
            }
        }];
        if (probe) {
            probe->committed = NowNanos();
        }
    }
    [commandBuffer commit];
    if (compositeEvent != nil) {
        m_compositeCommitted.store(compositeSerial);
    }
    LogGpuDeadlines();
    cp_frame_end_submission(frame);
}

void Compositor::DrawLayers(cp_drawable_t drawable, id<MTLCommandBuffer> commandBuffer,
                            const std::vector<ComposedLayer>& layers, bool alphaBlend,
                            const simd_float4x4& worldFromDevice) {
    // Every wait first: Metal orders them before the encoders that follow.
    for (const ComposedLayer& layer : layers) {
        for (const ComposedLayer::Image& image : layer.images) {
            if (image.writeEvent != nil) {
                [commandBuffer encodeWaitForEvent:image.writeEvent value:image.writeValue];
            }
        }
    }

    const size_t viewCount = std::min<size_t>(cp_drawable_get_view_count(drawable), kViewCount);
    const size_t textureCount = cp_drawable_get_texture_count(drawable);
    std::vector<bool> cleared(textureCount, false);
    const simd_float4x4 deviceFromWorld = simd_inverse(worldFromDevice);

    for (size_t viewIndex = 0; viewIndex < viewCount; ++viewIndex) {
        cp_view_t view = cp_drawable_get_view(drawable, viewIndex);
        cp_view_texture_map_t map = cp_view_get_view_texture_map(view);
        const size_t textureIndex = cp_view_texture_map_get_texture_index(map);
        const size_t slice = cp_view_texture_map_get_slice_index(map);
        const MTLViewport viewport = cp_view_texture_map_get_viewport(map);
        id<MTLTexture> color = cp_drawable_get_color_texture(drawable, textureIndex);
        id<MTLTexture> depth = cp_drawable_get_depth_texture(drawable, textureIndex);
        const simd_float4x4 projection =
            cp_drawable_compute_projection(drawable, cp_axis_direction_convention_right_up_back, viewIndex);
        const simd_float4x4 deviceFromView = cp_view_get_transform(view);
        const simd_float4x4 viewFromWorld = simd_mul(simd_inverse(deviceFromView), deviceFromWorld);
        // On a foveated layer the view is drawn through this frame's map: the viewport is
        // then the map's logical screen and the GPU fits it into the smaller texture.
        id<MTLRasterizationRateMap> rateMap = RateMapFor(drawable, textureIndex);
        if (rateMap != nil) {
            NoteFoveation(viewIndex, drawable, color, viewport, rateMap, m_device);
        }

        MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.rasterizationRateMap = rateMap;
        pass.colorAttachments[0].texture = color;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        pass.colorAttachments[0].slice = slice;
        if (depth != nil) {
            pass.depthAttachment.texture = depth;
            pass.depthAttachment.storeAction = MTLStoreActionStore;
            pass.depthAttachment.slice = slice;
        }
        // A shared texture holds both views side by side; the first pass clears it whole.
        const bool first = textureIndex < cleared.size() && !cleared[textureIndex] && color.textureType != MTLTextureType2DArray;
        const bool firstSlice = color.textureType == MTLTextureType2DArray;
        if (first || firstSlice) {
            pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, alphaBlend ? 0 : 1);
            if (depth != nil) {
                pass.depthAttachment.loadAction = MTLLoadActionClear;
                pass.depthAttachment.clearDepth = ClearDepth(projection, alphaBlend);
            }
            if (textureIndex < cleared.size()) {
                cleared[textureIndex] = true;
            }
        } else {
            pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
            if (depth != nil) {
                pass.depthAttachment.loadAction = MTLLoadActionLoad;
            }
        }
        id<MTLRenderCommandEncoder> encoder = [commandBuffer renderCommandEncoderWithDescriptor:pass];
        encoder.label = viewIndex == 0 ? @"left eye" : @"right eye";
        [encoder setViewport:viewport];
        if (rateMap == nil) {
            [encoder setScissorRect:MTLScissorRect{static_cast<NSUInteger>(viewport.originX),
                                                   static_cast<NSUInteger>(viewport.originY),
                                                   static_cast<NSUInteger>(viewport.width),
                                                   static_cast<NSUInteger>(viewport.height)}];
        }
        // A foveated view has its texture to itself (the dedicated layout,
        // ImmersiveGameView.swift), so the default scissor, the whole target, is the view.
        [encoder setDepthStencilState:m_depthState];
        [encoder setFragmentSamplerState:m_sampler atIndex:0];
        [encoder setCullMode:MTLCullModeNone];

        for (const ComposedLayer& layer : layers) {
            const ComposedLayer::Image& image =
                layer.kind == ComposedLayer::Kind::Projection ? layer.images[std::min<size_t>(viewIndex, kViewCount - 1)]
                                                              : layer.images[0];
            if (image.texture == nil) {
                continue;
            }
            Uniforms uniforms{};
            const bool rateMapped = image.rateMap != nil && image.rateMapData != nil;
            if (rateMapped) {
                // The map's logical screen is the whole eye, wherever in the texture it landed.
                uniforms.uvRect = simd_make_float4(0.0f, 0.0f, 1.0f, 1.0f);
            } else {
                const float u0 = static_cast<float>(image.rect.offset.x) / static_cast<float>(image.texture.width);
                const float v0 = static_cast<float>(image.rect.offset.y) / static_cast<float>(image.texture.height);
                const float u1 = static_cast<float>(image.rect.offset.x + image.rect.extent.width) /
                                 static_cast<float>(image.texture.width);
                const float v1 = static_cast<float>(image.rect.offset.y + image.rect.extent.height) /
                                 static_cast<float>(image.texture.height);
                uniforms.uvRect = simd_make_float4(u0, v0, u1, v1);
            }
            if (layer.kind == ComposedLayer::Kind::Projection) {
                // The eye was rendered from image.worldFromLayer with image.fov. The image
                // is placed in the world where that frustum cuts a plane
                // kProjectionLayerDepthMeters away, and drawn from this frame's own pose:
                // a frame the runtime shows again while the game lags the display, or one
                // whose predicted pose the head has since left, stays where it was
                // rendered instead of following the head (the judder of a head-locked
                // quad). The depth written is the plane's, for the compositor's own
                // late reprojection.
                const float d = kProjectionLayerDepthMeters;
                const float left = d * std::tan(image.fov.angleLeft);
                const float right = d * std::tan(image.fov.angleRight);
                const float down = d * std::tan(image.fov.angleDown);
                const float up = d * std::tan(image.fov.angleUp);
                simd_float4x4 layerFromCorner = Scale(right - left, up - down, 1.0f);
                layerFromCorner.columns[3] = simd_make_float4((right + left) * 0.5f, (up + down) * 0.5f, -d, 1.0f);
                uniforms.mvp = simd_mul(projection, simd_mul(viewFromWorld, simd_mul(image.worldFromLayer, layerFromCorner)));
                uniforms.constantDepth = -1.0f;
            } else {
                simd_float4x4 worldFromQuad = image.worldFromLayer;
                if (layer.headLocked) {
                    worldFromQuad = simd_mul(worldFromDevice, image.worldFromLayer);
                }
                const simd_float4x4 quadScale = Scale(layer.quadWidth, layer.quadHeight, 1.0f);
                uniforms.mvp = simd_mul(projection, simd_mul(viewFromWorld, simd_mul(worldFromQuad, quadScale)));
                uniforms.constantDepth = -1.0f;
            }
            if (rateMapped) {
                const MTLSize screen = image.rateMap.screenSize;
                const MTLSize physical = [image.rateMap physicalSizeForLayer:0];
                const RateMapImage mapped{
                    .screenSize = simd_make_float2(static_cast<float>(screen.width), static_cast<float>(screen.height)),
                    .physicalMax = simd_make_float2(static_cast<float>(physical.width) - 0.5f,
                                                    static_cast<float>(physical.height) - 0.5f),
                    .texelSize = simd_make_float2(1.0f / static_cast<float>(image.texture.width),
                                                  1.0f / static_cast<float>(image.texture.height)),
                };
                [encoder setRenderPipelineState:layer.alphaBlend ? m_blendMappedPipeline : m_opaqueMappedPipeline];
                [encoder setFragmentBuffer:image.rateMapData offset:0 atIndex:0];
                [encoder setFragmentBytes:&mapped length:sizeof(mapped) atIndex:1];
            } else {
                [encoder setRenderPipelineState:layer.alphaBlend ? m_blendPipeline : m_opaquePipeline];
            }
            [encoder setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:0];
            [encoder setFragmentTexture:image.texture atIndex:0];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        }
        [encoder endEncoding];
    }

    // The reads are done once this command buffer has run: signal each image's
    // read event so the writer's next copy into it waits for us.
    for (const ComposedLayer& layer : layers) {
        for (const ComposedLayer::Image& image : layer.images) {
            if (image.readEvent != nil && image.readValue != 0) {
                [commandBuffer encodeSignalEvent:image.readEvent value:image.readValue];
            }
        }
    }
}

} // namespace mkw::vr::visionos
