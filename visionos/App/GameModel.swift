// SPDX-License-Identifier: GPL-3.0-or-later

import AVFAudio
import CompositorServices
import Foundation
import SwiftUI

/// The game's state as the launcher sees it: its files (GameStorage) and, once loaded at
/// Play, the runtime's C bridge (GameLibrary, runtime/include/platform/visionos/visionos_host.h).
@MainActor
final class GameModel: ObservableObject {
    static let launcherWindowID = "launcher"
    /// The window the game shows its flat image in (GameWindowView). A window group keyed by
    /// one value: opening it again brings the window that shows that value forward instead of
    /// making another, since the game's one display layer can only be in one window.
    static let gameWindowID = "game-window"
    static let gameWindowValue = "game"
    static let immersiveSpaceID = "game"
    /// The same space before visionOS 26, which cannot hear the Digital Crown's recenter
    /// (WiiCompiledVisionApp).
    static let legacyImmersiveSpaceID = "game-legacy"
    static var currentImmersiveSpaceID: String {
        if #available(visionOS 26.0, *) { return immersiveSpaceID }
        return legacyImmersiveSpaceID
    }

    enum Phase: Equatable {
        /// Nothing started yet.
        case idle
        /// The game runs, in its window (GameWindowView) and, for immersive races, in the
        /// immersive space.
        case running
        /// The runtime returned; the process keeps the guest memory it reserved, so a
        /// second run needs a relaunch of the app.
        case ended(exitCode: Int32)
        case failed(message: String)
    }

    @Published private(set) var phase: Phase = .idle
    /// Whether DATA holds the extracted disc, half of it, or nothing (GameStorage.discStatus).
    @Published private(set) var discStatus: GameStorage.DiscStatus = .missing
    var discPresent: Bool { discStatus == .ready }
    /// Always mixed: [vr] passthrough decides whether the room shows (WiiCompiledVisionApp).
    @Published var immersionStyle: any ImmersionStyle = .mixed
    /// [vr] real_arms: the immersive space shows the wearer's own arms and hands
    /// (upperLimbVisibility). Read from the game once it is loaded, then followed while it
    /// runs, so the settings panel's "Show my real arms" applies live.
    @Published private(set) var realArms = true
    /// An immersive space is open and the game shows in it; the game window stays, empty.
    /// Set when the space's layer arrives (attach), cleared when the watchdog sees that layer
    /// invalidated: the space closed, by the Digital Crown or by the app.
    @Published private(set) var immersiveOpen = false
    /// The game window is on screen, as its view reports it (GameWindowView).
    var gameWindowShown = false
    /// The game wants its immersive space but it is closed: the player closed it with the
    /// Digital Crown during this race, or it could not open. The game window then offers
    /// Enter immersive.
    @Published private(set) var immersiveRefused = false
    /// Opens and closes the immersive space and opens the game window: SwiftUI's environment
    /// actions, which only a scene's content holds. The game window hands them over when it
    /// appears (GameWindowView) and, since that window can be closed during an immersive
    /// race, so does the space when it does (GameSpace): the scene that appeared last is
    /// the one alive.
    var openSpace: (() async -> Bool)?
    var closeSpace: (() async -> Void)?
    var openGameWindow: (() -> Void)?
    /// The reopen of a game window closed during an immersive race, while it waits.
    private var windowReopen: Task<Void, Never>?
    /// An open or close in flight; the next one waits for it.
    private var spaceRequest: Task<Void, Never>?
    /// The app itself is closing the space, so its invalidation is not the player's doing.
    private var closingSpace = false
    /// The race whose space the player closed (or that failed to open): not reopened
    /// until the next race, or until Enter immersive.
    private var refusedRace: UInt32?
    /// The headset presented the game at the last poll, and the settle recenter for the
    /// current space, if one is still due.
    private var headsetWasPresenting = false
    private var settleRecenter: Task<Void, Never>?
    @Published private(set) var lastError = ""

