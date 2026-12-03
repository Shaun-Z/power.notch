//
//  FlightAcceptanceAndHourKeysTests.swift  [DRAFT for TASK-018 — verification/drafts/t18, wired to the landed API]
//
//  Batch D: F9 (one accepted-flight decision drives the overlay AND the native ring opacity gate) and F10 (hourly
//  buckets keyed by absolute UTC hour, only labels localized).
//
//  Landed surface:
//    AIUsageFlightTargetResolver.visibility(isFlightActive:hasRenderableTarget:) -> Visibility
//        .showOverlay, .showNativeRings           (ONE shared native gate - see the note below)
//    AIUsageTrendWindow.absoluteHourKeys(hours:now:)   -> [String]   bare UTC hours, trailing elapsed hours
//    AIUsageTrendWindow.absoluteHourFormatter()        -> DateFormatter  "yyyy-MM-dd'T'HH'Z'" marked widget keys
//    AIUsageTrendWindow.hourLabel(for:timeZone:)       -> String?   localizes marked keys; legacy bare keys keep HH:00
//
//  IMPORTANT (Developer's design): the native rings share ONE opacity gate, and the existing SwiftUI container
//  cross-fade decides which native ring is actually visible. So "exactly one native" is NOT assertable - a veto must
//  leave BOTH natives permitted. The invariant here is: the overlay is shown XOR the natives are permitted, and there
//  is never a frame where nothing at all is permitted.
//

import Foundation
import Testing
@testable import AIUsageCore

private let ny = TimeZone(identifier: "America/New_York")!
private let kolkata = TimeZone(identifier: "Asia/Kolkata")!
private let utc = TimeZone(identifier: "UTC")!

private func instant(_ iso: String) -> Date {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.date(from: iso)!
}

// MARK: - F9

struct FlightAcceptanceTests {
    /// The three interesting inputs: a live flight with a renderable target, a live flight without one (veto), and
    /// no flight at all (idle).
    private enum Frame {
        case accepted, vetoed, idle
        static let all: [Frame] = [.accepted, .vetoed, .idle]
        var arguments: (Bool, Bool) {
            switch self {
            case .accepted: return (true, true)
            case .vetoed: return (true, false)
            case .idle: return (false, false)
            }
        }
    }

    @Test func anAcceptedFlightShowsTheOverlayAndSuppressesTheNatives() {
        let visibility = AIUsageFlightTargetResolver.visibility(isFlightActive: true, hasRenderableTarget: true)
        #expect(visibility.showOverlay, "an accepted flight must draw the overlay")
        #expect(visibility.showNativeRings == false,
                "the natives must be suppressed while the overlay owns the ring")
    }

    @Test func aVetoedFlightHidesTheOverlayButPermitsBothNatives() {
        // Veto = the flight is live but has no renderable target (off-viewport, no estimate, closed-shaped only).
        let visibility = AIUsageFlightTargetResolver.visibility(isFlightActive: true, hasRenderableTarget: false)
        #expect(visibility.showOverlay == false, "a vetoed flight must not draw the overlay")
        #expect(visibility.showNativeRings, "the natives must stay permitted so the container cross-fade takes over")
    }

    @Test func anIdleFramePermitsTheNatives() {
        let visibility = AIUsageFlightTargetResolver.visibility(isFlightActive: false, hasRenderableTarget: false)
        #expect(visibility.showOverlay == false)
        #expect(visibility.showNativeRings, "with no flight the native rings are the normal presentation")
    }

    @Test func someSurfaceIsAlwaysPermitted() {
        // The failure this guards: a veto hides the overlay while the native gate is also closed, so the ring blinks
        // out for the whole flight. Asserted across every combination, including the ones the app cannot reach.
        for isFlightActive in [true, false] {
            for hasRenderableTarget in [true, false] {
                let visibility = AIUsageFlightTargetResolver.visibility(
                    isFlightActive: isFlightActive, hasRenderableTarget: hasRenderableTarget
                )
                #expect(visibility.showOverlay || visibility.showNativeRings,
                        "isFlightActive: \(isFlightActive), hasRenderableTarget: \(hasRenderableTarget) permitted nothing")
            }
        }
    }

    @Test func theOverlayAndTheNativesAreNeverBothShown() {
        // Overlapping the overlay with a native ring would draw the same ring twice at slightly different geometry.
        for isFlightActive in [true, false] {
            for hasRenderableTarget in [true, false] {
                let visibility = AIUsageFlightTargetResolver.visibility(
                    isFlightActive: isFlightActive, hasRenderableTarget: hasRenderableTarget
                )
                #expect(visibility.showOverlay != visibility.showNativeRings,
                        "isFlightActive: \(isFlightActive), hasRenderableTarget: \(hasRenderableTarget) showed both")
            }
        }
    }

    @Test func aRenderableTargetWithoutAFlightShowsNothingExtra() {
        // Defensive: a stale target must not conjure an overlay when no flight is running.
        let visibility = AIUsageFlightTargetResolver.visibility(isFlightActive: false, hasRenderableTarget: true)
        #expect(visibility.showOverlay == false, "no flight means no overlay, whatever the target says")
        #expect(visibility.showNativeRings)
    }

    @Test func interruptionNeverPermitsNothing() {
        // open (accepted) -> close (vetoed) -> open (vetoed) -> close (accepted): the app preflights BOTH directions,
        // so every frame of a reversal must still leave exactly one presentation in charge.
        let sequence: [(Bool, Bool)] = [(true, true), (true, false), (true, false), (true, true)]
        for (isFlightActive, hasRenderableTarget) in sequence {
            let visibility = AIUsageFlightTargetResolver.visibility(
                isFlightActive: isFlightActive, hasRenderableTarget: hasRenderableTarget
            )
            #expect(visibility.showOverlay != visibility.showNativeRings,
                    "reversal frame permitted nothing or both: \(visibility)")
        }
    }

    @Test func theDecisionIsPure() {
        for frame in Frame.all {
            let (active, renderable) = frame.arguments
            let first = AIUsageFlightTargetResolver.visibility(isFlightActive: active, hasRenderableTarget: renderable)
            let second = AIUsageFlightTargetResolver.visibility(isFlightActive: active, hasRenderableTarget: renderable)
            #expect(first.showOverlay == second.showOverlay)
            #expect(first.showNativeRings == second.showNativeRings)
        }
    }
}

