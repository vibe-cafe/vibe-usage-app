import SwiftUI

private enum QuotaRowLayout {
    static let nameLine: CGFloat = 15
    static let barLine: CGFloat = 13
    static let height = nameLine + barLine
    static let appTile: CGFloat = 26
    static let appGlyph: CGFloat = 19
    static let appDot: CGFloat = 9
}

struct ModernQuotaRows: View {
    let overview: QuotaOverviewDisplay
    let select: (ProviderRateLimit.Provider) -> Void
    var fix: (QuotaSubscriptionDisplay) -> Void = { _ in }

    @Environment(AppState.self) private var appState
    private var selected: ProviderRateLimit.Provider? {
        guard appState.quotaCardProviders.count > 1 else { return nil }
        return appState.modernPanel.selectedSubscription
    }

    @Environment(\.modernQuotaPreview) private var preview
    @State private var hoveredBadge: ProviderRateLimit.Provider?

    private var slots: Int { overview.rows.count + (overview.remainder == nil ? 0 : 1) }
    private var gap: CGFloat { slots >= 4 ? 7 : 12 }
    private var shownBadge: ProviderRateLimit.Provider? { hoveredBadge ?? preview.hoveredOverviewBadge }
    @State private var foldOpen = false
    private var isExpanded: Bool {
        overview.remainder != nil && (foldOpen || preview.overviewExpanded)
    }
    private var shownRows: [QuotaSubscriptionDisplay] {
        isExpanded ? overview.rows + (overview.remainder?.hiddenRows ?? []) : overview.rows
    }

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(overview.rows.enumerated()), id: \.element.provider) { index, row in
                if index > 0 { rule }
                quotaRow(row)
            }
            if let remainder = overview.remainder {
                rule
                ModernQuotaRemainder(remainder: remainder, expanded: isExpanded, badgeHover: { on in
                    hoveredBadge = on ? remainder.hiddenRows.first?.provider : nil
                }, tap: {
                    hoveredBadge = nil
                    appState.modernPanel.animateDisclosure { foldOpen.toggle() }
                })
                if isExpanded {
                    ModernDisclosureBox(vertical: 6) {
                        VStack(spacing: 0) {
                            ForEach(Array(remainder.hiddenRows.enumerated()), id: \.element.provider) { index, row in
                                if index > 0 { rule }
                                quotaRow(row)
                            }
                        }
                    }
                    .padding(.top, 4)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, overview.remainder == nil ? 1.5 : 0)
        .overlayPreferenceValue(ModernQuotaBadgeAnchorKey.self) { anchors in
            GeometryReader { proxy in
                if let provider = shownBadge, let anchor = anchors[provider] {
                    let rect = proxy[anchor]
                    ModernQuotaPopover(anchor: rect) {
                        if let row = shownRows.first(where: { $0.provider == provider }) {
                            ModernQuotaRowPopoverContent(row: row)
                        } else if let remainder = overview.remainder {
                            ModernQuotaRemainderPopoverContent(remainder: remainder)
                        }
                    }
                }
            }
        }
    }

    private func quotaRow(_ row: QuotaSubscriptionDisplay) -> some View {
        ModernQuotaRow(row: row, gap: gap, selectable: overview.total > 1, badgeHover: { hovered in
            if hovered { hoveredBadge = row.provider }
            else if hoveredBadge == row.provider { hoveredBadge = nil }
        }, isSelected: selected == row.provider, fix: { fix(row) }) {
            select(row.provider)
        }
    }

    /// The space between rows. No line: next to the tick gauges a divider read as clutter
    /// (maintainer, 2026-12-04, after a product manager's review). Same height as the old rule.
    private var rule: some View {
        Color.clear.frame(height: gap)
    }
}
struct ModernQuotaBadgeAnchorKey: PreferenceKey {
    static let defaultValue: [ProviderRateLimit.Provider: Anchor<CGRect>] = [:]
    static func reduce(value: inout [ProviderRateLimit.Provider: Anchor<CGRect>],
                       nextValue: () -> [ProviderRateLimit.Provider: Anchor<CGRect>]) {
        // 一家有两格都快了时，浮层从第一格弹出。
        value.merge(nextValue()) { first, _ in first }
    }
}

