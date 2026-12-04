import AppKit
import JavaScriptCore
import Testing
@testable import VibeUsage

@MainActor
enum CopiedSkinGuide {
    /// Capture the button's actual pasteboard item without replacing the user's clipboard.
    static func read() throws -> String {
        var item: NSPasteboardItem?
        let copied = SkinAuthorGuide.copy { item = $0; return true }
        try #require(copied)
        return try #require(item?.string(forType: .string))
    }

    static func code(_ language: String, in text: String) throws -> String {
        let start = try #require(text.range(of: "```" + language + "\n")).upperBound
        let end = try #require(text[start...].range(of: "\n```")).lowerBound
        return String(text[start..<end])
    }

    /// Import the first two fenced files verbatim, then read the installed copy back.
    static func importExample(into library: SkinLibrary, at folder: URL) async throws -> SkinPackage {
        let text = try read()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, language) in [("manifest.json", "json"), ("index.html", "html")] {
            let source = try code(language, in: text)
            try Data(source.utf8).write(to: folder.appending(path: name))
        }
        let result = try await library.importSkin(at: folder)
        guard case .installed(let manifest) = result else { throw CocoaError(.fileReadCorruptFile) }
        return try await library.load(manifest.id)
    }
}

@MainActor
struct SkinAuthorGuideTests {
    @Test func copiedTextMatchesTheFrozenFieldsTypedExampleAndContractByteForByte() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let template = try String(contentsOf: root.appending(path: "VibeUsage/Resources/SkinAuthorGuide.zh-CN.md"), encoding: .utf8)
        let contract = try String(contentsOf: root.appending(path: "docs/SKIN_DATA_INTERFACE.zh-CN.md"), encoding: .utf8)
        let payload = try SkinInterface.current.json(SkinAuthorGuide.example)
        let snapshot = try JSONSerialization.jsonObject(with: payload)
        let pretty = try JSONSerialization.data(withJSONObject: snapshot, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])

        // Independent of the guide's walk of the encoded payload: use v1's frozen path/type contract.
        var fields: [String: Set<String>] = [:]
        for (path, shape) in SkinGolden.fields {
            let found = SkinGolden.find(path, in: snapshot)
            try #require(found.missing == 0 && !found.values.isEmpty, "\(path) is missing in the fixture")
            #expect(found.values.allSatisfy { SkinGolden.matches($0, shape) }, "\(path)")
            var parent = "vibeUsage"
            for key in path.split(separator: ".") {
                fields[parent, default: []].insert(String(key))
                parent += "." + key
            }
        }
        let rows = fields.sorted { $0.key < $1.key }.map { path, keys in
            "| `\(path)` | " + keys.sorted().map { "`\($0)`" }.joined(separator: "、") + " |"
        }
        let expected = template
            .replacingOccurrences(of: "{{fields}}", with: rows.joined(separator: "\n"))
            .replacingOccurrences(of: "{{snapshot}}", with: String(decoding: pretty, as: UTF8.self))
            .replacingOccurrences(of: "{{contract}}", with: contract.trimmingCharacters(in: .newlines))
        let actual = try CopiedSkinGuide.read()
        #expect(actual.hasSuffix(contract))
        #expect(actual.contains("在「设置 → 外观 → 自定义皮肤」导入"))
        #expect(actual.contains("vibeUsage.data.quota[].modelMeters[].breakdown[]"))
        #expect(actual.contains("\"虚构项目\""))
        #expect(actual.utf8.elementsEqual(expected.utf8))
    }

    @Test func importedExampleRendersTheFirstPushAndReplacesItOnUpdate() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = SkinLibrary(root: root.appending(path: "Library"), builtIns: [:], interface: .current)
        let package = try await CopiedSkinGuide.importExample(into: library, at: root.appending(path: "Example"))
        let html = try #require(package.files[package.manifest.entry])
        let source = String(decoding: html, as: UTF8.self)
        let script = try #require(source.components(separatedBy: "<script>").last?.components(separatedBy: "</script>").first)
        let context = try #require(JSContext())
        context.evaluateScript("""
            var window = globalThis, setTimeout = f => f();
            const cost = {}, period = {};
            const document = {getElementById: id => ({cost, period})[id]};
            """)
        context.evaluateScript(SkinBridge.script().source)
        context.evaluateScript(script)
        let deliver = try #require(context.objectForKeyedSubscript("__vibeUsageDeliver"))
        var data = SkinAuthorGuide.example
        func push() throws -> String? {
            let payload = try SkinInterface.current.json(data)
            deliver.call(withArguments: [String(decoding: payload, as: UTF8.self)])
            return context.evaluateScript("cost.textContent")?.toString()
        }
        #expect(try push() == "$12.50")
        data.usage.total?.costUsd = 0
        #expect(try push() == "$0.00")
        data.usage.total = nil
        data.usage.figures = .noFigures
        #expect(try push() == "—")
        #expect(context.exception == nil)
    }

    @Test func allDataReadsEveryLeafOfTheGuideExample() async throws {
        let page = try await AllDataSkin.Page(fields: AllDataSkin.fieldsScript())
        let payload = try SkinInterface.current.json(SkinAuthorGuide.example)
        page.deliver(payload)
        let rows = try page.shownRows()
        #expect(AllDataSkin.mismatch(rows, payload) == nil)
        #expect(rows.contains { $0.path == "data.quota[0].modelMeters[0].breakdown[0].utilization" && $0.value as? Int == 18 })
    }
}
