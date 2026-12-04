import Foundation
import JavaScriptCore
import Testing
@testable import VibeUsage

/// #196: each skin's small store. The store itself on temporary folders,
/// the page's calls through the panel's receipt channel with a stand-in
/// view, the account and server it follows, and the bridge's half in
/// JavaScriptCore. The real WebKit round trip is the opt-in
/// `SkinWebKitTests.testSmallStoreRoundTripsThroughTheRealBridge`.
@MainActor
@Suite(.serialized)
struct SkinStorageTests {
    // MARK: The store

    @Test func keysAndValuesFill64KBExactlyAndOneByteMoreFailsKeepingTheOldValue() throws {
        let folder = TemporaryFolder()
        let storage = SkinStorage(root: folder.url)
        let key = "额度\"/\\"
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        func object(_ value: String) throws -> Data {
            try encoder.encode([key: value, "other": "换行\n"])
        }
        func json(_ value: String) throws -> String {
            String(decoding: try encoder.encode(value), as: UTF8.self)
        }
        let full = String(repeating: "a", count: 65_536 - (try object("").count))
        let over = full + "b"
        #expect(try object(full).count == 65_536)
        #expect(try object(over).count == 65_537)

        try storage.set("other", json: try json("换行\n"), skin: "s", scope: "A")
        try storage.set(key, json: try json(full), skin: "s", scope: "A")
        #expect(throws: SkinStorage.Failure.full) {
            try storage.set(key, json: try json(over), skin: "s", scope: "A")
        }
        #expect(try storage.get(key, skin: "s", scope: "A") == json(full))
        #expect(try storage.get("other", skin: "s", scope: "A") == json("换行\n"))

