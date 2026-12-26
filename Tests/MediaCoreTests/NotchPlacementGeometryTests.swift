import CoreGraphics
import Foundation
import Testing
@testable import MediaCore

// Display-local coordinates: top-left origin, y down.

private typealias Geometry = NotchPlacementGeometry

private let external = CGSize(width: 1920, height: 1080)
private let builtIn = CGSize(width: 1512, height: 982)
private let builtInNotch = CGRect(x: 1512 / 2 - 92.5, y: 0, width: 185, height: 32)
private let pillMetrics = NotchSurfaceMetrics(
    islandSize: CGSize(width: 260, height: 30), notchSize: CGSize(width: 272, height: 30), sideEar: 6
)
private let cardMetrics = NotchSurfaceMetrics(
    islandSize: CGSize(width: 640, height: 226), notchSize: CGSize(width: 684, height: 226), sideEar: 22
)

private func rect(center: CGPoint, _ size: CGSize) -> CGRect {
    CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
}

private func contains(_ outer: CGRect, _ inner: CGRect) -> Bool {
    outer.insetBy(dx: -0.01, dy: -0.01).contains(inner)
}

private func area(_ size: CGSize = external, insets: NotchEdgeInsets = .init()) -> NotchDisplayArea {
    NotchDisplayArea(size: size, insets: insets)
}

private func origin(_ size: CGSize = external, mode: NotchDisplayMode = .auto) -> NotchClosedPlacement {
    let silhouette = NotchSilhouette.resolve(isAtOrigin: true, attachedEdge: nil, mode: mode)
    return .init(
        frame: Geometry.originFrame(displaySize: size, surfaceSize: pillMetrics.outerSize(for: silhouette)),
        silhouette: silhouette
    )
}

private func drag(
    _ x: CGFloat, _ y: CGFloat, from previous: NotchDragAnchor = .free, mode: NotchDisplayMode = .auto,
    insets: NotchEdgeInsets = .init()
) -> NotchDragUpdate {
    Geometry.dragUpdate(
        center: CGPoint(x: x, y: y), previous: previous, mode: mode, metrics: pillMetrics,
        area: area(insets: insets), origin: origin(mode: mode)
    )
}

/// The body center whose distance to `edge` is `distance`, away from every other edge.
private func center(_ distance: CGFloat, from edge: NotchEdge) -> CGPoint {
    switch edge {
    case .top: return CGPoint(x: 400, y: distance + 15)
    case .bottom: return CGPoint(x: 400, y: external.height - distance - 15)
    case .left: return CGPoint(x: distance + 130, y: 500)
    case .right: return CGPoint(x: external.width - distance - 130, y: 500)
    }
}

// MARK: Shape and mode

@Test func silhouetteCoversEveryCombination() {
    for edge in [nil] + NotchEdge.allCases.map(Optional.some) {
        let notch: NotchSilhouette = edge.map(NotchSilhouette.notch) ?? .island
        #expect(NotchSilhouette.resolve(isAtOrigin: true, attachedEdge: edge, mode: .auto) == .notch(.top))
        #expect(NotchSilhouette.resolve(isAtOrigin: true, attachedEdge: edge, mode: .notch) == .notch(.top))
        #expect(NotchSilhouette.resolve(isAtOrigin: true, attachedEdge: edge, mode: .island) == .island)
        #expect(NotchSilhouette.resolve(isAtOrigin: false, attachedEdge: edge, mode: .auto) == notch)
        #expect(NotchSilhouette.resolve(isAtOrigin: false, attachedEdge: edge, mode: .notch) == notch)
        #expect(NotchSilhouette.resolve(isAtOrigin: false, attachedEdge: edge, mode: .island) == .island)
    }
}

private func legacy(_ override: Bool?, _ all: Bool?, tuned: Bool, physical: Bool) -> NotchDisplayMode.LegacyShape {
    .init(override: override, defaultValue: all, hasIslandTuning: tuned, hasPhysicalNotch: physical)
}

@Test func modeIsInferredFromEarlierShapeKeys() {
    // Columns: this display's stored value, the "All ..." value, tuned, hardware notch, result.
    let rows: [(Bool?, Bool?, Bool, Bool, NotchDisplayMode)] = [
        (nil, true, false, true, .island), (nil, false, true, false, .notch),
        (false, true, true, false, .notch), (true, false, false, true, .island),
        (true, nil, false, true, .island), (false, nil, false, false, .notch), (false, nil, true, false, .notch),
        (nil, nil, true, false, .island), (true, nil, true, false, .island),
        (true, nil, false, false, .island),
        (false, nil, false, true, .auto), (false, nil, true, true, .auto),
        (nil, nil, false, false, .auto), (nil, nil, false, true, .auto), (nil, nil, true, true, .auto),
    ]
    for (stored, all, tuned, physical, expected) in rows {
        let shape = legacy(stored, all, tuned: tuned, physical: physical)
        #expect(shape.inferredMode == expected, "\(shape)")
    }
}

