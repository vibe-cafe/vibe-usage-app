import SwiftUI
import AppKit

/// Tracks whether the user is mid-scroll anywhere in the app.
///
/// SwiftUI's `.onHover`/`.onContinuousHover` keep firing while a `ScrollView`
/// scrolls, because the content slides under the (stationary) cursor. Every
/// fire mutates hover state and re-renders the chart, which competes with the
/// scroll animation on the main thread and makes the popover scroll stutter /
/// feel stuck whenever the pointer is over the 趋势 chart. We watch raw
/// `.scrollWheel` events and expose an `isScrolling` flag (debounced so trackpad
/// momentum doesn't flicker it) the chart uses to suspend hover during a scroll.
@MainActor
@Observable
private final class ScrollWatcher {
    private(set) var isScrolling = false
    private var monitor: Any?
    private var resetTask: Task<Void, Never>?

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            Task { @MainActor in self?.bump() }
            return event // never consume — the ScrollView still needs it
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        resetTask?.cancel()
        resetTask = nil
        isScrolling = false
    }

    private func bump() {
        if !isScrolling { isScrolling = true } // set once per gesture (avoid notify storm)
        resetTask?.cancel()
        resetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            if Task.isCancelled { return }
            self?.isScrolling = false
        }
    }
}

struct BarData: Identifiable, Equatable {
    let id: String // dayKey or hourKey
    var input: Int = 0
    var output: Int = 0
    var cached: Int = 0
    var total: Int { input + output + cached }
    var cost: Double = 0
    var activity: ActivityTime?

    mutating func add(_ bucket: UsageBucket) {
        input += bucket.inputIncludingCacheWrites
        output += bucket.outputTokens + bucket.reasoningOutputTokens
        cached += bucket.cachedInputTokens
        cost += bucket.estimatedCost ?? 0
    }
}

struct BarChartView: View {
    @Environment(\.classicPalette) private var palette
    @Environment(AppState.self) private var appState
    var initialHoveredIndex: Int?

    private var isHourly: Bool {
        appState.currentQueryRange.isHourly
    }

    private var filtered: [UsageBucket] {
        let cutoff = appState.timeRange.startCutoff
        return appState.buckets.filter { bucket in
            if let cutoff, let date = bucket.date, date < cutoff { return false }
            return appState.matchesFilters(bucket)
        }
    }

    private var chartData: [BarData] {
        // Aggregate by hour or day
        var buckets: [String: BarData] = [:]
        for bucket in filtered {
            let key = isHourly ? bucket.hourKey : bucket.dayKey
            buckets[key, default: BarData(id: key)].add(bucket)
        }

        func bar(for key: String, startingAt start: Date) -> BarData {
            var bar = buckets[key] ?? BarData(id: key)
            bar.activity = appState.activity?.time(in: key, startingAt: start)
            return bar
        }

        if isHourly {
            // Generate hourly slots. For `.today` we start at local midnight
            // (slot count grows through the day, 1→24); for `.oneDay` we keep
            // the 24-slot rolling window ending at the current hour.
            let calendar = Calendar.current
            let now = Date()
            let currentHour = calendar.dateInterval(of: .hour, for: now)?.start ?? now
            let start: Date = {
                if appState.timeRange == .today {
                    return calendar.startOfDay(for: now)
                }
                return calendar.date(byAdding: .hour, value: -23, to: currentHour) ?? currentHour
            }()
            var result: [BarData] = []
            let isoFormatter = ISO8601DateFormatter()
            isoFormatter.formatOptions = [.withFullDate, .withTime, .withDashSeparatorInDate, .withColonSeparatorInTime]

            var hour = start
            while hour <= currentHour {
                let iso = isoFormatter.string(from: hour)
                let key = String(iso.prefix(13))
                result.append(bar(for: key, startingAt: hour))
                guard let next = calendar.date(byAdding: .hour, value: 1, to: hour) else { break }
                hour = next
            }
            return result
        } else {
            // Fill in all days in range
            let calendar = Calendar.current
            let today = calendar.startOfDay(for: Date())
            let numDays = appState.visibleDayCount
            let endDay = appState.timeRange == .custom
                ? calendar.startOfDay(for: appState.normalizedCustomRange.to)
                : today
            var result: [BarData] = []

            for i in stride(from: numDays - 1, through: 0, by: -1) {
                if let date = calendar.date(byAdding: .day, value: -i, to: endDay) {
                    let formatter = DateFormatter()
                    formatter.dateFormat = "yyyy-MM-dd"
                    let key = formatter.string(from: date)
                    result.append(bar(for: key, startingAt: date))
                }
            }
            return result
        }
    }

