import CoreFoundation
import CryptoKit
import Foundation
import Darwin

enum AIUsageCostSource: String, Codable, Sendable {
    case localEstimate
    case balanceDelta
}

struct AIUsageCost: Codable, Sendable, Equatable {
    var amount: Double
    let currency: String
    let source: AIUsageCostSource

    init(amount: Double, currency: String, source: AIUsageCostSource) {
        self.amount = amount.isFinite ? max(0, amount) : 0
        self.currency = Self.normalizedCurrency(currency)
        self.source = source
    }

    static func normalizedCurrency(_ currency: String) -> String {
        switch currency.uppercased() {
        case "RMB", "¥": return "CNY"
        case "$": return "USD"
        case "€": return "EUR"
        case "£": return "GBP"
        default: return currency.uppercased()
        }
    }

    var currencySymbol: String {
        switch currency {
        case "USD": return "$"
        case "CNY": return "¥"
        case "JPY": return "JP¥"
        case "EUR": return "€"
        case "GBP": return "£"
        // Allowances counted in credits/tokens read as a unit, not as a currency code.
        case "CREDITS", "PTS": return "cr "
        case "TOKENS", "TOK": return "tok "
        default: return currency + " "
        }
    }

    var chartCurrencyPrefix: String {
        source == .localEstimate ? "≈" + currencySymbol : currencySymbol
    }

    /// A credit or token allowance is quota, not money. A subscription that also reports an
    /// API-equivalent estimate keeps its money chart; the allowance only wins when the provider
    /// has nothing else to plot.
    static func isCreditUnit(_ currency: String) -> Bool {
        switch normalizedCurrency(currency) {
        case "CREDITS", "PTS", "TOKENS", "TOK": return true
        default: return false
        }
    }
}

enum AIUsageLogInput {
    static let tokenLimit: Int64 = 1_000_000_000_000

    static func decode(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self)
    }

    static func lines(in text: String) -> [Substring] {
        text.split { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }
    }

    static func tokenCount(_ raw: Any?) -> Int64 {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return 0 }
        let value = number.doubleValue
        guard value > 0 else { return 0 }
        // Bound the value before conversion, which would trap for out-of-range doubles.
        return Int64(min(value, Double(tokenLimit)))
    }
}

struct AIUsageDailyBucket: Sendable {
    var tokens: Int64 = 0
    // Local log scanners report USD API-equivalent estimates only.
    var cost: Double = 0
    var requests: Int = 0

    mutating func add(tokens: Int64, requests: Int, costUSD: Double) {
        self.tokens = Self.saturatingAdd(self.tokens, tokens)
        self.requests = Self.saturatingAdd(self.requests, requests)
        cost = Self.saturatingCost(cost, costUSD)
    }

    static func saturatingAdd<T: FixedWidthInteger>(_ lhs: T, _ rhs: T) -> T {
        let (sum, overflow) = max(0, lhs).addingReportingOverflow(max(0, rhs))
        return overflow ? T.max : sum
    }

    static func saturatingCost(_ lhs: Double, _ rhs: Double) -> Double {
        let left = lhs.isFinite ? max(0, lhs) : (lhs > 0 ? Double.greatestFiniteMagnitude : 0)
        let right = rhs.isFinite ? max(0, rhs) : (rhs > 0 ? Double.greatestFiniteMagnitude : 0)
        let sum = left + right
        return sum.isFinite ? sum : Double.greatestFiniteMagnitude
    }

    static func merge(from source: [String: Self], into destination: inout [String: Self]) {
        for (key, bucket) in source {
            destination[key, default: Self()].add(
                tokens: bucket.tokens, requests: bucket.requests, costUSD: bucket.cost
            )
        }
    }
}

struct AIUsageLedgerEntry: Codable, Sendable {
    var tokens: Int64 = 0
    var costs: [AIUsageCost] = []
    var requests: Int = 0
    // Preserve the old number on disk, but never display it with a guessed currency.
    var legacyUnattributedCost: Double?

    init() {}

    private enum CodingKeys: String, CodingKey {
        case tokens, costs, requests
        case legacyUnattributedCost = "cost"
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        tokens = try values.decodeIfPresent(Int64.self, forKey: .tokens) ?? 0
        costs = try values.decodeIfPresent([AIUsageCost].self, forKey: .costs) ?? []
        requests = try values.decodeIfPresent(Int.self, forKey: .requests) ?? 0
        legacyUnattributedCost = try values.decodeIfPresent(Double.self, forKey: .legacyUnattributedCost)
        // Legacy `cost` had no currency or source. It cannot be safely recovered.
    }

    mutating func addBalanceDelta(_ amount: Double, currency: String) {
        guard amount.isFinite, amount > 0 else { return }
        let currency = AIUsageCost.normalizedCurrency(currency)
        if let index = costs.firstIndex(where: { $0.currency == currency && $0.source == .balanceDelta }) {
            costs[index].amount += amount
        } else {
            costs.append(AIUsageCost(amount: amount, currency: currency, source: .balanceDelta))
        }
    }

    /// Before the ledger tracked currency, the very same balance delta was written to a bare
    /// `cost` field. The currency is not in the file, but a provider whose recorded deltas all
    /// share one currency cannot have billed those older days in another one, so they can be
    /// attributed instead of staying blank. With no single currency to point at, the amount stays
    /// unattributed rather than guessed.
    func attributedCosts(legacyCurrency: String?) -> [AIUsageCost] {
        guard costs.isEmpty,
              let legacy = legacyUnattributedCost,
              legacy.isFinite, legacy > 0,
              let currency = legacyCurrency?.trimmingCharacters(in: .whitespacesAndNewlines),
              !currency.isEmpty
        else { return costs }
        return [AIUsageCost(amount: legacy, currency: currency, source: .balanceDelta)]
    }
}

struct AIUsageWidgetDailyPoint: Codable, Identifiable, Sendable, Equatable {
    let dayKey: String
    let absoluteHourKey: String?
    let tokens: Int64
    let requests: Int
    let costs: [AIUsageCost]
    let selectedCost: AIUsageCost?

