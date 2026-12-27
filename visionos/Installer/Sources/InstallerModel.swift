// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import Combine
import UniformTypeIdentifiers

/// What Make-VisionOS-App.command --check found on this Mac.
struct MacReport: Equatable {
    struct Check: Equatable, Identifiable {
        enum State: String { case ok, warn, missing }
        let id: String
        let state: State
        let title: String
        let detail: String
    }

    struct Team: Equatable, Identifiable {
        let id: String
        let name: String
    }

    struct Headset: Equatable, Identifiable {
        let id: String
        let name: String
        let state: String

        /// devicectl's states in the words the Settings app uses.
        var stateText: String {
            if state.hasPrefix("connected") { return "Connected" }
            if state.hasPrefix("available") { return "Paired" }
            return "Paired, not in reach"
        }
    }

    struct App: Equatable {
        let bundleID: String
        let expires: Date?
        /// The team that signed it.
        let team: String
    }

    var checks: [Check] = []
    var missingTools: [String] = []
    var teams: [Team] = []
    var headsets: [Headset] = []
    var discReady = false
    var packVersion: String?
    /// "base" or "both": the games the last translation holds.
    var translation: String?
    var app: App?

    func check(_ id: String) -> Check? { checks.first { $0.id == id } }

    mutating func apply(_ event: ScriptEvent) {
        switch event {
        case .check(let id, let state, let title, let detail):
            checks.append(Check(id: id, state: Check.State(rawValue: state) ?? .missing, title: title, detail: detail))
        case .tools(let names): missingTools = names
        case .team(let id, let name): teams.append(Team(id: id, name: name))
        case .device(let id, let name, let state): headsets.append(Headset(id: id, name: name, state: state))
        case .discReady: discReady = true
        case .pack(let version): packVersion = version
        case .translation(let profile): translation = profile
        case .app(let bundleID, let expires, let team): app = App(bundleID: bundleID, expires: expires, team: team)
        default: break
        }
    }
}

/// The games the headset app carries.
enum GameSelection: String, CaseIterable, Identifiable {
    case base, retroRewind

    var id: String { rawValue }

    var title: String {
        switch self {
        case .base: return "Mario Kart Wii"
        case .retroRewind: return "Retro Rewind"
        }
    }
}

/// The player's choices, kept between runs.
struct InstallerSettings: Codable, Equatable {
    var game: GameSelection = .retroRewind
    /// Empty: the one that signed the last build, or the only one there is.
    var team = ""
    /// Empty: the first paired headset.
    var headset = ""
    /// Empty: made from the team's id, or what the last build used.
    var bundleID = ""
    /// A RetroRewind6 folder to use instead of the pack from Retro Rewind's server.
    var packFolder = ""
    var installs = true
    var copiesDisc = true
    /// 0: one per processor core.
    var jobs = 0
    var offline = false
}

extension GameSelection: Codable {}

/// One thing the app has running, or the last one it ran.
@MainActor
final class Job: ObservableObject, Identifiable {
    enum Kind: Equatable { case build, signAgain, platform, tools }
    enum State: Equatable { case running, succeeded, failed, cancelled }

    let kind: Kind
    let log: BuildLog
    let started = Date()
    @Published fileprivate(set) var ended: Date?
    @Published fileprivate(set) var state: State = .running
    @Published fileprivate(set) var progress = BuildProgress()
    fileprivate var runner: ScriptRunner?

    fileprivate init(kind: Kind) {
        self.kind = kind
        log = BuildLog(name: kind.logName)
    }

    /// The build has steps; the others are a single command.
    var hasSteps: Bool { kind == .build || kind == .signAgain }
}

extension Job.Kind {
    var title: String {
        switch self {
        case .build: return "Building WiiCompiled Vision"
        case .signAgain: return "Signing the app again"
        case .platform: return "Downloading the visionOS platform"
        case .tools: return "Installing the build tools"
        }
    }

    fileprivate var logName: String {
        switch self {
        case .build: return "build"
        case .signAgain: return "sign again"
        case .platform: return "visionOS platform"
        case .tools: return "build tools"
        }
    }
}

@MainActor
final class InstallerModel: ObservableObject {
    enum Page: String, CaseIterable, Identifiable {
        case home, mac, build, settings
        var id: String { rawValue }
    }

