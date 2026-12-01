//
//  AIUsageWidgetModels.swift
//  PowerNotchWidgets
//
//  Shared data contract and App Group / widget-local persistence for desktop widgets.
//

import AppKit
import Foundation
import SwiftUI

typealias AIUsageWidgetConstants = AIUsageWidgetSharedConstants

extension AIUsageWidgetProviderPage {
    var accentColor: Color {
        Color(red: accentRed, green: accentGreen, blue: accentBlue)
    }

    var baseInnerColor: Color {
        Color(red: innerRed, green: innerGreen, blue: innerBlue)
    }

    func outerRingColor(for window: AIUsageWidgetWindow) -> Color {
        if window.clampedUsedPercent >= 95 { return .red }
        if window.clampedUsedPercent >= 80 { return .orange }
        return accentColor
    }

    func innerRingColor(for window: AIUsageWidgetWindow) -> Color {
        if window.clampedUsedPercent >= 95 { return .red }
        if window.clampedUsedPercent >= 80 { return .orange }
        return baseInnerColor
    }

}

// MARK: - App Group Store & Pagination State

enum AIUsageWidgetStore {
    private static let chartMetricKey = "aiUsageWidget.large.selectedChartMetric"
    private static let chartDeviceKey = "aiUsageWidget.large.selectedChartDevice"
    private static let chartRangeKey = "aiUsageWidget.large.selectedChartRange"

    #if WIDGET_PREVIEW_HOST
    static let previewStoreDidChangeNotification = Notification.Name("AIUsageWidgetPreviewStoreDidChange")
    static let previewRefreshRequestedNotification = Notification.Name("AIUsageWidgetPreviewRefreshRequested")

    private static let previewLock = NSLock()
    nonisolated(unsafe) private static var _previewPayloadOverride: AIUsageWidgetPayload?

    static var previewPayloadOverride: AIUsageWidgetPayload? {
        get { previewLock.withLock { _previewPayloadOverride } }
        set { previewLock.withLock { _previewPayloadOverride = newValue } }
    }

    private static func notifyPreviewStoreChanged() {
        Task { @MainActor in
            NotificationCenter.default.post(name: previewStoreDidChangeNotification, object: nil)
        }
    }

    static func resetPreviewState() {
        for familyKey in ["small", "medium", "large", "other"] {
            defaults.removeObject(forKey: pageKey(for: familyKey))
        }
        defaults.removeObject(forKey: chartMetricKey)
        defaults.removeObject(forKey: chartRangeKey)
        defaults.removeObject(forKey: chartDeviceKey)
        notifyPreviewStoreChanged()
    }
    #endif

    private static func payloadFileURL() -> URL? {
        AIUsageWidgetSharedConstants.payloadFileURL()
    }

    private static var defaults: UserDefaults {
        guard AIUsageWidgetSharedConstants.hasTeamPrefixedAppGroup() else { return .standard }
        return UserDefaults(suiteName: AIUsageWidgetConstants.appGroupID) ?? .standard
    }

    private static func pageKey(for familyKey: String) -> String {
        "aiUsageWidget.selectedProvider.\(familyKey)"
    }

    static func loadDiskPayload() -> AIUsageWidgetPayload? {
        guard let url = payloadFileURL(),
              let data = try? Data(contentsOf: url)
        else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(AIUsageWidgetPayload.self, from: data)
    }

    static func loadPayload() -> AIUsageWidgetPayload? {
        #if WIDGET_PREVIEW_HOST
        if let override = previewPayloadOverride {
            return override
        }
        #endif
        return loadDiskPayload()
    }

    static func selectedProviderID(for familyKey: String) -> String? {
        defaults.string(forKey: pageKey(for: familyKey))
    }

    static func setSelectedProviderID(_ id: String, for familyKey: String) {
        defaults.set(id, forKey: pageKey(for: familyKey))
        #if WIDGET_PREVIEW_HOST
        notifyPreviewStoreChanged()
        #endif
    }

    static func selectedChartMetric() -> AIUsageChartMetric {
        guard let raw = defaults.string(forKey: chartMetricKey),
              let metric = AIUsageChartMetric(rawValue: raw)
        else { return .tokens }
        return metric
    }

    static func setSelectedChartMetric(_ metric: AIUsageChartMetric) {
        defaults.set(metric.rawValue, forKey: chartMetricKey)
        #if WIDGET_PREVIEW_HOST
        notifyPreviewStoreChanged()
        #endif
    }

    static func selectedChartRange() -> AIUsageChartRange {
        guard let raw = defaults.string(forKey: chartRangeKey),
              let range = AIUsageChartRange(rawValue: raw)
        else { return .month }
        return range
    }

    static func setSelectedChartRange(_ range: AIUsageChartRange) {
        defaults.set(range.rawValue, forKey: chartRangeKey)
        #if WIDGET_PREVIEW_HOST
        notifyPreviewStoreChanged()
        #endif
    }

    static func selectedChartDeviceID() -> String? {
        defaults.string(forKey: chartDeviceKey)
    }

    static func setSelectedChartDeviceID(_ deviceID: String?) {
        if let deviceID {
            defaults.set(deviceID, forKey: chartDeviceKey)
        } else {
            defaults.removeObject(forKey: chartDeviceKey)
        }
        #if WIDGET_PREVIEW_HOST
        notifyPreviewStoreChanged()
        #endif
    }

    static func resolvePage(
        in providers: [AIUsageWidgetProviderPage],
        familyKey: String
    ) -> (page: AIUsageWidgetProviderPage, index: Int, total: Int)? {
        guard !providers.isEmpty else { return nil }
        if let savedID = selectedProviderID(for: familyKey),
           let idx = providers.firstIndex(where: { $0.id == savedID })
        {
            return (providers[idx], idx, providers.count)
        }
        return (providers[0], 0, providers.count)
    }

    static func turnPage(step: Int, familyKey: String) {
        guard let payload = loadPayload(), !payload.providers.isEmpty else { return }
        let providers = payload.providers
        let currentIndex = resolvePage(in: providers, familyKey: familyKey)?.index ?? 0
        let count = providers.count
        let nextIndex = ((currentIndex + step) % count + count) % count
        setSelectedProviderID(providers[nextIndex].id, for: familyKey)
    }

    static func selectProvider(id: String, familyKey: String) {
        guard let payload = loadPayload(),
              payload.providers.contains(where: { $0.id == id })
        else { return }
        setSelectedProviderID(id, for: familyKey)
    }
}

struct WidgetProviderBrandIcon: View {
    let iconAssetName: String
    let symbolName: String
    let size: CGFloat

    var body: some View {
        Group {
            if NSImage(named: NSImage.Name(iconAssetName)) != nil {
                Image(iconAssetName)
                    .renderingMode(.template)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: symbolName)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            }
        }
        .frame(width: size, height: size)
    }
}
