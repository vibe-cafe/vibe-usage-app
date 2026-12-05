import SwiftUI
import AppKit

/// Subscription quota section: a product tab strip over a horizontal row of
/// 240pt cards (two per screen), a single card widening to fill the row.
///
/// The strip is the row's index in both directions — clicking a tab scrolls the
/// row to that product, and scrolling the row activates the tab of the card
/// that reached the leading edge. The strip lists the whole catalog (enabled
/// products first in their brand colors, monitoring-off ones after them
/// desaturated, then the settings icon), and the row renders exactly that list
/// in that order, so every tab has somewhere to jump to.
struct RateLimitCardView: View {
    @Environment(AppState.self) private var appState

    /// Fixed card width. Two cards plus the 8pt gap fill the popover's content
    /// box exactly ((520 − 2×16 padding − 8) / 2); the rest scroll sideways.
    static let cardWidth: CGFloat = 240

    private static let cardGap: CGFloat = 8

    /// A lone card spans the whole content box rather than hugging its half.
    /// One 240pt card in a 488pt row reads as a layout error — the user turned
    /// off the other products, so there is nothing it is making room for.
    static let loneCardWidth: CGFloat = cardWidth * 2 + cardGap

    /// The width one card takes in a row of `providerCount` enabled products.
    /// Two fill the content box exactly; past that each keeps its column and the
    /// row scrolls, so widening them would just hide a card off-screen.
    static func width(forProviderCount providerCount: Int) -> CGFloat {
        providerCount == 1 ? loneCardWidth : cardWidth
    }

    /// Scroll coordinate space for the leading-edge check.
    private static let cardSpace = "quota-card-row"

    /// Scroll-target id for a card.
    ///
    /// Namespaced on purpose: the tab strip's `ForEach` already gives every tab
    /// the provider's own identity, so a card carrying `provider` too makes
    /// `scrollTo(provider)` ambiguous. The tab comes first in the view tree and
    /// is not inside the horizontal scroller, so the jump resolved to it — the
    /// tab was already on screen, and the card row never moved.
    static func cardID(_ provider: ProviderRateLimit.Provider) -> String {
        "quota-card-\(provider.rawValue)"
    }

    /// True while a tab click is scrolling the row.
    ///
    /// The leading-edge sync below writes whichever card sits nearest the edge
    /// into `selectedQuotaTab`. During the click's own animation that is an
    /// intermediate card, so it re-rendered the strip mid-flight and the row
    /// looked like it had not travelled to the product that was clicked. The
    /// reverse direction must not fight the click that caused the scroll.
    @State private var isTabScrollInFlight = false

