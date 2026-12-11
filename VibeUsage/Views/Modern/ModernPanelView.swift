import SwiftUI

/// The height of the new panel. The header (title row) and
/// the footer always show; the cards between them take their natural height
/// and scroll once the panel would be taller than the screen allows.
enum ModernPanelHeight {
    /// Height of the scrolling middle.
    static func middle(content: CGFloat, chrome: CGFloat, maxHeight: CGFloat) -> CGFloat {
        max(0, min(content, maxHeight - chrome))
    }

    /// Height the whole panel asks for.
    static func panel(content: CGFloat, chrome: CGFloat, maxHeight: CGFloat) -> CGFloat {
        chrome + middle(content: content, chrome: chrome, maxHeight: maxHeight)
    }
}

/// Shared by `MenuBarController` and the panel: how tall the panel may be on
/// the screen it opens on. The controller updates it on every open.
@Observable
@MainActor
final class ModernPanelLayout {
    var maxHeight: CGFloat = .infinity
}

/// Shows the current base style or skin. During an open switch, the replacement
/// loads in a hidden layer behind the displayed panel until the swap.
struct PanelRootView: View {
    @Environment(AppState.self) private var appState
    let layout: ModernPanelLayout
    /// Nil while web skins are switched off (`SkinFeature`).
    @Environment(\.skinPanel) private var skin
    /// The new panel's preferred height.
    var onModernHeightChange: (CGFloat) -> Void = { _ in }
    /// The classic panel's signed-out height, nil while its dashboard shows
    /// (`PopoverView.onSignedOutHeightChange`).
    var onClassicHeightChange: (CGFloat?) -> Void = { _ in }

    var body: some View {
        // With skins enabled, the window supplies the viewport even before selection.
        // AppKit can still be using the base panel's constraints at the instant of a swap.
        let minimum: CGFloat? = skin == nil ? nil : 0
        let maximum: CGFloat? = skin == nil ? nil : .infinity
        ZStack {
            if let skin, skin.phase != .base || skin.stagedSize != nil {
                SkinPanelView(skin: skin, maxHeight: layout.maxHeight)
                    .allowsHitTesting(skin.phase != .base)
                    .accessibilityHidden(skin.phase == .base)
            }
            if (skin?.phase ?? .base) == .base {
                switch appState.interfaceStyle.current {
                case .classic:
                    PopoverView(onSignedOutHeightChange: onClassicHeightChange)
                        .environment(\.classicPalette, appState.appearance.windowOverride(for: .classicPanel) == .light ? .light : .dark)
                case .modern:
                    ModernPanelView(maxHeight: layout.maxHeight, followsWindow: true,
                                    onPreferredHeightChange: onModernHeightChange)
                        .environment(\.modernTheme, appState.appearance.windowOverride(for: .modernPanel) == .light ? .light : .dark)
                }
            }
        }
        .frame(minWidth: minimum, maxWidth: maximum, minHeight: minimum, maxHeight: maximum)
    }
}

struct ModernPanelView: View {
    @Environment(\.modernTheme) private var theme
    @Environment(AppState.self) private var appState
    @EnvironmentObject private var updaterViewModel: UpdaterViewModel
    @Environment(\.skinPanel) private var skinPanel
    @Environment(\.modernQuotaPreview) private var quotaPreview
    var maxHeight: CGFloat = .infinity
    /// In the menu-bar window the scrolling middle takes whatever height the
    /// window leaves between header and footer, so the footer stays on the
    /// window's bottom edge while `PanelHeightAnimator` moves it (#255). At
    /// rest the window is exactly the reported height, so this draws the same
    /// as the fixed middle that off-screen renders and thumbnails keep.
    var followsWindow = false
    var onPreferredHeightChange: (CGFloat) -> Void = { _ in }

    @State private var headerHeight: CGFloat?
    @State private var footerHeight: CGFloat?
    @State private var contentHeight: CGFloat?