    /// The game to play, as the Quest and PC launchers offer it: the unmodded game or Retro
    /// Rewind. Remembered across launches; only offered when the app embeds both.
    @Published var selectedGame: GameChoice {
        didSet {
            UserDefaults.standard.set(selectedGame.rawValue, forKey: GameModel.selectedGameKey)
            if selectedGame == .retroRewind { refreshPack() }
        }
    }
    /// What Retro Rewind's pack looks like on disk, and the install or update under way.
    @Published private(set) var packStatus: RetroRewindPack.Status = .notInstalled
    @Published private(set) var packProgress: RetroRewindPack.Progress?
    @Published private(set) var packError = ""
    /// The pack version the server offers this build, once asked; nil when up to date or unknown.
    @Published private(set) var packUpdate: String?
    private var packTask: Task<Void, Never>?
    private static let selectedGameKey = "selectedGame"

    /// The game folder in the app's Documents directory, as the Files app shows it.
    let gameDirectory: String
    let configPath: String
    let discDirectory: String
    let packDirectory: String
    var gameTitle: String { selectedGame.title }
    /// Whether the picker has anything to pick: the app was built with the mod translated.
    let offersRetroRewind: Bool

    private var watchdog: Timer?

    init() {
        // visionOS anchors an app's audio to its window scene by default, so the game fell
        // silent when the launcher window closed. Its sound also needs no help from the system:
        // the race mixes its own 3D sound, and voice chat already turns remote voices against
        // the head's rotation (OpenXRPublishHeadRotation), so head-tracking the mix again in the
        // room pinned the stereo image as the player turned. Bypassing the system's
        // spatialization plays the game's stereo straight to the ears, like headphones, and is
        // tied to no scene.
        do {
            try AVAudioSession.sharedInstance().setIntendedSpatialExperience(.bypassed)
        } catch {
            lastError = "Could not set up the game's audio: \(error.localizedDescription)"
        }
        GameStorage.exportDirectories()
        if let message = GameStorage.prepare() {
            lastError = message
        }
        gameDirectory = GameStorage.gameDirectory.path
        configPath = GameStorage.configFile.path
        discDirectory = GameStorage.discDirectory.path
        packDirectory = RetroRewindPack.directory.path
        offersRetroRewind = RetroRewindBuild.available && GameLibrary.isEmbedded(GameChoice.retroRewind.frameworkName)
        let remembered = GameChoice(rawValue: UserDefaults.standard.string(forKey: GameModel.selectedGameKey) ?? "")
        selectedGame = offersRetroRewind ? (remembered ?? .base) : .base
        refreshDisc()
        if selectedGame == .retroRewind { refreshPack() }
    }

    func refreshDisc() {
        discStatus = GameStorage.discStatus
    }

    /// Loads the game framework: its static initialisers read Config.toml now, with whatever
    /// the Settings page wrote. False with the phase set to failed.
    func loadGame() -> Bool {
        if let message = GameStorage.prepare() {
            phase = .failed(message: message)
            return false
        }
        do {
            let library = try GameLibrary.load(selectedGame.frameworkName)
            library.setDirectories(data: GameStorage.documents.path, resources: GameStorage.resources.path)
            // Before any immersive space opens, so it opens with the arms already right.
            realArms = library.realArms
            return true
        } catch {
            phase = .failed(message: error.localizedDescription)
            return false
        }
    }

    var canStart: Bool {
        guard case .idle = phase, discPresent else { return false }
        return selectedGame == .base || packReady
    }

    // MARK: Retro Rewind's pack

    var packReady: Bool {
        if case .ready = packStatus { return packTask == nil }
        return false
    }

    var packBusy: Bool { packTask != nil }

    /// Rereads the pack on disk (the Code.pul hash is 1.7 MB of work, so off the main actor)
    /// and asks the server what it offers this build.
    func refreshPack() {
        guard offersRetroRewind, packTask == nil else { return }
        Task { [weak self] in
            let status = await Task.detached(priority: .userInitiated) { RetroRewindPack.status }.value
            let update = try? await RetroRewindPack.availableUpdate()
            self?.packStatus = status
            self?.packUpdate = update
        }
    }

    /// Installs or updates the pack from Retro Rewind's server; Home shows the progress.
    func installPack() {
        guard packTask == nil else { return }
        packError = ""
        packProgress = RetroRewindPack.Progress(title: "Preparing", fraction: nil, detail: "")
        // The model lives as long as the app; the task holds it until the install ends.
        packTask = Task {
            do {
                // Reported from URLSession's queue and the unpacking task; shown on the main actor.
                try await RetroRewindPack.install { progress in
                    Task { @MainActor in self.packProgress = progress }
                }
            } catch is CancellationError {
                // The player stopped it; a partial base install was staged and is gone, a
                // partial update runs again next time.
            } catch {
                packError = error.localizedDescription
            }
            packTask = nil
            packProgress = nil
            refreshPack()
        }
    }