extension QuotaSubscriptionDisplay {
    var rowWindows: [QuotaPanelMeter] {
        let split = ModernQuotaWindows.split(self)
        return [split.short, split.long].compactMap { $0 }
    }

    // Keep region-specific copy in the native panel. Skins receive the short comment.
    var emptyRowMessage: String? {
        switch readState {
        case .paused: stateTitle
        case .organizationPolicy: QuotaStatusText.policyBlocksReading
        default: signInHint ?? comment
        }
    }

    /// A sign-in Vibe Usage cannot do itself: where to do it, in a few words,
    /// instead of a button that would only open a Settings row with nothing to
    /// sign in on (#287, word for word the Windows app's). Cursor (its own
    /// sign-in in Settings) and ZCode (its key) keep their way to Settings.
    var signInHint: String? {
        guard readState == .needsLogin || readState == .loginExpired else { return nil }
        // OpenCode renews an expired sign-in by itself once it is opened (unlike
        // a rejected one): the row says what the popover says.
        if provider == .opencodeGo && liveFailure == .credentialsExpired { return stateTitle }
        let again = readState == .loginExpired
        switch provider {
        case .cursor, .zCode: return nil
        case .grok: return again ? "运行 grok login 重新登录" : "运行 grok login 登录"
        default: return "在 \(provider.signInApp) 里\(again ? "重新登录" : "登录")"
        }
    }

    enum Recovery: String { case login = "去登录", retry = "重试", settings = "去设置" }

    var recovery: Recovery? {
        switch readState {
        case .needsLogin, .loginExpired:
            switch provider {
            case .cursor: .login
            case .zCode: .settings
            default: nil
            }
        case .readFailed: .retry
        case .nonSubscriptionLogin: .settings
        default:
            switch action {
            case .retry: .retry
            case .cursorSettings: .settings
            case nil: nil
            }
        }
    }
}

struct ModernQuotaRow: View {
    @Environment(\.modernTheme) private var theme
    let row: QuotaSubscriptionDisplay
    let gap: CGFloat
    let selectable: Bool
    var badgeHover: (Bool) -> Void = { _ in }
    var isSelected = false
    var fix: (() -> Void)? = nil
    let action: () -> Void
    static let nameWidth: CGFloat = 116
    /// 两根条中间 25 pt。
    static let meterGap: CGFloat = 25

    @Environment(\.modernQuotaPreview) private var preview
    @State private var hoverState = false

