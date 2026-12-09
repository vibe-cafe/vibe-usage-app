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

private extension RecentUsageMetric {
    @MainActor var columnX: CGFloat {
        CGFloat(Self.allCases.firstIndex(of: self)!) * RecentUsageStrip.columnStep
    }

    var name: String {
        switch self {
        case .cost: "预估费用"
        case .token: "总 Token"
        case .cached: "缓存 Token"
        case .activeTime: "活跃时长"
        }
    }
}

/// 五个数字写出来的样子；nil 是还在读（画灰块）。
struct RecentUsageStripValues: Equatable {
    var cost: String?
    var token: String?
    var cached: String?
    var active: String?
    var work: String?
    var amounts: [RecentUsageMetric: Double] = [:]
    var selection = RecentUsageRowSelection()
    var hero: RecentUsageMetric
    /// The curve has nothing to draw (「暂无数据」, no exact value to hover).
    var isEmpty = false
    /// What dims a figure: 费用, Token and 缓存 when the period has no usage or
    /// none could be read, 活跃 when active time was read and is zero. Each
    /// figure answers for itself, whatever the curve draws (#286).
    var usageEmpty = false
    var activeEmpty = false
    var faded = false
    var exactActive: String?
    var activityHelp: String?
    /// 选中费用、Token 或缓存时的精确值，以及可选的换单位提示。
    var exactHero: String?
    var heroHint: String?

    func isMuted(_ metric: RecentUsageMetric) -> Bool {
        metric == .activeTime ? activeEmpty : usageEmpty
    }

