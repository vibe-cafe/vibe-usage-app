import AppKit
import Foundation
import SwiftUI
import Testing
@testable import VibeUsage

/// The new panel's shell: navigation reset, usage and quota updates,
/// the height rule, the footer's sync label and the bundled fonts.
/// Isolated preferences, fake quota readers and a fake sync: nothing here reads
/// a real account, config or Keychain item, or starts the CLI.
struct ModernPanelTests {
    // MARK: Navigation

    @Test @MainActor
    func realOpenReturnsToOverviewAndKeepsTheUsageMetric() {
        let state = ModernPanelState()
        state.selectedSubscription = .claudeCode
        state.hero = .token
        state.detailsExpanded = true

        state.panelDidOpen()

        #expect(state.selectedSubscription == nil)
        #expect(state.hero == .token)
        #expect(state.detailsExpanded == false)
    }

    @Test @MainActor
    func recentUsageMetricSurvivesRelaunch() async {
        let domain = TestPreferences.makeDomain("RecentUsageMetric")
        defer { TestPreferences.remove(domain) }
        let style = InterfaceStylePreference(domain: domain, rollout: .externalTest)
        func makeAppState() -> AppState {
            AppState(loadConfig: { nil }, quotaDefaults: UserDefaults(suiteName: domain)!, interfaceStyle: style)
        }

        let state = makeAppState()
        #expect(state.modernPanel.hero == .cost)

        for metric in [RecentUsageMetric.token, .cached, .activeTime, .cost] {
            state.modernPanel.clickFigure(metric)
            await state.panelWillOpen().value
            #expect(state.modernPanel.hero == metric)
            let relaunched = makeAppState()
            await relaunched.panelWillOpen().value
            #expect(relaunched.modernPanel.hero == metric)
        }
    }

    @Test @MainActor
    func clickingCacheAfterRestoringAnOldMetricPreservesTheTokenUnit() {
        let domain = TestPreferences.makeDomain("LegacyRecentUsageMetric")
        defer { TestPreferences.remove(domain) }
        let defaults = UserDefaults(suiteName: domain)!
        for (saved, metric) in [("费用", RecentUsageMetric.cost), ("Token", .token), ("活跃", .activeTime)] {
            defaults.set(saved, forKey: "recentUsageMetric")
            let panel = ModernPanelState(defaults: defaults)
            #expect(panel.hero == metric)
            panel.clickFigure(.cached)
            #expect(panel.hero == .cached)
            panel.clickFigure(.cached)
            #expect(!panel.usage.usesChineseTokens)
            #expect(ModernPanelState(defaults: defaults).hero == .cached)
        }
    }

    @Test @MainActor
    func refreshAlwaysReadsAllEnabledSubscriptions() {
        let state = ModernPanelState()
        #expect(state.quotaRefreshScope(enabled: []) == nil)
        // Refresh also covers the single, non-filtering row.
        #expect(state.quotaRefreshScope(enabled: [.cursor]) == .all)
        #expect(state.quotaRefreshScope(enabled: [.codex, .claudeCode]) == .all)

        state.selectedSubscription = .claudeCode
        #expect(state.quotaRefreshScope(enabled: [.codex, .claudeCode]) == .all)
        // A selection whose product was turned off falls back to 概览.
        #expect(state.quotaRefreshScope(enabled: [.codex, .grok]) == .all)
        #expect(state.focusedSubscription(enabled: [.codex, .grok]) == nil)
    }

    @Test @MainActor
    func selectingARowFiltersUntilSelectedAgainAndALoneRowDoesNothing() {
        let state = ModernPanelState()
        let enabled: [ProviderRateLimit.Provider] = [.codex, .grok]
        var changes = 0
        state.onSubscriptionSelection = { changes += 1 }
        state.toggleSubscription(.codex, enabled: enabled)
        #expect(state.focusedSubscription(enabled: enabled) == .codex)
        state.toggleSubscription(.grok, enabled: enabled)
        #expect(state.focusedSubscription(enabled: enabled) == .grok)
        state.toggleSubscription(.grok, enabled: enabled)
        #expect(state.selectedSubscription == nil)
        state.toggleSubscription(.codex, enabled: [.codex])
        #expect(state.selectedSubscription == nil && changes == 3)
    }

