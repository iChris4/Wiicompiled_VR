// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

extension InstallerModel.Page {
    var title: String {
        switch self {
        case .home: return "Home"
        case .mac: return "This Mac"
        case .build: return "Build"
        case .settings: return "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .home: return "house.fill"
        case .mac: return "desktopcomputer"
        case .build: return "hammer.fill"
        case .settings: return "slider.horizontal.3"
        }
    }
}

/// Wheel Wizard's window (Views/Layout.axaml): the sidebar and the title strip in the frame's
/// colour, and the open page on a darker panel whose top left corner is rounded where they meet.
struct RootView: View {
    @EnvironmentObject private var model: InstallerModel
    @State private var dropping = false

    /// The strip the window's buttons are in and it is dragged by.
    static let titleStrip: CGFloat = 28

    var body: some View {
        HStack(spacing: 0) {
            Sidebar()
                .frame(width: 196)
            page
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.neutral950)
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: 8, style: .continuous))
                .padding(.top, Self.titleStrip)
        }
        .background(Palette.neutral900)
        .overlay {
            if dropping {
                RoundedRectangle(cornerRadius: 10).strokeBorder(Palette.primary400, lineWidth: 3)
                    .allowsHitTesting(false)
            }
        }
        .ignoresSafeArea()
        .tint(Palette.primary400)
        .preferredColorScheme(.dark)
        .dropDestination(for: URL.self) { urls, _ in model.dropDisc(urls) } isTargeted: { dropping = $0 }
    }

    @ViewBuilder private var page: some View {
        switch model.page {
        case .home: InstallerHomeView()
        case .mac: MacView()
        case .build: BuildView()
        case .settings: InstallerSettingsView()
        }
    }
}

// MARK: The sidebar

private struct Sidebar: View {
    @EnvironmentObject private var model: InstallerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                WheelShape().filled(Palette.neutral400)
                    .frame(width: 25, height: 25)
                Text("WiiCompiled VR")
                    .font(.system(size: 16))
                    .foregroundStyle(Palette.neutral400)
            }
            .padding(.leading, 12)
            .padding(.top, RootView.titleStrip + 10)
            .accessibilityElement(children: .combine)

            HeadsetCard { model.page = .mac }
                .padding(.horizontal, 10)
                .padding(.top, 30)

            Text("General")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(Palette.neutral400)
                .padding(.leading, 12)
                .padding(.top, 24)
                .padding(.bottom, 6)
            ForEach(InstallerModel.Page.allCases) { target in
                SidebarItem(page: target, selected: model.page == target, badge: badge(target)) { model.page = target }
            }
            Spacer(minLength: 12)
            SidebarFooter()
        }
    }

    /// Wheel Wizard's count beside a page: what is missing on this Mac, how far the build is.
    private func badge(_ page: InstallerModel.Page) -> String? {
        switch page {
        case .mac:
            let missing = model.report.checks.filter(model.isBlocking).count
            return missing > 0 ? "\(missing)" : nil
        case .build:
            guard let job = model.job, job.state == .running else { return nil }
            if let step = job.progress.activeStep, job.hasSteps { return "\(step.id)/\(job.progress.steps.count)" }
            return job.progress.fraction.map { "\(Int($0 * 100))%" }
        case .home, .settings:
            return nil
        }
    }
}

/// A page's entry (Patterns/SidebarRadioButton.axaml): the open page takes the panel's colour,
/// the primary colour and a bar on its left edge.
private struct SidebarItem: View {
    let page: InstallerModel.Page
    let selected: Bool
    let badge: String?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                Image(systemName: page.systemImage)
                    .font(.system(size: 18))
                    .frame(width: 26)
                Text(page.title)
                    .font(.system(size: 17))
                    .lineLimit(1)
                Spacer(minLength: 0)
                if let badge {
                    Text(badge)
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(Palette.neutral100)
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                        .background(selected ? Palette.neutral900 : Palette.neutral950, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }
            .foregroundStyle(selected ? Palette.primary300 : hovering ? Palette.primary200 : Palette.neutral400)
            .padding(.leading, 15)
            .padding(.trailing, 10)
            .frame(height: 44)
            .background(selected ? Palette.neutral950 : hovering ? Palette.neutral800 : .clear)
            .overlay(alignment: .leading) {
                if selected { Palette.primary400.frame(width: 5) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(LauncherPlainButtonStyle())
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Wheel Wizard's profile block, holding what the installer is about: the headset, standing on
/// the block's edge and rising out of it as the profile's Mii does.
private struct HeadsetCard: View {
    let open: () -> Void
    @EnvironmentObject private var model: InstallerModel

    private let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.headset?.name ?? "No headset")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Palette.neutral200)
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.neutral400)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .padding(.leading, 62)
            .padding(.trailing, 6)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .hoverFill(Palette.neutral800, in: shape)
            .overlay(shape.strokeBorder(Palette.neutral600, lineWidth: 1))
            .overlay(alignment: .leading) {
                Image(systemName: "visionpro")
                    .font(.system(size: 34))
                    .foregroundStyle(model.headset == nil ? Palette.neutral600 : Palette.primary400)
                    .frame(width: 60)
            }
        }
        .buttonStyle(LauncherPlainButtonStyle())
        .accessibilityHint("Opens This Mac")
    }

    private var detail: String {
        if let headset = model.headset { return headset.stateText }
        if model.checking && model.report.checks.isEmpty { return "Looking for it…" }
        return model.report.checks.isEmpty ? "Not checked yet" : "Not paired yet"
    }
}

