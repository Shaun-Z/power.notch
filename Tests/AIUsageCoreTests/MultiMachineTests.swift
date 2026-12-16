//
//  MultiMachineTests.swift  [DRAFT for TASK-017 — verification/drafts/t17, wired to the planned API]
//
//  Batch C: F5 (staleness, export cadence), F6 (duplicate targets), F8 (stale peers in the switcher, receipt-time
//  ordering) and opaque widget device IDs.
//
//  Landed/planned surface used here:
//    AIUsageMultiDeviceSync.isSnapshotStale(platform:updatedAt:receivedAt:)  -> Bool  (Mac only, >= 3600 s)
//    AIUsageMultiDeviceSync.hasRecentData(_:validUTCHours:)            -> Bool
//    AIUsageMultiDeviceSync.normalizePeerPayloads(_:excludingDeviceID:displayNames:receivedAt:validUTCHours:)
//    AIUsageMultiDeviceSync.compareFreshness(receivedAt:updatedAt:otherReceivedAt:otherUpdatedAt:) -> ComparisonResult
//    AIUsageMultiDeviceSync.duplicateTargets(_:reportedDeviceIDs:)     -> [UUID: UUID]
//    AIUsageWidgetDeviceSelection.opaqueWidgetDeviceID(deviceID: _:salt:)              -> String
//    AIUsageWidgetDeviceSelection.labeledHistories(_:hideDeviceNames:opaqueIDSalt:)  (no preservePeerOrder)
//  Only the export-cadence decision is still an adapter (its symbol was not in the handoff).
//

import Foundation
import Testing
@testable import AIUsageCore

// MARK: - Export cadence composition (the pure knob is `exportRefreshInterval(allowPull:)`)

private enum ExportCadence {
    /// The app's timer composes the pure interval with the Batch B scheduler. This mirrors that composition so the
    /// policy can be asserted without a timer: no interval means exports are off entirely.
    static func isDue(allowPull: Bool, lastExportAt: Date?, now: Date) -> Bool {
        guard let interval = AIUsageMultiDeviceSync.exportRefreshInterval(allowPull: allowPull) else { return false }
        guard let lastExportAt else { return true }
        return now.timeIntervalSince(lastExportAt) >= interval
    }
}

private let now = Date(timeIntervalSince1970: 1_800_000_000)

// MARK: - F5: staleness

struct SnapshotStalenessTests {
    /// TASK-019: staleness is platform-aware and receipt-relative - a Mac export's age is `receivedAt - updatedAt`.
    @Test func linuxPeersAreNeverStaleWarned() {
        let ages: [TimeInterval] = [0, 600, 3_600, 86_400, 30 * 86_400]
        for age in ages {
            #expect(AIUsageMultiDeviceSync.isSnapshotStale(
                platform: "linux",
                updatedAt: now.addingTimeInterval(-age),
                receivedAt: now
            ) == false, "a Linux peer must never be stale-warned (age \(age))")
        }
    }

    @Test func macIsStaleAtOneHourInclusive() {
        #expect(AIUsageMultiDeviceSync.isSnapshotStale(
            platform: "macos", updatedAt: now.addingTimeInterval(-3599), receivedAt: now) == false,
            "just under an hour is fresh")
        #expect(AIUsageMultiDeviceSync.isSnapshotStale(
            platform: "macos", updatedAt: now.addingTimeInterval(-3600), receivedAt: now),
            "3600 s is stale (inclusive)")
        #expect(AIUsageMultiDeviceSync.isSnapshotStale(
            platform: "macos", updatedAt: now.addingTimeInterval(-86_400), receivedAt: now))
    }

    @Test func negativeAndNearZeroAgeIsFresh() {
        // A peer clock ahead of the hub gives a negative age; that must never warn.
        for skew in [-5_400.0, -3_600.0, -300.0, -60.0, 0.0, 60.0, 300.0] {
            #expect(AIUsageMultiDeviceSync.isSnapshotStale(
                platform: "macos", updatedAt: now.addingTimeInterval(-skew), receivedAt: now) == false,
                "skew \(skew) must not warn")
        }
    }

    @Test func macExportWrittenTwoHoursBeforeReceiptIsStale() {
        #expect(AIUsageMultiDeviceSync.isSnapshotStale(
            platform: "macos", updatedAt: now.addingTimeInterval(-7_200), receivedAt: now))
    }

    /// Age is `receivedAt - updatedAt`, so a stamp NEWER than its receipt is a NEGATIVE age - and negative is FRESH
    /// (Anchor's rule). This case is the explicit regression guard for the sign: an implementation that took `abs()`
    /// of the age, or that measured from the wall clock instead of the receipt, would fail here.
    @Test func aStampNewerThanItsReceiptIsNegativeAgeAndThereforeFresh() {
        #expect(AIUsageMultiDeviceSync.isSnapshotStale(
            platform: "macos", updatedAt: now, receivedAt: now.addingTimeInterval(-7_200)) == false,
            "a future-dated stamp (receipt 2 h before the timestamp) is a negative age and must not warn")
    }

    /// The mirrored positive case stays stale, so the pair pins the sign in both directions.
    @Test func aStampOlderThanItsReceiptIsStale() {
        #expect(AIUsageMultiDeviceSync.isSnapshotStale(
            platform: "macos", updatedAt: now.addingTimeInterval(-7_200), receivedAt: now),
            "a stamp 2 h older than the receipt is a positive age and must warn")
    }
}

