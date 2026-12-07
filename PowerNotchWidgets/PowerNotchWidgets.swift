//
//  PowerNotchWidgets.swift
//  PowerNotchWidgets
//
//  Interactive Ring-Based Desktop Widgets for PowerNotch AI Usage.
//  Supports .systemSmall, .systemMedium, and .systemLarge: a paging widget that flips between
//  providers, and a single-provider widget whose provider is chosen per placement.
//

import AppIntents
import Charts
import SwiftUI
import WidgetKit

#if WIDGET_PREVIEW_HOST
import AppKit
#endif

// MARK: - Timeline Entries & Providers

struct AIUsageWidgetEntry: TimelineEntry {
    let date: Date
    let payload: AIUsageWidgetPayload?
}

/// Timeline for the paging widget. It has no configuration, so macOS shows no "Edit Widget" item for it.
struct AIUsageTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> AIUsageWidgetEntry {
        AIUsageWidgetEntry(date: Date(), payload: AIUsageWidgetPayload.sample)
    }

    func getSnapshot(in context: Context, completion: @escaping (AIUsageWidgetEntry) -> Void) {
        let payload = AIUsageWidgetStore.loadPayload()
        completion(AIUsageWidgetEntry(
            date: Date(),
            payload: payload ?? (context.isPreview ? AIUsageWidgetPayload.sample : nil)
        ))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<AIUsageWidgetEntry>) -> Void) {
        let now = Date()
        let entry = AIUsageWidgetEntry(date: now, payload: AIUsageWidgetStore.loadPayload())
        completion(Timeline(entries: [entry], policy: .after(AIUsageWidgetTimelinePolicy.nextUpdate(after: now))))
    }
}

struct AIUsageSingleProviderWidgetEntry: TimelineEntry {
    let date: Date
    let payload: AIUsageWidgetPayload?
    /// Provider chosen in "Edit Widget". `nil` means not chosen yet; the first provider is shown.
    let configuredProviderID: String?

    var selection: AIUsageWidgetSingleProviderSelection {
        AIUsageWidgetSingleProviderSelection.resolve(
            in: payload?.providers ?? [],
            configuredProviderID: configuredProviderID
        )
    }
}

/// Timeline for the single-provider widget, configured per placement like the World Clock widget.
struct AIUsageSingleProviderTimelineProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> AIUsageSingleProviderWidgetEntry {
        AIUsageSingleProviderWidgetEntry(
            date: Date(), payload: AIUsageWidgetPayload.sample, configuredProviderID: nil
        )
    }

    func snapshot(for configuration: AIUsageSingleProviderConfigurationIntent, in context: Context) async -> AIUsageSingleProviderWidgetEntry {
        let configuredProviderID = configuration.provider?.id
        let sample = context.isPreview && configuredProviderID == nil ? AIUsageWidgetPayload.sample : nil
        return AIUsageSingleProviderWidgetEntry(
            date: Date(),
            payload: AIUsageWidgetStore.loadPayload() ?? sample,
            configuredProviderID: configuredProviderID
        )
    }

    func timeline(for configuration: AIUsageSingleProviderConfigurationIntent, in context: Context) async -> Timeline<AIUsageSingleProviderWidgetEntry> {
        let now = Date()
        let entry = AIUsageSingleProviderWidgetEntry(
            date: now, payload: AIUsageWidgetStore.loadPayload(),
            configuredProviderID: configuration.provider?.id
        )
        return Timeline(entries: [entry], policy: .after(AIUsageWidgetTimelinePolicy.nextUpdate(after: now)))
    }
}

private enum AIUsageWidgetTimelinePolicy {
    /// Refresh periodically so relative reset countdowns ("2h 14m") stay accurate on the desktop.
    static func nextUpdate(after now: Date) -> Date {
        Calendar.current.date(byAdding: .minute, value: 5, to: now) ?? now.addingTimeInterval(300)
    }
}

// MARK: - Widget Definitions

