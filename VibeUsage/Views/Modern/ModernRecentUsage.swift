import SwiftUI

/// Off-screen renders only: a fixed clock and the hover, menu and family
/// states a still image cannot reach with a pointer. The app leaves it empty.
struct RecentUsagePreview {
    var now: Date?
    var hoveredSlot: Int?
    var heroHovered = false
    var activityHovered = false
    var menu: UsageFilterMenuState.Submenu??
    var expandedFamilies: Set<String> = []
    var reduceMotion: Bool?
    /// View tests: what the card settled on after each update.
    var onShow: (@MainActor (RecentUsageShown) -> Void)?
    var onActivityNumbers: (@MainActor (RecentUsageActivityShown) -> Void)?
    /// The transition and transaction reaching each number's Text.
    var onNumberTransition: (@MainActor (RecentUsageRow, ContentTransition, Animation?) -> Void)?
}

/// The 活跃 and AI 工时 figures as drawn (nil: a loading block), reported
/// to view tests.
struct RecentUsageActivityShown: Equatable {
    let active: String?
    let work: String?
}

/// What 近期消耗 drew, reported to view tests.
struct RecentUsageShown: Equatable {
    enum Kind: Equatable { case loading, unavailable, figures, faded }
    let kind: Kind
    let cost: Double?
    var rollsCost = false
}

extension EnvironmentValues {
    @Entry var recentUsagePreview = RecentUsagePreview()
}

/// Colors of the curve and the dark hover blocks (design §4, 134b, 134l).
enum RecentUsageStyle {
    /// The warm white of rings, ticks and curves: `rgb(237,233,225)`.
    static let ink = Color(red: 237 / 255, green: 233 / 255, blue: 225 / 255)
    static let blockTop = Color(settingsHex: 0x2A2E34)
    static let blockBottom = Color(settingsHex: 0x22262B)
    /// The hover ring's fill.
    static let markerFill = Color(settingsHex: 0x1B1E23)
}

/// The body of 近期消耗 with a linked account (134): the big number and
/// three small rows (the two other metrics, then AI 工时) on the left, the
/// curve on the right, as tall as 订阅配额's body
/// (`ModernTheme.cardBodyHeight`). Every figure comes from
/// `AppState.usageDisplaySnapshot` (#105) and `AppState.activity`.
///
/// What it shows follows the rule shared with the details cards
/// (`UsageFigures`, kept by `UsageFiguresKeeper`): the selected period's
/// successful read draws figures; while a new period loads, the previous
/// figures stay faded until that read ends (134r); a read that ended without
/// figures shows 「—」, never 0; an account or server change drops the kept
/// figures at once. The figures are worked out again only when the data,
/// the period, the effective filters, the read state or the account change,
/// or the panel opens again: hero, unit and hover changes reuse them.
struct ModernRecentUsageBody: View {
    @Environment(AppState.self) private var appState
    @Environment(\.recentUsagePreview) private var preview
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var keeper = UsageFiguresKeeper()
    @State private var figures = UsageFigures.loading
    @State private var costRollPending = false
    @State private var costRoll = 0
    @State private var rowSelection = RecentUsageRowSelection()
    @State private var builtAt = Date()
    @State private var builtRange = TimeRange.today
    /// The slots of the activity curve (period, terminal and tool; never the model).
    @State private var activityGrid: UsagePlotGrid?
    /// The activity that goes with the figures on screen.
    private struct ActivityRead: Equatable {
        let report: ActivityReport?
        let loading: Bool
    }
    @State private var activityRead = ActivityRead(report: nil, loading: false)
    private var activity: ActivityReport? { activityRead.report }
    private var currentActivityRead: ActivityRead {
        ActivityRead(report: appState.activity, loading: appState.isLoadingActivity)
    }

    private var filters: UsagePanelFilters {
        appState.modernPanel.usageFilters(appState.filters, enabled: appState.quotaCardProviders)
    }

    /// Every end of a read counts (`usageReadsFinished`), not the bucket
    /// count: a read that ends before the next update, or a refresh with as
    /// many buckets but other figures, must still redraw. The loading flag
    /// stays in too, so a retry of the same period shows loading blocks.
    private struct RebuildKey: Equatable {
        let filters: UsagePanelFilters
        let range: TimeRange
        let from: Date
        let to: Date
        let readsFinished: UInt
        let loading: Bool
        let account: UInt
        let presentation: Int
    }

    private var rebuildKey: RebuildKey {
        RebuildKey(
            filters: filters, range: appState.timeRange,
            from: appState.customRangeFrom, to: appState.customRangeTo,
            readsFinished: appState.usageReadsFinished, loading: appState.isLoadingData,
            account: appState.usageAccount,
            presentation: appState.modernPanel.presentation
        )
    }

    private var isFaded: Bool {
        if case .figures(_, faded: true) = figures { return true }
        return false
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .frame(height: ModernTheme.cardBodyHeight, alignment: .top)
            .onChange(of: rebuildKey, initial: true) { previous, current in
                if previous.filters.sources != current.filters.sources || previous.filters.hostnames != current.filters.hostnames {
                    activityRead = ActivityRead(report: nil, loading: appState.isLoadingActivity)
                }
                rebuild(from: previous, to: current)
            }
            .onChange(of: currentActivityRead) { _, latest in
                if !isFaded { activityRead = latest }
            }
    }

