import Foundation
import Testing
@testable import AIUsageCore

// TASK-022 — the "19Z:00" upgrade-window widget labels.
//
// Root cause: hourly widget points carried an absolute UTC key (`2026-11-01T19Z`) in `dayKey`, and the old widget's
// label rule appends `:00` to whatever follows the `T`, rendering "19Z:00".
//
// The landed contract:
//   * `dayKey` is the legacy LOCAL `yyyy-MM-dd'T'HH`; `absoluteHourKey` (optional) carries UTC;
//   * `AIUsageTrendWindow.legacyHourKey(for:timeZone:)` converts UTC -> legacy local;
//   * `AIUsageWidgetDailyPoint.widgetHour(in:)` is the bridge step (UTC identity + local dayKey);
//   * `id` prefers `absoluteHourKey`, so two fall-back hours cannot collapse into one bar;
//   * `shortDateLabel(timeZone:)` labels from `id`, so old local-only points still render.

private let newYork = TimeZone(identifier: "America/New_York")!
private let kolkata = TimeZone(identifier: "Asia/Kolkata")!   // +05:30, a half-hour zone
private let utc = TimeZone(secondsFromGMT: 0)!

private func instant(_ raw: String) -> Date {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.date(from: raw)!
}

private func calendar(_ zone: TimeZone) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    return calendar
}

/// 24 hourly points straight off the UTC clock, each carrying its UTC bucket's tokens, unbridged.
private func absoluteHourlyPoints(now: Date) -> (points: [AIUsageWidgetDailyPoint], buckets: [String: Int64]) {
    let keys = AIUsageTrendWindow.absoluteHourKeys(hours: 24, now: now)
    var buckets: [String: Int64] = [:]
    var points: [AIUsageWidgetDailyPoint] = []
    for (index, absolute) in keys.enumerated() {
        let tokens = Int64((index + 1) * 10)
        buckets[absolute] = tokens
        points.append(
            AIUsageWidgetDailyPoint(
                dayKey: absolute, absoluteHourKey: absolute, tokens: tokens, requests: 1,
                costs: [], selectedCost: nil
            )
        )
    }
    return (points, buckets)
}

/// Exactly what the OLD extension sees: no `absoluteHourKey`, and the old label rule.
private struct LegacyWidgetPoint: Decodable {
    let dayKey: String
    /// Pre-TASK-022 `shortDateLabel` for hourly buckets: everything after the `T`, with `:00` appended.
    var legacyShortDateLabel: String {
        guard let separator = dayKey.firstIndex(of: "T") else { return dayKey }
        return "\(dayKey[dayKey.index(after: separator)...]):00"
    }
}

struct LegacyExtensionUpgradeWindowTests {
    /// The regression itself: after the bridge, an old extension reading a NEW payload must never show `19Z:00`.
    @Test func bridgedPayloadsNeverRenderAZedHourInAnyTimeZone() throws {
        let cases: [(String, TimeZone)] = [
            ("2026-11-01T19:00:00Z", utc),
            ("2026-11-01T19:00:00Z", newYork),   // the upgrade window: 19Z is 15:00 in New York
            ("2026-10-31T20:00:00Z", kolkata),   // +05:30 crosses midnight
        ]
        for (raw, zone) in cases {
            let bridged = absoluteHourlyPoints(now: instant(raw)).points.map { $0.widgetHour(in: zone) }
            let decoded = try JSONDecoder().decode(
                [LegacyWidgetPoint].self, from: try JSONEncoder().encode(bridged)
            )
            #expect(decoded.count == 24, "expected 24 hourly points for \(zone.identifier)")
            for point in decoded {
                #expect(!point.legacyShortDateLabel.contains("Z"),
                        "an old extension would render \(point.legacyShortDateLabel) from \(point.dayKey)")
                let hour = Int(point.legacyShortDateLabel.prefix(2))
                #expect(hour != nil && (0..<24).contains(hour!),
                        "not a local hour: \(point.legacyShortDateLabel) from \(point.dayKey)")
            }
            if zone == newYork {
                // 2026-11-01 is the fall-back day: DST ended at 06:00Z, so 19Z is 14:00 EST, not 15:00 EDT.
                let afternoon = try #require(decoded.first { $0.legacyShortDateLabel == "14:00" },
                                             "19Z should bridge to 14:00 in New York (EST)")
                #expect(!afternoon.dayKey.hasSuffix("Z"), "bridged dayKey still carries a UTC marker")
            }
        }
    }

    /// Why the bridge exists: without it the same rule produces exactly the reported bug. Pinned so nobody
    /// "simplifies" the bridge away thinking the old rule is harmless.
    @Test func anUnbridgedAbsoluteKeyIsWhatProducedTheBug() {
        let absolute = absoluteHourlyPoints(now: instant("2026-11-01T19:00:00Z")).points.first { $0.dayKey == "2026-11-01T19Z" }
        let raw = try? #require(absolute)
        let legacyView = LegacyWidgetPoint(dayKey: raw?.dayKey ?? "")
        let legacyPoint = LegacyWidgetPoint(dayKey: "2026-11-01T19Z")
        #expect(legacyPoint.legacyShortDateLabel == "19Z:00",
                "the old rule should reproduce 19Z:00, got \(legacyPoint.legacyShortDateLabel)")
        _ = legacyView
    }
}