    private var isHovered: Bool { hoverState || preview.hoveredOverviewRow == row.provider }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            if selectable {
                Button(action: action) { rowContent }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Self.accessibilityLabel(for: row))
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
            } else {
                rowContent
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Self.accessibilityLabel(for: row))
            }
            if let fixLabel, let fix {
                Button(action: fix) {
                    HStack(spacing: 6) {
                        Text(fixLabel).font(ModernTheme.text(13))
                        Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
                    }
                    .frame(height: QuotaRowLayout.nameLine)
                    .contentShape(Rectangle())
                }
                .buttonStyle(ModernTextButtonStyle(color: theme.strongText))
                .accessibilityLabel("\(row.provider.displayName)，\(fixLabel)")
            }
        }
        .accessibilityElement(children: .contain)
        .onHover { on in
            hoverState = on
            badgeHover(on)
        }
    }

    private var rowContent: some View {
        HStack(alignment: .top, spacing: 0) {
            appNameCell
                .frame(width: Self.nameWidth, height: QuotaRowLayout.height, alignment: .leading)
            HStack(alignment: .top, spacing: Self.meterGap) {
                ForEach(Array(meters.enumerated()), id: \.offset) { _, meter in
                    ModernQuotaMeter(content: meter, mode: row.mode, dimmed: keepsStateBesideMeters)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .frame(height: QuotaRowLayout.height, alignment: .top)
        .background {
            if selectable && (isHovered || isSelected) {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(theme.text.opacity(isSelected ? 0.1 : 0.06))
                    .padding(.horizontal, -8)
                    .padding(.vertical, -(gap - 1) / 2)
            }
        }
        .contentShape(Rectangle().inset(by: -(gap - 1) / 2))
    }

    private var fixLabel: String? {
        guard row.rowWindows.isEmpty, !row.showsSkeleton else { return nil }
        return row.recovery?.rawValue
    }

    /// 读得到数字、但整家另有一句话要说（已暂停读取、组织策略）。
    private var keepsStateBesideMeters: Bool {
        !row.rowWindows.isEmpty && row.readState != .normal && !row.showsSkeleton
    }

    private var meters: [ModernQuotaMeter.Content] {
        if row.showsSkeleton { return [.skeleton] }
        if row.rowWindows.isEmpty {
            return [.message(row.emptyRowMessage ?? "", messageColor)]
        }
        return row.rowWindows.map { .meter($0) }
    }

    static func accessibilityLabel(for row: QuotaSubscriptionDisplay) -> String {
        var parts = [row.provider.displayName, row.planLabel].compactMap { $0 }
        let windows = row.rowWindows
        if windows.isEmpty {
            let reason = row.readState == .organizationPolicy || row.signInHint != nil ? row.emptyRowMessage : row.stateTitle
            parts += [reason ?? row.emptyRowMessage, row.detailReason].compactMap { $0 }
        }
        for meter in windows {
            if let percent = meter.percent(in: row.mode) {
                let direction = row.mode == .used ? "已用" : "剩余"
                parts.append("\(meter.label) \(direction) \(ModernQuotaFormat.percent(percent, mode: row.mode))%")
            }
            if let reset = resetText(meter, usedUp: meter.remaining == 0) { parts.append(reset) }
            parts += ModernQuotaRowPopoverContent.breakdownLines(for: meter).map { "其中 \($0)" }
        }
        for meter in row.rows where !windows.contains(meter) {
            let breakdown = ModernQuotaRowPopoverContent.breakdownLines(for: meter)
            if !breakdown.isEmpty {
                parts.append(meter.label)
                parts += breakdown.map { "其中 \($0)" }
            }
        }
        switch attention(for: row) {
        case .alert: parts.append("需要留意")
        case .paused where !windows.isEmpty: parts.append(row.stateTitle ?? "读取已暂停")
        case .stale:
            parts.append("显示上次读取的额度")
            if let reason = row.stateTitle { parts.append(reason) }
        default: break
        }
        if let source = row.sourceNote { parts.append(source) }
        return parts.joined(separator: "，")
    }
    /// 浮层里的几段：读取停了写原因；否则每个快了的额度一段，Fable 这类没有条的也算。
    /// 每段两行，第一行说哪个额度怎么了，第二行说什么时候（12-02「写的不是很好读」：
    /// 不再是「5h 88% 29 分钟后用完 ↻ 21:21」这样一串碎片）。
    static func popoverItems(_ row: QuotaSubscriptionDisplay) -> (alerts: [QuotaPopoverItem], sourceNote: String?) {
        (popoverAlerts(row), row.sourceNote)
    }

    static func popoverAlerts(_ row: QuotaSubscriptionDisplay, named: Bool = false) -> [QuotaPopoverItem] {
        let windows = row.rowWindows
        let prefix = named ? "\(row.provider.displayName) " : ""
        if row.readState != .normal || (row.rows.isEmpty && !named) {
            let title = row.stateTitle ?? row.comment
            return title.map { [.init(title: prefix + $0, detail: row.detailReason)] } ?? []
        }
        var hot = windows.filter { $0.tone != .neutral }
        if let extra = row.additionalAlert, !hot.contains(extra) { hot.append(extra) }
        // 收起的那几家没有自己的浮层，数字是多久前的写在这里，有别的提醒时排在它们后面。
        let age = named && row.showsOldNumbers
            ? row.sourceNote.map { QuotaPopoverItem(title: row.provider.displayName, detail: $0) } : nil
        return hot.map { meter in
            let name = "\(prefix)\(meter.label) 额度"
            let usedUp = meter.remaining == 0
            let title = usedUp ? "\(name)已用完" : meter.tone == .red ? "\(name)快用完了" : "\(name)用得偏快"
            var parts: [String] = []
            // 没有条的额度（Fable），卡上看不到它用了多少，这里写出来。
            if named, !windows.contains(meter), let percent = meter.percent(in: row.mode) {
                let value = ModernQuotaFormat.percent(percent, mode: row.mode)
                parts.append(row.mode == .used ? "已用 \(value)%" : "还剩 \(value)%")
            }
            if !usedUp, case .runsOutIn(let seconds) = meter.prediction {
                parts.append("预计 \(ModernQuotaFormat.roughly(seconds))后用完")
            }
            if named, let reset = resetText(meter, usedUp: usedUp) { parts.append(reset) }
            return .init(title: title, detail: parts.isEmpty ? nil : parts.joined(separator: "，"))
        } + [age].compactMap { $0 }
    }

    /// 「21:21 重置」「4 天后重置」；用完了的写「恢复」。
    static func resetText(_ meter: QuotaPanelMeter, usedUp: Bool) -> String? {
        guard let left = meter.timeUntilReset, let resetsAt = meter.resetsAt else { return nil }
        let verb = usedUp ? "恢复" : "重置"
        if left < 86_400 {
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm"
            return "\(formatter.string(from: resetsAt)) \(verb)"
        }
        return "\(max(1, Int((left / 86_400).rounded()))) 天后\(verb)"
    }

    private var messageColor: Color {
        switch row.readState {
        case .needsLogin, .loginExpired: theme.strongText
        case .normal where row.comment == "已用完": theme.strongText
        default: theme.secondaryText
        }
    }

    /// 这一家要不要提醒：某个额度快了，或者读取停了（数字还在），或者没读成、留着的数字已经旧了。
    enum Attention { case alert, paused, stale }
    static func attention(for row: QuotaSubscriptionDisplay) -> Attention? {
        if row.showsSkeleton { return nil }
        if row.readState == .paused { return .paused }
        if !row.rows.isEmpty && row.readState != .normal { return .stale }
        if row.tone != .neutral { return .alert }
        return row.showsOldNumbers ? .stale : nil
    }
    /// 行图标上的角标：一个数字都没有的行，原因已经写在条的位置，图标上不再挂角标（定稿）。
    /// 「其余 N 个」的汇总角标仍用 `attention(for:)`，收起时要看得出里面有一家暂停了。
    static func tileAttention(for row: QuotaSubscriptionDisplay) -> Attention? {
        row.rowWindows.isEmpty ? nil : attention(for: row)
    }

    private var appNameCell: some View {
        HStack(alignment: .center, spacing: 9) {
            ModernQuotaAppTile(attention: Self.tileAttention(for: row)) {
                ProviderGlyph(provider: row.provider, size: QuotaRowLayout.appGlyph).foregroundStyle(theme.strongText)
            }
            .anchorPreference(key: ModernQuotaBadgeAnchorKey.self, value: .bounds) { [row.provider: $0] }
            Text(row.provider.rowName)
                .font(ModernTheme.text(13, .medium))
                .foregroundStyle(theme.text)
                .lineLimit(1)
                .fixedSize()
            Spacer(minLength: 0)
        }
    }
}

struct ModernQuotaAppTile<Glyph: View>: View {
    @Environment(\.modernTheme) private var theme
    let attention: ModernQuotaRow.Attention?
    @ViewBuilder var glyph: Glyph

    var body: some View {
        glyph
            .frame(width: QuotaRowLayout.appTile, height: QuotaRowLayout.appTile)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(theme.text.opacity(0.07)))
            .overlay(alignment: .topTrailing) {
                if let attention {
                    ModernCornerBadge(attention: attention)
                        .offset(x: QuotaRowLayout.appDot * 0.41, y: -QuotaRowLayout.appDot * 0.41)
                }
            }
    }
}

/// 角标：淡黄底深色感叹号；读取停了是灰底暂停，读不到是灰底感叹号。外面一圈底色把它和图标分开。
struct ModernCornerBadge: View {
    @Environment(\.modernTheme) private var theme
    let attention: ModernQuotaRow.Attention
    var ring: Color?

    var body: some View {
        let dot = QuotaRowLayout.appDot
        ZStack {
            Circle().fill(ring ?? theme.badgeRing)
                .frame(width: dot + 3, height: dot + 3)
            Circle()
                .fill(attention == .alert ? theme.attention : Color(settingsHex: theme == .light ? 0x7B8188 : 0x8E9296))
                .frame(width: dot, height: dot)
            Image(systemName: attention == .paused ? "pause.fill" : "exclamationmark")
                .font(.system(size: dot * (attention == .paused ? 0.5 : 0.68), weight: .heavy))
                .foregroundStyle(theme == .light ? .white : Color(settingsHex: 0x1D2025))
        }
    }
}

private struct ModernQuotaPopover<Content: View>: View {
    let anchor: CGRect
    @ViewBuilder let content: Content
    var body: some View {
        content
            .fixedSize()
            .padding(.horizontal, 11)
            .padding(.top, 8)
            .padding(.bottom, 9)
            .background(RecentUsageBlockBackground(cornerRadius: 8))
            .offset(x: max(anchor.minX - 10, -8), y: anchor.maxY + 6)
            .allowsHitTesting(false)
    }
}

struct QuotaPopoverItem {
    let title: String
    let detail: String?
}

struct ModernQuotaMeter: View {
    @Environment(\.modernTheme) private var theme
    enum Content {
        case meter(QuotaPanelMeter)
        /// 整家读不到：一句话写在标签的位置，下面一根暗条。
        case message(String, Color)
        case skeleton
    }

    let content: Content
    let mode: QuotaDisplayMode
    /// 读取停了、数字是旧的：标签、数字和条压暗。
    var dimmed = false
    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                switch content {
                case .meter(let meter):
                    Text(meter.label)
                        .font(ModernTheme.mono(11))
                        .foregroundStyle(theme.secondaryText)
                    Spacer(minLength: 4)
                    if let value = meter.percent(in: mode) {
                        ModernMeterChip(value: value, mode: mode).fixedSize()
                    }
                case .message(let text, let color):
                    Text(text)
                        .font(ModernTheme.text(11))
                        .foregroundStyle(color)
                        .lineLimit(1)
                    // 撑起和数字一样高的行，字的底边才和别的行齐。
                    Text(" ").font(ModernTheme.mono(13))
                    Spacer(minLength: 0)
                case .skeleton:
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(theme.placeholder)
                        .frame(width: 50, height: 9)
                    Text(" ").font(ModernTheme.mono(13))
                    Spacer(minLength: 0)
                }
            }
            .frame(height: QuotaRowLayout.nameLine)
            bar
                .padding(.bottom, 2)
                .frame(height: QuotaRowLayout.barLine, alignment: .bottom)
        }
        .opacity(dimmed ? 0.4 : 1)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var bar: some View {
        switch content {
        case .meter(let meter):
            ModernQuotaBar(value: ModernGaugeValue(meter, mode: mode))
        case .message:
            ModernQuotaBar(value: nil)
        case .skeleton:
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(theme.placeholder)
                .frame(height: 5)
        }
    }
}
struct ModernQuotaRemainder: View {
    @Environment(\.modernTheme) private var theme
    let remainder: QuotaOverviewDisplay.Remainder