@Test func upgradingKeepsEveryExplicitShapeAndNewKeysWin() {
    for physical in [false, true] {
        for stored in [nil, false, true] as [Bool?] {
            for all in [nil, false, true] as [Bool?] {
                for tuned in [false, true] {
                    let shape = legacy(stored, all, tuned: tuned, physical: physical)
                    // The rule of earlier versions (`resolvedDynamicIslandMode`).
                    let wasIsland = stored ?? all ?? !physical
                    switch shape.inferredMode {
                    case .island: #expect(wasIsland)
                    case .notch: #expect(!wasIsland)
                    // Auto shows a notch at the origin, so only an untouched display may change shape.
                    case .auto: #expect(!wasIsland || (stored == nil && all == nil && !tuned && !physical))
                    }
                    for mode in NotchDisplayMode.allCases {
                        #expect(NotchDisplayMode.resolve(override: mode, defaultMode: .auto, legacy: shape) == mode)
                        #expect(NotchDisplayMode.resolve(override: nil, defaultMode: mode, legacy: shape) == mode)
                    }
                    #expect(NotchDisplayMode.resolve(override: nil, defaultMode: nil, legacy: shape) == shape.inferredMode)
                }
            }
        }
    }
}

// MARK: Dock

private func dockArea(_ size: CGSize = external, bottom: CGFloat = 0, left: CGFloat = 0, right: CGFloat = 0) -> NotchDisplayArea {
    NotchDisplayArea(size: size, visibleFrame: CGRect(
        x: left, y: 30, width: size.width - left - right, height: size.height - 30 - bottom
    ))
}

@Test func theDockLineComesFromTheVisibleFrame() {
    #expect(dockArea(bottom: 80).insets == .init(bottom: 80))
    #expect(dockArea(left: 70).insets == .init(left: 70))
    #expect(dockArea(right: 70).insets == .init(right: 70))
    // The menu bar does not count, and neither does what a hidden Dock leaves behind.
    #expect(dockArea().insets == .init())
    #expect(dockArea(bottom: 15.9).insets == .init())
    #expect(dockArea(bottom: 16).insets == .init(bottom: 16))
    #expect(dockArea(bottom: 4, left: 70).insets == .init(left: 70))
    // Unusable values fall back to the display's own edges.
    for frame in [
        CGRect.zero, .null, .infinite, CGRect(x: CGFloat.nan, y: 0, width: 10, height: 10),
        CGRect(x: 0, y: 0, width: 1920, height: CGFloat.nan),
        // Not on this display.
        CGRect(x: 80, y: 0, width: 2000, height: 1080), CGRect(x: 0, y: -100, width: 1920, height: 1080),
    ] {
        #expect(NotchDisplayArea(size: external, visibleFrame: frame).insets == .init())
    }
}

@Test func onlyAFlatSideReachesOverTheDock() throws {
    for (edge, area) in [
        (NotchEdge.bottom, dockArea(bottom: 80)), (.left, dockArea(left: 80)), (.right, dockArea(right: 80)),
    ] {
        let line = area.bounds
        func beyondLine(_ frame: CGRect) -> CGFloat {
            switch edge {
            case .left: return line.minX - frame.minX
            case .right: return frame.maxX - line.maxX
            default: return frame.maxY - line.maxY
            }
        }
        for (mode, overlap) in [(NotchDisplayMode.auto, CGFloat(3)), (.notch, 3), (.island, 0)] {
            let layout = try #require(Geometry.windowLayout(
                record: .init(x: 0.5, y: 0.5, attachedEdge: edge), mode: mode,
                closedMetrics: pillMetrics, cardMetrics: cardMetrics, area: area,
                physicalNotch: nil, windowMargin: CGSize(width: 18, height: 26)
            ))
            #expect(beyondLine(layout.closed.frame) == overlap)
            #expect(layout.dockOverlap == overlap)
            // The card rests on the same line; an island's card may also open away from it.
            #expect(beyondLine(layout.open.cardFrame) == overlap || mode == .island)
            #expect(beyondLine(layout.open.cardFrame) <= overlap)
            #expect(beyondLine(layout.open.accessoryFrame) <= 0)
        }
        // Dragging snaps by the distance to the line, not to the display's edge behind the Dock.
        let past = CGPoint(
            x: edge == .left ? 0 : edge == .right ? external.width : 500, y: edge == .bottom ? external.height : 500
        )
        let update = Geometry.dragUpdate(
            center: past, previous: .free, mode: .auto, metrics: pillMetrics, area: area, origin: origin()
        )
        #expect(update.anchor == .edge(edge))
        #expect(beyondLine(update.placement.frame) == 3)
    }
    // The other edges and the origin are the display's own.
    let top = Geometry.closedPlacement(
        record: .init(x: 0.2, y: 0, attachedEdge: .top), mode: .auto, metrics: pillMetrics,
        area: dockArea(bottom: 80), physicalNotch: nil
    )
    #expect(top?.frame.minY == 0)
}

// MARK: Origin

@Test func originMatchesTheFixedTopCenterLayout() {
    // powerNotchApp.positionWindow and the drag detector region before the notch could move.
    for size in [external, builtIn] {
        let window = CGSize(width: 720, height: 276)
        #expect(Geometry.originFrame(displaySize: size, surfaceSize: window)
            == CGRect(x: size.width / 2 - 360, y: 0, width: 720, height: 276))
        #expect(Geometry.dropRegion(pill: nil, displaySize: size, openSize: CGSize(width: 640, height: 226))
            == CGRect(x: size.width / 2 - 320, y: 0, width: 640, height: 226))
    }
    #expect(Geometry.originFrame(displaySize: external, surfaceSize: pillMetrics.islandSize, verticalOffset: -12).minY == -12)
    #expect(Geometry.closedPlacement(
        record: nil, mode: .notch, metrics: pillMetrics, area: area(), physicalNotch: nil
    ) == nil)
}