    private func labelInterval(count: Int) -> Int {
        if isHourly {
            if count <= 12 { return 3 }
            if count <= 18 { return 4 }
            return 6
        }
        return Self.dayLabelInterval(count: count)
    }

    static func dayLabelInterval(count: Int) -> Int {
        if count <= 3 { return 1 }
        if count <= 7 { return 1 }
        if count <= 15 { return 3 }
        if count <= 45 { return 7 }
        if count <= 100 { return 14 }
        // At most six labels: more would overlap in a long custom range.
        return max(30, (count + 5) / 6)
    }

    /// Past 100 days the gaps would be wider than the bars, and past 205 they
    /// would fill the chart and leave the bars no width (#327).
    static func barSpacing(count: Int) -> CGFloat { count <= 100 ? 2 : 0 }

    var body: some View {
        @Bindable var state = appState
        let bars = chartData

        VStack(spacing: 0) {
            // Header
            HStack {
                Text(isHourly ? "每小时趋势" : "每日趋势")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.sectionTitle)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer()
                HStack(spacing: 2) {
                    ForEach(ChartMode.allCases, id: \.self) { mode in
                        Button(action: { state.chartMode = mode }) {
                            Text(mode.rawValue)
                                .font(.system(size: 11, weight: state.chartMode == mode ? .medium : .regular))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(state.chartMode == mode ? palette.selectedSegment : Color.clear)
                                .foregroundStyle(state.chartMode == mode ? palette.text : palette.secondaryText)
                                .clipShape(Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2)
                .background(palette.chip)
                .clipShape(Capsule())
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.bottom, 14)

            // The bars/tooltip/x-axis live in a child view that owns the hover
            // state. The expensive `chartData` aggregation is computed here in
            // the parent and passed down, so a hover change only re-renders the
            // lightweight child — it never re-runs the O(n) aggregation. This,
            // plus the single hover region inside ChartContent, keeps the
            // popover ScrollView smooth when the cursor passes over the chart.
            ChartContent(
                data: bars,
                chartMode: state.chartMode,
                isHourly: isHourly,
                maxTotal: max(bars.map(\.total).max() ?? 0, 1),
                maxCost: max(bars.map(\.cost).max() ?? 0, 0.001),
                maxActiveSeconds: bars.compactMap { $0.activity?.activeSeconds }.max(),
                labelInterval: labelInterval(count: bars.count),
                hoveredIndex: initialHoveredIndex
            )
        }
        .padding(14)
        .frame(maxWidth: .infinity)
        .background(palette.card)
        .cornerRadius(4)
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .stroke(palette.rule, lineWidth: 1)
        )
    }

}

private struct ChartContent: View {
    @Environment(\.classicPalette) private var palette
    let data: [BarData]
    let chartMode: ChartMode
    let isHourly: Bool
    let maxTotal: Int
    let maxCost: Double
    let maxActiveSeconds: Int?
    let labelInterval: Int

    private let yAxisWidth: CGFloat = 44
    private let chartAxisGap: CGFloat = 6
    private let xLabelWidth: CGFloat = 46

    @State var hoveredIndex: Int?
    @State private var scroll = ScrollWatcher()

    private var visibleLabelIndices: [Int] {
        guard !data.isEmpty else { return [] }
        let interval = max(labelInterval, 1)
        return Array(stride(from: 0, to: data.count, by: interval))
    }

