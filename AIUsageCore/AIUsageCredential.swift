import Foundation

struct AIUsageCredential: Sendable, Equatable {
    let token: String
    let source: String
    let plan: String?
    let expiresAt: Date?

    var isExpired: Bool { isExpired(at: Date()) }
    func isExpired(at now: Date) -> Bool {
        expiresAt.map { $0 <= now } ?? false
    }
}

extension AIUsageCredential {
    /// Claude Code stores expiry as milliseconds since the Unix epoch. Never consumes refreshToken.
    static func parseClaudeCodeOAuth(_ data: Data, source: String = "claude-oauth") -> AIUsageCredential? {
        struct OAuth: Decodable {
            let accessToken: String
            let subscriptionType: String?
            let rateLimitTier: String?
            let expiresAt: Double?
        }
        struct Envelope: Decodable { let claudeAiOauth: OAuth }
        guard let oauth = try? JSONDecoder().decode(Envelope.self, from: data).claudeAiOauth,
              !oauth.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              oauth.expiresAt?.isFinite != false else { return nil }
        let expiry = oauth.expiresAt.map { Date(timeIntervalSince1970: $0 / 1000) }
        let tier = oauth.subscriptionType ?? oauth.rateLimitTier
        return AIUsageCredential(token: oauth.accessToken, source: source, plan: tier?.capitalized, expiresAt: expiry)
    }
}

/// Contains only credentials explicitly read in this process; no persistent token copy.
final class AIUsageCredentialCache: @unchecked Sendable {
    private let lock = NSLock()
    private var value: AIUsageCredential?
    private var cachedAt: Date?
    private var lastExpiry: Date?

    func credential(at now: Date = Date()) -> AIUsageCredential? {
        lock.lock()
        defer { lock.unlock() }
        guard let value, let cachedAt,
              now < (value.expiresAt ?? cachedAt.addingTimeInterval(300)).addingTimeInterval(-60)
        else { self.value = nil; self.cachedAt = nil; return nil }
        return value
    }

    func store(_ credential: AIUsageCredential, at now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        value = credential
        cachedAt = now
        lastExpiry = credential.expiresAt
    }

    func hasExpiredCredential(at now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return lastExpiry.map { $0 <= now } ?? false
    }

    func invalidate(preservingExpiry: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        value = nil
        cachedAt = nil
        if !preservingExpiry { lastExpiry = nil }
    }
}
