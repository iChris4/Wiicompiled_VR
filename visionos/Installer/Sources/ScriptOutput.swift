// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// One line of Make-VisionOS-App.command's output (or of the tools it runs), as the app reads it.
///
/// The script prints "MKWCBUILD:<KIND>:<fields separated by tabs>" lines when MKW_BUILD_EVENTS=1.
/// The scripts below it (extract-disc.command, local-build-macos.command, Build-VisionOS.sh) name
/// their stages with "MKWCBUILD:STEP:<id> <text>", with or without it. Everything else is the
/// tools' own text, of which only progress figures, compiled files and errors are looked at.
enum ScriptEvent: Equatable {
    // --check
    case check(id: String, state: String, title: String, detail: String)
    case tools([String])
    case team(id: String, name: String)
    case device(id: String, name: String, state: String)
    case discReady
    case pack(version: String)
    case translation(profile: String)
    case app(bundleID: String, expires: Date?, team: String)

    // A build
    case stage(Int)
    case skipped(Int)
    case note(String)
    case done(String)
    case step(id: String, text: String)
    case copied(done: Int64, total: Int64, rate: Int64)
    case headsetWaiting(attempt: Int, of: Int)
    case headsetReached
    case failed(String)
    case hint(String)
    case finished

    // The tools
    case percent(Double)
    case counted(Int, of: Int)
    case compiled
    case toolError(String)
    /// "CMake Error at ...:", whose reason is on the lines below it.
    case cmakeError

    static func parse(_ line: String) -> ScriptEvent? {
        guard line.hasPrefix("MKWCBUILD:") else { return parseTool(line) }
        let body = line.dropFirst("MKWCBUILD:".count)
        guard let colon = body.firstIndex(of: ":") else { return nil }
        let kind = body[..<colon]
        let payload = String(body[body.index(after: colon)...])
        let fields = payload.components(separatedBy: "\t")
        func field(_ index: Int) -> String { index < fields.count ? fields[index] : "" }

        switch kind {
        case "CHECK": return .check(id: field(0), state: field(1), title: field(2), detail: field(3))
        case "TOOLS": return .tools(payload.split(separator: " ").map(String.init))
        case "TEAM": return .team(id: field(0), name: field(1))
        case "DEVICE": return .device(id: field(0), name: field(1), state: field(2))
        case "DISC": return .discReady
        case "PACK": return .pack(version: payload)
        case "TRANSLATION": return .translation(profile: payload)
        case "APP": return .app(bundleID: field(0), expires: ISO8601DateFormatter().date(from: field(1)), team: field(2))
        case "STAGE": return Int(field(0)).map { .stage($0) }
        case "SKIPPED": return Int(field(0)).map { .skipped($0) }
        case "NOTE": return .note(payload)
        case "DONE": return .done(payload)
        case "STEP":
            let parts = payload.split(separator: " ", maxSplits: 1).map(String.init)
            return .step(id: parts.first ?? "", text: parts.count > 1 ? parts[1] : "")
        case "PROGRESS":
            guard let done = Int64(field(0)), let total = Int64(field(1)) else { return nil }
            return .copied(done: done, total: total, rate: Int64(field(2)) ?? 0)
        case "HEADSET":
            if field(0) == "reached" { return .headsetReached }
            return .headsetWaiting(attempt: Int(field(1)) ?? 0, of: Int(field(2)) ?? 0)
        case "FAILED": return .failed(payload)
        case "HINT": return .hint(payload)
        case "FINISHED": return .finished
        default: return nil
        }
    }

    /// Whether the line only repeats, for the app, what the script also prints for people.
    static func isEventLine(_ line: String) -> Bool {
        line.hasPrefix("MKWCBUILD:") && !line.hasPrefix("MKWCBUILD:STEP:")
    }

    private static func parseTool(_ line: String) -> ScriptEvent? {
        // Xcode, one per file. The headset app's own Swift files are one compile for all of them.
        if line.hasPrefix("CompileC ") { return .compiled }
        // Ninja: "[12/1840] Building CXX object ...".
        if line.hasPrefix("["), let close = line.firstIndex(of: "]") {
            let numbers = line[line.index(after: line.startIndex)..<close].split(separator: "/")
            if numbers.count == 2, let done = Int(numbers[0]), let total = Int(numbers[1]), total > 0 {
                return .counted(done, of: total)
            }
        }
        // curl's progress bar ("####   12.3%") and xcodebuild -downloadPlatform ("...: 12.3% (...)").
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasSuffix("%") || trimmed.contains("% ("),
           trimmed.hasPrefix("#") || trimmed.first?.isNumber == true || trimmed.hasPrefix("Downloading"),
           let sign = trimmed.firstIndex(of: "%") {
            let digits = trimmed[..<sign].reversed().prefix { $0.isNumber || $0 == "." }.reversed()
            if let value = Double(String(digits)), (0...100).contains(value) { return .percent(value / 100) }
        }
        if line.hasPrefix("CMake Error: ") { return .toolError(String(line.dropFirst("CMake Error: ".count))) }
        if line.hasPrefix("CMake Error ") { return .cmakeError }
        // clang, Xcode and the scripts. ("0 errors" and file names with "error" in them are not.)
        for marker in ["ERROR: ", ": error: ", "error: ", ": fatal error: "] {
            guard let range = line.range(of: marker) else { continue }
            if marker == "error: " && range.lowerBound != line.startIndex { continue }
            return .toolError(String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces))
        }
        return nil
    }
}

/// Splits a byte stream into lines. A carriage return ends a line too: that is how curl and
/// xcodebuild redraw their progress, and such a line is not worth keeping in a log.
struct LineSplitter {
    struct Line: Equatable {
        let text: String
        /// Ended by a carriage return, to be drawn over by the next one.
        let transient: Bool
    }

    private var pending = Data()

    mutating func append(_ data: Data) -> [Line] {
        pending.append(data)
        var lines: [Line] = []
        var start = pending.startIndex
        var index = start
        while index < pending.endIndex {
            let byte = pending[index]
            if byte == 0x0A || byte == 0x0D {
                if index > start {
                    lines.append(Line(text: String(decoding: pending[start..<index], as: UTF8.self), transient: byte == 0x0D))
                }
                start = pending.index(after: index)
            }
            index = pending.index(after: index)
        }
        pending = Data(pending[start...])
        return lines
    }

    /// What is left when the stream ends without a line break.
    mutating func finish() -> [Line] {
        defer { pending = Data() }
        return pending.isEmpty ? [] : [Line(text: String(decoding: pending, as: UTF8.self), transient: false)]
    }
}
