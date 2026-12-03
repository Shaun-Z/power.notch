//
//  SyncHardeningTests.swift
//
//  TASK-010 re-scoped. The shared sync folder is gone, so every filesystem-backed reader/writer test retired
//  with it; the surviving pieces are the two invariants that do not depend on a folder:
//
//    * write-skip decision (`shouldWriteSnapshot`) — Anchor ruled NOT retired: the allow-pull export writer
//      reuses it, so these 6 cases stay exactly as written.
//    * UTC -> local projection (`projectUTCHourBuckets`) — unaffected by the transport change.
//
//  Everything that used to read or write `device-*.json` files in a temp directory is now covered by
//  `PeerNormalizerTests` against in-memory `[Data]` payloads (dedupe, clamp, ignored counts).
//

import Foundation
import Testing
@testable import AIUsageCore

struct SyncHardeningTests {
    private func snapshot(
        deviceID: String = "device-a",
        updatedAt: Date,
        tokens: Int64 = 100
    ) -> AIUsageDeviceSyncSnapshot {
        AIUsageMultiDeviceSync.makeSnapshot(
            deviceID: deviceID,
            deviceName: "A",
            updatedAt: updatedAt,
            utcHourBucketsByProvider: [
                "claude": ["2026-01-01T10": AIUsageDailyBucket(tokens: tokens, cost: 0.1, requests: 1)]
            ]
        )
    }

