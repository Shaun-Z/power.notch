//
//  UsageLogParityTests.swift  [DRAFT for TASK-015 — verification/drafts/t15]
//
//  One shared fixture, two implementations. `Fixtures/usage-logs/spec.json` describes the log bytes;
//  `Fixtures/usage-logs/golden.json` states the expected per-provider UTC-hour buckets. This suite materialises the
//  fixture into a temp HOME, runs the SWIFT parsers, and asserts the golden. `scripts/tests/test_usage_log_parity.py`
//  does the same for the real Python collector against the SAME two files, so a divergence on either side fails.
//
//  Fixture timestamps are relative to the current UTC hour (`{T-1:50}`), because the collector derives a rolling
//  50-hour window from the wall clock — checked-in absolute timestamps would silently age out.
//

import Foundation
import Testing
@testable import AIUsageCore

// MARK: - Fixture materialisation (must stay byte-identical to the Python implementation)

struct UsageLogFixture {
    let root: URL

    static func fixtureDirectory() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures", isDirectory: true)
            .appendingPathComponent("usage-logs", isDirectory: true)
    }

    static func loadSpec() throws -> [String: Any] {
        let data = try Data(contentsOf: fixtureDirectory().appendingPathComponent("spec.json"))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    static func loadGolden() throws -> [String: Any] {
        let data = try Data(contentsOf: fixtureDirectory().appendingPathComponent("golden.json"))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// Current UTC hour, truncated — the same anchor both implementations use.
    static func anchor(now: Date = Date()) -> Date {
        let utc = AIUsageMultiDeviceSync.utcCalendar()
        var components = utc.dateComponents([.year, .month, .day, .hour], from: now)
        components.minute = 0
        components.second = 0
        return utc.date(from: components) ?? now
    }

    /// Expands `{T-1:50}`, `{T-3:00+02:00}`, `{T-3:00+02:00.500}` against the anchor.
    static func expandTimestamp(_ template: String, anchor: Date) -> String {
        guard let open = template.firstIndex(of: "{"), let close = template.firstIndex(of: "}") else { return template }
        let token = String(template[template.index(after: open)..<close])
        var body = token
        guard body.hasPrefix("T") else { return template }
        body.removeFirst()
        var offsetSeconds = 0
        if body.hasPrefix("-") {
            body.removeFirst()
            var hoursText = ""
            while let c = body.first, c.isNumber { hoursText.append(c); body.removeFirst() }
            offsetSeconds -= (Int(hoursText) ?? 0) * 3600
        }
        if body.hasPrefix(":") {
            body.removeFirst()
            var minutesText = ""
            while let c = body.first, c.isNumber { minutesText.append(c); body.removeFirst() }
            offsetSeconds += (Int(minutesText) ?? 0) * 60
        }
        var zoneSeconds = 0
        var fraction = ""
        while body.hasPrefix(".") {
            body.removeFirst()
            while let c = body.first, c.isNumber { fraction.append(c); body.removeFirst() }
        }
        if body.hasPrefix("+") || body.hasPrefix("-") {
            let sign = body.removeFirst() == "-" ? -1 : 1
            var zoneText = ""
            while let c = body.first, c.isNumber || c == ":" { zoneText.append(c); body.removeFirst() }
            let parts = zoneText.split(separator: ":")
            zoneSeconds = sign * ((Int(parts.first ?? "0") ?? 0) * 3600 + (parts.count > 1 ? (Int(parts[1]) ?? 0) * 60 : 0))
        }
        let instant = anchor.addingTimeInterval(Double(offsetSeconds))
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: zoneSeconds) ?? TimeZone(identifier: "UTC")!
        formatter.dateFormat = fraction.isEmpty ? "yyyy-MM-dd'T'HH:mm:ss" : "yyyy-MM-dd'T'HH:mm:ss.\(fraction)"
        let text = formatter.string(from: instant)
        return zoneSeconds == 0 ? text + "Z" : text + String(format: "%+.2d:%02d", zoneSeconds / 3600, abs(zoneSeconds % 3600) / 60)
    }

    static func materialise(anchor: Date) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("powernotch-t15-\(UUID().uuidString)", isDirectory: true)
        func timestamp(hoursAgo: Int) -> String {
            let formatter = DateFormatter()
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "UTC")!
            formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
            return formatter.string(from: anchor.addingTimeInterval(Double(-hoursAgo) * 3600))
        }
        let spec = try loadSpec()
        for file in (spec["files"] as? [[String: Any]]) ?? [] {
            let path = try #require(file["path"] as? String)
            let target = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            var data = Data()
            for line in (file["lines"] as? [[String: Any]]) ?? [] {
                if let template = line["template"] as? String {
                    var text = template
                    for hours in 0...60 {
                        text = text.replacingOccurrences(of: "@@TS\(hours)@@", with: timestamp(hoursAgo: hours))
                    }
                    data.append(text.replacingOccurrences(of: "@@FF@@", with: "\u{FF}").data(using: .isoLatin1) ?? Data())
                    data.append(0x0A)
                    continue
                }
                var object = line
                object.removeValue(forKey: "kind")
                if let stamp = object["timestamp"] as? String {
                    object["timestamp"] = expandTimestamp(stamp, anchor: anchor)
                }
                data.append(try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
                let separator = (line["separator"] as? String) ?? "\n"
                data.append(separator.data(using: .utf8) ?? Data([0x0A]))
            }
            // The @@FF@@ marker is written as a single raw 0xFF byte, which is not valid UTF-8.
            try data.write(to: target)
        }
        return root
    }
}

