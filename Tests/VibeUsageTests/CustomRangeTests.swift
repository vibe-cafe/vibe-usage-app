import AppKit
import SwiftUI
import Testing
@testable import VibeUsage

/// #327: whatever wrote the two dates, the range in effect stays between
/// 2023-01-01 and today, and the chart's days and the requests follow it.
/// The classic chart draws every range within those limits.
/// The fields themselves: `PanelInteractionTests`; skins: `SkinActionTests`.
@MainActor
struct CustomRangeTests {
    private static func day(_ year: Int, _ month: Int, _ day: Int) -> Date {
        Calendar(identifier: .gregorian).date(from: DateComponents(year: year, month: month, day: day))!
    }

    private static let earliest = day(2023, 1, 1)
    private static let today = day(2026, 12, 23)

    private func state(now: Date) -> AppState {
        let state = AppState(loadConfig: { nil })
        state.usageNow = { now }
        state.timeRange = .custom
        return state
    }

    @Test func datesOutsideTheLimitsMoveToTheNearestDay() {
        let state = state(now: Self.today.addingTimeInterval(15 * 3_600))
        let cases: [(from: Date, to: Date, effective: (from: Date, to: Date), days: Int)] = [
            // Inside: unchanged, and in order when reversed.
            (Self.day(2024, 2, 1), Self.day(2024, 2, 10), (Self.day(2024, 2, 1), Self.day(2024, 2, 10)), 10),
            (Self.day(2024, 2, 10), Self.day(2024, 2, 1), (Self.day(2024, 2, 1), Self.day(2024, 2, 10)), 10),
            (Self.earliest, Self.today, (Self.earliest, Self.today), 1_453),
            // 「2」 for the year; it was 739,000 days.
            (Self.day(2, 12, 17), Self.today, (Self.earliest, Self.today), 1_453),
            (Self.day(2, 1, 1), Self.day(1_999, 1, 1), (Self.earliest, Self.earliest), 1),
            // The future, alone, on both ends and reversed.
            (Self.day(2026, 12, 20), Self.day(9_999, 12, 17), (Self.day(2026, 12, 20), Self.today), 4),
            (Self.day(2027, 1, 1), Self.day(2028, 1, 1), (Self.today, Self.today), 1),
            (Self.day(9_999, 1, 1), Self.day(2, 1, 1), (Self.earliest, Self.today), 1_453),
        ]
        for item in cases {
            state.customRangeFrom = item.from
            state.customRangeTo = item.to
            #expect(state.normalizedCustomRange == item.effective, "\(item.from) – \(item.to)")
            #expect(state.visibleDayCount == item.days, "\(item.from) – \(item.to)")
            #expect(state.currentQueryRange == .custom(from: item.effective.from, to: item.effective.to))
        }
    }

    /// A Mac whose clock fell back must not trap on a reversed range.
    @Test func aClockBeforeTheFirstDayKeepsThatDay() {
        let state = state(now: Self.day(2001, 1, 1))
        #expect(state.normalizedCustomRange == (Self.earliest, Self.earliest))
        #expect(state.visibleDayCount == 1)
    }

    // MARK: - The classic daily chart

    /// The gaps alone filled the chart past about 205 days, and no bar was left.
    @Test(arguments: [365, 1_453]) func aLongRangeDrawsItsBars(days: Int) async throws {
        let state = state(now: Self.today)
        let dates = (0..<days).map { Calendar.current.date(byAdding: .day, value: -$0, to: Self.today)! }
        state.customRangeFrom = dates[days - 1]
        state.customRangeTo = Self.today
        // The same usage every day: bars across the whole chart.
        state.buckets = dates.map {
            UsageBucket(source: "codex", model: "gpt", project: "p", hostname: "mac", bucketStart: $0.formatted(.iso8601),
                        inputTokens: 10, outputTokens: 0, cacheCreation5mTokens: nil, cacheCreation1hTokens: nil,
                        cachedInputTokens: 0, reasoningOutputTokens: 0, totalTokens: 10, estimatedCost: 1)
        }
        let host = OffscreenHost(BarChartView().environment(state), size: CGSize(width: 488, height: 242))
        try await host.settle()
        try await host.settle()
        let pixels = try #require(NSBitmapImageRep(data: host.png(scale: 1)))
        // Halfway up the bars: 410 pt, right of the axis and its gap.
        let card = try #require(pixels.colorAt(x: 4, y: 120))
        let drawn = (64..<474).filter { pixels.colorAt(x: $0, y: 120) != card }.count
        #expect(drawn > 400)
    }

    @Test func onlyALongRangeChangesTheChart() {
        let counts = [7, 30, 90, 100, 101, 180, 365, 1_453]
        #expect(counts.map { BarChartView.barSpacing(count: $0) } == [2, 2, 2, 2, 0, 0, 0, 0])
        // 410 pt hold six labels; there were 13 for a year, over each other.
        #expect(counts.map { BarChartView.dayLabelInterval(count: $0) } == [1, 7, 14, 14, 30, 30, 61, 243])
    }
}