// MARK: - F10

struct AbsoluteHourKeyTests {
    private let markedFormatter = AIUsageTrendWindow.absoluteHourFormatter()

    @Test func absoluteKeysAreTwentyFourTrailingMarkedUtcHours() {
        let keys = AIUsageTrendWindow.absoluteHourKeys(hours: 24, now: instant("2026-11-01T12:00:00Z"))
        #expect(keys.count == 24, "expected 24 trailing hours, got \(keys.count)")
        #expect(Set(keys).count == 24, "hour keys must be distinct")
        #expect(keys.first == "2026-10-31T13Z", "first key is 24 elapsed hours before the last, got \(keys.first ?? "nil")")
        #expect(keys.last == "2026-11-01T12Z", "last key is the instant's UTC hour, got \(keys.last ?? "nil")")
        #expect(keys.allSatisfy { $0.hasSuffix("Z") && $0.count == 14 },
                "keys are marked with a trailing Z so they cannot be confused with local hours")
    }

    /// The fall-back invariant: 05Z and 06Z are different UTC hours and must project to different widget keys, even
    /// though both render the local label "01:00". Bare UTC keys go in (as the store holds them), marked keys come out.
    @Test func fallBackHoursProjectSeparatelyUnderTheMarkedFormatter() {
        let markedKeys = AIUsageTrendWindow.absoluteHourKeys(hours: 24, now: instant("2026-11-01T12:00:00Z"))
        var buckets: [String: AIUsageDailyBucket] = [:]
        for marked in markedKeys {
            buckets[String(marked.dropLast())] = AIUsageDailyBucket(tokens: 10, cost: 0.01, requests: 1)
        }
        buckets["2026-11-01T05"] = AIUsageDailyBucket(tokens: 500, cost: 0.5, requests: 5)
        buckets["2026-11-01T06"] = AIUsageDailyBucket(tokens: 700, cost: 0.7, requests: 7)

        let projected = AIUsageMultiDeviceSync.projectUTCHourBuckets(
            buckets, validKeys: Set(markedKeys), targetFormatter: markedFormatter
        )
        #expect(projected.count == 24, "expected 24 projected points, got \(projected.count)")
        #expect(projected["2026-11-01T05Z"]?.tokens == 500, "05Z must project to its own point")
        #expect(projected["2026-11-01T06Z"]?.tokens == 700, "06Z must project to its own point, not merge into 05Z")
        let total = projected.values.reduce(Int64(0)) { $0 + $1.tokens }
        #expect(total == Int64(22 * 10 + 500 + 700), "projection must not lose or duplicate tokens, got \(total)")
    }

    @Test func fallBackDayHasTwoOneOClockLabels() {
        let keys = AIUsageTrendWindow.absoluteHourKeys(hours: 24, now: instant("2026-11-01T12:00:00Z"))
        let labels = keys.compactMap { AIUsageTrendWindow.hourLabel(for: $0, timeZone: ny) }
        #expect(labels.count == 24, "every marked key must produce a label, got \(labels.count)")
        let oneAM = labels.filter { $0.hasPrefix("01:") }
        #expect(oneAM.count == 2, "the fall-back hour occurs twice locally, got \(oneAM.count): \(oneAM)")
    }

    @Test func springForwardDayStillHasTwentyFourPoints() {
        let keys = AIUsageTrendWindow.absoluteHourKeys(hours: 24, now: instant("2026-03-08T12:00:00Z"))
        #expect(keys.count == 24, "UTC never loses an hour, got \(keys.count)")
        #expect(Set(keys).count == 24)
        let labels = keys.compactMap { AIUsageTrendWindow.hourLabel(for: $0, timeZone: ny) }
        #expect(labels.count == 24, "every point keeps a label across the spring-forward gap")
    }

    @Test func fixedOffsetAndUtcZonesKeepTwentyFourDistinctLabels() {
        let keys = AIUsageTrendWindow.absoluteHourKeys(hours: 24, now: instant("2026-11-01T12:00:00Z"))
        for zone in [kolkata, utc] {
            let labels = keys.compactMap { AIUsageTrendWindow.hourLabel(for: $0, timeZone: zone) }
            #expect(labels.count == 24, "\(zone.identifier): expected 24 labels, got \(labels.count)")
            #expect(Set(labels).count == 24, "\(zone.identifier): labels must be distinct for elapsed hours")
        }
        // +05:30 shifts by half an hour: 05Z renders 10:30 there, which no whole-hour zone can produce.
        #expect(AIUsageTrendWindow.hourLabel(for: "2026-11-01T05Z", timeZone: kolkata) == "10:30")
    }

    @Test func hourLabelsLocalizeMarkedKeysAndPassLegacyKeysThrough() {
        #expect(AIUsageTrendWindow.hourLabel(for: "2026-11-01T05Z", timeZone: ny) == "01:00",
                "05Z is 01:00 EDT")
        // Legacy bare key from an old payload: the stored hour is shown as-is - the compatibility promise.
        #expect(AIUsageTrendWindow.hourLabel(for: "2026-11-01T13", timeZone: ny) == "13:00",
                "a legacy key must render its stored hour")
        #expect(AIUsageTrendWindow.hourLabel(for: "garbage") == nil, "malformed keys must not invent a label")
    }

    /// Format compatibility: no schema bump, so a payload written by the old build (local-hour dayKeys) must still
    /// decode, and its hourly keys must still label through the legacy path.
    @Test func anOldFormatPayloadStillDecodesAndItsLegacyHoursStillLabel() throws {
        let oldJSON = """
        {"schemaVersion": 4, "updatedAt": "2026-11-01T12:10:00Z", "showRemainingPercent": true,
         "hideAccountEmails": false,
         "providers": [{"id": "claude", "displayName": "Claude", "shortName": "Claude",
                        "iconAssetName": "ProviderIcon-claude", "symbolName": "sparkles",
                        "accentRed": 0.88, "accentGreen": 0.52, "accentBlue": 0.36,
                        "innerRed": 0.36, "innerGreen": 0.78, "innerBlue": 1.0,
                        "ringGroups": [],
                        "dailyHistory": [{"dayKey": "2026-11-01", "tokens": 1000, "cost": 0.5, "requests": 2}],
                        "hourlyHistory": [{"dayKey": "2026-11-01T13", "tokens": 100, "cost": 0.1, "requests": 1}],
                        "costCurrencySymbol": "$"}]}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let payload = try decoder.decode(AIUsageWidgetPayload.self, from: Data(oldJSON.utf8))
        let page = try #require(payload.providers.first)
        #expect(page.hourlyHistory.count == 1, "old hourly points must survive decoding")
        #expect(page.hourlyHistory.first?.dayKey == "2026-11-01T13", "the legacy local-hour key is preserved verbatim")
        #expect(page.deviceHistories == nil, "an old payload has no device histories")
        // ...and the legacy key still renders, so an old payload displays sensibly rather than blank.
        let key = try #require(page.hourlyHistory.first?.dayKey)
        #expect(AIUsageTrendWindow.hourLabel(for: key, timeZone: ny) == "13:00")
    }

    @Test func theTwentyFourPointsSumToTheTwentyFourUtcBuckets() {
        let markedKeys = AIUsageTrendWindow.absoluteHourKeys(hours: 24, now: instant("2026-11-01T12:00:00Z"))
        var buckets: [String: AIUsageDailyBucket] = [:]
        for (index, marked) in markedKeys.enumerated() {
            buckets[String(marked.dropLast())] = AIUsageDailyBucket(tokens: Int64((index + 1) * 10), cost: 0.01, requests: 1)
        }
        let projected = AIUsageMultiDeviceSync.projectUTCHourBuckets(
            buckets, validKeys: Set(markedKeys), targetFormatter: markedFormatter
        )
        let sumOfPoints = projected.values.reduce(Int64(0)) { $0 + $1.tokens }
        let sumOfBuckets = buckets.values.reduce(Int64(0)) { $0 + $1.tokens }
        #expect(sumOfPoints == sumOfBuckets, "the 24 points must sum to the 24 UTC buckets")
        #expect(sumOfBuckets == Int64(24 * 25 / 2 * 10), "expected the arithmetic-series total, got \(sumOfBuckets)")
    }
}