    /// 读屏：数量，加上收起的几家里有没有要留意的、读取暂停的。
    static func accessibilityLabel(for remainder: QuotaOverviewDisplay.Remainder) -> String {
        let attentions = remainder.hiddenRows.compactMap(ModernQuotaRow.attention(for:))
        var parts = ["其余 \(remainder.providers.count) 个订阅"]
        if attentions.contains(.alert) { parts.append("其中有需要留意的") }
        if attentions.contains(.paused) { parts.append("其中有读取已暂停的") }
        if attentions.contains(.stale) { parts.append("其中有显示上次读取额度的") }
        return parts.joined(separator: "，")
    }

    /// Any alert takes priority. Otherwise show the first badge in Settings order.
    var badgeAttention: ModernQuotaRow.Attention? {
        let attentions = remainder.hiddenRows.compactMap(ModernQuotaRow.attention(for:))
        return attentions.contains(.alert) ? .alert : attentions.first
    }

    var expanded = false
    var badgeHover: (Bool) -> Void = { _ in }
    var tap: () -> Void = {}
    private var countText: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text("其余 ")
            Text("\(remainder.providers.count)").font(ModernTheme.mono(13, .medium))
            Text(" 个")
        }
        .font(ModernTheme.text(13, .medium))
        .foregroundStyle(theme.secondaryText)
        .fixedSize()
    }

    var body: some View {
        Button(action: tap) {
            HStack(spacing: 0) {
                HStack(spacing: 6) {
                    ModernDisclosureChevron(expanded: expanded)
                    countText
                    if !expanded, let attention = badgeAttention {
                        ModernCornerBadge(attention: attention, ring: .clear)
                    }
                    Spacer(minLength: 0)
                }
                .frame(width: ModernQuotaRow.nameWidth, alignment: .leading)
                .anchorPreference(key: ModernQuotaBadgeAnchorKey.self, value: .bounds) { anchor in
                    guard !expanded, let first = remainder.providers.first else { return [:] }
                    return [first: anchor]
                }
                if !expanded {
                    HStack(spacing: 8) {
                        ForEach(remainder.providers, id: \.self) { provider in
                            ProviderGlyph(provider: provider, size: 14)
                                .frame(width: 14, height: 14)
                                .foregroundStyle(theme.tertiaryText)
                        }
                    }
                }
                Spacer(minLength: 12)
            }
            .frame(height: ModernDisclosureChevron.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { badgeHover($0 && !expanded) }
        .accessibilityLabel(Self.accessibilityLabel(for: remainder))
        .accessibilityValue(expanded ? "已展开" : "已收起")
    }
}

struct ModernQuotaRowPopoverContent: View {
    @Environment(\.modernTheme) private var theme
    let row: QuotaSubscriptionDisplay

    static func breakdownLines(for meter: QuotaPanelMeter) -> [String] {
        guard meter.usedPercent != nil else { return [] }
        return meter.breakdown.map { part in
            let percent = QuotaDisplayMode.used.classicBreakdownPercentText(used: part.utilization)
            return "\(part.label) 已用 \(percent)"
        }
    }

    var body: some View {
        let items = ModernQuotaRow.popoverItems(row)
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(row.provider.displayName)
                if let plan = row.planLabel { Text(plan) }
                if let credits = row.resetCreditsCount, credits > 0 {
                    Spacer(minLength: 14)
                    Text("重置券 \(credits) 张")
                }
            }
            .font(ModernTheme.text(11))
            .foregroundStyle(theme.secondaryText)
            if !items.alerts.isEmpty {
                ModernQuotaPopoverAlerts(items: items.alerts).padding(.top, 7)
            }
            if !row.rows.isEmpty {
                Rectangle().fill(theme.hairline).frame(height: 1).padding(.vertical, 8)
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                    ForEach(Array(row.rows.enumerated()), id: \.offset) { _, meter in
                        GridRow(alignment: .firstTextBaseline) {
                            Text(meter.label)
                                .font(ModernTheme.mono(11))
                                .foregroundStyle(theme.secondaryText)
                            if let percent = meter.percent(in: row.mode) {
                                ModernQuotaPopoverPercent(text: ModernQuotaFormat.percent(percent, mode: row.mode))
                                    .gridColumnAlignment(.trailing)
                            } else {
                                Text(meter.message ?? "—")
                                    .font(ModernTheme.text(11))
                                    .foregroundStyle(theme.secondaryText)
                            }
                            Text(ModernQuotaRow.resetText(meter, usedUp: meter.remaining == 0) ?? "")
                                .font(ModernTheme.text(11))
                                .foregroundStyle(theme.secondaryText)
                        }
                        let breakdown = Self.breakdownLines(for: meter)
                        if !breakdown.isEmpty {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(Array(breakdown.enumerated()), id: \.offset) { _, line in
                                    Text(line).accessibilityLabel("其中 \(line)")
                                }
                            }
                            .font(ModernTheme.text(11))
                            .foregroundStyle(theme.secondaryText)
                            .padding(.leading, 10)
                        }
                    }
                }
            }
            if let note = items.sourceNote {
                Text(note)
                    .font(ModernTheme.text(11))
                    .foregroundStyle(theme.secondaryText)
                    .padding(.top, 8)
            }
        }
        .fixedSize()
    }
}

