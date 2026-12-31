import Foundation

/// A process-local comparison of the subscription account reported by Claude
/// Code at initialize and the verified account in its config cache. Neither
/// the account details nor the comparison key are persisted or logged.
struct ClaudeQuotaAccountScope: Equatable, Sendable {
    private let fingerprint: Int

    init?(email: String?, organization: String?) {
        guard let email, !email.isEmpty else { return nil }
        var hash = Hasher()
        hash.combine(email)
        hash.combine(organization == "" ? nil : organization)
        fingerprint = hash.finalize()
    }
}

/// Reads Claude's subscription quota by asking a Claude Code binary for it over
/// the stdio control protocol — the same `get_usage` request the Agent SDK
/// exposes as `usage_EXPERIMENTAL_MAY_CHANGE_DO_NOT_RELY_ON_THIS_API_YET()`.
///
/// Why a subprocess instead of a file read or a direct HTTP call:
///
/// - **The statusline capture we used before is TUI-only.** Claude Code builds
///   the statusline payload inside its terminal render loop, so the Claude
///   Desktop app — which hosts sessions through the SDK, not the TUI — never
///   invokes the wrapper. Desktop-only users saw an empty card forever while
///   their token stats worked fine (Desktop still writes `~/.claude/projects`).
/// - **We cannot call the usage endpoint ourselves.** Claude's OAuth token
///   lives in the `Claude Code-credentials` keychain item, whose "Always Allow"
///   ACL binds to the *reading app's* code signature — every re-signed release
///   re-prompts. That path was tried and reverted in commit 87e1061.
///
/// Delegating to the binary sidesteps both: it reads its own keychain entry
/// (no prompt for us), fetches `/api/oauth/usage` itself, and hands back the
/// parsed windows. Cost is a ~2.5s short-lived process and zero tokens — the
/// probe sends no prompt, so `total_cost_usd` stays 0.
///
/// The flags below keep the probe inert: `--safe-mode` skips hooks, MCP
/// servers, plugins and CLAUDE.md; `--no-session-persistence` leaves no
/// transcript behind; `--tools ""` removes every tool. It does not bump
/// `numStartups`, and it refreshes Claude's own `cachedUsageUtilization` cache
/// as a side effect — which is exactly what `ClaudeUsageCache` paints from.
enum ClaudeUsageProbe {

    enum ProbeError: RateLimitFetchError {
        /// No Claude Code binary found in any known location.
        case noBinary
        /// Every candidate binary failed to produce a usable response.
        case allCandidatesFailed(Error)
        case launchFailed(String)
        case timedOut
        /// The process exited or closed stdout before answering.
        case noResponse
        /// `rate_limits_available: false` — API key / Bedrock / Vertex session,
        /// where plan limits genuinely do not apply.
        case limitsNotApplicable
        /// Claude Code has no sign-in of any kind (`isSignedOut`, #291).
        case notSignedIn
        /// Answered, but `rate_limits` was null: the binary's own fetch of the
        /// usage endpoint failed (offline, or a sign-in that lapsed). Distinct
        /// from `limitsNotApplicable` because here a retry can succeed.
        case limitsUnavailable
        /// The organization's managed settings force Claude Code's
        /// nonessential traffic off (`ClaudeNonessentialTraffic.isForcedByPolicy`).
        /// Those outrank the probe's `--settings`, so Claude Code cannot read
        /// the quota; it was not started. Changes only with the policy.
        case nonessentialTrafficDisabled

        var rateLimitFailure: RateLimitFetchFailure {
            switch self {
            case .noBinary:
                return .absent
            case .limitsNotApplicable, .nonessentialTrafficDisabled:
                return .notApplicable
            case .notSignedIn:
                return .unauthorized
            case let .allCandidatesFailed(underlying):
                return (underlying as? any RateLimitFetchError)?.rateLimitFailure ?? .transient
            case .launchFailed, .timedOut, .noResponse, .limitsUnavailable:
                return .transient
            }
        }

        /// The card's fixed reason. With several candidates this is the last
        /// one tried (the same error `fetch` keeps); the launch error's text is
        /// never shown.
        var liveFailure: ProviderRateLimit.LiveFailure? {
            switch self {
            case .noBinary: return .claudeBinaryNotFound
            case .launchFailed: return .claudeLaunchFailed
            case .timedOut: return .claudeTimedOut
            case .noResponse: return .claudeNoResponse
            case .limitsUnavailable: return .claudeNoWindows
            case .notSignedIn: return .credentialsNotFound
            case .limitsNotApplicable, .nonessentialTrafficDisabled: return nil
            case let .allCandidatesFailed(underlying):
                // Anything else `run` can throw is a failed write to the
                // child's stdin: it stopped reading before answering.
                return (underlying as? any RateLimitFetchError)?.liveFailure ?? .claudeNoResponse
            }
        }
    }

