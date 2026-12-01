import AppKit
import Foundation
import Observation
import Testing
import WebKit
@testable import VibeUsage

/// A skin view without WebKit: records what the panel hands it, and lets a
/// test report what the page did.
@MainActor
final class StubSkinSurface: SkinPanelSurface {
    let view = NSView()
    var isVerified = true
    var onPageEvent: ((SkinPageEvent) -> Void)?
    private(set) var shown: SkinPackage?
    private(set) var delivered: [Data] = []

    /// Off: the page stops answering heartbeats, as if stuck in a loop.
    var answersHeartbeats = true
    private(set) var heartbeats = 0

    func show(_ package: SkinPackage) throws { shown = package }
    func deliver(_ payload: Data) { delivered.append(payload) }

    func heartbeat(_ answered: @escaping @MainActor () -> Void) {
        heartbeats += 1
        guard answersHeartbeats else { return }
        Task { @MainActor in answered() }
    }

    /// The `data` of the last snapshot handed over.
    func lastData() throws -> [String: Any] {
        let payload = try #require(delivered.last)
        let json = try #require(try JSONSerialization.jsonObject(with: payload) as? [String: Any])
        return try #require(json["data"] as? [String: Any])
    }
}

/// The host's part, counted: idle checks, views made, idle views released.
@MainActor
@Observable
final class StubSkinHost: SkinViewHost {
    var failure: SkinHostError?
    private(set) var preflights = 0
    private(set) var releases = 0
    private(set) var surfaces: [StubSkinSurface] = []

    func preflightWhenIdle() async throws {
        preflights += 1
        if let failure { throw failure }
    }

    func makeSurface() async throws -> any SkinPanelSurface {
        if let failure { throw failure }
        let surface = StubSkinSurface()
        surfaces.append(surface)
        return surface
    }

    func releaseIdleSurface() { releases += 1 }
}

@MainActor
final class SkinPanelFixture {
    final class Reads {
        var usage = 0
        var activity = 0
    }

    let domain = TestPreferences.makeDomain("SkinPanel")
    let root = FileManager.default.temporaryDirectory.appending(path: "SkinPanel-\(UUID().uuidString)")
    let host = StubSkinHost()
    let reads = Reads()
    let state: AppState
    let panel: SkinPanel
    var defaults: UserDefaults { UserDefaults(suiteName: domain)! }

    static let narrow = "vibe-usage.fixture-360"
    static let wide = "vibe-usage.fixture-640"

    init(style: InterfaceStyle = .modern, savedSkin: String? = nil, loadTimeout: Duration = .seconds(3),
         heartbeat: Duration = .seconds(1)) {
        let preference = InterfaceStylePreference(domain: domain, rollout: .externalTest)
        preference.select(style)
        if let savedSkin { UserDefaults(suiteName: domain)!.set(savedSkin, forKey: AppState.selectedSkinKey) }
        let reads = reads
        let now = Date()
        state = AppState(
            initialConfig: VibeUsageConfig(apiKey: "fixture", apiUrl: "https://example.test"), loadConfig: { nil },
            usageFetcher: { _, _, _ in
                reads.usage += 1
                let row = UsageBucket(source: "codex", model: "gpt", project: "p", hostname: "mac",
                                      bucketStart: now.formatted(.iso8601), inputTokens: 10, outputTokens: 0,
                                      cacheCreation5mTokens: nil, cacheCreation1hTokens: nil, cachedInputTokens: 0,
                                      reasoningOutputTokens: 0, totalTokens: 10, estimatedCost: 1.5)
                return UsageResponse(buckets: [row], hasAnyData: true, names: nil)
            },
            activityFetcher: { _, _, _, _, _ in
                reads.activity += 1
                return UsageActivity(activeSeconds: 60, workSeconds: 60, parallel: 1, series: [],
                                     firstBucketStart: "2020-01-01T00:00:00Z")
            },
            quotaDefaults: UserDefaults(suiteName: domain)!, interfaceStyle: preference
        )
        panel = SkinPanel(
            appState: state,
            library: SkinLibrary(root: root, builtIns: BuiltInSkins.folders(includingFixtures: true), interface: .current),
            host: host, appearance: { .dark }, loadTimeout: loadTimeout, heartbeat: heartbeat
        )
    }

