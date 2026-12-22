import SwiftUI
import Combine
import Sparkle

enum UpdateChannel: String {
    case stable, preview
}

/// Bridges Sparkle's SPUUpdater to SwiftUI.
/// Only activates when running inside a real .app bundle —
/// `swift run` has no Info.plist so Sparkle would fail.
@MainActor
final class UpdaterViewModel: NSObject, ObservableObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    private var updaterController: SPUStandardUpdaterController?
    private var updater: SPUUpdater?
    private var sessionObservation: AnyCancellable?
    private let defaults: UserDefaults
    @Published private(set) var updateChannel: UpdateChannel
    // Sparkle reads the URL and channel in separate callbacks. Keep them on
    // the same choice for the entire session, even if Settings changes.
    private var effectiveChannel: UpdateChannel
    private var sessionInProgress = false
    private var switchedBack = false

    var channelCaption: String? {
        if updateChannel == .preview { return "同时接收公测版和正式版。" }
        return switchedBack ? "保留当前版本，等更新的正式版。" : nil
    }

    @Published var canCheckForUpdates = false
    @Published private(set) var automaticallyChecksForUpdates = false

    /// The appcast item for a pending update, or nil if none has been discovered
    /// (or the user skipped / installed it). Drives the in-popover update banner.
    @Published var availableUpdate: SUAppcastItem?

    var isAvailable: Bool { updater != nil }

    override convenience init() {
        self.init(defaults: .standard)
        let enabled = Bundle.main.bundlePath.hasSuffix(".app") && Bundle.main.infoDictionary?["SUFeedURL"] != nil
        guard enabled else { return }
        let controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: self,
            userDriverDelegate: self
        )
        updaterController = controller
        observeUpdater(controller.updater)
    }

    /// - Parameters:
    ///   - routeIsReady: Whether every route an update check reaches can be
    ///     followed right now (`SystemProxy.followableRoutes`).
    ///   - routesAreDirectAtOnce: Whether the fixed settings send every one of
    ///     them direct, with no PAC (`SystemProxy.routesAreDirectAtOnce`).
    ///   - recoveryTiming: The waits while a background check is held (tests).
    ///   - runBackgroundCheck: Starts the held background check (tests: a stand-in).
    ///   - runManualCheck: Hands a manual check to Sparkle (tests: a stand-in).
    ///   - showRouteNotReady: Shows `RouteNotReadyAlert` (tests: a stand-in).
    ///   - setUpdateWindowVisible: Lowers or restores the popup around
    ///     Sparkle's windows (tests: a stand-in).
    init(
        defaults: UserDefaults, updater: SPUUpdater? = nil,
        routeIsReady: @escaping @MainActor ([URL]) async -> Bool = { await SystemProxy.followableRoutes(for: $0) != nil },
        routesAreDirectAtOnce: @escaping @MainActor ([URL]) -> Bool = {
            SystemProxy.routesAreDirectAtOnce($0, settings: SystemProxy.currentSettings())
        },
        recoveryTiming: RouteRecovery.Timing? = nil,
        now: @escaping () -> Date = Date.init,
        runBackgroundCheck: @escaping @MainActor (SPUUpdater) -> Void = { $0.checkForUpdatesInBackground() },
        runManualCheck: @escaping @MainActor (SPUUpdater) -> Void = { $0.checkForUpdates() },
        showRouteNotReady: @escaping @MainActor (RouteNotReadyAlert) -> Void = RouteNotReadyAlert.present,
        setUpdateWindowVisible: @escaping @MainActor (Bool) -> Void = {
            ActivationCoordinator.shared.updateModalVisibilityDidChange($0)
        }
    ) {
        self.defaults = defaults
        let selected = defaults.string(forKey: "updateChannel").flatMap(UpdateChannel.init(rawValue:)) ?? .stable
        updateChannel = selected
        effectiveChannel = selected
        self.routeIsReady = routeIsReady
        self.routesAreDirectAtOnce = routesAreDirectAtOnce
        self.recoveryTiming = recoveryTiming
        self.now = now
        self.runBackgroundCheck = runBackgroundCheck
        self.runManualCheck = runManualCheck
        self.showRouteNotReady = showRouteNotReady
        self.setUpdateWindowVisible = setUpdateWindowVisible
        super.init()
        if let updater { observeUpdater(updater) }
    }

    private func observeUpdater(_ updater: SPUUpdater) {
        self.updater = updater
        sessionObservation = updater.publisher(for: \.sessionInProgress)
            .sink { [weak self] in self?.sessionDidChange($0) }
        updater.publisher(for: \.canCheckForUpdates)
            .assign(to: &$canCheckForUpdates)
        updater.publisher(for: \.automaticallyChecksForUpdates)
            .assign(to: &$automaticallyChecksForUpdates)
    }

    func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        updater?.automaticallyChecksForUpdates = enabled
        // Turned off: a background check held for the route is not made up.
        if !enabled { dropOwedBackgroundCheck() }
    }

    func selectUpdateChannel(_ channel: UpdateChannel) {
        guard isAvailable, updateChannel != channel else { return }
        switchedBack = channel == .stable
        updateChannel = channel
        defaults.set(channel.rawValue, forKey: "updateChannel")
        applyChannelWhenIdle()
    }

    func sessionDidChange(_ active: Bool) {
        sessionInProgress = active
        applyChannelWhenIdle()
        // No session, no Sparkle window. Sparkle turns a manual check away
        // while a background session without a window runs, and such a session
        // ends without standardUserDriverWillFinishUpdateSession (#227).
        if !active { setUpdateWindowVisible(false) }
        // A background check owed while Sparkle was ending the held session:
        // on a later turn, once Sparkle's own callback has returned.
        if !active, owesBackgroundCheck {
            Task { self.runOwedBackgroundCheck() }
        }
    }

    private func applyChannelWhenIdle() {
        guard !sessionInProgress, effectiveChannel != updateChannel else { return }
        effectiveChannel = updateChannel
        if effectiveChannel == .stable, availableUpdate?.channel != nil { availableUpdate = nil }
    }

    static let previewFeedURL = "https://github.com/vibe-cafe/vibe-usage-app/releases/latest/download/preview-appcast.xml"
    static let stableFeedURL = "https://github.com/vibe-cafe/vibe-usage-app/releases/latest/download/appcast.xml"

    func feedURLString(for updater: SPUUpdater) -> String? {
        effectiveChannel == .preview ? Self.previewFeedURL : nil
    }

    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        effectiveChannel == .preview ? ["preview"] : []
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        // Sparkle can request an immediate background check when the channel changed.
        if updateCheck == .updatesInBackground, !updater.automaticallyChecksForUpdates {
            throw NSError(
                domain: "VibeUsage.UpdateCheck",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "自动检查更新已关闭"]
            )
        }
        // The route was confirmed just now, or the fixed settings send it all
        // direct (no PAC: known at once, most users): this check goes ahead,
        // so nothing is owed any more.
        if routeIsFreshlyReady || routesAreDirectAtOnce(updateRouteURLs) {
            dropOwedBackgroundCheck()
            return
        }
        // Not confirmed (or not followable): nothing is sent. A background
        // check is made up once the route can be followed. A manual one never
        // gets here on an unsure route (`startManualCheck` shows our alert
        // instead of calling Sparkle); should it, Sparkle shows this text.
        if updateCheck == .updatesInBackground {
            owesBackgroundCheck = true
            confirmRoute()
        }
        throw NSError(
            domain: "VibeUsage.UpdateCheck",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: RouteNotReadyAlert.text().message]
        )
    }

    func checkForUpdates() {
        guard let updater else { return }
        // Sparkle's "Checking for updates…" progress window appears immediately —
        // BEFORE any user-driver delegate callback fires — so lower the popup
        // now rather than waiting for standardUserDriverWillHandleShowingUpdate.
        // The matching restore comes from standardUserDriverWillFinishUpdateSession,
        // or from sessionDidChange when Sparkle turned this check away.
        setUpdateWindowVisible(true)
        // Activate explicitly so Sparkle's windows come forward from the nonactivating panel.
        NSApp.activate(ignoringOtherApps: true)
        Task { await startManualCheck(updater) }
    }

    /// A manual check confirms the route first (PAC included). Followable:
    /// Sparkle checks, and its permission callback lets it through on the
    /// fresh answer. Unsure: our own alert (`RouteNotReadyAlert`, maintainer
    /// 2026-12-15) and Sparkle is not called, so nothing is sent and owed.
    func startManualCheck(_ updater: SPUUpdater) async {
        var followable = routesAreDirectAtOnce(updateRouteURLs)
        if !followable { followable = await refreshRouteVerdict() }
        // Again: a background session may have ended while the route was asked.
        setUpdateWindowVisible(true)
        if followable {
            runManualCheck(updater)
        } else {
            showRouteNotReady(.text())
        }
    }

    // MARK: - Route gate (#146)

    /// Sparkle connects by itself, with the system's default route, which
    /// goes direct when a PAC cannot be read or names a proxy that is down.
    /// So before every check the routes it will take are confirmed: the feed
    /// on github.com and the two hosts GitHub redirects release files to,
    /// each by the user's own rules — direct where they send it direct, else
    /// through a proxy that answers now. A background check that
    /// cannot be confirmed is held and made up once (`RouteRecovery`); a
    /// manual one shows `RouteNotReadyAlert`. Sparkle's own connections
    /// start a moment after the answer; a proxy that drops in that moment is
    /// not covered (recorded in the plan, third-party code unchanged).
    /// How long a confirmed route lets Sparkle's next check go ahead. The
    /// answer is for the feed it was asked for: a channel change voids it.
    static let routeVerdictLifetime: TimeInterval = 10
    static let downloadHosts = ["objects.githubusercontent.com", "release-assets.githubusercontent.com"]

    private let routeIsReady: @MainActor ([URL]) async -> Bool
    private let routesAreDirectAtOnce: @MainActor ([URL]) -> Bool
    private let recoveryTiming: RouteRecovery.Timing?
    private let now: () -> Date
    private let runBackgroundCheck: @MainActor (SPUUpdater) -> Void
    private let runManualCheck: @MainActor (SPUUpdater) -> Void
    private let showRouteNotReady: @MainActor (RouteNotReadyAlert) -> Void
    private let setUpdateWindowVisible: @MainActor (Bool) -> Void
    /// When the routes were last found followable, and for which URLs.
    private var routeReady: (at: Date, urls: [URL])?
    private var routeCheck: Task<Void, Never>?
    private var recovery: RouteRecovery?
    /// Sparkle wanted a background check while the route was unsure.
    private(set) var owesBackgroundCheck = false

    /// The feed of the channel in use and the release file hosts.
    var updateRouteURLs: [URL] {
        let stable = Bundle.main.infoDictionary?["SUFeedURL"] as? String ?? Self.stableFeedURL
        let feed = effectiveChannel == .preview ? Self.previewFeedURL : stable
        return ([feed] + Self.downloadHosts.map { "https://\($0)/" }).compactMap(URL.init(string:))
    }

    var isWaitingForRoute: Bool { recovery?.isWaiting ?? false }

    private var routeIsFreshlyReady: Bool {
        guard let routeReady, routeReady.urls == updateRouteURLs else { return false }
        let age = now().timeIntervalSince(routeReady.at)
        return age >= 0 && age < Self.routeVerdictLifetime
    }

    /// Asks for the routes now and keeps the answer for the next check. An
    /// answer that comes back after the channel changed is for the other
    /// feed: it counts as unsure.
    @discardableResult
    func refreshRouteVerdict() async -> Bool {
        let urls = updateRouteURLs
        let followable = await routeIsReady(urls)
        let ready = followable && urls == updateRouteURLs
        routeReady = ready ? (at: now(), urls: urls) : nil
        return ready
    }

    /// One route check for a held background check; while unsure, waits
    /// with `RouteRecovery` (only while something is owed).
    private func confirmRoute() {
        guard routeCheck == nil, !isWaitingForRoute else { return }
        routeCheck = Task {
            let ready = await refreshRouteVerdict()
            routeCheck = nil
            if ready {
                runOwedBackgroundCheck()
            } else if owesBackgroundCheck {
                waitForRoute()
            }
        }
    }

    private func waitForRoute() {
        let recovery = self.recovery ?? RouteRecovery(timing: recoveryTiming ?? .live) { [weak self] in
            await self?.refreshRouteVerdict() ?? false
        } onReady: { [weak self] in
            self?.runOwedBackgroundCheck()
        }
        self.recovery = recovery
        recovery.start()
    }

    private func runOwedBackgroundCheck() {
        guard owesBackgroundCheck, let updater else { return }
        // Turned off meanwhile: not made up (the existing rule).
        guard updater.automaticallyChecksForUpdates else {
            dropOwedBackgroundCheck()
            return
        }
        // Sparkle is still ending the held session, or another one runs:
        // `sessionDidChange(false)` comes back here.
        guard !updater.sessionInProgress else { return }
        guard routeIsFreshlyReady else {
            confirmRoute()
            return
        }
        owesBackgroundCheck = false
        runBackgroundCheck(updater)
    }

    private func dropOwedBackgroundCheck() {
        owesBackgroundCheck = false
        recovery?.stop()
    }

    // Sparkle's update UI (the "update available" window, progress windows,
    // and alerts) lives at normal window level, which the popup's `.popUpMenu`
    // panel would bury. These two callbacks bracket the whole update session:
    // WillHandleShowingUpdate fires right before the update window appears
    // (both user-initiated and scheduled checks); WillFinishUpdateSession fires
    // when a session that showed a window ends (installed / skipped / dismissed /
    // error / no update found); one that ends without it is caught by the
    // session observation (#227). We don't hide the popup — just signal the
    // coordinator to lower its level so Sparkle's windows show above it.
    // NOTE: standardUserDriverWill/DidShowModalAlert are NOT sufficient here —
    // they only wrap NSAlert runModal (errors, "no update"), never the main
    // update window. `nonisolated` because the protocol isn't
    // @MainActor-annotated; we hop to the main actor before touching
    // coordinator state.
    nonisolated func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        Task { @MainActor in setUpdateWindowVisible(true) }
    }

    nonisolated func standardUserDriverWillFinishUpdateSession() {
        Task { @MainActor in setUpdateWindowVisible(false) }
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        availableUpdate = item
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        availableUpdate = nil
    }

    func updater(
        _ updater: SPUUpdater,
        userDidMake choice: SPUUserUpdateChoice,
        forUpdate updateItem: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        if choice != .dismiss { availableUpdate = nil }
    }
}

