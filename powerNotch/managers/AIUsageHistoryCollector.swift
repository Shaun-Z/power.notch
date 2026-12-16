//
//  AIUsageHistoryCollector.swift
//  powerNotch
//
//  Collects 30-day daily usage history (tokens, spend, requests) per AI provider from:
//  - Local Antigravity SQLite conversation DBs
//  - Timestamped local OpenAI Codex rollout JSONL sessions
//  - Local Claude Code project JSONL logs
//  - Local OpenCode SQLite database (mapped across providers)
//  - Persistent 30-day rolling balance-delta ledger for API balance providers (DeepSeek, MiMo, OpenRouter, etc.)
//

import Foundation
import os
import SQLite3

private struct AIUsageProviderLedger: Codable, Sendable {
    var balanceUnitVersion: Int?
    var lastObservedRemaining: Double?
    var lastObservedCurrency: String?
    var lastObservedUsedThisPeriod: Double?
    var daily: [String: AIUsageLedgerEntry] = [:]
}

private struct AIUsagePersistentLedger: Codable, Sendable {
    var providers: [String: AIUsageProviderLedger] = [:]
}

enum AIUsageHistoryCollector {
    private static let cancelledCollection = AIUsageHistoryCollectionResult(
        daily: [:], hourly: [:], deviceHistories: [:], syncedDevices: [], syncError: nil, ignoredSyncFileCount: 0
    )

    private static let ledgerLock = NSLock()
    private static let ledgerLogger = Logger(subsystem: "com.powernotch.app", category: "usage-ledger")

    private static func ledgerFileURL() -> URL? {
        AIUsageWidgetSharedConstants.ledgerFileURL()
    }

    /// Generates the ordered list of the last `days` local calendar day keys ("YYYY-MM-DD"), oldest first.
    nonisolated static func recentDayKeys(days: Int = 30, now: Date = Date()) -> [String] {
        AIUsageTrendWindow.dayKeys(days: days, now: now)
    }

    nonisolated private static func makeDayFormatter() -> DateFormatter {
        AIUsageTrendWindow.dayFormatter()
    }

    /// Records latest snapshot balances into the persistent 30-day ledger to accumulate daily spend for API-balance providers.
    nonisolated static func recordLedgerObservation(
        snapshots: [AIProviderID: AIProviderSnapshot],
        now: Date = Date()
    ) {
        guard let url = ledgerFileURL() else { return }
        ledgerLock.lock()
        defer { ledgerLock.unlock() }
        var ledger = loadLedger(from: url)
        let validKeys = Set(recentDayKeys(days: 35, now: now))
        let todayKey = makeDayFormatter().string(from: now)

        for (provider, snapshot) in snapshots {
            var pLedger = ledger.providers[provider.rawValue] ?? AIUsageProviderLedger()
            // Prune entries older than 35 days
            pLedger.daily = pLedger.daily.filter { validKeys.contains($0.key) }

            if let balance = snapshot.balance {
                if balance.remaining != nil || balance.usedThisPeriod != nil,
                   ClaudeCachedUsagePolicy.requiresLedgerBaselineReset(
                       providerRawValue: provider.rawValue, balanceUnitVersion: pLedger.balanceUnitVersion
                   ) {
                    // Older Claude balances were saved as minor units. Keep daily history and rebase only the observation.
                    pLedger.lastObservedRemaining = nil
                    pLedger.lastObservedUsedThisPeriod = nil
                    pLedger.lastObservedCurrency = nil
                    pLedger.balanceUnitVersion = ClaudeCachedUsagePolicy.claudeLedgerBalanceUnitVersion
                }
                let currency = balance.currency.uppercased()
                let spendSource = AIUsageLedgerSpendSource.source(
                    providerRawValue: provider.rawValue,
                    hasRemaining: balance.remaining != nil,
                    hasUsed: balance.usedThisPeriod != nil
                )
                if spendSource == .remainingDrop, let remaining = balance.remaining {
                    pLedger.lastObservedUsedThisPeriod = nil
                    if let prev = pLedger.lastObservedRemaining,
                       pLedger.lastObservedCurrency == currency
                    {
                        let spentDelta = prev - remaining
                        if spentDelta > 0.0001 {
                            var entry = pLedger.daily[todayKey] ?? AIUsageLedgerEntry()
                            entry.addBalanceDelta(spentDelta, currency: currency)
                            if entry.requests == 0 {
                                entry.requests = 1
                            }
                            pLedger.daily[todayKey] = entry
                        }
                    }
                    pLedger.lastObservedRemaining = remaining
                    pLedger.lastObservedCurrency = currency
                } else if spendSource == .usedRise, let used = balance.usedThisPeriod {
                    pLedger.lastObservedRemaining = nil
                    if let prevUsed = pLedger.lastObservedUsedThisPeriod,
                       pLedger.lastObservedCurrency == currency
                    {
                        let usedDelta = used - prevUsed
                        if usedDelta > 0.0001 {
                            var entry = pLedger.daily[todayKey] ?? AIUsageLedgerEntry()
                            entry.addBalanceDelta(usedDelta, currency: currency)
                            pLedger.daily[todayKey] = entry
                        }
                    }
                    pLedger.lastObservedUsedThisPeriod = used
                    pLedger.lastObservedCurrency = currency
                }
            }

            ledger.providers[provider.rawValue] = pLedger
        }

        saveLedger(ledger, to: url)
    }

