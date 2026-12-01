import Foundation

enum Formatters {
    private static let iso8601WithFractionalSeconds = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let iso8601 = Date.ISO8601FormatStyle()

    /// Format large numbers with compact notation: 1234 → "1,234", 45200 → "45.2K",
    /// 4_710_200_000 → "4.7B"
    static func formatNumber(_ n: Int) -> String {
        // Switch unit where the one-decimal value would round up to 1000,
        // so 999_960_000 reads "1.0B" rather than "1000.0M".
        if n >= 999_950_000 {
            return String(format: "%.1fB", Double(n) / 1_000_000_000.0)
        }
        if n >= 999_950 {
            return String(format: "%.1fM", Double(n) / 1_000_000.0)
        }
        if n >= 10_000 {
            return String(format: "%.1fK", Double(n) / 1_000.0)
        }
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: n)) ?? "\(n)"
    }

    /// Format cost: $0.00, $12.34, or $0.0012 for very small values
    static func formatCost(_ cost: Double) -> String {
        if cost == 0 { return "$0.00" }
        if cost < 0.01 { return String(format: "$%.4f", cost) }
        return String(format: "$%.2f", cost)
    }

    /// The product's fixed display rate, also given to skins.
    static let cnyPerUsd: Double = 7

    /// Format an estimated USD cost as CNY using the product's fixed display rate.
    static func formatCnyCost(_ cost: Double) -> String {
        let cny = cost * cnyPerUsd
        if cny == 0 { return "￥0.00" }
        if cny < 0.01 { return String(format: "￥%.4f", cny) }
        return String(format: "￥%.2f", cny)
    }

    /// Format a token count with the compact Chinese unit convention.
    static func formatChineseTokens(_ tokens: Int) -> String {
        guard tokens >= 0 else { return "—" }
        guard tokens >= 1_000 else { return "\(tokens)" }

        let units: [(factor: Double, suffix: String)] = [
            (1, ""),
            (1_000, "千"),
            (10_000, "万"),
            (10_000_000, "千万"),
            (100_000_000, "亿"),
            (100_000_000_000, "千亿"),
            (1_000_000_000_000, "万亿"),
        ]
        let count = Double(tokens)
        var unitIndex = units.indices.last!
        while unitIndex > 0 && count < units[unitIndex].factor {
            unitIndex -= 1
        }

        while true {
            let unit = units[unitIndex]
            let coefficient = roundToThreeSignificantDigits(count / unit.factor)
            if unitIndex + 1 < units.count,
               coefficient * unit.factor >= units[unitIndex + 1].factor {
                unitIndex += 1
                continue
            }
            return "\(formatCoefficient(coefficient))\(unit.suffix)"
        }
    }

    private static func roundToThreeSignificantDigits(_ value: Double) -> Double {
        let scale = pow(10, 2 - floor(log10(abs(value))))
        let floatingPointGuard = Double.ulpOfOne * max(1, abs(value)) * 10
        return ((value + floatingPointGuard) * scale).rounded() / scale
    }

    /// The modern panel's Token figures in K, M and B: three significant
    /// digits without trailing zeros (1.04B, 421M, 93.1M, 210K), exact below
    /// one thousand.
    static func formatPanelTokens(_ tokens: Int) -> String {
        guard tokens >= 0 else { return "—" }
        guard tokens >= 1_000 else { return "\(tokens)" }
        let units: [(factor: Double, suffix: String)] = [(1_000, "K"), (1_000_000, "M"), (1_000_000_000, "B")]
        var index = units.lastIndex { Double(tokens) >= $0.factor } ?? 0
        while true {
            let value = roundToThreeSignificantDigits(Double(tokens) / units[index].factor)
            // 999,950 rounds to 1000K: write it 1M.
            if value >= 1_000, index + 1 < units.count {
                index += 1
                continue
            }
            return "\(formatCoefficient(value))\(units[index].suffix)"
        }
    }

    /// The modern panel uses only 万 and 亿, keeping exact counts below one 万.
    static func formatPanelChineseTokens(_ tokens: Int) -> String {
        guard tokens >= 0 else { return "—" }
        guard tokens >= 10_000 else { return "\(tokens)" }
        let wan = roundToThreeSignificantDigits(Double(tokens) / 10_000)
        if wan < 10_000 { return "\(formatCoefficient(wan))万" }
        let yi = roundToThreeSignificantDigits(Double(tokens) / 100_000_000)
        return "\(formatCoefficient(yi))亿"
    }

    private static func formatCoefficient(_ value: Double) -> String {
        var text = String(format: "%.3f", value)
        while text.last == "0" { text.removeLast() }
        if text.last == "." { text.removeLast() }
        return text
    }

    /// Format date for chart axis: "2/25"
    static func formatDateShort(_ dateString: String) -> String {
        let isoFormatter = ISO8601DateFormatter()
        // Try full ISO first, then just date
        if let date = isoFormatter.date(from: dateString) ?? dateFromDayKey(dateString) {
            let formatter = DateFormatter()
            formatter.dateFormat = "M/d"
            return formatter.string(from: date)
        }
        // Fallback: extract from yyyy-MM-dd
        let parts = dateString.split(separator: "-")
        if parts.count >= 3 {
            let month = Int(parts[1]) ?? 0
            let day = Int(parts[2]) ?? 0
            return "\(month)/\(day)"
        }
        return dateString
    }

    /// Format relative time: "刚刚", "3 分钟前", "1 小时前"
    static func formatRelativeTime(_ date: Date, relativeTo now: Date = Date()) -> String {
        let interval = now.timeIntervalSince(date)
        if interval < 60 { return "刚刚" }
        if interval < 3600 { return "\(Int(interval / 60)) 分钟前" }
        if interval < 86400 { return "\(Int(interval / 3600)) 小时前" }
        return "\(Int(interval / 86400)) 天前"
    }

    /// Format hour key for chart axis: "yyyy-MM-ddTHH" (UTC) → local "15:00"
    static func formatHourShort(_ hourKey: String) -> String {
        // hourKey is UTC like "2026-02-27T14"
        let utcFormatter = DateFormatter()
        utcFormatter.dateFormat = "yyyy-MM-dd'T'HH"
        utcFormatter.timeZone = TimeZone(identifier: "UTC")
        if let date = utcFormatter.date(from: hourKey) {
            let localFormatter = DateFormatter()
            localFormatter.dateFormat = "HH:mm"
            return localFormatter.string(from: date)
        }
        return hourKey
    }

    /// Format duration in seconds: 90 → "1m", 3661 → "1h 1m", 86400+ → "1d 2h"
    static func formatDuration(_ seconds: Int) -> String {
        if seconds <= 0 { return "0m" }
        let days = seconds / 86400
        let hours = (seconds % 86400) / 3600
        let minutes = (seconds % 3600) / 60

        if days > 0 {
            return hours > 0 ? "\(days)d \(hours)h" : "\(days)d"
        }
        if hours > 0 {
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        }
        return "\(max(minutes, 1))m"
    }

    /// Parse "yyyy-MM-dd" to Date
    static func dateFromDayKey(_ key: String) -> Date? {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: key)
    }

    /// Parse an absolute ISO-8601 timestamp emitted by the usage API.
    static func dateFromISO8601(_ value: String) -> Date? {
        (try? iso8601WithFractionalSeconds.parse(value))
            ?? (try? iso8601.parse(value))
    }

    /// Build the Gregorian calendar-day key in the viewer's timezone.
    static func localDayKey(_ value: String, timeZone: TimeZone = .current) -> String {
        guard let date = dateFromISO8601(value) else {
            return String(value.prefix(10))
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        guard let year = components.year,
              let month = components.month,
              let day = components.day
        else {
            return String(value.prefix(10))
        }
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    /// Format the gap between now and a future date: "12m", "2h 14m", "4d 18h", "已重置"
    static func formatTimeUntil(_ date: Date) -> String {
        let interval = Int(date.timeIntervalSinceNow)
        if interval <= 0 { return "已重置" }
        return formatDuration(interval)
    }
}
