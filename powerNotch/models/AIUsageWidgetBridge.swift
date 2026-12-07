//
//  AIUsageWidgetBridge.swift
//  powerNotch
//
//  App Group / read-only file snapshot writer and widget notification bridge.
//

import AppKit
import CoreServices
import Darwin
import Defaults
import Foundation
import os
import SwiftUI
import WidgetKit

typealias AIUsageWidgetBridgeConstants = AIUsageWidgetSharedConstants

final class AIUsageWidgetExtensionLifecycle: @unchecked Sendable {
    private typealias Policy = AIUsageWidgetStaleExtensionPolicy
    private static let shared = AIUsageWidgetExtensionLifecycle()
    private static let logger = Logger(subsystem: "com.powernotch.app", category: "widget-lifecycle")

    // Both the registration record and the retry deadline are accessed under this lock.
    private let lock = NSLock()
    private var registeredBinary: (dev: Int32, ino: UInt64)?
    private var followUpDeadline: ContinuousClock.Instant?

    /// Call off the main thread. If an extension is evicted, give its job time to exit before retrying.
    static func reconcileBeforeReload() {
        let environment = ProcessInfo.processInfo.environment
        guard environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1",
              environment["XCODE_RUNNING_FOR_PLAYGROUNDS"] != "1",
              let appex = Bundle.main.builtInPlugInsURL?.appendingPathComponent("PowerNotchWidgetsExtension.appex")
        else { return }

        let evicted = shared.lock.withLock { shared.reconcile(appex: appex) }
        if evicted { shared.scheduleFollowUp() }
    }

    private func reconcile(appex: URL) -> Bool {
        let path = appex.appendingPathComponent("Contents/MacOS/PowerNotchWidgetsExtension").path
        var info = stat()
        guard stat(path, &info) == 0 else { return false }
        let expected = Policy.ExpectedBinary(
            expectedPath: path, expectedDev: info.st_dev, expectedIno: info.st_ino,
            diskChangedAt: max(Self.timestamp(info.st_mtimespec), Self.timestamp(info.st_ctimespec))
        )

        if registeredBinary?.dev != expected.expectedDev || registeredBinary?.ino != expected.expectedIno {
            let appStatus = LSRegisterURL(Bundle.main.bundleURL as CFURL, true)
            let extensionStatus = LSRegisterURL(appex as CFURL, true)
            if appStatus == noErr, extensionStatus == noErr {
                registeredBinary = (expected.expectedDev, expected.expectedIno)
            }
            Self.logger.info("Registered widget with LaunchServices (app status: \(appStatus, privacy: .public), extension status: \(extensionStatus, privacy: .public)).")
        }

        let uid = getuid()
        let selfPID = getpid()
        let candidates = Self.processIDs().compactMap { pid -> Policy.Candidate? in
            guard pid > 0, pid != selfPID else { return nil }
            return Self.candidate(pid: pid, uid: uid)
        }
        let stale = Policy.stalePIDs(expected: expected, candidates: candidates, currentPID: selfPID, currentUID: uid)
        var evicted = false
        for pid in stale {
            // Recheck identity before signaling since a PID can have been reused since enumeration.
            guard let original = candidates.first(where: { $0.pid == pid }),
                  let current = Self.candidate(pid: pid, uid: uid),
                  current.startedAt == original.startedAt,
                  current.executablePath == original.executablePath,
                  !Policy.stalePIDs(expected: expected, candidates: [current], currentPID: selfPID, currentUID: uid).isEmpty
            else { continue }
            if kill(pid, SIGTERM) == 0 {
                evicted = true
                Self.logger.info("Evicted stale widget process \(pid, privacy: .public).")
            }
        }
        return evicted
    }

    private static func processIDs() -> [Int32] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [Int32](repeating: 0, count: Int(count) + 64)
        while true {
            let read = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
            guard read > 0 else { return [] }
            if read < pids.count { return Array(pids.prefix(Int(read))) }
            pids.append(contentsOf: repeatElement(0, count: pids.count))
        }
    }

    private static func candidate(pid: Int32, uid: UInt32) -> Policy.Candidate? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == uid else { return nil }
        // PROC_PIDPATHINFO_MAXSIZE is a C macro that Swift does not import.
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0,
              let path = buffer.withUnsafeBufferPointer({ $0.baseAddress.flatMap { String(validatingCString: $0) } }),
              path.hasSuffix(Policy.executableSuffix) else { return nil }

        let mapped = mappedBinary(pid: pid)
        let startedAt = info.pbi_start_tvsec > 0
            ? TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000 : nil
        return Policy.Candidate(
            pid: pid, uid: info.pbi_uid, executablePath: path,
            mappedDev: mapped?.dev, mappedIno: mapped?.ino, startedAt: startedAt
        )
    }

    private static func mappedBinary(pid: Int32) -> (dev: Int32, ino: UInt64)? {
        var address: UInt64 = 0
        var region = proc_regionwithpathinfo()
        let size = Int32(MemoryLayout<proc_regionwithpathinfo>.size)
        for _ in 0..<16 {
            guard proc_pidinfo(pid, PROC_PIDREGIONPATHINFO, address, &region, size) == size else { return nil }
            let vnode = region.prp_vip.vip_vi.vi_stat
            if vnode.vst_ino != 0 { return (Int32(bitPattern: vnode.vst_dev), vnode.vst_ino) }
            let (nextAddress, overflow) = region.prp_prinfo.pri_address.addingReportingOverflow(region.prp_prinfo.pri_size)
            guard !overflow, nextAddress > address else { return nil }
            address = nextAddress
        }
        return nil
    }

    private static func timestamp(_ value: timespec) -> TimeInterval {
        TimeInterval(value.tv_sec) + TimeInterval(value.tv_nsec) / 1_000_000_000
    }

    private func scheduleFollowUp() {
        let clock = ContinuousClock()
        let startTask = lock.withLock {
            let wasPending = followUpDeadline != nil
            followUpDeadline = clock.now.advanced(by: .milliseconds(250))
            return !wasPending
        }
        guard startTask else { return }
        Task.detached(priority: .utility) { [self] in
            while let deadline = lock.withLock({ followUpDeadline }) {
                try? await clock.sleep(until: deadline)
                let shouldReload = lock.withLock {
                    guard followUpDeadline == deadline else { return false }
                    followUpDeadline = nil
                    return true
                }
                if shouldReload {
                    for kind in AIUsageWidgetBridgeConstants.allWidgetKinds {
                        WidgetCenter.shared.reloadTimelines(ofKind: kind)
                    }
                    return
                }
            }
        }
    }
}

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
        hideAccountEmails: Bool,
        contentSettings: AIUsageWidgetContentSettings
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
            providers: contentSettings.filter(pages: pages)
        )

        guard let fileURL = containerFileURL() else {
            reloadTimelines()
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

        reloadTimelines()
    }

    private static func reloadTimelines() {
        Task.detached(priority: .utility) {
            AIUsageWidgetExtensionLifecycle.reconcileBeforeReload()
            for kind in AIUsageWidgetBridgeConstants.allWidgetKinds {
                WidgetCenter.shared.reloadTimelines(ofKind: kind)
            }
        }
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
