import Foundation
import Testing
@testable import VibeUsage

/// #327: whatever wrote the two dates, the range in effect stays between
/// 2023-01-01 and today, and the chart's days and the requests follow it.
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
}
