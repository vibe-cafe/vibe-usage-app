import AppKit
import Foundation
import Observation
import SwiftUI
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
    var onAction: ((Any) -> SkinActionReceipt)?
    var onShow: ((StubSkinSurface) -> Void)?
    private(set) var shown: SkinPackage?
    private(set) var delivered: [Data] = []

    /// Off: the page stops answering heartbeats, as if stuck in a loop.
    var answersHeartbeats = true
    private(set) var heartbeats = 0

    func show(_ package: SkinPackage, preview: Bool) throws {
        shown = package
        onShow?(self)
    }
    var holdFirstDraw = false
    var drawReceipt: (@MainActor () -> Void)?
    func deliver(_ payload: Data, afterDrawing: (@MainActor () -> Void)?) {
        delivered.append(payload)
        if holdFirstDraw { drawReceipt = afterDrawing } else { afterDrawing?() }
    }

    func heartbeat(_ answered: @escaping @MainActor () -> Void) {
        heartbeats += 1
        guard answersHeartbeats else { return }
        Task { @MainActor in answered() }
    }

    /// What the page's `vibeUsage.action(name, args)` gets back; the real
    /// surface refuses a page the panel no longer listens to.
    func call(_ name: String, _ args: [String: Any]? = nil) -> SkinActionReceipt {
        let payload: Any = args.map { $0 as Any } ?? NSNull()
        return onAction?(["name": name, "args": payload]) ?? .rejected(.unavailable)
    }

    /// The `data` of the last snapshot handed over.
    func lastData() throws -> [String: Any] {
        let payload = try #require(delivered.last)
        let json = try #require(try JSONSerialization.jsonObject(with: payload) as? [String: Any])
        return try #require(json["data"] as? [String: Any])
    }
}

/// Each call supplies a new view. A gate can hold the host's check in flight.
@MainActor
@Observable
final class StubSkinHost: SkinViewHost {
    var failure: SkinHostError?
    /// Keep pages in load order, without retaining the panel's empty spare.
    var surfaces: [StubSkinSurface] = []
    private(set) var checksStarted = 0
    private(set) weak var lastCreated: StubSkinSurface?
    var checkGate: AsyncGate?

    func makeSurface() async throws -> any SkinPanelSurface {
        let surface = StubSkinSurface()
        checksStarted += 1
        lastCreated = surface
        surface.onShow = { [weak self] in self?.surfaces.append($0) }
        await checkGate?.wait()
        if let failure { throw failure }
        return surface
    }

}

/// A clock that moves only when a test moves it: the panel's push spacing
/// and quota tick without waiting in real time.
final class ManualClock: Clock, @unchecked Sendable {
    struct Instant: InstantProtocol {
        let offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private struct Sleeper {
        let id: Int
        let deadline: Instant
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    private var current = Instant(offset: .zero)
    private var sleepers: [Sleeper] = []
    private var cancelledEarly: Set<Int> = []
    private var nextID = 0

    var now: Instant { locked { current } }
    var minimumResolution: Duration { .zero }
    /// Tasks waiting on this clock.
    var sleeping: Int { locked { sleepers.count } }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = locked {
            nextID += 1
            return nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let outcome: Result<Void, any Error>? = locked {
                    if cancelledEarly.remove(id) != nil { return .failure(CancellationError()) }
                    if !(current < deadline) { return .success(()) }
                    sleepers.append(Sleeper(id: id, deadline: deadline, continuation: continuation))
                    return nil
                }
                if let outcome { continuation.resume(with: outcome) }
            }
        } onCancel: {
            let sleeper: Sleeper? = locked {
                guard let index = sleepers.firstIndex(where: { $0.id == id }) else {
                    cancelledEarly.insert(id)
                    return nil
                }
                return sleepers.remove(at: index)
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Moves time on and wakes every task due by then.
    func advance(by duration: Duration) {
        let due: [Sleeper] = locked {
            current = current.advanced(by: duration)
            let due = sleepers.filter { !(current < $0.deadline) }
            sleepers.removeAll { !(current < $0.deadline) }
            return due
        }
        due.forEach { $0.continuation.resume() }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

/// The user's inputs in the skin's view, sent by the test.
@MainActor
final class StubSkinInput: SkinInputSource {
    private(set) weak var watched: NSView?
    private var report: (@MainActor (SkinUserInput) -> Void)?

    func watch(_ view: NSView, report: @escaping @MainActor (SkinUserInput) -> Void) {
        watched = view
        self.report = report
    }

    func stop() {
        watched = nil
        report = nil
    }

    func send(_ input: SkinUserInput) { report?(input) }
}

private final class NoZCodeKeyStore: ZCodeAPIKeyStoring {
    func load(for region: ZCodeQuotaRegion) throws -> String? { nil }
    func store(_ value: String?, for region: ZCodeQuotaRegion) throws {}
}

@MainActor
final class SkinPanelFixture {
    final class Reads {
        var usage = 0
        var activity = 0
        var activeSeconds: (FilterState) -> Int = { _ in 60 }
        /// Holds the activity answer until opened.
        var activityGate: AsyncGate?
        /// Holds the usage answer until opened.
        var usageGate: AsyncGate?
        /// The usage read fails (offline, a server error).
        var usageFails = false
        /// The usage answer's rows for a period; nil: one Codex row of $1.50.
        var rows: ((UsageQueryRange) -> [UsageBucket])?
    }

    /// The config, instant and Sparkle offer supplied by the fixture.
    final class Inputs {
        var savedConfig: VibeUsageConfig?
        /// Whole seconds, so instants and pace come out exact.
        var now = Date(timeIntervalSinceReferenceDate: Date.timeIntervalSinceReferenceDate.rounded(.down))
        var update: String?
    }

    /// The browser the panel would open, Settings, Sparkle and quitting, and
    /// the clock its presses and cooldowns are timed by.
    final class World {
        var opened: [URL] = []
        var settings: [SettingsDestination] = []
        var updateChecks = 0
        var quits = 0
        var now = ContinuousClock.now
    }

    let domain = TestPreferences.makeDomain("SkinPanel")
    let root = FileManager.default.temporaryDirectory.appending(path: "SkinPanel-\(UUID().uuidString)")
    let host = StubSkinHost()
    let reads = Reads()
    let inputs = Inputs()
    let clock = ManualClock()
    /// The user's presses in the skin's view.
    let user = StubSkinInput()
    let world = World()
    /// Day changes go here only, never to the process's other tests.
    let notifications = NotificationCenter()
    let state: AppState
    let panel: SkinPanel
    var defaults: UserDefaults { UserDefaults(suiteName: domain)! }

    static let narrow = "vibe-usage.fixture-360"
    static let wide = "vibe-usage.fixture-640"

    init(style: InterfaceStyle = .modern, savedSkin: String? = nil, loadTimeout: Duration = .seconds(3),
         heartbeat: Duration = .seconds(1), providers: [ProviderRateLimit.Provider] = [], linked: Bool = true,
         storage: SkinStorage? = nil, appliesAppearancePreference: Bool = false) {
        let preference = InterfaceStylePreference(domain: domain, rollout: .externalTest,
                                                  appliesAppearancePreference: appliesAppearancePreference)
        preference.select(style)
        let defaults = UserDefaults(suiteName: domain)!
        if let savedSkin { defaults.set(savedSkin, forKey: AppState.selectedSkinKey) }
        if !providers.isEmpty {
            defaults.set(true, forKey: QuotaSelectionPreferences.initializedKey)
            defaults.set(providers.map(\.rawValue), forKey: QuotaSelectionPreferences.selectedIDsKey)
            defaults.set(providers.map(\.rawValue), forKey: QuotaSelectionPreferences.orderKey)
        }
        let reads = reads
        let inputs = inputs
        let now = inputs.now
        state = AppState(
            initialConfig: linked ? VibeUsageConfig(apiKey: "fixture", apiUrl: "https://example.test") : nil,
            loadConfig: { inputs.savedConfig },
            usageFetcher: { _, _, range in
                reads.usage += 1
                await reads.usageGate?.wait()
                if reads.usageFails { throw URLError(.notConnectedToInternet) }
                let rows = reads.rows?(range) ?? [Self.bucket(at: now)]
                return UsageResponse(buckets: rows, hasAnyData: true, names: nil)
            },
            activityFetcher: { _, _, _, filters, _ in
                reads.activity += 1
                await reads.activityGate?.wait()
                let seconds = reads.activeSeconds(filters)
                return UsageActivity(activeSeconds: seconds, workSeconds: seconds, parallel: 1, series: [],
                                     firstBucketStart: "2020-01-01T00:00:00Z")
            },
            quotaDefaults: defaults, zCodeAPIKeyStore: NoZCodeKeyStore(),
            quotaProductDiscoverer: {
                QuotaProductRegistry.catalog.map { QuotaProduct(provider: $0.0, availability: $0.1, isDetected: true) }
            },
            interfaceStyle: preference, notificationCenter: notifications
        )
        state.usageNow = { inputs.now }
        if !providers.isEmpty { state.initializeQuotaProducts() }
        panel = SkinPanel(
            appState: state,
            library: SkinLibrary(root: root, builtIns: BuiltInSkins.folders(includingFixtures: true), interface: .current),
            host: host, updateVersion: { inputs.update },
            loadTimeout: loadTimeout, heartbeat: heartbeat, pushClock: clock, notificationCenter: notifications,
            inputSource: user, openURL: { [world] in world.opened.append($0) },
            openSettings: { [world] in world.settings.append($0) }, checkForUpdates: { [world] in world.updateChecks += 1 },
            quit: { [world] in world.quits += 1 }, now: { [world] in world.now }, storage: storage
        )
    }

    /// One usage row at `instant`.
    nonisolated static func bucket(at instant: Date, source: String = "codex", model: String = "gpt", project: String = "p",
                       host: String = "mac", cost: Double = 1.5) -> UsageBucket {
        UsageBucket(source: source, model: model, project: project, hostname: host,
                    bucketStart: instant.formatted(.iso8601), inputTokens: 10, outputTokens: 0,
                    cacheCreation5mTokens: nil, cacheCreation1hTokens: nil, cachedInputTokens: 0,
                    reasoningOutputTokens: 0, totalTokens: 10, estimatedCost: cost)
    }

    func clean() {
        panel.panelDidClose()
        TestPreferences.remove(domain)
        try? FileManager.default.removeItem(at: root)
    }

    /// Lets woken tasks and observation callbacks run.
    func settle() async {
        try? await Task.sleep(for: .milliseconds(20))
    }

    /// Moves the push clock on, once every task waiting on it is in place.
    func advance(_ duration: Duration) async {
        await settle()
        clock.advance(by: duration)
        await settle()
    }

    /// Snapshot number `count`, once the 250 ms spacing has passed.
    func push(_ count: Int, on surface: StubSkinSurface) async throws -> [String: Any] {
        await advance(.milliseconds(250))
        try await waitForDashboard { surface.delivered.count >= count }
        #expect(surface.delivered.count == count)
        return try surface.lastData()
    }

    func later(_ seconds: TimeInterval) {
        inputs.now = inputs.now.addingTimeInterval(seconds)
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
        surface.onPageEvent?(.loading)
        surface.onPageEvent?(.ready)
        try #require(panel.phase == .ready)
        return surface
    }
}

@MainActor
@Suite(.serialized)
struct SkinPanelTests {
    // MARK: Switch

    @Test func rolloutCoversBothChannels() {
        for (released, preview, stableOn, previewOn) in [
            (false, false, false, false), (false, true, false, true),
            (true, false, true, true), (true, true, true, true)
        ] {
            for (channel, enabled) in [(UpdateChannel.stable, stableOn), (.preview, previewOn)] {
                #expect(SkinFeature.isEnabled(channel: channel, released: released, preview: preview,
                                              debugOverride: false) == enabled)
                #expect(SkinFeature.isEnabled(channel: channel, released: released, preview: preview,
                                              debugOverride: true))
            }
        }
    }

