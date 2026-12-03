import AppKit
import Testing
@testable import VibeUsage

@MainActor
struct SkinPreviewTests {
    @Test(arguments: [true, false])
    func onlyExistingManualFiguresReachPreview(cached: Bool) async throws {
        let f = SkinPanelFixture(providers: [.codex, .claudeCode])
        defer { f.clean() }
        f.reads.activeSeconds = { $0.sources == ["codex"] ? 10 : 50 }
        if cached {
            await f.state.fetchUsageData()
            try await waitForDashboard { f.state.activity?.summary?.activeSeconds == 50 }
        }
        f.state.modernPanel.selectedSubscription = .codex
        if !cached { await f.state.fetchUsageData() }
        try await waitForDashboard { f.state.activity?.summary?.activeSeconds == 10 }
        let (usage, activity) = (f.reads.usage, f.reads.activity)
        await f.panel.refreshList()
        #expect(f.host.surfaces.isEmpty && f.panel.previews.isEmpty)
        let skin = try #require(f.panel.skins.first)
        let preview = try #require(f.panel.preview(skin))
        defer { preview.close() }
        #expect(f.panel.preview(skin) === preview)
        try await waitForDashboard { preview.surface != nil }
        let page = try #require(preview.surface as? StubSkinSurface)
        page.onPageEvent?(.ready)
        let data = try page.lastData()
        let report = try #require(data["activity"] as? [String: Any])
        #expect(report["activeSeconds"] as? Int == (cached ? 50 : nil))
        #expect(report["available"] as? Bool == cached)
        #expect(f.state.activity?.summary?.activeSeconds == 10)
        let period = f.state.timeRange
        for action in SkinAction.Name.allCases where action.reachesOutside || action == .useDefaultPanel {
            #expect(page.call(action.rawValue) == .rejected(.unavailable))
            #expect(preview.issues.last?.detail == action.rawValue)
        }
        f.state.syncStatus = .syncing
        try await waitForDashboard { page.delivered.count == 2 }
        #expect((try page.lastData()["sync"] as? [String: Any])?["state"] as? String == "syncing")
        #expect(f.state.selectedSkinID == nil && f.panel.surface == nil && f.state.timeRange == period)
        #expect(f.reads.usage == usage && f.reads.activity == activity)
        preview.close()
        #expect(page.onPageEvent == nil && page.onAction == nil && f.panel.previews.isEmpty)
    }

    @Test func classicProjectFiguresAndReadFailuresKeepTheirOwnScope() async throws {
        let f = SkinPanelFixture(style: .classic)
        defer { f.clean() }
        f.state.filters = FilterState(projects: ["p"])
        await f.state.fetchUsageData()
        try await waitForDashboard { f.state.activity != nil }
        f.reads.usageFails = true
        await f.state.fetchUsageData()
        try await waitForDashboard { !f.state.isLoadingActivity }
        await f.panel.refreshList()
        let skin = try #require(f.panel.skins.first)
        let preview = try #require(f.panel.preview(skin))
        defer { preview.close() }
        try await waitForDashboard { preview.surface != nil }
        let page = try #require(preview.surface as? StubSkinSurface)
        page.onPageEvent?(.ready)
        let data = try page.lastData()
        let usage = try #require(data["usage"] as? [String: Any])
        #expect(usage["figures"] as? String == "fresh" && usage["error"] as? String == "readFailed")
        #expect((data["activity"] as? [String: Any])?["available"] as? Bool == false)
        #expect(!f.state.usesModernUsageRules && f.state.activity != nil)
        #expect(f.reads.usage == 2 && f.reads.activity == 2)
    }

