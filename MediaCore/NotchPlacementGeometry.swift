import CoreGraphics
import Foundation

// Pure geometry for the movable notch / Dynamic Island.
//
// Every rect here is in display-local coordinates: origin at the display's top-left corner, y pointing
// down. The app target converts to and from AppKit's global coordinates in one place, so negative
// origins of external displays never reach these rules.

/// A display edge the notch can hang from. Declaration order is the tie-break priority.
enum NotchEdge: String, CaseIterable, Codable, Sendable {
    case top
    case bottom
    case left
    case right

    var isVertical: Bool { self == .left || self == .right }

    /// The part of `size` that runs along this edge.
    func length(of size: CGSize) -> CGFloat { isVertical ? size.height : size.width }
}

/// The per-display shape choice. Off is stored separately as display visibility.
enum NotchDisplayMode: String, CaseIterable, Codable, Sendable {
    /// A notch while it touches an edge, a Dynamic Island everywhere else.
    case auto
    /// Always a Dynamic Island.
    case island
    /// Always a notch: it settles on the nearest edge when released.
    case notch

    /// Reads the new keys first, then infers a mode from the shape keys of earlier versions.
    static func resolve(
        override: NotchDisplayMode?,
        defaultMode: NotchDisplayMode?,
        legacy: LegacyShape
    ) -> NotchDisplayMode {
        override ?? defaultMode ?? legacy.inferredMode
    }

    /// What earlier versions stored about a display's shape. These keys are only read.
    struct LegacyShape: Equatable, Sendable {
        /// This display's value in `displayDynamicIslandShape`.
        var override: Bool?
        /// `dynamicIslandShape`, only ever written by the "All ..." buttons.
        var defaultValue: Bool?
        /// The display has a custom Dynamic Island height or offset.
        var hasIslandTuning: Bool
        var hasPhysicalNotch: Bool

        /// The first matching rule wins.
        var inferredMode: NotchDisplayMode {
            if let defaultValue {
                return (override ?? defaultValue) ? .island : .notch
            }
            // Changing one display used to write the hardware default (a notch with a hardware notch, an
            // island without) for the others too. Any other value is the user's own choice.
            if hasPhysicalNotch { return override == true ? .island : .auto }
            if override == false { return .notch }
            // A stored island may be the user's choice or such a copy. Keep it, so nobody loses an island
            // they picked. A tuned island counts as picked as well.
            if hasIslandTuning || override == true { return .island }
            return .auto
        }
    }
}

/// The outline to draw.
enum NotchSilhouette: Equatable, Sendable {
    case island
    /// A notch whose flat side lies on the given edge.
    case notch(NotchEdge)

    var edge: NotchEdge? {
        if case .notch(let edge) = self { return edge }
        return nil
    }

    static func resolve(isAtOrigin: Bool, attachedEdge: NotchEdge?, mode: NotchDisplayMode) -> NotchSilhouette {
        if mode == .island { return .island }
        if isAtOrigin { return .notch(.top) }
        return attachedEdge.map(NotchSilhouette.notch) ?? .island
    }
}

/// How far each edge's usable line sits inside the physical display edge (for example, a Dock).
struct NotchEdgeInsets: Equatable, Sendable {
    var top: CGFloat = 0
    var bottom: CGFloat = 0
    var left: CGFloat = 0
    var right: CGFloat = 0

    subscript(edge: NotchEdge) -> CGFloat {
        get {
            switch edge {
            case .top: return top
            case .bottom: return bottom
            case .left: return left
            case .right: return right
            }
        }
        set {
            switch edge {
            case .top: top = newValue
            case .bottom: bottom = newValue
            case .left: left = newValue
            case .right: right = newValue
            }
        }
    }
}

/// How a pill on the Dock's edge deals with the Dock.
enum NotchDockRest: Equatable, Sendable {
    /// On the Dock's inner edge.
    case dock
    /// On the display's own edge, in the room next to the Dock.
    case beside
    /// Floating above a Dock that is shorter than the pill.
    case above
}

/// A display and the lines the notch may rest on.
struct NotchDisplayArea: Equatable, Sendable {
    /// Thinner reserved strips are not a Dock: a hidden one can leave a narrow line behind.
    static let minimumDockThickness: CGFloat = 16
    /// How far a flat side goes over the Dock's edge, so that no gap shows between the two.
    static let dockOverlap: CGFloat = 3
    /// The ears of a flat side on the Dock. They only widen the outline: the body stays where it is.
    static let dockEar: CGFloat = 12
    /// The part of the overlap that lies past the Dock's visible edge, where the ears end.
    static let dockTuck: CGFloat = 2

    /// The room between the Dock and a pill next to it, and between the Dock and a surface that floats above it.
    static let besideDockGap: CGFloat = 8
    static let aboveDockGap: CGFloat = 6
    /// How far past an end of the Dock the pill's center has to be before it changes sides.
    static let dockEndHysteresis: CGFloat = 12

    var size: CGSize
    var insets = NotchEdgeInsets()
    /// How far the flat side of a notch goes past an inset edge.
    var flatSideOverlap: CGFloat = 0
    /// The Dock's outline, where it is known. Without it only the line in `insets` is.
    var dock: DockPanel?
    /// The part of an edge that a surface on it has to stay in.
    var limit: Limit?

    struct Limit: Equatable, Sendable {
        var edge: NotchEdge
        var range: ClosedRange<CGFloat>
    }

    init(size: CGSize, insets: NotchEdgeInsets = .init(), flatSideOverlap: CGFloat = 0) {
        self.size = size
        self.insets = insets
        self.flatSideOverlap = flatSideOverlap
    }