    private func rebuild(from previous: RebuildKey, to current: RebuildKey) {
        let now = preview.now ?? Date()
        let next = keeper.figures(appState, filters: filters, now: now)
        let periodChanged = previous.range != current.range ||
            (current.range == .custom && (previous.from != current.from || previous.to != current.to))
        let selectionChanged = periodChanged || previous.filters != current.filters
        let samePanel = previous.account == current.account && previous.presentation == current.presentation
        let allowsRoll = samePanel && !(preview.reduceMotion ?? reduceMotion)
        if !samePanel { rowSelection.presentation &+= 1 }
        if selectionChanged || !samePanel {
            rowSelection.revision &+= 1
            rowSelection.animates = allowsRoll
        }
        let rollsCost = updateCostRoll(selectionChanged: selectionChanged, allowsRoll: allowsRoll, next: next)
        figures = next
        switch figures {
        case .figures(let snapshot, faded: false):
            builtAt = now
            builtRange = appState.timeRange
            activityGrid = filters.models.isEmpty && !snapshot.series.isEmpty
                ? snapshot.grid
                : appState.activityPlotGrid(filters: filters, now: now)
            activityRead = currentActivityRead
        case .figures(_, faded: true):
            break  // the previous period's activity and slots stay with its figures
        case .loading, .unavailable:
            activityGrid = nil
            activityRead = currentActivityRead
        }
        if let report = preview.onShow {
            switch figures {
            case .loading: report(RecentUsageShown(kind: .loading, cost: nil))
            case .unavailable: report(RecentUsageShown(kind: .unavailable, cost: nil))
            case .figures(let snapshot, let faded):
                report(RecentUsageShown(kind: faded ? .faded : .figures, cost: snapshot.total.cost, rollsCost: rollsCost))
            }
        }
    }

    private func updateCostRoll(selectionChanged: Bool, allowsRoll: Bool, next: UsageFigures) -> Bool {
        guard allowsRoll, appState.modernPanel.hero == .cost else {
            costRollPending = false
            return false
        }
        if selectionChanged {
            costRollPending = visibleCost(in: figures) != nil
        }
        // An uncached selection keeps its roll until the read ends. A cached
        // selection consumes it now, even if the rounded amount stayed the same.
        if case .figures(_, faded: true) = next { return false }
        defer { costRollPending = false }
        guard costRollPending, let oldCost = visibleCost(in: figures), let newCost = visibleCost(in: next),
              oldCost != newCost else { return false }
        let units = appState.modernPanel.usage
        let oldText = RecentUsageNumber.cost(oldCost, units: units)
        let newText = RecentUsageNumber.cost(newCost, units: units)
        guard RecentUsageNumber.parts(oldText, dropsCentsFromHundred: true) !=
              RecentUsageNumber.parts(newText, dropsCentsFromHundred: true) else { return false }
        costRoll &+= 1
        return true
    }

    private func visibleCost(in figures: UsageFigures) -> Double? {
        guard case .figures(let snapshot, let faded) = figures,
              !faded || !snapshot.series.isEmpty else { return nil }
        return snapshot.total.cost
    }

    @ViewBuilder
    private var content: some View {
        let hero = appState.modernPanel.hero
        let units = appState.modernPanel.usage
        switch figures {
        case .loading:
            loading(hero)
        case .unavailable:
            // Nothing read for this period: 「—」, never zeros, and no curve.
            HStack(alignment: .top, spacing: 0) {
                RecentUsageNumbers(figures: RecentUsageFigures(total: nil, activity: activity?.summary, units: units),
                                   hero: hero, activity: activity, isEmpty: true, loadingActivity: activityRead.loading,
                                   rowSelection: rowSelection)
                RecentUsageLoadingPlot(showsLabel: false)
            }
        case .figures(let snapshot, let faded):
            let isEmpty = RecentUsageChart.isEmpty(hero, snapshot: snapshot, activity: activity)
            let figures = RecentUsageFigures(total: snapshot.total, activity: activity?.summary, units: units)
            if isEmpty && faded {
                loading(hero)
            } else {
                HStack(alignment: .top, spacing: 0) {
                    // 134r: the old figures fade while the new period loads.
                    RecentUsageNumbers(figures: figures, hero: hero, activity: activity, isEmpty: isEmpty,
                                       loadingActivity: activityRead.loading, isInteractive: !faded,
                                       costRoll: costRoll, rowSelection: rowSelection)
                        .opacity(faded ? 0.38 : 1)
                        .zIndex(1)
                    if isEmpty {
                        emptyMessage
                    } else if hero == .activeTime && activityRead.loading {
                        RecentUsageLoadingPlot(showsLabel: true)
                    } else {
                        RecentUsagePlot(chart: makeChart(snapshot, hero: hero, units: units), isFaded: faded,
                                        isLoading: faded, initialHover: preview.hoveredSlot)
                            .id(hero)
                    }
                }
            }
        }
    }

    /// 134q: gray blocks while the first figures are on their way.
    private func loading(_ hero: ChartMode) -> some View {
        HStack(alignment: .top, spacing: 0) {
            RecentUsageLoadingNumbers(hero: hero)
            RecentUsageLoadingPlot(showsLabel: true)
        }
    }

