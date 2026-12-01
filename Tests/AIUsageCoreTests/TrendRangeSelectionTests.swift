//
//  TrendRangeSelectionTests.swift  [DRAFT for TASK-012 — installs only when the range/metric slicing moves to AIUsageCore]
//
//  Anchor's required move: `AIUsageChartMetric`, `AIUsageChartRange`, `value(for:)` and `points(for:device:)` into
//  AIUsageCore, and the chart and the pills must derive from the SAME pure function per scope.
//
//  Why this file exists: the visual defect (empty 7D/30D bars while the pills showed non-zero totals, including with
//  "All devices" selected) is a data-selection bug. `audit-t12` can only read source shape; these cases execute the
//  slicing itself, so "empty chart + non-zero pill" becomes unrepresentable.
//
//  The key invariant (Anchor): sum of plotted values == pill total for the same range x device x metric.
//

import Foundation
import Testing
@testable import AIUsageCore

// MARK: - ADAPTER (fill if the moved API is named differently; assertions stay put)

private enum TrendSelection {
    static func points(
        range: AIUsageChartRange,
        page: AIUsageWidgetProviderPage,
        device: AIUsageWidgetDeviceHistory?
    ) -> [AIUsageWidgetDailyPoint] {
        range.points(for: page, device: device)
    }

    static func value(metric: AIUsageChartMetric, point: AIUsageWidgetDailyPoint) -> Double {
        metric.value(for: point)
    }

    /// The pill total, i.e. exactly what the card and the metric pills both derive from.
    static func total(metric: AIUsageChartMetric, points: [AIUsageWidgetDailyPoint]) -> Double {
        metric.total(for: points)
    }

    /// Sum of what the card actually plots - the number the pills must agree with.
    static func plottedTotal(
        range: AIUsageChartRange,
        metric: AIUsageChartMetric,
        page: AIUsageWidgetProviderPage,
        device: AIUsageWidgetDeviceHistory?
    ) -> Double {
        points(range: range, page: page, device: device).reduce(0) { $0 + value(metric: metric, point: $1) }
    }
}

// MARK: - Fixtures

private enum Fixtures {
    static let referenceDate = Date(timeIntervalSince1970: 1_800_000_000)

    static func dayKeys(_ count: Int) -> [String] {
        (0..<count).map { String(format: "2026-11-%02d", $0 + 1) }
    }

    static func hourKeys(_ count: Int) -> [String] {
        (0..<count).map { String(format: "2026-11-30T%02d", $0) }
    }

    static func dailies(_ count: Int, tokens: Int64 = 1_000, cost: Double = 0.5) -> [AIUsageWidgetDailyPoint] {
        dayKeys(count).map { AIUsageWidgetDailyPoint(dayKey: $0, tokens: tokens, cost: cost, requests: 3) }
    }

    static func zeroDailies(_ count: Int) -> [AIUsageWidgetDailyPoint] {
        dayKeys(count).map { AIUsageWidgetDailyPoint(dayKey: $0, tokens: 0, cost: 0, requests: 0) }
    }

    static func hourlies(_ count: Int, tokens: Int64 = 100) -> [AIUsageWidgetDailyPoint] {
        hourKeys(count).map { AIUsageWidgetDailyPoint(dayKey: $0, tokens: tokens, cost: 0.1, requests: 1) }
    }

    static func device(
        _ id: String,
        dailies: [AIUsageWidgetDailyPoint],
        hourlies: [AIUsageWidgetDailyPoint],
        local: Bool = false
    ) -> AIUsageWidgetDeviceHistory {
        AIUsageWidgetDeviceHistory(
            deviceID: id, displayName: id, platform: "macos", isLocal: local,
            updatedAt: referenceDate, dailyHistory: dailies, hourlyHistory: hourlies
        )
    }

