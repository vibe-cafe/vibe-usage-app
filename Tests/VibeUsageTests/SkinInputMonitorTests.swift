import AppKit
import WebKit
import XCTest
@testable import VibeUsage

/// Mouse down and up through the application's own dispatch, where a
/// real click goes (a test process runs no event loop of its own).
@MainActor
func sendMouseClick(at point: NSPoint, in target: NSWindow) {
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        NSApp.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: target.windowNumber, context: nil, eventNumber: 0,
                                           clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!)
    }
}

/// A window with a web view holding a `<select>` and a date input, watched
/// by the app's `SkinInputMonitor` (#194). What the monitor reported, what
/// the page saw and each native menu session are timed on one clock.
@MainActor
final class MenuInputRig: NSObject, WKNavigationDelegate {
    final class KeyPanel: NSPanel { override var canBecomeKey: Bool { true } }
    /// The test process may be inactive or the screen locked: a first click
    /// must still reach the page instead of only activating the window.
    final class FirstMouseView: WKWebView { override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true } }

    private final class PageLog: NSObject, WKScriptMessageHandler {
        var receive: (@MainActor (String) -> Void)?
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            receive?(String(describing: message.body))
        }
    }

    struct MenuSession { var began: ContinuousClock.Instant; var ended: ContinuousClock.Instant? }

    let window: NSWindow
    let web: WKWebView
    let monitor = SkinInputMonitor()
    private(set) var reports: [(input: SkinUserInput, at: ContinuousClock.Instant)] = []
    private(set) var page: [(event: String, at: ContinuousClock.Instant)] = []
    private(set) var sessions: [MenuSession] = []
    private var onMenuOpen: (() -> Void)?
    private var loaded = false
    private var observers: [NSObjectProtocol] = []
    private let log = PageLog()

    init(byHand: Bool) {
        _ = NSApplication.shared
        let frame = NSRect(x: 240, y: 240, width: 440, height: 340)
        window = byHand
            ? NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
            : KeyPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(log, name: "log")
        web = FirstMouseView(frame: window.contentView!.bounds, configuration: config)
        super.init()
        window.title = "皮肤动作：原生菜单"
        window.contentView!.addSubview(web)
        web.navigationDelegate = self
        log.receive = { [weak self] event in self?.page.append((event, .now)) }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.sessions.append(MenuSession(began: .now))
                    let action = self.onMenuOpen
                    self.onMenuOpen = nil
                    action?()
                }
            },
            center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.sessions.isEmpty else { return }
                    self.sessions[self.sessions.count - 1].ended = .now
                }
            },
        ]
    }

    func load(steps: String = "") async throws {
        let html = """
            <!doctype html><meta charset="utf-8">
            <body style="margin:0;font:14px -apple-system;color:#222;background:#f4f4f4">
            <select id="s" style="position:absolute;left:20px;top:20px;width:180px;height:28px">
              <option value="a">Alpha</option><option value="b">Beta</option><option value="c">Gamma</option></select>
            <input id="d" type="date" value="2026-12-02" style="position:absolute;left:20px;top:80px;width:180px;height:28px">
            <div style="position:absolute;left:20px;right:20px;top:130px;line-height:1.6">\(steps)</div>
            <script>
            const post = m => webkit.messageHandlers.log.postMessage(m);
            s.addEventListener('change', () => post('select ' + s.value));
            d.addEventListener('change', () => post('date ' + d.value));
            </script>
            """
        web.loadHTMLString(html, baseURL: nil)
        try await Self.wait(timeout: .seconds(10)) { self.loaded }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded = true }

    func watch() {
        monitor.watch(web) { [weak self] input in self?.reports.append((input, .now)) }
    }

    func close() {
        monitor.stop()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        for child in window.childWindows ?? [] { child.orderOut(nil) }
        window.orderOut(nil)
    }

    func clearReports() { reports = [] }

    /// Runs `action` once the next native menu has been open for `delay`.
    func whenMenuOpens(after delay: Duration, _ action: @escaping @MainActor () -> Void) {
        onMenuOpen = {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay / .seconds(1)) {
                MainActor.assumeIsolated { action() }
            }
        }
    }

    /// The center of a page element, in window coordinates.
    func point(of id: String) async throws -> NSPoint {
        let value = try await web.evaluateJavaScript(
            "(() => { const r = document.getElementById('\(id)').getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]; })()")
        let xy = try XCTUnwrap(value as? [Double])
        return web.convert(NSPoint(x: xy[0], y: xy[1]), to: nil)
    }

    /// A key through the application's dispatch.
    func key(_ code: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags = [], in target: NSWindow) {
        NSApp.sendEvent(Self.keyEvent(code, characters, modifiers, window: target.windowNumber))
    }

    /// A key queued for an open menu, which reads the queue itself while it tracks.
    func menuKey(_ code: UInt16, _ characters: String) {
        NSApp.postEvent(Self.keyEvent(code, characters, [], window: 0), atStart: false)
    }

    private static func keyEvent(_ code: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags,
                                 window: Int) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window, context: nil,
                         characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
    }

    struct TimedOut: Error {}

    static func wait(timeout: Duration = .seconds(8), _ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < end else {
                XCTFail("Timed out")
                throw TimedOut()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// #194's one assumption no unit test can make: a choice in a native menu
/// the skin's view opened (`<select>`, the date picker) is seen by the app
/// as the user's input, however long the menu stayed open, while cancelling
/// it, a script and clicks elsewhere are not. Opt-in like `SkinWebKitTests`
/// (GUI login with working WebContent). The automatic test queues events the
/// way the system does, through AppKit's own dispatch and menu tracking;
/// `testNativeMenuChoiceByHand` repeats it with a person's mouse.
@MainActor
final class SkinInputMonitorTests: XCTestCase {
    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VIBE_USAGE_TEST_SKIN_WEBKIT"] == "1",
                          "Set VIBE_USAGE_TEST_SKIN_WEBKIT=1 in a GUI login.")
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(300)) }

    func testNativeMenuChoiceCountsAndCancelScriptAndOtherWindowsDoNot() async throws {
        let rig = MenuInputRig(byHand: false)
        defer { rig.close() }
        rig.window.orderFrontRegardless()
        try await rig.load()
        rig.watch()
        let select = try await rig.point(of: "s")

        // Chosen 1.2 s after the menu opened, with the menu's own keys.
        rig.whenMenuOpens(after: .milliseconds(1200)) {
            rig.menuKey(125, String(UnicodeScalar(NSDownArrowFunctionKey)!))
            rig.menuKey(36, "\r")
        }
        sendMouseClick(at: select, in: rig.window)
        try await MenuInputRig.wait { rig.page.contains { $0.event == "select b" } }
        try await settle()
        XCTAssertEqual(rig.reports.map(\.input), [.pressed, .held, .pressed], "the click, its mouse-up, the choice")
        let change = try XCTUnwrap(rig.page.first { $0.event == "select b" }?.at)
        let opened = try XCTUnwrap(rig.reports.first?.at), chosen = try XCTUnwrap(rig.reports.last?.at)
        XCTAssertGreaterThan(chosen - opened, .milliseconds(1100))
        XCTAssertTrue(chosen < change, "the app hears of the choice before the page's change")
        XCTAssertLessThan(change - chosen, .milliseconds(300))

        // Cancelled 1.2 s after it opened: nothing after the click that opened it.
        rig.clearReports()
        let changes = rig.page.count
        rig.whenMenuOpens(after: .milliseconds(1200)) { rig.menuKey(53, "\u{1b}") }
        sendMouseClick(at: select, in: rig.window)
        try await MenuInputRig.wait { rig.sessions.count == 2 && rig.sessions[1].ended != nil }
        try await settle()
        XCTAssertEqual(rig.reports.map(\.input), [.pressed, .held])
        XCTAssertEqual(rig.page.count, changes)

        // A script changing the value.
        rig.clearReports()
        _ = try await rig.web.evaluateJavaScript("s.value = 'c'; s.dispatchEvent(new Event('change')); 0")
        try await MenuInputRig.wait { rig.page.contains { $0.event == "select c" } }
        try await settle()
        XCTAssertTrue(rig.reports.isEmpty)

        // A click in another of the app's windows (Settings, say).
        let other = NSWindow(contentRect: NSRect(x: 760, y: 240, width: 200, height: 120), styleMask: [.titled],
                             backing: .buffered, defer: false)
        other.orderFrontRegardless()
        defer { other.orderOut(nil) }
        sendMouseClick(at: NSPoint(x: 100, y: 60), in: other)
        try await settle()
        XCTAssertTrue(rig.reports.isEmpty)

        // Keys while the view has focus: a letter counts, Escape and Command shortcuts do not.
        rig.window.makeFirstResponder(rig.web)
        rig.key(7, "x", in: rig.window)
        rig.key(53, "\u{1b}", in: rig.window)
        rig.key(0, "a", .command, in: rig.window)
        try await settle()
        XCTAssertEqual(rig.reports.map(\.input), [.pressed])

        // The date picker opens a window of its own over the view's; a click there counts.
        rig.clearReports()
        sendMouseClick(at: try await rig.point(of: "d"), in: rig.window)
        try await MenuInputRig.wait { rig.window.childWindows?.contains { $0.isVisible } == true }
        let picker = try XCTUnwrap(rig.window.childWindows?.first { $0.isVisible })
        sendMouseClick(at: NSPoint(x: picker.frame.width / 2, y: picker.frame.height * 0.3), in: picker)
        try await settle()
        XCTAssertEqual(rig.reports.map(\.input), [.pressed, .held, .pressed, .held])
    }

    /// Inputs that are not the skin's, right after one that was: a choice in
    /// a pop-up menu of another window within a second of a press in the
    /// view, and keys while the view does not have focus.
    func testMenusAndKeysElsewhereDoNotCount() async throws {
        final class FirstMousePopUp: NSPopUpButton { override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true } }
        let rig = MenuInputRig(byHand: false)
        defer { rig.close() }
        rig.window.orderFrontRegardless()
        try await rig.load()
        rig.watch()
        let other = NSWindow(contentRect: NSRect(x: 760, y: 240, width: 220, height: 120), styleMask: [.titled],
                             backing: .buffered, defer: false)
        let popUp = FirstMousePopUp(frame: NSRect(x: 20, y: 40, width: 160, height: 26), pullsDown: false)
        popUp.addItems(withTitles: ["Alpha", "Beta"])
        other.contentView!.addSubview(popUp)
        other.orderFrontRegardless()
        defer { other.orderOut(nil) }

        // A press on an empty part of the page, then within the second the other window's menu, chosen.
        sendMouseClick(at: NSPoint(x: 360, y: 300), in: rig.window)
        XCTAssertEqual(rig.reports.map(\.input), [.pressed, .held])
        // AppKit's own pop-up menu runs no timers while it tracks: queue its keys first.
        rig.menuKey(125, String(UnicodeScalar(NSDownArrowFunctionKey)!))
        rig.menuKey(36, "\r")
        sendMouseClick(at: popUp.convert(NSPoint(x: popUp.bounds.midX, y: popUp.bounds.midY), to: nil), in: other)
        try await MenuInputRig.wait { rig.sessions.first?.ended != nil }
        try await settle()
        XCTAssertEqual(popUp.indexOfSelectedItem, 1, "the other window's menu was chosen")
        XCTAssertLessThan(try XCTUnwrap(rig.sessions.first?.began) - rig.reports[0].at, .seconds(1))
        XCTAssertEqual(rig.reports.map(\.input), [.pressed, .held])

        // Keys while the panel's focus is elsewhere, and in the other window.
        rig.clearReports()
        rig.window.makeFirstResponder(nil)
        rig.key(7, "x", in: rig.window)
        other.makeFirstResponder(popUp)
        rig.key(7, "x", in: other)
        try await settle()
        XCTAssertTrue(rig.reports.isEmpty)
        // The same key with focus in the view does count.
        rig.window.makeFirstResponder(rig.web)
        rig.key(7, "x", in: rig.window)
        XCTAssertEqual(rig.reports.map(\.input), [.pressed])
    }

    /// The same with a person's own mouse, on an unlocked screen:
    /// `VIBE_USAGE_TEST_SKIN_WEBKIT=1 VIBE_USAGE_TEST_SKIN_MENU_BY_HAND=1 swift test --disable-sandbox --filter SkinInputMonitorTests/testNativeMenuChoiceByHand`
    /// and follow the steps in the window within 90 s.
    func testNativeMenuChoiceByHand() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VIBE_USAGE_TEST_SKIN_MENU_BY_HAND"] == "1",
                          "Set VIBE_USAGE_TEST_SKIN_MENU_BY_HAND=1 and follow the steps in the window.")
        let rig = MenuInputRig(byHand: true)
        let previousPolicy = NSApp.activationPolicy()
        defer {
            rig.close()
            NSApp.setActivationPolicy(previousPolicy)
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        rig.window.makeKeyAndOrderFront(nil)
        try await rig.load(steps: """
            请用鼠标按顺序做：<br>
            1. 点开下拉框，停 2 秒以上，再选另一项。<br>
            2. 再点开下拉框，停 2 秒以上，按 Esc 取消。<br>
            3. 点开日期，在日历里点另一天。
            """)
        rig.watch()
        print("皮肤动作手测：请在窗口里按页面上的三步操作，90 秒内完成。")
        fflush(nil)
        let start = ContinuousClock.now
        defer {
            // What the run saw, for a person to compare with what they did.
            print("页面事件：\(rig.page.map { "\($0.event)@\($0.at - start)" })")
            print("菜单会话：\(rig.sessions.map { "\($0.began - start)→\($0.ended.map { "\($0 - start)" } ?? "未结束")" })")
            print("按下：\(rig.reports.filter { $0.input == .pressed }.map { "\($0.at - start)" })")
        }
        try await HandTestEvents.wait(for: .seconds(90)) {
            rig.page.contains { $0.event.hasPrefix("date") }
                && rig.sessions.contains { session in
                    session.ended.map { end in !rig.page.contains { $0.event.hasPrefix("select") && $0.at > end
                        && $0.at - end < .milliseconds(500) } } ?? false
                }
        }
        try await HandTestEvents.wait(for: .milliseconds(300))
        let presses = rig.reports.filter { $0.input == .pressed }.map(\.at)
        // Every change the page saw follows a press the app saw, within a second.
        for change in rig.page {
            let before = presses.last { $0 < change.at }
            XCTAssertNotNil(before, change.event)
            if let before { XCTAssertLessThan(change.at - before, .seconds(1), change.event) }
        }
        // A session that changed the select ended with a press; one that was cancelled added none.
        var chose = false, cancelled = false
        for session in rig.sessions {
            guard let end = session.ended else { continue }
            let changed = rig.page.contains { $0.event.hasPrefix("select") && $0.at > end && $0.at - end < .milliseconds(500) }
            let pressed = presses.contains { $0 > session.began && $0 < end + .milliseconds(500) }
            XCTAssertEqual(pressed, changed, "menu session ending \(end)")
            if changed { chose = chose || end - session.began > .seconds(1) } else { cancelled = true }
        }
        XCTAssertTrue(chose, "a choice made after the menu stayed open over a second")
        XCTAssertTrue(cancelled, "a cancelled menu")
    }
}
