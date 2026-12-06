import AppKit
import Combine
import Observation
import SwiftUI
import WebKit

/// Both windows follow the user's choice immediately, even during a Sparkle session.
@MainActor @Observable
final class SkinFeature {
    private(set) var panel: SkinPanel?
    @ObservationIgnored private var subscription: AnyCancellable?

    init(panel: SkinPanel? = nil) { self.panel = panel }

    init(updater: UpdaterViewModel, released: Bool = AppConfig.skinsReleased,
         preview: Bool = AppConfig.skinsPreview, debug: Bool = AppConfig.isDev,
         environment: [String: String] = ProcessInfo.processInfo.environment,
         makePanel: @escaping () -> SkinPanel) {
        let hasFeed = updater.isAvailable
        let debugOverride = debug && environment["VIBE_USAGE_SKINS"] == "1"
        // Retain per-run state (host failure, action cooldowns) across channel changes.
        var cached: SkinPanel?
        subscription = updater.$updateChannel
            .map { Self.isEnabled(channel: hasFeed ? $0 : .stable, released: released,
                                  preview: preview, debugOverride: debugOverride) }
            .removeDuplicates()
            .sink { [weak self] enabled in
                guard let self else { return }
                if enabled {
                    let active = cached ?? makePanel()
                    cached = active
                    panel = active
                    active.resumeForChannel()
                } else {
                    panel?.suspend()
                    panel = nil
                }
            }
    }

    static func isEnabled(channel: UpdateChannel, released: Bool, preview: Bool, debugOverride: Bool) -> Bool {
        released || debugOverride || (preview && channel == .preview)
    }
}

/// Skins that ship inside the app, each in its own folder under
/// `BuiltInSkins/` (copied as a tree, see Package.swift).
enum BuiltInSkins {
    /// Folder by skin id: the minimal skin (「极简」) and 「全部数据（开发参考）」,
    /// which reads every field of the interface (`fields.js`).
    static let minimalID = "vibe-usage.minimal"
    static let shipped = [minimalID: "minimal", "vibe-usage.all-data": "all-data"]
    /// Test fixtures, equal height and different widths; listed in Debug builds only.
    static let fixtures = ["vibe-usage.fixture-360": "fixture-360", "vibe-usage.fixture-640": "fixture-640"]

    static func folders(includingFixtures: Bool = listsFixtures, bundle: Bundle = .appResources) -> [String: URL] {
        guard let root = bundle.url(forResource: "BuiltInSkins", withExtension: nil) else { return [:] }
        let names = includingFixtures ? shipped.merging(fixtures) { $1 } : shipped
        return names.mapValues { root.appending(path: $0, directoryHint: .isDirectory) }
    }

    static var listsFixtures: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    /// 「新建皮肤」 copies this folder under a new id (#196); it is never listed.
    static func template(bundle: Bundle = .appResources) -> URL? {
        bundle.url(forResource: "BuiltInSkins", withExtension: nil)?.appending(path: "template", directoryHint: .isDirectory)
    }
}

/// What the panel needs from a verified skin view: `SkinSurface` in the app,
/// a stand-in in tests.
@MainActor
protocol SkinPanelSurface: AnyObject, Sendable {
    var view: NSView { get }
    var isVerified: Bool { get }
    var onPageEvent: ((SkinPageEvent) -> Void)? { get set }
    /// The page's action calls from its current entry document (`SkinSurface.receive`).
    var onAction: ((Any) -> SkinActionReceipt)? { get set }
    /// Installs the data bridge and the action channel and starts loading the package's entry page.
    func show(_ package: SkinPackage, preview: Bool) throws
    /// Hands the page one full snapshot (`SkinInterface.json`).
    func deliver(_ payload: Data, afterDrawing: (@MainActor () -> Void)?)
    /// Runs a trivial script in the page's process and calls `answered` when
    /// it returns. A page whose script never yields never answers.
    func heartbeat(_ answered: @escaping @MainActor () -> Void)
}

extension SkinPanelSurface {
    func deliver(_ payload: Data) { deliver(payload, afterDrawing: nil) }
}

/// The host's part in the panel's lifecycle: `SkinHost` in the app.
@MainActor
protocol SkinViewHost: AnyObject {
    var failure: SkinHostError? { get }
    func makeSurface() async throws -> any SkinPanelSurface
}

extension SkinHost: SkinViewHost {
    func makeSurface() async throws -> any SkinPanelSurface { try await prepare() }
}

extension SkinSurface: SkinPanelSurface {
    var view: NSView { webView }

    func show(_ package: SkinPackage, preview: Bool = false) throws {
        webView.configuration.userContentController.addUserScript(SkinBridge.script(preview: preview))
        installActionChannel()
        installDiagnostics()
        try load(entry: package.manifest.entry, files: SkinBridge.resources(package.files))
    }

    func deliver(_ payload: Data, afterDrawing: (@MainActor () -> Void)?) {
        guard isVerified else { return }
        let arguments = ["payload": String(decoding: payload, as: UTF8.self)]
        guard let afterDrawing else {
            webView.callAsyncJavaScript(SkinBridge.deliver, arguments: arguments, in: nil, in: .page, completionHandler: nil)
            return
        }
        // Give the DOM changes from onUpdate a rendering opportunity between frames.
        let script = SkinBridge.deliver + """

            await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(() => resolve())));
            return true;
            """
        webView.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page) { result in
            if case .success = result { afterDrawing() }
        }
    }

    /// The heartbeat runs in a world of its own, so the page cannot answer
    /// for it; it shares the page's one script thread, so a page stuck in a
    /// loop cannot answer either.
    static let heartbeatWorld = WKContentWorld.world(name: "SkinPanel.Heartbeat")

    func heartbeat(_ answered: @escaping @MainActor () -> Void) {
        webView.callAsyncJavaScript("return true;", arguments: [:], in: nil, in: Self.heartbeatWorld) { result in
            if case .success = result { answered() }
        }
    }
}