/// 浮层里的提醒：标题一行、什么时候一行，和角标浮层一样。
struct ModernQuotaPopoverAlerts: View {
    @Environment(\.modernTheme) private var theme
    let items: [QuotaPopoverItem]

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(ModernTheme.text(12, .medium))
                        .foregroundStyle(theme.text)
                    if let detail = item.detail {
                        Text(detail)
                            .font(ModernTheme.text(11))
                            .foregroundStyle(theme.secondaryText)
                    }
                }
            }
        }
    }
}

struct ModernQuotaPopoverPercent: View {
    @Environment(\.modernTheme) private var theme
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(text)
                .font(ModernTheme.mono(12, .medium))
                .foregroundStyle(theme.text)
            Text("%")
                .font(ModernTheme.mono(12))
                .foregroundStyle(theme.tertiaryText)
        }
    }
}

/// 指着「其余 N 个」：要留意的写在最上面（带名字），下面每家一行主要的两个额度。
struct ModernQuotaRemainderPopoverContent: View {
    @Environment(\.modernTheme) private var theme
    let remainder: QuotaOverviewDisplay.Remainder

    /// 每家画几个额度（5h、7d，或者它最紧的那一个）。
    static func windows(_ row: QuotaSubscriptionDisplay) -> [QuotaPanelMeter] {
        let split = ModernQuotaWindows.split(row)
        return [split.short, split.long].compactMap { $0 }
    }

