import Foundation
import Testing
@testable import VibeUsage

struct SkinLibraryTests {
    private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        var source: URL { root.appending(path: "Download") }
        var libraryRoot: URL { root.appending(path: "Library") }
        let interface = SkinInterface(version: 1, capabilities: ["refreshQuotas"])
        var library: SkinLibrary { SkinLibrary(root: libraryRoot, interface: interface) }
        let fm = FileManager.default

        init() throws {
            try fm.createDirectory(at: source, withIntermediateDirectories: true)
            try manifest()
            try write("pages/index.html", Data("<html>Hello</html>".utf8))
        }

        deinit { try? fm.removeItem(at: root) }

        func write(_ path: String, _ data: Data) throws {
            let url = source.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }

        func manifest(_ fields: [String: Any] = [:]) throws {
            let base: [String: Any] = [
                "id": "sample", "name": "测试皮肤", "author": "Fixture", "version": "1",
                "width": 360, "height": 420, "entry": "pages/index.html",
                "requires": ["refreshQuotas"], "interfaceVersion": 1, "futureField": "keep",
            ]
            try write("manifest.json", JSONSerialization.data(withJSONObject: base.merging(fields) { _, new in new },
                                                             options: [.sortedKeys]))
        }

        func run(_ executable: String, _ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.currentDirectoryURL = root
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }

