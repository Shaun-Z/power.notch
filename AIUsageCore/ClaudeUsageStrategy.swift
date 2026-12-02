import Foundation

struct ClaudeAccountProfile: Equatable, Sendable {
    let accountUuid: String?
    let emailAddress: String?
    let displayName: String?
    let organizationType: String?
    let organizationRateLimitTier: String?
    let userRateLimitTier: String?
    private let subscriptionType: String?

    var accountLabel: String? { emailAddress ?? displayName }

    static func parse(_ json: [String: Any]) -> Self? {
        guard let account = json["oauthAccount"] as? [String: Any] else { return nil }
        return Self(
            accountUuid: ClaudeUsageJSON.string(account["accountUuid"]),
            emailAddress: ClaudeUsageJSON.string(account["emailAddress"]),
            displayName: ClaudeUsageJSON.string(account["displayName"]),
            organizationType: ClaudeUsageJSON.string(account["organizationType"]),
            organizationRateLimitTier: ClaudeUsageJSON.string(account["organizationRateLimitTier"]),
            userRateLimitTier: ClaudeUsageJSON.string(account["userRateLimitTier"]),
            subscriptionType: ClaudeUsageJSON.string(account["subscription_type"])
                ?? ClaudeUsageJSON.string(json["subscription_type"])
        )
    }

    func planLabel(subscriptionType: String? = nil) -> String? {
        Self.planLabel(
            organizationType: organizationType,
            rateLimitTiers: [userRateLimitTier, organizationRateLimitTier].compactMap { $0 },
            subscriptionType: subscriptionType ?? self.subscriptionType
        )
    }

    static func planLabel(
        organizationType: String? = nil, rateLimitTiers: [String] = [], subscriptionType: String? = nil
    ) -> String? {
        func plan(_ value: String?) -> String? {
            switch value?.lowercased() {
            case "claude_max", "max": "Claude Max"
            case "claude_pro", "pro": "Claude Pro"
            case "claude_team", "team": "Claude Team"
            case "claude_enterprise", "enterprise": "Claude Enterprise"
            default: nil
            }
        }
        let label = plan(organizationType) ?? plan(subscriptionType)
        guard label == "Claude Max" else { return label }
        for tier in rateLimitTiers {
            guard let separator = tier.lastIndex(of: "_") else { continue }
            let suffix = tier[tier.index(after: separator)...].lowercased()
            if suffix.last == "x", suffix.count > 1,
               suffix.dropLast().utf8.allSatisfy({ (48...57).contains($0) }) {
                return "Claude Max \(suffix)"
            }
        }
        return label
    }
}

struct ClaudeParsedUsage: Equatable, Sendable {
    struct Window: Equatable, Sendable {
        let id: String
        let label: String
        let usedPercent: Double
        let resetAt: Date?
    }

    struct Balance: Equatable, Sendable {
        let currency: String
        let remaining: Double?
        let usedThisPeriod: Double?
        let limit: Double?
    }

    let windows: [Window]
    let balance: Balance?
    let subscriptionType: String?

    var hasUsage: Bool { !windows.isEmpty || balance != nil }
}

enum ClaudeUsagePayloadParser {
    private struct WindowSpec {
        let key: String
        let label: String
        var fallbackKind: String? = nil
    }

    private static let standardWindows = [
        WindowSpec(key: "five_hour", label: "5-Hour Session", fallbackKind: "session"),
        WindowSpec(key: "seven_day", label: "Weekly All Models", fallbackKind: "weekly_all"),
        WindowSpec(key: "seven_day_sonnet", label: "Weekly Sonnet"),
        WindowSpec(key: "seven_day_opus", label: "Weekly Opus"),
        WindowSpec(key: "seven_day_oauth_apps", label: "Weekly OAuth Apps")
    ]

