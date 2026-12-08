import AppKit
import SwiftUI

/// Rankings and token composition inside the recent usage disclosure.
struct ModernDetailsSection: View {
    @Environment(AppState.self) private var appState
    @Environment(\.recentUsagePreview) private var preview
    /// Off-screen renders only: the card whose 「其余 N 个」 list starts open.
    var openRemainder: UsageRanking.Dimension?
    @State private var keeper = UsageFiguresKeeper()

    var body: some View {
        // Reads only what the figures depend on: switching a card's metric or
        // opening a list redraws the grid without rebuilding the snapshot.
        let filters = appState.modernPanel.usageFilters(appState.filters, enabled: appState.quotaCardProviders)
        return ModernDetailsGrid(figures: keeper.figures(appState, filters: filters, now: preview.now ?? appState.usageNow()),
                                 openRemainder: openRemainder)
    }
}

/// What a card shows in place of figures.
private enum DetailsPhase {
    case figures
    /// Being read, nothing to show yet: loading blocks where the numbers go
    /// (134q).
    case loading
    /// The period was read and has no usage (with these filters): an empty
    /// ring around a faded zero (134s).
    case empty
    /// The read ended without figures for this period: 「—」, every tick off.
    case unavailable
}

private struct ModernDetailsGrid: View {
    @Environment(\.modernTheme) private var theme
    @Environment(AppState.self) private var appState
    @Environment(\.controlActiveState) private var windowState
    let figures: UsageFigures
    @State private var openRemainder: UsageRanking.Dimension?
    @State private var dismissal = RemainderDismissal()

    init(figures: UsageFigures, openRemainder: UsageRanking.Dimension?) {
        self.figures = figures
        _openRemainder = State(initialValue: openRemainder)
    }

    private var snapshot: UsageDisplaySnapshot? {
        if case .figures(let snapshot, _) = figures { return snapshot }
        return nil
    }

    private var isStale: Bool {
        if case .figures(_, let faded) = figures { return faded }
        return false
    }

    private var phase: DetailsPhase {
        switch figures {
        case .figures(let snapshot, _): snapshot.grid.slots.isEmpty ? .empty : .figures
        case .loading: .loading
        case .unavailable: .unavailable
        }
    }

    private var tokenCard: some View {
        ModernDetailCard(
            title: "Token 构成", metric: .tokens, ranking: snapshot?.tokenComposition,
            phase: phase, isStale: isStale, namesAreDynamic: false
        )
    }

    private var vrule: some View {
        Rectangle().fill(theme.hairline).frame(width: 1)
    }

    @ViewBuilder private var cards: some View {
        VStack(spacing: 14) {
            HStack(alignment: .top, spacing: 16) {
                distribution(.model, title: "模型分布")
                vrule
                tokenCard
            }
            Rectangle().fill(theme.hairline).frame(height: 1)
            HStack(alignment: .top, spacing: 16) {
                distribution(.terminal, title: "终端分布")
                vrule
                distribution(.tool, title: "工具分布")
            }
        }
    }

    var body: some View {
        cards
        .overlayPreferenceValue(RemainderAnchorKey.self) { anchors in
            GeometryReader { proxy in
                if let open = openRemainder, let anchor = anchors[open], let snapshot {
                    let metric = appState.modernPanel.distributionMetric
                    let ranking = snapshot.ranking(open, by: metric)
                    if !ranking.collapsed.isEmpty {
                        remainderList(Array(ranking.collapsed), metric: metric, cardTotal: ranking.total,
                                      trigger: proxy[anchor], in: proxy)
                    }
                }
            }
        }
        .onChange(of: openRemainder) { _, open in
            if open == nil {
                dismissal.stop()
            } else {
                dismissal.start { openRemainder = nil }
            }
        }
        .onChange(of: windowState) { _, state in
            if state != .key { openRemainder = nil }
        }
        .onAppear {
            if openRemainder != nil { dismissal.start { openRemainder = nil } }
        }
        .onDisappear { dismissal.stop() }
    }

    private func distribution(_ dimension: UsageRanking.Dimension, title: String) -> some View {
        let metric = appState.modernPanel.distributionMetric
        return ModernDetailCard(
            title: title, metric: metric, ranking: snapshot?.ranking(dimension, by: metric),
            phase: phase, isStale: isStale, namesAreDynamic: true,
            remainder: (dimension, {
                openRemainder = openRemainder == dimension ? nil : dimension
            })
        )
    }