    /// 表格有几列额度：收起的几家里最多的那家有几个，至少一列。只放空白格子的一列不能有：
    /// 每家都只有一个额度（Cursor、Grok 都只有 7d）时，空的第二列会把第一列挤窄，
    /// 「7d」折成两行、数字叠在一起（外测 12-05）。
    static func slotCount(_ remainder: QuotaOverviewDisplay.Remainder) -> Int {
        max(1, remainder.hiddenRows.map { windows($0).count }.max() ?? 1)
    }

    var body: some View {
        let alerts = remainder.hiddenRows.flatMap { ModernQuotaRow.popoverAlerts($0, named: true) }
        let slots = Self.slotCount(remainder)
        VStack(alignment: .leading, spacing: 0) {
            if !alerts.isEmpty {
                ModernQuotaPopoverAlerts(items: alerts)
                Rectangle().fill(theme.hairline).frame(height: 1).padding(.vertical, 8)
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                ForEach(remainder.hiddenRows, id: \.provider) { row in
                    let windows = Self.windows(row)
                    GridRow(alignment: .firstTextBaseline) {
                        Text(row.provider.displayName)
                            .font(ModernTheme.text(12, .medium))
                            .foregroundStyle(theme.text)
                            .lineLimit(1)
                            .fixedSize()
                        ForEach(Array(0..<slots), id: \.self) { slot in
                            if slot < windows.count, let percent = windows[slot].percent(in: row.mode) {
                                HStack(alignment: .firstTextBaseline, spacing: 5) {
                                    Text(windows[slot].label)
                                        .font(ModernTheme.mono(11))
                                        .foregroundStyle(theme.secondaryText)
                                    ModernQuotaPopoverPercent(text: ModernQuotaFormat.percent(percent, mode: row.mode))
                                }
                                .fixedSize()
                            } else if slot == 0 {
                                Text(row.comment ?? row.stateTitle ?? "")
                                    .font(ModernTheme.text(11))
                                    .foregroundStyle(theme.secondaryText)
                            } else {
                                Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                            }
                        }
                    }
                }
            }
        }
        .fixedSize()
    }
}
struct ModernDisclosureBox<Content: View>: View {
    var bleed: CGFloat = 8
    var vertical: CGFloat = 8
    var radius: CGFloat = 8
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(.vertical, vertical)
            .padding(.horizontal, bleed)
            .background { ModernInsetWell(radius: radius) }
            .padding(.horizontal, -bleed)
    }
}

