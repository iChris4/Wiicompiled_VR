// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// How far a run of Make-VisionOS-App.command is, built up from its events.
struct BuildProgress: Equatable {
    enum StepState: Equatable { case pending, active, done, skipped, failed }

    struct Step: Equatable, Identifiable {
        let id: Int
        let title: String
        var state: StepState = .pending
        /// The latest thing the script said about it.
        var detail = ""
    }

    /// The script's seven steps.
    var steps = [
        Step(id: 1, title: "Check this Mac"),
        Step(id: 2, title: "Extract the disc"),
        Step(id: 3, title: "Get Retro Rewind"),
        Step(id: 4, title: "Translate the game"),
        Step(id: 5, title: "Build and sign the app"),
        Step(id: 6, title: "Copy the disc to the headset"),
        Step(id: 7, title: "Open it on the headset"),
    ]
    /// What the step in progress is doing, and how far along it is when that is known.
    var activity = ""
    var fraction: Double?
    var figures = ""
    /// The headset cannot be reached: the script is waiting for the player to put it on.
    var waitingForHeadset = false
    var failure: String?
    var hints: [String] = []
    /// The compilers' own errors, for a build that fails.
    var toolErrors: [String] = []
    var finished = false

    /// The files a first build compiles, of which an interrupted one left some behind.
    var filesToCompile = 0
    var filesAlreadyCompiled = 0
    private(set) var filesCompiled = 0
    /// Xcode has another visionOS SDK than last time: everything is compiled again, whatever
    /// earlier builds left behind.
    private var compilesAll = false

    /// What was read so far of the reason below a "CMake Error at ...:".
    private var cmakeReason: [String]?

    var activeStep: Step? { steps.first { $0.state == .active } }

    /// Takes in one line of the output, and says what it was.
    @discardableResult
    mutating func read(_ line: String) -> ScriptEvent? {
        if let reason = cmakeReason {
            // The reason is indented and wrapped; its first two lines say what is wrong, and the
            // rest is general advice.
            if line.hasPrefix("  "), reason.count < 2 {
                cmakeReason = reason + [line.trimmingCharacters(in: .whitespaces)]
                return nil
            }
            cmakeReason = nil
            if !reason.isEmpty { apply(.toolError(reason.joined(separator: " "))) }
        }
        guard let event = ScriptEvent.parse(line) else { return nil }
        apply(event)
        return event
    }

    mutating func apply(_ event: ScriptEvent) {
        switch event {
        case .stage(let number):
            for index in steps.indices where steps[index].id < number {
                // A step the script never announced had nothing to do (Retro Rewind without the
                // mod, the disc when signing again).
                if steps[index].state == .pending { steps[index].state = .skipped }
                if steps[index].state == .active { steps[index].state = .done }
            }
            update(number) { $0.state = .active }
            startActivity("")
        case .skipped(let number):
            update(number) { $0.state = .skipped }
        case .note(let text):
            updateActive { $0.detail = Self.appWording(text) }
            startActivity(Self.appWording(text))
        case .done(let text):
            updateActive { $0.detail = Self.appWording(text) }
            startActivity("")
        case .step(let id, let text):
            if id == "sdk-changed" { compilesAll = true }
            startActivity(text)
        case .copied(let done, let total, let rate):
            waitingForHeadset = false
            activity = "Copying the disc"
            fraction = total > 0 ? Double(done) / Double(total) : nil
            figures = "\(Self.size(done)) of \(Self.size(total))"
            if rate > 0, done < total { figures += ", \(Self.size(rate))/s" }
        case .headsetWaiting:
            waitingForHeadset = true
        case .headsetReached:
            waitingForHeadset = false
        case .percent(let value):
            fraction = value
            figures = String(format: "%.0f%%", (value * 100).rounded(.down))
        case .counted(let done, let total):
            fraction = Double(done) / Double(total)
            figures = "\(done.formatted()) of \(total.formatted()) files"
        case .compiled:
            filesCompiled += 1
            let already = compilesAll ? 0 : filesAlreadyCompiled
            let present = already + filesCompiled
            // Once nearly everything has been compiled before, this is an update: how many files
            // it touches is only known at the end.
            if filesToCompile > 0, already < filesToCompile * 9 / 10 {
                fraction = min(Double(present) / Double(filesToCompile), 0.99)
                figures = "\(min(present, filesToCompile).formatted()) of \(filesToCompile.formatted()) files"
            } else {
                figures = filesCompiled == 1 ? "1 file" : "\(filesCompiled.formatted()) files"
            }
        case .failed(let message):
            failure = Self.appWording(message)
            waitingForHeadset = false
            updateActive { $0.state = .failed }
        case .hint(let text):
            hints.append(Self.appWording(text))
        case .toolError(let text):
            if !toolErrors.contains(text) { toolErrors.append(text) }
        case .cmakeError:
            cmakeReason = []
        case .finished:
            finished = true
            updateActive { $0.state = .done }
            for index in steps.indices where steps[index].state == .pending { steps[index].state = .skipped }
            startActivity("")
        case .check, .tools, .team, .device, .discReady, .pack, .translation, .app:
            break
        }
    }

