//
//  AIUsageMultiDeviceSync.swift
//  AIUsageCore
//
//  Normalize and project per-device UTC-hour usage buckets.
//  Only aggregated numeric usage counters and device metadata are stored; no prompts or secrets.
//

import Foundation

struct AIUsageSyncBucket: Codable, Sendable, Equatable {
    var tokens: Int64
    var requests: Int
    var costUSD: Double

    init(tokens: Int64, requests: Int, costUSD: Double) {
        self.tokens = max(0, tokens)
        self.requests = max(0, requests)
        self.costUSD = costUSD.isFinite ? max(0, costUSD) : 0
    }
}

struct AIUsageDeviceSyncSnapshot: Codable, Sendable, Equatable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let deviceID: String
    let deviceName: String
    let platform: String
    let updatedAt: Date
    let providers: [String: [String: AIUsageSyncBucket]]

    init(
        schemaVersion: Int = AIUsageDeviceSyncSnapshot.currentSchemaVersion,
        deviceID: String,
        deviceName: String,
        platform: String,
        updatedAt: Date,
        providers: [String: [String: AIUsageSyncBucket]]
    ) {
        self.schemaVersion = schemaVersion
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.platform = platform
        self.updatedAt = updatedAt
        self.providers = providers
    }
}

struct AIUsageSyncedDeviceSummary: Identifiable, Sendable, Equatable {
    var id: String { deviceID }
    let deviceID: String
    let deviceName: String
    let platform: String
    let updatedAt: Date
    let providerCount: Int
    let totalTokens: Int64
    var receivedAt: Date? = nil
    var hasRecentData = true
}

enum AIUsageMultiDeviceSync {
    static let maxFileBytes = 10 * 1024 * 1024

    static let maxTrendPeers = 7

    struct DeviceTrendSource: Sendable {
        let deviceID: String
        let displayName: String
        let platform: String
        let updatedAt: Date
        let utcHoursByProvider: [String: [String: AIUsageDailyBucket]]
        var receivedAt: Date? = nil
        /// The name was typed by the user in Settings, not reported by the device itself.
        var isUserLabeled = false
    }

    struct PeerReadResult: Sendable {
        let bucketsByProviderUTCHour: [String: [String: AIUsageDailyBucket]]
        let peers: [AIUsageSyncedDeviceSummary]
        let ignoredFileCount: Int
        let trendSources: [DeviceTrendSource]
    }

    static func resolvedDeviceID(override: String, hardwareDeviceID: String?) -> String? {
        let manual = override.trimmingCharacters(in: .whitespacesAndNewlines)
        return manual.isEmpty ? hardwareDeviceID : sanitizeDeviceID(manual)
    }

    /// A heartbeat is written at least every ten minutes even without new usage.
    static func shouldWriteSnapshot(
        _ snapshot: AIUsageDeviceSyncSnapshot,
        previous: AIUsageDeviceSyncSnapshot?,
        now: Date = Date()
    ) -> Bool {
        guard let previous else { return true }
        return snapshot.deviceID != previous.deviceID || snapshot.providers != previous.providers
            || now.timeIntervalSince(previous.updatedAt) >= 600 || now < previous.updatedAt
    }

    static func saturatingAdd<T: FixedWidthInteger>(_ lhs: T, _ rhs: T) -> T {
        AIUsageDailyBucket.saturatingAdd(lhs, rhs)
    }

    static func saturatingCost(_ lhs: Double, _ rhs: Double) -> Double {
        AIUsageDailyBucket.saturatingCost(lhs, rhs)
    }

