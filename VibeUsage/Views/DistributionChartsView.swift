import SwiftUI

struct DistributionChartsView: View {
    @Environment(\.classicPalette) private var palette
    @Environment(AppState.self) private var appState

    private var filtered: [UsageBucket] {
        let cutoff = appState.timeRange.startCutoff
        return appState.buckets.filter { bucket in
            if let cutoff, let date = bucket.date, date < cutoff { return false }
            return appState.matchesFilters(bucket)
        }
    }

    var body: some View {
        let data = filtered
        LazyVGrid(columns: [GridItem(.flexible(minimum: 0), spacing: 10), GridItem(.flexible(minimum: 0), spacing: 10)], alignment: .leading, spacing: 10) {
            DonutCardView(
                title: "终端分布",
                icon: "desktopcomputer",
                slices: aggregate(data) { $0.hostname }
            )
            DonutCardView(
                title: "工具分布",
                icon: "terminal",
                // Product name from the server, so the donut reads "Claude Code"
                // instead of the raw source id.
                slices: aggregate(data) { appState.toolName($0.source) }
            )
            DonutCardView(
                title: "模型分布",
                icon: "cpu",
                // By display name: one model reported under several ids (router
                // prefixes, effort markers, context sizes) is one row, which is
                // the whole point of the server resolving the names.
                slices: aggregate(data) { appState.modelName($0.model) }
            )
            DonutCardView(
                title: "项目分布",
                icon: "folder",
                slices: aggregate(data) { $0.project }
            )
        }
        .animation(.easeInOut(duration: 0.28), value: data.count)
    }

    private func aggregate(_ buckets: [UsageBucket], key: (UsageBucket) -> String) -> [SliceData] {
        var map: [String: (tokens: Int, cost: Double)] = [:]
        for b in buckets {
            let raw = key(b)
            let value = raw.isEmpty ? "未知" : raw
            let existing = map[value] ?? (tokens: 0, cost: 0)
            map[value] = (
                tokens: existing.tokens + b.computedTotal,
                cost: existing.cost + (b.estimatedCost ?? 0)
            )
        }

        let sorted = map.sorted { $0.value.tokens > $1.value.tokens }

        var slices: [SliceData] = []
        var otherTokens = 0
        var otherCost = 0.0

        for (i, entry) in sorted.enumerated() {
            if i < 6 {
                slices.append(SliceData(
                    label: entry.key,
                    tokens: entry.value.tokens,
                    cost: entry.value.cost,
                    color: palette.distribution[i % palette.distribution.count]
                ))
            } else {
                otherTokens += entry.value.tokens
                otherCost += entry.value.cost
            }
        }

        if otherTokens > 0 {
            slices.append(SliceData(label: "其他", tokens: otherTokens, cost: otherCost, color: palette.otherSlice))
        }

        return slices
    }
}

// MARK: - Data

struct SliceData: Identifiable {
    let label: String
    let tokens: Int
    let cost: Double
    let color: Color

    var id: String { label }
}

enum MetricMode {
    case tokens, cost

    var label: String {
        switch self {
        case .tokens: "Token"
        case .cost: "费用"
        }
    }
}

// MARK: - Donut Card

private struct DonutCardView: View {
    @Environment(\.classicPalette) private var palette
    let title: String
    let icon: String
    let slices: [SliceData]
    @State private var mode: MetricMode = .tokens

    private var total: Double {
        switch mode {
        case .tokens: Double(slices.reduce(0) { $0 + $1.tokens })
        case .cost: slices.reduce(0) { $0 + $1.cost }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 0) {
                HStack(spacing: 5) {
                    Image(systemName: icon)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.secondaryText)
                        .frame(width: 13)
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.sectionTitle)
                        .lineLimit(1)
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                Spacer()
                MetricToggleView(mode: $mode)
                    .layoutPriority(1)
            }