    var id: String { absoluteHourKey ?? dayKey }
    var cost: Double { selectedCost?.amount ?? 0 }

    init(
        dayKey: String, absoluteHourKey: String? = nil, tokens: Int64, requests: Int,
        costs: [AIUsageCost], selectedCost: AIUsageCost? = nil
    ) {
        self.dayKey = dayKey
        self.absoluteHourKey = absoluteHourKey
        self.tokens = tokens
        self.requests = requests
        self.costs = costs
        self.selectedCost = selectedCost
    }

    // Convenience for zero scaffolds and explicitly USD sample data in widget previews.
    init(dayKey: String, tokens: Int64, cost: Double, requests: Int) {
        let estimate = AIUsageCost(amount: cost, currency: "USD", source: .localEstimate)
        self.init(dayKey: dayKey, tokens: tokens, requests: requests, costs: [estimate], selectedCost: estimate)
    }

    private enum CodingKeys: String, CodingKey {
        case dayKey, absoluteHourKey, tokens, cost, requests, costs, selectedCost
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        dayKey = try values.decode(String.self, forKey: .dayKey)
        absoluteHourKey = try values.decodeIfPresent(String.self, forKey: .absoluteHourKey)
        tokens = try values.decode(Int64.self, forKey: .tokens)
        requests = try values.decode(Int.self, forKey: .requests)
        costs = try values.decodeIfPresent([AIUsageCost].self, forKey: .costs) ?? []
        selectedCost = try values.decodeIfPresent(AIUsageCost.self, forKey: .selectedCost)
        // Ignore legacy amounts of unknown denomination until the app refreshes the history.
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(dayKey, forKey: .dayKey)
        try values.encodeIfPresent(absoluteHourKey, forKey: .absoluteHourKey)
        try values.encode(tokens, forKey: .tokens)
        try values.encode(requests, forKey: .requests)
        try values.encode(costs, forKey: .costs)
        try values.encodeIfPresent(selectedCost, forKey: .selectedCost)
        // Keep older widget readers compatible with the selected, consistently denominated series.
        try values.encode(cost, forKey: .cost)
    }

    /// Keep the UTC identity while emitting the local key that older extensions display.
    func widgetHour(in timeZone: TimeZone) -> Self {
        guard let localKey = AIUsageTrendWindow.legacyHourKey(for: id, timeZone: timeZone) else { return self }
        return Self(
            dayKey: localKey, absoluteHourKey: id, tokens: tokens, requests: requests,
            costs: costs, selectedCost: selectedCost
        )
    }

    var shortDateLabel: String { shortDateLabel(timeZone: .current) }

    /// Short local labels for daily, absolute-hour, and legacy local-hour buckets.
    func shortDateLabel(timeZone: TimeZone) -> String {
        if let label = AIUsageTrendWindow.hourLabel(for: id, timeZone: timeZone) {
            return label
        }
        let parts = dayKey.split(separator: "-")
        if parts.count == 3, let month = Int(parts[1]), let day = Int(parts[2]) {
            return "\(month)/\(day)"
        }
        return dayKey
    }
}

enum AIUsageCostSeries {
    /// Turns the per-day cost entries of one provider into the single spend series a chart plots.
    ///
    /// - The series is *complete*: every bucket gets the best number the account has for it, so a
    ///   wallet that was only sampled while the app ran still shows the days it spent.
    /// - Real wallet movement wins over the usage-log proxy on the same day — a balance drop is
    ///   money that actually left the account, while a token log is an API-equivalent estimate.
    ///   They are never added together.
    /// - A provider that reports a money wallet (MiMo/DeepSeek in CNY, OpenRouter in USD) charts
    ///   in that currency; anything else — typically a USD estimate — is converted into it.
    /// - Without a money wallet, a history in a single currency is plotted as reported, and a
    ///   history that mixes currencies is unified in USD — and only when one of them *is* USD.
    /// - A credit or token allowance is never converted: it is a quota, not money, and it only
    ///   becomes the series when the provider reports no money at all.
    static func select(
        _ points: [AIUsageWidgetDailyPoint],
        preferredCurrency: String?,
        rates: AIUsageCurrencyRates = .fallback
    ) -> [AIUsageWidgetDailyPoint] {
        let costs = points.flatMap(\.costs).filter { $0.amount > 0 }
        let preferred = preferredCurrency.map(AIUsageCost.normalizedCurrency)
        let wallet = preferred.flatMap { AIUsageCost.isCreditUnit($0) ? nil : $0 }

        // Money wins whenever the provider reports any — even when the pinned balance is an
        // allowance measured in credits.
        if let plan = plan(for: costs.filter { !AIUsageCost.isCreditUnit($0.currency) }, wallet: wallet) {
            return series(points, plan: plan, rates: rates) { !AIUsageCost.isCreditUnit($0.currency) }
        }
        if let plan = plan(for: costs.filter { AIUsageCost.isCreditUnit($0.currency) }, wallet: nil) {
            return series(points, plan: plan, rates: rates) { AIUsageCost.isCreditUnit($0.currency) }
        }
        return points.map { point in
            AIUsageWidgetDailyPoint(
                dayKey: point.dayKey, absoluteHourKey: point.absoluteHourKey,
                tokens: point.tokens, requests: point.requests,
                costs: point.costs, selectedCost: nil
            )
        }
    }

    private struct Plan {
        var target: String
        var converts: Bool
        /// Source reported for a bucket that has nothing to plot, and the tie-break when a bucket
        /// has no money movement at all.
        var fallbackSource: AIUsageCostSource
    }

    private static func plan(for costs: [AIUsageCost], wallet: String?) -> Plan? {
        guard !costs.isEmpty else { return nil }
        let currencies = Set(costs.map(\.currency)).sorted()
        guard !currencies.isEmpty else { return nil }
        let hasWalletDelta = costs.contains { $0.source == .balanceDelta }
        let fallbackSource: AIUsageCostSource = hasWalletDelta ? .balanceDelta : .localEstimate

        if let wallet {
            return Plan(
                target: wallet,
                converts: currencies.contains { $0 != wallet },
                fallbackSource: fallbackSource
            )
        }
        if currencies.count == 1, let only = currencies.first {
            return Plan(target: only, converts: false, fallbackSource: fallbackSource)
        }
        if currencies.contains("USD") {
            return Plan(target: "USD", converts: true, fallbackSource: fallbackSource)
        }
        return Plan(target: currencies[0], converts: false, fallbackSource: fallbackSource)
    }