    @Test @MainActor
    func recoveryIsAnIndependentAccessibilityButton() async throws {
        _ = NSApplication.shared
        let snapshot = ProviderRateLimit(provider: .cursor, status: .noData, liveFailure: .signInExpired)
        let panel = QuotaPanelDisplay(snapshots: [snapshot], enabled: [.cursor], selected: nil, now: Date())
        let row = panel.overview.rows[0]
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 464, height: 40),
                              styleMask: .borderless, backing: .buffered, defer: false)
        // SwiftUI nodes implement the AppKit selectors without declaring NSAccessibilityProtocol.
        func buttonLabels(_ element: AnyObject) -> [String] {
            if element.accessibilityRole?() == .button {
                return [element.accessibilityLabel?(), element.accessibilityTitle?()].compactMap { $0 }
            }
            return (element.accessibilityChildren?() ?? []).flatMap { buttonLabels($0 as AnyObject) }
        }
        for selectable in [false, true] {
            let content = ModernQuotaRow(row: row, gap: 7, selectable: selectable, fix: {}) {}
                .environment(\.accessibilityEnabled, true)
            let host = NSHostingView(rootView: content)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            _ = host.accessibilityChildren()
            try await Task.sleep(for: .milliseconds(50))
            host.displayIfNeeded()
            let labels = buttonLabels(host)
            #expect(labels.contains("Cursor，去登录"))
            #expect(labels.contains(ModernQuotaRow.accessibilityLabel(for: row)) == selectable)
        }
        // A sign-in in the vendor's own app has no button: the row says where (#287).
        let claude = QuotaPanelDisplay(snapshots: [ProviderRateLimit(provider: .claudeCode, status: .unauthorized,
                                                                     liveFailure: .credentialsRejected)],
                                       enabled: [.claudeCode], selected: nil, now: Date()).overview.rows[0]
        let content = ModernQuotaRow(row: claude, gap: 7, selectable: true, fix: {}) {}
            .environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: content)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        _ = host.accessibilityChildren()
        try await Task.sleep(for: .milliseconds(50))
        host.displayIfNeeded()
        #expect(buttonLabels(host) == ["Claude，在 Claude Code 里重新登录"])
    }

    @Test @MainActor
    func quotaSectionVisibilityPersistsWithoutDisablingSubscriptions() {
        let domain = TestPreferences.makeDomain("QuotaSectionVisibility")
        defer { TestPreferences.remove(domain) }
        let defaults = UserDefaults(suiteName: domain)!
        let style = InterfaceStylePreference(domain: domain, rollout: .externalTest)
        let state = AppState(loadConfig: { nil }, quotaDefaults: defaults, interfaceStyle: style)
        let providers = state.selectedQuotaProviders

        #expect(state.showQuotaSection)
        state.modernPanel.selectedSubscription = .claudeCode
        state.showQuotaSection = false

        #expect(state.selectedQuotaProviders == providers)
        #expect(state.modernPanel.selectedSubscription == nil)

        let restarted = AppState(loadConfig: { nil }, quotaDefaults: defaults, interfaceStyle: style)
        #expect(!restarted.showQuotaSection)
        restarted.showQuotaSection = true
        #expect(AppState(loadConfig: { nil }, quotaDefaults: defaults, interfaceStyle: style).showQuotaSection)
    }

    // MARK: Height

    @Test func panelFollowsContentUntilTheScreenLimit() {
        #expect(ModernPanelHeight.panel(content: 392, chrome: 124, maxHeight: 900) == 516)
        #expect(ModernPanelHeight.middle(content: 392, chrome: 124, maxHeight: 900) == 392)
        // Expanded past the screen: header and footer stay, the middle scrolls.
        #expect(ModernPanelHeight.panel(content: 912, chrome: 124, maxHeight: 800) == 800)
        #expect(ModernPanelHeight.middle(content: 912, chrome: 124, maxHeight: 800) == 676)
        #expect(ModernPanelHeight.middle(content: 912, chrome: 124, maxHeight: 100) == 0)
    }

    @Test func maxHeightKeepsTheTopUnderTheIcon() {
        let visible = NSRect(x: 0, y: 80, width: 1_440, height: 820)  // Dock below
        let anchor = NSRect(x: 1_300, y: 900, width: 24, height: 23)
        let maxHeight = MenuBarPanelGeometry.maxHeight(
            anchorFrame: anchor, visibleFrame: visible, topGap: 6, bottomInset: 8
        )
        #expect(maxHeight == CGFloat(900 - 6 - 80 - 8))

        // A panel of exactly that height is placed with its top at the
        // usual spot, so a taller content never pushes the top up.
        let point = MenuBarPanelGeometry.topLeftPoint(
            anchorFrame: anchor, panelSize: NSSize(width: 520, height: maxHeight),
            visibleFrame: visible, topGap: 6, edgeInset: 8
        )
        #expect(point.y == 894)
    }

    // MARK: Footer label

    @Test @MainActor
    func closingDuringSyncStopsSpinnerFramesUntilReopen() async {
        let domain = TestPreferences.makeDomain("PanelSpinner")
        defer { TestPreferences.remove(domain) }
        let state = AppState(loadConfig: { nil }, quotaDefaults: UserDefaults(suiteName: domain)!,
                             interfaceStyle: InterfaceStylePreference(domain: domain, rollout: .externalTest))
        state.syncStatus = .syncing

        func schedulesAnotherFrame() -> Bool {
            var frames = state.panelSpinnerSchedule.entries(from: Date(), mode: .normal)
            return frames.next() != nil
        }
        await state.panelWillOpen().value
        #expect(schedulesAnotherFrame())
        state.rateLimitPanelVisibilityChanged(visible: false)
        #expect(!schedulesAnotherFrame())
        #expect(state.syncStatus == .syncing)
        await state.panelWillOpen().value
        #expect(schedulesAnotherFrame())
    }

    @Test func syncLabelStates() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(ModernSyncLabel.make(status: .syncing, lastSuccess: nil, now: now) == .syncing(lastSuccess: nil))
        #expect(
            ModernSyncLabel.make(status: .syncing, lastSuccess: now.addingTimeInterval(-26 * 60), now: now)
                == .syncing(lastSuccess: "26 分钟前")
        )
        #expect(ModernSyncLabel.make(status: .idle, lastSuccess: nil, now: now) == .never)
        #expect(
            ModernSyncLabel.make(status: .idle, lastSuccess: now.addingTimeInterval(-26 * 60), now: now)
                == .synced("26 分钟前")
        )
        #expect(
            ModernSyncLabel.make(status: .success, lastSuccess: now.addingTimeInterval(-10), now: now)
                == .synced("刚刚")
        )
        let failure = "同步失败: 连不上服务器\nat fetch (node:internal)"
        #expect(
            ModernSyncLabel.make(status: .error(failure), lastSuccess: now, now: now)
                == .failed(reason: "连不上服务器", detail: failure)
        )
        #expect(
            ModernSyncLabel.make(status: .error("同步超时"), lastSuccess: nil, now: now)
                == .failed(reason: "同步超时", detail: "同步超时")
        )
        #expect(
            ModernSyncLabel.make(status: .paused("系统代理没响应，已暂停同步"), lastSuccess: now, now: now)
                == .paused("系统代理没响应，已暂停同步")
        )
    }

    @Test @MainActor
    func footerAccessibilityFollowsSyncAndLinkState() async throws {
        _ = NSApplication.shared
        let fixture = PanelFixture(PanelScene(id: "footer-accessibility"))
        defer { fixture.tearDown() }
        let host = NSHostingView(rootView: ModernFooterBar()
            .environment(fixture.state)
            .environment(\.accessibilityEnabled, true)
            .frame(width: 520))
        let window = NSWindow(contentRect: CGRect(x: -2000, y: -2000, width: 520, height: 38),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        func elements(_ node: AnyObject) -> [AnyObject] {
            [node] + (node.accessibilityChildren?() ?? []).flatMap { elements($0 as AnyObject) }
        }
        func check(_ status: String?, buttons: [String], updateEnabled: Bool = true) async throws {
            host.layoutSubtreeIfNeeded()
            _ = host.accessibilityChildren()
            try await Task.sleep(for: .milliseconds(50))
            host.displayIfNeeded()
            let nodes = elements(host)
            let actions = nodes.filter { $0.accessibilityRole?() == .button }
            func name(_ node: AnyObject) -> String {
                node.accessibilityLabel?() ?? node.accessibilityTitle?() ?? ""
            }
            #expect(actions.map(name) == buttons)
            if buttons.count == 2 { #expect(actions.first?.isAccessibilityEnabled?() == updateEnabled) }
            let descriptions = nodes.filter { $0.accessibilityRole?() != .button }.map { node in
                let value: String? = node.accessibilityValue?()
                return [name(node), value ?? ""].joined(separator: " ")
            }
            if let status {
                #expect(descriptions.contains { $0.contains(status) })
            } else {
                #expect(descriptions.allSatisfy { !$0.contains("同步") })
            }
        }
        let quit = "退出 \(AppConfig.displayName)"
        try await check("上次同步 26 分钟前", buttons: ["更新数据", quit])
        fixture.state.syncStatus = .syncing
        try await check("同步中 · 上次同步 26 分钟前", buttons: ["更新数据", quit], updateEnabled: false)
        fixture.state.syncStatus = .error("同步失败: 连不上服务器")
        try await check("连不上服务器", buttons: ["重试更新", quit])
        fixture.state.applyConfig(nil)
        try await check(nil, buttons: [quit])
    }

    // MARK: Last successful sync

    @Test @MainActor
    func lastSuccessfulSyncSurvivesARestartAndGoesWithAReset() async throws {
        let (defaults, suite) = isolatedDefaults()
        defer { TestPreferences.remove(suite) }
        let config = VibeUsageConfig(apiKey: "fixture", apiUrl: "https://example.test")
        let state = AppState(
            initialConfig: config,
            loadConfig: { config },
            usageFetcher: { _, _, _ in UsageResponse(buckets: [], hasAnyData: false, names: nil) },
            activityFetcher: { _, _, _, _, _ in throw URLError(.notConnectedToInternet) },
            quotaDefaults: defaults
        )
        state.runSync = { (.success("ok"), nil) }
        #expect(state.lastSuccessfulSyncAt == nil)

        // Skip the three-second delay and finish the sync before simulating a restart.
        let sync = Task { await state.triggerSync() }
        await waitUntil { state.lastSuccessfulSyncAt != nil }
        sync.cancel()
        await sync.value
        let saved = try #require(state.lastSuccessfulSyncAt)

        let restarted = AppState(initialConfig: config, loadConfig: { config }, quotaDefaults: defaults)
        #expect(restarted.lastSuccessfulSyncAt == saved)

        restarted.applyConfig(nil)  // Settings 「重置配置」
        #expect(restarted.lastSuccessfulSyncAt == nil)
        // Nothing else writes this key here. CI saw the old value when reading
        // it immediately after removal (#205).
        await waitUntil { defaults.object(forKey: AppState.lastSuccessfulSyncKey) == nil }
        #expect(AppState(loadConfig: { nil }, quotaDefaults: defaults).lastSuccessfulSyncAt == nil)
    }

    @Test @MainActor
    func upgradeTakesTheLastSuccessFromTheSyncHistory() {
        let (defaults, suite) = isolatedDefaults()
        defer { TestPreferences.remove(suite) }
        let started = Date(timeIntervalSince1970: 1_800_000_000)
        let history = SyncHistoryStore(defaults: defaults)
        history.append(SyncRecord(startedAt: started, duration: 4, trigger: .scheduled, result: .success))
        history.append(SyncRecord(startedAt: started.addingTimeInterval(1_800), duration: 2,
                                  trigger: .scheduled, result: .failure, reason: .network))

        let state = AppState(loadConfig: { nil }, quotaDefaults: defaults)
        #expect(state.lastSuccessfulSyncAt == started.addingTimeInterval(4))
        // Saved at once, so ten later failures pushing the record out of the
        // history do not turn it into 「还没同步过」.
        for index in 1...SyncHistoryStore.limit {
            history.append(SyncRecord(startedAt: started.addingTimeInterval(Double(index) * 3_600), duration: 1,
                                      trigger: .scheduled, result: .failure, reason: .network))
        }
        #expect(history.records().allSatisfy { $0.result == .failure })
        #expect(AppState(loadConfig: { nil }, quotaDefaults: defaults).lastSuccessfulSyncAt
            == started.addingTimeInterval(4))
    }

    @Test @MainActor
    func aSyncThatOutlivesItsAccountIsDropped() async {
        let (defaults, suite) = isolatedDefaults()
        defer { TestPreferences.remove(suite) }
        var config: VibeUsageConfig? = VibeUsageConfig(apiKey: "fixture", apiUrl: "https://example.test")
        let state = AppState(
            initialConfig: config,
            loadConfig: { config },
            usageFetcher: { _, _, _ in UsageResponse(buckets: [], hasAnyData: false, names: nil) },
            quotaDefaults: defaults
        )
        var pending: CheckedContinuation<Void, Never>?
        var runs = 0
        state.runSync = {
            runs += 1
            if runs == 1 { await withCheckedContinuation { pending = $0 } }
            return (.success("ok"), SyncEngine.Outcome(result: .success))
        }

        // Settings 「重置配置」 while the CLI runs.
        let sync = Task { await state.triggerSync() }
        await waitUntil { pending != nil }
        config = nil
        state.applyConfig(nil)
        pending?.resume()
        await sync.value

        #expect(runs == 1)
        #expect(state.lastSuccessfulSyncAt == nil)
        #expect(defaults.object(forKey: AppState.lastSuccessfulSyncKey) == nil)
        #expect(state.syncHistory.records().isEmpty)
        #expect(state.syncStatus == .idle)
        #expect(state.lastSyncTime == nil)
    }

    /// The real relink path: `configure` restarts the scheduler, which
    /// cancels the old account's launch task while its sync is still running.
    @Test @MainActor
    func relinkingDuringTheLaunchSyncSyncsTheNewAccountOnceUncancelled() async {
        let (defaults, suite) = isolatedDefaults()
        defer { TestPreferences.remove(suite) }
        var stored: VibeUsageConfig?
        let state = AppState(
            loadConfig: { stored },
            usageFetcher: { _, _, _ in UsageResponse(buckets: [], hasAnyData: false, names: nil) },
            activityFetcher: { _, _, _, _, _ in throw URLError(.notConnectedToInternet) },
            quotaDefaults: defaults
        )
        state.saveConfig = { stored = $0 }
        var pending: CheckedContinuation<Void, Never>?
        var runs: [(account: String?, cancelled: Bool)] = []
        state.runSync = {
            runs.append((stored?.apiKey, Task.isCancelled))
            if runs.count == 1 { await withCheckedContinuation { pending = $0 } }
            return (.success("ok"), SyncEngine.Outcome(result: .success))
        }

        state.configure(apiKey: "old", server: UsageServer("https://example.test"))
        await waitUntil { pending != nil }
        state.configure(apiKey: "new", server: UsageServer("https://example.test"))
        await waitUntil { runs.count == 1 && state.syncStatus == .syncing }
        pending?.resume()
        await waitUntil { runs.count == 2 && state.lastSuccessfulSyncAt != nil }
        for _ in 0..<1_000 { await Task.yield() }

        #expect(runs.count == 2)
        #expect(runs.last?.account == "new")
        #expect(runs.last?.cancelled == false)
        // Only the new account's run is recorded.
        #expect(state.syncHistory.records().count == 1)
    }

    @Test @MainActor
    func aRelinkDuringASyncSyncsTheNewAccount() async {
        let (defaults, suite) = isolatedDefaults()
        defer { TestPreferences.remove(suite) }
        var config: VibeUsageConfig? = VibeUsageConfig(apiKey: "old", apiUrl: "https://example.test")
        let state = AppState(
            initialConfig: config,
            loadConfig: { config },
            usageFetcher: { _, _, _ in UsageResponse(buckets: [], hasAnyData: false, names: nil) },
            quotaDefaults: defaults
        )
        var pending: CheckedContinuation<Void, Never>?
        var runs = 0
        state.runSync = {
            runs += 1
            if runs == 1 { await withCheckedContinuation { pending = $0 } }
            return (.failure(.timeout), SyncEngine.Outcome(result: .timedOut))
        }

        let sync = Task { await state.triggerSync() }
        await waitUntil { pending != nil }
        config = VibeUsageConfig(apiKey: "new", apiUrl: "https://example.test")
        state.applyConfig(config)
        pending?.resume()
        await sync.value

        // The old account's run is not recorded; the new account's is.
        #expect(runs == 2)
        #expect(state.syncHistory.records().count == 1)
    }

    // MARK: Footer update and quota-only refresh

    @Test @MainActor
    func updatingPanelDataSyncsAndRefreshesAllEnabledQuotas() async {
        let fixture = QuotaFixture(
            [.codex, .kimiCode, .grok], config: VibeUsageConfig(apiKey: "fixture", apiUrl: "https://example.test")
        )
        defer { fixture.tearDown() }
        var syncs = 0
        fixture.state.runSync = {
            syncs += 1
            return (.failure(.timeout), nil)
        }
        await fixture.state.updatePanelData()
        #expect(syncs == 1)
        #expect(fixture.codexReads == 1)
        #expect(fixture.cliReads == [[.kimiCode, .grok]])
    }

    @Test @MainActor
    func syncUsageDoesNotReadQuotas() async {
        let fixture = QuotaFixture(
            [.codex, .kimiCode], config: VibeUsageConfig(apiKey: "fixture", apiUrl: "https://example.test")
        )
        defer { fixture.tearDown() }
        var syncs = 0
        fixture.state.runSync = {
            syncs += 1
            return (.failure(.timeout), nil)
        }

        await fixture.state.triggerSync()

        #expect(syncs == 1)
        #expect(fixture.codexReads == 0)
        #expect(fixture.cliReads.isEmpty)
    }

    @Test @MainActor
    func refreshQuotasNeverSyncsAndReadsTheScope() async {
        let fixture = QuotaFixture([.codex, .kimiCode, .grok])
        defer { fixture.tearDown() }
        var syncs = 0
        fixture.state.runSync = {
            syncs += 1
            return (.failure(.timeout), nil)
        }

        await fixture.state.refreshQuotas(.one(.kimiCode))
        #expect(fixture.codexReads == 0)
        #expect(fixture.cliReads == [[.kimiCode]])

        await fixture.state.refreshQuotas(.all)
        #expect(fixture.codexReads == 1)
        #expect(fixture.cliReads.last.map(Set.init) == [.kimiCode, .grok])
        #expect(syncs == 0)
        #expect(fixture.state.syncStatus == .idle)
    }

    @Test @MainActor
    func openingThePanelUsesTheIntervalNotAForcedRead() async {
        let fixture = QuotaFixture([.codex, .kimiCode])
        defer { fixture.tearDown() }
        fixture.state.modernPanel.selectedSubscription = .kimiCode
        fixture.state.modernPanel.detailsExpanded = true

        await fixture.state.panelWillOpen().value
        #expect(fixture.codexReads == 1)
        #expect(fixture.cliReads.count == 1)
        #expect(fixture.state.modernPanel.selectedSubscription == nil)
        #expect(fixture.state.modernPanel.detailsExpanded == false)

        // Re-opening within the interval reads nothing again.
        fixture.state.rateLimitPanelVisibilityChanged(visible: false)
        await fixture.state.panelWillOpen().value
        #expect(fixture.codexReads == 1)
        #expect(fixture.cliReads.count == 1)
    }

    /// 「显示订阅配额」 off on a native panel: nobody can see a quota, so none
    /// is read, and nothing is left loading or reported as a problem.
    @Test @MainActor
    func hiddenQuotasAreNotReadOnOpenOrUpdate() async {
        let fixture = QuotaFixture([.codex, .kimiCode])
        defer { fixture.tearDown() }
        let state = fixture.state
        state.showQuotaSection = false
        await state.panelWillOpen().value
        await state.updatePanelData()
        #expect(fixture.codexReads == 0 && fixture.cliReads.isEmpty)
        #expect(!state.isRefreshingQuotas(.all))
        for provider in [ProviderRateLimit.Provider.codex, .kimiCode] {
            #expect(state.quotaWarningSnapshot(for: provider) == nil)
        }

        // Settings acts on one product and still reads it, and shows the outcome.
        await state.refreshRateLimit(for: .codex)
        #expect(fixture.codexReads == 1)
        #expect(state.quotaWarningSnapshot(for: .codex) != nil)

        // Shown again with the panel closed: the next open reads.
        state.rateLimitPanelVisibilityChanged(visible: false)
        state.showQuotaSection = true
        await Task.yield()
        #expect(fixture.cliReads.isEmpty)
        #expect(state.quotaWarningSnapshot(for: .kimiCode) != nil)
        await state.panelWillOpen().value
        #expect(fixture.cliReads == [[.kimiCode]])
    }

    @Test @MainActor
    func updatingPanelDataWithHiddenQuotasOnlySyncs() async {
        let fixture = QuotaFixture(
            [.codex, .kimiCode], config: VibeUsageConfig(apiKey: "fixture", apiUrl: "https://example.test")
        )
        defer { fixture.tearDown() }
        var syncs = 0
        fixture.state.runSync = {
            syncs += 1
            return (.failure(.timeout), nil)
        }
        fixture.state.showQuotaSection = false
        await fixture.state.updatePanelData()
        #expect(syncs == 1)
        #expect(fixture.codexReads == 0 && fixture.cliReads.isEmpty)
    }

    /// Quotas that appear on an open panel are read at once, by the switch or
    /// by a skin; a skin is read for whatever the switch says.
    @Test(arguments: [false, true]) @MainActor
    func quotasShownOnAnOpenPanelAreReadAtOnce(bySkin: Bool) async {
        let fixture = QuotaFixture([.codex, .kimiCode])
        defer { fixture.tearDown() }
        let state = fixture.state
        state.showQuotaSection = false
        await state.panelWillOpen().value
        #expect(fixture.codexReads == 0)

        if bySkin { state.selectSkin("fixture") } else { state.showQuotaSection = true }
        await waitUntil { fixture.codexReads == 1 && fixture.cliReads == [[.kimiCode]] }
        guard bySkin else { return }
        await waitUntil { !state.isRefreshingQuotas(.all) }
        await state.updatePanelData()
        #expect(fixture.codexReads == 2 && fixture.cliReads.count == 2)
    }

    @Test @MainActor
    func refreshSpinnerFollowsTheScope() {
        let fixture = QuotaFixture([.codex, .kimiCode])
        defer { fixture.tearDown() }
        #expect(fixture.state.isRefreshingQuotas(.all) == false)
        fixture.state.cliQuotaRefreshingProviders = [.kimiCode]
        #expect(fixture.state.isRefreshingQuotas(.all))
        #expect(fixture.state.isRefreshingQuotas(.one(.kimiCode)))
        #expect(fixture.state.isRefreshingQuotas(.one(.codex)) == false)
    }

    @Test @MainActor
    func aClickWhileTheScopeIsReadingSendsNothingMore() async {
        let fixture = QuotaFixture([.codex, .kimiCode])
        defer { fixture.tearDown() }
        fixture.holdCLI = true

        // 概览: Codex answers at once, Kimi is still reading.
        let first = Task { await fixture.state.refreshQuotas(.all) }
        await waitUntil { fixture.hasHeldCLIRead && fixture.codexReads == 1 && !fixture.state.isCodexRateLimitRefreshing }
        #expect(fixture.state.isRefreshingQuotas(.all))

        // Not awaited before checking: a click that did read would wait for
        // the held Kimi read.
        let again = Task { await fixture.state.refreshQuotas(.all) }
        let kimiAgain = Task { await fixture.state.refreshQuotas(.one(.kimiCode)) }
        for _ in 0..<1_000 { await Task.yield() }
        #expect(fixture.codexReads == 1)
        #expect(fixture.cliReads.count == 1)

        // Another subscription's own scope is not busy.
        await fixture.state.refreshQuotas(.one(.codex))
        #expect(fixture.codexReads == 2)

        fixture.releaseCLI()
        await first.value
        await again.value
        await kimiAgain.value
        #expect(fixture.codexReads == 2)
        #expect(fixture.cliReads.count == 1)

        // Once everything answered, a click reads again.
        await fixture.state.refreshQuotas(.all)
        #expect(fixture.codexReads == 3)
        #expect(fixture.cliReads.count == 2)
    }

    @Test @MainActor
    func footerUpdateSyncsAndJoinsTheQuotaCardsFullRefresh() async {
        let fixture = QuotaFixture(
            [.codex, .kimiCode], config: VibeUsageConfig(apiKey: "fixture", apiUrl: "https://example.test")
        )
        defer { fixture.tearDown() }
        fixture.holdCLI = true
        var syncs = 0
        fixture.state.runSync = {
            syncs += 1
            return (.failure(.timeout), nil)
        }

        let card = Task { await fixture.state.refreshQuotas(.all) }
        await waitUntil { fixture.hasHeldCLIRead && fixture.codexReads == 1 && !fixture.state.isCodexRateLimitRefreshing }

        var footerFinished = false
        let footer = Task {
            await fixture.state.updatePanelData()
            footerFinished = true
        }
        await waitUntil { syncs == 1 }
        for _ in 0..<1_000 { await Task.yield() }
        #expect(!footerFinished)

        fixture.releaseCLI()
        await card.value
        await footer.value
        #expect(syncs == 1)
        #expect(fixture.codexReads == 1)
        #expect(fixture.cliReads == [[.kimiCode]])
    }

    // MARK: Fonts

    @Test @MainActor
    func bundledFontsRegisterFromTheResourceBundle() throws {
        let bundle = try #require(PanelTestResources.bundle)
        #expect(AppFonts.register(from: bundle) == AppFonts.fileNames)
        // Registering again (the app and a test in one process) is harmless.
        #expect(AppFonts.register(from: bundle) == AppFonts.fileNames)
        for name in AppFonts.fileNames {
            #expect(NSFont(name: name, size: 13)?.fontName == name)
        }
    }

    // MARK: Helpers

    /// Yields until `condition` holds (bounded, so a broken test fails
    /// instead of hanging).
    @MainActor
    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<100_000 where !condition() { await Task.yield() }
        #expect(condition())
    }

    private func isolatedDefaults() -> (UserDefaults, String) {
        let suite = TestPreferences.makeDomain("ModernPanelTests")
        return (UserDefaults(suiteName: suite)!, suite)
    }
}