    /// The curve of the big number's metric. Active time is drawn over the
    /// slots of the usage it is filtered like (period, terminal and tool),
    /// so a model filter neither cuts its start nor hides it.
    private func makeChart(_ snapshot: UsageDisplaySnapshot, hero: ChartMode, units: UsagePanelState) -> RecentUsageChart {
        if hero == .activeTime {
            let grid = activityGrid ?? snapshot.grid
            return RecentUsageChart(activityGrid: grid, activity: RecentUsageChart.activity(activity, grid: grid),
                                    units: units, rolling: builtRange == .oneDay, now: builtAt)
        }
        return RecentUsageChart(snapshot: snapshot, metric: hero,
                                activity: RecentUsageChart.activity(activity, grid: snapshot.grid),
                                units: units, rolling: builtRange == .oneDay, now: builtAt)
    }

    /// 134s: 「暂无数据」 alone, where 「加载中」 sits (centered on the
    /// curve's area, 134q), so a read that ends empty swaps the words in
    /// place. No axis and no second line (maintainer 2026-11-28: 选 A，去掉
    /// 说明句; the design put the words at the top left in 13 pt medium, with
    /// a line for new users under them).
    private var emptyMessage: some View {
        VStack(spacing: RecentUsagePlotLayout.spacing) {
            Text("暂无数据")
                .font(ModernTheme.text(13))
                .foregroundStyle(ModernTheme.secondaryText)
                .frame(maxWidth: .infinity)
                .frame(height: RecentUsagePlotLayout.curveHeight)
            Color.clear.frame(height: RecentUsagePlotLayout.axisHeight)
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Numbers (left column)

/// The big number with its caption on top and the small rows at the bottom,
/// level with the curve's axis (134a, 134l–134p): the two other metrics,
/// then AI 工时. Clicking the big number switches its unit; clicking a
/// metric's row makes it the big number. AI 工时 is only a figure.
private struct RecentUsageNumbers: View {
    @Environment(AppState.self) private var appState
    @Environment(\.recentUsagePreview) private var preview
    let figures: RecentUsageFigures
    let hero: ChartMode
    let activity: ActivityReport?
    let isEmpty: Bool
    let loadingActivity: Bool
    var isInteractive = true
    var costRoll = 0
    var rowSelection = RecentUsageRowSelection()

    @State private var heroHovered = false
    @State private var activityHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                heroButton.zIndex(1)
                Text(RecentUsageFigures.label(hero))
                    .font(ModernTheme.text(11))
                    .foregroundStyle(ModernTheme.secondaryText)
                    .frame(height: 18)
            }
            Spacer(minLength: 0)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(RecentUsageFigures.rows(besides: hero), id: \.self) { row in
                    self.row(row).zIndex(row == .metric(.activeTime) ? 1 : 0)
                }
            }
        }
        .frame(width: ModernTheme.leadingColumnWidth, height: ModernTheme.cardBodyHeight, alignment: .topLeading)
        .onAppear {
            heroHovered = preview.heroHovered
            activityHovered = preview.activityHovered
        }
        .onChange(of: RecentUsageActivityShown(active: activityValue, work: workValue), initial: true) { _, shown in
            preview.onActivityNumbers?(shown)
        }
    }

    private var heroButton: some View {
        let value = number(hero)
        return Button {
            appState.modernPanel.usage.toggleHeroUnit()
        } label: {
            Group {
                if let value {
                    RecentUsageBigNumber(
                        parts: RecentUsageNumber.parts(value, dropsCentsFromHundred: hero == .cost),
                        isMuted: isEmpty,
                        cost: hero == .cost ? figures.total?.cost : nil,
                        costRoll: costRoll
                    )
                } else {
                    RecentUsageHeroPlaceholder()
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isInteractive || hero == .activeTime && activity == nil)
        .onHover { inside in if isInteractive { heroHovered = inside } }
        .overlay(alignment: .topLeading) {
            if heroHovered, let lines = heroHoverLines {
                RecentUsageHoverBlock(primary: lines.primary, secondary: lines.secondary)
                    .fixedSize()
                    .offset(x: -2, y: 47)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityLabel("\(RecentUsageFigures.label(hero)) \(value ?? "加载中")")
    }

    /// A missing value draws a loading block. A finished read can show 「—」.
    private var activityValue: String? {
        loadingActivity ? nil : figures.text(.activeTime)
    }

    /// AI 工时 comes with active time, in the same read: the same rule.
    private var workValue: String? {
        loadingActivity ? nil : figures.text(.workTime)
    }

    private func number(_ metric: ChartMode) -> String? {
        metric == .activeTime ? activityValue : figures.text(metric)
    }

    /// The hover over active time: average concurrency, or why it is
    /// missing. AI 工时 is a row of its own.
    private var activityHelp: String? {
        guard let help = activity?.panelHelp, !help.isEmpty else { return nil }
        return help
    }

    /// 134p: the exact figure and what a click does; for active time, the
    /// line above.
    private var heroHoverLines: (primary: String?, secondary: String?)? {
        if hero == .activeTime {
            return activityHelp.map { (nil, $0) }
        }
        guard !isEmpty, let exact = figures.exactText(hero) else { return nil }
        return (exact, figures.unitHint(hero))
    }

    @ViewBuilder
    private func row(_ row: RecentUsageRow) -> some View {
        switch row {
        case .metric(let metric):
            Button {
                appState.modernPanel.hero = metric
            } label: {
                rowLabel(row, value: number(metric))
            }
            .buttonStyle(.plain)
            .disabled(!isInteractive)
            .overlay(alignment: .bottomLeading) {
                if metric == .activeTime, activityHovered, let help = activityHelp {
                    RecentUsageHoverBlock(primary: nil, secondary: help)
                        .fixedSize()
                        .offset(x: -2, y: -22)
                        .allowsHitTesting(false)
                }
            }
            .onHover { inside in
                if metric == .activeTime, isInteractive { activityHovered = inside }
            }
        case .workTime:
            // Not a metric the big number can take: nothing to click.
            rowLabel(row, value: workValue)
        }
    }

    private func rowLabel(_ row: RecentUsageRow, value: String?) -> some View {
        let amount: Double? = switch row {
        case .metric(.token): figures.total.map { Double($0.totalTokens) }
        case .metric(.activeTime): figures.activity.map { Double($0.activeSeconds) }
        case .workTime: figures.activity.map { Double($0.workSeconds) }
        case .metric(.cost): nil
        }
        return RecentUsageRowLabel(row: row, value: value, amount: amount,
                                   selection: isInteractive ? rowSelection : nil, isMuted: isEmpty)
            .id(rowSelection.presentation)
    }
}

/// 「$41.20」 as drawn: the sign at 22 pt and 50 %, the integer at 44 pt,
/// the decimals and units at 22 pt and 62 %, JetBrains Mono Light. Muted
/// (134s) is all at 30 %.
private struct RecentUsageBigNumber: View {
    let parts: [RecentUsageNumberPart]
    var isMuted = false
    var cost: Double?
    var costRoll = 0

    var body: some View {
        Group {
            if let cost {
                RecentUsageNumberText(text: costText, row: .metric(.cost))
                    .recentUsageRoll(amount: cost, trigger: costRoll)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                        piece(part, next: index + 1 < parts.count ? parts[index + 1] : nil)
                    }
                }
            }
        }
        .foregroundStyle(isMuted ? ModernTheme.text.opacity(0.3) : ModernTheme.text)
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        // CSS line-height 1: a 44 pt box with the baseline where the browser
        // puts it, not the font's taller natural line.
        .frame(height: 58)
        .padding(.vertical, -7)
    }

    /// One Text lays out both versions of the amount during the roll, including
    /// the decimal point and cents that can appear when the integer shrinks.
    private var costText: Text {
        let small = ModernTheme.mono(22, .light)
        let secondary = isMuted ? ModernTheme.text.opacity(0.3) : ModernTheme.secondaryText
        return parts.reduce(Text(verbatim: "")) { amount, part in
            let run = Text(verbatim: part.text)
            let styled: Text
            switch part.role {
            case .symbol:
                styled = run.font(small)
                    .foregroundStyle(isMuted ? ModernTheme.text.opacity(0.3) : ModernTheme.tertiaryText)
                    .tracking(1)
            case .integer:
                styled = run.font(ModernTheme.mono(44, .light)).tracking(-2.64)
            case .fraction:
                let dot = Text(verbatim: ".").tracking(-3)
                let cents = run.tracking(-1.1)
                styled = Text("\(dot)\(cents)").font(small).foregroundStyle(secondary)
            case .unit:
                styled = run.font(small).foregroundStyle(secondary)
            }
            return Text("\(amount)\(styled)")
        }
    }

    @ViewBuilder
    private func piece(_ part: RecentUsageNumberPart, next: RecentUsageNumberPart?) -> some View {
        let small = ModernTheme.mono(22, .light)
        switch part.role {
        case .symbol:
            Text(part.text)
                .font(small)
                .foregroundStyle(isMuted ? ModernTheme.text.opacity(0.3) : ModernTheme.tertiaryText)
                .padding(.trailing, 1)
        case .integer:
            Text(part.text)
                .font(ModernTheme.mono(44, .light))
                .tracking(-2.64)
        case .fraction:
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(".").padding(.leading, -3).padding(.trailing, -4)
                Text(part.text).tracking(-1.1)
            }
            .font(small)
            .foregroundStyle(isMuted ? ModernTheme.text.opacity(0.3) : ModernTheme.secondaryText)
        case .unit:
            Text(part.text)
                .font(small)
                .foregroundStyle(isMuted ? ModernTheme.text.opacity(0.3) : ModernTheme.secondaryText)
                .padding(.leading, 2)
                .padding(.trailing, next?.role == .integer ? 7 : 0)
        }
    }
}