struct NewWidgetHourIdentityTests {
    /// 2026-11-01 in New York is the fall-back day: 01:00 happens twice, so two UTC hours share a legacy local key.
    @Test func theFallBackDayKeepsTwentyFourDistinctBarsAndTwoOneAmLabels() throws {
        let zone = newYork
        let bridged = absoluteHourlyPoints(now: instant("2026-11-01T12:00:00Z")).points.map { $0.widgetHour(in: zone) }
        #expect(bridged.count == 24, "expected 24 hourly points, got \(bridged.count)")
        #expect(Set(bridged.map(\.id)).count == 24, "identities are not unique: \(bridged.map(\.id))")
        #expect(Set(bridged.map(\.dayKey)).count < 24,
                "the fixture does not exercise the DST collision: every legacy key is already distinct")
        let labels = bridged.map { $0.shortDateLabel(timeZone: zone) }
        #expect(labels.filter { $0 == "01:00" }.count == 2,
                "expected two 01:00 labels on the fall-back day, got \(labels)")
        #expect(bridged.allSatisfy { $0.absoluteHourKey != nil }, "bridging dropped the UTC identity")
    }

    @Test func theSpringForwardDayKeepsTwentyFourPointsAndNoTwoAm() {
        let zone = newYork
        let bridged = absoluteHourlyPoints(now: instant("2026-03-08T12:00:00Z")).points.map { $0.widgetHour(in: zone) }
        #expect(bridged.count == 24, "expected 24 hourly points, got \(bridged.count)")
        #expect(Set(bridged.map(\.id)).count == 24, "identities are not unique on the spring-forward day")
        let labels = bridged.map { $0.shortDateLabel(timeZone: zone) }
        #expect(!labels.contains("02:00"), "02:00 does not exist on the spring-forward day but a point claims it")
    }

    @Test func bridgingPreservesEveryPerPointTotal() throws {
        let zone = newYork
        let source = absoluteHourlyPoints(now: instant("2026-11-01T12:00:00Z"))
        let bridged = source.points.map { $0.widgetHour(in: zone) }
        let total = bridged.reduce(Int64(0)) { $0 + $1.tokens }
        let expected = source.buckets.values.reduce(Int64(0), +)
        #expect(total == expected, "bridging changed the totals: \(total) vs \(expected)")
        #expect(bridged.reduce(0) { $0 + $1.requests } == 24, "request count changed during bridging")
        // Point-for-point: the token value must follow the UTC bucket it came from, not its neighbour.
        for (point, absolute) in zip(bridged, source.points.map(\.id)) {
            #expect(point.absoluteHourKey == absolute, "bridge reordered or rewrote identities")
            #expect(point.tokens == source.buckets[absolute], "tokens moved between buckets for \(absolute)")
        }
    }

    /// The bridge must be idempotent: a payload bridged twice must not drift.
    @Test func bridgingTwiceChangesNothing() {
        let zone = newYork
        let once = absoluteHourlyPoints(now: instant("2026-11-01T12:00:00Z")).points.map { $0.widgetHour(in: zone) }
        let twice = once.map { $0.widgetHour(in: zone) }
        #expect(once.map(\.id) == twice.map(\.id), "bridging twice changed the identities")
        #expect(once.map(\.dayKey) == twice.map(\.dayKey), "bridging twice changed the legacy keys")
        #expect(once.map { $0.shortDateLabel(timeZone: zone) } == twice.map { $0.shortDateLabel(timeZone: zone) },
                "bridging twice changed the labels")
    }
}

