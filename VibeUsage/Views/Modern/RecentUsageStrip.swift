import SwiftUI

enum RecentUsageStripLayout {
    static let stripTop: CGFloat = -2.5
    static let stripNameHeight: CGFloat = 14
    static let stripValueHeight: CGFloat = 32
    static let stripBottom: CGFloat = 8
    static let stripHeight: CGFloat = stripNameHeight + stripValueHeight + stripBottom
    static let stripGap: CGFloat = 10
    static let stripCurveHeight: CGFloat = 128
    static let bodyHeight = stripTop + stripHeight + stripGap + stripCurveHeight + 20
}

enum RecentUsageStripMetric: Hashable {
    case cost, token, cached, active

    var name: String {
        switch self {
        case .cost: "预估费用"
        case .token: "总 Token"
        case .cached: "缓存 Token"
        case .active: "活跃时长"
        }
    }

    /// Compact labels above the figures.
    var shortName: String {
        switch self {
        case .cost: "费用"
        case .token: "Token"
        case .cached: "缓存"
        case .active: "活跃"
        }
    }

    /// The cache figure has no time series.
    var chartMode: ChartMode? {
        switch self {
        case .cost: .cost
        case .token: .token
        case .active: .activeTime
        case .cached: nil
        }
    }

    static let four: [RecentUsageStripMetric] = [.cost, .token, .cached, .active]
}

/// 五个数字写出来的样子；nil 是还在读（画灰块）。
struct RecentUsageStripValues: Equatable {
    var cost: String?
    var token: String?
    var cached: String?
    var active: String?
    var work: String?
    var amounts: [RecentUsageStripMetric: Double] = [:]
    var costRoll = 0
    var selection = RecentUsageRowSelection()
    var hero: ChartMode
    var isEmpty = false
    var faded = false
    var exactActive: String?
    var activityHelp: String?
    /// 曲线画的那个数字（费用或 Token）的精确值，和点一下会怎样。
    var exactHero: String?
    var heroHint: String?

    func value(_ metric: RecentUsageStripMetric) -> String? {
        switch metric {
        case .cost: cost
        case .token: token
        case .cached: cached
        case .active: active
        }
    }

    var heroMetric: RecentUsageStripMetric {
        switch hero {
        case .cost: .cost
        case .token: .token
        case .activeTime: .active
        }
    }
}
/// The first line of the expanded details.
struct ModernDetailsWorkTimeRow: View {
    @Environment(\.modernTheme) private var theme
    @Environment(AppState.self) private var appState

    var body: some View {
        let summary = appState.isLoadingActivity ? nil : appState.activity?.summary
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("AI 工时")
                .font(ModernTheme.text(12, .medium))
                .foregroundStyle(theme.secondaryText)
            Spacer(minLength: 0)
            Text(summary.map { RecentUsageNumber.duration($0.workSeconds) } ?? "—")
                .font(ModernTheme.mono(13, .medium))
                .foregroundStyle(theme.text)
        }
        .frame(height: 20)
    }
}

/// 一排四格（Vercel 统计栏的做法）：四格等宽撑满整行，格子之间一条竖线，整排下面一条细线；
/// 曲线画的那一格名字亮起来、底下的细线换成一段亮线。
struct RecentUsageStrip: View {
    @Environment(\.modernTheme) private var theme
    let numbers: RecentUsageStripValues
    /// 格子之间 16 pt，竖线在正中。
    static let gap: CGFloat = 16
    /// 每格从整行的四等分点起头（116 pt 一格，正好是订阅配额名字那一列的宽），
    /// 所以「Token」和订阅配额的「5h」左边对齐；竖线落在每格起头前 8 pt。
    static let columnStep: CGFloat = (ModernTheme.panelWidth - 2 * ModernTheme.textInset) / 4
    static let columnWidth: CGFloat = columnStep - gap

