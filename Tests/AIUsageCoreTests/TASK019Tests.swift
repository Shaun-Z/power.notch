//
//  TASK019Tests.swift  [DRAFT for TASK-019 — verification/drafts/t19]
//
//  Pins the review fixes that are testable at the data level. Everything whose API is still moving sits behind an
//  adapter block; the assertions are the contract and stay put when the symbols land.
//
//    F1  stable display order and "Device N" numbering (receivedAt only chooses WHO survives the cap)
//    F4  staleness: Linux peers never stale-warned; Mac age = receipt - remote updatedAt, skew-tolerant, >= 3600
//    F5  opaque widget IDs emitted regardless of the hide-names toggle, and stable across it
//    F6  collector exit 70 (device-ID failure) is its own classifier category
//    F9  a failed mid-file read contributes ZERO for that file (no partial counts), dedupe still holds
//

import Foundation
import Testing
@testable import AIUsageCore

private let now = Date(timeIntervalSince1970: 1_800_000_000)

// MARK: - ADAPTERS

private enum PeerSelection {
    /// The 7-peer cut. `receivedAt` (falling back to the payload's own `updatedAt`) decides WHO survives;
    /// display order is a separate concern (`labeledHistories`, local -> name -> ID).
    static func survivors(_ peers: [(id: String, name: String, receivedAt: Date, tokens: Int64)]) -> [String] {
        let sources = peers.map { peer in
            AIUsageMultiDeviceSync.DeviceTrendSource(
                deviceID: peer.id, displayName: peer.name, platform: "linux", updatedAt: peer.receivedAt,
                utcHoursByProvider: ["claude": ["2026-12-02T03": AIUsageDailyBucket(tokens: peer.tokens,
                                                                                  cost: 0.01, requests: 1)]],
                receivedAt: peer.receivedAt
            )
        }
        return AIUsageMultiDeviceSync.selectableTrendPeers(sources).map(\.deviceID)
    }
}



private enum OverlayGate {
    /// The overlay reapplies `visibility` on top of the parent `showOverlay` bit and the current frame's
    /// target/metrics/pin. Composed here exactly as the view does it, so the decision is testable.
    static func showsOverlay(hasTarget: Bool, hasMetrics: Bool, isFlightActive: Bool,
                             parentShowOverlay: Bool = true) -> Bool {
        let visibility = AIUsageFlightTargetResolver.visibility(
            isFlightActive: isFlightActive,
            hasRenderableTarget: hasTarget && hasMetrics
        )
        return parentShowOverlay && visibility.showOverlay
    }
}

// MARK: - F1: order and labels are stable; receivedAt only picks survivors

struct PeerOrderStabilityTests {
    private func history(_ id: String, _ name: String, local: Bool = false) -> AIUsageWidgetDeviceHistory {
        AIUsageWidgetDeviceHistory(deviceID: id, displayName: name, platform: local ? "macos" : "linux",
                                  isLocal: local, updatedAt: now, dailyHistory: [], hourlyHistory: [])
    }

    @Test func displayOrderAndLabelsIgnoreInputPermutation() {
        let peers = [history("mac-local", "Studio", local: true),
                     history("peer-z", "Zeta"), history("peer-a", "Alpha"), history("peer-b", "beta")]
        let base = AIUsageWidgetDeviceSelection.labeledHistories(peers, hideDeviceNames: true, opaqueIDSalt: "s")
        let baseLabels = base.map(\.displayName)

        for permutation in [peers.reversed().map { $0 }, [peers[2], peers[0], peers[3], peers[1]]] {
            let other = AIUsageWidgetDeviceSelection.labeledHistories(permutation, hideDeviceNames: true,
                                                                      opaqueIDSalt: "s")
            #expect(other.map(\.displayName) == baseLabels,
                    "labels changed with input order: \(other.map(\.displayName)) vs \(baseLabels)")
            #expect(other.map(\.deviceID) == base.map(\.deviceID),
                    "identity order changed with input order")
        }
    }

    @Test func labelsAreLocalFirstThenNameThenID() {
        let peers = [history("peer-z", "Zeta"), history("mac-local", "Studio", local: true),
                     history("peer-a", "Alpha"), history("peer-b", "beta")]
        let ordered = AIUsageWidgetDeviceSelection.labeledHistories(peers, hideDeviceNames: false)
        #expect(ordered.map(\.displayName) == ["Studio", "Alpha", "beta", "Zeta"],
                "order must be local, then case-insensitive name: \(ordered.map(\.displayName))")
    }

    @Test func numberingFollowsTheStableOrder() {
        let peers = [history("peer-z", "Zeta"), history("mac-local", "Studio", local: true),
                     history("peer-a", "Alpha"), history("peer-b", "beta")]
        let labels = AIUsageWidgetDeviceSelection.labeledHistories(peers, hideDeviceNames: true, opaqueIDSalt: "s")
            .map(\.displayName)
        #expect(labels == ["This Mac", "Device 2", "Device 3", "Device 4"],
                "numbering must follow the stable order, got \(labels)")
    }

    @Test func aFresherPeerDisplacesTheOldestAtTheCap() {
        var peers: [(id: String, name: String, receivedAt: Date, tokens: Int64)] = []
        for index in 0..<7 {
            peers.append((id: "peer-\(index)", name: "Peer \(index)",
                          receivedAt: now.addingTimeInterval(Double(index) * 60), tokens: 10))
        }
        let before = PeerSelection.survivors(peers)
        #expect(before.count == 7)
        #expect(before.contains("peer-0"), "precondition: the oldest peer is inside the cap")

        // An 8th peer with the freshest receipt must evict the oldest, not a middle one.
        var after = peers
        after.append((id: "peer-new", name: "Peer new", receivedAt: now.addingTimeInterval(600), tokens: 10))
        let survivors = PeerSelection.survivors(after)
        #expect(survivors.count == 7, "the cap must hold, got \(survivors.count)")
        #expect(survivors.contains("peer-new"), "the freshest peer must be kept")
        #expect(survivors.contains("peer-0") == false, "the oldest receipt must be the one evicted, got \(survivors)")
    }
}