    func clean() {
        panel.panelDidClose()
        TestPreferences.remove(domain)
        try? FileManager.default.removeItem(at: root)
    }

    /// Selects `id` and opens the panel until the page reported ready.
    @discardableResult
    func showReady(_ id: String) async throws -> StubSkinSurface {
        if panel.skins.isEmpty { await panel.refreshList() }
        panel.select(id)
        panel.panelWillOpen()
        let count = host.surfaces.count
        try await waitForDashboard { host.surfaces.count == count + 1 && host.surfaces.last?.shown != nil }
        let surface = try #require(host.surfaces.last)
        surface.onPageEvent?(.ready)
        try #require(panel.phase == .ready)
        return surface
    }
}

@MainActor
@Suite(.serialized)
struct SkinPanelTests {
    // MARK: Switch

    @Test func theSwitchIsClosedUnlessADebugBuildAsks() {
        #expect(!AppConfig.skinsReleased)
        #expect(!SkinFeature.isEnabled(environment: [:]))
        #if DEBUG
        #expect(SkinFeature.isEnabled(environment: ["VIBE_USAGE_SKINS": "1"]))
        #else
        #expect(!SkinFeature.isEnabled(environment: ["VIBE_USAGE_SKINS": "1"]))
        #endif
        #expect(SettingsPage.sidebar(skins: false) == [.general, .quotas, .sync, .directories, .about])
        #expect(SettingsPage.sidebar(skins: true) == [.general, .skins, .quotas, .sync, .directories, .about])
    }

    @Test func theBridgeCarriesThisInterfaceAndServesEachFileType() {
        let script = SkinBridge.script()
        #expect(script.injectionTime == .atDocumentStart && script.isForMainFrameOnly)
        #expect(script.source.contains("interfaceVersion: 1,"))
        #expect(script.source.contains(#"capabilities: freeze(["account","activity","app","meta","quota","sync","usage"])"#))
        let files = SkinBridge.resources(["index.html": Data("<p>".utf8), "js/app.mjs": Data(), "fonts/a.woff2": Data()])
        #expect(files["index.html"]?.mimeType == "text/html" && files["index.html"]?.data == Data("<p>".utf8))
        #expect(files["js/app.mjs"]?.mimeType == "text/javascript")
        #expect(files["fonts/a.woff2"]?.mimeType == "font/woff2")
    }

    @Test func aSavedChoiceCountsOnlyOnceRestored() async throws {
        let f = SkinPanelFixture(style: .classic, savedSkin: SkinPanelFixture.narrow)
        defer { f.clean() }
        // The app restores it only while skins are switched on.
        #expect(f.state.selectedSkinID == nil && !f.state.usesModernUsageRules)
        f.state.restoreSkinSelection()
        #expect(f.state.selectedSkinID == SkinPanelFixture.narrow && f.state.usesModernUsageRules)

        await f.panel.start(idleDelay: .zero)
        try await waitForDashboard { f.host.preflights == 1 }
        #expect(f.host.surfaces.isEmpty)
    }

    @Test func aSavedChoiceThatIsGoneReturnsToTheDefaultPanel() async throws {
        let f = SkinPanelFixture(savedSkin: "removed-skin")
        defer { f.clean() }
        f.state.restoreSkinSelection()
        await f.panel.start(idleDelay: .zero)
        #expect(f.state.selectedSkinID == nil)
        #expect(f.defaults.string(forKey: AppState.selectedSkinKey) == nil)
        try await Task.sleep(for: .milliseconds(20))
        #expect(f.host.preflights == 0)
    }