    var body: some View {
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 8) {
                QuotaTabStripView(activeProvider: appState.selectedQuotaTab) { provider in
                    appState.selectQuotaTab(provider)
                    isTabScrollInFlight = true
                    withAnimation(.easeInOut(duration: 0.18)) {
                        proxy.scrollTo(Self.cardID(provider), anchor: .leading)
                    } completion: {
                        isTabScrollInFlight = false
                    }
                }
                cardRow
                    .coordinateSpace(name: Self.cardSpace)
            }
            // Restore the last-viewed product as the leading card.
            .onAppear {
                guard appState.quotaTabOrder.contains(appState.selectedQuotaTab) else { return }
                proxy.scrollTo(Self.cardID(appState.selectedQuotaTab), anchor: .leading)
            }
            .onPreferenceChange(QuotaCardOffsetPreferenceKey.self) { offsets in
                guard !isTabScrollInFlight else { return }
                guard let leading = offsets.min(by: { abs($0.value) < abs($1.value) })?.key else {
                    return
                }
                Task { @MainActor in appState.selectQuotaTab(leading) }
            }
        }
    }

    /// One card per *enabled* product, in strip order, two per screen inside a
    /// horizontal scroller. Products whose monitoring is off have no card at all
    /// — their tab is grey and leads to Settings — so a user who turned
    /// everything off is left with the icon row alone instead of a row of
    /// "not enabled" placeholders. Grid, not HStack: one row's cards share the
    /// tallest card's height, so a provider showing fewer meters or an error
    /// message still aligns with its neighbours instead of ending short.
    ///
    /// No scroller under the row: the product tabs above are its index (a
    /// click scrolls to that card) and a sideways swipe still scrolls it. The
    /// row always asked for one above two cards, but until the classic
    /// window became dark (#248, opened in #253: `AppearancePreference`
    /// `.classicPanel`) it inherited a light system appearance, whose dark
    /// knob was all but invisible on this dark panel; on the dark window
    /// AppKit draws a light knob and track, which stood out (#255).
    @ViewBuilder
    private var cardRow: some View {
        let providers = appState.quotaCardProviders
        if !providers.isEmpty {
            let cardWidth = Self.width(forProviderCount: providers.count)
            ScrollView(.horizontal, showsIndicators: false) {
                Grid(alignment: .topLeading, horizontalSpacing: Self.cardGap, verticalSpacing: 0) {
                    GridRow {
                        ForEach(providers, id: \.self) { provider in
                            ProviderCard(snapshot: snapshot(for: provider))
                                .frame(width: cardWidth, alignment: .topLeading)
                                // Explicit, namespaced scroll target: `scrollTo`
                                // resolves by view id, and a bare `provider` here
                                // collides with the identically-identified tab.
                                .id(Self.cardID(provider))
                                .background(
                                    GeometryReader { geometry in
                                        Color.clear.preference(
                                            key: QuotaCardOffsetPreferenceKey.self,
                                            value: [provider: geometry
                                                .frame(in: .named(Self.cardSpace)).minX]
                                        )
                                    }
                                )
                        }
                    }
                }
            }
        }
    }

    private func snapshot(for provider: ProviderRateLimit.Provider) -> ProviderRateLimit {
        appState.rateLimits.first(where: { $0.provider == provider })
            ?? ProviderRateLimit(provider: provider, status: .noData)
    }

    static func authorizationText(for snapshot: ProviderRateLimit, zCodeRegion: ZCodeQuotaRegion = .bigModel) -> String {
        QuotaStatusText.authorizationText(for: snapshot, zCodeRegion: zCodeRegion)
    }

    static func emptyStateText(for snapshot: ProviderRateLimit, isDetected: Bool) -> String {
        QuotaStatusText.emptyStateText(for: snapshot, isDetected: isDetected)
    }

    static func retryableErrorText(for snapshot: ProviderRateLimit) -> (title: String, detail: String) {
        QuotaStatusText.retryableErrorText(for: snapshot)
    }

    static func staleDataNote(for snapshot: ProviderRateLimit) -> String? {
        QuotaStatusText.sourceNote(for: snapshot)
    }

    nonisolated static func liveFailureText(_ failure: ProviderRateLimit.LiveFailure, provider: ProviderRateLimit.Provider) -> String {
        QuotaStatusText.liveFailureText(failure, provider: provider)
    }
}

// MARK: - Per-provider card

struct ProviderCard: View {
    @Environment(AppState.self) private var appState
    @EnvironmentObject private var updaterViewModel: UpdaterViewModel
    let snapshot: ProviderRateLimit

    /// Which window-label is currently hovered (`"5h"` / `"7d"`). The card owns
    /// only the *state* — the tooltip itself is drawn by the popover's topmost
    /// layer (`QuotaTooltipPreferenceKey`), because the card sits inside the
    /// dashboard's vertical `ScrollView`, which clips whatever leaves the
    /// card's bounds.
    @State private var hoveredLabel: String? = nil