// MARK: Clamping

@Test func clampKeepsFramesInsideAndCentersOversizedOnes() {
    let bounds = CGRect(x: 10, y: 20, width: 300, height: 200)
    let size = CGSize(width: 100, height: 40)
    func clamped(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        Geometry.clamp(CGRect(origin: CGPoint(x: x, y: y), size: size), to: bounds).origin
    }
    #expect(clamped(-500, 100) == CGPoint(x: 10, y: 100))
    #expect(clamped(500, 100) == CGPoint(x: 210, y: 100))
    #expect(clamped(100, -500) == CGPoint(x: 100, y: 20))
    #expect(clamped(100, 500) == CGPoint(x: 100, y: 180))
    #expect(clamped(-500, 500) == CGPoint(x: 10, y: 180))
    #expect(Geometry.clamp(CGRect(x: 0, y: 0, width: 400, height: 40), to: bounds).midX == bounds.midX)
    #expect(Geometry.clamp(CGRect(x: 0, y: 0, width: 0, height: 0), to: bounds).origin == CGPoint(x: 10, y: 20))
}

@Test func unusableInsetsFallBackToThePhysicalEdges() {
    let full = CGRect(origin: .zero, size: external)
    #expect(area(insets: .init(top: -5, bottom: .nan, left: .infinity, right: 0)).bounds == full)
    #expect(area(insets: .init(top: 600, bottom: 600)).bounds == full)
    #expect(area(insets: .init(bottom: 81)).bounds == CGRect(x: 0, y: 0, width: 1920, height: 999))
}

// MARK: Stored placement

@Test func recordsSurviveARoundTrip() throws {
    let frame = CGRect(x: 700.3, y: 412.7, width: 260, height: 30)
    let record = try #require(NotchPlacementRecord(frame: frame, attachedEdge: nil, displaySize: external))
    let decoded = try JSONDecoder().decode(NotchPlacementRecord.self, from: JSONEncoder().encode(record))
    #expect(decoded == record)
    let shown = try #require(Geometry.closedPlacement(
        record: decoded, mode: .auto, metrics: pillMetrics, area: area(), physicalNotch: nil
    ))
    #expect(abs(shown.frame.minX - frame.minX) <= 0.5)
    #expect(abs(shown.frame.minY - frame.minY) <= 0.5)
    #expect(shown.silhouette == .island)
}

@Test func recordsStayAttachedAndOnScreenOnOtherResolutions() throws {
    for edge in NotchEdge.allCases {
        for size in [CGSize(width: 1024, height: 640), builtIn, CGSize(width: 3840, height: 2160)] {
            let record = NotchPlacementRecord(x: 0.98, y: 0.97, attachedEdge: edge)
            let shown = try #require(Geometry.closedPlacement(
                record: record, mode: .auto, metrics: pillMetrics, area: area(size), physicalNotch: nil
            ))
            #expect(shown.silhouette == .notch(edge))
            #expect(contains(CGRect(origin: .zero, size: size), shown.frame))
            #expect(Geometry.distance(from: shown.frame, to: edge, in: CGRect(origin: .zero, size: size)) == 0)
        }
    }
}

@Test func damagedRecordsMeanTheOriginAndOutOfRangeOnesAreClamped() throws {
    for bad in [Double.nan, .infinity, -.infinity] {
        #expect(NotchPlacementRecord(x: bad, y: 0.5, attachedEdge: nil).center(in: external) == nil)
        #expect(NotchPlacementRecord(x: 0.5, y: bad, attachedEdge: .left).center(in: external) == nil)
    }
    #expect(NotchPlacementRecord(x: -3, y: 9, attachedEdge: nil).center(in: external) == CGPoint(x: 0, y: 1080))
    #expect(NotchPlacementRecord(frame: .zero, attachedEdge: nil, displaySize: .zero) == nil)
}

@Test func widerContentMovesThePillWithoutChangingTheRecord() throws {
    let record = NotchPlacementRecord(x: 0.95, y: 0.5, attachedEdge: nil)
    var wide = pillMetrics
    wide.islandSize.width = 640
    func shown(_ metrics: NotchSurfaceMetrics) -> CGRect? {
        Geometry.closedPlacement(record: record, mode: .auto, metrics: metrics, area: area(), physicalNotch: nil)?.frame
    }
    let before = try #require(shown(pillMetrics))
    #expect(shown(wide)?.maxX == external.width)
    #expect(shown(pillMetrics) == before)
}

@Test func notchModeSettlesFloatingRecordsOnTheNearestEdge() {
    let cases: [(Double, Double, NotchEdge)] = [(0.4, 0.1, .top), (0.4, 0.9, .bottom), (0.1, 0.5, .left), (0.9, 0.5, .right)]
    for (x, y, edge) in cases {
        #expect(Geometry.closedPlacement(
            record: .init(x: x, y: y, attachedEdge: nil), mode: .notch, metrics: pillMetrics, area: area(), physicalNotch: nil
        )?.silhouette == .notch(edge))
    }
}

@Test func eachEdgeUsesItsOwnInset() throws {
    let insets = NotchEdgeInsets(top: 3, bottom: 81, left: 70, right: 65)
    let bounds = area(insets: insets).bounds
    for edge in NotchEdge.allCases {
        let frame = try #require(Geometry.closedPlacement(
            record: .init(x: 0.3, y: 0.4, attachedEdge: edge), mode: .auto,
            metrics: pillMetrics, area: area(insets: insets), physicalNotch: nil
        )).frame
        switch edge {
        case .top: #expect(frame.minY == 3)
        case .bottom: #expect(frame.maxY == 999)
        case .left: #expect(frame.minX == 70)
        case .right: #expect(frame.maxX == 1855)
        }
        #expect(contains(bounds, frame))
    }
}