    static func sanitizeDeviceID(_ raw: String) -> String {
        let mapped = String(raw.map { ch -> Character in
            if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "." || ch == "_" || ch == "-") {
                return ch
            }
            return "-"
        })
        var collapsed = ""
        collapsed.reserveCapacity(mapped.count)
        var lastWasHyphen = false
        for ch in mapped {
            if ch == "-" {
                if !lastWasHyphen {
                    collapsed.append(ch)
                    lastWasHyphen = true
                }
            } else {
                collapsed.append(ch)
                lastWasHyphen = false
            }
        }
        let trimSet = CharacterSet(charactersIn: ".-")
        var trimmed = collapsed.trimmingCharacters(in: trimSet)
        if trimmed.count > 64 {
            trimmed = String(trimmed.prefix(64)).trimmingCharacters(in: trimSet)
        }
        if trimmed.isEmpty || trimmed == "." || trimmed == ".." {
            return "device"
        }
        return trimmed
    }

    static func utcCalendar() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC") ?? TimeZone(secondsFromGMT: 0)!
        return cal
    }

    static func utcHourFormatter() -> DateFormatter {
        AIUsageTrendWindow.hourFormatter(calendar: utcCalendar())
    }

    static func utcHourKeys(days: Int = 31, now: Date = Date()) -> [String] {
        AIUsageTrendWindow.hourKeys(hours: max(1, days) * 24 + 2, now: now, calendar: utcCalendar())
    }

    static func makeSnapshot(
        deviceID: String,
        deviceName: String,
        platform: String = "macos",
        updatedAt: Date = Date(),
        utcHourBucketsByProvider: [String: [String: AIUsageDailyBucket]]
    ) -> AIUsageDeviceSyncSnapshot {
        var encodedProviders: [String: [String: AIUsageSyncBucket]] = [:]
        for (providerID, hourMap) in utcHourBucketsByProvider {
            var filtered: [String: AIUsageSyncBucket] = [:]
            for (hourKey, bucket) in hourMap {
                let tokens = max(0, bucket.tokens)
                let requests = max(0, bucket.requests)
                let cost = bucket.cost.isFinite ? max(0, bucket.cost) : 0
                if tokens > 0 || requests > 0 || cost > 0 {
                    filtered[hourKey] = AIUsageSyncBucket(tokens: tokens, requests: requests, costUSD: cost)
                }
            }
            if !filtered.isEmpty {
                encodedProviders[providerID] = filtered
            }
        }
        let cleanID = sanitizeDeviceID(deviceID)
        let cleanName = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        return AIUsageDeviceSyncSnapshot(
            schemaVersion: AIUsageDeviceSyncSnapshot.currentSchemaVersion,
            deviceID: cleanID,
            deviceName: cleanName.isEmpty ? cleanID : cleanName,
            platform: platform,
            updatedAt: updatedAt,
            providers: encodedProviders
        )
    }

    static func decodePeerPayload(_ data: Data) -> AIUsageDeviceSyncSnapshot? {
        decodePeerPayload(data, decoder: makeDecoder())
    }

    private static func decodePeerPayload(_ data: Data, decoder: JSONDecoder) -> AIUsageDeviceSyncSnapshot? {
        guard data.count <= maxFileBytes,
              let snapshot = try? decoder.decode(AIUsageDeviceSyncSnapshot.self, from: data),
              snapshot.schemaVersion == AIUsageDeviceSyncSnapshot.currentSchemaVersion else { return nil }
        return snapshot
    }

    static func exportRefreshInterval(allowPull: Bool) -> TimeInterval? {
        allowPull ? 10 * 60 : nil
    }

    static func isSnapshotStale(platform: String, updatedAt: Date, receivedAt: Date) -> Bool {
        // Linux generates snapshots on demand. Negative age and small clock skew are fresh.
        platform == "macos" && receivedAt.timeIntervalSince(updatedAt) >= 60 * 60
    }

    static func hasRecentData(
        _ hoursByProvider: [String: [String: AIUsageDailyBucket]], validUTCHours: Set<String>
    ) -> Bool {
        hoursByProvider.values.contains { buckets in
            buckets.contains { hour, bucket in
                validUTCHours.contains(hour) && (bucket.tokens > 0 || bucket.requests > 0 || bucket.cost > 0)
            }
        }
    }

    /// Return the newer receipt first. Remote clocks only break equal-receipt ties.
    static func compareFreshness(
        receivedAt: Date?, updatedAt: Date, otherReceivedAt: Date?, otherUpdatedAt: Date
    ) -> ComparisonResult {
        switch (receivedAt, otherReceivedAt) {
        case let (receipt?, otherReceipt?):
            if receipt != otherReceipt { return receipt.compare(otherReceipt) }
            let skewTolerance: TimeInterval = 5 * 60
            let trusted = abs(updatedAt.timeIntervalSince(receipt)) <= skewTolerance
            let otherTrusted = abs(otherUpdatedAt.timeIntervalSince(receipt)) <= skewTolerance
            if trusted != otherTrusted { return trusted ? .orderedDescending : .orderedAscending }
            return trusted ? updatedAt.compare(otherUpdatedAt) : .orderedSame
        case (.some, nil):
            return .orderedDescending
        case (nil, .some):
            return .orderedAscending
        case (nil, nil):
            return updatedAt.compare(otherUpdatedAt)
        }
    }

    /// Each duplicate points to another configured entry in the order shown in Settings.
    static func duplicateTargets(_ machineIDs: [UUID], reportedDeviceIDs: [UUID: String]) -> [UUID: UUID] {
        var firstByDevice: [String: UUID] = [:]
        var duplicates: [UUID: UUID] = [:]
        for machineID in machineIDs {
            guard let raw = reportedDeviceIDs[machineID], !raw.isEmpty else { continue }
            let deviceID = sanitizeDeviceID(raw)
            if let first = firstByDevice[deviceID] {
                guard first != machineID else { continue }
                duplicates[machineID] = first
                if duplicates[first] == nil { duplicates[first] = machineID }
            } else {
                firstByDevice[deviceID] = machineID
            }
        }
        return duplicates
    }

    /// Names and receipt times align with payload indices. Equal freshness keeps the first input.
    static func normalizePeerPayloads(
        _ payloads: [Data],
        excludingDeviceID: String,
        displayNames: [String?] = [],
        receivedAt: [Date?] = [],
        validUTCHours: Set<String>? = nil
    ) -> PeerReadResult {
        let excludedID = sanitizeDeviceID(excludingDeviceID)
        let decoder = makeDecoder()
        var selected: [String: (snapshot: AIUsageDeviceSyncSnapshot, name: String?, receivedAt: Date?)] = [:]
        var ignoredFileCount = 0

        for (index, payload) in payloads.enumerated() {
            guard let snapshot = decodePeerPayload(payload, decoder: decoder) else {
                ignoredFileCount += 1
                continue
            }
            let peerID = sanitizeDeviceID(snapshot.deviceID)
            guard peerID != excludedID else { continue }
            let receipt = receivedAt.indices.contains(index) ? receivedAt[index] : nil
            if let old = selected[peerID],
               compareFreshness(
                receivedAt: receipt, updatedAt: snapshot.updatedAt,
                otherReceivedAt: old.receivedAt, otherUpdatedAt: old.snapshot.updatedAt
               ) != .orderedDescending { continue }
            let name = displayNames.indices.contains(index)
                ? displayNames[index]?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
            selected[peerID] = (snapshot, name?.isEmpty == false ? name : nil, receipt)
        }

        var combined: [String: [String: AIUsageDailyBucket]] = [:]
        var peers: [AIUsageSyncedDeviceSummary] = []
        func displayName(for snapshot: AIUsageDeviceSyncSnapshot, peerID: String) -> String {
            let name = snapshot.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? peerID : name
        }
        var trendSources: [DeviceTrendSource] = []
        for (peerID, entry) in selected {
            let snapshot = entry.snapshot
            var peerTokens: Int64 = 0
            var activeProviders = 0
            var peerHours: [String: [String: AIUsageDailyBucket]] = [:]

            for (providerID, hourMap) in snapshot.providers {
                var providerHasData = false
                var destMap = combined[providerID] ?? [:]

                for (utcHourKey, syncBucket) in hourMap {
                    let tokens = min(AIUsageLogInput.tokenLimit, max(0, syncBucket.tokens))
                    let requests = min(10_000_000, max(0, syncBucket.requests))
                    let cost = syncBucket.costUSD.isFinite ? min(1_000_000, max(0, syncBucket.costUSD)) : 0
                    guard tokens > 0 || requests > 0 || cost > 0 else { continue }

                    var dest = destMap[utcHourKey] ?? AIUsageDailyBucket()
                    dest.tokens = saturatingAdd(dest.tokens, tokens)
                    dest.requests = saturatingAdd(dest.requests, requests)
                    dest.cost = saturatingCost(dest.cost, cost)
                    destMap[utcHourKey] = dest

                    peerHours[providerID, default: [:]][utcHourKey] = AIUsageDailyBucket(
                        tokens: tokens, cost: cost, requests: requests
                    )
                    peerTokens = saturatingAdd(peerTokens, tokens)
                    providerHasData = true
                }

                if providerHasData {
                    activeProviders += 1
                    combined[providerID] = destMap
                }
            }

            let name = entry.name ?? displayName(for: snapshot, peerID: peerID)
            let recent = validUTCHours.map { hasRecentData(peerHours, validUTCHours: $0) } ?? true
            if recent {
                trendSources.append(DeviceTrendSource(
                    deviceID: peerID, displayName: name, platform: snapshot.platform,
                    updatedAt: snapshot.updatedAt, utcHoursByProvider: peerHours,
                    receivedAt: entry.receivedAt, isUserLabeled: entry.name != nil
                ))
            }
            peers.append(
                AIUsageSyncedDeviceSummary(
                    deviceID: peerID,
                    deviceName: name,
                    platform: snapshot.platform,
                    updatedAt: snapshot.updatedAt,
                    providerCount: activeProviders,
                    totalTokens: peerTokens,
                    receivedAt: entry.receivedAt,
                    hasRecentData: recent
                )
            )
        }

        peers.sort { lhs, rhs in
            comesBefore(
                receivedAt: lhs.receivedAt, updatedAt: lhs.updatedAt, name: lhs.deviceName, id: lhs.deviceID,
                otherReceivedAt: rhs.receivedAt, otherUpdatedAt: rhs.updatedAt, otherName: rhs.deviceName, otherID: rhs.deviceID
            )
        }

        return PeerReadResult(
            bucketsByProviderUTCHour: combined, peers: peers, ignoredFileCount: ignoredFileCount,
            trendSources: trendSources
        )
    }

    private static func comesBefore(
        receivedAt: Date?, updatedAt: Date, name: String, id: String,
        otherReceivedAt: Date?, otherUpdatedAt: Date, otherName: String, otherID: String
    ) -> Bool {
        let freshness = compareFreshness(
            receivedAt: receivedAt, updatedAt: updatedAt,
            otherReceivedAt: otherReceivedAt, otherUpdatedAt: otherUpdatedAt
        )
        if freshness != .orderedSame { return freshness == .orderedDescending }
        let order = name.localizedCaseInsensitiveCompare(otherName)
        if order != .orderedSame { return order == .orderedAscending }
        return id < otherID
    }

    /// Cap the selectable peers independently of the full split and merged totals.
    static func selectableTrendPeers(_ peers: [DeviceTrendSource]) -> [DeviceTrendSource] {
        Array(peers.sorted { lhs, rhs in
            comesBefore(
                receivedAt: lhs.receivedAt, updatedAt: lhs.updatedAt, name: lhs.displayName, id: lhs.deviceID,
                otherReceivedAt: rhs.receivedAt, otherUpdatedAt: rhs.updatedAt, otherName: rhs.displayName, otherID: rhs.deviceID
            )
        }.prefix(maxTrendPeers))
    }

    /// Local UTC buckets and the verified, clamped peer buckets contain usage estimates only.
    static func projectDeviceHistories(
        local: DeviceTrendSource,
        peers: [DeviceTrendSource],
        providerIDs: [String],
        dayKeys: [String],
        hourKeys: [String],
        dayFormatter: DateFormatter,
        hourFormatter: DateFormatter
    ) -> [String: [AIUsageWidgetDeviceHistory]] {
        guard !peers.isEmpty else { return [:] }
        let devices = [local] + peers
        let validDays = Set(dayKeys)
        let validHours = Set(hourKeys)

        func points(
            _ buckets: [String: AIUsageDailyBucket], keys: [String], validKeys: Set<String>, formatter: DateFormatter
        ) -> [AIUsageWidgetDailyPoint] {
            let projected = projectUTCHourBuckets(buckets, validKeys: validKeys, targetFormatter: formatter)
            return keys.map { key in
                let bucket = projected[key] ?? AIUsageDailyBucket()
                let estimate = bucket.cost > 0
                    ? AIUsageCost(amount: bucket.cost, currency: "USD", source: .localEstimate)
                    : nil
                return AIUsageWidgetDailyPoint(
                    dayKey: key, tokens: bucket.tokens, requests: bucket.requests,
                    costs: estimate.map { [$0] } ?? [], selectedCost: estimate
                )
            }
        }

        var histories: [String: [AIUsageWidgetDeviceHistory]] = [:]
        for providerID in providerIDs {
            histories[providerID] = devices.enumerated().map { index, device in
                let buckets = device.utcHoursByProvider[providerID] ?? [:]
                return AIUsageWidgetDeviceHistory(
                    deviceID: device.deviceID, displayName: device.displayName, platform: device.platform,
                    isLocal: index == 0, updatedAt: device.updatedAt,
                    dailyHistory: points(buckets, keys: dayKeys, validKeys: validDays, formatter: dayFormatter),
                    hourlyHistory: points(buckets, keys: hourKeys, validKeys: validHours, formatter: hourFormatter),
                    isUserLabeled: device.isUserLabeled
                )
            }
        }
        return histories
    }

    static func projectUTCHourBuckets(
        _ utcBuckets: [String: AIUsageDailyBucket],
        validKeys: Set<String>,
        targetFormatter: DateFormatter
    ) -> [String: AIUsageDailyBucket] {
        guard !utcBuckets.isEmpty, !validKeys.isEmpty else { return [:] }
        let utcFmt = utcHourFormatter()
        var projected: [String: AIUsageDailyBucket] = [:]

        for (utcHourKey, bucket) in utcBuckets {
            guard let date = utcFmt.date(from: utcHourKey) else { continue }
            let targetKey = targetFormatter.string(from: date)
            guard validKeys.contains(targetKey) else { continue }

            var existing = projected[targetKey] ?? AIUsageDailyBucket()
            existing.tokens = saturatingAdd(existing.tokens, bucket.tokens)
            existing.cost = saturatingCost(existing.cost, bucket.cost)
            existing.requests = saturatingAdd(existing.requests, bucket.requests)
            projected[targetKey] = existing
        }

        return projected
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            let isoFrac = ISO8601DateFormatter()
            isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = isoFrac.date(from: string) {
                return date
            }
            let isoPlain = ISO8601DateFormatter()
            isoPlain.formatOptions = [.withInternetDateTime]
            if let date = isoPlain.date(from: string) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO8601 date string: \(string)"
            )
        }
        return decoder
    }
}