    @Test func aBuildWithoutAFeedUsesStableAndOnlyDebugHonorsTheEnvironment() {
        let f = SkinPanelFixture()
        defer { f.clean() }
        f.defaults.set("preview", forKey: "updateChannel")
        let updater = UpdaterViewModel(defaults: f.defaults)
        #expect(!updater.isAvailable && updater.updateChannel == .preview)
        for (debug, value, enabled) in [(false, "1", false), (true, "0", false), (true, "1", true)] {
            let feature = SkinFeature(updater: updater, released: false, preview: true, debug: debug,
                                      environment: ["VIBE_USAGE_SKINS": value]) { f.panel }
            #expect((feature.panel != nil) == enabled)
        }
        let released = SkinFeature(updater: updater, released: true, preview: false, environment: [:]) { f.panel }
        #expect(released.panel === f.panel)
        let build = SkinFeature(updater: updater, released: false, preview: false,
                                environment: ["VIBE_USAGE_SKINS": "1"]) { f.panel }
        #expect((build.panel != nil) == AppConfig.isDev)
        // The shipped switch: an external test bundle (no feed) has skins too.
        let shipped = SkinFeature(updater: updater, environment: [:]) { f.panel }
        #expect(shipped.panel === f.panel)
    }

    /// The shipped switch (released 2026-12-06): skins on the stable channel,
    /// and a channel change in either direction keeps the panel, the saved
    /// skin, its page and the diagnostic field.
    @Test func theShippedSwitchKeepsTheSkinThroughChannelChanges() async throws {
        #expect(AppConfig.skinsReleased)
        let id = SkinPanelFixture.narrow
        let f = SkinPanelFixture(savedSkin: id)
        defer { f.clean() }
        let updateHost = try UpdateTestHost(domain: f.domain)
        let updater = UpdaterViewModel(defaults: f.defaults, updater: updateHost.makeUpdater())
        #expect(updater.isAvailable && updater.updateChannel == .stable)
        f.state.rateLimitPanelVisibilityChanged(visible: true)
        var creations = 0
        let feature = SkinFeature(updater: updater, environment: [:]) {
            creations += 1
            return f.panel
        }
        #expect(creations == 1 && feature.panel === f.panel && f.state.selectedSkinID == id)
        try await waitForDashboard { f.host.surfaces.first?.shown != nil }
        let page = try #require(f.host.surfaces.first)
        page.onPageEvent?(.ready)
        #expect(f.panel.phase == .ready && f.state.skinOwnsPanel)

        updater.sessionDidChange(true)
        for channel in [UpdateChannel.preview, .stable, .preview, .stable] {
            updater.selectUpdateChannel(channel)
            #expect(creations == 1 && feature.panel === f.panel)
            #expect(f.state.selectedSkinID == id && f.state.skinOwnsPanel)
            #expect(f.panel.phase == .ready && f.panel.surface === page)
            #expect(feature.panel?.appearanceTab == .skins && feature.panel?.diagnosticSkinKind == .builtIn)
        }
        #expect(f.host.surfaces.count == 1)
        #expect(f.reads.usage == 0 && f.reads.activity == 0)
    }

    /// Preview-only (the trial before 2026-12-06, and a withdrawal to preview
    /// users with `skinsReleased` off): leaving preview hides the skin.
    @Test(arguments: [InterfaceStyle.classic, .modern])
    func changingChannelRestoresAndSuspendsTheVisibleSkin(style: InterfaceStyle) async throws {
        let id = SkinPanelFixture.narrow
        let f = SkinPanelFixture(style: style, savedSkin: id)
        defer { f.clean() }
        let updateHost = try UpdateTestHost(domain: f.domain)
        let updater = UpdaterViewModel(defaults: f.defaults, updater: updateHost.makeUpdater())
        var creations = 0
        let feature = SkinFeature(updater: updater, released: false, preview: true, environment: [:]) {
            creations += 1
            return f.panel
        }
        f.state.rateLimitPanelVisibilityChanged(visible: true)
        #expect(creations == 0 && f.state.selectedSkinID == nil)
        #expect(feature.panel?.appearanceTab == nil)
        #expect(feature.panel?.diagnosticSkinKind == nil)
        #expect(f.host.surfaces.isEmpty)

        // The chosen channel applies even while Sparkle still uses the old feed.
        updater.sessionDidChange(true)
        updater.selectUpdateChannel(.preview)
        #expect(creations == 1 && f.state.selectedSkinID == id)
        #expect(feature.panel?.appearanceTab == .skins)
        try await waitForDashboard { f.host.surfaces.first?.shown != nil }
        let page = try #require(f.host.surfaces.first)
        page.onPageEvent?(.ready)
        #expect(f.panel.phase == .ready && f.state.skinOwnsPanel)
        #expect(feature.panel?.diagnosticSkinKind == .builtIn)
        let manifest = try #require(f.panel.skins.first { $0.id == id })
        let preview = try #require(f.panel.preview(manifest))
        try await waitForDashboard { preview.surface != nil }
        try await waitForDashboard { f.panel.spareSurface != nil }
        #expect(preview.surface !== f.panel.spareSurface && f.host.checksStarted == 3)
        let oldAction = try #require(page.onAction)

        updater.selectUpdateChannel(.stable)
        #expect(feature.panel?.appearanceTab == nil)
        #expect(feature.panel?.diagnosticSkinKind == nil)
        #expect(f.state.selectedSkinID == nil && f.state.interfaceStyle.current == style)
        #expect(f.panel.phase == .base && !f.state.skinOwnsPanel && f.panel.surface == nil)
        #expect(f.panel.previews.isEmpty && preview.surface == nil)
        #expect(oldAction(["name": "resizeHeight", "args": ["height": 300]]) == .rejected(.unavailable))
        #expect(f.defaults.string(forKey: AppState.selectedSkinKey) == id)
        await f.settle()
        #expect(f.host.surfaces.count == 2)

        updater.selectUpdateChannel(.preview)
        #expect(creations == 1 && f.state.selectedSkinID == id)
        #expect(feature.panel?.appearanceTab == .skins)
        try await waitForDashboard { f.host.surfaces.count == 3 && f.host.surfaces.last?.shown != nil }
        updater.selectUpdateChannel(.stable)
        #expect(f.reads.usage == 0 && f.reads.activity == 0)
    }

    @Test func tabsRememberTheSkinAndAcceptTheFrozenSettingsDestination() async throws {
        let f = SkinPanelFixture(linked: false)
        defer { f.clean() }
        await f.panel.refreshList()
        let navigation = SettingsNavigation()
        navigation.open(.page(.appearance), zCodeKeyConfigured: false, skinPanel: f.panel)
        #expect(f.panel.appearanceTab == .native && f.host.checksStarted == 0)
        navigation.open(.skins, zCodeKeyConfigured: false, skinPanel: f.panel)
        #expect(navigation.page == .appearance && f.panel.appearanceTab == .skins)
        #expect(f.state.selectedSkinID == BuiltInSkins.minimalID)
        f.panel.select(SkinPanelFixture.wide)
        f.panel.selectAppearanceTab(.native)
        #expect(f.state.selectedSkinID == nil && f.panel.phase == .base)
        // A new app and panel reading the same preference domain.
        let state = AppState(loadConfig: { nil }, quotaDefaults: f.defaults)
        let panel = SkinPanel(appState: state, library: f.panel.library, host: StubSkinHost())
        state.restoreSkinSelection()
        #expect(panel.appearanceTab == .native)
        panel.selectAppearanceTab(.skins)
        #expect(state.selectedSkinID == SkinPanelFixture.wide)
    }