    func cancelPackInstall() {
        packTask?.cancel()
    }

    /// Called from the CompositorLayer closure once an immersive space has a layer renderer.
    /// The provider keeps the renderer, and the runtime's OpenXR session, which waited for a
    /// space since the game started in its window, runs on it.
    nonisolated func attach(_ layerRenderer: LayerRenderer) {
        // An OS object: the pointer the provider bridges back to cp_layer_renderer_t and retains.
        let pointer = Unmanaged.passUnretained(layerRenderer).toOpaque()
        GameLibrary.shared?.setLayerRenderer(pointer)
        // visionOS's look-and-pinch selection. Apps never see the gaze itself, but a
        // pinch carries the ray from the eyes to where the user was looking when it
        // began, which the provider turns into the game's pointer and its press.
        nonisolated(unsafe) let renderer = layerRenderer
        Task { @MainActor in
            renderer.onSpatialEvent = { events in
                for event in events {
                    Self.forward(event)
                }
            }
            self.immersiveOpen = true
        }
    }

    private nonisolated static func forward(_ event: SpatialEventCollection.Event) {
        let phase: Int32
        switch event.phase {
        case .active: phase = 0
        case .ended: phase = 1
        case .cancelled: phase = 2
        @unknown default: phase = 2
        }
        let chirality: Int32
        switch event.chirality {
        case .left?: chirality = 1
        case .right?: chirality = 2
        default: chirality = 0
        }
        // Stable per pinch: the same event id arrives for every phase of one gesture.
        let id = UInt64(bitPattern: Int64(event.id.hashValue))
        let ray = event.selectionRay.map {
            (origin: SIMD3<Float>(Float($0.origin.x), Float($0.origin.y), Float($0.origin.z)),
             direction: SIMD3<Float>(Float($0.direction.x), Float($0.direction.y), Float($0.direction.z)))
        }
        // The pinching hand, wherever it goes while the pinch lasts: the provider moves the
        // pointer with it from where the gaze put it, and presses when the pinch ends.
        let pose = event.inputDevicePose.map {
            SIMD3<Float>(Float($0.pose3D.position.x), Float($0.pose3D.position.y), Float($0.pose3D.position.z))
        }
        GameLibrary.shared?.spatialEvent(id: id, phase: phase, chirality: chirality, ray: ray, pose: pose)
    }

    /// Starts the loaded game (loadGame) on its own thread. It needs no immersive space: it
    /// shows in the game window, and its OpenXR session waits for a space. False with the
    /// phase set to failed.
    @discardableResult
    func startGame() -> Bool {
        guard phase == .idle, let library = GameLibrary.shared else { return false }
        if library.startGame() {
            phase = .running
            startWatchdog()
            return true
        }
        phase = .failed(message: library.lastError)
        return false
    }