    static func parse(_ payload: [String: Any], subscriptionType: String? = nil) -> ClaudeParsedUsage {
        let limits = dictionaries(payload["limits"])
        var windows = standardWindows.compactMap { spec -> ClaudeParsedUsage.Window? in
            let id = "claude_\(spec.key)"
            if let bucket = payload[spec.key] as? [String: Any],
               let value = percent(in: bucket, precise: "utilization_precise", fallback: "utilization") {
                return window(id: id, label: spec.label, percent: value, bucket: bucket)
            }
            guard let kind = spec.fallbackKind else { return nil }
            for limit in limits where (limit["kind"] as? String) == kind {
                if let value = percent(in: limit, precise: "percent_precise", fallback: "percent") {
                    return window(id: id, label: spec.label, percent: value, bucket: limit)
                }
            }
            return nil
        }

        var labels = Set(windows.map { $0.label.lowercased() })
        var ids = Set(windows.map(\.id))
        func appendScoped(_ name: String?, _ value: Double?, _ bucket: [String: Any]) {
            guard let name, let value else { return }
            let label = "Weekly \(name)"
            let slug = name.lowercased().split { character in
                !character.isASCII || (!character.isLetter && !character.isNumber)
            }.joined(separator: "_")
            guard !slug.isEmpty else { return }
            let id = "claude_scoped_\(slug)"
            guard !labels.contains(label.lowercased()), ids.insert(id).inserted else { return }
            labels.insert(label.lowercased())
            windows.append(window(id: id, label: label, percent: value, bucket: bucket))
        }

        for limit in limits where (limit["kind"] as? String) == "weekly_scoped" {
            let scope = limit["scope"] as? [String: Any]
            let model = scope?["model"] as? [String: Any]
            let surface = scope?["surface"] as? [String: Any]
            let name = ClaudeUsageJSON.string(model?["display_name"]) ?? ClaudeUsageJSON.string(surface?["display_name"])
            appendScoped(name, percent(in: limit, precise: "percent_precise", fallback: "percent"), limit)
        }
        for model in dictionaries(payload["model_scoped"]) {
            appendScoped(
                ClaudeUsageJSON.string(model["display_name"]),
                percent(in: model, precise: "utilization_precise", fallback: "utilization"),
                model
            )
        }

        return ClaudeParsedUsage(
            windows: windows, balance: balance(in: payload),
            subscriptionType: subscriptionType ?? ClaudeUsageJSON.string(payload["subscription_type"])
        )
    }

    private static func dictionaries(_ value: Any?) -> [[String: Any]] {
        (value as? [Any])?.compactMap { $0 as? [String: Any] } ?? []
    }

    private static func percent(in bucket: [String: Any], precise: String, fallback: String) -> Double? {
        (ClaudeUsageJSON.number(bucket[precise]) ?? ClaudeUsageJSON.number(bucket[fallback])).map {
            min(100, max(0, $0))
        }
    }