/// What 「检查更新…」 shows while the route cannot be followed (#146; the
/// maintainer's wording, 2026-12-15, replacing Sparkle's 「更新错误！」
/// alert): a system alert with the app's icon and one button, in the app's
/// language like the main menu (`ApplicationMenu`).
struct RouteNotReadyAlert: Equatable {
    let title: String
    let message: String
    let button: String

    static func text(language: String? = Bundle.main.preferredLocalizations.first) -> RouteNotReadyAlert {
        language == "zh-Hans"
            ? RouteNotReadyAlert(title: "暂时无法检查更新", message: "代理还没准备好，请稍后再试。", button: "好")
            : RouteNotReadyAlert(title: "Can't Check for Updates Right Now",
                                 message: "Your proxy isn't ready yet. Please try again later.", button: "OK")
    }

    /// `NSAlert` takes the app's own icon. Sparkle never opened a session,
    /// so the popup's level is restored here instead of by Sparkle's
    /// end-of-session callback.
    @MainActor static func present(_ text: RouteNotReadyAlert) {
        let alert = NSAlert()
        alert.messageText = text.title
        alert.informativeText = text.message
        alert.addButton(withTitle: text.button)
        alert.runModal()
        ActivationCoordinator.shared.updateModalVisibilityDidChange(false)
    }
}
