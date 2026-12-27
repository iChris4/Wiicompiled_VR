// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// Wheel Wizard's Home: the wheel trails behind a tall card with the game switch and one main
/// button, which is always the next step. Where the PC's plays the game, this one builds it onto
/// the headset.
struct InstallerHomeView: View {
    @EnvironmentObject private var model: InstallerModel
    @State private var trailOffset: CGFloat = WheelTrails.enterOffset
    @State private var trailRotation: Double = WheelTrails.enterRotation
    /// The trails are rolling away before the build starts.
    @State private var leaving = false

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Home")
                .padding(.horizontal, 16)
            ZStack(alignment: .top) {
                WheelTrails(offset: trailOffset, rotation: trailRotation)
                    .allowsHitTesting(false)
                card
                    .padding(.top, 26)
                if let banner {
                    banner
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                        .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
        }
        .onAppear(perform: rollIn)
    }

    // MARK: The card

    private var card: some View {
        VStack(spacing: 0) {
            SpinningWheel(spinning: model.isRunning)
                .frame(width: 190, height: 190)
                .padding(.top, 34)
            Spacer(minLength: 12)
            if let job = model.job, job.state == .running {
                running(job)
            } else {
                choices
            }
            Spacer().frame(height: 40)
        }
        .padding(.horizontal, 14)
        .frame(width: 262)
        .frame(maxHeight: .infinity)
        // A half-circle top on the card's width.
        .background(UnevenRoundedRectangle(topLeadingRadius: 131, topTrailingRadius: 131, style: .circular)
            .fill(Palette.neutral900))
    }

