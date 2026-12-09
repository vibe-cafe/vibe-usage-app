import AppKit
import SwiftUI
import Testing
@testable import VibeUsage

/// The 近期消耗 card through SwiftUI's own update pass, in an off-screen
/// window that is never ordered in: reads that end before the next update
/// must still redraw it. Fake fetchers answer at once; nothing real is read.
@MainActor
struct RecentUsageCardTests {
    private final class Reads {
        var cost = 5.0
        var tokens = 10
        var activeSeconds = 0
        var holdsActivity = false
        var activityRead: CheckedContinuation<Void, Never>?
        var fails = false
        var account = "fixture"
        var holdsWeek = false
        var weekRead: CheckedContinuation<Void, Never>?

        var config: VibeUsageConfig {
            VibeUsageConfig(apiKey: account, apiUrl: "https://example.test")
        }
    }

    /// An off-screen host for the card, reporting what it settled on.
    @MainActor
    private final class Card {
        private let window: NSWindow
        let host: NSHostingView<AnyView>
        private let box: Box

        init(_ state: AppState, reduceMotion: Bool = false,
             onShow: (@MainActor (RecentUsageShown) -> Void)? = nil,
             onActivityNumbers: (@MainActor (RecentUsageActivityShown) -> Void)? = nil,
             onNumberTransition: (@MainActor (RecentUsageRow, ContentTransition, Animation?) -> Void)? = nil) {
            var preview = RecentUsagePreview()
            preview.reduceMotion = reduceMotion
            let box = Box()
            preview.onShow = { box.value = $0; onShow?($0) }
            preview.onActivityNumbers = onActivityNumbers
            preview.onNumberTransition = onNumberTransition
            self.box = box
            host = NSHostingView(rootView: AnyView(
                ModernRecentUsageBody()
                    .environment(state)
                    .environment(\.accessibilityEnabled, true)
                    .environment(\.recentUsagePreview, preview)
                    .frame(width: 464, height: RecentUsageStripLayout.bodyHeight)
            ))
            host.sizingOptions = []
            window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 464, height: RecentUsageStripLayout.bodyHeight),
                              styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.frame = NSRect(x: 0, y: 0, width: 464, height: RecentUsageStripLayout.bodyHeight)
        }

        private final class Box { var value: RecentUsageShown? }

