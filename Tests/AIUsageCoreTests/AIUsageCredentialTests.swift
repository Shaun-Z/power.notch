//
//  AIUsageCredentialTests.swift
//
//  TASK-005: Claude Code on macOS keeps its OAuth blob in the login Keychain
//  (service "Claude Code-credentials") as JSON:
//    {"claudeAiOauth": {"accessToken", "expiresAt" (ms epoch), "subscriptionType", "rateLimitTier", …}}
//
//  Only the PURE parsing/expiry logic is tested here. No test calls `SecItem*`, reads the real user
//  Keychain, touches ~/.claude, or performs any network I/O — those paths are manual-verification only.
//

import Foundation
import Testing
@testable import AIUsageCore

struct AIUsageCredentialTests {
    private func payload(_ json: String) -> Data { Data(json.utf8) }

    // Fixed, DST-free reference instant: 2026-12-19T22:40:00Z.
    private let expiryMs: Double = 1_798_000_000_000
    private var expiryDate: Date { Date(timeIntervalSince1970: expiryMs / 1000) }

    // MARK: - Happy path

    @Test func parsesValidClaudeKeychainPayload() throws {
        let json = """
        {"claudeAiOauth":{"accessToken":"sk-ant-oat01-VALID","refreshToken":"sk-ant-ort01-SECRET",
        "expiresAt":\(Int(expiryMs)),"scopes":["user:inference","user:profile"],
        "subscriptionType":"max","rateLimitTier":"default_claude_max_20x"}}
        """
        let credential = try #require(AIUsageCredential.parseClaudeCodeOAuth(payload(json), source: "keychain-oauth"))

        #expect(credential.token == "sk-ant-oat01-VALID")
        #expect(credential.source == "keychain-oauth")
        #expect(credential.plan == "Max")
        let expiresAt = try #require(credential.expiresAt)
        #expect(abs(expiresAt.timeIntervalSince(expiryDate)) < 0.001, "expiresAt must be ms/1000")

        #expect(credential.isExpired(at: expiryDate.addingTimeInterval(-1)) == false)
        #expect(credential.isExpired(at: expiryDate), "expiry is inclusive: at expiresAt the token is dead")
        #expect(credential.isExpired(at: expiryDate.addingTimeInterval(60)))
    }

    @Test func defaultSourceIsClaudeOAuth() throws {
        let json = #"{"claudeAiOauth":{"accessToken":"tok"}}"#
        let credential = try #require(AIUsageCredential.parseClaudeCodeOAuth(payload(json)))
        #expect(credential.source == "claude-oauth")
        #expect(credential.expiresAt == nil)
        #expect(credential.isExpired(at: Date()) == false, "an unknown expiry must not read as expired")
    }

    @Test func unknownExtraKeysAreIgnored() throws {
        let json = """
        {"claudeAiOauth":{"accessToken":"tok","expiresAt":\(Int(expiryMs)),"futureField":{"nested":true},
        "scopes":[]},"topLevelNoise":[1,2,3]}
        """
        let credential = try #require(AIUsageCredential.parseClaudeCodeOAuth(payload(json)))
        #expect(credential.token == "tok")
        #expect(credential.expiresAt != nil)
    }

    // MARK: - Missing / empty token

    @Test func missingTokenYieldsNoCredential() {
        let json = #"{"claudeAiOauth":{"expiresAt":1798000000000,"subscriptionType":"max"}}"#
        #expect(AIUsageCredential.parseClaudeCodeOAuth(payload(json)) == nil)
    }

    @Test func emptyOrWhitespaceTokenYieldsNoCredential() {
        for token in ["", "   ", "\n\t"] {
            let json = "{\"claudeAiOauth\":{\"accessToken\":\"\(token)\"}}"
            #expect(AIUsageCredential.parseClaudeCodeOAuth(payload(json)) == nil, "token \(token.debugDescription) was accepted")
        }
    }

    @Test func nonStringTokenYieldsNoCredential() {
        let json = #"{"claudeAiOauth":{"accessToken":12345}}"#
        #expect(AIUsageCredential.parseClaudeCodeOAuth(payload(json)) == nil)
    }

    // MARK: - Expiry encoding

