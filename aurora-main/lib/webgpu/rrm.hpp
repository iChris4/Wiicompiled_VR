#pragma once

#include <cstdint>
#include <utility>

#include <webgpu/webgpu_cpp.h>

// Rasterization rate maps for the Apple Vision Pro's foveated eyes, through the ABI of a Dawn built
// with Aurora's Metal patch (include/aurora/dawn_rrm_abi.h, visionos/Build-VisionOSDawn.sh). A map
// is the id<MTLRasterizationRateMap> CompositorServices hands out with a frame. Against any other
// Dawn the maps are simply unavailable.
namespace aurora::webgpu::rrm {

// Whether this build's Dawn draws render passes through rate maps. Logged once.
bool available() noexcept;

// Render passes begun from now on whose first color attachment is `view` are drawn through `map`,
// in its logical screen of `logicalWidth` x `logicalHeight` pixels: they start with that screen as
// viewport and scissor, and every viewport and scissor they set is in its pixels. A pass keeps the
// binding it was begun with. A null map unbinds. False when Dawn refused the binding (the view
// is then unbound).
bool bind(const wgpu::TextureView& view, void* map, uint32_t logicalWidth, uint32_t logicalHeight) noexcept;

// The next queue submission's GPU work waits until `event` (an id<MTLSharedEvent>) reaches `value`.
// False without the patch's queue wait, or when Dawn refused it.
bool queue_wait(void* event, uint64_t value) noexcept;

// CoreFoundation's retain and release of a map; nothing elsewhere than on Apple platforms.
void* retain(void* map) noexcept;
void release(void* map) noexcept;

// A retained map. An eye replay is built before it is encoded, and holds its frame's map meanwhile,
// whatever the host does with the frame's targets in between.
class MapRef {
public:
  MapRef() noexcept = default;
  // Takes over a reference the caller holds.
  static MapRef adopt(void* map) noexcept {
    MapRef ref;
    ref.m_map = map;
    return ref;
  }
  MapRef(const MapRef& other) noexcept : m_map(retain(other.m_map)) {}
  MapRef(MapRef&& other) noexcept : m_map(std::exchange(other.m_map, nullptr)) {}
  MapRef& operator=(MapRef other) noexcept {
    std::swap(m_map, other.m_map);
    return *this;
  }
  ~MapRef() { release(m_map); }

  void* get() const noexcept { return m_map; }
  explicit operator bool() const noexcept { return m_map != nullptr; }

private:
  void* m_map = nullptr;
};

} // namespace aurora::webgpu::rrm
