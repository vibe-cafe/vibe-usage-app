import AppKit
import Combine
import Observation
import SwiftUI

/// The web-skin switch (#186, #192), like `AppConfig.interfaceStyleReleased`
/// before #113. Closed, the app has no 皮肤 page, never creates the skin host
/// and ignores a saved skin choice. Debug builds open it with
/// `VIBE_USAGE_SKINS=1`; tests build a `SkinPanel` themselves.
enum SkinFeature {
    static var isEnabled: Bool { isEnabled(environment: ProcessInfo.processInfo.environment) }

    static func isEnabled(environment: [String: String]) -> Bool {
        if AppConfig.skinsReleased { return true }
        #if DEBUG
        return environment["VIBE_USAGE_SKINS"] == "1"
        #else
        return false
        #endif
    }
}

/// Skins that ship inside the app, each in its own folder under
/// `BuiltInSkins/` (copied as a tree, see Package.swift).
enum BuiltInSkins {
    /// Folder by skin id.
    static let shipped = ["vibe-usage.minimal": "minimal"]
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
}

/// What the panel needs from a verified skin view: `SkinSurface` in the app,
/// a stand-in in tests.
@MainActor
protocol SkinPanelSurface: AnyObject {
    var view: NSView { get }
    var isVerified: Bool { get }
    var onPageEvent: ((SkinPageEvent) -> Void)? { get set }
    /// The page's action calls from its current entry document (`SkinSurface.receive`).
    var onAction: ((Any) -> SkinActionReceipt)? { get set }
    /// Installs the data bridge and the action channel and starts loading the package's entry page.
    func show(_ package: SkinPackage) throws
    /// Hands the page one full snapshot (`SkinInterface.json`).
    func deliver(_ payload: Data)
}

/// The host's part in the panel's lifecycle: `SkinHost` in the app.
@MainActor
protocol SkinViewHost: AnyObject {
    var failure: SkinHostError? { get }
    func preflightWhenIdle() async throws
    func makeSurface() async throws -> any SkinPanelSurface
    func releaseIdleSurface()
}

extension SkinHost: SkinViewHost {
    func makeSurface() async throws -> any SkinPanelSurface { try await prepare() }
}

extension SkinSurface: SkinPanelSurface {
    var view: NSView { webView }

    func show(_ package: SkinPackage) throws {
        webView.configuration.userContentController.addUserScript(SkinBridge.script())
        installActionChannel()
        try load(entry: package.manifest.entry, files: SkinBridge.resources(package.files))
    }

    func deliver(_ payload: Data) {
        guard isVerified else { return }
        webView.callAsyncJavaScript(SkinBridge.deliver, arguments: ["payload": String(decoding: payload, as: UTF8.self)],
                                    in: nil, in: .page, completionHandler: nil)
    }
}

/// The menu-bar panel's skin branch (#192): which skin owns the panel, the
/// life of its web view, and the snapshots pushed into it.
///
/// - A choice made while the panel is closed is only saved; the view is
///   built at the next open. With a skin selected, the host's check runs
///   while the app is idle, so the first open does not wait for it.
/// - Switching or clearing the skin, or an account or server change,
///   destroys the view. Everything an old view reports afterwards is ignored
///   (`generation`), and the panel's size is read from here when applied.
/// - Until its entry page has loaded, the view stays hidden over the native
///   background. Not loaded 3 s after its content was handed over, or its
///   content process exiting while the panel shows, returns this open to the
///   base panel; the next open tries again. A failed host check
///   (`SkinHost.failure`) releases the view at once and turns skins off for
///   this run; the saved choice stays for the next launch.
/// - Every real open pushes the current snapshot once the page is ready;
///   while the panel shows, changes are pushed at most every 250 ms, the
///   latest only. Closing drops a pending push. A push reads nothing.
/// - Actions (#194): the current page's calls, checked by the surface (view,
///   main frame, entry, document). `resizeHeight` and `useDefaultPanel` may
///   come at any time; an action that reaches outside the panel needs the
///   page shown and loaded and a press the app saw in the view within a
///   second (`SkinActivations`, `SkinInputMonitor`), once per action. A new
///   document, closing the panel or destroying the view voids every press
///   and a height not yet applied.
@MainActor
@Observable
final class SkinPanel {
    enum Phase: Equatable { case base, loading, ready }

