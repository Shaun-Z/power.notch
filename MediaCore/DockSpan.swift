import CoreGraphics
import Foundation

// Where the Dock ends along its edge. Positions run along that edge in display-local coordinates: x for a Dock
// at the bottom, y for one at a side.

/// The straight part of the Dock's line, where a notch can lie flat on it.
struct DockSpan: Equatable, Sendable {
    /// The corner radius as a part of the space the Dock takes up.
    static let cornerRatio: CGFloat = 0.3

    var straight: ClosedRange<CGFloat>
    /// The whole Dock with its corners, or `nil` when only a length it certainly has is known.
    var dock: ClosedRange<CGFloat>?

    var length: CGFloat { straight.upperBound - straight.lowerBound }
    var center: CGFloat { (straight.lowerBound + straight.upperBound) / 2 }

    init(straight: ClosedRange<CGFloat>, dock: ClosedRange<CGFloat>? = nil) {
        self.straight = straight
        self.dock = dock
    }

    /// From the Dock's own ends.
    init?(dock: ClosedRange<CGFloat>, thickness: CGFloat) {
        guard let straight = Self.straight(of: dock, thickness: thickness) else { return nil }
        self.init(straight: straight, dock: dock)
    }

    /// From a length the Dock has at least. The Dock sits in the middle of its edge.
    init?(minimumLength: CGFloat, center: CGFloat, thickness: CGFloat) {
        guard minimumLength.isFinite, center.isFinite, minimumLength > 0,
              let straight = Self.straight(
                  of: center - minimumLength / 2...center + minimumLength / 2, thickness: thickness
              )
        else { return nil }
        self.init(straight: straight)
    }

    private static func straight(of dock: ClosedRange<CGFloat>, thickness: CGFloat) -> ClosedRange<CGFloat>? {
        guard dock.lowerBound.isFinite, dock.upperBound.isFinite, thickness.isFinite else { return nil }
        let middle = (dock.lowerBound + dock.upperBound) / 2, corner = max(0, thickness) * cornerRatio
        let half = max(0, (dock.upperBound - dock.lowerBound) / 2 - corner)
        return middle - half...middle + half
    }
}

/// The tiles that are always in the Dock. Running apps and minimized windows only make it longer.
struct DockTiles: Equatable, Sendable {
    /// The Dock takes up at least this many times the size of its icons.
    private static let thicknessPerIcon: CGFloat = 1.5

    /// Finder, the Trash and what the user keeps in the Dock. A spacer counts as half a tile.
    var count: CGFloat
    /// The size set by the user. The Dock makes its icons smaller when it runs out of room.
    var preferredIconSize: CGFloat?

    init(count: CGFloat, preferredIconSize: CGFloat?) {
        self.count = count
        self.preferredIconSize = preferredIconSize
    }

    /// - Parameters:
    ///   - apps: the kind of every app tile, or `nil` when they cannot be read.
    ///   - others: the same for folders and files.
    init?(apps: [String?]?, others: [String?]?, preferredIconSize: CGFloat?) {
        guard let apps else { return nil }
        let kept = (apps + (others ?? [])).map { $0?.contains("spacer") == true ? CGFloat(0.5) : 1 }
        self.init(count: 2 + kept.reduce(0, +), preferredIconSize: preferredIconSize)
    }

    func iconSize(thickness: CGFloat) -> CGFloat {
        let largest = thickness / Self.thicknessPerIcon
        guard let size = preferredIconSize, size.isFinite, size > 0 else { return largest }
        return min(size, largest)
    }

    func minimumLength(thickness: CGFloat) -> CGFloat { count * iconSize(thickness: thickness) }
}

/// Checks a rect that is said to be the Dock's, in display-local coordinates.
enum DockRect {
    enum Problem: String, Error, Sendable {
        /// `hidden`: all or a part of the Dock is beyond its own edge. It is away or on its way.
        case unusable, hidden, offDisplay, wrongEdge, offLine, offCenter, tooShort
    }

    static let lineTolerance: CGFloat = 12
    static let centerTolerance: CGFloat = 4
    private static let fewestIcons: CGFloat = 3

    /// - Returns: the Dock's ends along its edge.
    static func ends(
        of rect: CGRect, in area: NotchDisplayArea, tiles: DockTiles?
    ) -> Result<ClosedRange<CGFloat>, Problem> {
        guard let edge = area.dockEdge, let center = area.dockCenter,
              [rect.minX, rect.minY, rect.width, rect.height].allSatisfy(\.isFinite),
              rect.width > 0, rect.height > 0
        else { return .failure(.unusable) }
        guard CGRect(origin: .zero, size: area.size).insetBy(dx: -1, dy: -1).contains(rect) else {
            return .failure(isBeyond(edge, rect, displaySize: area.size) ? .hidden : .offDisplay)
        }
        let length = edge.length(of: rect.size), depth = edge.isVertical ? rect.width : rect.height
        let gaps: [(edge: NotchEdge, gap: CGFloat)] = [
            (.bottom, area.size.height - rect.maxY), (.left, rect.minX), (.right, area.size.width - rect.maxX),
        ]
        guard length > depth, gaps.min(by: { $0.gap < $1.gap })?.edge == edge else { return .failure(.wrongEdge) }

        let inner = switch edge {
        case .left: rect.maxX
        case .right: area.size.width - rect.minX
        case .top, .bottom: area.size.height - rect.minY
        }
        let thickness = area.insets[edge]
        guard abs(inner - thickness) <= lineTolerance else { return .failure(.offLine) }
        let ends = edge.isVertical ? rect.minY...rect.maxY : rect.minX...rect.maxX
        guard abs((ends.lowerBound + ends.upperBound) / 2 - center) <= centerTolerance else {
            return .failure(.offCenter)
        }
        let icon = tiles?.iconSize(thickness: thickness) ?? DockTiles(count: 0, preferredIconSize: nil).iconSize(thickness: thickness)
        guard length >= fewestIcons * icon else { return .failure(.tooShort) }
        return .success(ends)
    }