    var body: some View {
        let size = Self.size(numbers)
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(RecentUsageStripMetric.four.enumerated()), id: \.element) { index, metric in
                if index > 0 {
                    Rectangle()
                        .fill(theme.hairline)
                        .frame(width: 1, height: RecentUsageStripLayout.stripHeight - Self.dividerInset.top - Self.dividerInset.bottom)
                        .padding(.top, Self.dividerInset.top)
                        .padding(.horizontal, (Self.gap - 1) / 2)
                }
                RecentUsageStripCell(metric: metric, numbers: numbers, size: size)
                    .frame(width: index == 3 ? Self.columnStep : Self.columnWidth, alignment: .leading)
                    .zIndex(metric == .active || metric == numbers.heroMetric ? 1 : 0)
            }
        }
        .frame(height: RecentUsageStripLayout.stripHeight, alignment: .top)
        .background(alignment: .bottom) {
            Rectangle().fill(theme.hairline).frame(height: 1)
        }
    }

    static let fullSize: CGFloat = 30
    static let dividerInset: (top: CGFloat, bottom: CGFloat) = (2, 8)

    /// 四个数字同一个字号：30 pt 放得下就 30 pt，哪一个太长（六位数的钱）就四个一起小一号，最小 20 pt。
    /// 符号的缝和单位字号的取整不随字号等比，按比例算出的字号放不下时再往下减 1 pt。
    static func size(_ numbers: RecentUsageStripValues) -> CGFloat {
        let parts = RecentUsageStripMetric.four.compactMap { numbers.value($0).map { RecentUsageNumber.parts($0) } }
        func widest(_ size: CGFloat) -> CGFloat { parts.map { RecentUsageStripNumber.width($0, size: size) }.max() ?? 0 }
        guard widest(fullSize) > columnWidth else { return fullSize }
        var size = max(20, (fullSize * columnWidth / widest(fullSize)).rounded(.down))
        while size > 20, widest(size) > columnWidth { size -= 1 }
        return size
    }
}

/// 指着「活跃」的浮层：左边比格子早 44 pt 起头；右边到了卡片文字边（28 pt）附近就贴住文字边，
/// 长到放不下时往左挪，不伸出卡片，也不让曲线右上角的峰值标签从它右边露出一截。
struct RecentUsageActiveHover: View {
    let primary: String?
    let secondary: String?
    @State private var width: CGFloat = 0

    /// Leave the rightmost 48 pt clear for the curve's peak label, or cover it completely.
    private static let peakLabelWidth: CGFloat = 48

    static func x(width: CGFloat) -> CGFloat {
        let step = RecentUsageStrip.columnStep
        return width - 44 > step - peakLabelWidth ? step - width : -44
    }

    var body: some View {
        RecentUsageHoverBlock(primary: primary, secondary: secondary)
            .fixedSize()
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .offset(x: Self.x(width: width), y: RecentUsageStripLayout.stripHeight + 4)
    }
}

/// 一格：名字 11 pt 在上，数字在下。点费用、Token、活跃，曲线换成它（已经是它时，费用和 Token 换单位）；
/// 缓存只是数字，不亮、不能点。
struct RecentUsageStripCell: View {
    @Environment(\.modernTheme) private var theme
    @Environment(AppState.self) private var appState
    @Environment(\.recentUsagePreview) private var preview
    let metric: RecentUsageStripMetric
    let numbers: RecentUsageStripValues
    let size: CGFloat

    @State private var hovered = false
    @State private var previousText: String?
    @State private var previousSelection: RecentUsageRowSelection?


    private var isCurve: Bool { metric.chartMode == numbers.hero }
    private var clickable: Bool { metric.chartMode != nil && !numbers.faded }
    private var muted: Bool { numbers.isEmpty && metric != .active }

