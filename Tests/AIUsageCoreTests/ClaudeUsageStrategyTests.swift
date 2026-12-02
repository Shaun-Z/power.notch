import Foundation
import Testing
@testable import AIUsageCore

// TASK-024 — Claude 3-tier usage strategy: L1 `~/.claude.json` cache, L2 `claude` CLI control protocol,
// L3 OAuth HTTP with a `429` cooldown.
//
// Written against the API Anchor confirmed pre-handoff, so installing this file should need no adapter work:
//   ClaudeAccountProfile.parse(_:)                  profile + planLabel(...)
//   ClaudeParsedUsage{ Window(id,label,usedPercent,resetAt), Balance(currency,remaining,usedThisPeriod,limit) }
//   ClaudeUsagePayloadParser.parse(_:)              the ONE bucket parser, used by all three envelopes
//   ClaudeCachedUsagePolicy{CachedUsage(fetchedAt,usage), parse, freshUsage, isFresh}
//   ClaudeCLIControlProtocol{Outcome, Action(.ignore/.send/.finish), initializeRequest, receive, binaryCandidates}
//   ClaudeRateLimitCooldown{retryAfter, canRequest(now:), recordRateLimit(retryAfterHeader:now:), retryDelay(_:now:)}
//
// MARK: - helpers

private func json(_ raw: String) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] ?? [:]
}

private func window(_ usage: ClaudeParsedUsage?, _ id: String) -> ClaudeParsedUsage.Window? {
    usage?.windows.first { $0.id == id }
}

private func percent(_ usage: ClaudeParsedUsage?, _ id: String) -> Double? { window(usage, id)?.usedPercent }

private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func utcCalendar() -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    return calendar
}

// MARK: - 1. ClaudeAccountProfile

struct ClaudeAccountProfileTests {
    private func document(
        organizationType: String? = nil, organizationTier: String? = nil, userTier: String? = nil,
        subscription: String? = nil, email: String? = nil, display: String? = nil, uuid: String? = "acct-1"
    ) -> [String: Any] {
        var account: [String: Any] = [:]
        if let organizationType { account["organizationType"] = organizationType }
        if let organizationTier { account["organizationRateLimitTier"] = organizationTier }
        if let userTier { account["userRateLimitTier"] = userTier }
        if let subscription { account["subscription_type"] = subscription }
        if let email { account["emailAddress"] = email }
        if let display { account["displayName"] = display }
        if let uuid { account["accountUuid"] = uuid }
        return ["oauthAccount": account]
    }

    @Test func maxWithTwentyXTierPrettifies() throws {
        let profile = try #require(ClaudeAccountProfile.parse(
            document(organizationType: "claude_max", organizationTier: "default_claude_max_20x")
        ))
        #expect(profile.planLabel() == "Claude Max 20x", "planLabel is \(profile.planLabel())")
    }

    @Test func proPlanPrettifies() throws {
        let profile = try #require(ClaudeAccountProfile.parse(document(organizationType: "claude_pro")))
        #expect(profile.planLabel() == "Claude Pro", "planLabel is \(profile.planLabel())")
    }

    @Test func maxWithoutAMultiplierTierIsJustMax() throws {
        let plain = try #require(ClaudeAccountProfile.parse(document(organizationType: "claude_max")))
        #expect(plain.planLabel() == "Claude Max", "planLabel is \(plain.planLabel())")
    }

    /// The `_(\d+x)$` suffix is generalised (Anchor's ruling): 5x is a real Anthropic plan and must be labelled,
    /// not silently collapsed to "Claude Max" the way a 20x-only special case would have done.
    @Test func everyMultiplierTierIsLabelled() throws {
        let cases: [(String, String)] = [
            ("default_claude_max_5x", "Claude Max 5x"),
            ("default_claude_max_20x", "Claude Max 20x"),
            ("default_claude_max_50x", "Claude Max 50x"),
        ]
        for (tier, expected) in cases {
            let profile = try #require(ClaudeAccountProfile.parse(
                document(organizationType: "claude_max", organizationTier: tier)
            ), "no profile for \(tier)")
            #expect(profile.planLabel() == expected,
                    "\(tier) became \(profile.planLabel() ?? "nil"), expected \(expected)")
        }
        // The suffix must also work when it arrives through the user tier rather than the organization tier.
        let userTier = try #require(ClaudeAccountProfile.parse(
            document(organizationType: "claude_max", userTier: "default_claude_max_5x")
        ))
        #expect(userTier.planLabel() == "Claude Max 5x",
                "a user-tier multiplier was ignored: \(userTier.planLabel() ?? "nil")")
    }

    @Test func subscriptionTypeFallbacksPrettify() {
        let cases: [(String, String)] = [
            ("pro", "Claude Pro"),
            ("max", "Claude Max"),
            ("team", "Claude Team"),
            ("enterprise", "Claude Enterprise"),
        ]
        for (raw, expected) in cases {
            let profile = ClaudeAccountProfile.parse(document(subscription: raw))
            #expect(profile?.planLabel() == expected,
                    "subscriptionType \(raw) became \(profile?.planLabel() ?? "nil"), expected \(expected)")
        }
    }

    @Test func thePlanLabelIsAvailableAsAPureFunction() {
        // The app can prettify a plan without building a whole profile (e.g. for a cached snapshot).
        let label = ClaudeAccountProfile.planLabel(
            organizationType: "claude_max", rateLimitTiers: ["default_claude_max_20x"], subscriptionType: nil
        )
        #expect(label == "Claude Max 20x", "pure planLabel gave \(label)")
    }

    @Test func accountLabelIsTheTrimmedEmailFallingBackToDisplayName() throws {
        let withEmail = try #require(ClaudeAccountProfile.parse(
            document(email: "  someone@example.com  ", display: "Someone")
        ))
        #expect(withEmail.accountLabel == "someone@example.com", "label is \(String(describing: withEmail.accountLabel))")

        let blankEmail = try #require(ClaudeAccountProfile.parse(document(email: "   ", display: "Someone")))
        #expect(blankEmail.accountLabel == "Someone",
                "a blank email must fall through to displayName, got \(String(describing: blankEmail.accountLabel))")

        let neither = try #require(ClaudeAccountProfile.parse(document(email: nil, display: nil)))
        #expect(neither.accountLabel == nil, "no label expected, got \(String(describing: neither.accountLabel))")
    }

    @Test func theRawFieldsArePreservedForTheCacheOwnershipCheck() throws {
        let profile = try #require(ClaudeAccountProfile.parse(
            document(organizationType: "claude_pro", organizationTier: "tier-a", userTier: "tier-b",
                     email: "a@b.c", display: "AB", uuid: "acct-42")
        ))
        #expect(profile.accountUuid == "acct-42")
        #expect(profile.emailAddress == "a@b.c")
        #expect(profile.displayName == "AB")
        #expect(profile.organizationType == "claude_pro")
        #expect(profile.organizationRateLimitTier == "tier-a")
        #expect(profile.userRateLimitTier == "tier-b")
    }

    @Test func aMissingOAuthAccountYieldsNoProfile() {
        #expect(ClaudeAccountProfile.parse([:]) == nil, "a document without oauthAccount produced a profile")
        #expect(ClaudeAccountProfile.parse(["oauthAccount": "nope"]) == nil,
                "a non-dictionary oauthAccount produced a profile")
        // An EMPTY oauthAccount does parse - it is simply a profile with nothing in it. Pinned as the observed
        // contract: the app must render nothing for it rather than a blank plan label.
        let empty = ClaudeAccountProfile.parse(["oauthAccount": [String: Any]()])
        #expect(empty?.accountLabel == nil, "an empty oauthAccount produced an account label")
        #expect(empty?.planLabel() == nil, "an empty oauthAccount produced an empty plan label")
    }

    @Test func theCredentialParserPlanOutputIsUnchanged() throws {
        // Regression: TASK-024 must not rewrite the existing "Max"/"Pro"/"Team" strings AIUsageCredentialTests pin.
        let payload = """
        {"claudeAiOauth": {"accessToken": "token-abc", "subscriptionType": "max", "expiresAt": 1900000000000}}
        """
        let credential = try #require(AIUsageCredential.parseClaudeCodeOAuth(Data(payload.utf8)))
        #expect(credential.plan == "Max", "plan is \(credential.plan)")
    }
}

