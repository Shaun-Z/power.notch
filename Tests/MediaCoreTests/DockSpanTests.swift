import CoreGraphics
import Foundation
import Testing
@testable import MediaCore

private typealias Geometry = NotchPlacementGeometry

private let display = CGSize(width: 1408, height: 970)
private let menuBar: CGFloat = 30
private let thickness: CGFloat = 78
private let corner = thickness * 0.3
private let dockEdges: [NotchEdge] = [.bottom, .left, .right]
private let pill = NotchSurfaceMetrics(
    islandSize: CGSize(width: 260, height: 30), notchSize: CGSize(width: 272, height: 30), sideEar: 6
)
private let card = NotchSurfaceMetrics(
    islandSize: CGSize(width: 640, height: 226), notchSize: CGSize(width: 684, height: 226), sideEar: 22
)

private func pillLength(_ edge: NotchEdge) -> CGFloat { edge.length(of: pill.onDock.outerSize(for: .notch(edge))) }
private func middle(_ edge: NotchEdge) -> CGFloat { edge.isVertical ? (menuBar + display.height) / 2 : display.width / 2 }

private func area(
    _ edge: NotchEdge = .bottom, ends: ClosedRange<CGFloat>? = nil, tiles: DockTiles? = nil,
    thickness: CGFloat = thickness, dockHides: Bool = false
) -> NotchDisplayArea {
    var visible = CGRect(x: 0, y: menuBar, width: display.width, height: display.height - menuBar)
    switch edge {
    case .left:
        visible.origin.x += thickness
        visible.size.width -= thickness
    case .right: visible.size.width -= thickness
    default: visible.size.height -= thickness
    }
    return NotchDisplayArea(size: display, visibleFrame: visible, dockHides: dockHides, dockEnds: ends, tiles: tiles)
}

/// A Dock whose ends are known, with a straight part of `straight` points.
private func exact(_ edge: NotchEdge = .bottom, straight: CGFloat) -> NotchDisplayArea {
    let half = straight / 2 + corner
    return area(edge, ends: middle(edge) - half...middle(edge) + half)
}

/// The same, but only a length that the Dock has at least is known.
private func minimum(_ edge: NotchEdge = .bottom, straight: CGFloat) -> NotchDisplayArea {
    area(edge, tiles: DockTiles(count: (straight + 2 * corner) / 52, preferredIconSize: 52))
}

private func range(_ frame: CGRect, _ edge: NotchEdge) -> ClosedRange<CGFloat> {
    edge.isVertical ? frame.minY...frame.maxY : frame.minX...frame.maxX
}

/// How far the outline is from the display's own edge.
private func gap(_ frame: CGRect, _ edge: NotchEdge) -> CGFloat {
    switch edge {
    case .left: frame.minX
    case .right: display.width - frame.maxX
    default: display.height - frame.maxY
    }
}

/// A point `position` along the edge, with a pill's body `distance` away from the display's edge.
private func center(_ position: CGFloat, _ edge: NotchEdge, distance: CGFloat) -> CGPoint {
    switch edge {
    case .left: CGPoint(x: distance + 130, y: position)
    case .right: CGPoint(x: display.width - distance - 130, y: position)
    default: CGPoint(x: position, y: display.height - distance - 15)
    }
}

private func closed(
    _ position: CGFloat, _ edge: NotchEdge = .bottom, in area: NotchDisplayArea, metrics: NotchSurfaceMetrics = pill,
    mode: NotchDisplayMode = .auto, atDisplayEdge: Bool? = nil, wasOffDock: Bool = false
) throws -> NotchClosedPlacement {
    let point = center(position, edge, distance: 0)
    return try #require(Geometry.closedPlacement(
        record: .init(
            x: point.x / display.width, y: point.y / display.height, attachedEdge: edge, isAtDisplayEdge: atDisplayEdge
        ),
        mode: mode, metrics: metrics, area: area, physicalNotch: nil, wasOffDock: wasOffDock
    ))
}

