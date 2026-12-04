import Foundation
import Testing
@testable import VibeUsage

/// #196: what the 自定义皮肤 tab's buttons, drop and menus do, on temporary
/// folders (the Trash is a folder, Finder only records): import and why it
/// failed, the same-id question, copies, deleting the selected skin, a new
/// skin from the template, the installed copy in Finder, a broken skin's
/// reason. The page itself is drawn by `SettingsRenderTests`.
@MainActor
@Suite(.serialized)
struct SkinManagementTests {
    private func installed(_ f: SkinManageFixture, _ path: String = "pages/index.html") async -> URL {
        await f.panel.library.folder(for: "sample").appending(path: path)
    }

    @Test func aFolderOrZipIsImportedThroughTheOneCheckAndAFailureSaysWhy() async throws {
        let f = SkinManageFixture()
        defer { f.clean() }
        await f.panel.refreshList()
        let builtIns = Set(f.panel.skins.map(\.id))
        let folder = try f.source()
        await f.panel.importSkin(at: folder)
        #expect(f.panel.manageError == nil)
        #expect(Set(f.panel.skins.map(\.id)) == builtIns.union(["sample"]))

        // The same skin as a ZIP: nothing new, nothing to ask.
        let archive = f.root.appending(path: "Skin.zip")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        zip.arguments = ["-c", "-k", folder.path, archive.path]
        try zip.run()
        zip.waitUntilExit()
        await f.panel.importSkin(at: archive)
        #expect(f.panel.manageError == nil && f.panel.pendingConflict == nil)
        #expect(f.panel.skins.count == builtIns.count + 1)

        // The library's own reasons, word for word.
        try FileManager.default.removeItem(at: folder.appending(path: "manifest.json"))
        await f.panel.importSkin(at: folder)
        #expect(f.panel.manageError == "导入失败：缺少 manifest.json")
        await f.panel.importSkin(at: try f.source("Wide", manifest: ["id": "wide", "width": 900]))
        #expect(f.panel.manageError == "导入失败：manifest.json 格式无效")
        await f.panel.importSkin(at: try f.source("Future", manifest: ["id": "future", "interfaceVersion": 2]))
        #expect(f.panel.manageError == "导入失败：需要更新的 App（接口版本 2）")
        #expect(f.panel.skins.count == builtIns.count + 1)
        // The next success clears the line.
        await f.panel.importSkin(at: try f.source("Other", manifest: ["id": "other"]))
        #expect(f.panel.manageError == nil)
    }