// MARK: - F8: which peers carry in-window data

struct RecentDataTests {
    private let validHours: Set<String> = ["2026-12-02T03", "2026-12-02T04"]

    @Test func aPeerWithInWindowTokensHasRecentData() {
        let hours = ["claude": ["2026-12-02T04": AIUsageDailyBucket(tokens: 10, cost: 0.1, requests: 1)]]
        #expect(AIUsageMultiDeviceSync.hasRecentData(hours, validUTCHours: validHours))
    }

    @Test func aPeerWithOnlyOutOfWindowDataHasNoRecentData() {
        let hours = ["claude": ["2026-11-01T04": AIUsageDailyBucket(tokens: 10, cost: 0.1, requests: 1)]]
        #expect(AIUsageMultiDeviceSync.hasRecentData(hours, validUTCHours: validHours) == false)
    }

    @Test func aPeerWithAllZeroBucketsHasNoRecentData() {
        let hours = ["claude": [
            "2026-12-02T03": AIUsageDailyBucket(tokens: 0, cost: 0, requests: 0),
            "2026-12-02T04": AIUsageDailyBucket(tokens: 0, cost: 0, requests: 0)
        ]]
        #expect(AIUsageMultiDeviceSync.hasRecentData(hours, validUTCHours: validHours) == false,
                "zero-filled buckets are not data")
    }

    @Test func anEmptyProviderMapHasNoRecentData() {
        #expect(AIUsageMultiDeviceSync.hasRecentData([:], validUTCHours: validHours) == false)
    }
}

// MARK: - F8: the filter's effect on the result

struct StalePeerFilterTests {
    private func payload(_ deviceID: String, tokens: Int64, hour: String) -> Data {
        let json = """
        {"schemaVersion": 1, "deviceID": "\(deviceID)", "deviceName": "\(deviceID)", "platform": "linux",
         "updatedAt": "2026-12-02T04:10:00Z",
         "providers": {"claude": {"\(hour)": {"tokens": \(tokens), "requests": 1, "costUSD": 0.01}}}}
        """
        return Data(json.utf8)
    }

    @Test func emptyWindowPeersLeaveTheSwitcherButStayInSettings() throws {
        let result = AIUsageMultiDeviceSync.normalizePeerPayloads(
            [payload("fresh", tokens: 500, hour: "2026-12-02T04"),
             payload("stale", tokens: 900, hour: "2026-11-01T04")],
            excludingDeviceID: "mac-local",
            displayNames: [],
            receivedAt: [],
            validUTCHours: ["2026-12-02T03", "2026-12-02T04"]
        )
        let switchable = Set(result.trendSources.map(\.deviceID))
        let summarised = Set(result.peers.map(\.deviceID))
        #expect(switchable == ["fresh"], "the switcher must offer only the in-window peer, got \(switchable)")
        #expect(summarised == ["fresh", "stale"], "Settings must keep both devices, got \(summarised)")
        let staleSummary = try #require(result.peers.first { $0.deviceID == "stale" })
        #expect(staleSummary.hasRecentData == false, "the stale peer must be labelled, not hidden")
    }

