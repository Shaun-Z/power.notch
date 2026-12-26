import CoreGraphics
import Foundation
import Testing
@testable import MediaCore

private let display = CGSize(width: 1408, height: 970)

private func state(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, _ orientation: Int32) -> DockState {
    DockPanel.state(
        reported: CGRect(x: x, y: y, width: width, height: height), orientation: orientation, displaySize: display
    )
}

// The numbers were reported by macOS 27.3.1 and compared with screenshots.
@Test func measuredDocksBecomePanels() throws {
    let cases: [(DockState, NotchEdge, thickness: CGFloat, frame: CGRect)] = [
        (state(41, 892, 1325, 78, 2), .bottom, 78, CGRect(x: 42, y: 893, width: 1323, height: 72)),
        (state(361, 922, 686, 48, 2), .bottom, 48, CGRect(x: 362, y: 923, width: 684, height: 42)),
        (state(0, 58, 56, 884, 3), .left, 56, CGRect(x: 5, y: 59, width: 50, height: 882)),
        (state(1351, 59, 57, 881, 4), .right, 57, CGRect(x: 1352, y: 60, width: 51, height: 879)),
    ]
    for (state, edge, thickness, frame) in cases {
        guard case .panel(let panel) = state else {
            Issue.record("\(edge): \(state)")
            continue
        }
        #expect(panel.edge == edge)
        #expect(panel.thickness == thickness)
        #expect(panel.frame == frame)
        #expect(panel.cornerRadius == min(frame.width, frame.height) * 0.3)
        let ends = edge.isVertical ? (frame.minY, frame.maxY) : (frame.minX, frame.maxX)
        #expect(panel.straightRange == (ends.0 + panel.cornerRadius)...(ends.1 - panel.cornerRadius))
    }
}

@Test func aHiddenDockIsAbsent() {
    #expect(state(41, 970, 1325, 0, 2) == .absent)
    #expect(state(0, 58, 0, 884, 3) == .absent)
    #expect(state(1408, 58, 0, 884, 4) == .absent)
}

@Test func unusableReportsAreNotTrusted() {
    let reports: [(CGFloat, CGFloat, CGFloat, CGFloat, Int32)] = [
        // Nothing was filled in, or an edge nobody has seen.
        (0, 0, 0, 0, 0), (41, 892, 1325, 78, 0), (41, 892, 1325, 78, 1), (41, 892, 1325, 78, 5),
        // The edge and the rect do not agree.
        (41, 892, 1325, 78, 3), (0, 58, 56, 884, 2), (0, 58, 56, 884, 4),
        // Not at the display's edge, or not on the display.
        (41, 800, 1325, 78, 2), (200, 892, 1325, 78, 2), (41, 892 + 970, 1325, 78, 2),
        // Too thin, too thick, or taller than long.
        (41, 960, 1325, 10, 2), (41, 400, 1325, 570, 2), (700, 892, 40, 78, 2),
        (.nan, 892, 1325, 78, 2), (41, 892, .infinity, 78, 2), (1366, 892, -1325, 78, 2),
    ]
    for report in reports {
        #expect(state(report.0, report.1, report.2, report.3, report.4) == .unknown, "\(report)")
    }
}

// MARK: - Resting on the Dock

private typealias Geometry = NotchPlacementGeometry

private let large = CGSize(width: 1920, height: 1080)
private let thickness: CGFloat = 80
private let dockEdges: [NotchEdge] = [.bottom, .left, .right]
private let pill = NotchSurfaceMetrics(
    islandSize: CGSize(width: 260, height: 30), notchSize: CGSize(width: 272, height: 30), sideEar: 6
)
private let card = NotchSurfaceMetrics(
    islandSize: CGSize(width: 640, height: 226), notchSize: CGSize(width: 684, height: 226), sideEar: 22
)

private func axis(_ edge: NotchEdge) -> CGFloat { edge.isVertical ? large.height : large.width }

/// A Dock whose visible part goes from `start` to `end` along its edge.
private func area(_ edge: NotchEdge, from start: CGFloat, to end: CGFloat, isKnown: Bool = true) throws -> NotchDisplayArea {
    let rect: CGRect, visible: CGRect, orientation: Int32
    switch edge {
    case .left:
        rect = CGRect(x: 0, y: start - 1, width: thickness, height: end - start + 2)
        visible = CGRect(x: thickness, y: 30, width: large.width - thickness, height: large.height - 30)
        orientation = DockPanel.left
    case .right:
        rect = CGRect(x: large.width - thickness, y: start - 1, width: thickness, height: end - start + 2)
        visible = CGRect(x: 0, y: 30, width: large.width - thickness, height: large.height - 30)
        orientation = DockPanel.right
    default:
        rect = CGRect(x: start - 1, y: large.height - thickness, width: end - start + 2, height: thickness)
        visible = CGRect(x: 0, y: 30, width: large.width, height: large.height - 30 - thickness)
        orientation = DockPanel.bottom
    }
    let state = DockPanel.state(reported: rect, orientation: orientation, displaySize: large)
    let area = NotchDisplayArea(size: large, visibleFrame: visible, dock: isKnown ? state : .unknown)
    #expect(area.dockEdge == edge)
    try #require((area.dock != nil) == isKnown)
    return area
}