// MARK: - F4: staleness (platform-aware, receipt-relative, skew tolerant)

struct StalenessV2Tests {
    /// Age is `receivedAt - updatedAt`; Mac only; `>= 3600` warns. Hand-written calls (no clever rewriting).
    private func stale(_ platform: String, age: TimeInterval) -> Bool {
        AIUsageMultiDeviceSync.isSnapshotStale(
            platform: platform,
            updatedAt: now.addingTimeInterval(-age),
            receivedAt: now
        )
    }

    @Test func linuxPeersAreNeverStaleWarned() {
        let ages: [TimeInterval] = [0, 600, 3_600, 86_400, 30 * 86_400]
        for age in ages {
            #expect(stale("linux", age: age) == false, "a Linux peer must never be stale-warned (age \(age))")
        }
    }

    @Test func macPeerAgeIsReceiptMinusRemoteUpdatedAt() {
        #expect(stale("macos", age: 7_200), "a Mac export written 2 h before receipt is stale")
        #expect(stale("macos", age: 600) == false)
    }

    @Test func aPeerClockAheadOfTheHubIsFresh() {
        // A stamp AHEAD of its receipt yields a NEGATIVE age: never stale, however large the skew.
        let ahead: [TimeInterval] = [-5_400, -3_600, -300, 0, 300]
        for age in ahead {
            #expect(stale("macos", age: age) == false, "negative/near-zero age \(age) must not warn")
        }
        // Deliberate contrast: a peer clock BEHIND by 90 min is a POSITIVE age of 5400 s, so it IS stale. That is
        // the landed rule (`receivedAt - updatedAt >= 3600`); Anchor's "90 min behind or ahead -> not stale" phrasing
        // was written before the sign was settled and is flagged in the REPORT rather than silently encoded.
        #expect(stale("macos", age: 5_400), "a peer 90 min behind really is 90 min old")
    }

    @Test func theStaleBoundaryIsOneHourOfAge() {
        #expect(stale("macos", age: 3_599) == false)
        #expect(stale("macos", age: 3_600), ">= 3600 s of age is stale")
    }

    @Test func aStampNewerThanItsReceiptIsNegativeAgeAndFresh() {
        #expect(AIUsageMultiDeviceSync.isSnapshotStale(
            platform: "macos", updatedAt: now, receivedAt: now.addingTimeInterval(-7_200)) == false,
            "a future-dated stamp must not warn (regression guard for the sign)")
    }

    @Test func aStampOlderThanItsReceiptIsStale() {
        #expect(AIUsageMultiDeviceSync.isSnapshotStale(
            platform: "macos", updatedAt: now.addingTimeInterval(-7_200), receivedAt: now),
            "a stamp 2 h older than its receipt must warn")
    }
}

// MARK: - F3: the overlay never shows without a target and metrics