// MARK: - 2. ClaudeUsagePayloadParser (one parser, three envelopes)

struct ClaudeUsagePayloadParserTests {
    private let standard = """
    {"five_hour": {"utilization": 12.5, "resets_at": "2027-01-01T00:00:00Z"},
     "seven_day": {"utilization": 40},
     "seven_day_sonnet": {"utilization": 7},
     "seven_day_opus": {"utilization": 3},
     "seven_day_oauth_apps": {"utilization": 1}}
    """

    @Test func theFiveStandardBucketsKeepTheirIdentifiersAndLabels() throws {
        let usage = ClaudeUsagePayloadParser.parse(json(standard))
        let expected: [(String, String)] = [
            ("claude_five_hour", "5-Hour Session"),
            ("claude_seven_day", "Weekly All Models"),
            ("claude_seven_day_sonnet", "Weekly Sonnet"),
            ("claude_seven_day_opus", "Weekly Opus"),
            ("claude_seven_day_oauth_apps", "Weekly OAuth Apps"),
        ]
        for (id, label) in expected {
            let found = try #require(window(usage, id), "missing window \(id); got \(usage.windows.map(\.id))")
            #expect(found.label == label, "\(id) label is \(found.label), expected \(label)")
        }
        #expect(usage.windows.count == 5, "expected 5 windows, got \(usage.windows.map(\.id))")
        #expect(usage.hasUsage, "a payload with five windows reports hasUsage == false")
    }

