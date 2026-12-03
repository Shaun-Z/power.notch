import Foundation
import Testing
@testable import AIUsageCore

// TASK-026 — ad-hoc `ai-usage-daily-ledger.json` path (RC2).
//
// The live bug: `AIUsageHistoryCollector.ledgerFileURL()` called
// `containerURL(forSecurityApplicationGroupIdentifier:)` unconditionally. In an ad-hoc build the App Group is not
// team-prefixed, so the call hands back `~/Library/Group Containers/com.powernotch.app/` - a path that does not
// exist - and every ledger write was silently dropped. Nothing failed; spend simply stopped accumulating.
//
// The sibling `payloadFileURL` already takes injected `groupContainer:`/`homeDirectory:` closures, which is what
// makes "never called" a testable claim rather than a code-reading claim.
//
// Landed signing (Developer, in flight):
//   AIUsageWidgetSharedConstants.ledgerFileURL(groupID:homeDirectory:applicationSupportDirectory:groupContainer:)
//   AIUsageWidgetSharedConstants.legacyLedgerFileURL(homeDirectory:applicationSupportDirectory:)
// Note the Application Support directory is an EXPLICIT parameter, which is what makes the fallback path
// assertable without touching the real user's filesystem.
private enum LedgerPath {
    static func url(
        groupID: String,
        home: URL?,
        applicationSupport: URL?,
        groupContainer: @escaping (String) -> URL?
    ) -> URL? {
        AIUsageWidgetSharedConstants.ledgerFileURL(
            groupID: groupID,
            homeDirectory: home,
            applicationSupportDirectory: applicationSupport,
            groupContainer: groupContainer
        )
    }

    static func legacyURL(home: URL?, applicationSupport: URL?) -> URL? {
        AIUsageWidgetSharedConstants.legacyLedgerFileURL(
            homeDirectory: home, applicationSupportDirectory: applicationSupport
        )
    }
}

private let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
private let applicationSupport = home.appendingPathComponent("Library/Application Support", isDirectory: true)
private let fallbackPath = applicationSupport.appendingPathComponent("powerNotch/ai-usage-daily-ledger.json").path

/// Records every group ID the production code asks the group-container API for, so "was never called" can be
/// asserted directly instead of inferred.
private final class GroupContainerSpy: @unchecked Sendable {
    private(set) var requested: [String] = []
    var provider: (String) -> URL?
    init(provider: @escaping (String) -> URL? = { _ in nil }) { self.provider = provider }
    func call(_ groupID: String) -> URL? {
        requested.append(groupID)
        return provider(groupID)
    }
}

struct WidgetLedgerPathTests {
    @Test func anAdHocGroupNeverTouchesTheGroupContainer() {
        let spy = GroupContainerSpy { _ in URL(fileURLWithPath: "/should/not/be/used") }
        let url = LedgerPath.url(groupID: "com.powernotch.app", home: home, applicationSupport: applicationSupport, groupContainer: spy.call)
        #expect(spy.requested.isEmpty, "groupContainer was called for an ad-hoc group: \(spy.requested)")
        #expect(url?.path == fallbackPath, "path is \(url?.path ?? "nil"), expected \(fallbackPath)")
    }

    @Test func anUnexpandedTeamPrefixAlsoFallsBack() {
        let spy = GroupContainerSpy { _ in URL(fileURLWithPath: "/should/not/be/used") }
        let url = LedgerPath.url(
            groupID: "$(TeamIdentifierPrefix)com.powernotch.app", home: home,
            applicationSupport: applicationSupport, groupContainer: spy.call
        )
        #expect(spy.requested.isEmpty, "groupContainer was called for an unexpanded prefix: \(spy.requested)")
        #expect(url?.path == fallbackPath, "path is \(url?.path ?? "nil")")
    }

    @Test func aTeamPrefixedGroupUsesTheContainer() {
        let container = URL(fileURLWithPath: "/Users/tester/Library/Group Containers/ABCDE12345.com.powernotch.app", isDirectory: true)
        let spy = GroupContainerSpy { _ in container }
        let url = LedgerPath.url(groupID: "ABCDE12345.com.powernotch.app", home: home,
                                 applicationSupport: applicationSupport, groupContainer: spy.call)
        #expect(spy.requested == ["ABCDE12345.com.powernotch.app"], "groupContainer was not consulted: \(spy.requested)")
        #expect(url?.path == container.appendingPathComponent("ai-usage-daily-ledger.json").path,
                "path is \(url?.path ?? "nil")")
    }

    @Test func aTeamPrefixedGroupWithNoContainerStillFallsBack() {
        let spy = GroupContainerSpy { _ in nil }
        let url = LedgerPath.url(groupID: "ABCDE12345.com.powernotch.app", home: home,
                                 applicationSupport: applicationSupport, groupContainer: spy.call)
        #expect(url?.path == fallbackPath,
                "a nil container produced \(url?.path ?? "nil") instead of the Application Support fallback")
    }

    @Test func withoutApplicationSupportThereIsNoPath() {
        let spy = GroupContainerSpy { _ in nil }
        let url = LedgerPath.url(groupID: "com.powernotch.app", home: nil,
                                 applicationSupport: nil, groupContainer: spy.call)
        #expect(url == nil, "a path was invented without an Application Support directory: \(url?.path ?? "nil")")
    }

    /// The legacy fallback has its own seam, so it can be asserted directly rather than through the collector.
    @Test func theLegacyURLPointsAtTheApplicationSupportRoot() {
        let legacy = LedgerPath.legacyURL(home: home, applicationSupport: applicationSupport)
        #expect(legacy?.path == applicationSupport.appendingPathComponent("ai-usage-daily-ledger.json").path,
                "legacy path is \(legacy?.path ?? "nil")")
        #expect(legacy?.path.contains("Group Containers") == false, "the legacy path is inside a group container")
    }

    /// The regression that matters: with an ad-hoc group the resolved path must be one the app can actually write,
    /// i.e. under Application Support rather than a group container that does not exist.
    @Test func theFallbackPathLivesUnderTheAppSupportPowerNotchDirectory() {
        let spy = GroupContainerSpy { _ in nil }
        let url = LedgerPath.url(groupID: "com.powernotch.app", home: home, applicationSupport: applicationSupport, groupContainer: spy.call)
        let path = try? #require(url?.path)
        #expect(path?.contains("/Library/Application Support/powerNotch/") == true,
                "fallback is not inside Application Support/powerNotch: \(path ?? "nil")")
        #expect(path?.hasSuffix("ai-usage-daily-ledger.json") == true, "file name is wrong: \(path ?? "nil")")
        #expect(path?.contains("Group Containers") == false, "fallback still points at a group container: \(path ?? "nil")")
    }
}