private func drag(
    to point: CGPoint, from previous: NotchDragAnchor, in area: NotchDisplayArea, mode: NotchDisplayMode = .auto
) -> NotchDragUpdate {
    Geometry.dragUpdate(
        center: point, previous: previous, mode: mode, metrics: pill, area: area,
        origin: .init(
            frame: Geometry.originFrame(displaySize: display, surfaceSize: pill.notchSize), silhouette: .notch(.top)
        )
    )
}

private func isClose(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.01 }

// MARK: - The span

@Test func theSpanIsTheDockWithoutItsCorners() throws {
    let span = try #require(area(ends: 200...1208).dockSpan)
    #expect(isClose(span.straight.lowerBound, 200 + corner) && isClose(span.straight.upperBound, 1208 - corner))
    #expect(span.dock == 200...1208)
    // Known ends win over the length.
    #expect(area(ends: 200...1208, tiles: .init(count: 4, preferredIconSize: 52)).dockSpan == span)
    #expect(area().dockSpan == nil)
    #expect(area(ends: 200...1208, dockHides: true).dockSpan == nil)
}

@Test(arguments: dockEdges) func aMinimumLengthSitsInTheMiddleOfTheEdge(edge: NotchEdge) throws {
    let span = try #require(area(edge, tiles: DockTiles(count: 14, preferredIconSize: 52)).dockSpan)
    #expect(span.dock == nil && isClose(span.center, middle(edge)))
    #expect(isClose(span.length, 14 * 52 - 2 * corner))
}

@Test func uselessLengthsGiveNoSpan() {
    for length in [CGFloat.nan, .infinity, 0, -10] {
        #expect(DockSpan(minimumLength: length, center: 700, thickness: 78) == nil)
    }
    // Shorter than its corners: nothing fits on it, but its middle is known.
    #expect(DockSpan(minimumLength: 20, center: 700, thickness: 78)?.straight == 700...700)
}

@Test func onlyTilesThatAreAlwaysThereCount() throws {
    func count(_ apps: [String?]?, _ others: [String?]? = []) -> CGFloat? {
        DockTiles(apps: apps, others: others, preferredIconSize: 52)?.count
    }
    #expect(count([]) == 2)
    #expect(count(Array(repeating: "file-tile", count: 11), ["directory-tile"]) == 14)
    #expect(count(["file-tile", "small-spacer-tile", "spacer-tile", nil]) == 5)
    #expect(count(["file-tile"], nil) == 3)
    #expect(count(nil, ["directory-tile"]) == nil)
}

