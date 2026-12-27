// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// WiiCompiled Vision Installer: Make-VisionOS-App.command behind a window laid out as Wheel
/// Wizard, the PC launcher, is. The script does the work and is the only place that knows how;
/// this app asks it what the Mac has (--check), passes it the player's choices and shows how far
/// it is.
@main
struct InstallerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = InstallerModel()

    var body: some Scene {
        Window("WiiCompiled Vision Installer", id: "main") {
            RootView()
                .environmentObject(model)
                .frame(minWidth: 700, minHeight: 640)
                .onAppear { delegate.model = model }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 740, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Choose Disc Image…") { model.chooseDisc() }
                    .keyboardShortcut("o")
                    .disabled(model.isRunning)
                Button("Check This Mac Again") { model.refresh() }
                    .keyboardShortcut("r")
                    .disabled(model.checking)
            }
            CommandGroup(replacing: .help) {
                Link("Getting Started Guide", destination: Links.guide)
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: InstallerModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Wheel Wizard has one look, a dark one.
        NSApp.appearance = NSAppearance(named: .darkAqua)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.isRunning, let job = model.job else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "\(job.kind.title) is not done yet"
        alert.informativeText = "Quitting stops it. What is already finished is kept, so the next run goes on from there."
        alert.addButton(withTitle: "Keep Going")
        alert.addButton(withTitle: "Stop and Quit")
        if alert.runModal() == .alertFirstButtonReturn {
            // The window may be the thing that was closed.
            NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
            return .terminateCancel
        }
        model.cancel()
        return .terminateNow
    }
}

enum Links {
    static let guide = URL(string: "https://github.com/iChris4/Wiicompiled_VR/blob/openxr-work/docs/visionos-getting-started.md")!
    static let source = URL(string: "https://github.com/iChris4/Wiicompiled_VR")!
    static let discord = URL(string: "https://discord.gg/vZ7T2wJnsq")!
    static let support = URL(string: "https://ko-fi.com/wheelwizard")!
    static let xcodeInAppStore = URL(string: "macappstore://apps.apple.com/app/xcode/id497799835")!
    static let homebrew = URL(string: "https://brew.sh")!
    /// Xcode's Devices and Simulators window.
    static let xcodeDevices = URL(string: "xcdevice://showDevicesWindow")!
}