/// The menu-bar panel's skin branch (#192): which skin owns the panel, the
/// life of its web view, and the snapshots pushed into it.
///
/// - A choice prepares the panel's own verified view and entry page, even
///   while closed. Launch gives a restored choice a short idle delay.
///   An open during preparation joins it; a ready page gets fresh data.
/// - An open panel keeps its previous contents and size until a newly
///   chosen page draws its first snapshot or its short delivery deadline expires.
///   Only the new generation can act or get pushes.
///   Recently displayed pages can be reclaimed by the same skin and account.
/// - Until its entry page has loaded, the view stays hidden over the native
///   background. Its health (`SkinHealth`: load timeout, heartbeat, content
///   process, sleep) decides when this open returns to the base panel, with
///   a notice and 「重试」 on top and the reason in 外观 → 自定义皮肤.
///   The next open tries again, unless the skin failed three times in a row. A failed
///   host check (`SkinHost.failure`) releases the view at once and turns
///   skins off for this run; the saved choice stays for the next launch.
/// - Every real open pushes the current snapshot once the page is ready;
///   while the panel shows, changes are pushed at most every 250 ms, the
///   latest only. Closing drops a pending push and stops both push timers.
///   A push reads nothing.
/// - Each block of the snapshot (`Block`) is kept until something it shows
///   changes, and only stale blocks are worked out again: the app state a
///   block read (observed), the appearance (`meta`), Sparkle's offer
///   (`app`), the 30-second quota pace (`quota`, never the usage) and a new
///   calendar day (`usage`, `activity`). A real open or a newly loaded page
///   works out every block.
/// - Actions (#194, #197): the current page's calls, checked by the surface
///   (view, main frame, entry, document). `resizeHeight`, `useDefaultPanel`
///   and storage reads and writes may come at any time. Every other action
///   reaches outside and needs the page shown and loaded and a press the
///   app saw in the view within a second (`SkinActivations`,
///   `SkinInputMonitor`), once per action. A new document, closing the panel
///   or destroying the view voids every press and a height not yet applied.
///   `syncUsage` and `refreshQuotas` also wait out `SkinCooldowns`, which
///   nothing voids.
/// - Skin management in 外观 → 自定义皮肤 (#196, `SkinManagement.swift`) and each
///   skin's small store (`SkinStorage`, the `storage.get` / `storage.set`
///   actions), which 「重置配置」 clears.
@MainActor
@Observable
final class SkinPanel {
    enum Phase: Equatable { case base, loading, ready }

    /// The snapshot's top-level keys, each kept and worked out on its own.
    enum Block: CaseIterable, Sendable {
        case meta, app, account, sync, usage, activity, quota
        static let all = Set(allCases)
    }

    /// Every skin listed in 外观 → 自定义皮肤, by name.
    private(set) var skins: [SkinManifest] = []
    /// The selected page owns the data, callbacks and health checks for this generation.
    private var pagePhase: Phase = .base {
        didSet { updatePanelOwnership() }
    }
    private var pageSurface: (any SkinPanelSurface)?

    /// A visible switch keeps the last ready page (nil for the native panel)
    /// and its size. Its surface owns the WebKit delegates until it leaves the window.
    private struct PreviousPanel {
        let surface: (any SkinPanelSurface)?
        let size: CGSize?
    }
    private var previousPanel: PreviousPanel? {
        didSet { updatePanelOwnership() }
    }

    var phase: Phase {
        guard let previousPanel else { return pagePhase }
        return previousPanel.surface == nil ? .base : .ready
    }
    var surface: (any SkinPanelSurface)? {
        if let previousPanel { previousPanel.surface } else { pageSurface }
    }
    var acceptsPageInput: Bool { pagePhase == .ready && previousPanel == nil }

    /// Keyed by the native view in SwiftUI, so revealing the staged page keeps it mounted.
    var mountedViews: [NSView] { [pageSurface?.view, previousPanel?.surface?.view].compactMap { $0 } }
    var stagedSize: CGSize? { previousPanel == nil ? nil : pageSize }
    /// Lay out the window when a candidate mounts and when it takes over.
    @ObservationIgnored var layoutWindow: (() -> Void)?

    private func updatePanelOwnership() {
        guard !suspended else { return }
        let ownsPanel = phase != .base
        if appState.skinOwnsPanel != ownsPanel { appState.skinOwnsPanel = ownsPanel }
    }

    /// The host's check failed: no skin loads until the app restarts.
    private(set) var unsupported = false
    /// Why a skin last fell back, by id (shown under the skin in 外观 → 自定义皮肤).
    private(set) var problems: [String: String] = [:]
    /// Why a listed skin's package does not load, by id (the library's
    /// check; `problems` are what happened when it ran).
    var loadErrors: [String: String] = [:]
    /// An import whose id is installed and that needs the user's decision
    /// (`SkinManagement.swift`).
    var pendingConflict: SkinConflict?
    /// The last management action that failed, in one line in 外观 → 自定义皮肤.
    var manageError: String?
    var showsFirstDropNotice = false
    @ObservationIgnored private(set) var previews: [String: SkinPreview] = [:]
    @ObservationIgnored private var watches: [String: SkinFileWatch] = [:]
    /// This open shows the base panel because the selected skin failed (or
    /// is no longer tried this run): the base panel's first line says so,
    /// with 「重试」.
    private(set) var showsFailureNotice = false
    @ObservationIgnored private(set) var lastScriptError: String?

    /// The height the page asked for (`resizeHeight`) for as long as its view
    /// lives; nil keeps the manifest's.
    private(set) var pageHeight: CGFloat?

    /// The panel's size while a skin owns it; nil for the base panel. The
    /// panel caps the height at the screen's.
    var size: CGSize? {
        if let previousPanel { return previousPanel.size }
        return pageSize
    }

    private var pageSize: CGSize? {
        guard pagePhase != .base, let manifest = selectedManifest else { return nil }
        return CGSize(width: CGFloat(manifest.width), height: pageHeight ?? CGFloat(manifest.height))
    }

    private var selectedManifest: SkinManifest? {
        guard let id = appState.selectedSkinID else { return nil }
        return skins.first(where: { $0.id == id })
    }

    /// 「当前皮肤」 in 「复制诊断信息」: what the main panel uses, so a fallback
    /// (this open, `useDefaultPanel` included), a stopped skin or a failed host
    /// check reads 无; a skin chosen but not opened yet counts. Previews do not.
    var diagnosticSkinKind: DiagnosticSummary.SkinKind {
        guard let id = appState.selectedSkinID, !unsupported, !fellBack, !health.isStopped(id) else { return .defaultPanel }
        return library.isBuiltIn(id) ? .builtIn : .custom
    }

    /// `resizeHeight` never makes the panel shorter than this.
    static let minimumHeight: CGFloat = 200