@Test func iconsAreNotLargerThanTheDockAllows() {
    func size(_ preferred: CGFloat?, _ thickness: CGFloat = 78) -> CGFloat {
        DockTiles(count: 10, preferredIconSize: preferred).iconSize(thickness: thickness)
    }
    #expect(size(40) == 40)
    // The Dock has run out of room and made its icons smaller.
    #expect(size(52, 60) == 40)
    for unusable in [nil, CGFloat.nan, 0, -5] { #expect(size(unusable) == 52) }
    #expect(DockTiles(count: 14, preferredIconSize: 52).minimumLength(thickness: 78) == 728)
}

// MARK: - On the Dock

@Test(arguments: dockEdges) func theOutlineStaysOnTheStraightPart(edge: NotchEdge) throws {
    for area in [exact(edge, straight: 700), minimum(edge, straight: 700)] {
        let straight = try #require(area.dockSpan).straight
        for position in stride(from: CGFloat(0), through: edge.length(of: display), by: 7) {
            let placed = try closed(position, edge, in: area)
            let covered = range(placed.frame, edge)
            #expect(placed.isOnDock && placed.silhouette == .notch(edge))
            #expect(isClose(gap(placed.frame, edge), thickness - 3))
            #expect(covered.lowerBound >= straight.lowerBound - 0.01 && covered.upperBound <= straight.upperBound + 0.01)
            // In the middle it is where the user put it.
            if straight.lowerBound + 150 < position, position < straight.upperBound - 150 {
                #expect(isClose((covered.lowerBound + covered.upperBound) / 2, position))
            }
            let open = Geometry.expansion(from: placed, cardMetrics: card, area: area, physicalNotch: nil)
            let opened = range(open.cardFrame, edge)
            #expect(open.silhouette == .notch(edge))
            #expect(opened.lowerBound >= straight.lowerBound - 0.01 && opened.upperBound <= straight.upperBound + 0.01)
        }
    }
}

@Test(arguments: dockEdges) func aPillThatDoesNotFitStaysOffTheDock(edge: NotchEdge) throws {
    let length = pillLength(edge)
    for make in [exact, minimum] as [(NotchEdge, CGFloat) -> NotchDisplayArea] {
        #expect(try closed(middle(edge), edge, in: make(edge, length)).isOnDock)
        for position in [middle(edge), middle(edge) + 200] {
            let placed = try closed(position, edge, in: make(edge, length - 1))
            #expect(placed.dockRelation == .offDock && placed.silhouette == .island && placed.edge == edge)
            #expect(placed.frame.size == pill.islandSize)
            #expect(isClose(gap(placed.frame, edge), thickness + 6))
            #expect(isClose(edge.isVertical ? placed.frame.midY : placed.frame.midX, middle(edge)))
        }
    }
}

@Test func aPillGoesBackOnlyWithRoomToSpare() throws {
    let length = pillLength(.bottom)
    for (extra, isOnDock) in [(CGFloat(0), false), (7, false), (8, true)] {
        let area = exact(straight: length + extra)
        #expect(try closed(704, in: area, wasOffDock: true).isOnDock == isOnDock)
        #expect(try closed(704, in: area).isOnDock)
    }
}

@Test func widerContentMovesInwardsAndBack() throws {
    let area = exact(straight: 700), straight = try #require(area.dockSpan).straight
    var wide = pill
    wide.islandSize.width = 500
    wide.notchSize.width = 512
    let end = straight.upperBound - 142
    #expect(isClose(try closed(end, in: area).frame.maxX, straight.upperBound))
    #expect(isClose(try closed(end, in: area, metrics: wide).frame.maxX, straight.upperBound))
    #expect(try closed(end, in: area, metrics: wide).frame.width == 524)
    #expect(isClose(try closed(end, in: area).frame.midX, end))
}

@Test(arguments: dockEdges) func aCardThatDoesNotFitIsRoundAndOffTheDock(edge: NotchEdge) throws {
    let length = edge.length(of: card.onDock.outerSize(for: .notch(edge)))
    #expect(Geometry.expansion(
        from: try closed(middle(edge), edge, in: exact(edge, straight: length)), cardMetrics: card,
        area: exact(edge, straight: length), physicalNotch: nil
    ).silhouette == .notch(edge))

    let short = exact(edge, straight: length - 1), placed = try closed(middle(edge) + 30, edge, in: short)
    #expect(placed.isOnDock)
    let open = Geometry.expansion(from: placed, cardMetrics: card, area: short, physicalNotch: nil)
    #expect(open.silhouette == .island && open.cardFrame.size == card.islandSize && open.sideEar == 0)
    #expect(isClose(gap(open.cardFrame, edge), thickness + 6))
    #expect(isClose(edge.isVertical ? open.cardFrame.midY : open.cardFrame.midX, middle(edge)))
    // Between the card and the Dock the pointer is still inside.
    let between = switch edge {
    case .left: CGPoint(x: thickness + 3, y: open.cardFrame.minY + 1)
    case .right: CGPoint(x: display.width - thickness - 3, y: open.cardFrame.minY + 1)
    default: CGPoint(x: open.cardFrame.minX + 1, y: display.height - thickness - 3)
    }
    #expect(Geometry.isInsideHoverRegion(between, pill: placed.frame, card: open.hoverFrame))
    #expect(!Geometry.isInsideHoverRegion(between, pill: placed.frame, card: open.cardFrame))
}