    func value(_ metric: RecentUsageMetric) -> String? {
        switch metric {
        case .cost: cost
        case .token: token
        case .cached: cached
        case .activeTime: active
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

/// 四格共用一条底线，选中指标的那一段加亮。
struct RecentUsageStrip: View {
    @Environment(\.modernTheme) private var theme
    let numbers: RecentUsageStripValues
    static let gap: CGFloat = 16
    static let width = ModernTheme.panelWidth - 2 * ModernTheme.textInset
    /// 每格从整行的四等分点起头（116 pt 一格，正好是订阅配额名字那一列的宽），
    /// 所以「Token」和订阅配额的「5h」左边对齐。
    static let columnStep = width / 4
    static let columnWidth: CGFloat = columnStep - gap

    var body: some View {
        let size = Self.size(numbers)
        HStack(alignment: .top, spacing: Self.gap) {
            ForEach(RecentUsageMetric.allCases, id: \.self) { metric in
                RecentUsageStripCell(metric: metric, numbers: numbers, size: size)
                    .frame(width: metric == .activeTime ? Self.columnStep : Self.columnWidth, alignment: .leading)
                    .zIndex(metric == .activeTime || metric == numbers.hero ? 1 : 0)
            }
        }
        .frame(height: RecentUsageStripLayout.stripHeight, alignment: .top)
        .background(alignment: .bottom) {
            Rectangle().fill(theme.hairline).frame(height: 1)
        }
    }

    static let fullSize: CGFloat = 30

    /// 四个数字同一个字号：30 pt 放得下就 30 pt，哪一个太长（六位数的钱）就四个一起小一号，最小 20 pt。
    /// 符号的缝和单位字号的取整不随字号等比，按比例算出的字号放不下时再往下减 1 pt。
    static func size(_ numbers: RecentUsageStripValues) -> CGFloat {
        let parts = RecentUsageMetric.allCases.compactMap { numbers.value($0).map { RecentUsageNumber.parts($0) } }
        func widest(_ size: CGFloat) -> CGFloat { parts.map { RecentUsageStripNumber.width($0, size: size) }.max() ?? 0 }
        guard widest(fullSize) > columnWidth else { return fullSize }
        var size = max(20, (fullSize * columnWidth / widest(fullSize)).rounded(.down))
        while size > 20, widest(size) > columnWidth { size -= 1 }
        return size
    }
}

/// 四列的数字浮层和峰值标签都用曲线的坐标定位。
struct RecentUsageStripHover: View {
    @Environment(\.recentUsagePeakLabel) private var peakLabel
    let metric: RecentUsageMetric
    let primary: String?
    let secondary: String?
    @State private var size = CGSize.zero

    static func frame(for metric: RecentUsageMetric, size: CGSize, peakLabel: CGRect) -> CGRect {
        let right = RecentUsageStrip.width
        let preferred = max(0, metric.columnX - (metric == .activeTime ? 44 : 2))
        let x = preferred + size.width >= right - 12 ? right - size.width : preferred
        var frame = CGRect(origin: CGPoint(x: x, y: 4 - RecentUsageStripLayout.stripGap), size: size)
        let padded = RecentUsagePlotLayout.paddedPeakLabel(peakLabel)
        guard frame.intersects(padded) else { return frame }

        let leftEdge = max(0, padded.minX)
        let rightEdge = min(right, padded.maxX)
        if size.width >= rightEdge - leftEdge && frame.minY <= padded.minY && frame.maxY >= padded.maxY {
            frame.origin.x = min(leftEdge, max(x, rightEdge - size.width))
        } else {
            frame.origin.y = padded.maxY
        }
        return frame
    }

    var body: some View {
        let frame = Self.frame(for: metric, size: size, peakLabel: peakLabel)
        RecentUsageHoverBlock(primary: primary, secondary: secondary)
            .frame(maxWidth: RecentUsageStrip.width)
            .fixedSize()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .offset(x: frame.minX - metric.columnX,
                    y: RecentUsageStripLayout.stripHeight + RecentUsageStripLayout.stripGap + frame.minY)
    }
}

/// 点任一格选中它的曲线。再次点已选中的费用或 Token 会切换单位。
struct RecentUsageStripCell: View {
    @Environment(\.modernTheme) private var theme
    @Environment(AppState.self) private var appState
    @Environment(\.recentUsagePreview) private var preview
    let metric: RecentUsageMetric
    let numbers: RecentUsageStripValues
    let size: CGFloat

    @State private var hovered = false
    @State private var previousText: String?
    @State private var previousSelection: RecentUsageRowSelection?

    private var isCurve: Bool { metric == numbers.hero }
    private var muted: Bool { numbers.isMuted(metric) }

    var body: some View {
        Button {
            guard !numbers.faded else { return }
            appState.modernPanel.clickFigure(metric)
        } label: { label }
        .buttonStyle(.plain)
        .allowsHitTesting(!numbers.faded)
        .onHover { hovered = $0 }
        .overlay(alignment: .topLeading) {
            if metric == .activeTime, hovered || preview.activityHovered,
               numbers.exactActive != nil || numbers.activityHelp != nil {
                RecentUsageStripHover(metric: metric, primary: numbers.exactActive, secondary: numbers.activityHelp)
                    .allowsHitTesting(false)
            } else if isCurve, metric != .activeTime, !numbers.faded, hovered || preview.heroHovered,
                      let exact = numbers.exactHero {
                RecentUsageStripHover(metric: metric, primary: exact, secondary: numbers.heroHint)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityLabel("\(metric.name) \(numbers.value(metric) ?? "加载中")")
        .accessibilityAddTraits(isCurve ? .isSelected : [])
    }

    private var label: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(metric.rawValue)
                .font(ModernTheme.text(11))
                // 比卡片标题（13 pt 半粗、62 %）弱一级：45 %；选中或指着的只亮到 72 %，选中靠底下那段亮线。
                .foregroundStyle(theme.text.opacity(isCurve || hovered && !numbers.faded
                                                          ? (theme == .light ? 0.8 : 0.72)
                                                          : (theme == .light ? 0.56 : 0.45)))
                .lineLimit(1)
                .fixedSize()
                .frame(height: RecentUsageStripLayout.stripNameHeight)
            Group {
                if let text = numbers.value(metric) {
                    let amount = numbers.amounts[metric]
                    // One rule for all four figures (#153, #157), whichever curve is shown:
                    // roll when a new period or filter first shows another text in this
                    // panel. Opening, an account change, Reduce Motion, a sync, a curve or
                    // unit click replace the text directly.
                    let roll = numbers.selection.animates && previousSelection != numbers.selection &&
                        previousSelection?.presentation == numbers.selection.presentation &&
                        previousText != nil && previousText != text && !numbers.faded
                    RecentUsageStripNumber(parts: RecentUsageNumber.parts(text), size: size, isMuted: muted,
                                           row: .metric(metric))
                        .recentUsageRoll(amount: amount, trigger: text, animated: roll)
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
    /// 最长的数会超出列宽）。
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