    @ViewBuilder private var choices: some View {
        gameSwitch
            .padding(.bottom, 12)
        Text(model.settings.game.title)
            .font(.system(size: 23, weight: .bold))
            .foregroundStyle(Palette.neutral400)
        Text(model.settings.game == .base ? "for Apple Vision Pro" : "and Mario Kart Wii,\nfor Apple Vision Pro")
            .font(.system(size: 13))
            .foregroundStyle(Palette.neutral400)
            .multilineTextAlignment(.center)
            .padding(.top, 5)
        Button(action: takeNextStep) {
            Label(mainTitle, systemImage: mainIcon)
        }
        .buttonStyle(LauncherButtonStyle(kind: .primary, height: 42, minWidth: 200))
        .disabled(model.nextStep == .checking && model.checkError == nil || leaving)
        .keyboardShortcut(.defaultAction)
        .onHover(perform: nudgeTrails)
        .padding(.top, 20)
        if model.nextStep == .build {
            if model.disc != nil {
                Button("Choose another disc") { model.chooseDisc() }
                    .buttonStyle(LauncherButtonStyle(kind: .secondary, minWidth: 200))
                    .padding(.top, 7)
            } else if model.report.app != nil, model.settings.installs {
                Button("Sign again") { leave { model.build(signAgain: true) } }
                    .buttonStyle(LauncherButtonStyle(kind: .secondary, minWidth: 200))
                    .help("Signs and installs the app that is already built, which makes it good for another 7 days with a free Apple ID.")
                    .padding(.top, 7)
            }
        }
        Text(status)
            .font(.system(size: 12))
            .foregroundStyle(Palette.neutral400)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 46, alignment: .top)
            .padding(.top, 12)
    }

    private func running(_ job: Job) -> some View {
        VStack(spacing: 0) {
            Text(job.hasSteps ? job.progress.activeStep.map { "Step \($0.id) of \(job.progress.steps.count)" } ?? "Starting" : "One moment")
                .font(.system(size: 13))
                .foregroundStyle(Palette.neutral400)
            Text(job.hasSteps ? job.progress.activeStep?.title ?? job.kind.title : job.kind.title)
                .font(.system(size: 19, weight: .bold))
                .foregroundStyle(Palette.neutral300)
                .multilineTextAlignment(.center)
                .padding(.top, 5)
            LauncherProgress(fraction: job.progress.fraction)
                .controlSize(.small)
                .frame(width: 200, height: 20)
                .padding(.top, 12)
            Text(job.progress.waitingForHeadset ? "Put your headset on and unlock it" : job.progress.figures)
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(job.progress.waitingForHeadset ? Palette.warning500 : Palette.neutral400)
                .frame(height: 18)
            Button { model.page = .build } label: { Label("Show progress", systemImage: "list.bullet") }
                .buttonStyle(LauncherButtonStyle(kind: .primary, height: 42, minWidth: 200))
                .padding(.top, 14)
            Button("Cancel") { model.cancel() }
                .buttonStyle(LauncherButtonStyle(kind: .secondary, minWidth: 200))
                .padding(.top, 7)
        }
    }

    /// Wheel Wizard's game switch. The app always carries Mario Kart Wii; the second segment adds
    /// Retro Rewind to it.
    private var gameSwitch: some View {
        HStack(spacing: 0) {
            ForEach(GameSelection.allCases) { game in
                let selected = game == model.settings.game
                Button { model.settings.game = game } label: {
                    Text(game.title)
                        .font(.system(size: 12.5, weight: selected ? .medium : .regular))
                        .lineLimit(1)
                        .foregroundStyle(selected ? Palette.neutral950 : Palette.neutral300)
                        .padding(.horizontal, 11)
                        .frame(height: 27)
                        .hoverFill(selected ? .clear : Palette.neutral800, in: Capsule())
                        .background(selected ? Palette.primary400 : .clear, in: Capsule())
                }
                .buttonStyle(LauncherPlainButtonStyle())
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .overlay(Capsule().strokeBorder(Palette.neutral600, lineWidth: 1))
    }

    // MARK: The next step

    private var mainTitle: String {
        switch model.nextStep {
        case .findProject: return "Find the project"
        case .checking: return model.checkError == nil ? "Checking this Mac…" : "Check again"
        case .finishSetup: return "Finish setup"
        case .chooseTeam: return "Choose a signing team"
        case .chooseDisc: return "Choose your disc"
        case .build: return model.settings.installs ? "Build and install" : "Build"
        case .showBuild: return "Show progress"
        }
    }

    private var mainIcon: String {
        switch model.nextStep {
        case .findProject: return "folder"
        case .checking: return "desktopcomputer"
        case .finishSetup: return "wrench.and.screwdriver.fill"
        case .chooseTeam: return "signature"
        case .chooseDisc: return "opticaldisc"
        case .build: return "visionpro"
        case .showBuild: return "list.bullet"
        }
    }

    private func takeNextStep() {
        switch model.nextStep {
        case .findProject: model.chooseRepository()
        case .checking: model.refresh()
        case .finishSetup, .chooseTeam: model.page = .mac
        case .chooseDisc: model.chooseDisc()
        case .build: leave { model.build() }
        case .showBuild: model.page = .build
        }
    }

    private var status: String {
        switch model.nextStep {
        case .findProject, .showBuild: return ""
        case .checking: return "Looking for Xcode, the build tools and your headset."
        case .finishSetup: return "A few things are missing on this Mac."
        case .chooseTeam: return "Several Apple developer teams on this Mac can sign the app."
        case .chooseDisc: return "Or drop the disc image on this window."
        case .build: break
        }
        if let disc = model.disc { return "\(disc.lastPathComponent)\nis checked and extracted first." }
        if let expires = model.report.app?.expires {
            return "The app built here is signed until \(expires.formatted(date: .long, time: .omitted))."
        }
        return model.report.app == nil ? "The first build takes about an hour." : ""
    }

    /// The message over the page, the most pressing first.
    private var banner: Banner? {
        if model.repository == nil {
            return Banner(text: "This app builds the headset's from the Wiicompiled_VR project folder, which is not where it was. Show it where the folder is now.", kind: .warning)
        }
        if let error = model.checkError { return Banner(text: error, kind: .danger) }
        guard let job = model.job, job.hasSteps, job.state != .running else { return expiryBanner }
        switch job.state {
        case .failed:
            return Banner(text: "\(job.progress.failure ?? "The build stopped.") See Build for what to do.", kind: .danger)
        case .succeeded where model.settings.installs:
            return Banner(text: "WiiCompiled Vision is on your headset. The first time, trust it there: Settings > General > VPN & Device Management.", kind: .success)
        default:
            return expiryBanner
        }
    }

    /// A free Apple ID's app stops opening 7 days after it was signed.
    private var expiryBanner: Banner? {
        guard !model.isRunning, let expires = model.report.app?.expires else { return nil }
        let days = expires.timeIntervalSinceNow / 86400
        if days <= 0 {
            return Banner(text: "The app's signature has expired, so it no longer opens on the headset. Sign again to renew it.", kind: .warning)
        }
        if days <= 2 {
            return Banner(text: "The app stops opening on \(expires.formatted(.dateTime.weekday(.wide).day().month(.wide))). Sign again to renew it.", kind: .warning)
        }
        return nil
    }

    // MARK: The trails

    private func rollIn() {
        trailOffset = WheelTrails.enterOffset
        trailRotation = WheelTrails.enterRotation
        withAnimation(.easeOut(duration: 0.65)) {
            trailOffset = 0
            trailRotation = WheelTrails.enterRotation + 560
        }
    }

    /// As on the PC, the trails edge forward while the pointer is on the main button.
    private func nudgeTrails(_ hovering: Bool) {
        guard !leaving, model.nextStep == .build else { return }
        withAnimation(hovering ? .easeOut(duration: 0.3) : .bouncy(duration: 0.6)) {
            trailOffset = hovering ? -40 : 0
            trailRotation += hovering ? 60 : -60
        }
    }

    /// Wheel Wizard's Play: the trails roll away, then it starts.
    private func leave(then action: @escaping () -> Void) {
        guard !leaving else { return }
        leaving = true
        withAnimation(.easeIn(duration: 0.45)) {
            trailOffset = WheelTrails.leaveOffset
            trailRotation += 360
        } completion: {
            leaving = false
            action()
        }
    }
}

/// The card's wheel, turning while something runs.
struct SpinningWheel: View {
    let spinning: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let secondsPerTurn = 4.0

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !spinning || reduceMotion)) { timeline in
            let turn = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Self.secondsPerTurn) / Self.secondsPerTurn
            WheelShape()
                .filled(Palette.neutral600)
                .rotationEffect(.degrees(spinning && !reduceMotion ? turn * 360 : 0))
        }
        .accessibilityHidden(true)
    }
}