    @Test func missingExpiryIsNotExpiredButPresentExpiryIsExact() throws {
        let noExpiry = try #require(AIUsageCredential.parseClaudeCodeOAuth(payload(#"{"claudeAiOauth":{"accessToken":"t"}}"#)))
        #expect(noExpiry.expiresAt == nil)

        let withExpiry = try #require(AIUsageCredential.parseClaudeCodeOAuth(payload("{\"claudeAiOauth\":{\"accessToken\":\"t\",\"expiresAt\":\(Int(expiryMs))}}")
        ))
        #expect(withExpiry.expiresAt?.timeIntervalSince1970 == expiryMs / 1000)
    }

    @Test func expiredCredentialIsReportedExpired() throws {
        let credential = try #require(AIUsageCredential.parseClaudeCodeOAuth(payload("{\"claudeAiOauth\":{\"accessToken\":\"t\",\"expiresAt\":\(Int(expiryMs))}}")
        ))
        #expect(credential.isExpired(at: expiryDate.addingTimeInterval(120)))
        #expect(credential.isExpired(at: Date(timeIntervalSince1970: 4_000_000_000)))
    }

    @Test func nonNumericExpiryIsRejectedAsMalformed() {
        // A string / boolean / null expiry is a payload shape this app does not understand.
        for expiry in ["\"1798000000000\"", "true"] {
            let json = "{\"claudeAiOauth\":{\"accessToken\":\"t\",\"expiresAt\":\(expiry)}}"
            #expect(AIUsageCredential.parseClaudeCodeOAuth(payload(json)) == nil,
                    "expiresAt=\(expiry) must not be silently treated as usable")
        }
        // null is treated as "no expiry information".
        let json = #"{"claudeAiOauth":{"accessToken":"t","expiresAt":null}}"#
        #expect(AIUsageCredential.parseClaudeCodeOAuth(payload(json))?.expiresAt == nil)
    }

    // MARK: - Plan / tier normalization

    @Test func planComesFromSubscriptionTypeThenRateLimitTier() throws {
        func plan(_ oauth: String) -> String? {
            AIUsageCredential.parseClaudeCodeOAuth(payload("{\"claudeAiOauth\":{\"accessToken\":\"t\",\(oauth)}}"))?.plan
        }
        #expect(plan(#""subscriptionType":"max""#) == "Max")
        #expect(plan(#""subscriptionType":"pro""#) == "Pro")
        #expect(plan(#""subscriptionType":"team""#) == "Team")
        // `String.capitalized` lower-cases the tail of every word, so "max 20x" renders "Max 20X".
        #expect(plan(#""subscriptionType":"max 20x""#) == "Max 20X")
        // rateLimitTier is only a fallback for the display label.
        #expect(plan(#""rateLimitTier":"max 20x""#) == "Max 20X")
        #expect(plan(#""subscriptionType":"pro","rateLimitTier":"max 20x""#) == "Pro",
                "subscriptionType wins over rateLimitTier")
        #expect(plan("") == nil)
        // A snake_case tier must not throw or lose information: underscores are word boundaries.
        let tier = try #require(plan(#""rateLimitTier":"default_claude_max_20x""#))
        #expect(tier.lowercased() == "default_claude_max_20x")
        #expect(tier == "Default_Claude_Max_20X")
    }

    // MARK: - Malformed input

    @Test func malformedJSONYieldsNoCredential() {
        let inputs = [
            "",
            "{not json",
            "[]",
            "null",
            "[{\"claudeAiOauth\":{\"accessToken\":\"t\"}}]",
            "{\"claudeAiOauth\":42}",
            "{\"claudeAiOauth\":\"token\"}",
            "{\"other\":{\"accessToken\":\"t\"}}"
        ]
        for input in inputs {
            #expect(AIUsageCredential.parseClaudeCodeOAuth(payload(input)) == nil, "input \(input.debugDescription) was accepted")
        }
    }

    // MARK: - OpenCode shape

    @Test func openCodeAnthropicShapeIsNotMistakenForClaudeCodeOAuth() {
        // OpenCode's ~/.local/share/opencode/auth.json has no expiry and no claudeAiOauth wrapper.
        // The Claude-Code parser must decline it (AIUsageManager resolves it separately), never
        // fabricate an expiry or a plan tier.
        let openCode = """
        {"anthropic":{"type":"oauth","access":"sk-ant-oat01-OPENCODE","refresh":"sk-ant-ort01-x",
        "expires":1798000000000}}
        """
        #expect(AIUsageCredential.parseClaudeCodeOAuth(payload(openCode)) == nil)

        let openCodeSnakeCase = #"{"anthropic":{"access_token":"sk-ant-oat01-OPENCODE"}}"#
        #expect(AIUsageCredential.parseClaudeCodeOAuth(payload(openCodeSnakeCase)) == nil)
    }

    // MARK: - In-memory cache (silent background reads, ADR-009: never refresh, never persist)

    @Test func cacheTreatsCredentialsWithinSixtySecondsOfExpiryAsExpired() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let cache = AIUsageCredentialCache()

        let expiringSoon = AIUsageCredential(
            token: "t", source: "keychain-oauth", plan: "Max",
            expiresAt: base.addingTimeInterval(59)
        )
        cache.store(expiringSoon, at: base)
        #expect(cache.credential(at: base) == nil, "a token 59 s from expiry must not be handed out")

        // The 60 s guard is the discriminator: the *same* credential is still usable earlier on.
        cache.store(expiringSoon, at: base)
        #expect(cache.credential(at: base.addingTimeInterval(-5))?.token == "t",
                "64 s of remaining life must still be handed out")

        let comfortable = AIUsageCredential(
            token: "t2", source: "keychain-oauth", plan: nil,
            expiresAt: base.addingTimeInterval(61)
        )
        let fresh = AIUsageCredentialCache()
        fresh.store(comfortable, at: base)
        #expect(fresh.credential(at: base)?.token == "t2")
        // Boundary: exactly 60 s left is already treated as expired (< 60 s rule, rounded up by 1 s).
        let boundaryCredential = AIUsageCredential(
            token: "t3", source: "keychain-oauth", plan: nil,
            expiresAt: base.addingTimeInterval(60)
        )
        let boundaryCache = AIUsageCredentialCache()
        boundaryCache.store(boundaryCredential, at: base)
        #expect(boundaryCache.credential(at: base) == nil)
    }

    @Test func cacheWithoutExpiryFallsBackToAFiveMinuteWindow() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let cache = AIUsageCredentialCache()
        let credential = AIUsageCredential(token: "manual", source: "admin-api", plan: nil, expiresAt: nil)
        cache.store(credential, at: base)

        #expect(cache.credential(at: base.addingTimeInterval(239))?.token == "manual")
        #expect(cache.credential(at: base.addingTimeInterval(300)) == nil,
                "a credential with no expiry must not be cached forever")
    }

    @Test func invalidateDropsTheCachedCredential() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let cache = AIUsageCredentialCache()
        cache.store(
            AIUsageCredential(token: "t", source: "keychain-oauth", plan: nil,
                             expiresAt: base.addingTimeInterval(3_600)),
            at: base
        )
        #expect(cache.credential(at: base)?.token == "t")
        cache.invalidate()
        #expect(cache.credential(at: base) == nil)
    }

    // MARK: - Expiry diagnostics for the actionable error (review change: invalidate(preservingExpiry:))

    @Test func expiryEvictionRetainsTheExpiredMarkerForTheActionableError() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let cache = AIUsageCredentialCache()
        cache.store(
            AIUsageCredential(token: "t", source: "keychain-oauth", plan: nil,
                             expiresAt: base.addingTimeInterval(120)),
            at: base
        )
        #expect(cache.credential(at: base)?.token == "t")
        // Past expiry the credential is no longer handed out...
        #expect(cache.credential(at: base.addingTimeInterval(200)) == nil)
        // ...but the cache still remembers that this login expired, so the UI can tell the user to run
        // `claude` instead of silently showing "no credentials".
        #expect(cache.hasExpiredCredential(at: base.addingTimeInterval(200)))
    }

    @Test func invalidateByDefaultClearsTheExpiredMarker() {
        // The 401/403 path: the token is rejected for reasons other than expiry, so the "expired" hint
        // must not linger.
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let cache = AIUsageCredentialCache()
        cache.store(
            AIUsageCredential(token: "t", source: "keychain-oauth", plan: nil,
                             expiresAt: base.addingTimeInterval(120)),
            at: base
        )
        cache.invalidate()
        #expect(cache.credential(at: base) == nil)
        #expect(cache.hasExpiredCredential(at: base.addingTimeInterval(200)) == false)
    }

    @Test func invalidatePreservingExpiryKeepsTheExpiredMarker() {
        // The expired-fetch path: drop the unusable token but keep the fact that it expired.
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let cache = AIUsageCredentialCache()
        cache.store(
            AIUsageCredential(token: "t", source: "keychain-oauth", plan: nil,
                             expiresAt: base.addingTimeInterval(120)),
            at: base
        )
        cache.invalidate(preservingExpiry: true)
        #expect(cache.credential(at: base) == nil, "an invalidated credential must never be handed out again")
        #expect(cache.hasExpiredCredential(at: base.addingTimeInterval(200)))
    }

    @Test func unexpiredCredentialIsNeverReportedAsExpired() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let cache = AIUsageCredentialCache()
        cache.store(
            AIUsageCredential(token: "t", source: "keychain-oauth", plan: nil,
                             expiresAt: base.addingTimeInterval(3_600)),
            at: base
        )
        #expect(cache.hasExpiredCredential(at: base) == false)
        #expect(cache.hasExpiredCredential(at: base.addingTimeInterval(3_000)) == false)

        // A credential with no expiry (manual/admin key) is never "expired".
        let manual = AIUsageCredentialCache()
        manual.store(AIUsageCredential(token: "m", source: "admin-api", plan: "Admin", expiresAt: nil), at: base)
        #expect(manual.hasExpiredCredential(at: base.addingTimeInterval(10_000)) == false)
    }

    @Test func expiredCacheEntryIsEvictedOnRead() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let cache = AIUsageCredentialCache()
        cache.store(
            AIUsageCredential(token: "t", source: "keychain-oauth", plan: nil,
                             expiresAt: base.addingTimeInterval(3_600)),
            at: base
        )
        #expect(cache.credential(at: base.addingTimeInterval(100))?.token == "t")
        // Inside the 60 s guard (3 541 s > 3 540 s of allowed age).
        #expect(cache.credential(at: base.addingTimeInterval(3_541)) == nil)
        // Once evicted, an earlier `now` must not resurrect the stale token.
        #expect(cache.credential(at: base.addingTimeInterval(100)) == nil)
    }
}