    /// 135d: the rest of the ranking, in a small raised list that continues
    /// the card's own rows (same columns), under 「其余 N 个」. Placed in the
    /// part of the panel's scrolling middle that is on screen, so a scrolled
    /// panel on a short screen never hides it: above the row when it does not
    /// fit below; a long one scrolls.
    private func remainderList(_ rows: [UsageRanking.Row], metric: MetricMode, cardTotal: Double,
                               trigger: CGRect, in proxy: GeometryProxy) -> some View {
        // The scroll view's visible bounds in the grid's space; the whole
        // grid when it is not in one (the off-screen crops).
        let visible = proxy.bounds(of: .scrollView) ?? CGRect(origin: .zero, size: proxy.size)
        let frame = RemainderListPlacement.frame(trigger: trigger, rows: rows.count, visible: visible)
        let origin = proxy.frame(in: .global).origin
        // Clicks count only on what is on screen.
        dismissal.list = frame.intersection(visible).offsetBy(dx: origin.x, dy: origin.y)
        dismissal.trigger = trigger.intersection(visible).offsetBy(dx: origin.x, dy: origin.y)
        let scrolls = frame.height < RemainderListPlacement.height(rows: rows.count)
        return ModernRemainderList(rows: rows, metric: metric, cardTotal: cardTotal, scrolls: scrolls)
            .frame(width: frame.width, height: frame.height)
            .offset(x: frame.minX, y: frame.minY)
    }
}

/// Where 「其余 N 个」 opens its list (135d): 2 pt under the row, inset so
/// its rows line up with the card's (9 pt padding on a 7 pt inset); above
/// the row when the visible area ends first; when neither side holds it, on
/// the roomier side, shortened to scroll. A longer list than ten rows shows
/// nine and a half, so the cut row says there is more to scroll.
enum RemainderListPlacement {
    static let rowHeight: CGFloat = 22
    static let verticalPadding: CGFloat = 5
    static let horizontalPadding: CGFloat = 9
    static let gap: CGFloat = 2
    static let maxVisibleRows = 10
    /// The fade at the bottom of a list that scrolls.
    static let fade: CGFloat = 14

    static func height(rows: Int) -> CGFloat {
        2 * verticalPadding + rowHeight * CGFloat(rows)
    }

    static func visibleHeight(rows: Int) -> CGFloat {
        rows > maxVisibleRows ? verticalPadding + rowHeight * (CGFloat(maxVisibleRows) - 0.5) : height(rows: rows)
    }

    /// - Parameter visible: the on-screen area, in the trigger's space.
    static func frame(trigger: CGRect, rows: Int, visible: CGRect) -> CGRect {
        let wanted = visibleHeight(rows: rows)
        let roomBelow = visible.maxY - (trigger.maxY + gap)
        let roomAbove = trigger.minY - gap - visible.minY
        let height: CGFloat
        let opensBelow: Bool
        if wanted <= roomBelow {
            (height, opensBelow) = (wanted, true)
        } else if wanted <= roomAbove {
            (height, opensBelow) = (wanted, false)
        } else {
            // At least a row and a half, even when the trigger sits at an edge.
            let least = min(wanted, verticalPadding + rowHeight * 1.5)
            (height, opensBelow) = (max(max(roomBelow, roomAbove), least), roomBelow >= roomAbove)
        }
        return CGRect(x: trigger.minX - horizontalPadding,
                      y: opensBelow ? trigger.maxY + gap : trigger.minY - gap - height,
                      width: trigger.width + 2 * horizontalPadding, height: height)
    }
}

/// Each card's 「其余 N 个」 row, for the grid to hang the list from.
private struct RemainderAnchorKey: PreferenceKey {
    static var defaultValue: [UsageRanking.Dimension: Anchor<CGRect>] { [:] }