/// 嵌进卡片里的盒子：和卡片（上沿一道亮线、底下一道投影，像浮起来）正好反过来——
/// 底色比卡片深、上半深一点；上沿往里压一道内阴影，像被上面的边挡住了光；
/// 下沿一道很淡的亮线，像盒子底边接住了光。
struct ModernInsetWell: View {
    @Environment(\.modernTheme) private var theme
    var radius: CGFloat = 8

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let light = theme == .light
        let stops = light ? [Color(settingsHex: 0xE7E9EB), Color(settingsHex: 0xEBEDEF)]
                          : [Color.black.opacity(0.26), Color.black.opacity(0.15)]
        return shape
            .fill(LinearGradient(colors: stops,
                                 startPoint: .top, endPoint: .bottom)
                .shadow(.inner(color: light ? theme.text.opacity(0.16) : .black.opacity(0.6), radius: 2.5, x: 0, y: 1.5)))
            .overlay {
                // 上沿：一圈深色细边，越往下越淡。
                shape
                    .strokeBorder(light ? theme.text.opacity(0.13) : .black.opacity(0.45), lineWidth: 1)
                    .mask(alignment: .top) {
                        LinearGradient(colors: [.white, .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: radius * 2)
                    }
            }
            .overlay {
                // 下沿：接住光的一道亮线，往上很快淡掉。
                shape
                    .strokeBorder(Color.white.opacity(light ? 0.65 : 0.07), lineWidth: 1)
                    .mask(alignment: .bottom) {
                        LinearGradient(colors: [.clear, .white], startPoint: .top, endPoint: .bottom)
                            .frame(height: radius)
                    }
            }
    }
}
/// How 「› 其余 N 个」 and 「› 详情」 open and close. The cards animate on this
/// spring and `PanelHeightAnimator` moves the panel window on the same one,
/// from the same instant (`ModernPanelState.noteDisclosure`), so the window's
/// bottom edge and the cards move together (#255).
enum ModernPanelMotion {
    static let disclosure = Spring.snappy(duration: 0.2)
}