// MARK: - Buckets

struct UsageLogParityTests {
    /// Collects Claude buckets from a materialised fixture using the SWIFT parser.
    private func claudeBuckets(root: URL, validKeys: Set<String>, formatter: DateFormatter) throws
        -> [String: AIUsageDailyBucket]
    {
        let projects = root.appendingPathComponent(".claude/projects")
        let enumerator = FileManager.default.enumerator(atPath: projects.path) ?? FileManager.default.enumerator(atPath: "/")
        var paths: [String] = []
        while let raw = enumerator?.nextObject() {
            guard let entry = raw as? String, entry.hasSuffix(".jsonl") else { continue }
            paths.append(projects.appendingPathComponent(entry).path)
        }
        // Cross-file parity through the reusable helpers: dedupe happens inside one accumulator (the fixture's
        // duplicate message spans two files, so a single accumulator is required), then per-file buckets are
        // merged with `AIUsageDailyBucket.merge(from:into:)`.
        // STREAMING path (TASK-016 F3): each file is read in chunks with lossy per-line decoding, which is also
        // what makes the CRLF / lone-CR fixture rows meaningful — they are parsed by the reader, not by split().
        var accumulator = ClaudeUsageLogAccumulator()
        for path in paths.sorted() {
            try accumulator.ingest(fileURL: URL(fileURLWithPath: path))
        }
        let combined = accumulator.buckets(validKeys: validKeys, formatter: formatter)
        var merged: [String: AIUsageDailyBucket] = [:]
        // Landed API: static `merge(from:into:)` (in place, saturating) — there is no `add(...into:)`.
        AIUsageDailyBucket.merge(from: combined, into: &merged)
        return merged
    }

    private func codexBuckets(root: URL, validKeys: Set<String>, formatter: DateFormatter) throws
        -> [String: AIUsageDailyBucket]
    {
        let sessions = root.appendingPathComponent(".codex/sessions")
        let enumerator = FileManager.default.enumerator(atPath: sessions.path) ?? FileManager.default.enumerator(atPath: "/")
        var paths: [String] = []
        while let raw = enumerator?.nextObject() {
            guard let entry = raw as? String, entry.hasSuffix(".jsonl") else { continue }
            paths.append(sessions.appendingPathComponent(entry).path)
        }
        var merged: [String: AIUsageDailyBucket] = [:]
        for path in paths.sorted() {
            let buckets = try CodexUsageLogParser.dailyBuckets(inFile: URL(fileURLWithPath: path),
                                                              validKeys: validKeys, formatter: formatter)
            AIUsageDailyBucket.merge(from: buckets, into: &merged)
        }
        return merged
    }

    private func key(hoursAgo: Int, anchor: Date, formatter: DateFormatter) -> String {
        formatter.string(from: anchor.addingTimeInterval(Double(-hoursAgo) * 3600))
    }

