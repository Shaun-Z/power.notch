import SwiftUI
import Testing
@testable import MediaCore

private let display = CGSize(width: 1408, height: 970)
private let fusableEdges: [NotchEdge] = [.bottom, .left, .right]

private func dock(_ edge: NotchEdge) throws -> DockPanel {
    let rect: CGRect, orientation: Int32
    switch edge {
    case .left: (rect, orientation) = (CGRect(x: 0, y: 60, width: 78, height: 880), DockPanel.left)
    case .right: (rect, orientation) = (CGRect(x: 1330, y: 60, width: 78, height: 880), DockPanel.right)
    default: (rect, orientation) = (CGRect(x: 40, y: 892, width: 1328, height: 78), DockPanel.bottom)
    }
    guard case .panel(let panel) = DockPanel.state(reported: rect, orientation: orientation, displaySize: display)
    else { throw CancellationError() }
    return panel
}

/// Where the app puts a notch whose middle is at `center` along the edge.
private func notch(_ edge: NotchEdge, center: CGFloat) -> CGRect {
    switch edge {
    case .left: return CGRect(x: 75, y: center - 27, width: 260, height: 54)
    case .right: return CGRect(x: 1333 - 260, y: center - 27, width: 260, height: 54)
    default: return CGRect(x: center - 142, y: 895 - 30, width: 284, height: 30)
    }
}

/// A notch with 12pt ears that end in a point, like the one the app draws.
private func notchOutline(in rect: CGRect, edge: NotchEdge) -> Path {
    let size = edge.isVertical ? CGSize(width: rect.height, height: rect.width) : rect.size
    var path = Path()
    let ear: CGFloat = 12, corner = min(14, size.height - ear)
    path.move(to: .zero)
    path.addCurve(to: CGPoint(x: ear, y: ear), control1: CGPoint(x: ear * 0.68, y: 0), control2: CGPoint(x: ear, y: ear * 0.32))
    path.addLine(to: CGPoint(x: ear, y: size.height - corner))
    path.addQuadCurve(to: CGPoint(x: ear + corner, y: size.height), control: CGPoint(x: ear, y: size.height))
    path.addLine(to: CGPoint(x: size.width - ear - corner, y: size.height))
    path.addQuadCurve(to: CGPoint(x: size.width - ear, y: size.height - corner), control: CGPoint(x: size.width - ear, y: size.height))
    path.addLine(to: CGPoint(x: size.width - ear, y: ear))
    path.addCurve(
        to: CGPoint(x: size.width, y: 0), control1: CGPoint(x: size.width - ear, y: ear * 0.32),
        control2: CGPoint(x: size.width - ear * 0.68, y: 0)
    )
    path.closeSubpath()
    return path.applying(NotchPlacementGeometry.edgeTransform(for: edge, in: rect))
}

private func elements(_ path: Path) -> (moves: Int, closes: Int) {
    var moves = 0, closes = 0
    path.forEach {
        if case .move = $0 { moves += 1 }
        if case .closeSubpath = $0 { closes += 1 }
    }
    return (moves, closes)
}

@Test(arguments: fusableEdges) func theNotchAndTheDockShareOneClosedOutline(edge: NotchEdge) throws {
    let dock = try dock(edge)
    let (start, end) = (dock.straightRange.lowerBound, dock.straightRange.upperBound)
    let half: CGFloat = edge.isVertical ? 27 : 142
    // In the middle, and as far to each end as the straight part allows.
    for center in [(start + end) / 2, start + half, end - half, 500.25] {
        let rect = notch(edge, center: center), shape = notchOutline(in: rect, edge: edge)
        let fusion = try #require(DockFusion(notch: rect, dock: dock))
        let outline = fusion.outline(notchOutline: shape)
        // One piece without holes, so nothing is stroked where the two meet.
        #expect(elements(outline) == (1, 1), "\(center)")
        let expected = rect.union(dock.frame), bounds = outline.boundingRect
        #expect(abs(bounds.minX - expected.minX) < 0.1 && abs(bounds.maxX - expected.maxX) < 0.1)
        #expect(abs(bounds.minY - expected.minY) < 0.1 && abs(bounds.maxY - expected.maxY) < 0.1)

        // Everything inside either outline is inside both, and nothing else is. A path that crosses itself
        // would count some points twice, which the even-odd rule turns into holes.
        let panel = Path(roundedRect: dock.frame, cornerRadius: dock.cornerRadius, style: .continuous)
        for x in stride(from: expected.minX - 2, through: expected.maxX + 2, by: 6.13) {
            for y in stride(from: expected.minY - 2, through: expected.maxY + 2, by: 2.17) {
                let point = CGPoint(x: x, y: y)
                let isInside = shape.contains(point) || panel.contains(point)
                // Joining paths may shift a curve by a hair, so points right on it say nothing.
                let isNearCurve = [(-0.1, 0), (0.1, 0), (0, -0.1), (0, 0.1)].contains { dx, dy in
                    let near = CGPoint(x: x + dx, y: y + dy)
                    return (shape.contains(near) || panel.contains(near)) != isInside
                }
                if isNearCurve { continue }
                #expect(outline.contains(point, eoFill: true) == isInside, "\(point)")
            }
        }
    }
}

@Test(arguments: fusableEdges) func onlyANotchThatTouchesTheDockIsFused(edge: NotchEdge) throws {
    let dock = try dock(edge)
    let rect = notch(edge, center: 480)
    #expect(DockFusion(notch: rect, dock: dock) != nil)
    let away: CGVector = switch edge {
    case .left: CGVector(dx: 1, dy: 0)
    case .right: CGVector(dx: -1, dy: 0)
    default: CGVector(dx: 0, dy: -1)
    }
    #expect(DockFusion(notch: rect.offsetBy(dx: away.dx * 3, dy: away.dy * 3), dock: dock) == nil)
    #expect(DockFusion(notch: rect.offsetBy(dx: away.dx * -10, dy: away.dy * -10), dock: dock) == nil)
    // Past the Dock's end.
    #expect(DockFusion(notch: notch(edge, center: dock.ends.start), dock: dock) == nil)
}

@Test(arguments: fusableEdges) func theLightGetsWeakerOnItsWayAroundTheDock(edge: NotchEdge) throws {
    let dock = try dock(edge), depth: CGFloat = 72
    for center in [CGFloat(480), 300, 700] {
        let fusion = try #require(DockFusion(notch: notch(edge, center: center), dock: dock))
        let near = fusion.nearStops, far = fusion.farStops
        for stops in [near, far] {
            #expect(zip(stops, stops.dropFirst()).allSatisfy { $0.position <= $1.position })
            #expect(stops.first?.position == dock.ends.start && stops.last?.position == dock.ends.end)
        }
        // Full where the ears end, nothing where the notch has its own light.
        #expect(near.map(\.brightness)[1...4] == [1, 0, 0, 1])
        // The same loss per point on every part of the way.
        let loss = (near[1].brightness - near[0].brightness) / (near[1].position - near[0].position)
        #expect(abs(near[0].brightness - far[0].brightness - loss * depth) < 0.0001)
        #expect(abs(near[5].brightness - far[2].brightness - loss * depth) < 0.0001)
        #expect(abs((far[0].brightness - far[1].brightness) - loss * (far[1].position - far[0].position)) < 0.0001)
        #expect(abs((far[2].brightness - far[1].brightness) - loss * (far[2].position - far[1].position)) < 0.0001)
        #expect(far[1].brightness == 0.35)
    }
}
