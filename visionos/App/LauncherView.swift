// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// The launcher's pages, as the Quest launcher's sidebar lists them under General.
enum LauncherPage: String, CaseIterable, Identifiable {
    case home, profiles, miis, settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: return "Home"
        case .profiles: return "My profiles"
        case .miis: return "My Miis"
        case .settings: return "Settings"
        }
    }

    /// WheelWizard's icons for them: Home, UserCircle, Shirt and the Quest's sliders.
    var systemImage: String {
        switch self {
        case .home: return "house"
        case .profiles: return "person.crop.circle"
        case .miis: return "tshirt"
        case .settings: return "slider.horizontal.3"
        }
    }
}

/// The window the app opens with, laid out as the PC launcher (WheelWizard VR) and the Quest
/// launcher (activity_launcher.xml) are: a sidebar of pages beside the open page, in Wheel
/// Wizard's colours. Home sets up and starts the game, My profiles shows Retro Rewind's licences
/// (when the app carries Retro Rewind), My Miis makes and edits the game's Miis, and Settings
/// edits Config.toml. The Quest's Patches page and its Online pages (Rooms, Leaderboard, Friends)
/// have no counterpart here yet.
struct LauncherView: View {
    @EnvironmentObject private var model: GameModel
    /// Retro Rewind's licences, for the sidebar's card and My profiles.
    @StateObject private var profiles = ProfileStore()
    @State private var page: LauncherPage = .home
    @State private var settingsTab: SettingsTab = .vr
    @Environment(\.openWindow) private var openWindow
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        HStack(spacing: 0) {
            LauncherSidebar(page: $page) {
                settingsTab = .about
                page = .settings
            }
            .frame(width: 236)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.neutral950)
                // The open page's panel, with its left corners rounded where it meets the sidebar.
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: 14, bottomLeadingRadius: 14, style: .continuous))
        }
        .background(Palette.neutral900)
        .tint(Palette.primary400)
        .environment(\.colorScheme, .dark)
        .environmentObject(profiles)
        .onAppear {
            refreshProfiles()
            // The launcher with a game running: the app came back without its game window
            // (the Digital Crown closed an immersive race's space, where that window is
            // closed, and visionOS opened this one). The game is what the player wants.
            if model.phase == .running && !model.immersiveOpen {
                openWindow(id: GameModel.gameWindowID, value: GameModel.gameWindowValue)
            }
            // `simctl launch ... --autoplay` (or an Xcode scheme argument) presses Play for
            // an unattended run on the simulator, where nothing can pinch the button.
            if CommandLine.arguments.contains("--autoplay"), model.canStart {
                model.play(openWindow: openWindow)
            }
        }
        // The game may have changed the save while it ran, and the player may have played a
        // first race since: the sidebar's card reads it again, as the Quest's does on resume.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refreshProfiles() }
        }
        .onChange(of: model.phase) { _, _ in refreshProfiles() }
    }

    @ViewBuilder private var content: some View {
        switch page {
        case .home:
            HomeView()
        case .profiles:
            ProfilesView()
        case .miis:
            // The Mii editor opens in place of the list, as on the Quest.
            NavigationStack {
                MiisView()
            }
        case .settings:
            SettingsView(tab: $settingsTab)
        }
    }

    private func refreshProfiles() {
        if model.offersRetroRewind { profiles.refresh() }
    }
}

extension GameModel {
    /// Play: loads the game framework (whose static initialisers read Config.toml now, after
    /// Settings had its say), starts it and opens its window. The game shows in a window of its
    /// own, beside the player's other apps; it opens an immersive space only for races shown
    /// immersively. The launcher steps aside once that window is there (GameWindowView); the
    /// game's audio is anchored to the listener, not to a window.
    func play(openWindow: OpenWindowAction) {
        guard loadGame(), startGame() else { return }
        openWindow(id: GameModel.gameWindowID, value: GameModel.gameWindowValue)
    }
}

/// The Quest's sidebar: the app's name, the primary licence's card (opening My profiles), the
/// pages under General, and WheelWizard's bottom bar with the info menu, Settings and the version.
private struct LauncherSidebar: View {
    @Binding var page: LauncherPage
    let openAbout: () -> Void
    @EnvironmentObject private var model: GameModel
    @EnvironmentObject private var profiles: ProfileStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                WheelShape().filled(Palette.neutral400)
                    .frame(width: 28, height: 28)
                Text("WiiCompiled VR")
                    .font(.system(size: 17))
                    .foregroundStyle(Palette.neutral300)
            }
            .padding(.leading, 6)
            .padding(.bottom, 22)
            .accessibilityElement(children: .combine)

            if model.offersRetroRewind, let license = profiles.sidebarLicense {
                SidebarProfileCard(license: license) { page = .profiles }
                    .padding(.top, 8)
                    .padding(.bottom, 20)
            }

            Text("General")
                .sectionLabel()
                .padding(.leading, 6)
                .padding(.bottom, 6)
            ForEach(LauncherPage.allCases) { target in
                // Profiles are Retro Rewind's save, which a build without the mod never has.
                if target != .profiles || model.offersRetroRewind {
                    SidebarItem(page: target, selected: page == target) { page = target }
                }
            }

            Spacer(minLength: 12)

            SidebarFooter(openSettings: { page = .settings }, openAbout: openAbout)
        }
        // Clear of the window's rounded corners.
        .padding(.leading, 18)
        .padding(.trailing, 12)
        .padding(.top, 30)
        .padding(.bottom, 26)
    }
}

