//
//  AIUsageModelPricing.swift
//  AIUsageCore
//
//  Model-aware token pricing (USD per 1M tokens) shared across local log parsers.
//

import Foundation

public enum AIUsageModelPricing {
    public struct Rate: Sendable, Equatable {
        public let input: Double
        public let cachedInput: Double
        public let cacheWrite5m: Double
        public let cacheWrite1h: Double
        public let output: Double

        public init(
            input: Double,
            cachedInput: Double,
            cacheWrite5m: Double = 0,
            cacheWrite1h: Double = 0,
            output: Double
        ) {
            self.input = input
            self.cachedInput = cachedInput
            self.cacheWrite5m = cacheWrite5m
            self.cacheWrite1h = cacheWrite1h
            self.output = output
        }
    }

    public static let defaultFallbackRate = Rate(
        input: 3.0,
        cachedInput: 0.30,
        cacheWrite5m: 3.75,
        cacheWrite1h: 6.0,
        output: 15.0
    )

    public static func rate(for model: String?) -> Rate {
        guard let raw = model?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else {
            return defaultFallbackRate
        }

        if let rate = claudeRate(raw) { return rate }

        // OpenAI / Codex
        if raw.contains("gpt-5-pro") || raw.contains("gpt-5.pro") {
            return Rate(input: 15.0, cachedInput: 1.50, cacheWrite5m: 0, cacheWrite1h: 0, output: 120.0)
        }
        if raw.contains("gpt-5-nano") {
            return Rate(input: 0.05, cachedInput: 0.005, cacheWrite5m: 0, cacheWrite1h: 0, output: 0.40)
        }
        if raw.contains("gpt-5-mini") || raw.contains("codex-mini") {
            return Rate(input: 0.25, cachedInput: 0.025, cacheWrite5m: 0, cacheWrite1h: 0, output: 2.0)
        }
        if raw.contains("gpt-5") {
            return Rate(input: 1.25, cachedInput: 0.125, cacheWrite5m: 0, cacheWrite1h: 0, output: 10.0)
        }
        if raw.contains("o3-mini") || raw.contains("o4-mini") {
            return Rate(input: 1.10, cachedInput: 0.275, cacheWrite5m: 0, cacheWrite1h: 0, output: 4.40)
        }
        if raw == "o3" || raw.hasPrefix("o3-") {
            return Rate(input: 2.0, cachedInput: 0.50, cacheWrite5m: 0, cacheWrite1h: 0, output: 8.0)
        }
        if raw.contains("gpt-4.1-mini") {
            return Rate(input: 0.40, cachedInput: 0.10, cacheWrite5m: 0, cacheWrite1h: 0, output: 1.60)
        }
        if raw.contains("gpt-4.1-nano") {
            return Rate(input: 0.10, cachedInput: 0.025, cacheWrite5m: 0, cacheWrite1h: 0, output: 0.40)
        }
        if raw.contains("gpt-4.1") {
            return Rate(input: 2.0, cachedInput: 0.50, cacheWrite5m: 0, cacheWrite1h: 0, output: 8.0)
        }
        if raw.contains("gpt-4o-mini") {
            return Rate(input: 0.15, cachedInput: 0.075, cacheWrite5m: 0, cacheWrite1h: 0, output: 0.60)
        }
        if raw.contains("gpt-4o") {
            return Rate(input: 2.50, cachedInput: 1.25, cacheWrite5m: 0, cacheWrite1h: 0, output: 10.0)
        }

        // Gemini
        if raw.contains("gemini") && raw.contains("flash") {
            return Rate(input: 0.30, cachedInput: 0.03, cacheWrite5m: 0, cacheWrite1h: 0, output: 2.50)
        }
        if raw.contains("gemini") && raw.contains("pro") {
            return Rate(input: 1.25, cachedInput: 0.125, cacheWrite5m: 0, cacheWrite1h: 0, output: 10.0)
        }

        return defaultFallbackRate
    }

