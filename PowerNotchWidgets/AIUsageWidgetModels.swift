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
    private static let statePrefix = "aiUsageWidget."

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
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(statePrefix) {
            defaults.removeObject(forKey: key)
        }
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

    private static func pageKey(for scopeKey: String) -> String {
        "\(statePrefix)selectedProvider.\(scopeKey)"
    }

    private static func chartKey(_ state: String, scopeKey: String) -> String {
        "\(statePrefix)\(scopeKey).\(state)"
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

    static func selectedProviderID(for scopeKey: String) -> String? {
        defaults.string(forKey: pageKey(for: scopeKey))
    }

    static func setSelectedProviderID(_ id: String, for scopeKey: String) {
        defaults.set(id, forKey: pageKey(for: scopeKey))
        #if WIDGET_PREVIEW_HOST
        notifyPreviewStoreChanged()
        #endif
    }

    static func selectedChartMetric(scopeKey: String) -> AIUsageChartMetric {
        guard let raw = defaults.string(forKey: chartKey("selectedChartMetric", scopeKey: scopeKey)),
              let metric = AIUsageChartMetric(rawValue: raw)
        else { return .tokens }
        return metric
    }

    static func setSelectedChartMetric(_ metric: AIUsageChartMetric, scopeKey: String) {
        defaults.set(metric.rawValue, forKey: chartKey("selectedChartMetric", scopeKey: scopeKey))
        #if WIDGET_PREVIEW_HOST
        notifyPreviewStoreChanged()
        #endif
    }

    static func selectedChartRange(scopeKey: String) -> AIUsageChartRange {
        guard let raw = defaults.string(forKey: chartKey("selectedChartRange", scopeKey: scopeKey)),
              let range = AIUsageChartRange(rawValue: raw)
        else { return .month }
        return range
    }

    static func setSelectedChartRange(_ range: AIUsageChartRange, scopeKey: String) {
        defaults.set(range.rawValue, forKey: chartKey("selectedChartRange", scopeKey: scopeKey))
        #if WIDGET_PREVIEW_HOST
        notifyPreviewStoreChanged()
        #endif
    }

    static func selectedChartDeviceID(scopeKey: String) -> String? {
        defaults.string(forKey: chartKey("selectedChartDevice", scopeKey: scopeKey))
    }

    static func setSelectedChartDeviceID(_ deviceID: String?, scopeKey: String) {
        if let deviceID {
            defaults.set(deviceID, forKey: chartKey("selectedChartDevice", scopeKey: scopeKey))
        } else {
            defaults.removeObject(forKey: chartKey("selectedChartDevice", scopeKey: scopeKey))
        }
        #if WIDGET_PREVIEW_HOST
        notifyPreviewStoreChanged()
        #endif
    }

    static func resolvePage(
        in providers: [AIUsageWidgetProviderPage],
        scopeKey: String,
        advancingBy step: Int = 0
    ) -> (page: AIUsageWidgetProviderPage, index: Int, total: Int)? {
        let separator = scopeKey.range(of: AIUsageWidgetPageSelection.pinnedScopeSeparator)
        let family = separator.map { String(scopeKey[..<$0.lowerBound]) } ?? scopeKey
        let pinnedID = separator.map { String(scopeKey[$0.upperBound...]) }
        let pinAvailable = pinnedID.map { pin in providers.contains { $0.id == pin } } ?? false
        let readScopes = AIUsageWidgetPageSelection.readScopes(
            familyKey: family, pinnedProviderID: pinnedID, pinAvailable: pinAvailable
        )
        return AIUsageWidgetPageSelection.stepPage(
            in: providers,
            pinnedProviderID: pinnedID,
            savedProviderID: readScopes.first.flatMap { selectedProviderID(for: $0) },
            automaticProviderID: readScopes.dropFirst().first.flatMap { selectedProviderID(for: $0) },
            by: step
        )
    }

    static func turnPage(step: Int, scopeKey: String) {
        guard let payload = loadPayload(),
              let next = resolvePage(in: payload.providers, scopeKey: scopeKey, advancingBy: step)
        else { return }
        setSelectedProviderID(next.page.id, for: scopeKey)
    }

    static func selectProvider(id: String, scopeKey: String) {
        guard let payload = loadPayload(),
              payload.providers.contains(where: { $0.id == id })
        else { return }
        setSelectedProviderID(id, for: scopeKey)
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