    @Test func writeIsSkippedWhenNothingChangedAndTheLastWriteIsRecent() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let previous = snapshot(updatedAt: now.addingTimeInterval(-300))
        #expect(AIUsageMultiDeviceSync.shouldWriteSnapshot(snapshot(updatedAt: now), previous: previous, now: now) == false)
    }

    @Test func writeHappensWhenTheProvidersPayloadChanged() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let previous = snapshot(updatedAt: now.addingTimeInterval(-60), tokens: 100)
        let changed = snapshot(updatedAt: now, tokens: 101)
        #expect(AIUsageMultiDeviceSync.shouldWriteSnapshot(changed, previous: previous, now: now))
    }

    @Test func writeHappensAfterTheTenMinuteHeartbeat() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let stale = snapshot(updatedAt: now.addingTimeInterval(-660))
        #expect(AIUsageMultiDeviceSync.shouldWriteSnapshot(snapshot(updatedAt: now), previous: stale, now: now))
        // Exact boundary: 600 s is outside the "< 10 min" skip window.
        let boundary = snapshot(updatedAt: now.addingTimeInterval(-600))
        #expect(AIUsageMultiDeviceSync.shouldWriteSnapshot(snapshot(updatedAt: now), previous: boundary, now: now))
        // Just inside the window still skips.
        let inside = snapshot(updatedAt: now.addingTimeInterval(-599))
        #expect(AIUsageMultiDeviceSync.shouldWriteSnapshot(snapshot(updatedAt: now), previous: inside, now: now) == false)
    }

    @Test func firstWriteAlwaysHappens() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(AIUsageMultiDeviceSync.shouldWriteSnapshot(snapshot(updatedAt: now), previous: nil, now: now))
    }

    @Test func writeHappensWhenTheDeviceIDChangedOrTheClockWentBackwards() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let previous = snapshot(updatedAt: now.addingTimeInterval(-60))
        #expect(AIUsageMultiDeviceSync.shouldWriteSnapshot(
            snapshot(deviceID: "device-b", updatedAt: now), previous: previous, now: now))
        // Clock skew: a previous write stamped in the future must not freeze writes.
        let futurePrevious = snapshot(updatedAt: now.addingTimeInterval(3_600))
        #expect(AIUsageMultiDeviceSync.shouldWriteSnapshot(
            snapshot(updatedAt: now), previous: futurePrevious, now: now))
    }

    @Test func unchangedProvidersInDifferentInsertionOrderStillSkip() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let a = AIUsageDeviceSyncSnapshot(
            deviceID: "device-a", deviceName: "A", platform: "macos",
            updatedAt: now.addingTimeInterval(-60),
            providers: [
                "claude": ["2026-01-01T10": AIUsageSyncBucket(tokens: 1, requests: 1, costUSD: 0.1)],
                "codex": ["2026-01-01T10": AIUsageSyncBucket(tokens: 2, requests: 2, costUSD: 0.2)]
            ]
        )
        let b = AIUsageDeviceSyncSnapshot(
            deviceID: "device-a", deviceName: "A", platform: "macos",
            updatedAt: now,
            providers: [
                "codex": ["2026-01-01T10": AIUsageSyncBucket(tokens: 2, requests: 2, costUSD: 0.2)],
                "claude": ["2026-01-01T10": AIUsageSyncBucket(tokens: 1, requests: 1, costUSD: 0.1)]
            ]
        )
        #expect(AIUsageMultiDeviceSync.shouldWriteSnapshot(b, previous: a, now: now) == false)
    }

    private func formatter(_ timeZone: TimeZone, hourly: Bool) -> DateFormatter {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return hourly
            ? AIUsageTrendWindow.hourFormatter(calendar: calendar)
            : AIUsageTrendWindow.dayFormatter(calendar: calendar)
    }

    @Test func projectionUsesHalfHourOffsetsWithoutDst() throws {
        let buckets: [String: AIUsageDailyBucket] = [
            "2026-11-30T20": AIUsageDailyBucket(tokens: 100, cost: 0.1, requests: 1)
        ]
        // Asia/Kolkata is a permanent +05:30 zone (no DST).
        let kolkata = try #require(TimeZone(identifier: "Asia/Kolkata"))
        #expect(kolkata.secondsFromGMT(for: Date(timeIntervalSince1970: 1_795_608_000)) == 19_800)

        let hourProjection = AIUsageMultiDeviceSync.projectUTCHourBuckets(
            buckets,
            validKeys: ["2026-12-01T00", "2026-12-01T01", "2026-12-01T02"],
            targetFormatter: formatter(kolkata, hourly: true)
        )
        #expect(hourProjection["2026-12-01T01"]?.tokens == 100)
        #expect(hourProjection.count == 1)

        let dayProjection = AIUsageMultiDeviceSync.projectUTCHourBuckets(
            buckets,
            validKeys: ["2026-11-30", "2026-12-01"],
            targetFormatter: formatter(kolkata, hourly: false)
        )
        #expect(dayProjection["2026-12-01"]?.tokens == 100)
        #expect(dayProjection["2026-11-30"] == nil)
    }

    @Test func projectionHandlesNegativeFixedOffset() throws {
        let buckets: [String: AIUsageDailyBucket] = [
            "2026-11-30T02": AIUsageDailyBucket(tokens: 70, cost: 0.7, requests: 3)
        ]
        let fixed = try #require(TimeZone(secondsFromGMT: -12_600))  // -03:30, DST-free

        let hourly = AIUsageMultiDeviceSync.projectUTCHourBuckets(
            buckets,
            validKeys: ["2026-11-29T22", "2026-11-29T23"],
            targetFormatter: formatter(fixed, hourly: true)
        )
        #expect(hourly["2026-11-29T22"]?.tokens == 70)
        #expect(hourly["2026-11-29T22"]?.requests == 3)

        let daily = AIUsageMultiDeviceSync.projectUTCHourBuckets(
            buckets,
            validKeys: ["2026-11-28", "2026-11-29", "2026-11-30"],
            targetFormatter: formatter(fixed, hourly: false)
        )
        #expect(daily["2026-11-29"]?.tokens == 70)
        #expect(daily["2026-11-30"] == nil)
    }

    @Test func projectionIsIdentityInUTCAndDropsKeysOutsideTheWindow() throws {
        let buckets: [String: AIUsageDailyBucket] = [
            "2026-11-30T09": AIUsageDailyBucket(tokens: 1, cost: 0.01, requests: 1),
            "2026-01-01T09": AIUsageDailyBucket(tokens: 999, cost: 9.99, requests: 9)
        ]
        let utc = try #require(TimeZone(identifier: "UTC"))
        let hourly = AIUsageMultiDeviceSync.projectUTCHourBuckets(
            buckets,
            validKeys: ["2026-11-30T09"],
            targetFormatter: formatter(utc, hourly: true)
        )
        #expect(hourly.count == 1)
        #expect(hourly["2026-11-30T09"]?.tokens == 1)
        #expect(hourly["2026-01-01T09"] == nil, "a key outside the requested window must be dropped")

        #expect(AIUsageMultiDeviceSync.projectUTCHourBuckets([:], validKeys: ["2026-11-30"],
                                                             targetFormatter: formatter(utc, hourly: false)).isEmpty)
    }

    @Test func twoUTCHoursCollapsingIntoOneLocalHourAreSummed() throws {
        // A +00:30 fixed offset never shifts a UTC hour across a local-hour boundary, so hourly keys
        // stay distinct while daily bucketing still collapses them.
        let fixed = try #require(TimeZone(secondsFromGMT: 1_800))  // +00:30
        let buckets: [String: AIUsageDailyBucket] = [
            "2026-11-30T23": AIUsageDailyBucket(tokens: 10, cost: 0.01, requests: 1),
            "2026-11-30T22": AIUsageDailyBucket(tokens: 20, cost: 0.02, requests: 2)
        ]
        // 23:00Z -> 23:30 local (23), 22:00Z -> 22:30 local (22): still distinct hours.
        let hourly = AIUsageMultiDeviceSync.projectUTCHourBuckets(
            buckets,
            validKeys: ["2026-11-30T22", "2026-11-30T23"],
            targetFormatter: formatter(fixed, hourly: true)
        )
        #expect(hourly["2026-11-30T22"]?.tokens == 20)
        #expect(hourly["2026-11-30T23"]?.tokens == 10)

        // Daily buckets do merge: both UTC hours belong to local 2026-11-30.
        let daily = AIUsageMultiDeviceSync.projectUTCHourBuckets(
            buckets,
            validKeys: ["2026-11-30"],
            targetFormatter: formatter(fixed, hourly: false)
        )
        #expect(daily["2026-11-30"]?.tokens == 30)
        #expect(daily["2026-11-30"]?.requests == 3)
        #expect(abs((daily["2026-11-30"]?.cost ?? 0) - 0.03) < 1e-12)
    }
}