    /// Finds the Dock from the part of the display that the system leaves to windows, in display-local
    /// coordinates. The top edge always counts as the display's own: the notch may cover the menu bar.
    /// - Parameters:
    ///   - dock: used instead of `visibleFrame` unless it is `.unknown`.
    ///   - dockHides: the Dock hides by itself. Then every edge is the display's own, whatever the system
    ///     reports: its numbers may not follow a Dock that the pointer brings out or sends away.
    init(size: CGSize, visibleFrame: CGRect, dock state: DockState = .unknown, dockHides: Bool = false) {
        self.init(size: size, flatSideOverlap: Self.dockOverlap)
        if dockHides { return }
        switch state {
        case .panel(let panel):
            dock = panel
            insets[panel.edge] = panel.thickness
            return
        case .absent: return
        case .unknown: break
        }
        // `contains` is false for values that are not finite, but true for the null rect.
        guard !visibleFrame.isEmpty,
              CGRect(origin: .zero, size: size).insetBy(dx: -1, dy: -1).contains(visibleFrame)
        else { return }
        // The Dock is on one edge at most.
        let strips = [
            (NotchEdge.bottom, size.height - visibleFrame.maxY, size.height),
            (.left, visibleFrame.minX, size.width),
            (.right, size.width - visibleFrame.maxX, size.width),
        ]
        guard let (edge, thickness, length) = strips.max(by: { $0.1 < $1.1 }),
              thickness >= Self.minimumDockThickness, thickness < length / 2
        else { return }
        insets[edge] = thickness
    }

    /// The edge the Dock is on.
    var dockEdge: NotchEdge? { [.bottom, .left, .right].first { insets[$0] > 0 } }

    /// All of the display that the Dock takes up. Without its outline that is the whole strip along its edge.
    var dockRect: CGRect? {
        dockEdge.map { edge in
            let ends = dock?.ends ?? (start: 0, end: edge.isVertical ? size.height : size.width)
            return strip(on: edge, depth: insets[edge], from: ends.start, to: ends.end)
        }
    }

    /// The part of the display along `edge`, between two positions on it.
    func strip(on edge: NotchEdge, depth: CGFloat, from start: CGFloat, to end: CGFloat) -> CGRect {
        switch edge {
        case .left: CGRect(x: 0, y: start, width: depth, height: end - start)
        case .right: CGRect(x: size.width - depth, y: start, width: depth, height: end - start)
        case .top: CGRect(x: start, y: 0, width: end - start, height: depth)
        case .bottom: CGRect(x: start, y: size.height - depth, width: end - start, height: depth)
        }
    }

    /// How a pill deals with the Dock on its edge, from where its center is along that edge.
    /// - Parameters:
    ///   - length: the pill's length along the edge next to the Dock, ears included.
    ///   - dockLength: the same on the Dock, where the ears are longer.
    ///   - fuses: false for a pill that keeps its island outline everywhere.
    func dockRest(
        center: CGPoint, length: CGFloat, dockLength: CGFloat, fuses: Bool, previous: NotchDockRest?
    ) -> NotchDockRest? {
        guard let dockEdge else { return nil }
        // Where the Dock ends is not known.
        guard let dock else { return .dock }
        let position = dockEdge.isVertical ? center.y : center.x
        let (start, end) = dock.ends
        let margin = previous.map { $0 == .beside ? -Self.dockEndHysteresis : Self.dockEndHysteresis } ?? 0
        if position < start - margin || position > end + margin, let range = rangeBesideDock(at: position),
           range.upperBound - range.lowerBound >= length
        { return .beside }
        return fuses && dock.straightLength < dockLength ? .above : .dock
    }

    /// The room next to the Dock on the side of `position`.
    private func rangeBesideDock(at position: CGFloat) -> ClosedRange<CGFloat>? {
        guard let dock else { return nil }
        let (start, end) = dock.ends, total = dock.edge.isVertical ? size.height : size.width
        let range = position < (start + end) / 2
            ? (0, start - Self.besideDockGap) : (end + Self.besideDockGap, total)
        return range.0 < range.1 ? range.0...range.1 : nil
    }

    /// The area for a surface that rests this way: the line it may touch and how far it may go along it.
    func resting(_ rest: NotchDockRest?, center: CGPoint) -> NotchDisplayArea {
        guard let dockEdge, let rest else { return self }
        var area = self
        switch rest {
        case .dock:
            area.limit = dock.map { Limit(edge: dockEdge, range: $0.straightRange) }
        case .beside:
            area.insets[dockEdge] = 0
            area.limit = rangeBesideDock(at: dockEdge.isVertical ? center.y : center.x)
                .map { Limit(edge: dockEdge, range: $0) }
        case .above:
            area.insets[dockEdge] += Self.aboveDockGap
        }
        return area
    }

    /// `rect` without what lies outside the limit along its edge.
    func limited(_ rect: CGRect) -> CGRect {
        guard let limit else { return rect }
        var rect = rect
        if limit.edge.isVertical {
            rect.origin.y = limit.range.lowerBound
            rect.size.height = limit.range.upperBound - limit.range.lowerBound
        } else {
            rect.origin.x = limit.range.lowerBound
            rect.size.width = limit.range.upperBound - limit.range.lowerBound
        }
        return rect
    }

    /// How far an outline reaches past the line it rests on.
    func overlap(for silhouette: NotchSilhouette) -> CGFloat {
        switch silhouette.edge {
        case .bottom where insets.bottom > 0, .left where insets.left > 0, .right where insets.right > 0:
            return flatSideOverlap
        default:
            return 0
        }
    }

    /// The rect an outline has to stay in: `bounds`, and a little of the Dock below a flat side.
    func bounds(for silhouette: NotchSilhouette) -> CGRect {
        let overlap = overlap(for: silhouette)
        var rect = silhouette.edge != nil && silhouette.edge == limit?.edge ? limited(bounds) : bounds
        guard overlap > 0 else { return rect }
        switch silhouette.edge {
        case .bottom: rect.size.height += overlap
        case .left:
            rect.origin.x -= overlap
            rect.size.width += overlap
        case .right: rect.size.width += overlap
        case .top, nil: break
        }
        return rect
    }

