import Foundation

/// Month-to-date spend for a Claude Console organization, read with an Admin API key
/// (`sk-ant-admin...`) from the Usage and Cost Analytics API (beta).
///
/// The Admin API has no endpoint for the prepaid credit balance, so this reports what the
/// organization has spent since the start of the current UTC month, not what is left.
enum ClaudeAdminCostReport {
    static let providerRawValue = "claude-api"
    static let endpoint = "https://api.anthropic.com/v1/organizations/analytics/cost"
    static let betaHeader = "analytics-usage-cost-2026-08-24"
    static let apiVersion = "2026-10-21"
    static let periodLabel = "This Month"

    /// Start of the current calendar month in UTC.
    static func monthStart(now: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let parts = calendar.dateComponents([.year, .month], from: now)
        return calendar.date(from: parts) ?? now
    }

    /// Start of the next calendar month in UTC, when the spend resets.
    static func nextMonthStart(now: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(byAdding: .month, value: 1, to: monthStart(now: now)) ?? now
    }

    /// The API rounds both ends of an unbucketed range down to the hour, so during the first
    /// hour of a month the range is empty and the request would be rejected. Nothing can have
    /// landed yet anyway (data lags by hours), so the caller reports zero without asking.
    static func rangeIsEmpty(now: Date) -> Bool {
        now.timeIntervalSince(monthStart(now: now)) < 3600
    }

    /// One unbucketed, ungrouped query: the response is a single row totalling the range.
    /// `ending_at` is omitted and defaults to now (a month never exceeds the 31-day cap).
    static func requestURL(now: Date) -> URL? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(identifier: "UTC")
        var components = URLComponents(string: endpoint)
        components?.queryItems = [URLQueryItem(name: "starting_at", value: formatter.string(from: monthStart(now: now)))]
        return components?.url
    }

    struct Parsed: Equatable {
        /// Spend in USD after discounts, before credits.
        let usedUSD: Double
    }

    /// Sums `cost.amount` (decimal strings in cents) across rows. An empty `data` array means
    /// no spend has landed yet and reads as zero.
    static func parse(_ payload: [String: Any]) -> Parsed? {
        guard let rows = payload["data"] as? [[String: Any]] else { return nil }
        var cents = 0.0
        for row in rows {
            guard let cost = row["cost"] as? [String: Any] else { continue }
            if let currency = cost["currency"] as? String, currency.uppercased() != "USD" { continue }
            if let text = cost["amount"] as? String, let value = Double(text) {
                cents += value
            } else if let value = cost["amount"] as? NSNumber {
                cents += value.doubleValue
            }
        }
        return Parsed(usedUSD: cents / 100.0)
    }
}

extension ClaudeAdminCostReport {
    /// Month-to-date spend measured against an optional user-set monthly budget.
    struct Budgeted: Equatable {
        let used: Double
        let limit: Double?
        let remaining: Double?

        /// Share of the budget spent, 0...100+ (over-budget reads above 100).
        var usedPercent: Double? {
            guard let limit, limit > 0 else { return nil }
            return used / limit * 100
        }

        init(usedUSD: Double, monthlyBudget: Double?) {
            used = usedUSD
            if let monthlyBudget, monthlyBudget > 0 {
                limit = monthlyBudget
                remaining = max(0, monthlyBudget - usedUSD)
            } else {
                limit = nil
                remaining = nil
            }
        }
    }
}

/// Which balance field the daily spend ledger diffs between observations.
enum AIUsageLedgerSpendSource: Equatable {
    /// Spend = drop in `remaining` (prepaid wallets: money only leaves by spending).
    case remainingDrop
    /// Spend = rise in `usedThisPeriod`.
    case usedRise

    /// Claude API's remaining is derived (budget − spend), so editing the budget moves it
    /// without any spend; its server-reported spend is the trustworthy signal.
    static func source(providerRawValue: String, hasRemaining: Bool, hasUsed: Bool) -> Self? {
        if providerRawValue == ClaudeAdminCostReport.providerRawValue, hasUsed { return .usedRise }
        if hasRemaining { return .remainingDrop }
        return hasUsed ? .usedRise : nil
    }
}