    @Test func savingRoutesToMatchingViewsAndRebindsAfterRenames() async throws {
        let f = SkinManageFixture()
        defer { f.clean() }
        await f.panel.importSkin(at: try f.source())
        await f.panel.importSkin(at: try f.source("B", manifest: ["id": "b"]))
        let a = try await f.showReady("sample")
        let skin = try #require(f.panel.skins.first { $0.id == "b" })
        let preview = try #require(f.panel.preview(skin))
        defer { preview.close() }
        try await waitForDashboard { preview.surface != nil }
        let folder = await f.panel.library.folder(for: skin.id)
        let entry = folder.appending(path: skin.entry)
        func write(_ text: String, to file: URL, atomic: Bool = false) throws {
            try Data(text.utf8).write(to: file, options: atomic ? .atomic : [])
        }
        var previousCount = f.host.surfaces.count
        func waitPages(_ count: Int) async throws {
            try await waitForDashboard { f.host.surfaces.count >= count && f.host.surfaces.last?.shown != nil }
            try await Task.sleep(for: .milliseconds(330))
            #expect(f.host.surfaces.count == count)
            for page in f.host.surfaces.dropFirst(previousCount) { page.onPageEvent?(.ready) }
            previousCount = count
        }
        try write("first", to: entry, atomic: true)
        try write("last", to: entry)
        try await waitPages(3)
        #expect(f.panel.surface === a)
        #expect((preview.surface as? StubSkinSurface)?.shown?.files[skin.entry] == Data("last".utf8))
        let nested = folder.appending(path: "new/folder")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let js = nested.appending(path: "main.js")
        try write("one", to: js)
        try await waitPages(4)
        try write("two", to: js)
        try await waitPages(5)
        #expect((preview.surface as? StubSkinSurface)?.shown?.files["new/folder/main.js"] == Data("two".utf8))
        f.panel.select(skin.id)
        try await waitPages(6)
        try write("both", to: entry)
        try await waitPages(8)
        for page in [preview.surface, f.panel.surface] {
            #expect((page as? StubSkinSurface)?.shown?.files[skin.entry] == Data("both".utf8))
        }
        let previewPage = try #require(preview.surface as? StubSkinSurface)
        let panelPage = try #require(f.panel.surface as? StubSkinSurface)
        #expect(previewPage.call("resizeHeight", ["height": 312]) == .ok)
        #expect(preview.height == 312 && f.panel.size?.height == 420)
        #expect(previewPage.call("storage.set", ["key": "unit", "value": "42"]) == .ok)
        #expect(panelPage.call("storage.get", ["key": "unit"]) == .value("42"))
        try await Task.sleep(for: .milliseconds(400))
        #expect(preview.surface === previewPage && f.panel.surface === panelPage)
        f.panel.panelDidClose()
        let manifestURL = folder.appending(path: "manifest.json")
        let good = try Data(contentsOf: manifestURL)
        try write("{", to: manifestURL)
        try await waitForDashboard { preview.issues.last?.kind == .load }
        #expect(f.panel.surface == nil && f.state.selectedSkinID == skin.id)
        try good.write(to: manifestURL, options: .atomic)
        try await waitPages(9)
        #expect(preview.issues.isEmpty && f.panel.surface == nil)
        // Replace the entire slot and keep editing inside the new inode.
        await f.panel.importSkin(at: try f.source("Upgrade", manifest: ["id": "b", "version": "2"], entry: "v2"))
        await f.panel.resolveConflict(try #require(f.panel.pendingConflict), as: .replace)
        try await waitPages(10)
        try write("final", to: entry)
        try await waitPages(11)
        f.panel.panelWillOpen()
        try await waitPages(12)
        #expect((f.panel.surface as? StubSkinSurface)?.shown?.files[skin.entry] == Data("final".utf8))
    }

    @Test func fullPackageReloadsAfterAnInPlaceWriteToItsLastFile() async throws {
        let f = SkinManageFixture()
        defer { f.clean() }
        let source = try f.source()
        let assets = source.appending(path: "assets")
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        for number in 3...200 { // The manifest and entry account for two files.
            try Data("before".utf8).write(to: assets.appending(path: "\(number).js"))
        }
        await f.panel.importSkin(at: source)
        let skin = try #require(f.panel.skins.first { $0.id == "sample" })
        let preview = try #require(f.panel.preview(skin))
        defer { preview.close() }
        try await waitForDashboard { preview.surface != nil }
        let page = try #require(preview.surface as? StubSkinSurface)
        let folder = await f.panel.library.folder(for: skin.id)
        page.onPageEvent?(.ready)
        // The filesystem's last entry can differ from the last name in lexical or creation order.
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "assets").path)
        let name = "assets/" + (try #require(names.last))
        #expect(page.shown?.files.count == 200 && page.shown?.files[name] == Data("before".utf8))
        try Data("after".utf8).write(to: folder.appending(path: name))
        try await waitForDashboard {
            (preview.surface as? StubSkinSurface)?.shown?.files[name] == Data("after".utf8)
        }
    }

    @Test func watchIgnoresEditorFilesAndExternalTargetsAndStopsOnRequest() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let slot = root.appending(path: "Library/slot")
        let package = slot.appending(path: "Package")
        let other = root.appending(path: "Library/slot-other/Package")
        for directory in [package, other] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let link = package.appending(path: "linked")
        try fm.createSymbolicLink(at: link, withDestinationURL: other)
        var changes = 0
        let watch = SkinFileWatch(slot: slot) { changes += 1 }
        defer { watch.stop() }
        let entry = package.appending(path: "index.html")
        try Data("first".utf8).write(to: entry)
        try await waitForDashboard { changes == 1 }