    /// Anchor's ruling: a peer that is being pulled right now but has only zero in-window data is treated EXACTLY
    /// like an out-of-window peer - dropped from the switcher, kept in Settings (with its pull status shown there,
    /// which is not this function's business).
    @Test func anActivelyPulledPeerWithZeroDataIsFilteredLikeAnOutOfWindowPeer() throws {
        let zeroedJSON = """
        {"schemaVersion": 1, "deviceID": "pulled-but-empty", "deviceName": "Pulled But Empty", "platform": "linux",
         "updatedAt": "2026-12-02T04:10:00Z",
         "providers": {"claude": {"2026-12-02T04": {"tokens": 0, "requests": 0, "costUSD": 0}}}}
        """
        let result = AIUsageMultiDeviceSync.normalizePeerPayloads(
            [payload("fresh", tokens: 500, hour: "2026-12-02T04"), Data(zeroedJSON.utf8)],
            excludingDeviceID: "mac-local",
            displayNames: [],
            receivedAt: [Date(timeIntervalSince1970: 1_800_000_000), Date(timeIntervalSince1970: 1_800_000_000)],
            validUTCHours: ["2026-12-02T03", "2026-12-02T04"]
        )
        #expect(Set(result.trendSources.map(\.deviceID)) == ["fresh"],
                "a zero-data peer must not appear in the switcher, even while it is being pulled")
        let summary = try #require(result.peers.first { $0.deviceID == "pulled-but-empty" },
                                   "Settings must still list it")
        #expect(summary.hasRecentData == false, "and it must be labelled \"no recent data\"")
    }

    @Test func withoutAWindowNothingIsFiltered() {
        // When no window is supplied the caller is asking for everything (e.g. the Settings list itself).
        let result = AIUsageMultiDeviceSync.normalizePeerPayloads(
            [payload("fresh", tokens: 500, hour: "2026-12-02T04"),
             payload("old", tokens: 900, hour: "2026-11-01T04")],
            excludingDeviceID: "mac-local"
        )
        #expect(Set(result.trendSources.map(\.deviceID)) == ["fresh", "old"])
    }
}

// MARK: - F8: receipt-time freshness ordering

struct ReceiptOrderingTests {
    @Test func newerReceiptSortsFirst() {
        let comparison = AIUsageMultiDeviceSync.compareFreshness(
            receivedAt: now, updatedAt: now.addingTimeInterval(-5000),
            otherReceivedAt: now.addingTimeInterval(-60), otherUpdatedAt: now
        )
        #expect(comparison == .orderedDescending,
                "receipt time is primary: a later receipt is newer regardless of the payload's own updatedAt")
    }

    @Test func anActualReceiptOutranksAMissingOne() {
        let comparison = AIUsageMultiDeviceSync.compareFreshness(
            receivedAt: now.addingTimeInterval(-10_000), updatedAt: now.addingTimeInterval(-10_000),
            otherReceivedAt: nil, otherUpdatedAt: now
        )
        #expect(comparison == .orderedDescending,
                "a peer with a real receipt outranks one whose receipt time is unknown, even if its remote date is older")
    }

    /// Equal receipts, one remote timestamp INSIDE +/-300 s: the in-tolerance source is trusted and wins.
    @Test func aTrustedSourceBeatsAnOutOfToleranceOne() {
        // +86 400 s is far outside +/-300 s, so it is untrusted; +60 s is trusted. The trusted one ranks first.
        // (This is NOT a clamp: clamping the far-future date to receipt+5min would still outrank receipt+1min.)
        let comparison = AIUsageMultiDeviceSync.compareFreshness(
            receivedAt: now, updatedAt: now.addingTimeInterval(86_400),
            otherReceivedAt: now, otherUpdatedAt: now.addingTimeInterval(60)
        )
        #expect(comparison == .orderedAscending,
                "the +86400 s source is out of tolerance and must lose to the trusted +60 s source")
    }

    @Test func twoTrustedSourcesCompareByRemoteDate() {
        let comparison = AIUsageMultiDeviceSync.compareFreshness(
            receivedAt: now, updatedAt: now.addingTimeInterval(100),
            otherReceivedAt: now, otherUpdatedAt: now.addingTimeInterval(-100)
        )
        #expect(comparison == .orderedDescending,
                "both remote dates are within +/-300 s, so the later remote date decides")
    }

    @Test func neitherTrustedIsATie() {
        let comparison = AIUsageMultiDeviceSync.compareFreshness(
            receivedAt: now, updatedAt: now.addingTimeInterval(600),
            otherReceivedAt: now, otherUpdatedAt: now.addingTimeInterval(-600)
        )
        #expect(comparison == .orderedSame,
                "with equal receipts and both remote dates outside +/-300 s there is no trustworthy order")
    }

    @Test func theToleranceBoundaryIsThreeHundredSeconds() {
        // 300 s is inside (trusted), 301 s is outside. Pin both so the boundary cannot drift by a second.
        #expect(AIUsageMultiDeviceSync.compareFreshness(
            receivedAt: now, updatedAt: now.addingTimeInterval(300),
            otherReceivedAt: now, otherUpdatedAt: now.addingTimeInterval(-300)
        ) == .orderedDescending, "300 s is still trusted, so remote dates decide")

        #expect(AIUsageMultiDeviceSync.compareFreshness(
            receivedAt: now, updatedAt: now.addingTimeInterval(301),
            otherReceivedAt: now, otherUpdatedAt: now.addingTimeInterval(700)
        ) == .orderedSame, "301 s and 700 s are both untrusted -> tie")
    }

    @Test func aOneHourReceiptGapDecidesRegardlessOfRemoteDates() {
        let skews: [TimeInterval] = [-3_600, -60, 0, 60, 3_600]
        for skew in skews {
            let comparison = AIUsageMultiDeviceSync.compareFreshness(
                receivedAt: now, updatedAt: now.addingTimeInterval(skew),
                otherReceivedAt: now.addingTimeInterval(-600), otherUpdatedAt: now
            )
            #expect(comparison == .orderedDescending,
                    "skew \(skew): receipts differ, so the remote dates are irrelevant")
        }
    }

    @Test func bothReceiptsMissingKeepsTheOldUpdatedAtBehaviour() {
        let comparison = AIUsageMultiDeviceSync.compareFreshness(
            receivedAt: nil, updatedAt: now,
            otherReceivedAt: nil, otherUpdatedAt: now.addingTimeInterval(-600)
        )
        #expect(comparison == .orderedDescending, "with no receipt times the payload dates decide, as before")
    }
}