    /// Every skin the 皮肤 page lists, by name.
    private(set) var skins: [SkinManifest] = []
    /// `.loading` shows the native background with the view hidden; `.base` the base panel.
    private(set) var phase: Phase = .base
    /// The view on screen or loading. Held for as long as it is shown: the
    /// web view keeps its delegates weakly.
    private(set) var surface: (any SkinPanelSurface)?
    /// The host's check failed: no skin loads until the app restarts.
    private(set) var unsupported = false
    /// Why a skin last fell back, by id (the 皮肤 page shows it under the skin).
    private(set) var problems: [String: String] = [:]

    /// The height the page asked for (`resizeHeight`) for as long as its view
    /// lives; nil keeps the manifest's.
    private(set) var pageHeight: CGFloat?

    /// The panel's size while a skin owns it; nil for the base panel. The
    /// panel caps the height at the screen's.
    var size: CGSize? {
        guard phase != .base, let manifest = selectedManifest else { return nil }
        return CGSize(width: CGFloat(manifest.width), height: pageHeight ?? CGFloat(manifest.height))
    }

    private var selectedManifest: SkinManifest? {
        guard let id = appState.selectedSkinID else { return nil }
        return skins.first(where: { $0.id == id })
    }

    /// `resizeHeight` never makes the panel shorter than this.
    static let minimumHeight: CGFloat = 200

    @ObservationIgnored private let appState: AppState
    @ObservationIgnored private let library: SkinLibrary
    @ObservationIgnored private let host: any SkinViewHost
    @ObservationIgnored private let updateVersion: @MainActor () -> String?
    @ObservationIgnored private let appearance: @MainActor () -> SkinData.Appearance
    @ObservationIgnored private let loadTimeout: Duration
    @ObservationIgnored private let pushInterval: Duration
    @ObservationIgnored private let tickInterval: Duration
    @ObservationIgnored private let inputSource: any SkinInputSource
    @ObservationIgnored private let openURL: @MainActor (URL) -> Void
    @ObservationIgnored private let now: @MainActor () -> ContinuousClock.Instant

    /// Bumped whenever the view is destroyed; callbacks of an older view stop counting.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var isVisible = false
    /// This open already fell back to the base panel.
    @ObservationIgnored private var fellBack = false
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var loadTimer: Task<Void, Never>?
    @ObservationIgnored private var preflight: Task<Void, Never>?
    @ObservationIgnored private var pendingPush: Task<Void, Never>?
    @ObservationIgnored private var tick: Task<Void, Never>?
    @ObservationIgnored private var lastPush: ContinuousClock.Instant?
    @ObservationIgnored private var watching = false
    @ObservationIgnored private var kept: [AnyObject] = []
    /// The page's document has committed but not finished loading.
    @ObservationIgnored private var pageLoading = false
    @ObservationIgnored private var activations = SkinActivations()
    /// The latest `resizeHeight` not applied yet: on the next turn while the
    /// panel shows, else at the next open.
    @ObservationIgnored private var pendingHeight: CGFloat?
    @ObservationIgnored private var heightTask: Task<Void, Never>?

