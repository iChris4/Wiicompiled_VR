// SPDX-License-Identifier: GPL-3.0-or-later

import Darwin
import Foundation

/// The game runtime, an embedded framework (runtime/cmake/PublicProducts.cmake) loaded with
/// dlopen when the player presses Play, and its C bridge
/// (runtime/include/platform/visionos/visionos_host.h) looked up by name.
///
/// It is loaded late on purpose, as the Quest's launcher loads libmain.so: dozens of the
/// runtime's globals read Config.toml in their static initialisers, which run the moment the
/// framework is loaded, so loading it after the launcher's settings page wrote the file is what
/// makes those settings count.
final class GameLibrary: @unchecked Sendable {
    /// Set once, on the main actor, before the immersive space opens; read from any thread after.
    nonisolated(unsafe) static var shared: GameLibrary?

    private typealias SetDirectories = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Void
    private typealias SetPointer = @convention(c) (UnsafeMutableRawPointer?) -> Void
    private typealias SpatialEvent = @convention(c) (UInt64, Int32, Int32, Bool, Float, Float, Float, Float, Float, Float, Bool, Float, Float, Float) -> Void
    private typealias BoolFunction = @convention(c) () -> Bool
    private typealias IntFunction = @convention(c) () -> Int32
    private typealias VoidFunction = @convention(c) () -> Void
    private typealias StringFunction = @convention(c) () -> UnsafePointer<CChar>?
    private typealias PointerFunction = @convention(c) () -> UnsafeMutableRawPointer?
    private typealias SetBool = @convention(c) (Bool) -> Void
    private typealias FloatFunction = @convention(c) () -> Float
    private typealias SetFloat = @convention(c) (Float) -> Void
    private typealias WindowPointer = @convention(c) (Int32, Float, Float) -> Void
    private typealias PresentationState = @convention(c) (UnsafeMutablePointer<UInt32>?) -> UInt32

    private let handle: UnsafeMutableRawPointer
    private let setDirectoriesFunction: SetDirectories
    private let setLayerRendererFunction: SetPointer
    private let spatialEventFunction: SpatialEvent
    private let layerInvalidatedFunction: BoolFunction
    private let startGameFunction: BoolFunction
    private let gameRunningFunction: BoolFunction
    private let exitCodeFunction: IntFunction
    private let requestQuitFunction: VoidFunction
    private let lastErrorFunction: StringFunction
    private let realArmsFunction: BoolFunction
    private let foveationFunction: BoolFunction
    private let renderScaleFunction: FloatFunction
    private let setDefaultRenderQualityFunction: SetFloat
    private let displayLayerFunction: PointerFunction
    private let setWindowVisibleFunction: SetBool
    private let sceneActiveFunction: VoidFunction
    private let windowPointerFunction: WindowPointer
    private let toggleSettingsFunction: VoidFunction
    private let presentationStateFunction: PresentationState
    private let recenterFunction: VoidFunction

    enum LoadError: LocalizedError {
        case missing(String)
        case dlopen(String)
        case symbol(String)
        case otherGameLoaded

        var errorDescription: String? {
            switch self {
            case .missing(let path): return "The game is missing from the app (\(path))."
            case .dlopen(let message): return "The game could not be loaded: \(message)"
            case .symbol(let name): return "The game is incomplete (no \(name))."
            case .otherGameLoaded: return "The other game is already loaded. Relaunch the app to switch games."
            }
        }
    }

    /// The framework this library came from (GameChoice.frameworkName).
    let frameworkName: String

    /// Whether the app embeds the game's framework (visionos/CMakeLists.txt embeds one per
    /// translated product).
    static func isEmbedded(_ frameworkName: String) -> Bool {
        guard let binary = binaryURL(frameworkName) else { return false }
        return FileManager.default.fileExists(atPath: binary.path)
    }

    private static func binaryURL(_ frameworkName: String) -> URL? {
        Bundle.main.privateFrameworksURL?.appendingPathComponent("\(frameworkName).framework/\(frameworkName)")
    }

    /// Loads one game. Both frameworks define the same runtime, so a process holds one: once
    /// loaded, the other game needs a relaunch (as a second run of the same one does).
    static func load(_ frameworkName: String) throws -> GameLibrary {
        if let shared {
            guard shared.frameworkName == frameworkName else { throw LoadError.otherGameLoaded }
            return shared
        }
        guard let binary = binaryURL(frameworkName) else {
            throw LoadError.missing("Frameworks")
        }
        guard FileManager.default.fileExists(atPath: binary.path) else {
            throw LoadError.missing(binary.lastPathComponent)
        }
        guard let handle = dlopen(binary.path, RTLD_NOW | RTLD_GLOBAL) else {
            throw LoadError.dlopen(String(cString: dlerror()))
        }
        let library = try GameLibrary(handle: handle, frameworkName: frameworkName)
        shared = library
        return library
    }