    var body: some View {
        VStack(spacing: 0) {
            // Chart
            HStack(alignment: .bottom, spacing: 6) {
                // Y-axis
                VStack(alignment: .trailing) {
                    Group {
                        switch chartMode {
                        case .token:
                            Text(Formatters.formatNumber(maxTotal))
                        case .cost:
                            Text(Formatters.formatCost(maxCost))
                        case .activeTime:
                            Text(maxActiveSeconds.map(ActivityTime.duration) ?? "—")
                        }
                    }
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.caption)
                    .lineLimit(1)
                    .minimumScaleFactor(0.55)
                    Spacer()
                    Text("0")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.caption)
                        .lineLimit(1)
                }
                .frame(width: yAxisWidth)
                .frame(height: 150)
                .clipped()

                // Bars
                HStack(alignment: .bottom, spacing: BarChartView.barSpacing(count: data.count)) {
                    ForEach(data) { bar in
                        VStack(spacing: 0) {
                            switch chartMode {
                            case .token:
                                let inputH = CGFloat(bar.input) / CGFloat(maxTotal) * 150
                                let outputH = CGFloat(bar.output) / CGFloat(maxTotal) * 150
                                let cachedH = CGFloat(bar.cached) / CGFloat(maxTotal) * 150
                                Rectangle()
                                    .fill(palette.outputBar)
                                    .frame(height: outputH)
                                    .clipShape(UnevenRoundedRectangle(topLeadingRadius: 2, topTrailingRadius: 2))
                                Rectangle()
                                    .fill(palette.inputBar)
                                    .frame(height: inputH)
                                Rectangle()
                                    .fill(palette.cachedBar)
                                    .frame(height: cachedH)
                            case .cost:
                                let costH = CGFloat(bar.cost) / CGFloat(maxCost) * 150
                                Rectangle()
                                    .fill(palette.cost)
                                    .frame(height: costH)
                                    .clipShape(UnevenRoundedRectangle(topLeadingRadius: 2, topTrailingRadius: 2))
                            case .activeTime:
                                let activeH = CGFloat(bar.activity?.activeSeconds ?? 0) / CGFloat(max(1, maxActiveSeconds ?? 0)) * 150
                                Rectangle()
                                    .fill(palette.activeTime)
                                    .frame(height: activeH)
                                    .clipShape(UnevenRoundedRectangle(topLeadingRadius: 2, topTrailingRadius: 2))
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 150, alignment: .bottom)
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity)
                .overlay {
                    GeometryReader { geo in
                        // ONE hover tracking area for the whole bar strip
                        // (replaces the former per-bar .onHover — 24–90
                        // NSTrackingAreas). While the popover is being
                        // scrolled we drop hit-testing entirely so the wheel
                        // events flow straight to the ScrollView and no hover
                        // fires; that, plus the .active guard below, keeps the
                        // chart subtree static during a scroll so it no longer
                        // stutters / sticks.
                        Color.clear
                            .contentShape(Rectangle())
                            .allowsHitTesting(!scroll.isScrolling)
                            .onContinuousHover(coordinateSpace: .local) { phase in
                                switch phase {
                                case .active(let p):
                                    guard !scroll.isScrolling,
                                          !data.isEmpty, geo.size.width > 0 else { return }
                                    let barW = geo.size.width / CGFloat(data.count)
                                    let idx = min(max(Int(p.x / barW), 0), data.count - 1)
                                    if hoveredIndex != idx { hoveredIndex = idx }
                                case .ended:
                                    if hoveredIndex != nil { hoveredIndex = nil }
                                }
                            }

                        if let idx = hoveredIndex, data.indices.contains(idx) {
                            let bar = data[idx]
                            let barW = geo.size.width / CGFloat(data.count)
                            let cx = barW * (CGFloat(idx) + 0.5)
                            let tooltipInset = min(CGFloat(80), max(geo.size.width / 2, 0))
                            let clampedX = min(max(cx, tooltipInset), max(tooltipInset, geo.size.width - tooltipInset))

                            tooltip(for: bar)
                                .position(x: clampedX, y: 40)
                                .allowsHitTesting(false)
                        }
                    }
                }
            }

            // X-axis
            HStack(spacing: 0) {
                Rectangle()
                    .fill(.clear)
                    .frame(width: yAxisWidth)
                Rectangle()
                    .fill(.clear)
                    .frame(width: chartAxisGap)
                GeometryReader { geo in
                    ZStack(alignment: .topLeading) {
                        ForEach(visibleLabelIndices, id: \.self) { index in
                            if data.indices.contains(index) {
                                let bar = data[index]
                                Text(isHourly ? Formatters.formatHourShort(bar.id) : Formatters.formatDateShort(bar.id))
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.secondaryText)
                                    .lineLimit(1)
                                    .frame(width: xLabelWidth, alignment: .center)
                                    .position(
                                        x: xLabelX(for: index, plotWidth: geo.size.width),
                                        y: 8
                                    )
                            }
                        }
                    }
                    .clipped()
                }
                .frame(height: 16)
            }
            .padding(.top, 8)
        }
        .animation(.easeInOut(duration: 0.3), value: data)
        .animation(.easeInOut(duration: 0.25), value: chartMode)
        .onAppear { scroll.start() }
        .onDisappear { scroll.stop() }
        .onChange(of: scroll.isScrolling) { _, scrolling in
            // Hide the tooltip as soon as a scroll starts so it doesn't hang
            // frozen over the moving content until the gesture ends.
            if scrolling, hoveredIndex != nil { hoveredIndex = nil }
        }
    }