    /// Folded meter rows stay reachable: the footer line expands the card in
    /// place instead of leaving a provider's extra windows (OpenCode Go's
    /// monthly window, Claude Max model windows) permanently unreadable.
    @State private var isMetersExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            content
            if snapshot.status == .ok, foldedMeterCount > 0 {
                meterDisclosure
            }
            if let note = RateLimitCardView.staleDataNote(for: snapshot) {
                Text(note)
                    .font(.system(size: 9.5))
                    .foregroundStyle(Color(white: 0.45))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .modifier(OpensSettingsRow(enabled: leadsToCursorSignIn, open: openCursorSignIn))
        // Compose the rounded fill and the border stroke into a single
        // BACKGROUND layer. If the stroke were a separate `.overlay` it
        // would paint after (i.e. on top of) the card's content — the
        // bottom-edge stroke would then cut through the last row.
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(Color(white: 0.09))
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(Color(white: 0.16), lineWidth: 1)
                )
        )
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 6) {
            ProviderIcon(provider: snapshot.provider, size: 14)
            Text(snapshot.provider.displayName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
            if let credits = snapshot.resetCreditsCount, credits > 0 {
                Text("重置券 ×\(credits)")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(Color(red: 0.95, green: 0.72, blue: 0.25))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color(red: 0.95, green: 0.72, blue: 0.25).opacity(0.12))
                    .clipShape(Capsule())
                    .lineLimit(1)
            }
            Spacer()
            if isRefreshing {
                ProgressView()
                    .controlSize(.mini)
            }
            if let label = snapshot.planLabel {
                Text(label)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color(white: 0.55))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(label)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color(white: 0.16))
                    .clipShape(Capsule())
            }
        }
    }

    // MARK: Content (varies by status)

    @ViewBuilder
    private var content: some View {
        switch snapshot.status {
        case .ok:           quotaRows
        case .disabled:
            // No enabled product reaches this state any more: a product whose
            // monitoring is off has no card, and the grey tab leads to Settings.
            // Kept as a graceful landing for a snapshot written by an older build.
            messageContent(text: "订阅配额未启用", action: "重试")
        case .unauthorized:
            messageContent(text: RateLimitCardView.authorizationText(for: snapshot, zCodeRegion: appState.zCodeQuotaRegion),
                           action: "重试")
        case .retryableError:
            let text = RateLimitCardView.retryableErrorText(for: snapshot)
            messageContent(text: text.title, detail: text.detail, action: "重试")
        case .error(let m): messageContent(text: m, action: "重试")
        case .noData:
            if isRefreshing {
                messageText("正在读取订阅配额…")
            } else if leadsToCursorSignIn {
                HStack(spacing: 4) {
                    messageText(RateLimitCardView.emptyStateText(for: snapshot, isDetected: isProductDetected))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Color(white: 0.45))
                }
            } else {
                messageText(RateLimitCardView.emptyStateText(for: snapshot, isDetected: isProductDetected))
            }
        }
    }

    /// 「需要登录 Cursor」 / 「Cursor 登录已失效」: the whole card opens the
    /// Cursor row in Settings, where the sign-in is (`CursorLoginBlock`).
    private var leadsToCursorSignIn: Bool {
        snapshot.provider == .cursor && snapshot.status == .noData && !isRefreshing
            && snapshot.liveFailure?.isCursorSignIn == true
    }

    private func openCursorSignIn() {
        SettingsWindowController.shared.show(
            appState: appState,
            updaterViewModel: updaterViewModel,
            destination: .quotas(focus: .cursor)
        )
    }

    /// Local discovery result only — never a credential or network read. It
    /// separates "installed but nothing to show yet" from "not on this Mac".
    private var isProductDetected: Bool {
        appState.quotaProducts.first(where: { $0.provider == snapshot.provider })?.isDetected == true
    }

    /// Quiet single-line status text for the non-meter card states.
    private func messageText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(Color(white: 0.5))
            .fixedSize(horizontal: false, vertical: true)
    }

    /// One slot in the rows VStack: either a live `QuotaRow` or a placeholder
    /// for a window the plan covers but has no current data for. The case
    /// matters for the tooltip overlay — only `.live` rows have a hover key.
    enum RowItem {
        case live(label: String, window: RateLimitWindow, breakdown: [RateLimitMeter.Part] = [])
        case placeholder(label: String, message: String)

        var hoverLabel: String {
            switch self {
            case let .live(label, _, _): return label
            case let .placeholder(label, _): return label
            }
        }

        var liveWindow: RateLimitWindow? {
            if case let .live(_, window, _) = self { return window }
            return nil
        }

        var breakdown: [RateLimitMeter.Part] {
            if case let .live(_, _, breakdown) = self { return breakdown }
            return []
        }
    }

    /// All available meters in provider-defined priority order. Native readers
    /// still populate their typed fields, while future CLI adapters can supply
    /// arbitrary meters through `snapshot.meters`.
    var allRows: [RowItem] {
        if !snapshot.meters.isEmpty {
            return QuotaMeterLayout.canonicalMeters(snapshot.meters).map {
                .live(label: $0.label, window: $0.window, breakdown: $0.breakdown)
            }
        }

        var out: [RowItem] = []
        if let w = snapshot.fiveHour {
            out.append(.live(label: "5h", window: w))
        } else if expectsFiveHourWindow {
            // The live endpoint asserting the limit is off, or a Pro plan
            // (OpenAI keeps 5h off for Pro since 2026-07-12), reads as 不限额;
            // otherwise a JSONL snapshot only means no recent event carried it.
            let unlimited = snapshot.fiveHourNotEnforced || isProPlan
            out.append(.placeholder(
                label: "5h",
                message: unlimited ? "不限额" : "近 5 小时无活动"
            ))
        }
        if let w = snapshot.sevenDay { out.append(.live(label: "7d", window: w)) }
        if let w = snapshot.sevenDayOpus { out.append(.live(label: "Opus", window: w)) }
        if let w = snapshot.sevenDaySonnet { out.append(.live(label: "Sonnet", window: w)) }
        if let extra = snapshot.extraUsage, extra.isEnabled, extra.limit > 0 {
            out.append(.live(
                label: "额外",
                window: RateLimitWindow(utilization: extra.spend / extra.limit * 100)
            ))
        }
        return out
    }

    /// Cards stay compact by default even when a provider exposes model-specific
    /// or pay-as-you-go meters: the first `compactMeterLimit` windows are shown
    /// and any remainder folds behind a clickable footer line. Three covers the
    /// common shapes (Codex 5h/7d, OpenCode Go 5h/Weekly/Monthly); Claude Max's
    /// per-model windows still fold, but are one click away instead of hidden.
    static let compactMeterLimit = 3
    private var visibleRows: [RowItem] {
        isMetersExpanded ? allRows : Array(allRows.prefix(Self.compactMeterLimit))
    }
    private var foldedMeterCount: Int { max(0, allRows.count - Self.compactMeterLimit) }

    /// True only for paid Codex plans (Plus / Pro / Business), where Codex
    /// emits both `primary` and `secondary` windows in every `token_count`
    /// payload. Free-tier and Claude payloads don't carry a 5h window, so
    /// reserving the slot would just confuse users on those plans.
    private var isProPlan: Bool {
        let plan = snapshot.planLabel?.lowercased()
        return plan == "pro" || plan == "prolite"
    }

    private var expectsFiveHourWindow: Bool {
        guard snapshot.provider == .codex,
              let plan = snapshot.planLabel?.lowercased() else { return false }
        return plan == "plus" || plan == "pro" || plan == "prolite" || plan == "business"
            || plan == "business prolite"
    }

    @ViewBuilder
    private var quotaRows: some View {
        let rows = visibleRows
        VStack(alignment: .leading, spacing: rowSpacing) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                rowView(row)
                    .frame(height: rowHeight)
                    // Hand the hovered row's values *and* its own rect up to
                    // the popover's topmost layer, which is the only place the
                    // tooltip can be drawn whole: everything from here to the
                    // panel edge is inside a clipping scroller. Only the
                    // hovered row publishes, so the payload is never ambiguous.
                    .anchorPreference(
                        key: QuotaTooltipPreferenceKey.self,
                        value: .bounds
                    ) { anchor in
                        guard row.hoverLabel == hoveredLabel,
                              let win = row.liveWindow
                        else { return nil }
                        return QuotaTooltipPayload(
                            key: "\(snapshot.provider.rawValue)-\(row.hoverLabel)",
                            title: tooltipTitle(for: row.hoverLabel),
                            mode: appState.interfaceStyle.quotaDisplayMode,
                            utilization: win.utilization,
                            tokenColor: ProgressBar.color(for: win.utilization),
                            elapsedPercentText: win.elapsedPercentText,
                            remainingText: win.remainingText,
                            breakdown: row.breakdown,
                            anchor: anchor
                        )
                    }
            }
            if rows.isEmpty {
                Text("暂无订阅配额数据")
                    .font(.system(size: 11))
                    .foregroundStyle(Color(white: 0.45))
            }
        }
        .animation(.easeOut(duration: 0.12), value: hoveredLabel)
    }

    @ViewBuilder
    private func rowView(_ row: RowItem) -> some View {
        switch row {
        case let .live(label, window, _):
            QuotaRow(label: label, window: window, mode: appState.interfaceStyle.quotaDisplayMode) { hovering in
                hoveredLabel = hovering ? label : (hoveredLabel == label ? nil : hoveredLabel)
            }
        case let .placeholder(label, message):
            EmptyQuotaRow(label: label, message: message)
        }
    }

    // Fixed row metrics so the tooltip can be positioned deterministically.
    private var rowHeight: CGFloat { 16 }
    private var rowSpacing: CGFloat { 6 }

    private func tooltipTitle(for label: String) -> String {
        switch label {
        case "5h": return "5 小时窗口"
        case "7d": return "7 天窗口"
        // The canonical monthly label carries no day count on purpose (the
        // window is a calendar/subscription month, 28–31 days), so the title
        // spells it out instead of echoing the raw token.
        case "Month": return "月度窗口"
        default:   return label
        }
    }

    // MARK: Freshness / footer

    private var isRefreshing: Bool {
        appState.isRateLimitRefreshing(snapshot.provider)
    }

    /// Expands/collapses the meters that did not fit in the compact card.
    /// Without this the third window (OpenCode Go's monthly) had no way to be
    /// seen at all — the footer only stated a count.
    private var meterDisclosure: some View {
        Button {
            withAnimation(.easeOut(duration: 0.12)) { isMetersExpanded.toggle() }
        } label: {
            HStack(spacing: 3) {
                Text(isMetersExpanded ? "收起" : "另有 \(foldedMeterCount) 项")
                Image(systemName: isMetersExpanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .font(.system(size: 9.5))
            .foregroundStyle(Color(white: 0.55))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isMetersExpanded ? "收起多余的配额窗口" : "展开全部 \(allRows.count) 个配额窗口")
    }

    // MARK: Error states

    private func messageContent(
        text: String,
        detail: String? = nil,
        action: String,
        perform: (() async -> Void)? = nil
    ) -> some View {
        HStack(spacing: 8) {
            // Two lines, not one: a fixed failure reason beside the retry
            // button would otherwise be cut off mid-word.
            VStack(alignment: .leading, spacing: 2) {
                Text(text)
                    .font(.system(size: 11))
                    .foregroundStyle(Color(white: 0.5))
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail {
                    Text(detail)
                        .font(.system(size: 9.5))
                        .foregroundStyle(Color(white: 0.38))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            Button {
                Task { await (perform ?? retryProvider)() }
            } label: {
                Text(action)
                    .font(.system(size: 11))
                    .foregroundStyle(Color(white: 0.78))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(Color(white: 0.16))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    /// A card-level retry must touch only the failed provider. In particular,
    /// retrying Codex should not spawn a Claude subprocess, and retrying Claude
    /// should not issue an unrelated Codex network request.
    private func retryProvider() async {
        await appState.refreshRateLimit(for: snapshot.provider)
    }

}

/// Makes a whole card a link to Settings, with the pointing hand over it.
/// Off, it adds nothing, so the card's own buttons and hovers are untouched.
private struct OpensSettingsRow: ViewModifier {
    let enabled: Bool
    let open: () -> Void

    func body(content: Content) -> some View {
        if enabled {
            content
                .contentShape(Rectangle())
                .onTapGesture(perform: open)
                .onHover { inside in (inside ? NSCursor.pointingHand : NSCursor.arrow).set() }
                .accessibilityAddTraits(.isButton)
        } else {
            content
        }
    }
}

// MARK: - Quota row

/// Pure presentation: bars + label + percent. No tooltip / hover state
/// owned here — the parent ProviderCard observes hover through `onHover`
/// and renders the tooltip at its own layer.
private struct QuotaRow: View {
    let label: String
    let window: RateLimitWindow
    let mode: QuotaDisplayMode
    let onHover: (Bool) -> Void

    private var quotaBar: some View {
        ProgressBar(value: mode.percent(used: window.utilization), fill: ProgressBar.color(for: window.utilization))
            .frame(height: 6)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            Text(label)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(Color(white: 0.6))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: 42, alignment: .leading)
                .help(label)

            if let elapsed = window.elapsedPercent {
                // Keep the quota and time bars on the same used or remaining scale.
                VStack(alignment: .leading, spacing: 2) {
                    quotaBar
                    ProgressBar(
                        value: mode.percent(used: elapsed),
                        fill: Color(white: 0.42),
                        background: Color(white: 0.14)
                    )
                    .frame(height: 3)
                }
                .contentShape(Rectangle())
                .onHover { hovering in onHover(hovering) }

                Text(mode.classicPercentText(used: window.utilization))
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(ProgressBar.color(for: window.utilization))
                    .frame(width: 36, alignment: .trailing)
            } else {
                // Claude: no window length to derive a time bar. The reset
                // countdown isn't shown inline (it churns every minute and read
                // as clutter, esp. right after a reset) — it lives in the hover
                // tooltip's "重置 · 剩余 X" row instead.
                quotaBar
                    .contentShape(Rectangle())
                    .onHover { hovering in onHover(hovering) }

                Text(mode.classicPercentText(used: window.utilization))
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(ProgressBar.color(for: window.utilization))
                    .frame(width: 36, alignment: .trailing)
            }
        }
    }
}

// MARK: - Empty quota row

/// Placeholder for a window the plan covers but currently has no data for —
/// e.g. paid-Codex 5h after the user has been idle for >5h. Keeps the label
/// column aligned with `QuotaRow` so the 7d row doesn't visually shift into
/// the 5h slot. No progress bar, no hover state.
private struct EmptyQuotaRow: View {
    let label: String
    let message: String

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            Text(label)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(Color(white: 0.4))
                .lineLimit(1)
                .frame(width: 42, alignment: .leading)

            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(Color(white: 0.45))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Tooltip layer

/// Everything the quota tooltip needs in order to draw itself, carried from the
/// hovered row up to the panel root: the formatted values plus an anchor for the
/// row's rect.
///
/// The tooltip is taller than the card and straddles the card's bottom edge, so
/// nothing between the row and the panel edge can draw it whole — the
/// dashboard's vertical `ScrollView` clips its
/// content, and every section below the quota row paints after it. Routing the
/// payload up as a preference lets `PopoverView`'s root overlay (above every
/// card, and sibling in the panel) draw it instead.
struct QuotaTooltipPayload {
    /// Hovered-row identity, so a move between rows animates instead of
    /// snapping.
    let key: String
    let title: String
    let mode: QuotaDisplayMode
    let utilization: Double
    let tokenColor: Color
    let elapsedPercentText: String?
    let remainingText: String?
    var breakdown: [RateLimitMeter.Part] = []
    /// The hovered row's rect, resolved by the layer that draws the tooltip.
    let anchor: Anchor<CGRect>
}

/// Each card publishes its leading edge in the row's coordinate space; the one
/// closest to zero is the card the row is showing, which is what activates the
/// matching tab. A dictionary (not a single value) because every card is alive
/// at once — a single-value key would report whichever card laid out last.
struct QuotaCardOffsetPreferenceKey: PreferenceKey {
    static var defaultValue: [ProviderRateLimit.Provider: CGFloat] { [:] }

    static func reduce(
        value: inout [ProviderRateLimit.Provider: CGFloat],
        nextValue: () -> [ProviderRateLimit.Provider: CGFloat]
    ) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

/// Carries the hovered row's payload to the panel root. Only the hovered row
/// publishes one, so `reduce` keeps the single payload that matters.
struct QuotaTooltipPreferenceKey: PreferenceKey {
    static var defaultValue: QuotaTooltipPayload? { nil }

    static func reduce(
        value: inout QuotaTooltipPayload?,
        nextValue: () -> QuotaTooltipPayload?
    ) {
        value = value ?? nextValue()
    }
}

/// Where a tooltip of a known size goes, relative to the row that opened it.
/// Plain arithmetic (like `MenuBarPanelGeometry`) so the panel-edge rules are
/// testable without rendering: hang below the row while the tooltip fits
/// there, flip above it when it does not, and never let either axis leave the
/// panel.
enum QuotaTooltipPlacement {
    /// Distance between the hovered row and the tooltip.
    static let gap: CGFloat = 6
    /// Smallest distance the tooltip keeps from the panel's edges.
    static let edgeInset: CGFloat = 8

    static func origin(
        rowRect: CGRect,
        tooltipSize: CGSize,
        containerSize: CGSize
    ) -> CGPoint {
        let maxX = max(edgeInset, containerSize.width - tooltipSize.width - edgeInset)
        let x = min(max(rowRect.minX, edgeInset), maxX)

        let below = rowRect.maxY + gap
        let above = rowRect.minY - gap - tooltipSize.height
        let fitsBelow = below + tooltipSize.height + edgeInset <= containerSize.height
        let maxY = max(edgeInset, containerSize.height - tooltipSize.height - edgeInset)
        let y = min(max(fitsBelow ? below : above, edgeInset), maxY)

        return CGPoint(x: x, y: y)
    }
}

/// Places the tooltip at `QuotaTooltipPlacement.origin`. A `Layout` measures the
/// real tooltip size before placing it, so the flip rule needs no guessed height
/// and no second layout pass.
private struct QuotaTooltipLayout: Layout {
    let rowRect: CGRect
    let containerSize: CGSize

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Void
    ) -> CGSize {
        // The layout *is* the panel-wide layer; the tooltip is placed inside it.
        containerSize
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Void
    ) {
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            let origin = QuotaTooltipPlacement.origin(
                rowRect: rowRect,
                tooltipSize: size,
                containerSize: bounds.size
            )
            subview.place(
                at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                anchor: .topLeading,
                proposal: ProposedViewSize(size)
            )
        }
    }
}

/// The tooltip, drawn by the panel root for whichever row is hovered. Content is
/// exactly the rows it always had; only the layer it renders in changed.
struct QuotaTooltipOverlay: View {
    let payload: QuotaTooltipPayload
    let rowRect: CGRect
    let containerSize: CGSize

    var body: some View {
        QuotaTooltipLayout(rowRect: rowRect, containerSize: containerSize) {
            TooltipView(
                title: payload.title,
                mode: payload.mode,
                utilization: payload.utilization,
                tokenColor: payload.tokenColor,
                elapsedPercentText: payload.elapsedPercentText,
                remainingText: payload.remainingText,
                breakdown: payload.breakdown
            )
            .fixedSize()
        }
        // Decorative only: the pointer must keep driving the row's hover and the
        // scrollers underneath.
        .allowsHitTesting(false)
    }
}

// MARK: - Tooltip panel

private struct TooltipView: View {
    let title: String
    let mode: QuotaDisplayMode
    let utilization: Double
    let tokenColor: Color
    let elapsedPercentText: String?
    let remainingText: String?
    let breakdown: [RateLimitMeter.Part]

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)

            row(
                dotColor: tokenColor,
                label: "Token 用量",
                value: "\(mode == .used ? "已使用" : "剩余") \(mode.classicPercentText(used: utilization))",
                valueColor: tokenColor,
                valueWeight: .medium
            )

            // Codex has both elapsed-% and remaining; Claude only has the
            // reset countdown (no window length). Show whatever we actually
            // have rather than collapsing the latter to "未知".
            if let elapsed = elapsedPercentText, let remaining = remainingText {
                row(
                    dotColor: Color(white: 0.55),
                    label: "时间",
                    value: "已过去 \(elapsed) · 剩余 \(remaining)",
                    valueColor: Color(white: 0.82),
                    valueWeight: .regular
                )
            } else if let remaining = remainingText {
                row(
                    dotColor: Color(white: 0.55),
                    label: "重置",
                    value: "剩余 \(remaining)",
                    valueColor: Color(white: 0.82),
                    valueWeight: .regular
                )
            } else {
                row(
                    dotColor: Color(white: 0.55),
                    label: "时间",
                    value: "未知",
                    valueColor: Color(white: 0.5),
                    valueWeight: .regular
                )
            }

            ForEach(Array(breakdown.enumerated()), id: \.offset) { _, part in
                row(
                    dotColor: Color(white: 0.3),
                    label: part.label,
                    value: mode.classicBreakdownPercentText(used: part.utilization),
                    valueColor: Color(white: 0.82),
                    valueWeight: .regular
                )
            }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.black)
        // Same background-shape trick: rounded chrome without clipping.
        // (The tooltip itself doesn't host descendants that need to escape,
        // but staying consistent keeps the rendering simple.)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color(white: 0.22), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.5), radius: 5, y: 2)
    }

    private func row(dotColor: Color, label: String, value: String, valueColor: Color, valueWeight: Font.Weight) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Text(label)
                .foregroundStyle(Color(white: 0.55))
            Text(value)
                .foregroundStyle(valueColor)
                .fontWeight(valueWeight)
        }
    }
}