        for path in [".DS_Store", ".index.swp", ".editor/a.js", "node_modules/lib/a.js", "__MACOSX/a.js"] {
            let file = package.appending(path: path)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("ignored".utf8).write(to: file)
        }
        try fm.removeItem(at: package.appending(path: ".index.swp"))
        try Data("external".utf8).write(to: link.appending(path: "main.js"))
        try await Task.sleep(for: .milliseconds(650))
        #expect(changes == 1)

        try Data("pending".utf8).write(to: entry)
        watch.stop()
        try Data("stopped".utf8).write(to: entry)
        try await Task.sleep(for: .milliseconds(650))
        #expect(changes == 1)
    }

    @Test func previewTimeoutIsLocalAndRevocationIsShared() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let panelPage = try await f.showReady(SkinPanelFixture.narrow)
        let skin = try #require(f.panel.skins.first)
        let preview = try #require(f.panel.preview(skin))
        defer { preview.close() }
        try await waitForDashboard { preview.surface != nil }
        let start = ContinuousClock.now
        try await waitForDashboard { preview.issues.first?.kind == .timeout }
        #expect(start.duration(to: .now) > .seconds(2.8))
        #expect(preview.surface == nil && f.panel.surface === panelPage && f.panel.phase == .ready)
        panelPage.onPageEvent?(.issue(.init(kind: .script, detail: "fixture")))
        #expect(f.panel.lastScriptError == "脚本错误")
        #expect(f.panel.phase == .ready && !f.panel.showsFailureNotice)
        preview.reload()
        try await waitForDashboard { preview.surface != nil }
        f.host.failure = .rules
        try await waitForDashboard { preview.surface == nil && f.panel.surface == nil }
        #expect(f.panel.unsupported && f.panel.preview(skin) == nil)
    }

    @Test func oldPagesCannotReadAfterAccountOrServerChanges() async throws {
        let f = SkinManageFixture()
        defer { f.clean() }
        await f.panel.refreshList()
        let skin = try #require(f.panel.skins.first)
        let preview = try #require(f.panel.preview(skin))
        defer { preview.close() }
        for config in [VibeUsageConfig(apiKey: "two", apiUrl: "https://example.test"),
                       VibeUsageConfig(apiKey: "two", apiUrl: "https://other.test")] {
            try await waitForDashboard { preview.surface != nil }
            let old = try #require(preview.surface as? StubSkinSurface)
            #expect(old.call("storage.get", ["key": "x"]) == .value(nil))
            #expect(old.call("storage.set", ["key": "x", "value": "1"]) == .ok)
            f.state.applyConfig(config)
            #expect(old.call("storage.get", ["key": "x"]) == .rejected(.unavailable))
            old.onPageEvent?(.ready)
            #expect(old.delivered.isEmpty)
            try await waitForDashboard { preview.surface != nil && preview.surface !== old }
            #expect(old.onAction == nil)
        }
    }

    @Test func copyTextContainsOnlyKindsAndValidatedSourceLocations() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        await f.panel.refreshList()
        let skin = try #require(f.panel.skins.first)
        let preview = try #require(f.panel.preview(skin))
        defer { preview.close() }
        try await waitForDashboard { preview.surface != nil }
        let resources = SkinResources()
        let entry = try resources.install(entry: "pages/index.html", files: [
            "pages/index.html": .init(mimeType: "text/html", data: Data("one\ntwo".utf8))
        ])
        let external = "https://example.invalid/SecretProject?cost=987654"
        for source in [entry.absoluteString, external, entry.absoluteString + "?project=SecretProject"] {
            let loc = resources.location(source: source, line: 2)
            preview.surface?.onPageEvent?(.issue(.init(kind: .script, detail: "MessageSentinel 987654",
                                                       path: loc.path, line: loc.line)))
        }
        #expect(resources.location(source: entry.absoluteString, line: 987654).line == nil)
        preview.surface?.onPageEvent?(.issue(.init(kind: .policy, detail: "img-src " + external)))
        let copied = preview.textForCopy
        #expect(copied == "脚本错误　pages/index.html · 第 2 行\n脚本错误\nCSP 拦截")
        for secret in ["SecretProject", "987654", "MessageSentinel", "https:", "img-src"] {
            #expect(!copied.contains(secret))
        }
    }
}
