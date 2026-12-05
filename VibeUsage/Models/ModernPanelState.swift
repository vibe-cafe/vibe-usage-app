import Foundation
import Observation
import QuartzCore

/// Which quotas a 「刷新额度」 click reads again.
enum QuotaRefreshScope: Equatable {
    /// Every enabled subscription.
    case all
    /// One provider, for retry or an explicit skin refresh.
    case one(ProviderRateLimit.Provider)
}

/// The hosting view survives closing the panel. Each real open clears its
/// quota row selection and collapses details. Units and distribution metric
/// last for the session. The curve metric is saved in preferences.
@Observable
@MainActor
final class ModernPanelState {
    private static let recentUsageMetricKey = "recentUsageMetric"
    private let defaults: UserDefaults?

    /// Selected subscription, hero, units and 展开详情.
    var usage = UsagePanelState()
    /// Counts real opens, so views that keep a snapshot rebuild it against a
    /// fresh clock on every open.
    private(set) var presentation = 0
    /// 近期消耗's filter menu. Here rather than in the view so the panel's
    /// Escape handling (`MenuBarController`) can close it first.
    let filterMenu = UsageFilterMenuState()

    /// A navigation click. A real open resets `usage` separately so the
    /// dashboard's ordinary read can also serve the restored overview.
    @ObservationIgnored var onSubscriptionSelection: (() -> Void)?

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        if let savedMetric = defaults?.string(forKey: Self.recentUsageMetricKey),
           let metric = RecentUsageMetric(rawValue: savedMetric) {
            usage.hero = metric
        }
    }

    /// The selected quota row filters usage. A nil selection uses the manual filters.
    var selectedSubscription: ProviderRateLimit.Provider? {
        get { usage.selectedSubscription }
        set {
            guard newValue != usage.selectedSubscription else { return }
            usage.selectedSubscription = newValue
            onSubscriptionSelection?()
        }
    }

    func toggleSubscription(_ provider: ProviderRateLimit.Provider, enabled: [ProviderRateLimit.Provider]) {
        guard enabled.count > 1, enabled.contains(provider) else { return }
        selectedSubscription = selectedSubscription == provider ? nil : provider
    }

    /// The selected curve in 近期消耗.
    var hero: RecentUsageMetric {
        get { usage.hero }
        set {
            guard newValue != usage.hero else { return }
            usage.hero = newValue
            defaults?.set(newValue.rawValue, forKey: Self.recentUsageMetricKey)
        }
    }

    func clickFigure(_ metric: RecentUsageMetric) {
        if metric == hero {
            usage.toggleHeroUnit()
        } else {
            hero = metric
        }
    }

    /// 展开详情 / 收起详情.
    var detailsExpanded: Bool {
        get { usage.detailsExpanded }
        set { usage.detailsExpanded = newValue }
    }

    /// Shared by the three distributions; changing it reuses the snapshot.
    var distributionMetric: MetricMode = .tokens

    /// When 「› 其余 N 个」 or 「› 详情」 last opened or closed, on the display
    /// link's clock (`CACurrentMediaTime`). `MenuBarController` takes it with
    /// the height change that follows and moves the window from that instant
    /// on the same spring as the cards (`ModernPanelMotion.disclosure`), so
    /// the window no longer jumps while the content animates (#255).
    @ObservationIgnored private(set) var disclosureStartedAt: CFTimeInterval?
    @ObservationIgnored var clock: () -> CFTimeInterval = { CACurrentMediaTime() }

    func noteDisclosure() {
        disclosureStartedAt = clock()
    }

    /// The disclosure's start, once, for the height change it caused. One
    /// older than half a second belongs to no current change.
    func takeDisclosureStart(now: CFTimeInterval) -> CFTimeInterval? {
        defer { disclosureStartedAt = nil }
        guard let start = disclosureStartedAt, now - start < 0.5 else { return nil }
        return start
    }

    /// What every usage number of the new panel counts (近期消耗 and the
    /// details cards): the manual terminal, tool and model filters, with the
    /// tool replaced by the selected subscription's (#105 rule).
    func usageFilters(_ manual: FilterState, enabled: [ProviderRateLimit.Provider]) -> UsagePanelFilters {
        usage.effectiveFilters(manual, enabledSubscriptions: enabled)
    }

    func panelDidOpen() {
        usage.panelDidOpen()
        filterMenu.close()
        presentation &+= 1
    }

    /// A quota row constrains the tool filter only when a choice exists.
    func focusedSubscription(
        enabled: [ProviderRateLimit.Provider]
    ) -> ProviderRateLimit.Provider? {
        guard enabled.count > 1 else { return nil }
        guard let selectedSubscription, enabled.contains(selectedSubscription) else { return nil }
        return selectedSubscription
    }

    func quotaRefreshScope(enabled: [ProviderRateLimit.Provider]) -> QuotaRefreshScope? {
        enabled.isEmpty ? nil : .all
    }
}
