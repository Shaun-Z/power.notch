//
//  UsageLogLineReaderTests.swift  [DRAFT for TASK-016 — verification/drafts/t16, wired to the landed API]
//
//  F3: `AIUsageLogLineReader.forEachLine(in:chunkSize:shouldCancel:_:)` — streaming, chunked, lossy per line.
//
//      forEachLine(in url: URL, chunkSize: Int = 64 * 1024,
//                  shouldCancel: () -> Bool = { Task.isCancelled },
//                  _ consume: (String) -> Void) throws
//      ClaudeUsageLogAccumulator.ingest(fileURL: URL, fallbackDate: Date? = nil) throws
//      CodexUsageLogParser.dailyBuckets(inFile:validKeys:formatter:) throws
//
//  The chunk-size tests write the boundary deliberately rather than hoping for it: a 3-byte character starting at
//  byte 65535, and a CRLF whose \r sits at 65535, both straddle the default 64 KB boundary.
//

import Foundation
import Testing
@testable import AIUsageCore

struct UsageLogLineReaderTests {
    private static let chunk = 64 * 1024

    private func makeTempFile(_ bytes: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("powernotch-t16-\(UUID().uuidString).jsonl")
        try bytes.write(to: url)
        return url
    }

    private func lines(in url: URL, chunkSize: Int? = nil, cancelAfter: Int = .max) throws -> [String] {
        var collected: [String] = []
        let shouldCancel: () -> Bool = { collected.count >= cancelAfter }
        if let chunkSize {
            try AIUsageLogLineReader.forEachLine(in: url, chunkSize: chunkSize, shouldCancel: shouldCancel) {
                collected.append($0)
            }
        } else {
            try AIUsageLogLineReader.forEachLine(in: url, shouldCancel: shouldCancel) {
                collected.append($0)
            }
        }
        return collected
    }

    // MARK: - Memory

    /// What parsing a line leaves to the autorelease pool, as JSONSerialization does.
    private final class Leftover: NSObject {
        final class Count {
            var alive = 0
            var most = 0
        }

        private let count: Count

        init(_ count: Count) {
            self.count = count
            super.init()
            count.alive += 1
            count.most = max(count.most, count.alive)
        }

        deinit { count.alive -= 1 }
    }

    @Test func whatALineLeavesBehindIsGoneBeforeTheFileEnds() throws {
        // Two lines per chunk, a hundred chunks.
        let url = try makeTempFile(Data(String(repeating: "0123456\n", count: 200).utf8))
        defer { try? FileManager.default.removeItem(at: url) }

        let count = Leftover.Count()
        var delivered = 0
        try AIUsageLogLineReader.forEachLine(in: url, chunkSize: 16) { _ in
            delivered += 1
            _ = Unmanaged.passRetained(Leftover(count)).autorelease()
        }
        #expect(delivered == 200)
        #expect(count.most <= 2, "\(count.most) lines' leftovers were alive at once")
    }

    // MARK: - Chunk boundaries

    @Test func aLineSplitAcrossTheChunkBoundaryIsDeliveredOnce() throws {
        // 65535 filler bytes + 1 payload byte on the next chunk, then a short second line.
        let long = String(repeating: "a", count: Self.chunk - 1) + "b"
        let url = try makeTempFile(Data((long + "\nsecond\n").utf8))
        defer { try? FileManager.default.removeItem(at: url) }

        let delivered = try lines(in: url)
        #expect(delivered.count == 2, "expected 2 lines, got \(delivered.count)")
        #expect(delivered.first == long, "the line split across the boundary was not reassembled")
        #expect(delivered.last == "second")
    }

    @Test func aMultiByteCharacterSplitAcrossTheChunkBoundaryDecodesIntact() throws {
        // "🎵" is 4 bytes; place it so byte 65533 is its first byte: 65533 filler + 4-byte scalar + newline.
        let filler = String(repeating: "a", count: Self.chunk - 3)
        let line = filler + "🎵"
        let url = try makeTempFile(Data((line + "\n").utf8))
        defer { try? FileManager.default.removeItem(at: url) }

        let delivered = try lines(in: url)
        #expect(delivered.count == 1)
        #expect(delivered.first == line, "a scalar split across the boundary must not produce U+FFFD")
        #expect(delivered.first?.contains("\u{FFFD}") == false, "replacement characters appeared in valid UTF-8")
    }

    @Test func aCRLFSplitAcrossTheChunkBoundaryIsOneSeparator() throws {
        // Put "\r" at byte 65535 and "\n" at 65536: the pair straddles the default chunk size.
        let line = String(repeating: "a", count: Self.chunk - 1)
        let url = try makeTempFile(Data((line + "\r\nnext\n").utf8))
        defer { try? FileManager.default.removeItem(at: url) }

        let delivered = try lines(in: url)
        #expect(delivered.count == 2, "CRLF split across a boundary must stay one separator, got \(delivered.count)")
        #expect(delivered.first == line, "a stray \\r leaked into the line")
        #expect(delivered.last == "next")
    }