@Test func theClosedPillAvoidsTheHardwareNotch() throws {
    func shown(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ edge: NotchEdge?, on size: CGSize = builtIn) throws -> NotchClosedPlacement {
        let metrics = NotchSurfaceMetrics(
            islandSize: CGSize(width: width, height: 30), notchSize: CGSize(width: width + 12, height: 30), sideEar: 6
        )
        let notch = CGRect(x: size.width / 2 - 92.5, y: 0, width: 185, height: 32)
        let result = try #require(Geometry.closedPlacement(
            record: .init(x: x / size.width, y: y / size.height, attachedEdge: edge), mode: .auto,
            metrics: metrics, area: area(size), physicalNotch: notch
        ))
        #expect(!Geometry.overlaps(result.frame, notch))
        #expect(contains(CGRect(origin: .zero, size: size), result.frame))
        return result
    }
    #expect(try shown(600, 15, 300, .top).frame.maxX == builtInNotch.minX)
    #expect(try shown(900, 15, 300, .top).frame.minX == builtInNotch.maxX)
    #expect(try shown(900, 15, 300, .top).silhouette == .notch(.top))
    // No room on either side of the hardware notch: below it, and no longer a notch.
    let below = try shown(400, 15, 640, .top, on: CGSize(width: 1280, height: 800))
    #expect(below.frame.minY == 32 && below.silhouette == .island && below.frame.height == 30)
    // A pill on the left edge stays on it.
    let left = try shown(320, 21, 640, .left, on: CGSize(width: 1280, height: 800))
    #expect(left.frame.minX == 0 && left.frame.minY == 32 && left.silhouette == .notch(.left))
}

// MARK: Dragging

@Test func edgesAttachAt12AndReleaseBeyond20() {
    for edge in NotchEdge.allCases {
        func anchor(_ distance: CGFloat, from previous: NotchDragAnchor, mode: NotchDisplayMode = .auto) -> NotchDragAnchor {
            let point = center(distance, from: edge)
            return drag(point.x, point.y, from: previous, mode: mode).anchor
        }
        for mode in [NotchDisplayMode.auto, .notch] {
            #expect(anchor(12.5, from: .free, mode: mode) == .free)
            #expect(anchor(12, from: .free, mode: mode) == .edge(edge))
            #expect(anchor(20, from: .edge(edge), mode: mode) == .edge(edge))
            #expect(anchor(20.5, from: .edge(edge), mode: mode) == .free)
            #expect(anchor(-200, from: .free, mode: mode) == .edge(edge))
        }
        let snapped = center(12, from: edge)
        #expect(drag(snapped.x, snapped.y).placement.silhouette == .notch(edge))
        // Dynamic Island mode has no magnet, but remembers the edge it is pushed against.
        #expect(anchor(1, from: .free, mode: .island) == .free)
        #expect(anchor(-5, from: .free, mode: .island) == .edge(edge))
        let pushed = center(-5, from: edge)
        #expect(drag(pushed.x, pushed.y, mode: .island).placement.silhouette == .island)
    }
}

@Test func theOriginAttachesAt16By12AndReleasesBeyond24Or20() {
    let home = CGPoint(x: origin().frame.midX, y: origin().frame.midY)
    func anchor(_ dx: CGFloat, _ dy: CGFloat, from previous: NotchDragAnchor, mode: NotchDisplayMode = .auto) -> NotchDragAnchor {
        drag(home.x + dx, home.y + dy, from: previous, mode: mode).anchor
    }
    for mode in NotchDisplayMode.allCases {
        for sign in [-1.0, 1.0] as [CGFloat] {
            #expect(anchor(16 * sign, 12, from: .free, mode: mode) == .origin)
            #expect(anchor(17 * sign, 0, from: .free, mode: mode) != .origin)
            #expect(anchor(0, 13, from: .free, mode: mode) != .origin)
            #expect(anchor(24 * sign, 20, from: .origin, mode: mode) == .origin)
            #expect(anchor(25 * sign, 0, from: .origin, mode: mode) != .origin)
            #expect(anchor(0, 21, from: .origin, mode: mode) != .origin)
        }
    }
    #expect(anchor(0, 0, from: .edge(.top)) == .origin)
    // Leaving the origin decides about edges afresh.
    #expect(anchor(25, 0, from: .origin) == .edge(.top))
    #expect(anchor(0, 21, from: .origin) == .free)
    #expect(drag(home.x, home.y, mode: .island).placement == origin(mode: .island))
}

@Test func cornersKeepTheCurrentEdgeAndPreferTheNearestNewOne() {
    let nearLeft: CGFloat = 130 + 4, nearTop: CGFloat = 15 + 8
    #expect(drag(nearLeft, nearTop).anchor == .edge(.left))
    #expect(drag(130 + 8, 15 + 4).anchor == .edge(.top))
    #expect(drag(nearLeft, nearTop, from: .edge(.top)).anchor == .edge(.top))
    #expect(drag(130 + 5, 15 + 5).anchor == .edge(.top))
    #expect(drag(-90, -90).anchor == .edge(.top))
    #expect(drag(5000, -90).anchor == .edge(.top))
    #expect(drag(-90, 5000).anchor == .edge(.bottom))
    #expect(drag(5000, 5000).anchor == .edge(.bottom))
    // The ears stay on screen in the corner too.
    #expect(drag(130, 15 + 13, from: .edge(.left)).placement.frame.minY == 7)
    #expect(drag(130, -40, from: .edge(.left)).placement.frame.minY == 0)
}

