import Foundation

/// What `vibe-usage doctor --json` reports about each source, read from the
/// CLI's own record of its last ten syncs (`~/.vibe-usage/sync-history.json`,
/// the CLI's `docs/doctor-json.md`). `doctor` itself also sends two requests
/// (the server and the npm registry); reading the file sends none.
///
/// Only the fixed codes below, source ids, version numbers and counts are
/// kept, the CLI's own rule in `sanitizeSyncEntry`. A file whose
/// `schemaVersion` is missing or another one counts as not read.
struct CLISyncHistory: Equatable, Sendable {
    struct Tool: Equatable, Sendable {
        /// The parser read something in that sync.
        var hasData = false
        var skipped = false
        var indexing = false
        var error: String?
        var warnings: [String: Int] = [:]
        var serverDropped = 0
        var windowsHeld = 0
        var windowsRejected = 0
    }

    struct Entry: Equatable, Sendable {
        var cliVersion: String?
        /// One of `results`; nil when the sync never recorded an end.
        var result: String?
        var failure: String?
        /// Only for `server_error`.
        var httpStatus: Int?
        /// A parser pass finished, so a source missing from `tools` ran and
        /// had nothing to report, unless it is still `pending`.
        var parsed = false
        var pending: Set<String> = []
        var tools: [String: Tool] = [:]
    }

    /// Newest first.
    var entries: [Entry]

    // MARK: - Vocabularies

    static let schemaVersion = 1
    /// The CLI's `SYNC_HISTORY_LIMIT`.
    static let limit = 10
    static let results: Set = ["success", "failed", "partial"]
    static let failureCodes: Set = [
        "unauthorized", "settings_unavailable", "network_failed", "server_error", "invalid_response",
        "codex_held", "window_guard_held", "proxy_unresolved", "unexpected_error",
    ]
    static let warningCodes: Set = [
        "read_failed", "dir_unreadable", "extra_root_unavailable", "extra_root_read_failed",
        "unsupported_format", "usage_missing", "legacy_sessions_pending", "merge_failed",
        "store_unavailable", "sqlite_unavailable", "decoder_unavailable", "cursor_token_encrypted",
        "cursor_login_expired", "cursor_app_account", "proxy_unsupported", "auth_rejected",
        "network_timeout", "network_failed", "remote_http_error", "export_unusable", "fallback_used",
        "backfill_paused", "account_changed", "events_regressed", "upload_withheld", "parser_error",
        "invalid_result", "other",
    ]
    /// Stands for a code this version does not know; the code itself is dropped.
    static let unknownCode = "unknown_code"

    /// The CLI's `SOURCE_RE`.
    static func isSourceID(_ id: String) -> Bool {
        id.range(of: #"^[a-z0-9][a-z0-9-]{0,39}$"#, options: .regularExpression) != nil
    }

    /// `0.15.21`, `24.24.0`, `1.0.0-beta.1`, a build number; nil for anything else.
    static func version(_ text: String?) -> String? {
        guard let text, text.count <= 40,
              text.range(of: #"^\d+(\.\d+)*(-[0-9A-Za-z.]+)?$"#, options: .regularExpression) != nil
        else { return nil }
        return text
    }

    // MARK: - Reading

    /// Next to the CLI's `state.json`, with its test hook and dev split.
    static func fileURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        let configured = environment["VIBE_USAGE_STATE_DIR"]?.trimmingCharacters(in: .whitespaces) ?? ""
        let directory = configured.isEmpty
            ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".vibe-usage")
            : URL(fileURLWithPath: configured)
        return directory.appendingPathComponent(AppConfig.isDev ? "sync-history.dev.json" : "sync-history.json")
    }

    /// Without entries when there is no file (nothing synced yet), nil when it
    /// cannot be read.
    static func read(from url: URL = fileURL()) -> CLISyncHistory? {
        do {
            return try CLISyncHistory(data: Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile {
            return CLISyncHistory(entries: [])
        } catch {
            return nil
        }
    }

    init(entries: [Entry]) {
        self.entries = entries
    }

    init?(data: Data) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["schemaVersion"] as? Int == Self.schemaVersion,
              let raw = root["entries"] as? [Any]
        else { return nil }
        // The file is oldest first.
        entries = raw.suffix(Self.limit).reversed()
            .compactMap { ($0 as? [String: Any]).map(Self.entry) }
    }

    private static func entry(_ raw: [String: Any]) -> Entry {
        var entry = Entry()
        entry.cliVersion = version(raw["cliVersion"] as? String)
        if raw["endedAt"] is String, let result = raw["result"] as? String, results.contains(result) {
            entry.result = result
            if result != "success", let failure = raw["failure"] as? [String: Any],
               let code = failure["code"] as? String {
                entry.failure = failureCodes.contains(code) ? code : unknownCode
                if code == "server_error", let status = failure["status"] as? Int, (100...599).contains(status) {
                    entry.httpStatus = status
                }
            }
        }
        entry.parsed = raw["parsed"] as? Bool == true
        entry.pending = Set((raw["pending"] as? [Any] ?? []).compactMap { $0 as? String }.filter(isSourceID))
        for case let (id, value as [String: Any]) in raw["tools"] as? [String: Any] ?? [:] where isSourceID(id) {
            entry.tools[id] = tool(value)
        }
        return entry
    }

    private static func tool(_ raw: [String: Any]) -> Tool {
        func count(_ value: Any?) -> Int { max(0, value as? Int ?? 0) }
        func known(_ code: String) -> String { warningCodes.contains(code) ? code : unknownCode }
        var tool = Tool()
        tool.hasData = count(raw["buckets"]) + count(raw["sessions"]) > 0
        tool.skipped = raw["skipped"] as? Bool == true
        tool.indexing = raw["indexing"] is [String: Any]
        tool.error = (raw["error"] as? String).map(known)
        for (code, value) in raw["warnings"] as? [String: Any] ?? [:] where count(value) > 0 {
            tool.warnings[known(code), default: 0] += count(value)
        }
        tool.serverDropped = count(raw["serverDropped"])
        let windows = raw["windowGuard"] as? [String: Any]
        tool.windowsHeld = count(windows?["held"])
        tool.windowsRejected = count(windows?["rejected"])
        return tool
    }

    // MARK: - Per source

    /// `doctor`'s `lastSync`: the source in the newest sync whose parsers
    /// finished for it. nil when there is none.
    func lastSync(of source: String) -> Tool? {
        guard let entry = entries.first(where: {
            $0.tools[source] != nil || ($0.parsed && !$0.pending.contains(source))
        }) else { return nil }
        return entry.tools[source] ?? Tool()
    }
}

extension CLISyncHistory.Tool {
    /// Codes for whatever kept this source from a clean read; empty when healthy.
    func problems(source: String) -> [String] {
        var codes: [String] = []
        if let error { codes.append("error:\(error)") }
        if indexing { codes.append("indexing") }
        // Cursor only re-reads recent windows and marks every result skipped.
        if skipped, !indexing, source != "cursor" { codes.append("incomplete") }
        codes += warnings.sorted { $0.key < $1.key }.map { "\($0.key)×\($0.value)" }
        if serverDropped > 0 { codes.append("server_dropped×\(serverDropped)") }
        if windowsHeld > 0 { codes.append("window_held×\(windowsHeld)") }
        if windowsRejected > 0 { codes.append("window_rejected×\(windowsRejected)") }
        return codes
    }
}