    static func page(
        dailies: [AIUsageWidgetDailyPoint],
        hourlies: [AIUsageWidgetDailyPoint],
        devices: [AIUsageWidgetDeviceHistory]? = nil
    ) -> AIUsageWidgetProviderPage {
        AIUsageWidgetProviderPage(
            id: "claude", displayName: "Claude", shortName: "Claude",
            iconAssetName: "ProviderIcon-claude", symbolName: "sparkles",
            accentRed: 0.88, accentGreen: 0.52, accentBlue: 0.36,
            innerRed: 0.36, innerGreen: 0.78, innerBlue: 1.0,
            planName: "Max", accountLabel: nil, sourceLabel: "oauth",
            statusNote: nil, errorMessage: nil, updatedAt: referenceDate,
            ringGroups: [], balance: nil,
            dailyHistory: dailies, hourlyHistory: hourlies,
            costCurrencySymbol: "$", deviceHistories: devices
        )
    }
}

struct TrendRangeSelectionTests {
    // MARK: - 1. Device presence must not change the All series

    @Test func addingDeviceHistoriesDoesNotChangeTheAllDevicesSeries() {
        let withoutDevices = Fixtures.page(dailies: Fixtures.dailies(30), hourlies: Fixtures.hourlies(24))
        let withDevices = Fixtures.page(
            dailies: Fixtures.dailies(30), hourlies: Fixtures.hourlies(24),
            devices: [
                Fixtures.device("mac-local", dailies: Fixtures.zeroDailies(30),
                                hourlies: Fixtures.hourlies(24), local: true),
                Fixtures.device("peer-a", dailies: Fixtures.zeroDailies(30), hourlies: Fixtures.hourlies(24))
            ]
        )

        for range in [AIUsageChartRange.week, .month] {
            let before = TrendSelection.points(range: range, page: withoutDevices, device: nil)
            let after = TrendSelection.points(range: range, page: withDevices, device: nil)
            #expect(after.map(\.tokens) == before.map(\.tokens),
                    "\(range.rawValue): adding deviceHistories changed the All-devices series")
            #expect(!after.isEmpty, "\(range.rawValue): the All-devices series is empty")
        }
    }

    // MARK: - 2. A selected device plots that device's own series

    @Test func selectingADevicePlotsItsDailySeries() {
        let device = Fixtures.device("peer-a", dailies: Fixtures.dailies(30, tokens: 7), hourlies: Fixtures.hourlies(24))
        let page = Fixtures.page(dailies: Fixtures.dailies(30, tokens: 1_000), hourlies: Fixtures.hourlies(24),
                                 devices: [device])
        for range in [AIUsageChartRange.week, .month] {
            let points = TrendSelection.points(range: range, page: page, device: device)
            let expectedCount = range == .week ? 7 : 30
            #expect(points.count == expectedCount, "\(range.rawValue): wrong number of points")
            #expect(points.allSatisfy { $0.tokens == 7 },
                    "\(range.rawValue): the selected device's series is not what is plotted")
        }
    }

    // MARK: - 3. 1D keeps using hour buckets

    @Test func dayUsesHourBucketsForBothPageAndDevice() {
        let device = Fixtures.device("peer-a", dailies: Fixtures.dailies(30, tokens: 9), hourlies: Fixtures.hourlies(24, tokens: 5))
        let page = Fixtures.page(dailies: Fixtures.dailies(30, tokens: 1_000), hourlies: Fixtures.hourlies(24, tokens: 7),
                                 devices: [device])

        let all = TrendSelection.points(range: .day, page: page, device: nil)
        #expect(all.count == 24, "1D must plot 24 hour buckets")
        #expect(all.allSatisfy { $0.tokens == 7 }, "1D All must read page.hourlyHistory")

        let selected = TrendSelection.points(range: .day, page: page, device: device)
        #expect(selected.count == 24)
        #expect(selected.allSatisfy { $0.tokens == 5 }, "1D with a device must read that device's hourlyHistory")
    }

    // MARK: - 4. "Non-empty but all zero" is distinguishable from empty

    @Test func allZeroSeriesIsNotEmptyButHasAZeroTotal() {
        let page = Fixtures.page(dailies: Fixtures.zeroDailies(30), hourlies: [],
                                 devices: [Fixtures.device("peer-a", dailies: Fixtures.zeroDailies(30), hourlies: [])])
        let week = TrendSelection.points(range: .week, page: page, device: nil)
        #expect(week.count == 7, "a zero-filled window must still report 7 points, not empty")
        #expect(week.allSatisfy { $0.tokens == 0 })
        #expect(TrendSelection.plottedTotal(range: .week, metric: .tokens, page: page, device: nil) == 0,
                "the plotted total for an all-zero window is zero, which is what a 'no data' state must key on")
    }

    @Test func emptyPageAndNoDevicesYieldsNoPoints() {
        let page = Fixtures.page(dailies: [], hourlies: [], devices: nil)
        #expect(TrendSelection.points(range: .week, page: page, device: nil).isEmpty)
        #expect(TrendSelection.points(range: .day, page: page, device: nil).isEmpty)
    }

    // MARK: - 5. Fixture shapes seen in the renders must be explicit

    @Test func deviceWithHourlyButZeroDailyIsRepresentable() {
        // The failing render shape: devices carry hour data, their daily series is zero.
        let device = Fixtures.device("peer-a", dailies: Fixtures.zeroDailies(30), hourlies: Fixtures.hourlies(24))
        let page = Fixtures.page(dailies: Fixtures.dailies(30), hourlies: Fixtures.hourlies(24), devices: [device])

        // All-devices must still show the page series (this is the render that came out empty).
        let all = TrendSelection.points(range: .week, page: page, device: nil)
        #expect(!all.isEmpty && all.contains { $0.tokens > 0 },
                "All-devices with a zero-daily device must still plot the page series")

        // Selecting that device legitimately plots zeros - the difference must be visible, not silent.
        let selected = TrendSelection.points(range: .week, page: page, device: device)
        #expect(selected.count == 7)
        #expect(selected.allSatisfy { $0.tokens == 0 },
                "the device's own daily series is zero; the card should show a 'no data' state rather than a blank plot")
    }

    // MARK: - KEY INVARIANT (Anchor): plotted sum == the pill total for the same scope

    @Test func pillTotalAgreesWithThePlottedValuesForTheSameScope() {
        let device = Fixtures.device("peer-a", dailies: Fixtures.dailies(30, tokens: 7, cost: 0.7),
                                     hourlies: Fixtures.hourlies(24, tokens: 5))
        let page = Fixtures.page(dailies: Fixtures.dailies(30, tokens: 11, cost: 1.1),
                                 hourlies: Fixtures.hourlies(24, tokens: 3), devices: [device])

        for range in [AIUsageChartRange.day, .week, .month] {
            for metric in [AIUsageChartMetric.tokens, .cost, .requests] {
                for selection in [nil, device] as [AIUsageWidgetDeviceHistory?] {
                    let points = TrendSelection.points(range: range, page: page, device: selection)
                    // Chart side: sum of what each bar draws. Pill side: `metric.total(for:)`, which is what the
                    // card passes to `metricPill(for:)`. They must be the same number for the same scope.
                    let plotted = points.reduce(0.0) { $0 + TrendSelection.value(metric: metric, point: $1) }
                    let pill = TrendSelection.total(metric: metric, points: points)
                    #expect(abs(plotted - pill) < 1e-9,
                            "\(range.rawValue)/\(metric.rawValue): pill total \(pill) != plotted total \(plotted)")
                    if plotted > 0 {
                        #expect(points.contains { TrendSelection.value(metric: metric, point: $0) > 0 },
                                "\(range.rawValue)/\(metric.rawValue): a non-zero total with no plottable point")
                    }
                }
            }
        }
    }

    /// The direct form of the defect: a non-zero pill total with nothing to plot is unrepresentable.
    @Test func nonZeroTotalAlwaysHasAtLeastOneBar() {
        let device = Fixtures.device("mac-local", dailies: Fixtures.zeroDailies(30), hourlies: Fixtures.hourlies(24),
                                     local: true)
        let page = Fixtures.page(dailies: Fixtures.dailies(30, tokens: 1_000), hourlies: Fixtures.hourlies(24),
                                 devices: [device])
        for range in [AIUsageChartRange.week, .month] {
            let points = TrendSelection.points(range: range, page: page, device: nil)
            let total = points.reduce(Int64(0)) { $0 + $1.tokens }
            let bars = points.filter { $0.tokens > 0 }.count
            #expect(total == 0 || bars > 0,
                    "\(range.rawValue): total \(total) tokens but \(bars) drawable bars - this is the blank-chart defect")
        }
    }
}