    // MARK: Lifecycle

    @Test func aChoiceWhileClosedIsOnlySavedAndTheFirstOpenBuildsTheView() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        await f.panel.refreshList()
        f.panel.select(SkinPanelFixture.narrow)
        #expect(f.state.selectedSkinID == SkinPanelFixture.narrow)
        #expect(f.defaults.string(forKey: AppState.selectedSkinKey) == SkinPanelFixture.narrow)
        try await waitForDashboard { f.host.preflights == 1 }
        #expect(f.host.surfaces.isEmpty && f.panel.phase == .base && f.panel.size == nil)

        f.panel.panelWillOpen()
        #expect(f.panel.phase == .loading && f.panel.size == CGSize(width: 360, height: 420))
        try await waitForDashboard { f.host.surfaces.first?.shown != nil }
        let surface = try #require(f.host.surfaces.first)
        #expect(surface.shown?.manifest.id == SkinPanelFixture.narrow)
        #expect(surface.delivered.isEmpty)

        surface.onPageEvent?(.ready)
        #expect(f.panel.phase == .ready && surface.delivered.count == 1)
        let payload = try #require(try JSONSerialization.jsonObject(with: surface.delivered[0]) as? [String: Any])
        #expect(payload["interfaceVersion"] as? Int == 1)
        let data = try surface.lastData()
        #expect(Set(data.keys) == ["meta", "app", "account", "sync", "usage", "activity", "quota"])
    }

    @Test func switchingSkinsDestroysTheOldViewIgnoresItsLateEventsAndChangesTheWidth() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let old = try await f.showReady(SkinPanelFixture.narrow)
        let lateEvents = try #require(old.onPageEvent)
        #expect(f.panel.size == CGSize(width: 360, height: 420))

        f.panel.select(SkinPanelFixture.wide)
        #expect(old.onPageEvent == nil)
        #expect(f.panel.surface == nil && f.panel.phase == .loading)
        #expect(f.panel.size == CGSize(width: 640, height: 420))
        try await waitForDashboard { f.host.surfaces.count == 2 && f.host.surfaces[1].shown != nil }

        lateEvents(.ready)
        lateEvents(.terminated)
        #expect(f.panel.phase == .loading)
        #expect(f.panel.surface === f.host.surfaces[1])
        f.host.surfaces[1].onPageEvent?(.ready)
        #expect(f.panel.phase == .ready && f.panel.size == CGSize(width: 640, height: 420))
        #expect(old.delivered.count == 1 && f.host.surfaces[1].delivered.count == 1)
    }

    @Test func clearingTheSkinRestoresTheBasePanelAndReleasesTheIdleView() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        await f.panel.refreshList()
        f.panel.select(SkinPanelFixture.narrow)
        try await waitForDashboard { f.host.preflights == 1 }
        f.panel.select(nil)
        #expect(f.host.releases >= 1)
        #expect(f.state.selectedSkinID == nil && f.defaults.string(forKey: AppState.selectedSkinKey) == nil)

        let shown = try await f.showReady(SkinPanelFixture.narrow)
        f.panel.select(nil)
        #expect(f.panel.surface == nil && f.panel.phase == .base && f.panel.size == nil)
        #expect(shown.onPageEvent == nil)
    }

    @Test func aFailedHostCheckReleasesTheViewAndTurnsSkinsOffForThisRun() async throws {
        let f = SkinPanelFixture(style: .classic)
        defer { f.clean() }
        try await f.showReady(SkinPanelFixture.narrow)
        f.host.failure = .ruleProbe
        try await waitForDashboard { f.panel.unsupported }
        #expect(f.panel.surface == nil && f.panel.phase == .base && f.panel.size == nil)
        // The base panel with its own rules; the saved choice waits for the next launch.
        #expect(f.state.selectedSkinID == nil && !f.state.usesModernUsageRules)
        #expect(f.defaults.string(forKey: AppState.selectedSkinKey) == SkinPanelFixture.narrow)

        f.panel.select(SkinPanelFixture.wide)
        f.panel.panelWillOpen()
        #expect(f.state.selectedSkinID == nil && f.panel.phase == .base && f.host.surfaces.count == 1)
    }

    @Test func aPageNotReadyInTimeFallsBackForThisOpenOnly() async throws {
        let f = SkinPanelFixture(loadTimeout: .milliseconds(100))
        defer { f.clean() }
        await f.panel.refreshList()
        f.panel.select(SkinPanelFixture.narrow)
        f.panel.panelWillOpen()
        try await waitForDashboard { f.panel.problems[SkinPanelFixture.narrow] != nil }
        #expect(f.panel.problems[SkinPanelFixture.narrow] == "加载超时")
        #expect(f.panel.phase == .base && f.panel.surface == nil && f.panel.size == nil)
        try await Task.sleep(for: .milliseconds(150))
        #expect(f.host.surfaces.count == 1 && f.panel.phase == .base)

        f.panel.panelDidClose()
        f.panel.panelWillOpen()
        #expect(f.panel.phase == .loading)
        try await waitForDashboard { f.host.surfaces.count == 2 }
    }

    /// A destroyed view leaves the window at once, without waiting for the
    /// panel to redraw (a closed panel may not): switching, clearing, an
    /// account change.
    @Test func aDestroyedViewLeavesItsWindowAtOnce() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let container = NSView()
        func shown(_ id: String) async throws -> StubSkinSurface {
            let surface = try await f.showReady(id)
            container.addSubview(surface.view)
            f.panel.panelDidClose()
            return surface
        }
        let switched = try await shown(SkinPanelFixture.narrow)
        f.panel.select(SkinPanelFixture.wide)
        #expect(switched.view.superview == nil)

        let cleared = try await shown(SkinPanelFixture.wide)
        f.panel.select(nil)
        #expect(cleared.view.superview == nil)

        let relinked = try await shown(SkinPanelFixture.narrow)
        f.state.applyConfig(VibeUsageConfig(apiKey: "another", apiUrl: "https://example.test"))
        try await waitForDashboard { relinked.view.superview == nil }
        #expect(f.panel.surface == nil)
    }

    /// One timeout does not mark the skin for good: the next successful load clears it.
    @Test func aLaterSuccessfulLoadClearsAnEarlierTimeout() async throws {
        let f = SkinPanelFixture(loadTimeout: .milliseconds(100))
        defer { f.clean() }
        await f.panel.refreshList()
        f.panel.select(SkinPanelFixture.narrow)
        f.panel.panelWillOpen()
        try await waitForDashboard { f.panel.problems[SkinPanelFixture.narrow] == "加载超时" }

        f.panel.panelDidClose()
        f.panel.panelWillOpen()
        try await waitForDashboard { f.host.surfaces.count == 2 && f.host.surfaces[1].shown != nil }
        f.host.surfaces[1].onPageEvent?(.ready)
        #expect(f.panel.phase == .ready)
        #expect(f.panel.problems[SkinPanelFixture.narrow] == nil)
    }

    @Test func aContentProcessExitFallsBackWhileShownAndRebuildsSilentlyWhenHidden() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let first = try await f.showReady(SkinPanelFixture.narrow)
        first.onPageEvent?(.terminated)
        #expect(f.panel.phase == .base && f.panel.surface == nil)
        #expect(f.panel.problems == [SkinPanelFixture.narrow: "页面崩溃"])
        #expect(f.panel.showsFailureNotice && f.state.selectedSkinID == SkinPanelFixture.narrow)

        f.panel.panelDidClose()
        f.panel.panelWillOpen()
        try await waitForDashboard { f.host.surfaces.count == 2 && f.host.surfaces[1].shown != nil }
        f.host.surfaces[1].onPageEvent?(.ready)
        f.panel.panelDidClose()
        f.host.surfaces[1].onPageEvent?(.terminated)
        #expect(f.panel.surface == nil && f.panel.phase == .base)
        f.panel.panelWillOpen()
        #expect(f.panel.phase == .loading)
        try await waitForDashboard { f.host.surfaces.count == 3 }
    }

    @Test func anAccountChangeReplacesTheView() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let old = try await f.showReady(SkinPanelFixture.narrow)
        let lateEvents = try #require(old.onPageEvent)
        f.state.applyConfig(VibeUsageConfig(apiKey: "another", apiUrl: "https://example.test"))
        try await waitForDashboard { f.host.surfaces.count == 2 && f.host.surfaces[1].shown != nil }
        #expect(old.onPageEvent == nil)
        lateEvents(.ready)
        #expect(f.panel.phase == .loading)
        #expect(old.delivered.count == 1)
    }

    // MARK: Health (#195)

    @Test func aPageThatStopsAnsweringFallsBackInPlaceWithTheNotice() async throws {
        let f = SkinPanelFixture(heartbeat: .milliseconds(40))
        defer { f.clean() }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        try await waitForDashboard { surface.heartbeats >= 3 }
        #expect(f.panel.phase == .ready && !f.panel.showsFailureNotice)

        surface.answersHeartbeats = false
        let hung = ContinuousClock.now
        try await waitForDashboard { f.panel.phase == .base }
        #expect(ContinuousClock.now - hung < .seconds(1))
        #expect(f.panel.surface == nil && f.panel.size == nil)
        #expect(f.panel.problems[SkinPanelFixture.narrow] == "页面无响应")
        #expect(f.panel.showsFailureNotice)
        // The choice is kept, also for the next launch.
        #expect(f.state.selectedSkinID == SkinPanelFixture.narrow)
        #expect(f.defaults.string(forKey: AppState.selectedSkinKey) == SkinPanelFixture.narrow)
        // No more beats for the gone page.
        let sent = surface.heartbeats
        try await Task.sleep(for: .milliseconds(150))
        #expect(surface.heartbeats == sent)
    }

    @Test func closingThePanelStopsTheHeartbeat() async throws {
        let f = SkinPanelFixture(heartbeat: .milliseconds(30))
        defer { f.clean() }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        try await waitForDashboard { surface.heartbeats >= 2 }
        f.panel.panelDidClose()
        surface.answersHeartbeats = false
        let sent = surface.heartbeats
        try await Task.sleep(for: .milliseconds(200))
        #expect(surface.heartbeats == sent && f.panel.phase == .ready)

        f.panel.systemWillSleep()
        f.panel.panelWillOpen()
        try await Task.sleep(for: .milliseconds(200))
        #expect(surface.heartbeats == sent && f.panel.phase == .ready)
    }

    @Test func threeFailuresInARowStopAutomaticAttemptsUntilRetried() async throws {
        let f = SkinPanelFixture(loadTimeout: .milliseconds(60))
        defer { f.clean() }
        await f.panel.refreshList()
        f.panel.select(SkinPanelFixture.narrow)
        for attempt in 1...3 {
            f.panel.panelWillOpen()
            try await waitForDashboard { f.host.surfaces.count == attempt && f.panel.phase == .base }
            #expect(f.panel.showsFailureNotice)
            f.panel.panelDidClose()
        }
        // The fourth open does not try: the base panel with the notice at once.
        f.panel.panelWillOpen()
        #expect(f.panel.phase == .base && f.panel.showsFailureNotice)
        try await Task.sleep(for: .milliseconds(100))
        #expect(f.host.surfaces.count == 3)
        #expect(f.panel.problems[SkinPanelFixture.narrow] == "加载超时")

        // 「重试」 tries now; this page loads.
        f.panel.retry()
        #expect(f.panel.phase == .loading && !f.panel.showsFailureNotice)
        try await waitForDashboard { f.host.surfaces.count == 4 && f.host.surfaces[3].shown != nil }
        f.host.surfaces[3].onPageEvent?(.ready)
        #expect(f.panel.phase == .ready && f.panel.problems.isEmpty)
    }

    @Test func choosingTheSkinAgainOrAChangeToItsFilesLetsItBeTriedAgain() async throws {
        let f = SkinPanelFixture(loadTimeout: .milliseconds(40))
        defer { f.clean() }
        await f.panel.refreshList()
        func failThrice() async throws {
            for _ in 1...3 {
                let count = f.host.surfaces.count
                f.panel.panelWillOpen()
                try await waitForDashboard { f.host.surfaces.count == count + 1 && f.panel.phase == .base }
                f.panel.panelDidClose()
            }
            f.panel.panelWillOpen()
            #expect(f.panel.phase == .base)
            f.panel.panelDidClose()
        }
        f.panel.select(SkinPanelFixture.narrow)
        try await failThrice()
        // Chosen again: its count starts over, three more to stop it.
        f.panel.select(nil)
        f.panel.select(SkinPanelFixture.narrow)
        try await failThrice()
        f.panel.skinFilesDidChange(SkinPanelFixture.narrow)
        // Failures right after the change (a half-saved skin) do not count:
        // three of them within 2 s, and the next open still tries.
        for _ in 1...3 {
            let count = f.host.surfaces.count
            f.panel.panelWillOpen()
            #expect(f.panel.phase == .loading)
            try await waitForDashboard { f.host.surfaces.count == count + 1 && f.panel.phase == .base }
            f.panel.panelDidClose()
        }
        f.panel.panelWillOpen()
        #expect(f.panel.phase == .loading)
    }

    /// The 皮肤 page still checks a skin that fell back: clicking it again
    /// is choosing it again, its reason and count cleared.
    @Test func clickingTheCheckedSkinAgainClearsItsCountAndTriesAgain() async throws {
        let f = SkinPanelFixture(loadTimeout: .milliseconds(40))
        defer { f.clean() }
        await f.panel.refreshList()
        f.panel.select(SkinPanelFixture.narrow)
        for attempt in 1...3 {
            f.panel.panelWillOpen()
            try await waitForDashboard { f.host.surfaces.count == attempt && f.panel.phase == .base }
            if attempt < 3 { f.panel.panelDidClose() }
        }
        // Stopped, the panel still open on the base panel with the notice.
        #expect(f.panel.showsFailureNotice && f.panel.problems[SkinPanelFixture.narrow] == "加载超时")
        f.panel.select(SkinPanelFixture.narrow)
        #expect(f.panel.problems[SkinPanelFixture.narrow] == nil && !f.panel.showsFailureNotice)
        #expect(f.panel.phase == .loading)
        try await waitForDashboard { f.host.surfaces.count == 4 && f.panel.phase == .base }
        f.panel.panelDidClose()

        // While closed it only clears the count: the next open tries again.
        for _ in 1...2 {
            let count = f.host.surfaces.count
            f.panel.panelWillOpen()
            try await waitForDashboard { f.host.surfaces.count == count + 1 && f.panel.phase == .base }
            f.panel.panelDidClose()
        }
        f.panel.select(SkinPanelFixture.narrow)
        #expect(f.panel.phase == .base && f.host.surfaces.count == 6)
        f.panel.panelWillOpen()
        #expect(f.panel.phase == .loading)

        // A skin already on screen stays as it is.
        let shown = try await f.showReady(SkinPanelFixture.wide)
        f.panel.select(SkinPanelFixture.wide)
        #expect(f.panel.surface === shown && f.panel.phase == .ready)
    }

    @Test func aFailedHostCheckIsUndoneNeitherByRetryNorByChoosingAgain() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        try await f.showReady(SkinPanelFixture.narrow)
        f.host.failure = .engineMain
        try await waitForDashboard { f.panel.unsupported }
        f.panel.retry()
        f.panel.select(SkinPanelFixture.narrow)
        f.panel.select(SkinPanelFixture.wide)
        f.panel.panelDidClose()
        f.panel.panelWillOpen()
        #expect(f.panel.phase == .base && f.state.selectedSkinID == nil && f.host.surfaces.count == 1)
        #expect(!f.panel.showsFailureNotice)
    }

    /// The status item's 「恢复默认面板」 is choosing the default panel:
    /// saved, so a relaunch keeps it.
    @Test func theStatusMenuRestoresTheDefaultPanelForGood() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        surface.answersHeartbeats = false
        var opened = 0, quit = 0
        _ = NSApplication.shared
        // Items hold their target weakly: the owner keeps it (the status item's controller in the app).
        let owner = SkinStatusMenu(restoreDefault: { f.panel.select(nil) },
                                   openSettings: { opened += 1 }, quit: { quit += 1 })
        let menu = owner.make()
        #expect(menu.items.filter { !$0.isSeparatorItem }.map(\.title) == ["恢复默认面板", "设置…", "退出"])
        menu.performActionForItem(at: 0)
        #expect(f.state.selectedSkinID == nil && f.panel.phase == .base && f.panel.surface == nil)
        #expect(f.defaults.string(forKey: AppState.selectedSkinKey) == nil)
        #expect(!f.panel.showsFailureNotice)
        menu.performActionForItem(at: 1)
        menu.performActionForItem(at: 3)
        #expect(opened == 1 && quit == 1)
        withExtendedLifetime(owner) {}
    }

    // MARK: Push

    @Test func changesWhileShownArePushedAtMostEvery250msLatestOnly() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        let first = ContinuousClock.now
        #expect(surface.delivered.count == 1)

        for mode in [QuotaDisplayMode.remaining, .used, .remaining] {
            f.state.interfaceStyle.quotaDisplayMode = mode
        }
        try await waitForDashboard { surface.delivered.count == 2 }
        #expect(ContinuousClock.now - first >= .milliseconds(240))
        let meta = try #require(try surface.lastData()["meta"] as? [String: Any])
        #expect(meta["quotaDisplayMode"] as? String == "remaining")
        try await Task.sleep(for: .milliseconds(400))
        #expect(surface.delivered.count == 2)
    }

    @Test func closingDropsAPendingPushAndReopeningPushesTheLatest() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        f.state.interfaceStyle.quotaDisplayMode = .remaining
        try await Task.sleep(for: .milliseconds(20))
        f.panel.panelDidClose()
        f.state.interfaceStyle.quotaDisplayMode = .used
        f.panel.dataDidChange()
        try await Task.sleep(for: .milliseconds(400))
        #expect(surface.delivered.count == 1)

        f.panel.panelWillOpen()
        #expect(surface.delivered.count == 2)
        let meta = try #require(try surface.lastData()["meta"] as? [String: Any])
        #expect(meta["quotaDisplayMode"] as? String == "used")
    }

    @Test func pushingStartsNoRead() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        await f.state.fetchUsageData()
        try await waitForDashboard { f.state.activity != nil }
        let before = (f.reads.usage, f.reads.activity)

        let surface = try await f.showReady(SkinPanelFixture.narrow)
        f.state.syncStatus = .syncing
        f.panel.dataDidChange()
        try await waitForDashboard { surface.delivered.count == 2 }
        f.panel.panelDidClose()
        f.panel.panelWillOpen()
        #expect(surface.delivered.count == 3)
        let usage = try #require(try surface.lastData()["usage"] as? [String: Any])
        #expect((usage["total"] as? [String: Any])?["costUsd"] as? Double == 1.5)
        #expect((f.reads.usage, f.reads.activity) == before)
    }

    @Test func aRevokedViewGetsNoData() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        surface.isVerified = false
        f.panel.panelDidClose()
        f.panel.panelWillOpen()
        f.panel.dataDidChange()
        try await Task.sleep(for: .milliseconds(300))
        #expect(surface.delivered.count == 1)
    }
}
