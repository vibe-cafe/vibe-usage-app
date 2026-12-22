import SwiftUI

/// Manages a standalone NSWindow for settings.
/// Settings is kept as an explicit NSWindow so it can coexist cleanly with the
/// custom menu-bar panel and Sparkle's normal AppKit dialogs.
///
/// The window is 700 × 460 (it may be dragged taller, never wider),
/// with the content running under a transparent title bar so the
/// sidebar reaches the top edge. Only the close button is live, as Apple
/// recommends for settings windows.
///
/// Switching the interface style keeps this window and its state: the
/// SwiftUI content redraws with the other theme, and the window's own
/// background, appearance and button position follow the same theme.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()

    private var window: NSWindow?
    private weak var observedPreference: InterfaceStylePreference?
    var skins = SkinFeature()
    private var navigation = SettingsNavigation()
    /// The open window's; its views own it.
    weak var model: SettingsModel?

    /// Standard Settings opens on 通用 and brings an existing window forward
    /// on its current page. An explicit destination also selects its page.
    func show(
        appState: AppState,
        updaterViewModel: UpdaterViewModel,
        destination: SettingsDestination = .standard
    ) {
        // ActivationCoordinator remains the single policy touch point; while
        // Settings is visible it keeps the app `.regular` even if the user
        // has hidden the Dock icon.
        ActivationCoordinator.shared.windowDidOpen(.settings)
        NSApp.activate(ignoringOtherApps: true)

        if let window, window.isVisible {
            navigation.open(
                destination, zCodeKeyConfigured: appState.zCodeAPIKeyConfigured,
                cursorNeedsSignIn: appState.cursorSignInNeeded, skinPanel: skins.panel
            )
            window.makeKeyAndOrderFront(nil)
            return
        }

        navigation = SettingsNavigation()
        navigation.open(
            destination, zCodeKeyConfigured: appState.zCodeAPIKeyConfigured,
            cursorNeedsSignIn: appState.cursorSignInNeeded, skinPanel: skins.panel
        )

        let model = SettingsModel(appState: appState)
        self.model = model
        let settingsView = SettingsView()
            .environment(appState)
            .environment(navigation)
            .environment(model)
            .modifier(SkinFeatureEnvironment(skins: skins))
            .environmentObject(updaterViewModel)

        let hostingController = NSHostingController(rootView: settingsView)
        // The window, not SwiftUI's ideal size, decides the frame; the root
        // view's min/max frame keeps the width fixed.
        hostingController.sizingOptions = []

        let size = SettingsTheme.windowSize
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = hostingController
        window.title = "\(AppConfig.displayName) Settings"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        // With a full-size content view the frame is the window's real size
        // (the title bar is drawn over the content), so size by frame.
        window.minSize = size
        window.maxSize = NSSize(width: size.width, height: 10_000)
        window.setFrame(NSRect(origin: .zero, size: size), display: false)
        // Resizable only to grow taller; zoom would do nothing useful.
        window.standardWindowButton(.zoomButton)?.isEnabled = false
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self
        followTheme(appState.interfaceStyle, in: window)
        window.makeKeyAndOrderFront(nil)
        placeWindowButtons(in: window)
    }

    /// Reopened windows reuse the outstanding observation on the app's preference.
    func followTheme(_ preference: InterfaceStylePreference, in window: NSWindow) {
        self.window = window
        let theme = preference.settingsTheme
        window.appearance = theme.appearance.appKit
        window.backgroundColor = theme.contentNSColor
        placeWindowButtons(in: window, center: theme.windowButtonCenter)

        guard observedPreference !== preference else { return }
        observedPreference = preference
        withObservationTracking {
            _ = preference.settingsTheme
        } onChange: { [weak self, weak preference] in
            Task { @MainActor in
                guard let self, let preference, self.observedPreference === preference else { return }
                self.observedPreference = nil
                if let window = self.window { self.followTheme(preference, in: window) }
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        model?.feedbackTask?.cancel()
        skins.panel?.skinPickerVisible(false)
        ActivationCoordinator.shared.windowDidClose(.settings)
        // Drop the closed window's content so nothing it showed (the 通用
        // preview's desktop picture included) stays in memory; the next
        // `show` builds a fresh window anyway.
        guard let closing = notification.object as? NSWindow else { return }
        DispatchQueue.main.async { [weak self] in
            closing.contentViewController = nil
            if self?.window === closing { self?.window = nil }
        }
    }

    // MARK: - Window buttons

    /// The design centers the window buttons over the sidebar (whose items
    /// start at 52 pt): classic 24 pt below the top edge and 22 pt in, modern
    /// 22 pt and 26 pt (`SettingsTheme.windowButtonCenter`); AppKit's default
    /// places them higher for a plain title bar. Only the position moves —
    /// the buttons stay the system's own. AppKit lays them out again on
    /// resize and key changes, so those re-apply it.

    private func placeWindowButtons(in window: NSWindow, center: CGPoint? = nil) {
        let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
            .compactMap { window.standardWindowButton($0) }
        guard let first = buttons.first, let container = first.superview, buttons.count == 3 else { return }
        let spacing = buttons[1].frame.minX - buttons[0].frame.minX
        guard spacing > 0 else { return }
        let size = first.frame.size
        guard let center = center ?? observedPreference?.settingsTheme.windowButtonCenter else { return }
        let fromTop = center.y - size.height / 2
        // Stay inside the title bar view: never move a button out of it.
        let y = container.isFlipped ? fromTop : container.bounds.height - fromTop - size.height
        guard y >= 0, y + size.height <= container.bounds.height else { return }
        let x = center.x - size.width / 2
        for (index, button) in buttons.enumerated() {
            button.setFrameOrigin(NSPoint(x: x + CGFloat(index) * spacing, y: y))
        }
    }

    func windowDidResize(_ notification: Notification) {
        if let window = notification.object as? NSWindow { placeWindowButtons(in: window) }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if let window = notification.object as? NSWindow { placeWindowButtons(in: window) }
    }

    func windowDidResignKey(_ notification: Notification) {
        if let window = notification.object as? NSWindow { placeWindowButtons(in: window) }
    }
}