    private static func isBeyond(_ edge: NotchEdge, _ rect: CGRect, displaySize: CGSize) -> Bool {
        let ends = edge.isVertical ? rect.minY...rect.maxY : rect.minX...rect.maxX
        guard ends.lowerBound >= -1, ends.upperBound <= edge.length(of: displaySize) + 1 else { return false }
        // How far its two sides are past the edge.
        let (outer, inner): (CGFloat, CGFloat) = switch edge {
        case .bottom: (rect.maxY - displaySize.height, rect.minY - displaySize.height)
        case .left: (-rect.minX, -rect.maxX)
        case .right: (rect.maxX - displaySize.width, rect.minX - displaySize.width)
        case .top: (0, 0)
        }
        return outer > 1 && inner <= lineTolerance
    }
}

/// Decides which readings of the Dock's ends to believe. One series of readings follows every occasion on which
/// they may have changed; the Dock's animation can still be running during the first.
struct DockEndsTracker: Equatable, Sendable {
    struct Place: Equatable, Sendable {
        var display: String
        var size: CGSize
        var edge: NotchEdge
    }

    /// Between two readings of a series.
    static let interval: TimeInterval = 0.5
    /// How long the ends stay in use after the Dock's thickness changed.
    static let grace: TimeInterval = 1
    private static let tolerance: CGFloat = 1
    private static let longestSeries = 4
    /// How many readings a series waits for a hidden Dock, on top of the others.
    private static let longestHiding = 10

    /// `nil` while the ends are not known.
    private(set) var ends: ClosedRange<CGFloat>?
    private(set) var place: Place?

    private enum Reading: Equatable, Sendable {
        case ends(ClosedRange<CGFloat>)
        case failure
    }

    private var thickness: CGFloat = 0
    private var previous: Reading?
    private var count = 0
    private var hiddenCount = 0
    private var hasRead = false
    private var doubtfulSince: TimeInterval?

    /// The Dock as the display's visible frame shows it now.
    mutating func update(place: Place, thickness: CGFloat, now: TimeInterval) {
        if place != self.place {
            ends = nil
            previous = nil
            doubtfulSince = nil
        } else if thickness != self.thickness, ends != nil {
            // With many icons the Dock gets thinner when one more is added. Its ends hardly move then.
            doubtfulSince = doubtfulSince ?? now
        }
        self.place = place
        self.thickness = thickness
    }

    /// Begins a series.
    mutating func begin(now: TimeInterval) {
        previous = nil
        count = 0
        hiddenCount = 0
        if doubtfulSince != nil { doubtfulSince = now }
    }

    /// - Parameter reading: the ends, or `nil` when they could not be read or were not plausible.
    /// - Returns: whether the series needs another reading.
    mutating func take(_ reading: ClosedRange<CGFloat>?, now: TimeInterval) -> Bool {
        let last = previous
        count += 1
        defer { hasRead = true }
        guard let reading else {
            previous = .failure
            if last == .failure {
                forget()
                return false
            }
            return goesOn(now: now)
        }
        previous = .ends(reading)
        if case .ends(let other) = last, Self.isSame(other, reading) {
            adopt(reading)
            return false
        }
        // The first one after launch: the pill should not start in a place it leaves at once.
        if !hasRead { adopt(reading) }
        return goesOn(now: now)
    }

    mutating func take(_ reading: Result<ClosedRange<CGFloat>, DockRect.Problem>, now: TimeInterval) -> Bool {
        guard case .failure(.hidden) = reading else { return take(try? reading.get(), now: now) }
        // This says nothing about where the Dock ends once it is back.
        previous = nil
        hiddenCount += 1
        forgetDoubtful(now: now)
        return hiddenCount < Self.longestHiding
    }

    /// The ends must not be used any more.
    mutating func forget() {
        ends = nil
        doubtfulSince = nil
    }

    private mutating func goesOn(now: TimeInterval) -> Bool {
        forgetDoubtful(now: now)
        return count < Self.longestSeries
    }

    private mutating func forgetDoubtful(now: TimeInterval) {
        if let doubtfulSince, now - doubtfulSince >= Self.grace { forget() }
    }

    private mutating func adopt(_ reading: ClosedRange<CGFloat>) {
        doubtfulSince = nil
        if let ends, Self.isSame(ends, reading) { return }
        ends = reading
    }

    private static func isSame(_ a: ClosedRange<CGFloat>, _ b: ClosedRange<CGFloat>) -> Bool {
        abs(a.lowerBound - b.lowerBound) <= tolerance && abs(a.upperBound - b.upperBound) <= tolerance
    }
}
