import SwiftUI

extension AppState {
    /// The new panel's quota values at `now`, from the same snapshots,
    /// Settings order and refresh state as everything else.
    func quotaPanelDisplay(now: Date) -> QuotaPanelDisplay {
        let enabled = quotaCardProviders
        return QuotaPanelDisplay(
            snapshots: rateLimits,
            enabled: enabled,
            selected: modernPanel.selectedSubscription,
            now: now,
            modelMeters: Dictionary(rateLimits.map { ($0.provider, $0.modelScopedMeters) }) { first, _ in first },
            refreshing: Set(enabled.filter(isRateLimitRefreshing)),
            detected: Set(quotaProducts.filter(\.isDetected).map(\.provider)),
            zCodeRegion: zCodeQuotaRegion,
            mode: interfaceStyle.quotaDisplayMode
        )
    }
}

/// A fixed clock for Settings thumbnails, plus simulated hover and disclosure
/// states for off-screen panel snapshots.
struct ModernQuotaPreview: Equatable {
    var now: Date?
    var hoveredOverviewRow: ProviderRateLimit.Provider?
    /// 鼠标指着概览里某一家名字后面的提醒图标。
    var hoveredOverviewBadge: ProviderRateLimit.Provider?
    /// 「其余 N 个」点开以后。
    var overviewExpanded = false
    /// 详情里哪一块的「› 其余 N 个」点开了。
    var detailsOpenRemainder: UsageRanking.Dimension?
}

extension EnvironmentValues {
    @Entry var modernQuotaPreview = ModernQuotaPreview()
}

/// How the card writes numbers and times. Formatting only.
enum ModernQuotaFormat {
    /// Quota percent without the percent sign. 「<1」 remaining and 「>99」 used
    /// distinguish a nearly exhausted allowance from one that is used up.
    static func percent(_ value: Double, mode: QuotaDisplayMode) -> String {
        if value > 0 && value < 1 { return "<1" }
        if mode == .used && value >= 99.5 && value < 100 { return ">99" }
        return "\(Int(value.rounded()))"
    }

    /// 「30 分钟」, 「3 小时」, 「2 天」.
    static func roughly(_ seconds: TimeInterval) -> String {
        if seconds < 3_600 { return "\(max(1, Int((seconds / 60).rounded()))) 分钟" }
        let hours = Int((seconds / 3_600).rounded())
        if hours < 24 { return "\(hours) 小时" }
        return "\(max(1, Int((seconds / 86_400).rounded()))) 天"
    }


}

struct ModernQuotaCardBody: View {
    @Environment(AppState.self) private var appState
    @Environment(\.modernQuotaPreview) private var preview
    @EnvironmentObject private var updaterViewModel: UpdaterViewModel

    var body: some View {
        // The pace moves with the clock; a minute is finer than any comment.
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let display = appState.quotaPanelDisplay(now: preview.now ?? context.date)
            if display.isEmpty {
                ModernQuotaEmptyState { openSettings(focus: nil) }
            } else {
                ModernQuotaRows(overview: display.overview, select: { provider in
                    appState.modernPanel.toggleSubscription(provider, enabled: appState.quotaCardProviders)
                }, fix: { row in
                    if row.recovery == .retry {
                        Task { await appState.refreshRateLimit(for: row.provider) }
                    } else {
                        openSettings(focus: row.provider)
                    }
                })
            }
        }
    }

    private func openSettings(focus: ProviderRateLimit.Provider?) {
        SettingsWindowController.shared.show(
            appState: appState, updaterViewModel: updaterViewModel, destination: .quotas(focus: focus)
        )
    }
}

// MARK: - Empty (132f)

struct ModernQuotaEmptyState: View {
    @Environment(\.modernTheme) private var theme
    let openSettings: () -> Void

    /// The title and the way to Settings on the overview rows' first line;
    /// no 「0 个订阅」 count beside them, since the overview no longer has a
    /// count column either.
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Only the title and the way to Settings; no line explaining
            // what the card will show (maintainer, 2026-11-27).
            Text("还没有要看的订阅")
                .font(ModernTheme.text(13, .medium))
                .foregroundStyle(theme.text)
                .frame(height: 18)
            Button(action: openSettings) {
                HStack(spacing: 7) {
                    Text("去设置").font(ModernTheme.text(13))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .opacity(0.7)
                }
                .modernHitArea()
            }
            .buttonStyle(ModernTextButtonStyle(color: theme.text))
            .padding(.top, 12)
        }
        .padding(.top, -4)
        .padding(.bottom, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension ProviderRateLimit.Provider {
    var rowName: String {
        switch self {
        case .antigravity: "Antigravity"
        case .opencodeGo: "OpenCode"
        default: displayName
        }
    }

    /// The app a sign-in happens in, when Vibe Usage has none of its own (#287).
    var signInApp: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .opencodeGo: "OpenCode"
        case .antigravity: "Antigravity"
        default: displayName
        }
    }
}

/// 「5h 12%」: label in 11, number in 13 medium, the percent sign dimmer
/// unless the number is colored.
struct ModernMeterChip: View {
    @Environment(\.modernTheme) private var theme
    let value: Double
    let mode: QuotaDisplayMode

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(ModernQuotaFormat.percent(value, mode: mode))
                .font(ModernTheme.mono(13, .medium))
                .tracking(-0.26)
                .foregroundStyle(theme.text)
            Text("%")
                .font(ModernTheme.mono(13))
                .foregroundStyle(theme.tertiaryText)
        }
        .lineLimit(1)
    }
}
/// 一家订阅在概览里画的几个额度：5h 在前、7d 在后；没有这两个的，用它最紧的那个。
enum ModernQuotaWindows {
    static func split(_ row: QuotaSubscriptionDisplay) -> (short: QuotaPanelMeter?, long: QuotaPanelMeter?) {
        let rings = [row.inner, row.outer].compactMap { $0 }
        let short = rings.first { $0.label == "5h" }
        var long = rings.first { $0.label != "5h" }
        if rings.isEmpty { long = row.tightest }
        return (short, long)
    }
}