@Test func releasingStoresTheUsersPosition() {
    func record(_ update: NotchDragUpdate, _ mode: NotchDisplayMode, notch: CGRect? = nil) -> NotchPlacementRecord? {
        Geometry.releaseRecord(
            update, mode: mode, metrics: pillMetrics, area: area(), physicalNotch: notch
        )
    }
    #expect(record(drag(960, 15), .auto) == nil)
    let floating = NotchPlacementRecord(x: Double(300) / 1920, y: Double(500) / 1080, attachedEdge: nil)
    #expect(record(drag(300, 500), .auto) == floating)
    #expect(record(drag(300, 500, mode: .notch), .notch)?.attachedEdge == .left)
    #expect(record(drag(300, 20), .auto)?.attachedEdge == .top)
    let notch = CGRect(x: 867.5, y: 0, width: 185, height: 32)
    #expect(record(drag(800, 15), .auto, notch: notch) == nil)
    #expect(record(drag(500, 15), .auto, notch: notch) != nil)
}

@Test func settlingOnTheHardwareNotchReturnsToTheOrigin() {
    func record(center: CGPoint, _ mode: NotchDisplayMode) -> NotchPlacementRecord? {
        let update = Geometry.dragUpdate(
            center: center, previous: .free, mode: mode, metrics: pillMetrics,
            area: area(builtIn), origin: origin(builtIn, mode: mode)
        )
        #expect(update.anchor == .free)
        return Geometry.releaseRecord(
            update, mode: mode, metrics: pillMetrics, area: area(builtIn), physicalNotch: builtInNotch
        )
    }
    // Released below the hardware notch, the pill would settle on top of it.
    #expect(record(center: CGPoint(x: 756, y: 120), .notch) == nil)
    #expect(record(center: CGPoint(x: 450, y: 120), .notch)?.attachedEdge == .top)
    // An island stays where it is released.
    #expect(record(center: CGPoint(x: 756, y: 120), .auto)?.attachedEdge == nil)
    #expect(record(center: CGPoint(x: 756, y: 120), .auto) != nil)
}

@Test func theSettlePreviewShowsWhereAReleaseLeadsTo() {
    for (x, mode) in [(756, .notch), (450, .notch), (200, .notch), (1312, .notch)] as [(CGFloat, NotchDisplayMode)] {
        let update = Geometry.dragUpdate(
            center: CGPoint(x: x, y: 120), previous: .free, mode: mode, metrics: pillMetrics,
            area: area(builtIn), origin: origin(builtIn, mode: mode)
        )
        let preview = Geometry.settlePreview(
            update, mode: mode, metrics: pillMetrics, area: area(builtIn), physicalNotch: builtInNotch
        )
        // Below the hardware notch it returns to the origin, which has its own outline.
        #expect((preview == nil) == (x == 756))
        guard let preview else { continue }
        let record = Geometry.releaseRecord(
            update, mode: mode, metrics: pillMetrics, area: area(builtIn), physicalNotch: builtInNotch
        )
        #expect(record == NotchPlacementRecord(
            frame: preview.frame, attachedEdge: preview.edge, displaySize: builtIn
        ))
    }
}

// MARK: Opening

@Test func theCardOpensOnScreenInTheRightDirection() throws {
    for (size, notch) in [(external, nil), (builtIn, builtInNotch)] as [(CGSize, CGRect?)] {
        let display = CGRect(origin: .zero, size: size)
        for mode in [NotchDisplayMode.auto, .island] {
            for edge in [nil] + NotchEdge.allCases.map(Optional.some) {
                for x in [0.0, 0.5, 1.0] {
                    for y in [0.0, 0.5, 1.0] {
                        let closed = try #require(Geometry.closedPlacement(
                            record: .init(x: x, y: y, attachedEdge: edge), mode: mode,
                            metrics: pillMetrics, area: area(size), physicalNotch: notch
                        ))
                        let open = Geometry.expansion(
                            from: closed, closedMetrics: pillMetrics, cardMetrics: cardMetrics,
                            area: area(size), physicalNotch: notch
                        )
                        let context: Comment = "\(size) \(mode) \(String(describing: edge)) \(x) \(y)"
                        #expect(contains(display, open.cardFrame), context)
                        #expect(contains(display, open.accessoryFrame), context)
                        #expect(!Geometry.overlaps(open.cardFrame, open.accessoryFrame) || edge?.isVertical == true, context)
                        #expect(open.cardFrame.size == cardMetrics.outerSize(for: open.silhouette), context)
                        if let notch, Geometry.overlaps(open.cardFrame, notch) { Issue.record(context) }
                        if open.silhouette == closed.silhouette {
                            if let flat = open.silhouette.edge {
                                #expect(Geometry.distance(from: open.cardFrame, to: flat, in: display) == 0, context)
                            }
                        } else {
                            #expect(open.silhouette == .island && open.cardFrame.minY == notch?.maxY, context)
                        }
                        switch open.silhouette {
                        case .notch(.top): #expect(open.growth == .down, context)
                        case .notch(.bottom): #expect(open.growth == .up, context)
                        default:
                            // A recorded top or bottom edge decides the row, whatever `y` says.
                            let atBottom = edge == .bottom || (y == 1 && edge != .top)
                            #expect(open.growth == (atBottom ? .up : .down), context)
                        }
                        for point in [closed.frame, open.cardFrame].map({ CGPoint(x: $0.midX, y: $0.midY) }) {
                            #expect(Geometry.isInsideHoverRegion(point, pill: closed.frame, card: open.cardFrame), context)
                        }
                    }
                }
            }
        }
    }
}