    @ObservationIgnored let appState: AppState
    @ObservationIgnored let library: SkinLibrary
    /// Each skin's small store; nil answers `unavailable`.
    @ObservationIgnored let storage: SkinStorage?
    /// What 「新建皮肤」 copies.
    @ObservationIgnored let template: URL?
    /// Shows an installed skin's folder in Finder.
    @ObservationIgnored let revealInFinder: @MainActor (URL) -> Void
    @ObservationIgnored private var activeHost: (any SkinViewHost)?
    var host: any SkinViewHost {
        if let activeHost { return activeHost }
        let shared = SkinHost.shared
        activeHost = shared
        observeHost()
        if shared.failure != nil { hostFailed() }
        return shared
    }
    @ObservationIgnored fileprivate let updateVersion: @MainActor () -> String?
    @ObservationIgnored fileprivate let appearance: @MainActor () -> SkinData.Appearance
    @ObservationIgnored private let pushInterval: Duration
    @ObservationIgnored private let tickInterval: Duration
    /// Paces the pushes: the 250 ms spacing and the 30-second tick.
    @ObservationIgnored private let pushClock: any Clock<Duration>
    @ObservationIgnored private let inputSource: any SkinInputSource
    @ObservationIgnored private let openURL: @MainActor (URL) -> Void
    @ObservationIgnored private let openSettings: @MainActor (SettingsDestination) -> Void
    /// The panel's 「发现更新」: Sparkle's own window for the update.
    @ObservationIgnored private let checkForUpdates: @MainActor () -> Void
    @ObservationIgnored private let quit: @MainActor () -> Void
    @ObservationIgnored private let now: @MainActor () -> ContinuousClock.Instant

    /// Bumped whenever the selected page is superseded, even if still on screen.
    @ObservationIgnored private var generation = 0
    /// The account and server this page is being prepared for, or was shown to.
    @ObservationIgnored private var pageAccount: UInt?
    @ObservationIgnored private var isVisible = false
    @ObservationIgnored private var suspended = false
    @ObservationIgnored private var startTask: Task<Void, Never>?
    /// This open already fell back to the base panel.
    @ObservationIgnored private var fellBack = false
    @ObservationIgnored private var health: SkinHealth
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    /// Verified views containing only the host probe. At most one check runs at a time.
    @ObservationIgnored private var spares: [any SkinPanelSurface] = []
    var spareSurface: (any SkinPanelSurface)? { spares.first }
    /// Oldest first. An outgoing page may still be mounted until its replacement draws.
    private struct WarmPage {
        let skin: String
        let account: UInt
        let digest: Data
        let surface: any SkinPanelSurface
        let height: CGFloat?
        let expiry: Task<Void, Never>
    }
    static let warmLifetime: Duration = .seconds(30)
    @ObservationIgnored private var warmPages: [WarmPage] = []
    @ObservationIgnored private var choosingSkin = false
    @ObservationIgnored private var wasDisplayed = false
    @ObservationIgnored private var pageDigest: Data?
    @ObservationIgnored private var pendingSurface: Task<Void, Error>?
    @ObservationIgnored private var loadTimer: Task<Void, Never>?
    @ObservationIgnored private var swapDeadline: Task<Void, Never>?
    @ObservationIgnored private var beatTask: Task<Void, Never>?
    /// Runs for `pushInterval` after a push; a change meanwhile waits for its end.
    @ObservationIgnored private var cooldown: Task<Void, Never>?
    @ObservationIgnored private var pushOwed = false
    @ObservationIgnored private var tick: Task<Void, Never>?
    /// The last snapshot worked out for the current view.
    @ObservationIgnored private var snapshot = SkinSnapshot()
    @ObservationIgnored private var kept: [AnyObject] = []
    /// Commits in this view. A heartbeat reply belongs to the document that was asked.
    @ObservationIgnored private var document = 0
    @ObservationIgnored private var activations = SkinActivations()
    /// `syncUsage` and `refreshQuotas`, whatever page or skin asked.
    @ObservationIgnored private var cooldowns = SkinCooldowns()
    /// The latest `resizeHeight` not applied yet: on the next turn while the
    /// panel shows, else at the next open.
    @ObservationIgnored private var pendingHeight: CGFloat?
    @ObservationIgnored private var heightTask: Task<Void, Never>?