/// How far the outline is from the display's edge, and the part of the edge it covers.
private func measure(_ frame: CGRect, on edge: NotchEdge) -> (gap: CGFloat, range: ClosedRange<CGFloat>) {
    switch edge {
    case .left: return (frame.minX, frame.minY...frame.maxY)
    case .right: return (large.width - frame.maxX, frame.minY...frame.maxY)
    default: return (large.height - frame.maxY, frame.minX...frame.maxX)
    }
}

private func point(along position: CGFloat, on edge: NotchEdge, depth: CGFloat = 0) -> CGPoint {
    switch edge {
    case .left: return CGPoint(x: depth, y: position)
    case .right: return CGPoint(x: large.width - depth, y: position)
    default: return CGPoint(x: position, y: large.height - depth)
    }
}

private func closed(
    _ position: CGFloat, on edge: NotchEdge, _ area: NotchDisplayArea, mode: NotchDisplayMode = .auto, hint: Bool? = nil
) throws -> NotchClosedPlacement {
    let point = point(along: position, on: edge)
    return try #require(Geometry.closedPlacement(
        record: .init(x: point.x / large.width, y: point.y / large.height, attachedEdge: edge, restsOnDock: hint),
        mode: mode, metrics: pill, area: area, physicalNotch: nil
    ))
}

private func opened(_ closed: NotchClosedPlacement, _ area: NotchDisplayArea) -> NotchExpansion {
    Geometry.expansion(from: closed, cardMetrics: card, area: area, physicalNotch: nil)
}

private let origin = NotchClosedPlacement(
    frame: Geometry.originFrame(displaySize: large, surfaceSize: pill.notchSize), silhouette: .notch(.top)
)

@Test func aHiddenDockBelongsToNoDisplay() {
    func isHidden(_ width: CGFloat, _ height: CGFloat, _ orientation: Int32, y: CGFloat = 970) -> Bool {
        DockPanel.isHidden(reported: CGRect(x: 40, y: y, width: width, height: height), orientation: orientation)
    }
    #expect(isHidden(1325, 0, 2) && isHidden(0, 884, 3) && isHidden(0, 884, 4))
    // It has a thickness, or the numbers make no sense.
    #expect(!isHidden(1325, 78, 2) && !isHidden(0, 884, 2) && !isHidden(1325, 0, 3))
    #expect(!isHidden(0, 0, 2) && !isHidden(1325, 0, 0) && !isHidden(1325, 0, 2, y: .nan))
}

@Test func aDockThickerThanAnyIsNotBelieved() {
    func isPanel(_ thickness: CGFloat) -> Bool {
        if case .panel = state(41, 970 - thickness, 1325, thickness, 2) { return true }
        return false
    }
    #expect(isPanel(152) && isPanel(200))
    #expect(state(41, 970 - 201, 1325, 201, 2) == .unknown)
}

@Test func theDockIsComparedWithTheVisibleFrame() {
    let shown = CGRect(x: 0, y: 30, width: 1408, height: 970 - 30 - 78)
    let hidden = CGRect(x: 0, y: 30, width: 1408, height: 940)
    func agrees(_ state: DockState, _ visible: CGRect) -> Bool { state.agrees(withVisibleFrame: visible, displaySize: display) }
    #expect(agrees(state(41, 892, 1325, 78, 2), shown))
    #expect(agrees(state(41, 890, 1325, 80, 2), shown))
    #expect(!agrees(state(41, 889, 1325, 81, 2), shown))
    #expect(!agrees(state(0, 58, 78, 884, 3), shown))
    #expect(!agrees(.absent, shown))
    #expect(!agrees(.unknown, shown))
    #expect(agrees(.absent, hidden))
    #expect(!agrees(.unknown, hidden))
    #expect(!agrees(state(41, 892, 1325, 78, 2), hidden))
}

@Test func aKnownDockIsFollowedBeforeTheVisibleFrameCatchesUp() {
    let old = CGRect(x: 0, y: 30, width: 1408, height: 970 - 30 - 78)
    let moved = NotchDisplayArea(size: display, visibleFrame: old, dock: state(0, 58, 78, 884, 3))
    #expect(moved.dockEdge == .left && moved.dock != nil)
    #expect(moved.insets == .init(left: 78))
    let gone = NotchDisplayArea(size: display, visibleFrame: old, dock: .absent)
    #expect(gone.dockEdge == nil && gone.dock == nil)
    let unknown = NotchDisplayArea(size: display, visibleFrame: old)
    #expect(unknown.dockEdge == .bottom && unknown.dock == nil)
}

