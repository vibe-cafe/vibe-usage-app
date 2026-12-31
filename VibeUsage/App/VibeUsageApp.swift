import AppKit

@main
enum VibeUsageApp {
    @MainActor static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let appState = AppState()
    private let updaterViewModel = UpdaterViewModel()
    private var menuBarController: MenuBarController?

    func applicationWillFinishLaunching(_ notification: Notification) {
        appState.appearance.followSystem(NSApplication.shared)
        // Before any view: the new panel's typefaces.
        AppFonts.registerAppFonts()
        ApplicationMenu(settingsTarget: self).install(in: NSApp)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The open-application event is current from here on, only while this
        // method runs (nil in `applicationWillFinishLaunching`, #176).
        let launchedAsLoginItem = LoginLaunch.isLoginItemLaunch()
        ActivationCoordinator.shared.applyDockPreference()
        if launchedAsLoginItem {
            // The proxy client may not be up yet: network reads wait for it.
            debugLog("[launch] login item launch — network reads wait for the proxy (at most \(Int(LoginLaunch.proxyWaitLimit))s)")
            appState.launchWaitsForProxy = true
        }
        // Restore an eligible skin before initialize() chooses the launch period.
        let skins = SkinFeature(updater: updaterViewModel) { [appState, updaterViewModel] in
            SkinPanel.live(appState: appState, updater: updaterViewModel)
        }
        SettingsWindowController.shared.skins = skins
        appState.initialize()
        menuBarController = MenuBarController(appState: appState, updaterViewModel: updaterViewModel,
                                              skins: skins)
        #if DEBUG
        // Local UI checks and preview builds: open Settings right after launch.
        if ProcessInfo.processInfo.environment["VIBE_USAGE_SETTINGS_UI_TEST"] == "1" {
            showSettings()
        }
        #endif
    }

    @objc func showSettings(_ sender: Any? = nil) {
        SettingsWindowController.shared.show(appState: appState, updaterViewModel: updaterViewModel)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.menuBarController?.presentPanel(for: .activation)
        }
    }

    // No `applicationWillResignActive` dismissal: the app also resigns active
    // for its own reasons (closing the Settings window flips the activation
    // policy back when the Dock icon is hidden, which deactivates the app), and
    // that used to take the popover down together with Settings.
    // `MenuBarController` closes the popover when `NSWorkspace` reports that
    // *another* application took focus — the actual "user switched away" signal.

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        menuBarController?.presentPanel(for: .reopen)
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        // A Cursor sign-in still waiting for the browser: stop its CLI too,
        // or it would keep polling (and could finish signing in) with nothing
        // left to keep the sign-in or watch the proxy.
        appState.cursorLogin.cancelSignIn()
        // Quota reads outlive the panel, but not the app.
        appState.cancelRateLimitRefreshes()
    }
}