    private static func series(
        _ points: [AIUsageWidgetDailyPoint],
        plan: Plan,
        rates: AIUsageCurrencyRates,
        include: (AIUsageCost) -> Bool
    ) -> [AIUsageWidgetDailyPoint] {
        points.map { point in
            var sums: [AIUsageCostSource: Double] = [:]
            for cost in point.costs where cost.amount > 0 && include(cost) {
                let converted: Double?
                if AIUsageCost.normalizedCurrency(cost.currency) == plan.target {
                    converted = cost.amount
                } else if plan.converts {
                    converted = rates.convert(cost.amount, from: cost.currency, to: plan.target)
                } else {
                    converted = nil
                }
                guard let converted, converted.isFinite else { continue }
                sums[cost.source, default: 0] += converted
            }

            // One number per bucket: real money if the wallet moved, otherwise the log proxy.
            let source: AIUsageCostSource
            let amount: Double
            if let delta = sums[.balanceDelta] {
                source = .balanceDelta
                amount = delta
            } else if let estimate = sums[.localEstimate] {
                source = .localEstimate
                amount = estimate
            } else {
                source = plan.fallbackSource
                amount = 0
            }

            return AIUsageWidgetDailyPoint(
                dayKey: point.dayKey,
                absoluteHourKey: point.absoluteHourKey,
                tokens: point.tokens,
                requests: point.requests,
                costs: point.costs,
                selectedCost: AIUsageCost(amount: amount, currency: plan.target, source: source)
            )
        }
    }

    private static func rank(_ source: AIUsageCostSource) -> Int {
        switch source {
        case .balanceDelta: return 0
        case .localEstimate: return 1
        }
    }
}

public enum AIUsageWidgetSharedConstants {
    // This directory is the widget's sole read-only sandbox exception. Keep it in
    // sync with PowerNotchWidgetsExtension.entitlements; never store credentials here.
    public static let fallbackDirectory = "Library/Application Support/powerNotch/widget"

    static func realHomeDirectoryURL() -> URL? {
        // Foundation home-directory APIs point into the extension's sandbox.
        // Use a reentrant passwd lookup so app and extension resolve the same home.
        var entry = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var size = 16_384
        while size <= 1_048_576 {
            var buffer = [CChar](repeating: 0, count: size)
            var home: String?
            let status = buffer.withUnsafeMutableBufferPointer { buffer in
                let status = getpwuid_r(getuid(), &entry, buffer.baseAddress, buffer.count, &result)
                if status == 0, result != nil, let directory = entry.pw_dir {
                    home = String(validatingCString: directory)
                }
                return status
            }
            if status == ERANGE {
                size *= 2
                continue
            }
            guard status == 0, let home, home.hasPrefix("/") else { return nil }
            return URL(fileURLWithPath: home, isDirectory: true)
        }
        return nil
    }

    static func payloadFileURL(
        groupID: String = appGroupID,
        homeDirectory: URL? = realHomeDirectoryURL(),
        groupContainer: (String) -> URL? = {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
        }
    ) -> URL? {
        if hasTeamPrefixedAppGroup(groupID), let container = groupContainer(groupID) {
            return container.appendingPathComponent(payloadFileName, isDirectory: false)
        }
        return homeDirectory?
            .appendingPathComponent(fallbackDirectory, isDirectory: true)
            .appendingPathComponent(payloadFileName, isDirectory: false)
    }

    static func ledgerFileURL(
        groupID: String = appGroupID,
        homeDirectory: URL? = realHomeDirectoryURL(),
        applicationSupportDirectory: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
        groupContainer: (String) -> URL? = {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
        }
    ) -> URL? {
        if hasTeamPrefixedAppGroup(groupID), let container = groupContainer(groupID) {
            return container.appendingPathComponent(ledgerFileName, isDirectory: false)
        }
        return applicationSupportRoot(homeDirectory: homeDirectory, applicationSupportDirectory: applicationSupportDirectory)?
            .appendingPathComponent("powerNotch", isDirectory: true)
            .appendingPathComponent(ledgerFileName, isDirectory: false)
    }

    static func legacyLedgerFileURL(
        homeDirectory: URL? = realHomeDirectoryURL(),
        applicationSupportDirectory: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    ) -> URL? {
        applicationSupportRoot(homeDirectory: homeDirectory, applicationSupportDirectory: applicationSupportDirectory)?
            .appendingPathComponent(ledgerFileName, isDirectory: false)
    }

    private static func applicationSupportRoot(homeDirectory: URL?, applicationSupportDirectory: URL?) -> URL? {
        applicationSupportDirectory ?? homeDirectory?.appendingPathComponent("Library/Application Support", isDirectory: true)
    }

    public static func hasTeamPrefixedAppGroup(_ groupID: String = appGroupID) -> Bool {
        let suffix = ".com.powernotch.app"
        return groupID.hasSuffix(suffix) && groupID.count > suffix.count && !groupID.contains("$(")
    }
    public static let currentSchemaVersion = 4
    public static let widgetKind = "com.powernotch.app.aiUsageWidget"
    public static let singleProviderWidgetKind = "com.powernotch.app.aiUsageSingleProviderWidget"
    public static let allWidgetKinds = [widgetKind, singleProviderWidgetKind]
    public static let payloadFileName = "ai-usage-widget-state.json"
    private static let ledgerFileName = "ai-usage-daily-ledger.json"
    public static let refreshRequestNotification = Notification.Name("com.powernotch.app.aiUsage.requestRefresh")
    public static var appGroupID: String { resolvedAppGroupID() }