    @Test func tabsRestoreAMigratedSkinChoice() async throws {
        let id = SkinPanelFixture.wide
        let f = SkinPanelFixture(savedSkin: id, linked: false)
        defer { f.clean() }
        try #require(f.state.lastSkinID == nil)

        f.state.restoreSkinSelection()
        #expect(f.state.selectedSkinID == id && f.panel.appearanceTab == .skins)
        await f.panel.refreshList()
        try #require(f.panel.skins.contains { $0.id == id })

        f.panel.selectAppearanceTab(.native)
        #expect(f.state.selectedSkinID == nil && f.panel.appearanceTab == .native)
        f.panel.selectAppearanceTab(.skins)
        #expect(f.state.selectedSkinID == id)
        #expect(f.panel.appearanceTab == .skins)
    }

    @Test func theSkinsTabRestoresTheRememberedSkinBeforeTheListLoads() throws {
        let id = SkinPanelFixture.wide
        let f = SkinPanelFixture(linked: false)
        defer { f.clean() }
        f.state.selectSkin(id)
        f.state.selectSkin(nil)
        try #require(f.panel.skins.isEmpty)

        f.panel.selectAppearanceTab(.skins)
        #expect(f.state.selectedSkinID == id)
        #expect(f.panel.appearanceTab == .skins)
    }

    @Test func appearanceOnNativeTabNeverPrewarmsAndSurvivesChannelChanges() async throws {
        _ = NSApplication.shared
        let f = SkinPanelFixture()
        defer { f.clean() }
        f.defaults.set("preview", forKey: "updateChannel")
        let updateHost = try UpdateTestHost(domain: f.domain)
        let updater = UpdaterViewModel(defaults: f.defaults, updater: updateHost.makeUpdater())
        let feature = SkinFeature(updater: updater, released: false, preview: true, environment: [:]) { f.panel }
        let navigation = SettingsNavigation()
        navigation.page = .appearance
        let model = SettingsModel(appState: f.state)
        model.copiedDiagnosticSummary = "当前皮肤：内置"
        let host = NSHostingView(rootView: SettingsWindowContent()
            .environment(f.state).environment(model).environment(navigation).environmentObject(updater)
            .environment(\.settingsStaticPreview, true)
            .modifier(SkinFeatureEnvironment(skins: feature)))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: SettingsTheme.windowSize),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        await f.settle()
        #expect(f.panel.appearanceTab == .native && f.host.checksStarted == 0)
        updater.selectUpdateChannel(.stable)
        try await waitForDashboard { model.copiedDiagnosticSummary == nil }
        #expect(navigation.page == .appearance && feature.panel == nil)
        updater.selectUpdateChannel(.preview)
        await f.settle()
        #expect(feature.panel?.appearanceTab == .native && f.host.checksStarted == 0)
        f.panel.selectAppearanceTab(.skins)
        try await waitForDashboard { f.host.checksStarted >= 2 }
        withExtendedLifetime(window) {}
    }

    @Test func theBridgeCarriesThisInterfaceAndServesEachFileType() {
        let script = SkinBridge.script()
        #expect(script.injectionTime == .atDocumentStart && script.isForMainFrameOnly)
        #expect(script.source.contains("interfaceVersion: 1,"))
        #expect(script.source.contains(#"capabilities: freeze(["account","activity","app","checkForUpdates","meta","#
            + #""openSettings","openWeb","quit","quota","refreshQuotas","resizeHeight","setFilters","setPeriod","storage","sync","#
            + #""syncUsage","usage","useDefaultPanel"])"#))
        #expect(script.source.contains(#"const outside = freeze(["openWeb","setPeriod","setFilters","syncUsage","#
            + #""refreshQuotas","openSettings","checkForUpdates","quit"]);"#))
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
        try await waitForDashboard { f.host.surfaces.first?.shown != nil }
        let page = try #require(f.host.surfaces.first)
        page.onPageEvent?(.ready)
        f.panel.panelWillOpen()
        #expect(f.panel.phase == .ready && f.panel.surface === page && f.host.surfaces.count == 1)
    }

    @Test func aSavedChoiceThatIsGoneReturnsToTheDefaultPanel() async throws {
        let f = SkinPanelFixture(savedSkin: "removed-skin")
        defer { f.clean() }
        f.state.restoreSkinSelection()
        await f.panel.start(idleDelay: .zero)
        #expect(f.state.selectedSkinID == nil)
        #expect(f.defaults.string(forKey: AppState.selectedSkinKey) == nil)
        try await Task.sleep(for: .milliseconds(20))
        #expect(f.host.surfaces.isEmpty)
    }

    // MARK: Lifecycle

    @Test func aChoiceWhileClosedIsReadyAtFirstOpenWithFreshFiguresAndItsRequestedHeight() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        await f.panel.refreshList()
        f.panel.select(SkinPanelFixture.narrow)
        #expect(f.state.selectedSkinID == SkinPanelFixture.narrow)
        #expect(f.defaults.string(forKey: AppState.selectedSkinKey) == SkinPanelFixture.narrow)
        #expect(f.panel.phase == .loading && f.panel.size == CGSize(width: 360, height: 420))
        try await waitForDashboard { f.host.surfaces.first?.shown != nil }
        let surface = try #require(f.host.surfaces.first)
        #expect(surface.shown?.manifest.id == SkinPanelFixture.narrow)
        surface.onPageEvent?(.loading)
        surface.onPageEvent?(.ready)
        #expect(surface.call("resizeHeight", ["height": 305]) == .ok)
        #expect(surface.call("openSettings") == .rejected(.unavailable))
        f.state.syncStatus = .syncing
        await f.settle()
        #expect(surface.delivered.isEmpty && surface.heartbeats == 0 && f.user.watched == nil)
        #expect(f.reads.usage == 0 && f.reads.activity == 0)