/// An AppState with the given products selected, isolated preferences and a
/// quota coordinator whose readers only count their calls.
@MainActor
private final class QuotaFixture {
    let state: AppState
    let defaults: UserDefaults
    let suite: String
    var codexReads = 0
    var cliReads: [[ProviderRateLimit.Provider]] = []
    /// While set, CLI reads wait until `releaseCLI()`: a slow provider.
    var holdCLI = false
    private var heldCLI: [CheckedContinuation<Void, Never>] = []
    var hasHeldCLIRead: Bool { !heldCLI.isEmpty }

    func releaseCLI() {
        holdCLI = false
        heldCLI.forEach { $0.resume() }
        heldCLI.removeAll()
    }

    init(_ providers: [ProviderRateLimit.Provider], config: VibeUsageConfig? = nil) {
        suite = TestPreferences.makeDomain("ModernPanelTests")
        defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: QuotaSelectionPreferences.initializedKey)
        defaults.set(providers.map(\.rawValue), forKey: QuotaSelectionPreferences.selectedIDsKey)
        state = AppState(
            initialConfig: config,
            loadConfig: { config },
            quotaDefaults: defaults,
            zCodeAPIKeyStore: NoZCodeKey(),
            quotaProductDiscoverer: {
                QuotaProductRegistry.catalog.map { QuotaProduct(provider: $0.0, availability: $0.1, isDetected: true) }
            }
        )
        state.makeRateLimitCoordinator = { [unowned self] appState in
            RateLimitCoordinator(
                appState: appState,
                fetchCodexLive: {
                    self.codexReads += 1
                    return ProviderRateLimit(provider: .codex, status: .noData, fetchedAt: Date())
                },
                loadCodexCache: { nil },
                readCodexFallback: { ProviderRateLimit(provider: .codex, status: .noData, fetchedAt: nil) },
                fetchCLIQuotas: { providers, _, _ in
                    self.cliReads.append(providers)
                    if self.holdCLI { await withCheckedContinuation { self.heldCLI.append($0) } }
                    return providers.map { ProviderRateLimit(provider: $0, status: .noData, fetchedAt: Date()) }
                }
            )
        }
        state.initializeQuotaProducts()
        state.startRateLimitCoordinator()
    }

    func tearDown() {
        TestPreferences.remove(suite)
    }
}