private extension View {
    func recentUsageRoll(amount: Double?, trigger: some Equatable, animated: Bool = true) -> some View {
        contentTransition(amount.map { .numericText(value: $0) } ?? .identity)
            .animation(animated ? .easeInOut(duration: 0.28) : nil, value: trigger)
            .transaction { $0.animation = nil }
    }
}

private struct RecentUsageNumberText: View {
    @Environment(\.contentTransition) private var transition
    @Environment(\.recentUsagePreview) private var preview
    let text: Text
    let row: RecentUsageRow

    var body: some View {
        if let report = preview.onNumberTransition {
            text.transaction { [transition] in report(row, transition, $0.animation) }
        } else {
            text
        }
    }
}

/// A period or filter selection may receive usage and activity in separate updates.
private struct RecentUsageRowSelection: Equatable {
    var revision = 0
    var presentation = 0  // reset the row's history on a real open or account change
    var animates = false
}

/// A small row: 11 pt label in a 36 pt column, the value at 13 pt. A row
/// that can be clicked lights its label under the pointer.
private struct RecentUsageRowLabel: View {
    let row: RecentUsageRow
    let value: String?
    let amount: Double?
    let selection: RecentUsageRowSelection?
    var isMuted = false
    private var isClickable: Bool { row != .workTime }