// MARK: - F6: two targets reporting the same deviceID

struct DuplicateTargetTests {
    @Test func twoTargetsReportingTheSameDeviceIDAreFlagged() {
        let a = UUID(), b = UUID(), c = UUID()
        let duplicates = AIUsageMultiDeviceSync.duplicateTargets(
            [a, b, c],
            reportedDeviceIDs: [a: "mac-0123456789abcdef", b: "mac-0123456789abcdef", c: "mac-fedcba9876543210"]
        )
        #expect(duplicates.count == 2, "both conflicting pairs must be reported, got \(duplicates)")
        #expect(duplicates[a] == b && duplicates[b] == a, "the mapping must be symmetric for the conflicting pair")
        #expect(duplicates[c] == nil, "a distinct target must not be flagged")
    }

    @Test func distinctAndEmptyInputsProduceNothing() {
        let a = UUID(), b = UUID()
        #expect(AIUsageMultiDeviceSync.duplicateTargets([a, b],
                                                        reportedDeviceIDs: [a: "id-1", b: "id-2"]).isEmpty)
        #expect(AIUsageMultiDeviceSync.duplicateTargets([], reportedDeviceIDs: [:]).isEmpty)
        #expect(AIUsageMultiDeviceSync.duplicateTargets([a], reportedDeviceIDs: [:]).isEmpty,
                "a target with no reported ID cannot conflict")
    }

    @Test func threeTargetsOnOneIDAllConflict() {
        let ids = [UUID(), UUID(), UUID()]
        let duplicates = AIUsageMultiDeviceSync.duplicateTargets(ids, reportedDeviceIDs: [
            ids[0]: "shared", ids[1]: "shared", ids[2]: "shared"
        ])
        #expect(duplicates.count == 3, "all three must be flagged, got \(duplicates)")
    }
}

// MARK: - Opaque widget IDs under "hide account emails"

struct OpaqueWidgetIDTests {
    private let raw = "mac-0123456789abcdef"

    @Test func opaqueIDIsStableAndLeaksNothing() {
        let first = AIUsageWidgetDeviceSelection.opaqueDeviceID(raw, salt: "install-salt")
        let second = AIUsageWidgetDeviceSelection.opaqueDeviceID(raw, salt: "install-salt")
        #expect(first == second, "the opaque ID must be stable for the same salt")
        #expect(first.contains(raw) == false, "the raw device ID must not appear in the opaque ID")
        #expect(first.contains("mac-") == false, "no raw prefix may leak")
        #expect(first.count >= 12, "long enough to keep a handful of devices distinct")
    }

