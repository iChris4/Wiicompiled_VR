// SPDX-License-Identifier: GPL-3.0-or-later

import CompositorServices
import SwiftUI

/// The app: a launcher window (Home, My profiles, My Miis and Settings), the game's window, where the menus
/// and Flat Screen races show beside the player's other apps, and the immersive space
/// races shown immersively render into. The game runtime is a framework the app embeds
/// and loads at Play (GameLibrary, runtime/cmake/PublicProducts.cmake), driven through
/// GameModel.
@main
struct WiiCompiledVisionApp: App {
    @StateObject private var model = GameModel()
    /// All of the app's scenes together: active while one of them is.
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup(id: GameModel.launcherWindowID) {
            LauncherView()
                .environmentObject(model)
                // Room for the sidebar and Home's card; the game's window, which shows the
                // launcher too when no game runs, keeps its own 16:9 sizing.
                .frame(minWidth: 860, minHeight: 640)
        }
        .windowResizability(.contentMinSize)
        // The sidebar beside a page as wide as the Quest's panel gives it.
        .defaultSize(width: 1000, height: 760)
        // The app back in front of the player (after the Digital Crown's Home View, say):
        // the game's frames resume even when SDL missed it (mkw_visionos_scene_active).
        .onChange(of: scenePhase) { _, phase in
            NSLog("[mkw-visionos] app phase: %@", String(describing: phase))
            if phase == .active {
                GameLibrary.shared?.sceneActive()
            }
        }

        WindowGroup(id: GameModel.gameWindowID, for: String.self) { _ in
            GameWindowView()
                .environmentObject(model)
        }
        // Black around the picture rather than glass, and a 16:9 start that a
        // widescreen game fills; the player can resize it.
        .windowStyle(.plain)
        .defaultSize(width: 1280, height: 720)
        // While the race is in the immersive space the window stays, empty, where the
        // player left it, often right over the kart: no window bar or close button there.
        // The scene's modifier is the one that governs a window's controls; visionOS still
        // shows them while the player looks at the window, and a pinch or a controller
        // button then reaches them (GameModel.gameWindowLeft reopens a window so closed).
        .persistentSystemOverlays(model.immersiveOpen ? .hidden : .automatic)

        // visionOS 26 tells the space when the player recenters (the Digital Crown's long
        // press), which seats them again in the kart, and lets its content hold the
        // actions that bring the game window back (GameSpace). Its content builder takes
        // nothing conditional, so earlier systems get a space of their own, under another
        // id, without those hooks (GameModel.currentImmersiveSpaceID).
        if #available(visionOS 26.0, *) {
            ImmersiveSpace(id: GameModel.immersiveSpaceID) {
                GameSpace(model: model)
            }
            .immersionStyle(selection: $model.immersionStyle, in: .mixed)
            .upperLimbVisibility(model.realArms ? .visible : .hidden)
        }

        ImmersiveSpace(id: GameModel.legacyImmersiveSpaceID) {
            ImmersiveGame.layer(for: model)
        }
        // Always mixed immersion: the game's live [vr] passthrough setting alone
        // decides whether the room shows around the virtual screen and the
        // immersive window (the provider clears the frame transparent there) or
        // black does. Immersive races draw opaque eyes and cover it either way.
        .immersionStyle(selection: $model.immersionStyle, in: .mixed)
        // The wearer's own arms over the race, or the character body in their place
        // ([vr] real_arms, which the runtime reads too).
        .upperLimbVisibility(model.realArms ? .visible : .hidden)
    }
}
