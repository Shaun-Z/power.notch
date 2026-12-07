//
//  AIUsageSettingsView.swift
//  powerNotch
//
//  Settings UI for AI Provider Usage & Balance Monitoring (OpenCode + CodexBar + Antigravity + Xiaomi MiMo + DeepSeek).
//

import AppKit
import Defaults
import SwiftUI

struct AIUsageSettingsView: View {
    @ObservedObject private var usageManager = AIUsageManager.shared
    @ObservedObject private var remote = AIUsageRemoteCoordinator.shared

    @Default(.enableAIUsageNotchTab) private var enableAIUsageNotchTab
    @Default(.aiUsageRefreshInterval) private var aiUsageRefreshInterval
    @Default(.aiUsageShowRemainingPercent) private var aiUsageShowRemainingPercent
    @Default(.aiUsageHideAccountEmails) private var aiUsageHideAccountEmails
    @Default(.aiUsageAllowExternalKeychain) private var aiUsageAllowExternalKeychain
    @Default(.aiUsageEnabledProviders) private var enabledProvidersRaw
    @Default(.aiUsageWidgetContentSettingsData) private var widgetContentSettingsData

    @State private var expandedProvider: AIProviderID?
    @State private var editingMachine: AIUsageRemoteMachine?

    var body: some View {
        Form {
            // MARK: - General & Notch Display
            Section {
                Defaults.Toggle(key: .enableAIUsageNotchTab) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Show AI Usage tab in expanded Notch")
                        Text("Adds an AI Usage tab in the top-left header of the expanded Notch view.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Picker("Auto-refresh interval", selection: $aiUsageRefreshInterval) {
                    Text("Every 1 minute").tag(60)
                    Text("Every 2 minutes").tag(120)
                    Text("Every 5 minutes").tag(300)
                    Text("Every 15 minutes").tag(900)
                    Text("Manual only").tag(0)
                }

                Defaults.Toggle(key: .aiUsageShowRemainingPercent) {
                    Text("Show remaining quota percentage instead of used percentage")
                }

                Defaults.Toggle(key: .aiUsageHideAccountEmails) {
                    Text("Hide account emails and usernames")
                }

                Defaults.Toggle(key: .aiUsageAllowExternalKeychain) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Allow reading external CLI Keychain items (Claude Code)")
                        Text("Off by default to avoid macOS Keychain prompts. File credentials (`~/.codex`, `~/.claude`, `~/.gemini`, `~/.local/share/opencode`) are read without Keychain prompts.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } header: {
                Text("Display & Refresh")
            }

            desktopWidgetsSection

            // MARK: - Multi-Machine Trends
            multiMachineTrendsSection

            // MARK: - Live Usage Overview
            Section {
                // Toolbar row inside section so it never overflows the Section header
                HStack(spacing: 8) {
                    if let last = usageManager.lastGlobalRefresh {
                        Label(
                            "Updated \(last.formatted(date: .omitted, time: .shortened))",
                            systemImage: "clock"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    } else {
                        Text("Reads local CLI credentials & API balances automatically")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Button {
                        Task {
                            await usageManager.autoDetectLocalProviders()
                        }
                    } label: {
                        Label("Auto-Detect Local", systemImage: "wand.and.stars")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        Task {
                            await usageManager.refreshAllEnabled(userInitiated: true)
                        }
                    } label: {
                        HStack(spacing: 4) {
                            if usageManager.isRefreshing {
                                ProgressView()
                                    .controlSize(.mini)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                            Text("Refresh All")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(usageManager.isRefreshing)
                }
                .padding(.vertical, 2)

                if usageManager.enabledProviders.isEmpty {
                    HStack(spacing: 10) {
                        Image(systemName: "sparkles.rectangle.stack")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("No AI Providers Enabled")
                                .font(.subheadline.weight(.semibold))
                            Text("Enable providers below or click Auto-Detect Local to scan `~/.codex`, `~/.claude`, `~/.gemini`, `~/.local/share/opencode`, Cursor, and Copilot.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 6)
                } else {
                    ForEach(usageManager.enabledProviders) { provider in
                        AIUsageOverviewRow(
                            provider: provider,
                            snapshot: usageManager.snapshots[provider],
                            isRefreshing: usageManager.refreshingProviders.contains(provider),
                            showRemaining: aiUsageShowRemainingPercent,
                            hideEmails: aiUsageHideAccountEmails,
                            onRefresh: {
                                Task {
                                    await usageManager.refresh(provider: provider, userInitiated: true)
                                }
                            },
                            onConfigure: {
                                withAnimation(.snappy(duration: 0.22)) {
                                    expandedProvider = provider
                                }
                            }
                        )
                    }
                }
            } header: {
                Text("Live Usage & Balances")
            }

            // MARK: - Providers Configuration
            Section {
                ForEach(AIProviderID.allCases) { provider in
                    AIProviderConfigurationRow(
                        provider: provider,
                        isExpanded: expandedProvider == provider,
                        onToggleExpand: {
                            withAnimation(.snappy(duration: 0.22)) {
                                expandedProvider = expandedProvider == provider ? nil : provider
                            }
                        }
                    )
                }
            } header: {
                Text("Providers & Credentials")
            } footer: {
                Text("API keys entered manually are stored locally in PowerNotch's sandboxed Application Support container (0600 permissions) without macOS Keychain prompts.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accentColor(.effectiveAccent)
        .navigationTitle("AI Usage")
        .onAppear {
            if usageManager.lastGlobalRefresh == nil {
                Task {
                    await usageManager.refreshAllEnabled(userInitiated: false)
                }
            }
        }
    }

    private var desktopWidgetsSection: some View {
        let enabledIDs = usageManager.enabledProviders.map(\.rawValue)
        let settings = AIUsageWidgetContentSettings.decode(widgetContentSettingsData)
        let ordered = settings.orderedProviderIDs(enabledProviderIDs: enabledIDs)
        let visible = Set(settings.visibleProviderIDs(enabledProviderIDs: enabledIDs))
        let providers = ordered.compactMap(AIProviderID.init(rawValue:))

        return Section {
            if providers.isEmpty {
                Text("Enable a provider to customize desktop widgets.")
                    .foregroundStyle(.secondary)
            } else {
                List {
                    ForEach(providers) { provider in
                        let id = provider.rawValue
                        let isVisible = visible.contains(id)
                        let isLast = isVisible && visible.count == 1
                        Toggle(provider.displayName, isOn: Binding(get: { isVisible }, set: { show in
                            updateWidgetContentSettings { settings in
                                settings.setProviderVisibility(show, providerID: id, enabledProviderIDs: enabledIDs)
                            }
                        }))
                        .disabled(isLast)
                        .help(isLast ? "Keep at least one provider visible." : "Show this provider in desktop widgets.")
                    }
                    .onMove { offsets, destination in
                        var reordered = ordered
                        reordered.move(fromOffsets: offsets, toOffset: destination)
                        updateWidgetContentSettings { $0.reorderProviderIDs(reordered, enabledProviderIDs: enabledIDs) }
                    }
                }
                .listStyle(.plain)
                .frame(height: CGFloat(providers.count) * 32 + 8)

                ForEach(providers) { provider in
                    widgetProviderItems(provider, settings: settings, providerVisible: visible.contains(provider.rawValue))
                }
            }
        } header: {
            Text("Desktop Widgets")
        } footer: {
            if !providers.isEmpty {
                Text("Drag providers to change their widget order. Expand a provider to choose its rings and balance.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func widgetProviderItems(
        _ provider: AIProviderID, settings: AIUsageWidgetContentSettings, providerVisible: Bool
    ) -> some View {
        let snapshot = usageManager.snapshots[provider]
        let groups = AIUsageRingGroup.build(from: snapshot?.windows ?? [])
        let balanceCurrency = snapshot?.balance.map { AIUsageCost.normalizedCurrency($0.currency) }
        let balanceID = balanceCurrency.map { AIUsageWidgetContentSettings.balanceItemID(currency: $0) }
        let ids = groups.map(\.id) + (balanceID.map { [$0] } ?? [])
        let providerID = provider.rawValue
        let visible = Set(settings.visibleItemIDs(providerID: providerID, itemIDs: ids, keepOne: providerVisible))

        if !ids.isEmpty {
            DisclosureGroup(provider.displayName) {
                ForEach(groups) { group in
                    widgetItemToggle(Text(group.label), id: group.id, providerID: providerID,
                                     itemIDs: ids, visible: visible, providerVisible: providerVisible)
                }
                if let balanceID, let balanceCurrency {
                    widgetItemToggle(Text("Balance (\(balanceCurrency))"), id: balanceID, providerID: providerID,
                                     itemIDs: ids, visible: visible, providerVisible: providerVisible)
                }
            }
        }
    }

    private func widgetItemToggle(
        _ label: Text, id: String, providerID: String, itemIDs: [String], visible: Set<String>, providerVisible: Bool
    ) -> some View {
        let isVisible = visible.contains(id)
        let isLast = providerVisible && isVisible && visible.count == 1
        return Toggle(isOn: Binding(get: { isVisible }, set: { show in
            updateWidgetContentSettings { settings in
                let enabledIDs = usageManager.enabledProviders.map(\.rawValue)
                let isProviderVisible = settings.visibleProviderIDs(enabledProviderIDs: enabledIDs).contains(providerID)
                settings.setItemVisibility(
                    show, itemID: id, providerID: providerID, itemIDs: itemIDs, providerVisible: isProviderVisible
                )
            }
        })) {
            label
        }
        .disabled(isLast)
        .help(isLast ? "Keep at least one ring or balance visible for this provider." : "Show this item in desktop widgets.")
    }

    private func updateWidgetContentSettings(_ update: (inout AIUsageWidgetContentSettings) -> Void) {
        let previous = AIUsageWidgetContentSettings.decode(widgetContentSettingsData)
        var updated = previous
        update(&updated)
        guard updated != previous, let data = try? JSONEncoder().encode(updated) else { return }
        widgetContentSettingsData = data
    }

    private var multiMachineTrendsSection: some View {
        Section {
            Defaults.Toggle(key: .aiUsageAllowRemotePull) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Allow other Macs to pull this Mac’s usage")
                    Text("Makes this Mac’s aggregate usage available to SSH clients that can sign in as this user.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            HStack {
                Text("This Mac’s device ID")
                Spacer()
                if let deviceID = usageManager.resolvedLocalSyncDeviceID() {
                    Text(deviceID)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(deviceID, forType: .string)
                    }
                    .controlSize(.small)
                } else {
                    Text("Unavailable").foregroundStyle(.secondary)
                }
            }

            let duplicates = AIUsageMultiDeviceSync.duplicateTargets(
                remote.machines.map(\.id),
                reportedDeviceIDs: remote.statuses.compactMapValues(\.reportedDeviceID)
            )
            ForEach(remote.machines) { machine in
                let other = remote.machines.first { $0.id == duplicates[machine.id] }
                remoteMachineRow(machine, duplicateName: other.map(remoteMachineName))
            }

            Button("Add Remote Machine…", systemImage: "plus") {
                editingMachine = AIUsageRemoteMachine(displayName: "", sshTarget: "")
            }

            if let syncError = usageManager.lastSyncError {
                Label(syncError, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if usageManager.ignoredSyncFileCount > 0 {
                Text("Ignored \(usageManager.ignoredSyncFileCount) invalid or unsupported peer snapshots.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if !usageManager.syncedDevices.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Detected peers").font(.subheadline)
                    ForEach(usageManager.syncedDevices) { peer in
                        HStack(spacing: 8) {
                            Text(peer.deviceName).fontWeight(.medium)
                            Text(peer.platform).foregroundStyle(.secondary)
                            if !peer.hasRecentData {
                                Text("No recent data").foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(peer.updatedAt, format: .relative(presentation: .named))
                                .foregroundStyle(.secondary)
                        }
                        .font(.caption)
                    }
                }
            }
        } header: {
            Text("Multi-Machine Trends")
        }
        .sheet(item: $editingMachine) { machine in
            AIUsageRemoteMachineEditor(machine: machine, save: remote.save)
        }
    }

    private func remoteMachineName(_ machine: AIUsageRemoteMachine) -> String {
        machine.displayName.isEmpty ? machine.sshTarget : machine.displayName
    }

    private func remoteMachineRow(_ machine: AIUsageRemoteMachine, duplicateName: String?) -> some View {
        let status = remote.statuses[machine.id]
        let busy = remote.busyIDs.contains(machine.id)
        return VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(
                get: { machine.isEnabled },
                set: { enabled in
                    var updated = machine
                    updated.isEnabled = enabled
                    remote.save(updated)
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(remoteMachineName(machine))
                        .font(.subheadline.weight(.medium))
                    Text(machine.sshTarget)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            if busy {
                Text("Connecting…").font(.caption).foregroundStyle(.secondary)
            } else if let error = status?.lastError {
                Text(error).font(.caption).foregroundStyle(.orange)
            } else if let message = status?.connectionMessage {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
            if let success = status?.lastSuccess {
                Text("Last pull: \(success.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            let cachedPeer = usageManager.syncedDevices.first { $0.deviceID == status?.reportedDeviceID }
            if let dataDate = status?.snapshotUpdatedAt ?? cachedPeer?.updatedAt {
                Text("Data from: \(dataDate, format: .relative(presentation: .named))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let platform = status?.snapshotPlatform ?? cachedPeer?.platform,
                   let receivedAt = status?.snapshotUpdatedAt == nil ? cachedPeer?.receivedAt : status?.lastSuccess,
                   AIUsageMultiDeviceSync.isSnapshotStale(
                       platform: platform, updatedAt: dataDate, receivedAt: receivedAt
                   ) {
                    Text("The remote Mac’s export was stale when pulled. Check that PowerNotch is running and allow-pull is on there.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            if let duplicateName {
                Text("Same machine as \(duplicateName).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("These targets report the same machine ID, so only one is counted. If they are different machines, regenerate the machine ID on one of them (`sudo systemd-machine-id-setup` after removing `/etc/machine-id`) or set `POWERNOTCH_DEVICE_ID` there.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if let deviceID = status?.reportedDeviceID {
                Text("Device ID: \(deviceID)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            HStack {
                Button("Test Connection") { remote.testConnection(machine.id) }
                    .disabled(busy)
                Button("Pull Now") { remote.pullNow(machine.id) }
                    .disabled(busy || !machine.isEnabled)
                Button("Edit…") { editingMachine = machine }
                Button("Remove", role: .destructive) { remote.remove(machine.id) }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.vertical, 2)
    }
}

private struct AIUsageRemoteMachineEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var machine: AIUsageRemoteMachine
    let save: (AIUsageRemoteMachine) -> Bool
    @State private var saveFailed = false

    private var validTarget: Bool { AIUsageSSH.isValidTarget(machine.sshTarget) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Remote Machine").font(.headline)
            TextField("Display name", text: $machine.displayName)
            TextField("SSH target (alias or user@host)", text: $machine.sshTarget)
                .font(.system(.body, design: .monospaced))
            if !machine.sshTarget.isEmpty && !validTarget {
                Text("Enter an SSH alias or host without spaces or options.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if saveFailed {
                Text("Couldn’t replace the previous machine’s cached snapshot.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Toggle("Enabled", isOn: $machine.isEnabled)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    if save(machine) { dismiss() } else { saveFailed = true }
                }
                .disabled(!validTarget)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 360)
    }
}

// MARK: - Full-Width Overview Row

private struct AIUsageOverviewRow: View {
    let provider: AIProviderID
    let snapshot: AIProviderSnapshot?
    let isRefreshing: Bool
    let showRemaining: Bool
    let hideEmails: Bool
    let onRefresh: () -> Void
    let onConfigure: () -> Void

    /// Source (`codex-oauth`, `agy-cli`, …) stacked over the account: in a row that already
    /// carries the name, the plan badge and the actions, two narrow lines cost less width than
    /// one long run of monospaced text.
    @ViewBuilder
    private var identityColumn: some View {
        let source = (snapshot?.sourceLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let account = hideEmails
            ? ""
            : (snapshot?.accountLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        if !source.isEmpty || !account.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                if !source.isEmpty {
                    Text(source)
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if !account.isEmpty {
                    Text(account)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .layoutPriority(-1)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Top bar: Icon + Provider Name + Plan Badge + Account + Actions
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(provider.accentColor.opacity(0.16))
                        .frame(width: 26, height: 26)
                    AIProviderIconView(provider: provider, size: 15)
                        .foregroundStyle(provider.accentColor)
                }

                Text(provider.displayName)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)

                if let plan = snapshot?.planName, !plan.isEmpty {
                    Text(plan)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(provider.accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(
                            Capsule()
                                .fill(provider.accentColor.opacity(0.14))
                        )
                        .lineLimit(1)
                }

                identityColumn

                Spacer(minLength: 4)

                // If provider has both windows AND a balance the card body already lines the
                // balance up under the rings; showing it in the header too just says it twice.
                if let snapshot, !snapshot.windows.isEmpty, let balance = snapshot.balance,
                   balance.settingsSummaryLine(showRemaining: showRemaining) == nil
                {
                    Text(balance.formattedRemaining)
                        .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }

                Button(action: onRefresh) {
                    if isRefreshing {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .medium))
                    }
                }
                .buttonStyle(.borderless)
                .help("Refresh \(provider.displayName)")

                if let url = provider.dashboardURL {
                    Button {
                        NSWorkspace.shared.open(url)
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.borderless)
                    .help("Open \(provider.displayName) Dashboard")
                }
            }

            // Body: Windows (Concentric/Single Rings + Full Text), Balance, or Error
            if let snapshot {
                if !snapshot.windows.isEmpty {
                    let groups = AIUsageRingGroup.build(from: snapshot.windows)
                    VStack(spacing: 8) {
                        ForEach(groups) { group in
                            ringGroupRow(group)
                        }
                    }
                    if let breakdown = snapshot.balance?.settingsSummaryLine(showRemaining: showRemaining) {
                        Text(breakdown)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    if let note = snapshot.statusNote, !note.isEmpty {
                        Text(note)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                } else if let balance = snapshot.balance {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(balance.formattedRemaining)
                            .font(.system(size: 16, weight: .bold, design: .monospaced))
                        if let secondary = balance.settingsSummaryLine(showRemaining: showRemaining) {
                            Text(secondary)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                    }
                    if let note = snapshot.statusNote, !note.isEmpty {
                        Text(note)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                } else if let note = snapshot.statusNote {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let err = snapshot.errorMessage, snapshot.windows.isEmpty && snapshot.balance == nil {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .font(.caption)
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Configure…", action: onConfigure)
                            .font(.caption)
                            .buttonStyle(.link)
                    }
                }
            } else {
                HStack {
                    Text("Waiting for initial refresh…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Refresh", action: onRefresh)
                        .font(.caption)
                        .buttonStyle(.link)
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func ringGroupRow(_ group: AIUsageRingGroup) -> some View {
        let outerPct = showRemaining ? group.outerWindow.remainingPercent : group.outerWindow.clampedUsedPercent
        let outerColor = provider.outerRingColor(for: group.outerWindow)

        if let inner = group.innerWindow {
            let innerPct = showRemaining ? inner.remainingPercent : inner.clampedUsedPercent
            let innerColor = provider.innerRingColor(for: inner)

            HStack(spacing: 12) {
                AIUsageDualRingGauge(
                    outerProgress: outerPct / 100.0,
                    innerProgress: innerPct / 100.0,
                    outerColor: outerColor,
                    innerColor: innerColor,
                    size: 38,
                    outerLineWidth: 3.4,
                    innerLineWidth: 3.0,
                    ringGap: 2.2,
                    outerTrackColor: Color.primary.opacity(0.11),
                    innerTrackColor: Color.primary.opacity(0.09)
                )
                // One gauge column width for every group, so the reading/reset columns below stay
                // aligned between a dual-ring pool and a single-ring one.
                .frame(width: 38, height: 38)

                VStack(alignment: .leading, spacing: 4) {
                    windowTextLine(
                        group.outerWindow,
                        displayPct: outerPct,
                        indicatorColor: outerColor,
                        ringHint: "Outer"
                    )
                    windowTextLine(
                        inner,
                        displayPct: innerPct,
                        indicatorColor: innerColor,
                        ringHint: "Inner"
                    )
                }
            }
        } else {
            HStack(spacing: 12) {
                AIUsageSingleRingGauge(
                    progress: outerPct / 100.0,
                    color: outerColor,
                    centerLabel: String(format: "%.0f%%", outerPct),
                    size: 34,
                    lineWidth: 3.2,
                    trackColor: Color.primary.opacity(0.11),
                    labelColor: .primary
                )
                .frame(width: 38, height: 38)

                windowTextLine(
                    group.outerWindow,
                    displayPct: outerPct,
                    indicatorColor: outerColor,
                    ringHint: nil
                )
            }
        }
    }

    /// Reading and countdown live in two fixed columns so they line up down the whole provider,
    /// even when one pool needs two lines of text.
    private static let percentageColumnWidth: CGFloat = 66
    private static let resetColumnWidth: CGFloat = 106

    @ViewBuilder
    private func windowTextLine(
        _ window: AIUsageRateWindow,
        displayPct: Double,
        indicatorColor: Color,
        ringHint: String?
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if ringHint != nil {
                Circle()
                    .fill(indicatorColor)
                    .frame(width: 6, height: 6)
                    .alignmentGuide(.firstTextBaseline) { dimensions in
                        dimensions[VerticalAlignment.center] + 3.5
                    }
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(window.label)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)

                // The used/limit figure belongs to the pool above it, not to the right-hand
                // columns, so it stacks under the name.
                if let detail = window.detailText {
                    Text(detail)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 6)

            Text(String(format: "%.0f%% %@", displayPct, showRemaining ? "left" : "used"))
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(indicatorColor)
                .lineLimit(1)
                .frame(width: Self.percentageColumnWidth, alignment: .trailing)

            Group {
                if let reset = window.resetSummaryText {
                    Text(reset)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Color.clear.frame(height: 0)
                }
            }
            .frame(width: Self.resetColumnWidth, alignment: .trailing)
        }
    }
}

// MARK: - Provider Configuration Row

private struct AIProviderConfigurationRow: View {
    let provider: AIProviderID
    let isExpanded: Bool
    let onToggleExpand: () -> Void

    @ObservedObject private var usageManager = AIUsageManager.shared
    @State private var secretInput: String = ""
    @State private var hasStoredSecret: Bool = false
    @State private var showPlainSecret: Bool = false

    private var secretPlaceholder: String {
        switch provider {
        case .antigravity: return "Optional Google Cloud Code OAuth access token (ya29....)"
        case .mimo: return "Xiaomi MiMo API Key (sk-... or tp-...)"
        case .openrouter: return "OpenRouter API Key (sk-or-v1-...)"
        case .deepseek: return "DeepSeek API Key (sk-...)"
        case .zai: return "GLM / z.ai API Key"
        case .kimi: return "Kimi Code / Moonshot API Key"
        case .cursor: return "Cursor Cookie header or token"
        case .claude: return "Claude OAuth token or Admin API key"
        case .codex: return "Codex OAuth access token"
        case .copilot: return "GitHub OAuth token (ghu_... / gho_...)"
        case .opencode: return "OpenCode Go API Key"
        }
    }

    var body: some View {
        let isEnabled = usageManager.isProviderEnabled(provider)
        let config = usageManager.config(for: provider)
        let isAutoDetected = usageManager.hasLocalCredentialAvailable(for: provider)

        VStack(alignment: .leading, spacing: 8) {
            // Compact single-line header row that never clips
            HStack(spacing: 8) {
                AIProviderIconView(provider: provider, size: 15)
                    .foregroundStyle(provider.accentColor)
                    .frame(width: 18)

                Text(provider.displayName)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)

                if hasStoredSecret {
                    statusBadge(text: "Key Saved", color: .green)
                } else if isAutoDetected {
                    statusBadge(text: "Local Detected", color: .blue)
                }

                Spacer(minLength: 6)

                Button(action: onToggleExpand) {
                    HStack(spacing: 3) {
                        Text(isExpanded ? "Hide" : "Configure")
                            .font(.caption)
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption2)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Toggle(
                    "",
                    isOn: Binding(
                        get: { isEnabled },
                        set: { usageManager.setProviderEnabled(provider, enabled: $0) }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 10) {
                    Text(provider.credentialHint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    // Region selector for MiMo / GLM / Kimi (menu style to prevent horizontal overflow)
                    if provider.supportsRegionSelection {
                        Picker(
                            "Endpoint / Region",
                            selection: Binding(
                                get: { config.region },
                                set: { newRegion in
                                    var updated = config
                                    updated.region = newRegion
                                    usageManager.updateConfig(updated)
                                    Task { await usageManager.refresh(provider: provider, userInitiated: true) }
                                }
                            )
                        ) {
                            ForEach(provider.availableRegions, id: \.id) { item in
                                Text(item.title).tag(item.id)
                            }
                        }
                        .pickerStyle(.menu)
                        .controlSize(.small)
                    }

                    // GitHub Copilot Device Flow Helper
                    if provider == .copilot {
                        copilotDeviceFlowSection
                    }

                    // API Key / Token / Cookie input stored in PowerNotch Keychain
                    VStack(alignment: .leading, spacing: 6) {
                        Text("API Key / Token Override:")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        HStack(spacing: 6) {
                            Group {
                                if showPlainSecret {
                                    TextField(secretPlaceholder, text: $secretInput)
                                } else {
                                    SecureField(secretPlaceholder, text: $secretInput)
                                }
                            }
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))

                            Button {
                                showPlainSecret.toggle()
                            } label: {
                                Image(systemName: showPlainSecret ? "eye.slash" : "eye")
                            }
                            .buttonStyle(.borderless)
                            .help(showPlainSecret ? "Hide secret" : "Show secret")

                            Button("Save") {
                                AIUsageKeychainStore.writeSecret(secretInput, for: provider)
                                hasStoredSecret = AIUsageKeychainStore.readSecret(for: provider) != nil
                                Task {
                                    await usageManager.refresh(provider: provider, userInitiated: true)
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(secretInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                            if hasStoredSecret {
                                Button("Clear", role: .destructive) {
                                    secretInput = ""
                                    AIUsageKeychainStore.writeSecret("", for: provider)
                                    hasStoredSecret = false
                                    Task {
                                        await usageManager.refresh(provider: provider, userInitiated: true)
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }

                    // Custom Base URL override
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Custom Base URL (Optional):")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField(
                            "Default official endpoint",
                            text: Binding(
                                get: { config.customBaseURL },
                                set: { newURL in
                                    var updated = config
                                    updated.customBaseURL = newURL
                                    usageManager.updateConfig(updated)
                                }
                            )
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                    }
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.04))
                )
            }
        }
        .padding(.vertical, 2)
        .onAppear {
            if let existing = AIUsageKeychainStore.readSecret(for: provider) {
                hasStoredSecret = true
                secretInput = existing
            } else {
                hasStoredSecret = false
            }
        }
    }

    @ViewBuilder
    private var copilotDeviceFlowSection: some View {
        HStack(spacing: 8) {
            if usageManager.isCopilotDeviceFlowRunning {
                if let code = usageManager.copilotDeviceUserCode {
                    Text("Code:")
                        .font(.caption)
                    Text(code)
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.purple.opacity(0.18))
                        )
                    Button("Copy & Open GitHub") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(code, forType: .string)
                        if let url = usageManager.copilotDeviceVerificationURI {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                } else {
                    ProgressView()
                        .controlSize(.small)
                    Text("Requesting GitHub Device Code…")
                        .font(.caption)
                }

                Button("Cancel") {
                    usageManager.cancelCopilotDeviceFlow()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else {
                Button {
                    usageManager.startCopilotDeviceFlow()
                } label: {
                    Label("Sign in with GitHub Device Flow", systemImage: "person.badge.key.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private func statusBadge(text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(
                Capsule()
                    .fill(color.opacity(0.14))
            )
            .fixedSize()
    }
}
