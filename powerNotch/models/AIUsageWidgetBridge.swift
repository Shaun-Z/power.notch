//
//  AIUsageWidgetBridge.swift
//  powerNotch
//
//  App Group / read-only file snapshot writer and widget notification bridge.
//

import AppKit
import Defaults
import Foundation
import SwiftUI
import WidgetKit

typealias AIUsageWidgetBridgeConstants = AIUsageWidgetSharedConstants

enum AIUsageWidgetSync {
    private static func containerFileURL() -> URL? {
        AIUsageWidgetSharedConstants.payloadFileURL()
    }

    static func sync(
        enabledProviders: [AIProviderID],
        snapshots: [AIProviderID: AIProviderSnapshot],
        dailyHistories: [AIProviderID: [AIUsageWidgetDailyPoint]] = [:],
        hourlyHistories: [AIProviderID: [AIUsageWidgetDailyPoint]] = [:],
        deviceHistories: [AIProviderID: [AIUsageWidgetDeviceHistory]] = [:],
        showRemainingPercent: Bool,
        hideAccountEmails: Bool
    ) {
        let timeZone = TimeZone.current
        let opaqueIDSalt: String? = {
            guard !deviceHistories.isEmpty else { return nil }
            if let saved = Defaults[.aiUsageWidgetDeviceIDSalt] { return saved }
            let salt = UUID().uuidString
            Defaults[.aiUsageWidgetDeviceIDSalt] = salt
            return salt
        }()
        let pages: [AIUsageWidgetProviderPage] = enabledProviders.map { provider in
            let snap = snapshots[provider]
            let accentRGB = rgbComponents(for: provider.accentColor)
            let innerRGB = innerRGBComponents(for: provider)

            let groups: [AIUsageWidgetRingGroup] = {
                guard let windows = snap?.windows, !windows.isEmpty else { return [] }
                return AIUsageRingGroup.build(from: windows).map { group in
                    AIUsageWidgetRingGroup(
                        id: group.id,
                        label: group.label,
                        outerWindow: AIUsageWidgetWindow(
                            id: group.outerWindow.id,
                            label: group.outerWindow.label,
                            usedPercent: group.outerWindow.clampedUsedPercent,
                            detailText: group.outerWindow.detailText,
                            resetAt: group.outerWindow.resetAt,
                            isEstimated: group.outerWindow.isEstimated
                        ),
                        innerWindow: group.innerWindow.map { inner in
                            AIUsageWidgetWindow(
                                id: inner.id,
                                label: inner.label,
                                usedPercent: inner.clampedUsedPercent,
                                detailText: inner.detailText,
                                resetAt: inner.resetAt,
                                isEstimated: inner.isEstimated
                            )
                        }
                    )
                }
            }()

            let widgetBalance: AIUsageWidgetBalance? = snap?.balance.map { bal in
                AIUsageWidgetBalance(
                    currency: bal.currency,
                    remaining: bal.remaining,
                    usedThisPeriod: bal.usedThisPeriod,
                    limit: bal.limit,
                    periodLabel: bal.periodLabel,
                    formattedRemaining: bal.formattedRemaining,
                    compactFormattedRemaining: bal.compactFormattedRemaining,
                    formattedBreakdown: bal.formattedBreakdown(showRemaining: showRemainingPercent)
                )
            }

            let history = dailyHistories[provider] ?? []
            let hourlyHistory = hourlyHistories[provider] ?? []
            // One axis for both windows, so switching 30D -> 1D never changes the currency.
            let currencySymbol = (history + hourlyHistory).compactMap(\.selectedCost).first?.chartCurrencyPrefix ?? ""

            return AIUsageWidgetProviderPage(
                id: provider.rawValue,
                displayName: provider.displayName,
                shortName: provider.shortName,
                iconAssetName: provider.iconAssetName,
                symbolName: provider.symbolName,
                accentRed: accentRGB.r,
                accentGreen: accentRGB.g,
                accentBlue: accentRGB.b,
                innerRed: innerRGB.r,
                innerGreen: innerRGB.g,
                innerBlue: innerRGB.b,
                planName: snap?.planName,
                accountLabel: hideAccountEmails ? nil : snap?.accountLabel,
                sourceLabel: snap?.sourceLabel,
                statusNote: snap?.statusNote,
                errorMessage: snap?.errorMessage,
                updatedAt: snap?.updatedAt,
                ringGroups: groups,
                balance: widgetBalance,
                dailyHistory: history,
                hourlyHistory: hourlyHistory.map { $0.widgetHour(in: timeZone) },
                costCurrencySymbol: currencySymbol,
                deviceHistories: deviceHistories[provider].map {
                    AIUsageWidgetDeviceSelection.labeledHistories(
                        $0, hideDeviceNames: hideAccountEmails, opaqueIDSalt: opaqueIDSalt
                    ).map { history in
                        AIUsageWidgetDeviceHistory(
                            deviceID: history.deviceID,
                            displayName: history.displayName,
                            platform: history.platform,
                            isLocal: history.isLocal,
                            updatedAt: history.updatedAt,
                            dailyHistory: history.dailyHistory,
                            hourlyHistory: history.hourlyHistory.map { $0.widgetHour(in: timeZone) }
                        )
                    }
                }
            )
        }

        let payload = AIUsageWidgetPayload(
            schemaVersion: AIUsageWidgetSharedConstants.currentSchemaVersion,
            updatedAt: Date(),
            showRemainingPercent: showRemainingPercent,
            hideAccountEmails: hideAccountEmails,
            providers: pages
        )

        guard let fileURL = containerFileURL() else {
            WidgetCenter.shared.reloadTimelines(ofKind: AIUsageWidgetBridgeConstants.widgetKind)
            return
        }

        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(payload)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Non-fatal: widget will keep last good snapshot if container write fails
        }

        WidgetCenter.shared.reloadTimelines(ofKind: AIUsageWidgetBridgeConstants.widgetKind)
    }

    private static func rgbComponents(for color: SwiftUI.Color) -> (r: Double, g: Double, b: Double) {
        if let nsColor = NSColor(color).usingColorSpace(.sRGB) {
            return (
                r: Double(nsColor.redComponent),
                g: Double(nsColor.greenComponent),
                b: Double(nsColor.blueComponent)
            )
        }
        return (0.36, 0.62, 0.98)
    }

    private static func innerRGBComponents(for provider: AIProviderID) -> (r: Double, g: Double, b: Double) {
        switch provider {
        case .copilot, .deepseek, .zai, .openrouter, .opencode:
            return (0.72, 0.56, 1.0)
        default:
            return (0.36, 0.78, 1.0)
        }
    }
}
