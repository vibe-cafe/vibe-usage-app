import AppKit
import WebKit
import XCTest
@testable import VibeUsage

@MainActor
final class SkinEndToEndTests: XCTestCase {
    func testImportedSkinClickAndCallbackAfterPanelClose() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VIBE_USAGE_TEST_SKIN_END_TO_END"] == "1",
                          "Set VIBE_USAGE_TEST_SKIN_END_TO_END=1 in a GUI login.")
        let f = SkinManageFixture()
        defer { f.clean() }
        let source = try f.source(entry: """
            <!doctype html><button id="settings" disabled style="position:fixed;inset:0;width:100%;height:100%">设置</button>
            <script>
            const button = document.getElementById('settings');
            const afterClose = new Promise(resolve => { window.finishClick = resolve; });
            vibeUsage.onUpdate(data => {
              if (data.account.linked && button.disabled) {
                button.disabled = false;
                document.title = 'ready';
              }
            });
            button.onclick = async event => {
              const settings = () => vibeUsage.action('openSettings', {page: 'about'});
              const first = await settings(), duplicate = await settings();
              document.title = [event.isTrusted, first.ok, duplicate.reason].join('/');
              await afterClose;
              const late = await vibeUsage.action('openWeb', {id: 'dashboard'});
              document.title = 'late/' + late.reason;
            };
            </script>
            """)
        var destinations: [SettingsDestination] = []
        var urls: [URL] = []
        let panel = SkinPanel(appState: f.state, library: f.panel.library,
                              host: try SkinWebKitFixture.makeHost(in: f.root.appending(path: "Rules")),
                              openURL: { urls.append($0) }, openSettings: { destinations.append($0) })
        await panel.importSkin(at: source)
        let skin = try XCTUnwrap(panel.skins.first { $0.id == "sample" })
        panel.select(skin.id)
        let menu = MenuBarController(appState: f.state, updaterViewModel: UpdaterViewModel(defaults: f.defaults),
                                     skins: SkinFeature(panel: panel))
        menu.presentPanel(for: .reopen)
        defer { menu.dismissPanelForAppDeactivation() }
        try await MenuInputRig.wait { panel.phase == .ready && panel.surface?.view.window?.isVisible == true }
        let web = try XCTUnwrap(panel.surface?.view as? WKWebView)
        try await SkinWebKitFixture.waitForTitle("ready", in: web)
        let window = try XCTUnwrap(web.window as? PopoverPanel)
        let center = NSPoint(x: web.bounds.midX, y: web.bounds.midY)
        XCTAssertTrue(destinations.isEmpty && urls.isEmpty)
        sendMouseClick(at: web.convert(center, to: nil), in: window)
        try await SkinWebKitFixture.waitForTitle("true/true/needsUserActivation", in: web)
        XCTAssertEqual(destinations, [.page(.about)])

        menu.dismissPanelForAppDeactivation()
        try await MenuInputRig.wait { !window.isVisible }
        _ = try await web.evaluateJavaScript("window.finishClick(); true")
        try await SkinWebKitFixture.waitForTitle("late/unavailable", in: web)
        XCTAssertEqual(destinations, [.page(.about)])
        XCTAssertTrue(urls.isEmpty)
    }
}
