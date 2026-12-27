// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Checks how the app reads the script's output. Run by Tests/run-tests.sh.
@main
enum ScriptOutputTests {
    nonisolated(unsafe) static var failures = 0

    static func expect<T: Equatable>(_ actual: T, _ expected: T, line: UInt = #line) {
        guard actual != expected else { return }
        failures += 1
        print("ScriptOutputTests.swift:\(line): expected \(expected), got \(actual)")
    }

    static func progress(_ lines: String...) -> BuildProgress {
        var progress = BuildProgress()
        for line in lines { progress.read(line) }
        return progress
    }

    static func main() {
        events()
        toolOutput()
        lineSplitting()
        steps()
        compiling()
        failing()
        print(failures == 0 ? "All checks passed." : "\(failures) checks failed.")
        exit(failures == 0 ? 0 : 1)
    }

    static func events() {
        expect(ScriptEvent.parse("MKWCBUILD:CHECK:tools\tmissing\tBuild tools\tMissing: ninja"),
               .check(id: "tools", state: "missing", title: "Build tools", detail: "Missing: ninja"))
        expect(ScriptEvent.parse("MKWCBUILD:TOOLS:cmake ninja"), .tools(["cmake", "ninja"]))
        expect(ScriptEvent.parse("MKWCBUILD:TEAM:ABCDE12345\t"), .team(id: "ABCDE12345", name: ""))
        expect(ScriptEvent.parse("MKWCBUILD:DISC:"), .discReady)
        expect(ScriptEvent.parse("MKWCBUILD:APP:org.example\t"), .app(bundleID: "org.example", expires: nil, team: ""))
        expect(ScriptEvent.parse("MKWCBUILD:APP:org.example\t1970-01-02T00:00:00Z\tABCDE12345"),
               .app(bundleID: "org.example", expires: Date(timeIntervalSince1970: 86400), team: "ABCDE12345"))
        expect(ScriptEvent.parse("MKWCBUILD:STEP:translate-base Translating the user-owned base game"),
               .step(id: "translate-base", text: "Translating the user-owned base game"))
        // A text with a colon in it stays whole.
        expect(ScriptEvent.parse("MKWCBUILD:NOTE:Xcode: /Applications/Xcode.app (Xcode 27.3)"), .note("Xcode: /Applications/Xcode.app (Xcode 27.3)"))
        expect(ScriptEvent.parse("MKWCBUILD:SHARDS=/tmp/shards"), nil)
        // Log lines: the events repeat what is printed anyway, the stages of the other scripts do not.
        expect(ScriptEvent.isEventLine("MKWCBUILD:NOTE:x"), true)
        expect(ScriptEvent.isEventLine("MKWCBUILD:STEP:x y"), false)
    }

    static func toolOutput() {
        expect(ScriptEvent.parse("[12/1840] Building CXX object src/a.cpp.o"), .counted(12, of: 1840))
        expect(ScriptEvent.parse("[translator] Using up to 10 worker thread(s)."), nil)
        expect(ScriptEvent.parse("CompileC /a/b.o /a/b.cpp normal arm64 c++"), .compiled)
        expect(ScriptEvent.parse("#########                             12.5%"), .percent(0.125))
        expect(ScriptEvent.parse("Downloading visionOS 27.3 Simulator (25N51): 12.0% (961.2 MB of 8.02 GB)"), .percent(0.12))
        expect(ScriptEvent.parse("-- Optimising for 50% (default)"), nil)
        expect(ScriptEvent.parse("/a/b.cpp:3:1: error: use of undeclared identifier 'x'"), .toolError("use of undeclared identifier 'x'"))
        expect(ScriptEvent.parse("error: No Account for Team \"ABCDE12345\"."), .toolError("No Account for Team \"ABCDE12345\"."))
        expect(ScriptEvent.parse("CompileC /a/error.o /a/error.cpp normal arm64"), .compiled)
        expect(ScriptEvent.parse("    0 warnings, 0 errors"), nil)
        expect(ScriptEvent.parse("CMake Error: The source directory \"/a\" does not exist."),
               .toolError("The source directory \"/a\" does not exist."))
    }

    static func lineSplitting() {
        var splitter = LineSplitter()
        expect(splitter.append(Data("one\ntw".utf8)), [.init(text: "one", transient: false)])
        // A character cut in two by a read is put back together.
        let accent = Array("é".utf8)
        expect(splitter.append(Data("o 5%\r".utf8) + accent[..<1]), [.init(text: "two 5%", transient: true)])
        expect(splitter.append(Data(accent[1...]) + Data("\n\n".utf8)), [.init(text: "é", transient: false)])
        expect(splitter.append(Data("end".utf8)), [])
        expect(splitter.finish(), [.init(text: "end", transient: false)])
        expect(splitter.finish(), [])
    }

