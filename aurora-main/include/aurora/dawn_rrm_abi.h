// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <stdint.h>
// Versioned C ABI of Aurora's Metal patch for the Apple Vision Pro (patches/dawn/aurora_rrm.inc,
// applied by patches/dawn/apply_metal.py): the rasterization rate maps the patched Dawn draws
// Aurora's immersive eye render passes through, and a queue wait on a shared event.
// visionos/Build-VisionOSDawn.sh builds that Dawn, and AuroraDawnProvider.cmake defines
// AURORA_DAWN_RRM_ABI when the package carries it. Devices and texture views are WGPUDevice and
// WGPUTextureView handles; a map is an id<MTLRasterizationRateMap>, an event an id<MTLSharedEvent>.
//
// Version 2: AuroraDawnMetalQueueWaitForEvent.
#define AURORA_DAWN_RRM_ABI 2

#if defined(AURORA_DAWN_RRM_IMPLEMENTATION)
#define AURORA_DAWN_RRM_API DAWN_NATIVE_EXPORT
#else
#define AURORA_DAWN_RRM_API
#endif

#ifdef __cplusplus
extern "C" {
#endif
AURORA_DAWN_RRM_API uint32_t AuroraDawnRrmVersion(void);
// Every render pass begun after this call whose first color attachment is `view` is drawn through
// `map`, whose logical screen is `logicalWidth` x `logicalHeight` pixels: the pass starts with that
// screen as its viewport and scissor, and takes viewports and scissors in its pixels. A pass keeps
// the binding it was begun with, so the map may change from one frame to the next. NULL unbinds.
// The binding retains the map and the view until it is replaced or unbound. Returns 0, and leaves
// the view unbound, when the map is not the device's or the view is not of a single-sampled 2D
// texture at least the map's physical size.
AURORA_DAWN_RRM_API int AuroraDawnRrmBind(void* device, void* view, void* map, uint32_t logicalWidth,
                                          uint32_t logicalHeight);
// The GPU work of the next queue submission waits until `event` reaches `value`: the wait goes into
// Dawn's pending Metal command buffer now, ahead of the commands that submission records. (A shared
// texture's own fences only gate the first command that uses the texture.) The event is borrowed.
// Returns 0 when the device is lost.
AURORA_DAWN_RRM_API int AuroraDawnMetalQueueWaitForEvent(void* device, void* event, uint64_t value);
#ifdef __cplusplus
}
#endif