struct TASK022PayloadCompatibilityTests {
    /// An OLD payload (legacy local key, no absolute key) must decode and label correctly in the NEW widget.
    @Test func anOldPayloadStillDecodesAndLabels() throws {
        let json = """
        [{"dayKey": "2026-11-01T13", "tokens": 100, "cost": 0.1, "requests": 1},
         {"dayKey": "2026-11-01T14", "tokens": 200, "cost": 0.2, "requests": 2}]
        """
        let points = try JSONDecoder().decode([AIUsageWidgetDailyPoint].self, from: Data(json.utf8))
        #expect(points.count == 2)
        #expect(points.allSatisfy { $0.absoluteHourKey == nil }, "an old payload must not invent an absolute key")
        #expect(points.map { $0.shortDateLabel(timeZone: newYork) } == ["13:00", "14:00"],
                "old-payload labels are \(points.map { $0.shortDateLabel(timeZone: newYork) })")
        #expect(points.map(\.id) == ["2026-11-01T13", "2026-11-01T14"], "legacy identities changed")
    }

    /// A previous schema-4 payload written with MARKED (UTC) hourly keys must still decode; its labels come from the
    /// absolute key because `id` falls back to a `…Z` dayKey, which `hourLabel` also understands.
    @Test func aMarkedOnlyPayloadStillDecodesAndLabels() throws {
        let json = """
        [{"dayKey": "2026-11-01T19Z", "tokens": 100, "cost": 0.1, "requests": 1}]
        """
        let point = try #require(try JSONDecoder().decode([AIUsageWidgetDailyPoint].self, from: Data(json.utf8)).first)
        #expect(point.absoluteHourKey == nil)
        #expect(point.id == "2026-11-01T19Z", "the marked key did not survive as the identity")
        #expect(point.shortDateLabel(timeZone: newYork) == "14:00",
                "marked-only label is \(point.shortDateLabel(timeZone: newYork))")
    }

    /// Daily points are days: no absolute hour key, and the `M/d` label survives.
    @Test func dailyPointsCarryNoAbsoluteKey() throws {
        let json = """
        [{"dayKey": "2026-11-01", "tokens": 1000, "cost": 0.5, "requests": 3}]
        """
        let day = try #require(try JSONDecoder().decode([AIUsageWidgetDailyPoint].self, from: Data(json.utf8)).first)
        #expect(day.absoluteHourKey == nil, "a daily point carries an absolute hour key")
        #expect(day.shortDateLabel(timeZone: newYork) == "11/1", "daily label is \(day.shortDateLabel(timeZone: newYork))")
        #expect(day.widgetHour(in: newYork).absoluteHourKey == nil, "bridging invented a key for a daily point")
    }

    /// The wire schema must not move, and an hourly point round-trips identity and label intact.
    @Test func hourlyPointsRoundTripWithIdentityAndLabel() throws {
        let zone = kolkata
        let point = AIUsageWidgetDailyPoint(
            dayKey: "2026-11-02T00", absoluteHourKey: "2026-11-01T19Z",
            tokens: 42, requests: 1, costs: [], selectedCost: nil
        )
        let data = try JSONEncoder().encode(point)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["dayKey"] as? String == "2026-11-02T00", "dayKey is not the legacy local key: \(object)")
        #expect(object["absoluteHourKey"] as? String == "2026-11-01T19Z", "absolute key missing: \(object)")
        #expect((object["dayKey"] as? String)?.hasSuffix("Z") != true, "dayKey still carries a UTC marker")

        let decoded = try JSONDecoder().decode(AIUsageWidgetDailyPoint.self, from: data)
        #expect(decoded.id == point.id, "identity changed across the round trip")
        #expect(decoded.shortDateLabel(timeZone: zone) == point.shortDateLabel(timeZone: zone),
                "label changed across the round trip")
        #expect(decoded.tokens == point.tokens && decoded.requests == point.requests)
    }
}