    private struct Reading: Equatable {
        let text: String
        let amount: Double?
        let selection: RecentUsageRowSelection
    }
    @State private var previous: Reading?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.recentUsagePreview) private var preview
    @State private var isHovered = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: 10) {
            Text(RecentUsageFigures.rowLabel(row))
                .font(ModernTheme.text(11))
                .foregroundStyle(isHovered && isEnabled && isClickable ? ModernTheme.text : ModernTheme.secondaryText)
                // 「AI 工时」 is half a point wider than the column: it runs
                // into the gap rather than truncating, and every value stays
                // on the design's column.
                .fixedSize()
                .frame(width: 36, alignment: .leading)
            number
        }
        .frame(height: 18)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
    }

    @ViewBuilder private var number: some View {
        if let value {
            let reading = selection.map { Reading(text: value, amount: amount, selection: $0) }
            let rolls = selection?.animates == true && selection != previous?.selection &&
                previous?.amount != nil && amount != nil && previous?.text != value &&
                !(preview.reduceMotion ?? reduceMotion)
            RecentUsageWords(value, spacing: 4.5, row: row)
                .font(ModernTheme.mono(13, .medium))
                .foregroundStyle(isMuted ? ModernTheme.secondaryText : ModernTheme.text)
                .lineLimit(1)
                .recentUsageRoll(amount: amount, trigger: value, animated: rolls)
                .onChange(of: reading, initial: true) { _, next in
                    if let next { previous = next }
                }
        } else {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(ModernTheme.placeholder)
                .frame(width: 42, height: 10)
                .accessibilityLabel("加载中")
                .onAppear { previous = nil }
        }
    }
}

/// Words set closer than the font's own space, like the design's negative
/// `word-spacing` on 「3h 12m」 and 「昨天 21:00」.
struct RecentUsageWords: View {
    let words: [String]
    let spacing: CGFloat

    let row: RecentUsageRow?

    init(_ text: String, spacing: CGFloat, row: RecentUsageRow? = nil) {
        self.row = row
        words = text.split(separator: " ").map(String.init)
        self.spacing = spacing
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: spacing) {
            ForEach(Array(words.enumerated()), id: \.offset) { _, word in
                if let row {
                    RecentUsageNumberText(text: Text(word), row: row)
                } else {
                    Text(word)
                }
            }
        }
    }
}

/// The dark block a hover shows over a number (134p): the exact figure,
/// then a note in the secondary color.
struct RecentUsageHoverBlock: View {
    let primary: String?
    let secondary: String?

    var body: some View {
        HStack(spacing: 10) {
            if let primary {
                Text(primary)
                    .font(ModernTheme.mono(11, .medium))
                    .foregroundStyle(ModernTheme.text)
            }
            if let secondary {
                Text(secondary)
                    .font(ModernTheme.text(11))
                    .foregroundStyle(ModernTheme.secondaryText)
            }
        }
        .frame(height: 16)
        .padding(.horizontal, 9)
        .padding(.top, 5)
        .padding(.bottom, 6)
        .background(RecentUsageBlockBackground(cornerRadius: 7))
    }
}

/// `linear-gradient(#2A2E34, #22262B)`, an 8 % top highlight, a soft drop
/// shadow and a 1 pt dark rim: the menus' and hover blocks' surface.
struct RecentUsageBlockBackground: View {
    var cornerRadius: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        shape
            .fill(LinearGradient(colors: [RecentUsageStyle.blockTop, RecentUsageStyle.blockBottom],
                                 startPoint: .top, endPoint: .bottom))
            .overlay {
                shape.strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
                    .mask(alignment: .top) {
                        LinearGradient(colors: [.white, .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: cornerRadius)
                    }
            }
            .shadow(color: .black.opacity(0.5), radius: 11, y: 8)
            .overlay { shape.inset(by: -1).strokeBorder(Color.black.opacity(0.45), lineWidth: 1) }
    }
}

// MARK: - Curve (right column)