@Test func theIslandOpensUpwardsOnlyWithoutRoomBelow() {
    func open(top: CGFloat) -> NotchExpansion {
        Geometry.expansion(
            from: .init(frame: CGRect(x: 800, y: top, width: 260, height: 30), silhouette: .island),
            closedMetrics: pillMetrics, cardMetrics: cardMetrics, area: area(), physicalNotch: nil
        )
    }
    // 226pt card plus the 20pt lyric strip.
    #expect(open(top: 1080 - 246).growth == .down)
    #expect(open(top: 1080 - 246).cardFrame.minY == 834)
    #expect(open(top: 1080 - 245).growth == .up)
    #expect(open(top: 1080 - 245).cardFrame.maxY == 865)
    #expect(open(top: 1080 - 245).accessoryFrame.maxY == open(top: 1080 - 245).cardFrame.minY)
}

@Test func aSideCardStaysOnItsEdgeBelowTheHardwareNotch() {
    let display = CGSize(width: 1280, height: 800)
    let notch = CGRect(x: 547.5, y: 0, width: 185, height: 32)
    for (edge, pillX) in [(NotchEdge.left, CGFloat(0)), (.right, 1020)] {
        for pillY in [CGFloat(0), 40] {
            let pill = CGRect(x: pillX, y: pillY, width: 260, height: 42)
            let open = Geometry.expansion(
                from: .init(frame: pill, silhouette: .notch(edge), edge: edge),
                closedMetrics: pillMetrics, cardMetrics: cardMetrics, area: area(display), physicalNotch: notch
            )
            #expect(open.silhouette == .notch(edge))
            #expect(open.growth == .down)
            // The body and both 22pt ears are on screen, flush with the edge and clear of the notch.
            #expect(open.cardFrame.size == CGSize(width: 640, height: 270))
            #expect(edge == .left ? open.cardFrame.minX == 0 : open.cardFrame.maxX == 1280)
            #expect(open.cardFrame.minY >= 32)
            #expect(open.accessoryFrame.minY == open.cardFrame.maxY - 22)
        }
    }
    // A card from the top edge has left it, so it becomes a rounded card.
    let top = Geometry.expansion(
        from: .init(frame: CGRect(x: 275, y: 0, width: 272, height: 30), silhouette: .notch(.top), edge: .top),
        closedMetrics: pillMetrics, cardMetrics: cardMetrics, area: area(display), physicalNotch: notch
    )
    #expect(top.silhouette == .island)
    #expect(top.cardFrame.minY == 32)
}

@Test func tinyDisplaysOpenDownwards() {
    let open = Geometry.expansion(
        from: .init(frame: CGRect(x: 200, y: 150, width: 260, height: 30), silhouette: .island),
        closedMetrics: pillMetrics, cardMetrics: cardMetrics,
        area: area(CGSize(width: 800, height: 300)), physicalNotch: nil
    )
    #expect(open.growth == .down)
    #expect(open.accessoryFrame.maxY == 300)
}

// MARK: Regions

@Test func theHoverRegionBridgesTheGapOnly() {
    let pill = CGRect(x: 300, y: 0, width: 200, height: 20)
    let card = CGRect(x: 100, y: 32, width: 640, height: 226)
    #expect(Geometry.isInsideHoverRegion(CGPoint(x: 400, y: 26), pill: pill, card: card))
    #expect(!Geometry.isInsideHoverRegion(CGPoint(x: 200, y: 26), pill: pill, card: card))
    #expect(!Geometry.isInsideHoverRegion(CGPoint(x: 400, y: 300), pill: pill, card: card))
    #expect(Geometry.isInsideHoverRegion(CGPoint(x: 400, y: 26), pill: card, card: pill))
}

@Test func theMovedDropRegionHugsThePill() {
    let openSize = CGSize(width: 640, height: 226)
    #expect(Geometry.dropRegion(pill: CGRect(x: 500, y: 500, width: 200, height: 30), displaySize: external, openSize: openSize)
        == CGRect(x: 480, y: 480, width: 240, height: 70))
    #expect(Geometry.dropRegion(pill: CGRect(x: 0, y: 500, width: 200, height: 30), displaySize: external, openSize: openSize)
        == CGRect(x: 0, y: 480, width: 220, height: 70))
}

@Test func theLocalDropRegionIsRelativeToTheWindowAndStaysInside() throws {
    for (x, y) in [(0.5, 0.5), (0.0, 0.5), (1.0, 1.0), (0.3, 0.97)] {
        let layout = try #require(Geometry.windowLayout(
            record: .init(x: x, y: y, attachedEdge: nil), mode: .island,
            closedMetrics: pillMetrics, cardMetrics: cardMetrics, area: area(),
            physicalNotch: nil, windowMargin: CGSize(width: 18, height: 26)
        ))
        let onDisplay = Geometry.dropRegion(
            pill: layout.closed.frame, displaySize: external, openSize: cardMetrics.islandSize
        )
        let local = layout.localDropRegion
        #expect(contains(CGRect(origin: .zero, size: layout.windowFrame.size), local))
        // The same place as the region that opens the notch, as far as the window reaches.
        #expect(local.offsetBy(dx: layout.windowFrame.minX, dy: layout.windowFrame.minY)
            == onDisplay.intersection(layout.windowFrame))
    }
}