extension ModernPanelState {
    func animateDisclosure(_ change: () -> Void) {
        noteDisclosure()
        withAnimation(.spring(ModernPanelMotion.disclosure), change)
    }
}

struct ModernDisclosureChevron: View {
    @Environment(\.modernTheme) private var theme
    let expanded: Bool
    static let rowHeight: CGFloat = 20

    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(theme.secondaryText)
            .rotationEffect(.degrees(expanded ? 90 : 0))
            .frame(width: 10)
    }
}
struct ModernDetailsToggleRow: View {
    @Environment(\.modernTheme) private var theme
    @Environment(AppState.self) private var appState

    var body: some View {
        let panel = appState.modernPanel
        let expanded = panel.detailsExpanded
        // 下面三块分布共用一个 Token / 费用。
        let metricSwitch = ModernMetricSwitch(metric: panel.distributionMetric) { panel.distributionMetric = $0 }
        HStack(spacing: 6) {
            Button {
                panel.animateDisclosure { panel.detailsExpanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    ModernDisclosureChevron(expanded: expanded)
                    Text("详情").font(ModernTheme.text(13, .medium))
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(ModernTextButtonStyle(color: theme.secondaryText))
            .accessibilityLabel("详情")
            .accessibilityValue(expanded ? "已展开" : "已收起")
            if expanded {
                metricSwitch
            }
        }
        .frame(height: ModernDisclosureChevron.rowHeight)
    }
}
