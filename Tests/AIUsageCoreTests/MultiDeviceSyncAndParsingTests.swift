import Darwin
import Foundation
import Testing
@testable import AIUsageCore

struct MultiDeviceSyncAndParsingTests {
    private func dayFormatter(timeZone: String = "UTC") throws -> DateFormatter {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try #require(TimeZone(identifier: timeZone))
        return AIUsageTrendWindow.dayFormatter(calendar: cal)
    }

    private func hourFormatter(timeZone: String = "UTC") throws -> DateFormatter {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try #require(TimeZone(identifier: timeZone))
        return AIUsageTrendWindow.hourFormatter(calendar: cal)
    }

    // MARK: - Model Pricing

    @Test func modelPricingDifferentiatesClaudeOpenAIAndGeminiTiers() {
        // Claude Opus 4.5 / 4.6 ($5 / $0.50 / $6.25 / $10 / $25 per 1M)
        let opus46 = AIUsageModelPricing.estimateUSD(
            model: "claude-opus-4-6",
            uncachedInput: 1_000_000,
            cachedInput: 1_000_000,
            cacheWrite5m: 1_000_000,
            cacheWrite1h: 1_000_000,
            output: 1_000_000
        )
        #expect(abs(opus46 - 46.75) < 0.0001)

        // Legacy Claude Opus 4 ($15 / $1.50 / $18.75 / $30 / $75 per 1M)
        let opus4 = AIUsageModelPricing.estimateUSD(
            model: "claude-opus-4-20250514",
            uncachedInput: 1_000_000,
            cachedInput: 0,
            output: 1_000_000
        )
        #expect(abs(opus4 - 90.0) < 0.0001)

        // Claude Sonnet ($3 / $0.30 / $3.75 / $6 / $15)
        let sonnet = AIUsageModelPricing.estimateUSD(
            model: "claude-sonnet-4-5-20250929",
            uncachedInput: 1_000_000,
            cachedInput: 0,
            output: 1_000_000
        )
        #expect(abs(sonnet - 18.0) < 0.0001)

        // Claude Haiku 4.5 ($1 / $0.10 / $1.25 / $2 / $5) vs older Haiku ($0.80 / $4)
        let haiku45 = AIUsageModelPricing.estimateUSD(
            model: "claude-haiku-4-5",
            uncachedInput: 1_000_000,
            cachedInput: 0,
            output: 1_000_000
        )
        #expect(abs(haiku45 - 6.0) < 0.0001)

        let haiku35 = AIUsageModelPricing.estimateUSD(
            model: "claude-3-5-haiku",
            uncachedInput: 1_000_000,
            cachedInput: 0,
            output: 1_000_000
        )
        #expect(abs(haiku35 - 4.80) < 0.0001)

        // OpenAI / Codex
        let gpt5 = AIUsageModelPricing.estimateUSD(
            model: "gpt-5.2-codex",
            uncachedInput: 1_000_000,
            cachedInput: 1_000_000,
            output: 1_000_000
        )
        #expect(abs(gpt5 - 11.375) < 0.0001)

        let gpt5Mini = AIUsageModelPricing.estimateUSD(
            model: "gpt-5-mini",
            uncachedInput: 1_000_000,
            cachedInput: 0,
            output: 1_000_000
        )
        #expect(abs(gpt5Mini - 2.25) < 0.0001)

        let o3 = AIUsageModelPricing.estimateUSD(
            model: "o3",
            uncachedInput: 1_000_000,
            cachedInput: 0,
            output: 1_000_000
        )
        #expect(abs(o3 - 10.0) < 0.0001)

        // Gemini Pro & Flash
        let geminiPro = AIUsageModelPricing.estimateUSD(
            model: "gemini-2.5-pro",
            uncachedInput: 1_000_000,
            cachedInput: 0,
            output: 1_000_000
        )
        #expect(abs(geminiPro - 11.25) < 0.0001)

        let geminiFlash = AIUsageModelPricing.estimateUSD(
            model: "gemini-2.5-flash",
            uncachedInput: 1_000_000,
            cachedInput: 0,
            output: 1_000_000
        )
        #expect(abs(geminiFlash - 2.80) < 0.0001)

        // Unknown / nil model falls back cleanly to blended rate ($3 in / $0.30 cached / $15 out)
        let fallback = AIUsageModelPricing.estimateUSD(
            model: nil,
            uncachedInput: 1_000_000,
            cachedInput: 1_000_000,
            output: 1_000_000
        )
        #expect(abs(fallback - 18.30) < 0.0001)
    }