    init(appState: AppState, library: SkinLibrary, host: (any SkinViewHost)? = nil,
         updateVersion: @escaping @MainActor () -> String? = { nil },
         appearance: (@MainActor () -> SkinData.Appearance)? = nil,
         loadTimeout: Duration = .seconds(3), heartbeat: Duration = .seconds(1),
         pushInterval: Duration = .milliseconds(250), tickInterval: Duration = .seconds(30),
         pushClock: any Clock<Duration> = ContinuousClock(), notificationCenter: NotificationCenter = .default,
         inputSource: any SkinInputSource = SkinInputMonitor(),
         openURL: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) },
         openSettings: @escaping @MainActor (SettingsDestination) -> Void = { _ in },
         checkForUpdates: @escaping @MainActor () -> Void = {},
         quit: @escaping @MainActor () -> Void = {},
         now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
         storage: SkinStorage? = nil, template: URL? = BuiltInSkins.template(),
         revealInFinder: @escaping @MainActor (URL) -> Void = SkinPanel.revealInFinder) {
        self.appState = appState
        self.library = library
        self.storage = storage
        self.template = template
        self.revealInFinder = revealInFinder
        activeHost = host
        self.updateVersion = updateVersion
        self.appearance = appearance ?? { appState.appearance.skinAppearance }
        health = SkinHealth(rules: .init(loadTimeout: loadTimeout, beatInterval: heartbeat))
        self.pushInterval = pushInterval
        self.tickInterval = tickInterval
        self.pushClock = pushClock
        self.inputSource = inputSource
        self.openURL = openURL
        self.openSettings = openSettings
        self.checkForUpdates = checkForUpdates
        self.quit = quit
        self.now = now
        unsupported = host?.failure != nil
        if host != nil { observeHost() }
        observeAccount()
        // Today's and the day-based periods move at local midnight.
        // CoreFoundation posts the day change from a background queue, and this
        // closure is main-actor isolated: entering it there traps (#281).
        kept.append(notificationCenter.publisher(for: .NSCalendarDayChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.dataDidChange([.usage, .activity]) })
        kept.append(notificationCenter.publisher(for: NSApplication.willTerminateNotification).sink { [weak self] _ in
            self?.releaseViews()
        })
    }

    /// The app's own panel: built-in skins, the shared host, Sparkle's offer
    /// and the skin appearance; Settings, Sparkle and quitting for the actions.
    static func live(appState: AppState, updater: UpdaterViewModel) -> SkinPanel {
        let panel = SkinPanel(
            appState: appState,
            library: SkinLibrary(builtIns: BuiltInSkins.folders(), interface: .current, trash: SkinLibrary.moveToTrash),
            updateVersion: { updater.availableUpdate?.displayVersionString },
            openSettings: {
                SettingsWindowController.shared.show(appState: appState, updaterViewModel: updater, destination: $0)
            },
            checkForUpdates: { updater.checkForUpdates() },
            // On the next turn, once the page has its receipt.
            quit: { Task { @MainActor in NSApp.terminate(nil) } },
            storage: SkinStorage()
        )
        // Found, skipped, installed or gone: Sparkle publishes each.
        panel.kept.append(updater.$availableUpdate.dropFirst().sink { [weak panel] _ in
            Task { @MainActor in panel?.dataDidChange([.app]) }
        })
        let workspace = NSWorkspace.shared.notificationCenter
        panel.kept.append(workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) {
            [weak panel] _ in Task { @MainActor in panel?.systemWillSleep() }
        })
        panel.kept.append(workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) {
            [weak panel] _ in Task { @MainActor in panel?.systemDidWake() }
        })
        return panel
    }

    /// After launch: list the skins, drop a saved choice that is gone, and
    /// prepare a restored skin once the app is idle. A choice or an open
    /// during the delay takes care of its own load.
    func start(idleDelay: Duration = .seconds(2)) async {
        let generation = generation
        await refreshList()
        guard !Task.isCancelled else { return }
        updateWatches()
        guard appState.selectedSkinID != nil, pagePhase == .base, !isVisible else { return }
        if idleDelay > .zero { try? await Task.sleep(for: idleDelay) }
        guard !Task.isCancelled, generation == self.generation else { return }
        prepareSelectedSkin()
    }

    fileprivate func resumeForChannel() {
        suspended = false
        if !unsupported { appState.restoreSkinSelection() }
        if appState.isPanelVisible { panelWillOpen() }
        startTask = Task { await start() }
    }

    fileprivate func suspend() {
        releaseViews()
        appState.skinOwnsPanel = false
        appState.applySkinSelection(nil, refreshVisiblePanel: false)
        fellBack = false
        showsFailureNotice = false
    }

    private func releaseViews() {
        suspended = true
        choosingSkin = false
        clearWarmPages()
        spares.removeAll()
        startTask?.cancel()
        startTask = nil
        isVisible = false
        record(.hidden)
        discardSurface()
        for preview in previews.values { preview.stop() }
        previews.removeAll()
        for watch in watches.values { watch.stop() }
        watches.removeAll()
    }

    func refreshList() async {
        guard let list = try? await library.list(), !suspended, !Task.isCancelled else { return }
        skins = list.map(\.manifest)
        loadErrors = Dictionary(list.compactMap { listing in listing.problem.map { (listing.manifest.id, $0) } },
                                uniquingKeysWith: { first, _ in first })
        if let id = appState.selectedSkinID, !skins.contains(where: { $0.id == id }) { select(nil) }
        for page in warmPages where !skins.contains(where: { $0.id == page.skin }) {
            invalidateWarmPage(page.skin)
        }
    }

    // MARK: - Choice

    enum AppearanceTab { case native, skins }

    // A revoked host clears the effective choice. Keep its explanation accessible
    // until the user explicitly returns to the native tab.
    private var showsUnsupportedTab = false

    var appearanceTab: AppearanceTab {
        appState.selectedSkinID != nil || showsUnsupportedTab ? .skins : .native
    }

    func selectAppearanceTab(_ tab: AppearanceTab) {
        guard !suspended, tab != appearanceTab else { return }
        switch tab {
        case .native:
            select(nil)
        case .skins:
            if unsupported {
                showsUnsupportedTab = true
            } else if let id = appState.lastSkinID, skins.isEmpty || skins.contains(where: { $0.id == id }) {
                select(id)
            } else {
                select(BuiltInSkins.minimalID)
            }
        }
    }

    /// The appearance picker. `nil` is the default panel. Takes effect at once; while
    /// the panel is closed its page prepares for the next open. Choosing the
    /// selected skin again clears its reason and count and retries a failed page.
    func select(_ id: String?) {
        guard !suspended, id == nil || !unsupported else { return }
        if id == nil { showsUnsupportedTab = false }
        setManagementFeedback()
        guard id != appState.selectedSkinID else {
            // An automatic fallback can leave a saved choice behind.
            guard let id else { return appState.selectSkin(nil) }
            problems[id] = nil
            return retry()
        }
        let warm = pageToKeep()
        discardSurface(keepingDisplay: id != nil && (isVisible || previousPanel != nil))
        if let warm { keepWarm(warm, selecting: id) }
        fellBack = false
        showsFailureNotice = false
        if let id {
            problems[id] = nil
            record(.chosen(skin: id))
        }
        appState.selectSkin(id)
        updateWatches()
        prepareSelectedSkin()
        if id == nil {
            reconcileSpare()
            if isVisible { layoutWindow?() }
        }
    }

    /// 「重试」 on the base panel's notice: the selected skin again, at once,
    /// as if chosen again (its count starts over); a skin already on screen
    /// stays. Nothing after a failed host check, which turns skins off until
    /// the app restarts.
    func retry() {
        guard let id = appState.selectedSkinID, !unsupported else { return }
        record(.chosen(skin: id))
        guard pageSurface == nil, loadTask == nil else { return }
        fellBack = false
        showsFailureNotice = false
        prepareSelectedSkin()
    }

    /// An import upgraded or replaced the skin. A watched skin (selected or
    /// previewed) also reloads through its watch; any skin drops its old
    /// reason and count, which an unwatched one would otherwise keep.
    func skinWasReinstalled(_ id: String) {
        invalidateWarmPage(id)
        record(.filesChanged(skin: id))
        problems[id] = nil
    }

    /// The skin's files changed on disk (the library's file watch reports
    /// it): its count starts over, and a failure within 2 s, a half-saved
    /// skin, does not count.
    func skinFilesDidChange(_ id: String) {
        invalidateWarmPage(id)
        record(.filesChanged(skin: id))
        problems[id] = nil
        previews[id]?.reload()
        guard id == appState.selectedSkinID, !fellBack || showsFailureNotice else { return }
        discardSurface(keepingDisplay: previousPanel != nil)
        fellBack = false
        showsFailureNotice = false
        if isVisible { prepareSelectedSkin() } else { prepareSpareIfIdle() }
    }

    private func updateWatches() {
        guard !suspended else { return }
        var ids = Set(previews.keys)
        ids.formUnion(warmPages.map(\.skin))
        if let id = appState.selectedSkinID { ids.insert(id) }
        ids = ids.filter { !library.isBuiltIn($0) && !unsupported }
        for id in watches.keys where !ids.contains(id) { watches.removeValue(forKey: id)?.stop() }
        for id in ids where watches[id] == nil {
            watches[id] = SkinFileWatch(slot: library.slot(id)) { [weak self] in self?.skinFilesDidChange(id) }
        }
    }

    func preview(_ skin: SkinManifest) -> SkinPreview? {
        guard !suspended, !unsupported else { return nil }
        if let existing = previews[skin.id] { return existing }
        let preview = SkinPreview(skin: skin, panel: self)
        previews[skin.id] = preview
        updateWatches()
        preview.reload()
        return preview
    }

    func closePreview(_ id: String) {
        previews.removeValue(forKey: id)?.stop()
        updateWatches()
    }

    // MARK: - Panel

    /// A real open of the menu-bar panel, before it is placed.
    func panelWillOpen() {
        isVisible = true
        fellBack = false
        showsFailureNotice = false
        record(.shown)
        // A relink may have completed before its observer got a turn.
        if let pageAccount, pageAccount != appState.usageAccount { discardSurface() }
        if pageSurface == nil {
            prepareSelectedSkin()
        } else {
            // Before the panel is placed, so it opens at the page's height.
            applyPendingHeight()
            if pagePhase == .ready {
                if previousPanel != nil { return waitForFirstDraw() }
                pushAfresh()
                startBeats()
                watchInput()
            }
        }
    }

    /// The panel starts closing: no earlier press or queued height carries over.
    func panelWillClose() {
        isVisible = false
        record(.hidden)
        stopBeats()
        stopPushing()
        dropPageRequests()
    }

    /// After orderOut, the outgoing view and its dimensions can be released.
    func panelDidClose() {
        if isVisible { panelWillClose() }
        releasePreviousPanel()
        prepareSpareIfIdle()
    }

    /// Explicit invalidation for inputs outside Observation, such as Sparkle's
    /// offer. Visible panels schedule a push; hidden ones rebuild on open.
    func dataDidChange(_ blocks: Set<Block> = Block.all) {
        for preview in previews.values { preview.dataDidChange(blocks) }
        snapshot.stale.formUnion(blocks)
        schedulePush()
    }

    func systemWillSleep() {
        record(.willSleep)
        stopBeats()
    }

    /// The heartbeat waits a few seconds after a wake; so does a page still loading.
    func systemDidWake() {
        record(.didWake)
        if pagePhase == .loading { armLoadTimer(generation: generation) }
        startBeats()
    }

    // MARK: - View lifecycle

    func skinPickerVisible(_ visible: Bool) {
        choosingSkin = visible && !suspended && !unsupported
        reconcileSpare()
    }

    private func pageToKeep() -> WarmPage? {
        guard previousPanel == nil, wasDisplayed, pagePhase == .ready,
              let id = appState.selectedSkinID, let account = pageAccount, account == appState.usageAccount,
              let digest = pageDigest, let surface = pageSurface, surface.isVerified, host.failure == nil else { return nil }
        let expiry = Self.after(Self.warmLifetime, on: pushClock) { [weak self] in
            self?.expireWarmPage(id)
        }
        return WarmPage(skin: id, account: account, digest: digest, surface: surface,
                        height: pageHeight, expiry: expiry)
    }

    private func keepWarm(_ page: WarmPage, selecting next: String?) {
        if warmPages.count == 2, let oldest = warmPages.first(where: { $0.skin != next }) {
            _ = takeWarmPage(oldest.skin)
        }
        warmPages.append(page)
        // The page can reload or lose its WebContent process while off screen.
        page.surface.onPageEvent = { [weak self, id = page.skin] event in
            switch event {
            case .loading, .failed, .terminated: self?.invalidateWarmPage(id)
            case .ready, .issue: break
            }
        }
    }

    private func takeWarmPage(_ id: String) -> WarmPage? {
        guard let index = warmPages.firstIndex(where: { $0.skin == id }) else { return nil }
        let page = warmPages.remove(at: index)
        page.expiry.cancel()
        page.surface.onPageEvent = nil
        return page
    }

    private func expireWarmPage(_ id: String) {
        guard takeWarmPage(id) != nil else { return }
        updateWatches()
        reconcileSpare()
    }

    private func invalidateWarmPage(_ id: String) {
        guard let page = takeWarmPage(id) else { return }
        if previousPanel?.surface === page.surface {
            releasePreviousPanel()
            previousPanel = PreviousPanel(surface: nil, size: nil)
            layoutWindow?()
        }
        updateWatches()
        reconcileSpare()
    }

    private func clearWarmPages() {
        for page in warmPages { _ = takeWarmPage(page.skin) }
    }

    /// A previously displayed document keeps its viewport and DOM. It joins the
    /// health machine and the action bridge as a fresh generation.
    private func restoreWarmPage(_ id: String, digest: Data) -> Bool {
        guard let warm = warmPages.first(where: { $0.skin == id }) else { return false }
        guard warm.account == pageAccount, warm.surface.isVerified, host.failure == nil, warm.digest == digest else {
            invalidateWarmPage(id)
            return false
        }
        _ = takeWarmPage(id)
        loadTask = nil
        pageHeight = warm.height
        attach(warm.surface, skin: id, generation: generation)
        document = 1
        record(.delivered(skin: id, generation: generation))
        if previousPanel?.surface === warm.surface {
            // A → B → A before B drew. A is already mounted at the correct size.
            previousPanel = nil
        } else if isVisible {
            layoutWindow?()
        }
        pageEvent(.ready, generation: generation)
        return true
    }

    private func prepareSelectedSkin() {
        guard let id = appState.selectedSkinID, !suspended, !unsupported, !fellBack, pageSurface == nil, loadTask == nil else { return }
        // Failed three times in a row: not tried again on its own this run.
        guard !health.isStopped(id) else {
            if isVisible {
                fellBack = true
                showsFailureNotice = true
            }
            return
        }
        let generation = generation
        pageAccount = appState.usageAccount
        if !isVisible { record(.preparingForOpen) }
        pagePhase = .loading
        loadTask = Task {
            do {
                // Validated again on every load: the files may have changed.
                let (package, digest) = try await library.loadForPanel(id)
                guard generation == self.generation else { return }
                loadErrors[id] = nil
                if let index = skins.firstIndex(where: { $0.id == id }) {
                    skins[index] = package.manifest
                } else {
                    skins.append(package.manifest)
                }
                guard pageAccount == appState.usageAccount else { return accountDidChange() }
                // The editable package may have changed inside the file watch's coalescing window.
                pageDigest = digest
                if restoreWarmPage(id, digest: digest) { return }
                while spareSurface == nil {
                    try await checkNextSurface().value
                    guard generation == self.generation else { return }
                }
                guard pageAccount == appState.usageAccount else { return accountDidChange() }
                guard let surface = spareSurface, surface.isVerified, host.failure == nil else {
                    throw host.failure ?? SkinHostError.configuration
                }
                spares.removeFirst()
                loadTask = nil
                // Start with the skin's own viewport even if the window still has the outgoing size.
                if !isVisible || previousPanel != nil, let pageSize { surface.view.setFrameSize(pageSize) }
                attach(surface, skin: id, generation: generation)
                appState.appearance.followSkinAppearance(on: surface.view)
                if isVisible, previousPanel != nil { layoutWindow?() }
                try surface.show(package, preview: false)
                startLoadDeadline(skin: id, generation: generation)
                if choosingSkin { prepareSpareIfIdle() }
            } catch {
                guard generation == self.generation else { return }
                loadTask = nil
                if host.failure != nil { return hostFailed() }
                invalidateWarmPage(id)
                record(.packageFailed(skin: id, reason: SkinImportError.reason(error)))
            }
        }
    }

    private var spareLimit: Int {
        guard !suspended && !unsupported else { return 0 }
        if choosingSkin { return 2 }
        // A recent page rejoins without an empty view, so the default panel keeps none.
        return appState.selectedSkinID != nil ? 1 : 0
    }

    private func reconcileSpare() {
        if spares.count > spareLimit { spares.removeLast(spares.count - spareLimit) }
        prepareSpareIfIdle()
    }

    private func prepareSpareIfIdle() {
        guard choosingSkin || pagePhase == .ready || (pagePhase == .base && (!isVisible || appState.selectedSkinID == nil)),
              spares.count < spareLimit else { return }
        _ = checkNextSurface()
    }

    /// A waiting page joins the same check as a background refill. An already
    /// started host check runs to its verdict even if the selection is cleared.
    private func checkNextSurface() -> Task<Void, Error> {
        if let pendingSurface { return pendingSurface }
        let check = Task { [weak self, host] in
            guard let self else { throw CancellationError() }
            let surface: any SkinPanelSurface
            do {
                guard spares.count < spareLimit else { throw CancellationError() }
                surface = try await host.makeSurface()
            } catch {
                pendingSurface = nil
                throw error
            }
            pendingSurface = nil
            guard spares.count < spareLimit else { throw CancellationError() }
            spares.append(surface)
            // WebKit may reclaim an idle process before a skin claims it.
            surface.onPageEvent = { [weak self, weak surface] event in
                guard event == .terminated, let self, let index = spares.firstIndex(where: { $0 === surface }) else { return }
                spares.remove(at: index)
                prepareSpareIfIdle()
            }
            prepareSpareIfIdle()
        }
        pendingSurface = check
        return check
    }

    private func attach(_ surface: any SkinPanelSurface, skin: String, generation: Int) {
        let scope = appState.skinStorageScopeKnown ? appState.accountFingerprint : nil
        let binding = (skin, scope, appState.usageAccount)
        surface.onPageEvent = { [weak self] event in self?.pageEvent(event, generation: generation) }
        surface.onAction = { [weak self] body in
            self?.perform(body, generation: generation, binding: binding) ?? .rejected(.unavailable)
        }
        pageSurface = surface
    }

    private func pageEvent(_ event: SkinPageEvent, generation: Int) {
        guard generation == self.generation, pageSurface != nil else { return }
        guard pageAccount == appState.usageAccount else { return accountDidChange() }
        switch event {
        case .loading:
            // A new document (the first, or the page's own reload): nothing
            // the previous one was granted or asked for carries over.
            document += 1
            wasDisplayed = false
            dropPageRequests()
            // The first commit keeps the deadline set when the package was handed over.
            if document == 1 && pagePhase == .loading { return }
            pagePhase = .loading
            stopPushing()
            stopBeats()
            if let id = appState.selectedSkinID { startLoadDeadline(skin: id, generation: generation) }
        case .ready:
            guard pagePhase == .loading else { return }
            record(.ready(generation: generation))
            loadTimer?.cancel()
            loadTimer = nil
            // Loaded this time: an earlier timeout is no longer the skin's state.
            if let id = appState.selectedSkinID { problems[id] = nil }
            pagePhase = .ready
            if isVisible, previousPanel != nil {
                waitForFirstDraw()
                return
            }
            if isVisible {
                pushAfresh()
                watchInput()
            }
            startBeats()
            prepareSpareIfIdle()
        case .failed:
            record(.loadFailed(generation: generation))
        case .issue(let issue):
            // Record only the safe classification and location. Health is unchanged.
            if issue.kind == .script {
                lastScriptError = issue.copyText
                record(.scriptError(generation: generation))
            }
        case .terminated:
            // Hidden, a reclaimed process is no failure: the next open rebuilds.
            record(.terminated(generation: generation))
        }
    }

    private func waitForFirstDraw() {
        let finish: @MainActor @Sendable () -> Void = { [weak self, generation, document] in
            guard let self, self.generation == generation, self.document == document,
                  swapDeadline != nil, isVisible, let outgoing = previousPanel,
                  pageAccount == appState.usageAccount, pageSurface?.isVerified == true else { return }
            swapDeadline?.cancel()
            swapDeadline = nil
            applyPendingHeight()
            previousPanel = nil
            // Keep the outgoing web view's delegates alive through its removal.
            withExtendedLifetime(outgoing) {
                layoutWindow?()
                outgoing.surface?.view.removeFromSuperview()
            }
            watchInput()
            startBeats()
            prepareSpareIfIdle()
            schedulePush()
        }
        swapDeadline = Self.after(.milliseconds(300), on: pushClock, finish)
        pushAfresh(afterDrawing: finish)
    }

    /// Hands an event to the health machine and does what it says.
    private func record(_ event: SkinHealth.Event) {
        switch health.handle(event, at: .now) {
        case .none: break
        case .sendBeat(let beat): sendBeat(beat)
        case .fallBack(let failure): fallBack(failure)
        case .dropView:
            discardSurface(keepingDisplay: !isVisible && previousPanel != nil)
            prepareSpareIfIdle()
        }
    }

    private func startLoadDeadline(skin: String, generation: Int) {
        record(.delivered(skin: skin, generation: generation))
        armLoadTimer(generation: generation)
    }

    /// Fires at the loading page's deadline (moved by a wake, which arms it again).
    private func armLoadTimer(generation: Int) {
        loadTimer?.cancel()
        loadTimer = nil
        guard let deadline = health.loadDeadline else { return }
        loadTimer = Task {
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled, generation == self.generation else { return }
            loadTimer = nil
            record(.loadDeadline(generation: generation))
        }
    }

    /// While the page is ready and the panel shows: one beat now, then one
    /// every interval. The health machine decides what each tick does.
    private func startBeats() {
        stopBeats()
        guard health.beats, acceptsPageInput else { return }
        let generation = generation
        beatTask = Task { [weak self, interval = health.rules.beatInterval] in
            while true {
                guard !Task.isCancelled, let self, generation == self.generation else { return }
                self.record(.beatDue)
                try? await Task.sleep(for: interval)
            }
        }
    }

    private func stopBeats() {
        beatTask?.cancel()
        beatTask = nil
    }

    private func sendBeat(_ beat: Int) {
        let generation = generation, document = document
        pageSurface?.heartbeat { [weak self] in
            guard let self, self.document == document else { return }
            record(.answered(generation: generation, beat: beat))
        }
    }

    /// This open shows the base panel with the notice. 外观 → 自定义皮肤 shows
    /// the reason. The next open tries the skin again unless it is stopped.
    private func fallBack(_ failure: SkinHealth.Failure) {
        if let id = appState.selectedSkinID { problems[id] = failure.text }
        discardSurface(keepingDisplay: !isVisible && previousPanel != nil)
        fellBack = true
        showsFailureNotice = true
        prepareSpareIfIdle()
    }

    private func releasePreviousPanel() {
        guard let previousPanel else { return }
        previousPanel.surface?.view.removeFromSuperview()
        self.previousPanel = nil
    }

    private func discardSurface(keepingDisplay: Bool = false) {
        generation += 1
        if keepingDisplay, pageAccount == nil || pageAccount == appState.usageAccount {
            if previousPanel == nil {
                previousPanel = pagePhase == .ready
                    ? PreviousPanel(surface: pageSurface, size: pageSize)
                    : PreviousPanel(surface: nil, size: nil)
            }
        } else {
            releasePreviousPanel()
        }
        loadTask?.cancel()
        loadTask = nil
        loadTimer?.cancel()
        loadTimer = nil
        stopBeats()
        _ = health.handle(.discarded, at: .now)
        stopPushing()
        pageSurface?.onPageEvent = nil
        pageSurface?.onAction = nil
        // Off screen at once: a hidden panel may not redraw, and its page
        // must not keep running without the surface that can revoke it.
        if pageSurface !== previousPanel?.surface { pageSurface?.view.removeFromSuperview() }
        pageSurface = nil
        pageAccount = nil
        pageDigest = nil
        wasDisplayed = false
        snapshot = SkinSnapshot()
        document = 0
        dropPageRequests()
        pageHeight = nil
        lastScriptError = nil
        pagePhase = .base
    }

    private func observeHost() {
        withObservationTracking { _ = host.failure } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if self.host.failure != nil { self.hostFailed() } else { self.observeHost() }
            }
        }
    }

    /// Revocation only stops loading: the page stays until its view is gone.
    private func hostFailed() {
        guard !unsupported else { return }
        showsUnsupportedTab = appState.selectedSkinID != nil || choosingSkin
        unsupported = true
        clearWarmPages()
        spares.removeAll()
        for preview in previews.values { preview.hostFailed() }
        discardSurface()
        appState.selectSkin(nil, remember: false)
        updateWatches()
    }

    private func observeAccount() {
        withObservationTracking {
            _ = appState.usageAccount
            _ = appState.skinStorageScopeKnown
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.accountDidChange()
                self.observeAccount()
            }
        }
    }

    /// The page saw the previous account's figures: a new view for the new one.
    private func accountDidChange() {
        for preview in previews.values { preview.accountDidChange() }
        clearWarmPages()
        updateWatches()
        reconcileSpare()
        guard let pageAccount, pageAccount != appState.usageAccount else { return }
        discardSurface()
        prepareSelectedSkin()
    }

    // MARK: - Actions

    /// One call from the current page (the surface checked where it came
    /// from). An action that reaches outside the panel uses up the press
    /// only when accepted.
    private func perform(_ body: Any, generation: Int,
                         binding: (skin: String, scope: String?, account: UInt)) -> SkinActionReceipt {
        guard generation == self.generation, pageSurface != nil, binding.account == appState.usageAccount else {
            return .rejected(.unavailable)
        }
        let action: SkinAction
        switch SkinAction.parse(body, today: appState.usageNow()) {
        case .success(let parsed): action = parsed
        case .failure(let reason): return .rejected(reason)
        }
        let instant = now()
        if action.name.reachesOutside {
            guard isVisible else { return .rejected(.unavailable) }
            guard pagePhase == .ready, activations.allows(action.name, at: instant) else {
                return .rejected(.needsUserActivation)
            }
        }
        switch action {
        case .resizeHeight(let height):
            requestHeight(height)
        case .useDefaultPanel:
            // This open only, and no failure: no notice, no count, no reason
            // in 外观 → 自定义皮肤. The choice stays selected.
            guard isVisible else { return .rejected(.unavailable) }
            discardSurface()
            fellBack = true
        case .openWeb(let page):
            guard let url = appState.usageServer.url(for: page.path) else { return .rejected(.unavailable) }
            openURL(url)
        case .setPeriod(let period):
            appState.selectSkinPeriod(period)
        case .setFilters(let change):
            // All dimensions checked before any is set; the same filters read nothing.
            guard let filters = appState.skinFilters(change) else { return .rejected(.invalidArgs) }
            if filters != appState.filters { appState.filters = filters }
        case .syncUsage:
            guard appState.isConfigured else { return .rejected(.unavailable) }
            guard appState.syncStatus != .syncing, cooldowns.allowsSync(at: instant) else { return .rejected(.cooldown) }
            cooldowns.acceptSync(at: instant)
            Task { [appState] in await appState.triggerSync() }
        case .refreshQuotas(let provider):
            // The subscriptions the native button would read: all enabled, or that one.
            let enabled = appState.quotaCardProviders
            let involved = provider.map { enabled.contains($0) ? [$0] : [] } ?? enabled
            guard !involved.isEmpty else { return .rejected(.unavailable) }
            guard !involved.contains(where: { appState.isRateLimitRefreshing($0) }),
                  cooldowns.allowsQuotas(involved, at: instant) else { return .rejected(.cooldown) }
            cooldowns.acceptQuotas(involved, at: instant)
            let scope = provider.map(QuotaRefreshScope.one) ?? .all
            Task { [appState] in await appState.refreshQuotas(scope) }
        case .openSettings(let destination):
            openSettings(destination)
        case .checkForUpdates:
            // Only once Sparkle found one: the path of the panel's 「发现更新」.
            guard updateVersion() != nil else { return .rejected(.unavailable) }
            checkForUpdates()
        case .quit:
            quit()
        case .storageGet, .storageSet:
            guard let storage, let scope = binding.scope else { return .rejected(.unavailable) }
            return storage.perform(action, skin: binding.skin, scope: scope)
        }
        if action.name.reachesOutside { activations.use(action.name) }
        return .ok
    }

    private func watchInput() {
        guard let view = pageSurface?.view else { return }
        wasDisplayed = true
        let generation = generation
        inputSource.watch(view) { [weak self] input in
            guard let self, generation == self.generation else { return }
            userDid(input)
        }
    }

    /// A press counts only while the page is shown and loaded.
    private func userDid(_ input: SkinUserInput) {
        guard isVisible, pagePhase == .ready else { return }
        switch input {
        case .pressed: activations.press(at: now())
        case .held: activations.hold(at: now())
        }
    }

    /// At least `minimumHeight`; a burst of requests becomes one resize.
    private func requestHeight(_ height: CGFloat) {
        pendingHeight = max(Self.minimumHeight, height.rounded())
        guard isVisible, heightTask == nil else { return }
        let generation = generation
        heightTask = Task { [weak self] in
            guard let self, !Task.isCancelled, generation == self.generation else { return }
            heightTask = nil
            applyPendingHeight()
        }
    }

    private func applyPendingHeight() {
        guard let height = pendingHeight, let manifest = selectedManifest else { return }
        pendingHeight = nil
        if height != pageHeight ?? CGFloat(manifest.height) { pageHeight = height }
    }

    /// Closing, a new document or a destroyed view: earlier presses and a
    /// height not applied yet are void.
    private func dropPageRequests() {
        inputSource.stop()
        activations.reset()
        heightTask?.cancel()
        heightTask = nil
        pendingHeight = nil
    }

    // MARK: - Push


    private func schedulePush() {
        // Nothing stale: an earlier push of the same change already went out.
        guard isVisible, acceptsPageInput, !snapshot.stale.isEmpty else { return }
        if cooldown == nil { pushNow() } else { pushOwed = true }
    }

    /// A real open or a newly loaded page: every block worked out, pushed at once.
    private func pushAfresh(afterDrawing: (@MainActor () -> Void)? = nil) {
        snapshot.stale = Block.all
        pushNow(afterDrawing: afterDrawing)
    }

    private func pushNow(afterDrawing: (@MainActor () -> Void)? = nil) {
        pushOwed = false
        // A revoked view gets nothing more (the host's failure handler removes it).
        guard isVisible, pagePhase == .ready, let surface = pageSurface, surface.isVerified else { return }
        // Reopening can reload the config before its observation callback runs.
        guard pageAccount == appState.usageAccount else { return accountDidChange() }
        // Over a native subscription detail, select activity for the skin's own filters.
        guard let payload = snapshot.payload(for: self, preview: phase == .base,
                                             changed: { [weak self] in self?.schedulePush() }) else { return }
        startCooldown()
        startTick()
        surface.deliver(payload, afterDrawing: afterDrawing)
    }

    private func startCooldown() {
        cooldown?.cancel()
        cooldown = Self.after(pushInterval, on: pushClock) { [weak self] in
            guard let self else { return }
            cooldown = nil
            if pushOwed { pushNow() }
        }
    }

    /// Quota pace moves with the clock (the new panel reads it every 30 s
    /// too): only the quota block is worked out again, never the usage.
    private func startTick() {
        guard tick == nil else { return }
        tick = Self.every(tickInterval, on: pushClock) { [weak self] in
            guard let self else { return false }
            snapshot.stale.insert(.quota)
            schedulePush()
            return true
        }
    }

    // Deadlines are fixed when a timer is set, not when its task first runs.

    private static func after<C: Clock>(_ delay: Duration, on clock: C,
                                        _ action: @escaping @MainActor @Sendable () -> Void) -> Task<Void, Never>
        where C.Duration == Duration {
        let deadline = clock.now.advanced(by: delay)
        return Task { @MainActor in
            try? await clock.sleep(until: deadline, tolerance: nil)
            guard !Task.isCancelled else { return }
            action()
        }
    }

    /// Runs `action` every `interval` until it returns false or the task is cancelled.
    private static func every<C: Clock>(_ interval: Duration, on clock: C,
                                        _ action: @escaping @MainActor @Sendable () -> Bool) -> Task<Void, Never>
        where C.Duration == Duration {
        let first = clock.now.advanced(by: interval)
        return Task { @MainActor in
            var next = first
            while true {
                try? await clock.sleep(until: next, tolerance: nil)
                guard !Task.isCancelled, action() else { return }
                // From now, so a Mac that slept does not fire the missed ticks in a row.
                next = clock.now.advanced(by: interval)
            }
        }
    }

    /// Hidden or destroyed: no pending push and no timer.
    private func stopPushing() {
        swapDeadline?.cancel()
        swapDeadline = nil
        cooldown?.cancel()
        cooldown = nil
        pushOwed = false
        tick?.cancel()
        tick = nil
    }
}