    /// Overall budget for one refresh, shared by every discovered binary.
    /// Measured runs land at 2.3–3.0s; a broken executable gets a smaller
    /// per-candidate slice so the next fallback can still be tried without
    /// multiplying the card's loading time by the number of installations.
    private static let timeout: TimeInterval = 25
    private static let candidateTimeout: TimeInterval = 8

    // MARK: - Entry point

    /// Try each discovered binary in order until one answers. Runs entirely off
    /// the main actor; honors task cancellation (switched off mid-probe) by
    /// terminating the child process. Starts nothing when the organization's
    /// policy forces Claude Code's nonessential traffic off.
    static func fetch(now: Date = Date()) async throws -> ProviderRateLimit {
        if ClaudeNonessentialTraffic.isForcedByPolicy() {
            throw ProbeError.nonessentialTrafficDisabled
        }
        let candidates = discoverBinaries()
        // Claude Code reads proxy variables, never system settings: hand it
        // the system proxy for Anthropic's hosts (`SystemProxy`), through a
        // relay for this probe alone when that proxy is SOCKS.
        let settings = EgressCheck.claudeSettingsProxyEnvironment(base: ProcessInfo.processInfo.environment)
        let launch = await SystemProxy.claudeLaunch(base: ProcessInfo.processInfo.environment, settings: settings)
        defer { launch.relay?.stop() }
        // Claude Code would reach Anthropic direct with that environment:
        // confirm the egress before it starts with the user's login
        // (`EgressCheck`; throws `EgressCheck.Paused`). Nothing to start,
        // nothing to check.
        if !candidates.isEmpty {
            try await EgressCheck.checkClaude(environment: launch.environment, settingsEnvironment: settings)
        }
        do {
            return try await fetch(
                candidates: candidates, now: now, timeout: timeout, environment: launch.environment
            )
        } catch {
            throw naming(error, environment: launch.environment.merging(settings) { _, setting in setting })
        }
    }

    /// The error to report (#317): Claude Code that gave no answer while it had
    /// only the closed local port to reach Anthropic was left without a route.
    /// `environment` is the one it was started with, under the proxy keys of
    /// its own `settings.json`. Every other reason (not installed, would not
    /// start, no plan limits) stays.
    static func naming(_ error: any Error, environment: [String: String]) -> any Error {
        switch (error as? ProbeError)?.liveFailure {
        case .claudeTimedOut, .claudeNoResponse, .claudeNoWindows:
            let closed = SystemProxy.claudeHosts.allSatisfy { SystemProxy.failsClosed(environment, host: $0) }
            return closed ? SystemProxy.Unresolved(underlying: error) : error
        default:
            return error
        }
    }