    private static func window(
        id: String, label: String, percent: Double, bucket: [String: Any]
    ) -> ClaudeParsedUsage.Window {
        let resetAt = (bucket["resets_at"] as? String).flatMap {
            (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0))
                ?? (try? Date.ISO8601FormatStyle().parse($0))
        }
        return ClaudeParsedUsage.Window(id: id, label: label, usedPercent: percent, resetAt: resetAt)
    }

    private static func balance(in payload: [String: Any]) -> ClaudeParsedUsage.Balance? {
        if let spend = payload["spend"] as? [String: Any], ClaudeUsageJSON.bool(spend["enabled"]) == true {
            let used = spend["used"] as? [String: Any] ?? spend
            let limit = spend["limit"] as? [String: Any]
            let currency = ClaudeUsageJSON.string(used["currency"])
                ?? ClaudeUsageJSON.string(limit?["currency"]) ?? "USD"
            return balance(
                currency: currency,
                used: minorAmount(used["amount_minor"], exponent: used["exponent"]),
                limit: minorAmount(limit?["amount_minor"], exponent: limit?["exponent"])
            )
        }
        guard let extra = payload["extra_usage"] as? [String: Any],
              ClaudeUsageJSON.bool(extra["is_enabled"]) == true else { return nil }
        return balance(
            currency: ClaudeUsageJSON.string(extra["currency"]) ?? "USD",
            used: minorAmount(extra["used_credits"], exponent: extra["decimal_places"]),
            limit: minorAmount(extra["monthly_limit"], exponent: extra["decimal_places"])
        )
    }

    private static func minorAmount(_ value: Any?, exponent: Any?) -> Double? {
        guard let amount = ClaudeUsageJSON.number(value), amount >= 0 else { return nil }
        let places = ClaudeUsageJSON.number(exponent) ?? 2
        guard places >= 0, places <= 308, places.rounded(.towardZero) == places else { return nil }
        return amount / pow(10, places)
    }

    private static func balance(currency: String, used: Double?, limit: Double?) -> ClaudeParsedUsage.Balance? {
        guard used != nil || limit != nil else { return nil }
        let remaining = limit.flatMap { limit in used.map { max(0, limit - $0) } }
        return ClaudeParsedUsage.Balance(currency: currency, remaining: remaining, usedThisPeriod: used, limit: limit)
    }
}

enum ClaudeCachedUsagePolicy {
    static let claudeLedgerBalanceUnitVersion = 2

    struct CachedUsage: Equatable, Sendable {
        let fetchedAt: Date
        let usage: ClaudeParsedUsage
    }

    /// Account-mismatched and unusable data is rejected even for the locked-session fallback.
    static func parse(_ json: [String: Any]) -> CachedUsage? {
        guard let cache = json["cachedUsageUtilization"] as? [String: Any],
              let fetchedAtMs = ClaudeUsageJSON.number(cache["fetchedAtMs"]), fetchedAtMs > 0,
              let utilization = cache["utilization"] as? [String: Any] else { return nil }
        let currentAccount = ClaudeAccountProfile.parse(json)?.accountUuid
        let cachedAccount = ClaudeUsageJSON.string(cache["accountUuid"])
        if let currentAccount, let cachedAccount, currentAccount != cachedAccount { return nil }
        let usage = ClaudeUsagePayloadParser.parse(utilization)
        guard usage.hasUsage else { return nil }
        return CachedUsage(fetchedAt: Date(timeIntervalSince1970: fetchedAtMs / 1_000), usage: usage)
    }

    static func freshUsage(
        _ json: [String: Any], now: Date, bypassCache: Bool = false, maxAge: TimeInterval = 60
    ) -> CachedUsage? {
        guard !bypassCache, let cache = parse(json), isFresh(cache, now: now, maxAge: maxAge) else { return nil }
        return cache
    }

    static func isFresh(_ cache: CachedUsage, now: Date, maxAge: TimeInterval = 60) -> Bool {
        let age = now.timeIntervalSince(cache.fetchedAt)
        return age >= -60 && age <= maxAge && !cache.usage.windows.contains {
            if let resetAt = $0.resetAt { return resetAt <= now }
            return false
        }
    }

    static func shouldRecordLedgerObservation(
        sourceLabel: String, isStaleFallback: Bool, updatedAt: Date, previousUpdatedAt: Date?
    ) -> Bool {
        guard !isStaleFallback else { return false }
        guard sourceLabel == "claude-cache", let previousUpdatedAt else { return true }
        return updatedAt > previousUpdatedAt
    }

    static func requiresLedgerBaselineReset(providerRawValue: String, balanceUnitVersion: Int?) -> Bool {
        providerRawValue == "claude" && (balanceUnitVersion ?? 0) < claudeLedgerBalanceUnitVersion
    }
}