/// Each visible consumer has its own block cache and subscriptions.
@MainActor
final class SkinSnapshot {
    typealias Block = SkinPanel.Block
    var stale = Block.all
    private var snapshot: SkinData?
    private var watched: Set<Block> = []

    /// The snapshot at `usageNow()`: stale blocks worked out again, the rest
    /// as last pushed. `generatedAt` is always now.
    func payload(for panel: SkinPanel, preview: Bool = false,
                 changed: @escaping @MainActor @Sendable () -> Void) -> Data? {
        let appState = panel.appState
        let now = appState.usageNow()
        let last = snapshot
        func block<Value>(_ block: Block, _ kept: Value?, _ build: () -> Value) -> Value {
            if let kept, !stale.contains(block) { return kept }
            // Still observed from an earlier build: one observation at a time.
            guard watched.insert(block).inserted else { return build() }
            return withObservationTracking(build) { [weak self] in
                // An immutable reference: the weak capture's box must not be
                // sent into the closures below (Swift 6.2 rejects that).
                guard let self else { return }
                // Marked at once (the observed state is all main-actor), so
                // every block one change touches is stale before the push,
                // which waits until the change is done.
                MainActor.assumeIsolated {
                    self.watched.remove(block)
                    self.stale.insert(block)
                }
                Task { @MainActor in changed() }
            }
        }
        var data = SkinData(
            meta: block(.meta, last?.meta) { appState.skinMeta(at: now, appearance: panel.appearance()) },
            app: block(.app, last?.app) { appState.skinApp(updateVersion: panel.updateVersion()) },
            account: block(.account, last?.account) { appState.skinAccount() },
            sync: block(.sync, last?.sync) { appState.skinSync() },
            usage: block(.usage, last?.usage) { appState.skinUsage(at: now) },
            activity: block(.activity, last?.activity) { appState.skinActivity(at: now, preview: preview) },
            quota: block(.quota, last?.quota) { appState.skinQuota(at: now) }
        )
        data.meta.generatedAt = now
        snapshot = data
        stale = []
        return try? SkinInterface.current.json(data)
    }
}

extension EnvironmentValues {
    /// The panel's skins while web skins are switched on (`SkinFeature`); nil otherwise.
    @Entry var skinPanel: SkinPanel? = nil
}

/// Read the observable panel inside SwiftUI so already-open windows follow the channel.
struct SkinFeatureEnvironment: ViewModifier {
    let skins: SkinFeature

    func body(content: Content) -> some View {
        content.environment(\.skinPanel, skins.panel)
    }
}
