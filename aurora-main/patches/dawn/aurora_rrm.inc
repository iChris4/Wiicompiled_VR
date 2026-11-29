// Compiled inside metal/BackendMTL.mm, using the pinned Dawn implementation (apply_metal.py).
//
// Rasterization rate maps for Aurora's foveated eye render passes on the Apple Vision Pro. A foveated
// CompositorServices layer hands out one map per eye with each frame: a logical screen larger than
// the texture it is drawn into, at full density where the wearer looks and coarser towards the
// edges. Aurora binds the frame's map to the texture view its eye passes render through.
// CommandEncoder::BeginRenderPass captures the binding into the pass's command, and the Metal
// backend sets the map on the pass descriptor (CreateMTLRenderPassDescriptor) and starts the pass
// with the logical screen as its viewport and scissor (EncodeRenderPass), the WebGPU defaults in
// that screen's pixels. The capture happens when the pass is begun rather than when the command
// buffer is submitted, which is when the backend records it: the map changes every frame, and a
// frame may be bound before the previous one is submitted.
#define AURORA_DAWN_RRM_IMPLEMENTATION
#include "aurora_dawn_rrm_abi.h"
#include "src/dawn/native/aurora_rrm.h"
#include "src/dawn/native/metal/aurora_rrm_metal.h"
#include "src/dawn/native/metal/CommandRecordingContext.h"
#include "src/dawn/native/metal/DeviceMTL.h"
#include "src/dawn/native/metal/QueueMTL.h"
#include "src/dawn/native/Texture.h"
#include "absl/container/flat_hash_map.h"
#include <mutex>
#include <utility>

namespace dawn::native::metal {
namespace {
// What a pass captures. Immutable: binding another map replaces it, and passes already begun keep
// the one they took.
class AuroraRrmBinding final : public RefCounted {
  public:
    AuroraRrmBinding(id<MTLRasterizationRateMap> rateMap, uint32_t width, uint32_t height)
        : map(rateMap), logicalWidth(width), logicalHeight(height) {}

    const NSPRef<id<MTLRasterizationRateMap>> map;
    const uint32_t logicalWidth;
    const uint32_t logicalHeight;
};
struct AuroraRrmViewBinding {
    // Keeps the view, and so the key's address, from being reused while it is bound.
    Ref<TextureViewBase> view;
    Ref<AuroraRrmBinding> binding;
};
using AuroraRrmViewBindings = absl::flat_hash_map<TextureViewBase*, AuroraRrmViewBinding>;
// Per device. Taken by Bind and by every BeginRenderPass.
std::mutex auroraRrmMutex;
absl::flat_hash_map<DeviceBase*, AuroraRrmViewBindings> auroraRrmBindings;
}  // namespace

id<MTLRasterizationRateMap> AuroraRrmMapOf(RefCounted* binding) {
    return static_cast<AuroraRrmBinding*>(binding)->map.Get();
}

void AuroraRrmDestroy(Device* device) {
    AuroraRrmViewBindings bindings;
    {
        std::lock_guard lock(auroraRrmMutex);
        auto it = auroraRrmBindings.find(device);
        if (it == auroraRrmBindings.end()) return;
        bindings = std::move(it->second);
        auroraRrmBindings.erase(it);
    }
    // The views are released here, outside the lock.
}
}  // namespace dawn::native::metal

namespace dawn::native {
Ref<RefCounted> AuroraRrmCapture(DeviceBase* device, TextureViewBase* view, uint32_t* logicalWidth,
                                 uint32_t* logicalHeight) {
    if (view == nullptr) return nullptr;
    std::lock_guard lock(metal::auroraRrmMutex);
    auto deviceBindings = metal::auroraRrmBindings.find(device);
    if (deviceBindings == metal::auroraRrmBindings.end()) return nullptr;
    auto it = deviceBindings->second.find(view);
    if (it == deviceBindings->second.end()) return nullptr;
    *logicalWidth = it->second.binding->logicalWidth;
    *logicalHeight = it->second.binding->logicalHeight;
    return Ref<RefCounted>(it->second.binding.Get());
}
}  // namespace dawn::native

namespace dawn::native::metal {
extern "C" DAWN_NATIVE_EXPORT uint32_t AuroraDawnRrmVersion(void) { return AURORA_DAWN_RRM_ABI; }

extern "C" DAWN_NATIVE_EXPORT int AuroraDawnRrmBind(void* deviceHandle, void* viewHandle, void* mapHandle,
                                                     uint32_t logicalWidth, uint32_t logicalHeight) {
    DeviceBase* device = FromAPI(static_cast<WGPUDevice>(deviceHandle));
    TextureViewBase* view = FromAPI(static_cast<WGPUTextureView>(viewHandle));
    if (device == nullptr || view == nullptr) return 0;
    auto guard = device->GetGuard();
    id<MTLRasterizationRateMap> map = (__bridge id<MTLRasterizationRateMap>)mapHandle;
    std::lock_guard lock(auroraRrmMutex);
    if (map == nil) {
        auto deviceBindings = auroraRrmBindings.find(device);
        if (deviceBindings != auroraRrmBindings.end()) deviceBindings->second.erase(view);
        return 1;
    }
    // Under a map, Metal needs every attachment to cover the map's physical size.
    const MTLSize physical = [map physicalSizeForLayer:0];
    const Extent3D size = view->GetSingleSubresourceVirtualSize();
    const bool usable = !view->IsError() && logicalWidth != 0 && logicalHeight != 0 && map.layerCount >= 1 &&
                        map.device == ToBackend(device)->GetMTLDevice() &&
                        view->GetDimension() == wgpu::TextureViewDimension::e2D &&
                        view->GetTexture()->GetSampleCount() == 1 && physical.width <= size.width &&
                        physical.height <= size.height;
    if (!usable) {
        auto deviceBindings = auroraRrmBindings.find(device);
        if (deviceBindings != auroraRrmBindings.end()) deviceBindings->second.erase(view);
        return 0;
    }
    auroraRrmBindings[device][view] = AuroraRrmViewBinding{
        Ref<TextureViewBase>(view), AcquireRef(new AuroraRrmBinding(map, logicalWidth, logicalHeight))};
    return 1;
}

// Aurora's headset eyes wait on the GPU for the compositor's previous composite, which otherwise
// shares the GPU with them and stretches past its deadline when they run late. The pending command
// buffer is the one the next submission records into, so the wait precedes all of its commands; a
// passive use leaves the submission to Aurora.
extern "C" DAWN_NATIVE_EXPORT int AuroraDawnMetalQueueWaitForEvent(void* deviceHandle, void* eventHandle,
                                                                    uint64_t value) {
    DeviceBase* device = FromAPI(static_cast<WGPUDevice>(deviceHandle));
    id<MTLSharedEvent> event = (__bridge id<MTLSharedEvent>)eventHandle;
    if (device == nullptr || event == nil) return 0;
    auto guard = device->GetGuard();
    if (device->IsLost()) return 0;
    ToBackend(device->GetQueue())
        ->GetPendingCommandContext(Queue::SubmitMode::Passive)
        ->WaitForSharedEvent(event, value);
    return 1;
}
}  // namespace dawn::native::metal