private enum ClaudeUsageJSON {
    static func string(_ value: Any?) -> String? {
        guard let trimmed = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    static func number(_ value: Any?) -> Double? {
        if let value = value as? NSNumber {
            guard type(of: value) != type(of: NSNumber(value: true)) else { return nil }
            return value.doubleValue.isFinite ? value.doubleValue : nil
        }
        if let text = string(value), let number = Double(text), number.isFinite { return number }
        return nil
    }

    static func bool(_ value: Any?) -> Bool? {
        guard let value = value as? NSNumber, type(of: value) == type(of: NSNumber(value: true)) else { return nil }
        return value.boolValue
    }
}

struct ClaudeCLIControlProtocol: Sendable {
    enum Outcome: Equatable, Sendable {
        case success(ClaudeParsedUsage)
        case unavailable
        case unsupported
        case rateLimited
        case failed(String)
    }

    enum Action: Equatable, Sendable {
        case ignore
        case send(Data)
        case finish(Outcome)
    }

    private enum Phase: Sendable { case initializing, requestingUsage, finished }

    private struct Request: Encodable {
        let type = "control_request"
        let request_id: String
        let request: Body

        struct Body: Encodable {
            let subtype: String
            let skip_behaviors: Bool?
        }
    }

    private let initializeID: String
    private let usageID: String
    private var phase = Phase.initializing

    init(initializeID: String, usageID: String) {
        self.initializeID = initializeID
        self.usageID = usageID
    }

    func initializeRequest() throws -> Data {
        try Self.encode(id: initializeID, subtype: "initialize")
    }

    mutating func receive(_ line: Data) -> Action {
        guard phase != .finished,
              let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              event["type"] as? String == "control_response",
              let response = event["response"] as? [String: Any],
              response["request_id"] as? String == (phase == .initializing ? initializeID : usageID)
        else { return .ignore }

        guard response["subtype"] as? String == "success" else {
            let result = Self.classifyError(response, requestingUsage: phase == .requestingUsage)
            phase = .finished
            return .finish(result)
        }

        if phase == .initializing {
            phase = .requestingUsage
            do {
                return .send(try Self.encode(id: usageID, subtype: "get_usage", skipBehaviors: true))
            } catch {
                phase = .finished
                return .finish(.failed("Could not encode Claude CLI usage request."))
            }
        }

        phase = .finished
        guard let reply = response["response"] as? [String: Any] else {
            return .finish(.failed("Invalid Claude CLI usage reply."))
        }
        if ClaudeUsageJSON.bool(reply["rate_limits_available"]) == false { return .finish(.unavailable) }
        guard let payload = reply["rate_limits"] as? [String: Any] else {
            return .finish(.failed("Missing Claude CLI rate limits."))
        }
        let usage = ClaudeUsagePayloadParser.parse(
            payload, subscriptionType: ClaudeUsageJSON.string(reply["subscription_type"])
        )
        return .finish(usage.hasUsage ? .success(usage) : .unavailable)
    }

    private static func encode(id: String, subtype: String, skipBehaviors: Bool? = nil) throws -> Data {
        let request = Request(request_id: id, request: .init(subtype: subtype, skip_behaviors: skipBehaviors))
        var data = try JSONEncoder().encode(request)
        data.append(0x0A)
        return data
    }

    private static func classifyError(_ response: [String: Any], requestingUsage: Bool) -> Outcome {
        let error = response["error"] as? [String: Any]
        let message = [
            response["error"] as? String, error?["message"] as? String,
            response["code"] as? String, error?["code"] as? String
        ].compactMap { $0?.lowercased() }.joined(separator: " ")
        if requestingUsage,
           (message.contains("get_usage") || message.contains("subtype")),
           (message.contains("unknown") || message.contains("unsupported") || message.contains("unrecognized")) {
            return .unsupported
        }
        if message.contains("429") || message.contains("rate limit") || message.contains("rate_limit")
            || message.contains("rate-limit") || message.contains("too many requests")
            || ClaudeUsageJSON.number(error?["status"] ?? response["status"]) == 429 {
            return .rateLimited
        }
        return .failed("Claude CLI rejected the quota request.")
    }

