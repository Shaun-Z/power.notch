import CoreGraphics

/// What is known about the Dock on one display. How the notch looks and where it rests is decided elsewhere.
enum DockState: Equatable, Sendable {
    /// The Dock's outline is known.
    case panel(DockPanel)
    /// The Dock is hidden or on another display.
    case absent
    /// Nothing reliable. The public visible frame may still tell where the Dock's inner edge is.
    case unknown
}

/// The Dock's visible panel, in display-local coordinates with the origin at the top left.
struct DockPanel: Equatable, Sendable {
    /// The private query's edge numbers.
    static let bottom: Int32 = 2, left: Int32 = 3, right: Int32 = 4

    /// The reported rect reaches the display's edge and is a little larger than what can be seen.
    private static let outerGap: CGFloat = 5
    private static let border: CGFloat = 1
    private static let cornerRatio: CGFloat = 0.3
    private static let tolerance: CGFloat = 1

    var edge: NotchEdge
    /// How much of the display the Dock takes up, gap included. Its inner edge is the line to rest on.
    var thickness: CGFloat
    /// What can be seen of it.
    var frame: CGRect
    var cornerRadius: CGFloat

    /// Both ends along x, or along y for a Dock at a side.
    var ends: (start: CGFloat, end: CGFloat) {
        edge.isVertical ? (frame.minY, frame.maxY) : (frame.minX, frame.maxX)
    }

    var straightLength: CGFloat { straightRange.upperBound - straightRange.lowerBound }

    /// The part of the inner edge between the rounded corners, along x, or along y for a Dock at a side.
    var straightRange: ClosedRange<CGFloat> {
        let (start, end) = ends
        let middle = (start + end) / 2
        return min(middle, start + cornerRadius)...max(middle, end - cornerRadius)
    }

    /// Checks everything the system reported. Wrong numbers are worse than none.
    static func state(reported rect: CGRect, orientation: Int32, displaySize: CGSize) -> DockState {
        let values = [rect.origin.x, rect.origin.y, rect.size.width, rect.size.height]
        guard values.allSatisfy(\.isFinite), rect.size.width >= 0, rect.size.height >= 0,
              displaySize.width > 0, displaySize.height > 0
        else { return .unknown }

        let edge: NotchEdge, distance: CGFloat, thickness: CGFloat, limit: CGFloat
        switch orientation {
        case bottom: (edge, distance, thickness, limit) = (.bottom, displaySize.height - rect.maxY, rect.height, displaySize.height)
        case left: (edge, distance, thickness, limit) = (.left, rect.minX, rect.width, displaySize.width)
        case right: (edge, distance, thickness, limit) = (.right, displaySize.width - rect.maxX, rect.width, displaySize.width)
        default: return .unknown
        }
        guard abs(distance) <= tolerance,
              CGRect(origin: .zero, size: displaySize).insetBy(dx: -tolerance, dy: -tolerance).contains(rect)
        else { return .unknown }
        // A hidden Dock keeps its length and has no thickness.
        if thickness == 0 { return .absent }
        guard thickness >= NotchDisplayArea.minimumDockThickness, thickness < limit / 2 else { return .unknown }

        let visibleThickness = thickness - outerGap - border
        let frame: CGRect
        switch edge {
        case .left:
            frame = CGRect(x: rect.minX + outerGap, y: rect.minY + border, width: visibleThickness, height: rect.height - 2 * border)
        case .right:
            frame = CGRect(x: rect.minX + border, y: rect.minY + border, width: visibleThickness, height: rect.height - 2 * border)
        case .bottom, .top:
            frame = CGRect(x: rect.minX + border, y: rect.minY + border, width: rect.width - 2 * border, height: visibleThickness)
        }
        let length = edge.isVertical ? frame.height : frame.width
        guard length >= visibleThickness else { return .unknown }
        return .panel(DockPanel(
            edge: edge, thickness: thickness, frame: frame, cornerRadius: visibleThickness * cornerRatio
        ))
    }
}

/// The macOS versions on which the private Dock query has been checked against what is on the screen.
/// Everywhere else the notch only uses the public visible frame.
enum DockQuerySupport {
    private static let verified: Set<[Int]> = [[27, 3]]

    static func isVerified(major: Int, minor: Int) -> Bool { verified.contains([major, minor]) }
}
