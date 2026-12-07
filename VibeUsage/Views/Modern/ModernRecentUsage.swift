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
    @Entry var recentUsagePeakLabel = CGRect.null
}

private struct PeakLabelPreference: PreferenceKey {
    static let defaultValue = CGRect.null
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if !next.isNull { value = next }
    }
}

private extension ModernTheme {
    var fillTop: Color { ink.opacity(self == .light ? 0.16 : 0.28) }
    var fillBottom: Color { ink.opacity(self == .light ? 0 : 0.02) }
    var markerFill: Color { self == .light ? .white : Color(settingsHex: 0x1B1E23) }
}

/// Four equally spaced figures and the full-width curve share a filtered snapshot.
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
    @Environment(\.modernTheme) private var theme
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
    @State private var peakLabel = CGRect.null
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
            .frame(height: RecentUsageStripLayout.bodyHeight, alignment: .top)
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
        let now = preview.now ?? appState.usageNow()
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
        guard RecentUsageNumber.bigCost(oldCost, units: units) !=
              RecentUsageNumber.bigCost(newCost, units: units) else { return false }
        costRoll &+= 1
        return true
    }

    private func visibleCost(in figures: UsageFigures) -> Double? {
        guard case .figures(let snapshot, let faded) = figures,
              !faded || !snapshot.series.isEmpty else { return nil }
        return snapshot.total.cost
    }

    /// The curve of the big number's metric. Active time is drawn over the
    /// slots of the usage it is filtered like (period, terminal and tool),
    /// so a model filter neither cuts its start nor hides it.
    private func makeChart(_ snapshot: UsageDisplaySnapshot, hero: RecentUsageMetric, units: UsagePanelState) -> RecentUsageChart {
        if hero == .activeTime {
            let grid = activityGrid ?? snapshot.grid
            return RecentUsageChart(activityGrid: grid, activity: RecentUsageChart.activity(activity, grid: grid),
                                    units: units, rolling: builtRange == .oneDay, now: builtAt)
        }
        return RecentUsageChart(snapshot: snapshot, metric: hero,
                                activity: RecentUsageChart.activity(activity, grid: snapshot.grid),
                                units: units, rolling: builtRange == .oneDay, now: builtAt)
    }

    private func stripValues(_ figures: RecentUsageFigures?, hero: RecentUsageMetric, isEmpty: Bool = false,
                              usageEmpty: Bool = false, faded: Bool = false) -> RecentUsageStripValues {
        var numbers = RecentUsageStripValues(hero: hero, isEmpty: isEmpty, faded: faded)
        guard let figures else { return numbers }
        numbers.usageEmpty = usageEmpty
        numbers.activeEmpty = RecentUsageChart.activeEmpty(activity)
        numbers.selection = rowSelection
        numbers.costRoll = costRoll
        numbers.amounts[.cost] = figures.total?.cost
        numbers.amounts[.token] = figures.total.map { Double($0.totalTokens) }
        numbers.amounts[.cached] = figures.total.map { Double($0.cached) }
        numbers.amounts[.activeTime] = figures.activity.map { Double($0.activeSeconds) }
        numbers.cost = figures.text(.cost)
        numbers.token = figures.text(.token)
        numbers.cached = figures.text(.cached)
        if !activityRead.loading {
            numbers.active = figures.text(.activeTime)
            numbers.work = figures.text(RecentUsageRow.workTime)
            numbers.exactActive = figures.activity.map { RecentUsageNumber.exactDuration($0.activeSeconds) }
        }
        if let help = activity?.panelHelp, !help.isEmpty { numbers.activityHelp = help }
        if hero != .activeTime, !isEmpty {
            numbers.exactHero = figures.exactText(hero)
            numbers.heroHint = figures.unitHint(hero)
        }
        return numbers
    }

    private var stripValues: RecentUsageStripValues {
        let hero = appState.modernPanel.hero
        let units = appState.modernPanel.usage
        switch figures {
        case .loading:
            return stripValues(nil, hero: hero)
        case .unavailable:
            return stripValues(RecentUsageFigures(total: nil, activity: activity?.summary, units: units),
                               hero: hero, isEmpty: true, usageEmpty: true)
        case .figures(let snapshot, let faded):
            let empty = RecentUsageChart.isEmpty(hero, snapshot: snapshot, activity: activity)
            if empty && faded { return stripValues(nil, hero: hero) }
            return stripValues(RecentUsageFigures(total: snapshot.total, activity: activity?.summary, units: units),
                               hero: hero, isEmpty: empty, usageEmpty: RecentUsageChart.usageEmpty(snapshot), faded: faded)
        }
    }

    private var content: some View {
        let numbers = stripValues
        return VStack(alignment: .leading, spacing: RecentUsageStripLayout.stripGap) {
            RecentUsageStrip(numbers: numbers)
                .environment(\.recentUsagePeakLabel, peakLabel)
                .opacity(numbers.faded ? 0.38 : 1)
                .zIndex(1)
            plot(numbers)
        }
        .padding(.top, RecentUsageStripLayout.stripTop)
        .onPreferenceChange(PeakLabelPreference.self) { peakLabel = $0 }
        .onChange(of: RecentUsageActivityShown(active: numbers.active, work: numbers.work), initial: true) { _, shown in
            if case .loading = figures { return }
            preview.onActivityNumbers?(shown)
        }
    }

    @ViewBuilder private func plot(_ numbers: RecentUsageStripValues) -> some View {
        switch figures {
        case .loading:
            RecentUsageLoadingPlot(showsLabel: true)
        case .unavailable:
            RecentUsageLoadingPlot(showsLabel: false)
        case .figures(let snapshot, let faded):
            if numbers.cost == nil || (numbers.hero == .activeTime && activityRead.loading) {
                RecentUsageLoadingPlot(showsLabel: true)
            } else if numbers.isEmpty {
                emptyMessage
            } else {
                RecentUsagePlot(chart: makeChart(snapshot, hero: numbers.hero, units: appState.modernPanel.usage),
                                isFaded: faded, isLoading: faded, initialHover: preview.hoveredSlot)
                    .id(numbers.hero)
            }
        }
    }
    private var emptyMessage: some View {
        VStack(spacing: RecentUsagePlotLayout.spacing) {
            Text("暂无数据")
                .font(ModernTheme.text(13))
                .foregroundStyle(theme.secondaryText)
                .frame(maxWidth: .infinity)
                .frame(height: RecentUsagePlotLayout.curveHeight)
            Color.clear.frame(height: RecentUsagePlotLayout.axisHeight)
        }
        .frame(maxWidth: .infinity)
    }
}
extension View {
    func recentUsageRoll(amount: Double?, trigger: some Equatable, animated: Bool = true) -> some View {
        contentTransition(amount.map { .numericText(value: $0) } ?? .identity)
            .animation(animated ? .easeInOut(duration: 0.28) : nil, value: trigger)
            .transaction { $0.animation = nil }
    }
}

