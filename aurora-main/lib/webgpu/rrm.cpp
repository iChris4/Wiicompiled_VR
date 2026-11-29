#include "rrm.hpp"

#include "../internal.hpp"
#include "gpu.hpp"

#if defined(__APPLE__)
#include <CoreFoundation/CoreFoundation.h>
#endif

// AURORA_DAWN_RRM carries the ABI version of the Dawn package's Metal patch (AuroraDawnProvider.cmake).
#if defined(__APPLE__) && defined(AURORA_DAWN_RRM)
#include <aurora/dawn_rrm_abi.h>
static_assert(AURORA_DAWN_RRM == AURORA_DAWN_RRM_ABI,
              "The Dawn package's rasterization rate map ABI does not match include/aurora/dawn_rrm_abi.h");
#define AURORA_RRM_SUPPORTED 1
#endif

namespace aurora::webgpu::rrm {
namespace {
Module Log("aurora::webgpu::rrm");
} // namespace

bool available() noexcept {
#ifdef AURORA_RRM_SUPPORTED
  // A package whose library does not match its manifest would draw the eyes in the wrong pixels.
  static const bool matches = [] {
    const uint32_t version = AuroraDawnRrmVersion();
    if (version != AURORA_DAWN_RRM_ABI) {
      Log.error("Rasterization rate maps: Dawn's ABI is version {}, Aurora's {}; the eyes stay uniform", version,
                AURORA_DAWN_RRM_ABI);
      return false;
    }
    Log.info("Rasterization rate maps: available (ABI {})", version);
    return true;
  }();
  return matches;
#else
  return false;
#endif
}

bool bind(const wgpu::TextureView& view, void* map, uint32_t logicalWidth, uint32_t logicalHeight) noexcept {
#ifdef AURORA_RRM_SUPPORTED
  if (!available() || !view) {
    return false;
  }
  return AuroraDawnRrmBind(g_device.Get(), view.Get(), map, logicalWidth, logicalHeight) != 0;
#else
  (void)view;
  (void)map;
  (void)logicalWidth;
  (void)logicalHeight;
  return false;
#endif
}

bool queue_wait(void* event, uint64_t value) noexcept {
#ifdef AURORA_RRM_SUPPORTED
  if (!available() || event == nullptr) {
    return false;
  }
  return AuroraDawnMetalQueueWaitForEvent(g_device.Get(), event, value) != 0;
#else
  (void)event;
  (void)value;
  return false;
#endif
}

void* retain(void* map) noexcept {
#if defined(__APPLE__)
  if (map != nullptr) {
    CFRetain(static_cast<CFTypeRef>(map));
  }
#endif
  return map;
}

void release(void* map) noexcept {
#if defined(__APPLE__)
  if (map != nullptr) {
    CFRelease(static_cast<CFTypeRef>(map));
  }
#else
  (void)map;
#endif
}

} // namespace aurora::webgpu::rrm