    private var enabled: [ProviderRateLimit.Provider] { appState.quotaCardProviders }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                ModernHeaderBar(hasUpdate: updaterViewModel.availableUpdate != nil) {
                    updaterViewModel.checkForUpdates()
                } openSettings: {
                    SettingsWindowController.shared.show(appState: appState, updaterViewModel: updaterViewModel)
                }
                Color.clear.frame(height: 4)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }

            ScrollView(.vertical) {
                cards
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            }
            // A scroller would take width from the 520 pt stack (with the
            // system's 「始终显示滚动条」 it does) and shift the cards left;
            // the cards stay put whether or not the middle scrolls.
            .scrollIndicators(.never)
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: followsWindow ? nil : middleHeight)
            .frame(maxHeight: followsWindow ? .infinity : nil)

            ModernFooterBar()
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { footerHeight = $0 }
        }
        .coordinateSpace(.named(UsageFilterMenuState.space))
        // 近期消耗's filter menu, drawn over the whole panel.
        .overlay { UsageFilterMenuOverlay() }
        .environment(appState.modernPanel.filterMenu)
        .frame(width: ModernTheme.panelWidth)
        // The window, sized by `MenuBarController` from `preferredHeight`,
        // decides the height; the content stays pinned to the top and never
        // imposes a minimum the window would have to satisfy.
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
        .background(theme.panel)
        .environment(\.colorScheme, theme.colorScheme)
        .onChange(of: preferredHeight, initial: true) { _, height in
            if let height { onPreferredHeightChange(height) }
        }
    }

    private var chromeHeight: CGFloat { (headerHeight ?? 0) + (footerHeight ?? 0) }

    private var middleHeight: CGFloat {
        ModernPanelHeight.middle(content: contentHeight ?? 0, chrome: chromeHeight, maxHeight: maxHeight)
    }

    /// Nil until every part has been measured once.
    private var preferredHeight: CGFloat? {
        guard headerHeight != nil, footerHeight != nil, let contentHeight else { return nil }
        return ModernPanelHeight.panel(content: contentHeight, chrome: chromeHeight, maxHeight: maxHeight).rounded(.up)
    }

    private var filterChip: AnyView? {
        guard appState.isConfigured, enabled.count > 1,
              let provider = appState.modernPanel.selectedSubscription, enabled.contains(provider) else { return nil }
        return AnyView(ModernFilterChip(provider: provider) { appState.modernPanel.selectedSubscription = nil })
    }

    private var cards: some View {
        VStack(spacing: ModernTheme.cardSpacing) {
            // The selected skin failed (#195): first, above everything.
            if let skinPanel, skinPanel.showsFailureNotice {
                SkinFailureNotice(style: .modern) { skinPanel.retry() }
            }
            if appState.interfaceStyle.showsSwitchBackReminder {
                ModernSwitchBackBanner {
                    appState.interfaceStyle.dismissSwitchBackReminder()
                    SettingsWindowController.shared.show(
                        appState: appState, updaterViewModel: updaterViewModel, destination: .page(.appearance)
                    )
                } dismiss: {
                    appState.interfaceStyle.dismissSwitchBackReminder()
                }
            }

            if appState.showQuotaSection {
                ModernCard(title: "订阅配额") {
                    if let scope = appState.modernPanel.quotaRefreshScope(enabled: enabled) {
                        ModernRefreshQuotasButton(scope: scope)
                    }
                } content: {
                    ModernQuotaCardBody()
                }
                .zIndex(1)
            }
            usageCard
        }
        .padding(.horizontal, ModernTheme.cardInset)
        .frame(width: ModernTheme.panelWidth)
    }

    private var usageCard: some View {
        ModernCard(title: "近期消耗", titleAccessory: filterChip) {
            if appState.isConfigured { RecentUsageControls() }
        } content: {
            if appState.isConfigured {
                VStack(spacing: 0) {
                    ModernRecentUsageBody()
                    Color.clear.frame(height: 14.5)
                    ModernDetailsToggleRow()
                    if appState.modernPanel.detailsExpanded {
                        ModernDisclosureBox(vertical: 10) {
                            VStack(spacing: 10) {
                                ModernDetailsWorkTimeRow()
                                Rectangle().fill(theme.hairline).frame(height: 1)
                                ModernDetailsSection(openRemainder: quotaPreview.detailsOpenRemainder)
                            }
                        }
                        .padding(.top, 6)
                    }
                }
            } else {
                ModernSignInBody()
            }
        }
    }
}

struct ModernCard<Accessory: View, Content: View>: View {
    @Environment(\.modernTheme) private var theme
    let title: String
    /// 标题后面紧跟的一小块（近期消耗只算某一家时的「Codex ×」）。
    var titleAccessory: AnyView? = nil
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                Text(title)
                    .font(ModernTheme.text(13, .semibold))
                    .foregroundStyle(theme.secondaryText)
                if let titleAccessory { titleAccessory }
                Spacer(minLength: 0)
                accessory
            }
            .frame(height: 20)
            content
        }
        .padding(ModernTheme.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ModernCardBackground())
    }
}

struct ModernRefreshQuotasButton: View {
    @Environment(\.modernTheme) private var theme
    @Environment(AppState.self) private var appState
    let scope: QuotaRefreshScope

    var body: some View {
        let isRefreshing = appState.isRefreshingQuotas(scope)
        Button {
            Task { await appState.refreshQuotas(scope) }
        } label: {
            Group {
                if isRefreshing {
                    ModernSpinner(size: 13)
                } else {
                    Image(systemName: "arrow.2.circlepath")
                        .font(.system(size: 10.5, weight: .medium))
                }
            }
            .frame(width: 14, height: 14)
            .modernHitArea()
        }
        .buttonStyle(ModernIconButtonStyle(color: theme.secondaryText))
        .disabled(isRefreshing)
        .help("刷新额度")
        .accessibilityLabel("刷新额度")
    }
}

/// 近期消耗只算某一家时，标题旁边的小标签。
struct ModernFilterChip: View {
    @Environment(\.modernTheme) private var theme
    let provider: ProviderRateLimit.Provider
    let clear: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            ProviderGlyph(provider: provider, size: 11)
            Text(provider.displayName)
                .font(ModernTheme.text(12, .medium))
                .foregroundStyle(theme.strongText)
                .fixedSize()
            Button(action: clear) {
                Image(systemName: "xmark")
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(theme.secondaryText)
                    .frame(width: 12, height: 12)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("看全部")
            .accessibilityLabel("取消只看\(provider.displayName)")
        }
        .padding(.leading, 7)
        .padding(.trailing, 4)
        .frame(height: 20)
        .background(Capsule().fill(theme.text.opacity(0.1)))
    }
}