@Test(arguments: dockEdges) func withoutASpanNothingLiesOnTheDock(edge: NotchEdge) throws {
    for position in [CGFloat(300), 500, 700] {
        let placed = try closed(position, edge, in: area(edge))
        #expect(placed.dockRelation == .offDock && isClose(gap(placed.frame, edge), thickness + 6))
        #expect(isClose(edge.isVertical ? placed.frame.midY : placed.frame.midX, position))
        let open = Geometry.expansion(from: placed, cardMetrics: card, area: area(edge), physicalNotch: nil)
        #expect(open.silhouette == .island && isClose(gap(open.cardFrame, edge), thickness + 6))
    }
}

@Test(arguments: dockEdges) func aDynamicIslandIgnoresTheDocksEnds(edge: NotchEdge) throws {
    for area in [exact(edge, straight: 100), minimum(edge, straight: 100), area(edge)] {
        let placed = try closed(300, edge, in: area, mode: .island)
        #expect(placed.silhouette == .island && placed.dockRelation == .none)
        #expect(isClose(gap(placed.frame, edge), thickness))
        #expect(isClose(edge.isVertical ? placed.frame.midY : placed.frame.midX, 300))
    }
}

// MARK: - Dragging past the ends

@Test(arguments: dockEdges) func aPillAttachesWithin12AndLetsGoBeyond24(edge: NotchEdge) throws {
    for area in [exact(edge, straight: 400), minimum(edge, straight: 400)] {
        let straight = try #require(area.dockSpan).straight, half = pillLength(edge) / 2
        for (end, sign) in [(straight.lowerBound + half, CGFloat(-1)), (straight.upperBound - half, 1)] {
            func anchor(_ past: CGFloat, from previous: NotchDragAnchor) -> NotchDragAnchor {
                drag(to: center(end + sign * past, edge, distance: thickness), from: previous, in: area).anchor
            }
            #expect(anchor(11.9, from: .free) == .edge(edge))
            #expect(anchor(12.1, from: .free) == .free)
            #expect(anchor(23.9, from: .edge(edge)) == .edge(edge))
            #expect(anchor(24.1, from: .edge(edge)) == .free)
            // At the end it does not follow the pointer.
            let held = drag(to: center(end + sign * 20, edge, distance: thickness), from: .edge(edge), in: area)
            #expect(isClose(edge.isVertical ? held.placement.frame.midY : held.placement.frame.midX, end))
        }
    }
}

@Test(arguments: dockEdges) func nothingGoesPastTheLineWhenTheEndsAreNotKnown(edge: NotchEdge) throws {
    let area = minimum(edge, straight: 400)
    for position in stride(from: CGFloat(200), through: edge.length(of: display), by: 9) {
        for previous in [NotchDragAnchor.free, .edge(edge)] {
            let update = drag(to: center(position, edge, distance: 0), from: previous, in: area)
            #expect(gap(update.placement.frame, edge) >= thickness - 3.01)
            #expect(update.anchor != .besideDock(edge))
        }
    }
}

