import Foundation

/// Refreshes rate-limit snapshots on demand and pushes results into AppState.
///
/// Codex and Claude paint an on-disk snapshot instantly, then replace it with
/// a live reading; OpenCode Go and the CLI-backed products are only read.
///
/// Codex is network-first: `CodexUsageAPI` reads the zero-quota usage endpoint
/// with the CLI's own OAuth token (a plain-file read — no prompts), falling
/// back to the session-JSONL scan when offline or logged out.
///
/// Claude paints from `ClaudeUsageCache` (Claude Code's own `~/.claude.json`
/// cache, else Claude Desktop's usage history) and then runs
/// `ClaudeUsageProbe`, which delegates the actual fetch to a Claude Code binary
/// over the stdio control protocol. That replaced the statusline capture hook,
/// which could never work for Claude Desktop users — Desktop hosts sessions
/// through the SDK and never renders a statusline.
///
/// Nothing is uploaded to the Vibe Usage backend. There is no background
/// timer — refreshes are driven by popover-open (debounced) and user-initiated
/// actions. A read one of them started finishes and keeps its answer when the
/// panel closes; closing starts nothing.
@MainActor
final class RateLimitCoordinator {
    private weak var appState: AppState?
    private var lastCodexFetchAt: Date?
    private var lastClaudeFetchAt: Date?
    private var lastClaudeLiveModels: (account: ClaudeQuotaAccountScope, meters: [RateLimitMeter], observedAt: Date)?
    private var lastOpenCodeGoFetchAt: Date?
    private var fullRefreshTask: Task<Void, Never>?
    private var codexRefreshTask: Task<Void, Never>?
    private var codexRefreshID: UUID?
    private var claudeRefreshTask: Task<Void, Never>?
    private var claudeRefreshID: UUID?
    private var openCodeGoRefreshTask: Task<Void, Never>?
    private var openCodeGoRefreshID: UUID?
    private var cliRefreshTask: Task<Void, Never>?
    /// The CLI call that task is waiting for.
    private var cliCall: Task<Void, Never>?
    /// In the CLI call running now, and still waiting for theirs.
    private var activeCLIProviders: [ProviderRateLimit.Provider] = []
    private var waitingCLIProviders: [ProviderRateLimit.Provider] = []
    private var lastCLIFetchAt: [ProviderRateLimit.Provider: Date] = [:]
    private let fetchCodexLive: @MainActor () async throws -> ProviderRateLimit
    private let loadCodexCache: @MainActor () async -> ProviderRateLimit?
    private let readCodexFallback: @MainActor () async -> ProviderRateLimit
    private let fetchClaudeLive: @MainActor () async throws -> ProviderRateLimit
    private let loadClaudeCache: @MainActor () async -> ProviderRateLimit?
    private let loadClaudeSignedInAccount: @MainActor () async -> ClaudeQuotaAccountScope?
    private let claudeNonessentialTrafficDisabled: @MainActor () async -> Bool
    private let loadClaudeDesktopRecord: @MainActor () async -> ProviderRateLimit?
    private let fetchOpenCodeGoLive: @MainActor () async throws -> ProviderRateLimit
    private let fetchCLIQuotas: @MainActor (
        [ProviderRateLimit.Provider], String?, ZCodeQuotaRegion
    ) async throws -> [ProviderRateLimit]

    init(
        appState: AppState,
        fetchCodexLive: @escaping @MainActor () async throws -> ProviderRateLimit = {
            try await CodexUsageAPI.fetch()
        },
        loadCodexCache: @escaping @MainActor () async -> ProviderRateLimit? = {
            await RateLimitCoordinator.loadCachedCodexSnapshot()
        },
        readCodexFallback: @escaping @MainActor () async -> ProviderRateLimit = {
            await RateLimitCoordinator.readCodexSessionFiles()
        },
        claudeNonessentialTrafficDisabled: @escaping @MainActor () async -> Bool = {
            await Task.detached(priority: .utility) {
                ClaudeNonessentialTraffic.isForcedByPolicy()
            }.value
        },
        loadClaudeDesktopRecord: @escaping @MainActor () async -> ProviderRateLimit? = {
            await Task.detached(priority: .userInitiated) {
                ClaudeUsageCache.desktopHistorySnapshot()
            }.value
        },
        fetchClaudeLive: @escaping @MainActor () async throws -> ProviderRateLimit = {
            try await ClaudeUsageProbe.fetch()
        },
        loadClaudeCache: @escaping @MainActor () async -> ProviderRateLimit? = {
            await RateLimitCoordinator.loadClaudeDiskSnapshot()
        },
        loadClaudeSignedInAccount: @escaping @MainActor () async -> ClaudeQuotaAccountScope? = {
            await Task.detached(priority: .userInitiated) {
                ClaudeUsageCache.signedInAccount()
            }.value
        },
        fetchOpenCodeGoLive: @escaping @MainActor () async throws -> ProviderRateLimit = {
            try await OpenCodeGoUsageAPI.fetch()
        },
        fetchCLIQuotas: @escaping @MainActor (
            [ProviderRateLimit.Provider], String?, ZCodeQuotaRegion
        ) async throws -> [ProviderRateLimit] = { providers, zCodeAPIKey, zCodeRegion in
            try await QuotaCLIBridge.fetch(
                providers: providers,
                zCodeAPIKey: zCodeAPIKey,
                zCodeRegion: zCodeRegion
            )
        }
    ) {
        self.appState = appState
        self.fetchCodexLive = fetchCodexLive
        self.loadCodexCache = loadCodexCache
        self.readCodexFallback = readCodexFallback
        self.fetchClaudeLive = fetchClaudeLive
        self.loadClaudeCache = loadClaudeCache
        self.loadClaudeSignedInAccount = loadClaudeSignedInAccount
        self.claudeNonessentialTrafficDisabled = claudeNonessentialTrafficDisabled
        self.loadClaudeDesktopRecord = loadClaudeDesktopRecord
        self.fetchOpenCodeGoLive = fetchOpenCodeGoLive
        self.fetchCLIQuotas = fetchCLIQuotas
    }

