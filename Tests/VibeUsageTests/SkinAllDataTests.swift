import Foundation
import JavaScriptCore
import Testing
@testable import VibeUsage

/// 「全部数据（开发参考）」 (#193): the shipped skin's own `fields.js`, run by
/// JavaScriptCore on the real bridge script, reads every field pushed in six
/// states, and nothing of a pushed snapshot can be written. The page drawn
/// by WebKit is checked by the opt-in
/// `SkinWebKitTests.testAllDataSkinShowsEveryFieldOfEachState`.
@MainActor
struct SkinAllDataTests {
    @Test func theSkinReadsEveryFieldOfEachState() async throws {
        let fields = try await AllDataSkin.fieldsScript()
        let states = try await AllDataStates.make()
        var read = Set<String>()
        for entry in states.entries {
            let payload = try SkinInterface.current.json(entry.state.skinData(appearance: .dark,
                                                                              updateVersion: entry.update))
            let page = try AllDataSkin.Page(fields: fields)
            page.deliver(payload)
            let rows = try page.shownRows()
            #expect(page.errors.isEmpty, "\(entry.name): \(page.errors)")
            #expect(AllDataSkin.mismatch(rows, payload) == nil, "\(entry.name): \(AllDataSkin.mismatch(rows, payload) ?? "")")
            #expect(AllDataSkin.unmet(entry, in: rows).isEmpty, "\(entry.name): \(AllDataSkin.unmet(entry, in: rows))")
            read.formUnion(rows.map { AllDataSkin.pattern($0.path) })
        }
        await states.finish()

        // Together the states reach every field of the interface.
        for (path, _) in SkinGolden.fields {
            #expect(read.contains { $0 == path || $0.hasPrefix(path + ".") || $0.hasPrefix(path + "[]") },
                    "\(path) was never read")
        }
    }

    @Test func everyNestedObjectOfAPushedSnapshotIsReadOnly() async throws {
        let fields = try await AllDataSkin.fieldsScript()
        let states = try await AllDataStates.make()
        let rich = try #require(states.entries.first)
        let payload = try SkinInterface.current.json(rich.state.skinData(appearance: .dark, updateVersion: rich.update))
        await states.finish()

        let page = try AllDataSkin.Page(fields: fields)
        page.deliver(payload)
        // In strict mode every write to a frozen object throws a TypeError:
        // changing a key, adding one, deleting one, on every object and array.
        let report = try page.evaluate("""
            (() => {
              'use strict';
              const data = vibeUsage.data;
              let objects = 0;
              const writable = [];
              const visit = (value, path) => {
                if (value === null || typeof value !== 'object') return;
                objects += 1;
                const keys = Object.keys(value);
                const attempts = [() => { value.added = 1; }];
                if (keys.length) {
                  attempts.push(() => { value[keys[0]] = 'changed'; }, () => { delete value[keys[0]]; });
                }
                if (Array.isArray(value)) attempts.push(() => { value.push(1); });
                for (const attempt of attempts) {
                  try { attempt(); writable.push(path); } catch (error) {
                    if (!(error instanceof TypeError)) writable.push(path);
                  }
                }
                keys.forEach(key => visit(value[key], path + '.' + key));
              };
              visit(data, 'data');
              let replaced = false;
              try { vibeUsage.data = null; replaced = true; } catch (error) {}
              return JSON.stringify({ objects, writable, replaced, same: vibeUsage.data === data });
            })()
            """)
        let result = try #require(try JSONSerialization.jsonObject(with: Data(report.utf8)) as? [String: Any])
        #expect((result["objects"] as? Int ?? 0) > 100)
        #expect((result["writable"] as? [String])?.isEmpty == true, "\(result["writable"] ?? "")")
        #expect(result["replaced"] as? Bool == false && result["same"] as? Bool == true)
        // The skin still reads the snapshot it was pushed.
        let after = try page.rows()
        #expect(AllDataSkin.mismatch(after, payload) == nil, "after the writes: \(AllDataSkin.mismatch(after, payload) ?? "")")
    }
}

// MARK: - The skin

@MainActor
enum AllDataSkin {
    static let id = "vibe-usage.all-data"

    struct Row {
        let path: String
        let value: Any
    }

