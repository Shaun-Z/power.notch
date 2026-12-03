//
//  TrendWindow.swift
//  AIUsageCore
//
//  Trend charts are addressed by bucket keys: "2026-11-23" for a day, "2026-11-23T14" for an
//  hour on the wire, and "2026-11-23T14Z" for an absolute widget hour. The keys and formatters
//  that produce them live together so the collector cannot
//  bucket events into a key the window never asked for.
//

import Foundation

enum AIUsageTrendWindow {
    static let dayFormat = "yyyy-MM-dd"
    /// Hour buckets carry the hour as an ISO-style suffix, so a key can never be mistaken for a day.
    static let hourFormat = "yyyy-MM-dd'T'HH"

    private static let absoluteHourParser = absoluteHourFormatter()

    static func absoluteHourFormatter() -> DateFormatter {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let formatter = hourFormatter(calendar: utc)
        formatter.dateFormat = hourFormat + "'Z'"
        return formatter
    }

    /// Consecutive elapsed hours, independent of local clock changes.
    static func absoluteHourKeys(hours: Int = 24, now: Date = Date()) -> [String] {
        let formatter = absoluteHourFormatter()
        let thisHour = floor(now.timeIntervalSince1970 / 3600) * 3600
        return (0..<max(0, hours)).reversed().map { offset in
            formatter.string(from: Date(timeIntervalSince1970: thisHour - Double(offset) * 3600))
        }
    }

    /// The local hour key understood by widget extensions that predate absolute-hour keys.
    static func legacyHourKey(for absoluteHourKey: String, timeZone: TimeZone = .current) -> String? {
        guard let date = absoluteHourDate(for: absoluteHourKey) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.year, .month, .day, .hour], from: date)
        guard let year = components.year, let month = components.month,
              let day = components.day, let hour = components.hour else { return nil }
        return String(format: "%04d-%02d-%02dT%02d", year, month, day, hour)
    }

    /// Legacy widget payloads stored the local hour directly and did not carry a timezone.
    static func hourLabel(for key: String, timeZone: TimeZone = .current) -> String? {
        guard let separator = key.firstIndex(of: "T") else { return nil }
        let hour = key[key.index(after: separator)...]
        if hour.count == 2, let number = Int(hour), (0..<24).contains(number) {
            return "\(hour):00"
        }
        guard let date = absoluteHourDate(for: key) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.hour, .minute], from: date)
        guard let hour = components.hour, let minute = components.minute else { return nil }
        return String(format: "%02d:%02d", hour, minute)
    }

    private static func absoluteHourDate(for key: String) -> Date? {
        guard key.count == 14, key.hasSuffix("Z") else { return nil }
        return absoluteHourParser.date(from: key)
    }

    static func dayFormatter(calendar: Calendar = .current) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = dayFormat
        return formatter
    }

    static func hourFormatter(calendar: Calendar = .current) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = hourFormat
        return formatter
    }

    /// The last `days` calendar days, oldest first, ending with today.
    static func dayKeys(days: Int = 30, now: Date = Date(), calendar: Calendar = .current) -> [String] {
        let todayStart = calendar.startOfDay(for: now)
        let formatter = dayFormatter(calendar: calendar)
        return (0..<max(0, days)).reversed().compactMap { offset in
            calendar.date(byAdding: .day, value: -offset, to: todayStart).map { formatter.string(from: $0) }
        }
    }

    /// The last `hours` hours, oldest first, ending with the hour `now` falls in.
    static func hourKeys(hours: Int = 24, now: Date = Date(), calendar: Calendar = .current) -> [String] {
        let formatter = hourFormatter(calendar: calendar)
        guard let thisHour = calendar.date(
            from: calendar.dateComponents([.year, .month, .day, .hour], from: now)
        ) else { return [] }
        return (0..<max(0, hours)).reversed().compactMap { offset in
            calendar.date(byAdding: .hour, value: -offset, to: thisHour).map { formatter.string(from: $0) }
        }
    }
}