    public static func resolvedAppGroupID(infoDictionary: [String: Any]? = Bundle.main.infoDictionary) -> String {
        guard let value = infoDictionary?["PowerNotchAppGroup"] as? String else { return "com.powernotch.app" }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.contains("$(") ? "com.powernotch.app" : trimmed
    }
}

enum AIUsageWidgetStaleExtensionPolicy {
    static let executableSuffix = "/PowerNotchWidgetsExtension.appex/Contents/MacOS/PowerNotchWidgetsExtension"

    struct ExpectedBinary: Sendable {
        let expectedPath: String
        let expectedDev: Int32
        let expectedIno: UInt64
        let diskChangedAt: TimeInterval
    }

    struct Candidate: Sendable {
        let pid: Int32
        let uid: UInt32
        let executablePath: String
        let mappedDev: Int32?
        let mappedIno: UInt64?
        let startedAt: TimeInterval?
    }

    static func stalePIDs(
        expected: ExpectedBinary, candidates: [Candidate], currentPID: Int32, currentUID: UInt32
    ) -> [Int32] {
        let stale = candidates.filter { candidate in
            guard candidate.pid > 0, candidate.pid != currentPID, candidate.uid == currentUID,
                  candidate.executablePath.hasSuffix(executableSuffix) else { return false }
            if let dev = candidate.mappedDev, let ino = candidate.mappedIno, ino != 0 {
                return dev != expected.expectedDev || ino != expected.expectedIno
            }
            if candidate.executablePath != expected.expectedPath { return true }
            guard let startedAt = candidate.startedAt, expected.diskChangedAt > 0 else { return false }
            return startedAt < expected.diskChangedAt
        }
        return Set(stale.map(\.pid)).sorted()
    }
}

public enum WeblocSerializer {
    public static func data(for url: URL) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: ["URL": url.absoluteString], format: .xml, options: 0)
    }
}

struct AIUsageWidgetPayload: Codable, Sendable {
    let schemaVersion: Int
    let updatedAt: Date
    let showRemainingPercent: Bool
    let hideAccountEmails: Bool
    let providers: [AIUsageWidgetProviderPage]

    init(schemaVersion: Int, updatedAt: Date, showRemainingPercent: Bool, hideAccountEmails: Bool, providers: [AIUsageWidgetProviderPage]) {
        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.showRemainingPercent = showRemainingPercent
        self.hideAccountEmails = hideAccountEmails
        self.providers = providers
    }

    private static func makeSampleHistory(
        tokenScale: Double,
        costScale: Double,
        reqScale: Double,
        phase: Double
    ) -> [AIUsageWidgetDailyPoint] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let df = DateFormatter()
        df.calendar = Calendar(identifier: .gregorian)
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = .current
        df.dateFormat = "yyyy-MM-dd"

        return (0..<30).reversed().enumerated().compactMap { idx, offset in
            guard let date = cal.date(byAdding: .day, value: -offset, to: today) else { return nil }
            let wave = 0.52 + 0.34 * sin(Double(idx) * 0.45 + phase) + 0.16 * cos(Double(idx) * 0.9 - phase)
            let clamped = max(0.08, wave)
            return AIUsageWidgetDailyPoint(
                dayKey: df.string(from: date),
                tokens: Int64((tokenScale * clamped).rounded()),
                cost: (costScale * clamped * 100).rounded() / 100,
                requests: max(1, Int((reqScale * clamped).rounded()))
            )
        }
    }

    static let sample = AIUsageWidgetPayload(
        schemaVersion: AIUsageWidgetSharedConstants.currentSchemaVersion,
        updatedAt: Date(),
        showRemainingPercent: true,
        hideAccountEmails: false,
        providers: [
            AIUsageWidgetProviderPage(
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
                accountLabel: "claude@powernotch.app",
                sourceLabel: "oauth",
                statusNote: nil,
                errorMessage: nil,
                updatedAt: Date(),
                ringGroups: [
                    AIUsageWidgetRingGroup(
                        id: "dual_default",
                        label: "All",
                        outerWindow: AIUsageWidgetWindow(
                            id: "claude_five_hour",
                            label: "5-Hour Session",
                            usedPercent: 34,
                            detailText: nil,
                            resetAt: Date().addingTimeInterval(2 * 3600 + 18 * 60),
                            isEstimated: false
                        ),
                        innerWindow: AIUsageWidgetWindow(
                            id: "claude_seven_day",
                            label: "Weekly All Models",
                            usedPercent: 52,
                            detailText: nil,
                            resetAt: Date().addingTimeInterval(3 * 86400 + 6 * 3600),
                            isEstimated: false
                        )
                    )
                ],
                balance: nil,
                dailyHistory: makeSampleHistory(tokenScale: 14_500_000, costScale: 4.8, reqScale: 92, phase: 0.4),
                costCurrencySymbol: "$"
            ),
            AIUsageWidgetProviderPage(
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
                planName: "Ultra",
                accountLabel: nil,
                sourceLabel: "agy-cli",
                statusNote: nil,
                errorMessage: nil,
                updatedAt: Date(),
                ringGroups: [
                    AIUsageWidgetRingGroup(
                        id: "dual_claude_gpt",
                        label: "Claude/GPT",
                        outerWindow: AIUsageWidgetWindow(
                            id: "ag_claude_5h",
                            label: "Claude/GPT 5h",
                            usedPercent: 25,
                            detailText: nil,
                            resetAt: Date().addingTimeInterval(3 * 3600),
                            isEstimated: false
                        ),
                        innerWindow: AIUsageWidgetWindow(
                            id: "ag_claude_7d",
                            label: "Claude/GPT Weekly",
                            usedPercent: 40,
                            detailText: nil,
                            resetAt: Date().addingTimeInterval(4 * 86400),
                            isEstimated: false
                        )
                    ),
                    AIUsageWidgetRingGroup(
                        id: "dual_pro",
                        label: "Pro",
                        outerWindow: AIUsageWidgetWindow(
                            id: "ag_pro_5h",
                            label: "Pro 5h",
                            usedPercent: 18,
                            detailText: nil,
                            resetAt: Date().addingTimeInterval(4 * 3600),
                            isEstimated: false
                        ),
                        innerWindow: AIUsageWidgetWindow(
                            id: "ag_pro_7d",
                            label: "Pro Weekly",
                            usedPercent: 30,
                            detailText: nil,
                            resetAt: Date().addingTimeInterval(4 * 86400),
                            isEstimated: false
                        )
                    ),
                    AIUsageWidgetRingGroup(
                        id: "dual_flash",
                        label: "Flash",
                        outerWindow: AIUsageWidgetWindow(
                            id: "ag_flash_5h",
                            label: "Flash 5h",
                            usedPercent: 8,
                            detailText: nil,
                            resetAt: Date().addingTimeInterval(4 * 3600),
                            isEstimated: false
                        ),
                        innerWindow: AIUsageWidgetWindow(
                            id: "ag_flash_7d",
                            label: "Flash Weekly",
                            usedPercent: 15,
                            detailText: nil,
                            resetAt: Date().addingTimeInterval(4 * 86400),
                            isEstimated: false
                        )
                    )
                ],
                balance: nil,
                dailyHistory: makeSampleHistory(tokenScale: 22_000_000, costScale: 6.2, reqScale: 135, phase: 1.5),
                costCurrencySymbol: "$"
            ),
            AIUsageWidgetProviderPage(
                id: "codex",
                displayName: "OpenAI Codex",
                shortName: "Codex",
                iconAssetName: "ProviderIcon-codex",
                symbolName: "terminal.fill",
                accentRed: 0.16,
                accentGreen: 0.78,
                accentBlue: 0.58,
                innerRed: 0.36,
                innerGreen: 0.78,
                innerBlue: 1.0,
                planName: "Plus",
                accountLabel: nil,
                sourceLabel: "oauth",
                statusNote: nil,
                errorMessage: nil,
                updatedAt: Date(),
                ringGroups: [
                    AIUsageWidgetRingGroup(
                        id: "dual_default",
                        label: "All",
                        outerWindow: AIUsageWidgetWindow(
                            id: "codex_5h",
                            label: "5-Hour Session",
                            usedPercent: 22,
                            detailText: nil,
                            resetAt: Date().addingTimeInterval(3 * 3600 + 40 * 60),
                            isEstimated: false
                        ),
                        innerWindow: AIUsageWidgetWindow(
                            id: "codex_weekly",
                            label: "Weekly Limit",
                            usedPercent: 41,
                            detailText: nil,
                            resetAt: Date().addingTimeInterval(5 * 86400),
                            isEstimated: false
                        )
                    )
                ],
                balance: nil,
                dailyHistory: makeSampleHistory(tokenScale: 31_000_000, costScale: 5.5, reqScale: 110, phase: 2.3),
                costCurrencySymbol: "$"
            )
        ]
    )
}

