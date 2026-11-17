#pragma once

#include <memory>
#include <webgpu/webgpu_cpp.h>

struct SDL_Window;

namespace aurora::webgpu::utils {

std::shared_ptr<wgpu::ChainedStruct> SetupWindowAndGetSurfaceDescriptor(SDL_Window* window);

// Apple Vision Pro: commits what the calling thread changed on the display layer
// (MetalBinding.mm). Dawn sizes and formats the layer from whichever thread
// configures the surface, and Core Animation keeps such changes in that thread's
// implicit transaction, committed only when its run loop turns; the frame
// worker has none, so without this the system never learns the layer's drawable
// size and format and shows nothing of what is presented. No-op elsewhere.
void CommitDisplayLayerChanges();

} // namespace aurora::webgpu::utils