    @Test func utilizationPreciseWinsOverUtilization() throws {
        let usage = ClaudeUsagePayloadParser.parse(json("""
        {"five_hour": {"utilization": 10, "utilization_precise": 42.25}}
        """))
        #expect(percent(usage, "claude_five_hour") == 42.25,
                "precise value not preferred: \(String(describing: percent(usage, "claude_five_hour")))")
    }

    /// The single most dangerous "helpful" change: rescaling anything <= 1.0 by 100.
    @Test func subOnePercentValuesAreNotRescaled() throws {
        let usage = ClaudeUsagePayloadParser.parse(json("""
        {"five_hour": {"utilization": 0.5}, "seven_day": {"utilization": 1.0},
         "seven_day_sonnet": {"utilization": 0}}
        """))
        #expect(percent(usage, "claude_five_hour") == 0.5, "0.5 became \(String(describing: percent(usage, "claude_five_hour")))")
        #expect(percent(usage, "claude_seven_day") == 1.0, "1.0 became \(String(describing: percent(usage, "claude_seven_day")))")
        #expect(percent(usage, "claude_seven_day_sonnet") == 0, "0 must survive as 0")
    }

    @Test func percentagesAreClampedToZeroThroughOneHundred() throws {
        let usage = ClaudeUsagePayloadParser.parse(json("""
        {"five_hour": {"utilization": -3}, "seven_day": {"utilization": 150}}
        """))
        #expect(percent(usage, "claude_five_hour") == 0, "-3 did not clamp to 0")
        #expect(percent(usage, "claude_seven_day") == 100, "150 did not clamp to 100")
    }

    @Test func nonFinitePercentagesAreRejectedRatherThanClamped() {
        // Clamping inf to 100 would render a false "exhausted" ring, so a missing value must stay missing.
        let payload: [String: Any] = [
            "five_hour": ["utilization": Double.infinity],
            "seven_day": ["utilization": Double.nan],
            "seven_day_opus": ["utilization": -Double.infinity],
        ]
        let usage = ClaudeUsagePayloadParser.parse(payload)
        #expect(window(usage, "claude_five_hour") == nil, "an infinite percentage produced a window")
        #expect(window(usage, "claude_seven_day") == nil, "a NaN percentage produced a window")
        #expect(window(usage, "claude_seven_day_opus") == nil, "a negative-infinite percentage produced a window")
    }

    /// Live `resets_at` carries SIX fractional digits with a `+00:00` offset. A formatter configured only for
    /// `.withInternetDateTime` fails on that shape, every reset would silently be nil, and the cache policy would
    /// never see a crossed reset - serving stale numbers as fresh.
    @Test func sixDigitFractionalResetTimesAreParsed() throws {
        let usage = ClaudeUsagePayloadParser.parse(json("""
        {"five_hour": {"utilization": 9, "utilization_precise": 8.3,
                       "resets_at": "2026-12-05T12:59:59.824365+00:00"}}
        """))
        let reset = try #require(window(usage, "claude_five_hour")?.resetAt,
                                 "a 6-digit fractional timestamp was not parsed")
        let components = utcCalendar().dateComponents([.year, .month, .day, .hour, .minute], from: reset)
        #expect(components.year == 2026 && components.month == 12 && components.day == 5
                && components.hour == 12 && components.minute == 59, "parsed the wrong instant: \(reset)")
    }

    @Test func anUnparseableResetTimeIsNilRatherThanACrash() throws {
        let usage = ClaudeUsagePayloadParser.parse(json("""
        {"five_hour": {"utilization": 9, "resets_at": "not a date"}}
        """))
        let found = try #require(window(usage, "claude_five_hour"), "the bucket itself should survive")
        #expect(found.resetAt == nil, "an unparseable resets_at produced \(String(describing: found.resetAt))")
    }

    @Test func limitsFallbackAppliesOnlyWhenTopLevelBucketsAreMissing() throws {
        let fallback = ClaudeUsagePayloadParser.parse(json("""
        {"limits": [{"kind": "session", "percent": 30, "percent_precise": 33.5},
                    {"kind": "weekly_all", "percent": 80}]}
        """))
        #expect(percent(fallback, "claude_five_hour") == 33.5, "session limit / precise preference not honoured")
        #expect(percent(fallback, "claude_seven_day") == 80, "weekly_all limit not mapped")

        let both = ClaudeUsagePayloadParser.parse(json("""
        {"five_hour": {"utilization": 12.5}, "limits": [{"kind": "session", "percent": 99}]}
        """))
        #expect(percent(both, "claude_five_hour") == 12.5, "limits[] overrode the top-level bucket")
        #expect(both.windows.count == 1, "duplicate windows emitted: \(both.windows.map(\.id))")
    }

    @Test func weeklyScopedLimitsUseTheScopeDisplayName() throws {
        let usage = ClaudeUsagePayloadParser.parse(json("""
        {"limits": [{"kind": "weekly_scoped", "percent": 55, "scope": {"model": {"display_name": "Opus 4"}}},
                    {"kind": "weekly_scoped", "percent": 12, "scope": {"surface": {"display_name": "Cowork"}}}]}
        """))
        let labels = usage.windows.map(\.label)
        #expect(labels.contains("Weekly Opus 4"), "model-scoped limit missing: \(labels)")
        #expect(labels.contains("Weekly Cowork"), "surface-scoped limit missing: \(labels)")
        for candidate in usage.windows where candidate.label.hasPrefix("Weekly ") {
            #expect(candidate.id.hasPrefix("claude_scoped_"), "scoped window id is \(candidate.id)")
        }
    }

    /// `scope`/`model`/`surface` may be null on a live `weekly_scoped` limit.
    @Test func aScopedLimitWithNullScopeIsNotEmittedAsNil() throws {
        let usage = ClaudeUsagePayloadParser.parse(json("""
        {"limits": [{"kind": "weekly_scoped", "percent": 40, "scope": null},
                    {"kind": "weekly_scoped", "percent": 41, "scope": {"model": null, "surface": null}}]}
        """))
        #expect(!usage.windows.contains { $0.label.lowercased().contains("nil") },
                "a nil scope leaked into a label: \(usage.windows.map(\.label))")
        #expect(!usage.windows.contains { $0.label == "Weekly " }, "an empty display name produced a bare label")
    }

    @Test func modelScopedEntriesBecomeStandaloneWindows() throws {
        let usage = ClaudeUsagePayloadParser.parse(json("""
        {"model_scoped": [{"display_name": "Sonnet 4.5", "utilization": 61.5,
                           "resets_at": "2027-01-01T00:00:00Z"}]}
        """))
        let scoped = try #require(usage.windows.first { $0.label == "Weekly Sonnet 4.5" },
                                  "scoped window missing: \(usage.windows.map(\.label))")
        #expect(scoped.id.hasPrefix("claude_scoped_"), "id is \(scoped.id)")
        #expect(scoped.usedPercent == 61.5, "usedPercent is \(scoped.usedPercent)")
        #expect(scoped.resetAt != nil, "resets_at was dropped")
    }

    @Test func aModelScopedEntryWithNullUtilizationEmitsNoWindow() throws {
        let usage = ClaudeUsagePayloadParser.parse(json("""
        {"model_scoped": [{"display_name": "Opus 5", "utilization": null, "resets_at": null}]}
        """))
        #expect(window(usage, "claude_seven_day") == nil, "the null scoped entry became a standard window")
        for candidate in usage.windows {
            #expect(candidate.usedPercent.isFinite, "a null utilization produced a non-finite percent")
        }
    }

    @Test func scopedWindowsDeduplicateCaseInsensitively() throws {
        let usage = ClaudeUsagePayloadParser.parse(json("""
        {"seven_day_sonnet": {"utilization": 7},
         "model_scoped": [{"display_name": "sonnet", "utilization": 44}],
         "limits": [{"kind": "weekly_scoped", "percent": 44, "scope": {"model": {"display_name": "SONNET"}}}]}
        """))
        let sonnetWindows = usage.windows.filter { $0.label.lowercased().contains("sonnet") }
        #expect(sonnetWindows.count == 1,
                "a scoped entry duplicated the standard Sonnet window: \(usage.windows.map(\.label))")
        #expect(percent(usage, "claude_seven_day_sonnet") == 7, "the standard window lost to the scoped duplicate")
    }

    @Test func scopedIdentifiersAreStableAcrossFormattingNoise() throws {
        let first = ClaudeUsagePayloadParser.parse(json("""
        {"model_scoped": [{"display_name": "Opus 4.5", "utilization": 10}]}
        """))
        let second = ClaudeUsagePayloadParser.parse(json("""
        {"model_scoped": [{"display_name": "opus 4.5", "utilization": 10}]}
        """))
        let firstID = try #require(first.windows.first?.id)
        let secondID = try #require(second.windows.first?.id)
        #expect(firstID == secondID, "identity is not stable across case: \(firstID) vs \(secondID)")
        #expect(!firstID.contains(" "), "slug contains whitespace: \(firstID)")
        #expect(firstID.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" },
                "slug has characters that are unsafe for an identifier: \(firstID)")
    }

    /// Live shape: spend carries nested `used`/`limit` money objects, each with its own `amount_minor`/`exponent`.
    @Test func spendMinorUnitsScaleByTheNestedExponent() throws {
        let usage = ClaudeUsagePayloadParser.parse(json("""
        {"spend": {"enabled": true,
                   "used": {"amount_minor": 1234, "currency": "USD", "exponent": 2},
                   "limit": {"amount_minor": 10000, "currency": "USD", "exponent": 2},
                   "percent": 12.34, "severity": "normal", "balance": null}}
        """))
        let balance = try #require(usage.balance, "no balance for an enabled spend block")
        #expect(abs((balance.usedThisPeriod ?? -1) - 12.34) < 1e-9, "used is \(String(describing: balance.usedThisPeriod)), expected 12.34")
        #expect(abs((balance.limit ?? -1) - 100.00) < 1e-9,
                "limit is \(String(describing: balance.limit)), expected 100.00")
        #expect(balance.currency == "USD", "currency is \(balance.currency)")
    }

    @Test func aZeroExponentIsHonouredRatherThanTreatedAsMissing() throws {
        let usage = ClaudeUsagePayloadParser.parse(json("""
        {"spend": {"enabled": true, "used": {"amount_minor": 1234, "exponent": 0}}}
        """))
        let balance = try #require(usage.balance, "no balance")
        #expect(abs((balance.usedThisPeriod ?? -1) - 1234) < 1e-9, "exponent 0 was ignored: \(String(describing: balance.usedThisPeriod))")
    }

    @Test func aNullSpendBalanceAndCapObjectDoNotBreakParsing() throws {
        let usage = ClaudeUsagePayloadParser.parse(json("""
        {"spend": {"enabled": true,
                   "used": {"amount_minor": 500, "exponent": 2},
                   "cap": {"money": null, "credits": {"amount_minor": 10000, "exponent": 2}},
                   "balance": null, "disabled_reason": ""},
         "five_hour": {"utilization": 9, "utilization_precise": 8.3}}
        """))
        let balance = try #require(usage.balance, "the cap / balance-null shape broke balance parsing")
        #expect(abs((balance.usedThisPeriod ?? -1) - 5.00) < 1e-9, "used is \(String(describing: balance.usedThisPeriod))")
        #expect(percent(usage, "claude_five_hour") == 8.3, "the caps interfered with bucket parsing")
    }

    @Test func extraUsageCreditsScaleByDecimalPlaces() throws {
        let usage = ClaudeUsagePayloadParser.parse(json("""
        {"extra_usage": {"is_enabled": true, "used_credits": 250, "monthly_limit": 1000,
                         "utilization": 25, "currency": "USD", "decimal_places": 2}}
        """))
        let balance = try #require(usage.balance, "no balance for enabled extra_usage")
        #expect(abs((balance.usedThisPeriod ?? -1) - 2.50) < 1e-9, "used credits are \(String(describing: balance.usedThisPeriod)), expected 2.50")
        #expect(abs((balance.limit ?? -1) - 10.00) < 1e-9,
                "monthly limit is \(String(describing: balance.limit)), expected 10.00")
    }

    /// `remaining` is `max(0, limit - used)` when both are present, and nil when either is absent. The clamp
    /// matters: a server that reports `used > limit` must not produce a negative remaining and a "credit left" ring
    /// that reads as nonsense.
    @Test func remainingIsLimitMinusUsedClampedAtZero() throws {
        let normal = ClaudeUsagePayloadParser.parse(json("""
        {"spend": {"enabled": true,
                   "used": {"amount_minor": 1234, "exponent": 2},
                   "limit": {"amount_minor": 10000, "exponent": 2}}}
        """))
        let balance = try #require(normal.balance, "no balance")
        #expect(abs((balance.remaining ?? -1) - 87.66) < 1e-9,
                "remaining is \(String(describing: balance.remaining)), expected 87.66")

        let overspent = ClaudeUsagePayloadParser.parse(json("""
        {"spend": {"enabled": true,
                   "used": {"amount_minor": 2500, "exponent": 2},
                   "limit": {"amount_minor": 1000, "exponent": 2}}}
        """))
        #expect(overspent.balance?.remaining == 0,
                "used > limit produced \(String(describing: overspent.balance?.remaining)), expected a clamp to 0")
    }

    @Test func remainingIsNilWhenTheLimitOrTheUsageIsAbsent() throws {
        let withoutLimit = ClaudeUsagePayloadParser.parse(json("""
        {"spend": {"enabled": true, "used": {"amount_minor": 1234, "exponent": 2}}}
        """))
        #expect(withoutLimit.balance?.remaining == nil, "a missing limit produced a remaining value")
        #expect(withoutLimit.balance?.limit == nil, "a missing limit produced a limit value")

        let withoutUsed = ClaudeUsagePayloadParser.parse(json("""
        {"spend": {"enabled": true, "limit": {"amount_minor": 10000, "exponent": 2}}}
        """))
        #expect(withoutUsed.balance?.remaining == nil, "a missing used amount produced a remaining value")

        let creditsWithoutLimit = ClaudeUsagePayloadParser.parse(json("""
        {"extra_usage": {"is_enabled": true, "used_credits": 250, "decimal_places": 2}}
        """))
        #expect(creditsWithoutLimit.balance?.remaining == nil,
                "extra_usage without a monthly_limit produced a remaining value")
    }

    @Test func disabledOrAbsentMoneyProducesNoBalanceAtAll() {
        let payloads: [String] = [
            #"{"spend": {"enabled": false, "used": {"amount_minor": 1234, "exponent": 2}}}"#,
            #"{"extra_usage": {"is_enabled": false, "used_credits": 250}}"#,
            #"{"five_hour": {"utilization": 10}}"#,
            "{}",
        ]
        for payload in payloads {
            #expect(ClaudeUsagePayloadParser.parse(json(payload)).balance == nil,
                    "a balance was synthesised from \(payload)")
        }
    }

    /// Invalid components are *dropped*, not propagated: an enabled `extra_usage` with a valid limit and a corrupt
    /// usage legitimately means "limit known, usage unknown", so a balance may still be emitted. What must never
    /// happen is a NaN, an infinity or a negative reaching the model - and `remaining` must stay nil whenever either
    /// side was dropped, because a remainder computed from half the data is a lie.
    @Test func invalidMoneyNeverReachesTheModel() {
        let payloads: [[String: Any]] = [
            ["spend": ["enabled": true, "used": ["amount_minor": -500, "exponent": 2]]],
            ["spend": ["enabled": true, "used": ["amount_minor": Double.infinity, "exponent": 2]]],
            ["spend": ["enabled": true, "used": ["amount_minor": Double.nan, "exponent": 2]]],
            ["extra_usage": ["is_enabled": true, "used_credits": -1, "monthly_limit": 1000]],
            ["extra_usage": ["is_enabled": true, "used_credits": 100, "monthly_limit": -5]],
            ["extra_usage": ["is_enabled": true, "used_credits": Double.nan, "monthly_limit": Double.infinity]],
        ]
        for payload in payloads {
            guard let balance = ClaudeUsagePayloadParser.parse(payload).balance else { continue }
            for (name, value) in [("usedThisPeriod", balance.usedThisPeriod), ("limit", balance.limit),
                                  ("remaining", balance.remaining)] {
                guard let value else { continue }
                #expect(value.isFinite, "\(name) is not finite for \(payload): \(value)")
                #expect(value >= 0, "\(name) is negative for \(payload): \(value)")
            }
            if balance.usedThisPeriod == nil || balance.limit == nil {
                #expect(balance.remaining == nil,
                        "remaining was computed from a partially invalid balance for \(payload)")
            }
        }
    }

    @Test func fullyInvalidMoneyYieldsNoBalance() {
        for payload: [String: Any] in [["spend": ["enabled": true, "used": ["amount_minor": -500, "exponent": 2]]],
                                       ["extra_usage": ["is_enabled": true, "used_credits": -1]]] {
            #expect(ClaudeUsagePayloadParser.parse(payload).balance == nil,
                    "a balance was synthesised from unusable money: \(payload)")
        }
    }

    @Test func anEmptyPayloadHasNoUsage() {
        for payload in ["{}", #"{"utilization": {}}"#, #"{"limits": []}"#] {
            let usage = ClaudeUsagePayloadParser.parse(json(payload))
            #expect(usage.windows.isEmpty, "windows from \(payload): \(usage.windows.map(\.id))")
            #expect(!usage.hasUsage, "hasUsage was true for \(payload)")
        }
    }
}

