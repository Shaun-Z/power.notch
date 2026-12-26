import CoreGraphics
import Foundation
import Testing
@testable import MediaCore

private typealias Geometry = NotchPlacementGeometry

private let display = CGSize(width: 1408, height: 970)
private let dockEdges: [NotchEdge] = [.bottom, .left, .right]
private let pill = NotchSurfaceMetrics(
    islandSize: CGSize(width: 260, height: 30), notchSize: CGSize(width: 272, height: 30), sideEar: 6
)
private let card = NotchSurfaceMetrics(
    islandSize: CGSize(width: 640, height: 226), notchSize: CGSize(width: 684, height: 226), sideEar: 22
)

private func length(_ edge: NotchEdge) -> CGFloat { edge.length(of: display) }

/// A display where the system keeps `thickness` free for a Dock as long as its edge. `DockSpanTests` has shorter ones.
private func area(_ edge: NotchEdge, _ thickness: CGFloat, dockHides: Bool = false) -> NotchDisplayArea {
    var visible = CGRect(x: 0, y: 30, width: display.width, height: display.height - 30)
    switch edge {
    case .left:
        visible.origin.x += thickness
        visible.size.width -= thickness
    case .right: visible.size.width -= thickness
    default: visible.size.height -= thickness
    }
    var area = NotchDisplayArea(size: display, visibleFrame: visible, dockHides: dockHides)
    area.dockSpan = area.dockEdge.map { DockSpan(straight: 0...length($0)) }
    return area
}

/// How far the outline is from the display's edge, and the part of the edge it covers.
private func measure(_ frame: CGRect, on edge: NotchEdge) -> (gap: CGFloat, range: ClosedRange<CGFloat>) {
    switch edge {
    case .left: return (frame.minX, frame.minY...frame.maxY)
    case .right: return (display.width - frame.maxX, frame.minY...frame.maxY)
    default: return (display.height - frame.maxY, frame.minX...frame.maxX)
    }
}

private func point(along position: CGFloat, on edge: NotchEdge, depth: CGFloat = 0) -> CGPoint {
    switch edge {
    case .left: return CGPoint(x: depth, y: position)
    case .right: return CGPoint(x: display.width - depth, y: position)
    default: return CGPoint(x: position, y: display.height - depth)
    }
}

private func closed(
    _ position: CGFloat, on edge: NotchEdge, _ area: NotchDisplayArea, mode: NotchDisplayMode = .auto
) throws -> NotchClosedPlacement {
    let point = point(along: position, on: edge)
    return try #require(Geometry.closedPlacement(
        record: .init(x: point.x / display.width, y: point.y / display.height, attachedEdge: edge),
        mode: mode, metrics: pill, area: area, physicalNotch: nil
    ))
}

// MARK: - The Dock's line

@Test(arguments: dockEdges) func aPillRestsOnTheLineOfAShownDock(edge: NotchEdge) throws {
    for (thickness, isDock) in [(CGFloat(15), false), (16, true), (78, true)] {
        let area = area(edge, thickness)
        #expect(area.dockEdge == (isDock ? edge : nil))
        let placed = try closed(length(edge) / 2, on: edge, area)
        #expect(placed.silhouette == .notch(edge) && placed.isOnDock == isDock)
        #expect(measure(placed.frame, on: edge).gap == (isDock ? thickness - NotchDisplayArea.dockOverlap : 0))
        // The other edges stay the display's own.
        for other in dockEdges where other != edge {
            let placed = try closed(length(other) / 2, on: other, area)
            #expect(!placed.isOnDock && measure(placed.frame, on: other).gap == 0)
        }
    }
}

@Test(arguments: dockEdges) func aDockThatHidesByItselfNeverLiftsThePill(edge: NotchEdge) throws {
    // Whatever the system still keeps free for it.
    for thickness in [CGFloat(0), 4, 78] {
        let area = area(edge, thickness, dockHides: true)
        #expect(area.dockEdge == nil)
        let placed = try closed(length(edge) / 2, on: edge, area)
        #expect(!placed.isOnDock && measure(placed.frame, on: edge).gap == 0)
        #expect(edge.isVertical ? placed.sideEar == pill.sideEar : placed.frame.width == pill.notchSize.width)
    }
}

/// Entering full screen and leaving it again: the Dock hides, and the system may still keep its space free.
@Test(arguments: dockEdges) func aPillReturnsToTheDockAfterFullScreen(edge: NotchEdge) throws {
    for position in [length(edge) / 2, length(edge) * 0.3] {
        let before = try closed(position, on: edge, area(edge, 78))
        for remaining in [CGFloat(78), 0] {
            let during = try closed(position, on: edge, area(edge, remaining, dockHides: true))
            #expect(during.silhouette == .notch(edge) && !during.isOnDock)
            #expect(measure(during.frame, on: edge).gap == 0)
        }
        #expect(before.isOnDock && measure(before.frame, on: edge).gap == 75)
        #expect(try closed(position, on: edge, area(edge, 78)) == before)
    }
}

