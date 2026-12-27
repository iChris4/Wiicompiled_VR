// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Runs one command and hands over its output line by line, standard error included.
///
/// Its lines arrive on the main actor in batches, a few times a second: xcodebuild prints
/// thousands of them, and each would otherwise redraw the window.
final class ScriptRunner: @unchecked Sendable {
    enum Outcome: Equatable { case succeeded, failed(Int32), cancelled }

    private let process = Process()
    private let queue = DispatchQueue(label: "org.wiicompiled.vision-installer.output")
    private var splitter = LineSplitter()
    private var batch: [LineSplitter.Line] = []
    private var deliveryScheduled = false
    private var cancelled = false
    private let onLines: @MainActor ([LineSplitter.Line]) -> Void

    init(executable: URL, arguments: [String], directory: URL?, environment: [String: String] = [:],
         onLines: @escaping @MainActor ([LineSplitter.Line]) -> Void) {
        self.onLines = onLines
        process.executableURL = executable
        process.arguments = arguments
        if let directory { process.currentDirectoryURL = directory }
        var merged = ProcessInfo.processInfo.environment
        // An app opened from Finder gets the system's bare PATH, without Homebrew's cmake, ninja
        // and dotnet or the .NET installer's own folder.
        merged["PATH"] = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/local/share/dotnet",
                          merged["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"].joined(separator: ":")
        merged.merge(environment) { _, new in new }
        process.environment = merged
        // The script asks its questions only when it has a Terminal to ask them in.
        process.standardInput = FileHandle.nullDevice
    }

    /// Runs to the end. Throws only when the command cannot be started at all.
    func run() async throws -> Outcome {
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let reader = pipe.fileHandleForReading

        let ended = AsyncStream<Void> { continuation in
            process.terminationHandler = { _ in continuation.finish() }
        }
        try process.run()
        // Not until the end of the file: Xcode's build service and dotnet's build server outlive
        // the script and keep its output open, so the script's own exit is what ends the run.
        reader.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self, !data.isEmpty else { handle.readabilityHandler = nil; return }
            self.queue.async { self.receive(self.splitter.append(data)) }
        }
        for await _ in ended {}
        // What the script printed last may still be in the pipe.
        try? await Task.sleep(nanoseconds: 200_000_000)
        reader.readabilityHandler = nil
        let (rest, wasCancelled) = queue.sync { () -> ([LineSplitter.Line], Bool) in
            let rest = batch + splitter.finish()
            batch = []
            return (rest, cancelled)
        }
        await onLines(rest)
        if wasCancelled { return .cancelled }
        return process.terminationStatus == 0 ? .succeeded : .failed(process.terminationStatus)
    }

    /// Stops the command and everything it started. Foundation gives each command a process group
    /// of its own, which the script's cmake, xcodebuild and devicectl are in too.
    func cancel() {
        queue.sync { cancelled = true }
        guard process.isRunning else { return }
        let group = process.processIdentifier
        kill(-group, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [process] in
            if process.isRunning { kill(-group, SIGKILL) }
        }
    }

    private func receive(_ lines: [LineSplitter.Line]) {
        batch += lines
        guard !batch.isEmpty, !deliveryScheduled else { return }
        deliveryScheduled = true
        queue.asyncAfter(deadline: .now() + 0.15) { [self] in
            deliveryScheduled = false
            let lines = batch
            batch = []
            guard !lines.isEmpty else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self.onLines(lines) } }
        }
    }
}

/// The run's transcript: whole in a file, its end in memory for the Build page.
@MainActor
final class BuildLog: ObservableObject {
    /// Counts the changes, for the view to know when to append.
    @Published private(set) var revision = 0
    private(set) var lines: [String] = []
    /// How many lines were dropped from the start of `lines`.
    private(set) var dropped = 0
    let file: URL?
    private let handle: FileHandle?

    private static let keptLines = 4000
    private static let keptFiles = 10
    static let directory = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/WiiCompiled Vision Installer", isDirectory: true)

    init(name: String) {
        let files = FileManager.default
        try? files.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let url = Self.directory.appendingPathComponent("\(formatter.string(from: Date())) \(name).log")
        handle = files.createFile(atPath: url.path, contents: nil) ? try? FileHandle(forWritingTo: url) : nil
        file = handle == nil ? nil : url
        // The names sort by date, so the oldest come first.
        let logs = ((try? files.contentsOfDirectory(at: Self.directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "log" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for old in logs.dropLast(Self.keptFiles) { try? files.removeItem(at: old) }
    }

    func append(_ new: [String]) {
        guard !new.isEmpty else { return }
        try? handle?.write(contentsOf: Data((new.joined(separator: "\n") + "\n").utf8))
        // Compiler command lines run to thousands of characters; the file has them whole.
        lines += new.map { $0.count > 240 ? $0.prefix(240) + "…" : $0 }
        if lines.count > Self.keptLines {
            let excess = lines.count - Self.keptLines
            lines.removeFirst(excess)
            dropped += excess
        }
        revision += 1
    }
}