    /// Injectable entry point for lifecycle tests. `timeout` is an overall
    /// monotonic budget, not a fresh allowance for every candidate.
    static func fetch(
        candidates: [Binary],
        now: Date = Date(),
        timeout: TimeInterval,
        attemptLog lastAttempts: AttemptLogStore = Self.lastAttempts,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws -> ProviderRateLimit {
        let recorder = AttemptRecorder()
        guard !candidates.isEmpty else {
            lastAttempts.store(recorder, untried: 0)
            throw ProbeError.noBinary
        }

        let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
        var lastError: Error = ProbeError.noResponse
        var untried = 0
        // A cancelled refresh (switched off) keeps the previous completed
        // record instead of replacing it with a half-run one.
        func finish() { lastAttempts.store(recorder, untried: untried) }
        for (index, candidate) in candidates.enumerated() {
            try Task.checkCancellation()
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else {
                lastError = ProbeError.timedOut
                untried = candidates.count - index
                break
            }
            let slot = recorder.begin(candidate)
            do {
                let reply = try await run(
                    candidate: candidate,
                    timeout: min(candidateTimeout, remaining),
                    recorder: recorder,
                    slot: slot,
                    environment: environment
                )
                guard let payload = try? JSONSerialization.jsonObject(with: reply.usage) as? [String: Any] else {
                    throw ProbeError.noResponse
                }
                if limitsAreNotApplicable(payload) {
                    throw reply.isSignedOut ? ProbeError.notSignedIn : ProbeError.limitsNotApplicable
                }
                guard var snapshot = parse(
                    payload, initializeSubscriptionType: reply.initializeSubscriptionType, now: now
                ) else {
                    // Either `rate_limits` was null (the binary's own fetch of
                    // the usage endpoint failed — retryable) or the payload
                    // drifted. Another binary won't parse it differently, but a
                    // cache fallback still beats an error card.
                    throw ProbeError.limitsUnavailable
                }
                snapshot.claudeAccountScope = reply.accountScope
                debugLog("[rate-limit] claude probe ok via \(candidate.label)")
                recorder.update(slot) { $0.outcome = .ok }
                finish()
                return snapshot
            } catch is CancellationError {
                throw CancellationError()
            } catch ProbeError.limitsNotApplicable {
                // Definitive answer, not a candidate failure: this account has
                // no plan limits at all. Don't retry with another binary.
                recorder.update(slot) { $0.outcome = .notApplicable }
                finish()
                throw ProbeError.limitsNotApplicable
            } catch ProbeError.notSignedIn {
                // Definitive too: every binary reads the same sign-in.
                recorder.update(slot) { $0.outcome = .failed(.credentialsNotFound) }
                finish()
                throw ProbeError.notSignedIn
            } catch {
                debugLog("[rate-limit] claude probe via \(candidate.label) failed: \(error)")
                let reason = (error as? ProbeError)?.liveFailure ?? .claudeNoResponse
                recorder.update(slot) { $0.outcome = .failed(reason) }
                lastError = error
            }
        }
        finish()
        throw ProbeError.allCandidatesFailed(lastError)
    }

    // MARK: - Attempt record (diagnostics)

    /// What one candidate did during the latest completed probe. Typed fields
    /// only: a fixed path template (never the real path), step timings, the
    /// fixed reason and the exit status — no stdout/stderr. Shown only in the
    /// diagnostic summary the user copies from Settings.
    struct CandidateAttempt: Equatable, Sendable {
        enum Outcome: Equatable, Sendable {
            case pending
            case ok
            case notApplicable
            case failed(ProviderRateLimit.LiveFailure)
        }

        enum Exit: Equatable, Sendable {
            case code(Int32)
            case signal(Int32)
        }

        var template: String
        var kind: Kind
        var initializeSeconds: TimeInterval?
        var usageSeconds: TimeInterval?
        var outcome: Outcome = .pending
        /// Filled when the process exits, which may be just after `fetch`
        /// returned; nil when it never launched.
        var exit: Exit?
    }

    struct AttemptLog: Equatable, Sendable {
        var finishedAt: Date
        var attempts: [CandidateAttempt]
        /// Candidates skipped because the shared 25s budget ran out.
        var untriedCount: Int
    }

    /// The latest completed probe, if any ran since launch. Memory only.
    static func lastAttemptLog() -> AttemptLog? {
        lastAttempts.snapshot()
    }

    static let lastAttempts = AttemptLogStore()

    final class AttemptRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var attempts: [CandidateAttempt] = []

        func begin(_ candidate: Binary) -> Int {
            lock.withLock {
                attempts.append(CandidateAttempt(
                    template: candidate.template ?? "VIBE_USAGE_CLAUDE_BIN 指定的程序",
                    kind: candidate.kind
                ))
                return attempts.count - 1
            }
        }

        func update(_ slot: Int, _ body: (inout CandidateAttempt) -> Void) {
            lock.withLock {
                guard attempts.indices.contains(slot) else { return }
                body(&attempts[slot])
            }
        }

        func snapshot() -> [CandidateAttempt] { lock.withLock { attempts } }
    }

    /// Holds the latest completed probe's record. One shared instance backs
    /// the app; tests pass their own so parallel probes cannot interleave.
    final class AttemptLogStore: @unchecked Sendable {
        private let lock = NSLock()
        private var recorder: AttemptRecorder?
        private var finishedAt = Date.distantPast
        private var untried = 0

        func store(_ recorder: AttemptRecorder, untried: Int) {
            lock.withLock {
                self.recorder = recorder
                self.finishedAt = Date()
                self.untried = untried
            }
        }

        func snapshot() -> AttemptLog? {
            let (recorder, finishedAt, untried) = lock.withLock { (self.recorder, self.finishedAt, self.untried) }
            guard let recorder else { return nil }
            return AttemptLog(finishedAt: finishedAt, attempts: recorder.snapshot(), untriedCount: untried)
        }
    }

    /// `claude --version` for each candidate, run only when the user copies a
    /// diagnostic summary. Only a dotted version number is kept.
    static func versions(of candidates: [Binary], timeout: TimeInterval = 5) async -> [URL: String] {
        await withTaskGroup(of: (URL, String?).self) { group in
            for candidate in candidates {
                group.addTask {
                    let output = try? await CLIProcessRunner.run(
                        executable: candidate.url.path,
                        arguments: ["--version"],
                        environment: childEnvironment(),
                        timeout: timeout
                    )
                    guard let output, !output.timedOut, output.exitCode == 0 else {
                        return (candidate.url, nil)
                    }
                    return (candidate.url, versionNumber(in: output.stdout))
                }
            }
            var out: [URL: String] = [:]
            for await (url, version) in group {
                if let version { out[url] = version }
            }
            return out
        }
    }

    static func versionNumber(in text: String) -> String? {
        guard let range = text.range(of: #"[0-9]+(\.[0-9]+){1,3}"#, options: .regularExpression) else {
            return nil
        }
        return String(text[range])
    }