@Test func aPillDraggedToTheEdgeInFullScreenRestsOnTheDockAfterwards() throws {
    let during = area(.bottom, 78, dockHides: true)
    let origin = NotchClosedPlacement(
        frame: Geometry.originFrame(displaySize: display, surfaceSize: pill.notchSize), silhouette: .notch(.top)
    )
    let update = Geometry.dragUpdate(
        center: CGPoint(x: 700, y: display.height), previous: .free, mode: .auto, metrics: pill, area: during, origin: origin
    )
    #expect(update.placement.frame.maxY == display.height)
    let record = try #require(Geometry.releaseRecord(
        update, mode: .auto, metrics: pill, area: during, physicalNotch: nil
    ))
    let after = try #require(Geometry.closedPlacement(
        record: record, mode: .auto, metrics: pill, area: area(.bottom, 78), physicalNotch: nil
    ))
    #expect(after.isOnDock && after.frame.maxY == display.height - 75)
    #expect(abs(after.frame.midX - 700) < 0.01)
}

/// Coming back from full screen while a glide is still on its way: the pill must be in its place before it shows.
@Test func aPillThatCannotBeSeenNeverGlides() {
    for isGliding in [false, true] {
        func reaction(disappearing: Bool = false, hidden: Bool = false, dragging: Bool = false) -> NotchPlaceChange {
            .reaction(isDisappearing: disappearing, isHidden: hidden, isGliding: isGliding, isDragging: dragging)
        }
        #expect(reaction(disappearing: true, hidden: true) == .wait)
        #expect(reaction(hidden: true) == .jump)
        #expect(reaction() == (isGliding ? .leaveToGlide : .glide))
        #expect(reaction(dragging: true) == .drag)
    }
}

@Test(arguments: dockEdges) func aDockThatTakesHalfTheDisplayIsNotBelieved(edge: NotchEdge) {
    let half = (edge.isVertical ? display.width : display.height) / 2
    #expect(area(edge, half).dockEdge == nil)
    #expect(area(edge, half - 1).dockEdge == edge)
}

@Test(arguments: dockEdges) func aPillPulledAlongTheDockStaysOnItsLine(edge: NotchEdge) throws {
    let area = area(edge, 78), half = (edge.isVertical ? pill.islandSize.width : pill.islandSize.height) / 2
    // Pulled further than this past the end of the Dock, the pill lets go.
    let reach = edge.length(of: pill.onDock.outerSize(for: .notch(edge))) / 2 - 24
    let origin = NotchClosedPlacement(
        frame: Geometry.originFrame(displaySize: display, surfaceSize: pill.notchSize), silhouette: .notch(.top)
    )
    let start = edge.isVertical ? CGFloat(200) : reach
    for position in stride(from: length(edge) - reach, through: start, by: -10) {
        for depth in [0, 78 + half] {
            let update = Geometry.dragUpdate(
                center: point(along: position, on: edge, depth: depth), previous: .edge(edge),
                mode: .auto, metrics: pill, area: area, origin: origin
            )
            let (gap, range) = measure(update.placement.frame, on: edge)
            #expect(update.anchor == .edge(edge) && update.placement.isOnDock)
            #expect(gap == 75 && range.lowerBound >= 0 && range.upperBound <= length(edge))
            // Released, it stays there.
            let record = try #require(Geometry.releaseRecord(
                update, mode: .auto, metrics: pill, area: area, physicalNotch: nil
            ))
            let shown = try #require(Geometry.closedPlacement(
                record: record, mode: .auto, metrics: pill, area: area, physicalNotch: nil
            ))
            #expect(abs(shown.frame.midX - update.placement.frame.midX) < 0.01)
            #expect(abs(shown.frame.midY - update.placement.frame.midY) < 0.01)
        }
    }
}

@Test func recordsWithTheFormerDockHintStillLoad() throws {
    for hint in ["", #","restsOnDock":true"#, #","restsOnDock":false"#] {
        let old = Data(#"{"x":0.25,"y":1,"attachedEdge":"bottom"\#(hint)}"#.utf8)
        #expect(try JSONDecoder().decode(NotchPlacementRecord.self, from: old)
            == .init(x: 0.25, y: 1, attachedEdge: .bottom))
    }
}

// MARK: - Ears and seam on the Dock