    private func xLabelX(for index: Int, plotWidth: CGFloat) -> CGFloat {
        guard !data.isEmpty, plotWidth > 0 else { return 0 }
        let raw = plotWidth * (CGFloat(index) + 0.5) / CGFloat(data.count)
        let inset = min(xLabelWidth / 2, plotWidth / 2)
        return min(max(raw, inset), max(inset, plotWidth - inset))
    }

    @ViewBuilder
    private func tooltip(for bar: BarData) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(isHourly ? Formatters.formatHourShort(bar.id) : Formatters.formatDateShort(bar.id))
                .foregroundStyle(palette.text)
                .fontWeight(.medium)

            switch chartMode {
            case .token:
                Text("总 Token: \(Formatters.formatNumber(bar.total))")
                    .foregroundStyle(palette.chartTooltipValue)
                HStack(spacing: 8) {
                    Text("输入: \(Formatters.formatNumber(bar.input))")
                        .foregroundStyle(palette.secondaryText)
                    Text("输出: \(Formatters.formatNumber(bar.output))")
                        .foregroundStyle(palette.secondaryText)
                }
                if bar.cached > 0 {
                    Text("缓存: \(Formatters.formatNumber(bar.cached))")
                        .foregroundStyle(palette.hint)
                }
                Text("费用: \(Formatters.formatCost(bar.cost))")
                    .foregroundStyle(palette.cost)
            case .cost:
                Text("费用: \(Formatters.formatCost(bar.cost))")
                    .foregroundStyle(palette.cost)
            case .activeTime:
                Text("活跃时长: \(bar.activity?.activeText ?? "—")")
                    .foregroundStyle(palette.activeTime)
                if let time = bar.activity {
                    if let work = time.chartWorkText { Text(work).foregroundStyle(palette.chartTooltipValue) }
                    if let parallel = time.parallelText { Text(parallel).foregroundStyle(palette.chartTooltipValue) }
                }
            }
        }
        .font(.system(size: 11))
        .padding(8)
        .background(palette.tooltip)
        .cornerRadius(4)
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(palette.chartTooltipBorder, lineWidth: 0.5))
        .shadow(color: palette.tooltipShadow, radius: 4, y: 2)
        .fixedSize()
    }
}