// MARK: - Progress bar

private struct ProgressBar: View {
    let value: Double
    var fill: Color? = nil
    var background: Color = Color(white: 0.18)

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(background)
                Capsule()
                    .fill(fill ?? Self.color(for: value))
                    .frame(width: geo.size.width * CGFloat(min(max(value, 0), 100) / 100))
            }
        }
    }

    static func color(for utilization: Double) -> Color {
        QuotaUtilizationPalette.color(for: utilization)
    }
}

/// The quota surfaces' shared palette: progress bars pick a color by
/// utilization, and the tab strip's warning dot uses the same amber so "this
/// product has a problem" reads like "this window is nearly full".
enum QuotaUtilizationPalette {
    static let normal = Color(white: 0.85)
    static let warning = Color(red: 0.96, green: 0.62, blue: 0.04)
    static let critical = Color(red: 0.94, green: 0.27, blue: 0.27)

    static func color(for utilization: Double) -> Color {
        switch utilization {
        case ..<70:    return normal
        case 70..<90:  return warning
        default:       return critical
        }
    }
}

// MARK: - Provider icon

/// The panel's provider mark (tab strip, card headers): the same monochrome
/// Lobe Icons shape Settings draws (`ProviderGlyph`), at Settings' proportion
/// — an 18 pt mark in a 22 pt slot — inside a `size` × `size` square, in the
/// "on" text color. Grey, selected and warning states stay with the caller,
/// exactly as they were for the former colored app icons.
struct ProviderIcon: View {
    let provider: ProviderRateLimit.Provider
    let size: CGFloat