    /// Refresh Codex unconditionally: live endpoint first, JSONL fallback.
    /// Used by the manual "更新数据" path; popover-open should prefer the
    /// debounced `refreshCodexIfNeeded` to avoid repeat work on rapid open/close.
    func refreshCodex() async {
        guard let appState, appState.codexRateLimitEnabled else { return }
        if let task = codexRefreshTask {
            await task.value
            return
        }

        let refreshID = UUID()
        appState.isCodexRateLimitRefreshing = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performCodexRefresh()
        }
        codexRefreshID = refreshID
        codexRefreshTask = task
        await task.value

        // A cancelled task may finish after a new refresh has already started.
        // Only the task that still owns the slot may clear it or the spinner.
        if codexRefreshID == refreshID {
            codexRefreshTask = nil
            codexRefreshID = nil
            appState.isCodexRateLimitRefreshing = false
        }
    }

    private func performCodexRefresh() async {
        guard let appState, appState.codexRateLimitEnabled else { return }
        #if DEBUG || VIBE_USAGE_EXTERNAL_TEST
        TestDiagnosticLog.recordQuotaRefreshStarted([.codex])
        #endif

        // Instant paint: if nothing usable is on screen yet, surface the last
        // *live* snapshot (single small file, negligible read) so the card
        // doesn't sit empty for the ~1s the network round-trip takes. That
        // cache beats the session JSONL as a paint source on both axes: it is
        // at most as old as the previous successful refresh (the JSONL only
        // updates while Codex is running) and it never walks the sessions
        // tree (which can be hundreds of MB). Expired windows are filtered on
        // load; the live result replaces the paint right after.
        if currentSnapshot(.codex)?.status != .ok,
           let cached = await loadCodexCache(),
           !Task.isCancelled,
           appState.codexRateLimitEnabled,
           currentSnapshot(.codex)?.status != .ok {
            upsert(carryingLiveFailure(cached))
        }

        await appState.waitForLaunchNetwork()
        guard !Task.isCancelled, appState.codexRateLimitEnabled else { return }
        do {
            let live = try await fetchCodexLive()
            guard !Task.isCancelled, appState.codexRateLimitEnabled else { return }
            upsert(live)
        } catch is CancellationError {
            #if DEBUG || VIBE_USAGE_EXTERNAL_TEST
            TestDiagnosticLog.recordQuotaCancelled([.codex])
            #endif
            return
        } catch {
            #if DEBUG || VIBE_USAGE_EXTERNAL_TEST
            TestDiagnosticLog.recordQuotaFailure([.codex], error: error)
            #endif
            // Offline / endpoint drift → degrade to exactly the pre-network
            // behavior: whatever the session JSONL has. If the JSONL has
            // nothing but a previous live snapshot is still on screen, keep
            // it — its 「数据截至」 note communicates the age honestly, which
            // beats replacing a real reading over a transient network blip. On
            // a cold read, distinguish "Codex is not installed/logged in" from
            // an actual request failure: the latter must stay visible with a
            // retry affordance instead of being reported as 「暂无数据」.
            let failure = Self.classify(error)
            let reason = Self.liveFailure(error)
            if failure == .unauthorized {
                debugLog("[rate-limit] codex live fetch unauthorized — user logged out of Codex CLI")
            } else {
                debugLog("[rate-limit] codex live fetch failed (\(error)) — falling back to session JSONL")
            }
            let fallback = await readCodexFallback()
            guard !Task.isCancelled, appState.codexRateLimitEnabled else { return }
            if fallback.status == .ok {
                upsertIfNewer(fallback)
            }
            if currentSnapshot(.codex)?.status == .ok {
                markLiveFailure(reason, on: .codex)
            } else {
                let status: ProviderRateLimit.Status
                switch failure {
                case .absent, .notApplicable:
                    status = .noData
                case .unauthorized:
                    status = .unauthorized
                case .transient:
                    status = .retryableError
                }
                upsert(ProviderRateLimit(provider: .codex, status: status, fetchedAt: Date(),
                    liveFailure: reason))
            }
        }
        guard !Task.isCancelled else { return }
        #if DEBUG || VIBE_USAGE_EXTERNAL_TEST
        if let snapshot = currentSnapshot(.codex) {
            TestDiagnosticLog.recordQuotaResult(snapshot)
        }
        #endif
        lastCodexFetchAt = Date()
    }

    /// Refresh Codex only if we haven't refreshed within `maxAge` seconds.
    /// Mirrors `fetchUsageDataIfNeeded` so popover-open doesn't re-hit the
    /// endpoint when the user toggles the popover repeatedly.
    func refreshCodexIfNeeded(maxAge: TimeInterval = 60) async {
        // A read the egress check paused is tried again at every open: a proxy
        // turned on meanwhile is picked up at once (the check keeps its own
        // one-minute answer, so this sends nothing new while still direct).
        if currentSnapshot(.codex)?.liveFailure?.isEgressPause != true,
           let last = lastCodexFetchAt, Date().timeIntervalSince(last) < maxAge {
            return
        }
        await refreshCodex()
    }

    /// Refresh Claude: paint the on-disk cache, then run the probe.
    /// Only runs while Claude monitoring is enabled.
    func refreshClaude() async {
        guard let appState, appState.claudeRateLimitEnabled else { return }
        if let task = claudeRefreshTask {
            await task.value
            return
        }

        let refreshID = UUID()
        appState.isClaudeRateLimitRefreshing = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performClaudeRefresh()
        }
        claudeRefreshID = refreshID
        claudeRefreshTask = task
        await task.value

        if claudeRefreshID == refreshID {
            claudeRefreshTask = nil
            claudeRefreshID = nil
            appState.isClaudeRateLimitRefreshing = false
        }
    }

    private func performClaudeRefresh() async {
        guard let appState, appState.claudeRateLimitEnabled else { return }
        debugLog("[rate-limit] refreshClaude() entered")
        #if DEBUG || VIBE_USAGE_EXTERNAL_TEST
        TestDiagnosticLog.recordQuotaRefreshStarted([.claudeCode])
        #endif

        // The organization's policy forces Claude Code's nonessential traffic
        // off, which also blocks its usage read: start no Claude Code. Claude
        // Desktop's own record is offline and outside that policy, so a valid
        // one still shows, marked with the policy as the live read's reason;
        // Claude Code's snapshot predates the policy and is not shown.
        // Otherwise the card says why. Checked on every refresh, so a policy
        // change takes effect on the next one.
        if await claudeNonessentialTrafficDisabled() {
            guard !Task.isCancelled, appState.claudeRateLimitEnabled else { return }
            lastClaudeLiveModels = nil
            debugLog("[rate-limit] claude nonessential traffic forced off by policy — not starting Claude Code")
            if let record = await loadClaudeDesktopRecord(),
               !Task.isCancelled, appState.claudeRateLimitEnabled {
                var shown = record
                shown.liveFailure = .claudeBlockedByPolicy
                upsert(shown)
            } else {
                guard !Task.isCancelled, appState.claudeRateLimitEnabled else { return }
                upsertClaudeNonessentialTrafficDisabled()
            }
            #if DEBUG || VIBE_USAGE_EXTERNAL_TEST
            if let snapshot = currentSnapshot(.claudeCode) {
                TestDiagnosticLog.recordQuotaResult(snapshot)
            }
            #endif
            lastClaudeFetchAt = Date()
            return
        }

        // Instant paint from disk, for the same reason Codex does it: the live
        // reading costs a ~2.5s subprocess round trip. Re-read on every refresh:
        // Claude may update its disk cache even when our live probe fails.
        // Only newer data may replace an already populated card.
        let cached = await loadClaudeCache()
        guard !Task.isCancelled, appState.claudeRateLimitEnabled else { return }
        paintClaudeCache(cached)

        await appState.waitForLaunchNetwork()
        guard !Task.isCancelled, appState.claudeRateLimitEnabled else { return }
        do {
            let live = try await fetchClaudeLive()
            guard !Task.isCancelled, appState.claudeRateLimitEnabled else { return }
            if live.hasClaudeLimits, let account = live.claudeAccountScope {
                lastClaudeLiveModels = (account, live.modelScopedMeters, live.dataAsOf ?? Date())
            } else if live.claudeAccountScope != lastClaudeLiveModels?.account {
                lastClaudeLiveModels = nil
            }
            upsert(includingLastClaudeLiveModels(in: live))
        } catch is CancellationError {
            #if DEBUG || VIBE_USAGE_EXTERNAL_TEST
            TestDiagnosticLog.recordQuotaCancelled([.claudeCode])
            #endif
            return
        } catch {
            #if DEBUG || VIBE_USAGE_EXTERNAL_TEST
            TestDiagnosticLog.recordQuotaFailure([.claudeCode], error: error)
            #endif
            let failure = Self.classify(error)
            let reason = Self.liveFailure(error)
            guard !Task.isCancelled, appState.claudeRateLimitEnabled else { return }
            if case ClaudeUsageProbe.ProbeError.nonessentialTrafficDisabled = error {
                // The policy changed between the check above and the probe's
                // own check. Same answer as above.
                lastClaudeLiveModels = nil
                upsertClaudeNonessentialTrafficDisabled()
            } else if failure == .notApplicable {
                // API key / Bedrock / Vertex session: this account has no plan
                // quota at all, so there is nothing to show and nothing to retry.
                // Carry that as a reason — otherwise the card is indistinguishable
                // from "Claude isn't installed", which is what issue #39 saw.
                debugLog("[rate-limit] claude plan limits not applicable for this account")
                lastClaudeLiveModels = nil
                upsert(ProviderRateLimit(provider: .claudeCode, status: .noData,
                    fetchedAt: Date(), emptyReason: .sessionWithoutPlanLimits))
            } else if failure == .unauthorized {
                // No sign-in at all (#291): as above no numbers are kept, and
                // the card says to sign in.
                debugLog("[rate-limit] claude code is not signed in")
                lastClaudeLiveModels = nil
                upsert(ProviderRateLimit(provider: .claudeCode, status: .unauthorized,
                    fetchedAt: Date(), liveFailure: reason))
            } else {
                // No binary, offline, or the binary's own usage fetch failed.
                // Keep whatever cache painted, now marked with the reason; with
                // no cache, absence stays quiet (no retry) while a concrete
                // failure remains retryable — both name the fixed reason.
                // Numbers known to be another account's are not kept: Claude Code
                // now signed in to someone else (both accounts known and different;
                // vibe-usage-windows#181). Then the same rule as an empty card: the
                // cache this refresh read, unless it is known to be another account's.
                let current = currentSnapshot(.claudeCode)
                let signedIn = current?.claudeAccountScope == nil ? nil : await loadClaudeSignedInAccount()
                guard !Task.isCancelled, appState.claudeRateLimitEnabled else { return }
                func otherAccount(_ snapshot: ProviderRateLimit) -> Bool {
                    guard let shown = snapshot.claudeAccountScope, let signedIn else { return false }
                    return shown != signedIn
                }
                if let current, current.status == .ok, !otherAccount(current) {
                    debugLog("[rate-limit] claude probe failed (\(error)) — keeping the shown snapshot")
                    markLiveFailure(reason, on: .claudeCode)
                } else if current?.status == .ok, var replacement = cached, replacement.status == .ok,
                          !otherAccount(replacement) {
                    debugLog("[rate-limit] claude probe failed (\(error)) — another account's numbers replaced by the cache")
                    replacement.liveFailure = reason
                    upsert(replacement)
                } else {
                    debugLog("[rate-limit] claude probe failed (\(error)) — no numbers kept")
                    let status: ProviderRateLimit.Status = failure == .absent
                        ? .noData
                        : .retryableError
                    upsert(ProviderRateLimit(provider: .claudeCode, status: status,
                        fetchedAt: Date(), liveFailure: reason))
                }
            }
        }
        guard !Task.isCancelled else { return }
        #if DEBUG || VIBE_USAGE_EXTERNAL_TEST
        if let snapshot = currentSnapshot(.claudeCode) {
            TestDiagnosticLog.recordQuotaResult(snapshot)
        }
        #endif
        lastClaudeFetchAt = Date()
    }

    private func includingLastClaudeLiveModels(in snapshot: ProviderRateLimit) -> ProviderRateLimit {
        guard !snapshot.hasClaudeLimits, let last = lastClaudeLiveModels,
              last.account == snapshot.claudeAccountScope else { return snapshot }
        let now = Date()
        var result = snapshot
        result.modelScopedMeters = last.meters.filter { meter in
            meter.window.resetsAt.map { $0 > now } == true
        }
        return result
    }

    private func paintClaudeCache(_ cached: ProviderRateLimit?) {
        if let cached, let account = cached.claudeAccountScope, let last = lastClaudeLiveModels {
            if account != last.account {
                lastClaudeLiveModels = nil
            } else if cached.hasClaudeLimits, let asOf = cached.dataAsOf, asOf >= last.observedAt {
                // A subsequent cache can withdraw a model. Only a live read
                // can supply a percentage for a future reply missing limits.
                let reported = Set(cached.modelScopedMeters.map(\.id))
                lastClaudeLiveModels?.meters.removeAll { !reported.contains($0.id) }
            }
        }
        let painted = cached.map(includingLastClaudeLiveModels)
        if let painted, upsertIfNewer(carryingLiveFailure(painted)) { return }

        // Keep the newer classic windows. The cache can still answer for the
        // models on this account, or confirm its own sample on a repeated read.
        guard var current = currentSnapshot(.claudeCode), current.status == .ok else { return }
        let original = current
        if let painted, painted.claudeAccountScope == current.claudeAccountScope,
           painted.claudeAccountScope != nil ||
            (painted.source == .cache && current.source == .cache && painted.dataAsOf == current.dataAsOf) {
            current.modelScopedMeters = painted.modelScopedMeters
            current.hasClaudeLimits = painted.hasClaudeLimits
        } else {
            current.modelScopedMeters = []
            current.hasClaudeLimits = false
        }
        // The kept classic windows are not parsed again either.
        current.dropWindowLengthsPastReset(now: Date())
        if current != original { upsert(current) }
    }

    /// Replaces whatever the Claude card showed — including numbers read
    /// before the policy arrived — with the policy's own line.
    private func upsertClaudeNonessentialTrafficDisabled() {
        upsert(ProviderRateLimit(provider: .claudeCode, status: .noData,
            fetchedAt: Date(), emptyReason: .nonessentialTrafficDisabled))
    }

    /// Refresh Claude only if the last read was over `maxAge` seconds ago.
    /// Mirrors `refreshCodexIfNeeded` for the debounced popover-open path.
    func refreshClaudeIfNeeded(maxAge: TimeInterval = 60) async {
        if currentSnapshot(.claudeCode)?.liveFailure?.isEgressPause != true,
           let last = lastClaudeFetchAt, Date().timeIntervalSince(last) < maxAge {
            return
        }
        await refreshClaude()
    }

    /// Refresh OpenCode Go: one account-wide HTTPS call, no local fallback (the
    /// subscription windows exist only server-side). Gated on the product
    /// selection so an unselected provider never reaches the network.
    func refreshOpenCodeGo() async {
        guard let appState, appState.isQuotaProviderSelected(.opencodeGo) else { return }
        if let task = openCodeGoRefreshTask {
            await task.value
            return
        }

        let refreshID = UUID()
        appState.isOpenCodeGoRateLimitRefreshing = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performOpenCodeGoRefresh()
        }
        openCodeGoRefreshID = refreshID
        openCodeGoRefreshTask = task
        await task.value

        if openCodeGoRefreshID == refreshID {
            openCodeGoRefreshTask = nil
            openCodeGoRefreshID = nil
            appState.isOpenCodeGoRateLimitRefreshing = false
        }
    }

    private func performOpenCodeGoRefresh() async {
        guard let appState, appState.isQuotaProviderSelected(.opencodeGo) else { return }
        #if DEBUG || VIBE_USAGE_EXTERNAL_TEST
        TestDiagnosticLog.recordQuotaRefreshStarted([.opencodeGo])
        #endif

        await appState.waitForLaunchNetwork()
        guard !Task.isCancelled, appState.isQuotaProviderSelected(.opencodeGo) else { return }
        do {
            let live = try await fetchOpenCodeGoLive()
            guard !Task.isCancelled, appState.isQuotaProviderSelected(.opencodeGo) else { return }
            upsert(live)
        } catch is CancellationError {
            #if DEBUG || VIBE_USAGE_EXTERNAL_TEST
            TestDiagnosticLog.recordQuotaCancelled([.opencodeGo])
            #endif
            return
        } catch {
            #if DEBUG || VIBE_USAGE_EXTERNAL_TEST
            TestDiagnosticLog.recordQuotaFailure([.opencodeGo], error: error)
            #endif
            let failure = Self.classify(error)
            let reason = Self.liveFailure(error)
            guard !Task.isCancelled, appState.isQuotaProviderSelected(.opencodeGo) else { return }
            if failure == .notApplicable {
                // 403 EntitlementError: the account has no Go plan. That is the
                // endpoint's answer, not a failed read, so the card says so
                // instead of offering a retry that cannot succeed. It replaces a
                // reading already on screen too: after the user switches
                // OpenCode to a workspace without Go, keeping the numbers would
                // show the previous workspace's quota as this one's.
                debugLog("[rate-limit] opencode go not entitled for this account")
                upsert(ProviderRateLimit(provider: .opencodeGo, status: .noData,
                    fetchedAt: Date(), emptyReason: .notEntitled))
            } else if currentSnapshot(.opencodeGo)?.status != .ok {
                // A live reading already on screen survives a transient blip:
                // its source note states the age honestly, which beats replacing
                // a real reading with an error. Only a cold card commits a status.
                switch failure {
                case .notApplicable:
                    break
                case .absent:
                    upsert(ProviderRateLimit(provider: .opencodeGo, status: .noData,
                        fetchedAt: Date(), liveFailure: reason))
                case .unauthorized:
                    upsert(ProviderRateLimit(provider: .opencodeGo, status: .unauthorized,
                        fetchedAt: Date(), liveFailure: reason))
                case .transient:
                    debugLog("[rate-limit] opencode go fetch failed (\(error))")
                    upsert(ProviderRateLimit(provider: .opencodeGo, status: .retryableError,
                        fetchedAt: Date(), liveFailure: reason))
                }
            } else {
                markLiveFailure(reason, on: .opencodeGo)
            }
        }
        guard !Task.isCancelled else { return }
        #if DEBUG || VIBE_USAGE_EXTERNAL_TEST
        if let snapshot = currentSnapshot(.opencodeGo) {
            TestDiagnosticLog.recordQuotaResult(snapshot)
        }
        #endif
        lastOpenCodeGoFetchAt = Date()
    }

    /// Refresh OpenCode Go only if the last read was over `maxAge` seconds ago.
    func refreshOpenCodeGoIfNeeded(maxAge: TimeInterval = 60) async {
        if let last = lastOpenCodeGoFetchAt, Date().timeIntervalSince(last) < maxAge {
            return
        }
        await refreshOpenCodeGo()
    }

    /// Reads the CLI-backed products in one task, one call after another (two
    /// `npx` at the same time can collide). A product asked for meanwhile
    /// joins its running call or waits for the next one, spinning at once.
    /// The CLI isolates provider failures, while this boundary also guards the
    /// current selection before each call and again before publishing results.
    func refreshCLIProviders(_ providers: [ProviderRateLimit.Provider]) async {
        guard let appState else { return }
        let requested = providers.filter { $0.usesQuotaCLI && appState.isQuotaProviderSelected($0) }
        guard !requested.isEmpty else { return }
        for provider in requested
        where !activeCLIProviders.contains(provider) && !waitingCLIProviders.contains(provider) {
            waitingCLIProviders.append(provider)
        }
        appState.cliQuotaRefreshingProviders.formUnion(requested)

        let task = cliRefreshTask ?? Task { @MainActor [weak self] in
            while !Task.isCancelled, let self, let providers = self.nextCLICall() {
                let call = Task { await self.performCLIRefresh(providers) }
                self.cliCall = call
                // Ends once its process has, also when it was cancelled.
                await withTaskCancellationHandler { await call.value } onCancel: { call.cancel() }
                guard !Task.isCancelled else { return }
                self.activeCLIProviders = []
                // Those of a restarted call wait again and go on spinning.
                self.appState?.cliQuotaRefreshingProviders.subtract(
                    providers.filter { !self.waitingCLIProviders.contains($0) })
            }
            if !Task.isCancelled { self?.cliRefreshTask = nil }
        }
        cliRefreshTask = task
        await task.value
    }

    /// The products of the next call, still selected ones only. Antigravity
    /// goes last and alone: it takes 4 to 20 s, and the others in its call
    /// would wait for it.
    private func nextCLICall() -> [ProviderRateLimit.Provider]? {
        let switchedOff = waitingCLIProviders.filter { appState?.isQuotaProviderSelected($0) != true }
        waitingCLIProviders.removeAll(where: switchedOff.contains)
        appState?.cliQuotaRefreshingProviders.subtract(switchedOff)
        let others = waitingCLIProviders.filter { $0 != .antigravity }
        activeCLIProviders = others.isEmpty ? waitingCLIProviders : others
        waitingCLIProviders.removeAll(where: activeCLIProviders.contains)
        return activeCLIProviders.isEmpty ? nil : activeCLIProviders
    }

    private func performCLIRefresh(_ providers: [ProviderRateLimit.Provider]) async {
        guard let appState else { return }
        // Keep the exact regional credential context that started this request.
        // A Key/region change invalidates only ZCode; unrelated products from a
        // shared CLI response remain usable.
        let requestsZCode = providers.contains(.zCode)
        let requestedZCodeKey = requestsZCode
            ? appState.zCodeAPIKeyForQuotaFetch()
            : nil
        let requestedZCodeRegion = appState.zCodeQuotaRegion
        #if DEBUG || VIBE_USAGE_EXTERNAL_TEST
        TestDiagnosticLog.recordQuotaRefreshStarted(providers)
        #endif
        await appState.waitForLaunchNetwork()
        guard !Task.isCancelled else { return }
        do {
            let snapshots = try await fetchCLIQuotas(
                providers,
                requestedZCodeKey,
                requestedZCodeRegion
            )
            guard !Task.isCancelled else { return }
            let zCodeContextIsCurrent = !requestsZCode || (
                requestedZCodeKey == appState.zCodeAPIKeyForQuotaFetch()
                    && requestedZCodeRegion == appState.zCodeQuotaRegion
            )
            for provider in providers where appState.isQuotaProviderSelected(provider)
                && (provider != .zCode || zCodeContextIsCurrent) {
                if let snapshot = snapshots.first(where: { $0.provider == provider }) {
                    if snapshot.status == .ok {
                        // Which numbers to show is decided by age, as before.
                        // Whether this read succeeded is decided separately:
                        // a live/local answer clears an earlier reason even
                        // when it carries the same timestamp (Grok re-reading
                        // the same log event), while a CLI cache answer still
                        // marks the card as showing older data.
                        // Antigravity is the exception: after a failed read
                        // the CLI answers from its own record, which drops a
                        // window past its reset without a newer timestamp, so
                        // its answer is always the whole current view.
                        if provider == .antigravity {
                            upsert(snapshot)
                        } else if !upsertIfNewer(snapshot) {
                            if let reason = snapshot.liveFailure {
                                markLiveFailure(reason, on: provider)
                            } else {
                                clearLiveFailure(on: provider)
                            }
                        }
                    } else if snapshot.status != .retryableError && snapshot.liveFailure != .proxyUnresolved
                                // The CLI's record says the period of the numbers here is over.
                                || snapshot.emptyReason == .periodEnded
                                || currentSnapshot(provider)?.status != .ok
                                || provider == .cursor || provider == .antigravity {
                        upsert(snapshot)
                    } else {
                        markLiveFailure(snapshot.liveFailure ?? .cliReportedFailure, on: provider)
                    }
                    #if DEBUG || VIBE_USAGE_EXTERNAL_TEST
                    TestDiagnosticLog.recordQuotaResult(snapshot)
                    #endif
                } else {
                    #if DEBUG || VIBE_USAGE_EXTERNAL_TEST
                    TestDiagnosticLog.recordMissingQuotaResult(provider)
                    #endif
                    if currentSnapshot(provider)?.status != .ok || provider == .cursor || provider == .antigravity {
                        upsert(ProviderRateLimit(
                            provider: provider,
                            status: .retryableError,
                            fetchedAt: Date(),
                            liveFailure: .cliNoResult
                        ))
                    } else {
                        markLiveFailure(.cliNoResult, on: provider)
                    }
                }
                lastCLIFetchAt[provider] = Date()
            }
        } catch is CancellationError {
            #if DEBUG || VIBE_USAGE_EXTERNAL_TEST
            TestDiagnosticLog.recordQuotaCancelled(providers)
            #endif
            return
        } catch {
            debugLog("[rate-limit] quota CLI failed: \(error)")
            #if DEBUG || VIBE_USAGE_EXTERNAL_TEST
            TestDiagnosticLog.recordQuotaFailure(providers, error: error)
            #endif
            guard !Task.isCancelled else { return }
            let reason = QuotaCLIBridge.liveFailure(for: error)
            let zCodeContextIsCurrent = !requestsZCode || (
                requestedZCodeKey == appState.zCodeAPIKeyForQuotaFetch()
                    && requestedZCodeRegion == appState.zCodeQuotaRegion
            )
            for provider in providers where appState.isQuotaProviderSelected(provider)
                && (provider != .zCode || zCodeContextIsCurrent) {
                // A pause keeps every product's numbers: nothing was asked.
                if currentSnapshot(provider)?.status != .ok
                    || !reason.isPause && (provider == .cursor || provider == .antigravity) {
                    upsert(ProviderRateLimit(
                        provider: provider,
                        status: reason.isPause ? .noData : .retryableError,
                        fetchedAt: Date(),
                        liveFailure: reason
                    ))
                } else {
                    markLiveFailure(reason, on: provider)
                }
                lastCLIFetchAt[provider] = Date()
            }
        }
    }

    func refreshCLIProvidersIfNeeded(
        _ providers: [ProviderRateLimit.Provider],
        maxAge: TimeInterval = 60
    ) async {
        let stale = providers.filter { provider in
            // A read the egress check paused is tried again at every open.
            if currentSnapshot(provider)?.liveFailure?.isEgressPause == true { return true }
            guard let last = lastCLIFetchAt[provider] else { return true }
            return Date().timeIntervalSince(last) >= maxAge
        }
        await refreshCLIProviders(stale)
    }

    /// Refresh everything currently visible, in parallel — the Codex and
    /// OpenCode Go legs each include a network round-trip, so serializing would
    /// add up the waits.
    func refreshAll() async {
        // The footer can join the quota card after its faster providers have answered.
        if let fullRefreshTask {
            await fullRefreshTask.value
            return
        }
        let task = Task {
            guard !Task.isCancelled else { return }
            async let codex: Void = refreshCodex()
            async let claude: Void = refreshClaude()
            async let openCodeGo: Void = refreshOpenCodeGo()
            async let cli: Void = refreshCLIProviders(
                appState?.selectedQuotaProviders.filter(\.usesQuotaCLI) ?? []
            )
            _ = await (codex, claude, openCodeGo, cli)
            if !Task.isCancelled { fullRefreshTask = nil }
        }
        fullRefreshTask = task
        await task.value
    }

    /// Popover-open refresh for the selected products only. Keeping the fan-out
    /// here ensures an unselected provider never performs network or subprocess
    /// work even as the product catalog grows.
    func refreshSelectedIfNeeded() async {
        async let codex: Void = refreshCodexIfNeeded()
        async let claude: Void = refreshClaudeIfNeeded()
        async let openCodeGo: Void = refreshOpenCodeGoIfNeeded()
        async let cli: Void = refreshCLIProvidersIfNeeded(
            appState?.selectedQuotaProviders.filter(\.usesQuotaCLI) ?? []
        )
        _ = await (codex, claude, openCodeGo, cli)
    }

    /// Ensure every enabled provider has a placeholder entry so the card row
    /// renders its loading state on a cold open instead of appearing empty.
    func seedPlaceholders() {
        for provider in appState?.selectedQuotaProviders ?? [] {
            seedPlaceholder(for: provider)
        }
    }

    func seedPlaceholder(for provider: ProviderRateLimit.Provider) {
        guard appState?.isQuotaProviderSelected(provider) == true,
              appState?.rateLimits.contains(where: { $0.provider == provider }) != true
        else { return }
        upsert(ProviderRateLimit(provider: provider, status: .noData, fetchedAt: nil))
    }

    // MARK: - Cancellation

    /// Quitting: the processes a read started would outlive the app. Closing
    /// the panel does not come here (maintainer, 2026-12-31): a read takes up
    /// to 20 s, so a glance would never see new numbers, nor would the next.
    func cancelAllRefreshes() {
        fullRefreshTask?.cancel()
        fullRefreshTask = nil
        cancelCodexRefresh()
        cancelClaudeRefresh()
        cancelOpenCodeGoRefresh()
        cliRefreshTask?.cancel()
        cliRefreshTask = nil
        activeCLIProviders = []
        waitingCLIProviders = []
        appState?.cliQuotaRefreshingProviders = []
    }

    /// Stop an in-flight Claude probe the moment monitoring is switched off, so
    /// a subprocess started for a now-hidden card doesn't outlive it.
    func claudeMonitoringDidChange() {
        if appState?.claudeRateLimitEnabled != true {
            cancelClaudeRefresh()
        }
    }

    /// Stop the read of a product that was switched off. The refresh id
    /// prevents a late completion from clearing a newer task.
    func cancelCodexRefresh() {
        codexRefreshTask?.cancel()
        codexRefreshTask = nil
        codexRefreshID = nil
        appState?.isCodexRateLimitRefreshing = false
    }

    func cancelClaudeRefresh() {
        claudeRefreshTask?.cancel()
        claudeRefreshTask = nil
        claudeRefreshID = nil
        appState?.isClaudeRateLimitRefreshing = false
    }

    func cancelOpenCodeGoRefresh() {
        openCodeGoRefreshTask?.cancel()
        openCodeGoRefreshTask = nil
        openCodeGoRefreshID = nil
        appState?.isOpenCodeGoRateLimitRefreshing = false
    }

    func cancelRefresh(for provider: ProviderRateLimit.Provider) {
        switch provider {
        case .codex:
            cancelCodexRefresh()
        case .claudeCode:
            lastClaudeLiveModels = nil
            cancelClaudeRefresh()
        case .kimiCode, .zCode, .grok, .cursor, .antigravity:
            restartCLIRefresh(ifReading: provider)
            waitingCLIProviders.removeAll { $0 == provider }
            appState?.cliQuotaRefreshingProviders.remove(provider)
        case .opencodeGo:
            cancelOpenCodeGoRefresh()
        }
    }

    /// ZCode's Key and region are part of its cache/request identity. Drop its
    /// debounce timestamp and restart the running CLI call only when that call
    /// actually includes ZCode.
    func zCodeCredentialContextDidChange() {
        lastCLIFetchAt[.zCode] = nil
        restartCLIRefresh(ifReading: .zCode)
    }

    /// The Cursor sign-in changed (signed in or out in Settings): a call in
    /// flight used the previous one, so it is restarted, and the next read is
    /// not debounced.
    func cursorCredentialContextDidChange() {
        lastCLIFetchAt[.cursor] = nil
        restartCLIRefresh(ifReading: .cursor)
    }

    /// Stops the running CLI call because of one product in it: switched off,
    /// or its Key or sign-in changed. The open or the click asked for the
    /// others too, so the same task reads those still selected again once the
    /// stopped call has ended.
    private func restartCLIRefresh(ifReading provider: ProviderRateLimit.Provider) {
        guard activeCLIProviders.contains(provider) else { return }
        waitingCLIProviders = activeCLIProviders + waitingCLIProviders
        activeCLIProviders = []
        cliCall?.cancel()
    }

    // MARK: - Helpers

    private nonisolated static func readCodexSessionFiles() async -> ProviderRateLimit {
        let task = Task.detached(priority: .userInitiated) {
            CodexRateLimitReader.read()
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private nonisolated static func loadCachedCodexSnapshot() async -> ProviderRateLimit? {
        let task = Task.detached(priority: .userInitiated) {
            CodexUsageAPI.cachedSnapshot()
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private nonisolated static func loadClaudeDiskSnapshot() async -> ProviderRateLimit? {
        let task = Task.detached(priority: .userInitiated) {
            ClaudeUsageCache.bestSnapshot()
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func currentSnapshot(_ provider: ProviderRateLimit.Provider) -> ProviderRateLimit? {
        appState?.rateLimits.first { $0.provider == provider }
    }

    /// Provider adapters expose a shared semantic contract. Unknown injected
    /// errors are conservative/transient so tests and future adapters never
    /// make a concrete read failure disappear as mere absence.
    private nonisolated static func classify(_ error: Error) -> RateLimitFetchFailure {
        (error as? any RateLimitFetchError)?.rateLimitFailure ?? .transient
    }

    /// The adapter's fixed reason, or nil when it cannot name one (the card
    /// then keeps its generic copy).
    private nonisolated static func liveFailure(_ error: Error) -> ProviderRateLimit.LiveFailure? {
        (error as? any RateLimitFetchError)?.liveFailure
    }

    /// A failed live read leaves an `.ok` reading on screen (it beats an error
    /// card) but records why, so the card can say it is showing older data.
    /// Without a reason the existing annotation is left alone rather than
    /// cleared: only a successful live read clears it.
    private func markLiveFailure(
        _ reason: ProviderRateLimit.LiveFailure?,
        on provider: ProviderRateLimit.Provider
    ) {
        guard let reason,
              var current = currentSnapshot(provider),
              current.status == .ok
        else { return }
        let original = current
        current.liveFailure = reason
        // A kept Claude reading is not parsed again: a window whose reset passed
        // while live reads kept failing loses its length here (vibe-usage-windows#181).
        if provider == .claudeCode { current.dropWindowLengthsPastReset(now: Date()) }
        if current != original { upsert(current) }
    }

    /// A cache paint replaces the numbers and their source, not the verdict on
    /// the live read: the card keeps the current reason until a live read
    /// succeeds or reports again. Otherwise the paint alone would erase a
    /// failure that never recovered.
    private func carryingLiveFailure(_ cached: ProviderRateLimit) -> ProviderRateLimit {
        var painted = cached
        if painted.liveFailure == nil {
            painted.liveFailure = currentSnapshot(cached.provider)?.liveFailure
        }
        return painted
    }

    /// A successful read whose numbers were not newer than the card's still
    /// proves the source works again, so the earlier reason must go.
    private func clearLiveFailure(on provider: ProviderRateLimit.Provider) {
        guard var current = currentSnapshot(provider),
              current.status == .ok,
              current.liveFailure != nil
        else { return }
        current.liveFailure = nil
        upsert(current)
    }

    /// Fallback data may replace the current card only when it was produced
    /// later. This prevents a network failure from making utilization visibly
    /// jump backwards from a recent live cache to an older session event.
    @discardableResult
    private func upsertIfNewer(_ candidate: ProviderRateLimit) -> Bool {
        guard Self.isNewerSnapshot(candidate, than: currentSnapshot(candidate.provider)) else {
            return false
        }
        upsert(candidate)
        return true
    }

    nonisolated static func isNewerSnapshot(
        _ candidate: ProviderRateLimit,
        than current: ProviderRateLimit?
    ) -> Bool {
        guard candidate.status == .ok else { return false }
        guard let current, current.status == .ok else { return true }

        let candidateDate = candidate.dataAsOf ?? candidate.fetchedAt
        let currentDate = current.dataAsOf ?? current.fetchedAt
        switch (candidateDate, currentDate) {
        case let (candidateDate?, currentDate?): return candidateDate > currentDate
        case (_?, nil): return true
        case (nil, _?): return false
        case (nil, nil): return false
        }
    }

    private func upsert(_ snapshot: ProviderRateLimit) {
        guard let appState else { return }
        var current = appState.rateLimits
        if let i = current.firstIndex(where: { $0.provider == snapshot.provider }) {
            current[i] = snapshot
        } else {
            current.append(snapshot)
        }
        appState.rateLimits = current
    }
}