struct PowerNotchAIUsageWidget: Widget {
    let kind: String = AIUsageWidgetConstants.widgetKind

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: AIUsageTimelineProvider()) { entry in
            AIUsageWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("AI Usage")
        .description("Monitor each configured AI provider with concentric usage rings and interactive page navigation.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

struct PowerNotchAIUsageSingleProviderWidget: Widget {
    let kind: String = AIUsageWidgetConstants.singleProviderWidgetKind

    var body: some WidgetConfiguration {
        AppIntentConfiguration(
            kind: kind,
            intent: AIUsageSingleProviderConfigurationIntent.self,
            provider: AIUsageSingleProviderTimelineProvider()
        ) { entry in
            AIUsageSingleProviderWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("AI Provider")
        .description("Show one AI provider. Add several and choose a different provider for each in Edit Widget.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

private func widgetFamilyKey(_ family: WidgetFamily) -> String {
    switch family {
    case .systemSmall: return "small"
    case .systemMedium: return "medium"
    case .systemLarge: return "large"
    default: return "other"
    }
}

// MARK: - Entry Views

struct AIUsageWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.colorScheme) private var colorScheme

    let entry: AIUsageWidgetEntry

    var body: some View {
        // The paging widget is unconfigurable, so it always uses the Automatic (per-family) scope.
        let scopeKey = widgetFamilyKey(family)
        let providers = entry.payload?.providers ?? []
        let resolved = AIUsageWidgetStore.resolvePage(in: providers, scopeKey: scopeKey)

        Group {
            if let resolved {
                AIUsageProviderPageFamilyView(
                    family: family,
                    page: resolved.page,
                    allProviders: providers,
                    pageIndex: resolved.index,
                    totalPages: resolved.total,
                    scopeKey: scopeKey,
                    payload: entry.payload,
                    referenceDate: entry.date
                )
            } else {
                EmptyProvidersWidgetView(family: family)
            }
        }
        .containerBackground(for: .widget) {
            WidgetAmbientBackground(
                accentColor: resolved?.page.accentColor ?? .accentColor,
                renderingMode: renderingMode,
                colorScheme: colorScheme
            )
        }
    }
}

struct AIUsageSingleProviderWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.colorScheme) private var colorScheme

    let entry: AIUsageSingleProviderWidgetEntry

    var body: some View {
        let content = AIUsageSingleProviderWidgetContent(family: family, entry: entry, selection: entry.selection)
        content
            .containerBackground(for: .widget) {
                WidgetAmbientBackground(
                    accentColor: content.accentColor,
                    renderingMode: renderingMode,
                    colorScheme: colorScheme
                )
            }
    }
}

private struct AIUsageSingleProviderWidgetContent: View {
    let family: WidgetFamily
    let entry: AIUsageSingleProviderWidgetEntry
    let selection: AIUsageWidgetSingleProviderSelection

    var accentColor: Color {
        if case let .page(page) = selection { return page.accentColor }
        return .accentColor
    }

    var body: some View {
        switch selection {
        case let .page(page):
            AIUsageProviderPageFamilyView(
                family: family,
                page: page,
                allProviders: [page],
                pageIndex: 0,
                totalPages: 1,
                scopeKey: AIUsageWidgetSingleProviderSelection.scopeKey(
                    familyKey: widgetFamilyKey(family), providerID: page.id
                ),
                payload: entry.payload,
                referenceDate: entry.date
            )
        case .noProviders:
            EmptyProvidersWidgetView(family: family)
        case .unavailable:
            UnavailableProviderWidgetView(family: family)
        }
    }
}

/// Renders one provider page at the current widget family. Paging controls only appear when `totalPages > 1`.
private struct AIUsageProviderPageFamilyView: View {
    let family: WidgetFamily
    let page: AIUsageWidgetProviderPage
    let allProviders: [AIUsageWidgetProviderPage]
    let pageIndex: Int
    let totalPages: Int
    let scopeKey: String
    let payload: AIUsageWidgetPayload?
    let referenceDate: Date

    var body: some View {
        let showRemaining = payload?.showRemainingPercent ?? true
        let updatedAt = page.updatedAt ?? payload?.updatedAt

        switch family {
        case .systemSmall:
            SmallProviderPageView(
                page: page,
                allProviders: allProviders,
                pageIndex: pageIndex,
                totalPages: totalPages,
                scopeKey: scopeKey,
                showRemaining: showRemaining,
                referenceDate: referenceDate
            )
        case .systemLarge:
            LargeProviderPageView(
                page: page,
                allProviders: allProviders,
                pageIndex: pageIndex,
                totalPages: totalPages,
                scopeKey: scopeKey,
                showRemaining: showRemaining,
                selectedChartMetric: AIUsageWidgetStore.selectedChartMetric(scopeKey: scopeKey),
                selectedChartRange: AIUsageWidgetStore.selectedChartRange(scopeKey: scopeKey),
                selectedChartDeviceID: AIUsageWidgetStore.selectedChartDeviceID(scopeKey: scopeKey),
                updatedAt: updatedAt,
                referenceDate: referenceDate
            )
        default:
            MediumProviderPageView(
                page: page,
                allProviders: allProviders,
                pageIndex: pageIndex,
                totalPages: totalPages,
                scopeKey: scopeKey,
                showRemaining: showRemaining,
                selectedChartRange: AIUsageWidgetStore.selectedChartRange(scopeKey: scopeKey),
                updatedAt: updatedAt,
                referenceDate: referenceDate
            )
        }
    }
}

// MARK: - Ambient Background

private struct WidgetAmbientBackground: View {
    let accentColor: Color
    let renderingMode: WidgetRenderingMode
    let colorScheme: ColorScheme

    var body: some View {
        if renderingMode == .fullColor {
            ZStack {
                (colorScheme == .dark
                    ? Color(red: 0.08, green: 0.09, blue: 0.11)
                    : Color(red: 0.96, green: 0.97, blue: 0.99))

                RadialGradient(
                    colors: [
                        accentColor.opacity(colorScheme == .dark ? 0.22 : 0.12),
                        accentColor.opacity(colorScheme == .dark ? 0.05 : 0.02),
                        .clear
                    ],
                    center: .topLeading,
                    startRadius: 12,
                    endRadius: 230
                )
            }
        } else {
            Color.clear
        }
    }
}

// MARK: - Small Widget (Single Provider Page)

private struct SmallProviderPageView: View {
    let page: AIUsageWidgetProviderPage
    let allProviders: [AIUsageWidgetProviderPage]
    let pageIndex: Int
    let totalPages: Int
    let scopeKey: String
    let showRemaining: Bool
    let referenceDate: Date

    var body: some View {
        VStack(spacing: 6) {
            // Top bar: Provider badge + shortName + compact page arrows
            HStack(spacing: 5) {
                ProviderHeaderBadge(page: page, iconSize: 10.5, boxSize: 18)

                Text(page.shortName)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                Spacer(minLength: 2)

                if totalPages > 1 {
                    HStack(spacing: 3) {
                        Button(intent: AIUsageWidgetTurnPageIntent(step: -1, scopeKey: scopeKey)) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(.secondary)
                                .frame(width: 17, height: 17)
                                .background(Circle().fill(Color.primary.opacity(0.08)))
                        }
                        .buttonStyle(.plain)

                        Button(intent: AIUsageWidgetTurnPageIntent(step: 1, scopeKey: scopeKey)) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(.secondary)
                                .frame(width: 17, height: 17)
                                .background(Circle().fill(Color.primary.opacity(0.08)))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Spacer(minLength: 0)

            // Main ring showcase
            if page.ringGroups.count == 1, let group = page.ringGroups.first {
                VStack(spacing: 5) {
                    WidgetRingGroupGauge(
                        page: page,
                        group: group,
                        size: 76,
                        outerLineWidth: 7,
                        innerLineWidth: 5.5,
                        ringGap: 3.5,
                        showRemaining: showRemaining,
                        showCenterSubtitle: true
                    )

                    smallSingleGroupFooter(group: group)
                }
            } else if page.ringGroups.count > 1 {
                let visibleGroups = Array(page.ringGroups.prefix(3))
                let ringDiameter: CGFloat = visibleGroups.count == 2 ? 54 : 42
                HStack(spacing: visibleGroups.count == 2 ? 12 : 6) {
                    ForEach(visibleGroups) { group in
                        VStack(spacing: 3) {
                            WidgetRingGroupGauge(
                                page: page,
                                group: group,
                                size: ringDiameter,
                                outerLineWidth: visibleGroups.count == 2 ? 5.2 : 4.2,
                                innerLineWidth: visibleGroups.count == 2 ? 4.0 : 3.2,
                                ringGap: visibleGroups.count == 2 ? 2.6 : 2.0,
                                showRemaining: showRemaining,
                                showCenterSubtitle: false
                            )
                            Text(group.label)
                                .font(.system(size: 9, weight: .semibold, design: .rounded))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.65)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                .padding(.vertical, 4)

                if let reset = page.ringGroups.first?.outerWindow.resetCountdownText(referenceDate: referenceDate) {
                    Text("Resets in \(reset)")
                        .font(.system(size: 9, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if let balance = page.balance {
                    Text(balance.compactFormattedRemaining)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(page.accentColor)
                        .lineLimit(1)
                }
            } else if let balance = page.balance {
                VStack(spacing: 4) {
                    Text(balance.periodLabel ?? "Balance")
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Text(balance.formattedRemaining)
                        .font(.system(size: 24, weight: .bold, design: .monospaced))
                        .foregroundStyle(.primary)
                        .contentTransition(.numericText())
                        .lineLimit(1)
                        .minimumScaleFactor(0.55)

                    if let breakdown = balance.formattedBreakdown {
                        Text(breakdown)
                            .font(.system(size: 9.5, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                    } else if let note = page.statusNote, !note.isEmpty {
                        Text(note)
                            .font(.system(size: 9.5, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                    }
                }
                .padding(.horizontal, 4)
            } else {
                ProviderEmptyDataView(page: page, compact: true)
            }

            Spacer(minLength: 0)

            // Bottom page indicator dots
            if totalPages > 1 {
                PageDotsBar(
                    providers: allProviders,
                    activeIndex: pageIndex,
                    activeColor: page.accentColor,
                    scopeKey: scopeKey,
                    interactive: false
                )
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func smallSingleGroupFooter(group: AIUsageWidgetRingGroup) -> some View {
        if let inner = group.innerWindow {
            let outerPct = Int(group.outerWindow.displayPercent(showRemaining: showRemaining).rounded())
            let innerPct = Int(inner.displayPercent(showRemaining: showRemaining).rounded())
            HStack(spacing: 8) {
                HStack(spacing: 3) {
                    Circle()
                        .fill(page.outerRingColor(for: group.outerWindow))
                        .frame(width: 5, height: 5)
                    Text("5h \(outerPct)%")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.primary.opacity(0.86))
                }
                HStack(spacing: 3) {
                    Circle()
                        .fill(page.innerRingColor(for: inner))
                        .frame(width: 5, height: 5)
                    Text("7d \(innerPct)%")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
        } else if let reset = group.outerWindow.resetCountdownText(referenceDate: referenceDate) {
            Text("\(group.label) · \(reset)")
                .font(.system(size: 9.5, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        } else if let balance = page.balance {
            Text(balance.compactFormattedRemaining)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(page.accentColor)
                .lineLimit(1)
        }
    }
}

// MARK: - Medium Widget (Single Provider Page — Ring Hero + Breakdown)

private struct MediumProviderPageView: View {
    let page: AIUsageWidgetProviderPage
    let allProviders: [AIUsageWidgetProviderPage]
    let pageIndex: Int
    let totalPages: Int
    let scopeKey: String
    let showRemaining: Bool
    let selectedChartRange: AIUsageChartRange
    let updatedAt: Date?
    let referenceDate: Date

    var body: some View {
        VStack(spacing: 8) {
            // Top bar
            HStack(spacing: 6) {
                ProviderHeaderBadge(page: page, iconSize: 12, boxSize: 22)

                Text(page.displayName)
                    .font(.system(size: 13.5, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .layoutPriority(1)

                if let plan = page.planName, !plan.isEmpty {
                    Text(plan)
                        .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(page.accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(page.accentColor.opacity(0.16)))
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                // Refresh trigger
                Button(intent: AIUsageWidgetRefreshIntent()) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(Color.primary.opacity(0.08)))
                }
                .buttonStyle(.plain)

                if totalPages > 1 {
                    PaginationControlPill(
                        pageIndex: pageIndex,
                        totalPages: totalPages,
                        scopeKey: scopeKey
                    )
                }
            }

            // Center content
            if page.ringGroups.count == 1, let group = page.ringGroups.first {
                HStack(spacing: 14) {
                    WidgetRingGroupGauge(
                        page: page,
                        group: group,
                        size: 86,
                        outerLineWidth: 8,
                        innerLineWidth: 6.2,
                        ringGap: 4,
                        showRemaining: showRemaining,
                        showCenterSubtitle: true
                    )

                    VStack(alignment: .leading, spacing: 7) {
                        WindowMetricRow(
                            window: group.outerWindow,
                            dotColor: page.outerRingColor(for: group.outerWindow),
                            showRemaining: showRemaining,
                            referenceDate: referenceDate
                        )

                        if let inner = group.innerWindow {
                            WindowMetricRow(
                                window: inner,
                                dotColor: page.innerRingColor(for: inner),
                                showRemaining: showRemaining,
                                referenceDate: referenceDate
                            )
                        }

                        if let balance = page.balance {
                            HStack(spacing: 5) {
                                Image(systemName: "creditcard.fill")
                                    .font(.system(size: 9))
                                    .foregroundStyle(page.accentColor)
                                Text(balance.formattedRemaining)
                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(page.accentColor.opacity(0.14)))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: .infinity)
            } else if page.ringGroups.count > 1 {
                let visibleGroups = Array(page.ringGroups.prefix(4))
                let ringSize: CGFloat = visibleGroups.count <= 3 ? 64 : 54
                HStack(spacing: visibleGroups.count <= 3 ? 12 : 8) {
                    ForEach(visibleGroups) { group in
                        VStack(spacing: 4) {
                            WidgetRingGroupGauge(
                                page: page,
                                group: group,
                                size: ringSize,
                                outerLineWidth: visibleGroups.count <= 3 ? 6.0 : 5.0,
                                innerLineWidth: visibleGroups.count <= 3 ? 4.6 : 3.8,
                                ringGap: visibleGroups.count <= 3 ? 3.0 : 2.5,
                                showRemaining: showRemaining,
                                showCenterSubtitle: false
                            )

                            Text(group.label)
                                .font(.system(size: 10, weight: .semibold, design: .rounded))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.68)

                            if let inner = group.innerWindow {
                                let oPct = Int(group.outerWindow.displayPercent(showRemaining: showRemaining).rounded())
                                let iPct = Int(inner.displayPercent(showRemaining: showRemaining).rounded())
                                Text("5h \(oPct)% · 7d \(iPct)%")
                                    .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                            } else if let reset = group.outerWindow.resetCountdownText(referenceDate: referenceDate) {
                                Text(reset)
                                    .font(.system(size: 8.5, weight: .medium, design: .rounded))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                .frame(maxHeight: .infinity)
            } else if let balance = page.balance {
                MediumBalanceTrendView(
                    page: page,
                    balance: balance,
                    selectedRange: selectedChartRange,
                    scopeKey: scopeKey
                )
            } else {
                ProviderEmptyDataView(page: page, compact: false)
                    .frame(maxHeight: .infinity)
            }

            // Bottom strip: interactive page dots + legend / updated timestamp
            HStack(spacing: 6) {
                if totalPages > 1 {
                    PageDotsBar(
                        providers: allProviders,
                        activeIndex: pageIndex,
                        activeColor: page.accentColor,
                        scopeKey: scopeKey,
                        interactive: true
                    )
                } else if let acct = page.accountLabel, !acct.isEmpty {
                    Text(acct)
                        .font(.system(size: 9.5, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if page.ringGroups.contains(where: { $0.isDual }) {
                    Text("Outer 5h · Inner 7d")
                        .font(.system(size: 9, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary.opacity(0.85))
                }

                if let updatedAt {
                    Text("· \(RelativeTimeFormatter.short(from: updatedAt, now: referenceDate))")
                        .font(.system(size: 9, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary.opacity(0.85))
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct MediumBalanceTrendView: View {
    let page: AIUsageWidgetProviderPage
    let balance: AIUsageWidgetBalance
    let selectedRange: AIUsageChartRange
    let scopeKey: String

    var body: some View {
        let metric = AIUsageChartMetric.mediumBalanceTrend
        let device = AIUsageWidgetDeviceSelection.selectedDevice(
            AIUsageWidgetStore.selectedChartDeviceID(scopeKey: scopeKey),
            in: page.deviceHistories ?? []
        )
        let history = selectedRange.points(for: page, device: device)
        let maxValue = metric.maximum(in: history)

        if maxValue > 0 {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    rangeControl
                    Spacer(minLength: 4)
                    Text(balance.formattedRemaining)
                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                        .truncationMode(.tail)
                }

                WidgetTrendChart(
                    history: history,
                    selectedMetric: metric,
                    selectedRange: selectedRange,
                    costCurrencySymbol: device == nil ? page.costCurrencySymbol : "≈$",
                    seriesColor: widgetTrendColor(for: metric, page: page),
                    maxValue: maxValue,
                    minimumHeight: 44
                )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(0.045))
            )
        } else {
            balanceCard
        }
    }

    private var rangeControl: some View {
        WidgetTrendRangeControl(selectedRange: selectedRange, accentColor: page.accentColor, scopeKey: scopeKey)
    }

    private var balanceCard: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(balance.periodLabel ?? "Available Balance")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                rangeControl
            }

            Text(balance.formattedRemaining)
                .font(.system(size: 30, weight: .bold, design: .monospaced))
                .foregroundStyle(.primary)
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.55)

            if let breakdown = balance.formattedBreakdown {
                Text(breakdown)
                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else if let note = page.statusNote, !note.isEmpty {
                Text(note)
                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
    }
}

// MARK: - Large Widget (Upper Rings + Lower 30-Day Trend Chart + Provider Switcher)

private struct LargeProviderPageView: View {
    let page: AIUsageWidgetProviderPage
    let allProviders: [AIUsageWidgetProviderPage]
    let pageIndex: Int
    let totalPages: Int
    let scopeKey: String
    let showRemaining: Bool
    let selectedChartMetric: AIUsageChartMetric
    let selectedChartRange: AIUsageChartRange
    var selectedChartDeviceID: String? = nil
    let updatedAt: Date?
    let referenceDate: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            // Top bar
            HStack(alignment: .center, spacing: 8) {
                ProviderHeaderBadge(page: page, iconSize: 13.5, boxSize: 24)

                VStack(alignment: .leading, spacing: 1) {
                    Text(page.displayName)
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .layoutPriority(1)

                    HStack(spacing: 5) {
                        if let plan = page.planName, !plan.isEmpty {
                            Text(plan)
                                .font(.system(size: 8.5, weight: .semibold, design: .rounded))
                                .foregroundStyle(page.accentColor)
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(page.accentColor.opacity(0.16)))
                                .lineLimit(1)
                        } else if let src = page.sourceLabel, !src.isEmpty {
                            Text(src)
                                .font(.system(size: 8.5, weight: .medium, design: .rounded))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        if let updatedAt {
                            Text("Updated \(RelativeTimeFormatter.short(from: updatedAt, now: referenceDate))")
                                .font(.system(size: 8.5, weight: .medium, design: .rounded))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }

                Spacer(minLength: 4)

                Button(intent: AIUsageWidgetRefreshIntent()) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 21, height: 21)
                        .background(Circle().fill(Color.primary.opacity(0.08)))
                }
                .buttonStyle(.plain)

                if totalPages > 1 {
                    PaginationControlPill(
                        pageIndex: pageIndex,
                        totalPages: totalPages,
                        scopeKey: scopeKey
                    )
                }
            }

            // Upper Section: Compact Rings (or Direct Numeric Balance — Zero Duplication)
            largeUpperQuotaSection

            // Lower Section: Tokens / Spend / Requests Trend
            LargeTrendCard(
                page: page,
                selectedMetric: selectedChartMetric,
                selectedRange: selectedChartRange,
                selectedDeviceID: selectedChartDeviceID,
                scopeKey: scopeKey
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .layoutPriority(1)

            // Bottom Interactive Provider Selector Dock
            if totalPages > 1 {
                LargeProviderSwitcherBar(
                    providers: allProviders,
                    activeID: page.id,
                    scopeKey: scopeKey
                )
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private var largeUpperQuotaSection: some View {
        if page.ringGroups.count == 1, let group = page.ringGroups.first {
            HStack(spacing: 12) {
                WidgetRingGroupGauge(
                    page: page,
                    group: group,
                    size: 64,
                    outerLineWidth: 6.2,
                    innerLineWidth: 4.8,
                    ringGap: 3.0,
                    showRemaining: showRemaining,
                    showCenterSubtitle: true
                )

                VStack(alignment: .leading, spacing: 4.5) {
                    // Outer ring metadata (percentage already centered in ring -> show label + reset)
                    HStack(spacing: 5) {
                        Circle()
                            .fill(page.outerRingColor(for: group.outerWindow))
                            .frame(width: 6, height: 6)
                            .widgetAccentable()
                        Text(group.outerWindow.label)
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if let reset = group.outerWindow.resetCountdownText(referenceDate: referenceDate) {
                            Text(reset)
                                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else {
                            Text("Outer")
                                .font(.system(size: 9, weight: .medium, design: .rounded))
                                .foregroundStyle(.secondary)
                        }
                    }

                    // Inner ring metadata (only shown when dual ring exists -> unique inner % + reset)
                    if let inner = group.innerWindow {
                        let innerPct = Int(inner.displayPercent(showRemaining: showRemaining).rounded())
                        HStack(spacing: 5) {
                            Circle()
                                .fill(page.innerRingColor(for: inner))
                                .frame(width: 6, height: 6)
                                .widgetAccentable()
                            Text(inner.label)
                                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if let reset = inner.resetCountdownText(referenceDate: referenceDate) {
                                Text(reset)
                                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Text("\(innerPct)%")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(.primary)
                                .contentTransition(.numericText())
                                .lineLimit(1)
                        }
                    } else if let detail = group.outerWindow.detailText, !detail.isEmpty {
                        Text(detail)
                            .font(.system(size: 9.5, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    if let balance = page.balance {
                        HStack(spacing: 4) {
                            Image(systemName: "creditcard.fill")
                                .font(.system(size: 8.5))
                                .foregroundStyle(page.accentColor)
                            Text(balance.formattedRemaining)
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(.primary)
                            if let breakdown = balance.formattedBreakdown {
                                Text("· \(breakdown)")
                                    .font(.system(size: 9, weight: .medium, design: .rounded))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(page.accentColor.opacity(0.14)))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(Color.primary.opacity(0.045))
            )
        } else if page.ringGroups.count == 2 {
            HStack(spacing: 8) {
                ForEach(Array(page.ringGroups.enumerated()), id: \.element.id) { index, group in
                    if index > 0 {
                        Rectangle()
                            .fill(Color.primary.opacity(0.08))
                            .frame(width: 0.5, height: 34)
                    }
                    HStack(spacing: 8) {
                        WidgetRingGroupGauge(
                            page: page,
                            group: group,
                            size: 56,
                            outerLineWidth: 5.4,
                            innerLineWidth: 4.2,
                            ringGap: 2.6,
                            showRemaining: showRemaining,
                            showCenterSubtitle: false
                        )

                        VStack(alignment: .leading, spacing: 2.5) {
                            Text(group.label)
                                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.72)

                            if let inner = group.innerWindow {
                                let iPct = Int(inner.displayPercent(showRemaining: showRemaining).rounded())
                                HStack(spacing: 3) {
                                    Circle()
                                        .fill(page.innerRingColor(for: inner))
                                        .frame(width: 4.5, height: 4.5)
                                        .widgetAccentable()
                                    Text("7d \(iPct)%")
                                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            } else if let reset = group.outerWindow.resetCountdownText(referenceDate: referenceDate) {
                                Text(reset)
                                    .font(.system(size: 9, weight: .medium, design: .rounded))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(Color.primary.opacity(0.045))
            )
        } else if page.ringGroups.count > 2 {
            let visibleGroups = Array(page.ringGroups.prefix(4))
            let ringSize: CGFloat = visibleGroups.count == 3 ? 48 : 44
            HStack(spacing: visibleGroups.count == 3 ? 10 : 6) {
                ForEach(visibleGroups) { group in
                    VStack(spacing: 2) {
                        WidgetRingGroupGauge(
                            page: page,
                            group: group,
                            size: ringSize,
                            outerLineWidth: visibleGroups.count == 3 ? 4.6 : 4.2,
                            innerLineWidth: visibleGroups.count == 3 ? 3.6 : 3.2,
                            ringGap: visibleGroups.count == 3 ? 2.2 : 2.0,
                            showRemaining: showRemaining,
                            showCenterSubtitle: false
                        )

                        Text(group.label)
                            .font(.system(size: 9.5, weight: .bold, design: .rounded))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.68)

                        // Zero duplication: outer % is inside the ring; show only inner 7d % or reset countdown
                        if let inner = group.innerWindow {
                            let iPct = Int(inner.displayPercent(showRemaining: showRemaining).rounded())
                            HStack(spacing: 3) {
                                Circle()
                                    .fill(page.innerRingColor(for: inner))
                                    .frame(width: 4.5, height: 4.5)
                                    .widgetAccentable()
                                Text("7d \(iPct)%")
                                    .font(.system(size: 8, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        } else if let reset = group.outerWindow.resetCountdownText(referenceDate: referenceDate) {
                            Text(reset)
                                .font(.system(size: 8, weight: .medium, design: .rounded))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(Color.primary.opacity(0.045))
            )
        } else if let balance = page.balance {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(balance.periodLabel ?? "Available Balance")
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)

                    Text(balance.formattedRemaining)
                        .font(.system(size: 24, weight: .bold, design: .monospaced))
                        .foregroundStyle(.primary)
                        .contentTransition(.numericText())
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)

                    if let breakdown = balance.formattedBreakdown {
                        Text(breakdown)
                            .font(.system(size: 9.5, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if let note = page.statusNote, !note.isEmpty {
                        Text(note)
                            .font(.system(size: 9.5, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(Color.primary.opacity(0.045))
            )
        } else {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .stroke(page.accentColor.opacity(0.28), style: StrokeStyle(lineWidth: 3, dash: [3.5, 3.5]))
                        .frame(width: 36, height: 36)
                    WidgetProviderBrandIcon(
                        iconAssetName: page.iconAssetName,
                        symbolName: page.symbolName,
                        size: 15
                    )
                    .foregroundStyle(page.accentColor.opacity(0.85))
                    .widgetAccentable()
                }

                Text(page.errorMessage ?? page.statusNote ?? "Waiting for data…")
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(2)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(Color.primary.opacity(0.045))
            )
        }
    }
}

// MARK: - Large Widget Trend Card

private struct LargeTrendCard: View {
    let page: AIUsageWidgetProviderPage
    let selectedMetric: AIUsageChartMetric
    let selectedRange: AIUsageChartRange
    let selectedDeviceID: String?
    let scopeKey: String

    private var deviceHistories: [AIUsageWidgetDeviceHistory] { page.deviceHistories ?? [] }

    private var selectedDevice: AIUsageWidgetDeviceHistory? {
        AIUsageWidgetDeviceSelection.selectedDevice(
            selectedDeviceID, in: deviceHistories
        )
    }

    private var costCurrencySymbol: String {
        selectedDevice == nil ? page.costCurrencySymbol : "≈$"
    }

    private var activeSeriesColor: Color {
        widgetTrendColor(for: selectedMetric, page: page)
    }

    var body: some View {
        let history = selectedRange.points(for: page, device: selectedDevice)
        let maxValue = selectedMetric.maximum(in: history)
        let hasData = maxValue > 0

        VStack(alignment: .leading, spacing: 6) {
            // Keep the range controls together when a device name is long.
            HStack(spacing: 6) {
                HStack(spacing: 6) {
                    Text("Trend")
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    WidgetTrendRangeControl(selectedRange: selectedRange, accentColor: page.accentColor, scopeKey: scopeKey)
                }
                .layoutPriority(1)

                Spacer(minLength: 4)

                if !deviceHistories.isEmpty {
                    devicePill
                }
            }

            // 3 Interactive Metric Switcher Pills (Single-row compact chips)
            HStack(spacing: 4) {
                ForEach(AIUsageChartMetric.allCases) { metric in
                    metricPill(for: metric, history: history)
                }
            }

            if hasData {
                WidgetTrendChart(
                    history: history,
                    selectedMetric: selectedMetric,
                    selectedRange: selectedRange,
                    costCurrencySymbol: costCurrencySymbol,
                    seriesColor: activeSeriesColor,
                    maxValue: maxValue
                )
            } else {
                ZStack {
                    // Subtle flat baseline
                    VStack(spacing: 0) {
                        Spacer()
                        Rectangle()
                            .fill(activeSeriesColor.opacity(0.22))
                            .frame(height: 1)
                            .padding(.bottom, 16)
                    }

                    VStack(spacing: 3) {
                        Image(systemName: "chart.xyaxis.line")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.secondary.opacity(0.7))
                        Text("No \(selectedRange.totalLabel) \(selectedMetric.shortLabel.lowercased()) yet")
                            .font(.system(size: 10, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
    }

    private var devicePill: some View {
        let label = selectedDevice.map { $0.isLocal ? "This Mac" : $0.displayName } ?? "All devices"
        let nextID = AIUsageWidgetDeviceSelection.nextDeviceID(after: selectedDevice?.deviceID, in: deviceHistories)
        return Button(intent: AIUsageWidgetSelectChartDeviceIntent(deviceID: nextID, scopeKey: scopeKey)) {
            HStack(spacing: 3) {
                Text(label)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.right")
                    .font(.system(size: 6.5, weight: .semibold))
            }
            .font(.system(size: 8.5, weight: .medium, design: .rounded))
            .foregroundStyle(.primary)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 3.5)
            .background(Capsule().fill(Color.primary.opacity(0.08)))
            .frame(maxWidth: 95, alignment: .trailing)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Trend device: \(label)")
        .accessibilityHint("Switches to the next device")
    }

    @ViewBuilder
    private func metricPill(for metric: AIUsageChartMetric, history: [AIUsageWidgetDailyPoint]) -> some View {
        let isActive = metric == selectedMetric
        let tint = widgetTrendColor(for: metric, page: page)
        let totalText = formattedRangeTotal(for: metric, history: history)

        Button(intent: AIUsageWidgetSelectChartMetricIntent(metric: metric, scopeKey: scopeKey)) {
            HStack(spacing: 3) {
                Circle()
                    .fill(isActive ? tint : tint.opacity(0.55))
                    .frame(width: 4.5, height: 4.5)
                    .widgetAccentable()
                Text(metric.shortLabel)
                    .font(.system(size: 8.5, weight: isActive ? .semibold : .medium, design: .rounded))
                    .foregroundStyle(isActive ? Color.primary : Color.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 2)
                Text(totalText)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(isActive ? Color.primary : Color.primary.opacity(0.75))
                    .lineLimit(1)
                    .minimumScaleFactor(0.68)
                    .layoutPriority(1)
            }
            .padding(.horizontal, 6.5)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isActive ? tint.opacity(0.16) : Color.primary.opacity(0.05))
                    .overlay {
                        if isActive {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(tint.opacity(0.50), lineWidth: 0.85)
                        }
                    }
            )
        }
        .buttonStyle(.plain)
    }

    /// Totals follow the selected range, so a 1D pill never advertises a 30-day number.
    private func formattedRangeTotal(for metric: AIUsageChartMetric, history: [AIUsageWidgetDailyPoint]) -> String {
        let total = metric.total(for: history)
        switch metric {
        case .tokens, .requests:
            return total > 0 ? WidgetTrendChart.formatCompactCount(total) : "—"
        case .cost:
            return total > 0.0001 ? formatCompactCurrency(total, symbol: costCurrencySymbol) : "—"
        }
    }

    private func formatCompactCurrency(_ value: Double, symbol: String) -> String {
        if value >= 1000 {
            return String(format: "%@%.1fK", symbol, value / 1000)
        } else if value >= 100 {
            return String(format: "%@%.0f", symbol, value)
        } else if value >= 10 {
            return String(format: "%@%.1f", symbol, value)
        } else if value >= 0.01 {
            return String(format: "%@%.2f", symbol, value)
        }
        return String(format: "%@0", symbol)
    }
}

// MARK: - Shared Widget Trend

private func widgetTrendColor(for metric: AIUsageChartMetric, page: AIUsageWidgetProviderPage) -> Color {
    switch metric {
    case .tokens: return page.accentColor
    case .cost: return Color(red: 0.96, green: 0.64, blue: 0.22)
    case .requests: return page.baseInnerColor
    }
}

private struct WidgetTrendRangeControl: View {
    let selectedRange: AIUsageChartRange
    let accentColor: Color
    let scopeKey: String

    var body: some View {
        HStack(spacing: 1.5) {
            ForEach(AIUsageChartRange.allCases) { range in
                rangePill(range)
            }
        }
        .padding(1.5)
        .background(Capsule().fill(Color.primary.opacity(0.06)))
        .fixedSize()
    }

    @ViewBuilder
    private func rangePill(_ range: AIUsageChartRange) -> some View {
        let isActive = range == selectedRange
        Button(intent: AIUsageWidgetSelectChartRangeIntent(range: range, scopeKey: scopeKey)) {
            Text(range.shortLabel)
                .font(.system(size: 8.5, weight: isActive ? .bold : .medium, design: .rounded))
                .foregroundStyle(isActive ? Color.primary : Color.secondary)
                .padding(.horizontal, 5.5)
                .padding(.vertical, 2)
                .background(
                    Capsule()
                        .fill(isActive ? accentColor.opacity(0.24) : Color.clear)
                        .overlay {
                            if isActive {
                                Capsule().strokeBorder(accentColor.opacity(0.5), lineWidth: 0.6)
                            }
                        }
                )
        }
        .buttonStyle(.plain)
    }
}

private struct WidgetTrendChart: View {
    let history: [AIUsageWidgetDailyPoint]
    let selectedMetric: AIUsageChartMetric
    let selectedRange: AIUsageChartRange
    let costCurrencySymbol: String
    let seriesColor: Color
    let maxValue: Double
    var minimumHeight: CGFloat = 56

    private struct IndexedPoint: Identifiable {
        let id: String
        let index: Double
        let shortDateLabel: String
        let value: Double
    }

    private func chartPoints(for history: [AIUsageWidgetDailyPoint]) -> [IndexedPoint] {
        history.enumerated().map { idx, pt in
            IndexedPoint(
                // Older local-only payloads can contain the same key twice on a fall-back day.
                id: pt.absoluteHourKey ?? "\(idx):\(pt.id)",
                index: Double(idx),
                shortDateLabel: pt.shortDateLabel,
                value: selectedMetric.value(for: pt)
            )
        }
    }

    var body: some View {
        let points = chartPoints(for: history)
        let yUpper = niceUpperBound(maxValue)
        let midIndex = points.count / 2
        let lastIndex = max(0, points.count - 1)
        let xTickIndices: [Int] = {
            if points.count <= 1 { return [0] }
            if points.count == 2 { return [0, 1] }
            return [0, midIndex, lastIndex]
        }()
        let seriesLabel = selectedMetric.shortLabel
        GeometryReader { proxy in
            let yTickValues: [Double] = proxy.size.height >= 64 ? [0, yUpper * 0.5, yUpper] : [0, yUpper]
            // A ratio mark can collapse on a continuous axis. Leave room for the trailing labels.
            let barWidth = max(1, (proxy.size.width - 30) * 0.7 / CGFloat(max(1, points.count)))

            Chart {
                ForEach(points) { pt in
                    if pt.value > 0 {
                        let opacity = pt.index == Double(lastIndex) ? 1.0 : 0.6
                        BarMark(
                            x: .value("Day", pt.index),
                            yStart: .value("Base", 0.0),
                            yEnd: .value(seriesLabel, pt.value),
                            width: .fixed(barWidth)
                        )
                        .foregroundStyle(LinearGradient(
                            colors: [seriesColor.opacity(opacity), seriesColor.opacity(opacity * 0.8)],
                            startPoint: .top,
                            endPoint: .bottom
                        ))
                        .clipShape(UnevenRoundedRectangle(topLeadingRadius: 2, topTrailingRadius: 2))
                    }
                }
            }
            .chartXScale(domain: -0.5...(Double(lastIndex) + 0.5), range: .plotDimension(padding: 0))
            .chartYScale(domain: 0...yUpper)
            .chartXAxis {
                AxisMarks(preset: .aligned, values: xTickIndices.map(Double.init)) { value in
                    if let position = value.as(Double.self),
                       let idx = Int(exactly: position), points.indices.contains(idx) {
                        let anchor: UnitPoint = {
                            if idx == 0 && points.count > 1 { return .topLeading }
                            if idx == lastIndex && points.count > 1 { return .topTrailing }
                            return .top
                        }()
                        AxisValueLabel(centered: false, anchor: anchor, collisionResolution: .disabled, offsetsMarks: false) {
                            Text(idx == lastIndex ? (selectedRange == .day ? "Now" : "Today") : points[idx].shortDateLabel)
                                .font(.system(size: 8, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary.opacity(0.85))
                                .fixedSize()
                        }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: yTickValues) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
                        .foregroundStyle(Color.primary.opacity(0.10))
                    if let num = value.as(Double.self) {
                        AxisValueLabel {
                            Text(formatAxisValue(num, for: selectedMetric))
                                .font(.system(size: 8, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary.opacity(0.85))
                        }
                    }
                }
            }
            .chartLegend(.hidden)
            .padding(.top, 2)
            .widgetAccentable()
        }
        .frame(minHeight: minimumHeight, maxHeight: .infinity)
    }

    private func formatAxisValue(_ value: Double, for metric: AIUsageChartMetric) -> String {
        if value <= 0 { return "0" }
        switch metric {
        case .tokens, .requests:
            return Self.formatCompactCount(value)
        case .cost:
            return formatAxisCurrency(value, symbol: costCurrencySymbol)
        }
    }

    private func formatAxisCurrency(_ value: Double, symbol: String) -> String {
        if value >= 1000 {
            let k = value / 1000
            let formatted = abs(k - k.rounded()) < 0.05 ? String(format: "%.0fK", k) : String(format: "%.1fK", k)
            return "\(symbol)\(formatted)"
        } else if value >= 10 {
            let rounded = value.rounded()
            if abs(value - rounded) < 0.05 {
                return "\(symbol)\(Int(rounded))"
            }
            return String(format: "%@%.1f", symbol, value)
        } else if value >= 0.01 {
            let tenths = (value * 10).rounded() / 10
            if abs(value - tenths) < 0.005 {
                return abs(value - value.rounded()) < 0.005
                    ? "\(symbol)\(Int(value.rounded()))"
                    : String(format: "%@%.1f", symbol, value)
            }
            return String(format: "%@%.2f", symbol, value)
        }
        return "\(symbol)0"
    }

    static func formatCompactCount(_ value: Double) -> String {
        if value >= 1_000_000_000 {
            return String(format: "%.1fB", value / 1_000_000_000)
        } else if value >= 1_000_000 {
            let m = value / 1_000_000
            return m >= 100 ? String(format: "%.0fM", m) : String(format: "%.1fM", m)
        } else if value >= 1_000 {
            let k = value / 1_000
            return k >= 100 ? String(format: "%.0fK", k) : String(format: "%.1fK", k)
        }
        return "\(Int(value.rounded()))"
    }

    private func niceUpperBound(_ maxValue: Double) -> Double {
        guard maxValue > 0 else { return 1 }
        let padded = maxValue * 1.12
        let magnitude = pow(10, floor(log10(padded)))
        let normalized = padded / magnitude
        let step: Double
        if normalized <= 1.2 {
            step = 1.2
        } else if normalized <= 1.5 {
            step = 1.5
        } else if normalized <= 2.0 {
            step = 2.0
        } else if normalized <= 2.5 {
            step = 2.5
        } else if normalized <= 3.0 {
            step = 3.0
        } else if normalized <= 4.0 {
            step = 4.0
        } else if normalized <= 5.0 {
            step = 5.0
        } else if normalized <= 6.0 {
            step = 6.0
        } else if normalized <= 8.0 {
            step = 8.0
        } else {
            step = 10.0
        }
        return step * magnitude
    }
}

// MARK: - Reusable Ring Gauges & UI Components

private struct WidgetRingGroupGauge: View {
    let page: AIUsageWidgetProviderPage
    let group: AIUsageWidgetRingGroup
    let size: CGFloat
    let outerLineWidth: CGFloat
    let innerLineWidth: CGFloat
    let ringGap: CGFloat
    let showRemaining: Bool
    let showCenterSubtitle: Bool

    var body: some View {
        let outerPct = group.outerWindow.displayPercent(showRemaining: showRemaining)
        let outerProgress = normalizedTrim(group.outerWindow.ringProgress(showRemaining: showRemaining))
        let outerColor = page.outerRingColor(for: group.outerWindow)
        let innerSize = max(12, size - (outerLineWidth + ringGap) * 2)

        ZStack {
            // Outer Track
            Circle()
                .stroke(Color.primary.opacity(0.11), lineWidth: outerLineWidth)
                .frame(width: size, height: size)

            // Outer Progress
            Circle()
                .trim(from: 0, to: outerProgress)
                .stroke(
                    outerColor,
                    style: StrokeStyle(lineWidth: outerLineWidth, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
                .frame(width: size, height: size)
                .widgetAccentable()

            if let inner = group.innerWindow {
                let innerProgress = normalizedTrim(inner.ringProgress(showRemaining: showRemaining))
                let innerColor = page.innerRingColor(for: inner)

                Circle()
                    .stroke(Color.primary.opacity(0.09), lineWidth: innerLineWidth)
                    .frame(width: innerSize, height: innerSize)

                Circle()
                    .trim(from: 0, to: innerProgress)
                    .stroke(
                        innerColor,
                        style: StrokeStyle(lineWidth: innerLineWidth, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                    .frame(width: innerSize, height: innerSize)
                    .widgetAccentable()
            }

            // Center numeric percentage
            VStack(spacing: 0) {
                Text("\(Int(outerPct.rounded()))%")
                    .font(.system(
                        size: centerFontSize,
                        weight: .bold,
                        design: .rounded
                    ))
                    .foregroundStyle(.primary)
                    .contentTransition(.numericText())
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)

                if showCenterSubtitle {
                    Text(showRemaining ? "left" : "used")
                        .font(.system(size: size >= 96 ? 10 : 8.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: group.isDual ? innerSize - innerLineWidth * 1.4 : size - outerLineWidth * 2.2)
        }
        .frame(width: size, height: size)
    }

    private var centerFontSize: CGFloat {
        if size >= 136 { return 28 }
        if size >= 100 { return 21 }
        if size >= 80 { return 16.5 }
        if size >= 68 { return 14.5 }
        if size >= 62 { return 13 }
        if size >= 52 { return 11.5 }
        return 9.5
    }

    private func normalizedTrim(_ value: Double) -> CGFloat {
        let clamped = min(1.0, max(0.0, value))
        if clamped > 0 && clamped < 0.03 { return 0.03 }
        return CGFloat(clamped)
    }
}

private struct WindowMetricRow: View {
    let window: AIUsageWidgetWindow
    let dotColor: Color
    let showRemaining: Bool
    let referenceDate: Date

    var body: some View {
        let pct = window.displayPercent(showRemaining: showRemaining)
        let fraction = min(1.0, max(0.0, pct / 100.0))

        VStack(alignment: .leading, spacing: 3.5) {
            HStack(spacing: 5) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
                    .widgetAccentable()

                Text(window.label)
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if let reset = window.resetCountdownText(referenceDate: referenceDate) {
                    Text(reset)
                        .font(.system(size: 9.5, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Text("\(Int(pct.rounded()))%")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(.primary)
                    .contentTransition(.numericText())
                    .lineLimit(1)
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.10))
                    Capsule()
                        .fill(dotColor)
                        .frame(width: max(fraction > 0 ? 4 : 0, geo.size.width * fraction))
                        .widgetAccentable()
                }
            }
            .frame(height: 4)
        }
    }
}

private struct ProviderHeaderBadge: View {
    let page: AIUsageWidgetProviderPage
    let iconSize: CGFloat
    let boxSize: CGFloat

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: boxSize * 0.28, style: .continuous)
                .fill(page.accentColor.opacity(0.18))
            WidgetProviderBrandIcon(
                iconAssetName: page.iconAssetName,
                symbolName: page.symbolName,
                size: iconSize
            )
            .foregroundStyle(page.accentColor)
            .widgetAccentable()
        }
        .frame(width: boxSize, height: boxSize)
    }
}

private struct PaginationControlPill: View {
    let pageIndex: Int
    let totalPages: Int
    let scopeKey: String

    var body: some View {
        HStack(spacing: 2) {
            Button(intent: AIUsageWidgetTurnPageIntent(step: -1, scopeKey: scopeKey)) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.primary.opacity(0.85))
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Text("\(pageIndex + 1)/\(totalPages)")
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .frame(minWidth: 22)

            Button(intent: AIUsageWidgetTurnPageIntent(step: 1, scopeKey: scopeKey)) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.primary.opacity(0.85))
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 3)
        .background(Capsule().fill(Color.primary.opacity(0.08)))
    }
}

private struct PageDotsBar: View {
    let providers: [AIUsageWidgetProviderPage]
    let activeIndex: Int
    let activeColor: Color
    let scopeKey: String
    let interactive: Bool

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(providers.enumerated()), id: \.element.id) { idx, item in
                let isActive = idx == activeIndex
                let dot = Capsule()
                    .fill(isActive ? activeColor : Color.primary.opacity(0.20))
                    .frame(width: isActive ? 14 : 5, height: 5)
                    .widgetAccentable()

                if interactive {
                    Button(intent: AIUsageWidgetSelectProviderIntent(providerID: item.id, scopeKey: scopeKey)) {
                        dot
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    dot
                }
            }
        }
    }
}

private struct LargeProviderSwitcherBar: View {
    let providers: [AIUsageWidgetProviderPage]
    let activeID: String
    let scopeKey: String

    var body: some View {
        let compactMode = providers.count > 4
        HStack(spacing: 5) {
            ForEach(providers.prefix(6)) { item in
                let isActive = item.id == activeID
                Button(intent: AIUsageWidgetSelectProviderIntent(providerID: item.id, scopeKey: scopeKey)) {
                    HStack(spacing: 4) {
                        WidgetProviderBrandIcon(
                            iconAssetName: item.iconAssetName,
                            symbolName: item.symbolName,
                            size: 10.5
                        )
                        .foregroundStyle(isActive ? item.accentColor : .secondary)
                        .widgetAccentable()

                        if !compactMode || isActive {
                            Text(item.shortName)
                                .font(.system(size: 9.5, weight: isActive ? .bold : .medium, design: .rounded))
                                .foregroundStyle(isActive ? .primary : .secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, compactMode && !isActive ? 7 : 8)
                    .padding(.vertical, 4)
                    .frame(maxWidth: compactMode && !isActive ? nil : .infinity)
                    .background(
                        Capsule()
                            .fill(isActive ? item.accentColor.opacity(0.18) : Color.primary.opacity(0.06))
                            .overlay {
                                if isActive {
                                    Capsule()
                                        .strokeBorder(item.accentColor.opacity(0.45), lineWidth: 0.8)
                                }
                            }
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }
}

private struct ProviderEmptyDataView: View {
    let page: AIUsageWidgetProviderPage
    let compact: Bool

    var body: some View {
        VStack(spacing: 5) {
            ZStack {
                Circle()
                    .stroke(page.accentColor.opacity(0.28), style: StrokeStyle(lineWidth: 4, dash: [4, 4]))
                    .frame(width: compact ? 52 : 64, height: compact ? 52 : 64)
                WidgetProviderBrandIcon(
                    iconAssetName: page.iconAssetName,
                    symbolName: page.symbolName,
                    size: compact ? 20 : 24
                )
                .foregroundStyle(page.accentColor.opacity(0.85))
                .widgetAccentable()
            }

            Text(page.errorMessage ?? page.statusNote ?? "Waiting for data…")
                .font(.system(size: compact ? 9.5 : 11, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
        }
        .padding(.horizontal, 6)
    }
}

private struct EmptyProvidersWidgetView: View {
    let family: WidgetFamily

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle()
                    .stroke(Color.primary.opacity(0.15), lineWidth: 5)
                    .frame(width: family == .systemSmall ? 46 : 56, height: family == .systemSmall ? 46 : 56)
                Image(systemName: "chart.bar.xaxis")
                    .font(.system(size: family == .systemSmall ? 18 : 22, weight: .semibold))
                    .foregroundStyle(.secondary)
            }

            Text("No AI Providers")
                .font(.system(size: family == .systemSmall ? 12 : 14, weight: .bold, design: .rounded))
                .foregroundStyle(.primary)

            Text("Enable AI providers in PowerNotch Settings to see usage rings here.")
                .font(.system(size: family == .systemSmall ? 9.5 : 11, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(3)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Shown when the provider chosen in "Edit Widget" is no longer enabled or synced.
private struct UnavailableProviderWidgetView: View {
    let family: WidgetFamily

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "questionmark.circle")
                .font(.system(size: family == .systemSmall ? 22 : 26, weight: .semibold))
                .foregroundStyle(.secondary)

            Text("Provider Unavailable")
                .font(.system(size: family == .systemSmall ? 12 : 14, weight: .bold, design: .rounded))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            Text("Choose a provider in Edit Widget.")
                .font(.system(size: family == .systemSmall ? 9.5 : 11, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(3)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private enum RelativeTimeFormatter {
    static func short(from date: Date, now: Date) -> String {
        let sec = max(0, Int(now.timeIntervalSince(date)))
        if sec < 60 { return "just now" }
        let min = sec / 60
        if min < 60 { return "\(min)m ago" }
        let hrs = min / 60
        if hrs < 24 { return "\(hrs)h ago" }
        return "\(hrs / 24)d ago"
    }
}

#if DEBUG || WIDGET_PREVIEW_HOST
private enum AIUsageWidgetPreviewFixtures {
    static let baseDate = Date()

    static func makeDailyHistory(
        days: Int = 30,
        referenceDate: Date,
        values: [(tokens: Int64, cost: Double, requests: Int)]
    ) -> [AIUsageWidgetDailyPoint] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: referenceDate)
        let df = DateFormatter()
        df.calendar = Calendar(identifier: .gregorian)
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = .current
        df.dateFormat = "yyyy-MM-dd"

        return (0..<days).reversed().enumerated().compactMap { idx, offset in
            guard let date = cal.date(byAdding: .day, value: -offset, to: today) else { return nil }
            let sample = values[idx % values.count]
            return AIUsageWidgetDailyPoint(
                dayKey: df.string(from: date),
                tokens: sample.tokens,
                cost: sample.cost,
                requests: sample.requests
            )
        }
    }

    static func makeHourlyHistory(referenceDate: Date, hasSpend: Bool = true) -> [AIUsageWidgetDailyPoint] {
        AIUsageTrendWindow.absoluteHourKeys(now: referenceDate).enumerated().map { idx, key in
            let wave = max(0.05, 0.45 + 0.4 * sin(Double(idx) * 0.42))
            return AIUsageWidgetDailyPoint(
                dayKey: key,
                tokens: Int64((1_800_000 * wave).rounded()),
                cost: hasSpend ? (1.9 * wave * 100).rounded() / 100 : 0,
                requests: max(1, Int((42 * wave).rounded()))
            )
        }
    }

    static func makeProviders(
        now: Date, peerDisplayName: String = "Linux Workstation"
    ) -> [AIUsageWidgetProviderPage] {
        let antigravityDaily = makeDailyHistory(
            days: 30,
            referenceDate: now,
            values: [
                (22_000_000, 12.4, 175),
                (38_000_000, 34.2, 290),
                (41_000_000, 40.0, 320),
                (31_000_000, 18.6, 240),
                (18_000_000, 6.2, 160),
                (10_000_000, 2.32, 95),
                (4_000_000, 0.28, 20)
            ]
        )
        let last7: [(Int64, Double, Int)] = [
            (12_000_000, 7.5, 110),
            (34_000_000, 26.2, 260),
            (36_000_000, 22.0, 250),
            (45_000_000, 40.0, 340),
            (20_000_000, 11.4, 180),
            (14_000_000, 6.62, 130),
            (3_000_000, 0.28, 30)
        ]
        let agHistory = Array(antigravityDaily.dropLast(7)) + makeDailyHistory(days: 7, referenceDate: now, values: last7)

        let agHourly = makeHourlyHistory(referenceDate: now)
        func splitHistory(_ history: [AIUsageWidgetDailyPoint], local: Bool) -> [AIUsageWidgetDailyPoint] {
            history.enumerated().map { index, point in
                let share = index.isMultiple(of: 3) ? 3 : 1
                let localTokens = point.tokens / 4 * Int64(share)
                let localRequests = point.requests / 4 * share
                let localCost = point.cost * Double(share) / 4
                return AIUsageWidgetDailyPoint(
                    dayKey: point.dayKey,
                    tokens: local ? localTokens : point.tokens - localTokens,
                    cost: local ? localCost : point.cost - localCost,
                    requests: local ? localRequests : point.requests - localRequests
                )
            }
        }
        let sampleDevices = [true, false].map { local in
            AIUsageWidgetDeviceHistory(
                deviceID: local ? "preview-mac" : "preview-linux",
                displayName: local ? "This Mac" : peerDisplayName,
                platform: local ? "macos" : "linux",
                isLocal: local,
                updatedAt: now,
                dailyHistory: splitHistory(agHistory, local: local),
                hourlyHistory: splitHistory(agHourly, local: local)
            )
        }

        let ag2Pool = AIUsageWidgetProviderPage(
            id: "antigravity",
            displayName: "Antigravity",
            shortName: "Antigravity",
            iconAssetName: "ProviderIcon-antigravity",
            symbolName: "atom",
            accentRed: 0.52,
            accentGreen: 0.80,
            accentBlue: 0.09,
            innerRed: 0.36,
            innerGreen: 0.78,
            innerBlue: 1.0,
            planName: "Quota Pools",
            accountLabel: nil,
            sourceLabel: "agy-cli",
            statusNote: nil,
            errorMessage: nil,
            updatedAt: now,
            ringGroups: [
                AIUsageWidgetRingGroup(
                    id: "dual_gemini",
                    label: "Gemini",
                    outerWindow: AIUsageWidgetWindow(
                        id: "ag_gemini_5h",
                        label: "Gemini 5h",
                        usedPercent: 9,
                        detailText: nil,
                        resetAt: now.addingTimeInterval(3 * 3600),
                        isEstimated: false
                    ),
                    innerWindow: AIUsageWidgetWindow(
                        id: "ag_gemini_7d",
                        label: "Gemini 7d",
                        usedPercent: 4,
                        detailText: nil,
                        resetAt: now.addingTimeInterval(4 * 86400),
                        isEstimated: false
                    )
                ),
                AIUsageWidgetRingGroup(
                    id: "dual_claude_gpt",
                    label: "Claude/GPT",
                    outerWindow: AIUsageWidgetWindow(
                        id: "ag_claude_5h",
                        label: "Claude/GPT 5h",
                        usedPercent: 0,
                        detailText: nil,
                        resetAt: now.addingTimeInterval(4 * 3600),
                        isEstimated: false
                    ),
                    innerWindow: AIUsageWidgetWindow(
                        id: "ag_claude_7d",
                        label: "Claude/GPT 7d",
                        usedPercent: 22,
                        detailText: nil,
                        resetAt: now.addingTimeInterval(5 * 86400),
                        isEstimated: false
                    )
                )
            ],
            balance: nil,
            dailyHistory: agHistory,
            hourlyHistory: agHourly,
            costCurrencySymbol: "≈$",
            deviceHistories: sampleDevices
        )

        let claude1Pool = AIUsageWidgetProviderPage(
            id: "claude",
            displayName: "Claude",
            shortName: "Claude",
            iconAssetName: "ProviderIcon-claude",
            symbolName: "sparkles",
            accentRed: 0.88,
            accentGreen: 0.52,
            accentBlue: 0.36,
            innerRed: 0.36,
            innerGreen: 0.78,
            innerBlue: 1.0,
            planName: "Max",
            accountLabel: "user@example.com",
            sourceLabel: "oauth",
            statusNote: nil,
            errorMessage: nil,
            updatedAt: now,
            ringGroups: [
                AIUsageWidgetRingGroup(
                    id: "dual_default",
                    label: "All",
                    outerWindow: AIUsageWidgetWindow(
                        id: "claude_5h",
                        label: "5-Hour Session",
                        usedPercent: 34,
                        detailText: nil,
                        resetAt: now.addingTimeInterval(2 * 3600 + 18 * 60),
                        isEstimated: false
                    ),
                    innerWindow: AIUsageWidgetWindow(
                        id: "claude_7d",
                        label: "Weekly All Models",
                        usedPercent: 52,
                        detailText: nil,
                        resetAt: now.addingTimeInterval(3 * 86400 + 6 * 3600),
                        isEstimated: false
                    )
                )
            ],
            balance: AIUsageWidgetBalance(
                currency: "USD",
                remaining: 18.40,
                usedThisPeriod: 11.60,
                limit: 30.00,
                periodLabel: "Extra Usage",
                formattedRemaining: "$18.40",
                compactFormattedRemaining: "$18.4",
                formattedBreakdown: "$18.40 / $30.00"
            ),
            dailyHistory: makeDailyHistory(
                days: 30,
                referenceDate: now,
                values: [(14_000_000, 4.2, 90), (21_500_000, 6.8, 125), (9_500_000, 2.9, 64), (17_000_000, 5.1, 102)]
            ),
            hourlyHistory: makeHourlyHistory(referenceDate: now),
            costCurrencySymbol: "≈$"
        )

        let ag3Pool = AIUsageWidgetProviderPage(
            id: "antigravity3",
            displayName: "Antigravity",
            shortName: "Agy-3",
            iconAssetName: "ProviderIcon-antigravity",
            symbolName: "atom",
            accentRed: 0.52,
            accentGreen: 0.80,
            accentBlue: 0.09,
            innerRed: 0.36,
            innerGreen: 0.78,
            innerBlue: 1.0,
            planName: "Ultra",
            accountLabel: nil,
            sourceLabel: "agy-cli",
            statusNote: nil,
            errorMessage: nil,
            updatedAt: now,
            ringGroups: AIUsageWidgetPayload.sample.providers[1].ringGroups,
            balance: nil,
            dailyHistory: agHistory,
            hourlyHistory: makeHourlyHistory(referenceDate: now),
            costCurrencySymbol: "≈$"
        )

        let fourPool = AIUsageWidgetProviderPage(
            id: "cursor4",
            displayName: "Cursor Enterprise",
            shortName: "Cursor",
            iconAssetName: "ProviderIcon-cursor",
            symbolName: "cursorarrow.rays",
            accentRed: 0.32,
            accentGreen: 0.64,
            accentBlue: 0.96,
            innerRed: 0.36,
            innerGreen: 0.78,
            innerBlue: 1.0,
            planName: "Teams",
            accountLabel: nil,
            sourceLabel: "api",
            statusNote: nil,
            errorMessage: nil,
            updatedAt: now,
            ringGroups: [
                AIUsageWidgetRingGroup(
                    id: "p1",
                    label: "Sonnet",
                    outerWindow: AIUsageWidgetWindow(id: "w1", label: "5h", usedPercent: 28, detailText: nil, resetAt: now.addingTimeInterval(3600), isEstimated: false),
                    innerWindow: AIUsageWidgetWindow(id: "w1i", label: "7d", usedPercent: 45, detailText: nil, resetAt: now.addingTimeInterval(3 * 86400), isEstimated: false)
                ),
                AIUsageWidgetRingGroup(
                    id: "p2",
                    label: "Opus",
                    outerWindow: AIUsageWidgetWindow(id: "w2", label: "5h", usedPercent: 62, detailText: nil, resetAt: now.addingTimeInterval(3600), isEstimated: false),
                    innerWindow: AIUsageWidgetWindow(id: "w2i", label: "7d", usedPercent: 71, detailText: nil, resetAt: now.addingTimeInterval(3 * 86400), isEstimated: false)
                ),
                AIUsageWidgetRingGroup(
                    id: "p3",
                    label: "GPT-5",
                    outerWindow: AIUsageWidgetWindow(id: "w3", label: "5h", usedPercent: 14, detailText: nil, resetAt: now.addingTimeInterval(3600), isEstimated: false),
                    innerWindow: AIUsageWidgetWindow(id: "w3i", label: "7d", usedPercent: 19, detailText: nil, resetAt: now.addingTimeInterval(3 * 86400), isEstimated: false)
                ),
                AIUsageWidgetRingGroup(
                    id: "p4",
                    label: "Fast",
                    outerWindow: AIUsageWidgetWindow(id: "w4", label: "5h", usedPercent: 5, detailText: nil, resetAt: now.addingTimeInterval(3600), isEstimated: false),
                    innerWindow: AIUsageWidgetWindow(id: "w4i", label: "7d", usedPercent: 12, detailText: nil, resetAt: now.addingTimeInterval(3 * 86400), isEstimated: false)
                )
            ],
            balance: nil,
            dailyHistory: agHistory,
            hourlyHistory: makeHourlyHistory(referenceDate: now),
            costCurrencySymbol: "$"
        )

        return [ag2Pool, claude1Pool, ag3Pool, fourPool, makeBalanceProvider(now: now)]
    }

    static func makeBalanceProvider(
        now: Date,
        longBalance: Bool = false,
        hasHourlyTrend: Bool = true,
        hasSpend: Bool = true
    ) -> AIUsageWidgetProviderPage {
        let dailyValues: [(tokens: Int64, cost: Double, requests: Int)] = [
            (4_500_000, 1.85, 45), (8_200_000, 3.40, 82), (2_100_000, 0.92, 24), (6_000_000, 2.55, 63)
        ]
        return AIUsageWidgetProviderPage(
            id: "openrouter",
            displayName: "OpenRouter",
            shortName: "OpenRouter",
            iconAssetName: "ProviderIcon-openrouter",
            symbolName: "network",
            accentRed: 0.64,
            accentGreen: 0.44,
            accentBlue: 0.96,
            innerRed: 0.72,
            innerGreen: 0.56,
            innerBlue: 1.0,
            planName: nil,
            accountLabel: nil,
            sourceLabel: "api-key",
            statusNote: nil,
            errorMessage: nil,
            updatedAt: now,
            ringGroups: [],
            balance: AIUsageWidgetBalance(
                currency: longBalance ? "CNY" : "USD",
                remaining: longBalance ? 12_345.67 : 42.85,
                usedThisPeriod: longBalance ? nil : 17.15,
                limit: longBalance ? nil : 60.00,
                periodLabel: "Prepaid Wallet",
                formattedRemaining: longBalance ? "¥12,345.67" : "$42.85",
                compactFormattedRemaining: longBalance ? "¥12.3K" : "$42.9",
                formattedBreakdown: longBalance ? nil : "$17.15 used · $60.00 cap"
            ),
            dailyHistory: makeDailyHistory(
                days: 30,
                referenceDate: now,
                values: dailyValues.map { ($0.tokens, hasSpend ? $0.cost : 0, $0.requests) }
            ),
            hourlyHistory: hasHourlyTrend ? makeHourlyHistory(referenceDate: now, hasSpend: hasSpend) : [],
            costCurrencySymbol: longBalance ? "¥" : "$"
        )
    }

    static func makeLargePayload(now: Date = baseDate) -> AIUsageWidgetPayload {
        AIUsageWidgetPayload(
            schemaVersion: AIUsageWidgetSharedConstants.currentSchemaVersion,
            updatedAt: now,
            showRemainingPercent: true,
            hideAccountEmails: false,
            providers: makeProviders(now: now)
        )
    }

    static func makeEmptyPage(now: Date = baseDate) -> AIUsageWidgetProviderPage {
        AIUsageWidgetProviderPage(
            id: "empty",
            displayName: "DeepSeek",
            shortName: "DeepSeek",
            iconAssetName: "ProviderIcon-deepseek",
            symbolName: "magnifyingglass.circle",
            accentRed: 0.30,
            accentGreen: 0.56,
            accentBlue: 0.96,
            innerRed: 0.36,
            innerGreen: 0.78,
            innerBlue: 1.0,
            planName: nil,
            accountLabel: nil,
            sourceLabel: "api",
            statusNote: "Waiting for next refresh cycle…",
            errorMessage: nil,
            updatedAt: now,
            ringGroups: [],
            balance: nil,
            dailyHistory: [],
            hourlyHistory: [],
            costCurrencySymbol: "$"
        )
    }
}

private struct WidgetCanvasCard<Content: View>: View {
    @Environment(\.colorScheme) private var environmentColorScheme
    let accentColor: Color
    let width: CGFloat
    let height: CGFloat
    var forcedColorScheme: ColorScheme? = .dark
    @ViewBuilder let content: () -> Content

    var body: some View {
        let effectiveScheme = forcedColorScheme ?? environmentColorScheme
        content()
            .background {
                WidgetAmbientBackground(
                    accentColor: accentColor,
                    renderingMode: .fullColor,
                    colorScheme: effectiveScheme
                )
            }
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(
                        effectiveScheme == .dark
                            ? Color.white.opacity(0.08)
                            : Color.black.opacity(0.08),
                        lineWidth: 0.5
                    )
            )
            .environment(\.colorScheme, effectiveScheme)
    }
}

private struct LargeWidgetInteractivePreview: View {
    enum Scenario: String, CaseIterable, Identifiable {
        case twoPools = "2 Pools"
        case onePool = "1 Pool"
        case threePools = "3 Pools"
        case fourPools = "4 Pools"
        case balance = "Balance"
        case empty = "Empty"

        var id: String { rawValue }
    }

    @State private var scenario: Scenario = .twoPools
    @State private var range: AIUsageChartRange = .week
    @State private var metric: AIUsageChartMetric = .cost

    private let now = AIUsageWidgetPreviewFixtures.baseDate

    private var providers: [AIUsageWidgetProviderPage] {
        AIUsageWidgetPreviewFixtures.makeProviders(now: now)
    }

    private var activeSelection: (page: AIUsageWidgetProviderPage, all: [AIUsageWidgetProviderPage], index: Int) {
        let baseProviders = providers
        switch scenario {
        case .twoPools:
            return (baseProviders[0], baseProviders, 1)
        case .onePool:
            return (baseProviders[1], baseProviders, 0)
        case .threePools:
            return (baseProviders[2], baseProviders, 2)
        case .fourPools:
            return (baseProviders[3], baseProviders, 3)
        case .balance:
            return (baseProviders[4], baseProviders, 4)
        case .empty:
            let emptyPage = AIUsageWidgetPreviewFixtures.makeEmptyPage(now: now)
            return (emptyPage, [emptyPage] + Array(baseProviders.dropFirst()), 0)
        }
    }

    var body: some View {
        let selection = activeSelection
        VStack(spacing: 10) {
            HStack(spacing: 4) {
                ForEach(Scenario.allCases) { item in
                    let isSelected = item == scenario
                    Button {
                        scenario = item
                    } label: {
                        Text(item.rawValue)
                            .font(.system(size: 10, weight: isSelected ? .semibold : .medium, design: .rounded))
                            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3.5)
                            .background(
                                Capsule()
                                    .fill(isSelected ? selection.page.accentColor.opacity(0.24) : Color.primary.opacity(0.08))
                            )
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 8) {
                Picker("Range", selection: $range) {
                    ForEach(AIUsageChartRange.allCases) { item in
                        Text(item.shortLabel).tag(item)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)

                Picker("Metric", selection: $metric) {
                    ForEach(AIUsageChartMetric.allCases) { item in
                        Text(item.shortLabel).tag(item)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }
            .frame(width: 328)

            WidgetCanvasCard(accentColor: selection.page.accentColor, width: 328, height: 326) {
                LargeProviderPageView(
                    page: selection.page,
                    allProviders: selection.all,
                    pageIndex: selection.index,
                    totalPages: selection.all.count,
                    scopeKey: "large",
                    showRemaining: true,
                    selectedChartMetric: metric,
                    selectedChartRange: range,
                    updatedAt: now,
                    referenceDate: now
                )
            }
        }
        .padding(16)
        .background(Color(red: 0.05, green: 0.06, blue: 0.07))
        .preferredColorScheme(.dark)
    }
}

@MainActor
private func makeLargePreviewCard(
    providerIndex: Int,
    pageIndex: Int,
    metric: AIUsageChartMetric,
    range: AIUsageChartRange,
    selectedDeviceID: String? = nil,
    peerDisplayName: String = "Linux Workstation",
    outerPadding: CGFloat = 16
) -> some View {
    let now = AIUsageWidgetPreviewFixtures.baseDate
    let providers = AIUsageWidgetPreviewFixtures.makeProviders(now: now, peerDisplayName: peerDisplayName)
    let page = providers[providerIndex]
    return WidgetCanvasCard(accentColor: page.accentColor, width: 328, height: 326) {
        LargeProviderPageView(
            page: page,
            allProviders: providers,
            pageIndex: pageIndex,
            totalPages: providers.count,
            scopeKey: "large",
            showRemaining: true,
            selectedChartMetric: metric,
            selectedChartRange: range,
            selectedChartDeviceID: selectedDeviceID,
            updatedAt: now,
            referenceDate: now
        )
    }
    .padding(outerPadding)
}

#Preview("Large · Interactive") {
    LargeWidgetInteractivePreview()
}

#Preview("Large · 2 Pools (7D Spend)") {
    makeLargePreviewCard(providerIndex: 0, pageIndex: 1, metric: .cost, range: .week)
}

#Preview("Large · 1 Pool + Balance") {
    makeLargePreviewCard(providerIndex: 1, pageIndex: 0, metric: .tokens, range: .month)
}

#Preview("Large · 3 Pools") {
    makeLargePreviewCard(providerIndex: 2, pageIndex: 2, metric: .cost, range: .week)
}

#Preview("Large · 4 Pools (1D)") {
    makeLargePreviewCard(providerIndex: 3, pageIndex: 3, metric: .requests, range: .day)
}

#Preview("Large · Balance Only") {
    makeLargePreviewCard(providerIndex: 4, pageIndex: 4, metric: .cost, range: .month)
}

#Preview("Medium & Small") {
    let now = AIUsageWidgetPreviewFixtures.baseDate
    let providers = AIUsageWidgetPreviewFixtures.makeProviders(now: now)
    let claude = providers[1]
    let antigravity = providers[0]

    return VStack(spacing: 14) {
        WidgetCanvasCard(accentColor: antigravity.accentColor, width: 328, height: 158) {
            MediumProviderPageView(
                page: antigravity,
                allProviders: providers,
                pageIndex: 0,
                totalPages: providers.count,
                scopeKey: "medium",
                showRemaining: true,
                selectedChartRange: .month,
                updatedAt: now,
                referenceDate: now
            )
        }

        WidgetCanvasCard(accentColor: claude.accentColor, width: 158, height: 158) {
            SmallProviderPageView(
                page: claude,
                allProviders: providers,
                pageIndex: 1,
                totalPages: providers.count,
                scopeKey: "small",
                showRemaining: true,
                referenceDate: now
            )
        }
    }
    .padding(16)
}

#if WIDGET_PREVIEW_HOST
@MainActor
func renderMediumBalancePreviews(to directory: URL) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let date = AIUsageWidgetPreviewFixtures.baseDate
    let providers = AIUsageWidgetPreviewFixtures.makeProviders(now: date)
    guard let balance = providers.first(where: { $0.id == "openrouter" }),
          let ring = providers.first(where: { $0.id == "antigravity" }) else {
        throw CocoaError(.fileReadCorruptFile)
    }
    let longBalance = AIUsageWidgetPreviewFixtures.makeBalanceProvider(now: date, longBalance: true)
    let noHourlyTrend = AIUsageWidgetPreviewFixtures.makeBalanceProvider(now: date, hasHourlyTrend: false)
    let zeroSpend = AIUsageWidgetPreviewFixtures.makeBalanceProvider(now: date, hasSpend: false)
    let scenarios: [(name: String, page: AIUsageWidgetProviderPage, range: AIUsageChartRange, paging: Bool)] = [
        ("medium-balance-1d", balance, .day, false),
        ("medium-balance-7d", balance, .week, false),
        ("medium-balance-30d", balance, .month, true),
        ("medium-long-balance", longBalance, .week, false),
        ("medium-no-trend", noHourlyTrend, .day, false),
        ("medium-zero-spend", zeroSpend, .week, false),
        ("medium-ring-regression", ring, .month, false)
    ]
    for scenario in scenarios {
        let pages = scenario.paging ? [scenario.page, ring] : [scenario.page]
        let scopeKey = scenario.paging ? "medium" : AIUsageWidgetSingleProviderSelection.scopeKey(
            familyKey: "medium", providerID: scenario.page.id
        )
        let card = WidgetCanvasCard(accentColor: scenario.page.accentColor, width: 328, height: 158) {
            MediumProviderPageView(
                page: scenario.page,
                allProviders: pages,
                pageIndex: 0,
                totalPages: pages.count,
                scopeKey: scopeKey,
                showRemaining: true,
                selectedChartRange: scenario.range,
                updatedAt: scenario.page.updatedAt,
                referenceDate: date
            )
        }
        try writeWidgetPreviewPNG(card, to: directory.appendingPathComponent(scenario.name + ".png"))
    }
}

@MainActor
func renderSingleProviderPreviews(to directory: URL) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let date = AIUsageWidgetPreviewFixtures.baseDate
    let payload = AIUsageWidgetPreviewFixtures.makeLargePayload(now: date)
    let scenarios: [(name: String, family: WidgetFamily, id: String, width: CGFloat, height: CGFloat)] = [
        ("small", .systemSmall, "claude", 158, 158),
        ("medium", .systemMedium, "antigravity", 328, 158),
        ("large", .systemLarge, "antigravity", 328, 326),
        ("unavailable", .systemSmall, "missing-provider", 158, 158)
    ]
    for scenario in scenarios {
        let entry = AIUsageSingleProviderWidgetEntry(date: date, payload: payload, configuredProviderID: scenario.id)
        let content = AIUsageSingleProviderWidgetContent(family: scenario.family, entry: entry, selection: entry.selection)
        let card = WidgetCanvasCard(accentColor: content.accentColor, width: scenario.width, height: scenario.height) {
            content
        }
        try writeWidgetPreviewPNG(card, to: directory.appendingPathComponent(scenario.name + ".png"))
    }
}

@MainActor
func renderLargeTrendPreviews(to directory: URL) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let scenarios: [(name: String, index: Int, metric: AIUsageChartMetric, range: AIUsageChartRange, deviceID: String?)] = [
        ("spend-1d-all", 0, .cost, .day, nil),
        ("spend-7d-all", 0, .cost, .week, nil),
        ("spend-30d-all", 0, .cost, .month, nil),
        ("tokens-7d-long-device", 0, .tokens, .week, "preview-linux"),
        ("spend-30d-long-device", 0, .cost, .month, "preview-linux"),
        ("spend-7d-no-devices", 1, .cost, .week, nil)
    ]
    for scenario in scenarios {
        let card = makeLargePreviewCard(
            providerIndex: scenario.index, pageIndex: scenario.index, metric: scenario.metric,
            range: scenario.range, selectedDeviceID: scenario.deviceID,
            peerDisplayName: "Shaun's MacBook Pro", outerPadding: 0
        )
        try writeWidgetPreviewPNG(card, to: directory.appendingPathComponent(scenario.name + ".png"))
    }
}

@MainActor
private func writeWidgetPreviewPNG(_ content: some View, to url: URL) throws {
    let renderer = ImageRenderer(content: content)
    renderer.scale = 2
    guard let image = renderer.cgImage,
          let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
        throw CocoaError(.fileWriteUnknown)
    }
    try png.write(to: url, options: .atomic)
}

struct PowerNotchWidgetsPreviewGalleryView: View {
    enum DataSource: String, CaseIterable, Identifiable {
        case sample = "Sample"
        case live = "Live Data"
        case empty = "Empty"

        var id: String { rawValue }
    }

    enum Appearance: String, CaseIterable, Identifiable {
        case dark = "Dark"
        case light = "Light"

        var id: String { rawValue }

        var colorScheme: ColorScheme {
            self == .dark ? .dark : .light
        }
    }

    @State private var dataSource: DataSource = .sample
    @State private var appearance: Appearance = .dark
    @State private var showRemaining = true
    @State private var storeRevision = 0
    @State private var referenceDate = Date()
    @State private var lastRefreshAt: Date?

    private var activePayload: AIUsageWidgetPayload? {
        _ = storeRevision
        switch dataSource {
        case .sample:
            let base = AIUsageWidgetPreviewFixtures.makeLargePayload(now: referenceDate)
            return AIUsageWidgetPayload(
                schemaVersion: base.schemaVersion,
                updatedAt: base.updatedAt,
                showRemainingPercent: showRemaining,
                hideAccountEmails: base.hideAccountEmails,
                providers: base.providers
            )
        case .live:
            return AIUsageWidgetStore.loadDiskPayload()
        case .empty:
            return AIUsageWidgetPayload(
                schemaVersion: AIUsageWidgetSharedConstants.currentSchemaVersion,
                updatedAt: referenceDate,
                showRemainingPercent: showRemaining,
                hideAccountEmails: false,
                providers: []
            )
        }
    }

    private func syncStoreOverride() {
        switch dataSource {
        case .sample:
            let base = AIUsageWidgetPreviewFixtures.makeLargePayload(now: referenceDate)
            AIUsageWidgetStore.previewPayloadOverride = AIUsageWidgetPayload(
                schemaVersion: base.schemaVersion,
                updatedAt: base.updatedAt,
                showRemainingPercent: showRemaining,
                hideAccountEmails: base.hideAccountEmails,
                providers: base.providers
            )
        case .live:
            AIUsageWidgetStore.previewPayloadOverride = nil
        case .empty:
            AIUsageWidgetStore.previewPayloadOverride = AIUsageWidgetPayload(
                schemaVersion: AIUsageWidgetSharedConstants.currentSchemaVersion,
                updatedAt: referenceDate,
                showRemainingPercent: showRemaining,
                hideAccountEmails: false,
                providers: []
            )
        }
    }

    var body: some View {
        let _ = storeRevision
        let payload = activePayload
        let providers = payload?.providers ?? []
        let effectiveShowRemaining = dataSource == .live ? (payload?.showRemainingPercent ?? showRemaining) : showRemaining
        let metric = AIUsageWidgetStore.selectedChartMetric(scopeKey: "large")
        let range = AIUsageWidgetStore.selectedChartRange(scopeKey: "large")

        let smallResolved = AIUsageWidgetStore.resolvePage(in: providers, scopeKey: "small")
        let mediumResolved = AIUsageWidgetStore.resolvePage(in: providers, scopeKey: "medium")
        let largeResolved = AIUsageWidgetStore.resolvePage(in: providers, scopeKey: "large")

        VStack(spacing: 0) {
            // Toolbar
            HStack(spacing: 12) {
                Picker("Data", selection: $dataSource) {
                    ForEach(DataSource.allCases) { source in
                        Text(source.rawValue).tag(source)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 210)

                Picker("Appearance", selection: $appearance) {
                    ForEach(Appearance.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 120)

                Toggle("Remaining %", isOn: $showRemaining)
                    .toggleStyle(.checkbox)
                    .disabled(dataSource == .live)

                Spacer()

                if let lastRefreshAt {
                    Text("Intent Refresh \(lastRefreshAt.formatted(date: .omitted, time: .standard))")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                } else if dataSource == .live && payload == nil {
                    Text("No local payload file yet")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.orange)
                }

                Button("Reset") {
                    AIUsageWidgetStore.resetPreviewState()
                    lastRefreshAt = nil
                    referenceDate = Date()
                    syncStoreOverride()
                    storeRevision += 1
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)

            Divider()

            // Interactive widget gallery canvas
            ScrollView([.horizontal, .vertical]) {
                HStack(alignment: .top, spacing: 20) {
                    VStack(alignment: .leading, spacing: 14) {
                        widgetSlot(title: "Small · 158×158") {
                            WidgetCanvasCard(
                                accentColor: smallResolved?.page.accentColor ?? .accentColor,
                                width: 158,
                                height: 158,
                                forcedColorScheme: appearance.colorScheme
                            ) {
                                if let smallResolved {
                                    SmallProviderPageView(
                                        page: smallResolved.page,
                                        allProviders: providers,
                                        pageIndex: smallResolved.index,
                                        totalPages: smallResolved.total,
                                        scopeKey: "small",
                                        showRemaining: effectiveShowRemaining,
                                        referenceDate: referenceDate
                                    )
                                } else {
                                    EmptyProvidersWidgetView(family: .systemSmall)
                                }
                            }
                        }

                        widgetSlot(title: "Medium · 328×158") {
                            WidgetCanvasCard(
                                accentColor: mediumResolved?.page.accentColor ?? .accentColor,
                                width: 328,
                                height: 158,
                                forcedColorScheme: appearance.colorScheme
                            ) {
                                if let mediumResolved {
                                    MediumProviderPageView(
                                        page: mediumResolved.page,
                                        allProviders: providers,
                                        pageIndex: mediumResolved.index,
                                        totalPages: mediumResolved.total,
                                        scopeKey: "medium",
                                        showRemaining: effectiveShowRemaining,
                                        selectedChartRange: AIUsageWidgetStore.selectedChartRange(scopeKey: "medium"),
                                        updatedAt: mediumResolved.page.updatedAt ?? payload?.updatedAt,
                                        referenceDate: referenceDate
                                    )
                                } else {
                                    EmptyProvidersWidgetView(family: .systemMedium)
                                }
                            }
                        }
                    }

                    widgetSlot(title: "Large · 328×326") {
                        WidgetCanvasCard(
                            accentColor: largeResolved?.page.accentColor ?? .accentColor,
                            width: 328,
                            height: 326,
                            forcedColorScheme: appearance.colorScheme
                        ) {
                            if let largeResolved {
                                LargeProviderPageView(
                                    page: largeResolved.page,
                                    allProviders: providers,
                                    pageIndex: largeResolved.index,
                                    totalPages: largeResolved.total,
                                    scopeKey: "large",
                                    showRemaining: effectiveShowRemaining,
                                    selectedChartMetric: metric,
                                    selectedChartRange: range,
                                    selectedChartDeviceID: AIUsageWidgetStore.selectedChartDeviceID(scopeKey: "large"),
                                    updatedAt: largeResolved.page.updatedAt ?? payload?.updatedAt,
                                    referenceDate: referenceDate
                                )
                            } else {
                                EmptyProvidersWidgetView(family: .systemLarge)
                            }
                        }
                    }
                }
                .padding(24)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                appearance == .dark
                    ? Color(red: 0.04, green: 0.05, blue: 0.07)
                    : Color(red: 0.88, green: 0.90, blue: 0.93)
            )
        }
        .preferredColorScheme(appearance.colorScheme)
        .onAppear {
            syncStoreOverride()
        }
        .onChange(of: dataSource) { _, _ in
            syncStoreOverride()
            storeRevision += 1
        }
        .onChange(of: showRemaining) { _, _ in
            syncStoreOverride()
            storeRevision += 1
        }
        .onReceive(NotificationCenter.default.publisher(for: AIUsageWidgetStore.previewStoreDidChangeNotification)) { _ in
            storeRevision += 1
        }
        .onReceive(NotificationCenter.default.publisher(for: AIUsageWidgetStore.previewRefreshRequestedNotification)) { _ in
            referenceDate = Date()
            lastRefreshAt = referenceDate
            syncStoreOverride()
            storeRevision += 1
        }
    }

    private func widgetSlot<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
            content()
        }
    }
}
#endif
#endif
