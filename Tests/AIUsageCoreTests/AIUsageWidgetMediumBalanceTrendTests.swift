import Foundation
import Testing
@testable import AIUsageCore

// TASK-031 — Medium widget trend chart for balance-only providers (`ringGroups.isEmpty && balance != nil`).
// Verifies the pure Core bucketing/slicing/maximum functions, zero/empty fallback decisions,
// device selection, and scope isolation across paging (`medium`) and single-provider (`single.medium.<id>`).

private func makePoint(
    key: String,
    tokens: Int64 = 0,
    cost: Double = 0,
    requests: Int = 0
) -> AIUsageWidgetDailyPoint {
    AIUsageWidgetDailyPoint(
        dayKey: key,
        tokens: tokens,
        cost: cost,
        requests: requests
    )
}

private func makeBalance(_ formatted: String = "$42.85") -> AIUsageWidgetBalance {
    AIUsageWidgetBalance(
        currency: "USD",
        remaining: 42.85,
        usedThisPeriod: 17.15,
        limit: 60.0,
        periodLabel: "Prepaid Wallet",
        formattedRemaining: formatted,
        compactFormattedRemaining: formatted,
        formattedBreakdown: "$17.15 used · $60.00 cap"
    )
}

private func makeBalanceOnlyPage(
    id: String = "openrouter",
    daily: [AIUsageWidgetDailyPoint] = [],
    hourly: [AIUsageWidgetDailyPoint] = [],
    devices: [AIUsageWidgetDeviceHistory]? = nil
) -> AIUsageWidgetProviderPage {
    AIUsageWidgetProviderPage(
        id: id,
        displayName: id.capitalized,
        shortName: id,
        iconAssetName: "",
        symbolName: "",
        accentRed: 0.4,
        accentGreen: 0.3,
        accentBlue: 0.9,
        innerRed: 0.5,
        innerGreen: 0.4,
        innerBlue: 0.95,
        planName: nil,
        accountLabel: nil,
        sourceLabel: nil,
        statusNote: nil,
        errorMessage: nil,
        updatedAt: nil,
        ringGroups: [],
        balance: makeBalance(),
        dailyHistory: daily,
        hourlyHistory: hourly,
        deviceHistories: devices
    )
}

struct MediumBalanceTrendMaximumTests {
    @Test func emptyHistoryReturnsZeroForAllMetrics() {
        for metric in AIUsageChartMetric.allCases {
            #expect(metric.maximum(in: []) == 0)
        }
    }

    @Test func allZeroPointsReturnZeroForAllMetrics() {
        let zeros = [
            makePoint(key: "2026-12-01", tokens: 0, cost: 0, requests: 0),
            makePoint(key: "2026-12-02", tokens: 0, cost: 0, requests: 0),
        ]
        for metric in AIUsageChartMetric.allCases {
            #expect(metric.maximum(in: zeros) == 0)
        }
    }

    @Test func negativeValuesClampToZero() {
        let negative = [
            makePoint(key: "2026-12-01", tokens: -100, cost: -5.0, requests: -3),
        ]
        for metric in AIUsageChartMetric.allCases {
            #expect(metric.maximum(in: negative) == 0)
        }
    }

    @Test func maximumIsMetricSpecific() {
        let points = [
            makePoint(key: "2026-12-01", tokens: 500, cost: 0, requests: 0),
            makePoint(key: "2026-12-02", tokens: 2_500, cost: 0, requests: 0),
        ]
        #expect(AIUsageChartMetric.tokens.maximum(in: points) == 2_500)
        #expect(AIUsageChartMetric.cost.maximum(in: points) == 0)
        #expect(AIUsageChartMetric.requests.maximum(in: points) == 0)
    }

    @Test func maximumReturnsPeakAcrossTokensCostAndRequests() {
        let points = [
            makePoint(key: "2026-12-01", tokens: 100, cost: 4.5, requests: 2),
            makePoint(key: "2026-12-02", tokens: 900, cost: 1.25, requests: 19),
            makePoint(key: "2026-12-03", tokens: 300, cost: 0.5, requests: 5),
        ]
        #expect(AIUsageChartMetric.tokens.maximum(in: points) == 900)
        #expect(AIUsageChartMetric.cost.maximum(in: points) == 4.5)
        #expect(AIUsageChartMetric.requests.maximum(in: points) == 19)
    }
}

struct MediumBalanceTrendSlicingAndFallbackTests {
    @Test func rangeSlicesMatchLargeWidgetWindowSizes() {
        let hourly = (0..<30).map { idx in
            makePoint(key: String(format: "2026-12-07T%02d", idx % 24), tokens: Int64(idx + 1))
        }
        let daily = (1...35).map { day in
            makePoint(key: String(format: "2026-11-%02d", day), tokens: Int64(day * 10))
        }
        let page = makeBalanceOnlyPage(daily: daily, hourly: hourly)

        let dayPoints = AIUsageChartRange.day.points(for: page, device: nil)
        #expect(dayPoints.count == 24)
        #expect(dayPoints.first?.tokens == 7)
        #expect(dayPoints.last?.tokens == 30)

        let weekPoints = AIUsageChartRange.week.points(for: page, device: nil)
        #expect(weekPoints.count == 7)
        #expect(weekPoints.first?.tokens == 290)
        #expect(weekPoints.last?.tokens == 350)

        let monthPoints = AIUsageChartRange.month.points(for: page, device: nil)
        #expect(monthPoints.count == 30)
        #expect(monthPoints.first?.tokens == 60)
        #expect(monthPoints.last?.tokens == 350)
    }

