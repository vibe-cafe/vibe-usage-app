import Foundation
import Testing
@testable import VibeUsage

struct ClaudeUsageProbeTests {

    /// Claude Code 2.1.246 rejects stream-json stdin unless print mode is
    /// explicit. Without this flag the process exits before `initialize`, and
    /// the app silently loses the Claude quota card.
    @Test
    func streamJSONProbeRunsInPrintMode() {
        #expect(ClaudeUsageProbe.processArguments == [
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
        ])
        #expect(!ClaudeUsageProbe.processArguments.contains("--bare"))
    }

    /// Network-privacy principle, rules 4 and 6: the user's nonessential-
    /// traffic switch would block the usage read itself, so the probe clears
    /// only that master switch for its own process and turns every separate
    /// off switch on — in the environment and, past the user's settings
    /// files, in `--settings`.
    @Test
    func probeClearsTheMasterSwitchAndPassesTheSeparateSwitches() throws {
        let arguments = ClaudeUsageProbe.processArguments
        let index = try #require(arguments.firstIndex(of: "--settings"))
        #expect(arguments[index + 1] == ClaudeNonessentialTraffic.probeSettings)

        let env = ClaudeUsageProbe.childEnvironment(base: [
            "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
            "DISABLE_TELEMETRY": "",
            "CLAUDE_CONFIG_DIR": "/tmp/claude-profile",
            "CLAUDECODE": "1",
            "CLAUDE_CODE_ENTRYPOINT": "cli",
            "CLAUDE_CODE_SESSION_ID": "s",
            "CLAUDE_CODE_CHILD_SESSION": "1",
            "CLAUDE_PID": "42",
            "PATH": "/custom/bin",
        ])
        #expect(env["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] == nil)
        for (key, value) in ClaudeNonessentialTraffic.quietEnvironment where !value.isEmpty {
            #expect(env[key] == value, "\(key)")
        }
        #expect(env["CLAUDE_CONFIG_DIR"] == "/tmp/claude-profile")
        // Session markers go: they would make the probe a nested session.
        for marker in ["CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_SESSION_ID",
                       "CLAUDE_CODE_CHILD_SESSION", "CLAUDE_PID"] {
            #expect(env[marker] == nil)
        }
        #expect(env["PATH"]?.hasPrefix("/custom/bin:") == true)
    }

    /// Issue #57: without `skip_behaviors`, Claude Code scans the last seven
    /// days of local transcripts before it answers `get_usage`. On heavy
    /// accounts that scan alone outlasted the per-candidate budget, so every
    /// probe timed out and the card stayed on the cache without a plan badge.
    @Test
    func usageRequestSkipsTheTranscriptScan() throws {
        let request = ClaudeUsageProbe.usageRequest
        #expect(Set(request.keys) == ["subtype", "skip_behaviors"])
        #expect(request["subtype"] as? String == "get_usage")
        #expect(request["skip_behaviors"] as? Bool == true)

        // Claude Code rejects a non-boolean value, so it must serialize as a
        // JSON `true`, not `1`.
        let data = try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys])
        #expect(String(decoding: data, as: UTF8.self) == #"{"skip_behaviors":true,"subtype":"get_usage"}"#)
    }

    /// With `skip_behaviors` the reply carries `behaviors: null`; the quota
    /// windows and the plan come from the same fields as before.
    @Test
    func replyWithoutBehaviorsKeepsWindowsAndPlan() throws {
        var live = payload(subscriptionType: "max")
        live["behaviors"] = NSNull()

        let snapshot = try #require(ClaudeUsageProbe.parse(live, now: now))
        #expect(snapshot.status == .ok)
        #expect(snapshot.fiveHour?.utilization == 33)
        #expect(snapshot.sevenDay?.utilization == 16)
        #expect(snapshot.planLabel == "Max")
    }

    /// A weekly window is sufficient for a subscription answer, and its
    /// presence alone provides no tier distinction.
    @Test
    func weeklyOnlyPlanParsesWithoutAFiveHourWindow() throws {
        var live = payload(subscriptionType: "max")
        var limits = try #require(live["rate_limits"] as? [String: Any])
        limits["five_hour"] = NSNull()
        live["rate_limits"] = limits

        #expect(!ClaudeUsageProbe.limitsAreNotApplicable(live))
        let snapshot = try #require(ClaudeUsageProbe.parse(live, now: now))
        #expect(snapshot.status == .ok)
        #expect(snapshot.fiveHour == nil)
        #expect(snapshot.sevenDay?.utilization == 16)
        #expect(snapshot.sevenDay?.windowDuration == ClaudeUsageProbe.sevenDayDuration)
        #expect(snapshot.planLabel == "Max")
    }

    @Test
    func planLabelsUseBillingPageCapitalization() throws {
        for (raw, label) in [("pro", "Pro"), ("max", "Max"), ("ultra", "Ultra"), ("team", "Team")] {
            let snapshot = try #require(ClaudeUsageProbe.parse(payload(subscriptionType: raw), now: now))
            #expect(snapshot.planLabel == label)
        }
    }

    @Test(arguments: [
        ("max", "Claude Ultra", true, "Ultra"),
        ("max", " \tcLaUdE uLtRa\n", false, "Ultra"),
        ("max", "Claude Max", false, "Max"),
        ("max", nil, false, "Max"),
        ("max", "Claude Ultra Max", false, "Max"),
        ("ultra", "Claude Max", true, "Ultra"),
        ("pro", "Claude Ultra", true, "Pro"),
    ] as [(String, String?, Bool, String)])
    func stdioPlanBadgeUsesTheInitializeReply(
        usageType: String, initializeType: String?, hasFiveHour: Bool, expectedBadge: String
    ) async throws {
        var usage = payload(subscriptionType: usageType)
        if !hasFiveHour {
            var limits = try #require(usage["rate_limits"] as? [String: Any])
            limits["five_hour"] = NSNull()
            usage["rate_limits"] = limits
        }
        var expected = try #require(ClaudeUsageProbe.parse(usage, now: now))
        expected.planLabel = expectedBadge

        func reply(id: String, payload: [String: Any]) throws -> String {
            let data = try JSONSerialization.data(withJSONObject: [
                "type": "control_response",
                "response": ["request_id": id, "subtype": "success", "response": payload],
            ])
            return String(decoding: data, as: UTF8.self)
        }
        var account: [String: String] = [:]
        account["subscriptionType"] = initializeType
        let initReply = try reply(id: "vibe-init", payload: ["account": account])
        let usageReply = try reply(id: "vibe-usage", payload: usage)

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-plan-badge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let binary = directory.appendingPathComponent("stdio-fixture")
        let script = """
            #!/bin/sh
            IFS= read -r line || exit 1
            printf '%s\\n' '\(initReply)'
            IFS= read -r line || exit 1
            printf '%s\\n' '\(usageReply)'
            """
        try Data(script.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)

        let snapshot = try await ClaudeUsageProbe.fetch(
            candidates: [.init(url: binary, kind: .override, label: "badge fixture")],
            now: now, timeout: 5, attemptLog: .init(), environment: [:]
        )
        #expect(snapshot.planLabel == expectedBadge)
        // The rest of the snapshot, including every quota row, matches the
        // same get_usage payload parsed without the initialize reply.
        #expect(snapshot == expected)
    }

    /// Verbatim shape of a real `get_usage` control response (trimmed to the
    /// fields we read), so schema drift in the binary shows up as a test failure
    /// rather than a silently empty card.
    private func payload(
        fiveHourUtilization: Double = 33,
        fiveHourResetsAt: String = "2026-07-28T05:20:00.420021+00:00",
        subscriptionType: String = "pro",
        limitsAvailable: Bool = true
    ) -> [String: Any] {
        [
            "session": ["total_cost_usd": 0],
            "subscription_type": subscriptionType,
            "rate_limits_available": limitsAvailable,
            "rate_limits": [
                "five_hour": [
                    "utilization": fiveHourUtilization,
                    "resets_at": fiveHourResetsAt,
                ],
                "seven_day": [
                    "utilization": 16,
                    "resets_at": "2026-08-01T20:00:00.420040+00:00",
                ],
                "seven_day_opus": NSNull(),
                "extra_usage": [
                    "is_enabled": true,
                    "monthly_limit": 200_000,
                    "used_credits": 2_500,
                ],
            ],
        ]
    }

    private let now = ISO8601DateFormatter().date(from: "2026-07-28T04:00:00Z")!

    @Test
    func parsesLiveWindowsWithResetTimes() throws {
        let snapshot = try #require(
            ClaudeUsageProbe.parse(payload(), now: now)
        )

        #expect(snapshot.provider == .claudeCode)
        #expect(snapshot.status == .ok)
        #expect(snapshot.planLabel == "Pro")
        #expect(snapshot.fiveHour?.utilization == 33)
        #expect(snapshot.sevenDay?.utilization == 16)
        // A live reading is current by definition — no 「数据截至」 note.
        #expect(snapshot.dataAsOf == now)
    }

    /// The window length is what enables the elapsed-time bar, and it may only
    /// be published when the reset still lies ahead.
    @Test
    func futureResetEnablesTheElapsedTimeBar() throws {
        let snapshot = try #require(ClaudeUsageProbe.parse(payload(), now: now))
        #expect(snapshot.fiveHour?.windowDuration == ClaudeUsageProbe.fiveHourDuration)
        #expect(snapshot.sevenDay?.windowDuration == ClaudeUsageProbe.sevenDayDuration)
    }

    /// A snapshot whose reset has already passed keeps its percentage but must
    /// lose the window length, or the time bar would pin to a wrong 100%.
    @Test
    func alreadyResetWindowDropsItsDurationButKeepsUtilization() throws {
        let stale = payload(fiveHourResetsAt: "2026-07-28T03:00:00Z")
        let snapshot = try #require(ClaudeUsageProbe.parse(stale, now: now))

        #expect(snapshot.fiveHour?.utilization == 33)
        #expect(snapshot.fiveHour?.windowDuration == nil)
    }

    @Test
    func extraUsageCreditsAreConvertedFromMinorUnits() throws {
        let snapshot = try #require(ClaudeUsageProbe.parse(payload(), now: now))
        #expect(snapshot.extraUsage?.isEnabled == true)
        #expect(snapshot.extraUsage?.spend == 25)
        #expect(snapshot.extraUsage?.limit == 2_000)
    }

    /// API key / Bedrock / Vertex sessions: plan limits genuinely do not apply.
    /// This is a permanent answer, and must be distinguishable from a failed
    /// fetch so the coordinator doesn't keep retrying it.
    @Test
    func apiKeySessionsAreReportedAsNotApplicable() {
        let apiKeySession: [String: Any] = [
            "subscription_type": NSNull(),
            "rate_limits_available": false,
            "rate_limits": NSNull(),
        ]
        #expect(ClaudeUsageProbe.limitsAreNotApplicable(apiKeySession))
        #expect(!ClaudeUsageProbe.limitsAreNotApplicable(payload()))
    }

    /// #291: only a Claude Code with no sign-in of any kind is signed out. The
    /// accounts are what 2.1.332 and 2.1.354 answered, with an empty config
    /// folder, invalid credentials and no network.
    @Test(arguments: [
        (#"{"tokenSource":"none","apiProvider":"firstParty"}"#, true),
        (#"{"tokenSource":"none","apiKeySource":"ANTHROPIC_API_KEY","apiProvider":"firstParty"}"#, false),
        (#"{"tokenSource":"ANTHROPIC_AUTH_TOKEN","apiProvider":"firstParty"}"#, false),
        (#"{"tokenSource":"apiKeyHelper","apiKeySource":"apiKeyHelper","apiProvider":"firstParty"}"#, false),
        (#"{"apiProvider":"bedrock"}"#, false),
        // A Claude Code that does not say.
        ("{}", false),
    ])
    func aSignedOutClaudeCodeIsToldApart(account: String, signedOut: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-signed-out-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func answer(_ id: String, _ response: String) -> String {
            "read -r line\necho '{\"type\":\"control_response\",\"response\":{\"request_id\":\"\(id)\",\"subtype\":\"success\",\"response\":\(response)}}'"
        }
        let binary = directory.appendingPathComponent("claude")
        try Data("""
            #!/bin/sh
            \(answer("vibe-init", "{\"account\":\(account)}"))
            \(answer("vibe-usage", #"{"subscription_type":null,"rate_limits_available":false,"rate_limits":null}"#))
            """.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)

        let log = ClaudeUsageProbe.AttemptLogStore()
        let candidate = ClaudeUsageProbe.Binary(url: binary, kind: .override, label: "signed-out fixture")
        let error = await #expect(throws: ClaudeUsageProbe.ProbeError.self) {
            // Every binary reads the same sign-in: the second is not asked.
            _ = try await ClaudeUsageProbe.fetch(
                candidates: [candidate, candidate], timeout: 5, attemptLog: log, environment: [:])
        }
        let failure: RateLimitFetchFailure = signedOut ? .unauthorized : .notApplicable
        let reason: ProviderRateLimit.LiveFailure? = signedOut ? .credentialsNotFound : nil
        let outcome: ClaudeUsageProbe.CandidateAttempt.Outcome = signedOut
            ? .failed(.credentialsNotFound) : .notApplicable
        #expect(error?.rateLimitFailure == failure)
        #expect(error?.liveFailure == reason)
        #expect(log.snapshot()?.attempts.map(\.outcome) == [outcome])
    }

    /// `rate_limits: null` on a subscription account means the binary's own
    /// fetch failed — retryable, and never parsed into an empty ".ok" card.
    @Test
    func nullRateLimitsProducesNoSnapshot() {
        let failedFetch: [String: Any] = [
            "subscription_type": "pro",
            "rate_limits_available": true,
            "rate_limits": NSNull(),
        ]
        #expect(ClaudeUsageProbe.parse(failedFetch, now: now) == nil)
    }

    /// Claude Code 2.1.259 adds extra windows and dollar fields. The card still
    /// only needs `five_hour` / `seven_day`; unknown keys must not drop those.
    @Test @MainActor
    func extraLivePayloadFieldsDoNotDropKnownWindows() throws {
        var live = payload()
        var limits = live["rate_limits"] as? [String: Any] ?? [:]
        limits["limits"] = [["kind": "weekly_scoped", "group": "weekly", "percent": 1,
                             "scope": ["model": ["display_name": "Fable"]]]]
        limits["model_scoped"] = [["display_name": "Fable", "utilization": 1]]
        limits["cinder_cove"] = ["utilization": 0, "resets_at": "2026-08-01T20:00:00Z"]
        limits["five_hour"] = [
            "utilization": 9,
            "resets_at": "2026-07-28T05:20:00.420021+00:00",
            "limit_dollars": NSNull(),
            "used_dollars": NSNull(),
            "remaining_dollars": NSNull(),
            "locked_reason": NSNull(),
        ]
        live["rate_limits"] = limits
        live["behaviors"] = ["day": ["request_count": 1], "week": ["request_count": 2]]

        let snapshot = try #require(ClaudeUsageProbe.parse(live, now: now))
        #expect(snapshot.modelScopedMeters == [
            RateLimitMeter(id: "Fable", label: "Fable", window: RateLimitWindow(
                utilization: 1, windowDuration: 7 * 86_400))
        ])
        #expect(snapshot.meters.isEmpty)
        let classicRows = ProviderCard(snapshot: snapshot).allRows
        #expect(classicRows.map(\.hoverLabel) == ["5h", "7d", "额外"])
        #expect(classicRows.map { $0.liveWindow?.utilization } == [9, 16, 1.25])
        #expect(snapshot.fiveHour?.utilization == 9)
        #expect(snapshot.sevenDay?.utilization == 16)
        #expect(snapshot.status == .ok)
    }

    /// A user-installed CLI must win over the copy bundled inside Claude
    /// Desktop: the Desktop bundle exists to cover machines that have no CLI at
    /// all, and must not quietly take over on machines that do.
    @Test
    func cliIsPreferredAndDesktopBundleIsOnlyAFallback() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClaudeUsageProbeTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let desktop = root
            .appendingPathComponent("Library/Application Support/Claude/claude-code/2.1.219/claude.app/Contents/MacOS")
        let olderDesktop = root
            .appendingPathComponent("Library/Application Support/Claude/claude-code/2.1.9/claude.app/Contents/MacOS")
        let cli = root.appendingPathComponent(".local/bin")
        for dir in [desktop, olderDesktop, cli] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        func makeExecutable(_ url: URL) throws {
            try Data().write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        try makeExecutable(desktop.appendingPathComponent("claude"))
        try makeExecutable(olderDesktop.appendingPathComponent("claude"))
        try makeExecutable(cli.appendingPathComponent("claude"))

        let fileManager = HomeOverridingFileManager(home: root)

        let both = ClaudeUsageProbe.discoverBinaries(fileManager: fileManager, environment: [:])
        #expect(both.map(\.kind) == [.cli, .desktop])
        #expect(ClaudeUsageProbe.primarySourceKind(fileManager: fileManager, environment: [:]) == .cli)

        // Remove the CLI: only then does the Desktop bundle become the source,
        // which is what Settings surfaces as 「数据来源：Claude Desktop」.
        try FileManager.default.removeItem(at: cli.appendingPathComponent("claude"))
        let desktopOnly = ClaudeUsageProbe.discoverBinaries(fileManager: fileManager, environment: [:])
        #expect(desktopOnly.map(\.kind) == [.desktop])
        #expect(
            desktopOnly.first?.url.resolvingSymlinksInPath()
                == desktop.appendingPathComponent("claude").resolvingSymlinksInPath()
        )
        #expect(ClaudeUsageProbe.primarySourceKind(fileManager: fileManager, environment: [:]) == .desktop)
    }

    /// A Claude Code installed by a version manager (nvm / fnm / volta shims) or
    /// by Anthropic's own installer may exist *only* on the user's PATH.
    /// `QuotaProductRegistry` already counts that as installed, so the probe has
    /// to find it too — otherwise Settings says 「已检测」 while the card can
    /// never load (issue #39).
    @Test
    func pathOnlyInstallIsDiscovered() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClaudeUsageProbeTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let shims = root.appendingPathComponent("shims")
        try FileManager.default.createDirectory(at: shims, withIntermediateDirectories: true)
        let binary = shims.appendingPathComponent("claude")
        try Data().write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)

        let environment = ["PATH": "\(shims.path):/usr/bin:/bin"]
        let found = ClaudeUsageProbe.discoverBinaries(
            fileManager: HomeOverridingFileManager(home: root),
            environment: environment
        )
        #expect(found.contains { $0.url.resolvingSymlinksInPath() == binary.resolvingSymlinksInPath() })
        #expect(found.allSatisfy { $0.kind == .cli })
        #expect(ClaudeUsageProbe.primarySourceKind(
            fileManager: HomeOverridingFileManager(home: root),
            environment: environment
        ) == .cli)
    }

    /// The diagnostic summary names each candidate by a fixed template, never
    /// its real path: a PATH entry under a home with a Chinese user name,
    /// spaces and a Claude-encoded project directory shows only its index.
    @Test
    func candidatesCarryTemplatesInsteadOfRealPaths() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("张三 home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cli = root.appendingPathComponent(".local/bin")
        let pathDir = root.appendingPathComponent("My Projects/-Users-张三-Coding-秘密项目/bin")
        let desktop = root.appendingPathComponent(
            "Library/Application Support/Claude/claude-code/2.1.300/claude.app/Contents/MacOS")
        for dir in [cli, pathDir, desktop] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let binary = dir.appendingPathComponent("claude")
            try Data().write(to: binary)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        }

        let found = ClaudeUsageProbe.discoverBinaries(
            fileManager: HomeOverridingFileManager(home: root),
            environment: ["PATH": "/usr/bin:\(pathDir.path):/bin"]
        )

        #expect(found.map(\.template) == [
            "~/.local/bin/claude", "PATH 第 2 项中的 claude", "Claude 桌面端内置 2.1.300",
        ])
        #expect(ClaudeUsageProbe.pathClaudeCount(
            fileManager: HomeOverridingFileManager(home: root),
            environment: ["PATH": "\(pathDir.path):\(pathDir.path)/:/usr/bin"]
        ) == 1)
    }

    /// The latest completed probe keeps a per-candidate record: fixed reason,
    /// step timings and exit status. Synthetic executables only.
    @Test(.timeLimit(.minutes(1)))
    func probeRecordsEachCandidateAttempt() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-attempts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func script(_ name: String, _ body: String) throws -> ClaudeUsageProbe.Binary {
            let url = directory.appendingPathComponent(name)
            try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return ClaudeUsageProbe.Binary(url: url, kind: .cli, label: name, template: "模板-\(name)")
        }
        let initReply = #"{"type":"control_response","response":{"request_id":"vibe-init","subtype":"success","response":{}}}"#
        let ultraInitReply = #"{"type":"control_response","response":{"request_id":"vibe-init","subtype":"success","response":{"account":{"subscriptionType":"Claude Ultra"}}}}"#
        let usageReply = #"{"type":"control_response","response":{"request_id":"vibe-usage","subtype":"success","response":{"rate_limits":{"five_hour":{"utilization":12,"resets_at":"2099-01-01T00:00:00Z"}},"subscription_type":"max"}}}"#
        let hangs = try script("hangs", "while IFS= read -r line; do :; done")
        let silent = try script("silent", "read -r line\necho '\(ultraInitReply)'\nread -r line\nexit 0")
        let answers = try script("answers", "read -r line\necho '\(initReply)'\nread -r line\nprintf '%s' '\(usageReply)'")

        func settledLog(_ store: ClaudeUsageProbe.AttemptLogStore) async throws -> ClaudeUsageProbe.AttemptLog {
            // Exit statuses arrive from the termination handlers.
            var log = try #require(store.snapshot())
            while log.attempts.contains(where: { $0.exit == nil }) {
                try await Task.sleep(for: .milliseconds(20))
                log = try #require(store.snapshot())
            }
            return log
        }

        // A candidate that stops answering is ended by the app's deadline.
        let timedOutStore = ClaudeUsageProbe.AttemptLogStore()
        await #expect(throws: ClaudeUsageProbe.ProbeError.self) {
            _ = try await ClaudeUsageProbe.fetch(
                candidates: [hangs], timeout: 0.5, attemptLog: timedOutStore, environment: [:])
        }
        let timedOut = try await settledLog(timedOutStore).attempts
        #expect(timedOut.count == 1)
        #expect(timedOut.first?.outcome == .failed(.claudeTimedOut))
        #expect(timedOut.first?.initializeSeconds == nil)
        #expect(timedOut.first?.usageSeconds == nil)
        #expect(timedOut.first?.exit == .signal(SIGTERM))

        // One candidate exits without answering, the next one answers.
        let store = ClaudeUsageProbe.AttemptLogStore()
        let snapshot = try await ClaudeUsageProbe.fetch(
            candidates: [silent, answers], timeout: 5, attemptLog: store, environment: [:])
        #expect(snapshot.status == .ok)
        #expect(snapshot.fiveHour?.utilization == 12)
        // The failed candidate's plan name cannot label the next session.
        #expect(snapshot.planLabel == "Max")
        let log = try await settledLog(store)
        #expect(log.attempts.map(\.template) == ["模板-silent", "模板-answers"])
        #expect(log.untriedCount == 0)
        #expect(log.attempts[0].outcome == .failed(.claudeNoResponse))
        #expect(log.attempts[0].exit == .code(0))
        #expect(log.attempts[1].outcome == .ok)
        #expect(log.attempts[1].initializeSeconds != nil)
        #expect(log.attempts[1].usageSeconds != nil)
        // After a valid reply the script can exit on its own or receive SIGTERM
        // from probe cleanup before the shell exits.
        let answerExit = log.attempts[1].exit
        #expect(answerExit == .code(0) || answerExit == .signal(SIGTERM))

        // Nothing was written to the app's shared record by these probes.
        #expect(ClaudeUsageProbe.lastAttemptLog()?.attempts.contains { $0.template.hasPrefix("模板-") } != true)
    }

    @Test
    func versionNumberKeepsOnlyTheDottedNumber() {
        #expect(ClaudeUsageProbe.versionNumber(in: "2.1.316 (Claude Code)\n") == "2.1.316")
        #expect(ClaudeUsageProbe.versionNumber(in: "v22.11.0") == "22.11.0")
        #expect(ClaudeUsageProbe.versionNumber(in: "no version here sk-ant-xyz") == nil)
    }

    @Test
    func explicitOverrideOutranksEverythingElse() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-override-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let binary = directory.appendingPathComponent("claude")
        try Data().write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        let fallback = directory.appendingPathComponent(".local/bin/claude")
        try FileManager.default.createDirectory(at: fallback.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: binary, to: fallback)

        let found = ClaudeUsageProbe.discoverBinaries(
            fileManager: HomeOverridingFileManager(home: directory),
            environment: ["VIBE_USAGE_CLAUDE_BIN": binary.path]
        )
        // Only the first two: machine-wide Homebrew or Desktop copies may follow.
        #expect(Array(found.prefix(2).map(\.kind)) == [.override, .cli])
        #expect(Array(found.prefix(2).map(\.url)) == [binary, fallback])
    }

    @Test
    func versionDirectoriesSortNumericallyNotLexically() {
        #expect(ClaudeUsageProbe.isVersion("2.1.220", newerThan: "2.1.9"))
        #expect(ClaudeUsageProbe.isVersion("2.2.0", newerThan: "2.1.220"))
        #expect(!ClaudeUsageProbe.isVersion("2.1.219", newerThan: "2.1.219"))
    }

    /// Cancellation stops the active probe even while a descendant still holds
    /// its stdout open.
    @Test(.timeLimit(.minutes(1)))
    func cancellationTerminatesBlockingProbeWithStdoutStillOpen() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-blocking-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let binary = directory.appendingPathComponent("claude")
        let probePIDFile = directory.appendingPathComponent("probe-pid")
        let holderPIDFile = directory.appendingPathComponent("stdout-holder-pid")
        let terminationFile = directory.appendingPathComponent("terminated")
        let holdPipe = directory.appendingPathComponent("hold-stdout")
        try #require(mkfifo(holdPipe.path, 0o600) == 0)
        let gate = open(holdPipe.path, O_RDWR | O_CLOEXEC)
        try #require(gate >= 0)
        let releaseHolder = FileHandle(fileDescriptor: gate, closeOnDealloc: true)
        defer { try? releaseHolder.close() }

        let script = #"""
        #!/bin/sh
        trap 'printf "terminated\n" > "$TERMINATION_FILE"; exit 0' TERM
        /bin/sh -c '
          trap "" TERM
          printf "%s\n" "$$" > "$1"
          IFS= read -r line
        ' stdout-holder "$HOLDER_PID_FILE" < "$HOLD_PIPE" &
        # Bound the fixture lifetime if probe termination regresses.
        IFS= read -r -t 30 line || exit 1
        printf "%s\n" "$$" > "$PROBE_PID_FILE"
        while IFS= read -r -t 30 line; do :; done
        """#
        try Data(script.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)

        func waitForPID(at file: URL) async throws -> pid_t {
            while true {
                if let text = try? String(contentsOf: file, encoding: .utf8),
                   let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 {
                    return pid
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        let candidate = ClaudeUsageProbe.Binary(url: binary, kind: .override, label: "blocking fixture")
        let task = Task {
            try await ClaudeUsageProbe.fetch(
                candidates: [candidate], timeout: 30, attemptLog: .init(),
                environment: [
                    "PROBE_PID_FILE": probePIDFile.path,
                    "HOLDER_PID_FILE": holderPIDFile.path,
                    "TERMINATION_FILE": terminationFile.path,
                    "HOLD_PIPE": holdPipe.path,
                ])
        }
        defer { task.cancel() }

        let holderPID = try await waitForPID(at: holderPIDFile)
        let probePID = try await waitForPID(at: probePIDFile)
        task.cancel()
        // Only release the inherited stdout on cleanup or the test's own timeout.
        await #expect(throws: CancellationError.self) {
            try await withTaskCancellationHandler {
                _ = try await task.value
            } onCancel: {
                try? releaseHolder.close()
            }
        }
        #expect(kill(holderPID, 0) == 0)
        while kill(probePID, 0) == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(FileManager.default.fileExists(atPath: terminationFile.path))
        try releaseHolder.close()
        while kill(holderPID, 0) == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// The real `fetch` path, end to end with synthetic executables: each way
    /// a candidate can fail reaches the card as its own fixed reason.
    @Test
    func realProbeFailuresMapToFixedReasons() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-failures-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        func script(_ name: String, _ body: String, executable: Bool = true) throws -> ClaudeUsageProbe.Binary {
            let url = directory.appendingPathComponent(name)
            try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
            try FileManager.default.setAttributes(
                [.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: url.path)
            return ClaudeUsageProbe.Binary(url: url, kind: .override, label: name)
        }

        func reason(_ candidate: ClaudeUsageProbe.Binary, timeout: TimeInterval) async -> ProviderRateLimit.LiveFailure? {
            do {
                _ = try await ClaudeUsageProbe.fetch(candidates: [candidate], timeout: timeout)
                return nil
            } catch {
                return (error as? any RateLimitFetchError)?.liveFailure
            }
        }

        #expect(await reason(try script("not-executable", "exit 0", executable: false), timeout: 5)
            == .claudeLaunchFailed)
        // Reads the initialize request first, so the probe's write never hits
        // a closed pipe (SIGPIPE), then exits without answering.
        #expect(await reason(try script("exits", "read -r line\nexit 3"), timeout: 5) == .claudeNoResponse)
        #expect(await reason(try script("hangs", "while IFS= read -r line; do :; done"), timeout: 0.5)
            == .claudeTimedOut)
        // A reply without windows (rate_limits: null on a subscription account).
        let nullLimits = #"{"type":"control_response","response":{"request_id":"vibe-usage","subtype":"success","response":{"rate_limits":null,"subscription_type":"pro"}}}"#
        let initReply = #"{"type":"control_response","response":{"request_id":"vibe-init","subtype":"success","response":{}}}"#
        #expect(await reason(try script("no-windows", """
            read -r line
            echo '\(initReply)'
            read -r line
            echo '\(nullLimits)'
            """), timeout: 5) == .claudeNoWindows)

        do {
            _ = try await ClaudeUsageProbe.fetch(candidates: [], timeout: 5)
            Issue.record("expected noBinary")
        } catch {
            #expect((error as? any RateLimitFetchError)?.liveFailure == .claudeBinaryNotFound)
        }
    }

    /// Writing to a child that already exited must fail with an error, never
    /// SIGPIPE: the signal's default action kills the whole app (and, here,
    /// the test runner — which is how CI first caught it).
    ///
    /// Written until it fails: while another test starts a child, the new
    /// process holds a copy of this read end until its exec closes it, and a
    /// write in that moment still succeeds (#217).
    @Test
    func requestPipeFailsWithAnErrorInsteadOfSIGPIPE() async throws {
        let pipe = ClaudeUsageProbe.makeRequestPipe()
        try pipe.fileHandleForReading.close()
        let deadline = ContinuousClock.now + .seconds(10)
        var failed = false
        while !failed && ContinuousClock.now < deadline {
            do {
                try pipe.fileHandleForWriting.write(contentsOf: Data("{}\n".utf8))
            } catch {
                failed = true
            }
            if !failed { try await Task.sleep(for: .milliseconds(10)) }
        }
        #expect(failed)
    }

    /// A Claude Code that exits at once without reading its stdin (e.g. it
    /// rejects a flag) yields the fixed 「没有响应」 reason, whichever side of
    /// the race the request write lands on. Repeated to cover both orders.
    @Test
    func childExitingBeforeReadingYieldsAFixedReason() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-exits-early-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("claude")
        try Data("#!/bin/sh\nexec 0<&-\nexit 2\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        let candidate = ClaudeUsageProbe.Binary(url: url, kind: .override, label: "exits early")

        for _ in 0..<20 {
            do {
                _ = try await ClaudeUsageProbe.fetch(candidates: [candidate], timeout: 5)
                Issue.record("expected a failure")
            } catch {
                #expect((error as? any RateLimitFetchError)?.liveFailure == .claudeNoResponse)
            }
        }
    }

    /// The launch error's own text (which can hold a path) is not part of the
    /// reason; only the classification survives.
    @Test @MainActor
    func launchErrorTextIsNotCarriedIntoTheReason() {
        let error = ClaudeUsageProbe.ProbeError.allCandidatesFailed(
            ClaudeUsageProbe.ProbeError.launchFailed("/Users/张三/-Users-张三-Coding-秘密项目/claude sk-ant-abc123")
        )
        let text = RateLimitCardView.liveFailureText(try! #require(error.liveFailure), provider: .claudeCode)
        #expect(text == "启动失败")
    }

    @Test
    func iso8601IsParsedWithAndWithoutFractionalSeconds() {
        #expect(ClaudeUsageProbe.parseISO8601("2026-07-28T05:20:00.420021+00:00") != nil)
        #expect(ClaudeUsageProbe.parseISO8601("2026-07-28T05:20:00Z") != nil)
        #expect(ClaudeUsageProbe.parseISO8601("") == nil)
    }
}

/// Redirects `homeDirectoryForCurrentUser` at a fixture tree so binary
/// discovery can be exercised without depending on what is installed on the
/// machine running the tests.
private final class HomeOverridingFileManager: FileManager, @unchecked Sendable {
    private let home: URL

    init(home: URL) {
        self.home = home
        super.init()
    }

    override var homeDirectoryForCurrentUser: URL { home }

    override func isExecutableFile(atPath path: String) -> Bool {
        let candidate = URL(fileURLWithPath: path).standardizedFileURL.path
        let fixtureRoot = home.standardizedFileURL.path + "/"
        guard candidate.hasPrefix(fixtureRoot) else { return false }
        return super.isExecutableFile(atPath: path)
    }
}
