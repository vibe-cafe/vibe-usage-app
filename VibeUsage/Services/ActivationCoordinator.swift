import AppKit

enum DashboardOpenRequest {
    case activation, reopen

    static func statusItemClickRequiresActivation(dashboardIsUnobstructed: Bool) -> Bool {
        !dashboardIsUnobstructed
    }

    func canPresent(showInDock: Bool, policy: NSApplication.ActivationPolicy, unobstructed: Bool) -> Bool {
        // A pinned Dock icon (or opening the bundle again in Finder) can send
        // a reopen even when the app normally runs as an accessory.
        unobstructed && (self == .reopen || (showInDock && policy == .regular))
    }
}

/// Centralizes `NSApplication.activationPolicy` and Dock presentation
/// management across the menu-bar popup, Settings and skin previews.
///
/// The policy follows the user's "show in Dock" preference (`.regular` when
/// shown, `.accessory` when hidden). While a Settings or preview window is
/// open the app is promoted to `.regular`, so that window
/// keeps a main menu and a Cmd-Tab entry even when the Dock icon is off.
/// The coordinator owns the only `setActivationPolicy` call site so
/// popup/settings transitions and preference changes cannot fight each other.
@MainActor
final class ActivationCoordinator {
    static let shared = ActivationCoordinator()

    enum EditorWindow: Hashable { case settings, preview(String) }
    private var editorWindows: Set<EditorWindow> = []
    private var updateModalVisible = false

    /// Policy last applied by `reconcile()`. Policy and Dock icon are only
    /// touched on actual transitions — reassigning `applicationIconImage`
    /// forces a Dock redraw even when nothing changed. `nil` until the first
    /// reconcile so launch always applies, including dev runs without a
    /// bundle where the initial policy is already `.regular`.
    private var appliedPolicy: NSApplication.ActivationPolicy?

    private lazy var dockIcon: NSImage? = loadDockIcon()

    /// Lower the popup while any Settings or preview window can take focus.
    var onEditorVisibilityChange: ((Bool) -> Void)?

    /// Invoked around a Sparkle update session. `true` = update UI about to
    /// show — the "checking" progress window, the update-available window, or
    /// an alert (lower the popup so Sparkle's normal-level windows aren't
    /// buried under the `.popUpMenu` panel); `false` = session finished
    /// (restore). We deliberately do NOT close the popup — it stays open
    /// behind/around the update dialog, just no longer on top of it.
    var onUpdateModalVisibilityChange: ((Bool) -> Void)?

    private init() {}

    /// Popup visibility doesn't currently influence the policy; the hooks stay
    /// so surfaces keep reporting transitions through the coordinator.
    func popupDidOpen() {
        reconcile()
    }

    func popupDidClose() {
        reconcile()
    }

    func windowDidOpen(_ window: EditorWindow) {
        let wasEmpty = editorWindows.isEmpty
        editorWindows.insert(window)
        reconcile()
        if wasEmpty { onEditorVisibilityChange?(true) }
    }

    func windowDidClose(_ window: EditorWindow) {
        guard editorWindows.remove(window) != nil else { return }
        reconcile()
        if editorWindows.isEmpty { onEditorVisibilityChange?(false) }
    }

    func updateModalVisibilityDidChange(_ visible: Bool) {
        updateModalVisible = visible
        onUpdateModalVisibilityChange?(visible)
    }

    func canPresentDashboard(for request: DashboardOpenRequest) -> Bool {
        request.canPresent(showInDock: showInDock, policy: NSApp.activationPolicy(), unobstructed: dashboardIsUnobstructed)
    }

    var dashboardIsUnobstructed: Bool {
        editorWindows.isEmpty && !updateModalVisible
    }

    /// Applies the user's Dock visibility preference: at launch (before any
    /// other startup work, so a hidden Dock icon never flashes) and whenever
    /// `AppState.showInDock` changes. While Settings is open the change is
    /// deferred by the reconcile arbitration until the window closes, which
    /// is what the settings footer promises.
    func applyDockPreference() {
        reconcile()
    }

    private var showInDock: Bool {
        UserDefaults.standard.object(forKey: "showInDock") as? Bool ?? true
    }

    private func reconcile() {
        let policy: NSApplication.ActivationPolicy = (showInDock || !editorWindows.isEmpty) ? .regular : .accessory
        guard policy != appliedPolicy else { return }
        appliedPolicy = policy

        if NSApp.activationPolicy() != policy {
            NSApp.setActivationPolicy(policy)
        }

        // Let macOS draw the bundle's layered icon without overriding it with the legacy PNG.
        if #available(macOS 26, *), Bundle.main.infoDictionary?["CFBundleIconName"] != nil { return }
        NSApp.applicationIconImage = policy == .regular ? dockIcon : nil
    }

    private func loadDockIcon() -> NSImage? {
        let appIconPath = "Assets.xcassets/AppIcon.appiconset/icon_512x512"
        if let url = Bundle.appResources.url(forResource: appIconPath, withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            image.size = NSSize(width: 128, height: 128)
            return image
        }

        if let image = NSImage(named: "AppIcon") {
            return image
        }

        if let url = Bundle.appResources.url(forResource: "menubar-icon", withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            image.size = NSSize(width: 128, height: 128)
            return image
        }

        return nil
    }
}
