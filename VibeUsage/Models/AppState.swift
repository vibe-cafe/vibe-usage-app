import CryptoKit
import Foundation
import SwiftUI

/// Sync status for menu bar icon display
enum SyncStatus: Equatable {
    case idle
    case syncing
    case success
    case error(String)
    /// The last sync was held back by the system proxy (`SyncEngine.heldByProxy`).
    case paused(String)

    /// Why the last sync did not go through.
    var message: String? {
        switch self {
        case .error(let message), .paused(let message): message
        case .idle, .syncing, .success: nil
        }
    }
}

enum ChartMode: String, CaseIterable {
    case token = "Token"
    case cost = "\u{8D39}\u{7528}"
    case activeTime = "\u{6D3B}\u{8DC3}"
}

enum TimeRange: String, CaseIterable {
    /// Local midnight → now. Fixed start, only grows as the day progresses.
    /// Split out from `.oneDay` per vibe-cafe@f5f022b — the rolling-24h
    /// window confused users who read it as "today's spend" but watched the
    /// number shrink as the earliest hour rolled off. UI label: "今天".
    case today = "today"
    /// Rolling last 24 hours. UI label is "24H" (former "1D"); raw value
    /// stays "1D" for state stability across upgrades.
    case oneDay = "1D"
    case sevenDays = "7D"
    case thirtyDays = "30D"
    case ninetyDays = "90D"
    case custom = "custom"

    var fixedDayCount: Int {
        switch self {
        case .today, .oneDay: 1
        case .sevenDays: 7
        case .thirtyDays: 30
        case .ninetyDays: 90
        case .custom: 7
        }
    }

    /// Inclusive lower bound on bucket / session timestamps when this range is
    /// active. nil means "show all fetched data" (which already matches the
    /// requested window for the day-granularity ranges). Currently only
    /// `.today` tightens the client-side window below what the API returned.
    var startCutoff: Date? {
        switch self {
        case .today: return Calendar.current.startOfDay(for: Date())
        default: return nil
        }
    }
}

/// Active filter selections
struct FilterState: Equatable {
    var sources: Set<String> = []
    var models: Set<String> = []
    var projects: Set<String> = []
    var hostnames: Set<String> = []

    var isEmpty: Bool {
        sources.isEmpty && models.isEmpty && projects.isEmpty && hostnames.isEmpty
    }

    mutating func clear() {
        sources.removeAll()
        models.removeAll()
        projects.removeAll()
        hostnames.removeAll()
    }
}

/// The two reads of the dashboard's server, for reads held on their route (#146).
enum DashboardRead: Hashable, Sendable { case usage, activity }

@Observable
@MainActor
final class AppState {
    // Resolve before initialize() writes menu-bar and quota preferences.
    let interfaceStyle: InterfaceStylePreference
    var appearance: AppearancePreference { interfaceStyle.appearance }
    private(set) var selectedSkinID: String?

    var usesModernUsageRules: Bool {
        interfaceStyle.current == .modern || selectedSkinID != nil
    }

    /// Navigation of the new panel (概览 or one subscription, hero, expanded).
    let modernPanel: ModernPanelState

    /// The panel's 「登录并链接数据」 sign-in, shared by the classic and the new
    /// panel so it survives closing the panel and switching the style.
    @ObservationIgnored private(set) lazy var deviceLink: DeviceLinkFlow = makeDeviceLink()
    /// What every device sign-in of this app reaches (a seam for tests).
    @ObservationIgnored let deviceLinkService: DeviceLinkService

    // MARK: - Sync State
    var syncStatus: SyncStatus = .idle
    var lastSyncTime: Date?
    var lastSyncMessage: String?
    private var lastFetchTime: Date?
    /// The last sync that succeeded, kept in the app's preferences so the new
    /// panel's footer can still say 「N 分钟前同步」 after a restart. The
    /// classic footer keeps reading the in-memory `lastSyncTime`.
    private(set) var lastSuccessfulSyncAt: Date?
    static let lastSuccessfulSyncKey = "lastSuccessfulSyncAt"

    /// Runs one CLI sync. A seam for tests, which must never start the CLI.
    @ObservationIgnored var runSync: @MainActor () async -> (
        result: Result<String, SyncEngine.SyncError>, outcome: SyncEngine.Outcome?
    ) = { await SyncEngine.shared.runSync() }
    /// Builds the quota coordinator. A seam for tests, which inject fake readers.
    @ObservationIgnored var makeRateLimitCoordinator: @MainActor (AppState) -> RateLimitCoordinator = {
        RateLimitCoordinator(appState: $0)
    }
    /// Writes the shared config when linking. A seam for tests, which must
    /// never write `~/.vibe-usage`.
    @ObservationIgnored var saveConfig: @MainActor (VibeUsageConfig) -> Void = { ConfigManager.save($0) }

    // MARK: - Dashboard Data
    var buckets: [UsageBucket] = []
    private(set) var activity: ActivityReport?
    private var activityTask: Task<Void, Never>?
    private var modernActivityTask: Task<Void, Never>?
    private var activityRange: UsageQueryRange?
    private var lastActivityFilterItems: [URLQueryItem]?
    var isLoadingActivity: Bool {
        if usesModernUsageRules && activity != nil { return false }
        return activityTask != nil || modernActivityTask != nil || (activityRange != nil && lastActivityFilterItems == nil)
    }
    private struct ActivityQuery: Hashable {
        let range: UsageQueryRange
        let items: [URLQueryItem]
    }
    private let usageCache = RangeReadCache<UsageQueryRange, UsageResponse>()
    private let activityCache = RangeReadCache<ActivityQuery, ActivityReport>()
    private var activityCacheRevision: UInt = 0
    @ObservationIgnored var usageNow: () -> Date = Date.init
    private var cacheDay: Date?
    private var lastPrefetchOpen: Date?
    var hasAnyData: Bool = false
    var isLoadingData: Bool = false
    var hasLoadedUsageData: Bool = false
    private var usageFetchGeneration: UInt = 0
    /// The range `buckets` belong to (nil after an account change).
    private(set) var loadedUsageRange: UsageQueryRange?
    /// Changes whenever the account or server changes (link, relink, reset):
    /// figures a view kept from before belong to someone else.
    private(set) var usageAccount: UInt = 0
    /// Counts the usage reads that ended, success or failure (the newest one
    /// only). A view keyed on it sees every end, even when the loading flag
    /// went on and off between two of its updates.
    private(set) var usageReadsFinished: UInt = 0
    /// The range the newest usage read asked for (nil after an account change).
    private var attemptedUsageRange: UsageQueryRange?
    private var failedClassicRange: UsageQueryRange?

    /// The selected period has not been asked for yet: it just changed and
    /// its read follows in a task, or the day rolled over. Cards treat this
    /// like a running read, so a period change fades the previous figures
    /// instead of flashing 「—」 before the read starts.
    var isUsageReadPending: Bool {
        isConfigured && attemptedUsageRange != currentQueryRange
    }

    /// The latest finished read of the selected period failed (modern usage
    /// rules; figures from an earlier success may still be shown).
    var usageReadFailed: Bool {
        usesModernUsageRules ? usageCache.lastReadFailed(for: currentQueryRange) : failedClassicRange == currentQueryRange
    }

    var isInitialDataLoad: Bool {
        isLoadingData && !hasLoadedUsageData && buckets.isEmpty
    }

    var isRefreshingData: Bool {
        isLoadingData && hasLoadedUsageData
    }

    // MARK: - Dashboard Controls
    var timeRange: TimeRange = .oneDay
    var customRangeFrom: Date = Calendar.current.date(byAdding: .day, value: -6, to: Calendar.current.startOfDay(for: Date())) ?? Date()
    var customRangeTo: Date = Calendar.current.startOfDay(for: Date())
    var chartMode: ChartMode = .token
    var filters: FilterState = .init() {
        didSet { reloadActivityIfFiltersChanged() }
    }

    /// A fallback shows the native panel even while a skin is selected.
    /// Switching surfaces can restore a matching report without starting a read.
    var skinOwnsPanel = false {
        didSet {
            guard oldValue != skinOwnsPanel, let range = activityRange, let lastActivityFilterItems else { return }
            let query = ActivityQuery(range: range, items: activityFilters.activityQueryItems)
            guard query.items != lastActivityFilterItems else { return }
            showCachedActivity(for: query)
            modernActivityTask = activityCache.inFlight(for: query)
        }
    }

    /// Compare the actual server parameters, including those of a pending read.
    private var activityFiltersChanged: Bool {
        activityRange != nil && activityFilters.activityQueryItems != lastActivityFilterItems
    }

    /// Hide a report whose parameters no longer match the selection.
    private func discardActivity() {
        activityTask?.cancel()
        activityTask = nil
        modernActivityTask = nil
        lastActivityFilterItems = nil
        activity = nil
    }

    private func reloadActivityIfFiltersChanged() {
        guard let range = activityRange, activityFiltersChanged else { return }
        reloadConfig()
        guard let key = config?.apiKey else { return }
        if activityRange == nil {
            // Disk configuration switched accounts; refresh both halves of the dashboard.
            Task { await fetchUsageData() }
        } else if usesModernUsageRules {
            expireHourlyResults()
            _ = readModernActivity(currentQueryRange, key: key, reuseFor: 60, display: true)
        } else {
            startActivityFetch(range: range, key: key)
        }
    }

    /// Display names and family rows the server sent with the current usage.
    /// `nil` until the first successful fetch, or when an older server answers —
    /// every lookup below then falls back to the raw id, which is the same
    /// "cannot resolve" behaviour the app has always had.
    private(set) var usageNames: UsageNames?

    /// The year-end review switch from the latest successful usage answer of
    /// this account (any period, prefetches included; never a cached answer
    /// shown again, which could bring back a switch the server has since
    /// turned off); nil from an older server or a malformed value.
    var yearReview: YearReview?

    /// The entry the new panel's header and the status item's menu show:
    /// only while the server says so and an account is linked.
    var yearReviewEntry: YearReviewEntry? {
        .make(yearReview, isConfigured: isConfigured, server: usageServer)
    }