// MARK: - 3. ClaudeCachedUsagePolicy
//
// The landed API is JSON-in: `parse(_ json:)` owns the ownership check (an account-mismatched cache is rejected
// outright), and `freshUsage(_ json:now:bypassCache:maxAge:)` applies the age / clock-skew / crossed-reset rules.

struct ClaudeCachedUsagePolicyTests {
    private func document(
        age: TimeInterval = 10, uuid: String? = "acct-1", currentUuid: String? = "acct-1",
        resetIn: TimeInterval? = 600, buckets: Bool = true
    ) -> [String: Any] {
        var utilization: [String: Any] = [:]
        if buckets {
            if let resetIn {
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withInternetDateTime]
                utilization["five_hour"] = [
                    "utilization": 9,
                    "resets_at": formatter.string(from: now.addingTimeInterval(resetIn)),
                ]
            } else {
                utilization["five_hour"] = ["utilization": 9]
            }
        } else {
            utilization["extra_usage"] = ["is_enabled": true, "used_credits": 250, "monthly_limit": 1000]
        }
        var cache: [String: Any] = [
            "fetchedAtMs": (now.timeIntervalSince1970 - age) * 1000,
            "utilization": utilization,
        ]
        if let uuid { cache["accountUuid"] = uuid }
        var json: [String: Any] = ["cachedUsageUtilization": cache]
        if let currentUuid { json["oauthAccount"] = ["accountUuid": currentUuid] }
        return json
    }

    @Test func aRecentCacheIsFresh() throws {
        let fresh = try #require(
            ClaudeCachedUsagePolicy.freshUsage(document(age: 10), now: now),
            "a 10 s old cache should be fresh"
        )
        #expect(fresh.usage.windows.count == 1, "the cached windows were lost")
        #expect(fresh.fetchedAt.timeIntervalSince1970 > 0, "fetchedAt was not derived from fetchedAtMs")
    }

    @Test func theSixtySecondBoundaryIsInclusive() {
        #expect(ClaudeCachedUsagePolicy.freshUsage(document(age: 60), now: now) != nil,
                "exactly 60 s must still be fresh")
        for age in [61.0, 3_600.0] {
            #expect(ClaudeCachedUsagePolicy.freshUsage(document(age: age), now: now) == nil,
                    "a \(age) s old cache was served")
        }
    }

    /// The tolerance is real in both directions: a small future timestamp is skew, a large one is a broken clock.
    @Test func futureClockSkewIsToleratedUpToSixtySeconds() {
        #expect(ClaudeCachedUsagePolicy.freshUsage(document(age: -30), now: now) != nil,
                "a 30 s future timestamp is within tolerance")
        #expect(ClaudeCachedUsagePolicy.freshUsage(document(age: -120), now: now) == nil,
                "a 2-minute future timestamp must be rejected")
    }

    @Test func bypassCacheAlwaysForcesARefresh() {
        #expect(ClaudeCachedUsagePolicy.freshUsage(document(age: 1), now: now, bypassCache: true) == nil,
                "a user-initiated refresh was served from cache")
    }

    @Test func aWindowThatAlreadyResetIsNotFresh() {
        #expect(ClaudeCachedUsagePolicy.freshUsage(document(resetIn: -1), now: now) == nil,
                "a crossed reset time did not invalidate the cache")
        #expect(ClaudeCachedUsagePolicy.freshUsage(document(resetIn: 60), now: now) != nil,
                "a future reset time invalidated the cache")
    }

    @Test func aCustomMaxAgeIsHonoured() {
        #expect(ClaudeCachedUsagePolicy.freshUsage(document(age: 200), now: now, maxAge: 300) != nil,
                "a custom maxAge of 300 s should accept a 200 s cache")
        #expect(ClaudeCachedUsagePolicy.freshUsage(document(age: 200), now: now, maxAge: 100) == nil,
                "a custom maxAge of 100 s should reject a 200 s cache")
    }

    /// Another account's cache must not be shown, even inside the locked-session fallback.
    @Test func anAccountMismatchIsRejectedOutright() {
        #expect(ClaudeCachedUsagePolicy.parse(document(uuid: "acct-2")) == nil,
                "another account's cache was accepted")
        #expect(ClaudeCachedUsagePolicy.parse(document(uuid: nil)) != nil,
                "a cache without an accountUuid should still parse; ownership needs both sides")
        #expect(ClaudeCachedUsagePolicy.parse(document(uuid: "acct-1", currentUuid: nil)) != nil,
                "a document without oauthAccount should not be treated as a mismatch")
    }

    @Test func aBalanceOnlyCacheIsStillUsable() throws {
        let fresh = try #require(ClaudeCachedUsagePolicy.freshUsage(document(buckets: false), now: now),
                                 "a balance-only payload is legitimately showable")
        #expect(fresh.usage.balance != nil, "the enabled extra_usage balance was dropped")
        #expect(fresh.usage.windows.isEmpty, "an hourly window appeared from a balance-only payload")
    }

    @Test func anEmptyOrInvalidCacheDocumentYieldsNothing() {
        let empty: [String: Any] = ["cachedUsageUtilization": [
            "fetchedAtMs": now.timeIntervalSince1970 * 1000, "utilization": [:],
        ]]
        for json: [String: Any] in [[:], ["cachedUsageUtilization": [:]], ["cachedUsageUtilization": "nope"], empty] {
            #expect(ClaudeCachedUsagePolicy.parse(json) == nil, "parsed a cache from \(json)")
            #expect(ClaudeCachedUsagePolicy.freshUsage(json, now: now) == nil,
                    "served a cache from \(json)")
        }
    }

    @Test func isFreshMatchesFreshUsage() throws {
        let cache = try #require(ClaudeCachedUsagePolicy.parse(document(age: 10)), "no cache")
        #expect(ClaudeCachedUsagePolicy.isFresh(cache, now: now), "isFresh disagreed with a 10 s cache")
        let stale = try #require(ClaudeCachedUsagePolicy.parse(document(age: 120)), "no cache")
        #expect(!ClaudeCachedUsagePolicy.isFresh(stale, now: now), "isFresh accepted a 120 s cache")
    }
}

