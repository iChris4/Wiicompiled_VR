// SPDX-License-Identifier: GPL-3.0-or-later

import GameController
import QuartzCore
import SwiftUI
import UIKit

/// The game's window: the flat image of the menus and of Flat Screen races, beside the player's
/// other apps. Aurora presents that image to a CAMetalLayer of its own
/// (mkw_visionos_display_layer), which this window hosts, scaled to fit with the game's aspect.
/// A pinch on the picture is the game's Wii Remote, as the headset's look-and-pinch is in the
/// immersive space: the pointer goes where the pinch is and its end presses A.
struct GameWindowView: View {
    @EnvironmentObject private var model: GameModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace

    /// The corner of a default (glass) visionOS window, which clips its content to a continuous
    /// rounded rectangle of this radius in points, whatever the window's size. SwiftUI gives no
    /// such value; ConcentricRectangle (visionOS 26) rounded only a plain window's leading
    /// corners in the simulator.
    private static let windowCornerRadius: CGFloat = 46

    var body: some View {
        Group {
            if model.phase == .running && model.immersiveOpen {
                // The game is in the immersive space. The window stays, empty and without
                // its bar and close button until the player looks at them
                // (WiiCompiledVisionApp): the app needs a scene when the space closes (the
                // Digital Crown), since visionOS ends an app with none and the game comes
                // back here instead, and controllers reach the game only through a window
                // (below). Closed all the same, it is opened again (GameModel.gameWindowLeft).
                Color.clear
                    .allowsHitTesting(false)
            } else if let library = GameLibrary.shared, model.phase == .running {
                GameLayerView(library: library)
                    .background(.black)
                    // A plain window draws no frame and does not clip what it shows: the
                    // picture takes the rounded corners of visionOS's own windows itself.
                    .clipShape(RoundedRectangle(cornerRadius: Self.windowCornerRadius, style: .continuous))
            } else {
                // No game behind this window: the one visionOS restores when the app is
                // launched again, or the game ended. It is the launcher then, so Play (and why
                // the game ended) is always what the player finds; Play turns it back into
                // the game's window.
                LauncherView()
                    // The launcher is opaque, in Wheel Wizard's colours: like the game's
                    // picture, it takes the corners of visionOS's own windows itself.
                    .clipShape(RoundedRectangle(cornerRadius: Self.windowCornerRadius, style: .continuous))
            }
        }
        // A controller's buttons go to the game through the Game Controller framework, not as
        // pinches on what the player looks at, as long as the game runs. The immersive space's
        // layer is no view and cannot ask for that: this window, empty during an immersive
        // race, does it for the race too (without it only the stick clicks got through).
        .handlesGameControllerEvents(matching: model.phase == .running ? .gamepad : [])
        // The game's picture is 16:9: the window keeps that shape as the player resizes it.
        .background(UniformWindowResizing(aspect: 16.0 / 9.0))
        .ornament(attachmentAnchor: .scene(.bottom), contentAlignment: .top) {
            if model.phase == .running && !model.immersiveOpen {
                controls
            }
        }
        .onAppear {
            // The model opens the space for races shown immersively and closes it after
            // (GameModel.followImmersion); these actions are SwiftUI's, which only a view holds.
            model.openSpace = { [openImmersiveSpace] in
                await openImmersiveSpace(id: GameModel.currentImmersiveSpaceID) == .opened
            }
            model.closeSpace = { [dismissImmersiveSpace] in await dismissImmersiveSpace() }
            model.openGameWindow = { [openWindow] in
                openWindow(id: GameModel.gameWindowID, value: GameModel.gameWindowValue)
            }
            updatePresentation()
        }
        .onDisappear {
            model.gameWindowShown = false
            GameLibrary.shared?.setWindowVisible(false)
            model.gameWindowLeft()
        }
        .onChange(of: scenePhase) { _, phase in
            updatePresentation()
            if phase == .background {
                model.gameWindowLeft()
            }
        }
        .onChange(of: model.phase) { _, _ in updatePresentation() }
        .onChange(of: model.immersiveOpen) { _, _ in updatePresentation() }
    }

    /// Aurora presents only while this window shows the game and is on screen: a layer nothing
    /// shows would keep its drawables, and the game would wait for them.
    private func updatePresentation() {
        // A closed window is only sent to the background when it was the app's last one
        // (it does not disappear), so the scene's phase says whether it is on screen.
        model.gameWindowShown = scenePhase != .background
        guard model.phase == .running, !model.immersiveOpen else {
            GameLibrary.shared?.setWindowVisible(false)
            return
        }
        // The launcher steps aside now that this window keeps the app on screen: visionOS
        // keeps an app's last window open, so it could not close itself before this one was
        // there.
        dismissWindow(id: GameModel.launcherWindowID)
        GameLibrary.shared?.setWindowVisible(scenePhase != .background)
        if scenePhase == .active {
            GameLibrary.shared?.sceneActive()
        }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            // The race's space, after the player left it with the Digital Crown (or it
            // could not open): it is not reopened on its own until the next race.
            if model.immersiveRefused {
                Button {
                    model.reenterImmersive()
                } label: {
                    Label("Enter immersive", systemImage: "visionpro")
                }
            }
            Button {
                GameLibrary.shared?.toggleSettings()
            } label: {
                Label("Settings", systemImage: "gearshape")
            }
            Button(role: .destructive) {
                model.requestQuit()
            } label: {
                Label("Quit game", systemImage: "xmark")
            }
        }
        .padding(12)
        .glassBackgroundEffect()
    }
}

