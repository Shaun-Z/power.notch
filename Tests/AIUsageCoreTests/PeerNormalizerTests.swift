//
//  PeerNormalizerTests.swift  [DRAFT for TASK-010 — verification/drafts/t10]
//
//  TASK-010 replaces the shared sync folder with an SSH hub pull. The reader's *file* layer is gone; the
//  invariant layer moves to the pure in-memory normalizer:
//      AIUsageMultiDeviceSync.normalizePeerPayloads(_ payloads: [Data], excludingDeviceID: String) -> PeerReadResult
//      AIUsageMultiDeviceSync.decodePeerPayload(_ data: Data) -> AIUsageDeviceSyncSnapshot?
//
//  These cases are the TASK-006 folder tests re-expressed without filenames (Anchor-approved retirement).
//  Filename-based conflict-copy behaviour is REMOVED CODE; dedupe-by-deviceID itself is preserved, with
//  Developer's tie rule: equal `updatedAt` keeps the FIRST input.
//

import Foundation
import Testing
@testable import AIUsageCore

struct PeerNormalizerTests {
    private static let localID = "mac-local"

    // MARK: - Helpers

    private func payload(
        deviceID: String,
        name: String = "Peer",
        platform: String = "linux",
        updatedAt: String = "2026-12-01T10:00:00Z",
        schemaVersion: Int = 1,
        providers: [String: [String: (tokens: Int64, requests: Int, cost: Double)]] = [
            "claude": ["2026-12-01T10": (tokens: 100, requests: 1, cost: 0.01)]
        ]
    ) -> Data {
        var providerChunks: [String] = []
        for provider in providers.keys.sorted() {
            let hours = providers[provider] ?? [:]
            var hourChunks: [String] = []
            for key in hours.keys.sorted() {
                let bucket = hours[key]!
                hourChunks.append(
                    "\"\(key)\": {\"tokens\": \(bucket.tokens), \"requests\": \(bucket.requests), \"costUSD\": \(bucket.cost)}"
                )
            }
            providerChunks.append("\"\(provider)\": {\(hourChunks.joined(separator: ","))}")
        }
        let json = """
        {"schemaVersion": \(schemaVersion), "deviceID": "\(deviceID)", "deviceName": "\(name)",
         "platform": "\(platform)", "updatedAt": "\(updatedAt)",
         "providers": {\(providerChunks.joined(separator: ","))}}
        """
        return Data(json.utf8)
    }

    /// The production result type is returned directly (Developer's `PeerReadResult`), so this helper can never
    /// drift from the real shape again.
    private func normalize(_ payloads: [Data], excluding: String = PeerNormalizerTests.localID)
        -> AIUsageMultiDeviceSync.PeerReadResult
    {
        AIUsageMultiDeviceSync.normalizePeerPayloads(payloads, excludingDeviceID: excluding)
    }

    // MARK: - Dedupe by deviceID (re-expressed: no filenames anymore)