@Test func aDockThatWasRightIsFollowedUntilTheNumbersHaveSettled() {
    var trust = DockTrust(agrees: true)
    let check = trust.dockDidChange()
    #expect(trust.isTrusted)
    // The visible frame is late: it still tells the old place.
    let another = trust.displaysDidChange(agrees: false)
    #expect(trust.isTrusted && another == nil && trust.pending == check)
    trust.settled(check, agrees: true)
    #expect(trust.isTrusted && trust.pending == nil)

    // It may also be there before the time is up.
    let second = trust.dockDidChange()
    let none = trust.displaysDidChange(agrees: true)
    #expect(trust.isTrusted && none == nil && trust.pending == nil)
    trust.settled(second, agrees: false)
    #expect(trust.isTrusted)
}

@Test func aDockThatIsWrongStaysOutUntilItChanges() {
    for start in [true, false] {
        var trust = DockTrust(agrees: start)
        if start {
            let check = trust.dockDidChange()
            trust.settled(check, agrees: false)
        }
        #expect(!trust.isTrusted)
        // Agreeing again is not enough by itself.
        for agrees in [true, false, true] {
            let check = trust.displaysDidChange(agrees: agrees)
            #expect(!trust.isTrusted && check == nil)
        }
        // The next change is a new try, but only counts once compared.
        let check = trust.dockDidChange()
        #expect(!trust.isTrusted)
        trust.settled(check, agrees: true)
        #expect(trust.isTrusted)
    }
}

@Test func everyChangeOfTheDockStartsTheTimeAgain() {
    var trust = DockTrust(agrees: true)
    let first = trust.dockDidChange(), second = trust.dockDidChange()
    #expect(first != second)
    trust.settled(first, agrees: false)
    #expect(trust.isTrusted && trust.pending == second)
    trust.settled(second, agrees: false)
    #expect(!trust.isTrusted)
}

@Test func aDifferenceWithoutANoticeFromTheDockIsLookedInto() throws {
    var trust = DockTrust(agrees: true)
    let found = trust.displaysDidChange(agrees: false)
    let check = try #require(found)
    #expect(trust.isTrusted)
    trust.settled(check, agrees: false)
    #expect(!trust.isTrusted)
}

@Test func aDockThatStartsToHideCallsOffTheComparison() {
    var trust = DockTrust(agrees: true)
    let check = trust.dockDidChange()
    trust.suspend()
    trust.settled(check, agrees: false)
    #expect(trust.isTrusted)
}

@Test func aDockThatHidesByItselfNeverLiftsThePill() throws {
    // Whatever the system reports: here a complete Dock.
    let area = NotchDisplayArea(
        size: display, visibleFrame: CGRect(x: 0, y: 30, width: 1408, height: 970 - 30 - 78),
        dock: state(41, 892, 1325, 78, 2), dockHides: true
    )
    #expect(area.dockEdge == nil && area.dock == nil)
    let placed = try #require(Geometry.closedPlacement(
        record: .init(x: 0.5, y: 0.9, attachedEdge: .bottom, restsOnDock: true), mode: .auto,
        metrics: pill, area: area, physicalNotch: nil
    ))
    #expect(placed.frame.maxY == display.height)
    #expect(placed.frame.width == pill.notchSize.width)
    #expect(placed.dockRest == nil)
}

@Test(arguments: dockEdges) func aPillOnTheDockStaysOnItsStraightPart(edge: NotchEdge) throws {
    let area = try area(edge, from: 300, to: axis(edge) - 300)
    let straight = try #require(area.dock).straightRange
    for position in [axis(edge) / 2, 301, axis(edge) - 301] {
        let placed = try closed(position, on: edge, area)
        let (gap, range) = measure(placed.frame, on: edge)
        #expect(placed.silhouette == .notch(edge))
        #expect(placed.dockRest == .dock)
        #expect(gap == thickness - NotchDisplayArea.dockOverlap)
        #expect(range.lowerBound >= straight.lowerBound && range.upperBound <= straight.upperBound)
    }
}

@Test(arguments: dockEdges) func aPillNextToTheDockUsesTheDisplaysEdge(edge: NotchEdge) throws {
    let length = edge.isVertical ? pill.islandSize.height + 2 * pill.sideEar : pill.notchSize.width
    // Exactly enough room, with the gap, and one point less.
    let enough = try area(edge, from: length + 8, to: axis(edge) - 100)
    let placed = try closed(length / 2, on: edge, enough)
    #expect(placed.dockRest == .beside)
    #expect(measure(placed.frame, on: edge).gap == 0)
    #expect(measure(placed.frame, on: edge).range == 0...length)

    let tight = try area(edge, from: length + 7, to: axis(edge) - 100)
    let pushed = try closed(length / 2, on: edge, tight)
    #expect(pushed.dockRest == .dock)
    #expect(measure(pushed.frame, on: edge).gap == thickness - NotchDisplayArea.dockOverlap)
    #expect(measure(pushed.frame, on: edge).range.lowerBound == tight.dock?.straightRange.lowerBound)
}

