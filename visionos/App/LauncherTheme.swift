// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// The launcher's colours: Wheel Wizard's palette (Views/Styles/Resources/Constants.axaml), as the
/// Quest launcher has it (android/app/src/main/res/values/colors.xml), so the PC, Quest and
/// Vision Pro launchers read as one product.
///
/// The Mac app that builds the headset's (visionos/Installer) compiles this file and
/// WheelTrails.swift too, so nothing here may depend on the rest of the launcher.
enum Palette {
    static let neutral50 = Color(hex: 0xF6F7F9)
    static let neutral100 = Color(hex: 0xEDEDF1)
    static let neutral200 = Color(hex: 0xD7D9E0)
    static let neutral300 = Color(hex: 0xB4B8C5)
    static let neutral400 = Color(hex: 0x8B91A5)
    static let neutral500 = Color(hex: 0x6C7389)
    static let neutral600 = Color(hex: 0x575D72)
    static let neutral700 = Color(hex: 0x474B5D)
    static let neutral800 = Color(hex: 0x3E424E)
    static let neutral900 = Color(hex: 0x363944)
    static let neutral950 = Color(hex: 0x24252D)

    static let primary100 = Color(hex: 0xC7FFF0)
    static let primary200 = Color(hex: 0x8EFFE2)
    static let primary300 = Color(hex: 0x34EAC5)
    static let primary400 = Color(hex: 0x01CBA5)
    static let primary600 = Color(hex: 0x00A488)
    static let primary700 = Color(hex: 0x03826E)
    static let primary800 = Color(hex: 0x08675A)
    static let primary900 = Color(hex: 0x0C554A)

    static let warning100 = Color(hex: 0xFFFDC1)
    static let warning500 = Color(hex: 0xFFC800)
    static let warning600 = Color(hex: 0xD19200)
    static let warning700 = Color(hex: 0xA66802)

    static let danger300 = Color(hex: 0xFF9DAF)
    static let danger400 = Color(hex: 0xFF6581)
    static let danger500 = Color(hex: 0xFE2048)
}

extension Color {
    /// An sRGB colour written as 0xRRGGBB.
    init(hex: UInt32) {
        self.init(.sRGB, red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
    }

    /// WheelWizard's primary colour (primary_400), which marks a licence online and draws its VR.
    static let wheelWizard = Palette.primary400
}

// MARK: Sizes

/// The launcher's text and control sizes: Wheel Wizard's own on the Mac, where a pointer picks
/// controls, and larger ones on the headset, where the eyes do.
enum LauncherMetrics {
#if os(macOS)
    static let pageTitle: CGFloat = 23
    static let sectionLabel: CGFloat = 14
    static let headerHeight: CGFloat = 58
    static let button: CGFloat = 14
    static let buttonHeight: CGFloat = 36
    static let buttonPadding: CGFloat = 16
    static let stateBox: CGFloat = 12
    static let stateBoxHeight: CGFloat = 24
    static let banner: CGFloat = 13
#else
    static let pageTitle: CGFloat = 28
    static let sectionLabel: CGFloat = 15
    static let headerHeight: CGFloat = 64
    static let button: CGFloat = 17
    static let buttonHeight: CGFloat = 44
    static let buttonPadding: CGFloat = 18
    static let stateBox: CGFloat = 14
    static let stateBoxHeight: CGFloat = 28
    static let banner: CGFloat = 15
#endif
}

// MARK: Hover

extension View {
    /// The colour the Quest and the PC turn a control while the pointer is over it. visionOS never
    /// tells an app where the eyes are, so the system draws it: a layer of that colour behind the
    /// control that a custom hover effect shows only while the control is looked at. The group
    /// makes looking anywhere on the control show it. On the Mac the pointer shows it.
    func hoverFill<S: Shape>(_ color: Color, in shape: S) -> some View {
#if os(visionOS)
        background {
            shape.fill(color)
                .hoverEffect { effect, isActive, _ in effect.opacity(isActive ? 1 : 0) }
        }
        .contentShape(.hoverEffect, shape)
        .hoverEffectGroup()
#else
        modifier(PointerHoverFill(color: color, shape: shape))
#endif
    }
}

#if !os(visionOS)
private struct PointerHoverFill<S: Shape>: ViewModifier {
    let color: Color
    let shape: S
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background { shape.fill(color).opacity(hovering ? 1 : 0) }
            .contentShape(shape)
            .onHover { hovering = $0 }
    }
}
#endif

/// A button that draws only its label, dimmed while pressed: the look is the label's own, with
/// its hover colour from hoverFill.
struct LauncherPlainButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