    @Test func aSameIDImportAsksAndCancelLeavesTheInstalledSkinAsItWas() async throws {
        let f = SkinManageFixture()
        defer { f.clean() }
        await f.panel.importSkin(at: try f.source())
        let entry = await installed(f)
        try Data("local edit".utf8).write(to: entry)
        let skins = f.panel.skins.map(\.id)

        let newer = try f.source("Newer", manifest: ["version": "2"], entry: "<html>Two</html>")
        await f.panel.importSkin(at: newer)
        let conflict = try #require(f.panel.pendingConflict)
        #expect(conflict.installedName == "测试皮肤")
        await f.panel.resolveConflict(conflict, as: .cancel)
        #expect(f.panel.pendingConflict == nil)
        #expect(f.panel.skins.map(\.id) == skins)
        #expect(try String(contentsOf: entry, encoding: .utf8) == "local edit")
        #expect(!FileManager.default.fileExists(atPath: f.trash.path))

        // 「另存为新皮肤」: a new id and a name apart; the original untouched.
        await f.panel.importSkin(at: newer)
        await f.panel.resolveConflict(try #require(f.panel.pendingConflict), as: .saveAsNew)
        let copy = try #require(f.panel.skins.first { !skins.contains($0.id) })
        #expect(copy.name == "测试皮肤 副本" && copy.version == "2")
        #expect(try String(contentsOf: entry, encoding: .utf8) == "local edit")

        // 「替换」: the new files in place, the replaced ones (local edit included) in the Trash.
        await f.panel.importSkin(at: newer)
        await f.panel.resolveConflict(try #require(f.panel.pendingConflict), as: .replace)
        #expect(f.panel.manageError == nil)
        #expect(f.panel.skins.first { $0.id == "sample" }?.version == "2")
        #expect(try String(contentsOf: entry, encoding: .utf8) == "<html>Two</html>")
        let trashed = f.trash.appending(path: "测试皮肤/Package/pages/index.html")
        #expect(try String(contentsOf: trashed, encoding: .utf8) == "local edit")
    }

    @Test func replacingTheSelectedSkinBuildsItsPageAgainFromTheNewFiles() async throws {
        let f = SkinManageFixture()
        defer { f.clean() }
        await f.panel.importSkin(at: try f.source())
        try Data("local edit".utf8).write(to: await installed(f))
        let first = try await f.showReady("sample")
        #expect(first.shown?.manifest.version == "1")

        await f.panel.importSkin(at: try f.source("Newer", manifest: ["version": "2"]))
        await f.panel.resolveConflict(try #require(f.panel.pendingConflict), as: .replace)
        try await waitForDashboard { f.host.surfaces.count == 2 && f.host.surfaces[1].shown != nil }
        #expect(f.host.surfaces[1].shown?.manifest.version == "2")
        #expect(first.onPageEvent == nil, "the old page is let go")
        #expect(f.state.selectedSkinID == "sample")
    }

    @Test func anEditBeforeTheFileWatchFiresCannotReviveOldBytes() async throws {
        let f = SkinManageFixture()
        defer { f.clean() }
        await f.panel.importSkin(at: try f.source())
        let entry = await installed(f)
        let old = try await f.showReady("sample")
        f.panel.select(nil)
        let changed = Data("<html>Changed</html>".utf8)
        try changed.write(to: entry)
        f.panel.select("sample")
        try await waitForDashboard { f.host.surfaces.last?.shown?.files["pages/index.html"] == changed }
        #expect(f.host.surfaces.last !== old && old.onAction == nil)
        // The digest check, not the later file-watch reload, keeps the old page from rejoining.
        #expect(old.delivered.count == 1)
    }

    @Test func aBuiltInSkinIsOnlyCopiedAndFinderShowsTheInstalledCopy() async throws {
        let f = SkinManageFixture()
        defer { f.clean() }
        let source = try f.source()
        await f.panel.importSkin(at: source)
        let builtIn = SkinPanelFixture.narrow
        #expect(f.panel.menuItems(for: builtIn) == [.preview, .duplicate])
        #expect(f.panel.menuItems(for: "sample") == [.preview, .showInFinder, .duplicate, .delete])
        #expect(f.panel.menuItems(for: "sample").map(\.title) == ["预览", "在 Finder 中显示", "复制为新皮肤", "删除"])

        await f.panel.showInFinder(builtIn)
        #expect(f.finder.shown.isEmpty)
        await f.panel.showInFinder("sample")
        let shown = try #require(f.finder.shown.first)
        let folder = await f.panel.library.folder(for: "sample")
        #expect(shown == folder)
        #expect(shown.path.hasPrefix(f.libraryRoot.path) && !shown.path.hasPrefix(source.path))
        #expect(FileManager.default.fileExists(atPath: shown.appending(path: "manifest.json").path))

        // A copy of the built-in skin: a new id and name, its own (empty) store.
        try f.storage.set("unit", json: #""cny""#, skin: builtIn, scope: f.state.accountFingerprint)
        let before = Set(f.panel.skins.map(\.id))
        await f.panel.duplicateSkin(builtIn)
        let copy = try #require(f.panel.skins.first { !before.contains($0.id) })
        let original = try #require(f.panel.skins.first { $0.id == builtIn })
        #expect(copy.name == original.name + " 副本")
        #expect(f.panel.menuItems(for: copy.id) == [.preview, .showInFinder, .duplicate, .delete])
        #expect(f.storage.get("unit", skin: copy.id, scope: f.state.accountFingerprint) == nil)
        #expect(f.storage.get("unit", skin: builtIn, scope: f.state.accountFingerprint) == #""cny""#)
    }

    @Test func deletingTheSelectedSkinReturnsToTheBasePanelAtOnceAndTakesItsStore() async throws {
        let f = SkinManageFixture()
        defer { f.clean() }
        await f.panel.importSkin(at: try f.source())
        let surface = try await f.showReady("sample")
        #expect(surface.call("storage.set", ["key": "n", "value": "1"]) == .ok)

        await f.panel.deleteSkin("sample")
        #expect(f.panel.phase == .base && f.panel.surface == nil && f.panel.size == nil)
        #expect(surface.onPageEvent == nil)
        #expect(f.state.selectedSkinID == nil && f.panel.appearanceTab == .native)
        #expect(f.defaults.string(forKey: AppState.selectedSkinKey) == nil, "the default panel after a relaunch too")
        #expect(!f.panel.skins.contains { $0.id == "sample" })
        #expect(f.panel.manageError == nil)
        // The files are in the Trash; the store is gone.
        #expect(FileManager.default.fileExists(atPath: f.trash.appending(path: "测试皮肤/Package/manifest.json").path))
        #expect(f.storage.get("n", skin: "sample", scope: f.state.accountFingerprint) == nil)
        #expect((try? FileManager.default.contentsOfDirectory(atPath: f.storage.root.path))?.isEmpty ?? true)

        #expect(f.state.lastSkinID == nil)
        f.panel.selectAppearanceTab(.skins)
        #expect(f.state.selectedSkinID == BuiltInSkins.minimalID)

        // A skin that is not selected leaves the choice alone.
        await f.panel.importSkin(at: try f.source("Other", manifest: ["id": "other", "name": "另一个"]))
        f.panel.select(SkinPanelFixture.wide)
        await f.panel.deleteSkin("other")
        #expect(f.state.selectedSkinID == SkinPanelFixture.wide)
        #expect(!f.panel.skins.contains { $0.id == "other" })
    }

    @Test func aNewSkinCopiesTheTemplateUnderARandomIDAndShowsItInFinder() async throws {
        let f = SkinManageFixture()
        defer { f.clean() }
        await f.panel.refreshList()
        let before = Set(f.panel.skins.map(\.id))
        await f.panel.createSkin()
        await f.panel.createSkin()
        let created = f.panel.skins.filter { !before.contains($0.id) }
        #expect(created.count == 2 && Set(created.map(\.id)).count == 2)
        #expect(created.allSatisfy { $0.name == "新皮肤" && $0.id != "vibe-usage.template" && UUID(uuidString: $0.id) != nil })
        #expect(f.panel.manageError == nil)
        var folders: [URL] = []
        for skin in created { folders.append(await f.panel.library.folder(for: skin.id)) }
        #expect(Set(f.finder.shown) == Set(folders))
        // The template is never listed, and loads with this app's interface.
        let template = try #require(BuiltInSkins.template())
        let package = try SkinPackage.read(template, interface: .current, folderOnly: true)
        #expect(package.manifest.requires == ["storage"])
        #expect(!BuiltInSkins.folders(includingFixtures: true).values.contains(template))
    }

    @Test func aBrokenSkinIsListedWithWhyItDoesNotLoad() async throws {
        let f = SkinManageFixture()
        defer { f.clean() }
        await f.panel.importSkin(at: try f.source())
        #expect(f.panel.loadErrors.isEmpty)
        try FileManager.default.removeItem(at: await installed(f))
        await f.panel.refreshList()
        #expect(f.panel.skins.contains { $0.id == "sample" })
        #expect(f.panel.loadErrors == ["sample": "缺少入口页面 pages/index.html"])
        #expect(f.panel.problems["sample"] == nil, "what happened when it ran stays apart")
        // It can still go.
        await f.panel.deleteSkin("sample")
        #expect(!f.panel.skins.contains { $0.id == "sample" } && f.panel.loadErrors.isEmpty)
    }

    @Test(arguments: [false, true])
    func aRenamedPackageAndItsSiblingsSurviveDeletionOrReplacement(replace: Bool) async throws {
        let f = SkinManageFixture()
        defer { f.clean() }
        await f.panel.importSkin(at: try f.source())
        let page = try await f.showReady("sample")
        #expect(page.call("storage.set", ["key": "n", "value": "1"]) == .ok)
        let folder = await f.panel.library.folder(for: "sample")
        let slot = folder.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.moveItem(at: folder, to: slot.appending(path: "我的作品"))
        let original = Data("unpublished edits".utf8)
        try original.write(to: slot.appending(path: "我的作品/pages/index.html"))
        try original.write(to: slot.appending(path: "notes"))
        let receipt = try Data(contentsOf: slot.appending(path: "receipt.json"))
        let newer = try f.source("Newer", manifest: ["version": "2"])
        func perform() async throws {
            if replace {
                await f.panel.importSkin(at: newer)
                await f.panel.resolveConflict(try #require(f.panel.pendingConflict), as: .replace)
            } else {
                await f.panel.deleteSkin("sample")
            }
        }
        func expectOriginal(at url: URL) throws {
            #expect(try Data(contentsOf: url.appending(path: "我的作品/pages/index.html")) == original)
            #expect(try Data(contentsOf: url.appending(path: "notes")) == original)
            #expect(try Data(contentsOf: url.appending(path: "receipt.json")) == receipt)
        }

        // A file at the fixture Trash's path prevents it from accepting a directory.
        try Data().write(to: f.trash)
        try await perform()
        #expect(f.panel.manageError != nil)
        try expectOriginal(at: slot)
        #expect(f.state.selectedSkinID == "sample" && f.defaults.string(forKey: AppState.selectedSkinKey) == "sample")
        #expect(page.call("storage.get", ["key": "n"]) == .value("1"))

        try fm.removeItem(at: f.trash)
        try await perform()
        #expect(f.panel.manageError == nil)
        try expectOriginal(at: f.trash.appending(path: "测试皮肤"))
        if replace {
            #expect(try await f.panel.library.load("sample").manifest.version == "2")
            #expect(f.state.selectedSkinID == "sample")
        } else {
            #expect(!fm.fileExists(atPath: slot.path))
            #expect(f.state.selectedSkinID == nil && f.defaults.string(forKey: AppState.selectedSkinKey) == nil)
        }
    }

    @Test func aMultipleDropProcessesOnlyTheFirstItemAndKeepsItsFailureReason() async throws {
        let f = SkinManageFixture()
        defer { f.clean() }
        let first = try f.source()
        let second = try f.source("Second", manifest: ["id": "second"])
        await f.panel.importDroppedSkins([first, second])
        #expect(f.panel.showsFirstDropNotice && f.panel.manageError == nil)
        #expect(f.panel.skins.contains { $0.id == "sample" })
        #expect(!f.panel.skins.contains { $0.id == "second" })
        try FileManager.default.removeItem(at: first.appending(path: "manifest.json"))
        await f.panel.importDroppedSkins([first, second])
        #expect(f.panel.showsFirstDropNotice && f.panel.manageError == "导入失败：缺少 manifest.json")
        #expect(!f.panel.skins.contains { $0.id == "second" })
        await f.panel.showInFinder("sample")
        #expect(f.panel.manageError == nil && !f.panel.showsFirstDropNotice)
        await f.panel.importDroppedSkins([first])
        #expect(f.panel.manageError != nil && !f.panel.showsFirstDropNotice)
        f.panel.select("sample")
        #expect(f.panel.manageError == nil)
    }

    /// A Trash that refuses (a volume without one): nothing is lost.
    @Test func aFailedMoveToTheTrashKeepsTheFiles() async throws {
        let f = SkinManageFixture()
        defer { f.clean() }
        let library = SkinLibrary(root: f.libraryRoot, interface: .current, trash: { _ in throw CocoaError(.fileWriteNoPermission) })
        _ = try await library.importSkin(at: try f.source())
        let entry = await library.folder(for: "sample").appending(path: "pages/index.html")
        try Data("local edit".utf8).write(to: entry)
        await #expect(throws: CocoaError.self) { try await library.delete("sample") }
        #expect(try String(contentsOf: entry, encoding: .utf8) == "local edit")

        guard case .needsDecision(let package) = try await library.importSkin(at: try f.source("Newer", manifest: ["version": "2"])) else {
            Issue.record("Expected a conflict after a local edit")
            return
        }
        await #expect(throws: CocoaError.self) { try await library.resolve(package, as: .replace) }
        #expect(try String(contentsOf: entry, encoding: .utf8) == "local edit")
        #expect(try await library.load("sample").manifest.version == "1")
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.libraryRoot.path).count == 1)
    }
}