    /// The game runs on its own thread; the app polls the bridge for its end and for the
    /// settings it follows.
    private func startWatchdog() {
        watchdog?.invalidate()
        // Ten times a second: the immersive space follows the game's races with it.
        watchdog = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.poll()
            }
        }
    }

    private func poll() {
        guard let library = GameLibrary.shared else { return }
        if !library.gameRunning {
            watchdog?.invalidate()
            watchdog = nil
            phase = .ended(exitCode: library.exitCode)
            return
        }
        let state = library.presentationState()
        if immersiveOpen && library.layerInvalidated {
            // The space closed: the provider's session stops, and the game is back in its
            // window, where it carries on. Closed by the player during a race (the Digital
            // Crown), it stays closed for that race.
            immersiveOpen = false
            if closingSpace {
                closingSpace = false
            } else {
                if state.spaceWanted {
                    refusedRace = state.raceSerial
                }
                spaceClosed()
            }
        }
        if let refused = refusedRace, refused != state.raceSerial {
            refusedRace = nil // a new race
        }
        followImmersion(wanted: state.spaceWanted, race: state.raceSerial)
        if state.headsetPresenting && !headsetWasPresenting {
            // Each space starts a new ARKit session, whose first poses can still move as
            // tracking settles: the seat latched from them could leave the player outside
            // the kart. Once it has settled, the player is seated again where they are.
            settleRecenter?.cancel()
            settleRecenter = Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                if !Task.isCancelled { GameLibrary.shared?.recenter() }
            }
        } else if !state.headsetPresenting {
            settleRecenter?.cancel()
            settleRecenter = nil
        }
        headsetWasPresenting = state.headsetPresenting
        let arms = library.realArms
        if arms != realArms {
            realArms = arms
        }
    }

    /// Opens the immersive space for a race shown immersively and closes it once the race is
    /// over (vr/immersion_request.h), one request at a time.
    private func followImmersion(wanted: Bool, race: UInt32) {
        immersiveRefused = wanted && !immersiveOpen && refusedRace == race
        guard spaceRequest == nil else { return }
        if wanted && !immersiveOpen && refusedRace != race, let openSpace {
            spaceRequest = Task { @MainActor in
                if await openSpace() {
                    immersiveOpen = true // attach() says so too, once the layer arrives
                } else {
                    // Refused (another app has the player's attention, say): the window
                    // offers Enter immersive instead of the app trying again and again.
                    refusedRace = race
                }
                spaceRequest = nil
            }
        } else if !wanted && immersiveOpen, closeSpace != nil {
            closingSpace = true
            spaceRequest = Task { @MainActor in
                // The window first, should it have been closed during the race: an app whose
                // last scene closes goes to the background, and the game with it. Without
                // the window the space stays, where the menus show on the virtual screen,
                // and the next poll tries again.
                if await showGameWindow(), let closeSpace {
                    await closeSpace()
                    // Closed by the app: its layer's invalidation is no Crown press.
                    immersiveOpen = false
                }
                closingSpace = false
                spaceRequest = nil
            }
        }
    }

    /// Opens the game window and waits for it to be on screen, for a second at most.
    private func showGameWindow() async -> Bool {
        if gameWindowShown { return true }
        openGameWindow?()
        for _ in 0..<50 {
            try? await Task.sleep(for: .milliseconds(20))
            if gameWindowShown { return true }
        }
        return gameWindowShown
    }

    /// The immersive space closed and not by the app: the Digital Crown. The game goes on
    /// in its window, asked for at once in case it was closed during the race. If visionOS
    /// has already sent the app to the background, the window comes back when the player
    /// opens the app again (visionOS restores it, and the launcher opens it otherwise).
    func spaceClosed() {
        // Asked for even if the window is thought to be there: opening it again only
        // brings it forward.
        guard phase == .running, !closingSpace else { return }
        openGameWindow?()
    }

    /// The Digital Crown's long press in the immersive space: the player is seated again
    /// where they are now.
    func recenter() {
        GameLibrary.shared?.recenter()
    }

    /// The game window left the screen. During an immersive race that is its close button,
    /// which visionOS still shows when the player looks at the empty window, pinched or
    /// pressed with a controller by mistake: the window is opened again at once, or the app
    /// would have no scene to fall back to when the space closes and visionOS would send it
    /// to the background, game and all. The whole app leaving (the Digital Crown) takes the
    /// window to the background too, and back within a tenth of a second; the wait leaves
    /// that alone.
    func gameWindowLeft() {
        guard phase == .running, immersiveOpen, windowReopen == nil else { return }
        windowReopen = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            if phase == .running, immersiveOpen, !gameWindowShown {
                NSLog("[mkw-visionos] the game window closed during an immersive race: reopening it")
                openGameWindow?()
            }
            windowReopen = nil
        }
    }

    /// Enter immersive: the race's space again, after the player closed it.
    func reenterImmersive() {
        refusedRace = nil
    }

    func requestQuit() {
        GameLibrary.shared?.requestQuit()
    }
}

/// The games the app can carry, one embedded framework each (runtime/cmake/PublicProducts.cmake).
enum GameChoice: String, CaseIterable, Identifiable {
    case base
    case retroRewind = "retro_rewind"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .base: return "WiiCompiled"
        case .retroRewind: return "Retro Rewind"
        }
    }

    var pickerTitle: String {
        switch self {
        case .base: return "Mario Kart Wii"
        case .retroRewind: return "Retro Rewind"
        }
    }

    var frameworkName: String {
        switch self {
        case .base: return "WiiCompiledGame"
        case .retroRewind: return "RetroRewindGame"
        }
    }
}
