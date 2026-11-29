// Included only by a Dawn source tree patched for the Apple Vision Pro (apply_metal.py): the Metal
// backend's side of the rasterization rate maps of aurora_rrm.h. Implemented in aurora_rrm.inc.
#pragma once
#import <Metal/Metal.h>

#include "src/dawn/common/RefCounted.h"

namespace dawn::native::metal {
class Device;

// The map a binding captured by AuroraRrmCapture draws through.
id<MTLRasterizationRateMap> AuroraRrmMapOf(RefCounted* binding);
// Device::DestroyImpl: drops the device's bindings.
void AuroraRrmDestroy(Device* device);
}  // namespace dawn::native::metal
