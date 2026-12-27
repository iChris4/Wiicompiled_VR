// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// Settings: the script's options, for the players who need them.
struct InstallerSettingsView: View {
    @EnvironmentObject private var model: InstallerModel
    @State private var confirming: Confirmation?

    private enum Confirmation: Identifiable {
        case updatePack, retranslate
        var id: Self { self }
    }

    private static let cores = ProcessInfo.processInfo.processorCount

    var body: some View {
        RowPage(title: "Settings") { EmptyView() } content: {
            Group {
                signing
                headset
                retroRewind
                building
            }
            .disabled(model.isRunning)
            files
        }
        .toggleStyle(.switch)
        .alert(item: $confirming) { confirmation in
            switch confirmation {
            case .updatePack:
                return Alert(title: Text("Update Retro Rewind?"),
                             message: Text("This downloads the newest pack (about 1.9 GB), translates the game again and rebuilds the app. Then press Update on the headset, which brings its own pack to the same version."),
                             primaryButton: .default(Text("Update")) { model.build(updatePack: true) }, secondaryButton: .cancel())
            case .retranslate:
                return Alert(title: Text("Translate the game again?"),
                             message: Text("A build does this by itself when the disc or the pack changes. Do it by hand after updating the project, or when a translation went wrong. It takes a few minutes, and the app is rebuilt."),
                             primaryButton: .default(Text("Translate")) { model.build(retranslate: true) }, secondaryButton: .cancel())
            }
        }
    }

    private var signing: some View {
        RowGroup(title: "Signing") {
            Row(title: "Team", detail: "\(model.teamName.map { "Signs as \($0)" } ?? "From the Apple IDs signed in to Xcode"). Another team's app is a separate one, with its own saves.") { TeamPicker() }
            Row(title: "Bundle identifier", detail: "Leave it empty unless Xcode says the identifier is not available. Another one installs a second app.") {
                TextField("", text: $model.settings.bundleID, prompt: Text(model.report.app?.bundleID ?? "Automatic").foregroundStyle(Palette.neutral500))
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.neutral200)
                    .autocorrectionDisabled()
                    .padding(.horizontal, 8)
                    .frame(width: 210, height: 26)
                    .background(Palette.neutral800, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
        }
    }

    private var headset: some View {
        RowGroup(title: "Headset") {
            Row(title: "Install on the headset", detail: "Off, the app is only built, into build-visionos.") {
                Toggle("Install on the headset", isOn: $model.settings.installs).labelsHidden()
            }
            if model.settings.installs {
                if model.report.headsets.count > 1 { Row(title: "Which one") { HeadsetPicker() } }
                Row(title: "Copy the disc", detail: "About 2.5 GB, skipped when the headset has it. Off if you copy it yourself with Finder.") {
                    Toggle("Copy the disc", isOn: $model.settings.copiesDisc).labelsHidden()
                }
            }
        }
    }

    private var retroRewind: some View {
        RowGroup(title: "Retro Rewind") {
            let automatic = model.settings.packFolder.isEmpty
            Row(title: automatic ? "Downloaded for you" : "Chosen by hand",
                detail: automatic ? "The pack comes from Retro Rewind's own server." : model.settings.packFolder) {
                HStack(spacing: 6) {
                    if !automatic { Button("Automatic") { model.settings.packFolder = "" }.buttonStyle(.compact) }
                    Button("Choose") { model.choosePackFolder() }.buttonStyle(.compact)
                }
            }
            if automatic, let version = model.report.packVersion {
                Row(title: "Update the pack", detail: "This Mac has \(version). Online play refuses an old pack once an update changed the game's code.") {
                    Button("Update") { confirming = .updatePack }
                        .buttonStyle(.compact)
                        .disabled(model.nextStep != .build || model.settings.game != .retroRewind || model.settings.offline)
                }
            }
        }
    }

    private var building: some View {
        RowGroup(title: "Building") {
            Row(title: "Processor cores", detail: "Fewer leave the Mac more responsive during a first build.") {
                Picker("Processor cores", selection: $model.settings.jobs) {
                    Text("All \(Self.cores)").tag(0)
                    ForEach(Array(1..<Self.cores).reversed(), id: \.self) { Text("\($0)").tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
            Row(title: "Work offline", detail: "Stops instead of downloading a tool or a pack that is not here yet.") {
                Toggle("Work offline", isOn: $model.settings.offline).labelsHidden()
            }
            Row(title: "Translate the game again", detail: "For when the project was updated.") {
                Button("Translate") { confirming = .retranslate }
                    .buttonStyle(.compact)
                    .disabled(model.nextStep != .build)
            }
        }
    }

    private var files: some View {
        RowGroup(title: "Files") {
            Row(title: "Project folder", detail: model.repository?.path ?? "Not found") {
                HStack(spacing: 6) {
                    if model.repository != nil { Button("Show") { model.revealInFinder("") }.buttonStyle(.compact) }
                    Button("Change") { model.chooseRepository() }.buttonStyle(.compact).disabled(model.isRunning)
                }
            }
            Row(title: "Logs", detail: "The full output of the last builds, for a bug report.") {
                Button("Show") {
                    try? FileManager.default.createDirectory(at: BuildLog.directory, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(BuildLog.directory)
                }
                .buttonStyle(.compact)
            }
        }
    }
}