@Test func nextToTheDockThePillGoesToTheDisplaysEdge() throws {
    // 400...1008, so 400 points are free on both sides. The pill needs 272 and stays 8 off the Dock.
    let area = area(ends: 400...1008), last = CGFloat(400 - 8 - 136)
    func update(_ x: CGFloat, _ distance: CGFloat, from previous: NotchDragAnchor = .free) -> NotchDragUpdate {
        drag(to: center(x, .bottom, distance: distance), from: previous, in: area)
    }
    let beside = update(200, 12)
    #expect(beside.anchor == .besideDock(.bottom) && beside.placement.dockRelation == .besideDock)
    #expect(beside.placement.silhouette == .notch(.bottom) && beside.placement.frame.maxY == display.height)
    #expect(beside.placement.frame.width == 272 && beside.placement.frame.midX == 200)
    #expect(update(200, 13).anchor == .free)
    #expect(update(200, 20, from: .besideDock(.bottom)).anchor == .besideDock(.bottom))
    #expect(update(200, 21, from: .besideDock(.bottom)).anchor == .free)
    // Towards the Dock it stops, and then lets go.
    #expect(update(last + 12, 0).placement.frame.maxX == 392)
    #expect(update(last + 13, 0).anchor == .free)
    #expect(update(last + 24, 0, from: .besideDock(.bottom)).placement.frame.maxX == 392)
    #expect(update(last + 25, 0, from: .besideDock(.bottom)).anchor == .free)
    // Loose, it can go below the Dock's line there, but never over the Dock.
    for x in stride(from: CGFloat(0), through: display.width, by: 5) {
        for distance in stride(from: CGFloat(0), through: 120, by: 6) {
            let frame = update(x, distance).placement.frame
            if frame.maxY > display.height - thickness + 3.01 { #expect(frame.maxX <= 392.01 || frame.minX >= 1015.99) }
        }
    }
    #expect(update(200, 40).placement.frame.maxY == display.height - 40)

    // Released, it stays there. Files are taken there as well.
    let record = try #require(Geometry.releaseRecord(beside, mode: .auto, metrics: pill, area: area, physicalNotch: nil))
    #expect(record.isAtDisplayEdge == true && record.attachedEdge == .bottom)
    let layout = try #require(Geometry.windowLayout(
        record: record, mode: .auto, closedMetrics: pill, cardMetrics: card, area: area, physicalNotch: nil,
        windowMargin: CGSize(width: 18, height: 26)
    ))
    #expect(layout.closed.dockRelation == .besideDock && layout.dockOverlap == 0)
    #expect(isClose(layout.closed.frame.midX, 200) && layout.closed.frame.maxY == display.height)
    #expect(Geometry.dropRegion(closed: layout.closed, area: area, openSize: card.islandSize).contains(layout.closed.frame))
    // The card has no room there.
    #expect(layout.open.silhouette == .island && layout.open.cardFrame.maxY == display.height - thickness - 6)
    #expect(layout.windowFrame.contains(layout.closed.frame))
    // Without the ends it goes back onto the part of the Dock that is certain.
    let shown = try #require(Geometry.closedPlacement(
        record: record, mode: .auto, metrics: pill, area: minimum(straight: 400), physicalNotch: nil
    ))
    #expect(shown.isOnDock && isClose(shown.frame.minX, 504))
}