    static func steps() {
        // Without Retro Rewind the script goes from 2 to 4, and --no-install ends at 5.
        let build = progress("MKWCBUILD:STAGE:1\tChecking this Mac", "MKWCBUILD:NOTE:Signing team: ABCDE12345",
                             "MKWCBUILD:STAGE:2\tExtracting the disc", "MKWCBUILD:DONE:Already extracted",
                             "MKWCBUILD:STAGE:4\tTranslating the game", "MKWCBUILD:STAGE:5\tBuilding", "MKWCBUILD:FINISHED:")
        expect(build.steps.map(\.state), [.done, .done, .skipped, .done, .done, .skipped, .skipped])
        expect(build.steps[1].detail, "Already extracted")
        expect(build.finished, true)
        // Advice about the Terminal's options has no place next to a finished step.
        let extracted = progress("MKWCBUILD:STAGE:2\tExtracting the disc",
                                 "MKWCBUILD:DONE:Already extracted (Assets/DATA); pass --game IMAGE to extract again")
        expect(extracted.steps[1].detail, "Already extracted (Assets/DATA)")

        let signing = progress("MKWCBUILD:STAGE:5\tBuilding", "MKWCBUILD:STAGE:6\tCopying the disc (skipped)", "MKWCBUILD:SKIPPED:6",
                               "MKWCBUILD:STAGE:7\tLaunching")
        expect(signing.steps[5].state, .skipped)
        expect(signing.activeStep?.id, 7)

        let copying = progress("MKWCBUILD:STAGE:6\tCopying", "MKWCBUILD:HEADSET:waiting\t1\t24")
        expect(copying.waitingForHeadset, true)
        let copied = progress("MKWCBUILD:STAGE:6\tCopying", "MKWCBUILD:HEADSET:waiting\t1\t24", "MKWCBUILD:HEADSET:reached",
                              "MKWCBUILD:PROGRESS:500000000\t1000000000\t25000000")
        expect(copied.waitingForHeadset, false)
        expect(copied.fraction, 0.5)
    }

    static func compiling() {
        var first = progress("MKWCBUILD:STAGE:5\tBuilding", "MKWCBUILD:STEP:compile-app Compiling")
        expect(first.fraction, nil)
        first.filesToCompile = 1000
        first.filesAlreadyCompiled = 249
        first.apply(.compiled)
        expect(first.fraction, 0.25)
        // An update of a finished build: no telling how many files it touches.
        var update = progress("MKWCBUILD:STAGE:5\tBuilding", "MKWCBUILD:STEP:compile-app Compiling")
        update.filesToCompile = 1000
        update.filesAlreadyCompiled = 1005
        update.apply(.compiled)
        expect(update.fraction, nil)
        expect(update.figures, "1 file")
        // Another SDK compiles all of it again, over the objects of the last one.
        var newSDK = progress("MKWCBUILD:STAGE:5\tBuilding", "MKWCBUILD:STEP:sdk-changed Setting the project up again",
                              "MKWCBUILD:STEP:compile-app Compiling")
        newSDK.filesToCompile = 1000
        newSDK.filesAlreadyCompiled = 1005
        newSDK.apply(.compiled)
        expect(newSDK.fraction, 0.001)
    }

    static func failing() {
        let failed = progress("MKWCBUILD:STAGE:5\tBuilding", "error: No Account for Team \"X\".", "error: No Account for Team \"X\".",
                              "MKWCBUILD:FAILED:The build or the installation failed; see the messages above.",
                              "MKWCBUILD:HINT:If the bundle identifier is not available, run again with --bundle-id com.yourname.wiicompiled.")
        expect(failed.steps[4].state, .failed)
        expect(failed.failure, "The build or the installation failed.")
        expect(failed.hints, ["If the bundle identifier is not available, set your own in Settings, such as com.yourname.wiicompiled."])
        expect(failed.toolErrors, ["No Account for Team \"X\"."])

        let configuring = progress("MKWCBUILD:STAGE:5\tBuilding", "CMake Error in /a/CMakeLists.txt:",
                                   "  Imported target \"ZLIB::ZLIB\" includes non-existent path", "    \"/a/XROS.sdk/usr/include\"",
                                   "  in its INTERFACE_INCLUDE_DIRECTORIES.  Possible reasons include:",
                                   "CMake Error at /b/CMakeLists.txt:12 (message):", "  Too old", "-- Generating done (0.6s)",
                                   "MKWCBUILD:FAILED:The build or the installation failed; see the messages above.")
        expect(configuring.toolErrors,
               ["Imported target \"ZLIB::ZLIB\" includes non-existent path \"/a/XROS.sdk/usr/include\"", "Too old"])
        expect(configuring.steps[4].state, .failed)
    }
}
