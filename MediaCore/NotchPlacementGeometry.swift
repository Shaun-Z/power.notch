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
    /// Between the Dock and an outline that does not fit on it.
    static let dockGap: CGFloat = 6
    /// Between the Dock's ends and a pill next to it.
    static let dockSideGap: CGFloat = 8

    var size: CGSize
    var insets = NotchEdgeInsets()
    /// How far the flat side of a notch goes past an inset edge.
    var flatSideOverlap: CGFloat = 0
    /// The part of the Dock's line a flat side may lie on. Without it nothing lies on the Dock.
    var dockSpan: DockSpan?
    /// The middle of the Dock along its edge.
    var dockCenter: CGFloat?

    init(size: CGSize, insets: NotchEdgeInsets = .init(), flatSideOverlap: CGFloat = 0, dockSpan: DockSpan? = nil) {
        self.size = size
        self.insets = insets
        self.flatSideOverlap = flatSideOverlap
        self.dockSpan = dockSpan
    }

    /// Finds the Dock from the part of the display that the system leaves to windows, in display-local
    /// coordinates. The top edge always counts as the display's own: the notch may cover the menu bar.
    /// - Parameters:
    ///   - dockHides: the Dock hides by itself. Then every edge is the display's own, whatever the system
    ///     reports: its numbers may not follow a Dock that the pointer brings out or sends away.
    ///   - dockEnds: where the Dock ends along its edge, if that is known.
    ///   - tiles: tell how long the Dock is at least when its ends are not known.
    init(
        size: CGSize, visibleFrame: CGRect, dockHides: Bool = false,
        dockEnds: ClosedRange<CGFloat>? = nil, tiles: DockTiles? = nil
    ) {
        self.init(size: size, flatSideOverlap: Self.dockOverlap)
        if dockHides { return }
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
        // At the sides the Dock has the part below the menu bar for itself.
        let center = edge.isVertical ? (visibleFrame.minY + size.height) / 2 : size.width / 2
        dockCenter = center
        dockSpan = dockEnds.flatMap { DockSpan(dock: $0, thickness: thickness) } ?? tiles.flatMap {
            DockSpan(minimumLength: $0.minimumLength(thickness: thickness), center: center, thickness: thickness)
        }
    }

    /// The edge the Dock is on.
    var dockEdge: NotchEdge? { [.bottom, .left, .right].first { insets[$0] > 0 } }

    /// The part of the display along `edge`, all of it unless `range` is given.
    func strip(on edge: NotchEdge, depth: CGFloat, range: ClosedRange<CGFloat>? = nil) -> CGRect {
        let strip = switch edge {
        case .left: CGRect(x: 0, y: 0, width: depth, height: size.height)
        case .right: CGRect(x: size.width - depth, y: 0, width: depth, height: size.height)
        case .top: CGRect(x: 0, y: 0, width: size.width, height: depth)
        case .bottom: CGRect(x: 0, y: size.height - depth, width: size.width, height: depth)
        }
        return range.map { strip.limited(to: $0, along: edge) } ?? strip
    }

    /// The display next to the Dock, down to its own edge. Known only with the Dock's ends.
    /// - Parameter length: what has to fit there along the edge.
    func besideDock(length: CGFloat) -> [CGRect] {
        guard let edge = dockEdge, let dock = dockSpan?.dock else { return [] }
        let gaps: [(start: CGFloat, end: CGFloat)] = [
            (0, dock.lowerBound - Self.dockSideGap), (dock.upperBound + Self.dockSideGap, edge.length(of: size)),
        ]
        let display = CGRect(origin: .zero, size: size), needed = max(length, 0)
        return gaps
            .filter { $0.end > $0.start && $0.end - $0.start >= needed }
            .map { display.limited(to: $0.start...$0.end, along: edge) }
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
        var rect = bounds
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

extension CGRect {
    /// The part of the rect in `range`, which runs along `edge`.
    func limited(to range: ClosedRange<CGFloat>, along edge: NotchEdge) -> CGRect {
        let length = range.upperBound - range.lowerBound
        return intersection(edge.isVertical
            ? CGRect(x: minX, y: range.lowerBound, width: width, height: length)
            : CGRect(x: range.lowerBound, y: minY, width: length, height: height))
    }

    /// The same rect with its center at `position` along `edge`.
    func centered(at position: CGFloat, along edge: NotchEdge) -> CGRect {
        edge.isVertical ? offsetBy(dx: 0, dy: position - midY) : offsetBy(dx: position - midX, dy: 0)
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
    /// Set when the pill was at the display's own edge, not on the Dock. Next to a Dock it can go there again.
    var isAtDisplayEdge: Bool?

    init(x: Double, y: Double, attachedEdge: NotchEdge?, isAtDisplayEdge: Bool? = nil) {
        self.x = x
        self.y = y
        self.attachedEdge = attachedEdge
        self.isAtDisplayEdge = isAtDisplayEdge
    }

    init?(frame: CGRect, attachedEdge: NotchEdge?, isAtDisplayEdge: Bool? = nil, displaySize: CGSize) {
        guard displaySize.width > 0, displaySize.height > 0 else { return nil }
        let x = Double(frame.midX / displaySize.width)
        let y = Double(frame.midY / displaySize.height)
        guard x.isFinite, y.isFinite else { return nil }
        self.init(
            x: min(1, max(0, x)), y: min(1, max(0, y)), attachedEdge: attachedEdge, isAtDisplayEdge: isAtDisplayEdge
        )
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

/// How a surface relates to the Dock.
enum NotchDockRelation: Equatable, Sendable {
    /// It has nothing to do with the Dock.
    case none
    /// Its flat side lies on the Dock's line.
    case onDock
    /// It is too long for the Dock, or the Dock's length is not known: an island a little off the Dock's line.
    case offDock
    /// At the display's own edge, next to the Dock.
    case besideDock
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
    var dockRelation = NotchDockRelation.none

    var isOnDock: Bool { dockRelation == .onDock }

    /// The outline without those ears, where the content is.
    var bodyFrame: CGRect { frame.insetBy(dx: 0, dy: sideEar) }
}

/// What a drag currently holds on to.
enum NotchDragAnchor: Equatable, Sendable {
    case origin
    /// On the edge the Dock is on, this is the Dock.
    case edge(NotchEdge)
    /// The display's own edge, next to the Dock.
    case besideDock(NotchEdge)
    case free

    var edge: NotchEdge? {
        switch self {
        case .edge(let edge), .besideDock(let edge): edge
        case .origin, .free: nil
        }
    }
}

struct NotchDragUpdate: Equatable, Sendable {
    var placement: NotchClosedPlacement
    var anchor: NotchDragAnchor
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
    /// The card's frame with the gap between it and the Dock. The pointer does not leave the card there.
    var hoverFrame: CGRect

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
        layout.dockOverlap = target.isOnDock ? NotchDisplayArea.dockOverlap : 0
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

/// What a closed pill does when the place it belongs in may have changed.
enum NotchPlaceChange: Equatable, Sendable {
    /// Nothing until it has disappeared in full screen.
    case wait
    /// It is out of sight, so it goes there at once, even in the middle of a glide.
    case jump
    /// The glide on its way looks up the place once more when it ends.
    case leaveToGlide
    /// It follows the pointer and tries the new edges.
    case drag
    case glide

    static func reaction(isDisappearing: Bool, isHidden: Bool, isGliding: Bool, isDragging: Bool) -> NotchPlaceChange {
        if isDisappearing { return .wait }
        if isDragging { return .drag }
        if isHidden { return .jump }
        return isGliding ? .leaveToGlide : .glide
    }
}

enum NotchPlacementGeometry {
    static let edgeAttachDistance: CGFloat = 12
    static let edgeReleaseDistance: CGFloat = 20
    /// How far along its edge a pill may have to move to fit on the Dock, or next to it.
    static let dockAttachShift: CGFloat = 12
    static let dockReleaseShift: CGFloat = 24
    /// A pill that was too long for the Dock has to be this much shorter than it to go back.
    static let dockRefitMargin: CGFloat = 8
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
    /// - Parameter wasOffDock: the pill is too long for the Dock right now.
    static func closedPlacement(
        record: NotchPlacementRecord?,
        mode: NotchDisplayMode,
        metrics: NotchSurfaceMetrics,
        area: NotchDisplayArea,
        physicalNotch: CGRect?,
        wasOffDock: Bool = false
    ) -> NotchClosedPlacement? {
        guard let record, let center = record.center(in: area.size) else { return nil }
        var edge = record.attachedEdge, prefersDisplayEdge = record.isAtDisplayEdge == true
        if edge == nil, mode == .notch {
            edge = nearestEdge(to: body(center: center, metrics: metrics), in: area.bounds)
            prefersDisplayEdge = true
        }
        let placement = placement(
            center: center, edge: edge, mode: mode, metrics: metrics, area: area,
            prefersDisplayEdge: prefersDisplayEdge, wasOffDock: wasOffDock
        )
        guard let physicalNotch, overlaps(placement.frame, physicalNotch) else { return placement }
        return avoiding(
            physicalNotch, placement: placement, edge: edge, metrics: metrics,
            bounds: area.bounds(for: placement.silhouette)
        )
    }

    /// Puts the pill as close to `center` as its edge and the Dock allow.
    /// - Parameter prefersDisplayEdge: next to the Dock the pill goes to the display's own edge if there is room.
    private static func placement(
        center: CGPoint,
        edge: NotchEdge?,
        mode: NotchDisplayMode,
        metrics: NotchSurfaceMetrics,
        area: NotchDisplayArea,
        prefersDisplayEdge: Bool = false,
        wasOffDock: Bool = false
    ) -> NotchClosedPlacement {
        guard mode != .island, let edge, edge == area.dockEdge else {
            let silhouette = NotchSilhouette.resolve(isAtOrigin: false, attachedEdge: edge, mode: mode)
            let size = metrics.outerSize(for: silhouette)
            return NotchClosedPlacement(
                frame: edge == nil && mode != .island
                    ? floatingFrame(center: center, size: size, area: area)
                    : frame(center: center, size: size, edge: edge, in: area.bounds),
                silhouette: silhouette,
                edge: edge,
                sideEar: metrics.verticalEar(for: silhouette)
            )
        }
        if prefersDisplayEdge, let place = besideDock(center: center, edge: edge, metrics: metrics, area: area),
           place.isOverRoom
        {
            return place.placement
        }
        return onDock(center: center, edge: edge, metrics: metrics, area: area, wasOffDock: wasOffDock)
    }

    /// An island that is not attached stays off the Dock. It may go next to it, down to the display's edge.
    private static func floatingFrame(center: CGPoint, size: CGSize, area: NotchDisplayArea) -> CGRect {
        let length = area.dockEdge?.length(of: size) ?? 0
        func shift(_ frame: CGRect) -> CGFloat { hypot(frame.midX - center.x, frame.midY - center.y) }
        return ([area.bounds] + area.besideDock(length: length))
            .map { frame(center: center, size: size, edge: nil, in: $0) }
            .min { shift($0) < shift($1) } ?? frame(center: center, size: size, edge: nil, in: area.bounds)
    }

    // MARK: On the Dock and next to it

    private static func position(of point: CGPoint, along edge: NotchEdge) -> CGFloat {
        edge.isVertical ? point.y : point.x
    }

    private static func fits(_ size: CGSize, on edge: NotchEdge, area: NotchDisplayArea, margin: CGFloat = 0) -> Bool {
        guard let span = area.dockSpan else { return false }
        return edge.length(of: size) + margin <= span.length + 0.01
    }

    /// Where a flat side lies on the Dock.
    private static func dockRegion(_ edge: NotchEdge, area: NotchDisplayArea) -> CGRect {
        let bounds = area.bounds(for: .notch(edge))
        return area.dockSpan.map { bounds.limited(to: $0.straight, along: edge) } ?? bounds
    }

    /// Where outlines stay that do not touch the Dock.
    private static func regionOffDock(_ edge: NotchEdge, area: NotchDisplayArea) -> CGRect {
        let bounds = area.bounds, gap = NotchDisplayArea.dockGap
        return CGRect(
            x: bounds.minX + (edge == .left ? gap : 0), y: bounds.minY,
            width: bounds.width - (edge.isVertical ? gap : 0), height: bounds.height - (edge == .bottom ? gap : 0)
        )
    }

    /// The pill on the Dock, or a little off it when it is too long.
    private static func onDock(
        center: CGPoint, edge: NotchEdge, metrics: NotchSurfaceMetrics, area: NotchDisplayArea, wasOffDock: Bool = false
    ) -> NotchClosedPlacement {
        let onDock = metrics.onDock, silhouette = NotchSilhouette.notch(edge)
        let size = onDock.outerSize(for: silhouette)
        if fits(size, on: edge, area: area, margin: wasOffDock ? dockRefitMargin : 0) {
            return NotchClosedPlacement(
                frame: frame(center: center, size: size, edge: edge, in: dockRegion(edge, area: area)),
                silhouette: silhouette, edge: edge, sideEar: onDock.verticalEar(for: silhouette), dockRelation: .onDock
            )
        }
        var center = center
        if let middle = area.dockSpan?.center {
            if edge.isVertical { center.y = middle } else { center.x = middle }
        }
        return NotchClosedPlacement(
            frame: frame(center: center, size: metrics.islandSize, edge: edge, in: regionOffDock(edge, area: area)),
            silhouette: .island, edge: edge, dockRelation: .offDock
        )
    }

    /// The pill at the display's own edge next to the Dock, on the side that is closer. `nil` without room.
    /// - Returns: `isOverRoom` tells whether `center` is beside the Dock itself.
    private static func besideDock(
        center: CGPoint, edge: NotchEdge, metrics: NotchSurfaceMetrics, area: NotchDisplayArea
    ) -> (placement: NotchClosedPlacement, isOverRoom: Bool)? {
        guard edge == area.dockEdge, let dock = area.dockSpan?.dock else { return nil }
        let silhouette = NotchSilhouette.notch(edge), size = metrics.outerSize(for: silhouette)
        let position = position(of: center, along: edge)
        let isPastDock = position < dock.lowerBound || position > dock.upperBound
        let places = area.besideDock(length: edge.length(of: size)).map { room in
            let frame = frame(center: center, size: size, edge: edge, in: room)
            return (frame: frame, shift: shift(from: center, to: frame, along: edge))
        }
        guard let nearest = places.min(by: { $0.shift < $1.shift }) else { return nil }
        let middle = (dock.lowerBound + dock.upperBound) / 2
        let place = NotchClosedPlacement(
            frame: nearest.frame, silhouette: silhouette, edge: edge,
            sideEar: metrics.verticalEar(for: silhouette), dockRelation: .besideDock
        )
        let shown = self.position(of: CGPoint(x: nearest.frame.midX, y: nearest.frame.midY), along: edge)
        return (place, isPastDock && (shown < middle) == (position < middle))
    }

    /// How far a pill has to move along `edge` from `center`.
    private static func shift(from center: CGPoint, to frame: CGRect, along edge: NotchEdge) -> CGFloat {
        abs(position(of: center, along: edge) - (edge.isVertical ? frame.midY : frame.midX))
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

        // The body keeps one size whatever the outline is, so a change of shape cannot undo the snap.
        let body = body(center: center, metrics: metrics)
        if mode == .island {
            // No magnet, but remember the edge the pill was pushed against.
            let edge = nearestEdge(to: body, in: area.bounds, within: 0)
            return NotchDragUpdate(
                placement: placement(center: center, edge: edge, mode: mode, metrics: metrics, area: area),
                anchor: edge.map(NotchDragAnchor.edge) ?? .free
            )
        }

        func placed(at anchor: NotchDragAnchor) -> NotchClosedPlacement? {
            if case .besideDock(let edge) = anchor {
                return besideDock(center: center, edge: edge, metrics: metrics, area: area)?.placement
            }
            return placement(center: center, edge: anchor.edge, mode: mode, metrics: metrics, area: area)
        }
        /// How far the body is from the edge, or `nil` when it would have to move too far along it.
        func distance(to anchor: NotchDragAnchor, shiftLimit: CGFloat) -> CGFloat? {
            guard let edge = anchor.edge, let place = placed(at: anchor) else { return nil }
            var bounds = area.bounds
            if case .besideDock = anchor { bounds = CGRect(origin: .zero, size: area.size) }
            if edge == area.dockEdge, area.dockSpan != nil,
               shift(from: center, to: place.frame, along: edge) > shiftLimit { return nil }
            return self.distance(from: body, to: edge, in: bounds)
        }

        var anchor = previous
        // The Dock may have moved to another edge meanwhile.
        if case .besideDock(let edge) = previous, edge != area.dockEdge { anchor = .edge(edge) }
        if let current = distance(to: anchor, shiftLimit: dockReleaseShift), current <= edgeReleaseDistance,
           let placement = placed(at: anchor)
        {
            return NotchDragUpdate(placement: placement, anchor: anchor)
        }
        anchor = .free
        var nearest = CGFloat.infinity
        for edge in NotchEdge.allCases {
            for candidate in [NotchDragAnchor.edge(edge)] + (edge == area.dockEdge ? [.besideDock(edge)] : []) {
                guard let candidateDistance = distance(to: candidate, shiftLimit: dockAttachShift),
                      candidateDistance <= edgeAttachDistance, candidateDistance < nearest
                else { continue }
                nearest = candidateDistance
                anchor = candidate
            }
        }
        return NotchDragUpdate(
            placement: placed(at: anchor)
                ?? placement(center: center, edge: nil, mode: mode, metrics: metrics, area: area),
            anchor: anchor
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
        let edge = nearestEdge(to: frame, in: area.bounds)
        return placement(
            center: center, edge: edge, mode: mode, metrics: metrics, area: area, prefersDisplayEdge: true
        )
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
        var edge = update.anchor.edge, relation = update.placement.dockRelation
        if let settled = settledPlacement(update, mode: mode, metrics: metrics, area: area) {
            // Settling can bring the pill to the hardware notch.
            edge = settled.edge
            frame = settled.frame
            relation = settled.dockRelation
            if let physicalNotch, overlaps(frame, physicalNotch) { return nil }
        }
        // The top edge never has a Dock.
        let isAtDisplayEdge = edge != nil && edge != .top && (edge != area.dockEdge || relation == .besideDock)
        return NotchPlacementRecord(
            frame: frame, attachedEdge: edge, isAtDisplayEdge: isAtDisplayEdge ? true : nil, displaySize: area.size
        )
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
        if let edge = closed.edge, closed.dockRelation != .none {
            return expansion(from: closed, on: edge, cardMetrics: cardMetrics, area: area)
        }
        let silhouette = closed.silhouette
        let bounds = area.bounds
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

    /// Places the card of a pill at the edge the Dock is on. The hardware notch is never near.
    private static func expansion(
        from closed: NotchClosedPlacement, on edge: NotchEdge, cardMetrics: NotchSurfaceMetrics, area: NotchDisplayArea
    ) -> NotchExpansion {
        let silhouette = NotchSilhouette.notch(edge), pill = closed.bodyFrame
        if closed.dockRelation == .onDock, fits(cardMetrics.onDock.outerSize(for: silhouette), on: edge, area: area) {
            return expansion(
                silhouette: silhouette, pill: pill, cardMetrics: cardMetrics.onDock,
                bounds: dockRegion(edge, area: area)
            )
        }
        if closed.dockRelation == .besideDock {
            let length = edge.length(of: cardMetrics.outerSize(for: silhouette))
            if let room = area.besideDock(length: length).first(where: {
                $0.contains(CGPoint(x: closed.frame.midX, y: closed.frame.midY))
            }) {
                return expansion(silhouette: silhouette, pill: pill, cardMetrics: cardMetrics, bounds: room)
            }
        }
        // No room for a flat side: a rounded card a little off the Dock, in the middle of a short one.
        let region = regionOffDock(edge, area: area)
        var start = pill
        if closed.dockRelation != .besideDock, let middle = area.dockSpan?.center {
            start = start.centered(at: middle, along: edge)
            // At the sides the card opens downwards from the pill's top.
            if edge.isVertical { start.origin.y = middle - cardMetrics.islandSize.height / 2 }
        }
        var card = expansion(silhouette: .island, pill: start, cardMetrics: cardMetrics, bounds: region)
        // Its long side is next to the Dock whatever the pill's height is.
        let gap = NotchDisplayArea.dockGap
        switch edge {
        case .left: card.hoverFrame = card.cardFrame.union(card.cardFrame.offsetBy(dx: -gap, dy: 0))
        case .right: card.hoverFrame = card.cardFrame.union(card.cardFrame.offsetBy(dx: gap, dy: 0))
        case .top, .bottom: card.hoverFrame = card.cardFrame.union(card.cardFrame.offsetBy(dx: 0, dy: gap))
        }
        return card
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
            sideEar: ear,
            hoverFrame: body.insetBy(dx: 0, dy: -ear)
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
        windowMargin: CGSize,
        wasOffDock: Bool = false
    ) -> NotchWindowLayout? {
        guard let closed = closedPlacement(
            record: record, mode: mode, metrics: closedMetrics, area: area, physicalNotch: physicalNotch,
            wasOffDock: wasOffDock
        ) else { return nil }
        let open = expansion(
            from: closed, cardMetrics: cardMetrics,
            area: area, physicalNotch: physicalNotch
        )
        return NotchWindowLayout(
            closed: closed,
            open: open,
            windowFrame: windowFrame(pill: closed.frame, expansion: open, margin: windowMargin, displaySize: area.size),
            dockOverlap: closed.isOnDock ? area.flatSideOverlap : 0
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
        if isBelowDock { return pill }
        // Next to the Dock the pill can be lower than the Dock's line.
        let room = area.besideDock(length: 0).first {
            !area.bounds.contains(pill) && $0.insetBy(dx: -1, dy: -1).contains(pill)
        }
        return pill.insetBy(dx: -dropRegionPadding, dy: -dropRegionPadding).intersection(room ?? area.bounds)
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
            dockOverlap: placement.isOnDock ? area.flatSideOverlap : 0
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
