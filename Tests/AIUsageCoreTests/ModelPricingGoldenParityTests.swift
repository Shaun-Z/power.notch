//
//  ModelPricingGoldenParityTests.swift
//
//  TASK-007: the Swift `AIUsageModelPricing.rate(for:)` and the Python `model_rate()` must both match
//  ONE shared golden table. Parity is the point: a hand-typed expectation on either side would let the
//  two implementations drift apart while the tests stay green.
//
//  Fixture: Tests/AIUsageCoreTests/Fixtures/model-pricing-golden.json
//  Loaded through `#filePath`, so `Package.swift` needs no resource declaration.
//  Comparison is EXACT (no epsilon): every value is a decimal literal (or an exact binary64 scaling of
//  one), so a 1-ulp difference is a real defect, not float noise.
//

import Foundation
import Testing
@testable import AIUsageCore

// MARK: - Fixture model

private struct GoldenRate: Decodable, Sendable {
    let input: Double
    let cacheRead: Double
    let cacheWrite5m: Double
    let cacheWrite1h: Double
    let output: Double
}

private struct GoldenCase: Decodable, Sendable {
    let id: String
    let family: String
    let model: String?
    let rate: GoldenRate
}

private struct GoldenFixture: Decodable, Sendable {
    let fixture: String
    let version: Int
    let unit: String
    let cases: [GoldenCase]
}

private enum GoldenFixtureLoader {
    static let fileURL: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures", isDirectory: true)
        .appendingPathComponent("model-pricing-golden.json", isDirectory: false)

    static func load() throws -> GoldenFixture {
        let data = try Data(contentsOf: fileURL)
        return try JSONDecoder().decode(GoldenFixture.self, from: data)
    }
}

// MARK: - Tests

struct ModelPricingGoldenParityTests {
    /// Every fixture row rendered as (id, model, expected) so failures name the row.
    private func compare(_ actual: AIUsageModelPricing.Rate, _ expected: GoldenRate, _ id: String) -> [String] {
        var mismatches: [String] = []
        func check(_ field: String, _ got: Double, _ want: Double) {
            if got != want {
                mismatches.append("[\(id)] \(field): got \(got), expected \(want)")
            }
        }
        check("input", actual.input, expected.input)
        check("cacheRead", actual.cachedInput, expected.cacheRead)
        check("cacheWrite5m", actual.cacheWrite5m, expected.cacheWrite5m)
        check("cacheWrite1h", actual.cacheWrite1h, expected.cacheWrite1h)
        check("output", actual.output, expected.output)
        return mismatches
    }

    @Test func goldenFixtureIsPresentWellFormedAndComplete() throws {
        let fixture = try GoldenFixtureLoader.load()
        #expect(fixture.fixture == "powernotch-model-pricing-golden")
        #expect(fixture.version == 1)
        #expect(fixture.unit.contains("1,000,000"), "fixture unit must state USD per 1M tokens")

        let ids = fixture.cases.map(\.id)
        #expect(Set(ids).count == ids.count, "duplicate case ids: \(ids)")

        // TASK-007 golden set must all be here (M1..M17) plus the discriminator/regression rows.
        for required in ["M1", "M2", "M3", "M4", "M5", "M6", "M7", "M8", "M9", "M10",
                         "M11", "M12", "M13", "M14", "M15", "M16", "M17"] {
            #expect(ids.contains(required), "missing golden case \(required)")
        }
        #expect(fixture.cases.contains { $0.family == "fallback" }, "missing fallback rows")
        #expect(fixture.cases.contains { $0.family == "nonClaude" }, "missing non-Claude regression rows")
        #expect(fixture.cases.count >= 30)
    }

    @Test func swiftMatcherMatchesGoldenTableExactly() throws {
        let fixture = try GoldenFixtureLoader.load()
        var mismatches: [String] = []

        for testCase in fixture.cases {
            let actual = AIUsageModelPricing.rate(for: testCase.model)
            mismatches.append(contentsOf: compare(actual, testCase.rate, testCase.id))
        }

        #expect(mismatches.isEmpty, Comment(rawValue: mismatches.joined(separator: "\n")))
    }

