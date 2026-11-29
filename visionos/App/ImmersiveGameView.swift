// SPDX-License-Identifier: GPL-3.0-or-later

import CompositorServices
import SwiftUI

/// The frame the game renders into. CompositorServices hands the layer renderer
/// to the OpenXR provider (runtime/src/vr/visionos), which paces frames, places
/// the eyes and composites the game's layers into the drawable. A
/// CompositorLayer is immersive space content, not a view, so the App's
/// ImmersiveSpace builds it through this helper.
enum ImmersiveGame {
    static func layer(for model: GameModel) -> CompositorLayer {
        CompositorLayer(configuration: GameLayerConfiguration()) { layerRenderer in
            model.attach(layerRenderer)
        }
    }
}

/// The immersive space's content on visionOS 26, where it can hold what a view holds: the
/// Digital Crown's recenter, which seats the player again in the kart, and the actions that
/// bring the game window back. That window can be closed during an immersive race, and the
/// space's actions still work then.
@available(visionOS 26.0, *)
struct GameSpace: CompositorContent {
    let model: GameModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace

    var body: some CompositorContent {
        ImmersiveGame.layer(for: model)
            .onWorldRecenter { model.recenter() }
            .onAppear {
                model.openGameWindow = { [openWindow] in
                    openWindow(id: GameModel.gameWindowID, value: GameModel.gameWindowValue)
                }
                model.closeSpace = { [dismissImmersiveSpace] in await dismissImmersiveSpace() }
            }
            // Sooner than the watchdog's poll when the Digital Crown closes the space, should
            // the game window have been closed during the race.
            .onDisappear { model.spaceClosed() }
    }
}

struct GameLayerConfiguration: CompositorLayerConfiguration {
    func makeConfiguration(capabilities: LayerRenderer.Capabilities,
                           configuration: inout LayerRenderer.Configuration) {
        // One texture per eye; the provider reads each view's texture index and viewport
        // from the drawable, so any layout would do, and this one keeps the two clear.
        configuration.layout = .dedicated
        // The compositor works in sRGB; the provider samples the game's sRGB swapchain images.
        configuration.colorFormat = .bgra8Unorm_srgb
        configuration.depthFormat = .depth32Float
        // [vr] foveation: each drawable then comes with rasterization rate maps, a larger
        // logical view drawn into smaller textures at full density where the wearer looks,
        // which the provider composites through (runtime/src/vr/visionos). The provider
        // draws one pass per view with that view's own map, which the dedicated layout
        // gives; without it, or on the simulator, the layer stays uniform.
        let wanted = GameLibrary.shared?.foveation ?? false
        var foveated = wanted && capabilities.supportsFoveation
        if foveated && !capabilities.supportedLayouts(options: [.foveationEnabled]).contains(.dedicated) {
            foveated = false
        }
        configuration.isFoveationEnabled = foveated
        NSLog("[mkw-visionos] layer: foveation %@ (asked for %@, supported %@)", foveated ? "on" : "off",
              wanted ? "on" : "off", capabilities.supportsFoveation ? "yes" : "no")
        // visionOS 26: a foveated layer's render quality sets its rate maps' physical size, and so
        // what the eyes cost. The provider asks for the default quality times [vr] render_scale; the
        // layer is allocated for the default, or for more when the scale is above 1 (memory the
        // drawables take whatever quality is asked later).
        if foveated, #available(visionOS 26.0, *) {
            let base = capabilities.defaultRenderQuality.rawValue
            let scale = GameLibrary.shared?.renderScale ?? 1
            configuration.maxRenderQuality = .init(rawValue: min(1, base * max(scale, 1)))
            GameLibrary.shared?.setDefaultRenderQuality(base)
            NSLog("[mkw-visionos] layer: default render quality %.3f, maximum %.3f", base,
                  configuration.maxRenderQuality.rawValue)
        }
    }
}