struct HourKeyConversionTests {
    @Test func utcKeysConvertToLegacyLocalKeysPerZone() throws {
        let cases: [(String, TimeZone, String)] = [
            ("2026-11-01T19Z", utc, "2026-11-01T19"),
            ("2026-11-01T19Z", newYork, "2026-11-01T14"),   // 14:00 EST: DST ended at 06:00Z that day
            ("2026-11-01T19Z", kolkata, "2026-11-02T00"),   // +05:30 crosses midnight
            ("2026-10-31T20Z", kolkata, "2026-11-01T01"),
            ("2026-11-01T04Z", newYork, "2026-11-01T00"),
            ("2026-11-01T05Z", newYork, "2026-11-01T01"),   // the hour that occurs twice
            ("2026-11-01T06Z", newYork, "2026-11-01T01"),   // ...and the second occurrence, same legacy key
        ]
        for (absolute, zone, expected) in cases {
            let converted = try #require(AIUsageTrendWindow.legacyHourKey(for: absolute, timeZone: zone),
                                        "no conversion for \(absolute) in \(zone.identifier)")
            #expect(converted == expected, "\(absolute) in \(zone.identifier) became \(converted), expected \(expected)")
        }
    }

    @Test func invalidAbsoluteKeysConversionReturnsNil() {
        for bad in ["", "2026-11-01T19", "not-a-key", "2026-13-01T19Z", "2026-11-01T19Zx"] {
            #expect(AIUsageTrendWindow.legacyHourKey(for: bad, timeZone: newYork) == nil,
                    "converted an invalid key: \(bad.debugDescription)")
        }
    }

    @Test func identityPrefersTheAbsoluteKeyAndFallsBackToTheLegacyOne() {
        // Same instant expressed both ways: 19Z is 14:00 in New York on 2026-11-01 (EST after the fall-back).
        let bridged = AIUsageWidgetDailyPoint(
            dayKey: "2026-11-01T14", absoluteHourKey: "2026-11-01T19Z",
            tokens: 1, requests: 1, costs: [], selectedCost: nil
        )
        let legacyOnly = AIUsageWidgetDailyPoint(
            dayKey: "2026-11-01T14", tokens: 1, requests: 1, costs: [], selectedCost: nil
        )
        #expect(bridged.id == "2026-11-01T19Z", "identity is \(bridged.id)")
        #expect(legacyOnly.id == "2026-11-01T14", "identity is \(legacyOnly.id)")
        #expect(bridged.shortDateLabel(timeZone: newYork) == legacyOnly.shortDateLabel(timeZone: newYork),
                "the same instant labelled differently with and without the absolute key")
    }

    @Test func conversionIsDeterministicAndUsesTheGivenZone() throws {
        let first = try #require(AIUsageTrendWindow.legacyHourKey(for: "2026-11-01T19Z", timeZone: kolkata))
        let second = try #require(AIUsageTrendWindow.legacyHourKey(for: "2026-11-01T19Z", timeZone: kolkata))
        #expect(first == second, "conversion is not deterministic: \(first) vs \(second)")
        let inNewYork = try #require(AIUsageTrendWindow.legacyHourKey(for: "2026-11-01T19Z", timeZone: newYork))
        #expect(first != inNewYork, "the timeZone argument is being ignored: both gave \(first)")
    }
}