    static func reduce(value: inout [UsageRanking.Dimension: Anchor<CGRect>],
                       nextValue: () -> [UsageRanking.Dimension: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }
}

/// Closes the open list on a click anywhere outside it and its row, like a
/// menu; the click still goes where it was aimed (a period, another card's
/// switch). Escape keeps closing the whole panel.
@MainActor
private final class RemainderDismissal {
    /// Both in the hosting view's top-left space (SwiftUI's global space).
    var list: CGRect = .null
    var trigger: CGRect = .null
    private var monitor: Any?

    func start(close: @escaping @MainActor () -> Void) {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, !self.isInside(event) else { return }
                close()
            }
            return event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func isInside(_ event: NSEvent) -> Bool {
        // The hosting view fills the panel's content view, which is not
        // flipped.
        guard let content = event.window?.contentView else { return false }
        let point = CGPoint(x: event.locationInWindow.x, y: content.bounds.height - event.locationInWindow.y)
        return list.contains(point) || trigger.contains(point)
    }
}

// MARK: - Card

private struct ModernDetailCard: View {
    @Environment(\.modernTheme) private var theme
    let title: String
    let metric: MetricMode
    let ranking: UsageRanking?
    let phase: DetailsPhase
    let isStale: Bool
    /// Model, terminal and tool names come from the data and can be long:
    /// they truncate in the middle and show in full on hover.
    let namesAreDynamic: Bool
    /// 「其余 N 个」: the dimension and what opens or closes its list.
    var remainder: (dimension: UsageRanking.Dimension, toggle: () -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(title)
                    .font(ModernTheme.text(12, .medium))
                    .foregroundStyle(theme.secondaryText)
                Spacer(minLength: 0)
            }
            .frame(height: 20)
            figuresBody
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var figuresBody: some View {
        VStack(spacing: 12) {
            ring
            rows
        }
        .padding(.top, 4)
        .frame(minHeight: Self.figuresHeight, alignment: .top)
        .opacity(isStale ? 0.38 : 1)
    }

    private static let figuresHeight: CGFloat = 252 - 2 * ModernTheme.cardPadding - 20 - 8

    private var figures: UsageRanking? { phase == .figures ? ranking : nil }

    private var ring: some View {
        ZStack {
            ModernDistributionRing(segments: segments)
            VStack(spacing: 0) {
                switch phase {
                case .figures:
                    centerValue(DetailsFormat.center(ranking?.total ?? 0, metric))
                case .loading:
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(theme.placeholder)
                        .frame(width: 44, height: 10)
                        .frame(height: 16)
                case .empty:
                    centerValue(DetailsFormat.center(0, metric)).opacity(0.3)
                case .unavailable:
                    centerValue("—", color: theme.secondaryText)
                }
                Text(metric.label)
                    .font(metric == .tokens ? ModernTheme.mono(11) : ModernTheme.text(11))
                    .foregroundStyle(theme.secondaryText)
                    .frame(height: 14)
            }
        }
        .frame(width: ModernDistributionRing.size, height: ModernDistributionRing.size)
    }

    private func centerValue(_ text: String, color: Color? = nil) -> some View {
        Text(text)
            .font(ModernTheme.mono(13, .medium))
            .foregroundStyle(color ?? theme.text)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .frame(maxWidth: ModernDistributionRing.centerWidth)
            .frame(height: 16)
    }

    private var segments: [ModernDistributionRing.Segment] {
        guard let figures else { return [] }
        var segments = figures.top.map { ModernDistributionRing.Segment(value: $0.value, color: theme.swatch($0.color)) }
        if !figures.remainder.isEmpty {
            segments.append(.init(value: figures.remainderValue, color: theme.swatch(.gray)))
        }
        return segments
    }

