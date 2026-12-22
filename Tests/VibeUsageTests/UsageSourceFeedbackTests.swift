import AppKit
import Foundation
import SwiftUI
import Testing
@testable import VibeUsage

/// 「反馈问题」 on 用量来源. Synthetic data only: no real sync record, browser,
/// CLI or network.
struct UsageSourceFeedbackTests {
    typealias Feedback = UsageSourceFeedback
    typealias Source = UsageSourceCLIBridge.Source

    private static let home = "/Users/张三"

    private static let sources: [Source] = [
        .init(id: "claude-code", name: "Claude Code", detected: true),
        .init(id: "codex", name: "Codex CLI", detected: true),
        .init(id: "cursor", name: "Cursor", detected: true),
        .init(id: "grok", name: "Grok", detected: true),
        .init(id: "kiro", name: "Kiro", detected: true),
        .init(id: "cindy", name: "Cindy", detected: true, mergedInto: ["codex", "pi-coding-agent"]),
        .init(id: "hermes", name: "Hermes", detected: false),
        .init(id: "alma", name: "Alma", detected: false),
    ]

    private static func history(_ entries: String) throws -> CLISyncHistory {
        try #require(CLISyncHistory(data: Data(#"{"schemaVersion":1,"entries":[\#(entries)]}"#.utf8)))
    }

    /// One finished sync in the CLI's own format.
    private static let sync = """
    {"id":"ab12","startedAt":"2026-12-22T02:00:00.000Z","endedAt":"2026-12-22T02:00:18.000Z","surface":"mac-app",
     "cliVersion":"0.15.21","runtime":{"name":"node","version":"24.24.0"},"result":"partial","durationMs":18000,
     "uploaded":{"buckets":12,"sessions":3},"failure":{"code":"window_guard_held"},"parsed":true,"pending":[],
     "tools":{
       "claude-code":{"buckets":80,"sessions":9},
       "codex":{"buckets":40,"sessions":2,"windowGuard":{"accepted":3,"held":2,"rejected":0,"reasons":{"ledger_pending":2}}},
       "cursor":{"buckets":5,"sessions":0,"skipped":true},
       "kiro":{"buckets":0,"sessions":0,"skipped":true,"warnings":{"usage_missing":3,"read_failed":1}},
       "hermes":{"buckets":0,"sessions":0,"error":"parser_error"}
     }}
    """

    private static func input(
        detection: Feedback.Detection = .loaded(sources),
        appSync: SyncRecord? = SyncRecord(startedAt: Date(timeIntervalSince1970: 0), duration: 18,
                                          trigger: .scheduled, result: .success),
        facts: Feedback.Facts
    ) -> Feedback.Input {
        .init(appVersion: "0.10.2", buildNumber: "55", osVersion: "macOS 27.0.0", architecture: "arm64",
              detection: detection, appSync: appSync, facts: facts)
    }

    private static func facts(_ entries: String = sync) throws -> Feedback.Facts {
        .init(runtime: .found(.init(kind: .bundledNode, version: "24.24.0")), cachedCLIVersion: "0.15.21",
              history: try history(entries))
    }