/// The right column fills the card body: the curve, 2 pt, the axis labels,
/// which sit level with the last small row on the left.
///
/// Inside the curve's area the peak's label has a band of its own at the top
/// and the dashed peak line runs under it, across the whole width; the curve
/// stays below that line, so a peak at the far left never runs through the
/// label (outside-the-plot labels, as in Apple's Health and Stocks charts).
enum RecentUsagePlotLayout {
    static let axisHeight: CGFloat = 18
    static let spacing: CGFloat = 2
    static let curveHeight = ModernTheme.cardBodyHeight - spacing - axisHeight
    /// The peak's label: 11 pt figures on a 12 pt line, 2 pt from the top.
    static let labelTop: CGFloat = 2
    static let labelHeight: CGFloat = 12
    static var labelBottom: CGFloat { labelTop + labelHeight }
    /// The hover marker's radius (8 pt circle), the largest mark drawn on the
    /// curve's points.
    static let markerRadius: CGFloat = 4
    static let endDotRadius: CGFloat = 3
    /// The dashed line's middle, where the peak sits: one marker radius under
    /// the label, so neither the curve, its end dot nor the hover marker
    /// reaches the label. Half a point puts the 1 pt line on whole points.
    static let peakY = labelBottom + markerRadius + 0.5

    static func endDot(at last: CGPoint) -> CGRect {
        CGRect(origin: last, size: .zero).insetBy(dx: -endDotRadius, dy: -endDotRadius)
    }

    /// A value's height in a curve area `height` tall: the peak on the dashed
    /// line, zero half the stroke over the bottom edge.
    static func y(_ value: Double, peak: Double, height: CGFloat) -> CGFloat {
        let zero = height - 1.5
        guard peak > 0 else { return zero }
        return zero - CGFloat(value / peak) * (zero - peakY)
    }

    /// Where the one-line hover block (134b, 134c) goes: centered 10 pt above
    /// its point, inside the plot (12 pt may hang off the left); 10 pt below
    /// the point instead when above would leave the top by more than 6 pt or
    /// cover the peak's label (`peakLabel`, `.null` when none is drawn).
    static func lineTooltipOrigin(pointX: CGFloat, pointY: CGFloat, size: CGSize, width: CGFloat,
                                  peakLabel: CGRect) -> CGPoint {
        let x = min(max(pointX - size.width / 2, -12), width - size.width)
        let above = pointY - 10 - size.height
        let coversLabel = CGRect(x: x, y: above, width: size.width, height: size.height).intersects(peakLabel)
        return CGPoint(x: x, y: above < -6 || coversLabel ? pointY + 10 : above)
    }
}

/// The curve (134a–134d): the peak's label at the top, the dashed peak line
/// under it, the filled curve with its end dot, two ticks, and the axis
/// labels below. The pointer snaps to a slot and shows its figures (134b,
/// 134c, 134l).
private struct RecentUsagePlot: View {
    let chart: RecentUsageChart
    var isFaded = false
    var isLoading = false
    var initialHover: Int?

    @State private var hovered: Int?
    @State private var peakLabelWidth: CGFloat = 0
    private let height = RecentUsagePlotLayout.curveHeight

    /// The peak's label as drawn, for the hover block to keep clear of.
    private var peakLabelFrame: CGRect {
        guard chart.hasKnownPoints else { return .null }
        return CGRect(x: 0, y: RecentUsagePlotLayout.labelTop,
                      width: peakLabelWidth, height: RecentUsagePlotLayout.labelHeight)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RecentUsagePlotLayout.spacing) {
            GeometryReader { proxy in
                let width = proxy.size.width
                ZStack(alignment: .topLeading) {
                    // 134r: only the old curve stays, faded, under 「加载中」.
                    RecentUsageCurve(chart: chart, plotSize: CGSize(width: width, height: height))
                        .opacity(isFaded ? 0.3 : 1)
                    if !isFaded, chart.hasKnownPoints {
                        peakLine(width: width)
                        ForEach(Array(chart.ticks.enumerated()), id: \.offset) { _, tick in
                            Rectangle()
                                .fill(ModernTheme.text.opacity(0.2))
                                .frame(width: 1, height: 4)
                                .offset(x: (tick.x * width).rounded(), y: height - 4)
                        }
                    }
                    if !isFaded, let hovered, hovered < chart.hoverPoints.count {
                        marker(hovered, width: width)
                    }
                    if isLoading {
                        RecentUsageLoadingLabel()
                            .frame(width: width, height: height)
                    }
                }
                .frame(width: width, height: height, alignment: .topLeading)
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    guard !isFaded else { return }
                    switch phase {
                    case .active(let location):
                        hovered = nearest(location.x / max(1, width))
                    case .ended:
                        hovered = nil
                    }
                }
            }
            .frame(height: height)
            axis.opacity(isFaded ? 0.3 : 1)
        }
        .frame(maxWidth: .infinity)
        .onAppear { hovered = initialHover }
    }

    private func nearest(_ x: Double) -> Int? {
        chart.hoverPoints.indices.min { abs(chart.hoverPoints[$0].x - x) < abs(chart.hoverPoints[$1].x - x) }
    }

    /// The peak's label in its band at the top left, and the dashed line
    /// under it at the peak's height, edge to edge.
    private func peakLine(width: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            Text(chart.peakLabel)
                .font(ModernTheme.mono(11))
                .foregroundStyle(ModernTheme.secondaryText)
                .frame(height: RecentUsagePlotLayout.labelHeight)
                .fixedSize()
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { peakLabelWidth = $0 }
                .offset(y: RecentUsagePlotLayout.labelTop)
            Line()
                .stroke(ModernTheme.text.opacity(0.12), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                .frame(width: width, height: 1)
                .offset(y: RecentUsagePlotLayout.peakY - 0.5)
        }
    }

    private struct Line: Shape {
        func path(in rect: CGRect) -> Path {
            Path { path in
                path.move(to: CGPoint(x: rect.minX, y: rect.midY))
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            }
        }
    }

    /// 9:00 … 11:00 … 13:00 … 现在.
    private var axis: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                RecentUsageWords(chart.startLabel, spacing: 4.4)
                    .font(ModernTheme.mono(11))
                    .foregroundStyle(ModernTheme.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ForEach(Array((isFaded ? [] : chart.ticks).enumerated()), id: \.offset) { _, tick in
                    Text(tick.label)
                        .font(ModernTheme.mono(11))
                        .foregroundStyle(ModernTheme.secondaryText)
                        .fixedSize()
                        .frame(width: 80)
                        .offset(x: tick.x * proxy.size.width - 40)
                }
                // 「现在」 and 「今天」 stand out; a past last day reads like the others.
                let isPresent = chart.endLabel.first?.isNumber != true
                Text(chart.endLabel)
                    .font(isPresent ? ModernTheme.text(11, .medium) : ModernTheme.mono(11))
                    .foregroundStyle(isPresent ? ModernTheme.text : ModernTheme.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .frame(height: RecentUsagePlotLayout.axisHeight)
            .lineLimit(1)
        }
        .frame(height: RecentUsagePlotLayout.axisHeight)
    }

    @ViewBuilder
    private func marker(_ index: Int, width: CGFloat) -> some View {
        let point = chart.hoverPoints[index]
        let x = point.x * width
        let y = RecentUsagePlotLayout.y(point.value, peak: chart.peak, height: height)
        // An unknown slot has no point on the curve: only its 「—」.
        if point.isKnown {
            Rectangle()
                .fill(ModernTheme.text.opacity(0.3))
                .frame(width: 1, height: max(0, height - y))
                .offset(x: x - 0.5, y: y)
            let radius = RecentUsagePlotLayout.markerRadius
            Circle()
                .fill(RecentUsageStyle.markerFill)
                .overlay(Circle().strokeBorder(RecentUsageStyle.ink, lineWidth: 1.5))
                .frame(width: 2 * radius, height: 2 * radius)
                .offset(x: x - radius, y: y - radius)
        }
        if index < chart.tooltips.count {
            RecentUsageTooltipView(tooltip: chart.tooltips[index], pointX: x, pointY: y, width: width,
                                   peakLabel: peakLabelFrame)
        }
    }
}

