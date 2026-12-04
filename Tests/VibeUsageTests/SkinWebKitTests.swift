import Network
import SwiftUI
import WebKit
import XCTest
@testable import VibeUsage

/// These tests need a GUI login where WebContent and the loopback listener can run.
@MainActor
enum SkinWebKitFixture {
    static func makeHost(in directory: URL, deadline: Duration = .seconds(10),
                         configure: @escaping (WKWebViewConfiguration) -> Void = { _ in }) throws -> SkinHost {
        _ = NSApplication.shared
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return SkinHost(store: { WKContentRuleListStore(url: directory) }, deadline: deadline) { config in
            configure(config)
            return SkinWebView(frame: NSRect(x: 0, y: 0, width: 360, height: 260), configuration: config)
        }
    }

    /// Only the skin's inline script can publish this receipt; polling the native title has a hard deadline.
    static func waitForTitle(_ title: String, in view: WKWebView) async throws {
        let end = ContinuousClock.now + .seconds(8)
        while view.title != title && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(25)) }
        guard view.title == title else { throw FixtureError.title(view.title) }
    }

    enum FixtureError: Error { case title(String?) }
}

@MainActor
final class SkinWebKitTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VIBE_USAGE_TEST_SKIN_WEBKIT"] == "1",
                          "Set VIBE_USAGE_TEST_SKIN_WEBKIT=1 in a GUI login.")
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
    }

    func testSkinPageMediaQueryTracksAppearanceEvenInADarkWindow() async throws {
        let preference = AppearancePreference(appliesToWindows: true)
        preference.select(.light)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let page = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 100), configuration: configuration)
        preference.followSkinAppearance(on: page)
        let window = NSWindow(contentRect: page.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = page
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        page.loadHTMLString("""
            <meta name="color-scheme" content="light dark"><script>
            const query = matchMedia('(prefers-color-scheme: dark)');
            document.title = 'ready';
            </script>
            """, baseURL: nil)
        do {
            try await SkinWebKitFixture.waitForTitle("ready", in: page)
        } catch {
            XCTFail("The WebContent process did not run the fixture script before the appearance check")
            return
        }
        let initial = try await page.evaluateJavaScript("""
            query.addEventListener('change', () => { document.title = query.matches ? 'dark' : 'light'; });
            query.matches
            """) as? Bool
        XCTAssertEqual(initial, false)
        preference.select(.dark)
        try await SkinWebKitFixture.waitForTitle("dark", in: page)
    }

    func testFirstClickSelectsSkinWhilePanelIsKey() async throws {
        for theme in [SettingsTheme.modern, SettingsTheme.modernLight] {
            try await clickSkinRowAndMenu(theme: theme)
        }
    }

    private func clickSkinRowAndMenu(theme: SettingsTheme) async throws {
        _ = NSApplication.shared
        let f = SkinPanelFixture(linked: false)
        defer { f.clean() }
        await f.panel.refreshList()
        let first = try XCTUnwrap(f.panel.skins.first?.id)
        f.panel.selectAppearanceTab(.skins)
        let other = try XCTUnwrap(f.panel.skins.first { $0.id != first }?.id)
        f.panel.select(other)
        let page = SettingsAppearancePage().environment(f.state).environment(\.skinPanel, f.panel)
            .environment(\.settingsTheme, theme)
        let settings = NSWindow(contentRect: CGRect(x: 40, y: 160, width: 520, height: 460),
                                styleMask: [.titled], backing: .buffered, defer: false)
        let controller = NSHostingController(rootView: page)
        settings.appearance = theme.appearance.appKit
        controller.sizingOptions = []
        settings.contentViewController = controller
        settings.setContentSize(CGSize(width: 520, height: 460))
        let panel = PopoverPanel(contentRect: CGRect(x: 520, y: 160, width: 200, height: 100),
                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        defer {
            panel.orderOut(nil)
            settings.orderOut(nil)
        }
        settings.orderFrontRegardless()
        panel.makeKeyAndOrderFront(nil)
        try await Self.settle(settings.contentView)
        try XCTSkipUnless(panel.isKeyWindow && !settings.isKeyWindow, "Needs a key panel in a GUI login")
        let content = try XCTUnwrap(settings.contentView)
        // Header, section title, shared quota card, card gap, upper inset and tab row.
        let tabTop: CGFloat = 44 + 40 + 49 + 8 + 6
        let skinTop = tabTop + 37
        let menuX = content.bounds.width - 12 - 16 - 11
        let besideMenuX = menuX - 13
        func click(x: CGFloat, down: CGFloat) async throws {
            sendMouseClick(at: CGPoint(x: x, y: content.bounds.height - down), in: settings)
            try await Self.settle(content)
        }

        // The first event still starts with the panel key, at the row's top edge.
        for (x, y) in [(110, skinTop + 2), (110, skinTop + 47), (besideMenuX, skinTop + 25)] {
            f.panel.select(other)
            try await click(x: x, down: y)
            XCTAssertEqual(f.state.selectedSkinID, first, "Skin row at (\(x), \(y))")
        }
        try await click(x: 65, down: tabTop + 19)
        XCTAssertNil(f.state.selectedSkinID)
        try await click(x: 150, down: tabTop + 19)
        XCTAssertEqual(f.state.selectedSkinID, first)

        f.panel.select(other)
        let menuOpened = expectation(description: "The skin's native menu opened")
        let tracking = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main
        ) { notification in
            guard let menu = notification.object as? NSMenu else { return }
            XCTAssertEqual(menu.appearance?.name, theme.appearance.appKit?.name)
            menuOpened.fulfill()
            menu.cancelTrackingWithoutAnimation()
        }
        defer { NotificationCenter.default.removeObserver(tracking) }
        try await click(x: menuX, down: skinTop + 25)
        await fulfillment(of: [menuOpened], timeout: 1)
        XCTAssertEqual(f.state.selectedSkinID, other, "Opening the menu must keep the selection")
    }

    /// #238. Time the visible panel with the shipping skins. The selection can already
    /// be saved while its predecessor is still on screen, so check the mounted view too.
    func testSkinSwitchTimings() async throws {
        try await measureSkinSwitches(pickerOpenAtStart: false)
    }

    func testSkinSwitchTimingsAfterBrowsingPickerOnDefault() async throws {
        try await measureSkinSwitches(pickerOpenAtStart: true)
    }

    private func measureSkinSwitches(pickerOpenAtStart: Bool) async throws {
        let domain = TestPreferences.makeDomain("SkinSwitch")
        defer { TestPreferences.remove(domain) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        let state = AppState(loadConfig: { nil }, quotaDefaults: defaults,
                             interfaceStyle: InterfaceStylePreference(domain: domain, rollout: .externalTest))
        let host = try SkinWebKitFixture.makeHost(in: directory)
        let library = SkinLibrary(root: directory.appending(path: "library"),
                                  builtIns: BuiltInSkins.folders(), interface: .current)
        let panel = SkinPanel(appState: state, library: library, host: host)
        await panel.refreshList()
        let root = PanelRootView(layout: ModernPanelLayout())
            .environment(\.skinPanel, panel).environment(state)
            .environmentObject(UpdaterViewModel(defaults: defaults))
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = []
        let window = NSWindow(contentRect: CGRect(x: 20, y: 80, width: 520, height: 620),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.orderFrontRegardless()
        defer {
            panel.layoutWindow = nil
            panel.panelDidClose()
            window.orderOut(nil)
        }
        var mountedAt: ContinuousClock.Instant?
        var entryLoadedAt: ContinuousClock.Instant?
        var loadingObservation: NSKeyValueObservation?
        panel.layoutWindow = {
            if panel.stagedSize != nil, let view = panel.mountedViews.first as? WKWebView {
                mountedAt = .now
                loadingObservation = view.observe(\.isLoading, options: [.new]) { view, _ in
                    MainActor.assumeIsolated {
                        if !view.isLoading { entryLoadedAt = .now }
                    }
                }
            }
            window.setContentSize(panel.size ?? CGSize(width: 520, height: 620))
            hosting.layoutSubtreeIfNeeded()
        }
        panel.panelWillOpen()
        try await Self.settle(hosting)
        XCTAssertTrue(window.isVisible)
        let picker = NSWindow(contentRect: CGRect(x: 580, y: 80, width: 480, height: 460),
                              styleMask: [.titled], backing: .buffered, defer: false)
        func browseSkins() {
            picker.contentViewController = NSHostingController(rootView:
                SettingsAppearancePage().environment(state).environment(\.skinPanel, panel))
            picker.makeKeyAndOrderFront(nil)
        }
        defer { picker.orderOut(nil) }
        if pickerOpenAtStart {
            browseSkins()
            // Browsing Appearance on the native tab must leave the first choice cold.
            try await Task.sleep(for: .seconds(3))
            XCTAssertNil(panel.spareSurface)
        }

        let a = "vibe-usage.minimal", b = "vibe-usage.all-data"
        var hasShownSkin = false
        func select(_ id: String?, _ label: String, until deadline: ContinuousClock.Instant) async throws -> Bool {
            loadingObservation?.invalidate()
            mountedAt = nil
            entryLoadedAt = nil
            let spare = panel.spareSurface != nil
            let start = ContinuousClock.now
            panel.select(id)
            repeat {
                hosting.layoutSubtreeIfNeeded()
                let displayed = id == nil ? panel.phase == .base && panel.surface == nil
                    : panel.acceptsPageInput && panel.surface?.view.window === window
                        && panel.size?.width == (id == a ? 360 : 520)
                if displayed {
                    func milliseconds(_ instant: ContinuousClock.Instant?) -> String {
                        instant.map { String(format: "%.1f", ($0 - start) / .milliseconds(1)) } ?? "—"
                    }
                    let swap = ContinuousClock.now
                    print("[skin-switch] \(label) spare=\(spare) ms: mount=\(milliseconds(mountedAt)) "
                          + "entryLoaded=\(milliseconds(entryLoadedAt)) swap=\(milliseconds(swap))")
                    if pickerOpenAtStart && hasShownSkin {
                        XCTAssertLessThanOrEqual(swap - start, .milliseconds(300), label)
                    }
                    hasShownSkin = true
                    return true
                }
                if let failure = host.failure {
                    try XCTSkipIf(NSScreen.screens.isEmpty, "No GUI display. WebKit preflight failed: \(failure)")
                    throw failure
                }
                try await Task.sleep(for: .milliseconds(1))
            } while ContinuousClock.now < deadline
            print("[skin-switch] \(label) spare=\(spare) no swap within \(ContinuousClock.now - start)")
            return false
        }
        for (id, label) in [(a as String?, pickerOpenAtStart ? "picker default→A" : "cold default→A"),
                            (b, "spare A→B"), (a, "B→A"),
                            (nil, "A→default"), (a, "default→A again")] {
            if id == b { try await Self.wait { panel.spareSurface != nil } }
            let swapped = try await select(id, label, until: .now + .seconds(15))
            XCTAssertTrue(swapped, label)
            if !swapped { return }
        }
        // Keep Settings in front for the six 200 ms choices. Its actual page owns the spare demand.
        if !pickerOpenAtStart { browseSkins() }
        try await Self.settle(picker.contentView)
        var completed = 0
        let start = ContinuousClock.now
        for (i, id) in [b, a, nil, b, a, b].enumerated() {
            let next = start + .milliseconds(200 * (i + 1))
            let swapped = try await select(id, "rapid \(i + 1) → \(id ?? "default")",
                                           until: i == 5 ? next + .seconds(12) : next)
            if swapped { completed += 1 }
            try await Task.sleep(until: next, clock: .continuous)
        }
        XCTAssertEqual(completed, 6)
    }

    func testIdleAndConcurrentOpensDeliverTwoViewsAndRenderLocalResources() async throws {
        var creations = 0
        let host = try SkinWebKitFixture.makeHost(in: directory) { _ in creations += 1 }
        async let idle: Void = host.preflightWhenIdle()
        async let open = host.prepare()
        async let preview = host.prepare()
        let (_, surface, another) = try await (idle, open, preview)
        XCTAssertFalse(another.webView === surface.webView)
        XCTAssertEqual(creations, 2)
        let target = try SkinLoopbackPort(listening: true)
        let script = """
            <img id="image" src="image.png"><script>
            (async () => {
              const inline = 6, value = eval('7 * 6');
              const data = await (await fetch('value.json')).json();
              const font = await new FontFace('Fixture', 'url(font.ttf)').load();
              document.fonts.add(font);
              await image.decode();
              let network = 'allowed';
              try { await fetch('http://127.0.0.1:\(target.port)/fixture', {mode:'no-cors'}); }
              catch { network = 'denied'; }
              document.title = [inline, value, data.value, font.status, image.naturalWidth, network].join('/');
            })().catch(e => document.title = e.name + ' ' + e.message);
            </script>
            """
        let font = try XCTUnwrap(Bundle.appResources.url(forResource: "JetBrainsMono-Regular", withExtension: "ttf"))
        let image = try XCTUnwrap(Bundle.appResources.url(forResource: "menubar-icon", withExtension: "png"))
        let png = try Data(contentsOf: image)
        let width = try XCTUnwrap(NSBitmapImageRep(data: png)).pixelsWide
        try surface.load(entry: "index.html", files: [
            "index.html": SkinResource(mimeType: "text/html", data: Data(script.utf8)),
            "value.json": SkinResource(mimeType: "application/json", data: Data(#"{"value":17}"#.utf8)),
            "font.ttf": SkinResource(mimeType: "font/ttf", data: try Data(contentsOf: font)),
            "image.png": SkinResource(mimeType: "image/png", data: png)
        ])
        try await SkinWebKitFixture.waitForTitle("6/42/17/loaded/\(width)/denied", in: surface.webView)
        try await Task.sleep(for: .seconds(1))
        try target.requireSilence()
    }

    /// #192: a deselected skin's idle view is dropped, and the next idle
    /// check verifies a fresh one that the next open then claims.
    func testReleasedIdleSurfaceIsReplacedByAFreshCheck() async throws {
        var creations = 0
        let host = try SkinWebKitFixture.makeHost(in: directory) { _ in creations += 1 }
        try await host.preflightWhenIdle()
        XCTAssertEqual(creations, 1)
        host.releaseIdleSurface()
        try await host.preflightWhenIdle()
        XCTAssertEqual(creations, 2)
        _ = try await host.prepare()
        XCTAssertEqual(creations, 2)
    }

    /// #192 end to end: the 360 fixture skin, loaded by the panel through the
    /// real host, reads deep-frozen snapshots; every push is a full new
    /// snapshot that becomes `vibeUsage.data`.
    func testFixtureSkinReadsFrozenSnapshotsAndEachPushReplacesTheLast() async throws {
        let domain = TestPreferences.makeDomain("SkinWebKitPanel")
        defer { TestPreferences.remove(domain) }
        let state = AppState(loadConfig: { nil }, quotaDefaults: UserDefaults(suiteName: domain)!,
                             interfaceStyle: InterfaceStylePreference(domain: domain, rollout: .externalTest))
        let host = try SkinWebKitFixture.makeHost(in: directory)
        let library = SkinLibrary(root: directory.appending(path: "Library"),
                                  builtIns: BuiltInSkins.folders(includingFixtures: true), interface: .current)
        let panel = SkinPanel(appState: state, library: library, host: host, appearance: { .dark })
        await panel.refreshList()
        let id = "vibe-usage.fixture-360"
        panel.select(id)
        let coldOpen = ContinuousClock.now
        panel.panelWillOpen()
        defer { panel.panelDidClose() }
        let end = ContinuousClock.now + .seconds(12)
        while panel.phase != .ready && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(panel.phase, .ready)
        let coldReady = ContinuousClock.now - coldOpen
        let view = try XCTUnwrap(panel.surface?.view as? WKWebView)

        let first = try await Self.receipt(in: view, updates: 1)
        print("[skin-open] 立即打开：ready \(coldReady)，页面收到首份快照 \(ContinuousClock.now - coldOpen)")
        XCTAssertEqual(first["frozen"] as? Bool, true)
        XCTAssertEqual(first["current"] as? Bool, true)
        XCTAssertEqual(first["keys"] as? String, "account,activity,app,meta,quota,sync,usage")
        XCTAssertEqual(first["version"] as? Int, 1)
        XCTAssertEqual(first["capabilities"] as? String, SkinInterface.current.capabilities.sorted().joined(separator: ","))

        state.interfaceStyle.quotaDisplayMode = state.interfaceStyle.quotaDisplayMode == .used ? .remaining : .used
        let second = try await Self.receipt(in: view, updates: 2)
        XCTAssertEqual(second["frozen"] as? Bool, true)
        XCTAssertEqual(second["current"] as? Bool, true)
        XCTAssertEqual(second["replaced"] as? Bool, true)

        panel.panelDidClose()
        panel.select(nil)
        panel.select(id)
        try await Self.wait { panel.phase == .ready }
        let prepared = try XCTUnwrap(panel.surface?.view as? WKWebView)
        XCTAssertTrue(prepared === view)
        let warmOpen = ContinuousClock.now
        panel.panelWillOpen()
        let warmReady = ContinuousClock.now - warmOpen
        XCTAssertEqual(panel.phase, .ready)
        XCTAssertTrue(panel.surface?.view === prepared)
        _ = try await Self.receipt(in: prepared, updates: 3)
        print("[skin-open] 预加载后打开：ready \(warmReady)，页面收到首份快照 \(ContinuousClock.now - warmOpen)")

        try await Self.wait { panel.spareSurface != nil }
        let spare = try XCTUnwrap(panel.spareSurface?.view as? WKWebView)
        let switched = ContinuousClock.now
        panel.select("vibe-usage.fixture-640")
        try await Self.wait(poll: .milliseconds(1)) { panel.phase == .ready && panel.surface?.view === spare }
        let switchReady = ContinuousClock.now - switched
        _ = try await Self.receipt(in: spare, updates: 1)
        print("[skin-open] 面板打开时用备用视图切换：ready \(switchReady)，页面收到首份快照 \(ContinuousClock.now - switched)")
    }

    /// #194 with real calls: a skin's own script gets a frozen receipt for
    /// each action, a cooldown too (#197); nothing opens the browser at
    /// start-up, in an update callback (refused by the bridge although a
    /// press is fresh), from a subframe, after a reload, after the panel
    /// closed or after falling back. The press is the stand-in's;
    /// `SkinInputMonitorTests` covers the real one.
    func testActionsAnswerRealCallsWithReceipts() async throws {
        let domain = TestPreferences.makeDomain("SkinWebKitActions")
        defer { TestPreferences.remove(domain) }
        let state = AppState(
            initialConfig: VibeUsageConfig(apiKey: "fixture", apiUrl: "https://example.test"), loadConfig: { nil },
            usageFetcher: { _, _, _ in throw URLError(.notConnectedToInternet) },
            activityFetcher: { _, _, _, _, _ in throw URLError(.notConnectedToInternet) },
            quotaDefaults: UserDefaults(suiteName: domain)!,
            interfaceStyle: InterfaceStylePreference(domain: domain, rollout: .externalTest))
        var syncs = 0
        state.runSync = {
            syncs += 1
            return (.failure(.timeout), nil)
        }
        let skin = directory.appending(path: "ActionSkin")
        try FileManager.default.createDirectory(at: skin, withIntermediateDirectories: true)
        try Data("""
            {"id":"test.actions","name":"Actions","author":"Test","version":"1","interfaceVersion":1,
             "entry":"index.html","width":360,"height":420}
            """.utf8).write(to: skin.appending(path: "manifest.json"))
        try Data("""
            <title>actions</title><script>
            window.receipts = [];
            const keep = (label, promise) => promise.then(r => receipts.push([label, r.ok, r.reason ?? null, Object.isFrozen(r)]));
            keep('start openWeb', vibeUsage.action('openWeb', {id: 'dashboard'}));
            keep('start resizeHeight', vibeUsage.action('resizeHeight', {height: 300}));
            vibeUsage.onUpdate(() => {
              keep('update openWeb', vibeUsage.action('openWeb', {id: 'dashboard'}));
              keep('update resizeHeight', vibeUsage.action('resizeHeight', {height: 300}));
            });
            </script>
            """.utf8).write(to: skin.appending(path: "index.html"))
        let library = SkinLibrary(root: directory.appending(path: "Library"), builtIns: ["test.actions": skin], interface: .current)
        let input = StubSkinInput()
        var opened: [URL] = []
        let instant = ContinuousClock.now
        let panel = SkinPanel(appState: state, library: library, host: try SkinWebKitFixture.makeHost(in: directory),
                              appearance: { .dark }, inputSource: input, openURL: { opened.append($0) }, now: { instant })
        await panel.refreshList()
        panel.select("test.actions")
        panel.panelWillOpen()
        defer { panel.panelDidClose() }
        try await Self.wait { panel.phase == .ready }
        let view = try XCTUnwrap(panel.surface?.view as? WKWebView)
        func run(_ script: String) async throws -> Any? {
            try await view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
        }
        func receipts() async throws -> [[Any]] { try await run("return receipts;") as? [[Any]] ?? [] }
        func call(_ name: String, _ args: String = "undefined") async throws -> [String: Any] {
            let reply = try await run("const r = await vibeUsage.action('\(name)', \(args)); return {...r, frozen: Object.isFrozen(r)};")
            return try XCTUnwrap(reply as? [String: Any])
        }
        func expect(_ reply: [String: Any], _ reason: String?, line: UInt = #line) {
            XCTAssertEqual(reply["ok"] as? Bool, reason == nil, line: line)
            XCTAssertEqual(reply["reason"] as? String, reason, line: line)
            XCTAssertEqual(reply["frozen"] as? Bool, true, line: line)
        }

        // Start-up and the first update: the size is taken, nothing opens.
        var seen: [[Any]] = []
        try await Self.wait { seen = (try? await receipts()) ?? []; return seen.count >= 4 }
        XCTAssertEqual(seen.map { "\($0[0]) \($0[1]) \($0[2])" },
                       ["start openWeb 0 needsUserActivation", "start resizeHeight 1 <null>",
                        "update openWeb 0 needsUserActivation", "update resizeHeight 1 <null>"])
        XCTAssertTrue(seen.allSatisfy { $0[3] as? Bool == true })
        try await Self.wait { panel.size == CGSize(width: 360, height: 300) }

        // A fresh press: refused inside an update callback, accepted once right after it.
        input.send(.pressed)
        panel.dataDidChange()
        try await Self.wait { ((try? await receipts()) ?? []).count >= 6 }
        let inUpdate = try await receipts().last { $0[0] as? String == "update openWeb" }?[2] as? String
        XCTAssertEqual(inUpdate, "needsUserActivation")
        XCTAssertTrue(opened.isEmpty)
        expect(try await call("openWeb", "{id: 'leaderboard'}"), nil)
        XCTAssertEqual(opened, [URL(string: "https://example.test/rank")!])
        expect(try await call("openWeb", "{id: 'dashboard'}"), "needsUserActivation")
        expect(try await call("renameSkin"), "unknownAction")
        expect(try await call("openWeb", "{id: 'https://example.invalid'}"), "invalidArgs")
        expect(try await call("resizeHeight", "{height: () => 500}"), "invalidArgs")

        // The app checks again what the bridge would: posting past it changes nothing.
        let bypass = try await run("""
            return await webkit.messageHandlers.\(SkinBridge.channel).postMessage({name: 'openWeb', args: {id: 'dashboard'}});
            """) as? [String: Any]
        XCTAssertEqual(bypass?["reason"] as? String, "needsUserActivation")
        // A child frame sees the channel too, but is not the main frame.
        let child = try await run("""
            const frame = document.createElement('iframe');
            document.body.appendChild(frame);
            const channel = frame.contentWindow.webkit.messageHandlers.\(SkinBridge.channel);
            return await channel.postMessage({name: 'resizeHeight', args: {height: 500}});
            """) as? [String: Any]
        XCTAssertEqual(child?["reason"] as? String, "unavailable")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(panel.size, CGSize(width: 360, height: 300))

        // The same press for another action; then a new press within the cooldown.
        expect(try await call("syncUsage"), nil)
        input.send(.pressed)
        expect(try await call("syncUsage"), "cooldown")
        try await Self.wait { syncs == 1 }

        // Changing only the fragment stays in the same document; another path or query does not.
        expect(try await call("resizeHeight", "(history.replaceState(null, '', '#settings'), {height: 310})"), nil)
        try await Self.wait { panel.size == CGSize(width: 360, height: 310) }
        expect(try await call("resizeHeight", "(history.pushState(null, '', '#ranks'), {height: 300})"), nil)
        expect(try await call("resizeHeight", "(history.pushState(null, '', '?tab=1'), {height: 320})"), "unavailable")
        expect(try await call("resizeHeight", "(history.pushState(null, '', 'other.html'), {height: 320})"), "unavailable")
        _ = try await run("history.replaceState(null, '', location.pathname.replace('other.html', 'index.html')); return 0;")
        try await Self.wait { panel.size == CGSize(width: 360, height: 300) }

        // The page reloads itself right after a press: its new document starts with none.
        input.send(.pressed)
        _ = try await run("window.before = true; setTimeout(() => location.reload(), 0); return 0;")
        try await Self.wait { (try? await run("return window.before === undefined && receipts.length >= 2;")) as? Bool == true }
        let restarted = try await receipts().first.map { "\($0[0]) \($0[2])" }
        XCTAssertEqual(restarted, "start openWeb needsUserActivation")

        // After the panel closed, with a press just before.
        input.send(.pressed)
        panel.panelDidClose()
        expect(try await call("openWeb", "{id: 'dashboard'}"), "unavailable")

        // Falling back for this open keeps the choice; the old page can do nothing more.
        panel.panelWillOpen()
        expect(try await call("useDefaultPanel"), nil)
        XCTAssertEqual(panel.phase, .base)
        XCTAssertEqual(state.selectedSkinID, "test.actions")
        input.send(.pressed)
        expect(try await call("openWeb", "{id: 'dashboard'}"), "unavailable")
        XCTAssertEqual(opened.count, 1)
    }

    /// #196 with real calls: `vibeUsage.storage` keeps JSON values per
    /// skin across the skin's views, tells a page when a value does not fit
    /// and refuses what JSON cannot hold; every answer is a frozen receipt.
    /// A skin made with 「新建皮肤」 runs and keeps its choice there.
    func testSmallStoreRoundTripsThroughTheRealBridge() async throws {
        let domain = TestPreferences.makeDomain("SkinWebKitStorage")
        defer { TestPreferences.remove(domain) }
        let state = AppState(
            initialConfig: VibeUsageConfig(apiKey: "fixture", apiUrl: "https://example.test"), loadConfig: { nil },
            usageFetcher: { _, _, _ in throw URLError(.notConnectedToInternet) },
            activityFetcher: { _, _, _, _, _ in throw URLError(.notConnectedToInternet) },
            quotaDefaults: UserDefaults(suiteName: domain)!,
            interfaceStyle: InterfaceStylePreference(domain: domain, rollout: .externalTest))
        let library = SkinLibrary(root: directory.appending(path: "Library"),
                                  builtIns: BuiltInSkins.folders(includingFixtures: true), interface: .current)
        let panel = SkinPanel(appState: state, library: library, host: try SkinWebKitFixture.makeHost(in: directory),
                              appearance: { .dark }, storage: SkinStorage(root: directory.appending(path: "Storage")),
                              revealInFinder: { _ in })
        let skins = BuiltInSkins.fixtures.keys.sorted()
        await panel.refreshList()
        defer { panel.panelDidClose() }
        func show(_ id: String) async throws {
            panel.panelDidClose()
            panel.select(id)
            panel.panelWillOpen()
            try await Self.wait { panel.phase == .ready }
        }
        func call(_ expression: String) async throws -> String {
            let view = try XCTUnwrap(panel.surface?.view as? WKWebView)
            let reply = try await view.callAsyncJavaScript(
                "const r = await \(expression); return JSON.stringify([r, Object.isFrozen(r)]);",
                arguments: [:], in: nil, contentWorld: .page)
            let text = try XCTUnwrap(reply as? String)
            XCTAssertTrue(text.hasSuffix(",true]"), "frozen: \(text)")
            return String(text.dropFirst().dropLast(6))
        }
        func expect(_ expression: String, _ receipt: String, line: UInt = #line) async throws {
            let answer = try await call(expression)
            XCTAssertEqual(answer, receipt, line: line)
        }

        try await show(skins[0])
        try await expect("vibeUsage.storage.get('unit')", #"{"ok":true,"value":null}"#)
        try await expect("vibeUsage.storage.set('unit', {currency: 'cny', n: [1.5, true, null]})", #"{"ok":true}"#)
        try await expect("vibeUsage.storage.get('unit')", #"{"ok":true,"value":{"currency":"cny","n":[1.5,true,null]}}"#)
        // What JSON.stringify makes of it: a date becomes its text; undefined and a cycle are refused.
        try await expect("vibeUsage.storage.set('when', new Date(0))", #"{"ok":true}"#)
        try await expect("vibeUsage.storage.get('when')", #"{"ok":true,"value":"1970-01-01T00:00:00.000Z"}"#)
        try await expect("vibeUsage.storage.set('unit', undefined)", #"{"ok":false,"reason":"invalidArgs"}"#)
        try await expect("(() => { const c = {}; c.c = c; return vibeUsage.storage.set('unit', c); })()", #"{"ok":false,"reason":"invalidArgs"}"#)
        // null removes a key; one byte beyond the full JSON object is refused.
        try await expect("vibeUsage.storage.set('when', null)", #"{"ok":true}"#)
        try await expect("vibeUsage.storage.set('unit', null)", #"{"ok":true}"#)
        let length = SkinStorage.limit - #"{"k":""}"#.utf8.count
        try await expect("vibeUsage.storage.set('k', 'a'.repeat(\(length)))", #"{"ok":true}"#)
        try await expect("vibeUsage.storage.set('k', 'a'.repeat(\(length + 1)))", #"{"ok":false,"reason":"storageFull"}"#)
        let kept = try await call("vibeUsage.storage.get('k').then(r => Object.freeze({ok: r.ok, length: r.value.length}))")
        XCTAssertEqual(kept, #"{"ok":true,"length":\#(length)}"#)

        // Another skin has its own store; the first one's survives its view.
        try await show(skins[1])
        try await expect("vibeUsage.storage.get('k')", #"{"ok":true,"value":null}"#)
        try await show(skins[0])
        let again = try await call("vibeUsage.storage.get('k').then(r => Object.freeze({ok: r.ok, length: r.value.length}))")
        XCTAssertEqual(again, kept)

        // The template: clicking the amount switches to yuan and the store keeps it.
        let before = Set(panel.skins.map(\.id))
        await panel.createSkin()
        let created = try XCTUnwrap(panel.skins.first { !before.contains($0.id) })
        try await show(created.id)
        try await expect("vibeUsage.storage.get('currency')", #"{"ok":true,"value":null}"#)
        try await expect("(document.getElementById('cost').click(), vibeUsage.storage.get('currency'))",
                         #"{"ok":true,"value":"cny"}"#)
        let view = try XCTUnwrap(panel.surface?.view as? WKWebView)
        XCTAssertEqual(view.title, "新皮肤")
    }

    private static func wait(timeout: Duration = .seconds(10), poll: Duration = .milliseconds(25),
                             _ condition: () async -> Bool) async throws {
        let end = ContinuousClock.now + timeout
        while ContinuousClock.now < end {
            if await condition() { return }
            try await Task.sleep(for: poll)
        }
        XCTFail("Timed out")
        throw SkinWebKitFixture.FixtureError.title(nil)
    }

    /// #200: show the copied example and the reference skin in verified preview surfaces.
    /// An optional first AI output (folder or ZIP) can run against the same fictional $12.50.
    func testAuthorGuidePreviewRendersTheSharedExample() async throws {
        let host = try SkinWebKitFixture.makeHost(in: directory)
        let library = SkinLibrary(root: directory.appending(path: "Library"),
                                  builtIns: BuiltInSkins.folders(includingFixtures: false), interface: .current)
        let example = try await CopiedSkinGuide.importExample(into: library, at: directory.appending(path: "Example"))
        let payload = try SkinInterface.current.json(SkinAuthorGuide.example)
        func preview(_ package: SkinPackage) async throws -> SkinSurface {
            let surface = try await host.prepare()
            var ready = false
            surface.onPageEvent = { if $0 == .ready { ready = true } }
            try surface.show(package, preview: true)
            try await Self.wait { ready }
            surface.deliver(payload)
            try await Self.wait {
                (try? await surface.webView.evaluateJavaScript("vibeUsage.data !== null") as? Bool) == true
            }
            return surface
        }

        let sample = try await preview(example)
        let cost = try await sample.webView.evaluateJavaScript("document.querySelector('output').innerText")
        XCTAssertEqual(cost as? String, "$12.50")

        let reference = try await preview(library.load(AllDataSkin.id))
        let shown = try await reference.webView.evaluateJavaScript("""
            JSON.stringify(Array.from(document.querySelectorAll('#rows tr[data-path]'),
              row => [row.cells[0].innerText, JSON.parse(row.cells[1].innerText)]))
            """)
        let rows = try AllDataSkin.rows(XCTUnwrap(shown as? String))
        XCTAssertNil(AllDataSkin.mismatch(rows, payload))

        if let path = ProcessInfo.processInfo.environment["VIBE_USAGE_TEST_SKIN_GUIDE_PACKAGE"] {
            let result = try await library.importSkin(at: URL(fileURLWithPath: path))
            guard case .installed(let manifest) = result else { return XCTFail("Expected a new skin id") }
            let firstOutput = try await preview(library.load(manifest.id))
            let body = try await firstOutput.webView.evaluateJavaScript("document.body.innerText")
            XCTAssertTrue(try XCTUnwrap(body as? String).contains("$12.50"))
        }
    }

    private func openMinimalSkin() async throws -> SkinSurface {
        let host = try SkinWebKitFixture.makeHost(in: directory)
        let library = SkinLibrary(root: directory.appending(path: "Library"),
                                  builtIns: BuiltInSkins.folders(includingFixtures: false), interface: .current)
        let package = try await library.load("vibe-usage.minimal")
        let surface = try await host.prepare()
        var ready = false
        surface.onPageEvent = { if $0 == .ready { ready = true } }
        try surface.show(package)
        try await Self.wait { ready }
        XCTAssertEqual(surface.webView.url?.scheme, "vuskin")
        return surface
    }

    /// Read the visible labels in the same script turn as the real bridge's update.
    private func minimalLabels(_ ids: [String], after data: SkinData, on surface: SkinSurface) async throws -> [String] {
        let payload = try SkinInterface.current.json(data)
        let result = try await surface.webView.callAsyncJavaScript(SkinBridge.deliver + """

            return ids.map(id => document.getElementById(id))
              .filter(element => element.getClientRects().length && element.textContent)
              .map(element => element.textContent);
            """, arguments: ["ids": ids, "payload": String(decoding: payload, as: UTF8.self)], contentWorld: .page)
        return try XCTUnwrap(result as? [String])
    }

    func testMinimalSkinShowsTightestQuotaAcrossSubscriptions() async throws {
        let surface = try await openMinimalSkin()
        var data = SkinAuthorGuide.example
        func meter(_ label: String, used: Double?) -> SkinData.Meter {
            .init(id: label, label: label, utilization: used, resetsAt: nil, windowSeconds: nil,
                  expectedUtilization: nil, breakdown: [])
        }
        var claude = data.quota[0]
        claude.name = "Claude"
        claude.meters = [meter("5h", used: 34), meter("7d", used: 41)]
        claude.modelMeters = [meter("Fable", used: 78)]
        claude.tightestMeterId = "Fable"
        var codex = claude
        codex.provider = "codex"
        codex.name = "Codex"
        codex.meters = [meter("5h", used: 12), meter("7d", used: 21)]
        codex.modelMeters = []
        codex.tightestMeterId = "7d"
        data.quota = [codex, claude]

        let ids = ["quota-name", "quota-window", "quota-number", "quota-unit", "quota-word", "quota-text"]
        func expectQuota(_ expected: [String], also: [String] = [], line: UInt = #line) async throws {
            let shown = try await minimalLabels(ids + also, after: data, on: surface)
            XCTAssertEqual(shown, expected, line: line)
        }
        try await expectQuota(["Claude", "Fable", "78", "%", "已用"])
        data.meta.quotaDisplayMode = .remaining
        try await expectQuota(["Claude", "Fable", "22", "%", "剩余"])

        data.quota[0].meters[1].utilization = 78  // Equal utilization, Codex is first in Settings.
        try await expectQuota(["Codex", "7d", "22", "%", "剩余"])
        data.quota[0].meters[1].utilization = nil
        data.quota[0].meters[1].resetsAt = data.meta.generatedAt.addingTimeInterval(-60)
        data.quota[0].tightestMeterId = "5h"
        try await expectQuota(["Claude", "Fable", "22", "%", "剩余"])

        var expired = data.quota[0]
        expired.meters.removeFirst()
        expired.tightestMeterId = nil
        expired.alert.comment = "已重置"
        data.quota = [expired]
        try await expectQuota(["Codex", "—"])

        data.quota = [codex, claude]
        data.quota[0].meters = []
        data.quota[0].tightestMeterId = nil
        data.quota[0].read.reason = .limitReached
        data.quota[0].alert.tone = .red
        try await expectQuota(["Codex", "已用完"])

        let now = data.meta.generatedAt
        data.meta.quotaDisplayMode = .used
        data.quota = [codex, claude]
        data.quota[0].meters = [
            .init(id: "5h", label: "5h", utilization: 60, resetsAt: now.addingTimeInterval(12_600),
                  windowSeconds: 18_000, expectedUtilization: 30, breakdown: []),
            .init(id: "7d", label: "7d", utilization: 80, resetsAt: now.addingTimeInterval(30_240),
                  windowSeconds: 604_800, expectedUtilization: 95, breakdown: [])
        ]
        data.quota[0].alert = .init(tone: .red, comment: "超额 30%")
        try await expectQuota(["Codex", "5h", "60", "%", "已用", "3 小时 30 分钟后重置", "超额 30%"],
                              also: ["quota-note", "quota-comment"])

        data.quota[0].meters[0].expectedUtilization = 55
        data.quota[0].meters[0].resetsAt = now.addingTimeInterval(8_100)
        data.quota[0].alert = .init(tone: .amber, comment: "进度正常")
        try await expectQuota(["Codex", "7d", "80", "%", "已用", "8 小时 24 分钟后重置"], also: ["quota-note"])

        data.quota[0].alert.comment = nil
        data.quota[0].meters[1].utilization = 99.6
        try await expectQuota(["Codex", "7d", ">99", "%", "已用"])
        data.meta.quotaDisplayMode = .remaining
        try await expectQuota(["Codex", "7d", "<1", "%", "剩余"])

        // A used-up window stays shown even when another runs further ahead.
        data.meta.quotaDisplayMode = .used
        data.quota[0].meters[0].utilization = 100
        data.quota[0].meters[0].expectedUtilization = 90
        data.quota[0].meters[1].utilization = 60
        data.quota[0].meters[1].expectedUtilization = 43
        data.quota[0].tightestMeterId = "5h"
        data.quota[0].alert = .init(tone: .red, comment: "已用完")
        try await expectQuota(["Codex", "5h", "100", "%", "已用", "已用完"], also: ["quota-comment"])

        // A window in its first 15% is not judged; past it, the larger gap is shown.
        data.quota[0].meters[0].utilization = 25
        data.quota[0].meters[0].expectedUtilization = 10
        data.quota[0].meters[1].utilization = 80
        data.quota[0].meters[1].expectedUtilization = 70
        data.quota[0].tightestMeterId = "7d"
        data.quota[0].alert = .init(tone: .amber, comment: "超额 10%")
        try await expectQuota(["Codex", "7d", "80", "%", "已用", "超额 10%"], also: ["quota-comment"])
        data.quota[0].meters[0].utilization = 30
        data.quota[0].meters[0].expectedUtilization = 15
        data.quota[0].alert.comment = "超额 15%"
        try await expectQuota(["Codex", "5h", "30", "%", "已用", "超额 15%"], also: ["quota-comment"])

        data.quota = []
        let empty = try await minimalLabels(["quota", "period", "cost-sign", "cost-whole", "cost-cents"],
                                            after: data, on: surface)
        XCTAssertEqual(empty, ["今天", "$", "12", ".50"])

        data.account.linked = false
        data.usage.figures = .noFigures
        data.usage.figuresPeriod = nil
        data.usage.total = nil
        data.meta.quotaDisplayMode = .used
        claude.tightestMeterId = "5h"
        claude.meters[0].utilization = 64
        claude.modelMeters = []
        data.quota = [claude]
        let unlinked = try await minimalLabels(ids + ["cost-sign", "cost-whole"], after: data, on: surface)
        XCTAssertEqual(unlinked, ["Claude", "5h", "64", "%", "已用", "—"])
    }

    func testMinimalSkinLabelsThePeriodOfTheDisplayedCost() async throws {
        let surface = try await openMinimalSkin()
        let hiddenBeforeSnapshot = try await surface.webView.evaluateJavaScript("""
            vibeUsage.data === null && document.getElementById('cost').getClientRects().length === 0
            """)
        XCTAssertEqual(hiddenBeforeSnapshot as? Bool, true)
        var data = SkinAuthorGuide.example
        func expectCost(_ expected: [String], line: UInt = #line) async throws {
            let shown = try await minimalLabels(["period", "cost-sign", "cost-whole", "cost-cents"],
                                                after: data, on: surface)
            XCTAssertEqual(shown, expected, line: line)
        }
        try await expectCost(["今天", "$", "12", ".50"])
        // In Shanghai the exclusive end is December 1 at midnight.
        data.meta.timezone = "Asia/Shanghai"
        data.usage.period = .init(id: "custom", start: try Date("2024-11-19T16:00:00Z", strategy: .iso8601),
                                  end: try Date("2024-11-30T16:00:00Z", strategy: .iso8601), granularity: .day)
        data.usage.figures = .stale
        data.usage.loading = true
        try await expectCost(["今天", "$", "12", ".50"])
        data.usage.figures = .fresh
        data.usage.loading = false
        data.usage.figuresPeriod = data.usage.period
        try await expectCost(["11/20 – 11/30", "$", "12", ".50"])

        let now = data.meta.generatedAt
        data.usage.period = .init(id: "24h", start: now.addingTimeInterval(-86_400), end: now, granularity: .hour)
        data.usage.figuresPeriod = data.usage.period
        data.usage.total?.costUsd = 0
        try await expectCost(["24 小时", "$", "0"])
    }

    func testMinimalSkinLoadsItsFourBundledFontFaces() async throws {
        let surface = try await openMinimalSkin()
        _ = try await minimalLabels(["quota-name"], after: SkinAuthorGuide.example, on: surface)
        let faces = try await surface.webView.callAsyncJavaScript("""
            const loaded = [];
            for (const id of ['quota-note', 'quota-name', 'cost-whole', 'quota-window']) {
              const style = getComputedStyle(document.getElementById(id));
              const family = style.fontFamily.split(',')[0];
              const matches = await document.fonts.load(style.fontWeight + ' 16px ' + family, 'A0');
              for (const face of matches) {
                loaded.push([face.family.replace(/["']/g, ''), face.weight, face.status].join(' '));
              }
            }
            return loaded;
            """, contentWorld: .page)
        XCTAssertEqual(faces as? [String], ["Schibsted Grotesk 400 loaded", "Schibsted Grotesk 500 loaded",
                                            "JetBrains Mono 300 loaded", "JetBrains Mono 400 loaded"])
    }

    /// #193: the shipped 「全部数据（开发参考）」 skin, loaded by the panel
    /// through the real host, draws one row per field of the snapshot it was
    /// pushed, with its value, in each of the six states.
    func testAllDataSkinShowsEveryFieldOfEachState() async throws {
        let states = try await AllDataStates.make()
        let host = try SkinWebKitFixture.makeHost(in: directory)
        let library = SkinLibrary(root: directory.appending(path: "Library"),
                                  builtIns: BuiltInSkins.folders(includingFixtures: false), interface: .current)
        let read = """
            const rows = [...document.querySelectorAll('tr[data-path]')];
            if (!rows.length) return null;
            return JSON.stringify({
              rows: rows.map(row => [row.dataset.path, JSON.parse(row.cells[1].textContent)]),
              payload: { interfaceVersion: vibeUsage.interfaceVersion, capabilities: vibeUsage.capabilities,
                         data: vibeUsage.data },
            });
            """
        for entry in states.entries {
            let panel = SkinPanel(appState: entry.state, library: library, host: host,
                                  updateVersion: { entry.update }, appearance: { .dark })
            await panel.refreshList()
            panel.select(AllDataSkin.id)
            panel.panelWillOpen()
            let end = ContinuousClock.now + .seconds(12)
            while panel.phase != .ready && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(25)) }
            XCTAssertEqual(panel.phase, .ready, entry.name)
            let view = try XCTUnwrap(panel.surface?.view as? WKWebView)
            var shown: String?
            let drawn = ContinuousClock.now + .seconds(5)
            while shown == nil && ContinuousClock.now < drawn {
                shown = try await view.callAsyncJavaScript(read, contentWorld: .page) as? String
                if shown == nil { try await Task.sleep(for: .milliseconds(25)) }
            }
            let json = try XCTUnwrap(shown, entry.name)
            let page = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            let rows = try AllDataSkin.rows(String(decoding: try JSONSerialization.data(withJSONObject: page["rows"] ?? []),
                                                   as: UTF8.self))
            let payload = try JSONSerialization.data(withJSONObject: page["payload"] ?? [:])
            XCTAssertNil(AllDataSkin.mismatch(rows, payload), entry.name)
            XCTAssertEqual(AllDataSkin.unmet(entry, in: rows), [], entry.name)
            panel.panelDidClose()
            panel.select(nil)
        }
        await states.finish()
    }

    /// #197: the 「全部数据」 skin has one button per action, each showing
    /// the receipt its call got. `quit` and `useDefaultPanel` are pressed by
    /// hand in a real window only.
    func testAllDataSkinHasAButtonForEachActionAndShowsItsReceipt() async throws {
        let domain = TestPreferences.makeDomain("SkinWebKitAllDataActions")
        defer { TestPreferences.remove(domain) }
        let state = AppState(
            initialConfig: VibeUsageConfig(apiKey: "fixture", apiUrl: "https://example.test"), loadConfig: { nil },
            usageFetcher: { _, _, _ in throw URLError(.notConnectedToInternet) },
            activityFetcher: { _, _, _, _, _ in throw URLError(.notConnectedToInternet) },
            quotaDefaults: UserDefaults(suiteName: domain)!,
            interfaceStyle: InterfaceStylePreference(domain: domain, rollout: .externalTest))
        var syncs = 0
        state.runSync = {
            syncs += 1
            return (.failure(.timeout), nil)
        }
        let input = StubSkinInput()
        var opened: [URL] = [], settings: [SettingsDestination] = [], updateChecks = 0, quits = 0
        /// Sparkle's offer, changed by the test after the panel captured it.
        final class Offer { var version: String? }
        let offer = Offer()
        let instant = ContinuousClock.now
        let library = SkinLibrary(root: directory.appending(path: "Library"),
                                  builtIns: BuiltInSkins.folders(includingFixtures: false), interface: .current)
        let panel = SkinPanel(appState: state, library: library, host: try SkinWebKitFixture.makeHost(in: directory),
                              updateVersion: { offer.version }, appearance: { .dark }, inputSource: input,
                              openURL: { opened.append($0) }, openSettings: { settings.append($0) },
                              checkForUpdates: { updateChecks += 1 }, quit: { quits += 1 }, now: { instant },
                              storage: SkinStorage(root: directory.appending(path: "Storage")))
        await panel.refreshList()
        panel.select(AllDataSkin.id)
        panel.panelWillOpen()
        defer { panel.panelDidClose() }
        try await Self.wait { panel.phase == .ready }
        let view = try XCTUnwrap(panel.surface?.view as? WKWebView)
        func run(_ script: String) async throws -> Any? {
            try await view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
        }

        let names = try await run("return [...document.querySelectorAll('.action')].map(row => row.dataset.action);")
        XCTAssertEqual(names as? [String], SkinAction.Name.allCases.map(\.rawValue))
        /// Presses `name`'s button (a script click, with the stand-in's press) and returns what its row shows.
        func press(_ name: String) async throws -> String? {
            input.send(.pressed)
            _ = try await run("const row = document.querySelector('[data-action=\"\(name)\"]');"
                + "row.querySelector('output').textContent = ''; row.querySelector('button').click(); return 0;")
            var shown = ""
            try await Self.wait {
                shown = (try? await run("return document.querySelector('[data-action=\"\(name)\"] output').textContent;")) as? String ?? ""
                return !shown.isEmpty
            }
            return shown
        }
        let receipts: [(String, String)] = [
            ("resizeHeight", "ok"), ("openWeb", "ok"), ("setPeriod", "ok"), ("setFilters", "ok"), ("syncUsage", "ok"),
            // The default selection (Codex, Claude); no quota coordinator runs in this test.
            ("refreshQuotas", "ok"), ("openSettings", "ok"), ("checkForUpdates", "unavailable"),
            ("storage.get", #"{"ok":true,"value":null}"#), ("storage.set", "ok"),
            ("storage.get", #"{"ok":true,"value":"cny"}"#),
        ]
        for (name, receipt) in receipts {
            let shown = try await press(name)
            XCTAssertEqual(shown, receipt, name)
        }
        offer.version = "9.9.9"
        let offered = try await press("checkForUpdates")
        XCTAssertEqual(offered, "ok")
        // Arguments that are not JSON go as they are; the app answers.
        _ = try await run("document.querySelector('[data-action=\"openSettings\"] input').value = 'billing'; return 0;")
        let refused = try await press("openSettings")
        XCTAssertEqual(refused, "invalidArgs")

        try await Self.wait { panel.size == CGSize(width: 520, height: 640) && syncs == 1 }
        XCTAssertEqual(opened, [URL(string: "https://example.test/usage")!])
        XCTAssertEqual(settings, [.page(.sync)])
        XCTAssertEqual(state.timeRange, .sevenDays)
        XCTAssertEqual(updateChecks, 1)
        XCTAssertEqual(quits, 0)
        XCTAssertEqual(panel.phase, .ready)
    }

    func testEntryWithFragmentSetDuringStartupBecomesReady() async throws {
        let shown = try await showSkin(page: """
            <!doctype html><script>
            history.replaceState(null, '', '#settings');
            vibeUsage.onUpdate(() => { document.title = location.hash; });
            </script>
            """)
        defer { shown.close() }
        try await Self.wait { shown.panel.phase == .ready || shown.panel.showsFailureNotice }
        XCTAssertEqual(shown.panel.phase, .ready)
        let view = try XCTUnwrap(shown.panel.surface?.view as? WKWebView)
        try await SkinWebKitFixture.waitForTitle("#settings", in: view)
    }

    func testPreviewReportsPackageLinesAndRepairsTheInstalledCopy() async throws {
        let f = SkinManageFixture()
        defer { f.clean() }
        let source = try f.source(entry: """
            <script>
            throw Error('inline sentinel');
            </script>
            <script src="render.js"></script>
            <script src="data:text/javascript,void(0)"></script>
            <script>vibeUsage.onUpdate(async () => {
              document.title = (await vibeUsage.action('syncUsage')).reason;
            });</script>
            """)
        try Data("\n\nthrow Error('external sentinel');".utf8).write(to: source.appending(path: "pages/render.js"))
        let panel = SkinPanel(appState: f.state, library: f.panel.library,
                              host: try SkinWebKitFixture.makeHost(in: directory), storage: f.storage)
        await panel.importSkin(at: source)
        let manifest = try XCTUnwrap(panel.skins.first { $0.id == "sample" })
        let preview = try XCTUnwrap(panel.preview(manifest))
        defer { preview.close() }
        preview.showWindow()
        // Closing Settings leaves preview as an activation target.
        ActivationCoordinator.shared.windowDidOpen(.settings)
        ActivationCoordinator.shared.windowDidClose(.settings)
        XCTAssertFalse(ActivationCoordinator.shared.canPresentDashboard(for: .reopen))
        try await Self.wait { preview.ready && preview.issues.contains { $0.kind == .action } }
        let page = try XCTUnwrap(preview.surface?.view as? WKWebView)
        try await SkinWebKitFixture.waitForTitle("unavailable", in: page)
        XCTAssertTrue(preview.issues.contains { $0.kind == .script && $0.path == "pages/index.html" && $0.line == 2 })
        XCTAssertTrue(preview.issues.contains { $0.kind == .script && $0.path == "pages/render.js" && $0.line == 3 })
        XCTAssertTrue(preview.issues.contains { $0.kind == .policy && $0.detail.contains("script-src") && $0.detail.contains("data") })
        XCTAssertTrue(preview.issues.contains { $0.kind == .action && $0.detail == "syncUsage" })
        _ = try await page.evaluateJavaScript("location.href='forbidden.html?project=SecretProject&tokens=987654'; void 0")
        try await Self.wait { preview.issues.contains { $0.kind == .navigation && $0.detail.contains("SecretProject") } }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        preview.copyIssues(to: board)
        let copied = try XCTUnwrap(board.string(forType: .string))
        XCTAssertTrue(copied.contains("pages/render.js · 第 3 行"))
        for sentinel in ["sentinel", "SecretProject", "987654", "forbidden.html", "syncUsage", "vuskin:"] {
            XCTAssertFalse(copied.contains(sentinel))
        }
        let installed = await panel.library.folder(for: manifest.id).appending(path: manifest.entry)
        try Data("<title>修好</title>".utf8).write(to: installed, options: .atomic)
        try await Self.wait { preview.ready && (preview.surface?.view as? WKWebView)?.title == "修好" }
        XCTAssertTrue(preview.issues.isEmpty)
        let fixed = try XCTUnwrap(preview.surface?.view as? WKWebView)
        _ = try await fixed.evaluateJavaScript("history.replaceState(null, '', '#section'); location.reload()")
        try await Self.wait { preview.issues.contains { $0.kind == .navigation } }
        XCTAssertTrue(preview.ready && panel.surface == nil)
        try Data("<script>history.pushState(null,'','other.html')</script>".utf8).write(to: installed)
        try await Self.wait { preview.issues.contains { $0.kind == .timeout } }
        XCTAssertNil(preview.surface)
        XCTAssertFalse(panel.unsupported)
    }

    func testEditInstalledPreviewByHand() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VIBE_USAGE_TEST_SKIN_PREVIEW_BY_HAND"] == "1",
                          "Set VIBE_USAGE_TEST_SKIN_PREVIEW_BY_HAND=1 for the Finder and focus check.")
        let f = SkinManageFixture()
        defer { f.clean() }
        let source = try f.source("预览手测", manifest: ["name": "预览手测"], entry: """
            <h2>预览手测</h2><p id="usage"></p>
            <script>
            vibeUsage.onUpdate(data => usage.textContent = data.usage.period.id);
            throw Error("删掉这一行，然后保存");
            </script>
            """)
        let panel = SkinPanel(appState: f.state, library: f.panel.library,
                              host: try SkinWebKitFixture.makeHost(in: directory), storage: f.storage)
        let settings = SettingsWindowController.shared
        settings.skins = SkinFeature(panel: panel)
        defer { settings.skins = SkinFeature(); panel.closePreview("sample") }
        let updater = UpdaterViewModel()
        settings.show(appState: f.state, updaterViewModel: updater, destination: .skins)
        // Activation and key status arrive as AppKit events.
        try await HandTestEvents.wait(for: .seconds(5)) { NSApp.keyWindow != nil }
        let settingsWindow = try XCTUnwrap(NSApp.keyWindow)
        defer { if settingsWindow.isVisible { settingsWindow.close() } }
        NSWorkspace.shared.activateFileViewerSelecting([source])
        print("把 Finder 选中的文件夹拖进「外观 → 自定义皮肤」，点 ⋯ → 预览。再用 ⋯ → 在 Finder 中显示，关闭设置，用编辑器删掉已安装副本 pages/index.html 的 throw 行，保存，再点回预览。")
        fflush(nil)
        try await HandTestEvents.wait(for: .seconds(180)) {
            panel.previews["sample"]?.issues.contains { $0.kind == .script } == true
        }
        let preview = try XCTUnwrap(panel.previews["sample"])
        try await HandTestEvents.wait(for: .seconds(180)) { !settingsWindow.isVisible && !NSApp.isActive }
        try await HandTestEvents.wait(for: .seconds(180)) {
            preview.ready && preview.issues.isEmpty && NSApp.isActive && preview.surface?.view.window?.isKeyWindow == true
        }
        let menu = MenuBarController(appState: f.state, updaterViewModel: updater, skins: settings.skins)
        menu.presentPanel(for: .activation)
        XCTAssertFalse(ActivationCoordinator.shared.canPresentDashboard(for: .reopen))
        XCTAssertTrue(preview.surface?.view.window?.isKeyWindow == true)
        XCTAssertEqual(f.state.selectedSkinID, BuiltInSkins.minimalID)
    }

    /// #195, the real heartbeat: it runs in a world of its own but on the
    /// page's one script thread. A page that answers keeps the panel past two
    /// beats; once its script loops forever, two beats go unanswered and the
    /// panel returns to the base panel with 「页面无响应」, 2–3 s after the
    /// loop began, and the stuck page's view is released.
    func testAPageStuckInALoopStopsAnsweringAndFallsBack() async throws {
        let shown = try await showSkin(page: "<!doctype html><title>answering</title><script>"
            + "addEventListener('load', () => setTimeout(() => { document.title = 'looping'; for (;;) {} }, 2500));"
            + "</script>")
        let panel = shown.panel
        defer { shown.close() }
        var end = ContinuousClock.now + .seconds(12)
        while panel.phase != .ready && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(panel.phase, .ready)
        let ready = ContinuousClock.now
        weak var view = panel.surface?.view
        XCTAssertNotNil(view?.window, "the panel's own view tree shows the page")

        try await Task.sleep(for: .milliseconds(2200))
        XCTAssertEqual(panel.phase, .ready, "a page that answers keeps the panel")
        end = ContinuousClock.now + .seconds(8)
        while panel.phase != .base && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(panel.phase, .base)
        XCTAssertEqual(panel.problems["test.page"], "页面无响应")
        XCTAssertTrue(panel.showsFailureNotice)
        let detected = ContinuousClock.now - (ready + .milliseconds(2500))
        print("[skin-heartbeat] 循环开始后 \(detected) 判定卡死")
        XCTAssertLessThan(detected, .seconds(4))
        try await Self.settle(shown.hosting)
        XCTAssertNil(view, "the stuck page's view is released")
    }

    /// #195: a page that never finishes loading (its inline script loops)
    /// times out while the panel is closed, and its view is released then,
    /// not at the next open.
    func testAPageThatTimesOutWhileThePanelIsHiddenIsReleased() async throws {
        let shown = try await showSkin(page: "<!doctype html><script>for (;;) {}</script>", loadTimeout: .milliseconds(1500))
        let panel = shown.panel
        defer { shown.close() }
        let end = ContinuousClock.now + .seconds(12)
        while panel.surface?.view.window == nil && ContinuousClock.now < end {
            shown.hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        weak var view = panel.surface?.view
        XCTAssertNotNil(view?.window, "the panel's own view tree holds the loading page")
        panel.panelDidClose()
        shown.window.orderOut(nil)
        while panel.phase != .base && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(panel.phase, .base)
        XCTAssertEqual(panel.problems["test.page"], "加载超时")
        try await Self.settle(nil)
        XCTAssertNil(view, "released while the panel stays closed")
    }

    /// A skin with one entry page, chosen and opened in the real panel root
    /// (`PanelRootView`) inside an on-screen window, through the real host.
    private func showSkin(page: String, loadTimeout: Duration = .seconds(3)) async throws -> ShownSkin {
        let domain = TestPreferences.makeDomain("SkinWebKitHealth")
        let state = AppState(loadConfig: { nil }, quotaDefaults: UserDefaults(suiteName: domain)!,
                             interfaceStyle: InterfaceStylePreference(domain: domain, rollout: .externalTest))
        let source = directory.appending(path: "Source", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let manifest = #"{"id":"test.page","name":"测试","author":"Test","version":"1","interfaceVersion":1,"#
            + #""entry":"index.html","width":360,"height":240}"#
        try Data(manifest.utf8).write(to: source.appending(path: "manifest.json"))
        try Data(page.utf8).write(to: source.appending(path: "index.html"))
        let host = try SkinWebKitFixture.makeHost(in: directory)
        let library = SkinLibrary(root: directory.appending(path: "Library"), interface: .current)
        _ = try await library.importSkin(at: source)
        let panel = SkinPanel(appState: state, library: library, host: host, appearance: { .dark },
                              loadTimeout: loadTimeout)
        await panel.refreshList()
        let hosting = NSHostingView(rootView: AnyView(
            PanelRootView(layout: ModernPanelLayout())
                .environment(\.skinPanel, panel)
                .environment(state)
                .environmentObject(UpdaterViewModel())
        ))
        // On screen like the real panel, so the page is not throttled as hidden.
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 520, height: 620),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderFrontRegardless()
        panel.select("test.page")
        panel.panelWillOpen()
        return ShownSkin(panel: panel, window: window, hosting: hosting, domain: domain)
    }

    private struct ShownSkin {
        let panel: SkinPanel
        let window: NSWindow
        let hosting: NSView
        let domain: String

        @MainActor func close() {
            panel.panelDidClose()
            window.orderOut(nil)
            TestPreferences.remove(domain)
        }
    }

    /// A few turns of the run loop (autorelease pools drain), with a layout
    /// pass of the panel's view tree when it is on screen.
    private static func settle(_ hosting: NSView?) async throws {
        for _ in 0..<5 {
            hosting?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
        }
    }

    /// The fixture skin's title: a JSON receipt of the latest update.
    private static func receipt(in view: WKWebView, updates: Int) async throws -> [String: Any] {
        let end = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < end {
            if let title = view.title, let data = title.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               json["updates"] as? Int == updates { return json }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw SkinWebKitFixture.FixtureError.title(view.title)
    }

    private func expectFailure(_ expected: SkinHostError, deadline: Duration = .seconds(10),
                               configure: @escaping (WKWebViewConfiguration) -> Void) async throws {
        var attempts = 0
        let host = try SkinWebKitFixture.makeHost(in: directory, deadline: deadline) { config in
            attempts += 1
            configure(config)
        }
        for _ in 0..<2 {
            do { _ = try await host.prepare(); XCTFail("A damaged view was delivered") }
            catch { XCTAssertEqual(error as? SkinHostError, expected) }
        }
        XCTAssertEqual(attempts, 1)
    }

    func testOmittedContentRuleListDisablesHost() async throws {
        try await expectFailure(.ruleProbe) { $0.userContentController.removeAllContentRuleLists() }
    }

    func testUnmodifiedPeerPreferenceExposesRealConstructorInBothEngineFrames() async throws {
        _ = NSApplication.shared
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(SkinResources(), forURLScheme: "vuskin")
        SkinSurface.installPageMask(in: config.userContentController)
        let view = SkinWebView(frame: NSRect(x: 0, y: 0, width: 360, height: 260), configuration: config)
        view.load(URLRequest(url: SkinResources.probe))
        do { try await SkinWebKitFixture.waitForTitle("Probe", in: view) }
        catch { return XCTFail("Engine positive control could not load the probe page: \(error)") }
        let masked = try await view.callAsyncJavaScript("return window.RTCPeerConnection === undefined;",
                                                        arguments: [:], contentWorld: .page)
        XCTAssertEqual(masked as? Bool, true)
        let script = SkinProbe.engineFrames + """

            return {main: typeof window.RTCPeerConnection === 'function',
                    child: !!child && typeof child.RTCPeerConnection === 'function'};
            """
        let reply = try await view.callAsyncJavaScript(script, contentWorld: SkinProbe.engineWorld)
        let frames = try XCTUnwrap(reply as? [String: Bool])
        XCTAssertEqual(frames["main"], true, "The isolated world cannot see the native constructor in the main frame")
        XCTAssertEqual(frames["child"], true, "The isolated world cannot see it in the real about:blank child")
    }

    func testSeparateSurfacesKeepSameOriginLocalStoragePrivate() async throws {
        let host = try SkinWebKitFixture.makeHost(in: directory)
        let panel = try await host.prepare()
        func loadPage(_ surface: SkinSurface) async throws {
            let html = "<title>Storage fixture</title>"
            try surface.load(entry: "index.html", files: ["index.html": SkinResource(mimeType: "text/html", data: Data(html.utf8))])
            try await SkinWebKitFixture.waitForTitle("Storage fixture", in: surface.webView)
        }
        try await loadPage(panel)
        let setAndRead = "localStorage.setItem('key', value); return localStorage.getItem('key');"
        let read = "return localStorage.getItem('key') ?? 'empty';"
        func value(_ surface: SkinSurface, _ script: String, _ args: [String: Any] = [:]) async throws -> String? {
            try await surface.webView.callAsyncJavaScript(script, arguments: args, contentWorld: .page) as? String
        }
        let panelValue = try await value(panel, setAndRead, ["value": "panel"])
        let preview = try await host.prepare()
        try await loadPage(preview)
        let previewBeforeWrite = try await value(preview, read)
        let previewValue = try await value(preview, setAndRead, ["value": "preview"])
        let panelAfterWrite = try await value(panel, read)
        XCTAssertEqual(panelValue, "panel")
        XCTAssertEqual(previewBeforeWrite, "empty")
        XCTAssertEqual(previewValue, "preview")
        XCTAssertEqual(panelAfterWrite, "panel")
    }

    func testEachNewSurfaceRequiresSuccessfulReadback() async throws {
        var creations = 0
        let host = try SkinWebKitFixture.makeHost(in: directory) { config in
            creations += 1
            if creations == 2 { config.websiteDataStore.proxyConfigurations = [] }
        }
        try await host.preflightWhenIdle()
        _ = try await host.prepare()
        XCTAssertEqual(creations, 1)
        for _ in 0..<2 {
            do { _ = try await host.prepare(); XCTFail("Delivered a surface after a failed readback") }
            catch { XCTAssertEqual(error as? SkinHostError, .proxy) }
        }
        XCTAssertEqual(creations, 2)
    }

    func testPreviewWithoutRulesRevokesRunningPanel() async throws {
        var creations = 0
        let host = try SkinWebKitFixture.makeHost(in: directory) { config in
            creations += 1
            if creations == 2 { config.userContentController.removeAllContentRuleLists() }
        }
        try await host.preflightWhenIdle()
        let panel = try await host.prepare()
        let files = ["index.html": SkinResource(mimeType: "text/html", data: Data("<title>Panel</title>".utf8))]
        try panel.load(entry: "index.html", files: files)
        try await SkinWebKitFixture.waitForTitle("Panel", in: panel.webView)
        XCTAssertNil(host.failure)

        for _ in 0..<2 {
            do { _ = try await host.prepare(); XCTFail("Delivered a preview without verified rules") }
            catch { XCTAssertEqual(error as? SkinHostError, .ruleProbe) }
        }
        XCTAssertEqual(host.failure, .ruleProbe)
        XCTAssertThrowsError(try panel.load(entry: "index.html", files: files)) {
            XCTAssertEqual($0 as? SkinHostError, .ruleProbe)
        }
        XCTAssertEqual(creations, 2)
    }

    func testOtherPackagePageMailAndDataNavigationsAreDenied() async throws {
        final class Observer: NSObject, WKNavigationDelegate {
            let surface: SkinSurface
            var decisions: [URL: WKNavigationActionPolicy] = [:]
            init(_ surface: SkinSurface) { self.surface = surface }
            func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                         decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
                surface.webView(webView, decidePolicyFor: action) { policy in
                    if let url = action.request.url { self.decisions[url] = policy }
                    decisionHandler(.cancel) // A failed assertion must not open a mail client.
                }
            }
        }
        let host = try SkinWebKitFixture.makeHost(in: directory)
        let surface = try await host.prepare()
        let entry = SkinResource(mimeType: "text/html", data: Data("<title>Entry</title>".utf8))
        let other = SkinResource(mimeType: "text/html", data: Data("<title>Other</title>".utf8))
        try surface.load(entry: "index.html", files: ["index.html": entry, "other.html": other])
        let view = surface.webView
        try await SkinWebKitFixture.waitForTitle("Entry", in: view)
        let url = try XCTUnwrap(view.url)
        let otherURL = url.deletingLastPathComponent().appendingPathComponent("other.html")
        _ = try XCTUnwrap(view.load(URLRequest(url: otherURL)))
        let end = ContinuousClock.now + .seconds(3)
        while view.isLoading && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(view.isLoading)
        XCTAssertEqual(view.title, "Entry")
        XCTAssertEqual(view.url, url)

        let observer = Observer(surface)
        view.navigationDelegate = observer
        for target in [URL(string: "mailto:fixture@example.invalid")!, URL(string: "data:text/plain,fixture")!] {
            view.load(URLRequest(url: target))
            let deadline = ContinuousClock.now + .seconds(3)
            while observer.decisions[target] == nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(observer.decisions[target], .cancel, target.absoluteString)
        }
        XCTAssertEqual(view.url, url)
    }

    func testRemovingOnlyTheMaskFailsInPageWorld() async throws {
        let host = try SkinWebKitFixture.makeHost(in: directory) { $0.userContentController.removeAllUserScripts() }
        do { _ = try await host.prepare(); XCTFail("The unmasked probe passed the page check") }
        catch SkinHostError.pageEntry(let entry) { XCTAssertTrue(SkinProbe.pageEntries.contains(entry)) }
    }

    func testMissingPageMaskDisablesHost() async throws {
        try await expectFailure(.pageEntry("WebTransport")) {
            $0.userContentController.removeAllUserScripts()
            $0.userContentController.addUserScript(WKUserScript(source: "window.WebTransport = function() {};",
                injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
    }

    func testPeerVisibleOnlyInIsolatedWorldDisablesHost() async throws {
        try await expectFailure(.engineMain) {
            $0.userContentController.addUserScript(WKUserScript(source: "window.RTCPeerConnection = function() {};",
                injectionTime: .atDocumentStart, forMainFrameOnly: true, in: SkinProbe.engineWorld))
        }
    }

    func testMissingChildDisablesHost() async throws {
        try await expectFailure(.engineChild) {
            // Leave the real iframe detached, so it never gets a browsing context.
            $0.userContentController.addUserScript(WKUserScript(source: "document.body.appendChild = () => {};",
                injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: SkinProbe.engineWorld))
        }
    }

    func testDifferentProxyAtReadbackDisablesHost() async throws {
        try await expectFailure(.proxy) {
            var other = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: 1))
            other.allowFailover = false
            $0.websiteDataStore.proxyConfigurations = [other]
        }
    }

    func testEnabledPeerPreferenceAtReadbackDisablesHost() async throws {
        try await expectFailure(.peerPreference) {
            let prefs = $0.preferences
            let selector = NSSelectorFromString("_setPeerConnectionEnabled:")
            guard prefs.responds(to: selector) else { return XCTFail("Expected the peer setter for this control") }
            typealias Setter = @convention(c) (AnyObject, Selector, ObjCBool) -> Void
            unsafeBitCast(prefs.method(for: selector), to: Setter.self)(prefs, selector, true)
        }
    }

    func testWritingToolsReadbackWhenSupported() async throws {
        var changed = false
        let host = try SkinWebKitFixture.makeHost(in: directory) { config in
            let key = "writingToolsBehavior"
            if #available(macOS 15, *), config.responds(to: NSSelectorFromString(key)),
               config.responds(to: NSSelectorFromString("setWritingToolsBehavior:")) {
                XCTAssertEqual((config.value(forKey: key) as? NSNumber)?.intValue, NSWritingToolsBehavior.none.rawValue)
                config.setValue(NSWritingToolsBehavior.limited.rawValue, forKey: key)
                changed = true
            }
        }
        do {
            _ = try await host.prepare()
            XCTAssertFalse(changed, "Delivered a view with writing tools enabled")
        } catch {
            XCTAssertTrue(changed)
            XCTAssertEqual(error as? SkinHostError, .configuration)
        }
    }

    func testMissingRequestReceiptStaysDisabled() async throws {
        try await expectFailure(.requestReceipt) {
            // Drop only the request field. A never-settled JS promise can instead be collected by WebKit.
            let omitReceipt = "Object.defineProperty(Object.prototype, 'request', {set(value) {}});"
            $0.userContentController.addUserScript(WKUserScript(source: omitReceipt,
                injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
    }

    func testProbeDeadlineBeforeSilenceCompletesStaysDisabled() async throws {
        // The one-second silence check cannot finish before this deadline.
        let host = try SkinWebKitFixture.makeHost(in: directory, deadline: .milliseconds(250))
        for _ in 0..<2 {
            do { _ = try await host.prepare(); XCTFail("Delivered a surface after the deadline") }
            catch { XCTAssertEqual(error as? SkinHostError, .timeout) }
        }
    }

    func testResolvedRequestDespiteSilentListenerDisablesHost() async throws {
        try await expectFailure(.requestReceipt) {
            let script = """
                const originalFetch = window.fetch.bind(window);
                window.fetch = (url, options) => String(url).startsWith('http://127.0.0.1:')
                    ? Promise.resolve(new Response()) : originalFetch(url, options);
                """
            $0.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart,
                                                               forMainFrameOnly: true))
        }
    }

    func testLinkPreviewThatCannotBeDisabledRejectsView() async throws {
        final class PreviewStuckOn: SkinWebView {
            override var allowsLinkPreview: Bool { get { true } set {} }
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let host = SkinHost(store: { WKContentRuleListStore(url: self.directory) }) { PreviewStuckOn(frame: .zero, configuration: $0) }
        do { _ = try await host.prepare(); XCTFail("Delivered a view with link previews") }
        catch { XCTAssertEqual(error as? SkinHostError, .configuration) }
    }

    func testConnectionDespiteRejectionDisablesHost() async throws {
        final class WitnessClient: NSObject, WKScriptMessageHandler {
            func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
                guard let number = message.body as? Int, let port = UInt16(exactly: number), port > 0 else {
                    return XCTFail("Missing fixture port")
                }
                XCTAssertNoThrow(try SkinHostTests.connectToLoopback(port))
            }
        }
        try await expectFailure(.connectionReceived) {
            let script = """
                const originalFetch = window.fetch.bind(window);
                window.fetch = (url, options) => {
                  if (String(url).startsWith('http://127.0.0.1:'))
                    webkit.messageHandlers.witness.postMessage(Number(new URL(url).port));
                  return originalFetch(url, options);
                };
                """
            $0.userContentController.add(WitnessClient(), name: "witness")
            $0.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart,
                                                               forMainFrameOnly: true))
        }
    }
}
