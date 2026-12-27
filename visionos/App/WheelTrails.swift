// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

/// Home's backdrop, the Quest's WheelTrailsView: WheelWizard's wheel trails, broad diagonal bands
/// that each end in a wheel. They roll in when the page opens and roll away when Play is pressed.
///
/// A trail is anchored at its wheel and its band runs from there off the edge. Rolling moves the
/// wheel along the band, so an entering or leaving trail always comes from or goes to the edge it
/// is attached to. A view SwiftUI animates by its offset and rotation.
struct WheelTrails: View, Animatable {
    var offset: CGFloat
    var rotation: Double

    static let enterOffset: CGFloat = 320
    static let enterRotation: Double = -200
    static let leaveOffset: CGFloat = 1400

    var animatableData: AnimatablePair<CGFloat, Double> {
        get { AnimatablePair(offset, rotation) }
        set {
            offset = newValue.first
            rotation = newValue.second
        }
    }

    private struct Trail {
        let fromRight: Bool
        let x: CGFloat
        let fromBottom: Bool
        let y: CGFloat
        /// Clockwise from straight down, the direction the band runs.
        let angle: Double
        let band: Color
        let wheel: Color
    }

    private static let trails = [
        Trail(fromRight: false, x: 30, fromBottom: false, y: -20, angle: 45, band: Palette.primary400, wheel: Palette.primary700),
        Trail(fromRight: false, x: 210, fromBottom: false, y: 10, angle: 45, band: Palette.primary600, wheel: Palette.primary800),
        Trail(fromRight: false, x: 230, fromBottom: false, y: 210, angle: 45, band: Palette.primary200, wheel: Palette.primary600),
        Trail(fromRight: true, x: 230, fromBottom: true, y: 60, angle: -35, band: Palette.primary400, wheel: Palette.primary700),
        Trail(fromRight: true, x: 40, fromBottom: true, y: 10, angle: -35, band: Palette.primary600, wheel: Palette.primary800),
    ]

    private static let bandWidth: CGFloat = 137
    private static let bandLength: CGFloat = 3000

    var body: some View {
        Canvas { context, size in
            for trail in Self.trails {
                var trailContext = context
                trailContext.translateBy(x: trail.fromRight ? size.width - trail.x : trail.x,
                                         y: trail.fromBottom ? size.height - trail.y : trail.y)
                trailContext.rotate(by: .degrees(trail.angle))
                trailContext.translateBy(x: 0, y: offset)
                draw(trail, in: &trailContext)
            }
        }
    }

    private func draw(_ trail: Trail, in context: inout GraphicsContext) {
        let half = Self.bandWidth / 2
        context.fill(Path(roundedRect: CGRect(x: -half, y: -half, width: Self.bandWidth, height: Self.bandLength + half),
                          cornerRadius: half),
                     with: .color(trail.band))
        // Tyre, rim and hub: WheelShape at band scale.
        context.rotate(by: .degrees(rotation))
        let unit = Self.bandWidth / 24 * 0.85
        func circle(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ color: Color) {
            context.fill(Path(ellipseIn: CGRect(x: (x - radius) * unit, y: (y - radius) * unit,
                                                width: 2 * radius * unit, height: 2 * radius * unit)),
                         with: .color(color))
        }
        circle(0, 0, 11, trail.wheel)
        circle(0, 0, 8, trail.band)
        circle(0, 0, 6.5, trail.wheel)
        for spoke in 0..<5 {
            let angle = (-90 + 72 * Double(spoke)) * .pi / 180
            circle(3.9 * cos(angle), 3.9 * sin(angle), 1.45, trail.band)
        }
        circle(0, 0, 0.9, trail.band)
    }
}