/// The filled curve: a monotone cubic through the slot points (it never
/// overshoots below zero or above the peak, so it stays under the peak
/// line), a gradient under it, a 1.5 pt stroke, the baseline and the end dot.
private struct RecentUsageCurve: View {
    let chart: RecentUsageChart
    let plotSize: CGSize

    var body: some View {
        Canvas { context, _ in
            let size = plotSize
            let points = chart.curve.map {
                CGPoint(x: $0.x * size.width,
                        y: RecentUsagePlotLayout.y($0.value, peak: chart.peak, height: size.height))
            }
            var baseline = Path()
            baseline.move(to: CGPoint(x: 0, y: size.height - 0.5))
            baseline.addLine(to: CGPoint(x: size.width, y: size.height - 0.5))
            context.stroke(baseline, with: .color(RecentUsageStyle.ink.opacity(0.14)), lineWidth: 1)
            guard let first = points.first, let last = points.last else { return }

            let line = Self.monotonePath(points)
            var fill = line
            fill.addLine(to: CGPoint(x: last.x, y: size.height))
            fill.addLine(to: CGPoint(x: first.x, y: size.height))
            fill.closeSubpath()
            let top = points.map(\.y).min() ?? 0
            context.fill(fill, with: .linearGradient(
                Gradient(colors: [RecentUsageStyle.ink.opacity(0.28), RecentUsageStyle.ink.opacity(0.02)]),
                startPoint: CGPoint(x: 0, y: top), endPoint: CGPoint(x: 0, y: size.height)
            ))
            context.stroke(line, with: .color(RecentUsageStyle.ink.opacity(0.92)),
                           style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            let dot = RecentUsagePlotLayout.endDot(at: last)
            context.fill(Path(ellipseIn: dot), with: .color(RecentUsageStyle.ink))
        }
        // Give the ink room outside the data bounds, even when the last slot is zero.
        .frame(width: plotSize.width + RecentUsagePlotLayout.endDotRadius,
               height: plotSize.height + RecentUsagePlotLayout.endDotRadius)
    }

    /// Fritsch–Carlson monotone cubic (the design's `pchip`) as Bézier segments.
    static func monotonePath(_ points: [CGPoint]) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)
        guard points.count > 1 else { return path }
        let count = points.count
        var slopes = [CGFloat](repeating: 0, count: count - 1)
        for index in 0..<(count - 1) {
            let dx = points[index + 1].x - points[index].x
            slopes[index] = dx == 0 ? 0 : (points[index + 1].y - points[index].y) / dx
        }
        var tangents = [CGFloat](repeating: 0, count: count)
        tangents[0] = slopes[0]
        tangents[count - 1] = slopes[count - 2]
        for index in 1..<(count - 1) {
            let left = slopes[index - 1], right = slopes[index]
            if left * right <= 0 {
                tangents[index] = 0
            } else {
                let h0 = points[index].x - points[index - 1].x
                let h1 = points[index + 1].x - points[index].x
                let w0 = 2 * h1 + h0, w1 = h1 + 2 * h0
                tangents[index] = (w0 + w1) / (w0 / left + w1 / right)
            }
        }
        for index in 0..<(count - 1) {
            let p0 = points[index], p1 = points[index + 1]
            let h = (p1.x - p0.x) / 3
            path.addCurve(to: p1,
                          control1: CGPoint(x: p0.x + h, y: p0.y + tangents[index] * h),
                          control2: CGPoint(x: p1.x - h, y: p1.y - tangents[index + 1] * h))
        }
        return path
    }
}