/// Wheel Wizard's bottom bar: the info menu, Settings and the version.
private struct SidebarFooter: View {
    @EnvironmentObject private var model: InstallerModel

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    var body: some View {
        HStack(spacing: 6) {
            Menu {
                Text("Vision Pro port by iChris4")
                Text("Wheel Wizard by Patchzy and WantToBeeMe")
                Divider()
                Link(destination: Links.guide) { Label("Getting started", systemImage: "book") }
                Link(destination: Links.discord) { Label("Talk to us!", systemImage: "bubble.left.and.bubble.right") }
                Link(destination: Links.source) { Label("Source code", systemImage: "chevron.left.forwardslash.chevron.right") }
                Link(destination: Links.support) { Label("Support us!", systemImage: "cup.and.saucer") }
            } label: {
                icon("info.circle.fill")
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(LauncherPlainButtonStyle())
            .accessibilityLabel("Info")

            Button { model.page = .settings } label: { icon("gearshape.fill") }
                .buttonStyle(LauncherPlainButtonStyle())
                .accessibilityLabel("Settings")

            Text(version.isEmpty ? "" : "v\(version)")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Palette.neutral300)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, minHeight: 26, alignment: .trailing)
                .overlay(Capsule().strokeBorder(Palette.neutral600, lineWidth: 1))
        }
        .padding(.leading, 8)
        .padding(.trailing, 12)
        .padding(.bottom, 12)
    }

    private func icon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 19))
            .foregroundStyle(Palette.neutral500)
            .frame(width: 30, height: 30)
            .hoverFill(Palette.neutral800, in: Circle())
    }
}

// MARK: Rows

/// Wheel Wizard's settings rows: tiles a little apart, the group's outer corners rounder.
struct RowGroup<Content: View>: View {
    var title: String? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let title { Text(title).sectionLabel().padding(.leading, 2) }
            VStack(spacing: 4, content: content)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}

struct Row<Trailing: View>: View {
    let title: String
    var detail: String = ""
    /// The check a row reports on.
    var state: MacReport.Check.State? = nil
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 12) {
            if let state {
                Image(systemName: state == .ok ? "checkmark.circle.fill" : state == .warn ? "info.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 17))
                    .foregroundStyle(state == .ok ? Palette.primary400 : state == .warn ? Palette.neutral300 : Palette.warning500)
                    .accessibilityLabel(state == .ok ? "Ready" : state == .warn ? "Note" : "Missing")
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 14))
                    .foregroundStyle(Palette.neutral200)
                if !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.neutral400)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
        .background(Palette.neutral900, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}

extension Row where Trailing == EmptyView {
    init(title: String, detail: String = "", state: MacReport.Check.State? = nil) {
        self.init(title: title, detail: detail, state: state) { EmptyView() }
    }
}

extension ButtonStyle where Self == LauncherButtonStyle {
    /// Wheel Wizard's Compact button, for rows.
    static var compact: LauncherButtonStyle { LauncherButtonStyle(kind: .secondary, height: 28) }
    static var compactPrimary: LauncherButtonStyle { LauncherButtonStyle(kind: .primary, height: 28) }
}

/// A page of rows under its title.
struct RowPage<Trailing: View, Content: View>: View {
    let title: String
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: title, trailing: trailing)
                .padding(.horizontal, 16)
            ScrollView {
                VStack(alignment: .leading, spacing: 18, content: content)
                    .padding(16)
            }
        }
    }
}