    /// The form as the browser decodes it.
    private static func form(_ url: URL) throws -> (title: String, body: String) {
        let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(items.map(\.name) == ["title", "body"])
        return (try #require(items.first?.value), try #require(items.last?.value))
    }

    // MARK: - The form

    @Test func fillsInTheFormAndTheDiagnosticLines() throws {
        let url = Feedback.url(for: Self.input(facts: try Self.facts()), homeDirectory: Self.home)
        #expect(url.absoluteString.hasPrefix("https://github.com/vibe-cafe/vibe-usage/issues/new?title="))
        #expect(url.absoluteString.utf8.count < 1500)
        let form = try Self.form(url)
        #expect(form.title == "用量不对：")
        #expect(form.body == """
        ### 哪个工具不对


        ### 看到的是什么


        ### 应该是多少


        ### 诊断信息
        ```
        App：0.10.2 (55)
        系统：macOS 27.0.0 arm64
        运行环境：App 自带 Node 24.24.0
        CLI：0.15.21
        最近同步：成功
        CLI 同步记录：partial window_guard_held
        来源：检测到 6 个，未检测到 2 个
        codex：window_held×2
        kiro：incomplete read_failed×1 usage_missing×3
        hermes（未检测到）：error:parser_error
        no_data：grok
        ok：claude-code cursor
        merged：cindy
        ```

        """)
    }

    @Test func saysWhatCouldNotBeRead() throws {
        func lines(_ detection: Feedback.Detection, _ facts: Feedback.Facts, appSync: SyncRecord? = nil) throws -> [String] {
            let url = Feedback.url(for: Self.input(detection: detection, appSync: appSync, facts: facts))
            let body = try Self.form(url).body
            #expect(body.hasPrefix(Feedback.template))
            return body.components(separatedBy: "\n")
        }

        let nothing = try lines(.unfinished, .init())
        for line in ["运行环境：没取到", "CLI：没取到", "最近同步：暂无记录", "CLI 同步记录：没取到",
                     "来源：没取到（检测还没完成）", "来源状态：没取到"] {
            #expect(nothing.contains(line), "missing \(line)")
        }

        #expect(try lines(.failed(.timedOut), .init()).contains("来源：检测失败（CLI 操作超时）"))
        // Without the list, the sync record still names the sources.
        let failed = try lines(.failed(.cliFailed), try Self.facts())
        #expect(failed.contains("来源：检测失败（CLI 检测失败），清单来自同步记录"))
        #expect(failed.contains("hermes：error:parser_error"))
        #expect(failed.contains("ok：claude-code cursor"))
        // Without the sync record, the list still names the detected ones.
        let unsynced = try lines(.loaded(Self.sources), .init())
        #expect(unsynced.contains("检测到：claude-code codex cursor grok kiro cindy"))
        #expect(unsynced.contains("来源状态：没取到"))

        let empty = try lines(.loaded([]), .init(runtime: .unavailable, history: .init(entries: [])))
        #expect(empty.contains("来源：检测到 0 个，未检测到 0 个"))
        #expect(empty.contains("运行环境：\(RuntimeDetector.unavailableMessage)"))
        #expect(empty.contains("CLI 同步记录：暂无记录"))
        #expect(try lines(.unfinished, .init(history: .init(entries: []))).contains("来源：没取到（检测还没完成）"))
    }

    /// The CLI marks Cursor skipped on a Mac that never had it, and an older
    /// sync may name a source that has been fine and idle since.
    @Test(arguments: [Feedback.Detection.unfinished, .failed(.timedOut)])
    func theSyncRecordStandsInForAMissingList(detection: Feedback.Detection) throws {
        let input = Self.input(detection: detection, facts: try Self.facts("""
        {"parsed":true,"tools":{"grok":{"buckets":2}}},
        {"parsed":true,"tools":{"codex":{"buckets":3},"cursor":{"buckets":0,"sessions":0,"skipped":true},
                                "kiro":{"warnings":{"read_failed":1}}}}
        """))
        #expect(Feedback.sourceLines(input) == ["kiro：read_failed×1", "ok：codex"])
        #expect(try #require(Feedback.environmentLines(input).last).hasSuffix("），清单来自同步记录"))
    }

    @Test func aSourceWithDataIsListedEvenWhenNotDetected() throws {
        let input = Self.input(detection: .loaded([
            .init(id: "codex", name: "Codex CLI", detected: true),
            .init(id: "hermes", name: "Hermes", detected: false),
            .init(id: "cursor", name: "Cursor", detected: false),
            .init(id: "alma", name: "Alma", detected: false),
        ]), facts: try Self.facts("""
        {"parsed":true,"tools":{"codex":{"buckets":3},"hermes":{"sessions":1},"cursor":{"skipped":true}}}
        """))
        #expect(Feedback.sourceLines(input) == ["ok：codex hermes（未检测到）"])
        #expect(Feedback.environmentLines(input).last == "来源：检测到 1 个，未检测到 3 个")
    }

    @Test(arguments: [
        ("0.15.21", "0.15.20", "0.15.21（最近同步用 0.15.20）"),
        ("0.15.21", "0.15.21", "0.15.21"),
        ("0.15.21", nil, "0.15.21"),
        (nil, "0.15.20", "0.15.20"),
        (nil, nil, "没取到"),
    ] as [(String?, String?, String)])
    func namesTheVersionThatLastSyncedWhenItDiffers(cached: String?, synced: String?, line: String) {
        let input = Self.input(facts: .init(
            cachedCLIVersion: cached,
            history: .init(entries: [.init(cliVersion: synced), .init(cliVersion: "0.15.1")])
        ))
        #expect(Feedback.environmentLines(input).contains("CLI：\(line)"))
    }

    // MARK: - Privacy

    /// Every free-text place the inputs have, filled with what must not reach
    /// a public page.
    @Test func hostileValuesNeverReachTheAddress() throws {
        let host = "Zhangsan-MacBook-Pro.local"
        let hostile = [
            "/Users/张三/Coding/秘密项目", "-Users-张三-Coding-秘密项目", host, "zhangsan@example.com",
            "vbu_live_9f8e7d6c5b4a39281706f5e4d3c2b1a0", "sk-ant-api03-AbCdEfGhIjKlMnOpQrStUvWxYz0123456789",
            "http://zhangsan:hunter2@proxy.corp.example:8080", "HTTPS_PROXY", "Error: ENOENT, open '/Users/张三/x'",
        ]
        for value in hostile {
            let file: [String: Any] = ["schemaVersion": 1, "note": value, "entries": [[
                "id": value, "startedAt": value, "endedAt": value, "surface": value, "cliVersion": value,
                "runtime": ["name": value, "version": value], "result": "failed", "hostname": value,
                "failure": ["code": value, "status": value, "message": value], "parsed": true, "pending": [value],
                "tools": [
                    value: ["buckets": 1, "error": value],
                    "codex": ["buckets": 1, "error": value, "warnings": [value: 2], "path": value,
                              "indexing": ["phase": value], "windowGuard": ["held": 1, "reasons": [value: 1]]],
                ],
            ]]]
            let history = try #require(CLISyncHistory(data: JSONSerialization.data(withJSONObject: file)))
            #expect(history.entries.count == 1)
            for detection: Feedback.Detection in [
                .loaded([.init(id: value, name: value, detected: true, mergedInto: [value]),
                         .init(id: "codex", name: value, detected: true)]),
                .failed(.classifyForTest(CLIBridge.CLIError.processFailure(value))),
            ] {
                let url = Feedback.url(for: .init(
                    appVersion: value, buildNumber: value, osVersion: "macOS 27.0.0", architecture: "arm64",
                    detection: detection, appSync: nil,
                    facts: .init(runtime: .found(.init(kind: .npx, version: value, nodeVersion: value)),
                                 cachedCLIVersion: value, history: history)
                ), homeDirectory: Self.home)
                let form = try Self.form(url)
                for text in [form.title, form.body, url.absoluteString] {
                    #expect(!text.contains(value), "leaked \(value)")
                    for needle in ["张三", "秘密", "MacBook", "zhangsan", "example", "vbu_", "sk-", "hunter2",
                                   "HTTPS_PROXY", "ENOENT", "/Users", "-Users-"] {
                        #expect(!text.localizedCaseInsensitiveContains(needle), "leaked \(needle)")
                    }
                }
                #expect(form.body.contains("codex：error:unknown_code indexing unknown_code×2 window_held×1"))
                #expect(form.body.contains("CLI 同步记录：failed unknown_code"))
            }
        }
    }

    /// The last filter still runs over the finished text.
    @Test func theFinishedTextIsRedacted() throws {
        var input = Self.input(facts: try Self.facts())
        input.osVersion = "/Users/张三/秘密项目"
        input.architecture = "vbu_live_123"
        let body = Feedback.body(input, homeDirectory: Self.home)
        #expect(body.contains("系统：~/***"))
        #expect(!body.contains("秘密") && !body.contains("vbu_") && !body.contains("张三"))
    }

    // MARK: - The address

    @Test func encodesEverythingAFormValueCannotCarry() throws {
        let text = "中文 &a=1 #2 +3 100%\n第二行?/"
        #expect(Feedback.encode(text)
            == "%E4%B8%AD%E6%96%87%20%26a%3D1%20%232%20%2B3%20100%25%0A%E7%AC%AC%E4%BA%8C%E8%A1%8C%3F%2F")
        #expect(Feedback.encode(text).removingPercentEncoding == text)

        let url = Feedback.url(for: Self.input(facts: try Self.facts()))
        let query = try #require(url.absoluteString.split(separator: "?", maxSplits: 1).last)
        #expect(query.filter { $0 == "&" }.count == 1 && query.filter { $0 == "=" }.count == 2)
        #expect(!query.contains("+") && !query.contains("#") && !query.contains("\n"))
    }

    /// 400 detected sources, each with every warning the CLI knows, then all
    /// healthy: the user's part and the fixed lines stay, sources give way.
    @Test(arguments: [true, false])
    func longListsGiveWayFromTheEnd(broken: Bool) throws {
        let ids = (0..<400).map { String(format: "source-%03d-with-quite-a-long-name", $0) }
        var tool = CLISyncHistory.Tool(hasData: true)
        if broken { tool.warnings = Dictionary(uniqueKeysWithValues: CLISyncHistory.warningCodes.map { ($0, 20) }) }
        var facts = try Self.facts()
        facts.history = CLISyncHistory(entries: [.init(
            result: "failed", failure: "server_error", httpStatus: 502, parsed: true,
            tools: Dictionary(uniqueKeysWithValues: ids.map { ($0, tool) })
        )])
        let input = Self.input(detection: .loaded(ids.map { .init(id: $0, name: $0, detected: true) }), facts: facts)

        let url = Feedback.url(for: input)
        #expect(url.absoluteString.utf8.count <= Feedback.maxURLLength)
        let body = try Self.form(url).body
        #expect(body.hasPrefix(Feedback.template + "### 诊断信息\n```\nApp：0.10.2 (55)\n"))
        #expect(body.contains("CLI 同步记录：failed server_error 502\n来源：检测到 400 个，未检测到 0 个\n"))
        #expect(body.hasSuffix("\n其余来源太长，已省略\n```\n"))

        // As many lines as fit, in order.
        let all = Feedback.sourceLines(input)
        let kept = body.components(separatedBy: "\n").filter { $0.hasPrefix("source-") }
        #expect(kept == Array(all.prefix(kept.count)))
        #expect(kept.isEmpty != broken)
        let next = Feedback.encode(Feedback.body(input, keepingSourceLines: kept.count + 1))
        #expect(url.absoluteString.utf8.count - Feedback.encode(body).utf8.count + next.utf8.count > Feedback.maxURLLength)
    }

    /// The part that never gives way, at its longest.
    @Test func theFixedLinesAlwaysFit() throws {
        let version = "12345678901234567890-12345678901234567890".prefix(40)
        let last = CLISyncHistory.Entry(cliVersion: String(version.reversed()), result: "partial",
                                        failure: "settings_unavailable")
        for reason in [SyncRecord.Reason.runtimeMissing, .launcherFailed, .cliCrashed, .keyRejected] {
            let record = SyncRecord(startedAt: Date(), duration: 1, trigger: .manual, result: .launchFailed,
                                    reason: reason, launcherStage: .network, cliFallback: .download)
            var input = Self.input(detection: .failed(.unsupportedSchema(.max)), appSync: record, facts: .init(
                runtime: .unavailable, cachedCLIVersion: String(version), history: .init(entries: [last])
            ))
            input.appVersion = String(version)
            input.buildNumber = String(version)
            let url = Feedback.url(for: input)
            #expect(url.absoluteString.utf8.count <= Feedback.maxURLLength)
            #expect(try Self.form(url).body == Feedback.body(input))
        }
    }

    // MARK: - The CLI's sync record

    @Test func readsOnlyTheKnownSchema() throws {
        for text in ["", "not json", "[]", #"{"entries":[]}"#, #"{"schemaVersion":2,"entries":[]}"#,
                     #"{"schemaVersion":1}"#, #"{"schemaVersion":1,"entries":{}}"#] {
            #expect(CLISyncHistory(data: Data(text.utf8)) == nil, "accepted \(text)")
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: "SyncRecord-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = CLISyncHistory.fileURL(environment: ["VIBE_USAGE_STATE_DIR": folder.path])
        #expect(file.lastPathComponent == (AppConfig.isDev ? "sync-history.dev.json" : "sync-history.json"))
        // Nothing synced yet, against a record that is there and cannot be used.
        #expect(CLISyncHistory.read(from: file) == .init(entries: []))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"schemaVersion":1,"entries":[7,\#(Self.sync)],"later":true}"#.utf8).write(to: file)
        let history = try #require(CLISyncHistory.read(from: file))
        #expect(history.entries.map(\.cliVersion) == ["0.15.21"])
        #expect(history.entries.first?.failure == "window_guard_held")
        try Data(#"{"schemaVersion":2,"entries":[]}"#.utf8).write(to: file)
        #expect(CLISyncHistory.read(from: file) == nil)
        #expect(CLISyncHistory.read(from: folder) == nil)
    }

    @Test func readsTheNewestTenSyncs() throws {
        let history = try Self.history((1...12).map { #"{"cliVersion":"0.15.\#($0)"}"# }.joined(separator: ","))
        #expect(history.entries.map(\.cliVersion) == (3...12).reversed().map { "0.15.\($0)" })
    }

    /// `doctor`'s rule: the newest sync whose parsers finished for the source.
    @Test func aSourceIsJudgedByItsNewestFinishedSync() throws {
        let history = try Self.history("""
        {"result":"success","endedAt":"x","parsed":true,"pending":[],"tools":{
          "codex":{"error":"parser_error"},"cursor":{"warnings":{"auth_rejected":1}},"kiro":{"buckets":2}}},
        {"result":null,"endedAt":null,"parsed":true,"pending":["cursor"],"tools":{"grok":{"serverDropped":4}}},
        {"result":null,"endedAt":null,"parsed":false,"pending":[],"tools":{}}
        """)
        #expect(history.entries.map(\.result) == [nil, nil, "success"])
        // Recovered: absent from a later finished pass.
        #expect(history.lastSync(of: "codex")?.problems(source: "codex") == [])
        #expect(history.lastSync(of: "kiro")?.hasData == false)
        // Still running in the later one, so the earlier one counts.
        #expect(history.lastSync(of: "cursor")?.problems(source: "cursor") == ["auth_rejected×1"])
        #expect(history.lastSync(of: "grok")?.problems(source: "grok") == ["server_dropped×4"])
        #expect(try Self.history(#"{"parsed":false,"tools":{}}"#).lastSync(of: "codex") == nil)
    }

    // MARK: - Collecting

    @Test func aStuckReadOnlyLosesItsOwnLine() async throws {
        let (stuck, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let history = try Self.history(Self.sync)
        let started = ContinuousClock.now
        let facts = await Feedback.collectFacts(
            limit: .milliseconds(200),
            // Ignores cancellation, as a hung process wait does.
            runtime: { await Task.detached { for await _ in stuck {} }.value; return nil },
            cachedCLIVersion: { nil },
            history: { history }
        )
        #expect(ContinuousClock.now - started < .seconds(20))
        #expect(facts == .init(runtime: .unread, history: history))

        let cached = await Feedback.collectFacts(
            limit: .seconds(20), runtime: { nil }, cachedCLIVersion: { "0.15.22" }, history: { nil }
        )
        #expect(cached == .init(runtime: .unavailable, cachedCLIVersion: "0.15.22", history: nil))
    }

    // MARK: - The button

    /// Answers once `finish` is called.
    @MainActor
    private final class Detector {
        private(set) var calls = 0
        private let (held, release) = AsyncStream<Void>.makeStream()

        func discover() async -> Result<[Source], UsageSourceCLIBridge.LoadFailure> {
            calls += 1
            for await _ in held {}
            return .success(UsageSourceFeedbackTests.sources)
        }

        func finish() { release.finish() }
    }

    @MainActor
    private final class Page {
        private let suite = TestPreferences.makeDomain("UsageSourceFeedback")
        let detector = Detector()
        let model: SettingsModel
        var opened: [URL] = []

        init() throws {
            let state = AppState(
                loadConfig: { nil },
                usageFetcher: { _, _, _ in throw CancellationError() },
                quotaDefaults: try #require(UserDefaults(suiteName: suite))
            )
            let detector = detector
            model = SettingsModel(appState: state, configAccess: .init(load: { nil }, roots: { [:] })) {
                await detector.discover()
            }
            model.collectFeedbackFacts = { _ in .init() }
            state.openURL = { [weak self] in self?.opened.append($0) }
        }

        func body() throws -> String { try form(try #require(opened.last)).body }

        func clean() {
            detector.finish()
            TestPreferences.remove(suite)
        }
    }

    @Test @MainActor func opensOncePerClickAndWaitsForTheFirstDetection() async throws {
        let page = try Page()
        defer { page.clean() }
        let detecting = Task { await page.model.loadUsageSourcesIfNeeded() }
        try await waitForDashboard { page.model.usageSourcesState == .loading }

        page.model.feedbackLimit = .seconds(30)
        let click = Task { await page.model.openUsageSourceFeedback() }
        try await waitForDashboard { page.model.isPreparingFeedback }
        // A second click while collecting does nothing.
        await page.model.openUsageSourceFeedback()
        #expect(page.opened.isEmpty)

        page.detector.finish()
        await detecting.value
        await click.value
        #expect(!page.model.isPreparingFeedback)
        #expect(page.opened.count == 1)
        #expect(try page.body().contains("来源：检测到 6 个，未检测到 2 个"))
        // The click started no detection of its own.
        #expect(page.detector.calls == 1)
        await page.model.openUsageSourceFeedback()
        #expect(page.opened.count == 2 && page.detector.calls == 1)
    }

    @Test @MainActor func opensAtTheLimitWhileDetectionHangs() async throws {
        let page = try Page()
        defer { page.clean() }
        let detecting = Task { await page.model.loadUsageSourcesIfNeeded() }
        try await waitForDashboard { page.model.usageSourcesState == .loading }
        page.model.feedbackLimit = .milliseconds(100)
        await page.model.openUsageSourceFeedback()
        #expect(page.opened.count == 1 && !page.model.isPreparingFeedback)
        #expect(try page.body().contains("来源：没取到（检测还没完成）"))
        page.detector.finish()
        await detecting.value
    }

    @Test @MainActor func closingTheWindowWhileCollectingOpensNothing() async throws {
        let page = try Page()
        defer { page.clean() }
        let detecting = Task { await page.model.loadUsageSourcesIfNeeded() }
        try await waitForDashboard { page.model.usageSourcesState == .loading }
        page.model.feedbackLimit = .seconds(30)
        let click = Task { await page.model.openUsageSourceFeedback() }
        page.model.feedbackTask = click
        try await waitForDashboard { page.model.isPreparingFeedback }

        let settings = SettingsWindowController()
        settings.model = page.model
        settings.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        await click.value
        #expect(page.opened.isEmpty && !page.model.isPreparingFeedback)
        page.detector.finish()
        await detecting.value
        #expect(page.opened.isEmpty)
    }

    /// Presses the page's real button in every state. The buttons are hosted
    /// alone: an off-screen scroll view does not list its accessibility children.
    @Test(arguments: [InterfaceStyle.classic, .modern]) @MainActor
    func theButtonWorksInEveryState(style: InterfaceStyle) async throws {
        _ = NSApplication.shared
        let page = try Page()
        defer { page.clean() }
        let host = NSHostingView(rootView: UsageSourcesActions()
            .environment(page.model)
            .environment(\.settingsTheme, SettingsTheme.of(style))
            .environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 520, height: 460),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil }

        func find(_ element: AnyObject) -> AnyObject? {
            if element.accessibilityRole?() == .button,
               element.accessibilityLabel?() == "反馈问题" || element.accessibilityTitle?() == "反馈问题" {
                return element
            }
            for child in element.accessibilityChildren?() ?? [] {
                if let match = find(child as AnyObject) { return match }
            }
            return nil
        }
        func button() async throws -> AnyObject {
            let deadline = ContinuousClock.now + .seconds(10)
            while true {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(50))
                if let match = find(host) { return match }
                try #require(ContinuousClock.now < deadline, "No 反馈问题 button")
            }
        }

        page.model.feedbackLimit = .milliseconds(50)
        let states: [SettingsModel.UsageSourcesState] = [
            .loading, .failed(.timedOut), .loaded([]), .loaded(Self.sources),
        ]
        for (index, state) in states.enumerated() {
            page.model.usageSourcesState = state
            let control = try await button()
            #expect(control.isAccessibilityEnabled?() == true)
            #expect(control.accessibilityPerformPress?() == true)
            try await waitForDashboard { page.opened.count == index + 1 && !page.model.isPreparingFeedback }
        }

        page.model.isPreparingFeedback = true
        #expect(try await button().isAccessibilityEnabled?() == false)

        // Leaving the page removes its views, not the collection they started.
        page.model.isPreparingFeedback = false
        page.model.usageSourcesState = .loading
        page.model.feedbackLimit = .seconds(30)
        page.model.feedbackTask = nil
        #expect(try await button().accessibilityPerformPress?() == true)
        try await waitForDashboard { page.model.isPreparingFeedback }
        window.contentView = nil
        page.model.usageSourcesState = .loaded([])
        try await waitForDashboard { page.opened.count == states.count + 1 }
        // The button's own task is the one closing the window cancels.
        #expect(page.model.feedbackTask != nil)
    }
}

private extension UsageSourceCLIBridge.LoadFailure {
    static func classifyForTest(_ error: Error) -> Self { UsageSourceCLIBridge.classify(error) }
}