    @ViewBuilder
    private var rows: some View {
        VStack(spacing: 0) {
            if let figures {
                ForEach(Array(figures.listed.enumerated()), id: \.offset) { _, row in
                    ModernDetailRow(row: row, metric: metric, cardTotal: figures.total,
                                    namesAreDynamic: namesAreDynamic)
                }
                if let remainder, !figures.collapsed.isEmpty {
                    remainderRow(figures, remainder)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func remainderRow(_ figures: UsageRanking,
                              _ remainder: (dimension: UsageRanking.Dimension, toggle: () -> Void))
        -> some View {
        Button(action: remainder.toggle) {
            ModernDetailRowLayout(
                swatch: theme.swatch(.gray),
                name: Text("其余 ") + Text("\(figures.collapsed.count)").font(ModernTheme.mono(13, .medium)) + Text(" 个"),
                value: DetailsFormat.value(figures.remainderValue, metric, cardTotal: figures.total),
                share: figures.total > 0 ? figures.remainderValue / figures.total : 0
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(ModernTextButtonStyle(color: theme.secondaryText))
        .anchorPreference(key: RemainderAnchorKey.self, value: .bounds) { [remainder.dimension: $0] }
        .accessibilityLabel("其余 \(figures.collapsed.count) 个")
    }
}

/// The Token / 费用 pair at the right of a distribution card's title: the
/// period chips' look, the selected one lit. Its text edge stays on the
/// card's 28 pt line (the chip padding hangs past it).
struct ModernMetricSwitch: View {
    @Environment(\.modernTheme) private var theme
    let metric: MetricMode
    let select: (MetricMode) -> Void

    var body: some View {
        HStack(spacing: 2) {
            chip(.tokens)
            chip(.cost)
        }
        .padding(.trailing, -8)
    }

    private func chip(_ option: MetricMode) -> some View {
        let isOn = option == metric
        let weight: Font.Weight = isOn ? .medium : .regular
        return Button {
            select(option)
        } label: {
            Text(option.label)
                .font(option == .tokens ? ModernTheme.mono(11, weight) : ModernTheme.text(11, weight))
                .padding(.horizontal, 8)
                .frame(height: 20)
                .background(Capsule().fill(isOn ? theme.chip : .clear))
                .contentShape(Capsule())
        }
        .buttonStyle(ModernTextButtonStyle(color: isOn ? theme.text : theme.secondaryText))
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

// MARK: - Rows

/// A ranked row: rank swatch, name, value and share.
private struct ModernDetailRow: View {
    @Environment(\.modernTheme) private var theme
    let row: UsageRanking.Row
    let metric: MetricMode
    /// The card's total, whose unit every Token figure of the card takes.
    let cardTotal: Double
    let namesAreDynamic: Bool
    /// The remainder list's rows: gray swatches, full-strength names.
    var swatch: Color?

    var body: some View {
        ModernDetailRowLayout(
            swatch: swatch ?? theme.swatch(row.color),
            name: Text(row.name),
            value: DetailsFormat.value(row.value, metric, cardTotal: cardTotal),
            share: row.share,
            truncatesInMiddle: namesAreDynamic
        )
        .foregroundStyle(theme.text)
        .help(namesAreDynamic ? row.name : "")
    }
}

/// Columns of a row (135a): a 7 pt swatch, 7 pt, the name (gives way when
/// long), at least 8 pt, the value, and the share right-aligned in 32 pt.
/// Name and value take the inherited color; the share stays secondary.
private struct ModernDetailRowLayout: View {
    @Environment(\.modernTheme) private var theme
    let swatch: Color
    let name: Text
    let value: String
    let share: Double
    var truncatesInMiddle = false

    var body: some View {
        HStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(swatch)
                .frame(width: 7, height: 7)
            .padding(.trailing, 7)
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                name
                    .font(ModernTheme.text(13, .medium))
                    .lineLimit(1)
                    .truncationMode(truncatesInMiddle ? .middle : .tail)
                Spacer(minLength: 8)
                Text(value)
                    .font(ModernTheme.mono(13, .medium))
                    .tracking(-0.26)
                    .fixedSize()
                Text(DetailsFormat.share(share))
                    .font(ModernTheme.mono(11))
                    .foregroundStyle(theme.secondaryText)
                    .frame(width: 32, alignment: .trailing)
                    .fixedSize()
            }
        }
        .frame(height: RemainderListPlacement.rowHeight)
        .accessibilityElement(children: .combine)
    }
}

/// 135d's list: a raised card a step lighter than the cards, with the
/// remaining rows in the card's columns.
private struct ModernRemainderList: View {
    @Environment(\.modernTheme) private var theme
    let rows: [UsageRanking.Row]
    let metric: MetricMode
    let cardTotal: Double
    let scrolls: Bool

    var body: some View {
        Group {
            if scrolls {
                // No scroller: with a mouse attached it would take width
                // from the columns; the last row, cut and fading out, shows
                // there is more.
                ScrollView(.vertical) { list }
                    .scrollIndicators(.never)
                    .mask {
                        VStack(spacing: 0) {
                            Color.black
                            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                                .frame(height: RemainderListPlacement.fade)
                        }
                    }
            } else {
                list
            }
        }
        .padding(.horizontal, RemainderListPlacement.horizontalPadding)
        .background(RecentUsageBlockBackground(cornerRadius: 9))
    }

    private var list: some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                ModernDetailRow(row: row, metric: metric, cardTotal: cardTotal, namesAreDynamic: true,
                                swatch: theme.swatch(.gray))
            }
        }
        .padding(.top, RemainderListPlacement.verticalPadding)
        // Scrolled to the end, the last row clears the fade.
        .padding(.bottom, RemainderListPlacement.verticalPadding + (scrolls ? RemainderListPlacement.fade : 0))
    }
}

// MARK: - Ring

/// 72 radial ticks around the total (135a): each share gets its run of
/// ticks clockwise from the top in rank order, the last tick of every run
/// left dark as the gap to the next. One share alone is a closed ring;
/// without figures every tick is off.
struct ModernDistributionRing: View {
    @Environment(\.modernTheme) private var theme
    struct Segment {
        let value: Double
        let color: Color
    }

    static let size: CGFloat = 88
    /// The figure in the middle: six figures of whole dollars fit at 13 pt
    /// with room to the ticks (inner radius 34); a longer figure shrinks
    /// rather than reach them.
    static let centerWidth: CGFloat = 56
    nonisolated static let tickCount = 72
    nonisolated private static let innerRadius: CGFloat = 34
    nonisolated private static let outerRadius: CGFloat = 43
    private static let lineWidth: CGFloat = 1.7

    let segments: [Segment]

    var body: some View {
        let owners = Self.tickOwners(segments.map(\.value))
        ZStack {
            Ticks(indices: owners.indices.filter { owners[$0] == nil })
                .stroke(segments.isEmpty ? theme.inkOff : theme.ringGap, lineWidth: Self.lineWidth)
            ForEach(segments.indices, id: \.self) { segment in
                Ticks(indices: owners.indices.filter { owners[$0] == segment })
                    .stroke(segments[segment].color, lineWidth: Self.lineWidth)
            }
        }
        .frame(width: Self.size, height: Self.size)
        .accessibilityHidden(true)
    }

    /// For each tick, the segment it belongs to, or nil for a gap (or for
    /// every tick when nothing has a value). Each positive share gets at
    /// least one tick; the rest follow the largest remainders, so the runs
    /// always add up to the whole ring.
    nonisolated static func tickOwners(_ values: [Double], count: Int = tickCount) -> [Int?] {
        let sum = values.reduce(0) { $0 + max($1, 0) }
        guard sum > 0 else { return Array(repeating: nil, count: count) }
        let exact = values.map { max($0, 0) / sum * Double(count) }
        var runs = exact.map { $0 > 0 ? max(1, Int($0.rounded(.down))) : 0 }
        var left = count - runs.reduce(0, +)
        let byRemainder = exact.indices.filter { exact[$0] > 0 }.sorted {
            exact[$0] - exact[$0].rounded(.down) > exact[$1] - exact[$1].rounded(.down)
        }
        while left > 0 {
            for index in byRemainder where left > 0 {
                runs[index] += 1
                left -= 1
            }
        }
        // Minimum ticks for tiny shares come out of the longest run.
        while left < 0, let longest = runs.indices.max(by: { runs[$0] < runs[$1] }) {
            runs[longest] -= 1
            left += 1
        }
        let separated = runs.filter { $0 > 0 }.count > 1
        var owners: [Int?] = []
        for (segment, run) in runs.enumerated() where run > 0 {
            let lit = separated && run > 1 ? run - 1 : run
            owners += Array(repeating: segment, count: lit)
            owners += Array(repeating: nil, count: run - lit)
        }
        return owners
    }

    private struct Ticks: Shape {
        let indices: [Int]

        func path(in rect: CGRect) -> Path {
            var path = Path()
            let center = CGPoint(x: rect.midX, y: rect.midY)
            for index in indices {
                let angle = (Double(index) + 0.5) / Double(ModernDistributionRing.tickCount) * 2 * .pi
                let direction = CGVector(dx: sin(angle), dy: -cos(angle))
                path.move(to: CGPoint(x: center.x + direction.dx * ModernDistributionRing.innerRadius,
                                      y: center.y + direction.dy * ModernDistributionRing.innerRadius))
                path.addLine(to: CGPoint(x: center.x + direction.dx * ModernDistributionRing.outerRadius,
                                         y: center.y + direction.dy * ModernDistributionRing.outerRadius))
            }
            return path
        }
    }
}

// MARK: - Palette and numbers

private extension ModernTheme {
    /// Rank colors (design §4): only on swatches and ring ticks, never on text.
    func swatch(_ rank: UsageRanking.RankColor) -> Color {
        switch rank {
        case .blue: Color(settingsHex: self == .light ? 0x4477BD : 0x608ECA)
        case .teal: Color(settingsHex: self == .light ? 0x2A927A : 0x4EB397)
        case .magenta: Color(settingsHex: self == .light ? 0x93507F : 0x9C5B88)
        case .gray: text.opacity(self == .light ? 0.3 : 0.26)
        }
    }

    var ringGap: Color { self == .light ? text.opacity(0.08) : ink.opacity(0.07) }
}

enum DetailsFormat {
    /// A figure of the card's metric. Token figures all take the unit and
    /// the decimals of the card's total, so one card reads in one unit
    /// (135a: 0.7M under 62.2M); cost keeps the app's format.
    static func value(_ value: Double, _ metric: MetricMode, cardTotal: Double) -> String {
        switch metric {
        case .tokens: tokens(value, unit: TokenUnit(total: cardTotal))
        case .cost: Formatters.formatCost(value)
        }
    }

    struct TokenUnit {
        let divisor: Double
        let suffix: String
        /// Two when the total reads under 10 of its unit, one otherwise, so
        /// a step of the last digit stays within 1% of the card, as fine as
        /// the share column (#298: 1.05B, 0.92B, 0.06B rather than 1.1B,
        /// 0.9B, 0.1B).
        let decimals: Int

        /// K, M or B by the total; nil below a thousand. A total that would
        /// read 1000 of a unit takes the next one.
        init?(total: Double) {
            switch total {
            case 999_500_000...: (divisor, suffix) = (1e9, "B")
            case 999_500...: (divisor, suffix) = (1e6, "M")
            case 999.5...: (divisor, suffix) = (1e3, "K")
            default: return nil
            }
            decimals = total / divisor < 9.995 ? 2 : 1
        }
    }

    /// The unit's decimals, none from 100 up (135b: 104M, 98.8M, 1.0M). A
    /// value too small for the last digit reads as present rather than as
    /// zero (<0.1M, <0.01B): about half a percent of the card at most.
    static func tokens(_ value: Double, unit: TokenUnit?) -> String {
        guard let unit else { return "\(Int(value.rounded()))" }
        let scaled = value / unit.divisor
        let step = unit.decimals == 2 ? 0.01 : 0.1
        if value > 0 && scaled < step / 2 {
            return "<" + String(format: "%.\(unit.decimals)f", step) + unit.suffix
        }
        return String(format: "%.\(scaled >= 99.95 ? 0 : unit.decimals)f", scaled) + unit.suffix
    }

    /// The ring's center: the card's total, with cost on 近期消耗's
    /// big-number rule (134d, 134s): from $100 up without cents, rounded,
    /// and nothing spent 「$0」. The two cards read the same figure, and a
    /// six-figure spend stays at full size inside the ticks. Rows keep
    /// `value`'s cents.
    static func center(_ total: Double, _ metric: MetricMode) -> String {
        let text = value(total, metric, cardTotal: total)
        guard metric == .cost else { return text }
        let parts = RecentUsageNumber.parts(text, dropsCentsFromHundred: true)
        // Cents kept: as formatted. Dropped: the sign and the whole dollars.
        return parts.contains { $0.role == .fraction } ? text : parts.map(\.text).joined()
    }

    /// Whole percent; a share too small to round to 1% still reads as present.
    static func share(_ share: Double) -> String {
        let percent = Int((share * 100).rounded())
        if percent == 0 && share > 0 { return "<1%" }
        return "\(percent)%"
    }
}