enum AIUsageWidgetPageSelection {
    static let pinnedScopeSeparator = ".pinned."

    static func scopeKey(familyKey: String, pinnedProviderID: String?) -> String {
        guard let pinnedProviderID, !pinnedProviderID.isEmpty else { return familyKey }
        return familyKey + pinnedScopeSeparator + pinnedProviderID
    }

    static func writeScope(familyKey: String, pinnedProviderID: String?) -> String {
        scopeKey(familyKey: familyKey, pinnedProviderID: pinnedProviderID)
    }

    static func readScopes(familyKey: String, pinnedProviderID: String?, pinAvailable: Bool) -> [String] {
        let ownScope = writeScope(familyKey: familyKey, pinnedProviderID: pinnedProviderID)
        // A removed pin can inherit the Automatic page until it has a valid saved selection of its own.
        return !pinAvailable && ownScope != familyKey ? [ownScope, familyKey] : [ownScope]
    }

    static func resolvePage(
        in providers: [AIUsageWidgetProviderPage],
        pinnedProviderID: String?,
        savedProviderID: String?,
        automaticProviderID: String? = nil
    ) -> (page: AIUsageWidgetProviderPage, index: Int, total: Int)? {
        guard !providers.isEmpty else { return nil }
        let preferredIDs = [savedProviderID, pinnedProviderID, automaticProviderID].compactMap { $0 }.filter { !$0.isEmpty }
        let index = preferredIDs.lazy.compactMap { id in providers.firstIndex { $0.id == id } }.first ?? 0
        return (providers[index], index, providers.count)
    }

    static func stepPage(
        in providers: [AIUsageWidgetProviderPage],
        pinnedProviderID: String?,
        savedProviderID: String?,
        automaticProviderID: String? = nil,
        by step: Int
    ) -> (page: AIUsageWidgetProviderPage, index: Int, total: Int)? {
        guard let current = resolvePage(
            in: providers, pinnedProviderID: pinnedProviderID, savedProviderID: savedProviderID,
            automaticProviderID: automaticProviderID
        ) else { return nil }
        let count = current.total
        let index = (current.index + step % count + count) % count
        return (providers[index], index, count)
    }
}

enum AIUsageWidgetSingleProviderSelection {
    case page(AIUsageWidgetProviderPage)
    case noProviders
    case unavailable

    static func resolve(
        in providers: [AIUsageWidgetProviderPage],
        configuredProviderID: String?
    ) -> Self {
        if let configuredProviderID {
            guard let page = providers.first(where: { $0.id == configuredProviderID }) else {
                return .unavailable
            }
            return .page(page)
        }
        guard let first = providers.first else { return .noProviders }
        return .page(first)
    }

    static func scopeKey(familyKey: String, providerID: String) -> String {
        "single.\(familyKey).\(providerID)"
    }
}

enum AIUsageChartMetric: String, CaseIterable, Identifiable, Sendable {
    case tokens
    case cost
    case requests

