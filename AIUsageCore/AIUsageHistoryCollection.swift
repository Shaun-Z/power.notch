import Foundation

/// Tracks a single worker and one pending generation. The caller supplies monotonic time.
struct AIUsageHistoryScanSchedule {
    private let debounce: TimeInterval
    private var generation: UInt64 = 0
    private var deadline: TimeInterval?
    private(set) var runningGeneration: UInt64?

    init(debounce: TimeInterval = 1.25) {
        self.debounce = debounce
    }

    var nextDeadline: TimeInterval? {
        runningGeneration == nil ? deadline : nil
    }

    mutating func request(at now: TimeInterval) {
        generation &+= 1
        deadline = now + debounce
    }

    mutating func startIfDue(at now: TimeInterval) -> UInt64? {
        guard let nextDeadline, now >= nextDeadline else { return nil }
        deadline = nil
        runningGeneration = generation
        return generation
    }

    /// A cancelled worker still has to finish before the follow-up can start.
    mutating func finish(generation finished: UInt64) -> Bool {
        guard runningGeneration == finished else { return false }
        runningGeneration = nil
        return finished == generation
    }
}

enum AIUsageLogLineReader {
    /// A file contributes only once its reader reaches EOF without throwing.
    static func collect<Result>(
        in url: URL,
        into initial: Result,
        _ consume: @escaping (inout Result, String) -> Void
    ) throws -> Result {
        try collect(into: initial, read: { consumeLine in
            try forEachLine(in: url, consumeLine)
        }, consume)
    }

    static func collect<Result>(
        into initial: Result,
        read: ((String) -> Void) throws -> Void,
        _ consume: @escaping (inout Result, String) -> Void
    ) throws -> Result {
        var result = initial
        try read { line in consume(&result, line) }
        return result
    }

    static func forEachLine(
        in url: URL,
        chunkSize: Int = 64 * 1024,
        shouldCancel: () -> Bool = { Task.isCancelled },
        _ consume: (String) -> Void
    ) throws {
        func checkCancellation() throws {
            if shouldCancel() { throw CancellationError() }
        }

        try checkCancellation()
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }

        var carry = Data()
        var linesSinceCheck = 0
        // Reading and parsing leave temporary objects behind. Without a pool they stay until the whole scan ends.
        while try autoreleasepool(invoking: {
            guard let chunk = try file.read(upToCount: max(1, chunkSize)), !chunk.isEmpty else { return false }
            try checkCancellation()
            try chunk.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                var start = 0
                for end in bytes.indices where bytes[end] == 0x0A || bytes[end] == 0x0D {
                    // CR and LF are ASCII, never part of a multibyte UTF-8 scalar.
                    // Skipping empty records makes CRLF a single separator even across chunks.
                    if carry.isEmpty {
                        if end > start {
                            consume(String(decoding: bytes[start..<end], as: UTF8.self))
                        }
                    } else {
                        carry.append(contentsOf: bytes[start..<end])
                        consume(AIUsageLogInput.decode(carry))
                        carry.removeAll(keepingCapacity: false)
                    }
                    start = end + 1
                    linesSinceCheck += 1
                    if linesSinceCheck == 128 {
                        try checkCancellation()
                        linesSinceCheck = 0
                    }
                }
                if start < bytes.count {
                    carry.append(contentsOf: bytes[start...])
                }
            }
            return true
        }) {}
        try checkCancellation()
        if !carry.isEmpty {
            consume(AIUsageLogInput.decode(carry))
        }
        try checkCancellation()
    }
}