    struct AIUsageHistoryCollectionResult: Sendable {
        let daily: [AIProviderID: [AIUsageWidgetDailyPoint]]
        let hourly: [AIProviderID: [AIUsageWidgetDailyPoint]]
        let deviceHistories: [AIProviderID: [AIUsageWidgetDeviceHistory]]
        let syncedDevices: [AIUsageSyncedDeviceSummary]
        let syncError: String?
        let ignoredSyncFileCount: Int
    }

    /// Collects the 30-day daily usage series for all enabled providers off the main thread.
    nonisolated static func collect30DayHistories(
        for providers: [AIProviderID],
        snapshots: [AIProviderID: AIProviderSnapshot],
        realUserHomePath: String,
        rates: AIUsageCurrencyRates = .fallback,
        now: Date = Date()
    ) -> [AIProviderID: [AIUsageWidgetDailyPoint]] {
        collectHistoriesBundle(
            for: providers,
            snapshots: snapshots,
            realUserHomePath: realUserHomePath,
            rates: rates,
            now: now
        ).daily
    }

    /// Collects the last 24 hours bucketed per hour.
    nonisolated static func collect24HourHistories(
        for providers: [AIProviderID],
        snapshots: [AIProviderID: AIProviderSnapshot],
        realUserHomePath: String,
        rates: AIUsageCurrencyRates = .fallback,
        now: Date = Date()
    ) -> [AIProviderID: [AIUsageWidgetDailyPoint]] {
        collectHistoriesBundle(
            for: providers,
            snapshots: snapshots,
            realUserHomePath: realUserHomePath,
            rates: rates,
            now: now
        ).hourly
    }

