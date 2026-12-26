import CoreGraphics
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

@Test func theDockQueryIsOnlyUsedWhereItWasChecked() {
    #expect(DockQuerySupport.isVerified(major: 27, minor: 3))
    for (major, minor) in [(15, 0), (15, 7), (26, 0), (26, 3), (27, 0), (27, 2), (27, 4), (28, 0)] {
        #expect(!DockQuerySupport.isVerified(major: major, minor: minor))
    }
}