    @Test func emptyOrZero1DRangeTriggersFallbackWhile7DHasData() {
        let page = makeBalanceOnlyPage(
            daily: [makePoint(key: "2026-12-07", tokens: 1_200, cost: 0.4, requests: 3)],
            hourly: (0..<24).map { idx in
                makePoint(key: String(format: "2026-12-07T%02d", idx), tokens: 0, cost: 0, requests: 0)
            }
        )

        let daySlice = AIUsageChartRange.day.points(for: page, device: nil)
        #expect(AIUsageChartMetric.tokens.maximum(in: daySlice) == 0)

        let weekSlice = AIUsageChartRange.week.points(for: page, device: nil)
        #expect(AIUsageChartMetric.tokens.maximum(in: weekSlice) == 1_200)
    }

    @Test func deviceSelectionSlicesDeviceHistoriesAndTriggersFallbackWhenDeviceIsZero() {
        let macHistory = AIUsageWidgetDeviceHistory(
            deviceID: "mac",
            displayName: "This Mac",
            platform: "mac",
            isLocal: true,
            updatedAt: Date(),
            dailyHistory: [makePoint(key: "2026-12-07", tokens: 0, cost: 0, requests: 0)],
            hourlyHistory: []
        )
        let linuxHistory = AIUsageWidgetDeviceHistory(
            deviceID: "linux",
            displayName: "Device 1",
            platform: "linux",
            isLocal: false,
            updatedAt: Date(),
            dailyHistory: [makePoint(key: "2026-12-07", tokens: 4_000, cost: 1.5, requests: 12)],
            hourlyHistory: []
        )
        let page = makeBalanceOnlyPage(
            daily: [makePoint(key: "2026-12-07", tokens: 4_000, cost: 1.5, requests: 12)],
            devices: [macHistory, linuxHistory]
        )

        let allSlice = AIUsageChartRange.month.points(
            for: page,
            device: AIUsageWidgetDeviceSelection.selectedDevice(nil, in: page.deviceHistories ?? [])
        )
        #expect(AIUsageChartMetric.tokens.maximum(in: allSlice) == 4_000)

        let macSlice = AIUsageChartRange.month.points(
            for: page,
            device: AIUsageWidgetDeviceSelection.selectedDevice("mac", in: page.deviceHistories ?? [])
        )
        #expect(AIUsageChartMetric.tokens.maximum(in: macSlice) == 0)

        let linuxSlice = AIUsageChartRange.month.points(
            for: page,
            device: AIUsageWidgetDeviceSelection.selectedDevice("linux", in: page.deviceHistories ?? [])
        )
        #expect(AIUsageChartMetric.tokens.maximum(in: linuxSlice) == 4_000)
    }

    @Test func mediumBalanceTrendAlwaysSelectsCostEvenWhenTokensExistWithZeroCost() {
        #expect(AIUsageChartMetric.mediumBalanceTrend == .cost)

        let tokensWithoutCost = [
            makePoint(key: "2026-12-01", tokens: 500_000, cost: 0, requests: 42),
            makePoint(key: "2026-12-02", tokens: 1_200_000, cost: 0, requests: 99),
        ]
        #expect(AIUsageChartMetric.mediumBalanceTrend.maximum(in: tokensWithoutCost) == 0)
        #expect(AIUsageChartMetric.tokens.maximum(in: tokensWithoutCost) == 1_200_000)

        let costPresent = [
            makePoint(key: "2026-12-01", tokens: 0, cost: 1.75, requests: 0),
            makePoint(key: "2026-12-02", tokens: 100, cost: 3.25, requests: 1),
        ]
        #expect(AIUsageChartMetric.mediumBalanceTrend.maximum(in: costPresent) == 3.25)
    }

    @Test func mediumScopeKeysIsolatePagingFromSingleProviderPlacements() {
        let pagingMediumScope = AIUsageWidgetPageSelection.writeScope(familyKey: "medium", pinnedProviderID: nil)
        let openrouterScope = AIUsageWidgetSingleProviderSelection.scopeKey(familyKey: "medium", providerID: "openrouter")
        let deepseekScope = AIUsageWidgetSingleProviderSelection.scopeKey(familyKey: "medium", providerID: "deepseek")

        #expect(pagingMediumScope == "medium")
        #expect(openrouterScope == "single.medium.openrouter")
        #expect(deepseekScope == "single.medium.deepseek")
        #expect(Set([pagingMediumScope, openrouterScope, deepseekScope]).count == 3)
    }
}
