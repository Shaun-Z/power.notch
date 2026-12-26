import CoreGraphics

/// What is known about the Dock on one display. How the notch looks and where it rests is decided elsewhere.
enum DockState: Equatable, Sendable {
    /// The Dock's outline is known.
    case panel(DockPanel)
    /// The Dock is hidden or on another display.
    case absent
    /// Nothing reliable. The public visible frame may still tell where the Dock's inner edge is.
    case unknown

    /// The private and public numbers have to agree this well.
    private static let tolerance: CGFloat = 2

    /// Whether the public visible frame, in display-local coordinates, tells the same.
    func agrees(withVisibleFrame visibleFrame: CGRect, displaySize: CGSize) -> Bool {
        let area = NotchDisplayArea(size: displaySize, visibleFrame: visibleFrame)
        switch self {
        case .panel(let panel):
            return panel.edge == area.dockEdge && abs(panel.thickness - area.insets[panel.edge]) <= Self.tolerance
        case .absent: return area.dockEdge == nil
        case .unknown: return false
        }
    }
}

/// Whether to rely on what the private query says about the Dock. The public visible frame follows a little
/// later, so a difference only counts once both had the time to settle.
struct DockTrust: Equatable, Sendable {
    /// The visible frame is this late at most, in seconds.
    static let settlingTime = 0.2

    /// The comparison that is still due. A newer one replaces it.
    struct Check: Equatable, Sendable { fileprivate let number: Int }

    private(set) var isTrusted: Bool
    private(set) var pending: Check?
    private var count = 0

    /// - Parameter agrees: whether both sources tell the same at launch.
    init(agrees: Bool) { isTrusted = agrees }

    /// The Dock changed. A Dock that was right until now is followed at once.
    /// - Returns: the comparison to make after `settlingTime`.
    mutating func dockDidChange() -> Check {
        count += 1
        let check = Check(number: count)
        pending = check
        return check
    }

    /// The visible frames changed, or something else about the displays did.
    /// - Returns: the comparison to make after `settlingTime`, unless one is on its way.
    mutating func displaysDidChange(agrees: Bool) -> Check? {
        if agrees {
            // Without a change of the Dock, a Dock that turned out wrong is not tried again.
            if pending != nil { isTrusted = true }
            pending = nil
            return nil
        }
        return isTrusted && pending == nil ? dockDidChange() : nil
    }

    /// The numbers had their time.
    mutating func settled(_ check: Check, agrees: Bool) {
        guard check == pending else { return }
        pending = nil
        isTrusted = agrees
    }

    /// Neither number is used for now.
    mutating func suspend() { pending = nil }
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
    /// More than the Dock takes up with its largest icons.
    private static let maximumThickness: CGFloat = 200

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

    /// A hidden Dock has no thickness. Its rect is a line on the display's edge, which between two displays
    /// belongs to either of them.
    static func isHidden(reported rect: CGRect, orientation: Int32) -> Bool {
        guard [rect.origin.x, rect.origin.y, rect.size.width, rect.size.height].allSatisfy(\.isFinite) else { return false }
        switch orientation {
        case bottom: return rect.size.height == 0 && rect.size.width > 0
        case left, right: return rect.size.width == 0 && rect.size.height > 0
        default: return false
        }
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
        guard thickness >= NotchDisplayArea.minimumDockThickness, thickness <= maximumThickness, thickness < limit / 2
        else { return .unknown }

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

    /// Where a Dock that enlarges the icons under the pointer can be, in display-local coordinates.
    struct Magnification: Equatable, Sendable {
        /// The pointer enlarges the icons once it is here.
        var dock: CGRect
        /// Enlarged icons stay inside.
        var icons: CGRect

        /// `nil` when no icon can reach the closed notch, or when the notch has to stay where it is.
        init?(pill: CGRect, area: NotchDisplayArea, iconSize: CGFloat, menuBarHeight: CGFloat) {
            guard let edge = area.dockEdge, !coversMenuBar(pill, height: menuBarHeight) else { return nil }
            let iconSize = iconSize.isFinite && iconSize > 0 ? iconSize : largestIcon
            let length = edge.isVertical ? area.size.height : area.size.width
            let ends = area.dock?.ends ?? (start: 0, end: length)
            func strip(_ depth: CGFloat, from start: CGFloat, to end: CGFloat) -> CGRect {
                switch edge {
                case .left: CGRect(x: 0, y: start, width: depth, height: end - start)
                case .right: CGRect(x: area.size.width - depth, y: start, width: depth, height: end - start)
                case .bottom, .top: CGRect(x: start, y: area.size.height - depth, width: end - start, height: depth)
                }
            }
            dock = strip(area.insets[edge], from: ends.start, to: ends.end)
            // The Dock grows at both ends as well.
            icons = strip(
                max(area.insets[edge], iconSize + iconMargin),
                from: max(0, ends.start - iconSize), to: min(length, ends.end + iconSize)
            )
            guard icons.intersects(pill) else { return nil }
        }

        /// - Parameter wasBelow: the pointer may follow an enlarged icon out of the Dock.
        func isBelow(pointer: CGPoint, wasBelow: Bool) -> Bool {
            // On the last row of pixels the pointer can be exactly at the display's edge.
            (wasBelow ? icons : dock).insetBy(dx: -1, dy: -1).contains(pointer)
        }
    }
}

/// The macOS versions on which the private Dock query may be used. Everywhere else the notch only has the
/// public visible frame. This is the one place to change after a new macOS version was checked.
enum DockQuerySupport: Equatable, Sendable {
    /// It was checked against what is on the screen.
    case verified
    /// The helper has to try the call first, where a crash does no harm. Private notices are not used.
    case afterTrial
    case unsupported

    static func support(major: Int, minor: Int) -> DockQuerySupport {
        switch (major, minor) {
        case (27, 3): .verified
        case (27, 4...): .afterTrial
        default: .unsupported
        }
    }
}

/// What came of trying the query on one build of macOS. A new version of the app may try once more.
struct DockQueryTrial: Codable, Equatable, Sendable {
    /// The build of macOS and the version of the app.
    var system: String
    var app: String
    var passed: Bool

    /// The helper gets this many seconds.
    static let timeLimit = 5.0

    enum Answer: Equatable, Sendable {
        /// `nil` when the call failed.
        case reply(DockQuery.Reply?)
        /// The helper went away before it answered.
        case crashed
        /// It could not be started, or it did not answer in time.
        case none
    }

    /// `nil` when the call has not been tried here yet.
    func result(system: String, app: String) -> Bool? {
        self.system == system && self.app == app ? passed : nil
    }

    /// `nil` when nothing was learned, so that the next launch tries again.
    /// - Parameter displays: in the same coordinates as the reply.
    static func passes(_ answer: Answer, displays: [CGRect]) -> Bool? {
        switch answer {
        case .none: return nil
        case .crashed, .reply(nil): return false
        case .reply(let reply?):
            return displays.contains { display in
                DockPanel.state(
                    reported: reply.rect.offsetBy(dx: -display.minX, dy: -display.minY),
                    orientation: reply.orientation, displaySize: display.size
                ) != .unknown
            }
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