    /// The skin's field reader, loaded and validated like any built-in skin.
    static func fieldsScript() async throws -> String {
        let root = FileManager.default.temporaryDirectory.appending(path: "AllData-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = SkinLibrary(root: root, builtIns: BuiltInSkins.folders(includingFixtures: false), interface: .current)
        let package = try await library.load(id)
        #expect(package.manifest.name == "全部数据（开发参考）")
        let entry = String(decoding: try #require(package.files[package.manifest.entry]), as: UTF8.self)
        #expect(entry.contains(#"<script src="fields.js"></script>"#))
        return String(decoding: try #require(package.files["fields.js"]), as: UTF8.self)
    }

    /// A page without WebKit: JavaScriptCore with the bridge script and the
    /// skin's `fields.js`, reading the rows inside `onUpdate` like the page.
    @MainActor
    final class Page {
        private let context: JSContext
        private(set) var errors: [String] = []

        init(fields: String) throws {
            context = JSContext()
            context.exceptionHandler = { [unowned self] _, error in errors.append(error?.toString() ?? "?") }
            // The bridge rethrows a failed callback later; collect instead.
            context.evaluateScript("var window = globalThis; var thrown = []; var setTimeout = f => thrown.push(f);")
            context.evaluateScript(SkinBridge.script().source)
            context.evaluateScript(fields)
            context.evaluateScript("var shown = null; vibeUsage.onUpdate(() => { shown = JSON.stringify(allDataRows(vibeUsage)); });")
        }

        func deliver(_ payload: Data) {
            _ = context.objectForKeyedSubscript("__vibeUsageDeliver").call(withArguments: [String(decoding: payload, as: UTF8.self)])
            if context.evaluateScript("thrown.length").toInt32() > 0 { errors.append("a callback threw") }
        }

        func evaluate(_ script: String) throws -> String {
            let value = context.evaluateScript(script)
            try #require(errors.isEmpty, "\(errors)")
            return try #require(value?.toString())
        }

        /// The rows the update callback read.
        func shownRows() throws -> [Row] { try AllDataSkin.rows(try evaluate("shown")) }

        /// The rows read again now.
        func rows() throws -> [Row] { try AllDataSkin.rows(try evaluate("JSON.stringify(allDataRows(vibeUsage))")) }
    }

    static func rows(_ json: String) throws -> [Row] {
        let list = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8), options: .fragmentsAllowed) as? [[Any]])
        return try list.map { pair in
            try #require(pair.count == 2)
            return Row(path: try #require(pair[0] as? String), value: pair[1])
        }
    }

    /// Every leaf of a payload by path (`data.quota[0].meters[1].label`): a
    /// scalar, `null`, or an empty list or object.
    static func leaves(_ value: Any, path: String = "") -> [Row] {
        switch value {
        case let object as [String: Any] where !object.isEmpty:
            return object.flatMap { key, child in leaves(child, path: path.isEmpty ? key : "\(path).\(key)") }
        case let list as [Any] where !list.isEmpty:
            return list.enumerated().flatMap { index, child in leaves(child, path: "\(path)[\(index)]") }
        default:
            return [Row(path: path, value: value)]
        }
    }

    /// Nil when the skin showed each leaf of the payload once, with its
    /// value, and nothing else; otherwise what differs. (Plain values, so
    /// XCTest and Swift Testing can both check them.)
    static func mismatch(_ rows: [Row], _ payload: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: payload) else { return "unreadable payload" }
        let expected = Dictionary(uniqueKeysWithValues: leaves(root).map { ($0.path, $0.value) })
        let shown = Dictionary(rows.map { ($0.path, [$0.value]) }, uniquingKeysWith: +)
        let twice = shown.filter { $0.value.count > 1 }.keys.sorted()
        let missing = Set(expected.keys).subtracting(shown.keys).sorted()
        let extra = Set(shown.keys).subtracting(expected.keys).sorted()
        let wrong = expected.keys.filter { path in
            guard let value = shown[path]?.first, let wanted = expected[path] else { return false }
            return !same(value, wanted)
        }.sorted()
        if twice.isEmpty && missing.isEmpty && extra.isEmpty && wrong.isEmpty { return nil }
        return "twice \(twice), missing \(missing), extra \(extra), wrong \(wrong)"
    }

    /// What the state is about that the skin did not show.
    static func unmet(_ entry: AllDataStates.Entry, in rows: [Row]) -> [String] {
        let shown = Dictionary(rows.map { ($0.path, $0.value) }) { first, _ in first }
        return entry.expected.compactMap { path, value in
            shown[path].map { same($0, value) } == true ? nil : "\(path) is \(shown[path] ?? "missing"), expected \(value)"
        }
    }