    @Test func swiftParsersMatchTheSharedGolden() throws {
        let anchor = UsageLogFixture.anchor()
        let hourFormatter = AIUsageMultiDeviceSync.utcHourFormatter()
        let validKeys = Set(AIUsageMultiDeviceSync.utcHourKeys(days: 2, now: anchor))
        let root = try UsageLogFixture.materialise(anchor: anchor)
        defer { try? FileManager.default.removeItem(at: root) }

        let claude = try claudeBuckets(root: root, validKeys: validKeys, formatter: hourFormatter)
        let codex = try codexBuckets(root: root, validKeys: validKeys, formatter: hourFormatter)
        let golden = try UsageLogFixture.loadGolden()
        let tolerance = (golden["tolerance"] as? Double) ?? 1e-9

        for testCase in (golden["cases"] as? [[String: Any]]) ?? [] {
            let provider = try #require(testCase["provider"] as? String)
            let hoursAgo = try #require(testCase["hoursAgo"] as? Int)
            let bucket = try #require((provider == "claude" ? claude : codex)[key(hoursAgo: hoursAgo, anchor: anchor,
                                                                            formatter: hourFormatter)],
                                      "missing \(provider) bucket for \(hoursAgo)h ago: \(testCase["why"] ?? "")")
            #expect(bucket.tokens == (testCase["tokens"] as? NSNumber)?.int64Value,
                    "\(provider) \(hoursAgo)h tokens: \(bucket.tokens) vs \(String(describing: testCase["tokens"]))")
            #expect(bucket.requests == (testCase["requests"] as? NSNumber)?.intValue,
                    "\(provider) \(hoursAgo)h requests")
            let expectedCost = (testCase["costUSD"] as? NSNumber)?.doubleValue ?? 0
            #expect(abs(bucket.cost - expectedCost) <= tolerance,
                    "\(provider) \(hoursAgo)h cost: \(bucket.cost) vs \(expectedCost)")
        }
        for absent in (golden["absent"] as? [[String: Any]]) ?? [] {
            let provider = try #require(absent["provider"] as? String)
            let hoursAgo = try #require(absent["hoursAgo"] as? Int)
            let bucket = (provider == "claude" ? claude : codex)[key(hoursAgo: hoursAgo, anchor: anchor,
                                                                   formatter: hourFormatter)]
            #expect(bucket == nil, "\(provider) \(hoursAgo)h must be outside the window: \(absent["why"] ?? "")")
        }
    }

    // MARK: - F1: overflow inputs must not trap

    @Test func saturatingSumsAndPerRecordClampPreventTraps() throws {
        // The fixture's extreme file carries `input_tokens: 1e19` and `Int64.max` + 5. On the pre-fix tree this
        // suite aborts with a runtime trap (negative control: TASK-014 probe, `Trace/BPT trap: 5`, exit 133); after
        // the fix it must simply reach the assertions below.
        let anchor = UsageLogFixture.anchor()
        let hourFormatter = AIUsageMultiDeviceSync.utcHourFormatter()
        let validKeys = Set(AIUsageMultiDeviceSync.utcHourKeys(days: 2, now: anchor))
        let root = try UsageLogFixture.materialise(anchor: anchor)
        defer { try? FileManager.default.removeItem(at: root) }

        let claude = try claudeBuckets(root: root, validKeys: validKeys, formatter: hourFormatter)
        let maxBucket = claude[key(hoursAgo: 47, anchor: anchor, formatter: hourFormatter)]
        #expect(maxBucket != nil, "the Int64.max record must still be counted after clamping")
        #expect(maxBucket?.tokens == 1_000_000_000_005, "clamp must be per token class: \(String(describing: maxBucket?.tokens))")
        #expect((maxBucket?.tokens ?? 0) > 0, "a saturating sum must never wrap negative")
    }

    // MARK: - F4: a bad byte costs one line, not the file

    @Test func lossyDecodingKeepsTheGoodLinesAroundABadByte() throws {
        let anchor = UsageLogFixture.anchor()
        let hourFormatter = AIUsageMultiDeviceSync.utcHourFormatter()
        let validKeys = Set(AIUsageMultiDeviceSync.utcHourKeys(days: 2, now: anchor))
        let root = try UsageLogFixture.materialise(anchor: anchor)
        defer { try? FileManager.default.removeItem(at: root) }

        let claude = try claudeBuckets(root: root, validKeys: validKeys, formatter: hourFormatter)
        // msg_7 (100) + msg_8 (120, the line carrying 0xFF) + msg_9 (140) = 360 tokens, 3 requests
        let bucket = try #require(claude[key(hoursAgo: 1, anchor: anchor, formatter: hourFormatter)])
        #expect(bucket.requests >= 3, "the bad-byte file must keep its 3 parseable lines, got \(bucket.requests)")
    }

    // MARK: - Value coercion (Developer's rules: fractions truncate, booleans/null/strings ignored)

    @Test func tokenCountCoercesLikeTheCollector() {
        #expect(AIUsageLogInput.tokenCount(100.9) == 100, "fractions truncate")
        #expect(AIUsageLogInput.tokenCount(-5) == 0, "negatives floor at zero")
        #expect(AIUsageLogInput.tokenCount(true) == 0, "booleans are ignored")
        #expect(AIUsageLogInput.tokenCount(NSNull()) == 0, "null is ignored")
        #expect(AIUsageLogInput.tokenCount("12345") == 0, "strings are ignored")
        #expect(AIUsageLogInput.tokenCount(nil) == 0)
        #expect(AIUsageLogInput.tokenCount(1e19) == 1_000_000_000_000, "per-field clamp to 1e12")
        #expect(AIUsageLogInput.tokenCount(Int64.max) == 1_000_000_000_000)
        #expect(AIUsageLogInput.tokenCount(999_999_999_999) == 999_999_999_999, "below the clamp is untouched")
    }

    // MARK: - F7: the clamp is the same on both sides

    @Test func perRecordClampMatchesTheGolden() throws {
        let anchor = UsageLogFixture.anchor()
        let hourFormatter = AIUsageMultiDeviceSync.utcHourFormatter()
        let validKeys = Set(AIUsageMultiDeviceSync.utcHourKeys(days: 2, now: anchor))
        let root = try UsageLogFixture.materialise(anchor: anchor)
        defer { try? FileManager.default.removeItem(at: root) }

        let claude = try claudeBuckets(root: root, validKeys: validKeys, formatter: hourFormatter)
        let huge = claude[key(hoursAgo: 46, anchor: anchor, formatter: hourFormatter)]
        #expect(huge?.tokens == 1_000_000_000_000,
                "1e19 must clamp to 1e12 per record, got \(String(describing: huge?.tokens))")
        #expect((huge?.tokens ?? .max) <= 1_000_000_000_000)
    }
}