    var body: some View {
        ProviderGlyph(provider: provider, size: size * 18 / 22)
            .foregroundStyle(SettingsTheme.classic.text)
            .frame(width: size, height: size)
    }
}

// MARK: - Window display helpers

/// Shared formatting so both the row UI and the tooltip read from the same
/// source of truth without duplicating arithmetic.
extension QuotaDisplayMode {
    func classicPercentText(used: Double) -> String {
        let value = percent(used: used)
        // Never round a quota that is not used up to 「100%」 used or 「0%」 left.
        if value <= 0 { return "0%" }
        if value < 0.05 { return self == .remaining ? "<0.1%" : "0%" }
        if value < 1 { return String(format: "%.1f%%", value) }
        if self == .used, value >= 99.5, value < 100 { return ">99%" }
        return "\(Int(value.rounded()))%"
    }

    /// Breakdown parts split the used amount, so they always show it, in the
    /// classic precision.
    func classicBreakdownPercentText(used: Double) -> String {
        let percent = QuotaDisplayMode.used.classicPercentText(used: used)
        return self == .used ? percent : "已使用 \(percent)"
    }
}

private extension RateLimitWindow {
    /// Fraction of the rolling window that has elapsed, derived from how
    /// much remains until reset. nil if either component is missing.
    var elapsedPercent: Double? {
        guard let resetsAt, let duration = windowDuration, duration > 0 else { return nil }
        let remaining = max(0, resetsAt.timeIntervalSinceNow)
        let elapsed = max(0, duration - remaining)
        return min(100, elapsed / duration * 100)
    }

    var elapsedPercentText: String? {
        guard let p = elapsedPercent else { return nil }
        if p < 0.05 { return "0%" }
        if p < 1 { return String(format: "%.1f%%", p) }
        return "\(Int(p.rounded()))%"
    }

    var remainingText: String? {
        guard let resetsAt else { return nil }
        return Formatters.formatTimeUntil(resetsAt)
    }
}