            if slices.isEmpty || total == 0 {
                Text("暂无数据")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.caption)
                    .frame(maxWidth: .infinity)
                    .frame(height: 80)
            } else {
                VStack(spacing: 12) {
                    DonutShape(slices: slices, mode: mode, total: total)
                        .frame(width: 90, height: 90)

                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(slices) { slice in
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(slice.color)
                                    .frame(width: 7, height: 7)
                                // Middle truncation: same-prefix projects (org/repo-a vs
                                // org/repo-b) only differ at the tail, so keep it visible.
                                Text(slice.label)
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.legendLabel)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                                    .help(slice.label)
                                Spacer(minLength: 4)
                                Text(valueText(slice))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.legendValue)
                                Text(percentage(slice))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.caption)
                                    .frame(width: 42, alignment: .trailing)
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(palette.card)
        .cornerRadius(4)
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(palette.rule, lineWidth: 1))
        .animation(.easeInOut(duration: 0.28), value: slices.map { "\($0.label):\($0.tokens):\($0.cost)" }.joined(separator: "|"))
    }

    private func valueText(_ slice: SliceData) -> String {
        switch mode {
        case .tokens: Formatters.formatNumber(slice.tokens)
        case .cost: Formatters.formatCost(slice.cost)
        }
    }

    private func percentage(_ slice: SliceData) -> String {
        guard total > 0 else { return "0%" }
        let value: Double = mode == .tokens ? Double(slice.tokens) : slice.cost
        let pct = value / total * 100
        if pct < 0.1 { return "<0.1%" }
        return String(format: "%.1f%%", pct)
    }
}

// MARK: - Metric Toggle

private struct MetricToggleView: View {
    @Environment(\.classicPalette) private var palette
    @Binding var mode: MetricMode

    var body: some View {
        HStack(spacing: 2) {
            toggleButton(.tokens)
            toggleButton(.cost)
        }
        .padding(2)
        .background(palette.chip)
        .clipShape(Capsule())
    }

    private func toggleButton(_ m: MetricMode) -> some View {
        Button {
            mode = m
        } label: {
            Text(m.label)
                .font(.system(size: 11, weight: mode == m ? .medium : .regular))
                .foregroundStyle(mode == m ? palette.text : palette.secondaryText)
                .lineLimit(1)
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(mode == m ? palette.selectedSegment : Color.clear)
                .clipShape(Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Donut Shape

private struct DonutShape: View {
    @Environment(\.classicPalette) private var palette
    let slices: [SliceData]
    let mode: MetricMode
    let total: Double

    private let lineWidth: CGFloat = 11

    var body: some View {
        ZStack {
            Circle()
                .stroke(palette.rule, lineWidth: lineWidth)

            Canvas { context, size in
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let radius = min(size.width, size.height) / 2 - lineWidth / 2
                var startAngle = Angle.degrees(-90)

                for slice in slices {
                    let value: Double = mode == .tokens ? Double(slice.tokens) : slice.cost
                    let fraction = total > 0 ? value / total : 0
                    let sweep = Angle.degrees(fraction * 360)
                    let endAngle = startAngle + sweep

                    var path = Path()
                    path.addArc(center: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: false)

                    context.stroke(path, with: .color(slice.color), style: StrokeStyle(lineWidth: lineWidth, lineCap: .butt))

                    startAngle = endAngle
                }
            }

            VStack(spacing: 1) {
                Text(mode == .tokens ? "Tokens" : "预估")
                    .font(.system(size: 9))
                    .foregroundStyle(palette.hint)
                Text(centerLabel)
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(palette.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
        }
    }

    private var centerLabel: String {
        switch mode {
        case .tokens:
            let t = Int(total)
            if t >= 1_000_000_000 { return String(format: "%.1fB", Double(t) / 1_000_000_000) }
            if t >= 1_000_000 { return String(format: "%.1fM", Double(t) / 1_000_000) }
            if t >= 1_000 { return String(format: "%.1fK", Double(t) / 1_000) }
            return "\(t)"
        case .cost:
            return Formatters.formatCost(total)
        }
    }
}