struct OverlayGateTests {
    @Test func overlayNeedsBothATargetAndMetrics() {
        #expect(OverlayGate.showsOverlay(hasTarget: true, hasMetrics: true, isFlightActive: true))
        #expect(OverlayGate.showsOverlay(hasTarget: true, hasMetrics: false, isFlightActive: true) == false,
                "no metrics means nothing to draw")
        #expect(OverlayGate.showsOverlay(hasTarget: false, hasMetrics: true, isFlightActive: true) == false,
                "no target means nothing to draw")
        #expect(OverlayGate.showsOverlay(hasTarget: true, hasMetrics: true, isFlightActive: false) == false,
                "no flight means no overlay")
    }

    @Test func theParentBitCanVetoTheOverlay() {
        // The parent (`showOverlay` from the container) ANDs with the resolver, so a parent veto wins even with a
        // perfectly good target and metrics.
        #expect(OverlayGate.showsOverlay(hasTarget: true, hasMetrics: true, isFlightActive: true,
                                        parentShowOverlay: false) == false,
                "a parent veto must suppress the overlay")
    }

    @Test func overlayIsNeverShownWithStaleFrames() {
        // "current-frame" is the point: a target carried over from a previous frame must not resurrect the overlay.
        for hasTarget in [true, false] {
            for hasMetrics in [true, false] {
                let shows = OverlayGate.showsOverlay(hasTarget: hasTarget, hasMetrics: hasMetrics, isFlightActive: false)
                #expect(shows == false, "inactive flight showed the overlay (target: \(hasTarget), metrics: \(hasMetrics))")
            }
        }
    }
}

// MARK: - F5: opaque IDs regardless of the toggle, stable across it

struct OpaqueIDToggleTests {
    private func history(_ id: String, _ name: String, local: Bool = false) -> AIUsageWidgetDeviceHistory {
        AIUsageWidgetDeviceHistory(deviceID: id, displayName: name, platform: local ? "macos" : "linux",
                                  isLocal: local, updatedAt: now, dailyHistory: [], hourlyHistory: [])
    }

    @Test func opaqueIDsAreEmittedWhetherOrNotNamesAreHidden() {
        let peers = [history("mac-local", "Studio", local: true), history("peer-a", "Alpha")]
        for hide in [true, false] {
            let labelled = AIUsageWidgetDeviceSelection.labeledHistories(peers, hideDeviceNames: hide,
                                                                        opaqueIDSalt: "s")
            let rawIDs = Set(peers.map(\.deviceID))
            for item in labelled {
                #expect(rawIDs.contains(item.deviceID) == false,
                        "hideDeviceNames=\(hide) leaked a raw device ID: \(item.deviceID)")
            }
        }
    }

    @Test func theSelectionKeySurvivesTheToggle() {
        // The identity of a device must not change when the user flips the privacy switch, or the switcher would lose
        // the selection (and the widget would jump back to All devices).
        let peers = [history("mac-local", "Studio", local: true), history("peer-a", "Alpha")]
        let hidden = AIUsageWidgetDeviceSelection.labeledHistories(peers, hideDeviceNames: true, opaqueIDSalt: "s")
        let shown = AIUsageWidgetDeviceSelection.labeledHistories(peers, hideDeviceNames: false, opaqueIDSalt: "s")
        #expect(hidden.map(\.deviceID) == shown.map(\.deviceID),
                "the selection key changed with the privacy toggle: \(hidden.map(\.deviceID)) vs \(shown.map(\.deviceID))")
        // Only the labels may differ.
        #expect(hidden.map(\.displayName) != shown.map(\.displayName),
                "privacy mode must still change the display names")
    }
}

// MARK: - F9 helper: the shared transactional reader (`collect(in:into:_:)`)

struct TransactionalCollectTests {
    private let line = "first-line"
    private let secondLine = "second-line"

    private func file(_ contents: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("powernotch-t19-collect-\(UUID().uuidString).jsonl")
        try Data(contents.utf8).write(to: url)
        return url
    }

    @Test func collectCommitsEveryLineOnSuccess() throws {
        let url = try file([line, secondLine].joined(separator: "\n") + "\n")
        defer { try? FileManager.default.removeItem(at: url) }
        let collected = try AIUsageLogLineReader.collect(in: url, into: [String]()) { result, line in
            result.append(line)
        }
        #expect(collected == [line, secondLine], "every line must be committed on success, got \(collected)")
    }

    /// The injected-read overload closes the gap I flagged earlier: a partial file IS expressible here now, because
    /// `read` is throwing. A valid prefix followed by a throw must yield no result at all.
    @Test func aPartialReadThroughTheInjectedOverloadYieldsNothing() throws {
        let initial = ["preexisting"]
        #expect(throws: (any Error).self) {
            _ = try AIUsageLogLineReader.collect(
                into: initial,
                read: { emit in
                    emit("complete-line-1")
                    emit("complete-line-2")
                    throw CocoaError(.fileReadCorruptFile)   // fails after two valid lines
                },
                { result, line in result.append(line) }
            )
        }
        #expect(initial == ["preexisting"], "a failed collect must not mutate the caller's value")
    }

    @Test func theInjectedOverloadCommitsEveryLineOnSuccess() throws {
        let collected = try AIUsageLogLineReader.collect(
            into: [String](),
            read: { emit in
                emit("alpha")
                emit("beta")
            },
            { result, line in result.append(line) }
        )
        #expect(collected == ["alpha", "beta"], "the injected overload must accumulate in order, got \(collected)")
    }

    @Test func theURLOverloadStillWorksAfterTheRefactor() throws {
        let url = try file([line, secondLine].joined(separator: "\n") + "\n")
        defer { try? FileManager.default.removeItem(at: url) }
        let collected = try AIUsageLogLineReader.collect(in: url, into: [String]()) { result, line in
            result.append(line)
        }
        #expect(collected == [line, secondLine], "the URL overload delegates to the injected one, got \(collected)")
    }
}