        /// Lets SwiftUI run its next update, as the screen would.
        func update() async throws -> RecentUsageShown? {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
            host.layoutSubtreeIfNeeded()
            return box.value
        }

    }

    private func makeState(_ reads: Reads, domain: String) -> AppState {
        let day = Calendar.current.startOfDay(for: Date()).formatted(.iso8601)
        _ = NSApplication.shared
        return AppState(
            initialConfig: reads.config, loadConfig: { reads.config },
            usageFetcher: { _, _, range in
                if reads.holdsWeek, range == .days(7) {
                    await withCheckedContinuation { reads.weekRead = $0 }
                }
                if reads.fails { throw URLError(.notConnectedToInternet) }
                return UsageResponse(
                    buckets: [UsageBucket(source: "codex", model: "m", project: "p", hostname: "mac", bucketStart: day,
                                          inputTokens: reads.tokens, outputTokens: 0, cacheCreation5mTokens: nil,
                                          cacheCreation1hTokens: nil, cachedInputTokens: 0, reasoningOutputTokens: 0,
                                          totalTokens: reads.tokens, estimatedCost: reads.cost)],
                    hasAnyData: true, names: nil
                )
            },
            activityFetcher: { _, _, _, _, _ in
                guard reads.activeSeconds > 0 else { throw URLError(.notConnectedToInternet) }
                if reads.holdsActivity { await withCheckedContinuation { reads.activityRead = $0 } }
                return UsageActivity(activeSeconds: reads.activeSeconds, workSeconds: 2 * reads.activeSeconds,
                                     parallel: 2, series: [], firstBucketStart: day)
            },
            quotaDefaults: UserDefaults(suiteName: domain)!,
            interfaceStyle: InterfaceStylePreference(domain: domain, rollout: .externalTest)
        )
    }

    @Test func cacheButtonReportsItsValueAndSelectionToAccessibility() async throws {
        let domain = TestPreferences.makeDomain("CacheButton")
        defer { TestPreferences.remove(domain) }
        let state = makeState(Reads(), domain: domain)
        await state.fetchUsageData()
        let card = Card(state)
        func cacheButton(in element: AnyObject) -> AnyObject? {
            if element.accessibilityRole?() == .button,
               (element.accessibilityLabel?() ?? element.accessibilityTitle?()) == "缓存 Token 0.0" {
                return element
            }
            for child in element.accessibilityChildren?() ?? [] {
                if let match = cacheButton(in: child as AnyObject) { return match }
            }
            return nil
        }
        _ = try await card.update()
        let button = try #require(cacheButton(in: card.host))
        #expect(button.isAccessibilitySelected?() != true)
        #expect(button.accessibilityPerformPress?() == true)
        _ = try await card.update()
        #expect(state.modernPanel.hero == .cached)
        let selected = try #require(cacheButton(in: card.host))
        #expect(selected.isAccessibilitySelected?() == true)
    }

    @Test func aPeriodWhoseReadFailsAtOnceStopsFadingAndShowsDashes() async throws {
        let domain = TestPreferences.makeDomain("RecentUsageCard")
        defer { TestPreferences.remove(domain) }
        let reads = Reads()
        let state = makeState(reads, domain: domain)
        state.timeRange = .today
        await state.fetchUsageData()
        let card = Card(state)
        #expect(try await card.update() == RecentUsageShown(kind: .figures, cost: 5))

        // 7D: the read follows in a task, the old figures fade meanwhile …
        state.timeRange = .sevenDays
        #expect(try await card.update()?.kind == .faded)
        // … and when it fails before the card's next update, 「—」, not the faded 5.
        reads.fails = true
        await state.fetchUsageData()
        #expect(try await card.update() == RecentUsageShown(kind: .unavailable, cost: nil))
    }

    @Test func firstDisplayAndScheduledSyncUpdateTheNumbersWithoutRolling() async throws {
        let domain = TestPreferences.makeDomain("RecentUsageCard")
        defer { TestPreferences.remove(domain) }
        let reads = Reads()
        reads.activeSeconds = 120
        let state = makeState(reads, domain: domain)
        state.runSync = { (.success("fixture"), nil) }
        state.timeRange = .sevenDays
        await state.fetchUsageData()
        try await waitForDashboard { state.activity != nil }
        var animated: Set<RecentUsageRow> = []
        var times: RecentUsageActivityShown?
        let card = Card(state, onActivityNumbers: { times = $0 }, onNumberTransition: { row, _, animation in
            if animation != nil { animated.insert(row) }
        })
        #expect(try await card.update() == RecentUsageShown(kind: .figures, cost: 5))
        #expect(times == RecentUsageActivityShown(active: "<0.1h", work: "4m"))

        reads.activeSeconds = 180
        reads.tokens = 90
        reads.cost = 9
        let sync = Task { await state.triggerSync(.scheduled) }
        defer { sync.cancel() }
        try await waitForDashboard { state.buckets.first?.totalTokens == 90 && state.activity?.summary?.activeSeconds == 180 }
        #expect(try await card.update() == RecentUsageShown(kind: .figures, cost: 9))
        #expect(times == RecentUsageActivityShown(active: "0.1h", work: "6m"))
        #expect(animated.isEmpty)
    }

    @Test(arguments: [false, true])
    func anUncachedPeriodRollsWhenItsCostArrivesUnlessMotionIsReduced(reduceMotion: Bool) async throws {
        let domain = TestPreferences.makeDomain("RecentUsageCard")
        defer { TestPreferences.remove(domain) }
        let reads = Reads()
        let state = makeState(reads, domain: domain)
        state.timeRange = .today
        await state.fetchUsageData()
        // The integer and the decimal of the figure report the same transition.
        var costRolls: [ContentTransition] = []
        let card = Card(state, reduceMotion: reduceMotion, onNumberTransition: { row, transition, animation in
            if row == .metric(.cost), animation != nil, costRolls.last != transition { costRolls.append(transition) }
        })
        #expect(try await card.update() == RecentUsageShown(kind: .figures, cost: 5))

        reads.holdsWeek = true
        defer { reads.weekRead?.resume() }
        state.selectUsagePeriod(.sevenDays)
        try await waitForDashboard { reads.weekRead != nil }
        #expect(try await card.update() == RecentUsageShown(kind: .faded, cost: 5))

        reads.cost = 125
        reads.weekRead?.resume()
        reads.weekRead = nil
        try await waitForDashboard { state.buckets.first?.estimatedCost == 125 }
        #expect(try await card.update() == RecentUsageShown(kind: .figures, cost: 125))
        #expect(costRolls == (reduceMotion ? [] : [.numericText(value: 125)]))
    }

    @Test func switchingFromThirtyDaysToTodayAnimatesTheAmountText() async throws {
        let domain = TestPreferences.makeDomain("RecentUsageCard")
        defer { TestPreferences.remove(domain) }
        let reads = Reads()
        reads.cost = 125
        let state = makeState(reads, domain: domain)
        state.timeRange = .thirtyDays
        await state.fetchUsageData()

        var animatedTransitions: [ContentTransition] = []
        let card = Card(state, onNumberTransition: { row, transition, animation in
            if row == .metric(.cost), animation == .easeInOut(duration: 0.28) { animatedTransitions.append(transition) }
        })
        #expect(try await card.update()?.cost == 125)
        #expect(animatedTransitions.isEmpty)

        reads.cost = 41.20
        state.selectUsagePeriod(.today)
        try await waitForDashboard { state.buckets.first?.estimatedCost == 41.20 }
        #expect(try await card.update()?.cost == 41.20)
        #expect(animatedTransitions.contains(.numericText(value: 41.20)))
    }

    @Test(arguments: [false, true])
    func visibleTokenRollsOnSelectionButLateDurationsReplaceTheirPlaceholders(reduceMotion: Bool) async throws {
        let domain = TestPreferences.makeDomain("RecentUsageCard")
        defer { TestPreferences.remove(domain) }
        let reads = Reads()
        reads.activeSeconds = (19 * 60 + 5) * 60
        // Enough Token that the big number's digits change (10.0K → 80.0K).
        reads.tokens = 10_000
        let state = makeState(reads, domain: domain)
        state.timeRange = .thirtyDays
        await state.fetchUsageData()
        try await waitForDashboard { state.activity != nil }

        var animated: [RecentUsageRow: ContentTransition] = [:]
        var times: RecentUsageActivityShown?
        let card = Card(state, reduceMotion: reduceMotion, onActivityNumbers: { times = $0 }) { row, transition, animation in
            if animation != nil { animated[row] = transition }
        }
        _ = try await card.update()
        #expect(animated.isEmpty)
        #expect(times == RecentUsageActivityShown(active: "19.1h", work: "38.2h"))

        // The cost stays the same. Usage answers before activity; the two
        // time rows pass through loading blocks before their new numbers arrive.
        reads.tokens = 80_000
        reads.activeSeconds = 3_750
        reads.holdsActivity = true
        state.selectUsagePeriod(.today)
        try await waitForDashboard { state.buckets.first?.totalTokens == 80_000 && reads.activityRead != nil }
        _ = try await card.update()
        let token: RecentUsageRow = .metric(.token)
        let expected: [RecentUsageRow: ContentTransition] = reduceMotion ? [:] : [token: .numericText(value: 80_000)]
        #expect(times == RecentUsageActivityShown(active: nil, work: nil))
        #expect(animated == expected)
        reads.holdsActivity = false
        reads.activityRead?.resume()
        try await waitForDashboard { state.activity != nil }
        _ = try await card.update()
        #expect(times == RecentUsageActivityShown(active: "1.0h", work: "2.1h"))
        #expect(animated == expected)

        animated.removeAll()
        // A model filter only changes Token. An automatic refresh may change
        // both times but must not consume a roll left over from that filter.
        state.filters.models = ["absent"]
        _ = try await card.update()
        #expect(animated[token] == (reduceMotion ? nil : .numericText(value: 0)))
        #expect(animated[.metric(.activeTime)] == nil && animated[.workTime] == nil)
        animated.removeAll()
        reads.activeSeconds = 1_200
        await state.fetchUsageData()
        try await waitForDashboard { state.activity?.summary?.activeSeconds == 1_200 }
        _ = try await card.update()
        #expect(animated.isEmpty)
    }

    @Test func cachedSubscriptionSelectionRollsTheRowsButReopenAndRelinkUpdateDirectly() async throws {
        let domain = TestPreferences.makeDomain("RecentUsageCard")
        defer { TestPreferences.remove(domain) }
        let reads = Reads()
        reads.activeSeconds = 600
        let state = makeState(reads, domain: domain)
        state.timeRange = .today
        await state.fetchUsageData()
        try await waitForDashboard { state.activity != nil }

        // Warm both selections so the time rows stay visible across the switch.
        reads.activeSeconds = 1_200
        state.modernPanel.selectedSubscription = .claudeCode
        try await waitForDashboard { state.activity?.summary?.activeSeconds == 1_200 }
        state.modernPanel.selectedSubscription = nil
        #expect(state.activity?.summary?.activeSeconds == 600)

        var animated: Set<RecentUsageRow> = []
        let card = Card(state, onNumberTransition: { row, _, animation in
            if animation != nil && row != .metric(.cost) { animated.insert(row) }
        })
        _ = try await card.update()
        state.modernPanel.selectedSubscription = .claudeCode
        #expect(state.activity?.summary?.activeSeconds == 1_200)
        _ = try await card.update()
        #expect(animated == [.metric(.token), .metric(.activeTime)])

        animated.removeAll()
        reads.activeSeconds = 600
        await state.panelWillOpen().value
        _ = try await card.update()
        #expect(animated.isEmpty)

        reads.account = "another-fixture"
        reads.tokens = 90
        reads.activeSeconds = 3_600
        state.filters.sources = ["codex"]
        await state.fetchUsageData()
        try await waitForDashboard { state.activity?.summary?.activeSeconds == 3_600 }
        _ = try await card.update()
        #expect(animated.isEmpty)
    }

    @Test func anEffectiveFilterRollsChangedDigitsButAnAccountChangeDoesNot() async throws {
        let domain = TestPreferences.makeDomain("RecentUsageCard")
        defer { TestPreferences.remove(domain) }
        let reads = Reads()
        let state = makeState(reads, domain: domain)
        state.timeRange = .today
        await state.fetchUsageData()
        var costRolls: [ContentTransition] = []
        let card = Card(state, onNumberTransition: { row, transition, animation in
            if row == .metric(.cost), animation != nil, costRolls.last != transition { costRolls.append(transition) }
        })
        #expect(try await card.update() == RecentUsageShown(kind: .figures, cost: 5))

        state.filters.sources = ["codex"]
        #expect(try await card.update() == RecentUsageShown(kind: .figures, cost: 5))
        #expect(costRolls.isEmpty)
        state.filters.sources = ["claude-code"]
        #expect(try await card.update() == RecentUsageShown(kind: .figures, cost: 0))
        #expect(costRolls == [.numericText(value: 0)])

        reads.account = "another-fixture"
        reads.cost = 9
        state.filters.sources = []
        await state.fetchUsageData()
        #expect(try await card.update() == RecentUsageShown(kind: .figures, cost: 9))
        #expect(costRolls == [.numericText(value: 0)])
    }

    @Test func reopeningRestoresTheOverviewCostWithoutRolling() async throws {
        let domain = TestPreferences.makeDomain("RecentUsageCard")
        defer { TestPreferences.remove(domain) }
        let state = makeState(Reads(), domain: domain)
        state.timeRange = .today
        state.modernPanel.selectedSubscription = .claudeCode
        await state.fetchUsageData()
        var animated: Set<RecentUsageRow> = []
        let card = Card(state, onNumberTransition: { row, _, animation in
            if animation != nil { animated.insert(row) }
        })
        #expect(try await card.update() == RecentUsageShown(kind: .figures, cost: 0))

        await state.panelWillOpen().value
        #expect(try await card.update() == RecentUsageShown(kind: .figures, cost: 5))
        #expect(animated.isEmpty)
    }

    /// Two prefetched periods whose four figures all differ: 24H $5.0,
    /// 10.0K, 2.0K, 0.2h; 7D $41.2, 80.0K, 30.0K, 1.0h. Switching restores
    /// usage and activity in one update, as a prefetched period does.
    private func twoCachedPeriods(domain: String) async throws -> AppState {
        _ = NSApplication.shared
        let state = AppState(
            initialConfig: VibeUsageConfig(apiKey: "fixture", apiUrl: "https://example.test"), loadConfig: { nil },
            usageFetcher: { _, _, range in
                let week = range == .days(7)
                let tokens = week ? 80_000 : 10_000
                let row = UsageBucket(source: "codex", model: "m", project: "p", hostname: "mac",
                                      bucketStart: Calendar.current.startOfDay(for: Date()).formatted(.iso8601),
                                      inputTokens: tokens - (week ? 30_000 : 2_000), outputTokens: 0,
                                      cacheCreation5mTokens: nil, cacheCreation1hTokens: nil,
                                      cachedInputTokens: week ? 30_000 : 2_000, reasoningOutputTokens: 0,
                                      totalTokens: tokens, estimatedCost: week ? 41.2 : 5)
                return UsageResponse(buckets: [row], hasAnyData: true, names: nil)
            },
            activityFetcher: { _, _, range, _, _ in
                let seconds = range == .days(7) ? 3_750 : 600
                return UsageActivity(activeSeconds: seconds, workSeconds: seconds, parallel: 1, series: [],
                                     firstBucketStart: "2020-01-01T00:00:00Z")
            },
            quotaDefaults: UserDefaults(suiteName: domain)!,
            interfaceStyle: InterfaceStylePreference(domain: domain, rollout: .externalTest)
        )
        state.applyDefaultTimeRange()
        await state.panelWillOpen().value
        try await waitForDashboard { state.activity?.summary?.activeSeconds == 600 }
        return state
    }

    /// Whichever curve is shown, a period switch rolls every figure whose
    /// text changes (费用 rolled only under its own curve until this test).
    /// Selecting a curve or changing a unit reformats the same amounts and
    /// rolls nothing.
    @Test(arguments: RecentUsageMetric.allCases)
    func aPeriodSwitchRollsAllFourFiguresWhicheverCurveIsShown(hero: RecentUsageMetric) async throws {
        let domain = TestPreferences.makeDomain("RecentUsageCard")
        defer { TestPreferences.remove(domain) }
        let state = try await twoCachedPeriods(domain: domain)
        state.modernPanel.hero = hero
        // Any animation counts, so a curve or unit click cannot slip one in.
        var animated: [RecentUsageRow: ContentTransition] = [:]
        var animations: [Animation] = []
        let card = Card(state, onNumberTransition: { row, transition, animation in
            guard let animation else { return }
            animated[row] = transition
            animations.append(animation)
        })
        #expect(try await card.update()?.cost == 5)
        #expect(animated.isEmpty)

        state.selectUsagePeriod(.sevenDays)
        #expect(state.activity?.summary?.activeSeconds == 3_750)
        #expect(try await card.update()?.cost == 41.2)
        #expect(animated == [
            .metric(.cost): .numericText(value: 41.2),
            .metric(.token): .numericText(value: 80_000),
            .metric(.cached): .numericText(value: 30_000),
            .metric(.activeTime): .numericText(value: 3_750),
        ])
        #expect(animations.allSatisfy { $0 == .easeInOut(duration: 0.28) })

        animated.removeAll()
        state.modernPanel.clickFigure(.cost)   // the cost curve, or $ → ¥ under it
        _ = try await card.update()
        state.modernPanel.clickFigure(.token)  // the Token curve
        _ = try await card.update()
        state.modernPanel.clickFigure(.token)  // K → 万
        _ = try await card.update()
        state.modernPanel.clickFigure(.cost)
        _ = try await card.update()
        state.modernPanel.clickFigure(.cost)   // $ ⇄ ¥
        _ = try await card.update()
        #expect(animated.isEmpty)
    }

    @Test func aCachedPeriodShowsItsOwnFiguresThroughoutARefresh() async throws {
        _ = NSApplication.shared
        let suite = TestPreferences.makeDomain("RecentUsageCard")
        defer { TestPreferences.remove(suite) }
        var now = Date()
        var weekCost = 7.0
        var finish: CheckedContinuation<Void, Never>?
        let state = AppState(
            initialConfig: VibeUsageConfig(apiKey: "fixture", apiUrl: "https://example.test"), loadConfig: { nil },
            usageFetcher: { _, _, range in
                if range == .days(7), weekCost == 8 { await withCheckedContinuation { finish = $0 } }
                let row = UsageBucket(source: "codex", model: "m", project: "p", hostname: "mac",
                                      bucketStart: Calendar.current.startOfDay(for: Date()).formatted(.iso8601),
                                      inputTokens: 1, outputTokens: 0, cacheCreation5mTokens: nil, cacheCreation1hTokens: nil,
                                      cachedInputTokens: 0, reasoningOutputTokens: 0, totalTokens: 1,
                                      estimatedCost: range == .days(7) ? weekCost : 1)
                return UsageResponse(buckets: [row], hasAnyData: true, names: nil)
            },
            activityFetcher: { _, _, range, _, _ in
                let seconds = range == .days(7) ? 420 : 60
                return UsageActivity(activeSeconds: seconds, workSeconds: seconds, parallel: 1, series: [],
                                     firstBucketStart: "2020-01-01T00:00:00Z")
            },
            quotaDefaults: UserDefaults(suiteName: suite)!,
            interfaceStyle: InterfaceStylePreference(domain: suite, rollout: .externalTest)
        )
        state.usageNow = { now }
        state.applyDefaultTimeRange()
        await state.panelWillOpen().value
        var shown: [RecentUsageShown] = []
        var activity: [RecentUsageActivityShown] = []
        var costRolls: [ContentTransition] = []
        let card = Card(state, onShow: { shown.append($0) }, onActivityNumbers: { activity.append($0) },
                        onNumberTransition: { row, transition, animation in
                            if row == .metric(.cost), animation != nil, costRolls.last != transition { costRolls.append(transition) }
                        })
        #expect(try await card.update()?.cost == 1)
        shown.removeAll()
        activity.removeAll()
        now.addTimeInterval(61)
        weekCost = 8
        state.selectUsagePeriod(.sevenDays)
        try await waitForDashboard { finish != nil }
        #expect(try await card.update() == RecentUsageShown(kind: .figures, cost: 7))
        finish?.resume()
        try await waitForDashboard { state.buckets.first?.estimatedCost == 8 }
        #expect(try await card.update() == RecentUsageShown(kind: .figures, cost: 8))
        #expect(shown.allSatisfy { $0.kind == .figures && [7, 8].contains($0.cost) })
        #expect(costRolls == [.numericText(value: 7)])
        #expect(activity.last == RecentUsageActivityShown(active: "0.1h", work: "7m"))
        #expect(activity.allSatisfy { $0.active == "0.1h" && $0.work == "7m" })
    }

    @Test func subscriptionActivityHeroShowsTheSelectedToolsTimeAfterLoading() async throws {
        _ = NSApplication.shared
        let suite = TestPreferences.makeDomain("RecentUsageCard")
        defer { TestPreferences.remove(suite) }
        var codex: CheckedContinuation<Void, Never>?
        let state = AppState(
            initialConfig: VibeUsageConfig(apiKey: "fixture", apiUrl: "https://example.test"),
            loadConfig: { nil },
            usageFetcher: { _, _, range in RecentUsageFixtures.response(for: range, empty: false) },
            activityFetcher: { _, _, _, filters, _ in
                let isCodex = filters.sources == ["codex"]
                if isCodex { await withCheckedContinuation { codex = $0 } }
                let seconds = (isCodex ? 17 : 9) * 60
                return UsageActivity(activeSeconds: seconds, workSeconds: 2 * seconds, parallel: 2, series: [],
                                     firstBucketStart: "2020-01-01T00:00:00Z")
            },
            quotaDefaults: UserDefaults(suiteName: suite)!,
            interfaceStyle: InterfaceStylePreference(domain: suite, rollout: .externalTest)
        )
        state.modernPanel.hero = .activeTime
        state.filters.sources = ["claude-code"]
        await state.fetchUsageData()
        try await waitForDashboard { state.activity != nil }
        // AI 工时 comes with active time and loads with it.
        var displayed: [RecentUsageActivityShown] = []
        let card = Card(state, onActivityNumbers: { displayed.append($0) })
        _ = try await card.update()
        #expect(displayed.last == RecentUsageActivityShown(active: "0.2h", work: "18m"))
        state.modernPanel.selectedSubscription = .codex
        try await waitForDashboard { codex != nil }
        _ = try await card.update()
        #expect(displayed == [RecentUsageActivityShown(active: "0.2h", work: "18m"),
                              RecentUsageActivityShown(active: nil, work: nil)])
        codex?.resume()
        try await waitForDashboard { state.activity != nil }
        _ = try await card.update()
        #expect(displayed.last == RecentUsageActivityShown(active: "0.3h", work: "34m"))
        state.modernPanel.selectedSubscription = nil
        try await waitForDashboard { state.activity != nil }
        _ = try await card.update()
        #expect(displayed.last == RecentUsageActivityShown(active: "0.2h", work: "18m"))
    }
}
