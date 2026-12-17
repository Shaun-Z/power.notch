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

    @AppStorage("aiUsage.settings.liveExpanded") private var liveExpanded = true
    @AppStorage("aiUsage.settings.displayExpanded") private var displayExpanded = true
    @AppStorage("aiUsage.settings.providersExpanded") private var providersExpanded = false
    @AppStorage("aiUsage.settings.widgetsExpanded") private var widgetsExpanded = false
    @AppStorage("aiUsage.settings.multiMachineExpanded") private var multiMachineExpanded = false
    @State private var widgetRowHeights: [AIProviderID: CGFloat] = [:]

    var body: some View {
        ScrollViewReader { scroll in
            Form {
                liveUsageSection(scroll: scroll)
                displaySection
                providersSection
                desktopWidgetsSection
                multiMachineTrendsSection
            }
        }
        .accentColor(.effectiveAccent)
        .navigationTitle("AI Usage")
        .onAppear {
            if usageManager.lastGlobalRefresh == nil {
                Task { await usageManager.refreshAllEnabled(userInitiated: false) }
            }
        }
    }

    private func liveUsageSection(scroll: ScrollViewProxy) -> some View {
        Section(isExpanded: $liveExpanded) {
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
                let providers = usageManager.enabledProviders
                let columns = Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .top), count: providers.count == 1 ? 1 : 2)
                LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                    ForEach(providers) { provider in
                        AIUsageOverviewRow(
                            provider: provider,
                            snapshot: usageManager.snapshots[provider],
                            isRefreshing: usageManager.refreshingProviders.contains(provider),
                            showRemaining: aiUsageShowRemainingPercent,
                            hideEmails: aiUsageHideAccountEmails,
                            onRefresh: {
                                Task { await usageManager.refresh(provider: provider, userInitiated: true) }
                            },
                            onConfigure: { configure(provider, scroll: scroll) }
                        )
                    }
                }
            }
        } header: {
            Text("Live Usage & Balances")
        }
    }

    private var displaySection: some View {
        Section(isExpanded: $displayExpanded) {
            Defaults.Toggle(key: .enableAIUsageNotchTab) {
                Text("Show AI Usage tab in expanded Notch")
            }
            .help("Adds an AI Usage tab in the top-left header of the expanded Notch view.")

            LabeledContent("Auto-refresh interval") {
                Picker("Auto-refresh interval", selection: $aiUsageRefreshInterval) {
                    Text("Every 1 minute").tag(60)
                    Text("Every 2 minutes").tag(120)
                    Text("Every 5 minutes").tag(300)
                    Text("Every 15 minutes").tag(900)
                    Text("Manual only").tag(0)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .padding(.trailing, 2)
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
                    Text("Off by default to avoid Keychain prompts. Local credential files can be read without prompting.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } header: {
            Text("Display & Refresh")
        }
    }

    private var providersSection: some View {
        Section(isExpanded: $providersExpanded) {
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
                .id(Self.editorID(provider))
            }
            Text("API keys entered manually are stored locally in PowerNotch's sandboxed Application Support container (0600 permissions) without macOS Keychain prompts.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } header: {
            Text("Providers & Credentials")
        }
    }

    private static func editorID(_ provider: AIProviderID) -> String {
        "aiUsage.settings.editor.\(provider.rawValue)"
    }

    private func configure(_ provider: AIProviderID, scroll: ScrollViewProxy) {
        providersExpanded = true
        expandedProvider = provider
        Task { @MainActor in
            await Task.yield()
            withAnimation(.snappy(duration: 0.22)) {
                scroll.scrollTo(Self.editorID(provider), anchor: .top)
            }
        }
    }

    private var desktopWidgetsSection: some View {
        let enabledIDs = usageManager.enabledProviders.map(\.rawValue)
        let settings = AIUsageWidgetContentSettings.decode(widgetContentSettingsData)
        let ordered = settings.orderedProviderIDs(enabledProviderIDs: enabledIDs)
        let visible = Set(settings.visibleProviderIDs(enabledProviderIDs: enabledIDs))
        let providers = ordered.compactMap(AIProviderID.init(rawValue:))

        return Section(isExpanded: $widgetsExpanded) {
            if providers.isEmpty {
                Text("Enable a provider to customize desktop widgets.")
                    .foregroundStyle(.secondary)
            } else {
                List {
                    ForEach(providers) { provider in
                        let id = provider.rawValue
                        let isVisible = visible.contains(id)
                        let isLast = isVisible && visible.count == 1

                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "line.3.horizontal")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                                .padding(.top, 4)

                            Toggle(provider.displayName, isOn: Binding(get: { isVisible }, set: { show in
                                updateWidgetContentSettings { settings in
                                    settings.setProviderVisibility(show, providerID: id, enabledProviderIDs: enabledIDs)
                                }
                            }))
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                            .frame(width: 136, alignment: .leading)
                            .disabled(isLast)
                            .help(isLast ? "Keep at least one provider visible." : "Show this provider in desktop widgets.")

                            widgetProviderItems(provider, settings: settings, providerVisible: isVisible)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .opacity(isVisible ? 1 : 0.55)
                        }
                        .padding(.vertical, 4)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            widgetRowHeights[provider] = height
                        }
                        .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
                    }
                    .onMove { offsets, destination in
                        var reordered = ordered
                        reordered.move(fromOffsets: offsets, toOffset: destination)
                        updateWidgetContentSettings { $0.reorderProviderIDs(reordered, enabledProviderIDs: enabledIDs) }
                    }
                }
                .listStyle(.plain)
                .environment(\.defaultMinListRowHeight, 0)
                .frame(height: providers.reduce(2) { total, provider in
                    total + (widgetRowHeights[provider] ?? 48) + 1
                })
                Text("Drag providers to change their widget order.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Desktop Widgets")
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
            WidgetChipFlow() {
                ForEach(groups) { group in
                    let windowLabels = [group.outerWindow.label, group.innerWindow?.label]
                        .compactMap { $0 }
                        .joined(separator: " / ")
                    widgetItemToggle(Text(group.label), id: group.id, providerID: providerID,
                                     itemIDs: ids, visible: visible, providerVisible: providerVisible,
                                     detail: windowLabels)
                }
                if let balanceID, let balanceCurrency {
                    widgetItemToggle(Text("Balance (\(balanceCurrency))"), id: balanceID, providerID: providerID,
                                     itemIDs: ids, visible: visible, providerVisible: providerVisible,
                                     detail: String(localized: "Balance in \(balanceCurrency)"))
                }
            }
        }
    }

    private func widgetItemToggle(
        _ label: Text, id: String, providerID: String, itemIDs: [String], visible: Set<String>, providerVisible: Bool,
        detail: String
    ) -> some View {
        let isVisible = visible.contains(id)
        let isLast = providerVisible && isVisible && visible.count == 1
        let help = isLast
            ? String(localized: "Keep at least one ring or balance visible for this provider.") + "\n" + detail
            : detail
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
        .toggleStyle(WidgetItemChipStyle())
        .disabled(isLast)
        .help(help)
    }

    private func updateWidgetContentSettings(_ update: (inout AIUsageWidgetContentSettings) -> Void) {
        let previous = AIUsageWidgetContentSettings.decode(widgetContentSettingsData)
        var updated = previous
        update(&updated)
        guard updated != previous, let data = try? JSONEncoder().encode(updated) else { return }
        widgetContentSettingsData = data
    }

    private var multiMachineTrendsSection: some View {
        Section(isExpanded: $multiMachineExpanded) {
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

    private var identity: String {
        [snapshot?.sourceLabel, hideEmails ? nil : snapshot?.accountLabel]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                AIProviderIconView(provider: provider, size: 15)
                    .foregroundStyle(provider.accentColor)

                Text(provider.displayName)
                    .font(.system(size: 13, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)

                Spacer(minLength: 0)

                Button(action: onRefresh) {
                    if isRefreshing {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .buttonStyle(.borderless)
                .help("Refresh \(provider.displayName)")

                if let url = provider.dashboardURL {
                    Button {
                        NSWorkspace.shared.open(url)
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                    }
                    .buttonStyle(.borderless)
                    .help("Open \(provider.displayName) Dashboard")
                }

                Button(action: onConfigure) {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Configure")
                .help("Configure")
            }
            .font(.caption)

            if let plan = snapshot?.planName, !plan.isEmpty {
                Text(plan)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(provider.accentColor)
                    .lineLimit(1)
                    .help(plan)
            }
            if !identity.isEmpty {
                Text(identity)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(identity)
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
                    if let balance = snapshot.balance {
                        let summary = balance.settingsSummaryLine(showRemaining: showRemaining) ?? balance.formattedRemaining
                        Text(summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let note = snapshot.statusNote, !note.isEmpty {
                        Text(note)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                } else if let balance = snapshot.balance {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(balance.formattedRemaining)
                            .font(.system(size: 16, weight: .bold, design: .monospaced))
                        if let secondary = balance.settingsSummaryLine(showRemaining: showRemaining) {
                            Text(secondary)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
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
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func ringGroupRow(_ group: AIUsageRingGroup) -> some View {
        let outerPct = showRemaining ? group.outerWindow.remainingPercent : group.outerWindow.clampedUsedPercent
        let outerColor = provider.outerRingColor(for: group.outerWindow)

        if let inner = group.innerWindow {
            let innerPct = showRemaining ? inner.remainingPercent : inner.clampedUsedPercent
            let innerColor = provider.innerRingColor(for: inner)

            HStack(spacing: 6) {
                AIUsageDualRingGauge(
                    outerProgress: outerPct / 100.0,
                    innerProgress: innerPct / 100.0,
                    outerColor: outerColor,
                    innerColor: innerColor,
                    size: 28,
                    outerLineWidth: 3.4,
                    innerLineWidth: 3.0,
                    ringGap: 2.2,
                    outerTrackColor: Color.primary.opacity(0.11),
                    innerTrackColor: Color.primary.opacity(0.09)
                )
                .frame(width: 28, height: 28)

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
            HStack(spacing: 6) {
                AIUsageSingleRingGauge(
                    progress: outerPct / 100.0,
                    color: outerColor,
                    centerLabel: String(format: "%.0f%%", outerPct),
                    size: 28,
                    lineWidth: 3.2,
                    trackColor: Color.primary.opacity(0.11),
                    labelColor: .primary
                )
                .frame(width: 28, height: 28)

                windowTextLine(
                    group.outerWindow,
                    displayPct: outerPct,
                    indicatorColor: outerColor,
                    ringHint: nil
                )
            }
        }
    }

    private func windowTextLine(
        _ window: AIUsageRateWindow,
        displayPct: Double,
        indicatorColor: Color,
        ringHint: String?
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if ringHint != nil {
                Circle()
                    .fill(indicatorColor)
                    .frame(width: 5, height: 5)
            }

            Text(window.label)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)

            Text(String(format: "%.0f%% %@", displayPct, showRemaining ? "left" : "used"))
                .font(.system(.caption, design: .monospaced).weight(.bold))
                .foregroundStyle(indicatorColor)
                .fixedSize(horizontal: true, vertical: false)
        }
        .help([window.label, window.detailText, window.resetSummaryText].compactMap { $0 }.joined(separator: "\n"))
    }
}

private struct WidgetChipFlow: Layout {
    private let spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = arrange(subviews, width: bounds.width).frames
        for (subview, frame) in zip(subviews, frames) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                anchor: .topLeading, proposal: ProposedViewSize(frame.size)
            )
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> (frames: [CGRect], size: CGSize) {
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let ideal = subview.sizeThatFits(.unspecified)
            let size = ideal.width > width ? subview.sizeThatFits(ProposedViewSize(width: width, height: nil)) : ideal
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            usedWidth = max(usedWidth, x + size.width)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return (frames, CGSize(width: usedWidth, height: y + rowHeight))
    }
}

private struct WidgetItemChipStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            configuration.label
                .font(.caption2.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(configuration.isOn ? Color.accentColor.opacity(0.20) : .primary.opacity(0.07), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(configuration.isOn ? .isSelected : [])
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
    @State private var budgetInput: String = ""

    private var secretPlaceholder: String {
        switch provider {
        case .antigravity: return "Optional Google Cloud Code OAuth access token (ya29....)"
        case .mimo: return "Xiaomi MiMo API Key (sk-... or tp-...)"
        case .openrouter: return "OpenRouter API Key (sk-or-v1-...)"
        case .deepseek: return "DeepSeek API Key (sk-...)"
        case .zai: return "GLM / z.ai API Key"
        case .kimi: return "Kimi Code / Moonshot API Key"
        case .cursor: return "Cursor Cookie header or token"
        case .claude: return "Claude OAuth token"
        case .claudeAPI: return "Admin API key (sk-ant-admin...)"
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
                VStack(alignment: .leading, spacing: 12) {
                    Text(provider.credentialHint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    // Region selector for MiMo / GLM / Kimi
                    if provider.supportsRegionSelection {
                        settingsField("Endpoint / Region") {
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
                            .labelsHidden()
                            .controlSize(.small)
                        }
                    }

                    if provider == .copilot {
                        copilotDeviceFlowSection
                    }

                    // API Key / Token / Cookie stored in the PowerNotch Keychain
                    settingsField(provider == .claudeAPI ? "Admin API Key" : "API Key / Token Override") {
                        HStack(spacing: 6) {
                            Group {
                                if showPlainSecret {
                                    TextField("", text: $secretInput, prompt: Text(secretPlaceholder))
                                } else {
                                    SecureField("", text: $secretInput, prompt: Text(secretPlaceholder))
                                }
                            }
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(maxWidth: .infinity)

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

                    if provider.supportsMonthlyBudget {
                        monthlyBudgetSection(config)
                    }

                    if provider.supportsCustomBaseURL {
                        settingsField("Custom Base URL (Optional)") {
                            TextField(
                                "",
                                text: Binding(
                                    get: { config.customBaseURL },
                                    set: { newURL in
                                        var updated = config
                                        updated.customBaseURL = newURL
                                        usageManager.updateConfig(updated)
                                    }
                                ),
                                prompt: Text("Default official endpoint")
                            )
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11, design: .monospaced))
                        }
                    }
                }
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.04))
                )
            }
        }
        .padding(.vertical, 2)
        .onAppear {
            budgetInput = usageManager.config(for: provider).monthlyBudget.map(Self.formatBudget) ?? ""
            if let existing = AIUsageKeychainStore.readSecret(for: provider) {
                hasStoredSecret = true
                secretInput = existing
            } else {
                hasStoredSecret = false
            }
        }
    }

    /// Label above, control below: keeps long placeholders out of the label column.
    private func settingsField<Content: View>(
        _ title: String, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            content()
        }
    }

    @ViewBuilder
    private func monthlyBudgetSection(_ config: AIProviderConfig) -> some View {
        settingsField("Monthly Budget (USD, optional)") {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    TextField("", text: $budgetInput, prompt: Text("None"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(width: 110)
                        .onSubmit { saveBudget(config) }
                    Button("Save") { saveBudget(config) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(Self.parseBudget(budgetInput) == config.monthlyBudget)

                    if config.monthlyBudget != nil {
                        Spacer(minLength: 12)
                        Text("Show as")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Picker(
                            "Show as",
                            selection: Binding(
                                get: { config.budgetDisplayMode ?? .number },
                                set: { mode in
                                    var updated = config
                                    updated.budgetDisplayMode = mode
                                    usageManager.updateConfig(updated)
                                    Task { await usageManager.refresh(provider: provider, userInitiated: true) }
                                }
                            )
                        ) {
                            ForEach(AIBudgetDisplayMode.allCases, id: \.self) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .controlSize(.small)
                        .fixedSize()
                    }
                }
                Text(config.monthlyBudget == nil
                     ? "Without a budget, this month's spend is shown."
                     : "Remaining = budget − this month's spend.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func saveBudget(_ config: AIProviderConfig) {
        var updated = config
        updated.monthlyBudget = Self.parseBudget(budgetInput)
        budgetInput = updated.monthlyBudget.map(Self.formatBudget) ?? ""
        guard updated != config else { return }
        usageManager.updateConfig(updated)
        Task { await usageManager.refresh(provider: provider, userInitiated: true) }
    }

    /// Empty, non-numeric, or non-positive input clears the budget.
    private static func parseBudget(_ text: String) -> Double? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "$", with: "")
            .replacingOccurrences(of: ",", with: "")
        guard let value = Double(cleaned), value > 0, value.isFinite else { return nil }
        return value
    }

    private static func formatBudget(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(format: "%.2f", value)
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