    var body: some View {
        Group {
            if let mode = metric.chartMode {
                Button {
                    guard !numbers.faded else { return }
                    if appState.modernPanel.hero == mode {
                        if mode != .activeTime { appState.modernPanel.usage.toggleHeroUnit() }
                    } else {
                        appState.modernPanel.hero = mode
                    }
                } label: { label }
                .buttonStyle(.plain)
                .allowsHitTesting(!numbers.faded)
            } else {
                label
            }
        }
        .onHover { hovered = $0 }
        .overlay(alignment: .topLeading) {
            if metric == .active, hovered || preview.activityHovered,
               numbers.exactActive != nil || numbers.activityHelp != nil {
                RecentUsageActiveHover(primary: numbers.exactActive, secondary: numbers.activityHelp)
                    .allowsHitTesting(false)
            } else if isCurve, metric != .active, clickable, hovered || preview.heroHovered,
                      let exact = numbers.exactHero {
                // 12-01 大数字的浮层：精确值，点一下换单位。
                RecentUsageHoverBlock(primary: exact, secondary: numbers.heroHint)
                    .fixedSize()
                    .offset(x: -2, y: RecentUsageStripLayout.stripHeight + 4)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityLabel("\(metric.name) \(numbers.value(metric) ?? "加载中")")
    }

    private var label: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(metric.shortName)
                .font(ModernTheme.text(11))
                // 比卡片标题（13 pt 半粗、62 %）弱一级：45 %；选中或指着的只亮到 72 %，选中靠底下那段亮线。
                .foregroundStyle(theme.text.opacity(isCurve || hovered && clickable
                                                          ? (theme == .light ? 0.8 : 0.72)
                                                          : (theme == .light ? 0.56 : 0.45)))
                .lineLimit(1)
                .fixedSize()
                .frame(height: RecentUsageStripLayout.stripNameHeight)
            Group {
                if let text = numbers.value(metric) {
                    let amount = numbers.amounts[metric]
                    let roll = numbers.selection.animates && previousSelection != numbers.selection &&
                        previousSelection?.presentation == numbers.selection.presentation &&
                        previousText != nil && previousText != text && !numbers.faded
                    RecentUsageStripNumber(parts: RecentUsageNumber.parts(text), size: size, isMuted: muted,
                                           row: metric.chartMode.map(RecentUsageRow.metric))
                        .recentUsageRoll(amount: amount, trigger: metric == .cost ? String(numbers.costRoll) : text,
                                         animated: metric == .cost || roll)
                        .onChange(of: numbers, initial: true) { _, latest in
                            if !latest.faded {
                                previousText = text
                                previousSelection = latest.selection
                            }
                        }
                } else {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(theme.placeholder)
                        .frame(width: 56, height: 18)
                        .padding(.bottom, 3)
                        .accessibilityLabel("加载中")
                        .onAppear { previousText = nil }
                }
            }
            .frame(height: RecentUsageStripLayout.stripValueHeight, alignment: .bottomLeading)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .frame(height: RecentUsageStripLayout.stripHeight, alignment: .top)
        .overlay(alignment: .bottom) {
            // 选中：底下的细线换成一段亮线。
            if isCurve {
                Rectangle().fill(theme.ink.opacity(0.92)).frame(height: 1.5)
            }
        }
        .contentShape(Rectangle())
    }
}

/// 大数字的写法（#257，维护者 2026-12-05），按字号等比缩小：整数和小数同一个字号、同一个颜色，
/// 细体、字距收紧 6 %，等宽字的小数点两边各收 0.1 em；货币符号和单位是数字的六成大、字重高一级
/// （`figureUnitFace`），笔画和数字一样粗，贴着数字的底线。没有用量时全部 30 %。
struct RecentUsageStripNumber: View {
    @Environment(\.modernTheme) private var theme
    let parts: [RecentUsageNumberPart]
    let size: CGFloat
    var isMuted = false
    var row: RecentUsageRow?

    private var k: CGFloat { size / 44 }
    private var unitFont: Font { .custom(theme.figureUnitFace, fixedSize: Self.unitSize(size)) }