@Test(arguments: dockEdges) func aPillLongerThanTheDockFloatsAboveIt(edge: NotchEdge) throws {
    // Long enough to be a Dock, but its straight part is shorter than the pill.
    let middle = axis(edge) / 2, half: CGFloat = edge.isVertical ? 40 : 100
    let area = try area(edge, from: middle - half, to: middle + half)
    var vertical = pill
    if edge.isVertical { vertical.islandSize.height = 60 }
    let point = point(along: middle + 10, on: edge)
    func place(_ mode: NotchDisplayMode) throws -> NotchClosedPlacement {
        try #require(Geometry.closedPlacement(
            record: .init(x: point.x / large.width, y: point.y / large.height, attachedEdge: edge), mode: mode,
            metrics: vertical, area: area, physicalNotch: nil
        ))
    }
    for mode in [NotchDisplayMode.auto, .notch] {
        let placed = try place(mode)
        let (gap, range) = measure(placed.frame, on: edge)
        #expect(placed.silhouette == .island)
        #expect(placed.dockRest == .above)
        #expect(gap == thickness + 6)
        #expect(abs((range.lowerBound + range.upperBound) / 2 - middle) < 0.01)
        let card = opened(placed, area)
        #expect(card.silhouette == .island)
        #expect(measure(card.cardFrame, on: edge).gap == thickness + 6)
    }
    // An island keeps its outline anyway, so it may touch the Dock.
    let island = try place(.island)
    #expect(island.dockRest == .dock)
    #expect(measure(island.frame, on: edge).gap == thickness)
}

@Test(arguments: dockEdges) func thePillChangesSidesOnlyWellPastTheDocksEnd(edge: NotchEdge) throws {
    let area = try area(edge, from: 400, to: axis(edge) - 100)
    func rest(_ position: CGFloat, _ previous: NotchDockRest?) -> NotchDragUpdate {
        Geometry.dragUpdate(
            center: point(along: position, on: edge, depth: 10), previous: .edge(edge), previousDockRest: previous,
            mode: .auto, metrics: pill, area: area, origin: origin
        )
    }
    #expect(rest(399, nil).dockRest == .beside)
    #expect(rest(401, nil).dockRest == .dock)
    #expect(rest(389, .dock).dockRest == .dock)
    #expect(rest(387, .dock).dockRest == .beside)
    #expect(rest(411, .beside).dockRest == .beside)
    #expect(rest(413, .beside).dockRest == .dock)
    // Only the change itself is a jump.
    #expect(rest(387, .dock).passedDockEnd)
    #expect(!rest(387, .beside).passedDockEnd)
    // Until then the pill stays clear of the Dock.
    let (gap, range) = measure(rest(411, .beside).placement.frame, on: edge)
    #expect(gap == 0)
    #expect(range.upperBound <= 400 - 8)
}

@Test(arguments: dockEdges) func aPillPulledPastTheDocksEndComesOffOnceAndStaysAtThePointer(edge: NotchEdge) throws {
    let area = try area(edge, from: 400, to: axis(edge) - 100)
    // The pill's body rests on the Dock's line; the pointer stays at that height.
    let half = (edge.isVertical ? pill.islandSize.width : pill.islandSize.height) / 2
    var anchor = NotchDragAnchor.edge(edge), rest: NotchDockRest? = .dock, changes: [CGFloat] = []
    func drag(to position: CGFloat, depth: CGFloat) -> NotchDragUpdate {
        let update = Geometry.dragUpdate(
            center: point(along: position, on: edge, depth: depth), previous: anchor, previousDockRest: rest,
            mode: .auto, metrics: pill, area: area, origin: origin
        )
        if update.anchor != anchor || update.passedDockEnd { changes.append(position) }
        (anchor, rest) = (update.anchor, update.dockRest)
        return update
    }
    let height = thickness + half
    for position in stride(from: CGFloat(500), through: 200, by: -1) {
        let update = drag(to: position, depth: height)
        if position >= 388 {
            #expect(update.placement.silhouette == .notch(edge) && anchor == .edge(edge))
        } else {
            #expect(update.placement.silhouette == .island && anchor == .free)
            #expect(measure(update.placement.frame, on: edge).gap == height - half)
        }
    }
    #expect(changes == [387])

    // Released here, it stays here.
    let released = drag(to: 200, depth: height)
    let record = try #require(Geometry.releaseRecord(released, mode: .auto, metrics: pill, area: area, physicalNotch: nil))
    #expect(record.attachedEdge == nil && record.restsOnDock == nil)
    let shown = Geometry.closedPlacement(record: record, mode: .auto, metrics: pill, area: area, physicalNotch: nil)
    let place = try #require(shown).frame
    #expect(abs(place.midX - released.placement.frame.midX) < 0.01 && abs(place.midY - released.placement.frame.midY) < 0.01)

    // Down to the display's edge it holds on again, and back over the Dock as well.
    #expect(drag(to: 200, depth: half + 13).anchor == .free)
    let beside = drag(to: 200, depth: half + 12)
    #expect(beside.anchor == .edge(edge) && measure(beside.placement.frame, on: edge).gap == 0)
    _ = drag(to: 200, depth: height)
    changes = []
    for position in stride(from: CGFloat(200), through: 700, by: 1) { _ = drag(to: position, depth: height) }
    #expect(changes.count == 1 && anchor == .edge(edge) && rest == .dock)
}

