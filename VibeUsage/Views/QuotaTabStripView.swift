import SwiftUI

/// The 订阅配额 tab strip: one icon per product, the settings icon pinned to the
/// trailing edge.
///
/// The strip is an index into the card row: clicking a tab asks the row to
/// scroll to that product (`onSelect`), and the highlighted tab follows the row
/// as it scrolls (`activeProvider`) — so the strip never claims a product is on
/// screen when it is not. Products whose monitoring is on come first at full
/// brightness; products that are off stay visible after them, dimmed (the strip
/// is the product catalog, not a summary of the selection). The marks are the
/// monochrome ones Settings uses (`ProviderIcon`). Tabs are
/// draggable: the order is persisted (`QuotaSelectionPreferences.orderKey`), and
/// because enabled products render as their own group, a cross-group drop lands
/// inside the dragged product's group instead of breaking the "enabled first"
/// rule.
struct QuotaTabStripView: View {
    @Environment(\.classicPalette) private var palette
    @Environment(AppState.self) private var appState
    @EnvironmentObject private var updaterViewModel: UpdaterViewModel

    /// The product selected by a tab click or a manual scroll of the card row.
    let activeProvider: ProviderRateLimit.Provider
    /// Jump the card row to this product.
    let onSelect: (ProviderRateLimit.Provider) -> Void

    private static let tabSize: CGFloat = 30
    private static let tabSpacing: CGFloat = 6

    var body: some View {
        HStack(spacing: Self.tabSpacing) {
            ForEach(appState.quotaTabOrder, id: \.self) { provider in
                tab(provider)
            }
            // Dropping past the last icon moves the product to the end of its
            // group — dragging onto the final tab can only mean "before it".
            Color.clear
                .frame(minWidth: 12, maxWidth: .infinity, minHeight: Self.tabSize, maxHeight: Self.tabSize)
                .dropDestination(for: String.self) { items, _ in
                    move(items, before: nil)
                }
            settingsIcon
        }
        .frame(height: Self.tabSize)
    }

    // MARK: - Tabs

    private func tab(_ provider: ProviderRateLimit.Provider) -> some View {
        let isActive = activeProvider == provider
        let isEnabled = appState.isQuotaProviderSelected(provider)
        let showsWarning = appState.quotaTabShowsWarning(provider)
        return Button {
            // A grey tab has no card to jump to: monitoring is off, so the
            // useful destination is the place that turns it on.
            if isEnabled {
                onSelect(provider)
            } else {
                SettingsWindowController.shared.show(
                    appState: appState,
                    updaterViewModel: updaterViewModel,
                    destination: .quotas(focus: provider)
                )
            }
        } label: {
            ProviderIcon(provider: provider, size: 20)
                .padding(5)
                .background(isActive ? palette.selectedTab : Color.clear)
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(isActive ? palette.selectedTabBorder : Color.clear, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 7))
                // The whole 30 pt tile takes the click. The monochrome mark is
                // a path, and a plain button only hit-tests what it draws: an
                // unselected tab (clear background) otherwise answered only on
                // the strokes, so switching took several clicks (0.7.7).
                .contentShape(RoundedRectangle(cornerRadius: 7))
                // Off products keep their slot but dim: the mark itself
                // carries "on / off", so a greyed tab is a product the user
                // can look at (and enable) rather than one that is gone.
                .saturation(isEnabled ? 1 : 0)
                .opacity(isEnabled ? 1 : 0.45)
                // On, but its last read produced no quota: the dot points at the
                // card that explains why (retry, re-login, not subscribed, …).
                .overlay(alignment: .topTrailing) {
                    if showsWarning {
                        Circle()
                            .fill(palette.quotaWarning)
                            .frame(width: 6, height: 6)
                            .offset(x: 1, y: -1)
                    }
                }
        }
        .buttonStyle(.plain)
        .help(tabHelp(provider, isEnabled: isEnabled, showsWarning: showsWarning))
        .accessibilityLabel(provider.displayName)
        .draggable(provider.rawValue) {
            ProviderIcon(provider: provider, size: 20)
                .padding(5)
                .environment(\.classicPalette, palette)
        }
        .dropDestination(for: String.self) { items, _ in
            move(items, before: provider)
        }
    }

    private func tabHelp(
        _ provider: ProviderRateLimit.Provider,
        isEnabled: Bool,
        showsWarning: Bool
    ) -> String {
        let status = appState.quotaProductStatusText(
            appState.quotaProducts.first { $0.provider == provider }
                ?? QuotaProduct(provider: provider, availability: .ready, isDetected: false)
        )
        guard isEnabled else { return "\(provider.displayName) · \(status) · 未启用" }
        guard showsWarning else { return "\(provider.displayName) · \(status)" }
        // A paused read keeps sound numbers: only the reading stopped.
        let paused = appState.rateLimits.first { $0.provider == provider }?.liveFailure?.isNetworkPause == true
        return "\(provider.displayName) · \(status) · \(paused ? "读取已暂停" : "数据异常")"
    }

    // MARK: - Reorder

    private func move(_ items: [String], before target: ProviderRateLimit.Provider?) -> Bool {
        guard let raw = items.first,
              let dragged = ProviderRateLimit.Provider(rawValue: raw)
        else { return false }
        appState.moveQuotaProduct(dragged, before: target)
        return true
    }

    // MARK: - Settings

    /// A bare icon at the trailing edge, outside the drag order: the way to the
    /// 订阅配额 page of Settings (switches, per-product status, ZCode's key,
    /// 「重新检测」, drag order).
    private var settingsIcon: some View {
        Button {
            SettingsWindowController.shared.show(
                appState: appState,
                updaterViewModel: updaterViewModel,
                destination: .quotas(focus: nil)
            )
        } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 13))
                .foregroundStyle(palette.quotaSettingsIcon)
                .frame(width: Self.tabSize, height: Self.tabSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("打开订阅配额设置")
        .accessibilityLabel("订阅配额设置")
    }
}