    @Test func claudeGoldenRowsAreOrderedNotSubstringMatched() throws {
        // Cheap explicit re-assertions for the three ordering traps, so a regression is readable
        // even without the fixture diff: sonnet-5-5 vs sonnet-5, opus-4-1 vs opus-4-5, opus-5-5 vs 4-5.
        let fixture = try GoldenFixtureLoader.load()
        func rateRow(_ id: String) throws -> GoldenRate {
            try #require(fixture.cases.first { $0.id == id }).rate
        }

        let sonnet55 = AIUsageModelPricing.rate(for: "claude-sonnet-5-5")
        let sonnet5 = AIUsageModelPricing.rate(for: "claude-sonnet-5")
        let sonnet55Golden = try rateRow("M7")
        let sonnet5Golden = try rateRow("M8")
        #expect(sonnet55.input == sonnet5.input, "Sonnet 5 and 5.5 share the input rate")
        #expect(sonnet55.cachedInput != sonnet5.cachedInput, "Sonnet 5 must not inherit the 5.5 cache-read rate")
        #expect(sonnet55.cachedInput == sonnet55Golden.cacheRead)
        #expect(sonnet5.cachedInput == sonnet5Golden.cacheRead)

        #expect(AIUsageModelPricing.rate(for: "claude-opus-4-1").output == 75.0, "Opus 4.1 stays on the legacy rate")
        #expect(AIUsageModelPricing.rate(for: "claude-opus-4-5").output == 25.0, "Opus 4.5 is the cheaper tier")
        #expect(AIUsageModelPricing.rate(for: "claude-opus-5-5").output == 20.0, "newest Opus is the cheapest tier")

        // Unknown future Opus must fall forward to the newest known Opus rate, not to the legacy default.
        #expect(AIUsageModelPricing.rate(for: "claude-opus-6") == AIUsageModelPricing.rate(for: "claude-opus-5-5"))
        #expect(AIUsageModelPricing.rate(for: "claude-opus-7-1-20991231") == AIUsageModelPricing.rate(for: "claude-opus-5-5"))

        // Vendor prefixes / date separators must be stripped before version parsing.
        let opus45 = AIUsageModelPricing.rate(for: "claude-opus-4-5")
        #expect(AIUsageModelPricing.rate(for: "us.anthropic.claude-opus-4-5-20251101-v1:0") == opus45)
        #expect(AIUsageModelPricing.rate(for: "claude-opus-4-5@20251101") == opus45)
        #expect(AIUsageModelPricing.rate(for: "anthropic.claude-opus-4-5-v2:1") == opus45)
        #expect(AIUsageModelPricing.rate(for: "CLAUDE-OPUS-4-5") == opus45)
    }

