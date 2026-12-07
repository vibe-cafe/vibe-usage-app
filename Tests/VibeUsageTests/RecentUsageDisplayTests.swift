import AppKit
import Foundation
import SwiftUI
import Testing
@testable import VibeUsage

/// What the new panel's 近期消耗 card draws from the usage rules' output:
/// the big number's pieces, the curve's points and labels, the hover
/// content, the filter chips and the activity curve. Fixed data, a fixed
/// clock and a fixed time zone.
struct RecentUsageDisplayTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Singapore")!
        return calendar
    }

    private func date(_ timestamp: String) -> Date {
        try! Date.ISO8601FormatStyle().parse(timestamp)
    }

    private func bucket(_ timestamp: String, cost: Double, tokens: Int = 1_000) -> UsageBucket {
        UsageBucket(source: "codex", model: "m", project: "p", hostname: "mac", bucketStart: timestamp,
                    inputTokens: tokens / 10, outputTokens: tokens / 10, cacheCreation5mTokens: nil,
                    cacheCreation1hTokens: nil, cachedInputTokens: tokens - 2 * (tokens / 10),
                    reasoningOutputTokens: 0, totalTokens: tokens, estimatedCost: cost)
    }

    // MARK: Big number

    @Test func bigNumberSplitsSignIntegerDecimalsAndUnits() {
        typealias Part = RecentUsageNumberPart
        #expect(RecentUsageNumber.parts("$41.20", dropsCentsFromHundred: true)
            == [Part(text: "$", role: .symbol), Part(text: "41", role: .integer), Part(text: "20", role: .fraction)])
        // From 100 up a cost is drawn without its cents, rounded (134d, 134i).
        #expect(RecentUsageNumber.parts("$268.60", dropsCentsFromHundred: true)
            == [Part(text: "$", role: .symbol), Part(text: "269", role: .integer)])
        #expect(RecentUsageNumber.parts("¥1880.20", dropsCentsFromHundred: true)
            == [Part(text: "¥", role: .symbol), Part(text: "1880", role: .integer)])
        // Nothing spent reads 「$0」 (134s); a few cents keep theirs.
        #expect(RecentUsageNumber.parts("$0.00", dropsCentsFromHundred: true)
            == [Part(text: "$", role: .symbol), Part(text: "0", role: .integer)])
        #expect(RecentUsageNumber.parts("$0.0012", dropsCentsFromHundred: true).last == Part(text: "0012", role: .fraction))
        #expect(RecentUsageNumber.parts("65.5M")
            == [Part(text: "65", role: .integer), Part(text: "5", role: .fraction), Part(text: "M", role: .unit)])
        #expect(RecentUsageNumber.parts("6550万") == [Part(text: "6550", role: .integer), Part(text: "万", role: .unit)])
        #expect(RecentUsageNumber.parts("1,234") == [Part(text: "1,234", role: .integer)])
        #expect(RecentUsageNumber.parts("3h 12m") == [Part(text: "3", role: .integer), Part(text: "h", role: .unit),
                                                     Part(text: "12", role: .integer), Part(text: "m", role: .unit)])
        #expect(RecentUsageNumber.parts("—") == [Part(text: "—", role: .integer)])
    }

    @Test func figuresFollowThePanelUnitsAndTheYuanSignAsDrawn() {
        var units = UsagePanelState()
        let total = UsageDisplaySnapshot(buckets: [bucket("2026-11-27T02:00:00Z", cost: 41.2037, tokens: 65_500_000)],
                                         dataRange: .days(7), now: date("2026-11-27T07:42:00Z"),
                                         calendar: calendar).total
        var figures = RecentUsageFigures(total: total, activity: nil, units: units)
        #expect(figures.text(.cost) == "$41.2")
        #expect(figures.exactText(.cost) == "$41.2037")
        #expect(figures.unitHint(.cost) == "点一下换成人民币")
        #expect(figures.text(.token) == "65.5M")
        #expect(figures.exactText(.token) == "65,500,000")
        #expect(figures.exactText(.cached) == "52,400,000")
        #expect(figures.unitHint(.cached) == nil)
        #expect(figures.text(.activeTime) == "—")
        #expect(figures.text(.workTime) == "—")

        units.toggleHeroUnit()
        figures = RecentUsageFigures(total: total, activity: ActivityTime(activeSeconds: 11_520, workSeconds: 16_128,
                                                                          parallel: 1.4), units: units)
        #expect(figures.text(.cost) == "¥288.4")
        #expect(figures.exactText(.cost) == "¥288.4259")
        #expect(figures.unitHint(.cost) == "点一下换成美元")
        #expect(figures.text(.activeTime) == "3.2h")
        #expect(figures.text(.workTime) == "4.5h")
        #expect(RecentUsageMetric.allCases.map(\.rawValue) == ["费用", "Token", "缓存", "活跃"])

        // A recorded period without any: the big number 「0.0h」 (#257), AI 工时 「0m」.
        let idle = RecentUsageFigures(total: total, activity: ActivityTime(activeSeconds: 0, workSeconds: 0, parallel: nil),
                                      units: units)
        #expect(idle.text(.activeTime) == "0.0h")
        #expect(idle.text(.workTime) == "0m")
    }

    // MARK: The four big numbers: one decimal (#257)

    @Test func bigNumbersAlwaysShowOneDecimal() {
        var units = UsagePanelState()
        let costs: [(Double, String)] = [
            (44.5, "$44.5"), (44.96, "$45.0"), (41.2037, "$41.2"), (1_027, "$1027.0"), (71_711.27, "$71711.3"),
            (0, "$0.0"), (0.03, "<$0.1"), (0.049, "<$0.1"), (0.05, "$0.1"), (0.37, "$0.4"), (99.96, "$100.0"),
        ]
        for (usd, text) in costs {
            #expect(RecentUsageNumber.bigCost(usd, units: units) == text, "\(usd)")
        }
        let tokens: [(Int, String)] = [
            (70_812_345, "70.8M"), (1_634_000_000, "1.6B"), (1_560_000_000, "1.6B"), (421_300_000, "421.3M"),
            (421_000_000, "421.0M"), (1_234, "1.2K"), (850, "0.9K"), (50, "0.1K"), (49, "<0.1K"), (1, "<0.1K"),
            (0, "0.0"), (999_949, "999.9K"), (999_950, "1.0M"), (999_960, "1.0M"), (999_949_999, "999.9M"),
            (999_950_000, "1.0B"), (12_345_678_901, "12.3B"),
        ]
        for (count, text) in tokens {
            #expect(RecentUsageNumber.bigTokens(count, units: units) == text, "\(count)")
        }
        let durations: [(Int, String)] = [
            (0, "0.0h"), (90, "<0.1h"), (179, "<0.1h"), (180, "0.1h"), (540, "0.2h"), (2_880, "0.8h"),
            (3_598, "1.0h"), (11_520, "3.2h"), (68_700, "19.1h"), (262_860, "73.0h"), (1_010_000, "280.6h"),
        ]
        for (seconds, text) in durations {
            #expect(RecentUsageNumber.bigDuration(seconds) == text, "\(seconds)")
        }

        // The other units: the yuan sign as drawn, 万 and 亿.
        units.toggleHeroUnit()
        #expect(RecentUsageNumber.bigCost(41.2037, units: units) == "¥288.4")
        #expect(RecentUsageNumber.bigCost(71_711.27, units: units) == "¥501978.9")
        #expect(RecentUsageNumber.bigCost(0.005, units: units) == "<¥0.1")
        units.hero = .token
        units.toggleHeroUnit()
        let chinese: [(Int, String)] = [
            (65_512_345, "6551.2万"), (8_500, "0.9万"), (499, "<0.1万"), (0, "0.0"),
            (99_994_999, "9999.5万"), (99_999_500, "1.0亿"), (1_634_000_000, "16.3亿"),
        ]
        for (count, text) in chinese {
            #expect(RecentUsageNumber.bigTokens(count, units: units) == text, "\(count)")
        }

        // The cache figure follows Token; a failed read is 「—」.
        let total = UsageDisplaySnapshot(buckets: [bucket("2026-11-27T02:00:00Z", cost: 1, tokens: 1_000)],
                                         dataRange: .days(7), now: date("2026-11-27T07:42:00Z"),
                                         calendar: calendar).total
        #expect(RecentUsageFigures(total: total, activity: nil, units: UsagePanelState()).text(.cached)
            == RecentUsageNumber.bigTokens(total.cached, units: UsagePanelState()))
        #expect(RecentUsageFigures(total: nil, activity: nil, units: UsagePanelState()).text(.cached) == "—")
    }

    @Test func bigCostRoundsHalfUpAfterAddingBucketsAndConvertingCurrency() {
        let cases: [(costs: [Double], cny: Bool, big: String, hover: String)] = [
            ([0.35], true, "¥2.5", "¥2.4500"),
            ([1.15], true, "¥8.1", "¥8.0500"),
            ([0.35, 0.35, 0.35], false, "$1.1", "$1.0500"),
            ([0.005, 0.045], false, "$0.1", "$0.0500"),
        ]
        for sample in cases {
            var units = UsagePanelState()
            if sample.cny { units.toggleHeroUnit() }
            let buckets = sample.costs.map { bucket("2026-11-27T02:00:00Z", cost: $0) }
            let snapshot = UsageDisplaySnapshot(buckets: buckets, dataRange: .days(7),
                                               now: date("2026-11-27T07:42:00Z"), calendar: calendar)
            let figures = RecentUsageFigures(total: snapshot.total, activity: nil, units: units)
            #expect(figures.text(.cost) == sample.big)
            #expect(figures.exactText(.cost) == sample.hover)
        }

        var units = UsagePanelState()
        #expect(RecentUsageNumber.bigCost(0.04999, units: units) == "<$0.1")
        #expect(RecentUsageNumber.bigCost(1.04999, units: units) == "$1.0")
        units.toggleHeroUnit()
        #expect(RecentUsageNumber.bigCost(2.44999 / Formatters.cnyPerUsd, units: units) == "¥2.4")
    }

    /// $1.45 in four buckets: added in binary, one order gives 1.4499999999999997
    /// and another 1.45. The card reads $1.5 in every order, in one slot or
    /// spread over four (#286).
    @Test func aMidpointTotalRoundsUpInEveryOrder() {
        let costs = [0.50, 0.42, 0.41, 0.12]
        #expect(costs.reduce(0, +) != costs.reversed().reduce(0, +))
        #expect(RecentUsageNumber.bigCost(0.50 + 0.42 + 0.41 + 0.12, units: UsagePanelState()) == "$1.5")
        #expect(RecentUsageNumber.bigCost(0.12 + 0.41 + 0.42 + 0.50, units: UsagePanelState()) == "$1.5")
        func permutations(_ items: [Double]) -> [[Double]] {
            guard items.count > 1 else { return [items] }
            return items.indices.flatMap { i in
                permutations(Array(items[..<i] + items[(i + 1)...])).map { [items[i]] + $0 }
            }
        }
        let orders = permutations(costs)
        #expect(orders.count == 24)
        for order in orders {
            // One day slot of the week, or four hourly slots of 24H.
            for spread in [false, true] {
                let buckets = order.enumerated().map { index, cost in
                    bucket("2026-11-27T0\(spread ? index + 1 : 2):00:00Z", cost: cost)
                }
                let snapshot = UsageDisplaySnapshot(buckets: buckets, dataRange: .days(spread ? 1 : 7),
                                                    now: date("2026-11-27T07:42:00Z"), calendar: calendar)
                // The sums themselves are exact: bigCost alone would round a binary
                // 1.4499999999999997 up as well, so the figure cannot tell.
                #expect(snapshot.total.cost == 1.45, "\(order)")
                let figures = RecentUsageFigures(total: snapshot.total, activity: nil, units: UsagePanelState())
                #expect(figures.text(.cost) == "$1.5", "\(order)")
                #expect(figures.exactText(.cost) == "$1.4500", "\(order)")
                let slots = snapshot.series.map(\.amount.cost).filter { $0 > 0 }
                #expect(spread ? slots == order : slots == [1.45], "\(order)")
            }
        }
    }

    /// Each figure dims for its own emptiness, whatever the curve draws (#286).
    @Test func eachFigureDimsForItsOwnEmptinessWhateverTheCurve() {
        let now = date("2026-11-27T07:42:00Z")
        let rangeStart = date("2026-11-20T16:00:00Z")
        func report(_ seconds: Int) -> ActivityReport {
            let series: [UsageActivity.Period] = seconds == 0 ? [] :
                [.init(periodStart: "2026-11-25T16:00:00.000Z", activeSeconds: seconds, workSeconds: seconds)]
            return ActivityReport(UsageActivity(activeSeconds: seconds, workSeconds: seconds, parallel: nil,
                                                series: series, firstBucketStart: "2026-01-01T00:00:00.000Z"),
                                  rangeStart: rangeStart, hourly: false, timeZone: calendar.timeZone)
        }
        func dimmed(_ snapshot: UsageDisplaySnapshot?, _ activity: ActivityReport?,
                    hero: RecentUsageMetric) -> [Bool] {
            var numbers = RecentUsageStripValues(hero: hero)
            numbers.usageEmpty = RecentUsageChart.usageEmpty(snapshot)
            numbers.activeEmpty = RecentUsageChart.activeEmpty(activity)
            return RecentUsageMetric.allCases.map { numbers.isMuted($0) }
        }
        let used = UsageDisplaySnapshot(buckets: [bucket("2026-11-26T02:00:00Z", cost: 3)], dataRange: .days(7),
                                        now: now, calendar: calendar)
        let idle = report(0)
        // Usage but no active time: only 0.0h dims, also with 活跃 as the curve (its plot says 暂无数据).
        #expect(RecentUsageChart.isEmpty(.activeTime, snapshot: used, activity: idle))
        for hero in RecentUsageMetric.allCases {
            #expect(dimmed(used, idle, hero: hero) == [false, false, false, true], "\(hero)")
        }
        // No usage and no active time: all four dim.
        let none = UsageDisplaySnapshot(buckets: [], dataRange: .days(7), now: now, calendar: calendar)
        #expect(dimmed(none, idle, hero: .cost) == [true, true, true, true])
        // A model filter leaves no usage but active time (not narrowed by model): the same three dim on every curve.
        let filtered = UsageDisplaySnapshot(buckets: [bucket("2026-11-26T02:00:00Z", cost: 3)], dataRange: .days(7),
                                            filters: UsagePanelFilters(models: ["Other"]), now: now, calendar: calendar)
        for hero in RecentUsageMetric.allCases {
            #expect(dimmed(filtered, report(1_800), hero: hero) == [true, true, true, false], "\(hero)")
        }
        // A read that brought nothing; active time not read yet is not empty.
        #expect(dimmed(nil, nil, hero: .activeTime) == [true, true, true, false])
    }

    @Test func bigNumberPartsKeepTheDecimalAndTheLessThanSign() {
        typealias Part = RecentUsageNumberPart
        #expect(RecentUsageNumber.parts("$1027.0")
            == [Part(text: "$", role: .symbol), Part(text: "1027", role: .integer), Part(text: "0", role: .fraction)])
        #expect(RecentUsageNumber.parts("<$0.1")
            == [Part(text: "<$", role: .symbol), Part(text: "0", role: .integer), Part(text: "1", role: .fraction)])
        #expect(RecentUsageNumber.parts("<0.1K")
            == [Part(text: "<", role: .symbol), Part(text: "0", role: .integer), Part(text: "1", role: .fraction),
                Part(text: "K", role: .unit)])
        #expect(RecentUsageNumber.parts("6551.2万")
            == [Part(text: "6551", role: .integer), Part(text: "2", role: .fraction), Part(text: "万", role: .unit)])
        #expect(RecentUsageNumber.parts("0.0") == [Part(text: "0", role: .integer), Part(text: "0", role: .fraction)])
    }

    /// The four share one size: 30 pt while the longest fits its column,
    /// otherwise all four step down together (never below 20 pt).
    @Test @MainActor func theStripShrinksAllFourWhenTheLongestDoesNotFit() {
        func size(_ cost: String, _ token: String, _ cached: String, _ active: String) -> CGFloat {
            RecentUsageStrip.size(RecentUsageStripValues(cost: cost, token: token, cached: cached, active: active,
                                                         hero: .cost))
        }
        #expect(size("$44.5", "70.8M", "67.5M", "3.7h") == 30)
        #expect(size("<$0.1", "<0.1K", "999.9K", "<0.1h") == 30)
        #expect(size("$1027.0", "1.6B", "1.6B", "73.0h") == 27)
        #expect(size("$71711.3", "65.5M", "62.2M", "—") == 23)
        #expect(size("¥501978.9", "16.3亿", "15.6亿", "73.0h") == 20)
        for text in ["$1027.0", "$71711.3", "¥501978.9", "6551.2万"] {
            let parts = RecentUsageNumber.parts(text)
            let fitted = size(text, "1.0K", "1.0K", "1.0h")
            #expect(RecentUsageStripNumber.width(parts, size: fitted) <= RecentUsageStrip.columnWidth, "\(text)")
        }
    }

    /// The estimate must not fall short of the drawn figure, or the longest
    /// one reaches the column's divider: tracking leaves the last glyph of a
    /// run alone, which the estimate used to subtract (about 2 pt short at 27 pt).
    @Test @MainActor func theWidthEstimateCoversTheDrawnFigure() throws {
        _ = NSApplication.shared
        AppFonts.register(from: try #require(PanelTestResources.bundle))
        for theme in [ModernTheme.dark, .light] {
            for (text, size) in [("$71711.3", 23.0), ("$1027.0", 27.0), ("$44.5", 30.0), ("70.8M", 30.0),
                                 ("73.0h", 30.0), ("6551.2万", 30.0), ("<0.1K", 30.0)] as [(String, CGFloat)] {
                let parts = RecentUsageNumber.parts(text)
                let host = NSHostingView(rootView: RecentUsageStripNumber(parts: parts, size: size)
                    .environment(\.modernTheme, theme))
                let drawn = host.fittingSize.width
                let estimate = RecentUsageStripNumber.width(parts, size: size)
                #expect(drawn <= estimate + 0.5, "\(text) \(theme): drawn \(drawn), estimate \(estimate)")
                // The drawn width leaves out the first glyph's side bearing
                // (pulled into the column edge) and is whole points; units
                // come out a little wide. Within 5 pt it costs a size at most.
                #expect(estimate - drawn <= 5, "\(text) \(theme): drawn \(drawn), estimate \(estimate)")
            }
        }
    }

    @Test(arguments: RecentUsageMetric.allCases)
    @MainActor func figureHoverCoversOrClearsTheMovingPeakLabel(metric: RecentUsageMetric) {
        let width = 4 * RecentUsageStrip.columnStep
        func hover(_ pillWidth: CGFloat, _ label: CGRect = .null) -> CGRect {
            RecentUsageStripHover.frame(for: metric, size: CGSize(width: pillWidth, height: 27), peakLabel: label)
        }
        if metric == .activeTime {
            #expect(hover(100).minX == 3 * RecentUsageStrip.columnStep - 44)
            #expect(hover(150).maxX == width)
        }

        for x in stride(from: 0.0, through: 1, by: 0.025) {
            for labelWidth: CGFloat in [20, 48, 90] {
                let label = RecentUsagePlotLayout.peakLabelFrame(peakX: x, width: width, labelWidth: labelWidth)
                let padded = label.insetBy(dx: -4, dy: -4)
                let inside = padded.intersection(CGRect(x: 0, y: padded.minY, width: width, height: padded.height))
                for pillWidth: CGFloat in [75, 100, 136, 175, 300] {
                    let frame = hover(pillWidth, label)
                    #expect(frame.minX >= 0 && frame.maxX <= width)
                    #expect(frame.intersection(padded).isEmpty || frame.contains(inside))
                }
            }
        }
    }

    @Test func tokensUseThreeSignificantDigitsAndDurationHoverPreservesMinutes() {
        // The design's figures (134a–134l); the classic formatter is untouched.
        let expected: [(Int, String)] = [
            (1_040_000_000, "1.04B"), (421_000_000, "421M"), (93_100_000, "93.1M"), (210_000, "210K"),
            (65_500_000, "65.5M"), (12_000_000, "12M"), (999_950, "1M"), (999_449_999, "999M"),
            (1_234, "1.23K"), (950, "950"), (0, "0"), (999_949_999, "1B"),
        ]
        for (tokens, text) in expected {
            #expect(Formatters.formatPanelTokens(tokens) == text, "\(tokens)")
        }
        #expect(Formatters.formatNumber(421_000_000) == "421.0M")
        var units = UsagePanelState()
        #expect(units.formatTokens(421_000_000) == "421M")
        units.hero = .token
        units.toggleHeroUnit()
        #expect(units.formatTokens(65_500_000) == "6550万")

        let durations: [(Int, String)] = [(0, "0m"), (30, "30s"), (2_880, "48m"), (11_520, "3h 12m"),
                                          (68_700, "19h 05m"), (169_200, "47h")]
        for (seconds, text) in durations {
            #expect(RecentUsageNumber.exactDuration(seconds) == text, "\(seconds)")
        }
        #expect(RecentUsageNumber.duration(68_700) == "19.1h")
        #expect(ActivityTime.duration(68_700) == "19h 5m")
        let report = ActivityReport(UsageActivity(activeSeconds: 11_520, workSeconds: 16_080, parallel: 1.4,
                                                  series: [], firstBucketStart: "2026-01-01T00:00:00Z"),
                                    rangeStart: date("2026-11-27T00:00:00Z"), hourly: true)
        // The new panel's hover leaves AI 工时 to its row; the classic one keeps it.
        #expect(report.panelHelp == "平均并行 1.4 个 AI")
        #expect(report.summaryHelp == "AI 工时 4h 28m · 平均并行 1.4 个 AI")
    }

    // MARK: Activity requests and the style

    @Test @MainActor
    func skinOnClassicReadsASingleCustomDayByHour() async throws {
        let suite = TestPreferences.makeDomain("SkinActivityGranularity")
        defer { TestPreferences.remove(suite) }
        var hourlyReads: [Bool] = []
        let state = modernState(suite) { _, _, hourly in
            hourlyReads.append(hourly)
            return recordedMinutes(9)
        }
        state.interfaceStyle.select(.classic)
        state.timeRange = .custom
        state.customRangeFrom = state.customRangeTo
        await state.fetchUsageData()
        try await waitForDashboard { state.activity != nil }
        #expect(hourlyReads == [false])

        state.selectSkin("fixture")
        #expect(state.interfaceStyle.current == .classic && state.timeRange == .custom)
        #expect(state.activity == nil)
        state.selectUsagePeriod(.custom)
        try await waitForDashboard { state.activity != nil }
        #expect(hourlyReads == [false, true])
        #expect(state.activity?.isHourly == true)
    }

    @Test @MainActor
    func skinOnClassicIgnoresProjectsAndRestoresThemOnTheNextClassicOpen() async throws {
        let suite = TestPreferences.makeDomain("SkinActivityProjects")
        defer { TestPreferences.remove(suite) }
        var asked: [FilterState] = []
        var usageReads = 0
        let state = modernState(suite, activity: { _, filters, _ in
            asked.append(filters)
            return recordedMinutes(9)
        }, usageReads: { usageReads += 1 })
        state.interfaceStyle.select(.classic)
        let manual = FilterState(sources: ["codex"], projects: ["A"], hostnames: ["mac"])
        state.filters = manual
        state.selectSkin("fixture")
        await state.fetchUsageData()
        try await waitForDashboard { state.activity != nil }
        let effective = FilterState(sources: ["codex"], hostnames: ["mac"])
        #expect(asked == [effective] && state.filters == manual)

        state.selectSkin(nil)
        #expect(state.activity == nil)
        await state.panelWillOpen().value
        try await waitForDashboard { state.activity != nil }
        #expect(asked == [effective, manual] && usageReads == 1)
    }

    @MainActor
    private func modernState(_ suite: String, activity: @escaping (UsageQueryRange, FilterState, Bool) async throws -> UsageActivity,
                             usageReads: @escaping () -> Void = {}) -> AppState {
        let config = VibeUsageConfig(apiKey: "fixture", apiUrl: "https://example.test")
        return AppState(
            initialConfig: config, loadConfig: { config },
            usageFetcher: { _, _, _ in
                usageReads()
                return UsageResponse(buckets: [], hasAnyData: true, names: nil)
            },
            activityFetcher: { _, _, range, filters, hourly in try await activity(range, filters, hourly) },
            quotaDefaults: UserDefaults(suiteName: suite)!,
            interfaceStyle: InterfaceStylePreference(domain: suite, rollout: .externalTest)
        )
    }

    private func recordedMinutes(_ minutes: Int) -> UsageActivity {
        UsageActivity(activeSeconds: minutes * 60, workSeconds: minutes * 60, parallel: 1, series: [],
                      firstBucketStart: "2020-01-01T00:00:00Z")
    }

    @MainActor private func activeNumber(_ state: AppState) -> String {
        RecentUsageFigures(total: nil, activity: state.activity?.summary, units: state.modernPanel.usage).text(.activeTime)
    }

    @Test @MainActor
    func subscriptionActivityRestoresManualToolsAndReadsOnlyChangedConditions() async throws {
        let suite = TestPreferences.makeDomain("SubscriptionActivity")
        defer { TestPreferences.remove(suite) }
        var queries: [[URLQueryItem]] = []
        var usageReads = 0
        let state = modernState(suite, activity: { _, filters, _ in
            queries.append(filters.activityQueryItems)
            return recordedMinutes(filters.sources == ["codex"] ? 17 : 9)
        }, usageReads: { usageReads += 1 })
        state.filters = FilterState(sources: ["claude-code"], projects: ["classic"], hostnames: ["mac"])
        func query(_ source: String) -> [URLQueryItem] {
            [URLQueryItem(name: "source", value: source), URLQueryItem(name: "hostname", value: "mac")]
        }
        await state.fetchUsageData()
        try await waitForDashboard { activeNumber(state) == "0.2h" }
        #expect(queries == [query("claude-code")])

        state.modernPanel.selectedSubscription = .codex
        #expect(state.activity == nil)
        try await waitForDashboard { activeNumber(state) == "0.3h" }
        state.modernPanel.selectedSubscription = .codex
        state.filters.models = ["other"]
        state.filters.sources = []
        state.filters.sources = ["claude-code"]
        #expect(activeNumber(state) == "0.3h")
        await Task.yield()
        #expect(queries == [query("claude-code"), query("codex")])

        state.modernPanel.selectedSubscription = nil
        #expect(activeNumber(state) == "0.2h")
        state.modernPanel.selectedSubscription = .claudeCode
        await state.panelWillOpen().value
        #expect(activeNumber(state) == "0.2h")
        #expect(queries == [query("claude-code"), query("codex")] + Array(repeating: query("claude-code"), count: 4))
        #expect(usageReads == 5)
    }

    @Test @MainActor
    func subscriptionActivityUsesEffectiveToolsAcrossPeriodsReopensAndSingleSubscription() async throws {
        let suite = TestPreferences.makeDomain("SubscriptionActivity")
        defer { TestPreferences.remove(suite) }
        var sources: [Set<String>] = []
        var usageReads = 0
        let state = modernState(suite, activity: { _, filters, _ in
            sources.append(filters.sources)
            return recordedMinutes(filters.sources.isEmpty ? 42 : 17)
        }, usageReads: { usageReads += 1 })
        state.modernPanel.selectedSubscription = .codex
        await state.fetchUsageData()
        try await waitForDashboard { activeNumber(state) == "0.3h" }
        state.timeRange = .sevenDays
        await state.fetchUsageData()
        try await waitForDashboard { state.activity != nil && sources.count == 2 }
        await state.panelWillOpen().value
        try await waitForDashboard { activeNumber(state) == "0.7h" }
        state.modernPanel.selectedSubscription = .codex
        try await waitForDashboard { activeNumber(state) == "0.3h" }
        await state.setQuotaProductSelected(.claudeCode, selected: false)
        try await waitForDashboard { activeNumber(state) == "0.7h" }
        #expect(sources == [["codex"], ["codex"], [], [], [], [], []])
        #expect(usageReads == 5)
    }

    @Test @MainActor
    func subscriptionActivityIgnoresLateDetailAfterReturningToOverview() async throws {
        let suite = TestPreferences.makeDomain("SubscriptionActivity")
        defer { TestPreferences.remove(suite) }
        var detail: CheckedContinuation<Void, Never>?
        var returned = false
        let state = modernState(suite, activity: { _, filters, _ in
            if filters.sources == ["codex"] {
                await withCheckedContinuation { detail = $0 }
                returned = true
                return recordedMinutes(17)
            }
            return recordedMinutes(42)
        })
        await state.fetchUsageData()
        try await waitForDashboard { activeNumber(state) == "0.7h" }
        state.modernPanel.selectedSubscription = .codex
        try await waitForDashboard { detail != nil }
        state.modernPanel.selectedSubscription = nil
        try await waitForDashboard { activeNumber(state) == "0.7h" }
        detail?.resume()
        try await waitForDashboard { returned }
        await Task.yield()
        #expect(activeNumber(state) == "0.7h")
    }

    @Test @MainActor
    func subscriptionActivityInClassicReadsOnlyManualConditions() async throws {
        let suite = TestPreferences.makeDomain("SubscriptionActivity")
        defer { TestPreferences.remove(suite) }
        var requests: [FilterState] = []
        let state = modernState(suite, activity: { _, filters, _ in
            requests.append(filters)
            return recordedMinutes(9)
        })
        state.interfaceStyle.select(.classic)
        let manual = FilterState(sources: ["claude-code"], projects: ["classic"], hostnames: ["mac"])
        state.filters = manual
        await state.fetchUsageData()
        try await waitForDashboard { activeNumber(state) == "0.2h" }
        state.selectQuotaTab(.codex)
        state.modernPanel.selectedSubscription = .codex
        await state.panelWillOpen().value
        #expect(requests == [manual])
        state.filters.sources = ["cursor"]
        try await waitForDashboard { requests.count == 2 }
        #expect(requests.last == FilterState(sources: ["cursor"], projects: ["classic"], hostnames: ["mac"]))
    }

    @Test @MainActor
    func switchingToClassicWithoutReadingAgainSumsTheSingleDaysHours() async throws {
        let suite = TestPreferences.makeDomain("RecentUsageDisplayTests")
        defer { TestPreferences.remove(suite) }
        let day = Calendar.current.startOfDay(for: Date().addingTimeInterval(-9 * 86_400))
        var reads = 0
        let state = modernState(suite, activity: { _, _, hourly in
            reads += 1
            #expect(hourly)
            return UsageActivity(
                activeSeconds: 4_200, workSeconds: 5_880, parallel: 1.4,
                series: [.init(periodStart: day.addingTimeInterval(9 * 3_600).formatted(.iso8601),
                               activeSeconds: 1_200, workSeconds: 1_800),
                         .init(periodStart: day.addingTimeInterval(15 * 3_600).formatted(.iso8601),
                               activeSeconds: 3_000, workSeconds: 4_080)],
                firstBucketStart: day.addingTimeInterval(-30 * 86_400).formatted(.iso8601)
            )
        })
        state.customRangeFrom = day
        state.customRangeTo = day
        state.timeRange = .custom
        await state.fetchUsageData()
        try await waitForDashboard { state.activity != nil }

        // The classic chart asks by day; the style switch alone reads nothing.
        state.interfaceStyle.select(.classic)
        let key = Formatters.localDayKey(day.formatted(.iso8601))
        #expect(state.activity?.time(in: key) == ActivityTime(activeSeconds: 4_200, workSeconds: 5_880, parallel: 1.4))
        let before = Formatters.localDayKey(day.addingTimeInterval(-40 * 86_400).formatted(.iso8601))
        #expect(state.activity?.time(in: before) == nil)
        await Task.yield()
        #expect(reads == 1)
    }

    @Test @MainActor
    func theNewPanelLeavesTheClassicProjectOutOfItsActivityRequest() async throws {
        let suite = TestPreferences.makeDomain("RecentUsageDisplayTests")
        defer { TestPreferences.remove(suite) }
        var asked: [FilterState] = []
        let state = modernState(suite, activity: { _, filters, _ in
            asked.append(filters)
            throw URLError(.notConnectedToInternet)
        })
        state.filters = FilterState(sources: ["codex"], projects: ["A"])
        await state.fetchUsageData()
        try await waitForDashboard { asked.count == 1 }
        #expect(asked.last == FilterState(sources: ["codex"]))
        #expect(state.filters.projects == ["A"])  // the classic selection stays
        // A project change does not change the new panel's request.
        state.filters.projects = ["B"]
        await Task.yield()
        #expect(asked.count == 1)

        state.interfaceStyle.select(.classic)
        await state.fetchUsageData()
        try await waitForDashboard { asked.count == 2 }
        #expect(asked.last == FilterState(sources: ["codex"], projects: ["B"]))
    }

    @Test @MainActor
    func eachStyleStartsOnItsDefaultPeriodAndAChangedPeriodIsReadAgain() async throws {
        let suite = TestPreferences.makeDomain("RecentUsageDisplayTests")
        defer { TestPreferences.remove(suite) }
        var reads = 0
        let state = modernState(suite, activity: { _, _, _ in throw URLError(.notConnectedToInternet) },
                                usageReads: { reads += 1 })
        #expect(state.timeRange == .oneDay)
        state.applyDefaultTimeRange()  // what initialize() does before the launch fetch
        #expect(state.timeRange == .oneDay)
        state.timeRange = .today
        state.selectInterfaceStyle(.classic)
        #expect(state.timeRange == .oneDay)
        try await waitForDashboard { reads == 1 }
        state.selectInterfaceStyle(.modern)
        await Task.yield()
        #expect(reads == 1)
        state.timeRange = .sevenDays
        state.selectInterfaceStyle(.classic)
        #expect(state.timeRange == .oneDay)
        try await waitForDashboard { reads == 2 }
        await Task.yield()
        #expect(reads == 2)
    }

    @Test @MainActor
    func aStyleSwitchThatKeepsThePeriodReadsOnlyActiveTimeWhenTheProjectsDiffer() async throws {
        let suite = TestPreferences.makeDomain("RecentUsageDisplayTests")
        defer { TestPreferences.remove(suite) }
        var asked: [FilterState] = []
        var usageReads = 0
        let state = modernState(suite, activity: { _, filters, _ in
            asked.append(filters)
            return UsageActivity(activeSeconds: 60, workSeconds: 60, parallel: 1, series: [],
                                 firstBucketStart: "2026-01-01T00:00:00Z")
        }, usageReads: { usageReads += 1 })
        // Classic, 24H and project A, read.
        state.interfaceStyle.select(.classic)
        state.timeRange = .oneDay
        state.filters = FilterState(projects: ["A"])
        await state.fetchUsageData()
        try await waitForDashboard { state.activity != nil }
        #expect(usageReads == 1 && asked == [FilterState(projects: ["A"])])

        // The new panel also opens on 24H but counts every project: the old
        // active time goes, and only it is read again. Nobody calls fetchUsageData().
        state.selectInterfaceStyle(.modern)
        #expect(state.timeRange == .oneDay)
        #expect(state.activity == nil)
        try await waitForDashboard { asked.count == 2 && state.activity != nil }
        #expect(asked.last == FilterState())
        #expect(usageReads == 1)

        // Same period and the same conditions both ways: nothing is read.
        state.filters = FilterState()
        state.interfaceStyle.select(.classic)
        state.timeRange = .oneDay
        state.selectInterfaceStyle(.modern)
        await Task.yield()
        #expect(asked.count == 2 && usageReads == 1)
    }

    @Test @MainActor
    func aModelUsedOnlyInTheAfternoonDoesNotCutTheMorningsActiveTime() async throws {
        let morning = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: Date())!
        let afternoon = Calendar.current.date(bySettingHour: 15, minute: 0, second: 0, of: Date())!
        let now = Calendar.current.date(bySettingHour: 16, minute: 30, second: 0, of: Date())!
        func row(_ start: Date, model: String) -> UsageBucket {
            UsageBucket(source: "codex", model: model, project: "p", hostname: "mac", bucketStart: start.formatted(.iso8601),
                        inputTokens: 10, outputTokens: 0, cacheCreation5mTokens: nil, cacheCreation1hTokens: nil,
                        cachedInputTokens: 0, reasoningOutputTokens: 0, totalTokens: 10, estimatedCost: 1)
        }
        let config = VibeUsageConfig(apiKey: "fixture", apiUrl: "https://example.test")
        let state = AppState(
            initialConfig: config, loadConfig: { config },
            usageFetcher: { _, _, _ in
                UsageResponse(buckets: [row(morning, model: "A"), row(afternoon, model: "B")],
                              hasAnyData: true, names: nil)
            },
            activityFetcher: { _, _, _, _, _ in throw URLError(.notConnectedToInternet) }
        )
        state.timeRange = .today
        await state.fetchUsageData()
        let onlyB = UsagePanelFilters(models: ["B"])
        // Cost and Tokens of B start at 15:00 …
        #expect(state.usageDisplaySnapshot(filters: onlyB, now: now)?.grid.slots.first?.start == afternoon)
        // … but active time, which no model filter narrows, starts in the morning.
        let grid = try #require(state.activityPlotGrid(filters: onlyB, now: now))
        #expect(grid.slots.first?.start == morning)
        #expect(grid.slots.count == 8)
        // A tool filter does narrow it.
        #expect(state.activityPlotGrid(filters: UsagePanelFilters(sources: ["codex"], models: ["B"]), now: now)?
            .slots.first?.start == morning)
        let other = try #require(state.activityPlotGrid(filters: UsagePanelFilters(sources: ["cursor"]), now: now))
        #expect(other.slots.first?.start == Calendar.current.startOfDay(for: now))
    }

    @Test @MainActor
    func relinkingDropsThePreviousAccountsFiguresBeforeTheNewOnesArrive() async throws {
        let day = Calendar.current.startOfDay(for: Date()).formatted(.iso8601)
        func response(cost: Double) -> UsageResponse {
            UsageResponse(buckets: [UsageBucket(source: "codex", model: "m", project: "p", hostname: "mac", bucketStart: day,
                                                inputTokens: 10, outputTokens: 0, cacheCreation5mTokens: nil,
                                                cacheCreation1hTokens: nil, cachedInputTokens: 0,
                                                reasoningOutputTokens: 0, totalTokens: 10, estimatedCost: cost)],
                          hasAnyData: true, names: nil)
        }
        var current = VibeUsageConfig(apiKey: "A", apiUrl: "https://example.test")
        var waitingForB: CheckedContinuation<Void, Never>?
        let state = AppState(
            initialConfig: current, loadConfig: { current },
            usageFetcher: { _, key, _ in
                if key == "B" { await withCheckedContinuation { waitingForB = $0 } }
                return response(cost: key == "A" ? 5 : 9)
            },
            activityFetcher: { _, _, _, _, _ in throw URLError(.notConnectedToInternet) }
        )
        state.timeRange = .sevenDays
        let keeper = UsageFiguresKeeper()
        func shown() -> (cost: Double?, faded: Bool, loading: Bool) {
            switch keeper.figures(state, filters: .init()) {
            case .figures(let snapshot, let faded): (snapshot.total.cost, faded, false)
            case .loading: (nil, false, true)
            case .unavailable: (nil, false, false)
            }
        }
        await state.fetchUsageData()
        #expect(shown().cost == 5)

        // Relinked to B; B's answer comes later. A's figures are gone at once.
        current = VibeUsageConfig(apiKey: "B", apiUrl: "https://example.test")
        let read = Task { await state.fetchUsageData() }
        try await waitForDashboard { waitingForB != nil }
        let meanwhile = shown()
        #expect(meanwhile.loading && meanwhile.cost == nil)
        waitingForB?.resume()
        await read.value
        let after = shown()
        #expect(after.cost == 9 && !after.faded)

        // A new period before its read has even started (it follows in a
        // task): the previous figures fade, no 「—」 flash.
        state.timeRange = .thirtyDays
        let pending = shown()
        #expect(pending.cost == 9 && pending.faded)

        // A read that brought nothing reads 「—」, not zero.
        let unread = RecentUsageFigures(total: nil, activity: nil, units: UsagePanelState())
        #expect(unread.text(.cost) == "—" && unread.text(.token) == "—" && unread.exactText(.cost) == nil)
    }

    @Test @MainActor
    func openingThePanelClosesTheFilterMenu() {
        let state = ModernPanelState()
        state.filterMenu.open(.tool)
        #expect(state.filterMenu.isOpen)
        state.panelDidOpen()
        #expect(!state.filterMenu.isOpen && state.filterMenu.submenu == nil)
    }

    // MARK: Activity granularity

    @Test @MainActor
    func aSingleCustomDayAsksActivityByTheHourOnlyInTheNewPanel() async throws {
        let suite = TestPreferences.makeDomain("RecentUsageDisplayTests")
        defer { TestPreferences.remove(suite) }
        var asked: [Bool] = []
        let config = VibeUsageConfig(apiKey: "fixture", apiUrl: "https://example.test")
        let state = AppState(
            initialConfig: config, loadConfig: { config },
            usageFetcher: { _, _, _ in UsageResponse(buckets: [], hasAnyData: true, names: nil) },
            activityFetcher: { _, _, _, _, hourly in
                asked.append(hourly)
                throw URLError(.notConnectedToInternet)
            },
            interfaceStyle: InterfaceStylePreference(domain: suite, rollout: .externalTest)
        )
        #expect(state.interfaceStyle.current == .modern)
        let day = Calendar.current.startOfDay(for: Date().addingTimeInterval(-9 * 86_400))
        // Each read waits for its activity request (a new read cancels the previous one).
        func read() async throws {
            let before = asked.count
            await state.fetchUsageData()
            try await waitForDashboard { asked.count == before + 1 }
        }
        state.customRangeFrom = day
        state.customRangeTo = day
        state.timeRange = .custom
        try await read()
        state.customRangeTo = Calendar.current.date(byAdding: .day, value: 1, to: day)!
        try await read()
        state.timeRange = .today
        try await read()
        state.interfaceStyle.select(.classic)
        state.customRangeTo = day
        state.timeRange = .custom
        try await read()
        #expect(asked == [true, false, true, false])
    }

    // MARK: Curve

    @Test(arguments: [0.0, 12.0])
    func endDotIsCenteredOnTheFinalCurveSample(lastCost: Double) throws {
        let now = date("2026-11-27T07:42:00Z")
        let buckets = [bucket("2026-11-25T16:00:00Z", cost: 75),
                       bucket("2026-11-26T16:00:00Z", cost: lastCost)]
        let snapshot = UsageDisplaySnapshot(buckets: buckets, dataRange: .days(30), now: now, calendar: calendar)
        let chart = RecentUsageChart(snapshot: snapshot, metric: .cost, activity: [], units: UsagePanelState(),
                                     rolling: false, now: now, calendar: calendar)
        let last = try #require(chart.curve.last)
        #expect(last.value == lastCost)
        let y = RecentUsagePlotLayout.y(last.value, peak: chart.peak, height: RecentUsagePlotLayout.curveHeight)
        let endpoint = CGPoint(x: last.x * 304, y: y)
        let dot = RecentUsagePlotLayout.endDot(at: endpoint)
        #expect(CGPoint(x: dot.midX, y: dot.midY) == endpoint)
    }

    @Test func todayRunsFromTheFirstUsageHourToNowWithRoundTicks() throws {
        let now = date("2026-11-27T07:42:00Z")  // 15:42 in Singapore
        let costs = [3.2, 6.6, 6.1, 0.4, 7.6, 9.4, 7.9]
        let buckets = costs.enumerated().map { index, cost in
            bucket(date("2026-11-27T01:00:00Z").addingTimeInterval(Double(index) * 3_600).formatted(.iso8601), cost: cost)
        }
        let snapshot = UsageDisplaySnapshot(buckets: buckets, dataRange: .from(calendar.startOfDay(for: now)),
                                            now: now, calendar: calendar)
        let chart = RecentUsageChart(snapshot: snapshot, metric: .cost, activity: [], units: UsagePanelState(),
                                     rolling: false, now: now, calendar: calendar)
        #expect(chart.startLabel == "9:00")
        #expect(chart.endLabel == "现在")
        #expect(chart.ticks.map(\.label) == ["11:00", "13:00"])
        let span = 6.7 * 3_600
        #expect(abs(try #require(chart.ticks.first).x - 2 * 3_600 / span) < 0.001)
        #expect(chart.peak == 9.4 && chart.peakLabel == "$9.4")
        // A fixed start grows from zero at the left edge; the last slot sits
        // at the right edge, where the dot is.
        #expect(chart.curve.first == RecentUsageChart.Point(x: 0, value: 0))
        #expect(chart.curve.count == costs.count + 1)
        #expect(chart.hoverPoints.last?.x == 1)
        #expect(abs(chart.hoverPoints[0].x - 0.5 * 3_600 / span) < 0.001)
        #expect(chart.tooltips[2] == .line(period: "11:00–12:00", value: "$6.10"))
        #expect(chart.tooltips.last == .line(period: "15:00–15:42", value: "$7.90"))
    }

    /// The peak's label has the top band to itself: the dearest hour at the
    /// far left (today's first hour) sits below the label,
    /// and nothing the curve draws — its stroke, the end dot, the hover
    /// marker — reaches up into the band.
    @Test func aPeakAtTheLeftEdgeStaysUnderThePeakLabel() throws {
        typealias Layout = RecentUsagePlotLayout
        let now = date("2026-11-27T07:42:00Z")  // 15:42 in Singapore
        let costs = [134, 41, 8.2, 0, 0, 0, 0, 0, 3.6, 18, 36, 29, 12, 44, 57, 39]  // from 0:00
        let buckets = costs.enumerated().filter { $0.element > 0 }.map { index, cost in
            bucket(date("2026-11-26T16:00:00Z").addingTimeInterval(Double(index) * 3_600).formatted(.iso8601), cost: cost)
        }
        let snapshot = UsageDisplaySnapshot(buckets: buckets, dataRange: .from(calendar.startOfDay(for: now)),
                                            now: now, calendar: calendar)
        let chart = RecentUsageChart(snapshot: snapshot, metric: .cost, activity: [], units: UsagePanelState(),
                                     rolling: false, now: now, calendar: calendar)
        let first = try #require(chart.hoverPoints.first)
        #expect(first.value == chart.peak && first.x < 0.05)
        #expect(chart.peakX == first.x)
        #expect(chart.peakLabel == "$134")

        // The curve's area keeps its height; only the scale under the band changed.
        let height = Layout.curveHeight
        #expect(height == ModernTheme.cardBodyHeight - Layout.spacing - Layout.axisHeight)
        #expect(Layout.y(chart.peak, peak: chart.peak, height: height) == Layout.peakY)
        #expect(Layout.y(0, peak: chart.peak, height: height) == height - 1.5)
        #expect(Layout.y(0, peak: 0, height: height) == height - 1.5)
        for point in chart.curve + chart.hoverPoints {
            let y = Layout.y(point.value, peak: chart.peak, height: height)
            #expect(y >= Layout.peakY && y <= height - 1.5)
        }
        // The highest marks, centered on the peak: half the 1.5 pt stroke,
        // the 6 pt end dot, the 8 pt hover marker. None crosses the label's band.
        for reach in [0.75, 3, Layout.markerRadius] {
            #expect(Layout.peakY - reach >= Layout.labelBottom)
        }
    }

    @Test func peakLabelCentersOnThePeakAndSnapsToTheTextEdges() {
        let width: CGFloat = 464
        for labelWidth: CGFloat in [22, 48] {
            func label(_ x: CGFloat) -> CGRect {
                RecentUsagePlotLayout.peakLabelFrame(peakX: x / width, width: width, labelWidth: labelWidth)
            }
            for x: CGFloat in [80, width / 2, 345] {
                #expect(label(x).midX == x)
                #expect(label(x).maxY < RecentUsagePlotLayout.peakY)
            }
            for inset: CGFloat in [0, labelWidth / 2 + 15] {
                #expect(label(inset).minX == 0)
                #expect(label(width - inset).maxX == width)
            }
        }
    }

    @Test func zeroFeeAndCacheHaveNoPeakLabelAndKeepTheirTimeTicks() {
        let now = date("2026-11-27T07:42:00Z")
        let usage = UsageBucket(source: "codex", model: "m", project: "p", hostname: "mac",
                                bucketStart: now.formatted(.iso8601), inputTokens: 100, outputTokens: 20,
                                cacheCreation5mTokens: nil, cacheCreation1hTokens: nil, cachedInputTokens: 0,
                                reasoningOutputTokens: 0, totalTokens: 120, estimatedCost: 0)
        let snapshot = UsageDisplaySnapshot(buckets: [usage], dataRange: .days(7), now: now, calendar: calendar)
        for metric in [RecentUsageMetric.cost, .cached] {
            let chart = RecentUsageChart(snapshot: snapshot, metric: metric, activity: [], units: .init(),
                                         rolling: false, now: now, calendar: calendar)
            #expect(!RecentUsageChart.isEmpty(metric, snapshot: snapshot, activity: nil))
            #expect(!chart.curve.isEmpty && chart.curve.allSatisfy { $0.value == 0 })
            #expect(chart.peakX == nil)
            #expect(!chart.ticks.isEmpty)
        }
    }

    @Test func curveHoversClearThePeakAtItsCurrentPosition() {
        typealias Layout = RecentUsagePlotLayout
        let width: CGFloat = 464
        let line = CGSize(width: 104, height: 22)
        let table = CGSize(width: 112, height: 86)
        for peakX in [0.25, 0.5, 0.72] {
            let label = Layout.peakLabelFrame(peakX: peakX, width: width, labelWidth: 42)
            let pointY: CGFloat = 35
            let pill = Layout.lineTooltipOrigin(pointX: label.midX, pointY: pointY, size: line,
                                               width: width, peakLabel: label)
            #expect(pill.y == pointY + 10)
            // At the peak, either side table would clip a 42 pt label at its usual 14 pt gap.
            let origin = Layout.tableTooltipOrigin(pointX: label.midX, size: table, width: width, peakLabel: label)
            #expect(!CGRect(origin: origin, size: table).intersects(label))
            let farPoint: CGFloat = peakX < 0.5 ? width : 0
            #expect(Layout.tableTooltipOrigin(pointX: farPoint, size: table, width: width, peakLabel: label).y == -4)
        }
        // A 24 pt label stops 2 pt short of the table on either side of its point.
        for x: CGFloat in [0.25, 0.75] {
            let label = Layout.peakLabelFrame(peakX: x, width: width, labelWidth: 24)
            let origin = Layout.tableTooltipOrigin(pointX: label.midX, size: table, width: width, peakLabel: label)
            #expect(origin.y == label.maxY + 4)
        }
    }

    /// The one-line hover block (cost) steps under its point when above it
    /// would cover the peak's label, and stays where it was everywhere else.
    @Test func theCostHoverBlockStepsUnderThePointRatherThanCoverThePeakLabel() {
        typealias Layout = RecentUsagePlotLayout
        let label = CGRect(x: 0, y: Layout.labelTop, width: 24, height: Layout.labelHeight)  // 「$67」
        let size = CGSize(width: 104, height: 22)  // 「10/31  $60.00」
        let width: CGFloat = 304
        func origin(_ x: CGFloat, _ y: CGFloat, label: CGRect = label) -> CGPoint {
            Layout.lineTooltipOrigin(pointX: x, pointY: y, size: size, width: width, peakLabel: label)
        }
        // 30D: day 3 at $60 under a $67 peak, near the left edge. The top
        // edge alone would keep the block above, over the label.
        let day3 = Layout.y(60, peak: 67, height: Layout.curveHeight)
        #expect(day3 - 10 - size.height > -6)
        let near = origin(25, day3)
        #expect(near.y == day3 + 10)
        #expect(!CGRect(origin: near, size: size).intersects(label))
        // The same height away from the label, or a lower point: above, as before.
        #expect(origin(220, day3).y == day3 - 10 - size.height)
        #expect(origin(25, 90).y == 90 - 10 - size.height)
        // Near the top edge: below, as before; with no label drawn, only that rule.
        #expect(origin(220, Layout.peakY).y == Layout.peakY + 10)
        #expect(origin(25, day3, label: .null).y == day3 - 10 - size.height)
    }

    @Test func rollingDayStartsAtItsFirstValueAndNamesYesterday() {
        let now = date("2026-11-27T07:42:00Z")
        var buckets = [bucket("2026-11-26T07:00:00Z", cost: 0.6), bucket("2026-11-26T13:00:00Z", cost: 2.9)]
        buckets.append(bucket("2026-11-27T07:00:00Z", cost: 8))
        let snapshot = UsageDisplaySnapshot(buckets: buckets, dataRange: .days(1), now: now, calendar: calendar)
        let chart = RecentUsageChart(snapshot: snapshot, metric: .cost, activity: [], units: UsagePanelState(),
                                     rolling: true, now: now, calendar: calendar)
        #expect(chart.startLabel == "昨天 15:00")
        #expect(chart.ticks.map(\.label) == ["0:00", "8:00"])
        #expect(chart.endLabel == "现在")
        #expect(chart.curve.first == RecentUsageChart.Point(x: 0, value: 0.6))
        #expect(chart.tooltips[6] == .line(period: "昨天 21:00–22:00", value: "$2.90"))
    }

    @Test func daysEndTodayOrOnTheirLastDayAndWeeksShowTheirSpan() {
        let now = date("2026-11-27T07:42:00Z")
        let week = UsageDisplaySnapshot(buckets: [bucket("2026-11-26T16:00:00Z", cost: 19)], dataRange: .days(7),
                                        now: now, calendar: calendar)
        let weekChart = RecentUsageChart(snapshot: week, metric: .cost, activity: [], units: UsagePanelState(),
                                         rolling: false, now: now, calendar: calendar)
        #expect(weekChart.startLabel == "11/21")
        #expect(weekChart.ticks.map(\.label) == ["11/23", "11/25"])
        #expect(weekChart.endLabel == "今天")
        #expect(weekChart.tooltips.last == .line(period: "11/27", value: "$19.00"))

        let custom = UsageDisplaySnapshot(buckets: [bucket("2026-11-10T16:00:00Z", cost: 5)],
                                          dataRange: .custom(from: date("2026-11-02T16:00:00Z"),
                                                             to: date("2026-11-17T16:00:00Z"),
                                                             timeZone: calendar.timeZone),
                                          now: now, calendar: calendar)
        let customChart = RecentUsageChart(snapshot: custom, metric: .cost, activity: [], units: UsagePanelState(),
                                           rolling: false, now: now, calendar: calendar)
        #expect(customChart.startLabel == "11/3")
        #expect(customChart.ticks.map(\.label) == ["11/8", "11/13"])
        #expect(customChart.endLabel == "11/18")

        let quarter = UsageDisplaySnapshot(buckets: [bucket("2026-11-20T16:00:00Z", cost: 8)], dataRange: .days(90),
                                           now: now, calendar: calendar)
        let quarterChart = RecentUsageChart(snapshot: quarter, metric: .cost, activity: [], units: UsagePanelState(),
                                            rolling: false, now: now, calendar: calendar)
        #expect(quarterChart.endLabel == "今天")
        #expect(quarterChart.tooltips.last == .line(period: "11/21–11/27", value: "$8.00"))
    }

    @Test func tokenHoverBreaksTheSlotDownAndPeakLabelsStayShort() {
        let now = date("2026-11-27T07:42:00Z")
        let snapshot = UsageDisplaySnapshot(buckets: [bucket("2026-11-27T06:00:00Z", cost: 9.4, tokens: 15_100_000)],
                                            dataRange: .from(calendar.startOfDay(for: now)), now: now, calendar: calendar)
        var units = UsagePanelState()
        units.hero = .token
        let chart = RecentUsageChart(snapshot: snapshot, metric: .token, activity: [], units: units,
                                     rolling: false, now: now, calendar: calendar)
        #expect(chart.peakLabel == "15M")
        #expect(chart.tooltips.first == .table(period: "14:00–15:00", rows: [
            .init(label: "总 Token", value: "15.1M"), .init(label: "输出", value: "1.51M"),
            .init(label: "输入", value: "1.51M"), .init(label: "缓存", value: "12.1M"),
        ]))

        units.toggleHeroUnit()
        #expect(RecentUsageChart.axisLabel(15_100_000, metric: .token, units: units) == "1510万")
        #expect(RecentUsageChart.axisLabel(12_080_000, metric: .cached, units: units) == "1210万")
        let plain = UsagePanelState()
        #expect(RecentUsageChart.axisLabel(1_510_000, metric: .token, units: plain) == "1.5M")
        #expect(RecentUsageChart.axisLabel(1_000_000_000, metric: .token, units: plain) == "1B")
        #expect(RecentUsageChart.axisLabel(950, metric: .token, units: plain) == "950")
        #expect(RecentUsageChart.axisLabel(63.2, metric: .cost, units: plain) == "$63")
        #expect(RecentUsageChart.axisLabel(5.17, metric: .cost, units: plain) == "$5.2")
        #expect(RecentUsageChart.axisLabel(0.5, metric: .cost, units: plain) == "$0.5")
        #expect(RecentUsageChart.axisLabel(2_880, metric: .activeTime, units: plain) == "48m")
    }

    @Test func cacheCurveCountsOnlyMatchingCacheReadsOnTheTokenGrid() {
        let now = date("2026-11-27T07:42:00Z")
        func row(_ hour: String, _ cached: Int, source: String = "codex", model: String = "m",
                 host: String = "mac") -> UsageBucket {
            UsageBucket(source: source, model: model, project: "p", hostname: host,
                        bucketStart: "2026-11-27T\(hour):00:00Z", inputTokens: 400, outputTokens: 100,
                        cacheCreation5mTokens: 25, cacheCreation1hTokens: 50, cachedInputTokens: cached,
                        reasoningOutputTokens: 5, totalTokens: cached + 580, estimatedCost: nil)
        }
        let buckets = [row("05", 10_000), row("05", 2_100), row("06", 0), row("07", 300),
                       row("07", 900, source: "other"), row("07", 800, model: "other"), row("07", 700, host: "other")]
        let filters = UsagePanelFilters(sources: ["codex"], models: ["m"], hostnames: ["mac"])
        let today = UsageQueryRange.from(calendar.startOfDay(for: now))
        let uncached = UsageDisplaySnapshot(buckets: [row("06", 0)], dataRange: today, now: now, calendar: calendar)
        #expect(!RecentUsageChart.isEmpty(.cached, snapshot: uncached, activity: nil))
        for range in [today, .days(1), .days(7), .days(30), .days(90)] {
            let snapshot = UsageDisplaySnapshot(buckets: buckets, dataRange: range, filters: filters,
                                                now: now, calendar: calendar)
            func chart(_ metric: RecentUsageMetric) -> RecentUsageChart {
                RecentUsageChart(snapshot: snapshot, metric: metric, activity: [], units: .init(),
                                 rolling: range == .days(1), now: now, calendar: calendar)
            }
            let cache = chart(.cached)
            let values = cache.hoverPoints.map(\.value)
            #expect(cache.hoverPoints.map(\.x) == chart(.token).hoverPoints.map(\.x))
            #expect(values.reduce(0, +) == 12_400)
            #expect(snapshot.total.cached == 12_400)
            if range == today || range == .days(1) {
                #expect(Array(values.suffix(3)) == [12_100, 0, 300])
                #expect(cache.peakLabel == "12K")
                #expect(cache.peakX == cache.hoverPoints[values.count - 3].x)
                #expect(cache.tooltips.suffix(3).first == .line(period: "13:00–14:00", value: "12.1K"))
            } else {
                #expect(values.last == 12_400)
                #expect(cache.peak == 12_400)
                #expect(cache.peakX == 1)
            }
        }
    }

    // MARK: Activity

    @Test func activityCurveKnowsUnrecordedFromIdleAndIgnoresTheOtherGranularity() throws {
        let now = date("2026-11-27T07:42:00Z")
        let buckets = (1...6).map { bucket(date("2026-11-27T01:00:00Z").addingTimeInterval(Double($0) * 3_600)
            .formatted(.iso8601), cost: 1) } + [bucket("2026-11-27T01:00:00Z", cost: 1)]
        let snapshot = UsageDisplaySnapshot(buckets: buckets, dataRange: .from(calendar.startOfDay(for: now)),
                                            now: now, calendar: calendar)
        let response = UsageActivity(
            activeSeconds: 4_200, workSeconds: 5_880, parallel: 1.4,
            series: [.init(periodStart: "2026-11-27T03:00:00.000Z", activeSeconds: 1_200, workSeconds: 1_800),
                     .init(periodStart: "2026-11-27T05:00:00.000Z", activeSeconds: 3_000, workSeconds: 4_080)],
            firstBucketStart: "2026-11-27T02:30:00.000Z"
        )
        let report = ActivityReport(response, rangeStart: calendar.startOfDay(for: now), hourly: true,
                                    timeZone: calendar.timeZone)
        let times = RecentUsageChart.activity(report, grid: snapshot.grid)
        // 9:00 is before the first record; 10:00 holds it; 12:00 was idle.
        #expect(times.map { $0?.activeSeconds } == [nil, 0, 1_200, 0, 3_000, 0, 0])
        #expect(times[2]?.parallel == 1.5)
        #expect(times[4]?.parallel == 1.4)

        let chart = RecentUsageChart(snapshot: snapshot, metric: .activeTime, activity: times,
                                     units: UsagePanelState(), rolling: false, now: now, calendar: calendar)
        #expect(chart.peakLabel == "50m")
        #expect(chart.tooltips[0] == .line(period: "9:00–10:00", value: "—"))
        #expect(chart.tooltips[2] == .table(period: "11:00–12:00", rows: [
            .init(label: "活跃", value: "20m"), .init(label: "AI 工时", value: "30m"), .init(label: "平均并行", value: "1.5 个"),
        ]))
        // The unknown 9:00 is not drawn as idle: the curve starts at the
        // first known slot (10:00), and the known idle 12:00 stays on zero.
        #expect(!chart.hoverPoints[0].isKnown && chart.hoverPoints[1].isKnown)
        #expect(chart.curve.first == chart.hoverPoints[1])
        #expect(chart.curve.count == 6 && chart.curve.contains(chart.hoverPoints[3]))
        #expect(chart.hoverPoints[3].value == 0)
        // With nothing unknown, a fixed start still grows from zero at the left edge.
        let full = RecentUsageChart(snapshot: snapshot, metric: .activeTime,
                                    activity: times.map { $0 ?? ActivityTime(activeSeconds: 0, workSeconds: 0, parallel: nil) },
                                    units: UsagePanelState(), rolling: false, now: now, calendar: calendar)
        #expect(full.curve.first == RecentUsageChart.Point(x: 0, value: 0))

        let daily = ActivityReport(response, rangeStart: calendar.startOfDay(for: now), hourly: false,
                                   timeZone: calendar.timeZone)
        #expect(RecentUsageChart.activity(daily, grid: snapshot.grid).allSatisfy { $0 == nil })
        #expect(RecentUsageChart.activity(nil, grid: snapshot.grid).count == snapshot.grid.slots.count)
    }

    @Test func theEmptyStateFollowsTheBigNumberAndAModelFilterKeepsActiveTime() {
        let now = date("2026-11-27T07:42:00Z")
        // A model filter left no usage in the week, but active time was recorded.
        let snapshot = UsageDisplaySnapshot(buckets: [bucket("2026-11-25T02:00:00Z", cost: 3)], dataRange: .days(7),
                                            filters: UsagePanelFilters(models: ["Other"]), now: now, calendar: calendar)
        #expect(snapshot.series.isEmpty)
        let response = UsageActivity(
            activeSeconds: 5_400, workSeconds: 7_200, parallel: 1.3,
            series: [.init(periodStart: "2026-11-23T16:00:00.000Z", activeSeconds: 1_800, workSeconds: 2_400),
                     .init(periodStart: "2026-11-24T16:00:00.000Z", activeSeconds: 3_600, workSeconds: 4_800)],
            firstBucketStart: "2026-01-01T00:00:00.000Z"
        )
        let report = ActivityReport(response, rangeStart: date("2026-11-20T16:00:00Z"), hourly: false,
                                    timeZone: calendar.timeZone)
        #expect(RecentUsageChart.isEmpty(.cost, snapshot: snapshot, activity: report))
        #expect(RecentUsageChart.isEmpty(.token, snapshot: snapshot, activity: report))
        #expect(RecentUsageChart.isEmpty(.cached, snapshot: snapshot, activity: report))
        #expect(!RecentUsageChart.isEmpty(.activeTime, snapshot: snapshot, activity: report))
        // Active time that has not arrived is not 「暂无数据」; none recorded is.
        #expect(!RecentUsageChart.isEmpty(.activeTime, snapshot: snapshot, activity: nil))
        let idle = ActivityReport(UsageActivity(activeSeconds: 0, workSeconds: 0, parallel: nil, series: [],
                                                firstBucketStart: "2026-01-01T00:00:00.000Z"),
                                  rangeStart: date("2026-11-20T16:00:00Z"), hourly: false, timeZone: calendar.timeZone)
        #expect(RecentUsageChart.isEmpty(.activeTime, snapshot: snapshot, activity: idle))

        // The curve then uses the week's whole grid.
        let grid = UsagePlotGrid(dataRange: .days(7), now: now, calendar: calendar)
        let chart = RecentUsageChart(activityGrid: grid, activity: RecentUsageChart.activity(report, grid: grid),
                                     units: UsagePanelState(), rolling: false, now: now, calendar: calendar)
        #expect(chart.hoverPoints.count == 7)
        #expect(chart.hoverPoints.map(\.value) == [0, 0, 0, 1_800, 3_600, 0, 0])
        #expect(chart.peakLabel == "1h")
        #expect(chart.endLabel == "今天")
    }

    // MARK: Filters

    @Test func filterChipsNameTheFirstAndCountTheRest() {
        #expect(UsageFilterSummary.label([]) == nil)
        #expect(UsageFilterSummary.label(["Codex"]) == "Codex")
        #expect(UsageFilterSummary.label(["Cursor", "Codex"]) == "Codex +1")
        #expect(UsageFilterSummary.label(["Sonnet 5.5", "Opus 5.5", "Haiku 5.5"]) == "Haiku 5.5 +2")
        #expect(UsageFilterSummary.customLabel(from: date("2026-11-02T16:00:00Z"), to: date("2026-11-17T16:00:00Z"),
                                               calendar: calendar) == "11/3–11/18")
        #expect(UsageFilterSummary.customLabel(from: date("2026-11-17T16:00:00Z"), to: date("2026-11-17T16:00:00Z"),
                                               calendar: calendar) == "11/18")
    }

    @Test @MainActor
    func chipsSkipTheToolInsideASubscriptionAndLockItsRow() {
        let state = AppState(loadConfig: { nil })
        state.filters = FilterState(sources: ["cursor", "codex"], models: ["Opus 5.5"], projects: ["classic"],
                                    hostnames: [])
        var chips = UsageFilterChips(appState: state)
        #expect(chips.filters.map(\.title) == ["codex +1", "Opus 5.5"])
        #expect(chips.lockedTool == nil)
        let terminal = chips.value(.terminal, period: .today)
        #expect(terminal.text == "全部" && !terminal.isSet)
        let time = chips.value(.time, period: .sevenDays)
        #expect(time.text == "7D" && time.isSet && time.isMono)

        // Codex and Claude are enabled by default; opening Codex locks the tool.
        state.modernPanel.selectedSubscription = .codex
        chips = UsageFilterChips(appState: state)
        #expect(chips.lockedTool == "Codex")
        #expect(chips.filters.map(\.title) == ["Opus 5.5"])
        #expect(chips.value(.tool, period: .today).text == "Codex")
    }

    // MARK: Panel state

    @Test @MainActor
    func panelStateIsOneSetOfUsageControls() {
        let state = ModernPanelState()
        state.selectedSubscription = .cursor
        state.hero = .token
        state.usage.toggleHeroUnit()
        #expect(state.usage.selectedSubscription == .cursor && state.usage.hero == .token)
        let before = state.presentation
        state.panelDidOpen()
        #expect(state.presentation == before + 1)
        #expect(state.selectedSubscription == nil && state.hero == .token && !state.detailsExpanded)
        // Units last for the app session.
        #expect(state.usage.usesChineseTokens)
    }
}