/// A page's entry: the open page takes the content's colour and the primary colour, as in
/// WheelWizard's menu (bg_nav_item, nav_content).
private struct SidebarItem: View {
    let page: LauncherPage
    let selected: Bool
    let action: () -> Void

    private let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: page.systemImage)
                    .font(.system(size: 20))
                    .frame(width: 26)
                Text(page.title)
                    .font(.system(size: 19))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(selected ? Palette.primary400 : Palette.neutral300)
            .padding(.horizontal, 12)
            .frame(height: 50)
            .hoverFill(selected ? .clear : Palette.neutral800, in: shape)
            .background(selected ? Palette.neutral950 : .clear, in: shape)
        }
        .buttonStyle(LauncherPlainButtonStyle())
        .padding(.bottom, 2)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// WheelWizard's sidebar profile block (CurrentUserProfile), as the Quest's SidebarProfileCard
/// draws it: the primary licence's Mii standing on the block's bottom edge and rising out of it,
/// its name and its friend code.
private struct SidebarProfileCard: View {
    let license: RksysProfiles.License
    let open: () -> Void
    @EnvironmentObject private var profiles: ProfileStore

    private static let pictureSide: CGFloat = 84
    private let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)

    var body: some View {
        Button(action: open) {
            ZStack(alignment: .leading) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(ProfileStore.displayName(license))
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(Palette.neutral200)
                    if !license.friendCode.isEmpty {
                        Text(license.friendCode)
                            .font(.system(size: 13).monospacedDigit())
                            .foregroundStyle(Palette.neutral400)
                    }
                }
                .lineLimit(1)
                .padding(.leading, 78)
                .padding(.trailing, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 64)
            .hoverFill(Palette.neutral800, in: shape)
            .overlay(shape.strokeBorder(Palette.neutral600, lineWidth: 1))
            .overlay(alignment: .bottomLeading) {
                picture
                    .frame(width: Self.pictureSide, height: Self.pictureSide)
                    .offset(x: -7, y: -1)
                    .allowsHitTesting(false)
            }
        }
        .buttonStyle(LauncherPlainButtonStyle())
        .accessibilityLabel("\(ProfileStore.displayName(license)), \(license.friendCode)")
        .accessibilityHint("Opens My profiles")
    }

    /// FriendsSideProfile on the PC: the licence's Mii turned three-quarters, Retro WFC's picture
    /// of it until the Mii parts are downloaded, or a placeholder.
    @ViewBuilder private var picture: some View {
        switch profiles.picture(for: license) {
        case .mii(let mii, let fallback):
            MiiPicture(mii: mii, side: Self.pictureSide, pose: .side, installed: true) {
                if let fallback { remote(fallback) } else { placeholder }
            }
        case .image(let image):
            remote(image)
        case .none:
            placeholder
        }
    }

    private func remote(_ image: CGImage) -> some View {
        Image(decorative: image, scale: 1)
            .resizable()
            .interpolation(.medium)
            .scaledToFit()
            .padding(.horizontal, 14)
            .padding(.top, 22)
    }

    private var placeholder: some View {
        Image(systemName: "person.crop.circle")
            .font(.system(size: 32))
            .foregroundStyle(Palette.neutral600)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .padding(.bottom, 16)
    }
}

/// WheelWizard's sidebar bottom bar (SidebarBottomBar), as the Quest's SidebarFooter has it: the
/// info menu (who made this, About, and the Discord, GitHub and support links), Settings, and the
/// app's version.
private struct SidebarFooter: View {
    let openSettings: () -> Void
    let openAbout: () -> Void

    /// The links the Quest's menu opens: this project's repository, and Wheel Wizard's Discord
    /// and Ko-fi as on the PC.
    private static let githubURL = URL(string: "https://github.com/iChris4/Wiicompiled_VR")!
    private static let discordURL = URL(string: "https://discord.gg/vZ7T2wJnsq")!
    private static let supportURL = URL(string: "https://ko-fi.com/wheelwizard")!

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    var body: some View {
        HStack(spacing: 6) {
            Menu {
                // The PC's disabled "Made by" header.
                Text("Vision Pro port by iChris4\nWheel Wizard by Patchzy and WantToBeeMe")
                Divider()
                Button(action: openAbout) { Label("About", systemImage: "info.circle") }
                Link(destination: Self.discordURL) { Label("Talk to us!", systemImage: "bubble.left.and.bubble.right") }
                Link(destination: Self.githubURL) { Label("Source code", systemImage: "chevron.left.forwardslash.chevron.right") }
                Link(destination: Self.supportURL) { Label("Support us!", systemImage: "cup.and.saucer") }
            } label: {
                footerIcon("info.circle")
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(LauncherPlainButtonStyle())
            .accessibilityLabel("Info")

            Button(action: openSettings) {
                footerIcon("gearshape")
            }
            .buttonStyle(LauncherPlainButtonStyle())
            .accessibilityLabel("Settings")

            Text(version.isEmpty ? "" : "v\(version)")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Palette.neutral300)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, minHeight: 30, alignment: .trailing)
                .overlay(Capsule().strokeBorder(Palette.neutral600, lineWidth: 1))
        }
    }

    /// The bottom bar's icons, lighter under the eyes as on the PC (sidebar_icon).
    private func footerIcon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 21))
            .foregroundStyle(Palette.neutral500)
            .frame(width: 40, height: 40)
            .hoverFill(Palette.neutral800, in: Circle())
    }
}