    @Test func defaultFallbackRateMatchesFallbackRows() throws {
        let fixture = try GoldenFixtureLoader.load()
        let fallbacks = fixture.cases.filter { $0.family == "fallback" }
        #expect(!fallbacks.isEmpty)
        for testCase in fallbacks {
            #expect(
                compare(AIUsageModelPricing.defaultFallbackRate, testCase.rate, testCase.id).isEmpty,
                "defaultFallbackRate disagrees with fixture row \(testCase.id)"
            )
            #expect(
                compare(AIUsageModelPricing.rate(for: testCase.model), testCase.rate, testCase.id).isEmpty,
                "fallback for model \(testCase.model ?? "nil") disagrees with fixture row \(testCase.id)"
            )
        }
    }

    /// The matcher can be right while the estimator is wrong, so price each token class separately:
    /// one call with 1M tokens in every class must cost the plain sum of the five rates.
    @Test func estimatorAppliesEachTokenClassWithItsOwnRate() throws {
        let fixture = try GoldenFixtureLoader.load()
        var mismatches: [String] = []

        for testCase in fixture.cases where testCase.family != "fallback" {
            let expectedUSD = testCase.rate.input
                + testCase.rate.cacheRead
                + testCase.rate.cacheWrite5m
                + testCase.rate.cacheWrite1h
                + testCase.rate.output
            let actualUSD = AIUsageModelPricing.estimateUSD(
                model: testCase.model,
                uncachedInput: 1_000_000,
                cachedInput: 1_000_000,
                cacheWrite5m: 1_000_000,
                cacheWrite1h: 1_000_000,
                output: 1_000_000
            )
            if actualUSD != expectedUSD {
                mismatches.append("[\(testCase.id)] estimateUSD: got \(actualUSD), expected \(expectedUSD)")
            }
        }

        #expect(mismatches.isEmpty, Comment(rawValue: mismatches.joined(separator: "\n")))
    }

    @Test func estimatorIgnoresNegativeTokenCounts() {
        // Hostile/overflowed counters must never produce a negative or NaN estimate.
        let value = AIUsageModelPricing.estimateUSD(
            model: "claude-opus-5-5",
            uncachedInput: Int64.min,
            cachedInput: -1,
            cacheWrite5m: -1,
            cacheWrite1h: -1,
            output: Int64.min
        )
        #expect(value == 0)
        #expect(value.isFinite)
    }

    // MARK: - ClaudeUsageLogAccumulator dedupe across transcripts

    @Test func claudeAccumulatorDedupesAcrossFilesAndSkipsSynthetic() throws {
        // Same assistant message streamed into two different transcript files, with the final chunk
        // carrying the full output count. Both files are ingested; the message must count once.
        let transcriptA = [
            #"{"timestamp":"2026-11-30T10:00:01Z","requestId":"req_A","message":{"id":"msg_shared","model":"claude-opus-4-5-20251101","usage":{"input_tokens":1000,"output_tokens":10,"cache_read_input_tokens":200,"cache_creation_input_tokens":0}}}"#,
            #"{"timestamp":"2026-11-30T10:00:02Z","requestId":"req_A","message":{"id":"msg_shared","model":"claude-opus-4-5-20251101","usage":{"input_tokens":1000,"output_tokens":400,"cache_read_input_tokens":200,"cache_creation_input_tokens":0}}}"#
        ].joined(separator: "\n")

        let transcriptB = [
            // same message.id + requestId (resumed session / copied transcript)
            #"{"timestamp":"2026-11-30T10:00:02Z","requestId":"req_A","message":{"id":"msg_shared","model":"claude-opus-4-5-20251101","usage":{"input_tokens":1000,"output_tokens":400,"cache_read_input_tokens":200,"cache_creation_input_tokens":0}}}"#,
            // synthetic bookkeeping record must never be priced
            #"{"timestamp":"2026-11-30T10:00:03Z","requestId":"req_syn","message":{"id":"msg_syn","model":"<synthetic>","usage":{"input_tokens":999999,"output_tokens":999999}}}"#,
            // a genuinely different request
            #"{"timestamp":"2026-11-30T10:05:00Z","requestId":"req_B","message":{"id":"msg_other","model":"claude-opus-4-5-20251101","usage":{"input_tokens":1000,"output_tokens":1000,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}"#
        ].joined(separator: "\n")

        var accumulator = ClaudeUsageLogAccumulator()
        accumulator.ingest(text: transcriptA)
        accumulator.ingest(text: transcriptB)

        let formatter = AIUsageTrendWindow.dayFormatter(calendar: AIUsageMultiDeviceSync.utcCalendar())
        let buckets = accumulator.buckets(validKeys: ["2026-11-30"], formatter: formatter)
        let day = try #require(buckets["2026-11-30"])

        // Two distinct priced messages (msg_shared once + msg_other once), synthetic excluded.
        #expect(day.requests == 2)
        // msg_shared: 1000 in + 200 cached + 400 out = 1600 tokens (largest chunk wins, not 10+400)
        // msg_other : 1000 in + 1000 out            = 2000 tokens
        #expect(day.tokens == 3600)

        // Opus 4.5 (5 / 0.50 / 6.25 / 10 / 25): 1000*5 + 200*0.5 + 400*25 = 5000+100+10000 = 15100
        //                                      + 1000*5 + 1000*25 = 5000+25000 = 30000
        let expectedCost = 45_100.0 / 1_000_000.0
        #expect(abs(day.cost - expectedCost) < 1e-12, "cost \(day.cost) != \(expectedCost)")
    }

    @Test func claudeAccumulatorNeverMergesIdlessRecords() {
        // Records with neither message.id nor requestId are anonymous: they must each count.
        let line = #"{"timestamp":"2026-11-30T10:00:00Z","message":{"model":"claude-haiku-4-5","usage":{"input_tokens":10,"output_tokens":10}}}"#
        var accumulator = ClaudeUsageLogAccumulator()
        accumulator.ingest(text: [line, line, line].joined(separator: "\n"))

        let formatter = AIUsageTrendWindow.dayFormatter(calendar: AIUsageMultiDeviceSync.utcCalendar())
        let day = accumulator.buckets(validKeys: ["2026-11-30"], formatter: formatter)["2026-11-30"]
        #expect(day?.requests == 3)
        #expect(day?.tokens == 60)
    }
}
