import Foundation
import Testing
@testable import AIUsageCore

struct ClaudeAdminCostReportTests {
    private func utc(_ text: String) -> Date {
        ISO8601DateFormatter().date(from: text)!
    }

    @Test func requestStartsAtUTCMonthStartWithNoEndOrGrouping() throws {
        let url = try #require(ClaudeAdminCostReport.requestURL(now: utc("2026-12-16T09:30:00Z")))
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(url.path == "/v1/organizations/analytics/cost")
        #expect(items == [URLQueryItem(name: "starting_at", value: "2026-12-01T00:00:00Z")])
    }

    @Test func firstHourOfMonthSkipsTheRequest() {
        #expect(ClaudeAdminCostReport.rangeIsEmpty(now: utc("2026-12-01T00:59:00Z")))
        #expect(!ClaudeAdminCostReport.rangeIsEmpty(now: utc("2026-12-01T01:00:00Z")))
    }

    @Test func sumsCentStringsIntoDollars() {
        let payload: [String: Any] = [
            "data": [
                ["cost": ["currency": "USD", "amount": "41280.000000", "list_amount": "51600.000000"]],
                ["cost": ["currency": "USD", "amount": "20.500000"]]
            ],
            "has_more": false
        ]
        #expect(ClaudeAdminCostReport.parse(payload) == .init(usedUSD: 413.005))
    }

    @Test func emptyDataIsZeroSpendButMissingDataIsInvalid() {
        #expect(ClaudeAdminCostReport.parse(["data": [Any](), "data_refreshed_at": NSNull()]) == .init(usedUSD: 0))
        #expect(ClaudeAdminCostReport.parse(["error": ["type": "not_found_error"]]) == nil)
    }

    @Test func budgetDerivesRemainingAndClampsAtZero() {
        let within = ClaudeAdminCostReport.Budgeted(usedUSD: 30, monthlyBudget: 100)
        #expect(within.limit == 100 && within.remaining == 70 && within.used == 30)

        let over = ClaudeAdminCostReport.Budgeted(usedUSD: 130, monthlyBudget: 100)
        #expect(over.remaining == 0)

        let none = ClaudeAdminCostReport.Budgeted(usedUSD: 30, monthlyBudget: nil)
        #expect(none.limit == nil && none.remaining == nil && none.used == 30)
        #expect(ClaudeAdminCostReport.Budgeted(usedUSD: 30, monthlyBudget: 0).remaining == nil)
    }

    @Test func budgetPercentAndResetBoundary() {
        #expect(ClaudeAdminCostReport.Budgeted(usedUSD: 25, monthlyBudget: 200).usedPercent == 12.5)
        #expect(ClaudeAdminCostReport.Budgeted(usedUSD: 25, monthlyBudget: nil).usedPercent == nil)
        #expect(ClaudeAdminCostReport.nextMonthStart(now: utc("2026-12-16T09:30:00Z")) == utc("2027-01-01T00:00:00Z"))
    }

    @Test func claudeAPILedgerFollowsSpendSoBudgetEditsAreNotSpend() {
        // Budget-derived remaining must not be diffed: lowering the budget would read as spend.
        #expect(AIUsageLedgerSpendSource.source(providerRawValue: "claude-api", hasRemaining: true, hasUsed: true) == .usedRise)
        #expect(AIUsageLedgerSpendSource.source(providerRawValue: "claude-api", hasRemaining: false, hasUsed: true) == .usedRise)
        // Other providers keep their existing behaviour.
        #expect(AIUsageLedgerSpendSource.source(providerRawValue: "deepseek", hasRemaining: true, hasUsed: false) == .remainingDrop)
        #expect(AIUsageLedgerSpendSource.source(providerRawValue: "cursor", hasRemaining: true, hasUsed: true) == .remainingDrop)
        #expect(AIUsageLedgerSpendSource.source(providerRawValue: "openrouter", hasRemaining: false, hasUsed: true) == .usedRise)
        #expect(AIUsageLedgerSpendSource.source(providerRawValue: "claude", hasRemaining: false, hasUsed: false) == nil)
    }
}