    /// Collects both 30-day daily and 24-hour hourly histories in a single log scan pass,
    /// exporting local UTC-hour buckets when opted in and merging cached peer snapshots.
    nonisolated static func collectHistoriesBundle(
        for providers: [AIProviderID],
        snapshots: [AIProviderID: AIProviderSnapshot],
        realUserHomePath: String,
        rates: AIUsageCurrencyRates = .fallback,
        localDeviceID: String? = nil,
        localDeviceName: String = "",
        remoteMachines: [AIUsageRemoteMachine] = [],
        exportLocal: Bool = false,
        now: Date = Date()
    ) -> AIUsageHistoryCollectionResult {
        let utcHourKeys = AIUsageMultiDeviceSync.utcHourKeys(days: 31, now: now)
        let validUTCHourSet = Set(utcHourKeys)
        let utcFormatter = AIUsageMultiDeviceSync.utcHourFormatter()
        let cutoffDate = now.addingTimeInterval(-31.5 * 86400)
        let cutoffSec = Int64(cutoffDate.timeIntervalSince1970)

        let scanProviders: [AIProviderID] = {
            guard exportLocal else { return providers }
            var seen = Set(providers)
            var list = providers
            for p: AIProviderID in [.claude, .codex, .antigravity, .copilot, .opencode] where seen.insert(p).inserted {
                list.append(p)
            }
            return list
        }()

        var localUTCHours: [AIProviderID: [String: AIUsageDailyBucket]] = [:]
        let retainSet = Set(scanProviders)
        for p in scanProviders {
            localUTCHours[p] = [:]
        }

        guard !Task.isCancelled else { return cancelledCollection }
        // 1. OpenCode DB (covers multiple providers via providerID)
        let openCodeBuckets = scanProviders.isEmpty ? [:] : scanOpenCodeDB(
            homePath: realUserHomePath,
            cutoffSec: cutoffSec,
            validKeys: validUTCHourSet,
            formatter: utcFormatter
        )
        for (provider, hours) in openCodeBuckets where retainSet.contains(provider) || exportLocal {
            AIUsageDailyBucket.merge(from: hours, into: &localUTCHours[provider, default: [:]])
        }

        guard !Task.isCancelled else { return cancelledCollection }
        // 2. Antigravity local conversation SQLite DBs
        if retainSet.contains(.antigravity) {
            let agBuckets = scanAntigravity30Days(
                homePath: realUserHomePath,
                cutoffDate: cutoffDate,
                cutoffSec: cutoffSec,
                validKeys: validUTCHourSet,
                formatter: utcFormatter
            )
            AIUsageDailyBucket.merge(from: agBuckets, into: &localUTCHours[.antigravity, default: [:]])
        }

        guard !Task.isCancelled else { return cancelledCollection }
        // 3. Codex timestamped rollout sessions
        if retainSet.contains(.codex) {
            let codexBuckets = scanCodex30Days(
                homePath: realUserHomePath,
                cutoffDate: cutoffDate,
                validKeys: validUTCHourSet,
                formatter: utcFormatter
            )
            AIUsageDailyBucket.merge(from: codexBuckets, into: &localUTCHours[.codex, default: [:]])
        }

        guard !Task.isCancelled else { return cancelledCollection }
        // 4. Claude Code local project JSONL transcripts
        if retainSet.contains(.claude) {
            let claudeBuckets = scanClaude30Days(
                homePath: realUserHomePath,
                cutoffDate: cutoffDate,
                validKeys: validUTCHourSet,
                formatter: utcFormatter
            )
            AIUsageDailyBucket.merge(from: claudeBuckets, into: &localUTCHours[.claude, default: [:]])
        }

        guard !Task.isCancelled else { return cancelledCollection }
        // 5. GitHub Copilot CLI / SDK local session-state JSONL records
        if retainSet.contains(.copilot) {
            let copilotBuckets = scanCopilotSessionState30Days(
                homePath: realUserHomePath,
                cutoffDate: cutoffDate,
                validKeys: validUTCHourSet,
                formatter: utcFormatter
            )
            AIUsageDailyBucket.merge(from: copilotBuckets, into: &localUTCHours[.copilot, default: [:]])
        }

        guard !Task.isCancelled else { return cancelledCollection }
        // 6. Pi Agent local session JSONL transcripts
        let piBuckets = scanProviders.isEmpty ? [:] : scanPiSessions30Days(
            homePath: realUserHomePath,
            cutoffDate: cutoffDate,
            validKeys: validUTCHourSet,
            formatter: utcFormatter
        )
        for (provider, hours) in piBuckets where retainSet.contains(provider) || exportLocal {
            AIUsageDailyBucket.merge(from: hours, into: &localUTCHours[provider, default: [:]])
        }

        guard !Task.isCancelled else { return cancelledCollection }
        let dayKeys = recentDayKeys(days: 30, now: now)
        let validDaySet = Set(dayKeys)
        let dayFormatter = makeDayFormatter()

        let hourKeys = AIUsageTrendWindow.absoluteHourKeys(now: now)
        let validHourSet = Set(hourKeys)
        let hourFormatter = AIUsageTrendWindow.absoluteHourFormatter()

        var combinedUTCHours = localUTCHours
        var deviceHistories: [AIProviderID: [AIUsageWidgetDeviceHistory]] = [:]
        var syncedDevices: [AIUsageSyncedDeviceSummary] = []
        var syncError: String?
        var ignoredSyncFileCount = 0

        if let localDeviceID, exportLocal || !remoteMachines.isEmpty {
            let localByRaw = Dictionary(
                uniqueKeysWithValues: localUTCHours.map { ($0.key.rawValue, $0.value) }
            )
            let localSnapshot = AIUsageMultiDeviceSync.makeSnapshot(
                deviceID: localDeviceID, deviceName: localDeviceName, updatedAt: now,
                utcHourBucketsByProvider: localByRaw
            )
            if exportLocal, !Task.isCancelled {
                do {
                    try AIUsageRemoteSnapshotStore.exportLocal(localSnapshot)
                } catch {
                    syncError = "Couldn’t export this Mac’s usage: \(error.localizedDescription)"
                }
            }

            // The hub reads only locally cached bytes here. Exporting above uses only local buckets.
            let cached = remoteMachines.compactMap { machine -> (AIUsageRemoteSnapshotStore.CachedPayload, String)? in
                guard !Task.isCancelled, machine.isEnabled,
                      let payload = AIUsageRemoteSnapshotStore.cachedPayload(for: machine.id) else { return nil }
                return (payload, machine.displayName)
            }
            guard !Task.isCancelled else { return cancelledCollection }
            let recentUTCHours = Set(utcHourKeys.filter { key in
                guard let date = utcFormatter.date(from: key) else { return false }
                return validDaySet.contains(dayFormatter.string(from: date))
            })
            let peerResult = AIUsageMultiDeviceSync.normalizePeerPayloads(
                cached.map { $0.0.data }, excludingDeviceID: localDeviceID, displayNames: cached.map { $0.1 },
                receivedAt: cached.map { $0.0.receivedAt }, validUTCHours: recentUTCHours
            )
            syncedDevices = peerResult.peers
            ignoredSyncFileCount = peerResult.ignoredFileCount
            AIUsageRemoteDiagnostics.pull.info("History cachedPeersRead=\(cached.count, privacy: .public) peersUsed=\(peerResult.peers.count, privacy: .public) ignoredFileCount=\(peerResult.ignoredFileCount, privacy: .public)")
            for (rawProvider, hours) in peerResult.bucketsByProviderUTCHour {
                guard let provider = AIProviderID(rawValue: rawProvider) else { continue }
                AIUsageDailyBucket.merge(from: hours, into: &combinedUTCHours[provider, default: [:]])
            }
            let localSource = AIUsageMultiDeviceSync.DeviceTrendSource(
                deviceID: localSnapshot.deviceID, displayName: localSnapshot.deviceName,
                platform: localSnapshot.platform, updatedAt: localSnapshot.updatedAt,
                utcHoursByProvider: localByRaw
            )
            let projected = AIUsageMultiDeviceSync.projectDeviceHistories(
                local: localSource,
                peers: AIUsageMultiDeviceSync.selectableTrendPeers(peerResult.trendSources),
                providerIDs: providers.map(\.rawValue),
                dayKeys: dayKeys, hourKeys: hourKeys, dayFormatter: dayFormatter, hourFormatter: hourFormatter
            )
            for provider in providers {
                deviceHistories[provider] = projected[provider.rawValue]
            }
        } else if exportLocal || !remoteMachines.isEmpty {
            syncError = "Couldn't determine a stable device ID — set a sync device ID override."
        }

        // Keep balance observations separate from USD local estimates, including their currency.
        var ledgerCosts: [AIProviderID: [String: AIUsageLedgerEntry]] = [:]
        var ledgerLegacyCurrencies: [AIProviderID: String] = [:]
        if let url = ledgerFileURL() {
            ledgerLock.lock()
            let ledger = loadLedger(from: url)
            ledgerLock.unlock()
            for provider in providers {
                let providerLedger = ledger.providers[provider.rawValue]
                ledgerCosts[provider] = providerLedger?.daily
                let recordedCurrencies = Set(providerLedger?.daily.values.flatMap { $0.costs.map(\.currency) } ?? [])
                if recordedCurrencies.count == 1 {
                    ledgerLegacyCurrencies[provider] = recordedCurrencies.first
                } else if recordedCurrencies.isEmpty {
                    ledgerLegacyCurrencies[provider] = providerLedger?.lastObservedCurrency
                }
            }
        }

        var dailyResult: [AIProviderID: [AIUsageWidgetDailyPoint]] = [:]
        var hourlyResult: [AIProviderID: [AIUsageWidgetDailyPoint]] = [:]

        for provider in providers {
            let utcMap = combinedUTCHours[provider] ?? [:]

            let dailyMap = AIUsageMultiDeviceSync.projectUTCHourBuckets(
                utcMap,
                validKeys: validDaySet,
                targetFormatter: dayFormatter
            )
            let dailyPoints = dayKeys.map { key in
                let bucket = dailyMap[key] ?? AIUsageDailyBucket()
                let observation = ledgerCosts[provider]?[key]
                var costs = observation?.attributedCosts(legacyCurrency: ledgerLegacyCurrencies[provider]) ?? []
                if bucket.cost > 0 {
                    costs.append(AIUsageCost(amount: bucket.cost, currency: "USD", source: .localEstimate))
                }
                return AIUsageWidgetDailyPoint(
                    dayKey: key,
                    tokens: bucket.tokens,
                    requests: bucket.requests,
                    costs: costs
                )
            }
            dailyResult[provider] = AIUsageCostSeries.select(
                dailyPoints,
                preferredCurrency: snapshots[provider]?.balance?.currency,
                rates: rates
            )

            let hourlyMap = AIUsageMultiDeviceSync.projectUTCHourBuckets(
                utcMap,
                validKeys: validHourSet,
                targetFormatter: hourFormatter
            )
            let hourlyPoints = hourKeys.map { key in
                let bucket = hourlyMap[key] ?? AIUsageDailyBucket()
                var costs: [AIUsageCost] = []
                if bucket.cost > 0 {
                    costs.append(AIUsageCost(amount: bucket.cost, currency: "USD", source: .localEstimate))
                }
                return AIUsageWidgetDailyPoint(
                    dayKey: key,
                    tokens: bucket.tokens,
                    requests: bucket.requests,
                    costs: costs
                )
            }
            hourlyResult[provider] = AIUsageCostSeries.select(
                hourlyPoints,
                preferredCurrency: snapshots[provider]?.balance?.currency,
                rates: rates
            )
        }

        return AIUsageHistoryCollectionResult(
            daily: dailyResult,
            hourly: hourlyResult,
            deviceHistories: deviceHistories,
            syncedDevices: syncedDevices,
            syncError: syncError,
            ignoredSyncFileCount: ignoredSyncFileCount
        )
    }