private final class NoZCodeKey: ZCodeAPIKeyStoring {
    func load(for region: ZCodeQuotaRegion) throws -> String? { nil }
    func store(_ value: String?, for region: ZCodeQuotaRegion) throws {}
}

/// The app's SwiftPM resource bundle as a test process finds it: next to the
/// test bundle in the build products.
enum PanelTestResources {
    private final class Marker {}

    static var bundle: Bundle? {
        let name = "VibeUsage_VibeUsage.bundle"
        let candidates = [
            Bundle(for: Marker.self).bundleURL.deletingLastPathComponent(),
            Bundle.main.resourceURL,
            Bundle.main.bundleURL,
        ]
        return candidates.lazy.compactMap { $0.flatMap { Bundle(url: $0.appendingPathComponent(name)) } }.first
    }
}

/// `MenuBarController` lays the panel out once before showing it and reads
/// the height the view reported in that pass. Off-screen, never ordered in.
struct ModernPanelHeightReportTests {
    @Test @MainActor
    func oneLayoutPassReportsTheCurrentContentsHeight() throws {
        _ = NSApplication.shared
        let fixture = PanelFixture(PanelScene(id: "report", title: "高度"))
        defer { fixture.tearDown() }
        let layout = ModernPanelLayout()
        var reports: [CGFloat] = []
        let root = PanelRootView(layout: layout) { reports.append($0) }
            .environment(fixture.state)
            .environmentObject(fixture.updater)
        let host = NSHostingView(rootView: root)
        host.sizingOptions = [.minSize, .maxSize]
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 520, height: 620),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.contentView = host