        // Removing a key frees its bytes.
        try storage.set(key, json: nil, skin: "s", scope: "A")
        #expect(storage.get(key, skin: "s", scope: "A") == nil)
        try storage.set("x", json: "1", skin: "s", scope: "A")
        #expect(storage.get("x", skin: "s", scope: "A") == "1")
    }

    @Test func eachSkinHasOneFileOfItsOwnThatARelaunchUnderTheSameAccountKeeps() throws {
        let folder = TemporaryFolder()
        let storage = SkinStorage(root: folder.url)
        try storage.set("unit", json: #""cny""#, skin: "first", scope: "A")
        try storage.set("unit", json: #""usd""#, skin: "second", scope: "A")
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.url.path)
        #expect(files.count == 2)
        // A skin id never becomes a file name.
        #expect(files.allSatisfy { $0.hasSuffix(".json") && !$0.contains("first") && !$0.contains("second") })

        let relaunched = SkinStorage(root: folder.url)
        #expect(relaunched.get("unit", skin: "first", scope: "A") == #""cny""#)
        #expect(relaunched.get("unit", skin: "second", scope: "A") == #""usd""#)

        relaunched.remove(skin: "first")
        #expect(relaunched.get("unit", skin: "first", scope: "A") == nil)
        #expect(relaunched.get("unit", skin: "second", scope: "A") == #""usd""#)
        // The last key removed takes the file along.
        try relaunched.set("unit", json: nil, skin: "second", scope: "A")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.path).isEmpty)
    }

    @Test func anotherAccountOrServerClearsTheStoreAtItsNextRead() throws {
        let folder = TemporaryFolder()
        let storage = SkinStorage(root: folder.url)
        try storage.set("total", json: "42", skin: "s", scope: "A")
        #expect(storage.get("total", skin: "s", scope: "B") == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.path).isEmpty)
        // Gone for good, also for the first account.
        #expect(storage.get("total", skin: "s", scope: "A") == nil)

        try storage.set("total", json: "42", skin: "s", scope: "A")
        try storage.set("unit", json: #""usd""#, skin: "s", scope: "B")
        #expect(storage.get("total", skin: "s", scope: "B") == nil)
        #expect(storage.get("unit", skin: "s", scope: "B") == #""usd""#)

        storage.removeAll()
        #expect(!FileManager.default.fileExists(atPath: folder.url.path))
        #expect(storage.get("unit", skin: "s", scope: "B") == nil)
    }

    // MARK: Through the panel

    @Test func thePageReadsAndWritesThroughTheReceiptChannelAtAnyTime() async throws {
        let f = SkinManageFixture()
        defer { f.clean() }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        #expect(surface.call("storage.get", ["key": "unit"]) == .value(nil))
        let object = #"{"currency":"cny","n":[1.5,true,null]}"#
        #expect(surface.call("storage.set", ["key": "unit", "value": object]) == .ok)
        #expect(surface.call("storage.get", ["key": "unit"]) == .value(object))
        // JSON `null` removes the key.
        #expect(surface.call("storage.set", ["key": "unit", "value": "null"]) == .ok)
        #expect(surface.call("storage.get", ["key": "unit"]) == .value(nil))

        // Not JSON, or not what the bridge sends: refused, nothing written.
        let invalid: [[String: Any]] = [["key": "unit", "value": "{oops"], ["key": "unit", "value": 7],
                                        ["key": "unit"], ["key": 7, "value": "1"], ["value": "1"]]
        for args in invalid { #expect(surface.call("storage.set", args) == .rejected(.invalidArgs), "\(args)") }
        #expect(surface.call("storage.get", nil) == .rejected(.invalidArgs))
        #expect(surface.call("storage.get", ["key": "unit"]) == .value(nil))

        // Over the limit: the receipt says so and the old value stays.
        let full = "\"" + String(repeating: "a", count: SkinStorage.limit - #"{"k":""}"#.utf8.count) + "\""
        #expect(surface.call("storage.set", ["key": "k", "value": full]) == .ok)
        #expect(surface.call("storage.set", ["key": "j", "value": "1"]) == .rejected(.storageFull))
        #expect(surface.call("storage.get", ["key": "k"]) == .value(full))

        // It reaches nothing outside the panel: no press needed, and the page may call it while closed.
        f.panel.panelDidClose()
        #expect(surface.call("storage.get", ["key": "k"]) == .value(full))
        #expect(SkinInterface.current.capabilities.contains("storage"))
        #expect(SkinInterface.current.capabilities.isDisjoint(with: ["storage.get", "storage.set"]))
        #expect(!SkinAction.Name.storageGet.reachesOutside && !SkinAction.Name.storageSet.reachesOutside)
    }

    @Test func theStoreFollowsTheAccountAndServerNotTheLaunchCounter() async throws {
        let f = SkinManageFixture()
        defer { f.clean() }
        let first = try await f.showReady(SkinPanelFixture.narrow)
        #expect(first.call("storage.set", ["key": "n", "value": "1"]) == .ok)

        // A relaunch: the first config read moves `usageAccount`; same account and server, same store.
        let relaunched = SkinManageFixture(sharing: f, initialConfig: nil)
        defer { relaunched.clean() }
        let before = relaunched.state.usageAccount
        relaunched.state.reloadConfig()
        #expect(relaunched.state.usageAccount != before)
        let again = try await relaunched.showReady(SkinPanelFixture.narrow)
        #expect(again.call("storage.get", ["key": "n"]) == .value("1"))

        // While the app runs: another account gets a new page, which reads nothing of the old one.
        f.state.applyConfig(VibeUsageConfig(apiKey: "two", apiUrl: "https://example.test"))
        // Still on the same turn, before the panel has replaced the old page.
        #expect(first.call("storage.get", ["key": "n"]) == .rejected(.unavailable))
        #expect(first.call("storage.set", ["key": "late", "value": "3"]) == .rejected(.unavailable))
        // Nor may it act outside the panel for the new account.
        #expect(first.call("openWeb", ["id": "dashboard"]) == .rejected(.unavailable))
        try await waitForDashboard { f.host.surfaces.count == 2 && f.host.surfaces[1].shown != nil }
        f.host.surfaces[1].onPageEvent?(.ready)
        #expect(f.host.surfaces[1].call("storage.get", ["key": "n"]) == .value(nil))
        #expect(f.host.surfaces[1].call("storage.get", ["key": "late"]) == .value(nil))
        #expect(again.call("storage.set", ["key": "n", "value": "1"]) == .ok)

        // Changed while the app was closed: another server clears it at the next read.
        let otherServer = SkinManageFixture(sharing: f, initialConfig: VibeUsageConfig(apiKey: "one", apiUrl: "https://other.test"))
        defer { otherServer.clean() }
        let moved = try await otherServer.showReady(SkinPanelFixture.narrow)
        #expect(moved.call("storage.get", ["key": "n"]) == .value(nil))
        #expect(again.call("storage.get", ["key": "n"]) == .value(nil))
    }

    @Test func resetConfigClearsEveryStoreEvenWhenTheSameAccountLinksAgain() async throws {
        let f = SkinManageFixture()
        defer { f.clean() }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        #expect(surface.call("storage.set", ["key": "n", "value": "1"]) == .ok)
        try f.storage.set("m", json: "2", skin: SkinPanelFixture.wide, scope: f.state.accountFingerprint)

        let configFile = f.root.appending(path: "config.json")
        SettingsModel(appState: f.state).resetConfig(configPath: configFile, skinStorage: f.storage)
        #expect(!FileManager.default.fileExists(atPath: f.storage.root.path))
        #expect(surface.call("storage.set", ["key": "n", "value": "1"]) == .rejected(.unavailable))

        f.state.applyConfig(SkinManageFixture.account)
        #expect(f.storage.get("n", skin: SkinPanelFixture.narrow, scope: f.state.accountFingerprint) == nil)
        #expect(f.storage.get("m", skin: SkinPanelFixture.wide, scope: f.state.accountFingerprint) == nil)
    }

    @Test func resettingWithSkinsDisabledRemovesStoresFromAnEarlierLaunch() throws {
        let domain = TestPreferences.makeDomain("SkinReset")
        defer { TestPreferences.remove(domain) }
        let folder = TemporaryFolder()
        let storage = SkinStorage(root: folder.url.appending(path: "Storage"))
        let state = AppState(initialConfig: SkinManageFixture.account, loadConfig: { nil },
                             quotaDefaults: try #require(UserDefaults(suiteName: domain)))
        let scope = state.accountFingerprint
        try storage.set("n", json: "1", skin: "s", scope: scope)

        // With the switch closed the app has Settings but no SkinPanel.
        SettingsModel(appState: state).resetConfig(configPath: folder.url.appending(path: "config.json"), skinStorage: storage)
        state.applyConfig(SkinManageFixture.account)
        #expect(state.accountFingerprint == scope)
        #expect(storage.get("n", skin: "s", scope: scope) == nil)
    }

    @Test func relinkingWithAnUnreadableConfigPreservesTheStores() async throws {
        var readableConfig: VibeUsageConfig?
        let f = SkinManageFixture(loadConfig: { readableConfig })
        defer { f.clean() }
        let page = try await f.showReady(SkinPanelFixture.narrow)
        #expect(page.call("storage.set", ["key": "n", "value": "1"]) == .ok)
        f.state.saveConfig = { _ in }
        f.state.configure(apiKey: "fixture", server: UsageServer("https://example.test"))
        #expect(!f.state.isConfigured)
        // A template reads its preference as soon as the new page loads.
        try await waitForDashboard { f.host.surfaces.count == 2 && f.host.surfaces[1].shown != nil }
        let pending = f.host.surfaces[1]
        #expect(pending.call("storage.get", ["key": "n"]) == .rejected(.unavailable))
        #expect(pending.call("storage.set", ["key": "n", "value": "0"]) == .rejected(.unavailable))
        readableConfig = SkinManageFixture.account
        f.state.reloadConfig()
        try await waitForDashboard { f.host.surfaces.count == 3 && f.host.surfaces[2].shown != nil }
        #expect(f.host.surfaces[2].call("storage.get", ["key": "n"]) == .value("1"))
    }

    // MARK: The bridge

    /// The page half in JavaScriptCore: `set` sends `JSON.stringify(value)`
    /// and refuses what JSON cannot hold without asking the app; `get`
    /// parses the stored text back; both resolve to frozen receipts.
    @Test func theBridgeSendsJSONTextAndParsesTheStoredValueBack() throws {
        let context = try #require(JSContext())
        context.evaluateScript("""
            var window = globalThis, setTimeout = () => 0, posted = [], replies = [];
            window.webkit = { messageHandlers: { \(SkinBridge.channel): {
              postMessage(message) { posted.push(message); return Promise.resolve(replies.shift()); }
            } } };
            """)
        context.evaluateScript(SkinBridge.script().source)
        context.evaluateScript("""
            var results = {};
            const keep = (label, promise) => promise.then(r => { results[label] = [JSON.stringify(r), Object.isFrozen(r)]; });
            replies.push({ok: true}, {ok: true, value: '{"a":[1,true,null],"b":"x"}'}, {ok: true},
                         {ok: false, reason: 'storageFull'}, {ok: false, reason: 'unavailable'}, {ok: true});
            keep('set', vibeUsage.storage.set('k', {a: [1, true, null], b: 'x'}));
            keep('get', vibeUsage.storage.get('k'));
            keep('missing', vibeUsage.storage.get('none'));
            keep('full', vibeUsage.storage.set('k', 'big'));
            keep('refused', vibeUsage.storage.get('k'));
            keep('action', vibeUsage.action('resizeHeight', {height: 300}));
            keep('undefined', vibeUsage.storage.set('k', undefined));
            keep('function', vibeUsage.storage.set('k', () => 1));
            const cycle = {}; cycle.self = cycle;
            keep('cycle', vibeUsage.storage.set('k', cycle));
            keep('bigint', vibeUsage.storage.set('k', 1n));
            """)
        for _ in 0..<10 where context.evaluateScript("Object.keys(results).length").toInt32() < 10 {
            context.evaluateScript("0")
        }
        let results = try #require(context.evaluateScript("JSON.stringify(results)").toString())
        let decoded = try #require(try JSONSerialization.jsonObject(with: Data(results.utf8)) as? [String: [Any]])
        func result(_ label: String) -> String? { decoded[label]?.first as? String }
        #expect(result("set") == #"{"ok":true}"#)
        #expect(result("get") == #"{"ok":true,"value":{"a":[1,true,null],"b":"x"}}"#)
        #expect(result("missing") == #"{"ok":true,"value":null}"#)
        #expect(result("full") == #"{"ok":false,"reason":"storageFull"}"#)
        #expect(result("refused") == #"{"ok":false,"reason":"unavailable"}"#)
        #expect(result("action") == #"{"ok":true}"#)
        for label in ["undefined", "function", "cycle", "bigint"] {
            #expect(result(label) == #"{"ok":false,"reason":"invalidArgs"}"#, "\(label)")
        }
        #expect(decoded.values.allSatisfy { $0.last as? Bool == true }, "every receipt is frozen")

        let posted = try #require(context.evaluateScript("JSON.stringify(posted)").toString())
        let messages = try #require(try JSONSerialization.jsonObject(with: Data(posted.utf8)) as? [[String: Any]])
        let sent = messages.map { message -> String in
            let args = (message["args"] as? [String: Any]) ?? [:]
            let fields = args.keys.sorted().map { "\($0)=\(args[$0]!)" }.joined(separator: " ")
            return "\(message["name"]!) \(fields)"
        }
        // Nothing refused by the bridge reached the app.
        #expect(sent == [
            #"storage.set key=k value={"a":[1,true,null],"b":"x"}"#, "storage.get key=k", "storage.get key=none",
            #"storage.set key=k value="big""#, "storage.get key=k", "resizeHeight height=300",
        ])
    }

    @Test func withoutTheChannelTheStoreIsUnavailable() throws {
        let context = try #require(JSContext())
        context.evaluateScript("var window = globalThis, setTimeout = () => 0;")
        context.evaluateScript(SkinBridge.script().source)
        context.evaluateScript("""
            var out = [];
            vibeUsage.storage.get('k').then(r => out.push(r.reason));
            vibeUsage.storage.set('k', 1).then(r => out.push(r.reason));
            """)
        for _ in 0..<10 where context.evaluateScript("out.length").toInt32() < 2 { context.evaluateScript("0") }
        #expect(context.evaluateScript("out.join()").toString() == "unavailable,unavailable")
    }
}

/// A temporary folder, removed with its last reference.
final class TemporaryFolder {
    let url = FileManager.default.temporaryDirectory.appending(path: "Skin-\(UUID().uuidString)")
    deinit { try? FileManager.default.removeItem(at: url) }
}

/// A skin panel for management in 外观 → 自定义皮肤 and the small store:
/// a temporary library whose Trash is a folder, a temporary store, the
/// template, a Finder that only records, and a stand-in host and view.
@MainActor
final class SkinManageFixture {
    /// Records what Finder was asked to show.
    final class Finder {
        var shown: [URL] = []
    }

    static let account = VibeUsageConfig(apiKey: "one", apiUrl: "https://example.test")

    let root: URL
    private let ownsRoot: Bool
    let domain = TestPreferences.makeDomain("SkinManage")
    let host = StubSkinHost()
    let finder = Finder()
    let state: AppState
    let panel: SkinPanel
    let storage: SkinStorage
    var libraryRoot: URL { root.appending(path: "Library") }
    var trash: URL { root.appending(path: "Trash") }
    var defaults: UserDefaults { UserDefaults(suiteName: domain)! }

    convenience init(loadConfig: @escaping () -> VibeUsageConfig? = { SkinManageFixture.account }) {
        self.init(root: FileManager.default.temporaryDirectory.appending(path: "SkinManage-\(UUID().uuidString)"),
                  ownsRoot: true, initialConfig: Self.account, loadConfig: loadConfig)
    }

    /// Another launch of the app on the same files.
    convenience init(sharing other: SkinManageFixture, initialConfig: VibeUsageConfig?) {
        self.init(root: other.root, ownsRoot: false, initialConfig: initialConfig)
    }

    private init(root: URL, ownsRoot: Bool, initialConfig: VibeUsageConfig?,
                 loadConfig: @escaping () -> VibeUsageConfig? = { SkinManageFixture.account }) {
        self.root = root
        self.ownsRoot = ownsRoot
        let defaults = UserDefaults(suiteName: domain)!
        state = AppState(
            initialConfig: initialConfig, loadConfig: loadConfig,
            usageFetcher: { _, _, _ in throw URLError(.notConnectedToInternet) },
            activityFetcher: { _, _, _, _, _ in throw URLError(.notConnectedToInternet) },
            quotaDefaults: defaults,
            interfaceStyle: InterfaceStylePreference(domain: domain, rollout: .externalTest)
        )
        let trash = root.appending(path: "Trash")
        let library = SkinLibrary(
            root: root.appending(path: "Library"), builtIns: BuiltInSkins.folders(includingFixtures: true),
            interface: .current,
            trash: { url in
                try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: url, to: trash.appending(path: url.lastPathComponent))
            }
        )
        storage = SkinStorage(root: root.appending(path: "Storage"))
        let finder = finder
        panel = SkinPanel(appState: state, library: library, host: host, appearance: { .dark },
                          inputSource: StubSkinInput(), openURL: { _ in }, storage: storage,
                          revealInFinder: { finder.shown.append($0) })
    }

    func clean() {
        panel.panelDidClose()
        TestPreferences.remove(domain)
        if ownsRoot { try? FileManager.default.removeItem(at: root) }
    }

    /// Selects `id` and opens the panel until the page reported ready.
    @discardableResult
    func showReady(_ id: String) async throws -> StubSkinSurface {
        await panel.refreshList()
        panel.select(id)
        panel.panelWillOpen()
        let count = host.surfaces.count
        try await waitForDashboard { host.surfaces.count == count + 1 && host.surfaces.last?.shown != nil }
        let surface = try #require(host.surfaces.last)
        surface.onPageEvent?(.ready)
        try #require(panel.phase == .ready)
        return surface
    }

    /// A skin folder to import, under `name` in the fixture's downloads.
    func source(_ name: String = "Download", manifest fields: [String: Any] = [:],
                entry: String = "<html>Hello</html>") throws -> URL {
        let folder = root.appending(path: name)
        try FileManager.default.createDirectory(at: folder.appending(path: "pages"), withIntermediateDirectories: true)
        let base: [String: Any] = [
            "id": "sample", "name": "测试皮肤", "author": "Fixture", "version": "1",
            "width": 360, "height": 420, "entry": "pages/index.html", "interfaceVersion": 1,
        ]
        try JSONSerialization.data(withJSONObject: base.merging(fields) { _, new in new }, options: [.sortedKeys])
            .write(to: folder.appending(path: "manifest.json"))
        try Data(entry.utf8).write(to: folder.appending(path: "pages/index.html"))
        return folder
    }
}