    // MARK: - OpenCode SQLite Scanner

    nonisolated private static func scanOpenCodeDB(
        homePath: String,
        cutoffSec: Int64,
        validKeys: Set<String>,
        formatter: DateFormatter
    ) -> [AIProviderID: [String: AIUsageDailyBucket]] {
        let dbPath = "\(homePath)/.local/share/opencode/opencode.db"
        guard FileManager.default.fileExists(atPath: dbPath) else { return [:] }

        guard let db = SQLiteReadOnlyOpener.open(path: dbPath)
        else { return [:] }
        defer { sqlite3_close(db) }

        let cutoffMs = cutoffSec * 1000
        let sql = """
            SELECT time_created,
                   json_extract(data, '$.providerID'),
                   COALESCE(json_extract(data, '$.cost'), 0),
                   COALESCE(json_extract(data, '$.tokens.input'), 0),
                   COALESCE(json_extract(data, '$.tokens.output'), 0),
                   COALESCE(json_extract(data, '$.tokens.reasoning'), 0),
                   COALESCE(json_extract(data, '$.tokens.cache.read'), 0),
                   COALESCE(json_extract(data, '$.tokens.cache.write'), 0)
            FROM message
            WHERE time_created >= ?
              AND json_extract(data, '$.role') = 'assistant';
            """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [:] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, cutoffMs)

        var output: [AIProviderID: [String: AIUsageDailyBucket]] = [:]

        while !Task.isCancelled, sqlite3_step(stmt) == SQLITE_ROW {
            let tsMs = sqlite3_column_int64(stmt, 0)
            let rawProvider = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            guard let provider = mapOpenCodeProviderID(rawProvider) else { continue }

            let date = Date(timeIntervalSince1970: TimeInterval(tsMs) / 1000.0)
            let dayKey = formatter.string(from: date)
            guard validKeys.contains(dayKey) else { continue }

            let recordedCost = sqlite3_column_double(stmt, 2)
            let inTok = AIUsageLogInput.tokenCount(sqlite3_column_int64(stmt, 3))
            let outTok = AIUsageLogInput.tokenCount(sqlite3_column_int64(stmt, 4))
            let reasonTok = AIUsageLogInput.tokenCount(sqlite3_column_int64(stmt, 5))
            let cacheRead = AIUsageLogInput.tokenCount(sqlite3_column_int64(stmt, 6))
            let cacheWrite = AIUsageLogInput.tokenCount(sqlite3_column_int64(stmt, 7))
            let totalTok = max(0, inTok + outTok + reasonTok + cacheRead + cacheWrite)

            let cost: Double = {
                if recordedCost.isFinite, recordedCost > 0 { return recordedCost }
                guard totalTok > 0 else { return 0 }
                return estimateBlendedCostUSD(
                    uncachedInput: inTok,
                    cachedInput: cacheRead,
                    cacheWrite: cacheWrite,
                    output: outTok + reasonTok
                )
            }()

            var dayMap = output[provider] ?? [:]
            var bucket = dayMap[dayKey] ?? AIUsageDailyBucket()
            bucket.add(tokens: totalTok, requests: 1, costUSD: cost)
            dayMap[dayKey] = bucket
            output[provider] = dayMap
        }