        host.layoutSubtreeIfNeeded()
        #expect(reports.last == 605)

        fixture.state.modernPanel.detailsExpanded = true
        host.layoutSubtreeIfNeeded()
        #expect(reports.last == 1_141)

        layout.maxHeight = 700  // a short screen: the middle scrolls
        host.layoutSubtreeIfNeeded()
        #expect(reports.last == 700)

        fixture.state.modernPanel.panelDidOpen()
        host.layoutSubtreeIfNeeded()
        #expect(reports.last == 605)
    }

    /// Height follows the number of visible quota rows, including the empty state.
    @Test @MainActor
    func quotaRowsDetermineTheCollapsedPanelHeight() throws {
        _ = NSApplication.shared
        AppFonts.register(from: try #require(PanelTestResources.bundle))
        let cases: [(PanelScene, CGFloat)] = [
            (PanelScene(id: "four", title: "4"), 605),
            (PanelScene(id: "two", title: "2", subscriptions: [.codex, .claudeCode]), 540),
            (PanelScene(id: "three", title: "3", subscriptions: [.claudeCode, .codex, .cursor]), 580),
            (PanelScene(id: "opened", title: "Codex", selected: .codex), 605),
            (PanelScene(id: "one", title: "1", subscriptions: [.claudeCode]), 500),
            (PanelScene(id: "none", title: "0", subscriptions: []), 514),
        ]
        for (scene, expected) in cases {
            let fixture = PanelFixture(scene)
            defer { fixture.tearDown() }
            var reports: [CGFloat] = []
            let root = PanelRootView(layout: ModernPanelLayout()) { reports.append($0) }
                .environment(fixture.state)
                .environmentObject(fixture.updater)
            let host = NSHostingView(rootView: root)
            host.sizingOptions = [.minSize, .maxSize]
            let window = NSWindow(
                contentRect: NSRect(x: -20_000, y: -20_000, width: 520, height: 620),
                styleMask: [.borderless], backing: .buffered, defer: false
            )
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            #expect(reports.last == expected, "\(scene.id)")
        }
    }
}