    /// Opens a page in the default browser (the system routes it); tests record it.
    @ObservationIgnored var openURL: @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }

    /// Reads the shared config first (a local file, no request): when the CLI
    /// has moved it to another account or server, that clears the entry and
    /// nothing opens, rather than the previous server's page.
    func openYearReview() {
        reloadConfig()
        if let entry = yearReviewEntry { openURL(entry.url) }
    }

    /// A fresh usage answer for the account that asked.
    private func noteYearReview(_ response: UsageResponse, account: UInt) {
        guard account == usageAccount else { return }
        yearReview = response.yearReview
    }

    /// Product name for an upload source, or the source id as reported.
    func toolName(_ source: String) -> String {
        usageNames?.sources[source] ?? source
    }

    /// Official model name, or the raw id as reported. This is the single place
    /// the app turns a reported model id into something a human reads; the
    /// rules behind it live in the server, not here.
    func modelName(_ model: String) -> String {
        usageNames?.models[model] ?? model
    }

    /// Family rows to group the model filter by, in the server's order.
    var modelFamilies: [UsageFamily] { usageNames?.families ?? [] }

    /// The family a reported model id belongs to, or nil when the server could
    /// not place it (it then shows under 其他).
    func familyKey(forModel model: String) -> String? {
        usageNames?.modelFamilies[model]
    }

    /// Display name → family key, resolved through the raw ids behind each name.
    ///
    /// `modelFamilies` is keyed by raw id because that is what a tool reports,
    /// while the filter lists one option per display name (one name merges
    /// several ids). Single pass over the buckets rather than a scan per name.
    var familyKeyByDisplayName: [String: String] {
        var map: [String: String] = [:]
        for bucket in buckets where map[modelName(bucket.model)] == nil {
            if let key = usageNames?.modelFamilies[bucket.model] {
                map[modelName(bucket.model)] = key
            }
        }
        return map
    }

    /// The model filter's options, grouped by the family the server placed each
    /// display name in.
    ///
    /// Built entirely from the server's `families` / `modelFamilies`, in the
    /// server's order, so the app carries no family table of its own — the
    /// macOS and Windows apps used to keep two hand-synced copies of one.
    var modelFilterGroups: [ModelFilterGroup] {
        let familyByDisplayName = familyKeyByDisplayName
        var members: [String: [String]] = [:]
        var unplaced: [String] = []
        for name in Set(buckets.map { modelName($0.model) }).sorted() {
            if let key = familyByDisplayName[name] {
                members[key, default: []].append(name)
            } else {
                unplaced.append(name)
            }
        }
        var groups = modelFamilies.compactMap { family -> ModelFilterGroup? in
            guard let names = members[family.key], !names.isEmpty else { return nil }
            return ModelFilterGroup(key: family.key, label: family.label, models: names)
        }
        if !unplaced.isEmpty {
            groups.append(ModelFilterGroup(key: "other", label: "其他", models: unplaced))
        }
        return groups
    }

    /// The one filter predicate. Every view that narrows its data by the filter
    /// bar asks here, so a change to how a dimension matches — models now match
    /// on the *display name*, because one name merges several reported ids —
    /// cannot be applied in one view and forgotten in the next three.
    func matchesFilters(_ bucket: UsageBucket) -> Bool {
        if !filters.sources.isEmpty && !filters.sources.contains(bucket.source) { return false }
        if !filters.models.isEmpty && !filters.models.contains(modelName(bucket.model)) { return false }
        if !filters.projects.isEmpty && !filters.projects.contains(bucket.project) { return false }
        if !filters.hostnames.isEmpty && !filters.hostnames.contains(bucket.hostname) { return false }
        return true
    }

    var currentQueryRange: UsageQueryRange {
        queryRange(at: usageNow())
    }

    private func queryRange(for period: TimeRange? = nil, at now: Date) -> UsageQueryRange {
        switch period ?? timeRange {
        case .today:
            return .from(Calendar.current.startOfDay(for: now))
        case .oneDay:
            return .days(1)
        case .sevenDays:
            return .days(7)
        case .thirtyDays:
            return .days(30)
        case .ninetyDays:
            return .days(90)
        case .custom:
            let bounds = normalizedCustomRange
            return .custom(from: bounds.from, to: bounds.to)
        }
    }

    /// Both native styles start on the rolling 24-hour period.
    func applyDefaultTimeRange() {
        timeRange = .oneDay
    }

    /// The saved skin choice, in the app's preferences.
    static let selectedSkinKey = "selectedSkinID"

    private static let lastSkinKey = "lastSelectedSkinID"

    var lastSkinID: String? { quotaDefaults.string(forKey: Self.lastSkinKey) }

    /// Removing an installed skin also retires any preference pointing to it,
    /// including a selection suspended by the channel or host.
    func forgetRemovedSkin(_ id: String) {
        for key in [Self.selectedSkinKey, Self.lastSkinKey] where quotaDefaults.string(forKey: key) == id {
            quotaDefaults.removeObject(forKey: key)
        }
    }

    /// Restore before launch initialization or when the channel enables skins.
    func restoreSkinSelection() {
        let saved = quotaDefaults.string(forKey: Self.selectedSkinKey)
        if let saved, lastSkinID != saved { quotaDefaults.set(saved, forKey: Self.lastSkinKey) }
        applySkinSelection(saved, refreshVisiblePanel: false)
    }

    /// Selecting a skin preserves the base style and period. A report for a
    /// different query is dropped; while the panel shows, the reads an open
    /// makes follow at once, otherwise they wait for the next open.
    /// `remember: false` (a failed host check) leaves the saved choice for
    /// the next launch.
    func selectSkin(_ id: String?, remember: Bool = true) {
        if remember {
            if let id {
                quotaDefaults.set(id, forKey: Self.lastSkinKey)
                quotaDefaults.set(id, forKey: Self.selectedSkinKey)
            } else {
                quotaDefaults.removeObject(forKey: Self.selectedSkinKey)
            }
        }
        applySkinSelection(id, refreshVisiblePanel: true)
    }

    /// A channel change updates the in-memory choice and reuses existing figures.
    func applySkinSelection(_ id: String?, refreshVisiblePanel: Bool) {
        let wasModern = usesModernUsageRules
        let showedQuotas = panelShowsQuotas
        selectedSkinID = id
        if refreshVisiblePanel { readQuotasIfNowShown(before: showedQuotas) }
        guard wasModern != usesModernUsageRules else { return }
        if usesModernUsageRules {
            expireHourlyResults()
        } else {
            stopPrefetchForClassic()
        }
        // Classic can sum an hourly report by day, but a skin needs the hours.
        if activityFiltersChanged || (usesModernUsageRules && activityRange?.isSingleCustomDay == true) {
            discardActivity()
        }
        if refreshVisiblePanel && isPanelVisible { _ = readForOpenPanel() }
    }

    /// 「界面样式」: switch the style, then put the period on its default.
    /// A changed period is read again, the same read a period change makes.
    /// If just the effective tool or project changes, only active time is read again.
    /// A real switch here ends both style reminders (`InterfaceStylePreference.select`).
    func selectInterfaceStyle(_ style: InterfaceStyle) {
        switchInterfaceStyle { interfaceStyle.select(style) }
    }

    /// The classic panel's banner, 「切换新版」: the same switch, after which
    /// the new panel says once where to switch back.
    func acceptClassicStyleReminder() {
        switchInterfaceStyle { interfaceStyle.acceptClassicReminder() }
    }

    /// With a skin selected the usage rules do not depend on the base style,
    /// so the switch keeps the period and reads nothing.
    private func switchInterfaceStyle(_ change: () -> Void) {
        let previous = interfaceStyle.current
        let wasModern = usesModernUsageRules
        change()
        guard interfaceStyle.current != previous, selectedSkinID == nil else { return }
        let range = timeRange
        applyDefaultTimeRange()
        if wasModern && !usesModernUsageRules { stopPrefetchForClassic() }
        if timeRange != range {
            if activityFiltersChanged { discardActivity() }
            Task { await fetchUsageData() }
        } else {
            reloadActivityIfFiltersChanged()
        }
    }

    private func stopPrefetchForClassic() {
        // Classic may inherit a foreground read with identical parameters.
        let current = currentQueryRange
        usageCache.remove { $0 != current || attemptedUsageRange != current }
        activityCache.remove { $0.range != current || $0.items != activityFilters.activityQueryItems }
        lastPrefetchOpen = nil
    }

    /// The slots of the new panel's activity curve. Active time is filtered
    /// by period, terminal and tool, never by model, so a model filter does
    /// not cut its start: the slots of the usage without the model filter,
    /// or the period's whole grid when there is none. Nil like the snapshot.
    func activityPlotGrid(filters: UsagePanelFilters, now: Date) -> UsagePlotGrid? {
        guard let loadedUsageRange = loadedRange(at: now) else { return nil }
        var activityFilters = filters
        activityFilters.models = []
        let usage = UsageDisplaySnapshot(buckets: buckets, dataRange: loadedUsageRange, filters: activityFilters,
                                         modelName: modelName, toolName: toolName, now: now)
        return usage.series.isEmpty ? UsagePlotGrid(dataRange: loadedUsageRange, now: now, calendar: .current) : usage.grid
    }

    func usageDisplaySnapshot(filters: UsagePanelFilters, now: Date) -> UsageDisplaySnapshot? {
        guard let loadedUsageRange = loadedRange(at: now) else { return nil }
        return UsageDisplaySnapshot(buckets: buckets, dataRange: loadedUsageRange, filters: filters,
                                    modelName: modelName, toolName: toolName, now: now)
    }

    private func loadedRange(at now: Date) -> UsageQueryRange? {
        guard let loadedUsageRange, loadedUsageRange == queryRange(at: now) else { return nil }
        // Unlike Today, the rolling day's query is identical across midnight.
        if usesModernUsageRules, loadedUsageRange == .days(1), let cacheDay,
           !Calendar.current.isDate(cacheDay, inSameDayAs: now) { return nil }
        return loadedUsageRange
    }

    var visibleDayCount: Int {
        if timeRange != .custom { return timeRange.fixedDayCount }
        let bounds = normalizedCustomRange
        let calendar = Calendar.current
        let from = calendar.startOfDay(for: bounds.from)
        let to = calendar.startOfDay(for: bounds.to)
        let days = calendar.dateComponents([.day], from: from, to: to).day ?? 0
        return max(days + 1, 1)
    }

    /// The custom range in effect. Every chart, request and label reads this,
    /// so no entry can make them count days outside `customRangeLimits` (#327).
    var normalizedCustomRange: (from: Date, to: Date) {
        customRange(from: customRangeFrom, to: customRangeTo)
    }

    /// Two dates in order, each moved into `customRangeLimits`.
    func customRange(from: Date, to: Date) -> (from: Date, to: Date) {
        let limits = customRangeLimits
        let first = min(max(from, limits.lowerBound), limits.upperBound)
        let last = min(max(to, limits.lowerBound), limits.upperBound)
        return first <= last ? (first, last) : (last, first)
    }

    /// The days a custom range may hold: 2023-01-01 (Gregorian, whatever
    /// calendar the Mac uses) through today. The server sets no limit. The
    /// oldest usage the CLI asks for is from 2024-01-01 (its Cursor backfill);
    /// the year before that is slack. The classic chart draws a bar per day:
    /// 1,453 on 2026-12-23, in about 0.2 s.
    var customRangeLimits: ClosedRange<Date> {
        let earliest = Calendar(identifier: .gregorian).date(from: DateComponents(year: 2023, month: 1, day: 1))!
        // A clock set before 2023 must not make a reversed range.
        return earliest...max(earliest, Calendar.current.startOfDay(for: usageNow()))
    }

    // MARK: - Config
    var isConfigured: Bool = false
    /// False only after a sync found no usable runtime (bundled Node failed its
    /// probe and no system Node.js or Bun exists). Learned from the sync, not
    /// at launch, so the bundled Node's probe never runs on the main thread.
    var runtimeAvailable: Bool = true

    // MARK: - Subscription Quotas
    private static let showQuotaSectionKey = "showQuotaSection"
    var showQuotaSection: Bool {
        didSet {
            guard showQuotaSection != oldValue else { return }
            quotaDefaults.set(showQuotaSection, forKey: Self.showQuotaSectionKey)
            if !showQuotaSection { modernPanel.selectedSubscription = nil }
            readQuotasIfNowShown(before: oldValue || selectedSkinID != nil)
        }
    }

    /// Whether anyone can see a quota on the panel: a native one hides them
    /// with 「显示订阅配额」 off, a skin gets them whatever that switch says.
    /// An open and 「更新数据」 read none while nobody can (maintainer,
    /// 2026-12-31); a product's own actions in Settings still read it.
    var panelShowsQuotas: Bool { showQuotaSection || selectedSkinID != nil }

    /// Quotas that appear on an open panel are read as an open would.
    private func readQuotasIfNowShown(before: Bool) {
        guard !before, panelShowsQuotas, isPanelVisible else { return }
        Task { await refreshSelectedRateLimitsIfNeeded() }
    }

    private(set) var quotaProducts: [QuotaProduct] = QuotaProductRegistry.catalog.map {
        QuotaProduct(provider: $0.0, availability: $0.1, isDetected: false)
    }
    private(set) var selectedQuotaProviders: [ProviderRateLimit.Provider] = [.codex, .claudeCode] {
        didSet {
            if usesModernUsageRules { reloadActivityIfFiltersChanged() }
        }
    }
    /// Persisted display order of every catalog product, enabled or not. The
    /// strip renders enabled products first, so this order decides the sequence
    /// *within* each of those two groups.
    private(set) var quotaProductOrder: [ProviderRateLimit.Provider] = []
    /// The tab whose card is on screen. Falls back to the first tab when the
    /// stored product is gone.
    private(set) var selectedQuotaTab: ProviderRateLimit.Provider = .codex
    var rateLimits: [ProviderRateLimit] = []

    /// True while the corresponding provider's refresh is in flight — the card
    /// header shows a mini spinner. Codex refreshes now include a network
    /// round-trip (~1s), so unlike the old file-only reads the latency is
    /// user-perceivable and needs an indicator.
    var isCodexRateLimitRefreshing: Bool = false
    var isClaudeRateLimitRefreshing: Bool = false
    /// OpenCode Go fetches over the network like Codex, so it needs the same
    /// in-flight indicator.
    var isOpenCodeGoRateLimitRefreshing: Bool = false
    var cliQuotaRefreshingProviders: Set<ProviderRateLimit.Provider> = []
    private(set) var zCodeAPIKeyConfigured = false
    private(set) var zCodeQuotaRegion: ZCodeQuotaRegion = .bigModel

    /// Compatibility projections for the native provider adapters. The source
    /// of truth is the ordered selector above; these keep the existing readers
    /// focused while the other products move onto the shared CLI contract.
    var codexRateLimitEnabled: Bool {
        get { selectedQuotaProviders.contains(.codex) }
        set { updateQuotaSelection(provider: .codex, selected: newValue) }
    }
    var claudeRateLimitEnabled: Bool {
        get { selectedQuotaProviders.contains(.claudeCode) }
        set { updateQuotaSelection(provider: .claudeCode, selected: newValue) }
    }

    // MARK: - Menu Bar Display Prefs
    var showCostInMenuBar: Bool = true {
        didSet { UserDefaults.standard.set(showCostInMenuBar, forKey: "showCostInMenuBar") }
    }
    var showTokensInMenuBar: Bool = false {
        didSet { UserDefaults.standard.set(showTokensInMenuBar, forKey: "showTokensInMenuBar") }
    }
    var showInDock: Bool = true {
        didSet {
            UserDefaults.standard.set(showInDock, forKey: "showInDock")
            ActivationCoordinator.shared.applyDockPreference()
        }
    }
    /// 「没检测到代理时」 (`EgressCheck.Mode`), default 「自动判断」; read again
    /// at every check and passed to the CLI, so a change applies to the next read.
    var egressMode: EgressCheck.Mode = .auto {
        didSet { EgressCheck.setMode(egressMode) }
    }

    // MARK: - Menu Bar Stats (matches current time range, no filters)

    /// Buckets within the active range's window. `.today` and `.oneDay` both
    /// fetch `days=1`, so `buckets` is identical for both — the only thing that
    /// distinguishes them is the client-side `startCutoff`. The popover views
    /// apply that cutoff; the menu bar must too, or toggling 今天 ↔ 24H leaves
    /// the menu bar stuck on the full-24h total (see vibe-cafe@f5f022b).
    private var menuBarBuckets: [UsageBucket] {
        guard let cutoff = timeRange.startCutoff else { return buckets }
        return buckets.filter { bucket in
            guard let date = bucket.date else { return true }
            return date >= cutoff
        }
    }

    /// Zero figures need a successful read for the selected range (it may be
    /// cached). Non-empty buckets keep showing while another range loads.
    var hasMenuBarUsageFigures: Bool {
        loadedRange(at: usageNow()) != nil || !menuBarBuckets.isEmpty
    }

    var menuBarCost: Double {
        menuBarBuckets.reduce(0) { $0 + ($1.estimatedCost ?? 0) }
    }

    var menuBarTokens: Int {
        menuBarBuckets.reduce(0) { $0 + $1.computedTotal }
    }
    // MARK: - Services (initialized after launch)
    private var syncScheduler: SyncScheduler?
    private let scheduledSyncInterval: TimeInterval
    private var rateLimitCoordinator: RateLimitCoordinator?
    private(set) var isPanelVisible = false
    @ObservationIgnored private var calendarDayObserver: CalendarDayObserver?

    /// The host stays attached after orderOut. A loading indicator can still
    /// exist there while a sync or dashboard read runs in the background.
    var panelSpinnerSchedule: AnimationTimelineSchedule {
        .animation(paused: !isPanelVisible)
    }

    private var config: VibeUsageConfig?
    private let loadConfig: () -> VibeUsageConfig?
    var usageServer: UsageServer { UsageServer(config?.apiUrl) }
    /// A failed readback after linking cannot identify which account owns a skin's store.
    private(set) var skinStorageScopeKnown = true
    /// A one-way tag of the linked key and its server, never either value:
    /// it changes exactly when `usageAccount` would (skins' small store, #196).
    var accountFingerprint: String {
        let tag = SHA256.hash(data: Data(((config?.apiKey ?? "") + "\n" + usageServer.baseURL).utf8))
        return tag.map { String(format: "%02x", $0) }.joined()
    }
    private let usageFetcher: (UsageServer, String, UsageQueryRange) async throws -> UsageResponse
    /// Server, key, range, filters, and whether to ask for hour periods.
    private let activityFetcher: (UsageServer, String, UsageQueryRange, FilterState, Bool) async throws -> UsageActivity
    private let quotaDefaults: UserDefaults
    private let zCodeAPIKeyStore: any ZCodeAPIKeyStoring
    private let quotaProductDiscoverer: () -> [QuotaProduct]
    /// The Cursor sign-in Vibe Usage keeps (Settings → 订阅配额 → Cursor).
    let cursorLogin: CursorLogin

    init(
        initialConfig: VibeUsageConfig? = nil,
        loadConfig: @escaping () -> VibeUsageConfig? = ConfigManager.load,
        usageFetcher: @escaping (UsageServer, String, UsageQueryRange) async throws -> UsageResponse = { server, apiKey, range in
            try await APIClient(server: server, apiKey: apiKey).fetchUsage(range: range)
        },
        activityFetcher: @escaping (UsageServer, String, UsageQueryRange, FilterState, Bool) async throws -> UsageActivity = { server, key, range, filters, hourly in
            try await APIClient(server: server, apiKey: key).fetchActivity(range: range, filters: filters, hourly: hourly)
        },
        quotaDefaults: UserDefaults = .standard,
        zCodeAPIKeyStore: any ZCodeAPIKeyStoring = KeychainZCodeAPIKeyStore(),
        quotaProductDiscoverer: @escaping () -> [QuotaProduct] = {
            QuotaProductRegistry.discover()
        },
        cursorLogin: CursorLogin? = nil,
        interfaceStyle: InterfaceStylePreference = .shared,
        deviceLinkService: DeviceLinkService = .live,
        syncInterval: TimeInterval = AppState.syncInterval,
        notificationCenter: NotificationCenter = .default
    ) {
        self.interfaceStyle = interfaceStyle
        self.deviceLinkService = deviceLinkService
        self.config = initialConfig
        self.loadConfig = loadConfig
        self.isConfigured = initialConfig?.apiKey != nil
        self.usageFetcher = usageFetcher
        self.activityFetcher = activityFetcher
        self.quotaDefaults = quotaDefaults
        self.modernPanel = ModernPanelState(defaults: quotaDefaults)
        self.showQuotaSection = quotaDefaults.object(forKey: Self.showQuotaSectionKey) as? Bool ?? true
        self.zCodeAPIKeyStore = zCodeAPIKeyStore
        self.quotaProductDiscoverer = quotaProductDiscoverer
        self.cursorLogin = cursorLogin ?? .shared
        self.scheduledSyncInterval = syncInterval
        modernPanel.onSubscriptionSelection = { [weak self] in
            guard let self, self.usesModernUsageRules else { return }
            self.reloadActivityIfFiltersChanged()
        }
        if let saved = quotaDefaults.object(forKey: Self.lastSuccessfulSyncKey) as? Date {
            self.lastSuccessfulSyncAt = saved
        } else if let migrated = SyncHistoryStore(defaults: quotaDefaults).records()
            .first(where: { $0.result == .success })
            .map({ $0.startedAt.addingTimeInterval($0.duration) }) {
            // Releases before the key existed still kept their recent syncs.
            // Saved at once, before later failures push that record out.
            self.lastSuccessfulSyncAt = migrated
            quotaDefaults.set(migrated, forKey: Self.lastSuccessfulSyncKey)
        }
        calendarDayObserver = CalendarDayObserver(center: notificationCenter) { [weak self] in
            self?.calendarDayDidChange()
        }
    }

    private final class CalendarDayObserver {
        private let center: NotificationCenter
        private let token: any NSObjectProtocol

        init(center: NotificationCenter, onDayChange: @escaping @MainActor @Sendable () -> Void) {
            self.center = center
            token = center.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { onDayChange() }
            }
        }

        deinit {
            center.removeObserver(token)
        }
    }

    // MARK: - Lifecycle

    func initialize() {
        // Apply the same default before the first fetch in either style.
        applyDefaultTimeRange()
        // Load menu bar prefs
        self.showCostInMenuBar = UserDefaults.standard.object(forKey: "showCostInMenuBar") as? Bool ?? true
        self.showTokensInMenuBar = UserDefaults.standard.object(forKey: "showTokensInMenuBar") as? Bool ?? false
        self.showInDock = UserDefaults.standard.object(forKey: "showInDock") as? Bool ?? true
        self.egressMode = EgressCheck.mode()
        initializeQuotaProducts()
        cursorLogin.load()
        cursorLogin.onAccountChange = { [weak self] signedIn in
            await self?.cursorSignInDidChange(signedIn: signedIn)
        }

        #if DEBUG
        // UI acceptance builds can exercise subscription cards without
        // reading a production Vibe account config or starting its sync/upload
        // scheduler. The environment hook is compiled out of Release.
        if ProcessInfo.processInfo.environment["VIBE_USAGE_QUOTA_UI_TEST"] == "1" {
            self.isConfigured = true
            self.hasLoadedUsageData = true
            // Preview builds can show fixed sample usage so the menu bar and
            // the Settings preview have figures to display.
            if ProcessInfo.processInfo.environment["VIBE_USAGE_SAMPLE_USAGE"] == "1" {
                self.buckets = Self.sampleUsageBuckets()
                self.loadedUsageRange = currentQueryRange
            }
            if !selectedQuotaProviders.isEmpty {
                startRateLimitCoordinator()
            }
            return
        }
        #endif

        // Hand back the `statusLine.command` edit the pre-probe releases made.
        LegacyStatuslineRetirement.run()

        reloadConfig()

        // Nothing to send (not linked, no quota product selected): no reason
        // to look at the proxy at all.
        if launchWaitsForProxy, launchProxyWait == nil, isConfigured || !selectedQuotaProviders.isEmpty {
            let urls = LoginLaunch.proxyProbeURLs(server: Self.launchProbeURL())
            launchProxyWait = Task.detached(priority: .utility) {
                let up = await LoginLaunch.waitForProxy(urls: urls)
                debugLog("[launch] \(up ? "proxy is up or none configured" : "proxy wait ran out") — network reads go ahead")
            }
        }
        if isConfigured {
            // Only a login launch waits, for the proxy (`LoginLaunch`); a
            // link made while that wait runs waits too.
            startScheduler()
        }

        // Subscription quotas are independent of Vibe Usage account linking.
        // Start only when a product is selected; discovery itself is local and
        // never starts a network request.
        if !selectedQuotaProviders.isEmpty {
            startRateLimitCoordinator()
        }
    }

    /// Initializes only local quota discovery, app-owned key state, and the
    /// persisted product selection. Kept separate from account/sync startup
    /// so this policy can be tested without touching real user configuration.
    func initializeQuotaProducts() {
        self.quotaProducts = quotaProductDiscoverer()
        #if DEBUG || VIBE_USAGE_EXTERNAL_TEST
        TestDiagnosticLog.recordQuotaProductsDiscovered(
            quotaProducts.filter(\.isDetected).map(\.provider)
        )
        #endif
        let persistedRegion = quotaDefaults.string(forKey: ZCodeQuotaRegion.defaultsKey)
            .flatMap(ZCodeQuotaRegion.init(rawValue:))
        // Existing releases stored only a Z.ai key. Preserve that region on
        // upgrade; a fresh setup starts on BigModel but performs no request
        // until the user explicitly saves a key and selects ZCode.
        let legacyZAIKeyExists = (try? zCodeAPIKeyStore.load(for: .zAI)) != nil
        self.zCodeQuotaRegion = persistedRegion ?? (legacyZAIKeyExists ? .zAI : .bigModel)
        self.zCodeAPIKeyConfigured = (
            try? zCodeAPIKeyStore.load(for: zCodeQuotaRegion)
        ) != nil
        // On a fresh install, a detected ZCode client without an explicitly
        // configured API key is not one of the auto-selected defaults — it
        // would only ever show a "configure me" card. Stored/migrated
        // selections still round-trip exactly.
        let initiallySelectableProducts = quotaProducts.map { product in
            guard product.provider == .zCode, !zCodeAPIKeyConfigured else { return product }
            var unavailable = product
            unavailable.availability = .pendingProtocol
            return unavailable
        }
        self.selectedQuotaProviders = QuotaSelectionPreferences.resolve(
            defaults: quotaDefaults,
            products: initiallySelectableProducts
        )
        // The tab strip remembers both the display order of every product and
        // which tab the user last looked at. Order is stored for the whole
        // catalog (enabled or not), because disabled tabs stay visible — they
        // are simply rendered after the enabled ones and greyed out.
        self.quotaProductOrder = QuotaSelectionPreferences.resolveOrder(
            defaults: quotaDefaults,
            products: quotaProducts
        )
        self.selectedQuotaTab = QuotaSelectionPreferences.resolveSelectedTab(
            defaults: quotaDefaults,
            order: quotaTabOrder
        )
        #if DEBUG || VIBE_USAGE_EXTERNAL_TEST
        TestDiagnosticLog.recordQuotaSelectionInitialized(selectedQuotaProviders)
        #endif
    }

    /// Pick up CLI edits as one snapshot, so the key always belongs to the same server.
    func reloadConfig() {
        if let latest = loadConfig() {
            applyConfig(latest)
        }
    }

    func applyConfig(_ latest: VibeUsageConfig?, skinStorageScopeKnown: Bool = true) {
        if self.skinStorageScopeKnown != skinStorageScopeKnown {
            self.skinStorageScopeKnown = skinStorageScopeKnown
        }
        if latest == nil || config?.apiKey != latest?.apiKey || usageServer != UsageServer(latest?.apiUrl) {
            // A pending response or cached dashboard belongs to the previous account/server.
            usageFetchGeneration &+= 1
            usageAccount &+= 1
            heldReadRecovery?.stop()
            heldReads = []
            endHeldSync()
            clearRangeCaches()
            activityTask?.cancel()
            activityTask = nil
            activityRange = nil
            lastActivityFilterItems = nil
            activity = nil
            lastFetchTime = nil
            hasLoadedUsageData = false
            isLoadingData = false
            hasAnyData = false
            loadedUsageRange = nil
            attemptedUsageRange = nil
            failedClassicRange = nil
            buckets = []
            usageNames = nil
            yearReview = nil
            // Picked from the previous account's terminals, tools, models and
            // projects. After `activityRange`, so this starts no read (#214).
            filters = FilterState()
        }
        config = latest
        isConfigured = latest?.apiKey != nil
        if !isConfigured {
            syncScheduler?.stop()
            syncScheduler = nil
            launchSyncTask?.cancel()
        }
        // The last successful sync time goes with an explicit reset.
        if latest == nil {
            lastSuccessfulSyncAt = nil
            quotaDefaults.removeObject(forKey: Self.lastSuccessfulSyncKey)
        }
    }

    /// Save the server selected by device authorization and start the scheduler.
    func configure(apiKey: String, server: UsageServer) {
        var cfg = loadConfig() ?? VibeUsageConfig()
        cfg.apiKey = apiKey
        cfg.apiUrl = server.baseURL
        saveConfig(cfg)

        let saved = loadConfig()
        applyConfig(saved, skinStorageScopeKnown: saved != nil)
        if isConfigured {
            startScheduler()
        }
    }

    // MARK: - Sync

    /// Both native footers start the independent quota reads while the CLI sync
    /// runs; with the quotas hidden there is only the sync.
    func updatePanelData() async {
        async let sync: Void = triggerSync()
        async let quotas: Void = refreshAllRateLimits()
        _ = await (sync, quotas)
    }

    /// `madeUp`: run once more after a sync held for the proxy (`holdSync`).
    func triggerSync(_ trigger: SyncRecord.Trigger = .manual, madeUp: Bool = false) async {
        guard isConfigured, syncStatus != .syncing else { return }
        syncStatus = .syncing
        endHeldSync()
        // Any sync, manual ones too, waits for a login launch's proxy. A reset
        // or relink in the meantime drops this one.
        let account = config?.apiKey
        await waitForLaunchNetwork()
        guard config?.apiKey == account else {
            await dropStaleSync(trigger)
            return
        }

        let startedAt = Date()
        let (result, outcome) = await runSync()
        // Reset or relinked while the CLI ran: the result belongs to the
        // previous account, so it is neither recorded nor shown.
        guard config?.apiKey == account else {
            await dropStaleSync(trigger)
            return
        }
        if let outcome {
            syncHistory.append(SyncRecord(
                startedAt: startedAt,
                duration: Date().timeIntervalSince(startedAt),
                trigger: trigger,
                result: outcome.result,
                reason: outcome.reason,
                httpStatus: outcome.httpStatus,
                exitCode: outcome.exitCode,
                launcherStage: outcome.launcherStage,
                cliFallback: outcome.cliFallback
            ))
            runtimeAvailable = outcome.reason != .runtimeMissing
        }

        switch result {
        case .success(let message):
            syncStatus = .success
            let finishedAt = Date()
            lastSyncTime = finishedAt
            lastSuccessfulSyncAt = finishedAt
            quotaDefaults.set(finishedAt, forKey: Self.lastSuccessfulSyncKey)
            lastSyncMessage = message
            if usesModernUsageRules {
                let current = currentQueryRange
                let cutoff = usageNow().addingTimeInterval(-60)
                usageCache.markStale(asOf: cutoff) { $0 != current }
                activityCache.markStale(asOf: cutoff) { $0.range != current }
            }
            await fetchUsageData()
            // Reset to idle after a delay
            try? await Task.sleep(for: .seconds(3))
            if syncStatus == .success {
                syncStatus = .idle
            }
        case .failure(let error):
            let message = error.localizedDescription
            if case .proxyUnresolved = error {
                syncStatus = .paused(message)
            } else {
                syncStatus = .error(message)
            }
            lastSyncMessage = message
            var unresolved = false
            if case .proxyUnresolved = error { unresolved = true }
            if unresolved || outcome?.gotNoAnswer == true {
                await holdSync(trigger, madeUp: madeUp, unresolved: unresolved)
            }
        }
    }

    /// The account changed under a sync (reset, relink). After a relink the
    /// new account is synced instead: its own launch sync returned at once
    /// while this one held the status. That run gets a task of its own — the
    /// stale run may be the launch task the relink cancelled, and a cancelled
    /// task would stop the new account's CLI too.
    private func dropStaleSync(_ trigger: SyncRecord.Trigger) async {
        syncStatus = .idle
        guard config?.apiKey != nil else { return }
        await Task { await self.triggerSync(trigger) }.value
    }

    // MARK: - Data Fetching

    private var usesFixtureDashboard: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["VIBE_USAGE_QUOTA_UI_TEST"] == "1"
        #else
        false
        #endif
    }

    private func clearRangeCaches() {
        usageCache.remove()
        activityCache.remove()
        modernActivityTask = nil
        cacheDay = nil
        lastPrefetchOpen = nil
    }

    func calendarDayDidChange() {
        guard usesModernUsageRules else {
            // Classic also offers Today. Drop its previous day's success
            // marker so the menu bar refreshes even if the buckets were empty.
            if case .from(let start) = loadedUsageRange, !Calendar.current.isDate(start, inSameDayAs: usageNow()) {
                loadedUsageRange = nil
            }
            return
        }
        if isPanelVisible {
            selectUsagePeriod(timeRange)
        } else {
            expireHourlyResults()
        }
    }

    private func expireHourlyResults() {
        guard usesModernUsageRules else { return }
        let today = Calendar.current.startOfDay(for: usageNow())
        defer { cacheDay = today }
        guard let cacheDay, cacheDay != today else { return }
        usageCache.remove { $0.isHourly }
        activityCache.remove { $0.range.isHourly }
        lastPrefetchOpen = nil
        if loadedUsageRange?.isHourly == true {
            loadedUsageRange = nil
            buckets = []
            hasAnyData = false
            usageNames = nil
            usageReadsFinished &+= 1
        }
        if attemptedUsageRange?.isHourly == true {
            // A read started before skin selection can still be on the classic path.
            usageFetchGeneration &+= 1
            attemptedUsageRange = nil
            lastFetchTime = nil
            isLoadingData = false
        }
        if activityRange?.isHourly == true {
            activityTask?.cancel()
            activityTask = nil
            activityRange = nil
            modernActivityTask = nil
            lastActivityFilterItems = nil
            activity = nil
        }
    }

    /// Called by both modern period pickers. Paint a cached answer in the
    /// same update as the selection, even if its refresh will take a while.
    func selectUsagePeriod(_ period: TimeRange) {
        guard usesModernUsageRules else { return }
        timeRange = period
        guard !usesFixtureDashboard else { return }
        reloadConfig()
        guard let key = config?.apiKey else { return }
        expireHourlyResults()
        _ = readModernRange(currentQueryRange, key: key, reuseFor: 60, display: true)
    }

    private typealias DashboardReads = (usage: Task<Void, Never>?, activity: Task<Void, Never>?)

    private func readModernRange(_ range: UsageQueryRange, key: String, reuseFor interval: TimeInterval,
                                 display: Bool, onOpen: Bool = false) -> DashboardReads {
        let activity = readModernActivity(range, key: key, reuseFor: interval, display: display, onOpen: onOpen)
        let cached = usageCache[range]
        if display {
            usageFetchGeneration &+= 1
            attemptedUsageRange = range
            if let cached { showUsage(cached, for: range) }
        }
        let task = usageCache.read(range, reuseFor: interval, debounceFailure: onOpen, now: usageNow) {
            [server = usageServer, account = usageAccount] in
            await self.waitForLaunchNetwork()
            try Task.checkCancellation()
            let response: UsageResponse
            do {
                response = try await self.usageFetcher(server, key, range)
            } catch {
                self.noteHeldRead(.usage, error, account: account)
                throw error
            }
            self.noteReadArrived(.usage, range: range, account: account)
            self.noteYearReview(response, account: account)
            return response
        } finished: { [weak self] response in
            guard let self else { return }
            self.expireHourlyResults()
            guard self.currentQueryRange == range, self.attemptedUsageRange == range else { return }
            if let response { self.showUsage(response, for: range) }
            self.lastFetchTime = self.usageNow()
            self.isLoadingData = false
            self.hasLoadedUsageData = true
            self.usageReadsFinished &+= 1
        }
        if display { isLoadingData = task != nil && loadedUsageRange != range }
        return (task, activity)
    }

    private func showUsage(_ response: UsageResponse, for range: UsageQueryRange) {
        buckets = response.buckets
        hasAnyData = response.hasAnyData
        loadedUsageRange = range
        hasLoadedUsageData = true
        usageNames = response.names
    }

    private func readModernActivity(_ range: UsageQueryRange, key: String, reuseFor interval: TimeInterval,
                                    display: Bool, onOpen: Bool = false) -> Task<Void, Never>? {
        let filters = activityFilters
        let query = ActivityQuery(range: range, items: filters.activityQueryItems)
        if display { showCachedActivity(for: query) }
        let start = range.start(at: usageNow())
        let hourly = activityIsHourly(range)
        let task = activityCache.read(query, reuseFor: interval, debounceFailure: onOpen, now: usageNow) {
            [server = usageServer, account = usageAccount] in
            await self.waitForLaunchNetwork()
            try Task.checkCancellation()
            let coverageEnd = self.usageNow()
            let result: UsageActivity
            do {
                result = try await self.activityFetcher(server, key, range, filters, hourly)
            } catch {
                self.noteHeldRead(.activity, error, account: account)
                throw error
            }
            self.noteReadArrived(.activity, range: range, account: account)
            return ActivityReport(result, rangeStart: start, hourly: hourly, coverageEnd: coverageEnd)
        } finished: { [weak self] report in
            guard let self else { return }
            self.activityCacheRevision &+= 1
            self.expireHourlyResults()
            guard self.activityRange == range,
                  self.lastActivityFilterItems == query.items else { return }
            self.activity = report
            self.modernActivityTask = nil
        }
        if display { modernActivityTask = task }
        return task
    }

    private func showCachedActivity(for query: ActivityQuery) {
        activityTask?.cancel()
        activityTask = nil
        activity = activityCache[query]
        activityRange = query.range
        lastActivityFilterItems = query.items
    }

    private func openModernUsage() -> Task<Void, Never>? {
        guard !usesFixtureDashboard else { return nil }
        reloadConfig()
        guard let key = config?.apiKey else { return nil }
        expireHourlyResults()
        let now = usageNow()
        let account = usageAccount
        let shouldPrefetch = lastPrefetchOpen.map { now.timeIntervalSince($0) >= 60 } ?? true
        if shouldPrefetch { lastPrefetchOpen = now }
        let openedRange = currentQueryRange
        let reads = readModernRange(openedRange, key: key, reuseFor: 60, display: true, onOpen: true)
        return Task {
            await reads.usage?.value
            await reads.activity?.value
            if shouldPrefetch, usageCache.lastReadSucceeded(for: openedRange) {
                await prefetchQuickPeriods(openedAt: now, account: account)
            }
        }
    }

    private func prefetchQuickPeriods(openedAt: Date, account: UInt) async {
        // A click or filter change during the open may have selected a slower
        // request. Give that selection the same priority as the opening one.
        while lastPrefetchOpen == openedAt {
            let usage = usageCache.inFlight(for: currentQueryRange)
            let activity = modernActivityTask
            if usage == nil && activity == nil { break }
            await usage?.value
            await activity?.value
        }
        guard lastPrefetchOpen == openedAt, account == usageAccount, usesModernUsageRules else { return }
        reloadConfig()
        guard account == usageAccount, let key = config?.apiKey else { return }
        expireHourlyResults()
        let current = currentQueryRange
        guard usageCache.lastReadSucceeded(for: current) else { return }
        var pending: [DashboardReads] = []
        for period in UsageFilterSummary.quickPeriods {
            let range = queryRange(for: period, at: usageNow())
            guard range != current else { continue }
            let pair = readModernRange(range, key: key, reuseFor: 300, display: false)
            if pair.usage != nil || pair.activity != nil { pending.append(pair) }
            // A custom period leaves five shortcuts. Read at most four per open.
            if pending.count == 4 { break }
        }
        for pair in pending {
            await pair.usage?.value
            await pair.activity?.value
        }
    }

    func fetchUsageData() async {
        guard !usesFixtureDashboard else { return }
        reloadConfig()
        guard isConfigured, let apiKey = config?.apiKey else { return }
        if usesModernUsageRules {
            expireHourlyResults()
            let reads = readModernRange(currentQueryRange, key: apiKey, reuseFor: 0, display: true)
            await reads.usage?.value
            return
        }
        if cacheDay != nil { clearRangeCaches() }
        usageFetchGeneration &+= 1
        let generation = usageFetchGeneration
        let account = usageAccount
        let queryRange = currentQueryRange
        attemptedUsageRange = queryRange
        startActivityFetch(range: queryRange, key: apiKey)
        isLoadingData = true
        defer {
            // An older request may finish after the user selects a new range.
            // Only the newest request owns the loading state and freshness marker.
            if generation == usageFetchGeneration {
                lastFetchTime = Date()
                hasLoadedUsageData = true
                isLoadingData = false
                usageReadsFinished &+= 1
            }
        }

        do {
            await waitForLaunchNetwork()
            guard generation == usageFetchGeneration, !Task.isCancelled else { return }
            let response = try await usageFetcher(usageServer, apiKey, queryRange)
            noteReadArrived(.usage, range: queryRange, account: account)
            guard generation == usageFetchGeneration else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                failedClassicRange = nil
                buckets = response.buckets
                hasAnyData = response.hasAnyData
                loadedUsageRange = queryRange
                usageNames = response.names
                yearReview = response.yearReview
            }
        } catch {
            noteHeldRead(.usage, error, account: account)
            guard generation == usageFetchGeneration else { return }
            // Silently fail — dashboard shows stale data or empty state
            failedClassicRange = queryRange
            print("Failed to fetch usage data: \(error)")
        }
    }

    /// The modern panel counts the same tools and terminals for every metric.
    /// The server computes the union and accepts no model parameter.
    private var activityFilters: FilterState {
        guard usesModernUsageRules else { return filters }
        let effective = skinOwnsPanel ? skinUsageFilters : modernPanel.usageFilters(filters, enabled: quotaCardProviders)
        return FilterState(sources: effective.sources, hostnames: effective.hostnames)
    }

    /// The preview has no read of its own. Prefer the displayed report when its
    /// actual query matches, otherwise look up the manual selection in memory.
    var previewActivity: (report: ActivityReport?, loading: Bool) {
        let range = currentQueryRange
        let manual = FilterState(sources: filters.sources, hostnames: filters.hostnames)
        let query = ActivityQuery(range: range, items: manual.activityQueryItems)
        if activityRange == range, lastActivityFilterItems == query.items {
            return (activity, activity == nil && isLoadingActivity)
        }
        _ = activityCacheRevision
        let report = activityCache[query]
        return (report, report == nil && activityCache.inFlight(for: query) != nil)
    }

    /// Hour periods for today and the rolling day; in the new panel also for
    /// a single custom day, whose curve is drawn by the hour (#105). The
    /// classic chart keeps one day there, so its request is unchanged.
    func activityIsHourly(_ range: UsageQueryRange) -> Bool {
        range.isHourly || usesModernUsageRules && range.isSingleCustomDay
    }

    private func startActivityFetch(range: UsageQueryRange, key: String) {
        activityTask?.cancel()
        if modernActivityTask != nil {
            activityCache.remove()
            modernActivityTask = nil
        }
        let filters = activityFilters
        let items = filters.activityQueryItems
        if activityRange != range || lastActivityFilterItems != items { activity = nil }
        activityRange = range
        lastActivityFilterItems = items
        let start = range.start(at: Date())
        let hourly = activityIsHourly(range)
        activityTask = Task { [weak self, server = usageServer, account = usageAccount] in
            guard let self else { return }
            await self.waitForLaunchNetwork()
            guard !Task.isCancelled else { return }
            let coverageEnd = self.usageNow()
            var result: UsageActivity?
            do {
                result = try await self.activityFetcher(server, key, range, filters, hourly)
                self.noteReadArrived(.activity, range: range, account: account)
            } catch {
                self.noteHeldRead(.activity, error, account: account)
            }
            guard !Task.isCancelled else { return }
            // A failed refresh keeps this query's report, as cost and Tokens
            // keep theirs; a changed query already cleared it above (#313).
            if let result {
                self.activity = ActivityReport(result, rangeStart: start, hourly: hourly, coverageEnd: coverageEnd)
            }
            self.activityTask = nil
        }
    }

    /// Fetch dashboard data unless we already fetched within the last 60s.
    /// Used by popover open to avoid hammering /api/usage on rapid open/close.
    func fetchUsageDataIfNeeded() async {
        if usesModernUsageRules {
            await openModernUsage()?.value
            return
        }
        // Opening the panel during the eager launch fetch must not start the
        // same request again. Explicit range changes call fetchUsageData()
        // directly and are still allowed to supersede the in-flight request.
        let recentlyFetched = lastFetchTime.map { Date().timeIntervalSince($0) < 60 } ?? false
        if !isLoadingData && !recentlyFetched {
            await fetchUsageData()
        } else if activityRange == currentQueryRange && lastActivityFilterItems == nil {
            // Usage is still fresh after leaving a skin, but the classic
            // project or tool filter may need its own activity report.
            reloadActivityIfFiltersChanged()
        }
    }

    /// Legacy provider-specific entry point retained for Settings bindings and
    /// tests. New UI should use `setQuotaProductSelected`.
    func setCodexRateLimitEnabled(_ enabled: Bool) async {
        await setQuotaProductSelected(.codex, selected: enabled)
    }

    /// Toggle Claude quota monitoring. Read-only like Codex — nothing to
    /// install, so the preference flips immediately.
    func setClaudeRateLimitEnabled(_ enabled: Bool) async {
        await setQuotaProductSelected(.claudeCode, selected: enabled)
    }

    /// Update the main-panel product list. Selection order is display order and
    /// is persisted independently from shared CLI config. Manual selection is
    /// never gated by imperfect local discovery, and nothing is ever evicted:
    /// the card row scrolls, so every enabled product keeps its card.
    func setQuotaProductSelected(
        _ provider: ProviderRateLimit.Provider,
        selected: Bool
    ) async {
        let wasSelected = isQuotaProviderSelected(provider)
        guard wasSelected != selected else { return }
        if selected {
            guard canSelectQuotaProvider(provider) else { return }
        }

        let previousSelection = selectedQuotaProviders
        updateQuotaSelection(provider: provider, selected: selected)
        let removedProviders = previousSelection.filter { !selectedQuotaProviders.contains($0) }
        for removedProvider in removedProviders {
            rateLimitCoordinator?.cancelRefresh(for: removedProvider)
            removeRateLimit(for: removedProvider)
        }

        if selected {
            if rateLimitCoordinator == nil { startRateLimitCoordinator() }
            rateLimitCoordinator?.seedPlaceholder(for: provider)
            await refreshRateLimit(for: provider)
        }
    }

    func isQuotaProviderSelected(_ provider: ProviderRateLimit.Provider) -> Bool {
        selectedQuotaProviders.contains(provider)
    }

    /// Tab strip order: products whose monitoring is on, then the rest — each
    /// group in the user's persisted order. A product the user turns off keeps
    /// its tab (greyed, after the enabled ones) instead of vanishing, so the
    /// strip never reflows just because a toggle changed.
    var quotaTabOrder: [ProviderRateLimit.Provider] {
        let order = quotaProductOrder.isEmpty ? quotaProducts.map(\.provider) : quotaProductOrder
        let known = Set(quotaProducts.map(\.provider))
        let catalog = order.filter { known.contains($0) }
            + quotaProducts.map(\.provider).filter { !order.contains($0) }
        return catalog.filter { isQuotaProviderSelected($0) }
            + catalog.filter { !isQuotaProviderSelected($0) }
    }

    /// Products that own a card: the enabled ones, in strip order. A product
    /// whose monitoring is off has no card at all — its grey tab leads to
    /// Settings instead — so an all-off selection leaves the section at the
    /// icon row.
    var quotaCardProviders: [ProviderRateLimit.Provider] {
        quotaTabOrder.filter { isQuotaProviderSelected($0) }
    }

    /// "Enabled, but not producing quota data" — the amber dot on a tab. True
    /// only for a product the user opted into, whose last read settled on
    /// something other than `.ok`, and which is not mid-refresh (a spinner is
    /// not a problem). A product with no snapshot yet says nothing.
    func quotaTabShowsWarning(_ provider: ProviderRateLimit.Provider) -> Bool {
        quotaWarningSnapshot(for: provider) != nil
    }

    /// The Settings row describes the very same snapshot that lights the tab.
    func quotaWarningSnapshot(for provider: ProviderRateLimit.Provider) -> ProviderRateLimit? {
        guard isQuotaProviderSelected(provider),
              !isRateLimitRefreshing(provider),
              let snapshot = rateLimits.first(where: { $0.provider == provider }),
              // Hidden quotas are not read: 「未读取」 is then no problem to report.
              panelShowsQuotas || snapshot.fetchedAt != nil,
              // Numbers kept on screen while the egress check pauses the
              // read still warn: they are not being refreshed.
              snapshot.status != .ok || snapshot.liveFailure?.isNetworkPause == true
        else { return nil }
        return snapshot
    }

    /// Switch the visible card. Selecting a tab never changes a product's
    /// monitoring state — enabling stays an explicit action (`启用` on the card
    /// or the toggle in Settings).
    func selectQuotaTab(_ provider: ProviderRateLimit.Provider) {
        guard quotaTabOrder.contains(provider), provider != selectedQuotaTab else { return }
        selectedQuotaTab = provider
        QuotaSelectionPreferences.persistSelectedTab(provider, defaults: quotaDefaults)
    }

    /// Drag-and-drop reorder. `target == nil` means "dropped past the last
    /// tab", which lands at the end of the dragged product's *own* group.
    /// The persisted array is kept in render order (enabled products first), so
    /// a cross-group drop normalizes back into the dragged product's group —
    /// the "enabled first" rule wins over the drop, and reading the stored
    /// order back always reproduces the strip.
    func moveQuotaProduct(
        _ provider: ProviderRateLimit.Provider,
        before target: ProviderRateLimit.Provider?
    ) {
        guard provider != target else { return }
        var order = quotaTabOrder
        guard let from = order.firstIndex(of: provider) else { return }
        order.remove(at: from)

        let destination: Int
        if let target, let to = order.firstIndex(of: target) {
            destination = to
        } else {
            // "Past the last tab" means the end of the dragged product's own
            // group — the slot right after that group's last member. Searching
            // for the *first* member of the other group instead would insert a
            // grey product at the start of the grey group, the opposite of
            // dropping it last.
            let isEnabled = isQuotaProviderSelected(provider)
            let lastSameGroup = order.lastIndex { isQuotaProviderSelected($0) == isEnabled }
            destination = lastSameGroup.map { $0 + 1 } ?? order.count
        }
        order.insert(provider, at: destination)
        applyQuotaProductOrder(order)
    }

    private func applyQuotaProductOrder(_ order: [ProviderRateLimit.Provider]) {
        quotaProductOrder = order
        QuotaSelectionPreferences.persistOrder(order, defaults: quotaDefaults)
    }

    func isRateLimitRefreshing(_ provider: ProviderRateLimit.Provider) -> Bool {
        switch provider {
        case .codex: return isCodexRateLimitRefreshing
        case .claudeCode: return isClaudeRateLimitRefreshing
        case .kimiCode, .zCode, .grok, .cursor, .antigravity: return cliQuotaRefreshingProviders.contains(provider)
        case .opencodeGo: return isOpenCodeGoRateLimitRefreshing
        }
    }

    func canSelectQuotaProvider(_ provider: ProviderRateLimit.Provider) -> Bool {
        if isQuotaProviderSelected(provider) { return true }
        // Discovery decides the first-launch defaults and the status copy, not
        // whether an explicit user click is accepted. This also gives users a
        // manual escape hatch when a tool lives in a non-standard directory.
        return quotaProducts.contains(where: { $0.provider == provider })
    }

    func quotaProductStatusText(_ product: QuotaProduct) -> String {
        guard product.provider == .zCode, product.availability == .ready else {
            return product.statusText
        }
        if !product.isDetected { return zCodeAPIKeyConfigured ? "未检测到 · API Key 已配置" : "未检测到" }
        return zCodeAPIKeyConfigured
            ? "已检测 · \(zCodeQuotaRegion.displayName) 已配置"
            : "需配置 \(zCodeQuotaRegion.apiKeyName)"
    }

    func zCodeAPIKeyForQuotaFetch() -> String? {
        try? zCodeAPIKeyStore.load(for: zCodeQuotaRegion)
    }

    func storeZCodeAPIKey(_ value: String?) throws {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        try zCodeAPIKeyStore.store(trimmed.isEmpty ? nil : trimmed, for: zCodeQuotaRegion)
        // A saved value identifies the account behind every ZCode snapshot.
        // Never retain or publish work from the previous Key after replacement.
        rateLimitCoordinator?.zCodeCredentialContextDidChange()
        removeRateLimit(for: .zCode)
        zCodeAPIKeyConfigured = !trimmed.isEmpty
        if trimmed.isEmpty, isQuotaProviderSelected(.zCode) {
            updateQuotaSelection(provider: .zCode, selected: false)
        }
    }

    /// Arriving in Settings on the Cursor row opens its sign-in block only
    /// when a sign-in is what is missing: the last Cursor read said so, or the
    /// sign-in Vibe Usage keeps has ended. Users whose own Cursor login still
    /// reads are not pushed toward signing in.
    var cursorSignInNeeded: Bool {
        guard cursorLogin.isAvailable else { return false }
        if cursorLogin.phase.isExpired { return true }
        guard cursorLogin.phase == .signedOut else { return false }
        return rateLimits.first(where: { $0.provider == .cursor })?.liveFailure?.isCursorSignIn == true
    }

    /// The user signed in to Cursor in Settings, or out: the Cursor card's
    /// numbers belonged to the previous state, so it is read again; a new
    /// sign-in also syncs at once so Cursor's paused history fills in.
    func cursorSignInDidChange(signedIn: Bool) async {
        rateLimitCoordinator?.cursorCredentialContextDidChange()
        removeRateLimit(for: .cursor)
        if signedIn, isConfigured {
            Task { await self.triggerSync() }
        }
        guard isQuotaProviderSelected(.cursor) else { return }
        rateLimitCoordinator?.seedPlaceholder(for: .cursor)
        await refreshRateLimit(for: .cursor)
    }

    /// Switches the ZCode account region without moving or sharing secrets
    /// between regional Keychain items. A configured target refreshes in place;
    /// an unconfigured target releases its selection slot until a key is saved.
    func setZCodeQuotaRegion(_ region: ZCodeQuotaRegion) async {
        guard region != zCodeQuotaRegion else { return }
        let wasSelected = isQuotaProviderSelected(.zCode)
        rateLimitCoordinator?.zCodeCredentialContextDidChange()
        removeRateLimit(for: .zCode)

        zCodeQuotaRegion = region
        quotaDefaults.set(region.rawValue, forKey: ZCodeQuotaRegion.defaultsKey)
        zCodeAPIKeyConfigured = (try? zCodeAPIKeyStore.load(for: region)) != nil

        if wasSelected, !zCodeAPIKeyConfigured {
            updateQuotaSelection(provider: .zCode, selected: false)
        } else if wasSelected {
            rateLimitCoordinator?.seedPlaceholder(for: .zCode)
            await refreshRateLimit(for: .zCode)
        }
    }

    /// Re-run only the local filesystem checks. Newly found products are never
    /// added to the user's selection automatically after initialization.
    func rediscoverQuotaProducts() {
        quotaProducts = QuotaProductRegistry.discover()
        #if DEBUG || VIBE_USAGE_EXTERNAL_TEST
        TestDiagnosticLog.recordQuotaProductsDiscovered(
            quotaProducts.filter(\.isDetected).map(\.provider)
        )
        #endif
    }

    /// Refresh Codex rate limits unconditionally. Safe — no keychain prompts.
    /// Used by the manual "更新数据" / retry paths.
    func refreshCodexRateLimit() async {
        guard codexRateLimitEnabled else { return }
        await rateLimitCoordinator?.refreshCodex()
    }

    /// Refresh exactly one provider. Card-level retry routes through this
    /// provider-keyed command so adding another provider does not require a new
    /// view-facing AppState method or duplicated retry logic.
    func refreshRateLimit(for provider: ProviderRateLimit.Provider) async {
        switch provider {
        case .codex:
            guard codexRateLimitEnabled else { return }
            await rateLimitCoordinator?.refreshCodex()
        case .claudeCode:
            guard claudeRateLimitEnabled else { return }
            await rateLimitCoordinator?.refreshClaude()
        case .kimiCode, .zCode, .grok, .cursor, .antigravity:
            guard isQuotaProviderSelected(provider) else { return }
            await rateLimitCoordinator?.refreshCLIProviders([provider])
        case .opencodeGo:
            guard isQuotaProviderSelected(provider) else { return }
            await rateLimitCoordinator?.refreshOpenCodeGo()
        }
    }

    /// Refresh Codex rate limits only if the last fetch was over a minute ago.
    /// Used by popover-open so toggling the menu bar doesn't re-walk the
    /// Codex session tree on every click.
    func refreshCodexRateLimitIfNeeded() async {
        guard codexRateLimitEnabled else { return }
        await rateLimitCoordinator?.refreshCodexIfNeeded()
    }

    /// Refresh Claude rate limits on popover-open (debounced). Prompt-free: the
    /// probe delegates to a Claude Code binary, which reads its own credentials.
    func refreshClaudeRateLimitIfNeeded() async {
        guard claudeRateLimitEnabled else { return }
        await rateLimitCoordinator?.refreshClaudeIfNeeded()
    }

    /// Refresh every enabled product, unless the panel hides them. Prompt-free:
    /// Codex hits the zero-quota usage endpoint with the CLI's own token, Claude
    /// reads the local cache then delegates the live read to Claude Code. Safe
    /// to call from the global user-initiated refresh path.
    func refreshAllRateLimits() async {
        guard panelShowsQuotas else { return }
        await rateLimitCoordinator?.refreshAll()
    }

    /// Popover-open path for all selected products. Today the coordinator owns
    /// native Codex/Claude adapters; its generic boundary prevents views from
    /// learning that implementation detail.
    func refreshSelectedRateLimitsIfNeeded() async {
        guard panelShowsQuotas else { return }
        await rateLimitCoordinator?.refreshSelectedIfNeeded()
    }

    /// The new panel's 「刷新额度」: quotas only, never a usage sync. While any
    /// read in the scope is still running (the button spins) a click does
    /// nothing: on 概览 a second `refreshAll()` would read again the
    /// providers that already answered.
    func refreshQuotas(_ scope: QuotaRefreshScope) async {
        guard !isRefreshingQuotas(scope) else { return }
        switch scope {
        case .all: await refreshAllRateLimits()
        case .one(let provider): await refreshRateLimit(for: provider)
        }
    }

    /// Spinner state of 「刷新额度」 for that scope.
    func isRefreshingQuotas(_ scope: QuotaRefreshScope) -> Bool {
        switch scope {
        case .all: quotaCardProviders.contains(where: isRateLimitRefreshing)
        case .one(let provider): isRateLimitRefreshing(provider)
        }
    }

    /// A real open of the menu-bar panel (both styles). Puts the new panel
    /// back on 概览, then does what an open always did: fetch usage unless it
    /// is under a minute old, and read the selected quotas on their usual
    /// interval — never a forced quota read or a sync. The returned task ends
    /// when both reads have; callers may ignore it.
    @discardableResult
    func panelWillOpen() -> Task<Void, Never> {
        modernPanel.panelDidOpen()
        let usage = readForOpenPanel()
        // The coordinator applies a per-provider interval, so rapid
        // open/close stays cheap.
        let quotas = Task { await refreshSelectedRateLimitsIfNeeded() }
        rateLimitPanelVisibilityChanged(visible: true)
        return Task {
            await usage?.value
            await quotas.value
        }
    }

    /// The usage and active-time reads an open makes (debounced as usual).
    private func readForOpenPanel() -> Task<Void, Never>? {
        usesModernUsageRules ? openModernUsage() : Task { await fetchUsageDataIfNeeded() }
    }

    /// The menu-bar panel opened or closed. Quota reads in flight go on: the
    /// next open shows their answer.
    func rateLimitPanelVisibilityChanged(visible: Bool) {
        isPanelVisible = visible
    }

    /// Quitting stops the quota reads and the processes they started.
    func cancelRateLimitRefreshes() {
        rateLimitCoordinator?.cancelAllRefreshes()
    }

    #if DEBUG
    /// Two buckets in the current hour totalling $230.20 and 364.1M Token.
    /// Debug-only preview data behind `VIBE_USAGE_SAMPLE_USAGE`.
    static func sampleUsageBuckets(now: Date = Date()) -> [UsageBucket] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let hour = calendar.dateInterval(of: .hour, for: now)?.start ?? now
        let start = ISO8601DateFormatter().string(from: hour)
        return [
            UsageBucket(
                source: "claude-code", model: "claude-opus-5-5", project: "vibe-usage-app", hostname: "preview",
                bucketStart: start, inputTokens: 2_100_000, outputTokens: 900_000,
                cacheCreation5mTokens: 0, cacheCreation1hTokens: 0,
                cachedInputTokens: 260_000_000, reasoningOutputTokens: 0, totalTokens: 263_000_000, estimatedCost: 180.15
            ),
            UsageBucket(
                source: "codex", model: "gpt-6.2-sol", project: "vibe-usage", hostname: "preview",
                bucketStart: start, inputTokens: 1_500_000, outputTokens: 600_000,
                cacheCreation5mTokens: 0, cacheCreation1hTokens: 0,
                cachedInputTokens: 99_000_000, reasoningOutputTokens: 0, totalTokens: 101_100_000, estimatedCost: 50.05
            ),
        ]
    }
    #endif

    // MARK: - Private

    private func removeRateLimit(for provider: ProviderRateLimit.Provider) {
        rateLimits.removeAll { $0.provider == provider }
    }

    private func updateQuotaSelection(
        provider: ProviderRateLimit.Provider,
        selected: Bool
    ) {
        let next = QuotaSelectionPreferences.updating(
            selectedQuotaProviders,
            provider: provider,
            selected: selected
        )
        guard next != selectedQuotaProviders else { return }
        selectedQuotaProviders = next
        QuotaSelectionPreferences.persist(next, defaults: quotaDefaults)
        quotaDefaults.set(true, forKey: QuotaSelectionPreferences.initializedKey)
        #if DEBUG || VIBE_USAGE_EXTERNAL_TEST
        TestDiagnosticLog.recordQuotaSelectionChanged(next)
        #endif
    }

    func startRateLimitCoordinator() {
        let coord = makeRateLimitCoordinator(self)
        coord.seedPlaceholders()
        self.rateLimitCoordinator = coord
    }

    /// Set by the app delegate for a login-item launch (`LoginLaunch`), before
    /// `initialize()`: network reads then wait for the user's proxy.
    var launchWaitsForProxy = false
    /// That wait, started once by `initialize()`; nil for any other launch.
    @ObservationIgnored var launchProxyWait: Task<Void, Never>?

    /// Returns once a login launch's proxy is up or its wait ran out; at once
    /// for any other launch. Sync, dashboard and live quota reads share it.
    /// After it the dashboard's reads are never sent on an unsure route: they
    /// are held (`noteHeldRead`) until the route can be followed.
    func waitForLaunchNetwork() async {
        await launchProxyWait?.value
    }

    // MARK: - Reads held for the route (#146)

    /// Whether the route to `server` can be followed right now: direct, or a
    /// proxy that answers (`SystemProxy.followableRoutes`). A seam for tests.
    @ObservationIgnored var serverRouteIsReady: @MainActor (UsageServer) async -> Bool = { server in
        guard let url = server.url(for: "api/usage") else { return true }
        return await SystemProxy.followableRoutes(for: [url], routes: SystemProxy.serverRoutes) != nil
    }
    /// Whether that route is a proxy that answers: what a held sync waits
    /// for (`holdSync`). A seam for tests.
    @ObservationIgnored var serverProxyIsReady: @MainActor (UsageServer) async -> Bool = { server in
        guard let url = server.url(for: "api/usage"),
              let route = await SystemProxy.followableRoutes(for: [url], routes: SystemProxy.serverRoutes)?.first
        else { return false }
        return route != .direct
    }
    /// The waits between those checks (tests: no real time).
    @ObservationIgnored lazy var routeRecoveryTiming: RouteRecovery.Timing = .live
    /// Runs only while a dashboard read is held. Several held reads (usage,
    /// active time, prefetches) make one re-read of the selected period. An
    /// account or server change (reset, relink) stops it, and so does the
    /// selected period's usage and active time arriving by another way (a
    /// refresh, an open, a sync) before it checks again.
    @ObservationIgnored private var heldReadRecovery: RouteRecovery?
    /// The kinds of read held since the last answer of the selected period.
    @ObservationIgnored private var heldReads: Set<DashboardRead> = []

    /// A dashboard read (usage or active time) ended. When it was held
    /// because the route to the server could not be followed, nothing was
    /// sent: read again, once, when it can. The panel shows what it shows for
    /// any failed read meanwhile (figures kept, else 「—」), with no spinner.
    private func noteHeldRead(_ kind: DashboardRead, _ error: any Error, account: UInt) {
        guard error is SystemProxy.RouteNotReady, account == usageAccount, isConfigured else { return }
        heldReads.insert(kind)
        let recovery = heldReadRecovery ?? RouteRecovery(timing: routeRecoveryTiming) { [weak self] in
            guard let self else { return false }
            return await self.serverRouteIsReady(self.usageServer)
        } onReady: { [weak self] in
            guard let self, self.isConfigured else { return }
            Task { await self.fetchUsageData() }
        }
        heldReadRecovery = recovery
        recovery.start()
    }

    /// The server answered a read of the selected period: that kind is no
    /// longer owed. Once neither is, a recovery still waiting is not needed.
    private func noteReadArrived(_ kind: DashboardRead, range: UsageQueryRange, account: UInt) {
        guard account == usageAccount, range == currentQueryRange else { return }
        heldReads.remove(kind)
        if heldReads.isEmpty { heldReadRecovery?.stop() }
    }

    /// Whether a held dashboard read waits for the route.
    var isWaitingForServerRoute: Bool { heldReadRecovery?.isWaiting ?? false }

    /// Runs only while a sync is held.
    @ObservationIgnored private var heldSyncRecovery: RouteRecovery?
    @ObservationIgnored private var heldSyncID = 0

    /// The next sync of any kind and an account or server change end the wait,
    /// also one whose route is still being checked (`holdSync`).
    private func endHeldSync() {
        heldSyncID &+= 1
        heldSyncRecovery?.stop()
    }

    /// A sync got no answer. When the user's proxy is why (the route to the
    /// server cannot be followed), sync once more as soon as that route is a
    /// proxy that answers, instead of at the next 30-minute tick (#312). A
    /// direct route does not end the wait: a proxy client that restarts takes
    /// the system proxy away for a moment, and a whole sync started then would
    /// send the Cursor read, which carries the user's login, without the proxy.
    /// Over a route that can be followed, direct included, the server itself
    /// did not answer: left to that tick. A run that had only the closed port
    /// to go to (`unresolved`) is held without asking, since its proxy may be
    /// back by now — but a made-up one is asked about like any other, so one
    /// that keeps failing does not start the next. The sync itself goes through
    /// the same route decision as any other.
    private func holdSync(_ trigger: SyncRecord.Trigger, madeUp: Bool, unresolved: Bool) async {
        let id = heldSyncID
        if madeUp || !unresolved, await serverRouteIsReady(usageServer) { return }
        guard id == heldSyncID else { return }
        let recovery = RouteRecovery(timing: routeRecoveryTiming) { [weak self] in
            guard let self else { return false }
            return await self.serverProxyIsReady(self.usageServer)
        } onReady: { [weak self] in
            guard let self else { return }
            Task { if id == self.heldSyncID { await self.triggerSync(trigger, madeUp: true) } }
        }
        heldSyncRecovery = recovery
        recovery.start()
    }

    /// Whether a held sync waits for the route.
    var isSyncWaitingForServerRoute: Bool { heldSyncRecovery?.isWaiting ?? false }

    /// The URL whose route decides whether the user's proxy is up: the server
    /// the CLI syncs to.
    nonisolated static func launchProbeURL(apiURL: String? = ConfigManager.load()?.apiUrl) -> URL {
        UsageServer(apiURL).siteURL ?? URL(string: AppConfig.defaultApiUrl)!
    }
    /// The launch sync, cancelled when the scheduler is started again
    /// (relink) or the configuration is reset.
    private var launchSyncTask: Task<Void, Never>?

    private func startScheduler() {
        syncScheduler = SyncScheduler(interval: scheduledSyncInterval) { [weak self] in
            await self?.triggerSync(.scheduled)
        }
        syncScheduler?.start()

        // Start the dashboard in parallel with sync. Both wait for a login
        // launch's proxy, but the menu bar need not wait for the CLI subprocess.
        Task { await fetchUsageData() }
        // Run the full sync (CLI upload + fetch) in parallel as the background
        // pipeline; a login launch waits for the user's proxy first.
        launchSyncTask?.cancel()
        launchSyncTask = Task {
            await waitForLaunchNetwork()
            guard !Task.isCancelled else { return }
            await triggerSync(.launch)
        }
    }

    // MARK: - Diagnostics

    static let syncInterval: TimeInterval = 1800

    /// Whether the 30-minute timer is running (it starts once a Key exists).
    var isSyncSchedulerRunning: Bool { syncScheduler != nil }

    /// The app's own record of recent syncs, newest first (at most 10).
    var syncHistory: SyncHistoryStore { SyncHistoryStore(defaults: quotaDefaults) }
}

// MARK: - Settings appearance thumbnail sample

extension AppState {
    /// Seed the native panel directly. No account, startup, discovery or fetch is
    /// needed to draw it. Both palettes use the same readings at the same instant.
    convenience init(thumbnail sample: AppearancePanelSample, style: InterfaceStyle, defaults: UserDefaults) {
        self.init(loadConfig: { nil },
                  usageFetcher: { _, _, _ in throw CancellationError() },
                  activityFetcher: { _, _, _, _, _ in throw CancellationError() },
                  quotaDefaults: defaults, quotaProductDiscoverer: { [] },
                  cursorLogin: CursorLogin(), interfaceStyle: InterfaceStylePreference(previewing: style),
                  notificationCenter: NotificationCenter())

        rateLimits = sample.quotas
        selectedQuotaProviders = sample.quotas.map(\.provider)
        quotaProductOrder = selectedQuotaProviders
        selectedQuotaTab = .claudeCode
        buckets = sample.buckets
        activity = sample.activity
        usageNow = { sample.now }
        loadedUsageRange = currentQueryRange
        attemptedUsageRange = loadedUsageRange
        hasAnyData = true
        hasLoadedUsageData = true
        isConfigured = true
    }
}