// MARK: - 4. ClaudeCLIControlProtocol

struct ClaudeCLIControlProtocolTests {
    @Test func initializeRequestMatchesTheLiveWireSchema() throws {
        let request = try ClaudeCLIControlProtocol(initializeID: "pn_init", usageID: "pn_usage").initializeRequest()
        let text = try #require(String(data: request, encoding: .utf8))
        // Line-delimited JSON: exactly one trailing newline terminates the request, and nothing else may wrap.
        #expect(text.hasSuffix("\n"), "the request is not newline-terminated, so the CLI would wait forever: \(text)")
        #expect(!text.dropLast().contains("\n"), "the request wraps across lines: \(text)")
        let object = try #require(try JSONSerialization.jsonObject(with: request) as? [String: Any])
        #expect(object["type"] as? String == "control_request", "envelope is \(object)")
        let inner = try #require(object["request"] as? [String: Any])
        #expect(inner["subtype"] as? String == "initialize", "subtype is \(inner)")
        #expect(object["request_id"] != nil, "request_id missing: \(object)")
    }

    @Test func theInitializeReplyUnlocksTheUsageRequest() throws {
        var protocolUnderTest = ClaudeCLIControlProtocol(initializeID: "pn_init", usageID: "pn_usage")
        guard case let .send(payload) = protocolUnderTest.receive(Data("""
        {"type":"control_response","response":{"subtype":"success","request_id":"pn_init","response":{}}}
        """.utf8)) else {
            Issue.record("the initialize reply did not produce a follow-up request")
            return
        }
        let text = try #require(String(data: payload, encoding: .utf8))
        #expect(text.contains("get_usage"), "the follow-up request is not get_usage: \(text)")
        #expect(text.contains("skip_behaviors"), "skip_behaviors missing: \(text)")
    }

    @Test func aSuccessfulUsageReplyFinishesWithParsedWindows() throws {
        var protocolUnderTest = ClaudeCLIControlProtocol(initializeID: "pn_init", usageID: "pn_usage")
        _ = protocolUnderTest.receive(Data("""
        {"type":"control_response","response":{"subtype":"success","request_id":"pn_init","response":{}}}
        """.utf8))
        guard case let .finish(outcome) = protocolUnderTest.receive(Data("""
        {"type":"control_response","response":{"subtype":"success","request_id":"pn_usage","response":
          {"subscription_type":"max","rate_limits_available":true,"rate_limits":
            {"five_hour":{"utilization":25},"seven_day":{"utilization":50}}}}}
        """.utf8)) else {
            Issue.record("a usage reply did not finish the exchange")
            return
        }
        guard case let .success(usage) = outcome else {
            Issue.record("expected .success, got \(String(describing: outcome))")
            return
        }
        #expect(percent(usage, "claude_five_hour") == 25, "the shared parser was not used for the CLI path")
        #expect(percent(usage, "claude_seven_day") == 50)
        #expect(usage.subscriptionType == "max", "subscription_type was not carried out of L2")
    }

    @Test func unavailableIsDistinctFromFailed() {
        var protocolUnderTest = ClaudeCLIControlProtocol(initializeID: "pn_init", usageID: "pn_usage")
        _ = protocolUnderTest.receive(Data("""
        {"type":"control_response","response":{"subtype":"success","request_id":"pn_init","response":{}}}
        """.utf8))
        guard case let .finish(outcome) = protocolUnderTest.receive(Data("""
        {"type":"control_response","response":{"subtype":"success","request_id":"pn_usage","response":
          {"rate_limits_available":false}}}
        """.utf8)) else {
            Issue.record("no outcome for rate_limits_available=false")
            return
        }
        guard case .unavailable = outcome else {
            Issue.record("expected .unavailable, got \(String(describing: outcome))")
            return
        }
    }