@Test func anIslandNextToTheDockCannotSlideOverIt() throws {
    let area = try area(.bottom, from: 400, to: 1500)
    for y in stride(from: CGFloat(900), through: 1080, by: 5) {
        for x in stride(from: CGFloat(0), through: 1920, by: 20) {
            let update = Geometry.dragUpdate(
                center: CGPoint(x: x, y: y), previous: .free, mode: .island, metrics: pill, area: area, origin: origin
            )
            #expect(!Geometry.overlaps(update.placement.frame, CGRect(x: 400, y: 1000, width: 1100, height: 80)), "\(x) \(y)")
        }
    }
}

@Test(arguments: dockEdges) func theCardTouchesTheDockOnlyWhereItFits(edge: NotchEdge) throws {
    let long = try area(edge, from: 20, to: axis(edge) - 20)
    let onDock = opened(try closed(axis(edge) / 2, on: edge, long), long)
    #expect(onDock.silhouette == .notch(edge))
    #expect(measure(onDock.cardFrame, on: edge).gap == thickness - NotchDisplayArea.dockOverlap)

    // The pill fits on this Dock, the card does not.
    let half: CGFloat = edge.isVertical ? 110 : 250, middle = axis(edge) / 2
    let short = try area(edge, from: middle - half, to: middle + half)
    let small = try closed(middle, on: edge, short)
    #expect(small.silhouette == .notch(edge))
    let card = opened(small, short)
    #expect(card.silhouette == .island)
    #expect(measure(card.cardFrame, on: edge).gap == thickness + 6)
}

@Test func theCardOfAPillNextToTheDockLeavesTheDockAlone() throws {
    let narrow = try area(.bottom, from: 400, to: 1500)
    let small = opened(try closed(100, on: .bottom, narrow), narrow)
    #expect(small.silhouette == .island)
    #expect(small.cardFrame.maxY == 1080 - thickness - 6)
    #expect(small.cardFrame.minX >= 0)

    let wide = try area(.bottom, from: 800, to: 1500)
    let large = opened(try closed(200, on: .bottom, wide), wide)
    #expect(large.silhouette == .notch(.bottom))
    #expect(large.cardFrame.maxY == 1080)
    #expect(large.cardFrame.maxX <= 800 - 8)
}

@Test(arguments: dockEdges) func losingTheDocksEndsDoesNotMoveThePill(edge: NotchEdge) throws {
    let known = try area(edge, from: 400, to: axis(edge) - 100)
    let unknown = try area(edge, from: 400, to: axis(edge) - 100, isKnown: false)
    for (position, rest) in [(CGFloat(150), NotchDockRest.beside), (axis(edge) / 2, .dock)] {
        let update = Geometry.dragUpdate(
            center: point(along: position, on: edge, depth: 5), previous: .free, mode: .auto, metrics: pill,
            area: known, origin: origin
        )
        #expect(update.placement.dockRest == rest)
        let record = try #require(Geometry.releaseRecord(
            update, mode: .auto, metrics: pill, area: known, physicalNotch: nil
        ))
        #expect(record.restsOnDock == (rest == .dock))
        let frames = [known, unknown].map {
            Geometry.closedPlacement(record: record, mode: .auto, metrics: pill, area: $0, physicalNotch: nil)
        }
        #expect(frames[0] == frames[1])
        #expect(frames[0]?.frame == update.placement.frame)
    }
}

@Test func theHintIsOnlyStoredWhenTheDocksEndsAreKnown() throws {
    func hint(_ area: NotchDisplayArea, _ center: CGPoint) throws -> Bool? {
        let update = Geometry.dragUpdate(
            center: center, previous: .free, mode: .auto, metrics: pill, area: area, origin: origin
        )
        return try #require(Geometry.releaseRecord(
            update, mode: .auto, metrics: pill, area: area, physicalNotch: nil
        )).restsOnDock
    }
    let low = CGPoint(x: 150, y: 1075)
    #expect(try hint(area(.bottom, from: 400, to: 1500), low) == false)
    // The ends are unknown, the Dock is hidden, or it is on another edge.
    #expect(try hint(area(.bottom, from: 400, to: 1500, isKnown: false), low) == nil)
    #expect(try hint(NotchDisplayArea(size: large), low) == nil)
    #expect(try hint(area(.left, from: 400, to: 900), CGPoint(x: 1000, y: 1075)) == nil)
    #expect(try hint(area(.bottom, from: 400, to: 1500), CGPoint(x: 900, y: 500)) == nil)

    // Without a hint a pill rests on the Dock, so that a Dock that comes back does not cover it.
    let unknown = try area(.bottom, from: 400, to: 1500, isKnown: false)
    #expect(try closed(150, on: .bottom, unknown).frame.maxY == 1080 - thickness + 3)
    #expect(try closed(150, on: .bottom, unknown, hint: false).frame.maxY == 1080)
}