    /// How many `$PATH` directories hold an executable `claude` (duplicates
    /// of one directory counted once). Only the count leaves this function.
    static func pathClaudeCount(
        fileManager: FileManager = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int {
        var seen: Set<String> = []
        for directory in (environment["PATH"] ?? "").split(separator: ":", omittingEmptySubsequences: true) {
            let path = URL(fileURLWithPath: String(directory)).appendingPathComponent("claude")
                .standardizedFileURL.path
            if fileManager.isExecutableFile(atPath: path) { seen.insert(path) }
        }
        return seen.count
    }

    // MARK: - Binary discovery

    struct Binary: Equatable, Sendable {
        var url: URL
        var kind: Kind
        /// Human-readable origin, for debug logs and the opt-in live test.
        var label: String
        /// The location as a fixed template for the diagnostic summary
        /// (e.g. `~/.local/bin/claude`, `PATH 第 3 项中的 claude`). Never the
        /// real path: user, folder and project names stay on this Mac.
        var template: String? = nil
    }

    enum Kind: Equatable, Sendable {
        /// A standalone Claude Code install the user manages.
        case cli
        /// The copy Claude Desktop ships and updates itself.
        case desktop
        case override
    }

    /// Preference order:
    ///
    /// 1. `VIBE_USAGE_CLAUDE_BIN` — escape hatch for debugging / odd installs.
    /// 2. The standard CLI install locations.
    /// 3. The copy Claude Desktop manages — reached only when no CLI is
    ///    installed, which is exactly the case this probe was added to support.
    ///    Keeping it last means machines that already have a CLI keep using it,
    ///    and the Desktop bundle stays a fallback rather than a new default.
    ///
    /// Each candidate is tried in turn by `fetch`, so a stale or broken entry
    /// costs one failed launch rather than the whole feature.
    static func discoverBinaries(
        fileManager: FileManager = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [Binary] {
        var out: [Binary] = []

        func append(_ url: URL, _ kind: Kind, _ label: String, _ template: String) {
            guard fileManager.isExecutableFile(atPath: url.path) else { return }
            guard !out.contains(where: { $0.url == url }) else { return }
            out.append(Binary(url: url, kind: kind, label: label, template: template))
        }

        if let override = environment["VIBE_USAGE_CLAUDE_BIN"], !override.isEmpty {
            append(
                URL(fileURLWithPath: (override as NSString).expandingTildeInPath),
                .override,
                "自定义路径",
                "VIBE_USAGE_CLAUDE_BIN 指定的程序"
            )
        }

        let home = fileManager.homeDirectoryForCurrentUser
        append(home.appendingPathComponent(".local/bin/claude"), .cli, "Claude Code CLI",
               "~/.local/bin/claude")
        append(home.appendingPathComponent(".claude/local/claude"), .cli, "Claude Code CLI",
               "~/.claude/local/claude")
        for path in ["/opt/homebrew/bin/claude", "/usr/local/bin/claude"] {
            append(URL(fileURLWithPath: path), .cli, "Claude Code CLI", path)
        }
        // Version-manager installs (nvm / fnm / volta / asdf shims) live only on
        // the user's PATH. `QuotaProductRegistry` already treats a PATH `claude`
        // as "installed", so skipping it here left Settings reporting 已检测
        // while the probe could never find the binary — Anthropic's own
        // installer and Homebrew both go on PATH too.
        for (index, directory) in (environment["PATH"] ?? "")
            .split(separator: ":", omittingEmptySubsequences: true).enumerated() {
            append(URL(fileURLWithPath: String(directory)).appendingPathComponent("claude"),
                .cli, "Claude Code CLI", "PATH 第 \(index + 1) 项中的 claude")
        }

        for bundled in desktopBundledBinaries(fileManager: fileManager, home: home) {
            append(bundled.url, .desktop, bundled.label, bundled.template ?? "Claude 桌面端内置")
        }

        return out
    }

    /// Which install the next probe will actually use, or nil when Claude Code
    /// is nowhere to be found. `.desktop` means the machine has Claude Desktop
    /// but no CLI. (Settings used to call that case out; the source column was
    /// removed on 2026-11-20.)
    static func primarySourceKind(
        fileManager: FileManager = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Kind? {
        discoverBinaries(fileManager: fileManager, environment: environment).first?.kind
    }

    /// Claude Desktop keeps its Claude Code copy under a version directory that
    /// changes on every app update, so the path has to be resolved by listing
    /// rather than hardcoding. Newest version wins; the older layout that put a
    /// binary directly in the app bundle is kept as a fallback.
    private static func desktopBundledBinaries(
        fileManager: FileManager,
        home: URL
    ) -> [Binary] {
        var out: [Binary] = []

        let versionsRoot = home
            .appendingPathComponent("Library/Application Support/Claude/claude-code")
        let versions = (try? fileManager.contentsOfDirectory(
            at: versionsRoot,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []

        for version in versions.sorted(by: { isVersion($0.lastPathComponent, newerThan: $1.lastPathComponent) }) {
            let binary = version.appendingPathComponent("claude.app/Contents/MacOS/claude")
            if fileManager.isExecutableFile(atPath: binary.path) {
                // The directory name is Desktop's version number; anything
                // else is not repeated into the diagnostic template.
                let name = version.lastPathComponent
                let isVersionNumber = name.range(of: #"^[0-9]+(\.[0-9]+)*$"#,
                                                 options: .regularExpression) != nil
                out.append(Binary(
                    url: binary,
                    kind: .desktop,
                    label: "Claude Desktop 内置 \(name)",
                    template: isVersionNumber ? "Claude 桌面端内置 \(name)" : "Claude 桌面端内置"
                ))
                // Old Desktop-managed versions are retained for rollback, but
                // share the same account and protocol. Retrying every retained
                // copy turns one failed refresh into N sequential timeouts.
                break
            }
        }

        let legacy = URL(fileURLWithPath: "/Applications/Claude.app/Contents/Resources/bin/claude")
        if fileManager.isExecutableFile(atPath: legacy.path) {
            out.append(Binary(url: legacy, kind: .desktop, label: "Claude Desktop 内置",
                              template: "Claude 桌面端内置（旧版位置）"))
        }
        return out
    }

    /// Numeric component-wise compare so "2.1.220" sorts above "2.1.9"
    /// (a plain string sort would not).
    static func isVersion(_ lhs: String, newerThan rhs: String) -> Bool {
        let l = lhs.split(separator: ".").map { Int($0) ?? -1 }
        let r = rhs.split(separator: ".").map { Int($0) ?? -1 }
        for i in 0..<max(l.count, r.count) {
            let a = i < l.count ? l[i] : 0
            let b = i < r.count ? r[i] : 0
            if a != b { return a > b }
        }
        return false
    }

    // MARK: - Control protocol

    /// Launch one binary, exchange `initialize` + `get_usage`, return the raw
    /// `response` payload as JSON bytes. Stdout is consumed as an async line
    /// sequence, so cancellation does not depend on the child (or one of its
    /// descendants) closing the pipe. Bytes rather than a parsed dictionary
    /// because `[String: Any]` cannot cross an isolation boundary under strict
    /// concurrency.
    /// `--input-format stream-json` is accepted only in print mode by current
    /// Claude Code releases. Keep the process arguments testable so a future
    /// CLI flag change cannot silently turn every probe into `.noResponse`.
    ///
    /// `--settings` is process-local, in-memory JSON
    /// (`ClaudeNonessentialTraffic.probeSettings`): the nonessential-traffic
    /// master switch cleared — with it on, Claude Code blocks the usage read
    /// itself — and every separate off switch on, so every feature with a
    /// switch of its own stays off (what remains is listed on
    /// `ClaudeNonessentialTraffic`). Claude Code
    /// re-applies `env` from the user's settings files after spawn; flag
    /// settings outrank them. The probe never writes those files, and never
    /// passes `--bare` (it skips the keychain the binary needs to fetch usage).
    static let processArguments = [
        "--print",
        "--safe-mode",
        "--no-session-persistence",
        "--strict-mcp-config",
        "--mcp-config", #"{"mcpServers":{}}"#,
        "--tools", "",
        "--output-format", "stream-json",
        "--input-format", "stream-json",
        "--verbose",
        "--settings", ClaudeNonessentialTraffic.probeSettings,
    ]

    /// Body of the `get_usage` control request. `skip_behaviors` is
    /// load-bearing: without it Claude Code first scans every local transcript
    /// touched in the last seven days to build the `/usage` "what's
    /// contributing" analysis (`behaviors`) and answers only once that scan is
    /// done. The card never reads `behaviors`, and Claude Code documents the
    /// flag for exactly this caller (a usage meter); the quota fields come from
    /// the same code path either way. Claude Code 2.1.299–2.1.311 kept growing
    /// that analysis; on heavy accounts the scan alone can outlast
    /// `candidateTimeout`, which leaves every probe timing out and the card on
    /// the disk cache: stale numbers and no plan badge (issue #57). Computed
    /// rather than stored because `[String: Any]` is not `Sendable`.
    static var usageRequest: [String: Any] {
        ["subtype": "get_usage", "skip_behaviors": true]
    }

    private typealias UsageReply = (
        usage: Data, accountScope: ClaudeQuotaAccountScope?, initializeSubscriptionType: String?, isSignedOut: Bool
    )

    private static func run(
        candidate: Binary,
        timeout: TimeInterval,
        recorder: AttemptRecorder,
        slot: Int,
        environment: [String: String]
    ) async throws -> UsageReply {
        let process = Process()
        process.executableURL = candidate.url
        process.arguments = processArguments
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.environment = childEnvironment(base: environment)

        let stdin = makeRequestPipe()
        let stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        // Discard stderr rather than piping it: nothing reads it, and an
        // unread pipe that fills up would block the child mid-response.
        process.standardError = FileHandle.nullDevice
        // Exit status for the diagnostic record; it may arrive after this
        // function returned, which is fine — the record is read later.
        process.terminationHandler = { finished in
            let exit: CandidateAttempt.Exit = finished.terminationReason == .uncaughtSignal
                ? .signal(finished.terminationStatus)
                : .code(finished.terminationStatus)
            recorder.update(slot) { $0.exit = exit }
        }

        do {
            try process.run()
        } catch {
            throw ProbeError.launchFailed(error.localizedDescription)
        }
        let launchedAt = ProcessInfo.processInfo.systemUptime
        let control = ProcessControl()
        control.register(process)
        defer {
            control.unregister(process)
            if process.isRunning {
                process.terminate()
            }
        }

        let timeoutNanoseconds = UInt64(max(0, timeout) * 1_000_000_000)
        return try await withTaskCancellationHandler {
            do {
                let data = try await withThrowingTaskGroup(
                    of: UsageReply.self,
                    returning: UsageReply.self
                ) { group in
                    group.addTask {
                        try await exchange(
                            stdin: stdin.fileHandleForWriting,
                            stdout: stdout.fileHandleForReading
                        ) { step in
                            let elapsed = ProcessInfo.processInfo.systemUptime - launchedAt
                            recorder.update(slot) { attempt in
                                switch step {
                                case .initialized:
                                    attempt.initializeSeconds = elapsed
                                case .answered:
                                    attempt.usageSeconds = elapsed - (attempt.initializeSeconds ?? 0)
                                }
                            }
                        }
                    }
                    group.addTask {
                        try await Task.sleep(nanoseconds: timeoutNanoseconds)
                        throw ProbeError.timedOut
                    }
                    defer { group.cancelAll() }
                    do {
                        guard let first = try await group.next() else {
                            throw ProbeError.noResponse
                        }
                        return first
                    } catch ProbeError.timedOut {
                        // Stopping the child closes stdout. Select the timeout first
                        // so the resulting EOF cannot win the race as noResponse.
                        control.stop()
                        throw ProbeError.timedOut
                    }
                }
                try Task.checkCancellation()
                return data
            } catch {
                // Preserve cancellation as the public result so `fetch` never
                // moves on to another candidate after the card was switched off.
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            control.stop()
        }
    }

    /// The pipe the probe writes requests into. Its write end is marked
    /// `F_SETNOSIGPIPE` (macOS): a child that exits before reading — Claude
    /// Code rejecting its flags at startup, or a child the deadline already
    /// killed before the request task got scheduled — makes the write fail
    /// with `EPIPE` instead of raising SIGPIPE, whose default action would
    /// terminate the whole app. Scoped to this descriptor rather than
    /// ignoring SIGPIPE process-wide.
    static func makeRequestPipe() -> Pipe {
        let pipe = Pipe()
        _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        return pipe
    }

    enum ExchangeStep: Sendable { case initialized, answered }

    private static func exchange(
        stdin: FileHandle,
        stdout: FileHandle,
        onStep: @Sendable (ExchangeStep) -> Void = { _ in }
    ) async throws -> UsageReply {
        func send(_ object: [String: Any]) throws {
            guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
            do {
                try stdin.write(contentsOf: data + Data("\n".utf8))
            } catch {
                // The child is no longer reading: it never answered.
                throw ProbeError.noResponse
            }
        }

        try send([
            "type": "control_request",
            "request_id": "vibe-init",
            "request": ["subtype": "initialize"],
        ])

        var sentUsageRequest = false
        var accountScope: ClaudeQuotaAccountScope?
        var initializeSubscriptionType: String?
        var isSignedOut = false
        func handleLine(_ line: Data) throws -> UsageReply? {
            try Task.checkCancellation()
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  object["type"] as? String == "control_response",
                  let response = object["response"] as? [String: Any]
            else { return nil }

            switch response["request_id"] as? String {
            case "vibe-init" where !sentUsageRequest:
                if response["subtype"] as? String == "success",
                   let info = response["response"] as? [String: Any],
                   let account = info["account"] as? [String: Any] {
                    accountScope = ClaudeQuotaAccountScope(email: account["email"] as? String,
                                                          organization: account["organization"] as? String)
                    initializeSubscriptionType = account["subscriptionType"] as? String
                    isSignedOut = Self.isSignedOut(account)
                }
                onStep(.initialized)
                sentUsageRequest = true
                try send([
                    "type": "control_request",
                    "request_id": "vibe-usage",
                    "request": usageRequest,
                ])
            case "vibe-usage":
                onStep(.answered)
                // Close stdin so the binary shuts down on its own (exit 0)
                // instead of being terminated by the deferred cleanup.
                try? stdin.close()
                guard response["subtype"] as? String == "success",
                      let payload = response["response"] as? [String: Any],
                      let data = try? JSONSerialization.data(withJSONObject: payload)
                else {
                    throw ProbeError.noResponse
                }
                return (data, accountScope, initializeSubscriptionType, isSignedOut)
            default:
                break
            }
            return nil
        }

        // FileHandle.bytes can block in a pipe read until the last writer closes.
        // Deliver readable chunks through a stream whose next() is cancellable.
        let chunks = AsyncStream<Data> { continuation in
            stdout.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    continuation.finish()
                } else {
                    continuation.yield(chunk)
                }
            }
        }
        defer { stdout.readabilityHandler = nil }

        var pending = Data()
        for await chunk in chunks {
            pending.append(chunk)
            while let newline = pending.firstIndex(of: 0x0A) {
                if let reply = try handleLine(pending[..<newline]) { return reply }
                pending.removeSubrange(...newline)
            }
        }

        try Task.checkCancellation()
        // A final JSON reply can end at EOF without a newline.
        if !pending.isEmpty, let reply = try handleLine(pending) { return reply }
        throw ProbeError.noResponse
    }

    /// Bridges structured-concurrency cancellation to Foundation `Process`.
    /// Async pipe iteration handles the read side; this controller makes sure
    /// the immediate Claude process also receives termination promptly.
    private final class ProcessControl: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var isStopped = false

        func register(_ process: Process) {
            lock.lock()
            let shouldStop = isStopped
            if !shouldStop { self.process = process }
            lock.unlock()

            if shouldStop, process.isRunning { process.terminate() }
        }

        func unregister(_ process: Process) {
            lock.lock()
            if self.process === process { self.process = nil }
            lock.unlock()
        }

        func stop() {
            lock.lock()
            isStopped = true
            let process = self.process
            lock.unlock()

            if let process, process.isRunning { process.terminate() }
        }
    }

    /// The app inherits whatever launched it. Before handing that to the child:
    ///
    /// - the session markers Claude Code exports into its own child processes
    ///   are scrubbed, since they would make the probe look like a nested
    ///   session;
    /// - the nonessential-traffic master switch is removed and the separate
    ///   off switches are set (`ClaudeNonessentialTraffic.quietEnvironment`;
    ///   `--settings` carries the same set past the user's settings files).
    ///
    /// `CLAUDE_CONFIG_DIR` is deliberately preserved: users who relocate
    /// `~/.claude` need the probe to read the same profile they use.
    static func childEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var env = base
        for key in [
            "CLAUDECODE",
            "CLAUDE_CODE_ENTRYPOINT",
            "CLAUDE_CODE_SESSION_ID",
            "CLAUDE_CODE_CHILD_SESSION",
            "CLAUDE_PID",
        ] {
            env.removeValue(forKey: key)
        }
        for (key, value) in ClaudeNonessentialTraffic.quietEnvironment {
            if value.isEmpty {
                env.removeValue(forKey: key)
            } else {
                env[key] = value
            }
        }
        // A GUI app launched from Finder gets a minimal PATH; the binary itself
        // is self-contained but may shell out for git metadata.
        let base = "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = env["PATH"].map { "\($0):\(base)" } ?? base
        return env
    }

    // MARK: - Response parsing

    static let fiveHourDuration: TimeInterval = 5 * 3600
    static let sevenDayDuration: TimeInterval = 7 * 86_400

    /// Map a `get_usage` response onto `ProviderRateLimit`.
    ///
    /// Throws for the two "no numbers" cases so the coordinator can tell a
    /// permanent condition (API-key session) from a retryable one (the binary
    /// could not reach the usage endpoint), and returns nil only when the
    /// payload is shaped in a way we don't recognize.
    static func parse(
        _ payload: [String: Any],
        initializeSubscriptionType: String? = nil,
        now: Date = Date()
    ) -> ProviderRateLimit? {
        let limits = payload["rate_limits"] as? [String: Any]

        var fiveHour: RateLimitWindow?
        var sevenDay: RateLimitWindow?
        var opus: RateLimitWindow?
        var sonnet: RateLimitWindow?
        if let limits {
            fiveHour = window(limits["five_hour"], duration: fiveHourDuration, now: now)
            sevenDay = window(limits["seven_day"], duration: sevenDayDuration, now: now)
            opus = window(limits["seven_day_opus"], duration: sevenDayDuration, now: now)
            sonnet = window(limits["seven_day_sonnet"], duration: sevenDayDuration, now: now)
        }

        guard fiveHour != nil || sevenDay != nil else { return nil }

        return ProviderRateLimit(
            provider: .claudeCode,
            modelScopedMeters: modelScopedMeters(limits?["limits"]),
            hasClaudeLimits: limits?["limits"] != nil,
            fiveHour: fiveHour,
            sevenDay: sevenDay,
            sevenDayOpus: opus,
            sevenDaySonnet: sonnet,
            extraUsage: extraUsage(limits?["extra_usage"]),
            planLabel: planLabel(payload["subscription_type"] as? String,
                                 initializeSubscriptionType: initializeSubscriptionType),
            status: .ok,
            fetchedAt: now,
            // The binary fetched this from the server just now, so the numbers
            // are current — no 「数据截至」 note for the live path.
            dataAsOf: now,
            source: .live
        )
    }

    /// True when the payload proves plan limits don't apply to this account
    /// (API key, Bedrock, Vertex). Checked before `parse` so a permanent
    /// condition isn't retried against every candidate binary.
    static func limitsAreNotApplicable(_ payload: [String: Any]) -> Bool {
        payload["rate_limits_available"] as? Bool == false
    }

    /// Whether the `initialize` reply's `account` says Claude Code has no
    /// sign-in at all: no token of any source, no API key, and Anthropic
    /// itself as the provider. Measured on Claude Code 2.1.332 and 2.1.354
    /// (2026-12-23): `rate_limits_available` is false for this as well as for
    /// a token, an API key, `apiKeyHelper` and Bedrock, each of which differs
    /// here; a subscription sign-in, lapsed too, has no `tokenSource`. An
    /// older Claude Code that does not report these stays `limitsNotApplicable`.
    static func isSignedOut(_ account: [String: Any]) -> Bool {
        account["tokenSource"] as? String == "none" && account["apiKeySource"] == nil
            && account["apiProvider"] as? String == "firstParty"
    }

    static func modelScopedMeters(_ raw: Any?) -> [RateLimitMeter] {
        (raw as? [Any] ?? []).compactMap { entry in
            guard let row = entry as? [String: Any], row["group"] as? String == "weekly",
                  let scope = row["scope"] as? [String: Any],
                  let model = scope["model"] as? [String: Any],
                  let name = (model["display_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty, let used = number(row["percent"]) else { return nil }
            let reset = row["resets_at"]
            let resetsAt: Date?
            if let seconds = number(reset) {
                resetsAt = Date(timeIntervalSince1970: seconds)
            } else {
                resetsAt = (reset as? String).flatMap(parseISO8601)
            }
            return RateLimitMeter(id: name, label: name, window: RateLimitWindow(
                utilization: used, resetsAt: resetsAt, windowDuration: sevenDayDuration))
        }
    }

    /// `{ utilization: 0-100, resets_at: ISO-8601 }`. A window whose reset has
    /// already passed keeps its percentage but loses `windowDuration`, so the
    /// elapsed-time bar can't render a confidently wrong 100% — same rule the
    /// statusline reader used.
    private static func window(_ raw: Any?, duration: TimeInterval, now: Date) -> RateLimitWindow? {
        guard let dict = raw as? [String: Any],
              let utilization = number(dict["utilization"])
        else { return nil }

        let resetsAt = (dict["resets_at"] as? String).flatMap(parseISO8601)
        let resetInFuture = (resetsAt.map { $0 > now }) ?? false
        return RateLimitWindow(
            utilization: utilization,
            resetsAt: resetsAt,
            windowDuration: resetInFuture ? duration : nil
        )
    }

    /// The endpoint emits fractional seconds; `ISO8601DateFormatter` needs to be
    /// told about them, and older payloads omit them entirely.
    static func parseISO8601(_ string: String) -> Date? {
        guard !string.isEmpty else { return nil }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return withFraction.date(from: string) ?? ISO8601DateFormatter().date(from: string)
    }

    private static func extraUsage(_ raw: Any?) -> ExtraUsage? {
        guard let dict = raw as? [String: Any],
              let enabled = dict["is_enabled"] as? Bool
        else { return nil }
        // Credits are reported in minor units of the account currency.
        let used = number(dict["used_credits"]) ?? 0
        let limit = number(dict["monthly_limit"]) ?? 0
        return ExtraUsage(isEnabled: enabled, spend: used / 100, limit: limit / 100)
    }

    /// Percentages arrive as whole numbers (`16`) as often as fractions
    /// (`16.4`), and `as? Double` fails outright on an integer-typed value.
    /// Going through `NSNumber` accepts either without caring how the server
    /// happened to encode it.
    static func number(_ raw: Any?) -> Double? {
        (raw as? NSNumber)?.doubleValue
    }

    /// `"pro"` / `"max"` / `"team"` → the capitalization users see on the
    /// billing page, matching how Codex plan labels are formatted.
    ///
    /// `get_usage` can report `"max"` for Ultra. Claude Code's display name
    /// in the same session's `initialize` reply distinguishes Ultra from Max.
    /// Quota windows only describe the available limits.
    private static func planLabel(_ raw: String?, initializeSubscriptionType: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        switch raw.lowercased() {
        case "pro": return "Pro"
        case "max":
            let displayName = initializeSubscriptionType?.trimmingCharacters(in: .whitespacesAndNewlines)
            return displayName?.lowercased() == "claude ultra" ? "Ultra" : "Max"
        case "ultra": return "Ultra"
        case "team": return "Team"
        case "enterprise": return "Enterprise"
        case "free": return "Free"
        default: return raw.prefix(1).uppercased() + raw.dropFirst()
        }
    }
}