@Test func windowsContainTheirContentAnywhereOnScreen() throws {
    var generator = SeededGenerator(state: 42)
    var anchor = NotchDragAnchor.origin
    for _ in 0..<2000 {
        let size = Bool.random(using: &generator) ? external : builtIn
        let notch = size == builtIn ? builtInNotch : nil
        let display = CGRect(origin: .zero, size: size)
        let mode = NotchDisplayMode.allCases.randomElement(using: &generator)!
        let area = area(size, insets: .init(bottom: .random(in: 0...90, using: &generator)))
        let update = Geometry.dragUpdate(
            center: CGPoint(
                x: .random(in: -200...size.width + 200, using: &generator),
                y: .random(in: -200...size.height + 200, using: &generator)
            ),
            previous: anchor, mode: mode, metrics: pillMetrics, area: area, origin: origin(size, mode: mode)
        )
        anchor = update.anchor
        #expect(contains(area.bounds, update.placement.frame))

        let dragWindow = Geometry.dragWindowFrame(pill: update.placement.frame, windowSize: CGSize(width: 720, height: 276))
        let onScreen = dragWindow.intersection(display)
        #expect(onScreen.width >= 360)
        #expect(onScreen.height >= 138)

        guard let record = Geometry.releaseRecord(
            update, mode: mode, metrics: pillMetrics, area: area, physicalNotch: notch
        ) else { continue }
        let closed = try #require(Geometry.closedPlacement(
            record: record, mode: mode, metrics: pillMetrics, area: area, physicalNotch: notch
        ))
        let layout = try #require(Geometry.windowLayout(
            record: record, mode: mode, closedMetrics: pillMetrics, cardMetrics: cardMetrics,
            area: area, physicalNotch: notch, windowMargin: CGSize(width: 18, height: 26)
        ))
        #expect(layout.closed == closed)
        let open = layout.open, window = layout.windowFrame
        #expect(contains(display, window))
        for content in [closed.frame, open.cardFrame, open.accessoryFrame] {
            #expect(contains(window, content))
            #expect(contains(area.bounds, content))
        }
        // Without content changes, releasing leaves the pill where it was dropped.
        if mode != .notch || update.placement.silhouette != .island {
            #expect(abs(closed.frame.midX - update.placement.frame.midX) < 0.01)
            #expect(abs(closed.frame.midY - update.placement.frame.midY) < 0.01)
        }
    }
}

@Test func thePinnedSideStaysOnItsEdge() throws {
    for edge in NotchEdge.allCases {
        for mode in [NotchDisplayMode.auto, .island] {
            let layout = try #require(Geometry.windowLayout(
                record: .init(x: 0.4, y: 0.4, attachedEdge: edge), mode: mode,
                closedMetrics: pillMetrics, cardMetrics: cardMetrics, area: area(),
                physicalNotch: nil, windowMargin: CGSize(width: 18, height: 26)
            ))
            let closed = layout.surfacePin(isOpen: false), open = layout.surfacePin(isOpen: true)
            switch edge {
            case .top: #expect(closed.y == 0 && open.y == 0 && layout.windowPin.y == 0)
            case .bottom: #expect(closed.y == 1080 && open.y == 1080 && layout.windowPin.y == 1080)
            case .left: #expect(closed.x == 0 && open.x == 0 && layout.windowPin.x == 0)
            case .right: #expect(closed.x == 1920 && open.x == 1920 && layout.windowPin.x == 1920)
            }
            if !edge.isVertical { #expect(closed.x == layout.closed.frame.midX) }
        }
    }
}

@Test func glidingCoversTheWholeWay() throws {
    let originWindow = Geometry.originFrame(displaySize: external, surfaceSize: CGSize(width: 720, height: 276))
    for edge in [nil] + NotchEdge.allCases.map(Optional.some) {
        for y in [0.2, 0.9] {
            let layout = try #require(Geometry.windowLayout(
                record: .init(x: 0.1, y: y, attachedEdge: edge), mode: .auto,
                closedMetrics: pillMetrics, cardMetrics: cardMetrics, area: area(),
                physicalNotch: nil, windowMargin: CGSize(width: 18, height: 26)
            ))
            let gliding = layout.gliding(to: origin(), windowFrame: originWindow)
            #expect(gliding.closed.frame == origin().frame)
            #expect(gliding.closed.silhouette == .notch(.top))
            #expect(contains(gliding.windowFrame, layout.closed.frame))
            #expect(contains(gliding.windowFrame, gliding.closed.frame))
            #expect(gliding.horizontalPin == layout.horizontalPin)
            #expect(gliding.open.growth == layout.open.growth)

            // Once there, only the pinned side changes.
            let settled = gliding.pinned(like: nil)
            #expect(settled.surfacePin(isOpen: false) == CGPoint(x: 960, y: 0))
            #expect(settled.closed.frame == gliding.closed.frame && settled.windowFrame == gliding.windowFrame)
            #expect(settled.pinned(like: layout).surfacePin(isOpen: false) == gliding.surfacePin(isOpen: false))
        }
    }
}