    static func binaryCandidates(home: String, overridePath: String? = nil, path: String? = nil) -> [String] {
        var paths: [String] = []
        if let overridePath, overridePath.hasPrefix("/") { paths.append(overridePath) }
        if home.hasPrefix("/") { paths.append((home as NSString).appendingPathComponent(".local/bin/claude")) }
        paths += ["/opt/homebrew/bin/claude", "/usr/local/bin/claude", "/usr/bin/claude"]
        paths += (path ?? "").split(separator: ":").filter { $0.hasPrefix("/") }.map {
            (String($0) as NSString).appendingPathComponent("claude")
        }
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }
}

/// A value type so the decision can be tested with an injected time. Shared owners serialize mutations.
struct ClaudeRateLimitCooldown: Equatable, Sendable {
    private(set) var retryAfter: Date?
    private var consecutiveLimits = 0

    func canRequest(now: Date) -> Bool {
        retryAfter.map { now >= $0 } ?? true
    }

    @discardableResult
    mutating func recordRateLimit(retryAfterHeader: String? = nil, now: Date) -> Date {
        let delay = retryAfterHeader.flatMap { Self.retryDelay($0, now: now) }
            ?? min(900, 60 * pow(2, Double(consecutiveLimits)))
        consecutiveLimits = min(4, consecutiveLimits + 1)
        let deadline = now.addingTimeInterval(delay)
        retryAfter = deadline
        return deadline
    }

    mutating func recordSuccess() {
        self = Self()
    }

    static func retryDelay(_ header: String, now: Date) -> TimeInterval? {
        let value = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if value.utf8.allSatisfy({ (48...57).contains($0) }), let seconds = Double(value) {
            return min(3_600, max(30, seconds))
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in ["EEE, dd MMM yyyy HH:mm:ss 'GMT'", "EEEE, dd-MMM-yy HH:mm:ss 'GMT'", "EEE MMM d HH:mm:ss yyyy"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: value) {
                return min(3_600, max(30, date.timeIntervalSince(now)))
            }
        }
        return nil
    }
}

enum ClaudeCLIUsageRunner {
    private static let arguments = [
        "--print", "--output-format", "stream-json", "--verbose", "--input-format", "stream-json",
        "--no-session-persistence", "--strict-mcp-config", "--disable-slash-commands", "--tools", "",
        "--setting-sources", ""
    ]
    private static let chunkBytes = 64 * 1_024

    private final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool { lock.withLock { cancelled } }
        func cancel() { lock.withLock { cancelled = true } }
    }

    static func run(
        executablePath: String, environment: [String: String], currentDirectoryURL: URL,
        timeout: Duration = .seconds(10), maximumLineBytes: Int = 2 * 1_024 * 1_024,
        stderrChunkBytes: Int = 64 * 1_024
    ) async -> ClaudeCLIControlProtocol.Outcome {
        guard timeout > .zero, maximumLineBytes > 0, stderrChunkBytes > 0 else {
            return .failed("Invalid Claude CLI probe limits.")
        }
        let cancellation = Cancellation()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: runProcess(
                        executablePath: executablePath, environment: environment, currentDirectoryURL: currentDirectoryURL,
                        timeout: timeout, maximumLineBytes: maximumLineBytes, stderrChunkBytes: stderrChunkBytes,
                        cancellation: cancellation
                    ))
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    /// Poll both pipes off the main and Swift cooperative executors. Stderr is discarded in fixed
    /// 64 KiB chunks, so a noisy child cannot block on stderr or retain arbitrary diagnostics.
    private static func runProcess(
        executablePath: String, environment: [String: String], currentDirectoryURL: URL,
        timeout: Duration, maximumLineBytes: Int, stderrChunkBytes: Int, cancellation: Cancellation
    ) -> ClaudeCLIControlProtocol.Outcome {
        guard !cancellation.isCancelled else { return .failed("Claude CLI probe cancelled.") }

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        let error = Pipe()
        let writer = input.fileHandleForWriting
        let stdout = output.fileHandleForReading
        let stderr = error.fileHandleForReading
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = currentDirectoryURL
        process.standardInput = input
        process.standardOutput = output
        process.standardError = error

        defer {
            try? writer.close()
            try? stdout.close()
            try? stderr.close()
        }
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            return .failed("Could not prepare Claude CLI input.")
        }
        do {
            try process.run()
        } catch {
            return .failed("Could not launch Claude CLI.")
        }