struct RecentUsageNumberText: View {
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
struct RecentUsageRowSelection: Equatable {
    var revision = 0
    var presentation = 0  // reset the row's history on a real open or account change
    var animates = false
}

struct RecentUsageWords: View {
    let words: [Substring]
    let spacing: CGFloat
    init(_ text: String, spacing: CGFloat) {
        words = text.split(separator: " ")
        self.spacing = spacing
    }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: spacing) {
            ForEach(Array(words.enumerated()), id: \.offset) { _, word in Text(verbatim: String(word)) }
        }
    }
}
/// The dark block a hover shows over a number (134p): the exact figure,
/// then a note in the secondary color.
struct RecentUsageHoverBlock: View {
    @Environment(\.modernTheme) private var theme
    let primary: String?
    let secondary: String?

    var body: some View {
        HStack(spacing: 10) {
            if let primary {
                Text(primary)
                    .font(ModernTheme.mono(11, .medium))
                    .foregroundStyle(theme.text)
            }
            if let secondary {
                Text(secondary)
                    .font(ModernTheme.text(11))
                    .foregroundStyle(theme.secondaryText)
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
    @Environment(\.modernTheme) private var theme
    var cornerRadius: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if theme == .light {
            shape.fill(Color.white)
                .shadow(color: theme.text.opacity(0.08), radius: 4, y: 3)
                .shadow(color: theme.text.opacity(0.16), radius: 18, y: 14)
                .background { shape.inset(by: -1).fill(theme.text.opacity(0.1)) }
        } else {
            darkBlock(shape)
        }
    }

    private func darkBlock(_ shape: RoundedRectangle) -> some View {
        shape
            .fill(LinearGradient(colors: [Color(settingsHex: 0x2A2E34), Color(settingsHex: 0x22262B)],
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

// MARK: - Full-width curve

/// The full-width curve reserves a band above its highest point for the label.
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
    /// Leave clearance between the peak's hover marker and the label above it.
    static let peakY = labelBottom + markerRadius + 0.5

    static func peakLabelFrame(peakX: Double, width: CGFloat, labelWidth: CGFloat) -> CGRect {
        let lastX = max(0, width - labelWidth)
        let centered = peakX * width - labelWidth / 2
        let x: CGFloat
        if centered < 16 { x = 0 }
        else if centered > lastX - 16 { x = lastX }
        else { x = centered }
        return CGRect(x: x, y: labelTop, width: labelWidth, height: labelHeight)
    }

    /// Keep the hover block's rim and shadow off the peak text.
    static func paddedPeakLabel(_ label: CGRect) -> CGRect {
        label.insetBy(dx: -4, dy: -4)
    }

    static func endDot(at last: CGPoint) -> CGRect {
        CGRect(origin: last, size: .zero).insetBy(dx: -endDotRadius, dy: -endDotRadius)
    }

    /// Map the peak to the top of the curve and zero to its baseline.
    static func y(_ value: Double, peak: Double, height: CGFloat, top: CGFloat = peakY) -> CGFloat {
        let zero = height - 1.5
        guard peak > 0 else { return zero }
        return zero - CGFloat(value / peak) * (zero - top)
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

    static func tableTooltipOrigin(pointX: CGFloat, size: CGSize, width: CGFloat, peakLabel: CGRect) -> CGPoint {
        let x = pointX > width / 2 ? pointX - 14 - size.width : pointX + 14
        let frame = CGRect(origin: CGPoint(x: x, y: -4), size: size)
        let padded = paddedPeakLabel(peakLabel)
        return CGPoint(x: x, y: frame.intersects(padded) ? padded.maxY : frame.minY)
    }
}

/// The filled curve, peak label and axis. The pointer snaps to a slot.
private struct RecentUsagePlot: View {
    @Environment(\.modernTheme) private var theme
    let chart: RecentUsageChart
    var isFaded = false
    var isLoading = false
    var initialHover: Int?

    @State private var hovered: Int?
    @State private var peakLabelWidth: CGFloat = 0
    private let height = RecentUsageStripLayout.stripCurveHeight
    private let top = RecentUsagePlotLayout.peakY

    var body: some View {
        VStack(alignment: .leading, spacing: RecentUsagePlotLayout.spacing) {
            GeometryReader { proxy in
                let width = proxy.size.width
                let label = chart.peakX.map {
                    RecentUsagePlotLayout.peakLabelFrame(peakX: $0, width: width, labelWidth: peakLabelWidth)
                } ?? .null
                ZStack(alignment: .topLeading) {
                    // 134r: only the old curve stays, faded, under 「加载中」.
                    RecentUsageCurve(chart: chart, plotSize: CGSize(width: width, height: height), top: top)
                        .opacity(isFaded ? 0.3 : 1)
                    if !isFaded, !label.isNull {
                        Text(chart.peakLabel)
                            .font(ModernTheme.mono(11))
                            .foregroundStyle(theme.secondaryText)
                            .frame(height: label.height)
                            .fixedSize()
                            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { peakLabelWidth = $0 }
                            .offset(x: label.minX, y: label.minY)
                            .preference(key: PeakLabelPreference.self, value: label)
                    }
                    if !isFaded, !chart.curve.isEmpty {
                        ForEach(Array(chart.ticks.enumerated()), id: \.offset) { _, tick in
                            Rectangle()
                                .fill(theme.text.opacity(0.2))
                                .frame(width: 1, height: 4)
                                .offset(x: (tick.x * width).rounded(), y: height - 4)
                        }
                    }
                    if !isFaded, let hovered, hovered < chart.hoverPoints.count {
                        marker(hovered, width: width, peakLabel: label)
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

    /// 9:00 … 11:00 … 13:00 … 现在.
    private var axis: some View {
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                RecentUsageWords(chart.startLabel, spacing: 4.4)
                    .font(ModernTheme.mono(11))
                    .foregroundStyle(theme.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ForEach(Array((isFaded ? [] : chart.ticks).enumerated()), id: \.offset) { _, tick in
                    Text(tick.label)
                        .font(ModernTheme.mono(11))
                        .foregroundStyle(theme.secondaryText)
                        .fixedSize()
                        .frame(width: 80)
                        .offset(x: tick.x * proxy.size.width - 40)
                }
                // 「现在」 and 「今天」 stand out; a past last day reads like the others.
                let isPresent = chart.endLabel.first?.isNumber != true
                Text(chart.endLabel)
                    .font(isPresent ? ModernTheme.text(11, .medium) : ModernTheme.mono(11))
                    .foregroundStyle(isPresent ? theme.text : theme.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .frame(height: RecentUsagePlotLayout.axisHeight)
            .lineLimit(1)
        }
        .frame(height: RecentUsagePlotLayout.axisHeight)
    }

    @ViewBuilder
    private func marker(_ index: Int, width: CGFloat, peakLabel: CGRect) -> some View {
        let point = chart.hoverPoints[index]
        let x = point.x * width
        let y = RecentUsagePlotLayout.y(point.value, peak: chart.peak, height: height, top: top)
        // An unknown slot has no point on the curve: only its 「—」.
        if point.isKnown {
            Rectangle()
                .fill(theme.mutedFigure)
                .frame(width: 1, height: max(0, height - y))
                .offset(x: x - 0.5, y: y)
            let radius = RecentUsagePlotLayout.markerRadius
            Circle()
                .fill(theme.markerFill)
                .overlay(Circle().strokeBorder(theme.ink, lineWidth: 1.5))
                .frame(width: 2 * radius, height: 2 * radius)
                .offset(x: x - radius, y: y - radius)
        }
        if index < chart.tooltips.count {
            RecentUsageTooltipView(tooltip: chart.tooltips[index], pointX: x, pointY: y, width: width,
                                   peakLabel: peakLabel)
        }
    }
}

/// A monotone cubic through the slot points, with a gradient fill, stroke, baseline and end dot.
private struct RecentUsageCurve: View {
    @Environment(\.modernTheme) private var theme
    let chart: RecentUsageChart
    let plotSize: CGSize
    var top = RecentUsagePlotLayout.peakY

    var body: some View {
        Canvas { context, _ in
            let size = plotSize
            let points = chart.curve.map {
                CGPoint(x: $0.x * size.width,
                        y: RecentUsagePlotLayout.y($0.value, peak: chart.peak, height: size.height, top: top))
            }
            var baseline = Path()
            baseline.move(to: CGPoint(x: 0, y: size.height - 0.5))
            baseline.addLine(to: CGPoint(x: size.width, y: size.height - 0.5))
            context.stroke(baseline, with: .color(theme.ink.opacity(0.14)), lineWidth: 1)
            guard let first = points.first, let last = points.last else { return }

            let line = Self.monotonePath(points)
            var fill = line
            fill.addLine(to: CGPoint(x: last.x, y: size.height))
            fill.addLine(to: CGPoint(x: first.x, y: size.height))
            fill.closeSubpath()
            let highestY = points.map(\.y).min() ?? 0
            context.fill(fill, with: .linearGradient(
                Gradient(colors: [theme.fillTop, theme.fillBottom]),
                startPoint: CGPoint(x: 0, y: highestY), endPoint: CGPoint(x: 0, y: size.height)
            ))
            context.stroke(line, with: .color(theme.ink.opacity(0.92)),
                           style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            let dot = RecentUsagePlotLayout.endDot(at: last)
            context.fill(Path(ellipseIn: dot), with: .color(theme.ink))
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
    @Environment(\.modernTheme) private var theme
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
            let origin = RecentUsagePlotLayout.tableTooltipOrigin(pointX: pointX, size: size,
                                                                  width: width, peakLabel: peakLabel)
            return CGSize(width: origin.x, height: origin.y)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch tooltip {
        case .line(let period, let value):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                RecentUsageWords(period, spacing: 4.4)
                    .font(ModernTheme.mono(11))
                    .foregroundStyle(theme.secondaryText)
                Text(value)
                    .font(ModernTheme.mono(11, .medium))
                    .foregroundStyle(theme.text)
            }
            .frame(height: 22)
            .padding(.horizontal, 8)
            .background(RecentUsageBlockBackground(cornerRadius: 6))
        case .table(let period, let rows):
            VStack(alignment: .leading, spacing: 2) {
                Text(period)
                    .font(ModernTheme.mono(11, .medium))
                    .foregroundStyle(theme.text)
                    .frame(height: 16)
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        GridRow {
                            Text(row.label)
                                .font(ModernTheme.text(11))
                                .foregroundStyle(theme.secondaryText)
                            Text(row.value)
                                .font(ModernTheme.mono(11))
                                .foregroundStyle(theme.text)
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
    @Environment(\.modernTheme) private var theme
    var body: some View {
        HStack(spacing: 6) {
            ModernSpinner(size: 12)
            Text("加载中")
                .font(ModernTheme.text(11))
                .foregroundStyle(theme.secondaryText)
        }
    }
}

/// 134q: gray blocks where the numbers will be.
private struct RecentUsageLoadingPlot: View {
    @Environment(\.modernTheme) private var theme
    let showsLabel: Bool
    var height = RecentUsagePlotLayout.curveHeight

    var body: some View {
        VStack(spacing: RecentUsagePlotLayout.spacing) {
            ZStack(alignment: .bottom) {
                Rectangle()
                    .fill(theme.text.opacity(0.08))
                    .frame(height: 1)
                if showsLabel {
                    RecentUsageLoadingLabel()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: height, alignment: .bottom)
            Color.clear.frame(height: RecentUsagePlotLayout.axisHeight)
        }
        .frame(maxWidth: .infinity)
    }
}