        f.panel.panelWillOpen()
        #expect(f.panel.phase == .ready && f.panel.surface === surface && f.host.surfaces.count == 1)
        #expect(f.panel.size == CGSize(width: 360, height: 305) && surface.delivered.count == 1)
        let payload = try #require(try JSONSerialization.jsonObject(with: surface.delivered[0]) as? [String: Any])
        #expect(payload["interfaceVersion"] as? Int == 1)
        let data = try surface.lastData()
        #expect((data["sync"] as? [String: Any])?["state"] as? String == "syncing")
        #expect(Set(data.keys) == ["meta", "app", "account", "sync", "usage", "activity", "quota"])
    }

    @Test func switchingWhileOpenKeepsTheShownPageAndSizeUntilTheNewPageIsReady() async throws {
        let folder = TemporaryFolder()
        let storage = SkinStorage(root: folder.url)
        let f = SkinPanelFixture(storage: storage)
        defer { f.clean() }
        let old = try await f.showReady(SkinPanelFixture.narrow)
        #expect(old.call("storage.set", ["key": "x", "value": "0"]) == .ok)
        let container = NSHostingView(rootView: SkinPanelView(skin: f.panel).environment(f.state))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 360, height: 420),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = container
        container.layoutSubtreeIfNeeded()
        try #require(old.view.isDescendant(of: container))
        let lateEvents = try #require(old.onPageEvent)
        let lateAction = try #require(old.onAction)
        #expect(old.call("resizeHeight", ["height": 315]) == .ok)
        try await waitForDashboard { f.panel.size == CGSize(width: 360, height: 315) }
        PopoverPanelResize.resize(window, width: 360, height: 315)
        f.user.send(.pressed)
        f.panel.dataDidChange()

        try await waitForDashboard { f.panel.spareSurface != nil }
        let next = try #require(f.panel.spareSurface as? StubSkinSurface)
        f.panel.select(SkinPanelFixture.wide)
        #expect(next.shown == nil && f.panel.surface === old && f.panel.phase == .ready)
        #expect(f.state.skinOwnsPanel)
        #expect(old.onAction == nil && f.user.watched == nil)
        container.layoutSubtreeIfNeeded()
        #expect(!f.panel.acceptsPageInput && old.view.isDescendant(of: container))
        #expect(lateAction(["name": "openSettings"]) == .rejected(.unavailable))
        #expect(lateAction(["name": "storage.set", "args": ["key": "x", "value": "1"]]) == .rejected(.unavailable))
        #expect(storage.get("x", skin: SkinPanelFixture.narrow, scope: f.state.accountFingerprint) == "0")
        #expect(lateAction(["name": "resizeHeight", "args": ["height": 800]]) == .rejected(.unavailable))
        try await waitForDashboard { next.shown != nil }
        #expect(f.host.checksStarted == 2 && f.panel.spareSurface == nil)
        next.onPageEvent?(.loading)
        lateEvents(.ready)
        lateEvents(.terminated)
        await f.advance(.milliseconds(250))
        #expect(old.delivered.count == 1 && next.delivered.isEmpty && f.world.settings.isEmpty)
        #expect(f.panel.surface === old && f.panel.size == CGSize(width: 360, height: 315))
        container.layoutSubtreeIfNeeded()
        #expect(old.view.window === window && next.view.window === window)
        let mounted = try #require(next.view.superview)
        #expect(next.view.frame.size == CGSize(width: 640, height: 420))
        next.holdFirstDraw = true
        next.onPageEvent?(.ready)
        let receipt = try #require(next.drawReceipt)
        #expect(next.delivered.count == 1 && f.panel.surface === old && f.user.watched == nil)
        // AppKit orders sibling views back to front. SwiftUI may wrap each page.
        let ancestor = try #require(old.view.ancestorShared(with: next.view))
        let front = try #require(ancestor.subviews.firstIndex { old.view.isDescendant(of: $0) })
        let back = try #require(ancestor.subviews.firstIndex { next.view.isDescendant(of: $0) })
        #expect(back < front)
        let point = CGPoint(x: container.bounds.midX, y: container.bounds.midY)
        let hit = try #require(container.hitTest(point))
        #expect(!hit.isDescendant(of: next.view))
        #expect(next.call("resizeHeight", ["height": 350]) == .ok)
        var swapSizes: [CGSize] = []
        f.panel.layoutWindow = { [weak panel = f.panel, weak window] in
            guard let size = panel?.size, let window else { return }
            PopoverPanelResize.resize(window, width: size.width, height: size.height)
            window.contentView?.layoutSubtreeIfNeeded()
            swapSizes.append(window.frame.size)
        }
        #expect(f.panel.size == CGSize(width: 360, height: 315) && swapSizes.isEmpty)
        receipt()
        #expect(swapSizes == [CGSize(width: 640, height: 350)] && f.panel.surface === next)
        #expect(old.view.window == nil && next.view.window === window && next.view.superview === mounted)
        #expect(next.view.frame.size == CGSize(width: 640, height: 350))
        #expect(f.user.watched === next.view && f.panel.acceptsPageInput)
        #expect(container.hitTest(point)?.isDescendant(of: next.view) == true)
        #expect(f.reads.usage == 0 && f.reads.activity == 0)
        try await waitForDashboard { f.panel.spareSurface != nil }
        #expect(f.host.checksStarted == 3 && f.panel.spareSurface !== next)
    }

    @Test(arguments: [InterfaceStyle.classic, .modern], [false, true])
    func openBasePanelSwapsToNarrowSkinOnce(style: InterfaceStyle, drawTimesOut: Bool) async throws {
        let f = SkinPanelFixture(style: style)
        defer { f.clean() }
        let layout = ModernPanelLayout()
        var modernHeight = PopoverPanelSize.classicHeight
        let root = PanelRootView(layout: layout) { modernHeight = $0 }
            .environment(\.skinPanel, f.panel).environment(f.state)
            .environmentObject(UpdaterViewModel(defaults: f.defaults))
        let host = NSHostingView(rootView: AnyView(root))
        host.sizingOptions = [.minSize, .maxSize]
        host.translatesAutoresizingMaskIntoConstraints = false
        let window = PopoverPanel(contentRect: CGRect(x: -20_000, y: -20_000, width: 520, height: 620),
                                  styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let content = try #require(window.contentView)
        content.wantsLayer = true
        content.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            host.topAnchor.constraint(equalTo: content.topAnchor),
            host.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])
        // The same resize-then-layout sequence as MenuBarController, including when B first mounts.
        f.panel.layoutWindow = {
            let size = PopoverPanelSize.target(skin: f.panel.size, style: style, modernHeight: modernHeight,
                                              maxHeight: layout.maxHeight)
            PopoverPanelResize.resize(window, width: size.width, height: size.height)
            host.layoutSubtreeIfNeeded()
        }
        defer {
            f.panel.layoutWindow = nil
            window.orderOut(nil)
        }
        f.panel.panelWillOpen()
        window.orderBack(nil)
        content.layoutSubtreeIfNeeded()
        f.panel.layoutWindow?()
        let baseFrame = window.frame
        try #require(window.isVisible && baseFrame.width == 520)
        var frames = [baseFrame]
        let resizes = NotificationCenter.default.publisher(for: NSWindow.didResizeNotification, object: window)
            .sink { _ in
                if frames.last != window.frame { frames.append(window.frame) }
            }
        defer { resizes.cancel() }
        f.panel.select(SkinPanelFixture.narrow)
        #expect(f.panel.phase == .base && f.panel.size == nil && !f.state.skinOwnsPanel)
        try await waitForDashboard { f.host.surfaces.first?.shown != nil }
        let next = try #require(f.host.surfaces.first)
        next.onPageEvent?(.loading)
        host.layoutSubtreeIfNeeded()
        #expect(next.view.window === window)
        #expect(f.panel.phase == .base && f.panel.surface == nil && f.panel.size == nil)
        #expect(next.view.frame.size == CGSize(width: 360, height: 420) && next.delivered.isEmpty)
        #expect(host.fittingSize.width <= next.view.frame.width)
        next.holdFirstDraw = true
        next.onPageEvent?(.ready)
        let receipt = try #require(next.drawReceipt)
        #expect(next.delivered.count == 1 && f.panel.phase == .base && f.panel.size == nil)
        #expect(next.call("resizeHeight", ["height": 288]) == .ok)
        await f.advance(.milliseconds(299))
        #expect(f.panel.phase == .base && f.panel.size == nil && next.heartbeats == 0 && f.user.watched == nil)
        #expect(window.frame == baseFrame)
        if drawTimesOut { await f.advance(.milliseconds(1)) } else { receipt() }
        #expect(f.panel.phase == .ready && f.panel.surface === next)
        #expect(f.state.skinOwnsPanel)
        let target = CGRect(x: baseFrame.maxX - 360, y: baseFrame.maxY - 288, width: 360, height: 288)
        #expect(window.frame == target && next.view.frame.size == target.size)
        receipt() // A late or duplicate receipt cannot swap the page a second time.
        await withCheckedContinuation { turn in
            RunLoop.main.perform { turn.resume() }
        }
        content.layoutSubtreeIfNeeded()
        #expect(window.frame == target && next.view.frame.size == target.size)
        #expect(frames == [baseFrame, target])
        #expect(f.panel.size == target.size && next.delivered.count == 1)
    }

    @Test func aReplacementTimeoutShowsTheNoticeAndCountsAgainstTheSelectedSkin() async throws {
        let f = SkinPanelFixture(loadTimeout: .milliseconds(150))
        defer { f.clean() }
        let old = try await f.showReady(SkinPanelFixture.narrow)
        f.panel.select(SkinPanelFixture.wide)
        #expect(f.panel.surface === old && !f.panel.showsFailureNotice)
        for count in 2...4 {
            try await waitForDashboard { f.host.surfaces.count == count && f.panel.showsFailureNotice }
            #expect(f.panel.phase == .base && f.panel.surface == nil && f.panel.size == nil)
            #expect(f.panel.problems == [SkinPanelFixture.wide: "加载超时"])
            #expect(f.state.selectedSkinID == SkinPanelFixture.wide)
            f.panel.panelDidClose()
            f.panel.panelWillOpen()
        }
        #expect(f.panel.showsFailureNotice && f.host.surfaces.count == 4)
    }

    @Test func anotherChoiceReleasesTheUnfinishedPageAndKeepsTheOriginalOnScreen() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let original = try await f.showReady(SkinPanelFixture.narrow)
        let container = NSView() // No SwiftUI layout pass to unmount the outgoing page.
        container.addSubview(original.view)
        f.panel.select(SkinPanelFixture.wide)
        try await waitForDashboard { f.host.surfaces.last?.shown?.manifest.id == SkinPanelFixture.wide }
        weak var cancelled = f.host.surfaces.removeLast()
        let lateEvent = try #require(cancelled?.onPageEvent)
        let lateAction = try #require(cancelled?.onAction)
        cancelled?.holdFirstDraw = true
        lateEvent(.ready)
        let lateDraw = try #require(cancelled?.drawReceipt)
        f.panel.select("vibe-usage.minimal")
        #expect(cancelled == nil && f.panel.surface === original)
        try await waitForDashboard { f.host.surfaces.last?.shown?.manifest.id == "vibe-usage.minimal" }
        let last = try #require(f.host.surfaces.last)
        lateDraw()
        lateEvent(.ready)
        lateEvent(.failed)
        #expect(lateAction(["name": "useDefaultPanel"]) == .rejected(.unavailable))
        #expect(f.panel.surface === original && f.panel.size == CGSize(width: 360, height: 420))
        #expect(original.view.superview === container)
        last.onPageEvent?(.ready)
        #expect(original.view.superview == nil)
        #expect(f.panel.surface === last && f.panel.size == CGSize(width: 360, height: 244))
        #expect(f.panel.problems.isEmpty && original.delivered.count == 1 && last.delivered.count == 1)
    }

    @Test(arguments: [false, true])
    func closingDuringASwitchKeepsTheOutgoingPageUntilOrderedOut(readyBeforeClose: Bool) async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        try await f.showReady(SkinPanelFixture.narrow)
        weak var outgoing = f.host.surfaces.removeLast()
        f.panel.select(SkinPanelFixture.wide)
        try await waitForDashboard { f.host.surfaces.first?.shown != nil }
        let next = try #require(f.host.surfaces.first)
        #expect(outgoing != nil && f.panel.surface === outgoing)
        next.holdFirstDraw = true
        if readyBeforeClose { next.onPageEvent?(.ready) }
        f.panel.panelWillClose()
        if readyBeforeClose { next.drawReceipt?() } else { next.onPageEvent?(.ready) }
        await f.advance(.milliseconds(300))
        let pushes = readyBeforeClose ? 1 : 0
        #expect(outgoing != nil && f.panel.surface === outgoing && f.panel.size == CGSize(width: 360, height: 420))
        #expect(next.delivered.count == pushes && next.heartbeats == 0 && f.user.watched == nil)
        f.panel.panelDidClose()
        #expect(outgoing != nil && outgoing?.view.window == nil && f.panel.surface === next)
        await f.advance(SkinPanel.warmLifetime)
        #expect(outgoing == nil)
        f.panel.panelWillOpen()
        #expect(f.panel.surface === next && f.panel.phase == .ready && next.delivered.count == pushes + 1)
    }

    enum SwitchInterruption: CaseIterable { case clear, account, server, host }

    @Test(arguments: SwitchInterruption.allCases)
    func interruptingAnOpenSwitchDropsItsCandidate(_ interruption: SwitchInterruption) async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        try await f.showReady(SkinPanelFixture.narrow)
        weak var outgoing = f.host.surfaces.removeLast()
        f.panel.select(SkinPanelFixture.wide)
        try await waitForDashboard { f.host.surfaces.first?.shown != nil }
        weak var incoming = f.host.surfaces.removeLast()
        let lateReady = try #require(incoming?.onPageEvent)
        #expect(outgoing != nil && incoming != nil)
        switch interruption {
        case .clear: f.panel.select(nil)
        case .account: f.state.applyConfig(VibeUsageConfig(apiKey: "another", apiUrl: "https://example.test"))
        case .server: f.state.applyConfig(VibeUsageConfig(apiKey: "fixture", apiUrl: "https://other.test"))
        case .host: f.host.failure = .ruleProbe
        }
        try await waitForDashboard { incoming == nil }
        #expect((outgoing != nil) == (interruption == .clear))
        lateReady(.ready)
        #expect(f.panel.phase != .ready && !f.panel.showsFailureNotice)
    }

    @Test func switchingWhileClosedReplacesThePreparedPage() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        f.panel.select(SkinPanelFixture.narrow)
        try await waitForDashboard { f.host.surfaces.first?.shown != nil }
        let first = try #require(f.host.surfaces.first)
        first.onPageEvent?(.ready)
        try await waitForDashboard { f.panel.spareSurface != nil }
        let spare = try #require(f.panel.spareSurface as? StubSkinSurface)
        #expect(spare.shown == nil && spare.onAction == nil && spare.delivered.isEmpty)
        f.panel.select(SkinPanelFixture.wide)
        #expect(first.onAction == nil && first.onPageEvent == nil)
        try await waitForDashboard { f.host.surfaces.last?.shown?.manifest.id == SkinPanelFixture.wide }
        let second = try #require(f.host.surfaces.last)
        #expect(second === spare && f.host.checksStarted == 2)
        second.onPageEvent?(.ready)
        f.panel.panelWillOpen()
        #expect(f.panel.phase == .ready && f.panel.surface === second && f.host.surfaces.count == 2)
        #expect(f.panel.size == CGSize(width: 640, height: 420))
        #expect(first.delivered.isEmpty && second.delivered.count == 1)
    }

    @Test func openingDuringTheHostCheckJoinsTheLoad() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let gate = AsyncGate()
        f.host.checkGate = gate
        await f.panel.refreshList()
        f.panel.select(SkinPanelFixture.narrow)
        try await waitForDashboard { f.host.checksStarted == 1 }
        let checking = try #require(f.host.lastCreated)
        f.panel.panelWillOpen()
        #expect(f.panel.phase == .loading && f.panel.size == CGSize(width: 360, height: 420))
        #expect(f.panel.surface == nil && checking.shown == nil)
        await gate.open()
        try await waitForDashboard { checking.shown != nil }
        checking.onPageEvent?(.ready)
        #expect(f.panel.surface === checking && f.host.surfaces.count == 1 && checking.delivered.count == 1)
    }

    @Test func switchingDuringVerificationLoadsOnlyTheLastChoiceIntoTheCheckedView() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let gate = AsyncGate()
        f.host.checkGate = gate
        f.panel.select(SkinPanelFixture.narrow)
        try await waitForDashboard { f.host.checksStarted == 1 }
        let checking = try #require(f.host.lastCreated)
        f.panel.select(SkinPanelFixture.wide)
        try await waitForDashboard { f.panel.skins.contains { $0.id == SkinPanelFixture.wide } }
        #expect(checking.shown == nil && f.panel.surface == nil)
        await gate.open()
        try await waitForDashboard { f.panel.surface != nil }
        #expect(f.panel.surface === checking && f.host.surfaces.count == 1)
        #expect(checking.shown?.manifest.id == SkinPanelFixture.wide)
    }

    @Test func rapidSwitchesJoinTheSpareCheckUntilTheLatestPageCanLoad() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        f.panel.panelWillOpen()
        f.panel.select(SkinPanelFixture.narrow)
        try await waitForDashboard { f.host.surfaces.first != nil }
        let first = try #require(f.host.surfaces.first)
        #expect(f.host.checksStarted == 1 && f.panel.spareSurface == nil)
        let gate = AsyncGate()
        f.host.checkGate = gate
        first.onPageEvent?(.ready)
        try await waitForDashboard { f.host.checksStarted == 2 }
        let checking = try #require(f.host.lastCreated)
        f.panel.select(SkinPanelFixture.wide)
        try await waitForDashboard { f.panel.skins.contains { $0.id == SkinPanelFixture.wide } }
        f.panel.select("vibe-usage.minimal")
        try await waitForDashboard { f.panel.skins.contains { $0.id == "vibe-usage.minimal" } }
        #expect(f.panel.surface === first && checking.shown == nil && f.panel.spareSurface == nil)
        await gate.open()
        try await waitForDashboard { checking.shown != nil }
        #expect(checking.shown?.manifest.id == "vibe-usage.minimal" && f.host.checksStarted == 2)
        checking.onPageEvent?(.ready)
        try await waitForDashboard { f.panel.spareSurface != nil }
        #expect(f.panel.surface === checking && f.host.checksStarted == 3)
    }

    enum SpareInterruption: CaseIterable { case clear, hostFailure, quit }

    @Test func pickerPreparesTwoUnboundViewsAndDropsThemWhenItClosesOnDefault() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        await f.panel.start(idleDelay: .zero)
        f.panel.panelWillOpen()
        #expect(f.host.checksStarted == 0)
        f.panel.skinPickerVisible(true)
        try await waitForDashboard { f.host.checksStarted == 2 && f.panel.spareSurface != nil }
        weak var first = f.panel.spareSurface
        weak var second = f.host.lastCreated
        #expect(first !== second && f.host.surfaces.isEmpty)
        f.panel.skinPickerVisible(false)
        try await waitForDashboard { first == nil && second == nil }
        #expect(f.host.checksStarted == 2 && f.state.selectedSkinID == nil)
    }

    @Test func sixPickerChoicesFinishWhileTheNextPreflightIsStillRunning() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        f.panel.panelWillOpen()
        f.panel.skinPickerVisible(true)
        try await waitForDashboard { f.host.checksStarted == 2 && f.panel.spareSurface !== f.host.lastCreated }
        let gate = AsyncGate()
        f.host.checkGate = gate
        defer { Task { await gate.open() } }
        let a = SkinPanelFixture.narrow, b = SkinPanelFixture.wide
        var pages: [String: StubSkinSurface] = [:]
        for id in [a, b] {
            f.panel.select(id)
            try await waitForDashboard { f.host.surfaces.last?.shown?.manifest.id == id }
            let page = try #require(f.host.surfaces.last)
            page.onPageEvent?(.ready)
            pages[id] = page
        }
        for id in [nil, a, b, nil, b, a] {
            f.panel.select(id)
            if let id {
                try await waitForDashboard { f.panel.surface === pages[id] && f.panel.acceptsPageInput }
            } else {
                #expect(f.panel.surface == nil && f.panel.phase == .base)
            }
        }
        #expect(f.host.surfaces.count == 2 && f.host.checksStarted == 3)
        #expect(pages[a]?.delivered.count == 3 && pages[b]?.delivered.count == 3)
    }

    enum WarmInterruption: CaseIterable { case expiry, files, account, server, termination, reload, host, quit }

    @Test(arguments: WarmInterruption.allCases)
    func warmPageIsInertAndReleasedOnInvalidation(_ reason: WarmInterruption) async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        try await f.showReady(SkinPanelFixture.narrow)
        weak var page = f.host.surfaces.removeLast()
        let oldAction = try #require(page?.onAction)
        f.panel.select(nil)
        try await waitForDashboard { f.panel.surface == nil && f.panel.phase == .base }
        // Outside the picker the default panel keeps no empty view; the warm page needs none.
        #expect(f.panel.spareSurface == nil)
        let beats = page?.heartbeats
        f.panel.dataDidChange()
        await f.advance(.seconds(1))
        #expect(page != nil && page?.heartbeats == beats && page?.delivered.count == 1)
        #expect(f.user.watched == nil && page?.view.window == nil && page?.onAction == nil)
        #expect(oldAction(["name": "resizeHeight", "args": ["height": 800]]) == .rejected(.unavailable))
        switch reason {
        case .expiry: await f.advance(SkinPanel.warmLifetime)
        case .files: f.panel.skinFilesDidChange(SkinPanelFixture.narrow)
        case .account: f.state.applyConfig(.init(apiKey: "another", apiUrl: "https://example.test"))
        case .server: f.state.applyConfig(.init(apiKey: "fixture", apiUrl: "https://other.test"))
        case .termination: page?.onPageEvent?(.terminated)
        case .reload: page?.onPageEvent?(.loading)
        case .host: f.host.failure = .webContent
        case .quit: f.notifications.post(name: NSApplication.willTerminateNotification, object: nil)
        }
        try await waitForDashboard { page == nil && f.panel.spareSurface == nil }
        #expect(f.panel.problems.isEmpty)
    }

    @Test func returningToStillDisplayedPageCancelsCandidateAndRenewsSnapshotAndInput() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let original = try await f.showReady(SkinPanelFixture.narrow)
        let oldAction = try #require(original.onAction)
        #expect(original.call("resizeHeight", ["height": 345]) == .ok)
        try await waitForDashboard { f.panel.size?.height == 345 }
        f.user.send(.pressed)
        f.panel.select(SkinPanelFixture.wide)
        try await waitForDashboard { f.host.surfaces.last?.shown?.manifest.id == SkinPanelFixture.wide }
        weak var unfinished = f.host.surfaces.removeLast()
        f.panel.select(SkinPanelFixture.narrow)
        try await waitForDashboard { f.panel.acceptsPageInput && f.panel.surface === original }
        #expect(unfinished == nil && original.delivered.count == 2 && f.panel.size?.height == 345)
        #expect(oldAction(["name": "openSettings"]) == .rejected(.unavailable))
        #expect(original.call("openSettings") == .rejected(.needsUserActivation))
        #expect(f.user.watched === original.view)
    }

    @Test func defaultKeepsTheTwoMostRecentlyDisplayedSkins() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        for id in [SkinPanelFixture.narrow, SkinPanelFixture.wide, "vibe-usage.minimal"] {
            try await f.showReady(id)
            f.panel.select(nil)
        }
        weak var oldest = f.host.surfaces.removeFirst()
        let remaining = f.host.surfaces
        #expect(oldest == nil)
        for (id, page) in zip([SkinPanelFixture.wide, "vibe-usage.minimal"], remaining) {
            f.panel.select(id)
            try await waitForDashboard { f.panel.acceptsPageInput && f.panel.surface === page }
            #expect(page.delivered.count == 2)
        }
    }

    @Test(arguments: SpareInterruption.allCases, [false, true])
    func stoppingReleasesTheSpareAndIgnoresLateVerification(_ stop: SpareInterruption, inFlight: Bool) async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        await f.panel.start(idleDelay: .zero)
        f.panel.panelWillOpen()
        f.panel.panelDidClose()
        await f.settle()
        #expect(f.host.checksStarted == 0)
        f.panel.select(SkinPanelFixture.narrow)
        try await waitForDashboard { f.host.surfaces.first != nil }
        let gate = AsyncGate()
        if inFlight { f.host.checkGate = gate }
        f.host.surfaces.first?.onPageEvent?(.ready)
        try await waitForDashboard { f.host.checksStarted == 2 && (inFlight || f.panel.spareSurface != nil) }
        weak var spare = f.host.lastCreated
        try #require(spare != nil)
        switch stop {
        case .clear: f.panel.select(nil)
        case .hostFailure: f.host.failure = .ruleProbe
        case .quit: f.notifications.post(name: NSApplication.willTerminateNotification, object: nil)
        }
        try await waitForDashboard { f.panel.surface == nil && f.panel.spareSurface == nil }
        await gate.open()
        try await waitForDashboard { spare == nil }
        #expect(f.host.checksStarted == 2 && f.panel.spareSurface == nil)
        if stop == .quit {
            #expect(f.state.selectedSkinID == SkinPanelFixture.narrow && f.state.skinOwnsPanel)
            #expect(f.defaults.string(forKey: AppState.selectedSkinKey) == SkinPanelFixture.narrow)
        }
    }

    @Test func aPreparedPageIsReplacedWhenTheAccountChanges() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        f.panel.select(SkinPanelFixture.narrow)
        try await waitForDashboard { f.host.surfaces.first?.shown != nil }
        let old = try #require(f.host.surfaces.first)
        old.onPageEvent?(.ready)
        try await waitForDashboard { f.panel.spareSurface != nil }
        let spare = try #require(f.panel.spareSurface)
        f.state.applyConfig(VibeUsageConfig(apiKey: "new-fixture", apiUrl: "https://example.test"))
        #expect(old.call("resizeHeight", ["height": 888]) == .rejected(.unavailable))
        try await waitForDashboard { f.host.surfaces.count == 2 && f.host.surfaces[1].shown != nil }
        #expect(old.onPageEvent == nil && old.onAction == nil && old.delivered.isEmpty)
        let replacement = f.host.surfaces[1]
        #expect(replacement === spare && f.host.checksStarted == 2)
        replacement.onPageEvent?(.ready)
        f.panel.panelWillOpen()
        #expect(f.panel.surface === replacement && replacement.delivered.count == 1 && f.panel.size?.height == 420)
    }

    @Test func aReclaimedSpareIsReplacedWithoutDisturbingThePage() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let shown = try await f.showReady(SkinPanelFixture.narrow)
        try await waitForDashboard { f.panel.spareSurface != nil }
        let spare = try #require(f.panel.spareSurface)
        spare.onPageEvent?(.terminated)
        try await waitForDashboard { f.panel.spareSurface != nil && f.panel.spareSurface !== spare }
        #expect(f.panel.surface === shown && f.panel.phase == .ready)
        #expect(f.host.checksStarted == 3 && f.panel.problems.isEmpty)
    }

    @Test(arguments: [false, true])
    func losingEligibilityReleasesThePreparedPage(duringOpenSwitch: Bool) async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let updateHost = try UpdateTestHost(domain: f.domain)
        let updater = UpdaterViewModel(defaults: f.defaults, updater: updateHost.makeUpdater())
        let feature = SkinFeature(updater: updater, released: false, preview: true, environment: [:]) { f.panel }
        updater.selectUpdateChannel(.preview)
        let panel = try #require(feature.panel)
        panel.select(SkinPanelFixture.narrow)
        try await waitForDashboard { f.host.surfaces.first?.shown != nil }
        weak var page = f.host.surfaces.removeLast()
        page?.onPageEvent?(.ready)
        try await waitForDashboard { panel.spareSurface != nil }
        weak var spare = panel.spareSurface
        weak var replacement: StubSkinSurface?
        if duringOpenSwitch {
            panel.panelWillOpen()
            panel.select(SkinPanelFixture.wide)
            try await waitForDashboard { f.host.surfaces.first?.shown != nil }
            replacement = f.host.surfaces.removeLast()
            #expect(panel.surface === page && replacement != nil)
        }
        updater.selectUpdateChannel(.stable)
        #expect(page == nil && replacement == nil && spare == nil && feature.panel == nil && panel.surface == nil)
        #expect(f.state.selectedSkinID == nil)
        #expect(f.defaults.string(forKey: AppState.selectedSkinKey) == (duringOpenSwitch ? SkinPanelFixture.wide : SkinPanelFixture.narrow))
    }

    @Test func clearingKeepsOnlyAPreviouslyDisplayedPage() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        await f.panel.refreshList()
        f.panel.select(SkinPanelFixture.narrow)
        try await waitForDashboard { f.host.surfaces.first?.shown != nil }
        weak var prepared = f.host.surfaces.removeLast()
        prepared?.onPageEvent?(.ready)
        #expect(prepared != nil)
        f.panel.select(nil)
        #expect(prepared == nil && f.panel.surface == nil)
        #expect(f.state.selectedSkinID == nil && f.defaults.string(forKey: AppState.selectedSkinKey) == nil)

        let shown = try await f.showReady(SkinPanelFixture.narrow)
        f.panel.select(nil)
        #expect(f.panel.surface == nil && f.panel.phase == .base && f.panel.size == nil)
        #expect(shown.onAction == nil)
        f.panel.select(SkinPanelFixture.narrow)
        try await waitForDashboard { f.panel.acceptsPageInput && f.panel.surface === shown }
        #expect(shown.delivered.count == 2)
    }

    @Test(arguments: [false, true])
    func aFailedHostCheckReleasesTheViewAndTurnsSkinsOffForThisRun(open: Bool) async throws {
        let f = SkinPanelFixture(style: .classic)
        defer { f.clean() }
        f.panel.select(SkinPanelFixture.narrow)
        if open { f.panel.panelWillOpen() }
        try await waitForDashboard { f.host.surfaces.first?.shown != nil }
        f.host.surfaces.first?.onPageEvent?(.ready)
        f.host.failure = .ruleProbe
        try await waitForDashboard { f.panel.unsupported }
        #expect(f.panel.appearanceTab == .skins)
        #expect(f.panel.surface == nil && f.panel.phase == .base && f.panel.size == nil)
        // The base panel with its own rules; the saved choice waits for the next launch.
        #expect(f.state.selectedSkinID == nil && !f.state.usesModernUsageRules)
        #expect(f.defaults.string(forKey: AppState.selectedSkinKey) == SkinPanelFixture.narrow)

        f.panel.select(SkinPanelFixture.wide)
        f.panel.panelWillOpen()
        #expect(f.state.selectedSkinID == nil && f.panel.phase == .base && f.host.surfaces.count == 1)

        f.panel.select(nil)
        f.state.restoreSkinSelection()
        #expect(f.state.selectedSkinID == nil && f.defaults.string(forKey: AppState.selectedSkinKey) == nil)
    }

    @Test func aTimeoutBeforeFirstOpenIsReleasedSilentlyAndSpendsNoFailure() async throws {
        let f = SkinPanelFixture(loadTimeout: .milliseconds(80))
        defer { f.clean() }
        f.panel.select(SkinPanelFixture.narrow)
        try await waitForDashboard { f.host.surfaces.count == 1 && f.panel.phase == .base }
        #expect(f.panel.surface == nil && !f.panel.showsFailureNotice && f.panel.problems.isEmpty)
        // Each real open still gets one attempt. A persistent failure shows its
        // notice there and stops automatic attempts only after three such opens.
        for attempt in 1...3 {
            f.panel.panelWillOpen()
            #expect(f.panel.phase == .loading)
            try await waitForDashboard { f.host.surfaces.count == 1 + attempt && f.panel.phase == .base }
            #expect(f.panel.showsFailureNotice && f.panel.problems[SkinPanelFixture.narrow] == "加载超时")
            f.panel.panelDidClose()
        }
        f.panel.panelWillOpen()
        #expect(f.panel.phase == .base && f.panel.showsFailureNotice && f.host.surfaces.count == 4)
    }

    @Test func aLoadFailureAfterClosingReplenishesTheSpare() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        f.panel.select(SkinPanelFixture.narrow)
        f.panel.panelWillOpen()
        try await waitForDashboard { f.host.surfaces.first != nil }
        f.panel.panelDidClose()
        f.host.surfaces.first?.onPageEvent?(.failed)
        #expect(f.panel.problems[SkinPanelFixture.narrow] == "加载失败")
        try await waitForDashboard { f.panel.spareSurface != nil }
        #expect(f.host.checksStarted == 2 && f.panel.surface == nil)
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

    @Test func aReloadThatNeverFinishesStopsPushesAndFallsBack() async throws {
        let f = SkinPanelFixture(loadTimeout: .milliseconds(500))
        defer { f.clean() }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        let pushes = surface.delivered.count
        f.panel.dataDidChange() // A push is owed to the outgoing document.
        f.user.send(.pressed)
        surface.onPageEvent?(.loading)
        try #require(f.panel.phase == .loading)
        #expect(surface.call("openWeb", ["id": "dashboard"]) == .rejected(.needsUserActivation))
        f.panel.dataDidChange()
        await f.advance(.milliseconds(250))
        #expect(surface.delivered.count == pushes)

        try await waitForDashboard { f.panel.phase == .base }
        #expect(f.panel.showsFailureNotice && f.panel.surface == nil)
        #expect(f.panel.problems[SkinPanelFixture.narrow] == "加载超时")
        #expect(f.state.selectedSkinID == SkinPanelFixture.narrow && f.world.opened.isEmpty)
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

        f.panel.select(SkinPanelFixture.narrow)
        f.panel.panelWillOpen()
        try await waitForDashboard { f.panel.acceptsPageInput && f.panel.surface === switched }
        let relinked = switched
        container.addSubview(relinked.view)
        f.state.applyConfig(VibeUsageConfig(apiKey: "another", apiUrl: "https://example.test"))
        try await waitForDashboard { relinked.view.superview == nil }
        #expect(f.panel.surface !== relinked)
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

        #expect(f.panel.appearanceTab == .skins)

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

    /// 外观 → 自定义皮肤 still shows the skin as selected after fallback.
    /// Clicking it again clears its reason and count and retries it.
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

        // Choosing it while closed clears the count and prepares the next attempt.
        for _ in 1...2 {
            let count = f.host.surfaces.count
            f.panel.panelWillOpen()
            try await waitForDashboard { f.host.surfaces.count == count + 1 && f.panel.phase == .base }
            f.panel.panelDidClose()
        }
        f.panel.select(SkinPanelFixture.narrow)
        #expect(f.panel.phase == .loading && f.host.surfaces.count == 6)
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

    /// The status item's 「恢复原生面板」 is choosing the default panel:
    /// saved, so a relaunch keeps it.
    @Test func theStatusMenuRestoresTheDefaultPanelForGood() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        surface.answersHeartbeats = false
        var opened = 0, quit = 0
        _ = NSApplication.shared
        // Items hold their target weakly: the owner keeps it (the status item's controller in the app).
        let owner = StatusItemMenu(restoreDefault: { f.panel.select(nil) },
                                   openSettings: { opened += 1 }, quit: { quit += 1 })
        let menu = owner.make(yearReview: nil, skinSelected: true)
        #expect(menu.items.filter { !$0.isSeparatorItem }.map(\.title) == ["恢复原生面板", "设置…", "退出"])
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
        #expect(surface.delivered.count == 1)

        for mode in [QuotaDisplayMode.remaining, .used, .remaining] {
            f.state.interfaceStyle.quotaDisplayMode = mode
        }
        await f.advance(.milliseconds(249))
        #expect(surface.delivered.count == 1)
        await f.advance(.milliseconds(1))
        try await waitForDashboard { surface.delivered.count == 2 }
        let meta = try #require(try surface.lastData()["meta"] as? [String: Any])
        #expect(meta["quotaDisplayMode"] as? String == "remaining")
        await f.advance(.seconds(1))
        #expect(surface.delivered.count == 2)

        // Quiet for longer than the spacing: the next change goes out at once.
        f.state.syncStatus = .syncing
        try await waitForDashboard { surface.delivered.count == 3 }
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
        _ = try await f.push(2, on: surface)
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

    // MARK: Blocks (#193)
    //
    // Each test moves the snapshot's instant on before its change: a block
    // worked out again carries the new instant (`usage.period.end` of the
    // rolling or today period is that instant), a kept one the old.

    @Test func anActivityReadThatEndsPushesTheActivityAndKeepsTheUsage() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let gate = AsyncGate()
        f.reads.activityGate = gate
        f.state.timeRange = .today
        await f.state.fetchUsageData()
        #expect(f.state.isLoadingActivity)
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        let first = try surface.lastData()
        #expect(try Self.block(first, "activity")["loading"] as? Bool == true)
        #expect(try Self.block(first, "activity")["available"] as? Bool == false)

        f.later(60)
        await gate.open()
        let second = try await f.push(2, on: surface)
        let activity = try Self.block(second, "activity")
        #expect(activity["loading"] as? Bool == false && activity["available"] as? Bool == true)
        #expect(activity["activeSeconds"] as? Int == 60)
        try Self.expectKept("usage", from: first, in: second)
        #expect(try Self.block(second, "meta")["generatedAt"] as? String == Self.iso(f.inputs.now))
    }

    /// A refresh of figures already shown that fails changes no value the
    /// usage block reads but the count of finished reads; a later success
    /// clears the error again. Each read is held until whatever its start
    /// changed has gone out, as with a real network read.
    @Test func aRefreshThatFailsOrSucceedsWhileShownPushesTheUsage() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        await f.state.fetchUsageData()
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        let first = try Self.block(try surface.lastData(), "usage")
        #expect(first["figures"] as? String == "fresh" && first["error"] is NSNull)

        func refresh(failing: Bool) async throws -> [String: Any] {
            let gate = AsyncGate()
            f.reads.usageGate = gate
            f.reads.usageFails = failing
            let read = Task { await f.state.fetchUsageData() }
            await f.advance(.seconds(1))
            let count = surface.delivered.count
            f.later(60)
            await gate.open()
            await read.value
            return try Self.block(try await f.push(count + 1, on: surface), "usage")
        }

        let failed = try await refresh(failing: true)
        #expect(failed["error"] as? String == "readFailed")
        #expect(failed["figures"] as? String == "fresh" && failed["total"] as? NSDictionary == first["total"] as? NSDictionary)

        let refreshed = try await refresh(failing: false)
        #expect(refreshed["error"] is NSNull && refreshed["figures"] as? String == "fresh")
        #expect((refreshed["period"] as? [String: Any])?["end"] as? String == Self.iso(f.inputs.now))
    }

    /// One change touching two blocks goes out with both new, not one now
    /// and the other a push later.
    @Test func aChangeToTwoBlocksPushesBothAtOnce() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        #expect(try Self.period(try surface.lastData())["id"] as? String == "24h")
        // Past the spacing, so the change goes out at once.
        await f.advance(.seconds(1))
        f.state.timeRange = .sevenDays
        try await waitForDashboard { surface.delivered.count == 2 }
        let data = try surface.lastData()
        #expect(try Self.period(data)["id"] as? String == "7d")
        #expect((try Self.block(data, "activity")["series"] as? [Any])?.count == 7)
        await f.advance(.seconds(1))
        #expect(surface.delivered.count == 2)
    }

    @Test func aQuotaReadStateChangePushesTheQuotaAndKeepsTheUsage() async throws {
        let f = SkinPanelFixture(providers: [.claudeCode])
        defer { f.clean() }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        let first = try surface.lastData()
        #expect((try Self.quota(first)["read"] as? [String: Any])?["reason"] as? String == "notRead")

        f.later(60)
        f.state.rateLimits = [Self.claude(now: f.inputs.now, pausedInCN: true)]
        let second = try await f.push(2, on: surface)
        let read = try #require(try Self.quota(second)["read"] as? [String: Any])
        #expect(read["state"] as? String == "paused" && read["reason"] as? String == "egressRegionUnsupported")
        #expect(read["source"] as? String == "cache" && read["refreshing"] as? Bool == false)
        try Self.expectKept("usage", from: first, in: second)

        f.state.isClaudeRateLimitRefreshing = true
        let third = try await f.push(3, on: surface)
        #expect((try Self.quota(third)["read"] as? [String: Any])?["refreshing"] as? Bool == true)
        try Self.expectKept("usage", from: first, in: third)
    }

    @Test func theQuotaPaceTickWorksOutTheQuotaAloneEvery30Seconds() async throws {
        let f = SkinPanelFixture(providers: [.claudeCode])
        defer { f.clean() }
        f.state.rateLimits = [Self.claude(now: f.inputs.now)]
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        let first = try surface.lastData()
        #expect(try Self.meter(first)["expectedUtilization"] as? Double == 60)
        let reads = (f.reads.usage, f.reads.activity)

        f.later(30 * 60)
        await f.advance(.seconds(29))
        #expect(surface.delivered.count == 1)
        await f.advance(.seconds(1))
        try await waitForDashboard { surface.delivered.count == 2 }
        let second = try surface.lastData()
        // Half an hour later in a five-hour window that ends in two hours.
        #expect(try Self.meter(second)["expectedUtilization"] as? Double == 70)
        #expect(try Self.block(second, "meta")["generatedAt"] as? String == Self.iso(f.inputs.now))
        try Self.expectKept("usage", from: first, in: second)
        try Self.expectKept("activity", from: first, in: second)
        #expect((f.reads.usage, f.reads.activity) == reads)

        await f.advance(.seconds(30))
        try await waitForDashboard { surface.delivered.count == 3 }
    }

    @Test func theUsedOrRemainingPreferencePushesMetaAndKeepsTheUsage() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        let first = try surface.lastData()
        f.later(60)
        f.state.interfaceStyle.quotaDisplayMode = .remaining
        let second = try await f.push(2, on: surface)
        #expect(try Self.block(second, "meta")["quotaDisplayMode"] as? String == "remaining")
        try Self.expectKept("usage", from: first, in: second)
    }

    @Test func theSystemAppearancePushesMetaAndKeepsTheUsage() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        f.state.appearance.select(.light) // Stored but not applied before #245: meta keeps the system appearance.
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        let first = try surface.lastData()
        #expect(try Self.block(first, "meta")["appearance"] as? String == "dark")
        f.later(60)
        f.state.appearance.updateSystem(try #require(NSAppearance(named: .aqua)))
        let second = try await f.push(2, on: surface)
        #expect(try Self.block(second, "meta")["appearance"] as? String == "light")
        try Self.expectKept("usage", from: first, in: second)
    }

    @Test func enabledAppearancePushesClassicSkinsThePreferenceThenFollowsSystemChanges() async throws {
        let f = SkinPanelFixture(style: .classic, appliesAppearancePreference: true)
        defer { f.clean() }
        f.state.appearance.select(.light)
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        #expect(surface.view.appearance?.name == .aqua)
        #expect(try Self.block(surface.lastData(), "meta")["appearance"] as? String == "light")
        f.state.appearance.select(.system)
        let dark = try await f.push(2, on: surface)
        #expect(surface.view.appearance?.name == .darkAqua)
        #expect(try Self.block(dark, "meta")["appearance"] as? String == "dark")
        f.state.appearance.updateSystem(try #require(NSAppearance(named: .aqua)))
        let light = try await f.push(3, on: surface)
        #expect(surface.view.appearance?.name == .aqua)
        #expect(try Self.block(light, "meta")["appearance"] as? String == "light")
    }

    @Test func aSyncStateChangePushesTheSyncAndKeepsTheUsage() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        let first = try surface.lastData()
        #expect(try Self.block(first, "sync")["state"] as? String == "idle")
        f.later(60)
        f.state.syncStatus = .syncing
        let second = try await f.push(2, on: surface)
        #expect(try Self.block(second, "sync")["state"] as? String == "syncing")
        try Self.expectKept("usage", from: first, in: second)
        f.state.syncStatus = .error("x")
        let third = try await f.push(3, on: surface)
        #expect(try Self.block(third, "sync")["state"] as? String == "failed")
    }

    /// Sparkle publishes a found update and its withdrawal (no update,
    /// skipped, installed) alike; the app hands both on as the `app` block.
    @Test func aFoundOrWithdrawnUpdatePushesTheAppBlockAndKeepsTheUsage() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        let first = try surface.lastData()
        #expect(try Self.block(first, "app")["updateAvailable"] as? Bool == false)
        f.later(60)
        f.inputs.update = "0.10.0"
        f.panel.dataDidChange([.app])
        let found = try await f.push(2, on: surface)
        #expect(try Self.block(found, "app")["updateAvailable"] as? Bool == true)
        #expect(try Self.block(found, "app")["updateVersion"] as? String == "0.10.0")
        try Self.expectKept("usage", from: first, in: found)

        f.inputs.update = nil
        f.panel.dataDidChange([.app])
        let withdrawn = try await f.push(3, on: surface)
        #expect(try Self.block(withdrawn, "app")["updateAvailable"] as? Bool == false)
        #expect(try Self.block(withdrawn, "app")["updateVersion"] is NSNull)
    }

    @Test func crossingMidnightWorksOutTheUsageAndTheActivityAgain() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let midnight = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: Date()))!
        f.inputs.now = midnight.addingTimeInterval(-30)
        f.state.timeRange = .today
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        let first = try surface.lastData()
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: midnight)!
        #expect(try Self.period(first)["start"] as? String == Self.iso(yesterday))

        f.later(60)
        f.notifications.post(name: .NSCalendarDayChanged, object: nil)
        let second = try await f.push(2, on: surface)
        #expect(try Self.period(second)["start"] as? String == Self.iso(midnight))
        let series = try #require(try Self.block(second, "activity")["series"] as? [[String: Any]])
        #expect(series.count == 1 && series.first?["start"] as? String == Self.iso(midnight))
        try Self.expectKept("sync", from: first, in: second)
    }

    /// At local midnight CoreFoundation posts the day change from a background
    /// queue (#281): the panel must not trap on its main-actor check, and still
    /// works out the usage and the activity again.
    @Test func aDayChangePostedOffTheMainThreadStillWorksOutTheUsageAndTheActivityAgain() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let midnight = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: Date()))!
        f.inputs.now = midnight.addingTimeInterval(-30)
        f.state.timeRange = .today
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        let first = try surface.lastData()

        f.later(60)
        let notifications = f.notifications
        let postedOnMain = await withCheckedContinuation { (posted: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInteractive).async {
                notifications.post(name: .NSCalendarDayChanged, object: nil)
                posted.resume(returning: Thread.isMainThread)
            }
        }
        #expect(!postedOnMain)
        let second = try await f.push(2, on: surface)
        #expect(try Self.period(second)["start"] as? String == Self.iso(midnight))
        let series = try #require(try Self.block(second, "activity")["series"] as? [[String: Any]])
        #expect(series.count == 1 && series.first?["start"] as? String == Self.iso(midnight))
        try Self.expectKept("sync", from: first, in: second)
    }

    /// The new view's first snapshot holds nothing of the previous account,
    /// whether the key or the server changed.
    @Test func anAccountOrServerChangeStartsANewPageWithNothingOfTheOldAccount() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        await f.state.fetchUsageData()
        let old = try await f.showReady(SkinPanelFixture.narrow)
        let usage = try Self.block(try old.lastData(), "usage")
        #expect((usage["total"] as? [String: Any])?["costUsd"] as? Double == 1.5)

        for config in [VibeUsageConfig(apiKey: "another", apiUrl: "https://example.test"),
                       VibeUsageConfig(apiKey: "another", apiUrl: "https://elsewhere.test")] {
            let count = f.host.surfaces.count
            f.state.applyConfig(config)
            try await waitForDashboard { f.host.surfaces.count == count + 1 && f.host.surfaces.last?.shown != nil }
            let surface = try #require(f.host.surfaces.last)
            surface.onPageEvent?(.ready)
            let fresh = try Self.block(try surface.lastData(), "usage")
            #expect(fresh["figures"] as? String == "none" && fresh["total"] is NSNull)
            let tools = (fresh["options"] as? [String: Any])?["tools"] as? [Any]
            #expect(tools?.isEmpty == true)
        }
        #expect(old.delivered.count == 1)
    }

    @Test func reopeningAfterAConfigChangeDeliversOnlyToTheReplacementPage() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        var page = try await f.showReady(SkinPanelFixture.narrow)
        for config in [VibeUsageConfig(apiKey: "another", apiUrl: "https://example.test"),
                       VibeUsageConfig(apiKey: "another", apiUrl: "https://elsewhere.test")] {
            f.state.rateLimitPanelVisibilityChanged(visible: false)
            f.panel.panelDidClose()
            f.inputs.savedConfig = config
            let old = page
            let deliveries = old.delivered.count
            let count = f.host.surfaces.count

            // The real open reloads the shared config before the skin gets its turn.
            // No suspension here: the account observation is still queued.
            let reads = f.state.panelWillOpen()
            f.panel.panelWillOpen()
            #expect(old.delivered.count == deliveries && old.onPageEvent == nil)
            await reads.value
            try await waitForDashboard { f.host.surfaces.count == count + 1 && f.host.surfaces.last?.shown != nil }
            page = try #require(f.host.surfaces.last)
            page.onPageEvent?(.ready)
            #expect(page.delivered.count == 1 && old.delivered.count == deliveries)
            let usage = try Self.block(try page.lastData(), "usage")
            #expect(usage["figures"] as? String == "fresh")
        }
    }

    @Test func aHiddenPanelPushesNothingWhateverChangesAndKeepsNoTimer() async throws {
        let f = SkinPanelFixture(providers: [.claudeCode])
        defer { f.clean() }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        // A change still waiting for the spacing goes with the close.
        f.state.syncStatus = .syncing
        await f.settle()
        f.panel.panelDidClose()
        #expect(f.clock.sleeping == 0)

        f.state.interfaceStyle.quotaDisplayMode = .remaining
        f.state.rateLimits = [Self.claude(now: f.inputs.now)]
        f.state.isClaudeRateLimitRefreshing = true
        f.state.syncStatus = .error("x")
        f.state.appearance.updateSystem(try #require(NSAppearance(named: .aqua)))
        f.inputs.update = "0.10.0"
        f.panel.dataDidChange([.app])
        f.later(24 * 3_600)
        f.notifications.post(name: .NSCalendarDayChanged, object: nil)
        for _ in 0..<20 { await f.advance(.seconds(30)) }
        #expect(surface.delivered.count == 1)
        #expect(f.clock.sleeping == 0)

        // Reopening pushes the latest of everything once.
        f.panel.panelWillOpen()
        #expect(surface.delivered.count == 2)
        let data = try surface.lastData()
        #expect(try Self.block(data, "meta")["quotaDisplayMode"] as? String == "remaining")
        #expect(try Self.block(data, "meta")["appearance"] as? String == "light")
        #expect(try Self.block(data, "app")["updateVersion"] as? String == "0.10.0")
        #expect(try Self.block(data, "sync")["state"] as? String == "failed")
        #expect((try Self.quota(data)["read"] as? [String: Any])?["refreshing"] as? Bool == true)
        #expect(try Self.period(data)["end"] as? String == Self.iso(f.inputs.now))
        await f.advance(.seconds(1))
        #expect(surface.delivered.count == 2)
    }

    // MARK: Helpers

    static func block(_ data: [String: Any], _ key: String) throws -> [String: Any] {
        try #require(data[key] as? [String: Any])
    }

    static func period(_ data: [String: Any]) throws -> [String: Any] {
        try #require(try block(data, "usage")["period"] as? [String: Any])
    }

    static func quota(_ data: [String: Any]) throws -> [String: Any] {
        try #require((data["quota"] as? [[String: Any]])?.first)
    }

    static func meter(_ data: [String: Any]) throws -> [String: Any] {
        try #require((try quota(data)["meters"] as? [[String: Any]])?.first)
    }

    /// The block went out as it was, not worked out again.
    static func expectKept(_ key: String, from first: [String: Any], in later: [String: Any],
                           sourceLocation: SourceLocation = #_sourceLocation) throws {
        let before = try #require(first[key] as? NSDictionary, sourceLocation: sourceLocation)
        let after = try #require(later[key] as? NSDictionary, sourceLocation: sourceLocation)
        #expect(before == after, "\(key) was worked out again", sourceLocation: sourceLocation)
    }

    static func iso(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    /// Claude with 36 % of its five-hour window used, two hours before it resets.
    static func claude(now: Date, pausedInCN: Bool = false) -> ProviderRateLimit {
        var claude = ProviderRateLimit(
            provider: .claudeCode,
            fiveHour: RateLimitWindow(utilization: 36, resetsAt: now.addingTimeInterval(2 * 3_600),
                                      windowDuration: 5 * 3_600),
            status: .ok, fetchedAt: now)
        claude.source = pausedInCN ? .cache : .live
        if pausedInCN { claude.liveFailure = .egressRegionUnsupported("CN") }
        return claude
    }
}