/// The hover content over the curve: a one-line pill centered above the
/// point (134b, 134c), or a small table beside it (134l).
private struct RecentUsageTooltipView: View {
    let tooltip: RecentUsageTooltip
    let pointX: CGFloat
    let pointY: CGFloat
    let width: CGFloat
    let peakLabel: CGRect
    @State private var size: CGSize = .zero

    var body: some View {
        content
            .fixedSize()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .offset(origin)
            .allowsHitTesting(false)
    }

    private var origin: CGSize {
        switch tooltip {
        case .line:
            let origin = RecentUsagePlotLayout.lineTooltipOrigin(pointX: pointX, pointY: pointY, size: size,
                                                                 width: width, peakLabel: peakLabel)
            return CGSize(width: origin.x, height: origin.y)
        case .table:
            let x = pointX > width / 2 ? pointX - 14 - size.width : pointX + 14
            return CGSize(width: x, height: -4)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch tooltip {
        case .line(let period, let value):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                RecentUsageWords(period, spacing: 4.4)
                    .font(ModernTheme.mono(11))
                    .foregroundStyle(ModernTheme.secondaryText)
                Text(value)
                    .font(ModernTheme.mono(11, .medium))
                    .foregroundStyle(ModernTheme.text)
            }
            .frame(height: 22)
            .padding(.horizontal, 8)
            .background(RecentUsageBlockBackground(cornerRadius: 6))
        case .table(let period, let rows):
            VStack(alignment: .leading, spacing: 2) {
                Text(period)
                    .font(ModernTheme.mono(11, .medium))
                    .foregroundStyle(ModernTheme.text)
                    .frame(height: 16)
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        GridRow {
                            Text(row.label)
                                .font(ModernTheme.text(11))
                                .foregroundStyle(ModernTheme.secondaryText)
                            Text(row.value)
                                .font(ModernTheme.mono(11))
                                .foregroundStyle(ModernTheme.text)
                                .gridColumnAlignment(.trailing)
                        }
                        .frame(height: 16)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 7)
            .padding(.bottom, 8)
            .background(RecentUsageBlockBackground(cornerRadius: 8))
        }
    }
}

// MARK: - Loading (134q, 134r)

/// The spinner and 「加载中」, centered on the curve.
private struct RecentUsageLoadingLabel: View {
    var body: some View {
        HStack(spacing: 6) {
            ModernSpinner(size: 12)
            Text("加载中")
                .font(ModernTheme.text(11))
                .foregroundStyle(ModernTheme.secondaryText)
        }
    }
}

/// 134q: gray blocks where the numbers will be.
private struct RecentUsageHeroPlaceholder: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(ModernTheme.placeholder)
            .frame(width: 108, height: 32)
            .padding(.bottom, 5)
            .frame(height: 44, alignment: .bottom)
    }
}

private struct RecentUsageLoadingNumbers: View {
    let hero: ChartMode

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                RecentUsageHeroPlaceholder()
                Text(RecentUsageFigures.label(hero))
                    .font(ModernTheme.text(11))
                    .foregroundStyle(ModernTheme.secondaryText)
                    .frame(height: 18)
            }
            Spacer(minLength: 0)
            ForEach(Array(RecentUsageFigures.rows(besides: hero).enumerated()), id: \.offset) { index, row in
                HStack(spacing: 10) {
                    Text(RecentUsageFigures.rowLabel(row))
                        .font(ModernTheme.text(11))
                        .foregroundStyle(ModernTheme.secondaryText)
                        .fixedSize()
                        .frame(width: 36, alignment: .leading)
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(ModernTheme.placeholder)
                        .frame(width: index == 0 ? 50 : 42, height: 10)
                }
                .frame(height: 18)
            }
        }
        .frame(width: ModernTheme.leadingColumnWidth, height: ModernTheme.cardBodyHeight, alignment: .topLeading)
    }
}

/// 134q: the baseline and 「加载中」 where the curve will be; after a read
/// that brought nothing, only the baseline.
private struct RecentUsageLoadingPlot: View {
    let showsLabel: Bool

    var body: some View {
        VStack(spacing: RecentUsagePlotLayout.spacing) {
            ZStack(alignment: .bottom) {
                Rectangle()
                    .fill(ModernTheme.text.opacity(0.08))
                    .frame(height: 1)
                if showsLabel {
                    RecentUsageLoadingLabel()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: RecentUsagePlotLayout.curveHeight, alignment: .bottom)
            Color.clear.frame(height: RecentUsagePlotLayout.axisHeight)
        }
        .frame(maxWidth: .infinity)
    }
}