    /// The part of the display that the Dock and the gaps at its ends take up, or nothing where its ends
    /// are not known.
    var dockStrip: CGRect {
        guard let dock else { return .zero }
        let start = dock.ends.start - Self.besideDockGap, end = dock.ends.end + Self.besideDockGap
        let inset = insets[dock.edge]
        switch dock.edge {
        case .left: return CGRect(x: 0, y: start, width: inset, height: end - start)
        case .right: return CGRect(x: size.width - inset, y: start, width: inset, height: end - start)
        case .bottom, .top: return CGRect(x: start, y: size.height - inset, width: end - start, height: inset)
        }
    }

    /// The rect the visible outline has to stay in. Unusable insets are ignored.
    var bounds: CGRect {
        func usable(_ value: CGFloat) -> CGFloat { value.isFinite ? max(0, value) : 0 }
        let left = usable(insets.left), right = usable(insets.right)
        let top = usable(insets.top), bottom = usable(insets.bottom)
        let horizontal = left + right < size.width
        let vertical = top + bottom < size.height
        return CGRect(
            x: horizontal ? left : 0,
            y: vertical ? top : 0,
            width: horizontal ? size.width - left - right : size.width,
            height: vertical ? size.height - top - bottom : size.height
        )
    }
}

/// Sizes of one surface (the closed pill or the open card) in each outline.
struct NotchSurfaceMetrics: Equatable, Sendable {
    /// The Dynamic Island outline, which is also the body between the ears on the left and right edges.
    var islandSize: CGSize
    /// The outline on the top and bottom edges, including both ears.
    var notchSize: CGSize
    /// How far each ear sticks out above and below the body on the left and right edges.
    var sideEar: CGFloat

    /// Size of the complete visible outline.
    func outerSize(for silhouette: NotchSilhouette) -> CGSize {
        switch silhouette {
        case .island:
            return islandSize
        case .notch(let edge):
            return edge.isVertical
                ? CGSize(width: islandSize.width, height: islandSize.height + 2 * sideEar)
                : notchSize
        }
    }

    func verticalEar(for silhouette: NotchSilhouette) -> CGFloat {
        silhouette.edge?.isVertical == true ? sideEar : 0
    }

    /// An ear that takes up more than half the body's height would push the body out of its place.
    static func dockEar(height: CGFloat) -> CGFloat { min(NotchDisplayArea.dockEar, max(0, height / 2)) }

    /// The same surface with the ears it has on the Dock.
    var onDock: NotchSurfaceMetrics {
        let ear = Self.dockEar(height: islandSize.height)
        return NotchSurfaceMetrics(
            islandSize: islandSize,
            notchSize: CGSize(width: notchSize.width + 2 * (ear - sideEar), height: notchSize.height),
            sideEar: ear
        )
    }
}

/// A position chosen by the user, stored per display.
struct NotchPlacementRecord: Equatable, Codable, Sendable {
    /// Center of the pill as a fraction of the display's size.
    var x: Double
    var y: Double
    var attachedEdge: NotchEdge?
    /// Whether the pill was put on the Dock (`true`) or next to it (`false`). Only written when the Dock's
    /// ends were known, and only read when they are not, so that the pill stays where it is.
    var restsOnDock: Bool?

    init(x: Double, y: Double, attachedEdge: NotchEdge?, restsOnDock: Bool? = nil) {
        self.x = x
        self.y = y
        self.attachedEdge = attachedEdge
        self.restsOnDock = restsOnDock
    }

    init?(frame: CGRect, attachedEdge: NotchEdge?, displaySize: CGSize) {
        guard displaySize.width > 0, displaySize.height > 0 else { return nil }
        let x = Double(frame.midX / displaySize.width)
        let y = Double(frame.midY / displaySize.height)
        guard x.isFinite, y.isFinite else { return nil }
        self.init(x: min(1, max(0, x)), y: min(1, max(0, y)), attachedEdge: attachedEdge)
    }

    /// `nil` when the record is damaged, which means the notch belongs at the origin.
    func center(in displaySize: CGSize) -> CGPoint? {
        guard x.isFinite, y.isFinite else { return nil }
        return CGPoint(
            x: CGFloat(min(1, max(0, x))) * displaySize.width,
            y: CGFloat(min(1, max(0, y))) * displaySize.height
        )
    }
}

/// Where a closed pill is shown.
struct NotchClosedPlacement: Equatable, Sendable {
    /// The complete visible outline, ears included.
    var frame: CGRect
    var silhouette: NotchSilhouette
    /// The edge the pill rests on. An island can rest on an edge too, without changing its outline.
    var edge: NotchEdge?
    /// How far the ears stand out above and below the body on the left and right edges.
    var sideEar: CGFloat = 0
    /// Set while the pill is on the Dock's edge.
    var dockRest: NotchDockRest?

    /// The outline without those ears, where the content is.
    var bodyFrame: CGRect { frame.insetBy(dx: 0, dy: sideEar) }
}

/// What a drag currently holds on to.
enum NotchDragAnchor: Equatable, Sendable {
    case origin
    case edge(NotchEdge)
    case free
}

struct NotchDragUpdate: Equatable, Sendable {
    var placement: NotchClosedPlacement
    var anchor: NotchDragAnchor
    /// How the pill would deal with the Dock here, whether or not it is on the Dock's edge.
    var dockRest: NotchDockRest?
    /// The pill just jumped on or off the Dock at one of its ends.
    var passedDockEnd = false
}

/// One press on the pill in Move mode, from mouse down to mouse up.
struct NotchPointerDrag: Equatable, Sendable {
    static let threshold: CGFloat = 3