    @Test func sameDeviceCountsOnceWithTheNewestPayload() {
        let result = normalize([
            payload(deviceID: "peer-x", name: "Older", updatedAt: "2026-12-01T10:00:00Z",
                    providers: ["claude": ["2026-12-01T10": (tokens: 100, requests: 1, cost: 0.01)]]),
            payload(deviceID: "peer-x", name: "Newer", updatedAt: "2026-12-01T11:00:00Z",
                    providers: ["claude": ["2026-12-01T10": (tokens: 400, requests: 2, cost: 0.04)]])
        ])
        #expect(result.peers.count == 1, "one device claiming the ID twice must count once")
        #expect(result.peers.first?.deviceName == "Newer")
        #expect(result.bucketsByProviderUTCHour["claude"]?["2026-12-01T10"]?.tokens == 400,
                "double counting: both payloads were merged")
        #expect(result.ignoredFileCount == 0)
    }

    @Test func inputOrderDoesNotChangeTheWinner() {
        let older = payload(deviceID: "peer-y", name: "Older", updatedAt: "2026-12-01T09:00:00Z",
                            providers: ["claude": ["2026-12-01T10": (tokens: 1, requests: 1, cost: 0.01)]])
        let newer = payload(deviceID: "peer-y", name: "Newer", updatedAt: "2026-12-01T12:00:00Z",
                            providers: ["claude": ["2026-12-01T10": (tokens: 999, requests: 1, cost: 0.01)]])
        #expect(normalize([older, newer]).bucketsByProviderUTCHour["claude"]?["2026-12-01T10"]?.tokens == 999)
        #expect(normalize([newer, older]).bucketsByProviderUTCHour["claude"]?["2026-12-01T10"]?.tokens == 999)
    }

    /// Developer's tie rule: equal `updatedAt` keeps the FIRST input (deterministic, order-dependent on ties).
    @Test func equalUpdatedAtKeepsTheFirstInput() {
        let first = payload(deviceID: "peer-t", name: "First", updatedAt: "2026-12-01T10:00:00Z",
                            providers: ["claude": ["2026-12-01T10": (tokens: 111, requests: 1, cost: 0.01)]])
        let second = payload(deviceID: "peer-t", name: "Second", updatedAt: "2026-12-01T10:00:00Z",
                             providers: ["claude": ["2026-12-01T10": (tokens: 222, requests: 1, cost: 0.02)]])
        let forward = normalize([first, second])
        #expect(forward.peers.count == 1)
        #expect(forward.bucketsByProviderUTCHour["claude"]?["2026-12-01T10"]?.tokens == 111,
                "equal timestamps must keep the first input, got \(String(describing: forward.bucketsByProviderUTCHour["claude"]?["2026-12-01T10"]?.tokens))")
        // Reversing the input legitimately reverses the tie winner; it must never SUM them.
        let reversed = normalize([second, first])
        #expect(reversed.bucketsByProviderUTCHour["claude"]?["2026-12-01T10"]?.tokens == 222)
    }

    @Test func threePayloadsOfOneDeviceStillCountOnce() {
        let result = normalize([
            payload(deviceID: "peer-z", updatedAt: "2026-12-01T08:00:00Z",
                    providers: ["claude": ["2026-12-01T10": (tokens: 1, requests: 1, cost: 0.01)]]),
            payload(deviceID: "peer-z", updatedAt: "2026-12-01T09:00:00Z",
                    providers: ["claude": ["2026-12-01T10": (tokens: 2, requests: 1, cost: 0.01)]]),
            payload(deviceID: "peer-z", updatedAt: "2026-12-01T10:00:00Z",
                    providers: ["claude": ["2026-12-01T10": (tokens: 3, requests: 1, cost: 0.01)]])
        ])
        #expect(result.peers.count == 1)
        #expect(result.bucketsByProviderUTCHour["claude"]?["2026-12-01T10"]?.tokens == 3)
    }

    // MARK: - Local exclusion / distinct devices

    @Test func theLocalDeviceIsNeverAPeer() {
        let result = normalize([
            payload(deviceID: Self.localID, providers: ["claude": ["2026-12-01T10": (tokens: 5_000, requests: 9, cost: 0.5)]]),
            payload(deviceID: "peer-a", providers: ["claude": ["2026-12-01T10": (tokens: 10, requests: 1, cost: 0.01)]])
        ])
        #expect(result.peers.map(\.deviceID) == ["peer-a"])
        #expect(result.bucketsByProviderUTCHour["claude"]?["2026-12-01T10"]?.tokens == 10,
                "the local payload was merged into the peer total")
        #expect(result.ignoredFileCount == 0, "an excluded local payload is not malformed")
        #expect(result.trendSources.allSatisfy { $0.deviceID != Self.localID })
    }

    @Test func distinctDevicesAreCountedAndSummed() {
        let result = normalize([
            payload(deviceID: "peer-a", providers: ["claude": ["2026-12-01T10": (tokens: 100, requests: 1, cost: 0.01)]]),
            payload(deviceID: "peer-b", providers: ["claude": ["2026-12-01T10": (tokens: 250, requests: 4, cost: 0.02)]])
        ])
        #expect(result.peers.count == 2, "over-deduplication: two distinct devices collapsed")
        let bucket = result.bucketsByProviderUTCHour["claude"]?["2026-12-01T10"]
        #expect(bucket?.tokens == 350)
        #expect(bucket?.requests == 5)
    }

    // MARK: - Clamp / saturation

    @Test func hugeValuesClampAndSaturateWithoutTrapping() throws {
        let huge: Int64 = 9_223_372_036_854_775_000
        let result = normalize([
            payload(deviceID: "peer-huge-1", providers: ["claude": ["2026-12-01T10": (tokens: huge, requests: Int(Int32.max), cost: 1e300)]]),
            payload(deviceID: "peer-huge-2", providers: ["claude": ["2026-12-01T10": (tokens: huge, requests: Int(Int32.max), cost: 1e300)]])
        ])
        let bucket = try #require(result.bucketsByProviderUTCHour["claude"]?["2026-12-01T10"])
        #expect(bucket.tokens >= 1_000_000_000_000, "tokens were not clamped")
        #expect(bucket.tokens <= 2_000_000_000_000, "merged tokens are unbounded: \(bucket.tokens)")
        #expect(bucket.requests <= 20_000_000)
        #expect(bucket.cost.isFinite)
        #expect(result.peers.allSatisfy { $0.totalTokens >= 0 })
    }

    @Test func nonFiniteAndNegativeValuesAreDropped() {
        let result = normalize([
            payload(deviceID: "peer-neg", providers: ["claude": ["2026-12-01T10": (tokens: -1_000_000, requests: -50, cost: -9.5)]]),
            payload(deviceID: "peer-ok", providers: ["claude": ["2026-12-01T10": (tokens: 500, requests: 2, cost: 0.05)]])
        ])
        let bucket = result.bucketsByProviderUTCHour["claude"]?["2026-12-01T10"]
        #expect(bucket?.tokens == 500, "negative tokens were subtracted: \(String(describing: bucket?.tokens))")
        #expect(bucket?.requests == 2)
        #expect(abs((bucket?.cost ?? 0) - 0.05) < 1e-9)
    }

    // MARK: - Ignored payload count

    @Test func badJsonBadSchemaAndOversizeAreCounted() {
        let truncated = Data(String(decoding: payload(deviceID: "peer-trunc"), as: UTF8.self).prefix(40).utf8)
        let result = normalize([
            payload(deviceID: "peer-good"),
            Data("{not valid json".utf8),
            payload(deviceID: "peer-future", schemaVersion: 99),
            Data(count: AIUsageMultiDeviceSync.maxFileBytes + 1),
            truncated
        ])
        #expect(result.ignoredFileCount == 4,
                "expected bad JSON + bad schema + oversize + truncated to be counted, got \(result.ignoredFileCount)")
        #expect(result.peers.map(\.deviceID) == ["peer-good"])
    }

    @Test func emptyAndCleanInputsReportNothingIgnored() {
        let empty = normalize([])
        #expect(empty.peers.isEmpty)
        #expect(empty.bucketsByProviderUTCHour.isEmpty)
        #expect(empty.ignoredFileCount == 0)
        #expect(empty.trendSources.isEmpty)

        let clean = normalize([payload(deviceID: "peer-clean")])
        #expect(clean.ignoredFileCount == 0)
        #expect(clean.peers.count == 1)
    }

    // MARK: - Decoding surface

    @Test func decodePeerPayloadRejectsWhatTheNormalizerCounts() {
        #expect(AIUsageMultiDeviceSync.decodePeerPayload(payload(deviceID: "peer-a")) != nil)
        #expect(AIUsageMultiDeviceSync.decodePeerPayload(Data("{not json".utf8)) == nil)
        #expect(AIUsageMultiDeviceSync.decodePeerPayload(payload(deviceID: "peer-b", schemaVersion: 99)) == nil)
        #expect(AIUsageMultiDeviceSync.decodePeerPayload(Data()) == nil)
    }

    @Test func iso8601DatesWithAndWithoutFractionsDecode() {
        // Python writes "+00:00"; Swift writes "Z". Both must be understood.
        let plusOffset = payload(deviceID: "peer-py", updatedAt: "2026-12-01T10:05:00+00:00")
        let fractional = payload(deviceID: "peer-sw", updatedAt: "2026-12-01T10:05:00.500Z")
        let result = normalize([plusOffset, fractional])
        #expect(result.peers.count == 2)
        #expect(result.ignoredFileCount == 0)
        #expect(result.peers.allSatisfy { $0.updatedAt > Date(timeIntervalSince1970: 0) })
    }

    // MARK: - Seam into the TASK-009 split

    @Test func configuredDisplayNamesAreAppliedByPosition() {
        // `displayNames` are aligned with `payloads`; a configured label wins over the payload's own name so
        // the switcher can show what the user typed in Settings.
        let result = AIUsageMultiDeviceSync.normalizePeerPayloads(
            [payload(deviceID: "peer-a", name: "Payload Name A"),
             payload(deviceID: "peer-b", name: "Payload Name B")],
            excludingDeviceID: Self.localID,
            displayNames: ["Configured A", nil]
        )
        let names = result.trendSources.map { ($0.deviceID, $0.displayName) }
        #expect(names.contains { $0.0 == "peer-a" && $0.1 == "Configured A" },
                "a configured display name must win: \(names)")
        #expect(names.contains { $0.0 == "peer-b" && $0.1 == "Payload Name B" },
                "a nil configured name must fall back to the payload's name: \(names)")
    }

    @Test func emptyDisplayNamesKeepsPayloadNames() {
        let result = AIUsageMultiDeviceSync.normalizePeerPayloads(
            [payload(deviceID: "peer-a", name: "Payload Name A")],
            excludingDeviceID: Self.localID
        )
        #expect(result.trendSources.first?.displayName == "Payload Name A")
    }

    @Test func exposesEveryDedupedTrendSourceSoTheSwitcherStillCaps() {
        var payloads: [Data] = []
        for index in 0..<10 {
            payloads.append(payload(deviceID: "peer-\(index)",
                                    updatedAt: "2026-12-01T10:00:00Z",
                                    providers: ["claude": ["2026-12-01T10": (tokens: Int64(index + 1) * 100, requests: 1, cost: 0.01)]]))
        }
        let result = normalize(payloads)
        #expect(result.trendSources.count == 10,
                "the normalizer must expose every deduped device; the cap belongs to the caller, got \(result.trendSources.count)")
        #expect(AIUsageMultiDeviceSync.selectableTrendPeers(result.trendSources).count == 7)
        #expect(result.bucketsByProviderUTCHour["claude"]?["2026-12-01T10"]?.tokens == 5_500,
                "All must include every peer")
    }

    @Test func normalizerOutputFeedsTheSplitUnchanged() throws {
        let result = normalize([
            payload(deviceID: "peer-a", providers: ["claude": ["2026-12-01T10": (tokens: 600, requests: 2, cost: 0.06)]]),
            payload(deviceID: "peer-b", providers: ["claude": ["2026-12-01T10": (tokens: 400, requests: 1, cost: 0.04)]])
        ])
        let local = AIUsageMultiDeviceSync.DeviceTrendSource(
            deviceID: Self.localID, displayName: "Studio", platform: "macos",
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000),
            utcHoursByProvider: ["claude": ["2026-12-01T10": AIUsageDailyBucket(tokens: 500, cost: 0.05, requests: 1)]]
        )
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let histories = AIUsageMultiDeviceSync.projectDeviceHistories(
            local: local,
            peers: AIUsageMultiDeviceSync.selectableTrendPeers(result.trendSources),
            providerIDs: ["claude"],
            dayKeys: ["2026-12-01"],
            hourKeys: ["2026-12-01T10"],
            dayFormatter: AIUsageTrendWindow.dayFormatter(calendar: calendar),
            hourFormatter: AIUsageTrendWindow.hourFormatter(calendar: calendar)
        )
        let devices = try #require(histories["claude"])
        #expect(devices.count == 3, "This Mac + 2 peers")
        let deviceTotal = devices.reduce(Int64(0)) { $0 + ($1.hourlyHistory.first?.tokens ?? 0) }
        #expect(deviceTotal == 1_500, "local 500 + peer 600 + peer 400")
    }
}