    @Test func differentDevicesAndSaltsDiffer() {
        let a = AIUsageWidgetDeviceSelection.opaqueDeviceID("mac-aaa", salt: "s")
        let b = AIUsageWidgetDeviceSelection.opaqueDeviceID("linux-bbb", salt: "s")
        let c = AIUsageWidgetDeviceSelection.opaqueDeviceID("mac-aaa", salt: "s2")
        #expect(Set([a, b, c]).count == 3, "device and salt must both influence the result")
    }

    @Test func labelledHistoriesApplyOpaqueIDsWhenPrivacyIsOn() throws {
        func history(_ id: String, local: Bool = false) -> AIUsageWidgetDeviceHistory {
            AIUsageWidgetDeviceHistory(deviceID: id, displayName: id, platform: "linux", isLocal: local,
                                      updatedAt: now, dailyHistory: [], hourlyHistory: [])
        }
        let labelled = AIUsageWidgetDeviceSelection.labeledHistories(
            [history("mac-local", local: true), history("peer-a")],
            hideDeviceNames: true,
            opaqueIDSalt: "install-salt"
        )
        #expect(labelled.count == 2)
        #expect(labelled.first?.displayName == "This Mac", "the local label stays readable")
        #expect(labelled.contains { $0.deviceID == "peer-a" } == false,
                "privacy mode must not leave raw device IDs in the payload")
        // Two calls with the same salt must produce the same identities, so the selection survives a refresh.
        let again = AIUsageWidgetDeviceSelection.labeledHistories(
            [history("mac-local", local: true), history("peer-a")],
            hideDeviceNames: true,
            opaqueIDSalt: "install-salt"
        )
        #expect(again.map(\.deviceID) == labelled.map(\.deviceID), "opaque IDs changed between refreshes")
    }

    @Test func privacyModeKeepsUserTypedMachineNamesButMasksReportedHostnames() {
        func history(_ id: String, _ name: String, local: Bool = false, userLabeled: Bool? = nil) -> AIUsageWidgetDeviceHistory {
            AIUsageWidgetDeviceHistory(deviceID: id, displayName: name, platform: "linux", isLocal: local,
                                      updatedAt: now, dailyHistory: [], hourlyHistory: [], isUserLabeled: userLabeled)
        }
        let labelled = AIUsageWidgetDeviceSelection.labeledHistories(
            [history("mac", "shaun-mbp", local: true, userLabeled: true),
             history("peer-a", "Build Server", userLabeled: true),
             history("peer-b", "ip-10-0-0-7.internal")],
            hideDeviceNames: true
        )
        #expect(labelled.map(\.displayName) == ["This Mac", "Build Server", "Device 3"])

        let shown = AIUsageWidgetDeviceSelection.labeledHistories(
            [history("peer-b", "ip-10-0-0-7.internal")], hideDeviceNames: false
        )
        #expect(shown.first?.displayName == "ip-10-0-0-7.internal")
    }

    @Test func peerTrendSourcesRecordWhetherTheNameCameFromSettings() throws {
        let named = AIUsageMultiDeviceSync.makeSnapshot(
            deviceID: "peer-named", deviceName: "host-a", updatedAt: now,
            utcHourBucketsByProvider: ["claude": ["2026-12-16T08": AIUsageDailyBucket(tokens: 10, cost: 0.1, requests: 1)]]
        )
        let unnamed = AIUsageMultiDeviceSync.makeSnapshot(
            deviceID: "peer-unnamed", deviceName: "host-b", updatedAt: now,
            utcHourBucketsByProvider: ["claude": ["2026-12-16T08": AIUsageDailyBucket(tokens: 10, cost: 0.1, requests: 1)]]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let result = AIUsageMultiDeviceSync.normalizePeerPayloads(
            [try encoder.encode(named), try encoder.encode(unnamed)],
            excludingDeviceID: "local", displayNames: ["Build Server", "  "]
        )
        let flags = Dictionary(uniqueKeysWithValues: result.trendSources.map { ($0.deviceID, $0.isUserLabeled) })
        #expect(flags["peer-named"] == true)
        #expect(flags["peer-unnamed"] == false)
    }

    /// TASK-019 review: `preservePeerOrder` was removed. Display order is now deterministic in BOTH privacy modes -
    /// local, then case-insensitive name, then ID - and `receivedAt` only decides who survives the peer cap. The old
    /// receipt-order behaviour was the regression, so the expectation change here is approved.
    @Test func orderIsDeterministicInBothModesAndIgnoresInputPermutation() {
        func history(_ id: String, _ name: String, local: Bool = false) -> AIUsageWidgetDeviceHistory {
            AIUsageWidgetDeviceHistory(deviceID: id, displayName: name, platform: "linux", isLocal: local,
                                      updatedAt: now, dailyHistory: [], hourlyHistory: [])
        }
        let ordered = [history("mac-local", "Studio", local: true), history("peer-a", "Alpha"),
                       history("peer-b", "beta"), history("peer-z", "Zeta")]
        let permutations = [ordered, ordered.reversed().map { $0 }, [ordered[2], ordered[0], ordered[3], ordered[1]]]

        for hide in [true, false] {
            let reference = AIUsageWidgetDeviceSelection.labeledHistories(permutations[0], hideDeviceNames: hide,
                                                                         opaqueIDSalt: "salt")
            for permutation in permutations.dropFirst() {
                let other = AIUsageWidgetDeviceSelection.labeledHistories(permutation, hideDeviceNames: hide,
                                                                          opaqueIDSalt: "salt")
                #expect(other.map(\.deviceID) == reference.map(\.deviceID),
                        "hide=\(hide): identity order changed with input order")
                #expect(other.map(\.displayName) == reference.map(\.displayName),
                        "hide=\(hide): labels changed with input order")
            }
            #expect(reference.first?.isLocal == true, "the local device must stay first (hide=\(hide))")
        }

        // Only the labels differ between the modes; the identity/selection key must not.
        let hidden = AIUsageWidgetDeviceSelection.labeledHistories(permutations[0], hideDeviceNames: true,
                                                                   opaqueIDSalt: "salt")
        let shown = AIUsageWidgetDeviceSelection.labeledHistories(permutations[0], hideDeviceNames: false,
                                                                  opaqueIDSalt: "salt")
        #expect(hidden.map(\.deviceID) == shown.map(\.deviceID),
                "the selection key changed with the privacy toggle")
        #expect(hidden.map(\.displayName) != shown.map(\.displayName))
    }

    @Test func privacyOffKeepsRawIDs() {
        let history = AIUsageWidgetDeviceHistory(deviceID: "peer-a", displayName: "Peer A", platform: "linux",
                                                isLocal: false, updatedAt: now, dailyHistory: [], hourlyHistory: [])
        let labelled = AIUsageWidgetDeviceSelection.labeledHistories([history], hideDeviceNames: false)
        #expect(labelled.first?.deviceID == "peer-a")
        #expect(labelled.first?.displayName == "Peer A")
    }
}