        return output
    }

    nonisolated private static func mapOpenCodeProviderID(_ raw: String) -> AIProviderID? {
        let lower = raw.lowercased()
        if lower.contains("openai") || lower.contains("codex") { return .codex }
        if lower.contains("anthropic") || lower.contains("claude") { return .claude }
        if lower.contains("copilot") { return .copilot }
        if lower.contains("cursor") { return .cursor }
        if lower.contains("google") || lower.contains("gemini") || lower.contains("antigravity") { return .antigravity }
        if lower.contains("deepseek") { return .deepseek }
        if lower.contains("mimo") || lower.contains("xiaomi") { return .mimo }
        if lower.contains("openrouter") { return .openrouter }
        if lower.contains("zai") || lower.contains("zhipu") || lower.contains("bigmodel") || lower.contains("glm") { return .zai }
        if lower.contains("kimi") || lower.contains("moonshot") { return .kimi }
        if lower.contains("opencode") { return .opencode }
        return nil
    }

    // MARK: - Antigravity 30-Day SQLite Scanner

    nonisolated private static func scanAntigravity30Days(
        homePath: String,
        cutoffDate: Date,
        cutoffSec: Int64,
        validKeys: Set<String>,
        formatter: DateFormatter
    ) -> [String: AIUsageDailyBucket] {
        let fm = FileManager.default
        let dirs = [
            "\(homePath)/.gemini/antigravity/conversations",
            "\(homePath)/.gemini/antigravity-cli/conversations",
            "\(homePath)/.gemini/antigravity-acp/conversations",
            "\(homePath)/Library/Developer/Xcode/CodingAssistant/antigravity/antigravity-acp/conversations"
        ]

        var byDay: [String: AIUsageDailyBucket] = [:]
        var seenFiles = Set<String>()

        for dirPath in dirs {
            guard !Task.isCancelled else { break }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dirPath, isDirectory: &isDir), isDir.boolValue else { continue }
            guard let files = try? fm.contentsOfDirectory(
                at: URL(fileURLWithPath: dirPath),
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for fileURL in files where fileURL.pathExtension == "db" {
                guard !Task.isCancelled else { break }
                let canonicalPath = fileURL.resolvingSymlinksInPath().path
                guard seenFiles.insert(canonicalPath).inserted else { continue }

                if let vals = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]),
                   let mtime = vals.contentModificationDate,
                   mtime < cutoffDate
                {
                    continue
                }

                guard let db = SQLiteReadOnlyOpener.open(path: fileURL.path)
                else { continue }
                defer { sqlite3_close(db) }

                let sql = "SELECT metadata FROM steps WHERE metadata IS NOT NULL ORDER BY idx DESC;"
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { continue }
                defer { sqlite3_finalize(stmt) }

                while !Task.isCancelled, sqlite3_step(stmt) == SQLITE_ROW {
                    let byteCount = Int(sqlite3_column_bytes(stmt, 0))
                    guard byteCount > 0, let rawPtr = sqlite3_column_blob(stmt, 0) else { continue }
                    let blob = Data(bytes: rawPtr, count: byteCount)
                    guard let parsed = parseAntigravityMetadataDetailed(blob) else { continue }
                    if parsed.timestamp < cutoffSec {
                        break
                    }
                    let dayKey = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(parsed.timestamp)))
                    guard validKeys.contains(dayKey) else { continue }

                    var bucket = byDay[dayKey] ?? AIUsageDailyBucket()
                    let cost = estimateBlendedCostUSD(
                        uncachedInput: parsed.uncachedInput,
                        cachedInput: parsed.cachedInput,
                        cacheWrite: 0,
                        output: parsed.output
                    )
                    bucket.add(tokens: parsed.totalTokens, requests: 1, costUSD: cost)
                    byDay[dayKey] = bucket
                }
            }
        }

        return byDay
    }

    private struct AntigravityStepDetailed {
        let timestamp: Int64
        let uncachedInput: Int64
        let cachedInput: Int64
        let output: Int64
        var totalTokens: Int64 { uncachedInput + cachedInput + output }
    }

    nonisolated private static func parseAntigravityMetadataDetailed(_ data: Data) -> AntigravityStepDetailed? {
        var timestamp: Int64?
        var usageSlice: Data?

        iterateProtobuf(data) { fieldNumber, wireType, _, bytesValue in
            if fieldNumber == 1, wireType == 2, let tsBytes = bytesValue {
                iterateProtobuf(tsBytes) { tsField, tsWire, tsVal, _ in
                    if tsField == 1, tsWire == 0, let secs = tsVal {
                        let s = Int64(bitPattern: secs)
                        if s >= 1_600_000_000 && s <= 2_000_000_000 {
                            timestamp = s
                        }
                    }
                }
            } else if fieldNumber == 9, wireType == 2, let uBytes = bytesValue {
                usageSlice = uBytes
            }
        }

        guard let ts = timestamp, let uBytes = usageSlice else { return nil }

        var uncachedInput: UInt64 = 0
        var output: UInt64 = 0
        var cachedInput: UInt64 = 0
        var outPartA: UInt64 = 0
        var outPartB: UInt64 = 0
        var hasPartA = false
        var hasPartB = false

        iterateProtobuf(uBytes) { fieldNumber, wireType, varintValue, _ in
            guard wireType == 0, let val = varintValue else { return }
            switch fieldNumber {
            case 2: uncachedInput = val
            case 3: output = val
            case 5: cachedInput = val
            case 9:
                outPartA = val
                hasPartA = true
            case 10:
                outPartB = val
                hasPartB = true
            default:
                break
            }
        }

        if hasPartA || hasPartB {
            let (splitOutput, overflow) = outPartA.addingReportingOverflow(outPartB)
            guard !overflow, splitOutput == output else { return nil }
        }

        guard uncachedInput > 0 || cachedInput > 0 || output > 0 else { return nil }
        let limit = UInt64(AIUsageLogInput.tokenLimit)
        return AntigravityStepDetailed(
            timestamp: ts,
            uncachedInput: Int64(min(uncachedInput, limit)),
            cachedInput: Int64(min(cachedInput, limit)),
            output: Int64(min(output, limit))
        )
    }

    nonisolated private static func iterateProtobuf(
        _ data: Data,
        _ body: (_ fieldNumber: UInt64, _ wireType: UInt8, _ varintValue: UInt64?, _ bytesValue: Data?) -> Void
    ) {
        let bytes = [UInt8](data)
        var index = 0
        let count = bytes.count

        func readVarint() -> UInt64? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while index < count && shift < 64 {
                let b = bytes[index]
                index += 1
                result |= UInt64(b & 0x7F) << shift
                if (b & 0x80) == 0 { return result }
                shift += 7
            }
            return nil
        }

        while index < count {
            guard let tag = readVarint() else { return }
            let fieldNumber = tag >> 3
            let wireType = UInt8(tag & 0x07)
            switch wireType {
            case 0:
                guard let v = readVarint() else { return }
                body(fieldNumber, wireType, v, nil)
            case 1:
                guard index + 8 <= count else { return }
                index += 8
                body(fieldNumber, wireType, nil, nil)
            case 2:
                guard let lenU64 = readVarint() else { return }
                let len = Int(lenU64)
                guard len >= 0, index + len <= count else { return }
                let slice = Data(bytes[index..<(index + len)])
                index += len
                body(fieldNumber, wireType, nil, slice)
            case 5:
                guard index + 4 <= count else { return }
                index += 4
                body(fieldNumber, wireType, nil, nil)
            default:
                return
            }
        }
    }

    // MARK: - OpenAI Codex 30-Day Scanner

    nonisolated private static func expandUserPath(_ raw: String, homePath: String) -> String {
        if raw == "~" {
            return homePath
        }
        if raw.hasPrefix("~/") {
            return homePath + "/" + raw.dropFirst(2)
        }
        return raw
    }

    nonisolated private static func scanCodex30Days(
        homePath: String,
        cutoffDate: Date,
        validKeys: Set<String>,
        formatter: DateFormatter
    ) -> [String: AIUsageDailyBucket] {
        var byDay: [String: AIUsageDailyBucket] = [:]
        var roots: [String] = []
        if let codexHome = ProcessInfo.processInfo.environment["CODEX_HOME"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !codexHome.isEmpty
        {
            roots.append(expandUserPath(codexHome, homePath: homePath))
        }
        roots.append("\(homePath)/.codex")

        // Thread-level SQLite counters have no daily allocation: attributing an entire
        // session to updated_at invents daily usage and can double-count cross-day rollouts.
        // Only timestamped rollout increments can contribute to the daily chart.
        let fm = FileManager.default
        var seenRoots = Set<String>()
        var seenFiles = Set<String>()

        for rootPath in roots {
            guard !Task.isCancelled else { break }
            let sessionsRoot = URL(fileURLWithPath: "\(rootPath)/sessions")
            let canonicalRoot = sessionsRoot.resolvingSymlinksInPath().path
            guard seenRoots.insert(canonicalRoot).inserted,
                  fm.fileExists(atPath: sessionsRoot.path),
                  let enumerator = fm.enumerator(
                      at: sessionsRoot,
                      includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                      options: [.skipsHiddenFiles]
                  )
            else { continue }

            for case let fileURL as URL in enumerator {
                guard !Task.isCancelled else { break }
                guard fileURL.pathExtension == "jsonl" else { continue }
                let canonicalFile = fileURL.resolvingSymlinksInPath().path
                guard seenFiles.insert(canonicalFile).inserted else { continue }
                if let modified = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                   modified < cutoffDate {
                    continue
                }
                guard let fileBuckets = try? CodexUsageLogParser.dailyBuckets(
                    inFile: fileURL, validKeys: validKeys, formatter: formatter
                ) else { continue }
                AIUsageDailyBucket.merge(from: fileBuckets, into: &byDay)
            }
        }

        return byDay
    }

    // MARK: - Claude Code 30-Day JSONL Scanner

    nonisolated private static func scanClaude30Days(
        homePath: String,
        cutoffDate: Date,
        validKeys: Set<String>,
        formatter: DateFormatter
    ) -> [String: AIUsageDailyBucket] {
        var projectRoots: [URL] = []
        if let rawConfigDir = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !rawConfigDir.isEmpty
        {
            let parts = rawConfigDir.split(whereSeparator: { $0 == "," || $0 == ":" })
            for part in parts {
                let trimmed = String(part).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let expanded = expandUserPath(trimmed, homePath: homePath)
                let baseURL = URL(fileURLWithPath: expanded)
                if baseURL.lastPathComponent == "projects" {
                    projectRoots.append(baseURL)
                } else {
                    projectRoots.append(baseURL.appendingPathComponent("projects", isDirectory: true))
                }
            }
        }
        projectRoots.append(URL(fileURLWithPath: "\(homePath)/.claude/projects"))
        projectRoots.append(URL(fileURLWithPath: "\(homePath)/.config/claude/projects"))

        let fm = FileManager.default
        var accumulator = ClaudeUsageLogAccumulator()
        var seenRoots = Set<String>()
        var seenFiles = Set<String>()

        for projectsRoot in projectRoots {
            guard !Task.isCancelled else { break }
            let canonicalRoot = projectsRoot.resolvingSymlinksInPath().path
            guard seenRoots.insert(canonicalRoot).inserted,
                  fm.fileExists(atPath: projectsRoot.path),
                  let enumerator = fm.enumerator(
                      at: projectsRoot,
                      includingPropertiesForKeys: [.contentModificationDateKey],
                      options: [.skipsHiddenFiles]
                  )
            else { continue }

            for case let fileURL as URL in enumerator {
                guard !Task.isCancelled else { break }
                guard fileURL.pathExtension == "jsonl" else { continue }
                let canonicalFile = fileURL.resolvingSymlinksInPath().path
                guard seenFiles.insert(canonicalFile).inserted else { continue }

                let mtime = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                if let mtime, mtime < cutoffDate {
                    continue
                }

                try? accumulator.ingest(fileURL: fileURL, fallbackDate: mtime)
            }
        }

        return accumulator.buckets(validKeys: validKeys, formatter: formatter)
    }

    // MARK: - GitHub Copilot CLI / SDK 30-Day JSONL Scanner

    nonisolated private static func scanCopilotSessionState30Days(
        homePath: String,
        cutoffDate: Date,
        validKeys: Set<String>,
        formatter: DateFormatter
    ) -> [String: AIUsageDailyBucket] {
        let root = URL(fileURLWithPath: "\(homePath)/.copilot/session-state")
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return [:] }

        var byDay: [String: AIUsageDailyBucket] = [:]
        let isoWithFrac = ISO8601DateFormatter()
        isoWithFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()
        isoPlain.formatOptions = [.withInternetDateTime]

        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [:] }

        for case let fileURL as URL in enumerator {
            guard !Task.isCancelled else { break }
            guard fileURL.pathExtension == "jsonl" else { continue }
            if let vals = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]),
               let mtime = vals.contentModificationDate,
               mtime < cutoffDate
            {
                continue
            }

            let buckets: [String: AIUsageDailyBucket] = [:]
            guard let fileBuckets = try? AIUsageLogLineReader.collect(in: fileURL, into: buckets, { byDay, line in
                guard line.contains("\"session.usage_record\""),
                      let data = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      (obj["type"] as? String) == "session.usage_record",
                      let dataDict = obj["data"] as? [String: Any],
                      let usage = dataDict["usage"] as? [String: Any]
                else { return }

                let inT = AIUsageLogInput.tokenCount(usage["inputTokens"])
                let outT = AIUsageLogInput.tokenCount(usage["outputTokens"])
                let cacheRead = AIUsageLogInput.tokenCount(usage["cacheReadTokens"])
                let cacheWrite = AIUsageLogInput.tokenCount(usage["cacheWriteTokens"])
                let reasoning = AIUsageLogInput.tokenCount(usage["reasoningTokens"])
                let total = max(0, inT + outT + cacheRead + cacheWrite)
                guard total > 0 else { return }

                let tsDate: Date? = {
                    if let tsStr = obj["timestamp"] as? String {
                        return isoWithFrac.date(from: tsStr) ?? isoPlain.date(from: tsStr)
                    }
                    return (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                }()
                guard let tsDate else { return }
                let dayKey = formatter.string(from: tsDate)
                guard validKeys.contains(dayKey) else { return }

                let uncachedIn = max(0, inT - cacheRead - cacheWrite)
                let estCost = estimateBlendedCostUSD(
                    uncachedInput: uncachedIn,
                    cachedInput: cacheRead,
                    cacheWrite: cacheWrite,
                    output: outT + reasoning
                )

                var b = byDay[dayKey] ?? AIUsageDailyBucket()
                b.add(tokens: total, requests: 1, costUSD: estCost)
                byDay[dayKey] = b
            }) else { continue }
            AIUsageDailyBucket.merge(from: fileBuckets, into: &byDay)
        }

        return byDay
    }

    // MARK: - Pi Agent 30-Day JSONL Scanner (DeepSeek, MiMo, Copilot, Codex, Claude, etc.)

    nonisolated private static func scanPiSessions30Days(
        homePath: String,
        cutoffDate: Date,
        validKeys: Set<String>,
        formatter: DateFormatter
    ) -> [AIProviderID: [String: AIUsageDailyBucket]] {
        let root = URL(fileURLWithPath: "\(homePath)/.pi/agent/sessions")
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return [:] }

        var output: [AIProviderID: [String: AIUsageDailyBucket]] = [:]
        let isoWithFrac = ISO8601DateFormatter()
        isoWithFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()
        isoPlain.formatOptions = [.withInternetDateTime]

        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [:] }

        for case let fileURL as URL in enumerator {
            guard !Task.isCancelled else { break }
            guard fileURL.pathExtension == "jsonl" else { continue }
            if let vals = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]),
               let mtime = vals.contentModificationDate,
               mtime < cutoffDate
            {
                continue
            }

            let buckets: [AIProviderID: [String: AIUsageDailyBucket]] = [:]
            guard let fileBuckets = try? AIUsageLogLineReader.collect(in: fileURL, into: buckets, { output, line in
                guard line.contains("\"usage\""),
                      let data = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                else { return }

                let msg = obj["message"] as? [String: Any]
                guard let usage = (msg?["usage"] as? [String: Any]) ?? (obj["usage"] as? [String: Any]) else {
                    return
                }

                let rawProvider = (msg?["provider"] as? String) ?? (obj["provider"] as? String) ?? ""
                guard let provider = mapOpenCodeProviderID(rawProvider) else { return }

                let inT = AIUsageLogInput.tokenCount(usage["input"])
                let outT = AIUsageLogInput.tokenCount(usage["output"])
                let cacheRead = AIUsageLogInput.tokenCount(usage["cacheRead"])
                let cacheWrite = AIUsageLogInput.tokenCount(usage["cacheWrite"])
                let reasoning = AIUsageLogInput.tokenCount(usage["reasoning"])
                let explicitTotal = AIUsageLogInput.tokenCount(usage["totalTokens"])
                let total = max(explicitTotal, inT + outT + cacheRead + cacheWrite)

                var costUSD: Double = 0
                if let costDict = usage["cost"] as? [String: Any] {
                    costUSD = doubleVal(costDict["total"])
                } else {
                    costUSD = doubleVal(usage["cost"])
                }
                if costUSD <= 0 && total > 0 {
                    costUSD = estimateBlendedCostUSD(
                        uncachedInput: inT,
                        cachedInput: cacheRead,
                        cacheWrite: cacheWrite,
                        output: outT + reasoning
                    )
                }

                guard total > 0 || costUSD > 0 else { return }

                let tsDate: Date? = {
                    if let tsStr = obj["timestamp"] as? String,
                       let d = isoWithFrac.date(from: tsStr) ?? isoPlain.date(from: tsStr)
                    {
                        return d
                    }
                    if let value = msg?["timestamp"] as? NSNumber, value.doubleValue > 1_000_000_000 {
                        let timestamp = value.doubleValue
                        let seconds = timestamp > 10_000_000_000 ? timestamp / 1000 : timestamp
                        // datetime on the Linux collector accepts dates only through year 9999.
                        guard seconds < 253_402_300_800 else { return nil }
                        return Date(timeIntervalSince1970: seconds)
                    }
                    return (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                }()
                guard let tsDate else { return }
                let dayKey = formatter.string(from: tsDate)
                guard validKeys.contains(dayKey) else { return }

                var dayMap = output[provider] ?? [:]
                var b = dayMap[dayKey] ?? AIUsageDailyBucket()
                b.add(tokens: total, requests: 1, costUSD: costUSD)
                dayMap[dayKey] = b
                output[provider] = dayMap
            }) else { continue }
            for (provider, days) in fileBuckets {
                AIUsageDailyBucket.merge(from: days, into: &output[provider, default: [:]])
            }
        }

        return output
    }

    // MARK: - Helpers

    nonisolated private static func estimateBlendedCostUSD(
        uncachedInput: Int64,
        cachedInput: Int64,
        cacheWrite: Int64,
        output: Int64
    ) -> Double {
        let inCost = Double(max(0, uncachedInput)) / 1_000_000.0 * 3.0
        let cachedCost = Double(max(0, cachedInput)) / 1_000_000.0 * 0.30
        let cacheWriteCost = Double(max(0, cacheWrite)) / 1_000_000.0 * 3.75
        let outCost = Double(max(0, output)) / 1_000_000.0 * 15.0
        return inCost + cachedCost + cacheWriteCost + outCost
    }

    nonisolated private static func doubleVal(_ raw: Any?) -> Double {
        guard let number = raw as? NSNumber else { return 0 }
        let value = number.doubleValue
        return value.isFinite ? value : 0
    }

    nonisolated private static func loadLedger(from url: URL) -> AIUsagePersistentLedger {
        let readURL: URL
        if !AIUsageWidgetSharedConstants.hasTeamPrefixedAppGroup(),
           !FileManager.default.fileExists(atPath: url.path),
           let legacyURL = AIUsageWidgetSharedConstants.legacyLedgerFileURL() {
            readURL = legacyURL
        } else {
            readURL = url
        }
        guard let data = try? Data(contentsOf: readURL),
              let decoded = try? JSONDecoder().decode(AIUsagePersistentLedger.self, from: data)
        else { return AIUsagePersistentLedger() }
        return decoded
    }

    nonisolated private static func saveLedger(_ ledger: AIUsagePersistentLedger, to url: URL) {
        do {
            let data = try JSONEncoder().encode(ledger)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try data.write(to: url, options: .atomic)
        } catch {
            ledgerLogger.error("Could not save the usage ledger (error code \((error as NSError).code, privacy: .public)).")
        }
    }
}
