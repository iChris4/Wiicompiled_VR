#include "BackendBinding.hpp"

#import <Foundation/Foundation.h>
#include <SDL3/SDL_metal.h>
#include <SDL3/SDL_properties.h>
#include <SDL3/SDL_video.h>
#include <TargetConditionals.h>

#if TARGET_OS_VISION
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/CATransaction.h>
#include <aurora/metal_interop.h>

namespace {
// One layer per process: a surface rebuild reconfigures it rather than leaking a
// fresh one each time, and the app's window keeps hosting the same layer. Dawn
// configures it on the frame worker and the app asks for it on the main thread,
// hence the once-only creation.
CAMetalLayer* DisplayLayer() {
  static CAMetalLayer* layer = nil;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    layer = [CAMetalLayer layer];
    layer.device = MTLCreateSystemDefaultDevice();
    layer.framebufferOnly = NO;
    layer.opaque = YES;
  });
  return layer;
}
} // namespace

void* aurora_visionos_display_layer(void) { return (__bridge void*)DisplayLayer(); }
#endif

namespace aurora::webgpu::utils {
void CommitDisplayLayerChanges() {
#if TARGET_OS_VISION
  [CATransaction flush];
#endif
}

#if !TARGET_OS_VISION
namespace {
constexpr const char* MetalViewProperty = "aurora.window.metal_view";

void SDLCALL DestroyMetalView(void*, void* value) {
  SDL_Metal_DestroyView(value);
}
} // namespace
#endif

std::shared_ptr<wgpu::ChainedStruct> SetupWindowAndGetSurfaceDescriptorCocoa(SDL_Window* window) {
#if TARGET_OS_VISION
  // Apple Vision Pro: SDL runs on its offscreen video driver (lib/window.cpp), so
  // there is no UIKit view of SDL's to hang a Metal layer on. The layer is the
  // app's to host instead (aurora_visionos_display_layer): its game window shows
  // the flat image in menus and Flat Screen races, while CompositorServices shows
  // the headset's eyes, which reach it through aurora/metal_interop.h.
  CAMetalLayer* layer = DisplayLayer();
  int width = 0;
  int height = 0;
  if (window != nullptr && SDL_GetWindowSizeInPixels(window, &width, &height) && width > 0 && height > 0) {
    layer.drawableSize = CGSizeMake(width, height);
  }
  CommitDisplayLayerChanges();
  auto desc = std::make_shared<wgpu::SurfaceSourceMetalLayer>();
  desc->layer = (__bridge void*)layer;
  return desc;
#else
  const auto properties = SDL_GetWindowProperties(window);
  if (!properties) {
    return nullptr;
  }
  auto view = SDL_GetPointerProperty(properties, MetalViewProperty, nullptr);
  if (!view) {
    view = SDL_Metal_CreateView(window);
    if (!view) {
      return nullptr;
    }
    // Own one view per window, not per WebGPU surface. Surface recovery must
    // preserve the UIKit root and its controls (and the Cocoa Metal subview).
    // SDL cleans window properties before destroying its native window.
    // The cleanup callback also runs if setting the property fails.
    if (!SDL_SetPointerPropertyWithCleanup(properties, MetalViewProperty, view, DestroyMetalView, nullptr)) {
      return nullptr;
    }
  }
  auto desc = std::make_shared<wgpu::SurfaceSourceMetalLayer>();
  desc->layer = SDL_Metal_GetLayer(view);
  if (!desc->layer) {
    SDL_ClearProperty(properties, MetalViewProperty);
    return nullptr;
  }
  return desc;
#endif
}
} // namespace aurora::webgpu::utils