// MARK: - F5: export cadence

struct ExportCadenceTests {
    @Test func allowPullYieldsATenMinuteIntervalAndOffYieldsNone() {
        #expect(AIUsageMultiDeviceSync.exportRefreshInterval(allowPull: true) == 600,
                "10 minutes while other Macs may pull")
        #expect(AIUsageMultiDeviceSync.exportRefreshInterval(allowPull: false) == nil,
                "no export cadence when the feature is off")
    }

    @Test func exportIsDueWithZeroProviders() {
        // The decisive case: the cadence must not depend on provider count, or a paused machine silently ages out.
        #expect(ExportCadence.isDue(allowPull: true, lastExportAt: nil, now: now))
        #expect(ExportCadence.isDue(allowPull: true, lastExportAt: now.addingTimeInterval(-3_600), now: now),
                "an hour since the last export is due regardless of provider count")
    }

    @Test func exportRespectsTheInterval() {
        #expect(ExportCadence.isDue(allowPull: true, lastExportAt: now.addingTimeInterval(-599), now: now) == false)
        #expect(ExportCadence.isDue(allowPull: true, lastExportAt: now.addingTimeInterval(-600), now: now))
        #expect(ExportCadence.isDue(allowPull: true, lastExportAt: now.addingTimeInterval(-3_600), now: now))
    }

    @Test func nothingIsDueWhileAllowPullIsOff() {
        #expect(ExportCadence.isDue(allowPull: false, lastExportAt: nil, now: now) == false)
        #expect(ExportCadence.isDue(allowPull: false, lastExportAt: now.addingTimeInterval(-86_400), now: now) == false,
                "a day-old export is still not due when the feature is off")
    }
}
