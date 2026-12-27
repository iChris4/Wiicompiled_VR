// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// Home: WheelWizard's HomePage as the Quest launcher draws it (page_home.xml): the wheel trails
/// behind a tall card with the game switch, the game's title and one main button that is always
/// the next step, Play once everything is there. What is missing or went wrong floats over the
/// page in a banner, as on the Quest.
///
/// The Quest's other steps (extracting the disc, building the game) have no counterpart here:
/// the disc is extracted on a computer and copied over, and the game is built into the app.
/// What is left is the disc, Retro Rewind's pack and the game itself.
struct HomeView: View {
    @EnvironmentObject private var model: GameModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace

    /// How far the trails' wheels are from their anchors, and how far they have turned.
    @State private var trailOffset: CGFloat = WheelTrails.enterOffset
    @State private var trailRotation: Double = WheelTrails.enterRotation
    /// Play was pressed and the trails are rolling away before the game starts.
    @State private var launching = false

    /// What the main and secondary buttons do.
    private enum Action {
        case play, showGame, quit, checkDisc, downloadPack, updatePack, checkPack
    }

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Home")
                .padding(.horizontal, 24)
            ZStack(alignment: .top) {
                WheelTrails(offset: trailOffset, rotation: trailRotation)
                    .allowsHitTesting(false)
                card
                    .padding(.top, 28)
                if let banner {
                    // It floats over the page rather than taking room above it, as on the Quest:
                    // as tall as its message up to a limit, past which the message scrolls.
                    ScrollView {
                        banner
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(maxHeight: 230)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 24)
                    .padding(.top, 12)
                    .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
        }
        .onAppear {
            model.refreshDisc()
            if model.selectedGame == .retroRewind { model.refreshPack() }
            rollIn()
        }
        .onChange(of: model.phase) { _, phase in
            // A game that could not start leaves the player on Home: the trails come back.
            if phase != .running && launching == false { rollIn() }
        }
    }

    // MARK: The card