/// Keeps the window's proportions as the player resizes it (UIKit's uniform resizing on
/// visionOS), first bringing it back to `aspect` if it was left in another shape.
private struct UniformWindowResizing: UIViewRepresentable {
    let aspect: CGFloat

    func makeUIView(context: Context) -> UniformResizingView {
        let view = UniformResizingView()
        view.aspect = aspect
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: UniformResizingView, context: Context) {}
}

final class UniformResizingView: UIView {
    var aspect: CGFloat = 16.0 / 9.0

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard let window, let scene = window.windowScene else { return }
        let size = window.bounds.size
        let preferences = UIWindowScene.GeometryPreferences.Vision(resizingRestrictions: .uniform)
        if size.width > 0, size.height > 0, abs(size.width / size.height - aspect) > 0.01 * aspect {
            // A window restored in another shape: the same width, at the game's aspect.
            preferences.size = CGSize(width: size.width, height: (size.width / aspect).rounded())
        }
        scene.requestGeometryUpdate(preferences) { error in
            NSLog("[mkw-visionos] the game window keeps its own shape: %@", error.localizedDescription)
        }
    }
}

/// The CAMetalLayer Aurora presents to, hosted in a UIKit view so its touches (visionOS's
/// look-and-pinch on a window) reach the game.
private struct GameLayerView: UIViewRepresentable {
    let library: GameLibrary

    func makeUIView(context: Context) -> GameLayerHostView {
        GameLayerHostView(library: library)
    }

    func updateUIView(_ view: GameLayerHostView, context: Context) {}
}

final class GameLayerHostView: UIView {
    private let library: GameLibrary
    private let gameLayer: CAMetalLayer?
    // The pinch being followed; another finger's touches are ignored until it ends.
    private weak var tracked: UITouch?

    init(library: GameLibrary) {
        self.library = library
        gameLayer = library.displayLayer.map { Unmanaged<CAMetalLayer>.fromOpaque($0).takeUnretainedValue() }
        super.init(frame: .zero)
        backgroundColor = .black
        isMultipleTouchEnabled = false
        // visionOS turns a game controller's buttons into pinches on the view the player
        // looks at. This view is the game's: its controller events go only through the Game
        // Controller framework, which SDL, and so the game, reads.
        let controllers = GCEventInteraction()
        controllers.handledEventTypes = .gamepad
        addInteraction(controllers)
        if let gameLayer {
            // Aurora sizes the drawables (the game's own resolution); the window only scales
            // them, keeping the game's aspect with black around it.
            gameLayer.contentsGravity = .resizeAspect
        }
    }

    // A layer belongs to one view at a time. The window last put on screen takes it, so
    // a second game window (one visionOS restored, say) never leaves it in one unseen.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, let gameLayer, gameLayer.superlayer !== layer {
            layer.addSublayer(gameLayer)
            setNeedsLayout()
        }
    }

    required init?(coder: NSCoder) { fatalError("GameLayerHostView is created in code") }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if gameLayer?.superlayer === layer {
            gameLayer?.frame = bounds
        }
        CATransaction.commit()
    }

    /// Where the image is in the view: the drawable fitted into the bounds by its aspect.
    private var imageRect: CGRect {
        guard let size = gameLayer?.drawableSize, size.width > 0, size.height > 0,
              bounds.width > 0, bounds.height > 0 else { return bounds }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let width = size.width * scale
        let height = size.height * scale
        return CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }

    /// mkw_visionos_window_pointer's phases: 0 began, 1 moved, 2 ended, 3 cancelled.
    private func send(_ phase: Int32, _ touch: UITouch) {
        let rect = imageRect
        let point = touch.location(in: self)
        let u = Float((point.x - rect.minX) / max(rect.width, 1))
        let v = Float((point.y - rect.minY) / max(rect.height, 1))
        library.windowPointer(phase: phase, u: u, v: v)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard tracked == nil, let touch = touches.first else { return }
        tracked = touch
        send(0, touch)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = tracked, touches.contains(touch) else { return }
        send(1, touch)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = tracked, touches.contains(touch) else { return }
        tracked = nil
        send(2, touch)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = tracked, touches.contains(touch) else { return }
        tracked = nil
        send(3, touch)
    }
}
