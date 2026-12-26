import CoreGraphics
import Testing
@testable import MediaCore

@Test func theDockQueryIsOnlyUsedWhereItIsKnownOrTriedFirst() {
    #expect(DockQuerySupport.support(major: 27, minor: 3) == .verified)
    for minor in [4, 5, 9, 12] { #expect(DockQuerySupport.support(major: 27, minor: minor) == .afterTrial) }
    for (major, minor) in [(15, 0), (15, 6), (26, 3), (26, 4), (26, 7), (27, 0), (27, 2), (28, 0), (28, 3), (28, 4), (29, 4)] {
        #expect(DockQuerySupport.support(major: major, minor: minor) == .unsupported, "\(major).\(minor)")
    }
}

@Test func aTrialCountsForOneSystemBuildAndAppVersion() {
    for passed in [true, false] {
        let trial = DockQueryTrial(system: "27E1", app: "3.0 (1)", passed: passed)
        #expect(trial.result(system: "27E1", app: "3.0 (1)") == passed)
        #expect(trial.result(system: "27E2", app: "3.0 (1)") == nil)
        #expect(trial.result(system: "27E1", app: "3.0 (2)") == nil)
    }
}

@Test func aTrialPassesWithAnUsableRect() {
    let main = CGRect(x: 0, y: 0, width: 1408, height: 970), above = CGRect(x: -200, y: -1080, width: 1920, height: 1080)
    func passes(_ rect: CGRect, _ displays: [CGRect], orientation: Int32 = DockPanel.bottom) -> Bool? {
        DockQueryTrial.passes(.reply(.init(rect: rect, orientation: orientation)), displays: displays)
    }
    let dock = CGRect(x: 41, y: 892, width: 1325, height: 78)
    #expect(passes(dock, [main]) == true)
    #expect(passes(dock, [above, main]) == true)
    #expect(passes(CGRect(x: 100, y: -78, width: 1000, height: 78), [main, above]) == true)
    // Hidden.
    #expect(passes(CGRect(x: 41, y: 970, width: 1325, height: 0), [main]) == true)

    #expect(passes(dock, [above]) == false)
    #expect(passes(dock, [main], orientation: 0) == false)
    #expect(passes(.zero, [main]) == false)
    #expect(passes(CGRect(x: CGFloat.nan, y: 892, width: 1325, height: 78), [main]) == false)
}

@Test func onlyACrashOrAFailedCallTurnsTheQueryOff() {
    let displays = [CGRect(x: 0, y: 0, width: 1408, height: 970)]
    #expect(DockQueryTrial.passes(.crashed, displays: displays) == false)
    #expect(DockQueryTrial.passes(.reply(nil), displays: displays) == false)
    #expect(DockQueryTrial.passes(.none, displays: displays) == nil)
}

@Test func aReplySurvivesTheWayFromTheHelper() {
    let reply = DockQuery.Reply(rect: CGRect(x: -41.5, y: 892, width: 1325, height: 78), orientation: 3)
    #expect(DockQuery.Reply(numbers: reply.numbers) == reply)
    for numbers in [[], [1, 2, 3, 4], [1, 2, 3, 4, 2.5], [1, 2, 3, 4, .nan], [1, 2, 3, 4, 1e12], [1, 2, 3, 4, 2, 6]] {
        #expect(DockQuery.Reply(numbers: numbers) == nil)
    }
}