    static let mediumBalanceTrend: Self = .cost

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .tokens: return "Tokens"
        case .cost: return "Spend"
        case .requests: return "Reqs"
        }
    }

    var systemImage: String {
        switch self {
        case .tokens: return "cpu"
        case .cost: return "creditcard"
        case .requests: return "bolt.fill"
        }
    }

    func value(for point: AIUsageWidgetDailyPoint) -> Double {
        switch self {
        case .tokens: return Double(max(0, point.tokens))
        case .cost: return max(0, point.cost)
        case .requests: return Double(max(0, point.requests))
        }
    }

    func total(for points: [AIUsageWidgetDailyPoint]) -> Double {
        points.reduce(0) { $0 + value(for: $1) }
    }

    func maximum(in points: [AIUsageWidgetDailyPoint]) -> Double {
        points.lazy.map { value(for: $0) }.max() ?? 0
    }
}

/// The window the trend card plots. 1D needs hour buckets, which only usage logs can fill.
enum AIUsageChartRange: String, CaseIterable, Identifiable, Sendable {
    case day
    case week
    case month

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .day: return "1D"
        case .week: return "7D"
        case .month: return "30D"
        }
    }

    var title: String {
        switch self {
        case .day: return "24-Hour Trend"
        case .week: return "7-Day Trend"
        case .month: return "30-Day Trend"
        }
    }

    var totalLabel: String {
        switch self {
        case .day: return "24h"
        case .week: return "7d"
        case .month: return "30d"
        }
    }

    func points(for page: AIUsageWidgetProviderPage, device: AIUsageWidgetDeviceHistory? = nil) -> [AIUsageWidgetDailyPoint] {
        let daily = device?.dailyHistory ?? page.dailyHistory
        let hourly = device?.hourlyHistory ?? page.hourlyHistory
        switch self {
        case .day: return Array(hourly.suffix(24))
        case .week: return Array(daily.suffix(7))
        case .month: return Array(daily.suffix(30))
        }
    }
}

struct AIUsageWidgetDeviceHistory: Codable, Identifiable, Sendable, Equatable {
    let deviceID: String
    let displayName: String
    let platform: String
    let isLocal: Bool
    let updatedAt: Date
    let dailyHistory: [AIUsageWidgetDailyPoint]
    let hourlyHistory: [AIUsageWidgetDailyPoint]
    /// A name the user typed for a remote machine. Privacy mode keeps it: it is the user's own
    /// label, unlike a hostname the device reported. Optional so older payloads still decode.
    var isUserLabeled: Bool? = nil

    var id: String { deviceID }
}

enum AIUsageWidgetDeviceSelection {
    /// A nil ID represents All devices, including when the saved device no longer exists.
    static func selectedDevice(
        _ savedID: String?,
        in histories: [AIUsageWidgetDeviceHistory]
    ) -> AIUsageWidgetDeviceHistory? {
        histories.first { $0.deviceID == savedID }
    }

    static func nextDeviceID(
        after savedID: String?,
        in histories: [AIUsageWidgetDeviceHistory]
    ) -> String? {
        guard let index = histories.firstIndex(where: { $0.deviceID == savedID }) else {
            return histories.first?.deviceID
        }
        return histories.dropFirst(index + 1).first?.deviceID
    }

    static func opaqueDeviceID(_ deviceID: String, salt: String) -> String {
        let key = SymmetricKey(data: Data(salt.utf8))
        let digest = HMAC<SHA256>.authenticationCode(for: Data(deviceID.utf8), using: key)
        return "device-" + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    static func labeledHistories(
        _ histories: [AIUsageWidgetDeviceHistory],
        hideDeviceNames: Bool,
        opaqueIDSalt: String? = nil
    ) -> [AIUsageWidgetDeviceHistory] {
        let ordered = histories.sorted { lhs, rhs in
            if lhs.isLocal != rhs.isLocal { return lhs.isLocal }
            let order = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            if order != .orderedSame { return order == .orderedAscending }
            return lhs.deviceID < rhs.deviceID
        }
        return ordered.enumerated().map { index, history in
            let displayName: String
            if !hideDeviceNames || (!history.isLocal && history.isUserLabeled == true) {
                displayName = history.displayName
            } else {
                displayName = history.isLocal ? "This Mac" : "Device \(index + 1)"
            }
            return AIUsageWidgetDeviceHistory(
                deviceID: opaqueIDSalt.map { opaqueDeviceID(history.deviceID, salt: $0) } ?? history.deviceID,
                displayName: displayName,
                platform: history.platform,
                isLocal: history.isLocal,
                updatedAt: history.updatedAt,
                dailyHistory: history.dailyHistory,
                hourlyHistory: history.hourlyHistory
            )
        }
    }
}

struct AIUsageWidgetContentSettings: Codable, Equatable, Sendable {
    var providerOrder: [String]
    var hiddenProviderIDs: Set<String>
    var hiddenItemIDsByProvider: [String: Set<String>]

    init(
        providerOrder: [String] = [],
        hiddenProviderIDs: Set<String> = [],
        hiddenItemIDsByProvider: [String: Set<String>] = [:]
    ) {
        self.providerOrder = providerOrder
        self.hiddenProviderIDs = hiddenProviderIDs
        self.hiddenItemIDsByProvider = hiddenItemIDsByProvider
    }

    private enum CodingKeys: String, CodingKey {
        case providerOrder, hiddenProviderIDs, hiddenItemIDsByProvider
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        providerOrder = try values.decodeIfPresent([String].self, forKey: .providerOrder) ?? []
        hiddenProviderIDs = try values.decodeIfPresent(Set<String>.self, forKey: .hiddenProviderIDs) ?? []
        hiddenItemIDsByProvider = try values.decodeIfPresent([String: Set<String>].self, forKey: .hiddenItemIDsByProvider) ?? [:]
    }

    static func decode(_ data: Data?) -> Self {
        guard let data, let settings = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return settings
    }

    static func balanceItemID(currency: String) -> String {
        "balance:\(AIUsageCost.normalizedCurrency(currency))"
    }

    func orderedProviderIDs(enabledProviderIDs: [String]) -> [String] {
        let enabled = Set(enabledProviderIDs)
        var seen = Set<String>()
        return (providerOrder + enabledProviderIDs).filter { enabled.contains($0) && seen.insert($0).inserted }
    }

