import Foundation

/// 「反馈问题」 on 用量来源: the address of GitHub's new-issue page with the
/// title and body filled in. The app opens it in the browser and sends
/// nothing itself; the user reads, completes and submits the issue there.
///
/// The issue is public, so the diagnostic part is narrower than 「复制诊断信息」:
/// versions, source ids and fixed codes only, built from the typed fields of
/// `Input`. `DiagnosticRedactor` scans the finished text once more.
enum UsageSourceFeedback {
    /// Longest address, percent-encoded (one Chinese character takes nine).
    /// Signed out, GitHub first redirects to its sign-in page with the address
    /// encoded once more: measured 2026-12-22, 3,700 characters still came
    /// through and 6,800 lost the form.
    static let maxURLLength = 3600

    /// How long the button collects before the page opens with what there is.
    static let collectionLimit: Duration = .seconds(8)

    enum Detection: Equatable, Sendable {
        case loaded([UsageSourceCLIBridge.Source])
        case failed(UsageSourceCLIBridge.LoadFailure)
        /// Still running at the limit.
        case unfinished
    }

    enum RuntimeReading: Equatable, Sendable {
        case found(DiagnosticSummary.Runtime)
        case unavailable
        case unread
    }

    /// Read on this Mac when the button is pressed, without a request.
    struct Facts: Equatable, Sendable {
        var runtime: RuntimeReading = .unread
        /// The newest complete version in the launcher's cache, the one it runs.
        var cachedCLIVersion: String?
        var history: CLISyncHistory?
    }

    struct Input {
        var appVersion: String
        var buildNumber: String
        var osVersion: String
        var architecture: String
        var detection: Detection
        /// The app's own newest sync record.
        var appSync: SyncRecord?
        var facts: Facts
    }

    // MARK: - Collecting

    /// Each part has the whole limit, so a stuck one only leaves its own line
    /// unread.
    static func collectFacts(
        limit: Duration,
        runtime: @escaping @Sendable () async -> DiagnosticSummary.Runtime? = { await DiagnosticCollector.runtime() },
        cachedCLIVersion: @escaping @Sendable () async -> String? = { CLILauncher.newestCachedVersion() },
        history: @escaping @Sendable () async -> CLISyncHistory? = { CLISyncHistory.read() }
    ) async -> Facts {
        async let runtimeReading = value(within: limit) { await runtime().map(RuntimeReading.found) ?? .unavailable }
        async let cached = value(within: limit, cachedCLIVersion)
        async let record = value(within: limit, history)
        return Facts(
            runtime: await runtimeReading ?? .unread,
            cachedCLIVersion: await cached ?? nil,
            history: await record ?? nil
        )
    }

    /// nil when `operation` takes longer than `limit`. It is cancelled then,
    /// but not waited for: a file or process that hangs may ignore that.
    static func value<T: Sendable>(
        within limit: Duration,
        _ operation: @escaping @Sendable () async -> T
    ) async -> T? {
        let (first, continuation) = AsyncStream<T?>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let work = Task { continuation.yield(await operation()) }
        let timer = Task {
            try? await Task.sleep(for: limit)
            continuation.yield(nil)
        }
        defer {
            work.cancel()
            timer.cancel()
        }
        for await value in first { return value }
        return nil
    }

    // MARK: - The page

    static let title = "用量不对："

    /// What the user fills in. Never shortened.
    static let template = """
    ### 哪个工具不对


    ### 看到的是什么


    ### 应该是多少



    """

    /// The source lines give way from the last one up when the address would
    /// be too long, as few as needed; the rest has a fixed upper size.
    static func url(for input: Input, homeDirectory: String = NSHomeDirectory()) -> URL {
        func url(keeping count: Int) -> URL {
            address(body: body(input, keepingSourceLines: count, homeDirectory: homeDirectory))
        }
        func fits(_ url: URL) -> Bool { url.absoluteString.utf8.count <= maxURLLength }

        let complete = url(keeping: .max)
        if fits(complete) { return complete }
        var kept = 0
        var tooMany = sourceLines(input).count
        while tooMany - kept > 1 {
            let middle = (kept + tooMany) / 2
            if fits(url(keeping: middle)) { kept = middle } else { tooMany = middle }
        }
        return url(keeping: kept)
    }

    static func body(
        _ input: Input,
        keepingSourceLines kept: Int = .max,
        homeDirectory: String = NSHomeDirectory()
    ) -> String {
        let all = sourceLines(input)
        var lines = environmentLines(input) + all.prefix(kept)
        if kept < all.count { lines.append("其余来源太长，已省略") }
        // A code block keeps `_` and `#` in the codes from being formatted.
        let text = template + "### 诊断信息\n```\n" + lines.joined(separator: "\n") + "\n```\n"
        return DiagnosticRedactor.redact(text, homeDirectory: homeDirectory)
    }