    /// The run ended without the script saying how: cancelled, or it died.
    mutating func stop() {
        updateActive { $0.state = .failed }
        startActivity("")
        waitingForHeadset = false
    }

    private mutating func startActivity(_ text: String) {
        activity = text
        fraction = nil
        figures = ""
    }

    private mutating func update(_ number: Int, _ change: (inout Step) -> Void) {
        if let index = steps.firstIndex(where: { $0.id == number }) { change(&steps[index]) }
    }

    private mutating func updateActive(_ change: (inout Step) -> Void) {
        if let index = steps.firstIndex(where: { $0.state == .active }) { change(&steps[index]) }
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// The script's advice is written for a Terminal; the same choices are on this app's pages.
    static func appWording(_ text: String) -> String {
        let replacements = [
            "run again with --bundle-id com.yourname.wiicompiled": "set your own in Settings, such as com.yourname.wiicompiled",
            "Run again with --team TEAMID (the one to sign the app with).": "Choose the one that signs the app in Settings.",
            "run without --reinstall first": "build the app first",
            "; or pass --device UDID, or --no-install": "",
            " Or pass --team TEAMID.": "",
            "run this script again": "try again",
            "run the script again": "try again",
            "Run this script again": "Try again",
            "Run the script again": "Try again",
            "; see the messages above": "",
        ]
        return replacements.reduce(text) { $0.replacingOccurrences(of: $1.key, with: $1.value) }
            // "Already extracted (Assets/DATA); pass --game IMAGE to extract again"
            .replacingOccurrences(of: "; pass --.*$", with: "", options: .regularExpression)
    }
}

/// The files Xcode compiles for the headset app, counted from the project CMake generated:
/// xcodebuild never says how many are left.
enum XcodeProjectSources {
    /// The non-Swift sources of a target and of everything it depends on.
    static func count(project: URL, target: String) -> Int? {
        guard let data = try? Data(contentsOf: project.appendingPathComponent("project.pbxproj")),
              let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let objects = root["objects"] as? [String: [String: Any]],
              let start = objects.first(where: { $0.value["isa"] as? String == "PBXNativeTarget" && $0.value["name"] as? String == target })?.key
        else { return nil }

        var visited: Set<String> = []
        var open = [start]
        var total = 0
        while let key = open.popLast() {
            guard visited.insert(key).inserted, let object = objects[key] else { continue }
            for dependency in object["dependencies"] as? [String] ?? [] {
                if let next = objects[dependency]?["target"] as? String { open.append(next) }
            }
            for phase in object["buildPhases"] as? [String] ?? [] {
                guard let phaseObject = objects[phase], phaseObject["isa"] as? String == "PBXSourcesBuildPhase" else { continue }
                for file in phaseObject["files"] as? [String] ?? [] {
                    guard let reference = objects[file]?["fileRef"] as? String, let path = objects[reference]?["path"] as? String,
                          !path.hasSuffix(".swift") else { continue }
                    total += 1
                }
            }
        }
        return total
    }

    /// The object files earlier builds left in Xcode's build folder.
    static func compiledCount(in buildDirectory: URL) -> Int {
        guard let files = FileManager.default.enumerator(at: buildDirectory, includingPropertiesForKeys: nil) else { return 0 }
        var count = 0
        for case let file as URL in files where file.pathExtension == "o" { count += 1 }
        return count
    }
}