    private var card: some View {
        VStack(spacing: 0) {
            WheelShape()
                .filled(Palette.neutral600)
                .frame(width: 180, height: 180)
                .padding(.top, 34)
                .accessibilityHidden(true)
            Spacer(minLength: 16)
            if model.offersRetroRewind {
                gameToggle
                    .padding(.bottom, 12)
            }
            Text(model.selectedGame.pickerTitle)
                .font(.system(size: 26, weight: .medium))
                .foregroundStyle(Palette.neutral300)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text("WiiCompiled OpenXR VR")
                .font(.system(size: 16))
                .foregroundStyle(Palette.neutral400)
                .padding(.top, 6)
            mainButton
                .padding(.top, 22)
            if let secondary = secondaryAction {
                Button(title(secondary)) { perform(secondary) }
                    .buttonStyle(LauncherButtonStyle(kind: secondary == .quit ? .danger : .secondary, minWidth: 200))
                    .padding(.top, 8)
            }
            if model.packBusy {
                LauncherProgress(fraction: model.packProgress?.fraction)
                    .frame(width: 200)
                    .padding(.top, 16)
            }
            Text(status)
                .font(.system(size: 15))
                .foregroundStyle(Palette.neutral400)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 42, alignment: .top)
                .padding(.top, 12)
            if model.packBusy {
                Button("Cancel") { model.cancelPackInstall() }
                    .buttonStyle(LauncherButtonStyle(kind: .secondary, height: 40))
            }
            Spacer().frame(height: 34)
        }
        .padding(.horizontal, 16)
        .frame(width: 300)
        .frame(maxHeight: .infinity)
        // A half-circle top on the card's width (bg_home_card).
        .background(UnevenRoundedRectangle(topLeadingRadius: 150, topTrailingRadius: 150, style: .circular)
            .fill(Palette.neutral900))
    }

    /// The game switch, shown when the app carries both games (WheelWizard's game switch): the
    /// selected game is filled in the primary colour.
    private var gameToggle: some View {
        HStack(spacing: 0) {
            ForEach(GameChoice.allCases) { choice in
                let selected = choice == model.selectedGame
                Button {
                    model.selectedGame = choice
                } label: {
                    Text(choice.pickerTitle)
                        .font(.system(size: 15, weight: selected ? .medium : .regular))
                        .lineLimit(1)
                        .foregroundStyle(selected ? Palette.neutral950 : Palette.neutral300)
                        .padding(.horizontal, 12)
                        .frame(height: 38)
                        .hoverFill(selected ? .clear : Palette.neutral800, in: Capsule())
                        .background(selected ? Palette.primary400 : .clear, in: Capsule())
                }
                .buttonStyle(LauncherPlainButtonStyle())
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .overlay(Capsule().strokeBorder(Palette.neutral600, lineWidth: 1))
        // Each game has its own framework, loaded at Play: once one runs, the other cannot.
        .disabled(model.phase != .idle || model.packBusy || launching)
    }

    private var mainButton: some View {
        let action = mainAction
        return Button {
            perform(action)
        } label: {
            Label(model.packBusy ? busyTitle : title(action), systemImage: icon(action))
                .font(.system(size: 18, weight: .medium))
        }
        .buttonStyle(LauncherButtonStyle(kind: .primary, height: 50, minWidth: 200))
        .disabled(!enabled(action))
    }

    // MARK: What the buttons do

    private var mainAction: Action {
        switch model.phase {
        case .running: return .showGame
        // The process keeps the guest memory the game reserved, so it plays once per launch.
        case .ended, .failed: return .play
        case .idle: break
        }
        if model.discStatus != .ready { return .checkDisc }
        if model.selectedGame == .retroRewind && !model.packReady {
            switch model.packStatus {
            case .notInstalled: return .downloadPack
            case .outdated: return model.packUpdate == nil ? .checkPack : .updatePack
            case .mismatch: return .checkPack
            // Ready on disk, but an update of it is under way.
            case .ready: return .updatePack
            }
        }
        return .play
    }

    private var secondaryAction: Action? {
        if model.phase == .running { return .quit }
        guard model.phase == .idle, !model.packBusy, mainAction == .play else { return nil }
        // An update the server offers this build, for a pack that still plays.
        if model.selectedGame == .retroRewind, model.packUpdate != nil { return .updatePack }
        return nil
    }

    private func enabled(_ action: Action) -> Bool {
        if launching { return false }
        switch action {
        case .play: return model.canStart
        case .showGame, .quit, .checkDisc, .checkPack: return true
        case .downloadPack, .updatePack: return model.phase == .idle && !model.packBusy
        }
    }

    private func title(_ action: Action) -> String {
        switch action {
        case .play: return "Play"
        case .showGame: return "Show game"
        case .quit: return "Quit game"
        case .checkDisc, .checkPack: return "Check again"
        case .downloadPack: return "Download Retro Rewind"
        case .updatePack: return model.packUpdate.map { "Update to \($0)" } ?? "Update Retro Rewind"
        }
    }

    private func icon(_ action: Action) -> String {
        switch action {
        case .play, .showGame: return "play.fill"
        case .quit: return "xmark"
        case .checkDisc, .checkPack: return "opticaldisc"
        case .downloadPack, .updatePack: return "arrow.down.circle"
        }
    }

    /// The main button while the pack downloads: its step and how far it is.
    private var busyTitle: String {
        guard let progress = model.packProgress else { return "Preparing…" }
        let step = progress.title.split(separator: " ").first.map(String.init) ?? progress.title
        if let fraction = progress.fraction {
            return "\(step) \(Int((fraction * 100).rounded(.down)))%"
        }
        return "\(step)…"
    }

    private func perform(_ action: Action) {
        switch action {
        case .play: play()
        case .showGame: openWindow(id: GameModel.gameWindowID, value: GameModel.gameWindowValue)
        case .quit:
            model.requestQuit()
            Task { await dismissImmersiveSpace() }
        case .checkDisc: model.refreshDisc()
        case .checkPack: model.refreshPack()
        case .downloadPack, .updatePack: model.installPack()
        }
    }

    /// Play, as on the Quest: the trails roll away, then the game starts.
    private func play() {
        guard model.canStart, !launching else { return }
        launching = true
        withAnimation(.easeIn(duration: 0.45)) {
            trailOffset = WheelTrails.leaveOffset
            trailRotation += 360
        } completion: {
            launching = false
            model.play(openWindow: openWindow)
        }
    }

    private func rollIn() {
        guard !launching else { return }
        trailOffset = WheelTrails.enterOffset
        trailRotation = WheelTrails.enterRotation
        withAnimation(.easeOut(duration: 0.65)) {
            trailOffset = 0
            trailRotation = WheelTrails.enterRotation + 560
        }
    }

    // MARK: What the page says

    /// The line under the buttons.
    private var status: String {
        switch model.phase {
        case .running:
            return "The game is running in its window."
        case .ended(let code):
            return code == 0 ? "The game ended. Relaunch the app to play again."
                             : "The game ended with code \(code); see the Logs folder. Relaunch the app to play again."
        case .failed:
            return ""
        case .idle:
            break
        }
        if model.packBusy, let progress = model.packProgress {
            return progress.detail.isEmpty ? progress.title : "\(progress.title)\n\(progress.detail)"
        }
        return mainAction == .play ? "The game opens in a window beside your other apps." : ""
    }

    /// The message over the page, the most pressing first (the Quest's showBanner order).
    private var banner: Banner? {
        if case .failed(let message) = model.phase {
            return Banner(text: message.isEmpty ? "The game could not start." : message, kind: .danger)
        }
        if model.phase == .idle && !model.lastError.isEmpty {
            return Banner(text: model.lastError, kind: .danger)
        }
        if !model.packError.isEmpty {
            return Banner(text: "The Retro Rewind pack could not be downloaded.\n\(model.packError)", kind: .danger)
        }
        if model.packBusy {
            return Banner(text: model.packStatus == .notInstalled
                          ? "Downloading the Retro Rewind pack (about 2 GB: tracks, characters, menus) from Retro Rewind's own server. Keep the app open until it finishes."
                          : "Updating the Retro Rewind pack from Retro Rewind's own server: only what changed since the installed version is downloaded.")
        }
        if model.phase != .idle { return nil }
        switch model.discStatus {
        case .incomplete:
            return Banner(text: "DATA is there but incomplete: it needs the whole extracted disc, both sys/ and files/, not just files/. Copy it again into \(Self.dataLocation), then press Check again.", kind: .warning)
        case .missing:
            return Banner(text: "Nothing from Mario Kart Wii comes with this app. Copy your extracted Mario Kart Wii (PAL) disc, the folder holding sys/ and files/, into \(Self.dataLocation), then press Check again.")
        case .ready:
            break
        }
        guard model.selectedGame == .retroRewind else { return nil }
        let built = RetroRewindBuild.packVersion.isEmpty ? "" : " This app was built for Retro Rewind \(RetroRewindBuild.packVersion), so the pack stays at that version until the app is rebuilt."
        switch model.packStatus {
        case .notInstalled:
            return Banner(text: "Retro Rewind needs its pack (about 2 GB: tracks, characters, menus). Download Retro Rewind gets it from Retro Rewind's own server; it is not part of this app. Downloading takes a while and needs about 5 GB free." + built, kind: .warning)
        case .outdated(let version):
            return Banner(text: "This app was built for Retro Rewind \(RetroRewindBuild.packVersion), and the pack here is \(version), so the game cannot run on it until the pack is updated. The update downloads only what changed since the installed version.", kind: .warning)
        case .mismatch(let version):
            return Banner(text: "The Retro Rewind \(version) pack's Binaries/Code.pul is not the one this app's Retro Rewind was translated from, and the game cannot run on it. Rebuild the app from this pack (visionos/Build-VisionOS.sh with the RetroRewind6 folder), or remove the RetroRewind6 folder with the Files app and download the pack again.", kind: .danger)
        case .ready(let version):
            if let update = model.packUpdate {
                return Banner(text: "Retro Rewind \(update) is available, and this headset has \(version). Update to \(update) downloads only what changed.")
            }
            return nil
        }
    }

    /// Where DATA is, as the Files app and Finder show it.
    private static var dataLocation: String {
        let app = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "WiiCompiled Vision"
        return "DATA with the Files app (On My Apple Vision Pro > \(app) > WiiCompiled > DATA) or through Finder file sharing"
    }
}