extension AIUsageMultiDeviceSync {
    private static let exportFileName = "device-snapshot.json"

    @discardableResult
    static func writePrivateFile(_ data: Data, named name: String, in directory: URL) throws -> URL {
        try validateFileName(name)
        let dirFD = try openPrivateDirectory(directory)
        defer { close(dirFD) }
        let original = try regularFile(named: name, directoryFD: dirFD)

        let tempName = ".snapshot-\(UUID().uuidString).tmp"
        let fd = openat(dirFD, tempName, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY, 0o600)
        guard fd >= 0 else { throw fileError() }
        var isOpen = true
        defer {
            if isOpen { close(fd) }
            unlinkat(dirFD, tempName, 0)
        }
        guard fchmod(fd, 0o600) == 0 else { throw fileError() }
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw fileError() }
                offset += count
            }
        }
        guard fsync(fd) == 0 else { throw fileError() }
        let closeResult = close(fd)
        isOpen = false
        guard closeResult == 0 else { throw fileError() }

        let current = try regularFile(named: name, directoryFD: dirFD)
        guard original?.st_ino == current?.st_ino, original?.st_dev == current?.st_dev else {
            throw CocoaError(.fileWriteNoPermission)
        }
        guard renameat(dirFD, tempName, dirFD, name) == 0 else { throw fileError() }
        return directory.appendingPathComponent(name)
    }

    static func preparePrivateDirectory(_ directory: URL) throws {
        close(try openPrivateDirectory(directory))
    }

    private static func openPrivateDirectory(_ directory: URL) throws -> Int32 {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let dirFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dirFD >= 0 else { throw fileError() }
        var validated = false
        defer { if !validated { close(dirFD) } }

        var directoryInfo = stat()
        guard fstat(dirFD, &directoryInfo) == 0, directoryInfo.st_uid == getuid(),
              directoryInfo.st_mode & 0o200 != 0 else { throw CocoaError(.fileWriteNoPermission) }
        if directoryInfo.st_mode & 0o777 != 0o700 {
            guard fchmod(dirFD, 0o700) == 0 else { throw fileError() }
        }
        validated = true
        return dirFD
    }

    static func removePrivateFile(named name: String, in directory: URL) throws {
        try validateFileName(name)
        let dirFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dirFD >= 0 else {
            if errno == ENOENT { return }
            throw fileError()
        }
        defer { close(dirFD) }
        var directoryInfo = stat()
        guard fstat(dirFD, &directoryInfo) == 0, directoryInfo.st_uid == getuid() else {
            throw CocoaError(.fileWriteNoPermission)
        }
        // unlinkat removes the directory entry itself, even if it was replaced with a symlink.
        if unlinkat(dirFD, name, 0) != 0, errno != ENOENT { throw fileError() }
    }

    @discardableResult
    static func writeExportSnapshot(
        _ snapshot: AIUsageDeviceSyncSnapshot,
        in directory: URL,
        previous: AIUsageDeviceSyncSnapshot?,
        now: Date
    ) throws -> Bool {
        guard shouldWriteSnapshot(snapshot, previous: previous, now: now) else { return false }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(snapshot)
        guard data.count <= maxFileBytes else { throw AIUsageSSH.Failure.outputTooLarge }
        try writePrivateFile(data, named: exportFileName, in: directory)
        return true
    }

    static func removeExportSnapshot(in directory: URL) throws {
        try removePrivateFile(named: exportFileName, in: directory)
    }

    private static func validateFileName(_ name: String) throws {
        guard !name.isEmpty, !name.hasPrefix("."),
              !name.utf8.contains(where: { $0 == 0 || $0 == 47 || $0 == 92 })
        else { throw CocoaError(.fileWriteInvalidFileName) }
    }

    private static func regularFile(named name: String, directoryFD: Int32) throws -> stat? {
        var info = stat()
        guard fstatat(directoryFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw fileError()
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else {
            throw CocoaError(.fileWriteNoPermission)
        }
        return info
    }

    private static func fileError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}