    /// Equal JSON values; `true` is not `1`.
    static func same(_ value: Any, _ other: Any) -> Bool {
        func isBool(_ value: Any) -> Bool {
            (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
        }
        return isBool(value) == isBool(other) && (value as AnyObject).isEqual(other)
    }

    /// `data.quota[0].meters[1].id` → `data.quota[].meters[].id`.
    static func pattern(_ path: String) -> String {
        path.replacingOccurrences(of: #"\[\d+\]"#, with: "[]", options: .regularExpression)
    }
}

// MARK: - States

/// The six states the skin must show: with usage, an allowance nearly used
/// up, paused with earlier numbers, loading with the previous period's, not
/// linked, and failed reads. Fake readers only.
@MainActor
final class AllDataStates {
    struct Entry {
        let name: String
        let state: AppState
        let update: String?
        /// Path → value the skin must show for this state.
        let expected: [(String, Any)]
    }

    private(set) var entries: [Entry] = []
    private var fixtures: [SkinFixture] = []
    private var held: (gate: AsyncGate, state: AppState)?

    static func make() async throws -> AllDataStates {
        let states = AllDataStates()
        try await states.build()
        return states
    }

    /// Lets the held read end, then removes every fixture's preferences.
    func finish() async {
        if let held {
            await held.gate.open()
            try? await waitForDashboard { !held.state.isLoadingData }
        }
        fixtures.forEach { $0.clean() }
    }

    private func fixture() -> SkinFixture {
        let fixture = SkinFixture()
        fixtures.append(fixture)
        return fixture
    }

    private func build() async throws {
        let usage = fixture()
        let usageState = usage.makeState(providers: [.cursor, .claudeCode, .kimiCode, .grok, .opencodeGo],
                                         lastSync: usage.now.addingTimeInterval(-600))
        await usageState.fetchUsageData()
        try await waitForDashboard { usageState.activity != nil }
        usageState.rateLimits = SkinFixture.quotas(now: usage.now)
        entries.append(Entry(name: "有用量", state: usageState, update: "0.10.0", expected: [
            ("data.usage.figures", "fresh"), ("data.usage.total.costUsd", 6.5), ("data.activity.activeSeconds", 1_500),
            ("data.app.updateVersion", "0.10.0"), ("data.quota[1].modelMeters[0].id", "fable"),
        ]))

        let tight = fixture()
        let tightState = tight.makeState(providers: [.claudeCode])
        await tightState.fetchUsageData()
        tightState.rateLimits = SkinFixture.quotas(now: tight.now)
        entries.append(Entry(name: "额度告急", state: tightState, update: nil, expected: [
            ("data.quota[0].alert.tone", "red"), ("data.quota[0].tightestMeterId", "fable"),
            ("data.quota[0].modelMeters[0].utilization", 96),
        ]))

        let paused = fixture()
        let pausedState = paused.makeState(providers: [.codex])
        await pausedState.fetchUsageData()
        pausedState.rateLimits = SkinFixture.quotas(now: paused.now)
        entries.append(Entry(name: "暂停加保留旧数", state: pausedState, update: nil, expected: [
            ("data.quota[0].read.state", "paused"), ("data.quota[0].read.reason", "egressRegionUnsupported"),
            ("data.quota[0].read.source", "cache"), ("data.quota[0].meters[0].utilization", 95),
        ]))

        let loading = fixture()
        let loadingState = loading.makeState(providers: [.claudeCode])
        await loadingState.fetchUsageData()
        try await waitForDashboard { loadingState.activity != nil }
        let gate = AsyncGate()
        loading.usage = { range in
            await gate.wait()
            return SkinFixture.response(for: range)
        }
        loadingState.selectUsagePeriod(.sevenDays)
        held = (gate, loadingState)
        entries.append(Entry(name: "加载中带旧数", state: loadingState, update: nil, expected: [
            ("data.usage.loading", true), ("data.usage.figures", "stale"), ("data.usage.period.id", "7d"),
            ("data.usage.figuresPeriod.id", "today"), ("data.usage.total.costUsd", 6.5),
        ]))

        let unlinked = fixture()
        unlinked.config = nil
        let unlinkedState = unlinked.makeState(providers: [.claudeCode])
        unlinkedState.rateLimits = SkinFixture.quotas(now: unlinked.now)
        entries.append(Entry(name: "未链接", state: unlinkedState, update: nil, expected: [
            ("data.account.linked", false), ("data.usage.figures", "none"), ("data.usage.total", NSNull()),
            ("data.usage.series", [Any]()), ("data.quota[0].provider", "claude-code"),
        ]))

        let failed = fixture()
        failed.usage = { _ in throw URLError(.timedOut) }
        let failedState = failed.makeState(providers: [.codex])
        failedState.filters = FilterState(sources: ["codex"], models: ["GPT-6"], hostnames: ["studio"])
        await failedState.fetchUsageData()
        var codex = ProviderRateLimit(provider: .codex, status: .retryableError, fetchedAt: failed.now)
        codex.source = .live
        codex.liveFailure = .endpointTimedOut
        failedState.rateLimits = [codex]
        failedState.syncStatus = .error("x")
        entries.append(Entry(name: "读失败", state: failedState, update: nil, expected: [
            ("data.usage.error", "readFailed"), ("data.usage.figures", "none"), ("data.usage.total", NSNull()),
            ("data.quota[0].read.state", "readFailed"), ("data.quota[0].read.reason", "timedOut"),
            ("data.sync.state", "failed"), ("data.usage.filters.models[0]", "GPT-6"),
        ]))
    }
}