    /// What Home's main button does: always the next step.
    enum NextStep: Equatable {
        case findProject, checking, finishSetup, chooseTeam, chooseDisc, build, showBuild
    }

    @Published var page: Page = .home
    @Published private(set) var repository: URL?
    @Published private(set) var report = MacReport()
    @Published private(set) var checking = false
    /// The --check run itself went wrong, which leaves nothing to show.
    @Published private(set) var checkError: String?
    @Published private(set) var job: Job?
    /// The disc image the next build extracts.
    @Published var disc: URL?
    @Published var settings: InstallerSettings {
        didSet {
            if let data = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(data, forKey: Self.settingsKey) }
        }
    }

    static let discExtensions = ["iso", "rvz", "wbfs", "ciso", "gcm"]
    private static let settingsKey = "settings"
    private static let repositoryKey = "repository"
    private static let script = "visionos/Make-VisionOS-App.command"
    private var jobChanges: AnyCancellable?
    /// What the last build was asked for, for Try again to ask the same.
    private var lastBuild: (signAgain: Bool, retranslate: Bool, updatePack: Bool) = (false, false, false)
    private var sleepAssertion: NSObjectProtocol?

    init() {
        settings = UserDefaults.standard.data(forKey: Self.settingsKey)
            .flatMap { try? JSONDecoder().decode(InstallerSettings.self, from: $0) } ?? InstallerSettings()
        repository = Self.findRepository()
        refresh()
    }

    // MARK: The project

    /// The folder this app was built from (Build-Installer.sh records it), one the player chose, or
    /// the one the app sits in.
    private static func findRepository() -> URL? {
        var candidates: [URL] = []
        if let chosen = UserDefaults.standard.string(forKey: repositoryKey) { candidates.append(URL(fileURLWithPath: chosen)) }
        if let built = Bundle.main.object(forInfoDictionaryKey: "MKWRepositoryRoot") as? String { candidates.append(URL(fileURLWithPath: built)) }
        var parent = Bundle.main.bundleURL.deletingLastPathComponent()
        while parent.path != "/" {
            candidates.append(parent)
            parent.deleteLastPathComponent()
        }
        return candidates.first(where: isRepository)
    }

    private static func isRepository(_ url: URL) -> Bool {
        FileManager.default.isExecutableFile(atPath: url.appendingPathComponent(script).path)
    }

    func chooseRepository() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Choose the Wiicompiled_VR folder (the project's own, holding visionos/)."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard Self.isRepository(url) else {
            alert("That is not the project's folder", "There is no \(Self.script) in \(url.lastPathComponent).")
            return
        }
        UserDefaults.standard.set(url.path, forKey: Self.repositoryKey)
        repository = url
        refresh()
    }

    // MARK: This Mac

    var isRunning: Bool { job?.state == .running }

    /// The last known state stays on screen until the new one is complete.
    func refresh() {
        guard let repository, !checking else { return }
        checking = true
        checkError = nil
        Task {
            var found = MacReport()
            let runner = ScriptRunner(executable: repository.appendingPathComponent(Self.script), arguments: ["--check"],
                                      directory: repository, environment: ["MKW_BUILD_EVENTS": "1"]) { lines in
                for line in lines { if let event = ScriptEvent.parse(line.text) { found.apply(event) } }
            }
            do {
                // It fails while something is missing, which the report itself says.
                _ = try await runner.run()
                if found.checks.isEmpty { checkError = "The project's script did not report on this Mac." }
            } catch {
                checkError = "The project's script could not be started: \(error.localizedDescription)"
            }
            if !found.checks.isEmpty { report = found }
            checking = false
        }
    }

    /// The team the app is signed with: the chosen one, or the one that signed the app built here
    /// last (another's would be a second app, without this one's saves), or the only one.
    var team: String? {
        if !settings.team.isEmpty { return settings.team }
        if let last = report.app?.team, report.teams.contains(where: { $0.id == last }) { return last }
        return report.teams.count == 1 ? report.teams[0].id : nil
    }

    var teamName: String? {
        guard let team else { return nil }
        let name = report.teams.first { $0.id == team }?.name ?? ""
        return name.isEmpty ? team : name
    }

    var headset: MacReport.Headset? {
        report.headsets.first { $0.id == settings.headset } ?? report.headsets.first
    }

    /// The checks a build cannot start without. The headset is one only while the app is to be
    /// installed, and a team typed in Settings stands in for one Xcode does not list.
    func isBlocking(_ check: MacReport.Check) -> Bool {
        switch check.id {
        // None, or several and none chosen.
        case "team": return team == nil
        case "headset": return check.state == .missing && settings.installs
        default: return check.state == .missing
        }
    }

    var nextStep: NextStep {
        if isRunning { return .showBuild }
        if repository == nil { return .findProject }
        if report.checks.isEmpty { return .checking }
        let blocking = report.checks.filter(isBlocking)
        if !blocking.isEmpty { return blocking.map(\.id) == ["team"] && report.teams.count > 1 ? .chooseTeam : .finishSetup }
        if !report.discReady && disc == nil { return .chooseDisc }
        return .build
    }

    // MARK: The disc

    func chooseDisc() {
        let panel = NSOpenPanel()
        panel.allowsOtherFileTypes = false
        panel.allowedContentTypes = Self.discExtensions.compactMap { .init(filenameExtension: $0) }
        panel.message = "Choose your own Mario Kart Wii disc image (PAL, RMCP01)."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        disc = url
    }

    /// A file dropped on the window. Returns whether it is a disc image.
    func dropDisc(_ urls: [URL]) -> Bool {
        guard !isRunning, let url = urls.first(where: { Self.discExtensions.contains($0.pathExtension.lowercased()) }) else { return false }
        disc = url
        page = .home
        return true
    }

    func choosePackFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Choose a RetroRewind6 folder."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let files = FileManager.default
        for folder in [url, url.appendingPathComponent("RetroRewind6")]
        where files.fileExists(atPath: folder.appendingPathComponent("Binaries/Code.pul").path) {
            settings.packFolder = folder.path
            return
        }
        alert("That is not a Retro Rewind pack", "A RetroRewind6 folder holds Binaries/Code.pul.")
    }

    // MARK: Building

    /// The script's arguments for a build with the player's choices.
    func arguments(signAgain: Bool, retranslate: Bool, updatePack: Bool) -> [String] {
        var arguments: [String] = []
        if let team { arguments += ["--team", team] }
        if !settings.bundleID.isEmpty { arguments += ["--bundle-id", settings.bundleID] }
        if settings.jobs > 0 { arguments += ["--jobs", String(settings.jobs)] }
        if settings.offline { arguments.append("--offline") }
        if settings.installs || signAgain {
            if let headset { arguments += ["--device", headset.id] }
        } else {
            arguments.append("--no-install")
        }

        if signAgain {
            // The script finds the pack it downloaded itself; one from another folder it must be
            // told of, or the app would be rebuilt without Retro Rewind.
            if !settings.packFolder.isEmpty, report.translation == "both" { arguments += ["--retro-rewind", settings.packFolder] }
            return arguments + ["--reinstall"]
        }
        if let disc { arguments += ["--game", disc.path] }
        if settings.game == .retroRewind {
            arguments += ["--retro-rewind", settings.packFolder.isEmpty || updatePack ? "download" : settings.packFolder]
        }
        if !settings.copiesDisc { arguments.append("--no-disc-copy") }
        // --retranslate also downloads the pack again, which only an update wants; a translation
        // redone for its own sake takes the folder that is already there.
        if retranslate || updatePack { arguments.append("--retranslate") }
        if retranslate, !updatePack, settings.game == .retroRewind, settings.packFolder.isEmpty, report.packVersion != nil,
           let repository, let index = arguments.firstIndex(of: "download") {
            arguments[index] = repository.appendingPathComponent(".scratch/retro-rewind/RetroRewind6").path
        }
        return arguments
    }

    func build(signAgain: Bool = false, retranslate: Bool = false, updatePack: Bool = false) {
        guard let repository, !isRunning else { return }
        let arguments = arguments(signAgain: signAgain, retranslate: retranslate, updatePack: updatePack)
        lastBuild = (signAgain, retranslate, updatePack)
        page = .build
        start(signAgain ? .signAgain : .build, executable: repository.appendingPathComponent(Self.script), arguments: arguments,
              environment: ["MKW_BUILD_EVENTS": "1"])
    }

    /// The last run again, with the choices as they are now.
    func retry() {
        guard let kind = job?.kind else { return }
        switch kind {
        case .build, .signAgain:
            build(signAgain: lastBuild.signAgain, retranslate: lastBuild.retranslate, updatePack: lastBuild.updatePack)
        case .platform: downloadPlatform()
        case .tools: installTools()
        }
    }

    // MARK: Setting this Mac up

    func downloadPlatform() {
        start(.platform, executable: URL(fileURLWithPath: "/usr/bin/xcodebuild"), arguments: ["-downloadPlatform", "visionOS"],
              environment: ["DEVELOPER_DIR": xcode.appendingPathComponent("Contents/Developer").path])
    }

    var homebrew: URL? {
        ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].map { URL(fileURLWithPath: $0) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Homebrew's own dotnet formula: the dotnet-sdk cask is an installer package, which asks for
    /// an administrator's password in a Terminal.
    func installTools() {
        guard let homebrew else { return }
        start(.tools, executable: homebrew, arguments: ["install"] + report.missingTools,
              environment: ["NONINTERACTIVE": "1", "HOMEBREW_NO_ENV_HINTS": "1"])
    }

    var xcode: URL {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.dt.Xcode") ?? URL(fileURLWithPath: "/Applications/Xcode.app")
    }

    func openXcode() {
        NSWorkspace.shared.openApplication(at: xcode, configuration: NSWorkspace.OpenConfiguration())
    }

    // MARK: Running

    private func start(_ kind: Job.Kind, executable: URL, arguments: [String], environment: [String: String]) {
        guard !isRunning else { return }
        let job = Job(kind: kind)
        self.job = job
        // Home, the sidebar and the Build page all follow the running job.
        jobChanges = job.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        // An hour of compiling must not end because the Mac dozed off.
        sleepAssertion = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: kind.title)
        job.log.append(["$ \(executable.path) \(arguments.joined(separator: " "))"])

        let runner = ScriptRunner(executable: executable, arguments: arguments, directory: repository, environment: environment) { [weak self, weak job] lines in
            guard let self, let job else { return }
            self.receive(lines, for: job)
        }
        job.runner = runner
        Task {
            do {
                finish(job, try await runner.run())
            } catch {
                job.progress.failure = "It could not be started: \(error.localizedDescription)"
                finish(job, .failed(-1))
            }
        }
    }

    private func receive(_ lines: [LineSplitter.Line], for job: Job) {
        var progress = job.progress
        var kept: [String] = []
        let wasWaiting = progress.waitingForHeadset
        for line in lines {
            if case .step("compile-app", _) = progress.read(line.text) { countSources(for: job) }
            if !line.transient && !ScriptEvent.isEventLine(line.text) { kept.append(line.text) }
        }
        if progress != job.progress { job.progress = progress }
        job.log.append(kept)
        if progress.waitingForHeadset && !wasWaiting { NSApp.requestUserAttention(.criticalRequest) }
    }

    /// Counts what there is to compile, off the main thread: the project file is large and the
    /// build folder deep.
    private func countSources(for job: Job) {
        guard let repository else { return }
        let build = repository.appendingPathComponent("build-visionos")
        Task.detached(priority: .utility) {
            let present = XcodeProjectSources.compiledCount(in: build)
            let total = XcodeProjectSources.count(project: build.appendingPathComponent("WiiCompiledVision.xcodeproj"), target: "WiiCompiledVision") ?? 0
            await MainActor.run {
                job.progress.filesAlreadyCompiled = max(0, present - job.progress.filesCompiled)
                job.progress.filesToCompile = total
            }
        }
    }

    private func finish(_ job: Job, _ outcome: ScriptRunner.Outcome) {
        job.ended = Date()
        job.runner = nil
        switch outcome {
        case .succeeded:
            job.state = .succeeded
            if job.kind == .build { disc = nil }
        case .failed:
            if job.progress.failure == nil {
                job.progress.failure = job.hasSteps ? "The build stopped before it was done." : "\(job.kind.title) did not work."
            }
            job.progress.stop()
            job.state = .failed
        case .cancelled:
            job.progress.stop()
            job.state = .cancelled
        }
        if let sleepAssertion { ProcessInfo.processInfo.endActivity(sleepAssertion) }
        sleepAssertion = nil
        if outcome != .cancelled { NSApp.requestUserAttention(.informationalRequest) }
        refresh()
    }

    func cancel() { job?.runner?.cancel() }

    func revealInFinder(_ path: String) {
        guard let repository else { return }
        NSWorkspace.shared.activateFileViewerSelecting([repository.appendingPathComponent(path)])
    }

    private func alert(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.runModal()
    }
}