    private init(handle: UnsafeMutableRawPointer, frameworkName: String) throws {
        self.handle = handle
        self.frameworkName = frameworkName
        func symbol<T>(_ name: String, as type: T.Type) throws -> T {
            guard let address = dlsym(handle, name) else { throw LoadError.symbol(name) }
            return unsafeBitCast(address, to: type)
        }
        setDirectoriesFunction = try symbol("mkw_visionos_set_directories", as: SetDirectories.self)
        setLayerRendererFunction = try symbol("mkw_visionos_set_layer_renderer", as: SetPointer.self)
        spatialEventFunction = try symbol("mkw_visionos_spatial_event", as: SpatialEvent.self)
        layerInvalidatedFunction = try symbol("mkw_visionos_layer_invalidated", as: BoolFunction.self)
        startGameFunction = try symbol("mkw_visionos_start_game", as: BoolFunction.self)
        gameRunningFunction = try symbol("mkw_visionos_game_running", as: BoolFunction.self)
        exitCodeFunction = try symbol("mkw_visionos_exit_code", as: IntFunction.self)
        requestQuitFunction = try symbol("mkw_visionos_request_quit", as: VoidFunction.self)
        lastErrorFunction = try symbol("mkw_visionos_last_error", as: StringFunction.self)
        realArmsFunction = try symbol("mkw_visionos_real_arms", as: BoolFunction.self)
        foveationFunction = try symbol("mkw_visionos_foveation", as: BoolFunction.self)
        renderScaleFunction = try symbol("mkw_visionos_render_scale", as: FloatFunction.self)
        setDefaultRenderQualityFunction = try symbol("mkw_visionos_set_default_render_quality", as: SetFloat.self)
        displayLayerFunction = try symbol("mkw_visionos_display_layer", as: PointerFunction.self)
        setWindowVisibleFunction = try symbol("mkw_visionos_set_window_visible", as: SetBool.self)
        sceneActiveFunction = try symbol("mkw_visionos_scene_active", as: VoidFunction.self)
        windowPointerFunction = try symbol("mkw_visionos_window_pointer", as: WindowPointer.self)
        toggleSettingsFunction = try symbol("mkw_visionos_toggle_settings", as: VoidFunction.self)
        presentationStateFunction = try symbol("mkw_visionos_presentation_state", as: PresentationState.self)
        recenterFunction = try symbol("mkw_visionos_recenter", as: VoidFunction.self)
    }

    func setDirectories(data: String, resources: String) {
        setDirectoriesFunction(data, resources)
    }

    func setLayerRenderer(_ renderer: UnsafeMutableRawPointer) { setLayerRendererFunction(renderer) }

    func spatialEvent(id: UInt64, phase: Int32, chirality: Int32, ray: (origin: SIMD3<Float>, direction: SIMD3<Float>)?,
                      pose: SIMD3<Float>?) {
        let origin = ray?.origin ?? .zero
        let direction = ray?.direction ?? .zero
        let position = pose ?? .zero
        spatialEventFunction(id, phase, chirality, ray != nil, origin.x, origin.y, origin.z,
                             direction.x, direction.y, direction.z, pose != nil, position.x, position.y, position.z)
    }

    var layerInvalidated: Bool { layerInvalidatedFunction() }
    func startGame() -> Bool { startGameFunction() }
    var gameRunning: Bool { gameRunningFunction() }
    var exitCode: Int32 { exitCodeFunction() }
    func requestQuit() { requestQuitFunction() }
    /// [vr] real_arms: whether the immersive space shows the wearer's own arms.
    var realArms: Bool { realArmsFunction() }
    /// [vr] foveation, as off or on: whether the immersive space's layer is foveated.
    var foveation: Bool { foveationFunction() }
    /// [vr] render_scale.
    var renderScale: Float { renderScaleFunction() }
    /// The system's default render quality, which the render scale multiplies on a foveated layer.
    func setDefaultRenderQuality(_ quality: Float) { setDefaultRenderQualityFunction(quality) }
    /// The CAMetalLayer the game presents its flat image to (mkw_visionos_display_layer).
    var displayLayer: UnsafeMutableRawPointer? { displayLayerFunction() }
    func setWindowVisible(_ visible: Bool) { setWindowVisibleFunction(visible) }
    /// A scene of the app is active in front of the player (mkw_visionos_scene_active): the
    /// game's frames resume if SDL still held them as backgrounded.
    func sceneActive() { sceneActiveFunction() }
    /// A pinch on the game window: phase 0 began, 1 moved, 2 ended, 3 cancelled; (u, v) on the
    /// displayed image, 0..1 from its top left.
    func windowPointer(phase: Int32, u: Float, v: Float) { windowPointerFunction(phase, u, v) }
    func toggleSettings() { toggleSettingsFunction() }
    /// Seats the player again where they are now (mkw_visionos_recenter).
    func recenter() { recenterFunction() }
    /// What the game wants of the immersive space (mkw_visionos_presentation_state): whether it
    /// should be open, whether the headset presents the game, and the race scenes entered so far.
    func presentationState() -> (spaceWanted: Bool, headsetPresenting: Bool, raceSerial: UInt32) {
        var serial: UInt32 = 0
        let bits = presentationStateFunction(&serial)
        return (bits & 1 != 0, bits & 2 != 0, serial)
    }
    var lastError: String { lastErrorFunction().map { String(cString: $0) } ?? "" }
}
