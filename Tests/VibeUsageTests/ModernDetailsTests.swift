import AppKit
import SwiftUI
import Testing
@testable import VibeUsage

/// 展开详情 (135): the ring's tick runs, where 「其余 N 个」 opens its list,
/// the card metrics and filters the cards count with, and the fixed card
/// height. Fixture usage only; nothing real is read.
struct ModernDetailsTests {
    // MARK: Ring

    /// Runs of one owner, gaps included: `[(owner, count)]` in tick order.
    private func runs(_ owners: [Int?]) -> [(Int?, Int)] {
        var result: [(Int?, Int)] = []
        for owner in owners {
            if let last = result.last, last.0 == owner {
                result[result.count - 1].1 += 1
            } else {
                result.append((owner, 1))
            }
        }
        return result
    }

    @Test
    func ringRunsMatchTheDrawingOf135a() {
        // 模型分布: 30.9 / 16.2 / 11.4 / rest 7.0 → 34, 18, 12, 8 ticks, the
        // last of each the gap.
        let models = runs(ModernDistributionRing.tickOwners([30.9, 16.2, 11.4, 7.0]))
        #expect(models.map(\.0) == [0, nil, 1, nil, 2, nil, 3, nil])
        #expect(models.map(\.1) == [33, 1, 17, 1, 11, 1, 7, 1])

        // Token 构成: 95 / 4 / 1 % → 67 + gap, 2 + gap, and one lit tick
        // that has no room for a gap.
        let composition = runs(ModernDistributionRing.tickOwners([62.2, 2.6, 0.7]))
        #expect(composition.map(\.0) == [0, nil, 1, nil, 2])
        #expect(composition.map(\.1) == [67, 1, 2, 1, 1])

        // 工具分布 of 135b: one tool is a closed ring.
        #expect(ModernDistributionRing.tickOwners([104]) == Array(repeating: 0, count: 72))
    }

    @Test
    func everyShareKeepsATickAndTheRingStaysWhole() {
        let owners = ModernDistributionRing.tickOwners([1_000, 1, 1, 0])
        #expect(owners.count == 72)
        #expect(owners.filter { $0 == 1 }.count == 1)
        #expect(owners.filter { $0 == 2 }.count == 1)
        #expect(!owners.contains(3))
        // Nothing to divide (a period without cost): every tick off.
        #expect(ModernDistributionRing.tickOwners([0, 0, 0]) == Array(repeating: nil, count: 72))
        #expect(ModernDistributionRing.tickOwners([]) == Array(repeating: nil, count: 72))
    }

    // MARK: 「其余 N 个」

    @Test
    func remainderListOpensUnderItsRowAndAboveItAtTheBottomOfTheGrid() {
        let grid = CGRect(x: 0, y: 0, width: 496, height: 512)
        let row = CGRect(x: 16, y: 214, width: 212, height: 22)
        // 135d: the top-left card's row (16 + 20 + 8 + 4 + 88 + 12 + 3 × 22).
        let top = RemainderListPlacement.frame(trigger: row, rows: 3, visible: grid)
        #expect(top == CGRect(x: 7, y: 238, width: 230, height: 76))
        // The same row on a bottom card would leave the grid: it opens upward.
        let bottom = RemainderListPlacement.frame(
            trigger: CGRect(x: 268, y: 474, width: 212, height: 22), rows: 3, visible: grid)
        #expect(bottom == CGRect(x: 259, y: 396, width: 230, height: 76))
        // Twelve rows show nine and a half.
        let long = RemainderListPlacement.frame(trigger: row, rows: 12, visible: grid)
        let nineAndAHalfRows: CGFloat = 5 + 22 * 9.5
        #expect(long.height == nineAndAHalfRows)
        #expect(long.minY == 238)
    }

