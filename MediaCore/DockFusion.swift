import SwiftUI

/// A notch and the Dock it rests on, seen as one outline for the light that runs around both. All rects are
/// display-local.
struct DockFusion: Equatable, Sendable {
    /// How bright the light still is on the far side of the Dock.
    static let farBrightness: CGFloat = 0.35

    struct Stop: Equatable, Sendable {
        /// Along the Dock's edge.
        var position: CGFloat
        var brightness: CGFloat
    }

    /// The notch's complete outline, ears included.
    let notch: CGRect
    let dock: DockPanel

    /// `nil` where the notch does not touch the Dock, for example while an open card waits to follow it.
    init?(notch: CGRect, dock: DockPanel) {
        let reach: (start: CGFloat, end: CGFloat), gap: CGFloat
        switch dock.edge {
        case .bottom: (reach, gap) = ((notch.minX, notch.maxX), notch.maxY - dock.frame.minY)
        case .left: (reach, gap) = ((notch.minY, notch.maxY), dock.frame.maxX - notch.minX)
        case .right: (reach, gap) = ((notch.minY, notch.maxY), notch.maxX - dock.frame.minX)
        case .top: return nil
        }
        guard gap > 0, gap <= NotchDisplayArea.dockOverlap + 1, reach.start >= dock.ends.start, reach.end <= dock.ends.end
        else { return nil }
        self.notch = notch
        self.dock = dock
    }

    /// For the frames between two places, where the two may not quite touch.
    init(movingNotch notch: CGRect, dock: DockPanel) {
        self.notch = notch
        self.dock = dock
    }

    /// Both outlines as one, without the line between them.
    /// - Parameter notchOutline: the outline drawn in `notch`.
    func outline(notchOutline: Path) -> Path {
        let panel = Path(roundedRect: dock.frame, cornerRadius: dock.cornerRadius, style: .continuous)
        return Path(notchOutline.cgPath.union(panel.cgPath))
    }

    private var notchRange: (start: CGFloat, end: CGFloat) {
        dock.edge.isVertical ? (notch.minY, notch.maxY) : (notch.minX, notch.maxX)
    }

    /// The light gets weaker with the way it went around the Dock from the nearer ear.
    private func brightness(after distance: CGFloat) -> CGFloat {
        1 - (1 - Self.farBrightness) * min(1, max(0, distance / longestWay))
    }

    private var depth: CGFloat { dock.edge.isVertical ? dock.frame.width : dock.frame.height }

    /// From each ear to where both ways meet.
    private var longestWay: CGFloat {
        let (start, end) = dock.ends, (first, last) = notchRange
        return max(1, ((first - start) + (end - last) + (end - start)) / 2 + depth)
    }

    /// The light on the Dock's side towards the notch. The notch lights the part in between itself.
    var nearStops: [Stop] {
        let (start, end) = dock.ends, (first, last) = notchRange
        // Both lights overlap along the ears, so that there is no step, but not along the notch's walls.
        let ear = min(NotchDisplayArea.dockEar * 2 / 3, (last - first) / 2)
        return [
            Stop(position: start, brightness: brightness(after: first - start)),
            Stop(position: first, brightness: 1),
            Stop(position: first + ear, brightness: 0),
            Stop(position: last - ear, brightness: 0),
            Stop(position: last, brightness: 1),
            Stop(position: end, brightness: brightness(after: end - last)),
        ]
    }

    /// The light on the Dock's side towards the display's edge.
    var farStops: [Stop] {
        let (start, end) = dock.ends, (first, last) = notchRange
        let meeting = start + longestWay - depth - (first - start)
        return [
            Stop(position: start, brightness: brightness(after: first - start + depth)),
            Stop(position: min(end, max(start, meeting)), brightness: Self.farBrightness),
            Stop(position: end, brightness: brightness(after: end - last + depth)),
        ]
    }
}
