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

    init(defaults: UserDefaults, updater: SPUUpdater? = nil) {
        self.defaults = defaults
        let selected = defaults.string(forKey: "updateChannel").flatMap(UpdateChannel.init(rawValue:)) ?? .stable
        updateChannel = selected
        effectiveChannel = selected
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
    }

    private func applyChannelWhenIdle() {
        guard !sessionInProgress, effectiveChannel != updateChannel else { return }
        effectiveChannel = updateChannel
        if effectiveChannel == .stable, availableUpdate?.channel != nil { availableUpdate = nil }
    }

    func feedURLString(for updater: SPUUpdater) -> String? {
        effectiveChannel == .preview
            ? "https://github.com/vibe-cafe/vibe-usage-app/releases/latest/download/preview-appcast.xml" : nil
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
    }

    func checkForUpdates() {
        guard let updater else { return }
        // Sparkle's "Checking for updates…" progress window appears immediately —
        // BEFORE any user-driver delegate callback fires — so lower the popup
        // now rather than waiting for standardUserDriverWillHandleShowingUpdate.
        // The matching restore comes from standardUserDriverWillFinishUpdateSession
        // (every Sparkle session ends by dismissing the update installation).
        ActivationCoordinator.shared.updateModalVisibilityDidChange(true)
        // Activate explicitly so Sparkle's windows come forward from the nonactivating panel.
        NSApp.activate(ignoringOtherApps: true)
        updater.checkForUpdates()
    }

    // Sparkle's update UI (the "update available" window, progress windows,
    // and alerts) lives at normal window level, which the popup's `.popUpMenu`
    // panel would bury. These two callbacks bracket the whole update session:
    // WillHandleShowingUpdate fires right before the update window appears
    // (both user-initiated and scheduled checks); WillFinishUpdateSession fires
    // when the session ends for ANY reason (installed / skipped / dismissed /
    // error / no update found). We don't hide the popup — just signal the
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
        Task { @MainActor in ActivationCoordinator.shared.updateModalVisibilityDidChange(true) }
    }

    nonisolated func standardUserDriverWillFinishUpdateSession() {
        Task { @MainActor in ActivationCoordinator.shared.updateModalVisibilityDidChange(false) }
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
