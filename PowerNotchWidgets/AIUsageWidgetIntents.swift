//
//  AIUsageWidgetIntents.swift
//  PowerNotchWidgets
//
//  Interactive AppIntents for flipping provider pages, switching 30-day chart metrics,
//  and requesting background refresh directly from desktop widgets.
//

import AppIntents
import Foundation
import WidgetKit

struct AIUsageWidgetProviderEntity: AppEntity {
    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "AI Provider")
    static let defaultQuery = AIUsageWidgetProviderQuery()

    let id: String
    let displayName: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(displayName)")
    }
}

struct AIUsageWidgetProviderQuery: EntityQuery {
    func suggestedEntities() async throws -> [AIUsageWidgetProviderEntity] {
        let providers = AIUsageWidgetStore.loadPayload()?.providers ?? []
        return providers.map { AIUsageWidgetProviderEntity(id: $0.id, displayName: $0.displayName) }
    }

    func entities(for identifiers: [String]) async throws -> [AIUsageWidgetProviderEntity] {
        let providers = try await suggestedEntities()
        // Preserve saved pins through temporary gaps in the payload. Only active providers are suggested.
        return identifiers.map { id in
            providers.first { $0.id == id } ?? AIUsageWidgetProviderEntity(id: id, displayName: id)
        }
    }
}

struct AIUsageWidgetConfigurationIntent: WidgetConfigurationIntent {
    static var title: LocalizedStringResource = "AI Usage Widget"
    static var description = IntentDescription("Choose a starting provider or leave it unset for Automatic.")

    @Parameter(title: "Provider")
    var provider: AIUsageWidgetProviderEntity?
}

struct AIUsageWidgetTurnPageIntent: AppIntent {
    static var title: LocalizedStringResource = "Turn AI Usage Page"
    static var description = IntentDescription("Switch to the next or previous configured AI provider in the desktop widget.")
    static var isDiscoverable: Bool { false }

    @Parameter(title: "Step")
    var step: Int

    @Parameter(title: "Widget Scope")
    var scopeKey: String

    init() {
        self.step = 1
        self.scopeKey = "medium"
    }

    init(step: Int, scopeKey: String) {
        self.step = step
        self.scopeKey = scopeKey
    }

    func perform() async throws -> some IntentResult {
        AIUsageWidgetStore.turnPage(step: step, scopeKey: scopeKey)
        WidgetCenter.shared.reloadTimelines(ofKind: AIUsageWidgetConstants.widgetKind)
        return .result()
    }
}

struct AIUsageWidgetSelectProviderIntent: AppIntent {
    static var title: LocalizedStringResource = "Select AI Provider Page"
    static var description = IntentDescription("Jump directly to a specific configured AI provider page in the desktop widget.")
    static var isDiscoverable: Bool { false }

    @Parameter(title: "Provider ID")
    var providerID: String

    @Parameter(title: "Widget Scope")
    var scopeKey: String

    init() {
        self.providerID = ""
        self.scopeKey = "medium"
    }

    init(providerID: String, scopeKey: String) {
        self.providerID = providerID
        self.scopeKey = scopeKey
    }

    func perform() async throws -> some IntentResult {
        AIUsageWidgetStore.selectProvider(id: providerID, scopeKey: scopeKey)
        WidgetCenter.shared.reloadTimelines(ofKind: AIUsageWidgetConstants.widgetKind)
        return .result()
    }
}

struct AIUsageWidgetSelectChartMetricIntent: AppIntent {
    static var title: LocalizedStringResource = "Select 30-Day Chart Metric"
    static var description = IntentDescription("Switch the 30-day usage line chart between Tokens, Spend, and Requests.")
    static var isDiscoverable: Bool { false }

    @Parameter(title: "Metric")
    var metricRaw: String

    @Parameter(title: "Widget Scope")
    var scopeKey: String

    init() {
        self.scopeKey = "large"
        self.metricRaw = AIUsageChartMetric.tokens.rawValue
    }

    init(metric: AIUsageChartMetric, scopeKey: String) {
        self.scopeKey = scopeKey
        self.metricRaw = metric.rawValue
    }

    func perform() async throws -> some IntentResult {
        if let metric = AIUsageChartMetric(rawValue: metricRaw) {
            AIUsageWidgetStore.setSelectedChartMetric(metric, scopeKey: scopeKey)
            WidgetCenter.shared.reloadTimelines(ofKind: AIUsageWidgetConstants.widgetKind)
        }
        return .result()
    }
}

struct AIUsageWidgetSelectChartRangeIntent: AppIntent {
    static var title: LocalizedStringResource = "Select Trend Range"
    static var description = IntentDescription("Switch the usage line chart between 24 hours, 7 days, and 30 days.")
    static var isDiscoverable: Bool { false }

    @Parameter(title: "Range")
    var rangeRaw: String

    @Parameter(title: "Widget Scope")
    var scopeKey: String

    init() {
        self.scopeKey = "large"
        self.rangeRaw = AIUsageChartRange.month.rawValue
    }

    init(range: AIUsageChartRange, scopeKey: String) {
        self.scopeKey = scopeKey
        self.rangeRaw = range.rawValue
    }

    func perform() async throws -> some IntentResult {
        if let range = AIUsageChartRange(rawValue: rangeRaw) {
            AIUsageWidgetStore.setSelectedChartRange(range, scopeKey: scopeKey)
            WidgetCenter.shared.reloadTimelines(ofKind: AIUsageWidgetConstants.widgetKind)
        }
        return .result()
    }
}

struct AIUsageWidgetSelectChartDeviceIntent: AppIntent {
    static var title: LocalizedStringResource = "Select Trend Device"
    static var description = IntentDescription("Show usage trends for all devices or one device.")
    static var isDiscoverable: Bool { false }

    @Parameter(title: "Device ID")
    var deviceID: String?

    @Parameter(title: "Widget Scope")
    var scopeKey: String

    init() {
        self.scopeKey = "large"
    }

    init(deviceID: String?, scopeKey: String) {
        self.scopeKey = scopeKey
        self.deviceID = deviceID
    }

    func perform() async throws -> some IntentResult {
        AIUsageWidgetStore.setSelectedChartDeviceID(deviceID, scopeKey: scopeKey)
        WidgetCenter.shared.reloadTimelines(ofKind: AIUsageWidgetConstants.widgetKind)
        return .result()
    }
}

struct AIUsageWidgetRefreshIntent: AppIntent {
    static var title: LocalizedStringResource = "Refresh AI Usage"
    static var description = IntentDescription("Request PowerNotch to refresh AI usage data.")
    static var isDiscoverable: Bool { false }

    init() {}

    func perform() async throws -> some IntentResult {
        DistributedNotificationCenter.default().postNotificationName(
            AIUsageWidgetConstants.refreshRequestNotification,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        #if WIDGET_PREVIEW_HOST
        Task { @MainActor in
            NotificationCenter.default.post(
                name: AIUsageWidgetStore.previewRefreshRequestedNotification,
                object: nil
            )
        }
        #endif
        WidgetCenter.shared.reloadTimelines(ofKind: AIUsageWidgetConstants.widgetKind)
        return .result()
    }
}