struct UsageFilterMenuFocusTests {
    @Test @MainActor
    func mouseOpenPreservesTheFirstResponderAndKeyboardOpenMovesFocusIntoTheMenu() async throws {
        _ = NSApplication.shared
        let fixture = PanelFixture(PanelScene(id: "filter", title: "筛选"))
        defer { fixture.tearDown() }
        let menu = fixture.state.modernPanel.filterMenu
        let host = NSHostingView(rootView: ModernPanelView()
            .environment(fixture.state)
            .environmentObject(fixture.updater))
        let panel = PopoverPanel(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 520, height: 548),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        host.sizingOptions = []
        panel.contentView = host
        func settle() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
            host.layoutSubtreeIfNeeded()
        }

        try await settle()
        try #require(panel.makeFirstResponder(nil))
        menu.open(eventType: .leftMouseUp)
        try await settle()
        let preservedOnOpen = panel.firstResponder === panel
        #expect(preservedOnOpen)

        menu.close()
        try await settle()
        let preservedOnClose = panel.firstResponder === panel
        #expect(preservedOnClose)

        menu.open(eventType: .keyDown)
        try await settle()
        let keyboardFocusEnteredHost = (panel.firstResponder as? NSView)?.isDescendant(of: host) == true
        #expect(keyboardFocusEnteredHost)
    }
}

