// Included only by a Dawn source tree patched for the Apple Vision Pro (apply_metal.py): rasterization
// rate maps for Aurora's foveated eye render passes. Implemented in metal/aurora_rrm.inc.
#pragma once
#include <cstdint>

#include "src/dawn/common/Ref.h"
#include "src/dawn/common/RefCounted.h"

namespace dawn::native {
class DeviceBase;
class TextureViewBase;

// CommandEncoder::BeginRenderPass: the rate map bound to a pass whose first color attachment is
// `view`, which the pass's command holds until it is freed, or null. Sets the map's logical screen,
// in whose pixels the pass's viewports and scissors are given.
Ref<RefCounted> AuroraRrmCapture(DeviceBase* device, TextureViewBase* view, uint32_t* logicalWidth,
                                 uint32_t* logicalHeight);
}  // namespace dawn::native