    static func unitSize(_ size: CGFloat) -> CGFloat { max(11, (size * 0.6).rounded()) }
    /// 小数点两边各收的量（em）。
    static let pointTightening: CGFloat = 0.1
    /// 货币符号和数字之间的缝。
    static let symbolGap: CGFloat = 2.5

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                piece(part, next: index + 1 < parts.count ? parts[index + 1] : nil)
            }
        }
        // 没读到的「—」一律退后，不和读到的数字抢。
        .foregroundStyle(isDash ? theme.tertiaryText : isMuted ? theme.mutedFigure : theme.text)
        .lineLimit(1)
        .fixedSize()
        .padding(.leading, -leadingInk)
        // 行高收到字号，基线落在格子底上方约五分之一处。
        .frame(height: size, alignment: .center)
    }

    private var isDash: Bool { !parts.contains { $0.text.contains(where: \.isNumber) } }

    private var leadingInk: CGFloat {
        guard let first = parts.first, let char = first.text.first else { return 0 }
        let isDigit = first.role == .integer || first.role == .fraction
        let font = CTFontCreateWithName((isDigit ? theme.figureFace : theme.figureUnitFace) as CFString,
                                        isDigit ? size : Self.unitSize(size), nil)
        var units = Array(String(char).utf16)
        var glyphs = [CGGlyph](repeating: 0, count: units.count)
        guard CTFontGetGlyphsForCharacters(font, &units, &glyphs, units.count) else { return 0 }
        return max(0, CTFontGetBoundingRectsForGlyphs(font, .horizontal, glyphs, nil, 1).minX)
    }

    @ViewBuilder
    private func piece(_ part: RecentUsageNumberPart, next: RecentUsageNumberPart?) -> some View {
        switch part.role {
        case .symbol:
            Text(part.text)
                .font(unitFont)
                .foregroundStyle(isMuted ? theme.mutedFigure : theme.tertiaryText)
                .padding(.trailing, Self.symbolGap)
        case .integer:
            digits(part.text)
                .font(theme.figure(size))
                .tracking(ModernTheme.figureTracking * size)
        case .fraction:
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(".")
                    .padding(.horizontal, -Self.pointTightening * size)
                digits(part.text).tracking(ModernTheme.figureTracking * size)
            }
            .font(theme.figure(size))
        case .unit:
            Text(part.text)
                .font(unitFont)
                .foregroundStyle(isMuted ? theme.mutedFigure : theme.secondaryText)
                .padding(.leading, 2 * k)
                .padding(.trailing, next?.role == .integer ? 7 * k : 0)
        }
    }

    /// The digits of either run, reported to view tests (a change in the
    /// decimal alone rolls too: 0.2h → 0.3h).
    @ViewBuilder
    private func digits(_ text: String) -> some View {
        if let row {
            RecentUsageNumberText(text: Text(text), row: row)
        } else {
            Text(text)
        }
    }

    /// 这个数字按 `size` 写出来有多宽（等宽字，一个字 0.6 em；汉字单位 1 em）。字距收紧不作用在
    /// 一段字的最后一个字后面，所以整数和小数每段补回 0.06 em（两段在 30 pt 下共 3.6 pt；不补，
    /// 最长的数会顶到格子的竖线）。
    static func width(_ parts: [RecentUsageNumberPart], size: CGFloat) -> CGFloat {
        let k = size / 44, unit = unitSize(size), tracking = -ModernTheme.figureTracking
        func run(_ count: Int) -> CGFloat { CGFloat(count) * (0.6 - tracking) * size + tracking * size }
        var width: CGFloat = 0
        for (index, part) in parts.enumerated() {
            switch part.role {
            case .symbol: width += CGFloat(part.text.count) * 0.6 * unit + symbolGap
            case .integer: width += run(part.text.count)
            case .fraction: width += (0.6 - 2 * pointTightening) * size + run(part.text.count)
            case .unit:
                width += part.text.reduce(0) { $0 + ($1.isASCII ? 0.6 : 1) * unit } + 2 * k
                if index + 1 < parts.count, parts[index + 1].role == .integer { width += 7 * k }
            }
        }
        return width
    }
}
