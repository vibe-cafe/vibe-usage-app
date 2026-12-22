import Foundation

/// Runs `vibe-usage sync` through the chosen runtime (`RuntimeDetector`) and
/// interprets the result.
actor SyncEngine {
    static let shared = SyncEngine()

    enum SyncResult {
        case success(String)
        case failure(SyncError)
    }

    enum SyncError: LocalizedError {
        case noRuntime
        case unauthorized
        case processFailure(String)
        case timeout
        /// The run had no route to the server, or no CLI yet and none to npm:
        /// the system proxy could not be read (`heldByProxy`, #317).
        case proxyUnresolved

        var errorDescription: String? {
            switch self {
            case .noRuntime:
                RuntimeDetector.unavailableMessage
            case .unauthorized:
                "API Key 无效，请重新配置"
            case .processFailure(let msg):
                "同步失败: \(msg)"
            case .timeout:
                "同步超时"
            case .proxyUnresolved:
                "\(SystemProxy.unresolvedText)，已暂停同步"
            }
        }
    }

    private var isRunning = false

    /// How a run ended, for the local sync history: a fixed result and reason
    /// derived from the process, never its text.
    struct Outcome: Equatable, Sendable {
        var result: SyncRecord.Result
        var reason: SyncRecord.Reason?
        var httpStatus: Int?
        var exitCode: Int32?
        var launcherStage: SyncRecord.LauncherStage?
        var cliFallback: SyncRecord.LauncherStage?
        /// The run failed without an answer (`unanswered`). Not recorded: it
        /// only says whether a proxy that is down may be why (#312).
        var gotNoAnswer = false
    }

    /// `outcome` is nil only when no sync actually ran (one was already in
    /// flight), so that call leaves no history entry.
    func runSync() async -> (result: Result<String, SyncError>, outcome: Outcome?) {
        guard !isRunning else {
            return (.success("同步已在进行中"), nil)
        }
        isRunning = true
        defer { isRunning = false }

        guard let runtime = await RuntimeDetector.detect() else {
            return (.failure(.noRuntime), Outcome(result: .launchFailed, reason: .runtimeMissing))
        }

        do {
            // The Cursor sign-in Vibe Usage keeps goes on stdin (`CursorLogin`),
            // renewed first when it is due. The proxy is read after that, so a
            // renewal cannot leave it stale, and the sign-in is taken once more
            // right before the CLI starts, so a sign-out while the proxy was
            // being resolved (a PAC can take seconds) is not handed over.
            _ = await CursorLogin.credentialForCLIRun()
            let environment = await SystemProxy.cliEnvironment(
                base: runtime.environment(base: ProcessInfo.processInfo.environment)
            )
            // The hosts this run asks, read with its route and not after it.
            let server = AppState.launchProbeURL().host ?? ""
            let registry = SystemProxy.launcherRegistryHost()
            let cursorLogin = await CursorLogin.credentialForCLIRun()
            let output = try await CLIProcessRunner.run(
                executable: runtime.executablePath,
                arguments: runtime.arguments(cursorLogin == nil ? ["sync"] : ["sync", "--cursor-login-stdin"]),
                environment: environment, timeout: 120,
                standardInput: cursorLogin?.data
            )
            if let cursorLogin, cursorLogin.hasCredential, Self.reportsCursorSignInEnded(output) {
                // Renewed for the next sync, or recorded as ended.
                _ = await CursorLogin.shared.renewAfterRejection(of: cursorLogin)
            }
            let result = interpret(output)
            let held = Self.heldByProxy(output, environment: environment, server: server, registry: registry)
            return (held ? .failure(.proxyUnresolved) : result, Self.outcome(for: output))
        } catch {
            return (
                .failure(.processFailure(error.localizedDescription)),
                Outcome(result: .launchFailed, reason: .processNotStarted)
            )
        }
    }

    /// The CLI skipped Cursor because the sign-in it was given cannot be used
    /// (`LOGIN_EXPIRED_NOTICE` in the CLI's `parsers/cursor.js`). Matched
    /// only; the text is not kept.
    nonisolated static func reportsCursorSignInEnded(_ output: CLIProcessRunner.Output) -> Bool {
        let marker = "Cursor 登录已失效（在 Vibe Usage 里登录的那一份）"
        return output.stdout.contains(marker) || output.stderr.contains(marker)
    }

    /// Classifies a finished run into fixed codes. The process text is only
    /// *matched* here; nothing from it is kept except an HTTP status number.
    nonisolated static func outcome(for output: CLIProcessRunner.Output) -> Outcome {
        // Like the Windows app, a timeout keeps no fallback stage: the
        // timeout path does not judge what was printed before the kill.
        if output.timedOut { return Outcome(result: .timedOut, gotNoAnswer: true) }
        var outcome = classify(
            stdout: output.stdout,
            stderr: CLILauncher.withoutNotice(output.stderr),
            exitCode: output.exitCode
        )
        if outcome.result != .launchFailed {
            outcome.cliFallback = CLILauncher.fallbackStage(in: output.stderr)
        }
        outcome.gotNoAnswer = unanswered(output) != nil
        return outcome
    }

    /// Which side gave a failed run no answer: npm for the launcher, or the
    /// server for the CLI. For the CLI its own last failure line decides
    /// (`✗ …`, printed right before it exits), so a rejected key, an HTTP
    /// status, a crash or anything else is none.
    enum Unanswered { case registry, server }

    nonisolated static func unanswered(_ output: CLIProcessRunner.Output) -> Unanswered? {
        if output.timedOut { return .server }
        if output.exitCode == 0 { return nil }
        if let stage = CLILauncher.failureStage(in: output.stderr) { return stage == .network ? .registry : nil }
        let failure = output.stderr.split(whereSeparator: \.isNewline).last { $0.contains("✗") } ?? ""
        return (unansweredMarkers + networkMarkers).contains { failure.contains($0) } ? .server : nil
    }

    /// Whether a failed run got nowhere only because the `environment` it was
    /// started with had no route (`SystemProxy.failsClosed`) to the side that
    /// gave no answer. Only the sync line changes; the history records the run
    /// as before (`outcome`).
    nonisolated static func heldByProxy(
        _ output: CLIProcessRunner.Output,
        environment: [String: String],
        server: String,
        registry: String
    ) -> Bool {
        switch unanswered(output) {
        case .registry: SystemProxy.failsClosed(environment, host: registry)
        case .server: SystemProxy.failsClosed(environment, host: server)
        case nil: false
        }
    }

    /// Fixed parts of the CLI's failure lines for a server that gave no answer
    /// (`src/sync.js`, `src/api.js`, `src/codex-ultrafast.js`,
    /// `src/sync-history.js`), beside Node's own codes. The CLI also prints the
    /// last two after an answer it could not use (HTTP 400); a server without
    /// a route gave none, which both callers check too (`heldByProxy`,
    /// `AppState.holdSync`).
    private static let unansweredMarkers = ["暂时无法读取上传设置", "Request timed out",
                                            "Codex 本次未上传", "上传设置不可用"]
    private static let networkMarkers = ["ECONNREFUSED", "ENOTFOUND", "ETIMEDOUT", "ECONNRESET",
                                         "EAI_AGAIN", "EHOSTUNREACH", "ENETUNREACH", "socket hang up"]

    /// `stderr` has had the cached-CLI notice removed.
    private nonisolated static func classify(stdout: String, stderr: String, exitCode: Int32) -> Outcome {
        if exitCode == 0 { return Outcome(result: .success) }
        if let stage = CLILauncher.failureStage(in: stderr) {
            return Outcome(result: .launchFailed, reason: .launcherFailed, launcherStage: stage)
        }

        let text = stdout + "\n" + stderr
        // The CLI prints its own Chinese hint; older builds and the app's
        // earlier check used the English markers.
        if text.contains("API Key 无效") || text.contains("Invalid API key")
            || text.contains("UNAUTHORIZED") {
            return Outcome(result: .failure, reason: .keyRejected)
        }
        // `npx` (test hooks) failing to fetch or start the package: the CLI's
        // own code never ran (e.g. the npm registry is unreachable).
        let lowered = text.lowercased()
        if lowered.contains("npm err!") || lowered.contains("npm error")
            || lowered.range(of: #"(?m)^error: .*(registry|manifest|vibe-usage)"#,
                             options: .regularExpression) != nil {
            return Outcome(result: .launchFailed, reason: .launcherFailed)
        }
        if let match = text.range(of: #"HTTP [1-5][0-9]{2}"#, options: .regularExpression),
           let status = Int(text[match].dropFirst(5)) {
            return Outcome(result: .failure, reason: .serverError, httpStatus: status)
        }
        if networkMarkers.contains(where: text.contains) {
            return Outcome(result: .failure, reason: .network)
        }
        if text.contains("RangeError: Invalid string length") || text.contains("node:internal/readline") {
            return Outcome(result: .failure, reason: .cliCrashed)
        }
        return Outcome(result: .failure, reason: .other, exitCode: exitCode)
    }

    func interpret(_ output: CLIProcessRunner.Output) -> Result<String, SyncError> {
        if output.timedOut { return .failure(.timeout) }
        let stdout = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let stderr = CLILauncher.withoutNotice(output.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
        debugLog("[SyncEngine] Exit: \(output.exitCode)")
        debugLog("[SyncEngine] stdout: \(stdout.prefix(500))")
        debugLog("[SyncEngine] stderr: \(stderr.prefix(500))")
        if output.exitCode == 0 {
            return .success(stdout.isEmpty ? "同步完成" : stdout)
        }
        let combined = [stdout, stderr].filter { !$0.isEmpty }.joined(separator: "\n")
        if combined.contains("Invalid API key") || combined.contains("UNAUTHORIZED") {
            return .failure(.unauthorized)
        }
        if let stage = CLILauncher.failureStage(in: stderr), let message = Self.launcherFailureText(stage) {
            return .failure(.processFailure(message))
        }
        return .failure(.processFailure(friendlyFailureMessage(combined, exitCode: output.exitCode)))
    }

    /// Our own copy for a launcher failure the footer can name; `nil` keeps
    /// the launcher's line (an unexpected error is better shown than hidden).
    nonisolated static func launcherFailureText(_ stage: SyncRecord.LauncherStage) -> String? {
        switch stage {
        case .network: "连不上 npm 源，CLI 没有下载成功"
        case .registry: "npm 源返回错误，CLI 没有下载成功"
        case .download: "CLI 下载或校验失败"
        case .install: "CLI 安装失败"
        case .other: nil
        }
    }

    private func friendlyFailureMessage(_ message: String, exitCode: Int32) -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Exit code \(exitCode)" }

        if trimmed.contains("RangeError: Invalid string length")
            || trimmed.contains("node:internal/readline") {
            return "本地同步工具读取历史记录时崩溃（RangeError: Invalid string length）。请更新 @vibe-cafe/vibe-usage 后重试；订阅配额监控可在设置中单独开启或关闭。"
        }

        return trimmed
    }
}