@Test(arguments: dockEdges) func theDocksLongerEarsLeaveTheBodyInPlace(edge: NotchEdge) throws {
    let middle = length(edge) / 2, dock = area(edge, 78)
    let placed = try closed(middle, on: edge, dock)
    let (_, range) = measure(placed.frame, on: edge)
    #expect(range.upperBound - range.lowerBound == edge.length(of: pill.islandSize) + 24)
    #expect(abs((range.lowerBound + range.upperBound) / 2 - middle) < 0.01)
    #expect(placed.sideEar == (edge.isVertical ? 12 : 0))
    if edge.isVertical { #expect(placed.bodyFrame.height == pill.islandSize.height) }

    let open = Geometry.expansion(from: placed, cardMetrics: card, area: dock, physicalNotch: nil)
    #expect(open.silhouette == .notch(edge))
    #expect(measure(open.cardFrame, on: edge).gap == 78 - NotchDisplayArea.dockOverlap)
    #expect(edge.length(of: open.cardFrame.size) == edge.length(of: card.islandSize) + 24)
    #expect(open.bodyFrame.size.height == card.islandSize.height)
    // An island has no ears.
    #expect(try closed(middle, on: edge, dock, mode: .island).frame.size == pill.islandSize)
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

// MARK: - Below the Dock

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
    let area = area(.bottom, 78)
    let pill = CGRect(x: 500, y: 865, width: 200, height: 30)
    func magnification(_ pill: CGRect, _ size: CGFloat = 128) -> DockLayering.Magnification? {
        .init(pill: pill, area: area, iconSize: size, menuBarHeight: 30)
    }
    let near = try #require(magnification(pill))
    #expect(near.dock == CGRect(x: 0, y: 892, width: 1408, height: 78))
    #expect(near.icons == CGRect(x: 0, y: 819, width: 1408, height: 151))

    // Only the Dock itself enlarges its icons; after that the pointer may follow one of them.
    let onDock = CGPoint(x: 600, y: 930), onIcon = CGPoint(x: 600, y: 850), above = CGPoint(x: 600, y: 800)
    #expect(near.isBelow(pointer: onDock, wasBelow: false))
    #expect(!near.isBelow(pointer: onIcon, wasBelow: false))
    #expect(near.isBelow(pointer: onIcon, wasBelow: true))
    #expect(!near.isBelow(pointer: above, wasBelow: true))
    #expect(near.isBelow(pointer: CGPoint(x: 600, y: 970), wasBelow: false))
    // The Dock may be anywhere along its edge.
    #expect(near.isBelow(pointer: CGPoint(x: 100, y: 930), wasBelow: false))

    // Out of reach.
    #expect(magnification(CGRect(x: 500, y: 780, width: 200, height: 30)) == nil)
    // Icons smaller than the Dock's own do not make it smaller.
    #expect(magnification(pill, 16)?.icons.height == 78)
    #expect(magnification(pill, .nan)?.icons == near.icons)
}

@Test func magnificationNeedsADockThatIsShown() {
    let pill = CGRect(x: 500, y: 865, width: 200, height: 30)
    for area in [area(.bottom, 78, dockHides: true), area(.bottom, 0)] {
        #expect(DockLayering.Magnification(pill: pill, area: area, iconSize: 128, menuBarHeight: 30) == nil)
    }
}

@Test func aSideDockIsMagnifiedSideways() throws {
    for (edge, dock, icons) in [
        (NotchEdge.left, CGRect(x: 0, y: 0, width: 56, height: 970), CGRect(x: 0, y: 0, width: 123, height: 970)),
        (.right, CGRect(x: 1352, y: 0, width: 56, height: 970), CGRect(x: 1285, y: 0, width: 123, height: 970)),
    ] {
        let area = area(edge, 56)
        let pill = CGRect(x: edge == .left ? 53 : 1155, y: 400, width: 200, height: 30)
        let zones = try #require(DockLayering.Magnification(pill: pill, area: area, iconSize: 100, menuBarHeight: 30))
        #expect(zones.dock == dock)
        #expect(zones.icons == icons)
        // The menu bar would cover it.
        let top = CGRect(x: pill.minX, y: 0, width: 200, height: 30)
        #expect(DockLayering.Magnification(pill: top, area: area, iconSize: 100, menuBarHeight: 30) == nil)
    }
}

// MARK: - Dropping files

private func dropRegion(_ frame: CGRect, _ area: NotchDisplayArea, isBelowDock: Bool = false) -> CGRect {
    Geometry.dropRegion(
        closed: .init(frame: frame, silhouette: .island), area: area,
        openSize: CGSize(width: 640, height: 226), isBelowDock: isBelowDock
    )
}

@Test func filesForTheDockDoNotOpenTheNotch() {
    let bottom = area(.bottom, 48)
    let onDock = CGRect(x: 600, y: 895, width: 200, height: 30)
    // On the Dock, and floating near it.
    #expect(dropRegion(onDock, bottom) == CGRect(x: 580, y: 875, width: 240, height: 47))
    #expect(dropRegion(CGRect(x: 600, y: 886, width: 200, height: 30), bottom)
        == CGRect(x: 580, y: 866, width: 240, height: 56))
    // Below the Dock only the pill itself counts.
    #expect(dropRegion(onDock, bottom, isBelowDock: true) == onDock)
    // Away from it nothing changes.
    #expect(dropRegion(CGRect(x: 600, y: 400, width: 200, height: 30), bottom)
        == CGRect(x: 580, y: 380, width: 240, height: 70))

    #expect(dropRegion(CGRect(x: 53, y: 400, width: 200, height: 42), area(.left, 56))
        == CGRect(x: 56, y: 380, width: 217, height: 82))
    #expect(dropRegion(CGRect(x: 1155, y: 400, width: 200, height: 42), area(.right, 56))
        == CGRect(x: 1135, y: 380, width: 217, height: 82))
}