    private let start: CGPoint
    private let grabOffset: CGSize
    private(set) var isDragging = false

    init(start: CGPoint, pillCenter: CGPoint) {
        self.start = start
        grabOffset = CGSize(width: start.x - pillCenter.x, height: start.y - pillCenter.y)
    }

    /// Where the pill's center belongs, or `nil` while the pointer has not moved far enough for a drag.
    mutating func move(to point: CGPoint) -> CGPoint? {
        if hypot(point.x - start.x, point.y - start.y) >= Self.threshold { isDragging = true }
        guard isDragging else { return nil }
        return CGPoint(x: point.x - grabOffset.width, y: point.y - grabOffset.height)
    }
}

/// Where an open card is shown.
struct NotchExpansion: Equatable, Sendable {
    enum Growth: Equatable, Sendable {
        case down
        case up
    }

    /// The complete visible outline, ears included.
    var cardFrame: CGRect
    var silhouette: NotchSilhouette
    var growth: Growth
    /// The strip next to the card that shows lyrics on tabs other than Home.
    var accessoryFrame: CGRect
    /// As in `NotchClosedPlacement`.
    var sideEar: CGFloat = 0

    var bodyFrame: CGRect { cardFrame.insetBy(dx: 0, dy: sideEar) }
}

/// Everything needed to draw a notch that is not at the origin.
struct NotchWindowLayout: Equatable, Sendable {
    var closed: NotchClosedPlacement
    var open: NotchExpansion
    /// Shared by the closed and open states.
    var windowFrame: CGRect
    /// How far the flat side covers the Dock. Clicks there still belong to the Dock.
    var dockOverlap: CGFloat = 0

    /// The layout to animate towards when the notch glides to another place. The window covers the whole
    /// way, and the surface keeps the side it is pinned to until it has arrived.
    func gliding(to target: NotchClosedPlacement, windowFrame targetWindow: CGRect) -> NotchWindowLayout {
        var layout = self
        layout.closed = target
        layout.closed.edge = closed.edge
        layout.windowFrame = windowFrame.union(targetWindow)
        return layout
    }

    /// The same places, with the surface pinned the way it is in `other`, or as at the origin.
    func pinned(like other: NotchWindowLayout?) -> NotchWindowLayout {
        var layout = self
        layout.closed.edge = other?.closed.edge
        layout.open.growth = other?.open.growth ?? .down
        return layout
    }

    /// The side of the surface that stays in place while its width changes. `nil` is its center.
    var horizontalPin: NotchEdge? { closed.edge?.isVertical == true ? closed.edge : nil }

    /// The point of the surface that keeps its place while content grows away from it. Side ears are left
    /// out, so that the content does not move while they grow.
    func surfacePin(isOpen: Bool) -> CGPoint { pin(of: isOpen ? open.bodyFrame : closed.bodyFrame) }

    /// The same point of the window. Content aligned to it has to move by `surfacePin - windowPin`.
    var windowPin: CGPoint { pin(of: windowFrame) }

    private func pin(of rect: CGRect) -> CGPoint {
        let x: CGFloat
        switch horizontalPin {
        case .left: x = rect.minX
        case .right: x = rect.maxX
        default: x = rect.midX
        }
        return CGPoint(x: x, y: open.growth == .down ? rect.minY : rect.maxY)
    }
}

enum NotchPlacementGeometry {
    static let edgeAttachDistance: CGFloat = 12
    static let edgeReleaseDistance: CGFloat = 20
    static let originAttachDistance = CGSize(width: 16, height: 12)
    static let originReleaseDistance = CGSize(width: 24, height: 20)
    static let accessoryHeight: CGFloat = 20
    static let accessoryHorizontalInset: CGFloat = 56
    static let dropRegionPadding: CGFloat = 20

    // MARK: Origin

    /// Top center, moved by the Developer Options vertical offset.
    static func originFrame(displaySize: CGSize, surfaceSize: CGSize, verticalOffset: CGFloat = 0) -> CGRect {
        CGRect(
            x: displaySize.width / 2 - surfaceSize.width / 2,
            y: verticalOffset,
            width: surfaceSize.width,
            height: surfaceSize.height
        )
    }

    // MARK: Basic placement

    /// Moves `frame` inside `bounds`; an axis that does not fit is centered.
    static func clamp(_ frame: CGRect, to bounds: CGRect) -> CGRect {
        func position(_ start: CGFloat, _ length: CGFloat, _ low: CGFloat, _ available: CGFloat) -> CGFloat {
            length > available
                ? low + (available - length) / 2
                : min(max(start, low), low + available - length)
        }
        return CGRect(
            x: position(frame.minX, frame.width, bounds.minX, bounds.width),
            y: position(frame.minY, frame.height, bounds.minY, bounds.height),
            width: frame.width,
            height: frame.height
        )
    }

