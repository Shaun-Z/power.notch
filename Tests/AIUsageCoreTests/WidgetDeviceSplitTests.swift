//
//  WidgetDeviceSplitTests.swift
//
//  TASK-009 spec 1/2/3 — pure per-device trend split (`AIUsageMultiDeviceSync.projectDeviceHistories`).
//
//  Invariants under test:
//    * gating: no peers -> no device histories at all (the caller additionally requires sync enabled);
//    * the local device is always first and is the only one with `isLocal`;
//    * points are zero-filled in the caller's ordered key lists;
//    * every cost inside a device series is `.localEstimate` (no ledger/balance attribution per device);
//    * device tokens/requests/local-estimate sum to the merged values (exactly when <= 7 peers);
//    * the 8-device cap applies only to this list, is recency-ordered, and never drops this Mac;
//    * per-device projection goes through the same UTC->local path as the merged series (+05:30, -03:30, UTC).
//

import Foundation
import Testing
@testable import AIUsageCore

struct WidgetDeviceSplitTests {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)
    private static let localID = "mac-local"

    // MARK: - Helpers

    private func formatters(_ timeZone: String) -> (day: DateFormatter, hour: DateFormatter) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZone) ?? TimeZone(secondsFromGMT: 0)!
        return (AIUsageTrendWindow.dayFormatter(calendar: calendar),
                AIUsageTrendWindow.hourFormatter(calendar: calendar))
    }

    private func source(
        _ deviceID: String,
        name: String? = nil,
        platform: String = "macos",
        updatedAt: Date? = nil,
        hours: [String: [String: AIUsageDailyBucket]]
    ) -> AIUsageMultiDeviceSync.DeviceTrendSource {
        AIUsageMultiDeviceSync.DeviceTrendSource(
            deviceID: deviceID,
            displayName: name ?? deviceID,
            platform: platform,
            updatedAt: updatedAt ?? base,
            utcHoursByProvider: hours
        )
    }

    private func localSource(hours: [String: [String: AIUsageDailyBucket]], updatedAt: Date? = nil)
        -> AIUsageMultiDeviceSync.DeviceTrendSource
    {
        source(Self.localID, name: "Studio", updatedAt: updatedAt, hours: hours)
    }

    private func bucket(tokens: Int64, requests: Int = 1, cost: Double = 0.01) -> AIUsageDailyBucket {
        AIUsageDailyBucket(tokens: tokens, cost: cost, requests: requests)
    }

    /// Merged local-key series for one provider, computed independently of the split (union -> project).
    private func mergedLocalSeries(
        sources: [AIUsageMultiDeviceSync.DeviceTrendSource],
        provider: String,
        validKeys: Set<String>,
        formatter: DateFormatter
    ) -> [String: AIUsageDailyBucket] {
        var union: [String: AIUsageDailyBucket] = [:]
        for device in sources {
            for (key, value) in device.utcHoursByProvider[provider] ?? [:] {
                var existing = union[key] ?? AIUsageDailyBucket()
                existing.tokens += value.tokens
                existing.requests += value.requests
                existing.cost += value.cost
                union[key] = existing
            }
        }
        return AIUsageMultiDeviceSync.projectUTCHourBuckets(union, validKeys: validKeys, targetFormatter: formatter)
    }

    private func sumTokens(_ histories: [AIUsageWidgetDeviceHistory], dayKey: String) -> Int64 {
        histories.reduce(Int64(0)) { total, history in
            total + (history.dailyHistory.first { $0.dayKey == dayKey }?.tokens ?? 0)
        }
    }

    // MARK: - Gating (spec 2)

    @Test func noPeersProducesNoDeviceHistories() {
        let fmt = formatters("UTC")
        let result = AIUsageMultiDeviceSync.projectDeviceHistories(
            local: localSource(hours: ["claude": ["2026-11-30T10": bucket(tokens: 500)]]),
            peers: [],
            providerIDs: ["claude"],
            dayKeys: ["2026-11-30"],
            hourKeys: ["2026-11-30T10"],
            dayFormatter: fmt.day,
            hourFormatter: fmt.hour
        )
        #expect(result.isEmpty, "zero peers must not produce per-device data")
    }

    @Test func emptyProviderListProducesNothing() {
        let fmt = formatters("UTC")
        let result = AIUsageMultiDeviceSync.projectDeviceHistories(
            local: localSource(hours: ["claude": ["2026-11-30T10": bucket(tokens: 500)]]),
            peers: [source("peer-a", hours: ["claude": ["2026-11-30T10": bucket(tokens: 100)]])],
            providerIDs: [],
            dayKeys: ["2026-11-30"],
            hourKeys: ["2026-11-30T10"],
            dayFormatter: fmt.day,
            hourFormatter: fmt.hour
        )
        #expect(result.isEmpty)
    }

    @Test func onePeerProducesThisMacPlusThatPeer() throws {
        let fmt = formatters("UTC")
        let result = AIUsageMultiDeviceSync.projectDeviceHistories(
            local: localSource(hours: ["claude": ["2026-11-30T10": bucket(tokens: 500)]]),
            peers: [source("peer-a", name: "Alpha", platform: "linux",
                           hours: ["claude": ["2026-11-30T10": bucket(tokens: 100)]])],
            providerIDs: ["claude"],
            dayKeys: ["2026-11-30"],
            hourKeys: ["2026-11-30T10"],
            dayFormatter: fmt.day,
            hourFormatter: fmt.hour
        )
        let devices = try #require(result["claude"])
        #expect(devices.count == 2)
        #expect(devices.first?.isLocal == true)
        #expect(devices.first?.deviceID == Self.localID)
        #expect(devices.last?.deviceID == "peer-a")
        #expect(devices.last?.platform == "linux")
        #expect(devices.last?.isLocal == false)
        #expect(devices.last?.dailyHistory.first?.tokens == 100)
    }

    // MARK: - Shape of a series

    @Test func pointsAreZeroFilledInTheCallersOrderedKeys() throws {
        let fmt = formatters("UTC")
        let dayKeys = ["2026-11-28", "2026-11-29", "2026-11-30"]
        let hourKeys = ["2026-11-30T08", "2026-11-30T09", "2026-11-30T10"]
        let result = AIUsageMultiDeviceSync.projectDeviceHistories(
            local: localSource(hours: ["claude": ["2026-11-30T10": bucket(tokens: 500, requests: 3)]]),
            peers: [source("peer-a", hours: ["claude": ["2026-11-29T09": bucket(tokens: 7)]])],
            providerIDs: ["claude"],
            dayKeys: dayKeys,
            hourKeys: hourKeys,
            dayFormatter: fmt.day,
            hourFormatter: fmt.hour
        )
        let devices = try #require(result["claude"])
        for device in devices {
            #expect(device.dailyHistory.map(\.dayKey) == dayKeys, "daily keys must follow the caller's order")
            #expect(device.hourlyHistory.map(\.dayKey) == hourKeys, "hourly keys must follow the caller's order")
        }
        let peer = try #require(devices.first { $0.deviceID == "peer-a" })
        #expect(peer.dailyHistory.map(\.tokens) == [0, 7, 0], "missing days must be zero-filled, not omitted")
        let mac = try #require(devices.first { $0.isLocal })
        #expect(mac.hourlyHistory.first { $0.dayKey == "2026-11-30T10" }?.tokens == 500)
        #expect(mac.hourlyHistory.first { $0.dayKey == "2026-11-30T08" }?.tokens == 0)
    }

    /// Anchor's design finding: `AIUsageWidgetDailyPoint.costs` carries the provenance, so assert on the
    /// cost ARRAY, not on totals. A per-device series may only ever contain `.localEstimate`.
    @Test func everyDeviceCostIsLocalEstimate() throws {
        let fmt = formatters("UTC")
        let result = AIUsageMultiDeviceSync.projectDeviceHistories(
            local: localSource(hours: ["claude": ["2026-11-30T10": bucket(tokens: 500, cost: 0.42)]]),
            peers: [source("peer-a", hours: ["claude": ["2026-11-30T10": bucket(tokens: 100, cost: 0.08)]])],
            providerIDs: ["claude"],
            dayKeys: ["2026-11-30"],
            hourKeys: ["2026-11-30T10"],
            dayFormatter: fmt.day,
            hourFormatter: fmt.hour
        )
        let devices = try #require(result["claude"])
        #expect(devices.count == 2)
        for device in devices {
            for point in device.dailyHistory + device.hourlyHistory {
                for cost in point.costs {
                    #expect(cost.source == .localEstimate,
                            "\(device.deviceID) carried a non-estimate cost source: \(cost.source)")
                    #expect(cost.currency == "USD")
                }
                if let selected = point.selectedCost {
                    #expect(selected.source == .localEstimate)
                }
            }
        }
        let mac = try #require(devices.first { $0.isLocal })
        let macPoint = try #require(mac.dailyHistory.first)
        #expect(abs((macPoint.selectedCost?.amount ?? 0) - 0.42) < 1e-9)
    }

    @Test func zeroCostPointsCarryNoCostEntries() throws {
        let fmt = formatters("UTC")
        let result = AIUsageMultiDeviceSync.projectDeviceHistories(
            local: localSource(hours: [:]),
            peers: [source("peer-a", hours: ["claude": ["2026-11-30T10": bucket(tokens: 5, cost: 0)]])],
            providerIDs: ["claude"],
            dayKeys: ["2026-11-29"],
            hourKeys: ["2026-11-30T10"],
            dayFormatter: fmt.day,
            hourFormatter: fmt.hour
        )
        let devices = try #require(result["claude"])
        let peer = try #require(devices.first { $0.deviceID == "peer-a" })
        let dayPoint = try #require(peer.dailyHistory.first { $0.dayKey == "2026-11-29" })
        #expect(dayPoint.costs.isEmpty, "a zero-usage day must not fabricate a zero cost entry")
        #expect(dayPoint.selectedCost == nil)
        #expect(dayPoint.cost == 0)
    }

    @Test func providersAreSplitIndependently() throws {
        let fmt = formatters("UTC")
        let result = AIUsageMultiDeviceSync.projectDeviceHistories(
            local: localSource(hours: ["claude": ["2026-11-30T10": bucket(tokens: 500)]]),
            peers: [source("peer-a", hours: ["claude": ["2026-11-30T10": bucket(tokens: 100)]])],
            providerIDs: ["claude", "codex"],
            dayKeys: ["2026-11-30"],
            hourKeys: ["2026-11-30T10"],
            dayFormatter: fmt.day,
            hourFormatter: fmt.hour
        )
        #expect(result.keys.sorted() == ["claude", "codex"])
        let codex = try #require(result["codex"])
        #expect(codex.count == 2, "a provider with no peer data still lists both devices")
        #expect(codex.allSatisfy { $0.dailyHistory.allSatisfy { $0.tokens == 0 } })
    }

    // MARK: - Sums (spec 1)

    @Test func deviceValuesSumToTheMergedValuesWhenWithinTheCap() {
        let fmt = formatters("UTC")
        let local = localSource(hours: ["claude": ["2026-11-30T10": bucket(tokens: 500, requests: 2, cost: 0.05)]])
        let peers = [
            source("peer-a", hours: ["claude": ["2026-11-30T10": bucket(tokens: 1_000, requests: 3, cost: 0.10)]]),
            source("peer-b", hours: ["claude": ["2026-11-30T10": bucket(tokens: 250, requests: 1, cost: 0.02)]])
        ]
        let result = AIUsageMultiDeviceSync.projectDeviceHistories(
            local: local, peers: peers, providerIDs: ["claude"],
            dayKeys: ["2026-11-30"], hourKeys: ["2026-11-30T10"],
            dayFormatter: fmt.day, hourFormatter: fmt.hour
        )
        let devices = result["claude"] ?? []
        #expect(devices.count == 3)

        let mergedHours = mergedLocalSeries(sources: [local] + peers, provider: "claude",
                                           validKeys: ["2026-11-30T10"], formatter: fmt.hour)
        let mergedDay = mergedLocalSeries(sources: [local] + peers, provider: "claude",
                                          validKeys: ["2026-11-30"], formatter: fmt.day)

        let mergedTokens = mergedDay["2026-11-30"]?.tokens ?? 0
        #expect(sumTokens(devices, dayKey: "2026-11-30") == mergedTokens)
        #expect(mergedTokens == 1_750)

        let deviceRequests = devices.reduce(0) { $0 + ($1.dailyHistory.first?.requests ?? 0) }
        #expect(deviceRequests == (mergedDay["2026-11-30"]?.requests ?? -1))

        let deviceCost = devices.reduce(0.0) { $0 + ($1.dailyHistory.first?.selectedCost?.amount ?? 0) }
        #expect(abs(deviceCost - (mergedDay["2026-11-30"]?.cost ?? -1)) < 1e-9)

        // Hour series must satisfy the same law.
        let deviceHourTokens = devices.reduce(Int64(0)) { total, device in
            total + (device.hourlyHistory.first { $0.dayKey == "2026-11-30T10" }?.tokens ?? 0)
        }
        #expect(deviceHourTokens == (mergedHours["2026-11-30T10"]?.tokens ?? 0))
    }

    // MARK: - Projection (spec 1)

    @Test func projectionMatchesTheMergedPathInHalfHourZone() throws {
        let fmt = formatters("Asia/Kolkata")   // +05:30, no DST
        let local = localSource(hours: ["claude": ["2026-11-30T20": bucket(tokens: 400)]])
        let peers = [source("peer-a", hours: ["claude": ["2026-11-30T20": bucket(tokens: 600)]])]
        let dayKeys = ["2026-11-30", "2026-12-01"]
        let hourKeys = ["2026-11-30T23", "2026-12-01T00", "2026-12-01T01"]

        let result = AIUsageMultiDeviceSync.projectDeviceHistories(
            local: local, peers: peers, providerIDs: ["claude"],
            dayKeys: dayKeys, hourKeys: hourKeys, dayFormatter: fmt.day, hourFormatter: fmt.hour
        )
        let devices = try #require(result["claude"])
        // 20:00Z on Nov 30 is 01:30 on Dec 1 in +05:30.
        for device in devices {
            #expect((device.dailyHistory.first { $0.dayKey == "2026-12-01" }?.tokens ?? 0) > 0,
                    "\(device.deviceID) did not land on Dec 1")
            #expect(device.dailyHistory.first { $0.dayKey == "2026-11-30" }?.tokens == 0)
            #expect((device.hourlyHistory.first { $0.dayKey == "2026-12-01T01" }?.tokens ?? 0) > 0)
            #expect(device.hourlyHistory.first { $0.dayKey == "2026-11-30T23" }?.tokens == 0)
        }
        #expect(sumTokens(devices, dayKey: "2026-12-01") == 1_000)
    }

    @Test func projectionHandlesNegativeFixedOffset() throws {
        let zone = try #require(TimeZone(secondsFromGMT: -12_600))   // -03:30
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let dayFormatter = AIUsageTrendWindow.dayFormatter(calendar: calendar)
        let hourFormatter = AIUsageTrendWindow.hourFormatter(calendar: calendar)

        let result = AIUsageMultiDeviceSync.projectDeviceHistories(
            local: localSource(hours: ["claude": ["2026-11-30T02": bucket(tokens: 70)]]),
            peers: [source("peer-a", hours: ["claude": ["2026-11-30T02": bucket(tokens: 30)]])],
            providerIDs: ["claude"],
            dayKeys: ["2026-11-29", "2026-11-30"],
            hourKeys: ["2026-11-29T22", "2026-11-29T23"],
            dayFormatter: dayFormatter,
            hourFormatter: hourFormatter
        )
        let devices = try #require(result["claude"])
        #expect(sumTokens(devices, dayKey: "2026-11-29") == 100)
        #expect(sumTokens(devices, dayKey: "2026-11-30") == 0)
        for device in devices {
            #expect((device.hourlyHistory.first { $0.dayKey == "2026-11-29T22" }?.tokens ?? 0) > 0)
            #expect(device.hourlyHistory.first { $0.dayKey == "2026-11-29T23" }?.tokens == 0)
        }
    }

    @Test func projectionIsIdentityInUTC() throws {
        let fmt = formatters("UTC")
        let result = AIUsageMultiDeviceSync.projectDeviceHistories(
            local: localSource(hours: ["claude": ["2026-11-30T09": bucket(tokens: 5)]]),
            peers: [source("peer-a", hours: ["claude": ["2026-11-30T09": bucket(tokens: 6)]])],
            providerIDs: ["claude"],
            dayKeys: ["2026-11-30"],
            hourKeys: ["2026-11-30T09"],
            dayFormatter: fmt.day,
            hourFormatter: fmt.hour
        )
        let devices = try #require(result["claude"])
        #expect(devices.first { $0.isLocal }?.hourlyHistory.first?.tokens == 5)
        #expect(devices.first { !$0.isLocal }?.hourlyHistory.first?.tokens == 6)
    }

    // MARK: - Cap (spec 3): split is UNCAPPED, capping is a separate pure step

    /// Peers 0..9 with increasing `updatedAt`, 100..1_000 tokens, one bucket each.
    private func tenPeers() -> [AIUsageMultiDeviceSync.DeviceTrendSource] {
        (0..<10).map { index in
            source(
                "peer-\(index)",
                name: "Peer \(index)",
                platform: "linux",
                updatedAt: base.addingTimeInterval(Double(index) * 60),
                hours: ["claude": ["2026-11-30T10": bucket(tokens: Int64(index + 1) * 100)]]
            )
        }
    }

    /// The split itself must not cap: it returns this Mac plus EVERY supplied peer, in the caller's order.
    /// Capping happens once, in `selectableTrendPeers`, so "All" and the switcher stay independent.
    @Test func uncappedSplitReturnsThisMacPlusEverySuppliedPeerInCallerOrder() throws {
        let fmt = formatters("UTC")
        let peers = tenPeers()
        let result = AIUsageMultiDeviceSync.projectDeviceHistories(
            local: localSource(hours: ["claude": ["2026-11-30T10": bucket(tokens: 1_000)]]),
            peers: peers,
            providerIDs: ["claude"],
            dayKeys: ["2026-11-30"], hourKeys: ["2026-11-30T10"],
            dayFormatter: fmt.day, hourFormatter: fmt.hour
        )
        let devices = try #require(result["claude"])
        #expect(devices.count == 11, "the split must not cap: expected this Mac + 10 peers, got \(devices.count)")
        #expect(devices.first?.isLocal == true)
        #expect(devices.map(\.deviceID) == [Self.localID] + peers.map(\.deviceID),
                "the split must preserve the caller's peer order: \(devices.map(\.deviceID))")
    }

    @Test func selectableTrendPeersKeepsTheSevenNewest() {
        let selected = AIUsageMultiDeviceSync.selectableTrendPeers(tenPeers())
        #expect(selected.count == AIUsageMultiDeviceSync.maxTrendPeers)
        #expect(selected.map(\.deviceID) == ["peer-9", "peer-8", "peer-7", "peer-6",
                                              "peer-5", "peer-4", "peer-3"],
                "unexpected selection or order: \(selected.map(\.deviceID))")
    }

    @Test func selectableTrendPeersDoesNotPadBelowTheCap() {
        #expect(AIUsageMultiDeviceSync.selectableTrendPeers([]).isEmpty)
        let three = Array(tenPeers().prefix(3))
        #expect(AIUsageMultiDeviceSync.selectableTrendPeers(three).count == 3, "must not pad to 7")
        let seven = Array(tenPeers().prefix(7))
        #expect(AIUsageMultiDeviceSync.selectableTrendPeers(seven).count == 7)
        let eight = Array(tenPeers().prefix(8))
        #expect(AIUsageMultiDeviceSync.selectableTrendPeers(eight).count == 7,
                "the eighth peer must be dropped")
    }

    @Test func selectableTrendPeersTieBreakIsDeterministicByNameThenID() {
        let sameTime = base
        let peers = [
            source("id-b", name: "beta", updatedAt: sameTime, hours: [:]),
            source("id-z", name: "Alpha", updatedAt: sameTime, hours: [:]),
            source("id-a", name: "Alpha", updatedAt: sameTime, hours: [:])
        ]
        let selected = AIUsageMultiDeviceSync.selectableTrendPeers(peers)
        #expect(selected.map(\.deviceID) == ["id-a", "id-z", "id-b"],
                "equal timestamps must break by case-insensitive name then ID: \(selected.map(\.deviceID))")
        // Input order must not matter.
        #expect(AIUsageMultiDeviceSync.selectableTrendPeers([peers[2], peers[0], peers[1]]).map(\.deviceID)
                == selected.map(\.deviceID))
        // Repeated calls must agree.
        #expect(AIUsageMultiDeviceSync.selectableTrendPeers(peers).map(\.deviceID) == selected.map(\.deviceID))
    }

    @Test func cappedProjectionHasEightDevicesAndNeverDropsThisMac() throws {
        let fmt = formatters("UTC")
        let peers = tenPeers()
        // This Mac is the LEAST recently updated entity in the whole set.
        let local = localSource(hours: ["claude": ["2026-11-30T10": bucket(tokens: 1_000)]],
                                updatedAt: base.addingTimeInterval(-3_600))
        let result = AIUsageMultiDeviceSync.projectDeviceHistories(
            local: local,
            peers: AIUsageMultiDeviceSync.selectableTrendPeers(peers),
            providerIDs: ["claude"],
            dayKeys: ["2026-11-30"], hourKeys: ["2026-11-30T10"],
            dayFormatter: fmt.day, hourFormatter: fmt.hour
        )
        let devices = try #require(result["claude"])
        #expect(devices.count == 8, "expected 8 selectable devices, got \(devices.count)")
        #expect(devices.first?.isLocal == true, "this Mac must stay first and present")
        #expect(devices.map(\.deviceID) == [Self.localID, "peer-9", "peer-8", "peer-7", "peer-6",
                                            "peer-5", "peer-4", "peer-3"],
                "kept the wrong peers or the wrong order: \(devices.map(\.deviceID))")
    }

    /// Stronger form of Anchor's <=7-peer rule: with the FULL peer set the devices always sum to All exactly.
    @Test func fullPeerSetSumsToAllExactly() {
        let fmt = formatters("UTC")
        let peers = tenPeers()
        let local = localSource(hours: ["claude": ["2026-11-30T10": bucket(tokens: 1_000, requests: 2, cost: 0.4)]])
        let result = AIUsageMultiDeviceSync.projectDeviceHistories(
            local: local, peers: peers, providerIDs: ["claude"],
            dayKeys: ["2026-11-30"], hourKeys: ["2026-11-30T10"],
            dayFormatter: fmt.day, hourFormatter: fmt.hour
        )
        let devices = result["claude"] ?? []
        #expect(devices.count == 11)

        let mergedHour = mergedLocalSeries(sources: [local] + peers, provider: "claude",
                                           validKeys: ["2026-11-30T10"], formatter: fmt.hour)
        let mergedDay = mergedLocalSeries(sources: [local] + peers, provider: "claude",
                                          validKeys: ["2026-11-30"], formatter: fmt.day)
        let allHour = mergedHour["2026-11-30T10"]?.tokens ?? 0
        let allDay = mergedDay["2026-11-30"]?.tokens ?? 0
        #expect(devices.reduce(Int64(0)) { $0 + ($1.hourlyHistory.first?.tokens ?? 0) } == allHour,
                "the full peer set must reconstruct All exactly")
        #expect(sumTokens(devices, dayKey: "2026-11-30") == allDay)
        #expect(allHour == 6_500)
    }

    /// With the cap applied, the switcher legitimately shows less than All; the shortfall must be exactly
    /// the dropped peers' contribution and All must still contain them.
    @Test func cappedProjectionFallsShortOfAllByExactlyTheDroppedPeers() throws {
        let fmt = formatters("UTC")
        let peers = tenPeers()
        let local = localSource(hours: ["claude": ["2026-11-30T10": bucket(tokens: 1_000)]])
        let result = AIUsageMultiDeviceSync.projectDeviceHistories(
            local: local, peers: AIUsageMultiDeviceSync.selectableTrendPeers(peers), providerIDs: ["claude"],
            dayKeys: ["2026-11-30"], hourKeys: ["2026-11-30T10"],
            dayFormatter: fmt.day, hourFormatter: fmt.hour
        )
        let devices = try #require(result["claude"])
        let shown = devices.reduce(Int64(0)) { $0 + ($1.hourlyHistory.first?.tokens ?? 0) }

        let all = mergedLocalSeries(sources: [local] + peers, provider: "claude",
                                    validKeys: ["2026-11-30T10"], formatter: fmt.hour)["2026-11-30T10"]?.tokens ?? 0
        #expect(all == 6_500, "All must include every peer")
        #expect(shown < all, "the capped switcher must show less than All")
        // The three dropped peers are the oldest: peer-0/1/2 with 100, 200 and 300 tokens.
        #expect(all - shown == 600,
                "the shortfall must equal exactly the dropped peers' contribution, got \(all - shown)")
    }
}
