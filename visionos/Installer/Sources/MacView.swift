// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// This Mac: what a build needs, each with the way to get it, and the game's files.
struct MacView: View {
    @EnvironmentObject private var model: InstallerModel

    var body: some View {
        RowPage(title: "This Mac") {
            Button { model.refresh() } label: {
                if model.checking {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .buttonStyle(LauncherButtonStyle(height: 30, iconOnly: true))
            .disabled(model.checking)
            .help("Check again")
            .accessibilityLabel("Check again")
            .padding(.bottom, 2)
        } content: {
            if model.repository == nil {
                RowGroup {
                    Row(title: "Project folder", detail: "The Wiicompiled_VR folder this app builds from is not where it was.", state: .missing) {
                        Button("Find it") { model.chooseRepository() }.buttonStyle(.compactPrimary)
                    }
                }
            }
            if let error = model.checkError { Banner(text: error, kind: .danger) }
            if model.report.checks.isEmpty {
                if model.checking { Text("Checking…").foregroundStyle(Palette.neutral400) }
            } else {
                RowGroup(title: "To build the app") {
                    ForEach(model.report.checks.filter { !["team", "headset"].contains($0.id) }) { check in
                        Row(title: check.title, detail: detail(check), state: check.state) { fix(check) }
                    }
                }
                RowGroup(title: "To put it on the headset") {
                    ForEach(model.report.checks.filter { ["team", "headset"].contains($0.id) }) { check in
                        Row(title: check.title, detail: detail(check), state: state(check)) { fix(check) }
                    }
                }
            }
            RowGroup(title: "Game files") {
                Row(title: "Mario Kart Wii disc", detail: discDetail,
                    state: model.report.discReady || model.disc != nil ? .ok : .missing) {
                    Button(model.report.discReady || model.disc != nil ? "Change" : "Choose") { model.chooseDisc() }
                        .buttonStyle(model.report.discReady || model.disc != nil ? .compact : .compactPrimary)
                        .disabled(model.isRunning)
                }
                if model.settings.game == .retroRewind {
                    Row(title: "Retro Rewind pack", detail: packDetail, state: .ok)
                }
            }
        }
        // The player comes back from Xcode, the App Store or Homebrew's page.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !model.isRunning { model.refresh() }
        }
    }

    // MARK: What each check says

    private func state(_ check: MacReport.Check) -> MacReport.Check.State {
        if check.id == "team", model.team != nil { return .ok }
        if check.id == "team", check.state == .warn { return .missing }
        if check.id == "headset", check.state == .missing, !model.settings.installs { return .warn }
        return check.state
    }

    private func detail(_ check: MacReport.Check) -> String {
        switch check.id {
        case "team":
            if let team = model.teamName { return team }
            return check.state == .warn ? "Several can sign the app. Choose one and keep to it: another team's app is a separate one, with its own saves." : check.detail
        case "headset":
            if let headset = model.headset { return headset.stateText }
            return "On the headset, open Settings > General > Remote Devices. In Xcode's Devices window, pair it, then turn on Developer Mode on the headset when asked."
        case "tools" where check.state == .missing && model.homebrew == nil:
            return "\(check.detail). They come from Homebrew, which is not installed either: follow brew.sh, then come back."
        case "visionos" where check.state == .missing && running(.platform):
            let progress = model.job?.progress
            return ["Downloading", progress?.figures ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")
        case "tools" where check.state == .missing && running(.tools):
            return "Homebrew is installing \(model.report.missingTools.joined(separator: ", "))"
        default:
            return check.detail
        }
    }

    private func running(_ kind: Job.Kind) -> Bool { model.isRunning && model.job?.kind == kind }

    @ViewBuilder private func fix(_ check: MacReport.Check) -> some View {
        switch (check.id, check.state) {
        case ("xcode", .missing):
            if FileManager.default.fileExists(atPath: model.xcode.path) {
                Button("Open Xcode") { model.openXcode() }.buttonStyle(.compactPrimary)
            } else {
                Button("App Store") { NSWorkspace.shared.open(Links.xcodeInAppStore) }.buttonStyle(.compactPrimary)
            }
        case ("visionos", .missing):
            if running(.platform) {
                ProgressView(value: model.job?.progress.fraction).progressViewStyle(.circular).controlSize(.small)
            } else if model.report.check("xcode")?.state == .ok {
                Button("Download") { model.downloadPlatform() }.buttonStyle(.compactPrimary).disabled(model.isRunning)
            }
        case ("tools", .missing):
            if running(.tools) {
                ProgressView().controlSize(.small)
            } else if model.homebrew == nil {
                Button("Get Homebrew") { NSWorkspace.shared.open(Links.homebrew) }.buttonStyle(.compactPrimary)
            } else {
                Button("Install") { model.installTools() }.buttonStyle(.compactPrimary).disabled(model.isRunning)
            }
        case ("team", .missing) where model.team == nil:
            Button("Open Xcode") { model.openXcode() }.buttonStyle(.compactPrimary)
        case ("team", _) where model.report.teams.count > 1:
            TeamPicker()
        case ("headset", .missing):
            Button("Pair in Xcode") { NSWorkspace.shared.open(Links.xcodeDevices) }.buttonStyle(.compactPrimary)
        case ("headset", _) where model.report.headsets.count > 1:
            HeadsetPicker()
        default:
            EmptyView()
        }
    }

    // MARK: The game's files

    private var discDetail: String {
        if let disc = model.disc { return "\(disc.lastPathComponent), checked and extracted by the next build" }
        if model.report.discReady { return "Extracted" }
        return "Your own, unmodified PAL release (RMCP01), as .iso, .rvz, .wbfs, .ciso or .gcm"
    }

    private var packDetail: String {
        if !model.settings.packFolder.isEmpty { return "From \(model.settings.packFolder)" }
        if let version = model.report.packVersion { return "Version \(version)" }
        return "Downloaded from Retro Rewind's own server by the next build, about 1.9 GB"
    }
}

struct TeamPicker: View {
    @EnvironmentObject private var model: InstallerModel

    var body: some View {
        Picker("Signing team", selection: $model.settings.team) {
            Text(model.settings.team.isEmpty && model.team == nil ? "Choose…" : "Automatic").tag("")
            ForEach(model.report.teams) { team in
                Text(team.name.isEmpty ? team.id : team.name).tag(team.id)
            }
            // One Xcode no longer lists, or typed in by hand.
            if !model.settings.team.isEmpty, !model.report.teams.contains(where: { $0.id == model.settings.team }) {
                Text(model.settings.team).tag(model.settings.team)
            }
        }
        .labelsHidden()
        .frame(maxWidth: 190, alignment: .trailing)
        .disabled(model.isRunning)
    }
}

struct HeadsetPicker: View {
    @EnvironmentObject private var model: InstallerModel

    var body: some View {
        Picker("Headset", selection: $model.settings.headset) {
            Text("First one found").tag("")
            ForEach(model.report.headsets) { headset in
                Text("\(headset.name) (\(headset.id.suffix(4)))").tag(headset.id)
            }
            if !model.settings.headset.isEmpty, !model.report.headsets.contains(where: { $0.id == model.settings.headset }) {
                Text("…\(model.settings.headset.suffix(4))").tag(model.settings.headset)
            }
        }
        .labelsHidden()
        .frame(maxWidth: 190, alignment: .trailing)
        .disabled(model.isRunning)
    }
}