@Test func recordsFromBeforeTheHintStillLoad() throws {
    let old = Data(#"{"x":0.25,"y":1,"attachedEdge":"bottom"}"#.utf8)
    #expect(try JSONDecoder().decode(NotchPlacementRecord.self, from: old) == .init(x: 0.25, y: 1, attachedEdge: .bottom))
}

// MARK: - Ears and seam on the Dock

@Test(arguments: dockEdges) func theDocksLongerEarsLeaveTheBodyInPlace(edge: NotchEdge) throws {
    let middle = axis(edge) / 2
    // The outline is the same whether or not the Dock's ends are known.
    for isKnown in [true, false] {
        let dock = try area(edge, from: 20, to: axis(edge) - 20, isKnown: isKnown)
        let plain = NotchDisplayArea(size: large, insets: dock.insets, flatSideOverlap: NotchDisplayArea.dockOverlap)
        let placed = try closed(middle, on: edge, dock)
        #expect(placed == (try closed(middle, on: edge, plain)))
        let (_, range) = measure(placed.frame, on: edge)
        let body = edge.length(of: pill.islandSize)
        #expect(range.upperBound - range.lowerBound == body + 24)
        #expect(abs((range.lowerBound + range.upperBound) / 2 - middle) < 0.01)
        #expect(placed.sideEar == (edge.isVertical ? 12 : 0))
        if edge.isVertical { #expect(placed.bodyFrame.height == pill.islandSize.height) }

        let open = opened(placed, dock)
        #expect(edge.length(of: open.cardFrame.size) == edge.length(of: card.islandSize) + 24)
        #expect(open.bodyFrame.size.height == card.islandSize.height)
    }
}

@Test func onlyAFlatSideOnTheDockHasTheLongerEars() throws {
    let area = try area(.bottom, from: 600, to: 1500)
    #expect(try closed(200, on: .bottom, area).frame.width == pill.notchSize.width)
    #expect(try closed(900, on: .left, area).sideEar == pill.sideEar)
    #expect(try closed(1000, on: .bottom, area, mode: .island).frame.size == pill.islandSize)
    #expect(try closed(1000, on: .bottom, area).frame.width == pill.notchSize.width + 12)
}

@Test func earsNeverTakeMoreThanHalfOfALowPill() {
    #expect(NotchSurfaceMetrics.dockEar(height: 30) == 12)
    #expect(NotchSurfaceMetrics.dockEar(height: 226) == 12)
    #expect(NotchSurfaceMetrics.dockEar(height: 18) == 9)
    #expect(NotchSurfaceMetrics.dockEar(height: 0) == 0)
}

@Test func theGlassColorIsGoneWhereTheDockBegins() {
    let stops = DockSeam.stops(depth: 30, line: 3, start: 15, amount: 1)
    #expect(stops.first == .init(location: 0, remaining: 0))
    #expect(stops.last == .init(location: 1, remaining: 1))
    for (previous, next) in zip(stops, stops.dropFirst()) {
        #expect(previous.location <= next.location && previous.remaining <= next.remaining)
    }
    for stop in stops where stop.location * 30 <= 3.0001 { #expect(stop.remaining < 0.0001) }
    for stop in stops where stop.location * 30 >= 14.9999 { #expect(stop.remaining == 1) }
    // Halfway, two thirds are left, not half.
    let middle = stops.first { abs($0.location * 30 - 9) < 0.0001 }
    #expect(abs((middle?.remaining ?? 0) - 0.646) < 0.001)
}

@Test func theSeamKeepsItsLengthInDeeperSurfacesAndFadesInEvenly() {
    let small = DockSeam.stops(depth: 30, line: 3, start: 15, amount: 1)
    let large = DockSeam.stops(depth: 226, line: 3, start: 15, amount: 1)
    for (one, other) in zip(small, large).dropLast() {
        #expect(abs(one.location * 30 - other.location * 226) < 0.0001 && one.remaining == other.remaining)
    }
    #expect(DockSeam.stops(depth: 30, line: 3, start: 15, amount: 0).allSatisfy { $0.remaining == 1 })
    // Sizes on the way in and out of a hidden notch.
    #expect(DockSeam.stops(depth: 0, line: 3, start: 0, amount: 1).isEmpty)
    #expect(DockSeam.stops(depth: 2, line: 3, start: 15, amount: 1).allSatisfy { (0...1).contains($0.location) })
}

private func isBelowHidingDock(_ pill: CGRect, _ edge: NotchEdge?, menuBar: CGFloat = 30) -> Bool {
    DockLayering.isBelowHidingDock(pill: pill, displaySize: display, menuBarHeight: menuBar, dockEdge: edge)
}

@Test func aHidingDockCoversEveryPillItCanReach() {
    // At the bottom edge, 40pt above it, and just out of reach.
    #expect(isBelowHidingDock(CGRect(x: 500, y: 940, width: 200, height: 30), .bottom))
    #expect(isBelowHidingDock(CGRect(x: 500, y: 900, width: 200, height: 30), .bottom))
    #expect(isBelowHidingDock(CGRect(x: 500, y: 781, width: 200, height: 30), .bottom))
    #expect(!isBelowHidingDock(CGRect(x: 500, y: 780, width: 200, height: 30), .bottom))
    // At a side.
    #expect(isBelowHidingDock(CGRect(x: 159, y: 400, width: 200, height: 30), .left))
    #expect(!isBelowHidingDock(CGRect(x: 160, y: 400, width: 200, height: 30), .left))
    #expect(isBelowHidingDock(CGRect(x: 1049, y: 400, width: 200, height: 30), .right))
    #expect(!isBelowHidingDock(CGRect(x: 1048, y: 400, width: 200, height: 30), .right))
    #expect(!isBelowHidingDock(CGRect(x: 0, y: 400, width: 200, height: 30), .bottom))
}

@Test func anUnknownDockEdgeCanBeAnyOfThree() {
    for pill in [
        CGRect(x: 500, y: 940, width: 200, height: 30), CGRect(x: 0, y: 400, width: 200, height: 30),
        CGRect(x: 1208, y: 400, width: 200, height: 30),
    ] { #expect(isBelowHidingDock(pill, nil)) }
    #expect(!isBelowHidingDock(CGRect(x: 500, y: 400, width: 200, height: 30), nil))
}

@Test func aPillOnTheMenuBarStaysAboveIt() {
    #expect(!isBelowHidingDock(CGRect(x: 0, y: 0, width: 200, height: 30), .left))
    #expect(!isBelowHidingDock(CGRect(x: 0, y: 29, width: 200, height: 30), .left))
    #expect(isBelowHidingDock(CGRect(x: 0, y: 30, width: 200, height: 30), .left))
    #expect(!isBelowHidingDock(CGRect(x: 0, y: 0, width: 200, height: 30), .left, menuBar: 0))
}

@Test func magnifiedIconsAreNotCovered() throws {
    let area = NotchDisplayArea(size: display, visibleFrame: .zero, dock: state(241, 892, 925, 78, 2))
    let pill = CGRect(x: 500, y: 865, width: 200, height: 30)
    func magnification(_ pill: CGRect, _ size: CGFloat = 128) -> DockLayering.Magnification? {
        .init(pill: pill, area: area, iconSize: size, menuBarHeight: 30)
    }
    let near = try #require(magnification(pill))
    #expect(near.dock == CGRect(x: 242, y: 892, width: 923, height: 78))
    #expect(near.icons == CGRect(x: 114, y: 819, width: 1179, height: 151))

    // Only the Dock itself enlarges its icons; after that the pointer may follow one of them.
    let onDock = CGPoint(x: 600, y: 930), onIcon = CGPoint(x: 600, y: 850), above = CGPoint(x: 600, y: 800)
    #expect(near.isBelow(pointer: onDock, wasBelow: false))
    #expect(!near.isBelow(pointer: onIcon, wasBelow: false))
    #expect(near.isBelow(pointer: onIcon, wasBelow: true))
    #expect(!near.isBelow(pointer: above, wasBelow: true))
    #expect(near.isBelow(pointer: CGPoint(x: 600, y: 970), wasBelow: false))
    #expect(!near.isBelow(pointer: CGPoint(x: 100, y: 930), wasBelow: false))

    // Out of reach, or next to the Dock.
    #expect(magnification(CGRect(x: 500, y: 780, width: 200, height: 30)) == nil)
    #expect(magnification(CGRect(x: 0, y: 940, width: 100, height: 30)) == nil)
    // Icons smaller than the Dock's own do not make it smaller.
    #expect(magnification(pill, 16)?.icons.height == 78)
    #expect(magnification(pill, .nan)?.icons == near.icons)
}

@Test func magnificationNeedsADockThatIsShown() {
    let pill = CGRect(x: 500, y: 865, width: 200, height: 30)
    let hidden = NotchDisplayArea(
        size: display, visibleFrame: CGRect(x: 0, y: 30, width: 1408, height: 862), dock: .unknown, dockHides: true
    )
    #expect(DockLayering.Magnification(pill: pill, area: hidden, iconSize: 128, menuBarHeight: 30) == nil)
    // Where only the line is known, the Dock can be anywhere along it.
    let line = NotchDisplayArea(size: display, visibleFrame: CGRect(x: 0, y: 30, width: 1408, height: 862))
    #expect(DockLayering.Magnification(pill: pill, area: line, iconSize: 128, menuBarHeight: 30)?.dock.width == 1408)
}

@Test func aSideDockIsMagnifiedSideways() throws {
    for (state, dock, icons) in [
        (state(0, 258, 56, 484, 3), CGRect(x: 0, y: 259, width: 56, height: 482), CGRect(x: 0, y: 159, width: 123, height: 682)),
        (state(1352, 258, 56, 484, 4), CGRect(x: 1352, y: 259, width: 56, height: 482), CGRect(x: 1285, y: 159, width: 123, height: 682)),
    ] {
        let area = NotchDisplayArea(size: display, visibleFrame: .zero, dock: state)
        let pill = CGRect(x: dock.minX == 0 ? 53 : 1155, y: 400, width: 200, height: 30)
        let zones = try #require(DockLayering.Magnification(pill: pill, area: area, iconSize: 100, menuBarHeight: 30))
        #expect(zones.dock == dock)
        #expect(zones.icons == icons)
        // The menu bar would cover it.
        let top = CGRect(x: pill.minX, y: 0, width: 200, height: 30)
        #expect(DockLayering.Magnification(pill: top, area: area, iconSize: 100, menuBarHeight: 30) == nil)
    }
}

@Test func earsEndOnTheVisibleEdgeOfTheDock() throws {
    for state in [state(41, 892, 1325, 78, 2), state(0, 58, 56, 884, 3), state(1351, 59, 57, 881, 4)] {
        guard case .panel(let dock) = state else {
            Issue.record("\(state)")
            continue
        }
        let visibleEdge = switch dock.edge {
        case .left: dock.frame.maxX
        case .right: display.width - dock.frame.minX
        default: display.height - dock.frame.minY
        }
        #expect(visibleEdge == dock.thickness - NotchDisplayArea.dockOverlap + NotchDisplayArea.dockTuck)
    }
}

// MARK: - Dropping files

private func dropRegion(
    _ frame: CGRect, _ rest: NotchDockRest?, _ area: NotchDisplayArea, isBelowDock: Bool = false
) -> CGRect {
    NotchPlacementGeometry.dropRegion(
        closed: .init(frame: frame, silhouette: .island, dockRest: rest), area: area,
        openSize: CGSize(width: 640, height: 226), isBelowDock: isBelowDock
    )
}

@Test func filesForTheDockDoNotOpenTheNotch() {
    let area = NotchDisplayArea(size: display, visibleFrame: .zero, dock: state(361, 922, 686, 48, 2))
    let onDock = CGRect(x: 600, y: 895, width: 200, height: 30)
    // On the Dock, floating above it, and next to it.
    #expect(dropRegion(onDock, .dock, area) == CGRect(x: 580, y: 875, width: 240, height: 47))
    #expect(dropRegion(CGRect(x: 600, y: 886, width: 200, height: 30), .above, area)
        == CGRect(x: 580, y: 866, width: 240, height: 56))
    #expect(dropRegion(CGRect(x: 144, y: 940, width: 210, height: 30), .beside, area)
        == CGRect(x: 124, y: 920, width: 238, height: 50))
    #expect(dropRegion(CGRect(x: 1054, y: 940, width: 210, height: 30), .beside, area)
        == CGRect(x: 1046, y: 920, width: 238, height: 50))
    // Below the Dock only the pill itself counts.
    #expect(dropRegion(onDock, .dock, area, isBelowDock: true) == onDock)
    // Away from it nothing changes.
    #expect(dropRegion(CGRect(x: 600, y: 400, width: 200, height: 30), nil, area)
        == CGRect(x: 580, y: 380, width: 240, height: 70))
}

@Test func filesStayOutOfADockThatIsOnlyKnownAsALine() {
    let area = NotchDisplayArea(size: display, visibleFrame: CGRect(x: 0, y: 30, width: 1408, height: 892))
    #expect(dropRegion(CGRect(x: 600, y: 895, width: 200, height: 30), .dock, area)
        == CGRect(x: 580, y: 875, width: 240, height: 47))
    let beside = CGRect(x: 0, y: 940, width: 200, height: 30)
    #expect(dropRegion(beside, .beside, area) == beside)
}

@Test func aSideDockKeepsItsFiles() {
    let left = NotchDisplayArea(size: display, visibleFrame: .zero, dock: state(0, 58, 56, 884, 3))
    #expect(dropRegion(CGRect(x: 53, y: 400, width: 200, height: 42), .dock, left)
        == CGRect(x: 56, y: 380, width: 217, height: 82))
    let right = NotchDisplayArea(size: display, visibleFrame: .zero, dock: state(1352, 58, 56, 884, 4))
    #expect(dropRegion(CGRect(x: 1155, y: 400, width: 200, height: 42), .dock, right)
        == CGRect(x: 1135, y: 380, width: 217, height: 82))
}