// MARK: - F6: exit 70 is its own classifier category

struct ClassifierExit70Tests {
    @Test func deviceIDFailureHasItsOwnCategory() {
        let category = AIUsageSSH.classify(exitCode: 70, stderr: "")
        #expect(category == AIUsageSSH.FailureCategory.deviceIDUnavailable,
                "exit 70 must map to .deviceIDUnavailable, got \(category)")
        #expect(category.rawValue == "deviceIDUnavailable", "the raw value is a stable log field")
    }

    @Test func exit70MessageIsTheExactFixedText() {
        let message = AIUsageSSH.message(for: .deviceIDUnavailable, target: "host")
        #expect(message == "The remote collector couldn't create its device ID (check ~/.local/state/powernotch permissions).",
                "user-facing text must stay stable, got: \(message)")
        #expect(message.contains(".local/state/powernotch"), "the message must point at the directory to check")
    }

    @Test func exit70IsDistinctFromTheOtherRemoteExitCodes() {
        let message = AIUsageSSH.message(for: .deviceIDUnavailable, target: "host")
        #expect(message != AIUsageSSH.message(for: AIUsageSSH.classify(exitCode: 66, stderr: ""), target: "host"))
        #expect(message != AIUsageSSH.message(for: AIUsageSSH.classify(exitCode: 69, stderr: ""), target: "host"))
        #expect(String(describing: AIUsageSSH.classify(exitCode: 70, stderr: "")) != "generic")
    }
}

// MARK: - F9: a failed mid-file read contributes zero

struct ReaderFailureAtomicityTests {
    private let line = #"{"timestamp":"2026-12-02T03:30:00Z","requestId":"r1","message":{"id":"m1","model":"claude-opus-4-5","usage":{"input_tokens":100,"output_tokens":100}}}"#
    private let secondLine = #"{"timestamp":"2026-12-02T03:31:00Z","requestId":"r2","message":{"id":"m2","model":"claude-opus-4-5","usage":{"input_tokens":200,"output_tokens":200}}}"#

    private func buckets(_ accumulator: ClaudeUsageLogAccumulator) -> [String: AIUsageDailyBucket] {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        return accumulator.buckets(validKeys: ["2026-12-02T03"],
                                   formatter: AIUsageTrendWindow.hourFormatter(calendar: utc))
    }

    @Test func aMidFileFailureContributesZeroForThatFile() throws {
        var accumulator = ClaudeUsageLogAccumulator()
        #expect(throws: (any Error).self) {
            try accumulator.ingest { emit in
                emit(self.line)
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        #expect(buckets(accumulator).isEmpty,
                "a partially read file must contribute nothing, got \(buckets(accumulator))")
    }

    @Test func aCompletedFileCountsEverything() throws {
        var accumulator = ClaudeUsageLogAccumulator()
        try accumulator.ingest { emit in
            emit(self.line)
            emit(self.secondLine)
        }
        let bucket = try #require(buckets(accumulator)["2026-12-02T03"])
        #expect(bucket.requests == 2, "a clean file must count both records, got \(bucket.requests)")
        #expect(bucket.tokens == 600)
    }

    @Test func aFailedFileDoesNotDiscardACompletedOne() throws {
        var accumulator = ClaudeUsageLogAccumulator()
        try accumulator.ingest { emit in emit(self.line) }
        #expect(throws: (any Error).self) {
            try accumulator.ingest { emit in
                emit(self.secondLine)
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        let bucket = try #require(buckets(accumulator)["2026-12-02T03"])
        #expect(bucket.requests == 1, "the good file must keep its record, got \(bucket.requests)")
        #expect(bucket.tokens == 200, "and the failed file must add nothing, got \(bucket.tokens)")
    }

    @Test func crossFileDedupeStillHoldsAcrossAFailure() throws {
        var accumulator = ClaudeUsageLogAccumulator()
        try accumulator.ingest { emit in emit(self.line) }
        #expect(throws: (any Error).self) {
            try accumulator.ingest { emit in
                emit(self.line)
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        let bucket = try #require(buckets(accumulator)["2026-12-02T03"])
        #expect(bucket.requests == 1, "the duplicate must count once, got \(bucket.requests)")
        #expect(bucket.tokens == 200)
    }
}
