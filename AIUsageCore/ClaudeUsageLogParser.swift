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

    private struct TranscriptDates {
        private let fractional: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }()
        private let plain = ISO8601DateFormatter()
        private var previousInput: String?
        private var previousDate: Date?

        mutating func parse(_ timestamp: String) -> Date? {
            // Transcript chunks often share a timestamp. Keep one entry per file.
            if timestamp == previousInput { return previousDate }
            let date = fractional.date(from: timestamp) ?? plain.date(from: timestamp)
            previousInput = timestamp
            previousDate = date
            return date
        }
    }

    public mutating func ingest(text: String, fallbackDate: Date? = nil) {
        var dates = TranscriptDates()
        for line in AIUsageLogInput.lines(in: text) {
            guard !Task.isCancelled else { return }
            ingest(line: String(line), dates: &dates, fallbackDate: fallbackDate)
        }
    }

    public mutating func ingest(fileURL: URL, fallbackDate: Date? = nil) throws {
        try ingest(fallbackDate: fallbackDate) { consume in
            try AIUsageLogLineReader.forEachLine(in: fileURL, consume)
        }
    }

    mutating func ingest(fallbackDate: Date? = nil, read: ((String) -> Void) throws -> Void) throws {
        var initial = Self()
        initial.anonymousCounter = anonymousCounter
        var dates = TranscriptDates()
        let transcript = try AIUsageLogLineReader.collect(into: initial, read: read) { transcript, line in
            transcript.ingest(line: line, dates: &dates, fallbackDate: fallbackDate)
        }
        // Keep complete files only. Use the same winner rule within and across files.
        if records.isEmpty {
            records = transcript.records
        } else {
            records.merge(transcript.records) { existing, candidate in
                Self.preferredRecord(existing, candidate)
            }
        }
        anonymousCounter = transcript.anonymousCounter
    }

    private mutating func ingest(line: String, dates: inout TranscriptDates, fallbackDate: Date?) {
        guard line.contains("\"usage\""),
              let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }

        let msg = obj["message"] as? [String: Any]
        guard let usage = (msg?["usage"] as? [String: Any]) ?? (obj["usage"] as? [String: Any]) else {
            return
        }

        let model = ((msg?["model"] as? String) ?? (obj["model"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if model == "<synthetic>" {
            return
        }

        let input = AIUsageLogInput.tokenCount(usage["input_tokens"])
        let output = AIUsageLogInput.tokenCount(usage["output_tokens"])
        let cacheRead = AIUsageLogInput.tokenCount(usage["cache_read_input_tokens"])
        let cacheCreateRaw = AIUsageLogInput.tokenCount(usage["cache_creation_input_tokens"])

        let cacheCreationObj = usage["cache_creation"] as? [String: Any]
        let ephemeral5m = AIUsageLogInput.tokenCount(cacheCreationObj?["ephemeral_5m_input_tokens"])
        let ephemeral1h = AIUsageLogInput.tokenCount(cacheCreationObj?["ephemeral_1h_input_tokens"])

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

        // Each operand is bounded by the per-field limit before totaling.
        let totalTokens = input + output + cacheRead + cacheCreateTotal
        guard totalTokens > 0 else { return }

        let timestamp: Date? = {
            if let tsStr = obj["timestamp"] as? String {
                return dates.parse(tsStr)
            }
            return fallbackDate
        }()
        guard let timestamp else { return }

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

        records[dedupeKey] = records[dedupeKey].map { Self.preferredRecord($0, candidate) } ?? candidate
    }

    private static func preferredRecord(_ existing: Record, _ candidate: Record) -> Record {
        if candidate.outputTokens != existing.outputTokens {
            return candidate.outputTokens > existing.outputTokens ? candidate : existing
        }
        if candidate.totalTokens != existing.totalTokens {
            return candidate.totalTokens > existing.totalTokens ? candidate : existing
        }
        return candidate.timestamp > existing.timestamp ? candidate : existing
    }

    func buckets(validKeys: Set<String>, formatter: DateFormatter) -> [String: AIUsageDailyBucket] {
        var result: [String: AIUsageDailyBucket] = [:]
        var rates: [String: AIUsageModelPricing.Rate] = [:]
        var keysByDate: [Date: String] = [:]
        for record in records.values {
            guard !Task.isCancelled else { return [:] }
            let key: String
            if let cached = keysByDate[record.timestamp] {
                key = cached
            } else {
                key = formatter.string(from: record.timestamp)
                if keysByDate.count < 1_024 { keysByDate[record.timestamp] = key }
            }
            guard validKeys.contains(key) else { continue }

            var bucket = result[key] ?? AIUsageDailyBucket()
            let rate: AIUsageModelPricing.Rate
            if let model = record.model {
                if let cached = rates[model] {
                    rate = cached
                } else {
                    rate = AIUsageModelPricing.rate(for: model)
                    if rates.count < 128 { rates[model] = rate }
                }
            } else {
                rate = AIUsageModelPricing.defaultFallbackRate
            }
            let cost = AIUsageModelPricing.estimateUSD(
                rate: rate,
                uncachedInput: record.uncachedInput,
                cachedInput: record.cachedInput,
                cacheWrite5m: record.cacheWrite5m,
                cacheWrite1h: record.cacheWrite1h,
                output: record.outputTokens
            )
            bucket.add(tokens: record.totalTokens, requests: 1, costUSD: cost)
            result[key] = bucket
        }
        return result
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