    /// A short screen, scrolled: only part of the grid is on screen, and the
    /// list goes where it can be seen.
    @Test
    func remainderListStaysInTheVisiblePartOfAScrolledPanel() {
        let row = CGRect(x: 16, y: 214, width: 212, height: 22)
        // The row sits just above the footer (on screen: −240…240 of the
        // grid): the list opens upward, over the cards above it.
        let atFooter = RemainderListPlacement.frame(
            trigger: row, rows: 3, visible: CGRect(x: 0, y: -240, width: 496, height: 480))
        #expect(atFooter == CGRect(x: 7, y: 136, width: 230, height: 76))
        // Neither side holds three rows (on screen: 150…270): the roomier
        // side, shortened so that it scrolls.
        let squeezed = RemainderListPlacement.frame(
            trigger: row, rows: 3, visible: CGRect(x: 0, y: 150, width: 496, height: 120))
        #expect(squeezed == CGRect(x: 7, y: 150, width: 230, height: 62))
        #expect(squeezed.height < RemainderListPlacement.height(rows: 3))
        // Hardly any room on either side: still a row and a half.
        let edge = RemainderListPlacement.frame(
            trigger: row, rows: 3, visible: CGRect(x: 0, y: 205, width: 496, height: 40))
        let rowAndAHalf: CGFloat = 38
        #expect(edge.height == rowAndAHalf)
    }

    // MARK: What a card shows

    private func kind(_ figures: UsageFigures) -> String {
        switch figures {
        case .loading: "loading"
        case .unavailable: "unavailable"
        case .figures(let snapshot, let faded):
            faded ? "faded" : snapshot.grid.slots.isEmpty ? "zero" : "figures"
        }
    }