    // MARK: - Claude Usage Log Parser

    @Test func claudeDeduplicatesStreamingChunksAcrossFilesAndFiltersSynthetic() throws {
        let chunk1 = #"{"timestamp":"2026-11-30T10:00:01Z","requestId":"req_1","message":{"id":"msg_1","model":"claude-opus-4-6","usage":{"input_tokens":1000,"output_tokens":50,"cache_read_input_tokens":500,"cache_creation_input_tokens":0}}}"#
        let chunk2 = #"{"timestamp":"2026-11-30T10:00:05Z","requestId":"req_1","message":{"id":"msg_1","model":"claude-opus-4-6","usage":{"input_tokens":1000,"output_tokens":400,"cache_read_input_tokens":500,"cache_creation_input_tokens":0}}}"#
        let synthetic = #"{"timestamp":"2026-11-30T10:01:00Z","requestId":"req_syn","message":{"id":"msg_syn","model":"<synthetic>","usage":{"input_tokens":9999,"output_tokens":9999}}}"#
        let haikuLine = #"{"timestamp":"2026-11-30T17:30:00.250Z","requestId":"req_2","message":{"id":"msg_2","model":"claude-haiku-4-5","usage":{"input_tokens":2000,"output_tokens":500,"cache_read_input_tokens":0,"cache_creation_input_tokens":1000,"cache_creation":{"ephemeral_5m_input_tokens":400,"ephemeral_1h_input_tokens":600}}}}"#

        var acc = ClaudeUsageLogAccumulator()
        acc.ingest(text: [chunk1, synthetic].joined(separator: "\n"))
        acc.ingest(text: [chunk2, haikuLine].joined(separator: "\n"))

        // Check in Asia/Shanghai (+08:00): 17:30Z becomes 2026-12-01.
        let buckets = acc.buckets(
            validKeys: ["2026-11-30", "2026-12-01"],
            formatter: try dayFormatter(timeZone: "Asia/Shanghai")
        )

        let day1 = try #require(buckets["2026-11-30"])
        #expect(day1.requests == 1)
        #expect(day1.tokens == 1900)
        // Opus 4.6: 1000*5 + 500*0.5 + 400*25 = 5000 + 250 + 10000 = 15250 / 1M = 0.01525
        #expect(abs(day1.cost - 0.01525) < 1e-7)

        let day2 = try #require(buckets["2026-12-01"])
        #expect(day2.requests == 1)
        #expect(day2.tokens == 3500)
        // Haiku 4.5: 2000*1 + 400*1.25 + 600*2 + 500*5 = 2000 + 500 + 1200 + 2500 = 6200 / 1M = 0.0062
        #expect(abs(day2.cost - 0.0062) < 1e-7)
    }

    // MARK: - Codex Turn Context Model Switching

    @Test func codexAppliesTurnContextModelPricing() throws {
        let turnCtx = #"{"timestamp":"2026-11-30T10:00:00Z","type":"turn_context","payload":{"model":"gpt-5-mini"}}"#
        let usage = #"{"timestamp":"2026-11-30T10:00:10Z","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":1500000},"last_token_usage":{"input_tokens":1000000,"cached_input_tokens":0,"output_tokens":500000,"total_tokens":1500000}}}}"#

        let buckets = CodexUsageLogParser.dailyBuckets(
            in: turnCtx + "\n" + usage,
            validKeys: ["2026-11-30"],
            formatter: try dayFormatter(timeZone: "UTC")
        )
        let bucket = try #require(buckets["2026-11-30"])
        #expect(bucket.tokens == 1_500_000)
        #expect(bucket.requests == 1)
        // gpt-5-mini: 1M * 0.25 + 0.5M * 2.0 = 1.25 USD
        #expect(abs(bucket.cost - 1.25) < 0.0001)
    }

    // MARK: - Multi-Device Sync

    @Test func sanitizeDeviceIDPreventsTraversalAndUnsafeChars() {
        #expect(AIUsageMultiDeviceSync.sanitizeDeviceID("../etc/passwd") == "etc-passwd")
        #expect(AIUsageMultiDeviceSync.sanitizeDeviceID("..") == "device")
        #expect(AIUsageMultiDeviceSync.sanitizeDeviceID("   ") == "device")
        #expect(AIUsageMultiDeviceSync.sanitizeDeviceID("Linux Workstation #1 (GPU)") == "Linux-Workstation-1-GPU")
    }

}