    init(appState: AppState, library: SkinLibrary, host: any SkinViewHost,
         updateVersion: @escaping @MainActor () -> String? = { nil },
         appearance: @escaping @MainActor () -> SkinData.Appearance = SkinPanel.systemAppearance,
         loadTimeout: Duration = .seconds(3), pushInterval: Duration = .milliseconds(250),
         tickInterval: Duration = .seconds(30),
         inputSource: any SkinInputSource = SkinInputMonitor(),
         openURL: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) },
         now: @escaping @MainActor () -> ContinuousClock.Instant = { .now }) {
        self.appState = appState
        self.library = library
        self.host = host
        self.updateVersion = updateVersion
        self.appearance = appearance
        self.loadTimeout = loadTimeout
        self.pushInterval = pushInterval
        self.tickInterval = tickInterval
        self.inputSource = inputSource
        self.openURL = openURL
        self.now = now
        unsupported = host.failure != nil
        observeHost()
        observeAccount()
    }

    /// The app's own panel: built-in skins, the shared host, Sparkle's offer
    /// and the system appearance.
    static func live(appState: AppState, updater: UpdaterViewModel) -> SkinPanel {
        let panel = SkinPanel(
            appState: appState,
            library: SkinLibrary(builtIns: BuiltInSkins.folders(), interface: .current),
            host: SkinHost.shared,
            updateVersion: { updater.availableUpdate?.displayVersionString }
        )
        panel.kept.append(updater.$availableUpdate.dropFirst().sink { [weak panel] _ in
            Task { @MainActor in panel?.dataDidChange() }
        })
        panel.kept.append(NSApplication.shared.observe(\.effectiveAppearance) { [weak panel] _, _ in
            Task { @MainActor in panel?.dataDidChange() }
        })
        return panel
    }

    static func systemAppearance() -> SkinData.Appearance {
        NSApplication.shared.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
    }

    /// After launch: list the skins, drop a saved choice that is gone, and
    /// with a skin selected run the host's check once the app is idle.
    func start(idleDelay: Duration = .seconds(2)) async {
        await refreshList()
        preflightWhenIdle(after: idleDelay)
    }

    func refreshList() async {
        guard let list = try? await library.list() else { return }
        skins = list
        if let id = appState.selectedSkinID, !list.contains(where: { $0.id == id }) { select(nil) }
    }

    // MARK: - Choice

    /// The 皮肤 page. `nil` is the default panel. Takes effect at once; while
    /// the panel is closed the choice is only saved.
    func select(_ id: String?) {
        guard id != appState.selectedSkinID, id == nil || !unsupported else { return }
        discardSurface()
        fellBack = false
        if let id { problems[id] = nil }
        appState.selectSkin(id)
        if id == nil {
            host.releaseIdleSurface()
        } else {
            preflightWhenIdle(after: .zero)
            if isVisible { showSelectedSkin() }
        }
    }

    // MARK: - Panel

    /// A real open of the menu-bar panel, before it is placed.
    func panelWillOpen() {
        isVisible = true
        fellBack = false
        if surface == nil {
            showSelectedSkin()
        } else {
            // Before the panel is placed, so it opens at the page's height.
            applyPendingHeight()
            if phase == .ready {
                pushNow()
                watchInput()
            }
        }
    }

    /// The panel starts closing: no earlier press or queued height carries over.
    func panelDidClose() {
        isVisible = false
        pendingPush?.cancel()
        pendingPush = nil
        tick?.cancel()
        tick = nil
        dropPageRequests()
    }

    /// Something a snapshot shows may have changed: the system appearance, a
    /// found update, or (observed here) the app state.
    func dataDidChange() {
        schedulePush()
        watchData()
    }

    // MARK: - View lifecycle

    private func showSelectedSkin() {
        guard let id = appState.selectedSkinID, !unsupported, !fellBack, surface == nil, loadTask == nil else { return }
        let generation = generation
        phase = .loading
        loadTask = Task { [library, host] in
            do {
                // Validated again on every load: the files may have changed.
                let package = try await library.load(id)
                guard generation == self.generation else { return }
                if let index = skins.firstIndex(where: { $0.id == id }) {
                    skins[index] = package.manifest
                } else {
                    skins.append(package.manifest)
                }
                let surface = try await host.makeSurface()
                guard generation == self.generation else { return }
                loadTask = nil
                attach(surface, generation: generation)
                try surface.show(package)
                startLoadTimer(generation: generation)
            } catch {
                guard generation == self.generation else { return }
                loadTask = nil
                if host.failure != nil { return hostFailed() }
                fallBack(problem: (error as? SkinImportError)?.errorDescription ?? "包有问题")
            }
        }
    }

    private func attach(_ surface: any SkinPanelSurface, generation: Int) {
        surface.onPageEvent = { [weak self] event in self?.pageEvent(event, generation: generation) }
        surface.onAction = { [weak self] body in self?.perform(body, generation: generation) ?? .rejected(.unavailable) }
        self.surface = surface
    }

    private func pageEvent(_ event: SkinPageEvent, generation: Int) {
        guard generation == self.generation, surface != nil else { return }
        switch event {
        case .loading:
            // A new document (the first, or the page's own reload): nothing
            // the previous one was granted or asked for carries over.
            pageLoading = true
            dropPageRequests()
        case .ready:
            loadTimer?.cancel()
            loadTimer = nil
            pageLoading = false
            // Loaded this time: an earlier timeout is no longer the skin's state.
            if let id = appState.selectedSkinID { problems[id] = nil }
            phase = .ready
            if isVisible {
                pushNow()
                watchInput()
            }
        case .failed:
            if phase == .loading { fallBack() }
        case .terminated:
            // Hidden, a reclaimed process is no failure: the next open rebuilds.
            if isVisible { fallBack() } else { discardSurface() }
        }
    }

    private func startLoadTimer(generation: Int) {
        loadTimer = Task { [loadTimeout] in
            try? await Task.sleep(for: loadTimeout)
            guard !Task.isCancelled, generation == self.generation, phase == .loading else { return }
            fallBack(problem: "加载超时")
        }
    }

    /// This open shows the base panel; the next one tries the skin again.
    private func fallBack(problem: String? = nil) {
        if let problem, let id = appState.selectedSkinID { problems[id] = problem }
        discardSurface()
        fellBack = true
    }

    private func discardSurface() {
        generation += 1
        loadTask?.cancel()
        loadTask = nil
        loadTimer?.cancel()
        loadTimer = nil
        pendingPush?.cancel()
        pendingPush = nil
        tick?.cancel()
        tick = nil
        surface?.onPageEvent = nil
        surface?.onAction = nil
        // Off screen at once: a hidden panel may not redraw, and its page
        // must not keep running without the surface that can revoke it.
        surface?.view.removeFromSuperview()
        surface = nil
        lastPush = nil
        pageLoading = false
        dropPageRequests()
        pageHeight = nil
        phase = .base
    }

    private func preflightWhenIdle(after delay: Duration) {
        guard appState.selectedSkinID != nil, !unsupported, preflight == nil else { return }
        preflight = Task { [host] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            try? await host.preflightWhenIdle()
            preflight = nil
            // Deselected meanwhile: keep no verified view for nothing.
            if appState.selectedSkinID == nil { host.releaseIdleSurface() }
        }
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
        unsupported = true
        discardSurface()
        preflight?.cancel()
        preflight = nil
        appState.selectSkin(nil, remember: false)
    }

    private func observeAccount() {
        withObservationTracking { _ = appState.usageAccount } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.accountDidChange()
                self.observeAccount()
            }
        }
    }

    /// The page saw the previous account's figures: a new view for the new one.
    private func accountDidChange() {
        guard surface != nil || loadTask != nil else { return }
        discardSurface()
        if isVisible { showSelectedSkin() }
    }

    // MARK: - Actions

    /// One call from the current page (the surface checked where it came from).
    private func perform(_ body: Any, generation: Int) -> SkinActionReceipt {
        guard generation == self.generation, surface != nil else { return .rejected(.unavailable) }
        let action: SkinAction
        switch SkinAction.parse(body) {
        case .success(let parsed): action = parsed
        case .failure(let reason): return .rejected(reason)
        }
        let instant = now()
        if action.name.reachesOutside {
            guard isVisible else { return .rejected(.unavailable) }
            guard phase == .ready, !pageLoading, activations.allows(action.name, at: instant) else {
                return .rejected(.needsUserActivation)
            }
        }
        switch action {
        case .resizeHeight(let height):
            requestHeight(height)
        case .useDefaultPanel:
            // This open only; the choice stays (unlike 「恢复默认面板」, #195).
            guard isVisible else { return .rejected(.unavailable) }
            fallBack()
        case .openWeb(let page):
            guard let url = appState.usageServer.url(for: page.path) else { return .rejected(.unavailable) }
            activations.use(.openWeb)
            openURL(url)
        }
        return .ok
    }

    private func watchInput() {
        guard let view = surface?.view else { return }
        inputSource.watch(view) { [weak self] input in self?.userDid(input) }
    }

    /// A press counts only while the page is shown and loaded.
    private func userDid(_ input: SkinUserInput) {
        guard isVisible, phase == .ready, !pageLoading else { return }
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

    private func payload() -> Data? {
        try? SkinInterface.current.json(appState.skinData(appearance: appearance(), updateVersion: updateVersion()))
    }

    private func watchData() {
        guard !watching, isVisible, phase == .ready else { return }
        watching = true
        withObservationTracking { _ = payload() } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.watching = false
                self.dataDidChange()
            }
        }
    }

    private func schedulePush() {
        guard isVisible, phase == .ready, pendingPush == nil else { return }
        let wait = lastPush.map { pushInterval - (ContinuousClock.now - $0) } ?? .zero
        guard wait > .zero else { return pushNow() }
        let generation = generation
        pendingPush = Task {
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, generation == self.generation else { return }
            pendingPush = nil
            pushNow()
        }
    }

    private func pushNow() {
        pendingPush?.cancel()
        pendingPush = nil
        // A revoked view gets nothing more (the host's failure handler removes it).
        guard isVisible, phase == .ready, let surface, surface.isVerified, let payload = payload() else { return }
        surface.deliver(payload)
        lastPush = .now
        watchData()
        startTick()
    }

    /// Quota pace moves with the clock: the new panel reads it every 30 s too.
    private func startTick() {
        guard tick == nil else { return }
        tick = Task { [weak self, tickInterval] in
            while true {
                try? await Task.sleep(for: tickInterval)
                guard !Task.isCancelled, let self else { return }
                self.schedulePush()
            }
        }
    }
}

extension EnvironmentValues {
    /// The panel's skins while web skins are switched on (`SkinFeature`); nil otherwise.
    @Entry var skinPanel: SkinPanel? = nil
}