        // zipfile can represent distinct entries that a case-insensitive Mac
        // volume cannot. The parser under test never participates in fixture creation.
        func zip(extra: [String] = [], mode: Int = 0o100644, understateSize: Bool = false,
                 stored: Bool = false) throws -> URL {
            let archive = root.appending(path: "test.zip")
            let script = #"""
            import base64, json, os, pathlib, struct, sys, zipfile
            source, archive, extra, mode, understate, stored = sys.argv[1:]
            with zipfile.ZipFile(archive, 'w', zipfile.ZIP_STORED if stored == 'true' else zipfile.ZIP_DEFLATED) as z:
                for p in sorted(pathlib.Path(source).rglob('*')):
                    z.write(p, p.relative_to(source))
                for name in json.loads(base64.b64decode(extra)):
                    item = zipfile.ZipInfo(name)
                    item.create_system = 3
                    item.external_attr = int(mode) << 16
                    z.writestr(item, b'x')
            if understate == 'true':
                with open(archive, 'r+b') as f, zipfile.ZipFile(archive) as z:
                    f.seek(z.start_dir)
                    while True:
                        header = f.read(46)
                        name_len, extra_len, comment_len = struct.unpack_from('<HHH', header, 28)
                        if f.read(name_len) == b'payload.txt':
                            f.seek(-name_len - 22, os.SEEK_CUR)
                            f.write(struct.pack('<I', 1))
                            break
                        f.seek(extra_len + comment_len, os.SEEK_CUR)
            """#
            let names = try JSONEncoder().encode(extra).base64EncodedString()
            try run("/usr/bin/python3", ["-c", script, source.path, archive.path, names, String(mode),
                                         String(understateSize), String(stored)])
            return archive
        }
    }

    @Test func constructionAndEmptyListingLeaveSupportDirectoryAbsent() async throws {
        let f = try Fixture()
        let library = f.library
        #expect(!f.fm.fileExists(atPath: f.libraryRoot.path))
        #expect(try await library.list().isEmpty)
        #expect(!f.fm.fileExists(atPath: f.libraryRoot.path))
    }

    @Test func listingSkipsMissingAndMalformedReceipts() async throws {
        let f = try Fixture()
        let library = f.library
        _ = try await library.importSkin(at: f.source)
        try f.manifest(["id": "other"])
        _ = try await library.importSkin(at: f.source)
        #expect(try await library.list().map(\.manifest.id) == ["other", "sample"])

        let folder = await library.folder(for: "other")
        let receipt = folder.deletingLastPathComponent().appending(path: "receipt.json")
        try f.fm.removeItem(at: receipt)
        #expect(try await library.list().map(\.manifest.id) == ["sample"])
        try Data("invalid JSON".utf8).write(to: receipt)
        #expect(try await library.list().map(\.manifest.id) == ["sample"])
    }

    @Test func finderArchiveProvidesOwnedBytesAfterDownloadIsDeleted() async throws {
        let f = try Fixture()
        let library = f.library
        let font = try Data(contentsOf: #require(Bundle.appResources.url(forResource: "JetBrainsMono-Regular",
                                                                        withExtension: "ttf")))
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+B1S8AAAAASUVORK5CYII=")!
        try f.write("assets/fonts/a.ttf", font)
        try f.write("assets/pixel.png", png)
        try f.write(".DS_Store", Data([2]))
        try f.write("notes.txt", Data([3]))
        try f.write("\u{301}notes.txt", Data([4]))
        let entry = f.source.appending(path: "pages/index.html")
        try f.run("/usr/bin/xattr", ["-w", "com.example.vibe-usage-test", "fixture", entry.path])
        let archive = f.root.appending(path: "Finder.zip")
        try f.run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", f.source.path, archive.path])
        try f.run("/usr/bin/unzip", ["-tqq", archive.path, "__MACOSX/Download/pages/._index.html"])
        guard case .installed = try await library.importSkin(at: archive) else {
            Issue.record("Expected an installation")
            return
        }
        guard case .duplicate = try await library.importSkin(at: f.source) else {
            Issue.record("A folder and its Finder zip must deduplicate")
            return
        }
        try f.fm.removeItem(at: archive)
        try f.fm.removeItem(at: f.source)
        let package = try await library.load("sample")
        #expect(Set(package.files.keys) == ["manifest.json", "pages/index.html", "assets/fonts/a.ttf", "assets/pixel.png",
                                             "notes.txt", "\u{301}notes.txt"])
        #expect(package.files["assets/fonts/a.ttf"] == font)
        #expect(package.files["assets/pixel.png"] == png)
        let installed = await library.folder(for: "sample")
        try f.fm.removeItem(at: installed.appending(path: "pages/index.html"))
        await #expect(throws: SkinImportError.missingEntry("pages/index.html")) { try await library.load("sample") }
        #expect(package.files["pages/index.html"] == Data("<html>Hello</html>".utf8))
    }

    @Test func importUpgradeConflictAndReplacementAcrossLibraryInstances() async throws {
        let f = try Fixture()
        let library = f.library
        _ = try await library.importSkin(at: f.source)
        let originalFolder = await library.folder(for: "sample")
        // Finder's view state alone does not count as a local edit.
        try Data([0]).write(to: originalFolder.appending(path: ".DS_Store"))
        try f.manifest(["version": "2"])
        guard case .upgraded = try await f.library.importSkin(at: f.source) else {
            Issue.record("Expected an upgrade after reopening the library")
            return
        }
        #expect(try await library.load("sample").manifest.version == "2")
        #expect(await library.folder(for: "sample") == originalFolder)
        let entry = originalFolder.appending(path: "pages/index.html")
        try Data("local edit".utf8).write(to: entry)
        try f.manifest(["version": "3"])
        guard case .needsDecision(let candidate) = try await library.importSkin(at: f.source) else {
            Issue.record("Expected a conflict after editing one file")
            return
        }
        #expect(try Data(contentsOf: entry) == Data("local edit".utf8))
        let copy = try await library.resolve(candidate, as: .saveAsNew)
        #expect(copy.id != "sample")
        #expect(try await library.load(copy.id).manifest.id == copy.id)
        #expect(try Data(contentsOf: entry) == Data("local edit".utf8))
        try f.fm.removeItem(at: f.source)
        _ = try await library.resolve(candidate, as: .replace)
        #expect(try await library.load("sample").manifest.version == "3")
        #expect(try Data(contentsOf: entry) == Data("<html>Hello</html>".utf8))
        try await library.delete("sample")
        #expect(try await library.list().map(\.manifest.id) == [copy.id])
    }

    @Test(arguments: ["name", "author"])
    func changedIdentityNeedsDecision(field: String) async throws {
        let f = try Fixture()
        let library = f.library
        _ = try await library.importSkin(at: f.source)
        try f.manifest([field: "Someone else"])
        guard case .needsDecision = try await library.importSkin(at: f.source) else {
            Issue.record("Changed identity must not silently upgrade")
            return
        }
        #expect(try await library.load("sample").manifest.author == "Fixture")
        #expect(try await library.load("sample").manifest.name == "测试皮肤")
    }

    @Test(arguments: [".git/HEAD", "README"])
    func ignoredLocalEntriesNeedDecision(path: String) async throws {
        let f = try Fixture()
        let library = f.library
        _ = try await library.importSkin(at: f.source)
        let local = await library.folder(for: "sample").appending(path: path)
        try f.fm.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("local".utf8).write(to: local)
        try f.manifest(["version": "2"])
        guard case .needsDecision = try await library.importSkin(at: f.source) else {
            Issue.record("An upgrade must not silently delete files outside the digest")
            return
        }
        #expect(try Data(contentsOf: local) == Data("local".utf8))
        #expect(try await library.load("sample").manifest.version == "1")
    }

    @Test func builtInProtectionCopiesAndTemplates() async throws {
        let f = try Fixture()
        let library = SkinLibrary(root: f.libraryRoot, builtIns: ["sample": f.source], interface: f.interface)
        await #expect(throws: SkinImportError.reservedID) { try await library.importSkin(at: f.source) }
        await #expect(throws: SkinImportError.reservedID) { try await library.delete("sample") }
        let copy = try await library.duplicate("sample")
        let new = try await library.create(fromTemplate: f.source)
        #expect(Set([copy.id, new.id, "sample"]).count == 3)
        for id in [copy.id, new.id, "sample"] {
            let package = try await library.load(id)
            let manifest = try #require(package.files["manifest.json"])
            let fields = try #require(JSONSerialization.jsonObject(with: manifest) as? [String: Any])
            #expect(fields["id"] as? String == id)
            #expect(fields["futureField"] as? String == "keep")
            if id != "sample" {
                #expect(String(decoding: manifest, as: UTF8.self).contains("\"pages/index.html\""))
            }
        }
    }

    @Test func manifestErrorsAndInjectedCapabilities() async throws {
        let f = try Fixture()
        let library = f.library
        try f.fm.removeItem(at: f.source.appending(path: "manifest.json"))
        await #expect(throws: SkinImportError.missingManifest) { try await library.importSkin(at: f.source) }
        try f.manifest(["entry": "missing.html"])
        await #expect(throws: SkinImportError.missingEntry("missing.html")) { try await library.importSkin(at: f.source) }
        try f.manifest(["interfaceVersion": 2])
        await #expect(throws: SkinImportError.unsupportedVersion(2)) { try await library.importSkin(at: f.source) }
        try f.manifest(["requires": ["future"]])
        await #expect(throws: SkinImportError.missingCapability("future")) { try await library.importSkin(at: f.source) }
        let newer = SkinLibrary(root: f.libraryRoot, interface: SkinInterface(version: 2, capabilities: ["future"]))
        _ = try await newer.importSkin(at: f.source)
        await #expect(throws: SkinImportError.missingCapability("future")) { try await library.load("sample") }
        try f.manifest(["entry": "../outside.html"])
        await #expect(throws: SkinImportError.invalidPath("../outside.html")) { try await library.importSkin(at: f.source) }
        try f.manifest(["width": 721])
        await #expect(throws: SkinImportError.invalidManifest) { try await library.importSkin(at: f.source) }
    }

    @Test func folderSymlinksSpecialFilesAndReload() async throws {
        let f = try Fixture()
        let library = f.library
        _ = try await library.importSkin(at: f.source)
        let folder = await library.folder(for: "sample")
        let nested = folder.appending(path: "pages")
        try f.fm.removeItem(at: nested)
        try f.fm.createSymbolicLink(at: nested, withDestinationURL: f.source.appending(path: "pages"))
        await #expect(throws: SkinImportError.unsupportedFile("pages")) { try await library.load("sample") }
        #expect(mkfifo(f.source.appending(path: "pipe.txt").path, 0o600) == 0)
        await #expect(throws: SkinImportError.unsupportedFile("pipe.txt")) { try await library.importSkin(at: f.source) }
        try f.fm.removeItem(at: f.source.appending(path: "pipe.txt"))
        try f.write("launch.sh", Data())
        await #expect(throws: SkinImportError.unsupportedFile("launch.sh")) { try await library.importSkin(at: f.source) }
    }

    @Test func zipPathsAndNonRegularEntriesAreRejected() async throws {
        let f = try Fixture()
        let library = f.library
        for path in ["../escape.txt", "/absolute.txt", "C:/absolute.txt", #"dir\file.txt"#] {
            let archive = try f.zip(extra: [path])
            await #expect(throws: SkinImportError.invalidPath(path)) { try await library.importSkin(at: archive) }
        }
        for (paths, duplicate) in [
            (["PAGES/Index.html"], "PAGES"), (["pages/./index.html"], "pages/index.html"),
            (["café.txt", "cafe\u{301}.txt"], "café.txt"), (["pages/index.html/sub.txt"], "pages/index.html"),
        ] {
            let archive = try f.zip(extra: paths)
            await #expect(throws: SkinImportError.duplicatePath(duplicate)) { try await library.importSkin(at: archive) }
        }
        for mode in [0o120777, 0o010644] {
            let archive = try f.zip(extra: ["link.txt"], mode: mode)
            await #expect(throws: SkinImportError.unsupportedFile("link.txt")) { try await library.importSkin(at: archive) }
        }
        let unsupported = try f.zip(extra: ["launch.sh"])
        await #expect(throws: SkinImportError.unsupportedFile("launch.sh")) { try await library.importSkin(at: unsupported) }
        #expect(!f.fm.fileExists(atPath: f.libraryRoot.path))
    }

    @Test func folderAndZipAgreeOnSymlinks() async throws {
        let f = try Fixture()
        let library = f.library
        try f.write(".git/hooks/pre-commit.sample", Data())
        try f.fm.createSymbolicLink(atPath: f.source.appending(path: ".git/hooks/link").path,
                                    withDestinationPath: "pre-commit.sample")
        try f.fm.createSymbolicLink(atPath: f.source.appending(path: ".current").path, withDestinationPath: "pages")
        let archive = f.root.appending(path: "Skin.zip")
        // ditto stores symlinks as symlink entries, as Finder's 压缩 does.
        try f.run("/usr/bin/ditto", ["-c", "-k", f.source.path, archive.path])
        for source in [f.source, archive] {
            _ = try await library.importSkin(at: source)
            #expect(Set(try await library.load("sample").files.keys) == ["manifest.json", "pages/index.html"])
            try await library.delete("sample")
        }
        try f.fm.createSymbolicLink(atPath: f.source.appending(path: "link.txt").path,
                                    withDestinationPath: "pages/index.html")
        try f.fm.removeItem(at: archive)
        try f.run("/usr/bin/ditto", ["-c", "-k", f.source.path, archive.path])
        for source in [f.source, archive] {
            await #expect(throws: SkinImportError.unsupportedFile("link.txt")) { try await library.importSkin(at: source) }
        }
        #expect(try await library.list().isEmpty)
    }

    @Test func zipOverTwentyMiBIsRejected() async throws {
        let f = try Fixture()
        let library = f.library
        // The ignored file never reaches the 5 MiB limit; only the archive size can reject it.
        try f.write("LICENSE", Data(repeating: 0, count: 20 * 1024 * 1024))
        let archive = try f.zip(stored: true)
        await #expect(throws: SkinImportError.zipTooLarge) { try await library.importSkin(at: archive) }
        #expect(!f.fm.fileExists(atPath: f.libraryRoot.path))
    }

    @Test func zipCentralDirectoryOver2000EntriesIsRejected() async throws {
        let f = try Fixture()
        let library = f.library
        // The fixture contributes manifest.json, pages/ and pages/index.html; ignored entries count too.
        let atLimit = try f.zip(extra: (0..<1997).map { ".git/objects/\($0)" })
        guard case .installed = try await library.importSkin(at: atLimit) else {
            Issue.record("Expected 2000 entries to install")
            return
        }
        try await library.delete("sample")
        let overLimit = try f.zip(extra: (0..<1998).map { ".git/objects/\($0)" })
        await #expect(throws: SkinImportError.zipTooManyEntries) { try await library.importSkin(at: overLimit) }
        #expect(try await library.list().isEmpty)
    }

    @Test func byteLimitUsesActualOutputAndFailedUpdatePreservesOldTree() async throws {
        let f = try Fixture()
        let library = f.library
        let manifest = try Data(contentsOf: f.source.appending(path: "manifest.json"))
        let entry = try Data(contentsOf: f.source.appending(path: "pages/index.html"))
        let size = 5 * 1024 * 1024 - manifest.count - entry.count
        try f.write("payload.txt", Data(repeating: 65, count: size))
        let archive = try f.zip()
        _ = try await library.importSkin(at: archive)
        let old = try await library.load("sample")
        #expect(old.files["payload.txt"]?.count == size)
        try f.write("payload.txt", Data(repeating: 65, count: size + 1))
        let understated = try f.zip(understateSize: true)
        for source in [f.source, understated] {
            await #expect(throws: SkinImportError.tooLarge) { try await library.importSkin(at: source) }
            #expect(try await library.load("sample").files == old.files)
        }
        #expect(try f.fm.contentsOfDirectory(atPath: f.libraryRoot.path).count == 1)
    }

    @Test func storedZipChecksFileIntegrityAndDirectoryBounds() async throws {
        let f = try Fixture()
        let library = f.library
        let archive = try f.zip(stored: true)
        _ = try await library.importSkin(at: archive)
        let original = try Data(contentsOf: archive)
        let entry = Data("<html>Hello</html>".utf8)
        let range = try #require(original.range(of: entry))
        var damaged = original
        damaged[range.lowerBound] ^= 1
        for bytes in [damaged, original.dropLast(1)] {
            try bytes.write(to: archive)
            await #expect(throws: SkinImportError.invalidZip) { try await library.importSkin(at: archive) }
        }
        #expect(try await library.load("sample").files["pages/index.html"] == entry)
    }

    @Test func folderAndZipExcludeIgnoredFilesFromLimitsDiskAndHost() async throws {
        let f = try Fixture()
        let library = f.library
        for i in 0..<196 { try f.write("assets/\(i).txt", Data()) }
        try f.write("assets/cover.jpeg", Data([1]))
        try f.write("pages/skin.mjs", Data("export {}".utf8))
        let ignoredPaths = [".git", ".gitignore", "assets/.vscode", "assets/.index.html.swp",
                            "assets/.DS_Store", "__MACOSX", "LICENSE", "README"]
        for path in [".git/hooks/pre-commit.sh", ".gitignore", "assets/.vscode/settings.json",
                     "assets/.index.html.swp", "assets/.DS_Store", "__MACOSX/many/metadata", "README"] {
            try f.write(path, Data())
        }
        try f.write("LICENSE", Data(repeating: 0, count: 5 * 1024 * 1024 + 1))
        for source in [f.source, try f.zip()] {
            _ = try await library.importSkin(at: source)
            let package = try await library.load("sample")
            #expect(package.files.count == 200)
            #expect(package.files["assets/cover.jpeg"] == Data([1]))
            #expect(package.files["pages/skin.mjs"] == Data("export {}".utf8))
            let folder = await library.folder(for: "sample")
            for path in ignoredPaths {
                #expect(!package.files.keys.contains { $0 == path || $0.hasPrefix(path + "/") })
                #expect(!f.fm.fileExists(atPath: folder.appending(path: path).path))
            }
            try await library.delete("sample")
        }
        try f.write("extra.txt", Data())
        for source in [f.source, try f.zip()] {
            await #expect(throws: SkinImportError.tooManyFiles) { try await library.importSkin(at: source) }
        }
        #expect(try await library.list().isEmpty)
    }

    @Test func failedStagingKeepsPackageAndUpgradeReceiptTogether() async throws {
        let f = try Fixture()
        let library = f.library
        _ = try await library.importSkin(at: f.source)
        let before = try await library.load("sample")
        try f.manifest(["version": "2"])
        // ZIP can represent a filename too long for the installation volume.
        let archive = try f.zip(extra: [String(repeating: "x", count: 300) + ".txt"])
        await #expect(throws: (any Error).self) { try await library.importSkin(at: archive) }
        #expect(try await library.load("sample").files == before.files)
        #expect(try f.fm.contentsOfDirectory(atPath: f.libraryRoot.path).count == 1)
        guard case .upgraded = try await library.importSkin(at: f.source) else {
            Issue.record("Expected the original receipt to permit the next valid upgrade")
            return
        }
    }

    @Test func minimalSkinCopyCarriesItsOfflineFontsAndLicense() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = SkinLibrary(root: root, builtIns: BuiltInSkins.folders(includingFixtures: false), interface: .current)
        let original = try await library.load("vibe-usage.minimal")
        let copy = try await library.duplicate(original.manifest.id)
        let installed = try await library.load(copy.id)
        for file in ["SchibstedGrotesk-Regular.ttf", "SchibstedGrotesk-Medium.ttf",
                     "JetBrainsMono-Light.ttf", "JetBrainsMono-Regular.ttf", "OFL.txt"] {
            let path = "fonts/\(file)"
            let bytes = try #require(original.files[path])
            #expect(!bytes.isEmpty)
            #expect(installed.files[path] == bytes)
        }
    }

    /// The built-in skins ship as a tree (`.copy`, not `.process`): with the
    /// app's own interface, every skin's manifest and entry page load from
    /// its own folder; flattened, the `manifest.json` files would collide.
    @Test func builtInSkinsKeepTheirFoldersSoEachManifestAndEntryLoads() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folders = BuiltInSkins.folders(includingFixtures: true)
        #expect(Set(folders.keys) == ["vibe-usage.minimal", "vibe-usage.all-data",
                                      "vibe-usage.fixture-360", "vibe-usage.fixture-640"])
        #expect(Set(BuiltInSkins.folders(includingFixtures: false).keys) == ["vibe-usage.minimal", "vibe-usage.all-data"])

        let library = SkinLibrary(root: root, builtIns: folders, interface: .current)
        let sizes = try await library.list().map { "\($0.manifest.id) \($0.manifest.width)x\($0.manifest.height)" }
        #expect(Set(sizes) == ["vibe-usage.minimal 360x244", "vibe-usage.all-data 520x620",
                               "vibe-usage.fixture-360 360x420", "vibe-usage.fixture-640 640x420"])
        var entries = Set<Data>()
        for id in folders.keys {
            let package = try await library.load(id)
            let entry = try #require(package.files[package.manifest.entry])
            #expect(package.files["manifest.json"] != nil)
            entries.insert(entry)
        }
        #expect(entries.count == 4)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
}