// MARK: Buttons

/// WheelWizard's Primary, Default, Danger and Warning buttons (the Quest's bg_play_button,
/// bg_button_secondary, bg_button_danger and bg_button_warning): a filled 6-point rounded
/// rectangle that lightens under the eyes and darkens while pressed.
struct LauncherButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, danger, warning }

    var kind: Kind = .secondary
    var height: CGFloat = LauncherMetrics.buttonHeight
    var minWidth: CGFloat = 0
    /// A square button holding only an icon (WheelWizard's icon-only buttons).
    var iconOnly = false

    func makeBody(configuration: Configuration) -> some View {
        Styled(configuration: configuration, style: self)
    }

    /// A view, so it can read whether the button is enabled.
    private struct Styled: View {
        let configuration: Configuration
        let style: LauncherButtonStyle
        @Environment(\.isEnabled) private var isEnabled

        private let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        var body: some View {
            configuration.label
                .font(.system(size: LauncherMetrics.button, weight: .medium))
                .lineLimit(1)
                .labelStyle(.titleAndIcon)
                .padding(.horizontal, style.iconOnly ? 0 : LauncherMetrics.buttonPadding)
                .frame(minWidth: style.iconOnly ? style.height : style.minWidth, minHeight: style.height)
                .foregroundStyle(foreground)
                .hoverFill(isEnabled ? hover : .clear, in: shape)
                .background(configuration.isPressed && isEnabled ? pressed : fill, in: shape)
                .overlay {
                    if style.kind == .secondary && isEnabled && !configuration.isPressed {
                        shape.strokeBorder(Palette.neutral700, lineWidth: 1)
                    }
                }
        }

        private var foreground: Color {
            guard isEnabled else { return Palette.neutral400 }
            switch style.kind {
            case .primary, .danger: return Palette.neutral50
            case .secondary: return Palette.neutral100
            case .warning: return Palette.warning100
            }
        }

        private var fill: Color {
            guard isEnabled else { return style.kind == .secondary ? Palette.neutral800 : Palette.neutral700 }
            switch style.kind {
            case .primary: return Palette.primary700
            case .secondary: return Palette.neutral800
            case .danger: return Palette.danger500
            case .warning: return Palette.warning700
            }
        }

        private var hover: Color {
            switch style.kind {
            case .primary: return Palette.primary600
            case .secondary: return Palette.neutral700
            case .danger: return Palette.danger400
            case .warning: return Palette.warning600
            }
        }

        private var pressed: Color {
            switch style.kind {
            case .primary: return Palette.primary800
            case .secondary: return Palette.neutral600
            case .danger: return Palette.danger300
            case .warning: return Palette.warning500
            }
        }
    }
}

extension ButtonStyle where Self == LauncherButtonStyle {
    static var launcherPrimary: LauncherButtonStyle { LauncherButtonStyle(kind: .primary) }
    static var launcherSecondary: LauncherButtonStyle { LauncherButtonStyle(kind: .secondary) }
    static var launcherDanger: LauncherButtonStyle { LauncherButtonStyle(kind: .danger) }
    static func launcherIcon(_ kind: LauncherButtonStyle.Kind = .secondary) -> LauncherButtonStyle {
        LauncherButtonStyle(kind: kind, iconOnly: true)
    }
}

// MARK: Page parts

extension Text {
    /// Launcher.PageTitle.
    func pageTitle() -> some View {
        font(.system(size: LauncherMetrics.pageTitle, weight: .medium)).foregroundStyle(Palette.neutral300)
    }

    /// Launcher.SectionLabel: the sidebar's General and the headings above settings.
    func sectionLabel() -> some View {
        font(.system(size: LauncherMetrics.sectionLabel, weight: .medium)).foregroundStyle(Palette.neutral300)
    }
}

/// The top of every page but Settings: its title on the bottom line of a tall band, with
/// whatever the page puts beside it, over a divider.
struct PageHeader<Trailing: View>: View {
    let title: String
    /// A count beside the title, in a StateBox (My Miis' "12/100").
    var count: String? = nil
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .bottom, spacing: 12) {
                Text(title).pageTitle()
                if let count {
                    StateBox(text: count).padding(.bottom, 3)
                }
                Spacer(minLength: 12)
                trailing()
            }
            .frame(minHeight: LauncherMetrics.headerHeight, alignment: .bottom)
            .padding(.bottom, 10)
            Rectangle().fill(Palette.neutral700).frame(height: 1)
        }
    }
}