        var descriptors = [
            pollfd(fd: stdout.fileDescriptor, events: Int16(POLLIN), revents: 0),
            pollfd(fd: stderr.fileDescriptor, events: Int16(POLLIN), revents: 0)
        ]
        var bytes = [UInt8](repeating: 0, count: chunkBytes)
        var control = ClaudeCLIControlProtocol(initializeID: UUID().uuidString, usageID: UUID().uuidString)
        var pendingLine = Data()
        var outcome: ClaudeCLIControlProtocol.Outcome?
        let pollEvents = Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)

        func drain(_ index: Int) -> Int? {
            guard descriptors[index].revents & pollEvents != 0 else { return nil }
            let count = read(descriptors[index].fd, &bytes, index == 0 ? chunkBytes : min(stderrChunkBytes, chunkBytes))
            if count < 0, errno == EINTR { return nil }
            if count <= 0 { descriptors[index].fd = -1 }
            return count
        }

        func handleLine() throws {
            switch control.receive(pendingLine) {
            case .ignore: break
            case .send(let request): try writer.write(contentsOf: request)
            case .finish(let result):
                outcome = result
                try? writer.close()
            }
            pendingLine.removeAll(keepingCapacity: true)
        }

        do {
            try writer.write(contentsOf: control.initializeRequest())
            while outcome == nil, !cancellation.isCancelled, clock.now < deadline {
                let ready = poll(&descriptors, nfds_t(descriptors.count), 50)
                if ready < 0 {
                    if errno == EINTR { continue }
                    break
                }
                _ = drain(1)
                guard let count = drain(0) else { continue }
                if count <= 0 {
                    if count == 0, !pendingLine.isEmpty { try handleLine() }
                    break
                }

                let chunk = bytes[..<count]
                var start = chunk.startIndex
                while start < chunk.endIndex, outcome == nil {
                    let newline = chunk[start...].firstIndex(of: 0x0A)
                    let end = newline ?? chunk.endIndex
                    guard end - start <= maximumLineBytes - pendingLine.count else {
                        outcome = .failed("Claude CLI quota response exceeded the line limit.")
                        break
                    }
                    pendingLine.append(contentsOf: chunk[start..<end])
                    guard let newline else { break }
                    try handleLine()
                    start = newline + 1
                }
            }
        } catch {
            outcome = .failed("Could not exchange quota requests with Claude CLI.")
        }

        let timedOut = clock.now >= deadline
        try? writer.close()
        func waitForExit(until end: ContinuousClock.Instant) {
            while process.isRunning, clock.now < end {
                if poll(&descriptors, nfds_t(descriptors.count), 25) > 0 {
                    _ = drain(0)
                    _ = drain(1)
                }
            }
        }
        let graceEnd = min(deadline, clock.now.advanced(by: .seconds(1)))
        if !cancellation.isCancelled { waitForExit(until: graceEnd) }
        if process.isRunning {
            process.terminate() // SIGTERM before escalating to SIGKILL.
            waitForExit(until: clock.now.advanced(by: .milliseconds(250)))
        }
        if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
        if cancellation.isCancelled { return .failed("Claude CLI probe cancelled.") }
        return outcome ?? .failed(timedOut ? "Claude CLI probe timed out." : "Claude CLI probe ended without a quota reply.")
    }
}