    mutating func reorderProviderIDs(_ reorderedIDs: [String], enabledProviderIDs: [String]) {
        let enabled = Set(enabledProviderIDs)
        var seen = Set<String>()
        let allIDs = (providerOrder + enabledProviderIDs).filter { seen.insert($0).inserted }
        seen.removeAll()
        var replacements = (reorderedIDs + allIDs).filter { enabled.contains($0) && seen.insert($0).inserted }.makeIterator()
        // Change only enabled slots so a dormant provider can return to its saved position.
        providerOrder = allIDs.map { id in enabled.contains(id) ? (replacements.next() ?? id) : id }
    }

    func visibleProviderIDs(enabledProviderIDs: [String]) -> [String] {
        let visible = orderedProviderIDs(enabledProviderIDs: enabledProviderIDs).filter { !hiddenProviderIDs.contains($0) }
        return visible.isEmpty ? enabledProviderIDs : visible
    }

    mutating func setProviderVisibility(_ show: Bool, providerID: String, enabledProviderIDs: [String]) {
        let enabled = Set(enabledProviderIDs)
        let visible = Set(visibleProviderIDs(enabledProviderIDs: enabledProviderIDs))
        guard enabled.contains(providerID), visible.contains(providerID) != show,
              show || visible.count > 1 else { return }

        hiddenProviderIDs.subtract(enabled)
        hiddenProviderIDs.formUnion(enabled.subtracting(visible))
        if show { hiddenProviderIDs.remove(providerID) } else { hiddenProviderIDs.insert(providerID) }
    }

    func visibleItemIDs(providerID: String, itemIDs: [String], keepOne: Bool = true) -> [String] {
        let hidden = hiddenItemIDsByProvider[providerID] ?? []
        let visible = itemIDs.filter { !hidden.contains($0) }
        return keepOne && visible.isEmpty ? itemIDs : visible
    }

    mutating func setItemVisibility(
        _ show: Bool, itemID: String, providerID: String, itemIDs: [String], providerVisible: Bool
    ) {
        let items = Set(itemIDs)
        let visible = Set(visibleItemIDs(providerID: providerID, itemIDs: itemIDs, keepOne: providerVisible))
        guard items.contains(itemID), visible.contains(itemID) != show,
              show || !providerVisible || visible.count > 1 else { return }

        var hidden = (hiddenItemIDsByProvider[providerID] ?? []).subtracting(items)
        hidden.formUnion(items.subtracting(visible))
        if show { hidden.remove(itemID) } else { hidden.insert(itemID) }
        hiddenItemIDsByProvider[providerID] = hidden.isEmpty ? nil : hidden
    }

    func filter(pages: [AIUsageWidgetProviderPage]) -> [AIUsageWidgetProviderPage] {
        guard self != Self(), !pages.allSatisfy({ hiddenProviderIDs.contains($0.id) }) else { return pages }
        let byID = Dictionary(pages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return visibleProviderIDs(enabledProviderIDs: pages.map(\.id)).compactMap { id in
            guard let page = byID[id] else { return nil }
            guard let hidden = hiddenItemIDsByProvider[id], !hidden.isEmpty else { return page }
            let balanceID = page.balance.map { Self.balanceItemID(currency: $0.currency) }
            let itemIDs = page.ringGroups.map(\.id) + (balanceID.map { [$0] } ?? [])
            let visible = Set(visibleItemIDs(providerID: id, itemIDs: itemIDs))
            return page.withWidgetContent(
                ringGroups: page.ringGroups.filter { visible.contains($0.id) },
                balance: balanceID.map { visible.contains($0) } == true ? page.balance : nil
            )
        }
    }
}

struct AIUsageWidgetProviderPage: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let displayName: String
    let shortName: String
    let iconAssetName: String
    let symbolName: String
    let accentRed: Double
    let accentGreen: Double
    let accentBlue: Double
    let innerRed: Double
    let innerGreen: Double
    let innerBlue: Double
    let planName: String?
    let accountLabel: String?
    let sourceLabel: String?
    let statusNote: String?
    let errorMessage: String?
    let updatedAt: Date?
    private(set) var ringGroups: [AIUsageWidgetRingGroup]
    private(set) var balance: AIUsageWidgetBalance?
    let dailyHistory: [AIUsageWidgetDailyPoint]
    /// Last 24 hours, bucketed by hour, for the 1-day trend. Wallet balances are sampled per
    /// refresh, so these buckets come from usage logs only.
    let hourlyHistory: [AIUsageWidgetDailyPoint]
    let costCurrencySymbol: String
    let deviceHistories: [AIUsageWidgetDeviceHistory]?

    fileprivate func withWidgetContent(ringGroups: [AIUsageWidgetRingGroup], balance: AIUsageWidgetBalance?) -> Self {
        var page = self
        page.ringGroups = ringGroups
        page.balance = balance
        return page
    }

    init(
        id: String,
        displayName: String,
        shortName: String,
        iconAssetName: String,
        symbolName: String,
        accentRed: Double,
        accentGreen: Double,
        accentBlue: Double,
        innerRed: Double,
        innerGreen: Double,
        innerBlue: Double,
        planName: String?,
        accountLabel: String?,
        sourceLabel: String?,
        statusNote: String?,
        errorMessage: String?,
        updatedAt: Date?,
        ringGroups: [AIUsageWidgetRingGroup],
        balance: AIUsageWidgetBalance?,
        dailyHistory: [AIUsageWidgetDailyPoint] = [],
        hourlyHistory: [AIUsageWidgetDailyPoint] = [],
        costCurrencySymbol: String = "$",
        deviceHistories: [AIUsageWidgetDeviceHistory]? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.shortName = shortName
        self.iconAssetName = iconAssetName
        self.symbolName = symbolName
        self.accentRed = accentRed
        self.accentGreen = accentGreen
        self.accentBlue = accentBlue
        self.innerRed = innerRed
        self.innerGreen = innerGreen
        self.innerBlue = innerBlue
        self.planName = planName
        self.accountLabel = accountLabel
        self.sourceLabel = sourceLabel
        self.statusNote = statusNote
        self.errorMessage = errorMessage
        self.updatedAt = updatedAt
        self.ringGroups = ringGroups
        self.balance = balance
        self.dailyHistory = dailyHistory
        self.hourlyHistory = hourlyHistory
        self.costCurrencySymbol = costCurrencySymbol
        self.deviceHistories = deviceHistories
    }

