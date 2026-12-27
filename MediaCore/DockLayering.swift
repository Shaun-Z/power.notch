import CoreGraphics

/// When the notch's window goes below the Dock's. It is above it otherwise.
enum DockLayering {
    /// From the display's edge. More than the Dock takes up with its largest icons.
    static let hidingDockReach: CGFloat = 160
    /// The size of the largest magnified icons, for when the setting cannot be read.
    static let largestIcon: CGFloat = 128
    /// How much more of the display the Dock takes up than its icons do.
    private static let iconMargin: CGFloat = 23

    /// A Dock that hides by itself comes out over the notch. Nothing reliable tells when it does, so the notch
    /// is below it all the time.
    /// - Parameters:
    ///   - pill: the closed notch's complete outline, in display-local coordinates.
    ///   - dockEdge: `nil` when it is not known. Then it may be any of the three.
    static func isBelowHidingDock(
        pill: CGRect, displaySize: CGSize, menuBarHeight: CGFloat, dockEdge: NotchEdge?
    ) -> Bool {
        guard !coversMenuBar(pill, height: menuBarHeight) else { return false }
        return (dockEdge.map { [$0] } ?? [.bottom, .left, .right]).contains { edge in
            let distance = switch edge {
            case .bottom: displaySize.height - pill.maxY
            case .left: pill.minX
            case .right: displaySize.width - pill.maxX
            case .top: CGFloat.infinity
            }
            return distance < hidingDockReach
        }
    }

    /// Below the Dock the menu bar would cover the notch as well.
    private static func coversMenuBar(_ pill: CGRect, height: CGFloat) -> Bool { pill.minY <= 0 || pill.minY < height }

    /// Where the pointer enlarges the Dock's icons, and where such icons can be. Without the Dock's ends that is
    /// anywhere along its edge.
    static func magnificationZones(
        area: NotchDisplayArea, edge: NotchEdge, iconSize: CGFloat
    ) -> (dock: CGRect, icons: CGRect) {
        let iconSize = iconSize.isFinite && iconSize > 0 ? iconSize : largestIcon
        let ends = area.dockSpan?.dock
        return (
            area.strip(on: edge, depth: area.insets[edge], range: ends),
            // Enlarged icons make the Dock longer as well.
            area.strip(
                on: edge, depth: max(area.insets[edge], iconSize + iconMargin),
                range: ends.map { $0.lowerBound - iconSize...$0.upperBound + iconSize }
            )
        )
    }

    /// Where a Dock that enlarges the icons under the pointer can be, in display-local coordinates.
    struct Magnification: Equatable, Sendable {
        /// The pointer enlarges the icons once it is here.
        var dock: CGRect
        /// Enlarged icons stay inside.
        var icons: CGRect

        /// `nil` when no icon can reach the closed notch, or when the notch has to stay where it is.
        init?(pill: CGRect, area: NotchDisplayArea, iconSize: CGFloat, menuBarHeight: CGFloat) {
            guard let edge = area.dockEdge, !coversMenuBar(pill, height: menuBarHeight) else { return nil }
            (dock, icons) = DockLayering.magnificationZones(area: area, edge: edge, iconSize: iconSize)
            guard icons.intersects(pill) else { return nil }
        }

        /// - Parameter wasBelow: the pointer may follow an enlarged icon out of the Dock.
        func isBelow(pointer: CGPoint, wasBelow: Bool) -> Bool {
            // On the last row of pixels the pointer can be exactly at the display's edge.
            (wasBelow ? icons : dock).insetBy(dx: -1, dy: -1).contains(pointer)
        }
    }
}

/// How the glass color fades out where a notch meets the Dock.
enum DockSeam {
    struct Stop: Equatable, Sendable {
        /// From the flat side (0) to the side across from it (1).
        var location: CGFloat
        /// The part of the color that is left.
        var remaining: CGFloat
    }

    /// - Parameters:
    ///   - depth: the surface's size away from the flat side.
    ///   - line: where the Dock begins. From there to the flat side no color is left.
    ///   - start: where the color begins to fade. Both are measured from the flat side.
    ///   - amount: 0 for an even color, 1 for the complete fade.
    static func stops(depth: CGFloat, line: CGFloat, start: CGFloat, amount: CGFloat) -> [Stop] {
        guard depth > 0 else { return [] }
        let line = min(max(0, line), depth), start = min(max(line, start), depth)
        let amount = min(1, max(0, amount)), steps = 8
        let fade = (0...steps).map { step in
            // Slow at first, so that the color stays behind the lower half of the text.
            let t = CGFloat(step) / CGFloat(steps)
            return Stop(location: (line + (start - line) * (1 - t)) / depth, remaining: 1 - amount * pow(t, 1.5))
        }
        return [Stop(location: 0, remaining: 1 - amount)] + fade.reversed() + [Stop(location: 1, remaining: 1)]
    }
}