extension PageHeader where Trailing == EmptyView {
    init(title: String, count: String? = nil) {
        self.init(title: title, count: count) { EmptyView() }
    }
}

/// WheelWizard's StateBox: a short value on a neutral_900 tile, with an icon if it has one.
struct StateBox: View {
    let text: String
    var systemImage: String? = nil

    var body: some View {
        HStack(spacing: 5) {
            if let systemImage {
                Image(systemName: systemImage).foregroundStyle(Palette.neutral500)
            }
            Text(text).foregroundStyle(Palette.neutral100)
        }
        .font(.system(size: LauncherMetrics.stateBox).monospacedDigit())
        .padding(.horizontal, 9)
        .frame(height: LauncherMetrics.stateBoxHeight)
        .background(Palette.neutral900, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

/// A block of the page on neutral_900 (the Quest's rows and cards), with an optional heading.
struct Panel<Content: View>: View {
    var title: String? = nil
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                Text(title).sectionLabel()
            }
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.neutral900, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// The Quest's banners (bg_banner_info, bg_banner_warning): a message with its icon on a bordered
/// tile, an information in neutral, a warning in yellow, an error in red.
struct Banner: View, Equatable {
    enum Kind { case info, success, warning, danger }

    let text: String
    var kind: Kind = .info

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(accent)
            Text(text)
                .foregroundStyle(Palette.neutral200)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: LauncherMetrics.banner))
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(kind == .info ? Palette.neutral900 : Palette.neutral800,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(border, lineWidth: 1))
    }

    private var icon: String {
        switch kind {
        case .info: return "info.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .danger: return "xmark.octagon.fill"
        }
    }

    private var accent: Color {
        switch kind {
        case .info: return Palette.neutral300
        case .success: return Palette.primary300
        case .warning: return Palette.warning500
        case .danger: return Palette.danger400
        }
    }

    private var border: Color { kind == .info ? Palette.neutral700 : accent }
}

/// The Quest's Launcher.Tab: a label underlined in the primary colour while its tab is open (the
/// Settings page's tabs, My profiles' VR History and Stats).
struct LauncherTab: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 16, weight: .medium))
                .lineLimit(1)
                .foregroundStyle(selected ? Palette.neutral50 : Palette.neutral400)
                .padding(.horizontal, 14)
                .frame(height: 46)
                .overlay(alignment: .bottom) {
                    if selected {
                        RoundedRectangle(cornerRadius: 2).fill(Palette.primary400).frame(height: 3)
                    }
                }
                .hoverFill(Palette.neutral900, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(LauncherPlainButtonStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A determinate progress bar in the launcher's colours (the Quest's ProgressBar, tinted
/// primary_400 on neutral_700), or the system's spinner while the amount is unknown.
struct LauncherProgress: View {
    let fraction: Double?

    var body: some View {
        if let fraction {
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Palette.neutral700)
                    Capsule().fill(Palette.primary400)
                        .frame(width: geometry.size.width * min(max(fraction, 0), 1))
                }
            }
            .frame(height: 6)
            .animation(.linear(duration: 0.2), value: fraction)
        } else {
            ProgressView()
                .tint(Palette.primary400)
        }
    }
}

// MARK: The wheel

/// The app's kart wheel (the Quest's ic_wheel, drawn for this app): a tyre, a rim with five holes
/// and a hub, on a 24-unit grid. Fill it with an even-odd rule (`fill(_:style:)` with eoFill).
struct WheelShape: Shape {
    func path(in rect: CGRect) -> Path {
        let unit = min(rect.width, rect.height) / 24
        let center = CGPoint(x: rect.midX, y: rect.midY)
        var path = Path()
        func circle(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat) {
            path.addEllipse(in: CGRect(x: center.x + (x - radius) * unit, y: center.y + (y - radius) * unit,
                                       width: 2 * radius * unit, height: 2 * radius * unit))
        }
        // The tyre is the ring between the outer two circles; the rim fills the next one and the
        // holes and hub cut through it.
        circle(0, 0, 11)
        circle(0, 0, 8)
        circle(0, 0, 6.5)
        for spoke in 0..<5 {
            let angle = (-90 + 72 * Double(spoke)) * .pi / 180
            circle(3.9 * cos(angle), 3.9 * sin(angle), 1.45)
        }
        circle(0, 0, 0.9)
        return path
    }
}

extension WheelShape {
    /// The wheel in one colour.
    func filled(_ color: Color) -> some View {
        fill(color, style: FillStyle(eoFill: true))
    }
}