    @Test @MainActor
    func onlyASuccessfulReadOfThePeriodDrawsFiguresOrZero() async {
        var fails = false
        var empty = false
        let stamp = ISO8601DateFormatter().string(
            from: Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 3600) * 3600))
        let used = UsageBucket(
            source: "codex", model: "m", project: "p", hostname: "mac", bucketStart: stamp,
            inputTokens: 100, outputTokens: 0, cacheCreation5mTokens: nil, cacheCreation1hTokens: nil,
            cachedInputTokens: 0, reasoningOutputTokens: 0, totalTokens: 100, estimatedCost: 1)
        let state = AppState(
            initialConfig: VibeUsageConfig(apiKey: "one", apiUrl: "https://example.test"),
            loadConfig: { nil },
            usageFetcher: { _, _, _ in
                if fails { throw URLError(.timedOut) }
                return UsageResponse(buckets: empty ? [] : [used], hasAnyData: true, names: nil)
            },
            activityFetcher: { _, _, _, _, _ in throw URLError(.notConnectedToInternet) }
        )
        state.timeRange = .today
        let keeper = UsageFiguresKeeper()
        func shown() -> String { kind(keeper.figures(state, filters: .init())) }

        // Nothing read yet, then a first read that fails: never a zero.
        #expect(shown() == "loading")
        fails = true
        await state.fetchUsageData()
        #expect(shown() == "unavailable")

        fails = false
        await state.fetchUsageData()
        #expect(shown() == "figures")

        // The same period read again without success keeps its figures.
        fails = true
        await state.fetchUsageData()
        #expect(shown() == "figures")

        // A new period: the previous figures fade while its read runs, and
        // only until it ends — a failure is 「—」, not the old numbers, and a
        // retry shows loading blocks, not the old numbers again.
        state.timeRange = .sevenDays
        state.isLoadingData = true
        #expect(shown() == "faded")
        await state.fetchUsageData()
        #expect(shown() == "unavailable")
        state.isLoadingData = true
        #expect(shown() == "loading")

        // Zero only for a period read successfully without usage.
        fails = false
        empty = true
        await state.fetchUsageData()
        #expect(shown() == "zero")
        empty = false
        await state.fetchUsageData()
        #expect(shown() == "figures")

        // Another account: the previous one's figures are gone at once, even
        // while the new account's first read runs.
        state.applyConfig(VibeUsageConfig(apiKey: "two", apiUrl: "https://example.test"))
        #expect(shown() == "loading")
        state.isLoadingData = true
        #expect(shown() == "loading")
    }

    @Test @MainActor
    func theAccountChangesOnlyWithTheKeyOrTheServer() async {
        let linked = VibeUsageConfig(apiKey: "one", apiUrl: "https://example.test")
        let suite = TestPreferences.makeDomain("ModernDetailsTests")
        let defaults = UserDefaults(suiteName: suite)!
        defer { TestPreferences.remove(suite) }
        let state = AppState(
            initialConfig: linked,
            loadConfig: { linked },
            usageFetcher: { _, _, _ in UsageResponse(buckets: [], hasAnyData: false, names: nil) },
            activityFetcher: { _, _, _, _, _ in throw URLError(.notConnectedToInternet) },
            quotaDefaults: defaults
        )
        let start = state.usageAccount
        // An ordinary refresh re-reads the same key on the same server.
        await state.fetchUsageData()
        state.applyConfig(linked)
        #expect(state.usageAccount == start)
        // The same key on another server.
        state.applyConfig(VibeUsageConfig(apiKey: "one", apiUrl: "https://other.test"))
        let movedServer = state.usageAccount
        #expect(movedServer != start)
        // Another key (a relink).
        state.applyConfig(VibeUsageConfig(apiKey: "two", apiUrl: "https://other.test"))
        let relinked = state.usageAccount
        #expect(relinked != movedServer)
        // 「重置配置」.
        state.applyConfig(nil)
        #expect(state.usageAccount != relinked)
    }

    @Test
    func figuresRuleCoversEveryReadState() {
        let snapshot = UsageDisplaySnapshot(buckets: [], dataRange: .days(7), now: Date())
        func shown(_ current: UsageDisplaySnapshot?, _ retained: UsageDisplaySnapshot?,
                   loading: Bool, finished: Bool) -> String {
            kind(UsageFigures.resolve(current: current, retained: retained, isLoading: loading,
                                      hasFinishedRead: finished))
        }
        let refreshing = shown(snapshot, nil, loading: true, finished: true)
        let changingPeriod = shown(nil, snapshot, loading: true, finished: true)
        let firstRead = shown(nil, nil, loading: true, finished: true)
        let failed = shown(nil, snapshot, loading: false, finished: true)
        let notYetRead = shown(nil, nil, loading: false, finished: false)
        #expect(refreshing == "zero")
        #expect(changingPeriod == "faded")
        #expect(firstRead == "loading")
        #expect(failed == "unavailable")
        #expect(notYetRead == "loading")
    }

    @Test
    func sharesReadAsWholePercentsAndATinyShareStaysVisible() {
        #expect(DetailsFormat.share(30.9 / 65.5) == "47%")
        #expect(DetailsFormat.share(1) == "100%")
        #expect(DetailsFormat.share(0.004) == "<1%")
        #expect(DetailsFormat.share(0) == "0%")
    }

    @Test
    func tokenFiguresTakeTheirOwnUnit() {
        func tokens(_ value: Double) -> String { DetailsFormat.value(value, .tokens) }
        // 135a and 135b keep their large figures.
        #expect(tokens(65_500_000) == "65.5M")
        #expect(tokens(62_200_000) == "62.2M")
        #expect(tokens(104_000_000) == "104M")
        #expect(tokens(98_800_000) == "98.8M")
        // The small ones read at their own size (135a wrote 0.7M, 7.0M, 1.0M).
        #expect(tokens(700_000) == "700K")
        #expect(tokens(7_000_000) == "7.00M")
        #expect(tokens(1_000_000) == "1.00M")
        // A sliver of a large card reads what it is, not 「<0.1M」.
        #expect(tokens(20_000) == "20.0K")
        // Under a thousand is a plain count; a figure that would read 1000
        // of a unit takes the next.
        #expect(tokens(850) == "850")
        #expect(tokens(999.4) == "999")
        #expect(tokens(999.5) == "1.00K")
        #expect(tokens(999_499) == "999K")
        #expect(tokens(999_600) == "1.00M")
        #expect(tokens(1) == "1")
        #expect(tokens(0) == "0")
        // Cost keeps the app's format.
        #expect(DetailsFormat.value(41.2, .cost) == "$41.20")
        // The app's general formatter is unchanged.
        #expect(Formatters.formatNumber(700_000) == "700.0K")
    }

    @Test
    func theRingsCenterKeepsItsFormat() {
        // #298's card and the edges of every unit: two decimals under 10 of
        // the unit, one under 100, none from there.
        let centers: [(Double, String)] = [
            (1_050_000_000, "1.05B"), (1_220_000_000, "1.22B"), (999_499_999, "999M"), (999_500_000, "1.00B"),
            (9_994_000_000, "9.99B"), (9_995_000_000, "10.0B"), (120_000_000_000, "120B"),
            (2_500_000, "2.50M"), (9_994_000, "9.99M"), (9_994_999, "9.99M"), (9_995_000, "10.0M"),
            (9_996_000, "10.0M"), (65_500_000, "65.5M"), (999, "999"), (999.5, "1.00K"), (9_994, "9.99K"),
            (9_995, "10.0K"), (0, "0"),
        ]
        for (total, text) in centers {
            #expect(DetailsFormat.center(total, .tokens) == text, "\(total)")
        }
    }

    @Test
    func aBillionCardsSmallRowsReadAtTheirOwnSize() {
        func tokens(_ value: Double) -> String { DetailsFormat.value(value, .tokens) }
        // #307's report (0.10.2, models of a 1.22B card) read 1.20B 98% ·
        // 0.01B 1% · 0.01B <1% · 其余 2 个 <0.01B <1% (Kimi K3.1 Pro and
        // GPT-6.1 Terra <0.01B <1% each). The figures below are built from its
        // shares; the old rule read this sample's 其余 2 个 (5.9M) as 0.01B.
        let astra = 1_196_300_000.0, luna = 12_200_000.0, deepSeek = 5_500_000.0
        let kimi = 4_900_000.0, terra = 1_000_000.0
        let total = astra + luna + deepSeek + kimi + terra
        #expect(DetailsFormat.center(total, .tokens) == "1.22B")
        let rows: [(Double, String, String)] = [
            (astra, "1.20B", "98%"), (luna, "12.2M", "1%"), (deepSeek, "5.50M", "<1%"),
            (kimi + terra, "5.90M", "<1%"), (kimi, "4.90M", "<1%"), (terra, "1.00M", "<1%"),
        ]
        for (value, text, share) in rows {
            #expect(tokens(value) == text)
            #expect(DetailsFormat.share(value / total) == share)
        }
        // The issue's other figures: 4.9M, 1M and 40K no longer read alike;
        // #298's card (1.05B) and its tool card's ZCode.
        #expect([4_900_000, 1_000_000, 40_000].map(tokens) == ["4.90M", "1.00M", "40.0K"])
        #expect([924_000_000, 63_000_000, 31_500_000, 4_000_000].map(tokens) == ["924M", "63.0M", "31.5M", "4.00M"])
        // The same row on either side of the card's B threshold.
        #expect(DetailsFormat.center(999_499_999, .tokens) == "999M")
        #expect(DetailsFormat.center(999_500_000, .tokens) == "1.00B")
        #expect(tokens(12_234_567) == "12.2M")
    }

    @Test
    func everyFigureAgreesWithItsShareAndItsOwnValue() {
        func number(_ text: String) -> Double {
            let scale: Double = switch text.last {
            case "B": 1e9
            case "M": 1e6
            case "K": 1e3
            default: 1
            }
            return Double(text.filter { $0.isNumber || $0 == "." })! * scale
        }
        let totals: [Double] = [
            1_000, 5_000, 9_994, 10_000, 120_000, 999_500, 2_500_000, 9_994_000, 9_996_000, 65_500_000,
            104_000_000, 999_400_000, 999_500_000, 1_015_010_000, 1_050_000_000, 1_219_900_000, 9_994_000_000,
            9_996_000_000, 12_000_000_000, 120_000_000_000,
        ]
        // From a hundred-thousandth of the card to the whole of it.
        var shares: [Double] = []
        var step = 0.00001
        while step < 1 {
            shares.append(step)
            step *= 1.07
        }
        shares.append(1)
        for total in totals {
            let center = number(DetailsFormat.center(total, .tokens))
            for share in shares {
                let value = (total * share).rounded()
                guard value >= 1 else { continue }
                let text = DetailsFormat.value(value, .tokens)
                let ratio = number(text) / center
                let shown = DetailsFormat.share(value / total)
                #expect(!text.hasPrefix("<"), "\(text) of \(total)")
                // Never longer than five characters (1.20B, 12.2M, 999K, 850).
                #expect(text.count <= 5, "\(text) of \(total)")
                // Three significant figures: within half a percent of the
                // row's own value (a plain count is exact)...
                #expect(abs(number(text) - value) <= value * 0.005 + 0.5, "\(text) of \(total)")
                // ...over the center within a point of the exact share...
                #expect(abs(ratio - value / total) <= 0.01, "\(text) of \(total)")
                // ...and of the share the row shows, rounded to a whole
                // percent, within a point and a half (#298 read 0.9B beside
                // 88% of 1.1B: six points).
                if shown == "<1%" {
                    #expect(ratio < 0.01, "\(text) \(shown) of \(total)")
                } else {
                    #expect(abs(ratio - Double(shown.dropLast())! / 100) <= 0.015, "\(text) \(shown) of \(total)")
                }
            }
            // A card of one row reads the center's figure and 100%.
            #expect(DetailsFormat.value(total, .tokens) == DetailsFormat.center(total, .tokens))
            #expect(DetailsFormat.share(total / total) == "100%")
        }
    }

    @Test
    func aFigureOverTheCenterCanMissTheShownShareByJustOverAPoint() {
        // Where the center, the row and the whole percent all round the
        // other way: 979M of 1.02B is 95.98%, shown 97% (979,490,000 of
        // 1,015,010,000 is 96.50%). The old rule read 0.98B: 96.08%.
        let total = 1_015_010_000.0, value = 979_490_000.0
        #expect(DetailsFormat.center(total, .tokens) == "1.02B")
        #expect(DetailsFormat.value(value, .tokens) == "979M")
        #expect(DetailsFormat.share(value / total) == "97%")
        let gap = abs(979.0 / 1020 - 0.97)
        #expect(gap > 0.01 && gap <= 0.015)
    }

    @Test
    func theRemainderRowIsTheExactSumWrittenLikeItsList() {
        // 「其余 N 个」 is the exact sum of the rows its list opens to, written
        // the same way, so by eye they agree up to the last digit's rounding.
        let collapsed = [4_900_000.0, 1_000_000, 40_000]
        let total = 1_219_940_000.0
        #expect(DetailsFormat.value(collapsed.reduce(0, +), .tokens) == "5.94M")
        #expect(collapsed.map { DetailsFormat.value($0, .tokens) } == ["4.90M", "1.00M", "40.0K"])
        #expect(DetailsFormat.share(collapsed.reduce(0, +) / total) == "<1%")
        // 4.94M and 1.00M shown, 5.95M for their sum (5,949,800): one step of
        // the last digit apart.
        let uneven = [4_944_900.0, 1_004_900]
        #expect(uneven.map { DetailsFormat.value($0, .tokens) } == ["4.94M", "1.00M"])
        #expect(DetailsFormat.value(uneven.reduce(0, +), .tokens) == "5.95M")
    }

    @Test
    func theRingsCenterDropsCentsFromAHundredLikeTheBigNumber() {
        func center(_ cost: Double) -> String { DetailsFormat.center(cost, .cost) }
        // Under $100 the cents stay, as on 近期消耗's big number.
        #expect(center(41.2) == "$41.20")
        #expect(center(99.99) == "$99.99")
        #expect(center(0.0042) == "$0.0042")
        // From $100 up: whole dollars, rounded.
        #expect(center(100) == "$100")
        #expect(center(268.6) == "$269")
        #expect(center(999.49) == "$999")
        #expect(center(999.99) == "$1000")
        #expect(center(1_000) == "$1000")
        #expect(center(71_711.27) == "$71711")
        #expect(center(123_456.78) == "$123457")
        #expect(center(1_234_567.89) == "$1234568")
        // Nothing spent reads 「$0」 (134s).
        #expect(center(0) == "$0")
        // The same figure as the big number from $100 up.
        let hero = RecentUsageNumber.parts(Formatters.formatCost(71_711.27), dropsCentsFromHundred: true)
        #expect(center(71_711.27) == hero.map(\.text).joined())
        // Token centers and every row keep their format.
        #expect(DetailsFormat.center(65_500_000, .tokens) == "65.5M")
        #expect(DetailsFormat.center(0, .tokens) == "0")
        #expect(DetailsFormat.value(71_711.27, .cost) == "$71711.27")
    }

    @Test @MainActor
    func sixFiguresOfWholeDollarsFitTheRingsCenterAtFullSize() throws {
        AppFonts.register(from: try #require(PanelTestResources.bundle))
        let font = try #require(NSFont(name: "JetBrainsMono-Medium", size: 13))
        func width(_ text: String) -> CGFloat {
            NSAttributedString(string: text, attributes: [.font: font]).size().width
        }
        // The widest figures below a million (and the widest with cents)
        // are drawn at 13 pt, without scaling.
        for text in ["$999999", "$99.99", "$0.0042", "$71711"] {
            #expect(width(text) <= ModernDistributionRing.centerWidth, "\(text)")
        }
        // With cents, five figures did not fit and were scaled down.
        #expect(width("$71711.27") > ModernDistributionRing.centerWidth)
    }

    @Test
    func aLoneFourthRowIsListedAndTwoOrMoreCollapse() {
        let four = UsageRanking(values: ["A": 4, "B": 3, "C": 2, "D": 1])
        #expect(four.listed.map(\.name) == ["A", "B", "C", "D"])
        #expect(four.listed.map(\.color) == [.blue, .teal, .magenta, .gray])
        #expect(four.collapsed.isEmpty)

        let five = UsageRanking(values: ["A": 5, "B": 4, "C": 3, "D": 2, "E": 1])
        #expect(five.listed.map(\.name) == ["A", "B", "C"])
        #expect(five.collapsed.map(\.name) == ["D", "E"])
        #expect(five.remainderValue == 3)

        let three = UsageRanking(values: ["A": 3, "B": 2, "C": 1])
        #expect(three.listed.count == 3 && three.collapsed.isEmpty)
    }

    @Test
    func tokenCompositionKeepsCacheInputOutputWhicheverIsLargest() {
        let ordered = UsageRanking(ordered: [("缓存", 10), ("输入", 300), ("输出", 50)])
        #expect(ordered.listed.map(\.name) == ["缓存", "输入", "输出"])
        #expect(ordered.listed.map(\.color) == [.blue, .teal, .magenta])
        #expect(ordered.total == 360)
    }

    // MARK: State

    @Test @MainActor
    func sharedDistributionMetricOutlivesAnOpen() {
        let state = ModernPanelState()
        #expect(state.distributionMetric == .tokens)
        state.distributionMetric = .cost
        state.panelDidOpen()
        #expect(state.distributionMetric == .cost)
    }

    @Test @MainActor
    func cardsCountWhatTheSelectedSubscriptionCounts() async throws {
        let fixture = PanelFixture(PanelScene(id: "filters", title: "筛选", expanded: true, usage: .today))
        defer { fixture.tearDown() }
        try await fixture.prepare()
        let state = fixture.state
        func tools() -> [String] {
            let filters = state.modernPanel.usageFilters(state.filters, enabled: state.quotaCardProviders)
            let snapshot = state.usageDisplaySnapshot(filters: filters, now: Date())
            let ranking = snapshot?.ranking(.tool, by: .tokens)
            return (ranking?.top.map(\.name) ?? []) + (ranking?.remainder.map(\.name) ?? [])
        }
        #expect(tools() == ["Claude Code", "Codex", "Cursor"])
        state.modernPanel.selectedSubscription = .codex
        #expect(tools() == ["Codex"])
        // A manual tool filter gives way to the subscription, then comes back.
        state.filters.sources = ["cursor"]
        #expect(tools() == ["Codex"])
        state.modernPanel.selectedSubscription = nil
        #expect(tools() == ["Cursor"])
    }

    // MARK: Height

    /// The four distribution cells keep their height, and an open list hangs
    /// over them without moving anything: the panel's height is the shell's.
    @Test @MainActor
    func detailsKeepTheirHeightWithFiguresAndAnOpenList() async throws {
        _ = NSApplication.shared
        let fixture = PanelFixture(PanelScene(id: "height", title: "高度", usage: .today))
        defer { fixture.tearDown() }
        try await fixture.prepare()
        for open: UsageRanking.Dimension? in [nil, .model] {
            let host = NSHostingView(rootView: ModernDetailsSection(openRemainder: open)
                .frame(width: ModernTheme.panelWidth - 2 * ModernTheme.cardInset)
                .environment(fixture.state))
            host.sizingOptions = [.intrinsicContentSize]
            host.layoutSubtreeIfNeeded()
            let twoCardRows: CGFloat = 469
            #expect(host.fittingSize.height == twoCardRows)
        }
    }
}