    /// Centers a surface on `center`, keeps it in `bounds` and puts its flat side on `edge`.
    static func frame(center: CGPoint, size: CGSize, edge: NotchEdge?, in bounds: CGRect) -> CGRect {
        var frame = clamp(
            CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height),
            to: bounds
        )
        switch edge {
        case .top: frame.origin.y = bounds.minY
        case .bottom: frame.origin.y = bounds.maxY - size.height
        case .left: frame.origin.x = bounds.minX
        case .right: frame.origin.x = bounds.maxX - size.width
        case nil: break
        }
        return frame
    }

    /// Distance from the body (without ears) to each edge. A body pushed past an edge counts as 0.
    static func distance(from body: CGRect, to edge: NotchEdge, in bounds: CGRect) -> CGFloat {
        switch edge {
        case .top: return max(0, body.minY - bounds.minY)
        case .bottom: return max(0, bounds.maxY - body.maxY)
        case .left: return max(0, body.minX - bounds.minX)
        case .right: return max(0, bounds.maxX - body.maxX)
        }
    }

    /// The closest edge within `limit`; equal distances follow `NotchEdge`'s declaration order.
    static func nearestEdge(to body: CGRect, in bounds: CGRect, within limit: CGFloat = .infinity) -> NotchEdge? {
        var best: (edge: NotchEdge, distance: CGFloat)?
        for edge in NotchEdge.allCases {
            let distance = distance(from: body, to: edge, in: bounds)
            if distance <= limit, distance < (best?.distance ?? .infinity) { best = (edge, distance) }
        }
        return best?.edge
    }

    /// True when the rects share an area; rects that only touch do not overlap.
    static func overlaps(_ a: CGRect, _ b: CGRect) -> Bool {
        let tolerance: CGFloat = 0.01
        return min(a.maxX, b.maxX) - max(a.minX, b.minX) > tolerance
            && min(a.maxY, b.maxY) - max(a.minY, b.minY) > tolerance
    }

    // MARK: Stored placement

    /// Turns a stored record into the frame to show now. Returns `nil` when the notch belongs at the
    /// origin. The result is never written back, so a pill that had to move to fit wider content
    /// returns to the user's position when the content shrinks.
    static func closedPlacement(
        record: NotchPlacementRecord?,
        mode: NotchDisplayMode,
        metrics: NotchSurfaceMetrics,
        area: NotchDisplayArea,
        physicalNotch: CGRect?
    ) -> NotchClosedPlacement? {
        guard let record, let center = record.center(in: area.size) else { return nil }
        var rest = dockRest(center: center, previous: nil, mode: mode, metrics: metrics, area: area)
        if area.dock == nil, record.restsOnDock == false, record.attachedEdge == area.dockEdge { rest = .beside }
        var edge = record.attachedEdge
        if edge == nil, mode == .notch {
            edge = nearestEdge(to: body(center: center, metrics: metrics), in: area.resting(rest, center: center).bounds)
        }
        let placement = placement(center: center, edge: edge, rest: rest, mode: mode, metrics: metrics, area: area)
        guard let physicalNotch, overlaps(placement.frame, physicalNotch) else { return placement }
        return avoiding(
            physicalNotch, placement: placement, edge: edge, metrics: metrics,
            bounds: area.resting(rest, center: center).bounds(for: placement.silhouette)
        )
    }

    private static func dockRest(
        center: CGPoint, previous: NotchDockRest?, mode: NotchDisplayMode, metrics: NotchSurfaceMetrics, area: NotchDisplayArea
    ) -> NotchDockRest? {
        guard let edge = area.dockEdge else { return nil }
        let silhouette = mode == .island ? NotchSilhouette.island : .notch(edge)
        return area.dockRest(
            center: center, length: edge.length(of: metrics.outerSize(for: silhouette)),
            dockLength: edge.length(of: metrics.onDock.outerSize(for: silhouette)),
            fuses: mode != .island, previous: previous
        )
    }

    /// Puts the pill as close to `center` as its edge and the Dock allow.
    private static func placement(
        center: CGPoint,
        edge: NotchEdge?,
        rest: NotchDockRest?,
        mode: NotchDisplayMode,
        metrics: NotchSurfaceMetrics,
        area: NotchDisplayArea
    ) -> NotchClosedPlacement {
        let isOnDockEdge = edge != nil && edge == area.dockEdge
        // Only a pill on the Dock's edge has to float above a short Dock. Others may go down to its line.
        let resting = area.resting(rest == .above && !isOnDockEdge ? .dock : rest, center: center)
        if rest == .above, isOnDockEdge, let dock = area.dock {
            let middle = CGPoint(
                x: dock.edge.isVertical ? center.x : dock.frame.midX, y: dock.edge.isVertical ? dock.frame.midY : center.y
            )
            return NotchClosedPlacement(
                frame: frame(center: middle, size: metrics.islandSize, edge: edge, in: resting.bounds),
                silhouette: .island, edge: edge, dockRest: rest
            )
        }
        let silhouette = NotchSilhouette.resolve(isAtOrigin: false, attachedEdge: edge, mode: mode)
        let metrics = isOnDockEdge && rest == .dock ? metrics.onDock : metrics
        let size = metrics.outerSize(for: silhouette)
        let bounds = resting.bounds(for: silhouette)
        var frame = frame(center: center, size: size, edge: edge, in: bounds)
        // Next to the Dock, and lower than its line, the pill must not slide over it.
        if rest == .beside, overlaps(frame, area.dockStrip) {
            frame = self.frame(center: center, size: size, edge: edge, in: resting.limited(bounds))
        }
        return NotchClosedPlacement(
            frame: frame,
            silhouette: silhouette,
            edge: edge,
            sideEar: metrics.verticalEar(for: silhouette),
            dockRest: isOnDockEdge ? rest : nil
        )
    }

    private static func avoiding(
        _ physicalNotch: CGRect,
        placement: NotchClosedPlacement,
        edge: NotchEdge?,
        metrics: NotchSurfaceMetrics,
        bounds: CGRect
    ) -> NotchClosedPlacement {
        var result = placement
        // A pill on the left or right edge keeps its edge, so it can only go below the hardware notch.
        if edge?.isVertical != true {
            let frame = placement.frame
            let candidates = [physicalNotch.minX - frame.width, physicalNotch.maxX]
                .filter { $0 >= bounds.minX && $0 + frame.width <= bounds.maxX }
            if let x = candidates.min(by: { abs($0 - frame.minX) < abs($1 - frame.minX) }) {
                result.frame.origin.x = x
                return result
            }
            // Below the hardware notch the pill no longer touches the top edge.
            if placement.silhouette == .notch(.top) {
                let size = metrics.islandSize
                result.silhouette = .island
                result.frame = CGRect(x: frame.midX - size.width / 2, y: frame.minY, width: size.width, height: size.height)
            }
            result.edge = nil
        }
        result.frame.origin.y = physicalNotch.maxY
        result.frame = clamp(result.frame, to: bounds)
        return result
    }

    private static func body(center: CGPoint, metrics: NotchSurfaceMetrics) -> CGRect {
        CGRect(
            x: center.x - metrics.islandSize.width / 2,
            y: center.y - metrics.islandSize.height / 2,
            width: metrics.islandSize.width,
            height: metrics.islandSize.height
        )
    }

    // MARK: Dragging

    /// - Parameters:
    ///   - center: where the pill's center would be without any snapping, from the pointer and grab point.
    ///   - origin: the placement at the origin, including the shape shown there.
    static func dragUpdate(
        center: CGPoint,
        previous: NotchDragAnchor,
        previousDockRest: NotchDockRest? = nil,
        mode: NotchDisplayMode,
        metrics: NotchSurfaceMetrics,
        area: NotchDisplayArea,
        origin: NotchClosedPlacement
    ) -> NotchDragUpdate {
        let offset = CGSize(width: abs(center.x - origin.frame.midX), height: abs(center.y - origin.frame.midY))
        let originLimit = previous == .origin ? originReleaseDistance : originAttachDistance
        if offset.width <= originLimit.width, offset.height <= originLimit.height {
            return NotchDragUpdate(placement: origin, anchor: .origin)
        }

        let rest = dockRest(center: center, previous: previousDockRest, mode: mode, metrics: metrics, area: area)
        let bounds = area.resting(rest == .above ? .dock : rest, center: center).bounds
        // The body keeps one size whatever the outline is, so a change of shape cannot undo the snap.
        let body = body(center: center, metrics: metrics)
        let edge: NotchEdge?
        if mode == .island {
            // No magnet, but remember the edge the pill was pushed against.
            edge = nearestEdge(to: body, in: bounds, within: 0)
        } else if case .edge(let current) = previous,
                  distance(from: body, to: current, in: bounds) <= edgeReleaseDistance
        {
            edge = current
        } else {
            edge = nearestEdge(to: body, in: bounds, within: edgeAttachDistance)
        }

        let placed = placement(center: center, edge: edge, rest: rest, mode: mode, metrics: metrics, area: area)
        var passedDockEnd = false
        if let previousDockRest, previousDockRest != rest {
            let before = placement(center: center, edge: edge, rest: previousDockRest, mode: mode, metrics: metrics, area: area)
            passedDockEnd = abs(before.frame.midX - placed.frame.midX) > 1 || abs(before.frame.midY - placed.frame.midY) > 1
        }
        return NotchDragUpdate(
            placement: placed, anchor: edge.map(NotchDragAnchor.edge) ?? .free, dockRest: rest, passedDockEnd: passedDockEnd
        )
    }

    /// Where a pill that floats in Notch mode would settle if it were released now.
    static func settledPlacement(
        _ update: NotchDragUpdate,
        mode: NotchDisplayMode,
        metrics: NotchSurfaceMetrics,
        area: NotchDisplayArea
    ) -> NotchClosedPlacement? {
        guard mode == .notch, update.anchor == .free else { return nil }
        let frame = update.placement.frame, center = CGPoint(x: frame.midX, y: frame.midY)
        let rest = update.dockRest
        let edge = nearestEdge(to: frame, in: area.resting(rest == .above ? .dock : rest, center: center).bounds)
        return placement(center: center, edge: edge, rest: rest, mode: mode, metrics: metrics, area: area)
    }

    /// The record to store when the pill is released, or `nil` to return it to the origin.
    static func releaseRecord(
        _ update: NotchDragUpdate,
        mode: NotchDisplayMode,
        metrics: NotchSurfaceMetrics,
        area: NotchDisplayArea,
        physicalNotch: CGRect?
    ) -> NotchPlacementRecord? {
        var frame = update.placement.frame
        if update.anchor == .origin { return nil }
        if let physicalNotch, overlaps(frame, physicalNotch) { return nil }
        var edge: NotchEdge?, rest = update.placement.dockRest
        if case .edge(let current) = update.anchor { edge = current }
        if let settled = settledPlacement(update, mode: mode, metrics: metrics, area: area) {
            // Settling can bring the pill to the hardware notch.
            edge = settled.edge
            rest = settled.dockRest
            frame = settled.frame
            if let physicalNotch, overlaps(frame, physicalNotch) { return nil }
        }
        var record = NotchPlacementRecord(frame: frame, attachedEdge: edge, displaySize: area.size)
        // Not when the Dock's ends are unknown: a pill put down then may be on the Dock or next to it.
        if area.dock != nil { record?.restsOnDock = rest.map { $0 != .beside } }
        return record
    }

    /// The place to show for a floating pill while it is dragged, or `nil` when releasing it now would
    /// not leave it on another edge.
    static func settlePreview(
        _ update: NotchDragUpdate,
        mode: NotchDisplayMode,
        metrics: NotchSurfaceMetrics,
        area: NotchDisplayArea,
        physicalNotch: CGRect?
    ) -> NotchClosedPlacement? {
        guard releaseRecord(update, mode: mode, metrics: metrics, area: area, physicalNotch: physicalNotch) != nil
        else { return nil }
        return settledPlacement(update, mode: mode, metrics: metrics, area: area)
    }

    // MARK: Opening

    /// Places the open card for a pill that is not at the origin.
    static func expansion(
        from closed: NotchClosedPlacement,
        cardMetrics: NotchSurfaceMetrics,
        area: NotchDisplayArea,
        physicalNotch: CGRect?
    ) -> NotchExpansion {
        let pillCenter = CGPoint(x: closed.frame.midX, y: closed.frame.midY)
        var silhouette = closed.silhouette
        // The outline without a flat side is the same on and off the Dock.
        let cardMetrics = closed.dockRest == .dock ? cardMetrics.onDock : cardMetrics
        var cardArea = area.resting(closed.dockRest == .dock ? .dock : nil, center: pillCenter)
        if let rest = closed.dockRest, let edge = area.dockEdge, rest != .dock || area.dock != nil {
            let resting = area.resting(rest, center: pillCenter)
            let size = cardMetrics.outerSize(for: .notch(edge))
            let room = resting.limit.map { $0.range.upperBound - $0.range.lowerBound } ?? 0
            if silhouette.edge != nil, rest != .above, edge.length(of: size) <= room {
                cardArea = resting
            } else if silhouette.edge != nil || rest == .above {
                // The card is longer than the Dock, or than the room next to it: it floats above the Dock.
                silhouette = .island
                cardArea = area.resting(.above, center: pillCenter)
            }
        }
        let bounds = cardArea.bounds(for: silhouette)
        let placed = expansion(
            silhouette: silhouette,
            pill: closed.bodyFrame,
            cardMetrics: cardMetrics,
            bounds: bounds
        )
        guard let physicalNotch, overlaps(placed.cardFrame.union(placed.accessoryFrame), physicalNotch) else {
            return placed
        }
        let below = CGRect(x: bounds.minX, y: physicalNotch.maxY, width: bounds.width, height: bounds.maxY - physicalNotch.maxY)
        if silhouette.edge?.isVertical == true {
            // On the left and right edges the card moves down along its edge and stays attached.
            return expansion(
                silhouette: silhouette,
                pill: closed.bodyFrame,
                cardMetrics: cardMetrics,
                bounds: below
            )
        }
        // The card drops below the hardware notch and, having left the edge, becomes a rounded card.
        let size = cardMetrics.islandSize
        let total = CGRect(
            x: closed.frame.midX - size.width / 2, y: below.minY,
            width: size.width, height: size.height + accessoryHeight
        )
        let fitted = clamp(total, to: below)
        return expansion(cardBody: CGRect(origin: fitted.origin, size: size), silhouette: .island, growth: .down, ear: 0)
    }

    private static func expansion(
        silhouette: NotchSilhouette,
        pill: CGRect,
        cardMetrics: NotchSurfaceMetrics,
        bounds: CGRect
    ) -> NotchExpansion {
        let size = cardMetrics.outerSize(for: silhouette)
        let ear = cardMetrics.verticalEar(for: silhouette)
        let bodyHeight = size.height - 2 * ear
        // On the side the card grows towards, the lyric strip and the ear share the same rows.
        let needed = bodyHeight + max(ear, accessoryHeight)

        let growth: NotchExpansion.Growth
        switch silhouette.edge {
        case .top:
            growth = .down
        case .bottom:
            growth = .up
        case .left, .right, nil:
            let fitsDown = bounds.maxY - pill.minY >= needed
            let fitsUp = pill.maxY - bounds.minY >= needed
            growth = fitsDown || !fitsUp ? .down : .up
        }

        let bodyTop = growth == .down ? pill.minY : pill.maxY - bodyHeight
        let above = growth == .up ? max(ear, accessoryHeight) : ear
        let below = growth == .down ? max(ear, accessoryHeight) : ear
        let total = clamp(
            CGRect(
                x: pill.midX - size.width / 2, y: bodyTop - above,
                width: size.width, height: above + bodyHeight + below
            ),
            to: bounds
        )
        var body = CGRect(x: total.minX, y: total.minY + above, width: size.width, height: bodyHeight)
        switch silhouette.edge {
        case .top: body.origin.y = bounds.minY
        case .bottom: body.origin.y = bounds.maxY - bodyHeight
        case .left: body.origin.x = bounds.minX
        case .right: body.origin.x = bounds.maxX - size.width
        case nil: break
        }
        return expansion(cardBody: body, silhouette: silhouette, growth: growth, ear: ear)
    }

    private static func expansion(
        cardBody body: CGRect,
        silhouette: NotchSilhouette,
        growth: NotchExpansion.Growth,
        ear: CGFloat
    ) -> NotchExpansion {
        NotchExpansion(
            cardFrame: body.insetBy(dx: 0, dy: -ear),
            silhouette: silhouette,
            growth: growth,
            accessoryFrame: CGRect(
                x: body.minX + accessoryHorizontalInset,
                y: growth == .down ? body.maxY : body.minY - accessoryHeight,
                width: max(0, body.width - 2 * accessoryHorizontalInset),
                height: accessoryHeight
            ),
            sideEar: ear
        )
    }

    // MARK: Complete layout

    /// The closed pill, its open card and the window around both, or `nil` at the origin.
    static func windowLayout(
        record: NotchPlacementRecord?,
        mode: NotchDisplayMode,
        closedMetrics: NotchSurfaceMetrics,
        cardMetrics: NotchSurfaceMetrics,
        area: NotchDisplayArea,
        physicalNotch: CGRect?,
        windowMargin: CGSize
    ) -> NotchWindowLayout? {
        guard let closed = closedPlacement(
            record: record, mode: mode, metrics: closedMetrics, area: area, physicalNotch: physicalNotch
        ) else { return nil }
        let open = expansion(
            from: closed, cardMetrics: cardMetrics,
            area: area, physicalNotch: physicalNotch
        )
        return NotchWindowLayout(
            closed: closed,
            open: open,
            windowFrame: windowFrame(pill: closed.frame, expansion: open, margin: windowMargin, displaySize: area.size),
            dockOverlap: closed.dockRest == .dock ? area.overlap(for: closed.silhouette) : 0
        )
    }

    // MARK: Pointer and window regions

    /// The pointer counts as inside over the pill, the card and any gap between them.
    static func isInsideHoverRegion(_ point: CGPoint, pill: CGRect, card: CGRect) -> Bool {
        if pill.contains(point) || card.contains(point) { return true }
        let minX = max(pill.minX, card.minX), maxX = min(pill.maxX, card.maxX)
        let top = min(pill.maxY, card.maxY), bottom = max(pill.minY, card.minY)
        return point.x >= minX && point.x <= maxX && point.y >= top && point.y <= bottom
    }

    /// Where a file drag opens the notch. At the origin this is the area of the open card. Elsewhere it is the
    /// pill and a margin around it, which leaves out the Dock: its icons take files as well.
    /// - Parameter isBelowDock: the pill's window is below the Dock's. Nothing around the pill counts then.
    static func dropRegion(
        closed: NotchClosedPlacement?, area: NotchDisplayArea, openSize: CGSize, isBelowDock: Bool = false
    ) -> CGRect {
        guard let closed else { return originFrame(displaySize: area.size, surfaceSize: openSize) }
        let pill = closed.frame
        // Next to a Dock whose ends are not known, any margin could reach into it.
        if isBelowDock || (closed.dockRest == .beside && area.dock == nil) { return pill }
        let region = pill.insetBy(dx: -dropRegionPadding, dy: -dropRegionPadding)
            .intersection(CGRect(origin: .zero, size: area.size))
        guard let dock = area.dockRect, region.intersects(dock) else { return region }
        // The side of the Dock that most of the pill is on.
        let sides = [
            CGRect(x: region.minX, y: region.minY, width: region.width, height: max(0, dock.minY - region.minY)),
            CGRect(x: region.minX, y: region.minY, width: max(0, dock.minX - region.minX), height: region.height),
            CGRect(x: dock.maxX, y: region.minY, width: max(0, region.maxX - dock.maxX), height: region.height),
            CGRect(x: region.minX, y: dock.maxY, width: region.width, height: max(0, region.maxY - dock.maxY)),
        ]
        func share(_ side: CGRect) -> CGFloat {
            let common = side.intersection(pill)
            return common.isNull ? 0 : common.width * common.height
        }
        return sides.max { share($0) < share($1) } ?? region
    }

    /// One window frame for the closed and open states, so the window stays still while the card opens.
    static func windowFrame(
        pill: CGRect,
        expansion: NotchExpansion,
        margin: CGSize,
        displaySize: CGSize
    ) -> CGRect {
        pill.union(expansion.cardFrame).union(expansion.accessoryFrame)
            .insetBy(dx: -margin.width, dy: -margin.height)
            .intersection(CGRect(origin: .zero, size: displaySize))
    }

    /// While dragging the window follows the pill and may leave the display. The pill stays centered in
    /// it, so the largest part of the window is always on the pill's own display.
    static func dragWindowFrame(pill: CGRect, windowSize: CGSize) -> CGRect {
        CGRect(
            x: pill.midX - windowSize.width / 2, y: pill.midY - windowSize.height / 2,
            width: windowSize.width, height: windowSize.height
        )
    }

    /// How much of a band of `reach` points around the pill lies outside the display. The window does not
    /// cut that off while dragging, and it would show on the next display.
    static func overhang(around pill: CGRect, reach: CGFloat, displaySize: CGSize) -> NotchEdgeInsets {
        func beyond(_ distance: CGFloat) -> CGFloat { min(reach, max(0, reach - distance)) }
        return NotchEdgeInsets(
            top: beyond(pill.minY), bottom: beyond(displaySize.height - pill.maxY),
            left: beyond(pill.minX), right: beyond(displaySize.width - pill.maxX)
        )
    }

    /// The layout while the pill follows the pointer.
    static func dragLayout(
        _ placement: NotchClosedPlacement,
        cardMetrics: NotchSurfaceMetrics,
        area: NotchDisplayArea,
        physicalNotch: CGRect?,
        windowSize: CGSize
    ) -> NotchWindowLayout {
        NotchWindowLayout(
            closed: placement,
            open: expansion(
                from: placement, cardMetrics: cardMetrics,
                area: area, physicalNotch: physicalNotch
            ),
            windowFrame: dragWindowFrame(pill: placement.frame, windowSize: windowSize),
            dockOverlap: placement.dockRest == .dock ? area.overlap(for: placement.silhouette) : 0
        )
    }

    /// A hint next to the pill, on the side the card opens towards unless only the other side has room.
    static func hintFrame(
        pill: CGRect,
        size: CGSize,
        growth: NotchExpansion.Growth,
        displaySize: CGSize,
        gap: CGFloat = 8
    ) -> CGRect {
        let below = pill.maxY + gap, above = pill.minY - gap - size.height
        let fitsBelow = below + size.height <= displaySize.height, fitsAbove = above >= 0
        let goesBelow = growth == .down ? fitsBelow || !fitsAbove : !fitsAbove && fitsBelow
        return clamp(
            CGRect(x: pill.midX - size.width / 2, y: goesBelow ? below : above, width: size.width, height: size.height),
            to: CGRect(origin: .zero, size: displaySize)
        )
    }

    // MARK: Outline orientation

    /// The size to lay out a "flat side up" outline in before `edgeTransform` moves it to `edge`.
    static func canonicalSize(for size: CGSize, edge: NotchEdge) -> CGSize {
        edge.isVertical ? CGSize(width: size.height, height: size.width) : size
    }

    /// Maps an outline drawn with its flat side up, in a rect of `canonicalSize` at zero, into `rect`.
    static func edgeTransform(for edge: NotchEdge, in rect: CGRect) -> CGAffineTransform {
        switch edge {
        case .top: return CGAffineTransform(translationX: rect.minX, y: rect.minY)
        case .bottom: return CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: rect.minX, ty: rect.maxY)
        case .left: return CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: rect.minX, ty: rect.minY)
        case .right: return CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: rect.maxX, ty: rect.minY)
        }
    }
}