    @Test func anUnknownSubtypeIsUnsupportedNotFailed() {
        // .unsupported drives the process-lifetime circuit breaker; degrading it to .failed would make the app retry
        // a CLI that will never answer, on every refresh.
        var protocolUnderTest = ClaudeCLIControlProtocol(initializeID: "pn_init", usageID: "pn_usage")
        _ = protocolUnderTest.receive(Data("""
        {"type":"control_response","response":{"subtype":"success","request_id":"pn_init","response":{}}}
        """.utf8))
        guard case let .finish(outcome) = protocolUnderTest.receive(Data("""
        {"type":"control_response","response":{"subtype":"error","request_id":"pn_usage",
          "error":"unknown control subtype: get_usage"}}
        """.utf8)) else {
            Issue.record("no outcome for an unknown subtype")
            return
        }
        guard case .unsupported = outcome else {
            Issue.record("expected .unsupported, got \(String(describing: outcome))")
            return
        }
    }

    @Test func aRateLimitErrorIsClassifiedSeparately() {
        var protocolUnderTest = ClaudeCLIControlProtocol(initializeID: "pn_init", usageID: "pn_usage")
        _ = protocolUnderTest.receive(Data("""
        {"type":"control_response","response":{"subtype":"success","request_id":"pn_init","response":{}}}
        """.utf8))
        guard case let .finish(outcome) = protocolUnderTest.receive(Data("""
        {"type":"control_response","response":{"subtype":"error","request_id":"pn_usage",
          "error":"429 rate_limit_error: too many requests"}}
        """.utf8)) else {
            Issue.record("no outcome for a rate limit error")
            return
        }
        guard case .rateLimited = outcome else {
            Issue.record("expected .rateLimited, got \(String(describing: outcome))")
            return
        }
    }

    @Test func aGenericErrorErrorFailsWithItsReason() {
        var protocolUnderTest = ClaudeCLIControlProtocol(initializeID: "pn_init", usageID: "pn_usage")
        _ = protocolUnderTest.receive(Data("""
        {"type":"control_response","response":{"subtype":"success","request_id":"pn_init","response":{}}}
        """.utf8))
        guard case let .finish(outcome) = protocolUnderTest.receive(Data("""
        {"type":"control_response","response":{"subtype":"error","request_id":"pn_usage","error":"socket closed"}}
        """.utf8)) else {
            Issue.record("no outcome for a generic error")
            return
        }
        guard case let .failed(reason) = outcome else {
            Issue.record("expected .failed, got \(String(describing: outcome))")
            return
        }
        // A failure must be explainable without echoing the upstream payload: the constraint is sanitised,
        // generic diagnostics, so the raw CLI text must not be forwarded into the log or the UI.
        #expect(!reason.isEmpty, "a failure must carry a reason")
        #expect(!reason.contains("socket closed"),
                "the raw upstream error was surfaced verbatim, which the hygiene constraint forbids: \(reason)")
    }

    @Test func malformedInputIsIgnoredOrFailsButNeverSucceeds() {
        for line in ["", "not json", "{}", #"{"type":"control_response"}"#, "[]"] {
            var fresh = ClaudeCLIControlProtocol(initializeID: "pn_init", usageID: "pn_usage"); let outcome = fresh.receive(Data(line.utf8))
            switch outcome {
            case .ignore:
                continue
            case .send:
                Issue.record("\(line.debugDescription) produced a request")
            case .finish(.success):
                Issue.record("\(line.debugDescription) produced a success")
            case .finish(.failed(let reason)):
                #expect(!reason.isEmpty, "a failure must carry a reason for the diagnostics log")
            case .finish:
                continue
            }
        }
    }

    @Test func aUsageReplyBeforeInitializeIsNotAccepted() {
        // Without initialize the CLI has not agreed on the protocol; treating the reply as a success would let a
        // malformed session look healthy.
        var fresh = ClaudeCLIControlProtocol(initializeID: "pn_init", usageID: "pn_usage"); let outcome = fresh.receive(Data("""
        {"type":"control_response","response":{"subtype":"success","request_id":"pn_usage","response":
          {"rate_limits":{"five_hour":{"utilization":25}}}}}
        """.utf8))
        if case .finish(.success) = outcome {
            Issue.record("a usage reply before initialize was accepted")
        }
    }

    @Test func binaryCandidatesHonourTheOverrideAndSkipRelativePathEntries() {
        let override = ClaudeCLIControlProtocol.binaryCandidates(
            home: "/Users/tester", overridePath: "/custom/bin/claude", path: "/usr/local/bin"
        )
        #expect(override.first == "/custom/bin/claude", "the override is not first: \(override)")

        let standard = ClaudeCLIControlProtocol.binaryCandidates(
            home: "/Users/tester", overridePath: nil, path: ""
        )
        #expect(standard.contains("/Users/tester/.local/bin/claude"), "the home candidate is missing: \(standard)")
        #expect(standard.contains("/opt/homebrew/bin/claude"), "the homebrew candidate is missing: \(standard)")
        #expect(standard.contains("/usr/local/bin/claude"), "the /usr/local candidate is missing: \(standard)")
        #expect(standard.contains("/usr/bin/claude"), "the /usr/bin candidate is missing: \(standard)")

        let relative = ClaudeCLIControlProtocol.binaryCandidates(
            home: "/Users/tester", overridePath: nil, path: "bin:./claude:/opt/bin"
        )
        #expect(!relative.contains("bin"), "a relative PATH entry was accepted: \(relative)")
        #expect(!relative.contains("./claude"), "a relative PATH entry was accepted: \(relative)")
        #expect(relative.contains("/opt/bin/claude"), "an absolute PATH entry was dropped: \(relative)")
    }
}


// MARK: - 5. L2 subprocess integration (executed against the Core runner, no real CLI, no Keychain, no network)
//
// `ClaudeCLIUsageRunner.run` is the landed Core seam, so these are executed rather than static. Every case injects
// its own caps/timeouts so a failing case fails fast instead of leaning on the 10 s / 2 MB defaults.

