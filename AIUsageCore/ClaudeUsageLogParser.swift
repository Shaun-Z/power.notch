//
//  ClaudeUsageLogParser.swift
//  AIUsageCore
//
//  Parses Claude Code JSONL transcripts with streaming/tool-use chunk deduplication
//  (by message.id + requestId) and model-aware USD estimation.
//

import Foundation

public struct ClaudeUsageLogAccumulator: Sendable {
    private struct Record: Sendable {
        let model: String?
        let uncachedInput: Int64
        let cachedInput: Int64
        let cacheWrite5m: Int64
        let cacheWrite1h: Int64
        let outputTokens: Int64
        let totalTokens: Int64
        let timestamp: Date
    }

    private var records: [String: Record] = [:]
    private var anonymousCounter: Int = 0

    public init() {}

    public mutating func ingest(text: String, fallbackDate: Date? = nil) {
        let isoWithFrac = ISO8601DateFormatter()
        isoWithFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()
        isoPlain.formatOptions = [.withInternetDateTime]

        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard line.contains("\"usage\""),
                  let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }

            let msg = obj["message"] as? [String: Any]
            guard let usage = (msg?["usage"] as? [String: Any]) ?? (obj["usage"] as? [String: Any]) else {
                continue
            }

            let model = ((msg?["model"] as? String) ?? (obj["model"] as? String))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if model == "<synthetic>" {
                continue
            }

            let input = Self.count(usage["input_tokens"])
            let output = Self.count(usage["output_tokens"])
            let cacheRead = Self.count(usage["cache_read_input_tokens"])
            let cacheCreateRaw = Self.count(usage["cache_creation_input_tokens"])

            let cacheCreationObj = usage["cache_creation"] as? [String: Any]
            let ephemeral5m = Self.count(cacheCreationObj?["ephemeral_5m_input_tokens"])
            let ephemeral1h = Self.count(cacheCreationObj?["ephemeral_1h_input_tokens"])

            let cacheWrite5m: Int64
            let cacheWrite1h: Int64
            let cacheCreateTotal: Int64
            if ephemeral5m > 0 || ephemeral1h > 0 {
                cacheWrite5m = ephemeral5m
                cacheWrite1h = ephemeral1h
                cacheCreateTotal = max(cacheCreateRaw, ephemeral5m + ephemeral1h)
            } else {
                cacheWrite5m = cacheCreateRaw
                cacheWrite1h = 0
                cacheCreateTotal = cacheCreateRaw
            }

            let totalTokens = input + output + cacheRead + cacheCreateTotal
            guard totalTokens > 0 else { continue }

            let timestamp: Date? = {
                if let tsStr = obj["timestamp"] as? String {
                    return isoWithFrac.date(from: tsStr) ?? isoPlain.date(from: tsStr)
                }
                return fallbackDate
            }()
            guard let timestamp else { continue }

            let msgId = Self.nonEmptyTrimmed(msg?["id"] as? String)
            let reqId = Self.nonEmptyTrimmed(obj["requestId"] as? String)
            let dedupeKey: String
            if let msgId, let reqId {
                dedupeKey = "m:\(msgId)|r:\(reqId)"
            } else if let msgId {
                dedupeKey = "m:\(msgId)"
            } else if let reqId {
                dedupeKey = "r:\(reqId)"
            } else {
                dedupeKey = "u:\(anonymousCounter)"
                anonymousCounter += 1
            }

            let candidate = Record(
                model: model,
                uncachedInput: input,
                cachedInput: cacheRead,
                cacheWrite5m: cacheWrite5m,
                cacheWrite1h: cacheWrite1h,
                outputTokens: output,
                totalTokens: totalTokens,
                timestamp: timestamp
            )

            if let existing = records[dedupeKey] {
                let shouldReplace =
                    candidate.outputTokens > existing.outputTokens
                    || (candidate.outputTokens == existing.outputTokens && candidate.totalTokens > existing.totalTokens)
                    || (candidate.outputTokens == existing.outputTokens
                        && candidate.totalTokens == existing.totalTokens
                        && candidate.timestamp > existing.timestamp)
                if shouldReplace {
                    records[dedupeKey] = candidate
                }
            } else {
                records[dedupeKey] = candidate
            }
        }
    }

    func buckets(validKeys: Set<String>, formatter: DateFormatter) -> [String: AIUsageDailyBucket] {
        var result: [String: AIUsageDailyBucket] = [:]
        for record in records.values {
            let key = formatter.string(from: record.timestamp)
            guard validKeys.contains(key) else { continue }

            var bucket = result[key] ?? AIUsageDailyBucket()
            bucket.tokens += record.totalTokens
            bucket.requests += 1
            bucket.cost += AIUsageModelPricing.estimateUSD(
                model: record.model,
                uncachedInput: record.uncachedInput,
                cachedInput: record.cachedInput,
                cacheWrite5m: record.cacheWrite5m,
                cacheWrite1h: record.cacheWrite1h,
                output: record.outputTokens
            )
            result[key] = bucket
        }
        return result
    }

    private static func count(_ value: Any?) -> Int64 {
        guard let number = value as? NSNumber else { return 0 }
        return max(0, number.int64Value)
    }

    private static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else { return nil }
        return trimmed
    }
}

public enum ClaudeUsageLogParser {
    static func buckets(
        in text: String,
        validKeys: Set<String>,
        formatter: DateFormatter,
        fallbackDate: Date? = nil
    ) -> [String: AIUsageDailyBucket] {
        var accumulator = ClaudeUsageLogAccumulator()
        accumulator.ingest(text: text, fallbackDate: fallbackDate)
        return accumulator.buckets(validKeys: validKeys, formatter: formatter)
    }
}
