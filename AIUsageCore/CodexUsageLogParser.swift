import Foundation

enum CodexUsageLogParser {
    /// Cumulative counters belong to a session, but increments belong to the event's day.
    /// Consume counters even for events outside the requested range to establish the baseline.
    static func dailyBuckets(in text: String, validKeys: Set<String>, formatter: DateFormatter) -> [String: AIUsageDailyBucket] {
        dailyBuckets(validKeys: validKeys, formatter: formatter) { consume in
            for line in AIUsageLogInput.lines(in: text) {
                guard !Task.isCancelled else { return }
                consume(String(line))
            }
        }
    }

    static func dailyBuckets(inFile url: URL, validKeys: Set<String>, formatter: DateFormatter) throws -> [String: AIUsageDailyBucket] {
        try dailyBuckets(validKeys: validKeys, formatter: formatter) { consume in
            try AIUsageLogLineReader.forEachLine(in: url, consume)
        }
    }

    private static func dailyBuckets(
        validKeys: Set<String>,
        formatter: DateFormatter,
        read: ((String) -> Void) throws -> Void
    ) rethrows -> [String: AIUsageDailyBucket] {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        var previousTotal: Int64 = 0
        var currentModel: String?
        var currentRate = AIUsageModelPricing.defaultFallbackRate
        func useModel(_ candidate: String) {
            guard currentModel != candidate else { return }
            currentModel = candidate
            currentRate = AIUsageModelPricing.rate(for: candidate)
        }
        var buckets: [String: AIUsageDailyBucket] = [:]

        try read { line in
            let hasTokenCount = line.contains("token_count")
            let hasModelContext = line.contains("turn_context") || line.contains("\"model\"")
            guard hasTokenCount || hasModelContext,
                  let data = line.data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return }

            let payload = event["payload"] as? [String: Any]
            let eventType = event["type"] as? String
            let payloadType = payload?["type"] as? String

            if eventType == "turn_context" || payloadType == "turn_context" {
                let candidateModel = nonEmptyModel(payload?["model"])
                    ?? nonEmptyModel((payload?["info"] as? [String: Any])?["model"])
                    ?? nonEmptyModel(event["model"])
                if let candidateModel {
                    useModel(candidateModel)
                }
            }

            guard hasTokenCount,
                  let payload,
                  payloadType == "token_count",
                  let info = payload["info"] as? [String: Any]
            else { return }

            if let eventModel = nonEmptyModel(info["model"]) ?? nonEmptyModel(payload["model"]) {
                useModel(eventModel)
            }

            let last = info["last_token_usage"] as? [String: Any]
            let input = AIUsageLogInput.tokenCount(last?["input_tokens"])
            let cached = min(input, AIUsageLogInput.tokenCount(last?["cached_input_tokens"]))
            let output = AIUsageLogInput.tokenCount(last?["output_tokens"])
            let lastTokens = max(AIUsageLogInput.tokenCount(last?["total_tokens"]), input + output)
            let delta: Int64
            if let total = info["total_token_usage"] as? [String: Any],
               let rawCurrent = total["total_tokens"], !(rawCurrent is NSNull) {
                let current = AIUsageLogInput.tokenCount(rawCurrent)
                // A counter reset (e.g. compaction) starts a new baseline.
                delta = current >= previousTotal ? current - previousTotal : (last == nil ? current : lastTokens)
                previousTotal = current
            } else {
                delta = lastTokens
                previousTotal = AIUsageDailyBucket.saturatingAdd(previousTotal, delta)
            }
            guard delta > 0,
                  let timestamp = event["timestamp"] as? String,
                  let date = fractional.date(from: timestamp) ?? plain.date(from: timestamp)
            else { return }
            let day = formatter.string(from: date)
            guard validKeys.contains(day) else { return }

            var bucket = buckets[day] ?? AIUsageDailyBucket()
            let cost: Double
            if lastTokens > 0 {
                // Reasoning output is a subset of output_tokens, not an extra charge.
                let estimate = AIUsageModelPricing.estimateUSD(
                    rate: currentRate,
                    uncachedInput: input - cached,
                    cachedInput: cached,
                    output: output
                )
                cost = estimate * Double(delta) / Double(lastTokens)
            } else {
                cost = Double(delta) / 1_000_000 * 1.60
            }
            bucket.add(tokens: delta, requests: 1, costUSD: cost)
            buckets[day] = bucket
        }
        return buckets
    }

    private static func nonEmptyModel(_ raw: Any?) -> String? {
        guard let str = raw as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