    /// Everything outside RFC 3986's unreserved set is encoded: `URLComponents`
    /// would leave `+`, which GitHub reads as a space.
    static func encode(_ text: String) -> String {
        let unreserved = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }

    private static func address(body: String) -> URL {
        let page = SettingsLinks.cliRepository.appendingPathComponent("issues/new")
        return URL(string: "\(page.absoluteString)?title=\(encode(title))&body=\(encode(body))") ?? page
    }

    // MARK: - Diagnostic lines

    private static let unread = "没取到"

    static func environmentLines(_ input: Input) -> [String] {
        let app = CLISyncHistory.version(input.appVersion) ?? unread
        let build = CLISyncHistory.version(input.buildNumber).map { " (\($0))" } ?? ""
        return [
            "App：\(app)\(build)",
            "系统：\(input.osVersion) \(input.architecture)",
            "运行环境：\(runtimeText(input.facts.runtime))",
            "CLI：\(cliText(input.facts))",
            "最近同步：\(input.appSync.map(DiagnosticSummary.syncResultText) ?? "暂无记录")",
            "CLI 同步记录：\(historyText(input.facts.history))",
            "来源：\(detectionText(input))",
        ]
    }

    private static func runtimeText(_ reading: RuntimeReading) -> String {
        switch reading {
        case .unread: return unread
        case .unavailable: return RuntimeDetector.unavailableMessage
        case .found(var runtime):
            runtime.version = CLISyncHistory.version(runtime.version)
            runtime.nodeVersion = CLISyncHistory.version(runtime.nodeVersion)
            return DiagnosticSummary.runtimeText(runtime)
        }
    }

    /// Both versions when they differ: an old background service may still
    /// sync with its own CLI, or the launcher updated after the last sync.
    private static func cliText(_ facts: Facts) -> String {
        let cached = CLISyncHistory.version(facts.cachedCLIVersion)
        let synced = facts.history?.entries.first?.cliVersion
        guard let cached, let synced, cached != synced else { return cached ?? synced ?? unread }
        return "\(cached)（最近同步用 \(synced)）"
    }

    private static func historyText(_ history: CLISyncHistory?) -> String {
        guard let history else { return unread }
        guard let last = history.entries.first else { return "暂无记录" }
        guard let result = last.result else { return "unfinished" }
        return [result, last.failure, last.httpStatus.map(String.init)].compactMap { $0 }.joined(separator: " ")
    }

    private static func detectionText(_ input: Input) -> String {
        let standIn = input.facts.history?.entries.isEmpty == false ? "，清单来自同步记录" : ""
        switch input.detection {
        case .loaded(let sources):
            let detected = sources.filter(\.detected).count
            return "检测到 \(detected) 个，未检测到 \(sources.count - detected) 个"
        case .failed(let failure): return "检测失败（\(failure.displayText)）\(standIn)"
        case .unfinished: return "\(unread)（检测还没完成）\(standIn)"
        }
    }

    /// Sources with something wrong first, one line each, then the healthy
    /// ones grouped by state. As in `doctor`, a source that was not detected
    /// counts only when its last sync had data or a problem.
    static func sourceLines(_ input: Input) -> [String] {
        var loaded: [UsageSourceCLIBridge.Source]?
        if case .loaded(let sources) = input.detection {
            loaded = sources.filter { CLISyncHistory.isSourceID($0.id) }
        }
        guard let history = input.facts.history else {
            let detected = (loaded ?? []).filter(\.detected).map(\.id)
            return (detected.isEmpty ? [] : ["检测到：\(detected.joined(separator: " "))"]) + ["来源状态：\(unread)"]
        }
        // No list: the sources the sync record names, whether detected or not.
        let listed = loaded ?? Set(history.entries.flatMap(\.tools.keys)).sorted()
            .map { .init(id: $0, name: $0, detected: false) }

        var lines: [String] = []
        var groups: [String: [String]] = [:]
        for source in listed {
            // Uploaded under other sources, so it has no sync state of its own.
            let merged = source.mergedInto?.isEmpty == false
            let last = merged ? nil : history.lastSync(of: source.id)
            let problems = last?.problems(source: source.id) ?? []
            let name = source.id + (source.detected || loaded == nil ? "" : "（未检测到）")
            if !problems.isEmpty {
                lines.append("\(name)：\(problems.joined(separator: " "))")
            } else if source.detected || last?.hasData == true {
                let state = merged ? "merged" : last.map { $0.hasData ? "ok" : "no_data" } ?? "no_record"
                groups[state, default: []].append(name)
            }
        }
        for state in ["no_data", "no_record", "ok", "merged"] {
            if let ids = groups[state] { lines.append("\(state)：\(ids.joined(separator: " "))") }
        }
        return lines
    }
}