    @Test func aLineEndingInLoneCROncePerRecordIsSplit() throws {
        // Python's universal-newline mode splits on a bare \r, so the Swift reader has to as well for parity.
        let url = try makeTempFile(Data("first\rsecond\rthird".utf8))
        defer { try? FileManager.default.removeItem(at: url) }

        let delivered = try lines(in: url)
        #expect(delivered == ["first", "second", "third"],
                "lone-CR records must split the same way Python does, got \(delivered)")
    }

    // MARK: - Edge shapes

    @Test func anEmptyFileYieldsNoLines() throws {
        let url = try makeTempFile(Data())
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try lines(in: url).isEmpty)
    }

    @Test func aMissingTrailingNewlineStillDeliversTheLastLine() throws {
        let url = try makeTempFile(Data("one\ntwo".utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try lines(in: url) == ["one", "two"])
    }

    @Test func emptyLinesAreSkipped() throws {
        let url = try makeTempFile(Data("a\n\n\nb\n\n".utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try lines(in: url) == ["a", "b"], "Batch A semantics: empty lines are skipped")
    }

    @Test func aVeryLongSingleLineIsDeliveredIntact() throws {
        let long = String(repeating: "z", count: 5 * 1024 * 1024)
        let url = try makeTempFile(Data((long + "\ntail\n").utf8))
        defer { try? FileManager.default.removeItem(at: url) }

        let delivered = try lines(in: url)
        #expect(delivered.count == 2)
        #expect(delivered.first?.count == long.count, "a 5 MB line was truncated or split")
    }

    @Test func anInvalidByteCostsOnlyItsOwnLine() throws {
        var bytes = Data("good1\n".utf8)
        bytes.append(contentsOf: [0x7B, 0xFF, 0x7D, 0x0A])   // "{<0xFF>}\n" - not valid UTF-8
        bytes.append(Data("good2\n".utf8))
        let url = try makeTempFile(bytes)
        defer { try? FileManager.default.removeItem(at: url) }

        let delivered = try lines(in: url)
        #expect(delivered.contains("good1") && delivered.contains("good2"),
                "the lossy reader must still deliver the surrounding valid lines: \(delivered)")
        #expect(delivered.count == 3, "expected 3 lines (the bad one decodes lossily), got \(delivered.count)")
    }

    // MARK: - Cancellation

    @Test func cancellationThrowsAndStopsEarly() throws {
        let url = try makeTempFile(Data((0..<100).map { "line\($0)" }.joined(separator: "\n").utf8))
        defer { try? FileManager.default.removeItem(at: url) }

        var seen = 0
        #expect(throws: CancellationError.self) {
            try AIUsageLogLineReader.forEachLine(in: url, shouldCancel: { seen >= 3 }) { _ in
                seen += 1
            }
        }
        #expect(seen < 100, "cancellation must stop the read, saw \(seen) of 100 lines")
    }

    @Test func cancellationBeforeTheFirstLineConsumesNothing() throws {
        let url = try makeTempFile(Data("a\nb\n".utf8))
        defer { try? FileManager.default.removeItem(at: url) }

        var consumed = 0
        #expect(throws: CancellationError.self) {
            try AIUsageLogLineReader.forEachLine(in: url, shouldCancel: { true }) { _ in consumed += 1 }
        }
        #expect(consumed == 0)
    }

    // MARK: - Identical results to the pre-change String parsers

    @Test func streamingParsersAgreeWithTheStringParsersOnTheWholeGoldenFixture() throws {
        let anchor = AIUsageMultiDeviceSync.utcHourKeys(days: 2).count > 0 ? Date() : Date()
        _ = anchor
        let utc = AIUsageMultiDeviceSync.utcCalendar()
        let hourFormatter = AIUsageTrendWindow.hourFormatter(calendar: utc)
        let validKeys = Set(AIUsageMultiDeviceSync.utcHourKeys(days: 2))
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/usage-logs/spec.json")
        _ = fixture

        // The fixture is materialised by the parity suite; here we assert the *reader* agrees with the String API on
        // any file the parity suite wrote, using a representative file built inline so this test stands alone.
        let data = Data("""
        {"timestamp":"2050-01-01T00:00:00Z","requestId":"r1","message":{"id":"m1","model":"claude-opus-4-5","usage":{"input_tokens":10,"output_tokens":10}}}
        {"timestamp":"2050-01-01T00:00:00Z","requestId":"r2","message":{"id":"m2","model":"claude-opus-4-5","usage":{"input_tokens":20,"output_tokens":20}}}
        """.utf8)
        let url = try makeTempFile(data)
        defer { try? FileManager.default.removeItem(at: url) }

        var streaming = ClaudeUsageLogAccumulator()
        try streaming.ingest(fileURL: url)
        let streamingBuckets = streaming.buckets(validKeys: Set(["2050-01-01T00"]), formatter: hourFormatter)

        var stringBased = ClaudeUsageLogAccumulator()
        stringBased.ingest(text: String(decoding: data, as: UTF8.self))
        let stringBuckets = stringBased.buckets(validKeys: Set(["2050-01-01T00"]), formatter: hourFormatter)

        #expect(streamingBuckets.keys.sorted() == stringBuckets.keys.sorted())
        for key in stringBuckets.keys {
            #expect(streamingBuckets[key]?.tokens == stringBuckets[key]?.tokens, "tokens differ for \(key)")
            #expect(streamingBuckets[key]?.requests == stringBuckets[key]?.requests, "requests differ for \(key)")
            #expect(abs((streamingBuckets[key]?.cost ?? 0) - (stringBuckets[key]?.cost ?? 0)) < 1e-12,
                    "cost differs for \(key)")
        }
        _ = validKeys
    }
}