/// The window side of "the panel follows its content": an off-screen panel
/// (never ordered in), resized while its content layer has the open
/// animation's top-right anchor.
struct PopoverPanelResizeTests {
    @Test @MainActor
    func resizingKeepsTheTopEdgeAndTheContentLayerInPlace() throws {
        _ = NSApplication.shared
        let panel = PopoverPanel(
            contentRect: NSRect(x: 800, y: 300, width: 520, height: 620),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        let content = try #require(panel.contentView)
        content.wantsLayer = true
        let layer = try #require(content.layer)
        let top = panel.frame.maxY
        PopoverPanelResize.setAnchorPoint(CGPoint(x: 1, y: 1), for: layer)

        for height in [CGFloat(516), 1_036, 400] {
            PopoverPanelResize.resize(panel, width: 520, height: height)
            #expect(panel.frame.maxY == top)
            #expect(panel.frame.height == height)
            #expect(layer.anchorPoint == CGPoint(x: 1, y: 1))
            #expect(layer.frame == content.frame)
        }
    }

    /// Two skins of equal height and different widths (#192): the width
    /// changes although the height does not, and the top-right corner, under
    /// the menu-bar icon, stays put; leaving the skin restores 520.
    @Test @MainActor
    func aWidthChangeAtTheSameHeightKeepsTheTopRightCorner() throws {
        _ = NSApplication.shared
        let panel = PopoverPanel(
            contentRect: NSRect(x: 800, y: 300, width: 360, height: 420),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        let content = try #require(panel.contentView)
        content.wantsLayer = true
        let layer = try #require(content.layer)
        let corner = NSPoint(x: panel.frame.maxX, y: panel.frame.maxY)
        PopoverPanelResize.setAnchorPoint(CGPoint(x: 1, y: 1), for: layer)

        for (width, height) in [(CGFloat(640), CGFloat(420)), (360, 420), (520, 620)] {
            PopoverPanelResize.resize(panel, width: width, height: height)
            #expect(panel.frame.size == NSSize(width: width, height: height))
            #expect(NSPoint(x: panel.frame.maxX, y: panel.frame.maxY) == corner)
            #expect(layer.anchorPoint == CGPoint(x: 1, y: 1))
        }
    }

    /// Which size the panel takes: a skin's own (height capped by the
    /// screen), else the base style's (classic signed out at its own height).
    @Test func targetSizeFollowsTheSkinElseTheBaseStyle() {
        let skin = CGSize(width: 640, height: 420)
        #expect(PopoverPanelSize.target(skin: skin, style: .classic, modernHeight: 500, maxHeight: 900)
                == NSSize(width: 640, height: 420))
        #expect(PopoverPanelSize.target(skin: skin, style: .modern, modernHeight: 500, maxHeight: 300)
                == NSSize(width: 640, height: 300))
        #expect(PopoverPanelSize.target(skin: nil, style: .classic, modernHeight: 500, maxHeight: 900)
                == NSSize(width: 520, height: 620))
        #expect(PopoverPanelSize.target(skin: nil, style: .modern, modernHeight: 500, maxHeight: 900)
                == NSSize(width: 520, height: 500))
        #expect(PopoverPanelSize.target(skin: nil, style: .modern, modernHeight: 1_200, maxHeight: 900)
                == NSSize(width: 520, height: 900))
        // Signed out, the classic window takes the content's height (#303);
        // a skin still wins, and the new panel ignores it.
        #expect(PopoverPanelSize.target(skin: nil, style: .classic, modernHeight: 500, classicSignedOutHeight: 318,
                                        maxHeight: 900) == NSSize(width: 520, height: 318))
        #expect(PopoverPanelSize.target(skin: skin, style: .classic, modernHeight: 500, classicSignedOutHeight: 318,
                                        maxHeight: 900) == NSSize(width: 640, height: 420))
        #expect(PopoverPanelSize.target(skin: nil, style: .modern, modernHeight: 500, classicSignedOutHeight: 318,
                                        maxHeight: 900) == NSSize(width: 520, height: 500))
    }
}