    private static func claudeRate(_ raw: String) -> Rate? {
        var name = raw.components(separatedBy: "@")[0].components(separatedBy: ":")[0]
        name = name.replacingOccurrences(of: #"-v[0-9]+$"#, with: "", options: .regularExpression)
        name = name.replacingOccurrences(of: #"^(?:[a-z]{2}\.)?anthropic\."#, with: "", options: .regularExpression)
        if name.hasPrefix("claude-") { name.removeFirst(7) }
        // Match whole version components; an eight-digit date is never a minor version.
        let familyPattern = "(fable|mythos|opus|sonnet|haiku)"
        let patterns = [
            "^" + familyPattern + #"-([0-9]+)(?:[-.]([0-9]{1,2}))?(?:-[0-9]{8})?(?:-latest)?$"#,
            #"^([0-9]+)(?:[-.]([0-9]{1,2}))?-"# + familyPattern + #"(?:-[0-9]{8})?(?:-latest)?$"#
        ]
        var family: String?
        var major = 0
        var minor = 0
        for (index, pattern) in patterns.enumerated() {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) else { continue }
            func part(_ n: Int) -> String {
                Range(match.range(at: n), in: name).map { String(name[$0]) } ?? ""
            }
            family = part(index == 0 ? 1 : 3)
            major = Int(part(index == 0 ? 2 : 1)) ?? 0
            minor = Int(part(index == 0 ? 3 : 2)) ?? 0
            break
        }
        guard let family else { return nil }
        let values: [Double]
        switch family {
        case "fable", "mythos":
            if major == 5 && minor == 0 { values = [10, 1, 12.5, 20, 50] }
            else if major == 5 && minor == 1 { values = [10, 0.25, 12.5, 20, 50] }
            else { values = [8, 0.20, 10, 16, 40] }
        case "opus":
            if major == 3 || (major == 4 && [0, 1].contains(minor)) { values = [15, 1.5, 18.75, 30, 75] }
            else if (major == 5 && minor == 0) || (major == 4 && [5, 6, 7, 8].contains(minor)) { values = [5, 0.5, 6.25, 10, 25] }
            else { values = [4, 0.2, 5, 8, 20] }
        case "sonnet":
            if major == 3 || major == 4 { values = [3, 0.3, 3.75, 6, 15] }
            else if major == 5 && minor == 0 { values = [2, 0.2, 2.5, 4, 10] }
            else { values = [2, 0.1, 2.5, 4, 10] }
        default: // Haiku
            if major == 3 && minor == 0 { values = [0.25, 0.03, 0.30, 0.50, 1.25] }
            else if major == 3 && minor == 5 { values = [0.80, 0.08, 1, 1.6, 4] }
            else if major == 4 && minor == 5 { values = [1, 0.1, 1.25, 2, 5] }
            else { values = [0.1, 0.01, 0.125, 0.2, 0.5] }
        }
        return Rate(input: values[0], cachedInput: values[1], cacheWrite5m: values[2], cacheWrite1h: values[3], output: values[4])
    }

    public static func estimateUSD(
        model: String?,
        uncachedInput: Int64,
        cachedInput: Int64,
        cacheWrite5m: Int64 = 0,
        cacheWrite1h: Int64 = 0,
        output: Int64
    ) -> Double {
        estimateUSD(
            rate: rate(for: model), uncachedInput: uncachedInput, cachedInput: cachedInput,
            cacheWrite5m: cacheWrite5m, cacheWrite1h: cacheWrite1h, output: output
        )
    }

    static func estimateUSD(
        rate: Rate,
        uncachedInput: Int64,
        cachedInput: Int64,
        cacheWrite5m: Int64 = 0,
        cacheWrite1h: Int64 = 0,
        output: Int64
    ) -> Double {
        let inTokens = Double(max(0, uncachedInput))
        let cachedTokens = Double(max(0, cachedInput))
        let write5mTokens = Double(max(0, cacheWrite5m))
        let write1hTokens = Double(max(0, cacheWrite1h))
        let outTokens = Double(max(0, output))

        return (
            inTokens * rate.input
                + cachedTokens * rate.cachedInput
                + write5mTokens * rate.cacheWrite5m
                + write1hTokens * rate.cacheWrite1h
                + outTokens * rate.output
        ) / 1_000_000.0
    }
}