@Test func aNarrowGapNextToTheDockIsNotUsed() {
    // The pill and its distance from the Dock need 280.
    for (room, fits) in [(CGFloat(280), true), (279, false)] {
        let area = area(ends: room...display.width - room)
        let update = drag(to: center(136, .bottom, distance: 0), from: .free, in: area)
        #expect((update.anchor == .besideDock(.bottom)) == fits)
        if !fits { #expect(update.placement.frame.maxY == display.height - thickness) }
    }
}

@Test func notchModeSettlesOnTheNearestEnd() throws {
    let known = area(ends: 600...808), unknown = minimum(straight: 400)
    let update = drag(to: center(200, .bottom, distance: 40), from: .free, in: known, mode: .notch)
    #expect(update.anchor == .free)
    #expect(Geometry.settledPlacement(update, mode: .notch, metrics: pill, area: known)?.dockRelation == .besideDock)
    let other = drag(to: center(300, .bottom, distance: 100), from: .free, in: unknown, mode: .notch)
    let settled = try #require(Geometry.settledPlacement(other, mode: .notch, metrics: pill, area: unknown))
    #expect(settled.isOnDock && isClose(settled.frame.minX, 504))
}

@Test func aDockThatGetsShorterTakesThePillWithIt() throws {
    // Its center would be next to the shorter Dock, but it was put on the Dock.
    let placed = try closed(900, in: area(ends: 500...870))
    #expect(placed.isOnDock && isClose(placed.frame.maxX, 870 - corner))
    #expect(try closed(1200, in: area(ends: 500...870), atDisplayEdge: true).dockRelation == .besideDock)
}

// MARK: - Checking what was read

@Test(arguments: dockEdges) func aPlausibleRectGivesTheEnds(edge: NotchEdge) throws {
    let area = area(edge), center = middle(edge)
    func rect(_ length: CGFloat, offCenter: CGFloat = 0, depth: CGFloat = 72, outside: CGFloat = 5) -> CGRect {
        let start = center + offCenter - length / 2
        return switch edge {
        case .left: CGRect(x: outside, y: start, width: depth, height: length)
        case .right: CGRect(x: display.width - outside - depth, y: start, width: depth, height: length)
        default: CGRect(x: start, y: display.height - outside - depth, width: length, height: depth)
        }
    }
    func problem(_ rect: CGRect) -> DockRect.Problem? {
        if case .failure(let problem) = DockRect.ends(of: rect, in: area, tiles: .init(count: 14, preferredIconSize: 52)) {
            return problem
        }
        return nil
    }
    #expect(try DockRect.ends(of: rect(800), in: area, tiles: nil).get() == center - 400...center + 400)
    #expect(problem(rect(800, offCenter: 4)) == nil && problem(rect(800, offCenter: 5)) == .offCenter)
    #expect(problem(rect(800, depth: 85)) == nil && problem(rect(800, depth: 86)) == .offLine)
    #expect(problem(rect(800, depth: 61)) == nil && problem(rect(800, depth: 60)) == .offLine)
    // Shorter than expected is still better than running past the Dock.
    #expect(problem(rect(500)) == nil)
    #expect(problem(rect(156)) == nil && problem(rect(155)) == .tooShort)
    #expect(problem(rect(60)) == .wrongEdge)
    #expect(problem(rect(3000)) == .offDisplay)
    #expect(problem(rect(.nan)) == .unusable && problem(.zero) == .unusable && problem(.null) == .unusable)
    let elsewhere = edge == .bottom ? CGRect(x: 5, y: 100, width: 72, height: 800) : CGRect(x: 304, y: 893, width: 800, height: 72)
    #expect(problem(elsewhere) == .wrongEdge)
}

@Test(arguments: dockEdges) func aDockBeyondItsOwnEdgeIsHidden(edge: NotchEdge) {
    let area = area(edge), center = middle(edge)
    /// `out` is how far the Dock has slid from its place, 5 points inside the edge.
    func problem(out: CGFloat, length: CGFloat = 800, offCenter: CGFloat = 0) -> DockRect.Problem? {
        let start = center + offCenter - length / 2
        let rect = switch edge {
        case .left: CGRect(x: 5 - out, y: start, width: 72, height: length)
        case .right: CGRect(x: display.width - 77 + out, y: start, width: 72, height: length)
        default: CGRect(x: start, y: display.height - 77 + out, width: length, height: 72)
        }
        if case .failure(let problem) = DockRect.ends(of: rect, in: area, tiles: nil) { return problem }
        return nil
    }
    #expect(problem(out: 0) == nil && problem(out: 6) == nil)
    for out in [CGFloat(7), 40, 77, 89] { #expect(problem(out: out) == .hidden) }
    // This far away it is another display's, or no Dock at all.
    #expect(problem(out: 90) == .offDisplay && problem(out: 1000) == .offDisplay)
    #expect(problem(out: 40, length: 3000) == .offDisplay && problem(out: 40, offCenter: 900) == .offDisplay)
}

// MARK: - Which reading to believe

private let place = DockEndsTracker.Place(display: "A", size: display, edge: .bottom)

/// A tracker that already uses 200...1200.
private func settled() -> DockEndsTracker {
    var tracker = DockEndsTracker()
    tracker.update(place: place, thickness: 78, now: 0)
    tracker.begin(now: 0)
    _ = tracker.take(200...1200, now: 0)
    _ = tracker.take(200...1200, now: 0.5)
    return tracker
}

private func take(
    _ reading: ClosedRange<CGFloat>?, at now: TimeInterval, by tracker: inout DockEndsTracker, goesOn: Bool,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    let result = tracker.take(reading, now: now)
    #expect(result == goesOn, sourceLocation: sourceLocation)
}

@Test func theFirstReadingCountsAtOnce() {
    var tracker = DockEndsTracker()
    tracker.update(place: place, thickness: 78, now: 0)
    #expect(tracker.ends == nil)
    tracker.begin(now: 0)
    take(200...1200, at: 0, by: &tracker, goesOn: true)
    #expect(tracker.ends == 200...1200)
    take(200...1200, at: 0.5, by: &tracker, goesOn: false)
}

@Test func newEndsHaveToBeReadTwice() {
    var tracker = settled()
    tracker.begin(now: 10)
    take(180...1220, at: 10, by: &tracker, goesOn: true)
    #expect(tracker.ends == 200...1200)
    // The Dock was still moving.
    take(170...1230, at: 10.5, by: &tracker, goesOn: true)
    #expect(tracker.ends == 200...1200)
    take(169...1231, at: 11, by: &tracker, goesOn: false)
    #expect(tracker.ends == 169...1231)
    // A point more or less is no reason to move.
    tracker.begin(now: 20)
    take(170...1230, at: 20, by: &tracker, goesOn: true)
    take(170...1230, at: 20.5, by: &tracker, goesOn: false)
    #expect(tracker.ends == 169...1231)
}

@Test func aSeriesEndsWhenTheDockNeverSettles() {
    var tracker = settled()
    tracker.begin(now: 10)
    let goesOn = (0..<4).map { tracker.take(CGFloat(100 + 10 * $0)...1200, now: 10 + 0.5 * Double($0)) }
    #expect(goesOn == [true, true, true, false])
    #expect(tracker.ends == 200...1200)
}

@Test func oneFailureIsForgivenTwoAreNot() {
    var tracker = settled()
    tracker.begin(now: 10)
    take(nil, at: 10, by: &tracker, goesOn: true)
    #expect(tracker.ends == 200...1200)
    take(200...1200, at: 10.5, by: &tracker, goesOn: true)
    take(200...1200, at: 11, by: &tracker, goesOn: false)

    tracker.begin(now: 20)
    take(nil, at: 20, by: &tracker, goesOn: true)
    take(nil, at: 20.5, by: &tracker, goesOn: false)
    #expect(tracker.ends == nil)
    // After that one good reading is not enough.
    tracker.begin(now: 30)
    take(200...1200, at: 30, by: &tracker, goesOn: true)
    #expect(tracker.ends == nil)
    take(200...1200, at: 30.5, by: &tracker, goesOn: false)
    #expect(tracker.ends == 200...1200)
}

/// The Dock of a 1408 × 970 display with its list of icons `y` points from the top.
private func dockRect(y: CGFloat) -> CGRect { CGRect(x: 207, y: y, width: 994, height: 72) }

/// Passes on what the Dock says, as `DockEndsObserver` does.
private func takeRect(_ rect: CGRect, at now: TimeInterval, by tracker: inout DockEndsTracker) -> Bool {
    tracker.take(DockRect.ends(of: rect, in: area(), tiles: nil), now: now)
}

/// As recorded on macOS 27.3.1: the Dock is hidden while the screen is locked, and the display had changed its size.
@Test func endsAreFoundOnceTheHiddenDockComesBack() {
    var tracker = settled()
    tracker.update(place: .init(display: "A", size: CGSize(width: 1512, height: 982), edge: .bottom), thickness: 78, now: 10)
    tracker.update(place: place, thickness: 78, now: 17)
    tracker.begin(now: 17)
    for step in 0..<4 { #expect(takeRect(dockRect(y: 970), at: 17 + 0.5 * Double(step), by: &tracker)) }
    #expect(takeRect(dockRect(y: 930), at: 19, by: &tracker))
    #expect(tracker.ends == nil)
    #expect(takeRect(dockRect(y: 893), at: 19.5, by: &tracker))
    #expect(!takeRect(dockRect(y: 893), at: 20, by: &tracker))
    #expect(tracker.ends == 207...1201)
}

@Test func aHiddenDockKeepsItsEnds() {
    var tracker = settled()
    tracker.begin(now: 10)
    let goesOn = (0..<10).map { takeRect(dockRect(y: 970), at: 10 + 0.5 * Double($0), by: &tracker) }
    // It is not asked for ever.
    #expect(goesOn == Array(repeating: true, count: 9) + [false])
    #expect(tracker.ends == 200...1200)
    // The next occasion starts over.
    tracker.begin(now: 100)
    #expect(takeRect(dockRect(y: 970), at: 100, by: &tracker))
    #expect(takeRect(dockRect(y: 893), at: 100.5, by: &tracker))
    #expect(!takeRect(dockRect(y: 893), at: 101, by: &tracker))
    #expect(tracker.ends == 207...1201)
}

@Test func hidingDoesNotExcuseOtherProblems() {
    var tracker = settled()
    tracker.begin(now: 10)
    #expect(takeRect(dockRect(y: 970), at: 10, by: &tracker))
    #expect(takeRect(.zero, at: 10.5, by: &tracker))
    #expect(tracker.ends == 200...1200)
    #expect(!takeRect(.zero, at: 11, by: &tracker))
    #expect(tracker.ends == nil)
}

/// An app that starts together with the Dock.
@Test func theFirstEndsCountAtOnceEvenAfterHiding() {
    var tracker = DockEndsTracker()
    tracker.update(place: place, thickness: 78, now: 0)
    tracker.begin(now: 0)
    #expect(takeRect(dockRect(y: 970), at: 0, by: &tracker))
    #expect(takeRect(dockRect(y: 893), at: 0.5, by: &tracker))
    #expect(tracker.ends == 207...1201)
}

@Test func anotherThicknessKeepsTheEndsForASecond() {
    var tracker = settled()
    tracker.update(place: place, thickness: 74, now: 10)
    #expect(tracker.ends == 200...1200)
    tracker.begin(now: 10)
    take(190...1210, at: 10, by: &tracker, goesOn: true)
    #expect(tracker.ends == 200...1200)
    take(190...1210, at: 10.5, by: &tracker, goesOn: false)
    #expect(tracker.ends == 190...1210)

    tracker.update(place: place, thickness: 70, now: 20)
    tracker.begin(now: 20)
    take(100...1210, at: 20, by: &tracker, goesOn: true)
    take(120...1210, at: 20.5, by: &tracker, goesOn: true)
    #expect(tracker.ends == 190...1210)
    take(140...1210, at: 21, by: &tracker, goesOn: true)
    #expect(tracker.ends == nil)
}

@Test func anotherPlaceOrNoAccessForgetsTheEnds() {
    for other in [
        DockEndsTracker.Place(display: "B", size: display, edge: .bottom),
        .init(display: "A", size: display, edge: .left), .init(display: "A", size: .zero, edge: .bottom),
    ] {
        var tracker = settled()
        tracker.update(place: place, thickness: 78, now: 5)
        #expect(tracker.ends == 200...1200)
        tracker.update(place: other, thickness: 78, now: 10)
        #expect(tracker.ends == nil)
    }
    var tracker = settled()
    tracker.forget()
    #expect(tracker.ends == nil)
}

@Test func theEnlargingDockOnlyReachesItsEnds() {
    let zones = DockLayering.magnificationZones(area: area(ends: 400...1008), edge: .bottom, iconSize: 128)
    #expect(zones.dock == CGRect(x: 400, y: 892, width: 608, height: 78))
    #expect(zones.icons == CGRect(x: 272, y: 819, width: 864, height: 151))
}