    private enum CodingKeys: String, CodingKey {
        case id, displayName, shortName, iconAssetName, symbolName
        case accentRed, accentGreen, accentBlue
        case innerRed, innerGreen, innerBlue
        case planName, accountLabel, sourceLabel, statusNote, errorMessage, updatedAt
        case ringGroups, balance, dailyHistory, hourlyHistory, costCurrencySymbol, deviceHistories
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        displayName = try c.decode(String.self, forKey: .displayName)
        shortName = try c.decode(String.self, forKey: .shortName)
        iconAssetName = try c.decode(String.self, forKey: .iconAssetName)
        symbolName = try c.decode(String.self, forKey: .symbolName)
        accentRed = try c.decode(Double.self, forKey: .accentRed)
        accentGreen = try c.decode(Double.self, forKey: .accentGreen)
        accentBlue = try c.decode(Double.self, forKey: .accentBlue)
        innerRed = try c.decode(Double.self, forKey: .innerRed)
        innerGreen = try c.decode(Double.self, forKey: .innerGreen)
        innerBlue = try c.decode(Double.self, forKey: .innerBlue)
        planName = try c.decodeIfPresent(String.self, forKey: .planName)
        accountLabel = try c.decodeIfPresent(String.self, forKey: .accountLabel)
        sourceLabel = try c.decodeIfPresent(String.self, forKey: .sourceLabel)
        statusNote = try c.decodeIfPresent(String.self, forKey: .statusNote)
        errorMessage = try c.decodeIfPresent(String.self, forKey: .errorMessage)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt)
        ringGroups = try c.decode([AIUsageWidgetRingGroup].self, forKey: .ringGroups)
        balance = try c.decodeIfPresent(AIUsageWidgetBalance.self, forKey: .balance)
        dailyHistory = try c.decodeIfPresent([AIUsageWidgetDailyPoint].self, forKey: .dailyHistory) ?? []
        hourlyHistory = try c.decodeIfPresent([AIUsageWidgetDailyPoint].self, forKey: .hourlyHistory) ?? []
        costCurrencySymbol = try c.decodeIfPresent(String.self, forKey: .costCurrencySymbol) ?? "$"
        deviceHistories = try c.decodeIfPresent([AIUsageWidgetDeviceHistory].self, forKey: .deviceHistories)
    }

    var allWindows: [AIUsageWidgetWindow] {
        var result: [AIUsageWidgetWindow] = []
        for group in ringGroups {
            result.append(group.outerWindow)
            if let inner = group.innerWindow {
                result.append(inner)
            }
        }
        return result
    }

    var total30dTokens: Int64 {
        dailyHistory.reduce(0) { $0 + max(0, $1.tokens) }
    }

    var total30dCost: Double {
        dailyHistory.reduce(0) { $0 + max(0, $1.cost) }
    }

    var total30dRequests: Int {
        dailyHistory.reduce(0) { $0 + max(0, $1.requests) }
    }
}

struct AIUsageWidgetRingGroup: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let label: String
    let outerWindow: AIUsageWidgetWindow
    let innerWindow: AIUsageWidgetWindow?

    init(id: String, label: String, outerWindow: AIUsageWidgetWindow, innerWindow: AIUsageWidgetWindow?) {
        self.id = id
        self.label = label
        self.outerWindow = outerWindow
        self.innerWindow = innerWindow
    }

    var isDual: Bool { innerWindow != nil }
}

struct AIUsageWidgetWindow: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let label: String
    let usedPercent: Double
    let detailText: String?
    let resetAt: Date?
    let isEstimated: Bool

    init(id: String, label: String, usedPercent: Double, detailText: String?, resetAt: Date?, isEstimated: Bool) {
        self.id = id
        self.label = label
        self.usedPercent = usedPercent
        self.detailText = detailText
        self.resetAt = resetAt
        self.isEstimated = isEstimated
    }

    var clampedUsedPercent: Double {
        min(100, max(0, usedPercent))
    }

    var remainingPercent: Double {
        max(0, 100 - clampedUsedPercent)
    }

    func displayPercent(showRemaining: Bool) -> Double {
        showRemaining ? remainingPercent : clampedUsedPercent
    }

    func ringProgress(showRemaining: Bool) -> Double {
        displayPercent(showRemaining: showRemaining) / 100.0
    }

    func resetCountdownText(referenceDate: Date = Date()) -> String? {
        guard let resetAt else { return nil }
        let remaining = resetAt.timeIntervalSince(referenceDate)
        guard remaining > 0 else { return "Resetting" }
        let totalMinutes = Int(remaining / 60)
        let days = totalMinutes / (60 * 24)
        let hours = (totalMinutes % (60 * 24)) / 60
        let minutes = totalMinutes % 60
        if days > 0 {
            return "\(days)d \(hours)h"
        } else if hours > 0 {
            return "\(hours)h \(minutes)m"
        } else {
            return "\(max(1, minutes))m"
        }
    }
}

struct AIUsageWidgetBalance: Codable, Sendable, Equatable {
    let currency: String
    let remaining: Double?
    let usedThisPeriod: Double?
    let limit: Double?
    let periodLabel: String?
    let formattedRemaining: String
    let compactFormattedRemaining: String
    let formattedBreakdown: String?

    init(currency: String, remaining: Double?, usedThisPeriod: Double?, limit: Double?, periodLabel: String?, formattedRemaining: String, compactFormattedRemaining: String, formattedBreakdown: String?) {
        self.currency = currency
        self.remaining = remaining
        self.usedThisPeriod = usedThisPeriod
        self.limit = limit
        self.periodLabel = periodLabel
        self.formattedRemaining = formattedRemaining
        self.compactFormattedRemaining = compactFormattedRemaining
        self.formattedBreakdown = formattedBreakdown
    }
}