@Test func theBodyStaysWhereItIsWhenSideEarsAppear() {
    func layout(_ mode: NotchDisplayMode, _ edge: NotchEdge) -> NotchWindowLayout? {
        Geometry.windowLayout(
            record: .init(x: 0, y: 0.5, attachedEdge: edge), mode: mode,
            closedMetrics: pillMetrics, cardMetrics: cardMetrics, area: area(),
            physicalNotch: nil, windowMargin: CGSize(width: 18, height: 26)
        )
    }
    for edge in [NotchEdge.left, .right] {
        let side = layout(.auto, edge), island = layout(.island, edge)
        #expect(side?.closed.sideEar == 6 && island?.closed.sideEar == 0)
        #expect(side?.closed.bodyFrame == island?.closed.frame)
        #expect(side?.surfacePin(isOpen: false) == island?.surfacePin(isOpen: false))
        // The card's body starts at the pill's, whatever the size of the ears.
        #expect(side?.surfacePin(isOpen: true) == side?.surfacePin(isOpen: false))
    }
}

// MARK: Move mode

@Test func aShortMovementIsNotADrag() {
    var press = NotchPointerDrag(start: CGPoint(x: 110, y: 205), pillCenter: CGPoint(x: 100, y: 200))
    #expect(press.move(to: CGPoint(x: 112.9, y: 205)) == nil)
    #expect(!press.isDragging)
    #expect(press.move(to: CGPoint(x: 113, y: 205)) == CGPoint(x: 103, y: 200))
    // Coming back to where it started does not turn the drag into a click again.
    #expect(press.move(to: CGPoint(x: 110, y: 205)) == CGPoint(x: 100, y: 200))
    #expect(press.isDragging)
}

@Test func theDraggedPillStaysOnItsDisplayInTheMiddleOfTheWindow() {
    let windowSize = CGSize(width: 720, height: 276)
    for x in stride(from: CGFloat(-400), through: external.width + 400, by: 100) {
        for y in stride(from: CGFloat(-300), through: external.height + 300, by: 100) {
            let update = drag(x, y, mode: .island)
            let layout = Geometry.dragLayout(
                update.placement, closedMetrics: pillMetrics, cardMetrics: cardMetrics,
                area: area(), physicalNotch: nil, windowSize: windowSize
            )
            #expect(contains(CGRect(origin: .zero, size: external), layout.closed.frame))
            #expect(layout.windowFrame.size == windowSize)
            #expect(layout.windowFrame.midX == layout.closed.frame.midX)
            #expect(layout.windowFrame.midY == layout.closed.frame.midY)
        }
    }
}

@Test func theHintSitsOnTheOpeningSideAndStaysOnScreen() {
    let size = CGSize(width: 240, height: 28)
    let middle = rect(center: CGPoint(x: 900, y: 500), pillMetrics.islandSize)
    #expect(Geometry.hintFrame(pill: middle, size: size, growth: .down, displaySize: external)
        == CGRect(x: 780, y: 523, width: 240, height: 28))
    #expect(Geometry.hintFrame(pill: middle, size: size, growth: .up, displaySize: external)
        == CGRect(x: 780, y: 449, width: 240, height: 28))

    let display = CGRect(origin: .zero, size: external)
    for x in [CGFloat(130), 960, 1790] {
        for y in [CGFloat(15), 540, 1065] {
            for growth in [NotchExpansion.Growth.down, .up] {
                let pill = rect(center: CGPoint(x: x, y: y), pillMetrics.islandSize)
                let hint = Geometry.hintFrame(pill: pill, size: size, growth: growth, displaySize: external)
                #expect(contains(display, hint))
                #expect(!Geometry.overlaps(hint, pill))
            }
        }
    }
}

// MARK: Outline orientation

@Test func theFlatSideLandsOnItsEdge() {
    let rect = CGRect(x: 40, y: 60, width: 260, height: 42)
    for edge in NotchEdge.allCases {
        let canonical = CGRect(origin: .zero, size: Geometry.canonicalSize(for: rect.size, edge: edge))
        let transform = Geometry.edgeTransform(for: edge, in: rect)
        #expect(canonical.applying(transform) == rect)
        let flat = [CGPoint(x: 0, y: 0), CGPoint(x: canonical.maxX, y: 0)].map { $0.applying(transform) }
        for point in flat {
            switch edge {
            case .top: #expect(point.y == rect.minY)
            case .bottom: #expect(point.y == rect.maxY)
            case .left: #expect(point.x == rect.minX)
            case .right: #expect(point.x == rect.maxX)
            }
        }
    }
}

@Test func nothingAroundADraggedPillReachesTheNextDisplay() {
    let display = CGSize(width: 1440, height: 900)
    func overhang(_ x: CGFloat, _ y: CGFloat) -> NotchEdgeInsets {
        Geometry.overhang(around: CGRect(x: x, y: y, width: 200, height: 32), reach: 16, displaySize: display)
    }
    #expect(overhang(600, 400) == NotchEdgeInsets())
    #expect(overhang(1240, 400) == NotchEdgeInsets(right: 16))
    #expect(overhang(1230, 400) == NotchEdgeInsets(right: 6))
    #expect(overhang(0, 868) == NotchEdgeInsets(bottom: 16, left: 16))
    #expect(overhang(600, 4) == NotchEdgeInsets(top: 12))
    // Never more than the band itself.
    #expect(overhang(-40, 400) == NotchEdgeInsets(left: 16))
}

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