struct ClaudeCLISubprocessIntegrationTests {
    private func fakeCLI(body: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pn-t24-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("claude")
        try """
        #!/bin/sh
        \(body)
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    private func run(_ script: URL, timeout: Duration = .seconds(10), maximumLineBytes: Int = 2 * 1_024 * 1_024)
        async -> ClaudeCLIControlProtocol.Outcome {
        await ClaudeCLIUsageRunner.run(
            executablePath: script.path,
            environment: ["PATH": "/usr/bin:/bin"],
            currentDirectoryURL: FileManager.default.temporaryDirectory,
            timeout: timeout,
            maximumLineBytes: maximumLineBytes,
            stderrChunkBytes: 8 * 1_024
        )
    }

    private func cleanup(_ script: URL) {
        try? FileManager.default.removeItem(at: script.deletingLastPathComponent())
    }

    /// The percentage must survive the whole pipeline - and `0.5` is the value that proves nothing rescales it.
    @Test func aFakeCLIProducesParsedUsageWithoutRescaling() async throws {
        let script = try fakeCLI(body: """
        while IFS= read -r line; do
                    rid=$(printf '%s' "$line" | sed -n 's/.*"request_id": *"\\([^"]*\\)".*/\\1/p')
          case "$line" in
            *initialize*) printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":{}}}\n' "$rid" ;;
            *get_usage*)  printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":{"subscription_type":"max","rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":0.5}}}}}\n' "$rid" ;;
          esac
        done
        """)
        defer { cleanup(script) }

        let outcome = await run(script)
        guard case let .success(usage) = outcome else {
            Issue.record("the fake CLI did not produce a success outcome: \(String(describing: outcome))")
            return
        }
        #expect(percent(usage, "claude_five_hour") == 0.5, "0.5 was rescaled somewhere in the pipeline")
        #expect(usage.subscriptionType == "max", "subscription_type was dropped by the runner path")
    }

    @Test func aFakeCLIThatExitsWithoutAReplyFails() async throws {
        let script = try fakeCLI(body: "exit 0")
        defer { cleanup(script) }

        if case .success = await run(script) {
            Issue.record("a CLI that never replied was reported as success")
        }
    }

    /// 150 KB of stderr must be drained rather than collected, or the reply is never reached.
    @Test func aChattyStderrDoesNotPreventAParsedReply() async throws {
        let script = try fakeCLI(body: """
        i=0
        while [ $i -lt 1500 ]; do echo "noise noise noise noise noise" >&2; i=$((i+1)); done
        while IFS= read -r line; do
                    rid=$(printf '%s' "$line" | sed -n 's/.*"request_id": *"\\([^"]*\\)".*/\\1/p')
          case "$line" in
            *initialize*) printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":{}}}\n' "$rid" ;;
            *get_usage*)  printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":{"rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":7}}}}}\n' "$rid" ;;
          esac
        done
        """)
        defer { cleanup(script) }

        let outcome = await run(script)
        guard case let .success(usage) = outcome else {
            Issue.record("stderr output blocked the reply: \(String(describing: outcome))")
            return
        }
        #expect(percent(usage, "claude_five_hour") == 7, "the reply after stderr noise was not parsed")
    }

    /// An over-long stdout line must be rejected, not buffered without bound. The cap is injected to keep this cheap.
    @Test func anOversizedStdoutLineIsRejected() async throws {
        let script = try fakeCLI(body: """
        i=0
        printf '{"type":"control_response","pad":"'
        while [ $i -lt 400 ]; do printf 'xxxxxxxxxx'; i=$((i+1)); done
        printf '"}\n'
        exit 0
        """)
        defer { cleanup(script) }

        if case .success = await run(script, maximumLineBytes: 1_024) {
            Issue.record("a 4 KB line was accepted with a 1 KB cap")
        }
    }

    /// A CLI that ignores SIGTERM must still be reaped at the deadline, and must not leave work running behind it.
    @Test func aHungFakeCLIIsKilledAtTheDeadlineAndDoesNotLeak() async throws {
        let marker = FileManager.default.temporaryDirectory
            .appendingPathComponent("pn-t24-marker-\(UUID().uuidString)")
        let script = try fakeCLI(body: """
        trap '' TERM
        sleep 5
        touch "\(marker.path)"
        """)
        defer {
            cleanup(script)
            try? FileManager.default.removeItem(at: marker)
        }

        let started = Date()
        let outcome = await run(script, timeout: .milliseconds(500))
        let elapsed = Date().timeIntervalSince(started)
        #expect(elapsed < 4.0, "the runner waited \(elapsed) s on a 0.5 s timeout")
        guard case let .failed(reason) = outcome else {
            Issue.record("a timed-out CLI must report .failed, got \(String(describing: outcome))")
            return
        }
        #expect(!reason.isEmpty, "a timeout failure must still carry a reason")

        try await Task.sleep(nanoseconds: 1_500_000_000)
        #expect(!FileManager.default.fileExists(atPath: marker.path),
                "the TERM-ignoring child survived the timeout and completed its work")
    }
}

// MARK: - 6. ClaudeRateLimitCooldown

struct ClaudeRateLimitCooldownTests {
    @Test func retryAfterSecondsSetsTheCooldown() {
        var cooldown = ClaudeRateLimitCooldown()
        cooldown.recordRateLimit(retryAfterHeader: "120", now: now)
        #expect(cooldown.canRequest(now: now.addingTimeInterval(119)) == false, "119 s should still be cooling down")
        #expect(cooldown.canRequest(now: now.addingTimeInterval(121)), "121 s should be past the cooldown")
    }

    @Test func retryAfterIsClampedToThirtySecondsAndOneHour() {
        var short = ClaudeRateLimitCooldown()
        short.recordRateLimit(retryAfterHeader: "5", now: now)
        #expect(short.canRequest(now: now.addingTimeInterval(29)) == false, "5 s was not raised to the 30 s floor")

        var long = ClaudeRateLimitCooldown()
        long.recordRateLimit(retryAfterHeader: "86400", now: now)
        #expect(long.canRequest(now: now.addingTimeInterval(3_601)), "one day was not capped to the 3600 s ceiling")
        #expect(long.canRequest(now: now.addingTimeInterval(3_599)) == false)
    }

    @Test func retryAfterHTTPDateIsConvertedToADelta() {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        var cooldown = ClaudeRateLimitCooldown()
        cooldown.recordRateLimit(retryAfterHeader: formatter.string(from: now.addingTimeInterval(300)), now: now)
        #expect(cooldown.canRequest(now: now.addingTimeInterval(299)) == false)
        #expect(cooldown.canRequest(now: now.addingTimeInterval(301)))
    }

    @Test func absentRetryAfterBacksOffExponentiallyAndCaps() {
        var cooldown = ClaudeRateLimitCooldown()
        let ladder: [TimeInterval] = [60, 120, 240, 480, 900, 900]
        for (index, seconds) in ladder.enumerated() {
            cooldown.recordRateLimit(retryAfterHeader: nil, now: now)
            #expect(cooldown.canRequest(now: now.addingTimeInterval(seconds - 1)) == false,
                    "step \(index + 1) ended before \(seconds) s")
            #expect(cooldown.canRequest(now: now.addingTimeInterval(seconds + 1)),
                    "step \(index + 1) lasted longer than \(seconds) s")
        }
    }

    @Test func successResetsTheLadder() {
        var cooldown = ClaudeRateLimitCooldown()
        cooldown.recordRateLimit(retryAfterHeader: nil, now: now)
        cooldown.recordRateLimit(retryAfterHeader: nil, now: now)
        cooldown.recordSuccess()
        #expect(cooldown.canRequest(now: now), "a successful call must clear the cooldown")
        cooldown.recordRateLimit(retryAfterHeader: nil, now: now)
        #expect(cooldown.canRequest(now: now.addingTimeInterval(59)) == false,
                "the ladder did not return to 60 s after a success")
    }

    /// The deadline is exposed (`retryAfter`) and is absolute, so the remaining delay decays without extra state.
    @Test func theDeadlineIsAbsoluteSoTheDelayDecays() throws {
        var cooldown = ClaudeRateLimitCooldown()
        cooldown.recordRateLimit(retryAfterHeader: "120", now: now)
        let deadline = try #require(cooldown.retryAfter, "no deadline recorded")
        #expect(abs(deadline.timeIntervalSince(now) - 120) < 1,
                "deadline is \(deadline.timeIntervalSince(now)) s out, expected 120")
        #expect(abs(deadline.timeIntervalSince(now.addingTimeInterval(60)) - 60) < 1,
                "the deadline is not absolute, so the remaining delay does not decay")
    }

    /// Monotonicity is the property that matters: once expired it must never come back by itself.
    @Test func onceExpiredTheCooldownNeverResurrects() {
        var cooldown = ClaudeRateLimitCooldown()
        cooldown.recordRateLimit(retryAfterHeader: "120", now: now)
        let expired = now.addingTimeInterval(121)
        #expect(cooldown.canRequest(now: expired), "the cooldown had not expired at +121 s")
        for offset in [200.0, 600.0, 86_400.0] {
            #expect(cooldown.canRequest(now: expired.addingTimeInterval(offset)),
                    "the cooldown resurrected \(offset) s after expiry")
        }
    }

    /// Thread safety here is *structural*, not tested: the cooldown is a value type with no shared mutable state,
    /// and the app's runtime actor owns the single instance. A task group hammering a local `var` would test my test,
    /// not the product (and it does not even compile under Swift 6's `sending` rules). What IS worth pinning is value
    /// semantics, because that is what makes the actor's ownership sound in the first place.
    @Test func theCooldownIsAValueTypeWithIndependentCopies() {
        var original = ClaudeRateLimitCooldown()
        original.recordRateLimit(retryAfterHeader: "120", now: now)
        var copy = original
        #expect(copy.canRequest(now: now) == false, "the copy lost the deadline")

        copy.recordSuccess()
        #expect(copy.canRequest(now: now), "recordSuccess on the copy had no effect")
        #expect(original.canRequest(now: now) == false,
                "mutating the copy changed the original, so this is not a value type")
    }
}

// MARK: - 7. Claude cache-to-ledger guard (pure)
//
// A cache snapshot must not be recorded as a ledger observation when it carries no new information: a stale
// locked-session fallback, or a `claude-cache` snapshot that is not newer than the previous one. Recording either
// pollutes the ledger with a re-dated duplicate of data the app already had.
//
private func shouldRecordLedger(
    source: String, updatedAt: Date, previousUpdatedAt: Date?, isStaleLockedSessionCache: Bool
) -> Bool {
    ClaudeCachedUsagePolicy.shouldRecordLedgerObservation(
        sourceLabel: source, isStaleFallback: isStaleLockedSessionCache,
        updatedAt: updatedAt, previousUpdatedAt: previousUpdatedAt
    )
}

struct ClaudeCacheLedgerGuardTests {
    private let previous = now.addingTimeInterval(-600)

    @Test func aNewerCacheSnapshotIsRecorded() {
        #expect(shouldRecordLedger(source: "claude-cache", updatedAt: now,
                                   previousUpdatedAt: previous, isStaleLockedSessionCache: false),
                "a strictly newer cache snapshot was skipped")
    }

    /// `updatedAt <= previous` is the skip condition, so equality must skip - a duplicate is still a duplicate.
    @Test func anEqualOrOlderCacheSnapshotIsSkipped() {
        #expect(!shouldRecordLedger(source: "claude-cache", updatedAt: previous,
                                    previousUpdatedAt: previous, isStaleLockedSessionCache: false),
                "an unchanged updatedAt was recorded again")
        #expect(!shouldRecordLedger(source: "claude-cache", updatedAt: previous.addingTimeInterval(-1),
                                    previousUpdatedAt: previous, isStaleLockedSessionCache: false),
                "an older cache snapshot was recorded")
    }

    @Test func aStaleLockedSessionCacheFallbackIsSkipped() {
        #expect(!shouldRecordLedger(source: "claude-cache", updatedAt: now,
                                    previousUpdatedAt: previous, isStaleLockedSessionCache: true),
                "a stale locked-session cache fallback was recorded as fresh data")
    }

    /// Live tiers are not subject to the cache rule: a CLI/API snapshot is a real observation even when the
    /// timestamp has not moved, because it came from the authority rather than from a cached copy.
    @Test func liveSourcesAreRecordedRegardlessOfTheTimestamp() {
        for source in ["claude-cli", "claude-oauth", "claude-api"] {
            #expect(shouldRecordLedger(source: source, updatedAt: previous,
                                       previousUpdatedAt: previous, isStaleLockedSessionCache: false),
                    "\(source) was skipped by the cache rule")
        }
    }

    @Test func theFirstObservationIsAlwaysRecorded() {
        #expect(shouldRecordLedger(source: "claude-cache", updatedAt: now,
                                   previousUpdatedAt: nil, isStaleLockedSessionCache: false),
                "the very first cache snapshot was skipped because there was nothing to compare")
    }

    @Test func theDecisionIsDeterministicAndSideEffectFree() {
        let first = shouldRecordLedger(source: "claude-cache", updatedAt: now,
                                       previousUpdatedAt: previous, isStaleLockedSessionCache: false)
        for _ in 0..<5 {
            #expect(shouldRecordLedger(source: "claude-cache", updatedAt: now,
                                       previousUpdatedAt: previous, isStaleLockedSessionCache: false) == first,
                    "the guard is not deterministic")
        }
    }
}

// MARK: - 8. Legacy Claude ledger baseline migration (round-3 review item)
//
// Pre-TASK-024 Claude balances were recorded in minor units (cents) and the pipeline now records major units. A
// stored baseline from the old scale must be discarded on upgrade, otherwise the first refresh computes a spend
// delta against a baseline that is 100x too large - a fake spend event on the upgrade day, which is exactly the
// kind of number a user would notice and not forgive.
//
// The predicate is provider-scoped on purpose: only Claude changed units, so resetting a DeepSeek or Codex baseline
// would throw away good history for no reason.

struct ClaudeLedgerBaselineMigrationTests {
    @Test func theCurrentBalanceUnitVersionIsTwo() {
        #expect(ClaudeCachedUsagePolicy.claudeLedgerBalanceUnitVersion == 2,
                "the unit version is \(ClaudeCachedUsagePolicy.claudeLedgerBalanceUnitVersion)")
    }

    /// `(balanceUnitVersion ?? 0) < current` is the rule, so an explicit `0` behaves exactly like `nil` — worth
    /// pinning, because a `??` coalescing that drifted to `1` would silently keep exactly the baselines that matter.
    @Test func anUnversionedOrV1ClaudeBaselineRequiresReset() {
        for version in [nil, 0, 1] as [Int?] {
            #expect(ClaudeCachedUsagePolicy.requiresLedgerBaselineReset(
                providerRawValue: "claude", balanceUnitVersion: version
            ), "a Claude baseline at version \(String(describing: version)) was kept")
        }
    }

    @Test func aCurrentOrFutureClaudeBaselineIsKept() {
        for version in [2, 3] as [Int] {
            #expect(!ClaudeCachedUsagePolicy.requiresLedgerBaselineReset(
                providerRawValue: "claude", balanceUnitVersion: version
            ), "a Claude baseline at version \(version) was discarded")
        }
    }

    /// Other providers never changed units, so their baselines must survive regardless of version.
    @Test func otherProvidersNeverReset() {
        for provider in ["deepseek", "codex", "openrouter"] {
            for version in [nil, 0, 1, 2, 99] as [Int?] {
                #expect(!ClaudeCachedUsagePolicy.requiresLedgerBaselineReset(
                    providerRawValue: provider, balanceUnitVersion: version
                ), "\(provider) at version \(String(describing: version)) was reset - its units never changed")
            }
        }
    }

    @Test func thePredicateIsPureAndDeterministic() {
        let first = ClaudeCachedUsagePolicy.requiresLedgerBaselineReset(
            providerRawValue: "claude", balanceUnitVersion: nil
        )
        for _ in 0..<5 {
            #expect(ClaudeCachedUsagePolicy.requiresLedgerBaselineReset(
                providerRawValue: "claude", balanceUnitVersion: nil
            ) == first, "the predicate is not deterministic")
        }
    }
}
