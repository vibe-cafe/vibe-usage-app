import Foundation
import Testing
@testable import VibeUsage

struct RateLimitCoordinatorTests {
    @Test @MainActor
    func cursorAndAntigravityDoNotReviveUnscopedOldAccountDataAfterFailure() async {
        for provider in [ProviderRateLimit.Provider.cursor, .antigravity] {
            let (appState, suite) = selectedAppState([provider])
            defer { TestPreferences.remove(suite) }
            appState.rateLimits = [ProviderRateLimit(provider: provider,
                meters: [RateLimitMeter(id: "old-account", label: "7d", window: RateLimitWindow(utilization: 80))],
                status: .ok, fetchedAt: Date())]
            let coordinator = RateLimitCoordinator(appState: appState, fetchCLIQuotas: { _, _, _ in
                [ProviderRateLimit(provider: provider, status: .retryableError, fetchedAt: Date())]
            })
            await coordinator.refreshCLIProviders([provider])
            #expect(appState.rateLimits.first(where: { $0.provider == provider })?.status == .retryableError)
            #expect(appState.rateLimits.first(where: { $0.provider == provider })?.meters.isEmpty == true)
        }
    }

    private final class MemoryZCodeKeyStore: ZCodeAPIKeyStoring {
        var values: [ZCodeQuotaRegion: String] = [:]
        var loadCount = 0
        init(value: String? = nil) { values[.bigModel] = value }
        func load(for region: ZCodeQuotaRegion) throws -> String? {
            loadCount += 1
            return values[region]
        }
        func store(_ value: String?, for region: ZCodeQuotaRegion) throws {
            values[region] = value
        }
    }

    @MainActor
    private func selectedAppState(
        _ providers: [ProviderRateLimit.Provider],
        zCodeAPIKey: String? = nil,
        zCodeAPIKeyStore: MemoryZCodeKeyStore? = nil
    ) -> (AppState, String) {
        let suite = TestPreferences.makeDomain("RateLimitCoordinatorTests")
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: QuotaSelectionPreferences.initializedKey)
        defaults.set(providers.map(\.rawValue), forKey: QuotaSelectionPreferences.selectedIDsKey)
        let appState = AppState(
            quotaDefaults: defaults,
            zCodeAPIKeyStore: zCodeAPIKeyStore ?? MemoryZCodeKeyStore(value: zCodeAPIKey),
            quotaProductDiscoverer: {
                QuotaProductRegistry.catalog.map { provider, availability in
                    QuotaProduct(
                        provider: provider,
                        availability: availability,
                        isDetected: providers.contains(provider)
                    )
                }
            }
        )
        appState.initializeQuotaProducts()
        return (appState, suite)
    }

    @Test @MainActor
    func nonZCodeCLIRefreshDoesNotReadZCodeKey() async {
        let keyStore = MemoryZCodeKeyStore(value: "unused-key")
        let (appState, suite) = selectedAppState(
            [.kimiCode],
            zCodeAPIKeyStore: keyStore
        )
        defer { TestPreferences.remove(suite) }
        keyStore.loadCount = 0
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCLIQuotas: { providers, key, _ in
                #expect(providers == [.kimiCode])
                #expect(key == nil)
                return []
            }
        )

        await coordinator.refreshCLIProviders([.kimiCode])

        #expect(keyStore.loadCount == 0)
    }

    private func snapshot(
        utilization: Double,
        dataAsOf: Date?,
        fetchedAt: Date? = nil,
        status: ProviderRateLimit.Status = .ok
    ) -> ProviderRateLimit {
        ProviderRateLimit(
            provider: .codex,
            sevenDay: RateLimitWindow(utilization: utilization),
            status: status,
            fetchedAt: fetchedAt,
            dataAsOf: dataAsOf
        )
    }

    @Test
    func newerFallbackMayReplaceCurrentSnapshot() {
        let current = snapshot(
            utilization: 40,
            dataAsOf: Date(timeIntervalSince1970: 100)
        )
        let fallback = snapshot(
            utilization: 50,
            dataAsOf: Date(timeIntervalSince1970: 200)
        )

        #expect(RateLimitCoordinator.isNewerSnapshot(fallback, than: current))
    }

    @Test
    func olderFallbackCannotMakeDisplayedDataGoBackwards() {
        let current = snapshot(
            utilization: 50,
            dataAsOf: Date(timeIntervalSince1970: 200)
        )
        let fallback = snapshot(
            utilization: 40,
            dataAsOf: Date(timeIntervalSince1970: 100)
        )

        #expect(!RateLimitCoordinator.isNewerSnapshot(fallback, than: current))
    }

    @Test
    func fetchedAtIsUsedOnlyWhenDataAsOfIsUnavailable() {
        let current = snapshot(
            utilization: 40,
            dataAsOf: nil,
            fetchedAt: Date(timeIntervalSince1970: 100)
        )
        let fallback = snapshot(
            utilization: 50,
            dataAsOf: nil,
            fetchedAt: Date(timeIntervalSince1970: 200)
        )

        #expect(RateLimitCoordinator.isNewerSnapshot(fallback, than: current))
    }

    @Test
    func nonOkFallbackNeverReplacesCurrentData() {
        let fallback = snapshot(
            utilization: 0,
            dataAsOf: Date(timeIntervalSince1970: 200),
            status: .noData
        )

        #expect(!RateLimitCoordinator.isNewerSnapshot(fallback, than: nil))
    }

    @Test @MainActor
    func concurrentCodexRefreshesShareOneLiveRequest() async {
        let appState = AppState()
        var fetchCount = 0
        let producedAt = Date(timeIntervalSince1970: 200)
        let live = snapshot(utilization: 50, dataAsOf: producedAt)
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCodexLive: {
                fetchCount += 1
                try await Task.sleep(for: .milliseconds(50))
                return live
            },
            loadCodexCache: { nil },
            readCodexFallback: {
                ProviderRateLimit(provider: .codex, status: .noData)
            }
        )

        let first = Task { @MainActor in await coordinator.refreshCodex() }
        let second = Task { @MainActor in await coordinator.refreshCodex() }
        await first.value
        await second.value

        #expect(fetchCount == 1)
        #expect(appState.rateLimits.first(where: { $0.provider == .codex }) == live)
        #expect(!appState.isCodexRateLimitRefreshing)
    }

    @Test @MainActor
    func rejectedScopedCacheDoesNotPaintUnscopedSessionWhileLiveRequestIsPending() async {
        let (appState, suite) = selectedAppState([.codex])
        defer { TestPreferences.remove(suite) }
        var requestStarted = false
        var sessionReads = 0
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCodexLive: {
                requestStarted = true
                try await Task.sleep(for: .seconds(30))
                return self.snapshot(utilization: 2, dataAsOf: Date(timeIntervalSince1970: 300))
            },
            // Account/endpoint switches reject the old cache at this seam.
            loadCodexCache: { nil },
            readCodexFallback: {
                sessionReads += 1
                return self.snapshot(utilization: 99, dataAsOf: Date(timeIntervalSince1970: 200))
            }
        )
        let refresh = Task { @MainActor in await coordinator.refreshCodex() }
        while !requestStarted { await Task.yield() }
        #expect(appState.rateLimits.isEmpty)
        #expect(sessionReads == 0)
        coordinator.cancelAllRefreshes()
        await refresh.value
        #expect(appState.rateLimits.isEmpty)
    }

    @Test @MainActor
    func successfulCodexRefreshDoesNotScanSessions() async {
        let (appState, suite) = selectedAppState([.codex])
        defer { TestPreferences.remove(suite) }
        var sessionReads = 0
        let live = snapshot(utilization: 2, dataAsOf: Date(timeIntervalSince1970: 300))
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCodexLive: { live },
            loadCodexCache: { nil },
            readCodexFallback: {
                sessionReads += 1
                return self.snapshot(utilization: 99, dataAsOf: Date(timeIntervalSince1970: 200))
            }
        )
        await coordinator.refreshCodex()
        #expect(sessionReads == 0)
        #expect(appState.rateLimits.first(where: { $0.provider == .codex }) == live)
    }

    @Test @MainActor
    func failedCodexRequestScansSessionsOnceAndUsesNewerQuota() async {
        let (appState, suite) = selectedAppState([.codex])
        defer { TestPreferences.remove(suite) }
        let cached = snapshot(utilization: 0, dataAsOf: Date(timeIntervalSince1970: 100))
        let local = snapshot(utilization: 2, dataAsOf: Date(timeIntervalSince1970: 200))
        var sessionReads = 0
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCodexLive: {
                throw CodexUsageAPI.FetchError.transport(URLError(.timedOut))
            },
            loadCodexCache: { cached },
            readCodexFallback: {
                sessionReads += 1
                return local
            }
        )
        await coordinator.refreshCodex()
        #expect(sessionReads == 1)
        // The newer session reading wins and carries why the endpoint failed.
        var expected = local
        expected.liveFailure = .endpointTimedOut
        #expect(appState.rateLimits.first(where: { $0.provider == .codex }) == expected)
        #expect(!appState.isCodexRateLimitRefreshing)
    }

    /// Holds reads until `open()`, so a test can act while they run.
    @MainActor
    private final class Gate {
        private(set) var reads = 0
        private var isOpen = false
        private var held: [CheckedContinuation<Void, Never>] = []

        func pass() async {
            reads += 1
            if !isOpen { await withCheckedContinuation { held.append($0) } }
        }

        func open() {
            isOpen = true
            held.forEach { $0.resume() }
            held.removeAll()
        }
    }

    /// Every adapter's live read, made by `read`.
    @MainActor
    private func coordinator(
        _ appState: AppState, read: @escaping @MainActor ([ProviderRateLimit.Provider]) async throws -> Void
    ) -> RateLimitCoordinator {
        func answer(_ provider: ProviderRateLimit.Provider) -> ProviderRateLimit {
            ProviderRateLimit(provider: provider, sevenDay: RateLimitWindow(utilization: 42), status: .ok,
                              fetchedAt: Date(), dataAsOf: Date(), source: .live)
        }
        return RateLimitCoordinator(
            appState: appState,
            fetchCodexLive: { try await read([.codex]); return answer(.codex) },
            loadCodexCache: { nil },
            readCodexFallback: { ProviderRateLimit(provider: .codex, status: .noData) },
            claudeNonessentialTrafficDisabled: { false },
            fetchClaudeLive: { try await read([.claudeCode]); return answer(.claudeCode) },
            loadClaudeCache: { nil },
            loadClaudeSignedInAccount: { nil },
            fetchOpenCodeGoLive: { try await read([.opencodeGo]); return answer(.opencodeGo) },
            fetchCLIQuotas: { providers, _, _ in try await read(providers); return providers.map(answer) }
        )
    }

    /// A read takes up to 20 s, a glance at the panel less: what the open
    /// started finishes and is kept, and the next open shows it.
    @Test @MainActor
    func closingThePanelKeepsTheReadsItStarted() async {
        let providers: [ProviderRateLimit.Provider] = [.codex, .claudeCode, .opencodeGo, .antigravity]
        let (appState, suite) = selectedAppState(providers)
        defer { TestPreferences.remove(suite) }
        let gate = Gate()
        appState.makeRateLimitCoordinator = { self.coordinator($0) { _ in await gate.pass() } }
        appState.startRateLimitCoordinator()

        appState.rateLimitPanelVisibilityChanged(visible: true)
        let opened = Task { @MainActor in await appState.refreshSelectedRateLimitsIfNeeded() }
        while gate.reads < providers.count { await Task.yield() }
        appState.rateLimitPanelVisibilityChanged(visible: false)
        #expect(providers.allSatisfy(appState.isRateLimitRefreshing))

        // Opened again while they still run: the same reads.
        appState.rateLimitPanelVisibilityChanged(visible: true)
        let reopened = Task { @MainActor in await appState.refreshSelectedRateLimitsIfNeeded() }
        await Task.yield()
        appState.rateLimitPanelVisibilityChanged(visible: false)
        gate.open()
        await opened.value
        await reopened.value
        for provider in providers {
            #expect(appState.rateLimits.first { $0.provider == provider }?.sevenDay?.utilization == 42)
            #expect(!appState.isRateLimitRefreshing(provider))
        }

        // Within 60 s the next open reads nothing again.
        await appState.refreshSelectedRateLimitsIfNeeded()
        #expect(gate.reads == providers.count)
    }

    @Test(arguments: [ProviderRateLimit.Provider.codex, .claudeCode, .opencodeGo, .antigravity])
    @MainActor
    func switchingAProductOffCancelsItsRead(provider: ProviderRateLimit.Provider) async {
        let (appState, suite) = selectedAppState([provider])
        defer { TestPreferences.remove(suite) }
        var started = 0
        var cancelled = 0
        appState.makeRateLimitCoordinator = {
            self.coordinator($0) { _ in
                started += 1
                do { try await Task.sleep(for: .seconds(30)) } catch { cancelled += 1; throw error }
            }
        }
        appState.startRateLimitCoordinator()
        let read = Task { @MainActor in await appState.refreshSelectedRateLimitsIfNeeded() }
        while started == 0 { await Task.yield() }

        await appState.setQuotaProductSelected(provider, selected: false)
        await read.value

        #expect(started == 1 && cancelled == 1)
        #expect(!appState.isRateLimitRefreshing(provider))
        #expect(appState.rateLimits.isEmpty)
    }

    /// Antigravity takes 4 to 20 s. The others are read in a call of their
    /// own before it, shown and done while it still runs; a retry of one of
    /// them meanwhile spins at once and is read after it.
    @Test @MainActor
    func antigravityDoesNotHoldTheOtherCLIProductsBack() async {
        let others: [ProviderRateLimit.Provider] = [.kimiCode, .grok, .cursor]
        let (appState, suite) = selectedAppState(others + [.antigravity])
        defer { TestPreferences.remove(suite) }
        let gate = Gate()
        var calls: [[ProviderRateLimit.Provider]] = []
        appState.makeRateLimitCoordinator = {
            self.coordinator($0) { providers in
                calls.append(providers)
                if providers == [.antigravity] { await gate.pass() }
            }
        }
        appState.startRateLimitCoordinator()
        let open = Task { @MainActor in await appState.refreshSelectedRateLimitsIfNeeded() }
        while gate.reads == 0 { await Task.yield() }

        #expect(calls == [others, [.antigravity]])
        #expect(appState.cliQuotaRefreshingProviders == [.antigravity])
        for provider in others {
            #expect(appState.rateLimits.first { $0.provider == provider }?.sevenDay?.utilization == 42)
        }
        #expect(appState.rateLimits.first { $0.provider == .antigravity }?.status == .noData)

        let retry = Task { @MainActor in await appState.refreshRateLimit(for: .kimiCode) }
        while !appState.isRateLimitRefreshing(.kimiCode) { await Task.yield() }
        #expect(calls.count == 2)
        gate.open()
        await open.value
        await retry.value
        #expect(calls == [others, [.antigravity], [.kimiCode]])
        #expect(appState.rateLimits.allSatisfy { $0.status == .ok })
        #expect(appState.cliQuotaRefreshingProviders.isEmpty)
    }

    @Test @MainActor
    func antigravityIsStillReadWhenTheCallBeforeItFails() async {
        let (appState, suite) = selectedAppState([.kimiCode, .antigravity])
        defer { TestPreferences.remove(suite) }
        let coordinator = coordinator(appState) { providers in
            if providers == [.kimiCode] { throw CLIBridge.CLIError.timeout }
        }
        await coordinator.refreshCLIProviders([.kimiCode, .antigravity])
        #expect(appState.rateLimits.first { $0.provider == .kimiCode }?.liveFailure == .cliTimedOut)
        #expect(appState.rateLimits.first { $0.provider == .antigravity }?.status == .ok)
        #expect(appState.cliQuotaRefreshingProviders.isEmpty)
    }

    /// Antigravity switched off while it is read: only its call stops, and the
    /// product waiting behind it is read.
    @Test @MainActor
    func switchingAntigravityOffLetsTheProductWaitingBehindItGo() async {
        let (appState, suite) = selectedAppState([.kimiCode, .antigravity])
        defer { TestPreferences.remove(suite) }
        var calls: [[ProviderRateLimit.Provider]] = []
        appState.makeRateLimitCoordinator = {
            self.coordinator($0) { providers in
                calls.append(providers)
                if providers == [.antigravity] { try await Task.sleep(for: .seconds(30)) }
            }
        }
        appState.startRateLimitCoordinator()
        let open = Task { @MainActor in await appState.refreshRateLimit(for: .antigravity) }
        while calls.isEmpty { await Task.yield() }
        let retry = Task { @MainActor in await appState.refreshRateLimit(for: .kimiCode) }
        while !appState.isRateLimitRefreshing(.kimiCode) { await Task.yield() }

        await appState.setQuotaProductSelected(.antigravity, selected: false)
        await open.value
        await retry.value
        #expect(calls == [[.antigravity], [.kimiCode]])
        #expect(appState.rateLimits.map(\.provider) == [.kimiCode])
        #expect(appState.cliQuotaRefreshingProviders.isEmpty)
    }

    /// Switched off while it waits behind a running call: it stops spinning at
    /// once and is not read, and that call goes on.
    @Test @MainActor
    func switchingAWaitingCLIProductOffTakesItOutOfTheQueue() async {
        let (appState, suite) = selectedAppState([.kimiCode, .antigravity])
        defer { TestPreferences.remove(suite) }
        let gate = Gate()
        var calls: [[ProviderRateLimit.Provider]] = []
        appState.makeRateLimitCoordinator = {
            self.coordinator($0) { providers in
                calls.append(providers)
                await gate.pass()
            }
        }
        appState.startRateLimitCoordinator()
        let open = Task { @MainActor in await appState.refreshSelectedRateLimitsIfNeeded() }
        while gate.reads == 0 { await Task.yield() }
        #expect(appState.cliQuotaRefreshingProviders == [.kimiCode, .antigravity])

        await appState.setQuotaProductSelected(.antigravity, selected: false)
        #expect(appState.cliQuotaRefreshingProviders == [.kimiCode])
        gate.open()
        await open.value

        #expect(calls == [[.kimiCode]])
        #expect(appState.rateLimits.map(\.provider) == [.kimiCode])
        #expect(appState.rateLimits.first?.status == .ok)
        #expect(appState.cliQuotaRefreshingProviders.isEmpty)
    }

    /// The CLI products share one read. Stopping it for one of them must not
    /// cost the others the read the open asked for. The next call waits for
    /// the stopped process to end, the callers wait for all of it, and nothing
    /// stops spinning in between.
    @Test @MainActor
    func stoppingASharedCLIReadForOneProductReadsTheOthersAgain() async throws {
        let (appState, suite) = selectedAppState([.kimiCode, .zCode, .antigravity], zCodeAPIKey: "old-key")
        defer { TestPreferences.remove(suite) }
        var calls: [Set<ProviderRateLimit.Provider>] = []
        var running = 0
        var mostAtOnce = 0
        appState.makeRateLimitCoordinator = {
            self.coordinator($0) { providers in
                calls.append(Set(providers))
                running += 1
                mostAtOnce = max(mostAtOnce, running)
                defer { running -= 1 }
                guard calls.count < 3 else { return }
                do { try await Task.sleep(for: .seconds(30)) } catch {
                    // A stopped process takes a moment to exit.
                    for _ in 0..<100 { await Task.yield() }
                    throw error
                }
            }
        }
        appState.startRateLimitCoordinator()
        let read = Task { @MainActor in await appState.refreshSelectedRateLimitsIfNeeded() }
        while calls.count < 1 { await Task.yield() }

        try appState.storeZCodeAPIKey("new-key")
        #expect(appState.cliQuotaRefreshingProviders == [.kimiCode, .zCode, .antigravity])
        while calls.count < 2 { await Task.yield() }
        #expect(appState.cliQuotaRefreshingProviders == [.kimiCode, .zCode, .antigravity])
        await appState.setQuotaProductSelected(.kimiCode, selected: false)
        #expect(appState.cliQuotaRefreshingProviders == [.zCode, .antigravity])
        await read.value

        #expect(mostAtOnce == 1)
        #expect(calls == [[.kimiCode, .zCode], [.kimiCode, .zCode], [.zCode], [.antigravity]])
        #expect(Set(appState.rateLimits.filter { $0.status == .ok }.map(\.provider)) == [.zCode, .antigravity])
        #expect(appState.cliQuotaRefreshingProviders.isEmpty)
    }

    @Test @MainActor
    func switchingOffAProductThatIsNotBeingReadLeavesTheRunningReadAlone() async {
        let (appState, suite) = selectedAppState([.kimiCode, .antigravity])
        defer { TestPreferences.remove(suite) }
        let gate = Gate()
        appState.makeRateLimitCoordinator = { self.coordinator($0) { _ in await gate.pass() } }
        appState.startRateLimitCoordinator()
        let read = Task { @MainActor in await appState.refreshRateLimit(for: .antigravity) }
        while gate.reads == 0 { await Task.yield() }

        await appState.setQuotaProductSelected(.kimiCode, selected: false)
        #expect(appState.isRateLimitRefreshing(.antigravity))
        gate.open()
        await read.value

        #expect(gate.reads == 1)
        #expect(appState.rateLimits.first { $0.provider == .antigravity }?.status == .ok)
    }

    @Test @MainActor
    func quittingCancelsCodexRefreshWithoutPublishingLateData() async {
        let appState = AppState()
        var requestStarted = false
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCodexLive: {
                requestStarted = true
                try await Task.sleep(for: .seconds(30))
                return self.snapshot(
                    utilization: 99,
                    dataAsOf: Date(timeIntervalSince1970: 300)
                )
            },
            loadCodexCache: { nil },
            readCodexFallback: {
                ProviderRateLimit(provider: .codex, status: .noData)
            }
        )

        let refresh = Task { @MainActor in await coordinator.refreshCodex() }
        while !requestStarted { await Task.yield() }
        #expect(appState.isCodexRateLimitRefreshing)

        coordinator.cancelAllRefreshes()
        await refresh.value

        #expect(!appState.isCodexRateLimitRefreshing)
        #expect(appState.rateLimits.first(where: { $0.provider == .codex }) == nil)
    }

    @Test @MainActor
    func quittingStopsTheRunningCLICallAndTheWaitingOne() async {
        let (appState, suite) = selectedAppState([.kimiCode, .antigravity])
        defer { TestPreferences.remove(suite) }
        var calls: [[ProviderRateLimit.Provider]] = []
        var cancelled = 0
        let coordinator = coordinator(appState) { providers in
            calls.append(providers)
            do { try await Task.sleep(for: .seconds(30)) } catch { cancelled += 1; throw error }
        }
        let read = Task { @MainActor in await coordinator.refreshCLIProviders([.kimiCode, .antigravity]) }
        while calls.isEmpty { await Task.yield() }

        coordinator.cancelAllRefreshes()
        await read.value

        #expect(calls == [[.kimiCode]] && cancelled == 1)
        #expect(appState.rateLimits.isEmpty && appState.cliQuotaRefreshingProviders.isEmpty)
    }

    /// 「刷新额度」 pressed right before quitting: its task has not started yet.
    @Test @MainActor
    func quittingStopsAFullRefreshBeforeItStarts() async {
        let (appState, suite) = selectedAppState([.codex, .kimiCode])
        defer { TestPreferences.remove(suite) }
        var reads = 0
        let coordinator = coordinator(appState) { _ in reads += 1 }
        let refresh = Task { @MainActor in await coordinator.refreshAll() }
        let quit = Task { @MainActor in coordinator.cancelAllRefreshes() }
        await refresh.value
        await quit.value
        #expect(reads == 0)
        #expect(!appState.isCodexRateLimitRefreshing && appState.cliQuotaRefreshingProviders.isEmpty)
    }

    /// A genuine endpoint failure with no usable fallback must remain visible;
    /// treating it as `.noData` hides the card and makes retry unreachable.
    @Test @MainActor
    func codexTransportFailureWithoutFallbackSurfacesRetryableError() async {
        let appState = AppState()
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCodexLive: {
                throw CodexUsageAPI.FetchError.transport(URLError(.notConnectedToInternet))
            },
            loadCodexCache: { nil },
            readCodexFallback: {
                ProviderRateLimit(provider: .codex, status: .noData)
            }
        )

        await coordinator.refreshCodex()

        #expect(
            appState.rateLimits.first(where: { $0.provider == .codex })?.status
                == .retryableError
        )
        #expect(appState.rateLimits.first { $0.provider == .codex }?.liveFailure
            == .endpointUnreachable)
    }

    /// A machine with no Codex OAuth login and no sessions is an absent feature,
    /// not a noisy network error; keep the plain `.noData` card (no retry).
    @Test @MainActor
    func missingCodexLoginWithoutFallbackStaysQuiet() async {
        let appState = AppState()
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCodexLive: { throw CodexUsageAPI.FetchError.notLoggedIn },
            loadCodexCache: { nil },
            readCodexFallback: {
                ProviderRateLimit(provider: .codex, status: .noData)
            }
        )

        await coordinator.refreshCodex()

        #expect(
            appState.rateLimits.first(where: { $0.provider == .codex })?.status == .noData
        )
    }

    @Test @MainActor
    func unselectedProviderDoesNotStartItsFetcher() async {
        let suite = TestPreferences.makeDomain("RateLimitCoordinatorTests")
        let defaults = UserDefaults(suiteName: suite)!
        defer { TestPreferences.remove(suite) }
        let appState = AppState(quotaDefaults: defaults)
        appState.codexRateLimitEnabled = false
        var fetchCount = 0
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCodexLive: {
                fetchCount += 1
                return self.snapshot(utilization: 1, dataAsOf: Date())
            },
            loadCodexCache: { nil },
            readCodexFallback: {
                ProviderRateLimit(provider: .codex, status: .noData)
            }
        )

        await coordinator.refreshCodex()

        #expect(fetchCount == 0)
        #expect(appState.rateLimits.allSatisfy { $0.provider != .codex })
    }

    @Test @MainActor
    func unselectedCLIProviderDoesNotStartItsFetcher() async {
        let (appState, suite) = selectedAppState([.codex])
        defer { TestPreferences.remove(suite) }
        var fetchCount = 0
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCLIQuotas: { _, _, _ in
                fetchCount += 1
                return []
            }
        )

        await coordinator.refreshCLIProviders([.kimiCode])

        #expect(fetchCount == 0)
        #expect(appState.rateLimits.allSatisfy { $0.provider != .kimiCode })
    }

    @Test @MainActor
    func selectedGrokCursorAndAntigravityUseTheSharedCLI() async {
        let (appState, suite) = selectedAppState([.grok, .cursor, .antigravity])
        defer { TestPreferences.remove(suite) }
        var calls: [[ProviderRateLimit.Provider]] = []
        let grok = ProviderRateLimit(
            provider: .grok,
            meters: [RateLimitMeter(
                id: "subscription-credits",
                label: "7d",
                window: RateLimitWindow(utilization: 30)
            )],
            planLabel: "X Premium+",
            status: .ok,
            fetchedAt: Date(),
            dataAsOf: Date()
        )
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCLIQuotas: { providers, key, _ in
                calls.append(providers)
                #expect(key == nil)
                return [grok]
            }
        )

        await coordinator.refreshCLIProviders([.grok, .cursor, .antigravity])

        #expect(calls == [[.grok, .cursor], [.antigravity]])
        #expect(appState.rateLimits.first(where: { $0.provider == .grok }) == grok)
        #expect(appState.rateLimits.first(where: { $0.provider == .cursor })?.status == .retryableError)
        #expect(appState.rateLimits.first(where: { $0.provider == .antigravity })?.status == .retryableError)
    }

    @Test @MainActor
    func cliProviderFailureDoesNotReplaceAnotherProvidersSuccess() async {
        let (appState, suite) = selectedAppState(
            [.kimiCode, .zCode],
            zCodeAPIKey: "fixture-key"
        )
        defer { TestPreferences.remove(suite) }
        let kimi = ProviderRateLimit(
            provider: .kimiCode,
            meters: [RateLimitMeter(
                id: "weekly",
                label: "7d",
                window: RateLimitWindow(utilization: 40)
            )],
            status: .ok,
            fetchedAt: Date(),
            dataAsOf: Date()
        )
        let zCode = ProviderRateLimit(
            provider: .zCode,
            status: .retryableError,
            fetchedAt: Date()
        )
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCLIQuotas: { providers, key, region in
                #expect(providers == [.kimiCode, .zCode])
                #expect(key == "fixture-key")
                #expect(region == .bigModel)
                return [kimi, zCode]
            }
        )

        await coordinator.refreshCLIProviders([.kimiCode, .zCode])

        #expect(appState.rateLimits.first(where: { $0.provider == .kimiCode }) == kimi)
        #expect(
            appState.rateLimits.first(where: { $0.provider == .zCode })?.status
                == .retryableError
        )
        #expect(appState.cliQuotaRefreshingProviders.isEmpty)
    }

    @Test @MainActor
    func replacingZCodeKeyClearsOldSuccessBeforeNewKeyFailure() async throws {
        let (appState, suite) = selectedAppState(
            [.zCode],
            zCodeAPIKey: "old-key"
        )
        defer { TestPreferences.remove(suite) }
        let old = ProviderRateLimit(
            provider: .zCode,
            meters: [RateLimitMeter(
                id: "five-hour",
                label: "5h",
                window: RateLimitWindow(utilization: 25)
            )],
            status: .ok,
            fetchedAt: Date(),
            dataAsOf: Date()
        )
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCLIQuotas: { _, key, _ in
                if key == "old-key" { return [old] }
                #expect(key == "new-key")
                return [ProviderRateLimit(
                    provider: .zCode,
                    status: .retryableError,
                    fetchedAt: Date()
                )]
            }
        )

        await coordinator.refreshCLIProviders([.zCode])
        #expect(appState.rateLimits.first(where: { $0.provider == .zCode }) == old)

        try appState.storeZCodeAPIKey("new-key")
        #expect(appState.rateLimits.allSatisfy { $0.provider != .zCode })

        await coordinator.refreshCLIProviders([.zCode])
        #expect(
            appState.rateLimits.first(where: { $0.provider == .zCode })?.status
                == .retryableError
        )
    }

    @Test @MainActor
    func lateZCodeResponseFromReplacedKeyCannotPublish() async throws {
        let (appState, suite) = selectedAppState(
            [.zCode],
            zCodeAPIKey: "old-key"
        )
        defer { TestPreferences.remove(suite) }
        var requestStarted = false
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCLIQuotas: { _, key, _ in
                #expect(key == "old-key")
                requestStarted = true
                try await Task.sleep(for: .milliseconds(50))
                return [ProviderRateLimit(
                    provider: .zCode,
                    meters: [RateLimitMeter(
                        id: "five-hour",
                        label: "5h",
                        window: RateLimitWindow(utilization: 99)
                    )],
                    status: .ok,
                    fetchedAt: Date(),
                    dataAsOf: Date()
                )]
            }
        )

        let refresh = Task { @MainActor in
            await coordinator.refreshCLIProviders([.zCode])
        }
        while !requestStarted { await Task.yield() }
        try appState.storeZCodeAPIKey("new-key")
        await refresh.value

        #expect(appState.rateLimits.allSatisfy { $0.provider != .zCode })
    }

    /// A read queued behind one that is stopped still runs: another product
    /// asked for it.
    @Test @MainActor
    func stoppingACLIReadStartsTheOneQueuedBehindIt() async {
        let (appState, suite) = selectedAppState([.kimiCode, .zCode])
        defer { TestPreferences.remove(suite) }
        var calls: [[ProviderRateLimit.Provider]] = []
        var firstRequestStarted = false
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCLIQuotas: { providers, _, _ in
                calls.append(providers)
                if !firstRequestStarted {
                    firstRequestStarted = true
                    try await Task.sleep(for: .seconds(30))
                }
                return []
            }
        )

        let active = Task { @MainActor in
            await coordinator.refreshCLIProviders([.kimiCode])
        }
        while !firstRequestStarted { await Task.yield() }
        let queued = Task { @MainActor in
            await coordinator.refreshCLIProviders([.zCode])
        }
        try? await Task.sleep(for: .milliseconds(10))

        await appState.setQuotaProductSelected(.kimiCode, selected: false)
        coordinator.cancelRefresh(for: .kimiCode)
        await active.value
        await queued.value

        #expect(calls == [[.kimiCode], [.zCode]])
        #expect(appState.cliQuotaRefreshingProviders.isEmpty)
    }

    private func claudeSnapshot(
        utilization: Double,
        dataAsOf: Date?
    ) -> ProviderRateLimit {
        ProviderRateLimit(
            provider: .claudeCode,
            fiveHour: RateLimitWindow(utilization: utilization),
            status: .ok,
            fetchedAt: dataAsOf,
            dataAsOf: dataAsOf
        )
    }

    /// Exercise both actual source formats. The probe answers on stdio and
    /// the cache is a fixture file; neither contains a real account.
    @Test @MainActor
    func claudeRetainsOnlyLiveModelWindowsForTheSameAccountBeforeReset() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let binary = dir.appendingPathComponent("claude")
        let rows: [[String: Any]] = [
            ["kind": "weekly_scoped", "group": "weekly", "percent": 91,
             "scope": ["model": ["display_name": "Fable"]], "resets_at": "2099-01-01T00:00:00Z"],
            ["kind": "weekly_scoped", "group": "weekly", "percent": 80,
             "scope": ["model": ["display_name": "Expired"]], "resets_at": "2000-01-01T00:00:00Z"],
            ["kind": "weekly_scoped", "group": "weekly", "percent": 12,
             "scope": ["model": ["display_name": "Undated"]], "resets_at": NSNull()],
        ]
        let reply: [String: Any] = ["type": "control_response", "response": [
            "request_id": "vibe-usage", "subtype": "success", "response": [
                "rate_limits": ["seven_day": ["utilization": 42], "limits": rows],
            ],
        ]]
        try JSONSerialization.data(withJSONObject: reply).write(to: dir.appendingPathComponent("usage.json"))
        let script = #"""
        #!/bin/sh
        read -r request
        echo '{"type":"control_response","response":{"request_id":"vibe-init","subtype":"success","response":{"account":{"email":"a@example.invalid"}}}}'
        read -r request
        cat "$(dirname "$0")/usage.json"
        echo
        """#
        try Data(script.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let live = try await ClaudeUsageProbe.fetch(
            candidates: [.init(url: binary, kind: .cli, label: "fixture")],
            now: now.addingTimeInterval(-60), timeout: 5)
        #expect(live.modelScopedMeters.map(\.label) == ["Fable", "Expired", "Undated"])

        let (state, suite) = selectedAppState([.claudeCode])
        defer { TestPreferences.remove(suite) }
        var nextLive: ProviderRateLimit? = live
        var cache: ProviderRateLimit?
        var signedIn: ClaudeQuotaAccountScope?
        var duringProbe: ProviderRateLimit?
        let coordinator = RateLimitCoordinator(appState: state,
            claudeNonessentialTrafficDisabled: { false },
            fetchClaudeLive: {
                duringProbe = state.rateLimits.first { $0.provider == .claudeCode }
                guard let nextLive else { throw ClaudeUsageProbe.ProbeError.timedOut }
                return nextLive
            }, loadClaudeCache: { cache }, loadClaudeSignedInAccount: { signedIn })
        func cached(_ account: String?, at time: Date, limits: [[String: Any]]? = nil) throws -> ProviderRateLimit {
            var profile = ["accountUuid": "id", "organizationName": ""]
            profile["emailAddress"] = account
            var usage: [String: Any] = ["seven_day": ["utilization": 55]]
            usage["limits"] = limits
            let file: [String: Any] = [
                "oauthAccount": profile,
                "cachedUsageUtilization": ["accountUuid": "id", "fetchedAtMs": time.timeIntervalSince1970 * 1000,
                                           "utilization": usage],
            ]
            let url = dir.appendingPathComponent("cache.json")
            try JSONSerialization.data(withJSONObject: file).write(to: url)
            return try #require(ClaudeUsageCache.configSnapshot(from: url, now: now))
        }
        for account in ["a@example.invalid", "b@example.invalid", nil] {
            // Both sides of the existing whole-card freshness comparison.
            for age in [10.0, 100.0] {
                nextLive = live
                cache = nil
                await coordinator.refreshClaude()
                nextLive = nil
                cache = try cached(account, at: now.addingTimeInterval(-age))
                // The same file says who is signed in (vibe-usage-windows#181).
                signedIn = ClaudeUsageCache.signedInAccount(from: dir.appendingPathComponent("cache.json"))
                await coordinator.refreshClaude()
                let expected = account == "a@example.invalid" ? ["Fable"] : []
                #expect(duringProbe?.modelScopedMeters.map(\.label) == expected)
                #expect(duringProbe?.sevenDay?.utilization == (age < 60 ? 55 : 42))
                #expect(state.rateLimits.first?.modelScopedMeters.map(\.label) == expected)
                #expect(state.rateLimits.first?.liveFailure == .claudeTimedOut)
                // Signed in to B now: A's older live 42 % is not kept, B's own cache shows.
                let switched = account == "b@example.invalid"
                #expect(state.rateLimits.first?.sevenDay?.utilization == (switched || age < 60 ? 55 : 42))
                #expect(state.rateLimits.first?.source == (switched || age < 60 ? .cache : .live))
            }
        }

        // A newer cache may paint its own percentage while probing. Only an
        // actual live observation is eligible to fill the next live omission.
        cache = nil
        nextLive = live
        await coordinator.refreshClaude()
        var cacheRow = rows[0]
        cacheRow["percent"] = 94
        cache = try cached("a@example.invalid", at: now, limits: [cacheRow])
        let missing = try #require(ClaudeUsageProbe.parse(["rate_limits": ["seven_day": ["utilization": 42]]], now: now))
        nextLive = missing
        nextLive?.claudeAccountScope = live.claudeAccountScope
        await coordinator.refreshClaude()
        #expect(duringProbe?.modelScopedMeters.map { $0.window.utilization } == [94])
        #expect(state.rateLimits.first?.modelScopedMeters.map { $0.window.utilization } == [91])

        // The disk list withdraws Fable. A missing field in the following
        // live reply cannot revive the superseded observation.
        cache = try cached("a@example.invalid", at: now, limits: [])
        await coordinator.refreshClaude()
        #expect(duringProbe?.modelScopedMeters.isEmpty == true)
        #expect(state.rateLimits.first?.modelScopedMeters.isEmpty == true)
    }

    /// vibe-usage-windows#181: after Claude Code switched to another account,
    /// a failed first read does not keep the previous account's numbers or
    /// plan. Only clear evidence counts: both accounts known and different.
    @Test @MainActor
    func failedReadDoesNotKeepAnotherAccountsNumbers() async throws {
        let now = Date()
        let a = ClaudeQuotaAccountScope(email: "a@example.invalid", organization: nil)
        let b = ClaudeQuotaAccountScope(email: "b@example.invalid", organization: nil)
        func reading(_ account: ClaudeQuotaAccountScope?, sevenDay: Double, at time: Date,
                     cached: Bool = false) throws -> ProviderRateLimit {
            var result = try #require(ClaudeUsageProbe.parse(
                ["subscription_type": "pro", "rate_limits": ["seven_day": ["utilization": sevenDay]]], now: time))
            result.claudeAccountScope = account
            if cached {
                result.source = .cache
                result.planLabel = nil
            }
            return result
        }
        // B's own cache, written before A's live reading.
        let bCache = try reading(b, sevenDay: 23, at: now.addingTimeInterval(-600), cached: true)
        func afterFailure(shown: ClaudeQuotaAccountScope?, signedIn: ClaudeQuotaAccountScope?,
                          cache: ProviderRateLimit?) async throws -> ProviderRateLimit? {
            let (state, suite) = selectedAppState([.claudeCode])
            defer { TestPreferences.remove(suite) }
            var next: ProviderRateLimit? = try reading(shown, sevenDay: 70, at: now)
            var disk: ProviderRateLimit?
            let coordinator = RateLimitCoordinator(appState: state,
                claudeNonessentialTrafficDisabled: { false },
                fetchClaudeLive: {
                    guard let next else { throw ClaudeUsageProbe.ProbeError.timedOut }
                    return next
                }, loadClaudeCache: { disk }, loadClaudeSignedInAccount: { signedIn })
            await coordinator.refreshClaude()
            next = nil
            disk = cache
            await coordinator.refreshClaude()
            return state.rateLimits.first { $0.provider == .claudeCode }
        }

        // A's reading, signed in to B, A's cache refused by its account check.
        let switchedRead = try await afterFailure(shown: a, signedIn: b, cache: nil)
        let switched = try #require(switchedRead)
        #expect(switched.status == .retryableError)
        #expect(switched.sevenDay == nil && switched.planLabel == nil)
        #expect(switched.liveFailure == .claudeTimedOut)

        // A cache still marked as A's is not shown either.
        let aCache = try reading(a, sevenDay: 47, at: now.addingTimeInterval(-600), cached: true)
        let staleRead = try await afterFailure(shown: a, signedIn: b, cache: aCache)
        let stale = try #require(staleRead)
        #expect(stale.status == .retryableError && stale.sevenDay == nil && stale.planLabel == nil)

        // B's own cache takes over, even though it is older than A's reading.
        let bRead = try await afterFailure(shown: a, signedIn: b, cache: bCache)
        let bShown = try #require(bRead)
        #expect(bShown.source == .cache && bShown.sevenDay?.utilization == 23 && bShown.planLabel == nil)
        #expect(bShown.claudeAccountScope == b && bShown.liveFailure == .claudeTimedOut)

        // Still A, or either account unknown: the newer live numbers stay.
        for (shown, signedIn) in [(a, a), (a, nil), (nil, b)] {
            let keptRead = try await afterFailure(shown: shown, signedIn: signedIn, cache: nil)
            let kept = try #require(keptRead)
            #expect(kept.source == .live && kept.sevenDay?.utilization == 70 && kept.planLabel == "Pro")
            #expect(kept.liveFailure == .claudeTimedOut)
        }
    }

    /// A Claude reading kept through failed live reads is not parsed again, so a
    /// window whose reset passed meanwhile loses its length as a fresh parse would
    /// (vibe-usage-windows#181); otherwise the classic card draws its time bar full.
    /// The same reading on both sides of its 5h reset; 7d is still running.
    @Test @MainActor
    func keptClaudeReadingLosesWindowLengthsOnceTheirResetPassed() async throws {
        let now = Date()
        func reading(fiveHourResetsIn seconds: TimeInterval) -> ProviderRateLimit {
            ProviderRateLimit(
                provider: .claudeCode,
                fiveHour: RateLimitWindow(utilization: 64, resetsAt: now.addingTimeInterval(seconds),
                                          windowDuration: ClaudeUsageProbe.fiveHourDuration),
                sevenDay: RateLimitWindow(utilization: 31, resetsAt: now.addingTimeInterval(3 * 86_400),
                                          windowDuration: ClaudeUsageProbe.sevenDayDuration),
                status: .ok, fetchedAt: now, dataAsOf: now, source: .live)
        }
        for (resetsIn, keepsLength) in [(3600.0, true), (-60.0, false)] {
            let (state, suite) = selectedAppState([.claudeCode])
            defer { TestPreferences.remove(suite) }
            // Stored as read before its reset; then every live read fails.
            var next: ProviderRateLimit? = reading(fiveHourResetsIn: resetsIn)
            let coordinator = RateLimitCoordinator(appState: state,
                claudeNonessentialTrafficDisabled: { false },
                fetchClaudeLive: {
                    guard let next else { throw ClaudeUsageProbe.ProbeError.timedOut }
                    return next
                }, loadClaudeCache: { nil })
            await coordinator.refreshClaude()
            next = nil
            for _ in 0..<2 {
                await coordinator.refreshClaude()
                let kept = try #require(state.rateLimits.first { $0.provider == .claudeCode })
                #expect(kept.liveFailure == .claudeTimedOut)
                #expect(kept.fiveHour?.utilization == 64)
                #expect((kept.fiveHour?.windowDuration != nil) == keepsLength)
                #expect(kept.sevenDay?.windowDuration == ClaudeUsageProbe.sevenDayDuration)
            }
        }

        // The rule itself, on one reading at two instants.
        var shown = reading(fiveHourResetsIn: 3600)
        shown.modelScopedMeters = [RateLimitMeter(id: "Fable", label: "Fable", window: shown.fiveHour!)]
        var before = shown
        before.dropWindowLengthsPastReset(now: now.addingTimeInterval(3540))
        #expect(before == shown)
        var after = shown
        after.dropWindowLengthsPastReset(now: now.addingTimeInterval(3660))
        #expect(after.fiveHour == RateLimitWindow(utilization: 64, resetsAt: now.addingTimeInterval(3600), windowDuration: nil))
        #expect(after.modelScopedMeters.first?.window.windowDuration == nil)
        #expect(after.sevenDay == shown.sevenDay)
    }

    /// The failure branch applies the rule itself, also when the reason repeats: a
    /// card that already shows this reason with a 5h past its reset (as when the
    /// reset passes between the paint and the probe's answer) loses that length.
    @Test @MainActor
    func repeatedFailureStillDropsAKeptLengthPastItsReset() async throws {
        let (state, suite) = selectedAppState([.claudeCode])
        defer { TestPreferences.remove(suite) }
        let now = Date()
        var shown = ProviderRateLimit(
            provider: .claudeCode,
            fiveHour: RateLimitWindow(utilization: 64, resetsAt: now.addingTimeInterval(-60),
                                      windowDuration: ClaudeUsageProbe.fiveHourDuration),
            status: .ok, fetchedAt: now, dataAsOf: now, source: .live)
        shown.liveFailure = .claudeTimedOut
        let coordinator = RateLimitCoordinator(appState: state,
            claudeNonessentialTrafficDisabled: { false },
            fetchClaudeLive: {
                // After the paint: the card as it stood when the reset passed.
                state.rateLimits = [shown]
                throw ClaudeUsageProbe.ProbeError.timedOut
            }, loadClaudeCache: { nil })
        await coordinator.refreshClaude()
        let kept = try #require(state.rateLimits.first { $0.provider == .claudeCode })
        #expect(kept.liveFailure == .claudeTimedOut)
        #expect(kept.fiveHour?.utilization == 64)
        #expect(kept.fiveHour?.windowDuration == nil)
    }

    /// The cache paint keeps the card's newer classic windows when the cache is
    /// older; those are not parsed again either.
    @Test @MainActor
    func olderCachePaintDropsTheKeptWindowLengthPastItsReset() async throws {
        let (state, suite) = selectedAppState([.claudeCode])
        defer { TestPreferences.remove(suite) }
        let now = Date()
        let live = ProviderRateLimit(
            provider: .claudeCode,
            fiveHour: RateLimitWindow(utilization: 64, resetsAt: now.addingTimeInterval(-60),
                                      windowDuration: ClaudeUsageProbe.fiveHourDuration),
            status: .ok, fetchedAt: now, dataAsOf: now, source: .live)
        let older = ProviderRateLimit(provider: .claudeCode, sevenDay: RateLimitWindow(utilization: 20),
                                      status: .ok, fetchedAt: now, dataAsOf: now.addingTimeInterval(-600), source: .cache)
        var cache: ProviderRateLimit?
        var duringProbe: ProviderRateLimit?
        let coordinator = RateLimitCoordinator(appState: state,
            claudeNonessentialTrafficDisabled: { false },
            fetchClaudeLive: {
                duringProbe = state.rateLimits.first { $0.provider == .claudeCode }
                return live
            }, loadClaudeCache: { cache })
        await coordinator.refreshClaude()
        cache = older
        await coordinator.refreshClaude()
        #expect(duringProbe?.source == .live)
        #expect(duringProbe?.fiveHour?.utilization == 64)
        #expect(duringProbe?.fiveHour?.windowDuration == nil)
    }

    @Test @MainActor
    func liveLimitsReplacePreviousModelsEvenWhenTheyContainNoModelRows() async throws {
        let (state, suite) = selectedAppState([.claudeCode])
        defer { TestPreferences.remove(suite) }
        let now = Date()
        func model(_ name: String) -> [String: Any] {
            ["kind": "weekly_scoped", "group": "weekly", "percent": 50,
             "resets_at": now.timeIntervalSince1970 + 3600, "scope": ["model": ["display_name": name]]]
        }
        func live(_ rows: [[String: Any]]?, organization: String = "Fixture") throws -> ProviderRateLimit {
            var usage: [String: Any] = ["seven_day": ["utilization": 15]]
            usage["limits"] = rows
            var result = try #require(ClaudeUsageProbe.parse(["rate_limits": usage], now: now))
            result.claudeAccountScope = ClaudeQuotaAccountScope(email: "a@example.invalid", organization: organization)
            return result
        }
        var next = try live(nil)
        let coordinator = RateLimitCoordinator(appState: state, claudeNonessentialTrafficDisabled: { false },
            fetchClaudeLive: { next }, loadClaudeCache: { nil })
        let surface: [String: Any] = ["kind": "weekly_scoped", "group": "weekly", "percent": 20,
                                      "scope": ["surface": ["display_name": "Code"]]]
        for (rows, expectedNames) in [([model("Other")], ["Other"]), ([surface], []), ([], [])] {
            next = try live([model("Fable"), model("Other")])
            await coordinator.refreshClaude()
            next = try live(rows)
            await coordinator.refreshClaude()
            #expect(state.rateLimits.first?.modelScopedMeters.map(\.label) == expectedNames)
            next = try live(nil)
            await coordinator.refreshClaude()
            #expect(state.rateLimits.first?.modelScopedMeters.map(\.label) == expectedNames)
        }
        next = try live([model("Fable")])
        await coordinator.refreshClaude()
        next = try live(nil, organization: "Second")
        await coordinator.refreshClaude()
        #expect(state.rateLimits.first?.modelScopedMeters.isEmpty == true)
    }

    @Test @MainActor
    func repeatedCacheReadShowsReportedModelWhileLiveReadingIsPaused() async {
        let (state, suite) = selectedAppState([.claudeCode])
        defer { TestPreferences.remove(suite) }
        let meter = RateLimitMeter(id: "Fable", label: "Fable", window: RateLimitWindow(
            utilization: 70, resetsAt: Date().addingTimeInterval(3600), windowDuration: 7 * 86_400))
        var cached = ProviderRateLimit(provider: .claudeCode, modelScopedMeters: [meter], hasClaudeLimits: true,
            sevenDay: RateLimitWindow(utilization: 15), status: .ok, dataAsOf: Date(), source: .cache)
        let coordinator = RateLimitCoordinator(appState: state,
            claudeNonessentialTrafficDisabled: { false },
            fetchClaudeLive: { throw EgressCheck.Paused(reason: .regionUnsupported("CN")) },
            loadClaudeCache: { cached })
        for _ in 0..<2 {
            await coordinator.refreshClaude()
            #expect(state.rateLimits.first?.modelScopedMeters == [meter])
            #expect(state.rateLimits.first?.source == .cache)
            #expect(state.rateLimits.first?.liveFailure == .egressRegionUnsupported("CN"))
        }
        cached.modelScopedMeters = []
        await coordinator.refreshClaude()
        #expect(state.rateLimits.first?.modelScopedMeters.isEmpty == true)
    }

    /// The cold-open contract: the on-disk cache paints first so the card is
    /// never blank during the probe's ~2.5s round trip, then the live reading
    /// replaces it.
    @Test @MainActor
    func claudeCachePaintsBeforeLiveProbeReplacesIt() async {
        let appState = AppState()
        appState.claudeRateLimitEnabled = true
        var paintedWhileProbing: ProviderRateLimit?

        let cached = claudeSnapshot(
            utilization: 10,
            dataAsOf: Date(timeIntervalSince1970: 100)
        )
        let live = claudeSnapshot(
            utilization: 42,
            dataAsOf: Date(timeIntervalSince1970: 200)
        )

        let coordinator = RateLimitCoordinator(
            appState: appState,
            claudeNonessentialTrafficDisabled: { false },
            fetchClaudeLive: {
                paintedWhileProbing = appState.rateLimits.first { $0.provider == .claudeCode }
                return live
            },
            loadClaudeCache: { cached }
        )

        await coordinator.refreshClaude()

        #expect(paintedWhileProbing == cached)
        #expect(appState.rateLimits.first { $0.provider == .claudeCode } == live)
        #expect(!appState.isClaudeRateLimitRefreshing)
    }

    /// A failing probe must not blank a card the cache already filled. The
    /// card keeps the cached numbers and only gains the fixed reason, so it
    /// can say it is showing the cache and why live did not replace it.
    @Test @MainActor
    func claudeProbeFailureKeepsCachedSnapshot() async {
        let appState = AppState()
        appState.claudeRateLimitEnabled = true
        var cached = claudeSnapshot(
            utilization: 10,
            dataAsOf: Date(timeIntervalSince1970: 100)
        )
        cached.source = .cache

        let coordinator = RateLimitCoordinator(
            appState: appState,
            claudeNonessentialTrafficDisabled: { false },
            fetchClaudeLive: { throw ClaudeUsageProbe.ProbeError.noBinary },
            loadClaudeCache: { cached }
        )

        await coordinator.refreshClaude()

        var expected = cached
        expected.liveFailure = .claudeBinaryNotFound
        #expect(appState.rateLimits.first { $0.provider == .claudeCode } == expected)
    }

    @Test @MainActor
    func claudeRefreshReadsNewerDiskDataAfterInitialCachePaint() async {
        let (appState, suite) = selectedAppState([.claudeCode])
        defer { TestPreferences.remove(suite) }
        var cached = claudeSnapshot(utilization: 10, dataAsOf: Date(timeIntervalSince1970: 100))
        let coordinator = RateLimitCoordinator(
            appState: appState,
            claudeNonessentialTrafficDisabled: { false },
            fetchClaudeLive: { throw ClaudeUsageProbe.ProbeError.limitsUnavailable },
            loadClaudeCache: { cached }
        )
        await coordinator.refreshClaude()
        #expect(appState.rateLimits.first { $0.provider == .claudeCode }?.fiveHour?.utilization == 10)

        // Claude Code updated its own cache while the app stayed open.
        cached = claudeSnapshot(utilization: 29, dataAsOf: Date(timeIntervalSince1970: 200))
        await coordinator.refreshClaude()
        #expect(appState.rateLimits.first { $0.provider == .claudeCode }?.fiveHour?.utilization == 29)
        #expect(appState.rateLimits.first { $0.provider == .claudeCode }?.dataAsOf == cached.dataAsOf)

        // An older fallback must never move the reading backwards.
        cached = claudeSnapshot(utilization: 5, dataAsOf: Date(timeIntervalSince1970: 50))
        await coordinator.refreshClaude()
        #expect(appState.rateLimits.first { $0.provider == .claudeCode }?.fiveHour?.utilization == 29)
    }

    /// A genuine endpoint failure with no usable fallback must remain visible
    /// with a retry affordance; reporting it as plain `.noData` would hide the
    /// failure behind an ordinary "nothing to show" card.
    @Test @MainActor
    func claudeProbeFailureWithoutCacheSurfacesRetryableError() async {
        let appState = AppState()
        appState.claudeRateLimitEnabled = true
        let coordinator = RateLimitCoordinator(
            appState: appState,
            claudeNonessentialTrafficDisabled: { false },
            fetchClaudeLive: { throw ClaudeUsageProbe.ProbeError.timedOut },
            loadClaudeCache: { nil }
        )

        await coordinator.refreshClaude()

        #expect(
            appState.rateLimits.first(where: { $0.provider == .claudeCode })?.status
                == .retryableError
        )
        #expect(appState.rateLimits.first { $0.provider == .claudeCode }?.liveFailure
            == .claudeTimedOut)
    }

    /// Not having Claude installed is expected on many Macs: the card stays
    /// (per-product status, no retry button) rather than looking like an app
    /// failure, and it never claims the quota is used up.
    @Test @MainActor
    func missingClaudeInstallationWithoutCacheStaysQuiet() async {
        let appState = AppState()
        appState.claudeRateLimitEnabled = true
        let coordinator = RateLimitCoordinator(
            appState: appState,
            claudeNonessentialTrafficDisabled: { false },
            fetchClaudeLive: { throw ClaudeUsageProbe.ProbeError.noBinary },
            loadClaudeCache: { nil }
        )

        await coordinator.refreshClaude()

        #expect(
            appState.rateLimits.first(where: { $0.provider == .claudeCode })?.status == .noData
        )
        // Still no retry button, but the card can name what is missing.
        #expect(appState.rateLimits.first { $0.provider == .claudeCode }?.liveFailure
            == .claudeBinaryNotFound)
    }

    /// An API-key / Bedrock session has no plan quota at all. That is a
    /// permanent answer: the card shows its neutral "no data" line instead of
    /// stale percentages, and offers no retry that could not help.
    @Test @MainActor
    func claudeAccountWithoutPlanLimitsShowsAnEmptyCard() async {
        let appState = AppState()
        appState.claudeRateLimitEnabled = true
        let coordinator = RateLimitCoordinator(
            appState: appState,
            claudeNonessentialTrafficDisabled: { false },
            fetchClaudeLive: { throw ClaudeUsageProbe.ProbeError.limitsNotApplicable },
            loadClaudeCache: {
                self.claudeSnapshot(
                    utilization: 10,
                    dataAsOf: Date(timeIntervalSince1970: 100)
                )
            }
        )

        await coordinator.refreshClaude()

        #expect(appState.rateLimits.first { $0.provider == .claudeCode }?.status == .noData)
        // The reason travels with it, so the card explains the account instead of
        // reading like "Claude isn't installed" (issue #39).
        #expect(appState.rateLimits.first { $0.provider == .claudeCode }?.emptyReason
            == .sessionWithoutPlanLimits)
    }

    /// #291: a signed-out Claude Code says where to sign in, keeping no
    /// numbers, in the words the other tools already use.
    @Test @MainActor
    func aSignedOutClaudeCodeSaysToSignIn() async throws {
        let appState = AppState()
        appState.claudeRateLimitEnabled = true
        let coordinator = RateLimitCoordinator(
            appState: appState,
            claudeNonessentialTrafficDisabled: { false },
            fetchClaudeLive: { throw ClaudeUsageProbe.ProbeError.notSignedIn },
            loadClaudeCache: { self.claudeSnapshot(utilization: 10, dataAsOf: Date(timeIntervalSince1970: 100)) }
        )

        await coordinator.refreshClaude()

        let shown = try #require(appState.rateLimits.first { $0.provider == .claudeCode })
        #expect(shown.status == .unauthorized && shown.liveFailure == .credentialsNotFound)
        #expect(shown.fiveHour == nil && shown.emptyReason == nil)
        #expect(QuotaStatusText.authorizationText(for: shown) == "请先登录")
    }

    /// The organization's policy forces Claude Code's nonessential traffic
    /// off, which blocks its usage read too, so the coordinator starts
    /// nothing, paints no cached numbers, and replaces an earlier reading with
    /// the policy's own line — no retry, no stale percentages. (A user's own
    /// switch does not lead here; the probe keeps it off and still reads.)
    @Test @MainActor
    func claudeNonessentialTrafficOffStartsNothingAndShowsTheSetting() async {
        let appState = AppState()
        appState.claudeRateLimitEnabled = true
        appState.rateLimits = [claudeSnapshot(utilization: 40, dataAsOf: Date())]
        var probed = false
        var cacheRead = false
        let coordinator = RateLimitCoordinator(
            appState: appState,
            claudeNonessentialTrafficDisabled: { true },
            loadClaudeDesktopRecord: { nil },
            fetchClaudeLive: {
                probed = true
                return self.claudeSnapshot(utilization: 10, dataAsOf: Date())
            },
            loadClaudeCache: {
                cacheRead = true
                return self.claudeSnapshot(utilization: 20, dataAsOf: Date())
            }
        )

        await coordinator.refreshClaude()

        let card = appState.rateLimits.first { $0.provider == .claudeCode }
        #expect(!probed)
        #expect(!cacheRead)
        #expect(card?.status == .noData)
        #expect(card?.emptyReason == .nonessentialTrafficDisabled)
        #expect(card?.fiveHour == nil)
        #expect(card?.liveFailure == nil)
        #expect(appState.isClaudeRateLimitRefreshing == false)
    }

    /// Switching the setting off again brings the live numbers back on the
    /// next refresh, with no leftover reason on the card.
    @Test @MainActor
    func claudeCardRecoversWhenNonessentialTrafficIsSwitchedBackOn() async {
        let appState = AppState()
        appState.claudeRateLimitEnabled = true
        var disabled = false
        let coordinator = RateLimitCoordinator(
            appState: appState,
            claudeNonessentialTrafficDisabled: { disabled },
            loadClaudeDesktopRecord: { nil },
            fetchClaudeLive: { self.claudeSnapshot(utilization: 30, dataAsOf: Date()) },
            loadClaudeCache: { nil }
        )
        func card() -> ProviderRateLimit? { appState.rateLimits.first { $0.provider == .claudeCode } }

        await coordinator.refreshClaude()
        #expect(card()?.status == .ok)

        disabled = true
        await coordinator.refreshClaude()
        #expect(card()?.emptyReason == .nonessentialTrafficDisabled)
        #expect(card()?.fiveHour == nil)

        disabled = false
        await coordinator.refreshClaude()
        #expect(card()?.status == .ok)
        #expect(card()?.emptyReason == nil)
        #expect(card()?.fiveHour?.utilization == 30)
    }

    /// Under the policy a valid Claude Desktop record (offline, outside the
    /// policy) still shows, with the policy as the live read's reason, and
    /// Claude Code is still not started.
    @Test @MainActor
    func claudePolicyStillShowsClaudeDesktopsOwnRecord() async {
        let appState = AppState()
        appState.claudeRateLimitEnabled = true
        var probed = false
        var record = claudeSnapshot(utilization: 55, dataAsOf: Date())
        record.source = .desktopRecord
        let desktop = record
        let coordinator = RateLimitCoordinator(
            appState: appState,
            claudeNonessentialTrafficDisabled: { true },
            loadClaudeDesktopRecord: { desktop },
            fetchClaudeLive: {
                probed = true
                return self.claudeSnapshot(utilization: 10, dataAsOf: Date())
            },
            loadClaudeCache: { self.claudeSnapshot(utilization: 20, dataAsOf: Date()) }
        )

        await coordinator.refreshClaude()

        let card = appState.rateLimits.first { $0.provider == .claudeCode }
        #expect(!probed)
        #expect(card?.status == .ok)
        #expect(card?.source == .desktopRecord)
        #expect(card?.fiveHour?.utilization == 55)
        #expect(card?.liveFailure == .claudeBlockedByPolicy)
        #expect(card?.emptyReason == nil)
    }

    /// The probe re-checks the setting itself. If it flips between the
    /// coordinator's check and the probe's, the card says the same thing.
    @Test @MainActor
    func probeRefusingForNonessentialTrafficShowsTheSetting() async {
        let appState = AppState()
        appState.claudeRateLimitEnabled = true
        let coordinator = RateLimitCoordinator(
            appState: appState,
            claudeNonessentialTrafficDisabled: { false },
            fetchClaudeLive: { throw ClaudeUsageProbe.ProbeError.nonessentialTrafficDisabled },
            loadClaudeCache: { self.claudeSnapshot(utilization: 20, dataAsOf: Date()) }
        )

        await coordinator.refreshClaude()

        let card = appState.rateLimits.first { $0.provider == .claudeCode }
        #expect(card?.status == .noData)
        #expect(card?.emptyReason == .nonessentialTrafficDisabled)
        #expect(card?.fiveHour == nil)
    }

    // MARK: - Live failure reasons (diagnostics 1a)

    /// Every distinguishable probe failure reaches the card as its own fixed
    /// reason, including the wrapped "every candidate failed" form `fetch`
    /// actually throws.
    @Test @MainActor
    func claudeProbeFailuresCarryTheirFixedReason() async {
        let cases: [(ClaudeUsageProbe.ProbeError, ProviderRateLimit.LiveFailure)] = [
            (.allCandidatesFailed(ClaudeUsageProbe.ProbeError.timedOut), .claudeTimedOut),
            (.allCandidatesFailed(ClaudeUsageProbe.ProbeError.launchFailed("x")), .claudeLaunchFailed),
            (.allCandidatesFailed(ClaudeUsageProbe.ProbeError.noResponse), .claudeNoResponse),
            (.allCandidatesFailed(ClaudeUsageProbe.ProbeError.limitsUnavailable), .claudeNoWindows),
            (.allCandidatesFailed(CocoaError(.fileWriteUnknown)), .claudeNoResponse),
        ]
        for (error, reason) in cases {
            let appState = AppState()
            appState.claudeRateLimitEnabled = true
            let coordinator = RateLimitCoordinator(
                appState: appState,
                claudeNonessentialTrafficDisabled: { false },
                fetchClaudeLive: { throw error },
                loadClaudeCache: { nil }
            )

            await coordinator.refreshClaude()

            let card = appState.rateLimits.first { $0.provider == .claudeCode }
            #expect(card?.status == .retryableError)
            #expect(card?.liveFailure == reason)
        }
    }

    /// The annotation describes the latest live read only: once a live read
    /// succeeds, the new snapshot carries no reason and the note disappears.
    @Test @MainActor
    func successfulClaudeProbeClearsAnEarlierFailureReason() async {
        let appState = AppState()
        appState.claudeRateLimitEnabled = true
        let live = ProviderRateLimit(
            provider: .claudeCode,
            fiveHour: RateLimitWindow(utilization: 42),
            status: .ok,
            fetchedAt: Date(timeIntervalSince1970: 200),
            dataAsOf: Date(timeIntervalSince1970: 200),
            source: .live
        )
        let cache: @MainActor () async -> ProviderRateLimit? = {
            var cached = self.claudeSnapshot(utilization: 10, dataAsOf: Date(timeIntervalSince1970: 100))
            cached.source = .cache
            return cached
        }

        let failing = RateLimitCoordinator(
            appState: appState,
            claudeNonessentialTrafficDisabled: { false },
            fetchClaudeLive: { throw ClaudeUsageProbe.ProbeError.timedOut },
            loadClaudeCache: cache
        )
        await failing.refreshClaude()
        #expect(appState.rateLimits.first { $0.provider == .claudeCode }?.liveFailure == .claudeTimedOut)

        let succeeding = RateLimitCoordinator(
            appState: appState,
            claudeNonessentialTrafficDisabled: { false },
            fetchClaudeLive: { live },
            loadClaudeCache: cache
        )
        await succeeding.refreshClaude()
        #expect(appState.rateLimits.first { $0.provider == .claudeCode } == live)
    }

    /// Codex's JSONL fallback is shown as before, now labelled as a local log
    /// with the endpoint's fixed reason.
    @Test @MainActor
    func codexFallbackRecordsWhyTheLiveEndpointFailed() async {
        let appState = AppState()
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCodexLive: {
                throw CodexUsageAPI.FetchError.transport(URLError(.timedOut))
            },
            loadCodexCache: { nil },
            readCodexFallback: {
                ProviderRateLimit(
                    provider: .codex,
                    sevenDay: RateLimitWindow(utilization: 30),
                    status: .ok,
                    fetchedAt: Date(),
                    dataAsOf: Date(),
                    source: .localLog
                )
            }
        )

        await coordinator.refreshCodex()

        let card = appState.rateLimits.first { $0.provider == .codex }
        #expect(card?.status == .ok)
        #expect(card?.sevenDay?.utilization == 30)
        #expect(card?.source == .localLog)
        #expect(card?.liveFailure == .endpointTimedOut)
    }

    @Test @MainActor
    func codexHTTPFailureKeepsOnlyTheStatusNumber() async {
        let appState = AppState()
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCodexLive: { throw CodexUsageAPI.FetchError.badResponse(502) },
            loadCodexCache: { nil },
            readCodexFallback: { ProviderRateLimit(provider: .codex, status: .noData) }
        )

        await coordinator.refreshCodex()

        #expect(appState.rateLimits.first { $0.provider == .codex }?.liveFailure
            == .endpointHTTPStatus(502))
    }

    @Test @MainActor
    func openCodeGoFailureCarriesItsReasonAndKeepsAnEarlierReading() async {
        let (appState, suite) = selectedAppState([.opencodeGo])
        defer { TestPreferences.remove(suite) }
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchOpenCodeGoLive: {
                throw OpenCodeGoUsageAPI.FetchError.transport(URLError(.cannotConnectToHost))
            }
        )

        await coordinator.refreshOpenCodeGo()
        #expect(appState.rateLimits.first { $0.provider == .opencodeGo }?.status == .retryableError)
        #expect(appState.rateLimits.first { $0.provider == .opencodeGo }?.liveFailure
            == .endpointUnreachable)

        // An earlier live reading stays on screen and is marked, not replaced.
        let earlier = ProviderRateLimit(
            provider: .opencodeGo,
            meters: [RateLimitMeter(id: "rolling", label: "5h", window: RateLimitWindow(utilization: 12))],
            status: .ok,
            fetchedAt: Date(timeIntervalSince1970: 100),
            dataAsOf: Date(timeIntervalSince1970: 100),
            source: .live
        )
        appState.rateLimits = [earlier]
        await coordinator.refreshOpenCodeGo()
        let card = appState.rateLimits.first { $0.provider == .opencodeGo }
        #expect(card?.meters == earlier.meters)
        #expect(card?.source == .live)
        #expect(card?.liveFailure == .endpointUnreachable)
    }

    /// A whole-envelope CLI failure maps to a fixed reason per card; the
    /// process output inside `processFailure` never reaches the snapshot.
    @Test @MainActor
    func cliEnvelopeFailureCarriesAFixedReason() async {
        let (appState, suite) = selectedAppState([.kimiCode])
        defer { TestPreferences.remove(suite) }
        let coordinator = RateLimitCoordinator(appState: appState, fetchCLIQuotas: { _, _, _ in
            throw CLIBridge.CLIError.timeout
        })

        await coordinator.refreshCLIProviders([.kimiCode])

        let card = appState.rateLimits.first { $0.provider == .kimiCode }
        #expect(card?.status == .retryableError)
        #expect(card?.liveFailure == .cliTimedOut)
    }

    /// A CLI `retryable_error` keeps an earlier reading (existing behavior) and
    /// marks it; a missing product result does the same with its own reason.
    @Test @MainActor
    func cliFailureMarksAnEarlierReadingInsteadOfReplacingIt() async {
        let (appState, suite) = selectedAppState([.kimiCode, .grok])
        defer { TestPreferences.remove(suite) }
        func reading(_ provider: ProviderRateLimit.Provider) -> ProviderRateLimit {
            ProviderRateLimit(
                provider: provider,
                meters: [RateLimitMeter(id: "weekly", label: "7d", window: RateLimitWindow(utilization: 40))],
                status: .ok,
                fetchedAt: Date(timeIntervalSince1970: 100),
                dataAsOf: Date(timeIntervalSince1970: 100),
                source: .live
            )
        }
        appState.rateLimits = [reading(.kimiCode), reading(.grok)]
        let coordinator = RateLimitCoordinator(appState: appState, fetchCLIQuotas: { _, _, _ in
            [ProviderRateLimit(provider: .kimiCode, status: .retryableError, fetchedAt: Date(),
                               source: .live, liveFailure: .loginRefreshFailed)]
        })

        await coordinator.refreshCLIProviders([.kimiCode, .grok])

        let kimi = appState.rateLimits.first { $0.provider == .kimiCode }
        let grok = appState.rateLimits.first { $0.provider == .grok }
        #expect(kimi?.meters == reading(.kimiCode).meters)
        #expect(kimi?.liveFailure == .loginRefreshFailed)
        #expect(grok?.meters == reading(.grok).meters)
        #expect(grok?.liveFailure == .cliNoResult)
    }

    /// A system proxy that cannot be read (#317) pauses like the other network
    /// reasons: no retry on an empty card, older numbers kept with the pause.
    @Test @MainActor
    func anUnresolvedProxyPausesAndKeepsNumbers() async {
        let unresolved = SystemProxy.Unresolved(underlying: URLError(.cannotConnectToHost))
        let native: [ProviderRateLimit.Provider] = [.codex, .claudeCode, .opencodeGo]
        let cli: [ProviderRateLimit.Provider] = [.kimiCode, .cursor, .antigravity]
        func reading(_ provider: ProviderRateLimit.Provider) -> ProviderRateLimit {
            ProviderRateLimit(provider: provider, sevenDay: RateLimitWindow(utilization: 40), status: .ok,
                              fetchedAt: Date(timeIntervalSince1970: 100), source: .live)
        }
        for numbers in [false, true] {
            let (appState, suite) = selectedAppState(native + cli)
            defer { TestPreferences.remove(suite) }
            appState.rateLimits = numbers ? (native + cli).map(reading) : []
            let calls = Calls()
            let coordinator = RateLimitCoordinator(
                appState: appState,
                fetchCodexLive: { throw CodexUsageAPI.FetchError.transport(unresolved) },
                loadCodexCache: { nil },
                readCodexFallback: { ProviderRateLimit(provider: .codex, status: .noData) },
                claudeNonessentialTrafficDisabled: { false },
                fetchClaudeLive: { throw unresolved },
                loadClaudeCache: { nil },
                loadClaudeSignedInAccount: { nil },
                fetchOpenCodeGoLive: { throw OpenCodeGoUsageAPI.FetchError.transport(unresolved) },
                fetchCLIQuotas: { _, _, _ in _ = calls.next(); throw unresolved }
            )
            await coordinator.refreshCodex()
            await coordinator.refreshClaude()
            await coordinator.refreshOpenCodeGo()
            await coordinator.refreshCLIProviders(cli)
            for provider in native + cli {
                let card = appState.rateLimits.first { $0.provider == provider }
                #expect(card?.status == (numbers ? .ok : .noData), "\(provider)")
                #expect(card?.sevenDay == (numbers ? reading(provider).sevenDay : nil), "\(provider)")
                #expect(card?.liveFailure == .proxyUnresolved, "\(provider)")
                #expect(appState.quotaTabShowsWarning(provider), "\(provider)")
            }
            // Read again at the normal interval, unlike an egress pause.
            await coordinator.refreshCLIProvidersIfNeeded(cli)
            #expect(calls.count == 2, "Antigravity has a call of its own")
        }
    }

    /// A product's own answer from the CLI, without a route: the numbers on the
    /// card stay, except where the CLI alone decides whose numbers they are.
    @Test @MainActor
    func aProductPausedByTheCLIKeepsItsNumbersUnlessTheyMayBeAnotherAccounts() async {
        let (appState, suite) = selectedAppState([.kimiCode, .cursor])
        defer { TestPreferences.remove(suite) }
        appState.rateLimits = [ProviderRateLimit.Provider.kimiCode, .cursor].map {
            ProviderRateLimit(provider: $0, meters: [RateLimitMeter(id: "m", label: "7d", window: RateLimitWindow(utilization: 40))],
                              status: .ok, fetchedAt: Date(timeIntervalSince1970: 100), source: .live)
        }
        let coordinator = RateLimitCoordinator(appState: appState, fetchCLIQuotas: { providers, _, _ in
            providers.map { ProviderRateLimit(provider: $0, status: .noData, fetchedAt: Date(), liveFailure: .proxyUnresolved) }
        })
        await coordinator.refreshCLIProviders([.kimiCode, .cursor])
        let kimi = appState.rateLimits.first { $0.provider == .kimiCode }
        let cursor = appState.rateLimits.first { $0.provider == .cursor }
        #expect(kimi?.status == .ok && kimi?.meters.count == 1 && kimi?.liveFailure == .proxyUnresolved)
        #expect(cursor?.status == .noData && cursor?.meters.isEmpty == true && cursor?.liveFailure == .proxyUnresolved)
    }

    /// Grok's period ended while the system proxy cannot be read: the last
    /// period's numbers go, and the card, its panel twin and Settings all name
    /// the pause.
    @Test @MainActor
    func anEndedPeriodDropsTheOldNumbersWhileTheProxyIsUnresolved() async throws {
        let (appState, suite) = selectedAppState([.grok])
        defer { TestPreferences.remove(suite) }
        let now = Date()
        appState.rateLimits = [ProviderRateLimit(
            provider: .grok,
            meters: [RateLimitMeter(id: "subscription-credits", label: "7d", window: RateLimitWindow(
                utilization: 80, resetsAt: now.addingTimeInterval(-60), windowDuration: 604_800))],
            status: .ok, fetchedAt: now.addingTimeInterval(-3_600), source: .live
        )]
        // The CLI's answer for Grok (`src/quotas/providers/grok.js`).
        let answer = #"""
        {"schemaVersion":1,"products":[{"id":"grok","status":"no_data","meters":[],"emptyReason":"periodEnded",
        "failureReason":"programNoAnswer","message":"Grok billing status is not available yet",
        "fetchedAt":"2026-12-22T00:00:00Z","dataAsOf":"2026-12-21T00:00:00Z","source":"local"}]}
        """#
        let closed = SystemProxy.proxyVariables(
            routes: SystemProxy.cliHosts.map { (host: $0, route: .unresolved) },
            base: [:], allowSOCKS: true, nodeSwitch: true
        )
        let coordinator = RateLimitCoordinator(appState: appState, fetchCLIQuotas: { providers, _, region in
            try QuotaCLIBridge.results(
                of: .init(stdout: answer, stderr: "", exitCode: 0, timedOut: false),
                environment: closed, providers: providers, zCodeRegion: region, registryHost: ""
            )
        })
        await coordinator.refreshCLIProviders([.grok])
        let card = try #require(appState.rateLimits.first { $0.provider == .grok })
        #expect(card.status == .noData && card.meters.isEmpty && card.liveFailure == .proxyUnresolved)
        #expect(RateLimitCardView.emptyStateText(for: card, isDetected: true) == "系统代理没响应，已暂停读取")
        let panel = try #require(QuotaPanelDisplay(snapshots: [card], enabled: [.grok], selected: nil, now: now).detail)
        #expect(panel.readState == .paused && panel.rows.isEmpty)
        #expect(SettingsQuotaStatus.status(
            for: QuotaProduct(provider: .grok, availability: .ready, isDetected: true),
            zCodeKeyConfigured: false, warningSnapshot: card
        ).text == "已暂停")
    }

    // MARK: - A later success clears the reason (#60 review)

    @Test @MainActor
    func localReadWhilePausedStillWarns() async {
        let (appState, suite) = selectedAppState([.grok])
        defer { TestPreferences.remove(suite) }
        let calls = Calls()
        let coordinator = RateLimitCoordinator(appState: appState, fetchCLIQuotas: { _, _, _ in
            let reason: ProviderRateLimit.LiveFailure = switch calls.next() {
            case 1: .egressUnconfirmed
            case 2: .proxyUnsupported
            default: .programOutdated
            }
            return [ProviderRateLimit(provider: .grok,
                meters: [RateLimitMeter(id: "weekly", label: "7d", window: RateLimitWindow(utilization: 30))],
                status: .ok, fetchedAt: Date(), source: .localLog, liveFailure: reason)]
        })
        for pause in [ProviderRateLimit.LiveFailure.egressUnconfirmed, .proxyUnsupported] {
            await coordinator.refreshCLIProviders([.grok])
            #expect(appState.quotaTabShowsWarning(.grok))
            #expect(appState.quotaWarningSnapshot(for: .grok)?.liveFailure == pause)
        }
        await coordinator.refreshCLIProviders([.grok])
        #expect(!appState.quotaTabShowsWarning(.grok))
    }

    /// Counts fetch calls from inside `@MainActor` fetch closures.
    @MainActor
    private final class Calls {
        private(set) var count = 0
        func next() -> Int {
            count += 1
            return count
        }
    }

    /// Grok dates its reading by the log event, so re-reading the same event
    /// is not "newer". A successful read must still clear the earlier failure;
    /// only a CLI cache answer keeps the card marked.
    @Test @MainActor
    func sameTimestampCLISuccessClearsAnEarlierFailureReason() async {
        let (appState, suite) = selectedAppState([.grok])
        defer { TestPreferences.remove(suite) }
        let event = Date(timeIntervalSince1970: 100)
        let reading = ProviderRateLimit(
            provider: .grok,
            meters: [RateLimitMeter(id: "credits", label: "7d", window: RateLimitWindow(utilization: 30))],
            status: .ok,
            fetchedAt: event,
            dataAsOf: event,
            source: .localLog
        )
        var cached = reading
        cached.source = .cache
        cached.liveFailure = .cliReportedFailure
        let calls = Calls()
        let coordinator = RateLimitCoordinator(appState: appState, fetchCLIQuotas: { _, _, _ in
            switch calls.next() {
            case 2: throw CLIBridge.CLIError.timeout
            case 4: return [cached]
            default: return [reading]
            }
        })
        func card() -> ProviderRateLimit? { appState.rateLimits.first { $0.provider == .grok } }

        await coordinator.refreshCLIProviders([.grok])
        #expect(card() == reading)

        await coordinator.refreshCLIProviders([.grok])
        #expect(card()?.meters == reading.meters)
        #expect(card()?.liveFailure == .cliTimedOut)

        await coordinator.refreshCLIProviders([.grok])
        #expect(card() == reading)

        await coordinator.refreshCLIProviders([.grok])
        #expect(card()?.meters == reading.meters)
        #expect(card()?.liveFailure == .cliReportedFailure)
        #expect(calls.count == 4)
    }

    @Test @MainActor
    func codexSuccessAfterFailureClearsTheReason() async {
        let (appState, suite) = selectedAppState([.codex])
        defer { TestPreferences.remove(suite) }
        let live = ProviderRateLimit(
            provider: .codex,
            sevenDay: RateLimitWindow(utilization: 30),
            status: .ok,
            fetchedAt: Date(timeIntervalSince1970: 100),
            dataAsOf: Date(timeIntervalSince1970: 100),
            source: .live
        )
        let calls = Calls()
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCodexLive: {
                if calls.next() == 2 { throw CodexUsageAPI.FetchError.badResponse(503) }
                return live
            },
            loadCodexCache: { nil },
            readCodexFallback: { ProviderRateLimit(provider: .codex, status: .noData) }
        )
        func card() -> ProviderRateLimit? { appState.rateLimits.first { $0.provider == .codex } }

        await coordinator.refreshCodex()
        #expect(card() == live)
        await coordinator.refreshCodex()
        #expect(card()?.sevenDay == live.sevenDay)
        #expect(card()?.liveFailure == .endpointHTTPStatus(503))
        await coordinator.refreshCodex()
        #expect(card() == live)
    }

    @Test @MainActor
    func openCodeGoSuccessAfterFailureClearsTheReason() async {
        let (appState, suite) = selectedAppState([.opencodeGo])
        defer { TestPreferences.remove(suite) }
        let live = ProviderRateLimit(
            provider: .opencodeGo,
            meters: [RateLimitMeter(id: "rolling", label: "5h", window: RateLimitWindow(utilization: 12))],
            status: .ok,
            fetchedAt: Date(timeIntervalSince1970: 100),
            dataAsOf: Date(timeIntervalSince1970: 100),
            source: .live
        )
        let calls = Calls()
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchOpenCodeGoLive: {
                if calls.next() == 2 {
                    throw OpenCodeGoUsageAPI.FetchError.transport(URLError(.timedOut))
                }
                return live
            }
        )
        func card() -> ProviderRateLimit? { appState.rateLimits.first { $0.provider == .opencodeGo } }

        await coordinator.refreshOpenCodeGo()
        #expect(card() == live)
        await coordinator.refreshOpenCodeGo()
        #expect(card()?.meters == live.meters)
        #expect(card()?.liveFailure == .endpointTimedOut)
        await coordinator.refreshOpenCodeGo()
        #expect(card() == live)
    }

    /// 403 is the endpoint's answer for the current workspace: after a
    /// reading from a workspace with Go, switching OpenCode to one without it
    /// must not keep showing the first workspace's numbers.
    @Test @MainActor
    func openCodeGoNotEntitledReplacesAnEarlierReading() async {
        let (appState, suite) = selectedAppState([.opencodeGo])
        defer { TestPreferences.remove(suite) }
        let live = ProviderRateLimit(
            provider: .opencodeGo,
            meters: [RateLimitMeter(id: "rolling", label: "5h", window: RateLimitWindow(utilization: 12))],
            status: .ok,
            fetchedAt: Date(timeIntervalSince1970: 100),
            dataAsOf: Date(timeIntervalSince1970: 100),
            source: .live
        )
        let calls = Calls()
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchOpenCodeGoLive: {
                switch calls.next() {
                case 1: return live
                case 2: throw OpenCodeGoUsageAPI.FetchError.notSubscribed
                default: throw OpenCodeGoUsageAPI.FetchError.signInExpired
                }
            }
        )
        func card() -> ProviderRateLimit? { appState.rateLimits.first { $0.provider == .opencodeGo } }

        await coordinator.refreshOpenCodeGo()
        #expect(card() == live)
        await coordinator.refreshOpenCodeGo()
        #expect(card()?.status == .noData)
        #expect(card()?.emptyReason == .notEntitled)
        #expect(card()?.meters.isEmpty == true)

        // An expired sign-in on a cold card is a settled empty state.
        appState.rateLimits = []
        await coordinator.refreshOpenCodeGo()
        #expect(card()?.status == .noData)
        #expect(card()?.liveFailure == .credentialsExpired)
    }

    /// Turning monitoring off removes the card; a failure that arrives after
    /// that must not write a card (or a reason) back.
    @Test @MainActor
    func lateFailureAfterMonitoringOffDoesNotWriteBack() async {
        let (appState, suite) = selectedAppState([.codex, .opencodeGo])
        defer { TestPreferences.remove(suite) }
        appState.rateLimits = [
            ProviderRateLimit(provider: .codex, sevenDay: RateLimitWindow(utilization: 30),
                              status: .ok, source: .live),
            ProviderRateLimit(provider: .opencodeGo,
                              meters: [RateLimitMeter(id: "rolling", label: "5h", window: RateLimitWindow(utilization: 12))],
                              status: .ok, source: .live),
        ]
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCodexLive: {
                await appState.setQuotaProductSelected(.codex, selected: false)
                throw CodexUsageAPI.FetchError.transport(URLError(.timedOut))
            },
            loadCodexCache: { nil },
            readCodexFallback: { ProviderRateLimit(provider: .codex, status: .noData) },
            fetchOpenCodeGoLive: {
                await appState.setQuotaProductSelected(.opencodeGo, selected: false)
                throw OpenCodeGoUsageAPI.FetchError.transport(URLError(.timedOut))
            }
        )

        await coordinator.refreshCodex()
        await coordinator.refreshOpenCodeGo()

        #expect(appState.rateLimits.first { $0.provider == .codex } == nil)
        #expect(appState.rateLimits.first { $0.provider == .opencodeGo } == nil)
    }

    /// A newer disk cache replaces the numbers but not the open verdict on the
    /// live read: if the probe is then cancelled, the card must still say live
    /// reading has not recovered.
    @Test @MainActor
    func cachePaintKeepsTheReasonUntilLiveReadingAnswers() async {
        let appState = AppState()
        appState.claudeRateLimitEnabled = true
        let calls = Calls()
        let coordinator = RateLimitCoordinator(
            appState: appState,
            claudeNonessentialTrafficDisabled: { false },
            fetchClaudeLive: {
                if calls.next() == 1 { throw ClaudeUsageProbe.ProbeError.timedOut }
                throw CancellationError()
            },
            loadClaudeCache: {
                var cached = self.claudeSnapshot(
                    utilization: calls.count == 0 ? 10 : 20,
                    dataAsOf: Date(timeIntervalSince1970: calls.count == 0 ? 100 : 200)
                )
                cached.source = .cache
                return cached
            }
        )
        func card() -> ProviderRateLimit? { appState.rateLimits.first { $0.provider == .claudeCode } }

        await coordinator.refreshClaude()
        #expect(card()?.fiveHour?.utilization == 10)
        #expect(card()?.liveFailure == .claudeTimedOut)

        // Newer cache painted, then the probe is cancelled.
        await coordinator.refreshClaude()
        #expect(card()?.fiveHour?.utilization == 20)
        #expect(card()?.source == .cache)
        #expect(card()?.liveFailure == .claudeTimedOut)
    }

    /// The Codex paint over an error card keeps that card's reason too.
    @Test @MainActor
    func codexCachePaintKeepsTheReasonOfTheErrorCard() async {
        let (appState, suite) = selectedAppState([.codex])
        defer { TestPreferences.remove(suite) }
        appState.rateLimits = [ProviderRateLimit(provider: .codex, status: .retryableError,
                                                 liveFailure: .endpointUnreachable)]
        let cached = ProviderRateLimit(provider: .codex, sevenDay: RateLimitWindow(utilization: 30),
                                       status: .ok, dataAsOf: Date(timeIntervalSince1970: 100),
                                       source: .cache)
        let coordinator = RateLimitCoordinator(
            appState: appState,
            fetchCodexLive: { throw CancellationError() },
            loadCodexCache: { cached },
            readCodexFallback: { ProviderRateLimit(provider: .codex, status: .noData) }
        )

        await coordinator.refreshCodex()

        let card = appState.rateLimits.first { $0.provider == .codex }
        #expect(card?.sevenDay?.utilization == 30)
        #expect(card?.liveFailure == .endpointUnreachable)
    }

    /// One rule for every product (maintainer, 2026-12-31): an open reads what
    /// was read more than the interval ago. Antigravity had 5 minutes of its own.
    @Test @MainActor
    func antigravityIsReadOnOpenLikeEveryOtherProduct() async {
        let providers: [ProviderRateLimit.Provider] = [.kimiCode, .zCode, .grok, .cursor, .antigravity]
        let (appState, suite) = selectedAppState(providers)
        defer { TestPreferences.remove(suite) }
        var calls: [Set<ProviderRateLimit.Provider>] = []
        let coordinator = coordinator(appState) { calls.append(Set($0)) }
        await coordinator.refreshCLIProvidersIfNeeded(providers)
        await coordinator.refreshCLIProvidersIfNeeded(providers)
        let once: [Set<ProviderRateLimit.Provider>] = [[.kimiCode, .zCode, .grok, .cursor], [.antigravity]]
        #expect(calls == once)
        await coordinator.refreshCLIProvidersIfNeeded(providers, maxAge: 0)
        #expect(calls == once + once)
    }

    /// After a failed read the CLI answers Antigravity from its own record,
    /// which can drop a window (past its reset) under the same `dataAsOf`; CLIs
    /// before 2026-12-31 also answered it as 0%. The card takes that answer as is.
    @Test @MainActor
    func antigravityRecoveredWindowReplacesTheStalePercentage() async {
        let (appState, suite) = selectedAppState([.antigravity])
        defer { TestPreferences.remove(suite) }
        let readAt = Date(timeIntervalSinceNow: -7_200)
        let reset = Date(timeIntervalSinceNow: -3_600)
        func snapshot(_ utilization: Double, resetsAt: Date?, dataAsOf: Date) -> ProviderRateLimit {
            ProviderRateLimit(provider: .antigravity,
                meters: [RateLimitMeter(id: "gemini-5h", label: "5h",
                    window: RateLimitWindow(utilization: utilization, resetsAt: resetsAt, windowDuration: 18_000))],
                status: .ok, fetchedAt: Date(), dataAsOf: dataAsOf, source: .live)
        }
        // Used after the reset and the next read failed: the CLI leaves the 5h
        // window out under the same timestamp; the card must drop that row.
        let weekly = ProviderRateLimit(provider: .antigravity,
            meters: [RateLimitMeter(id: "gemini-weekly", label: "7d",
                window: RateLimitWindow(utilization: 10, resetsAt: Date(timeIntervalSinceNow: 86_400), windowDuration: 604_800))],
            status: .ok, fetchedAt: Date(), dataAsOf: reset, source: .cache, liveFailure: .cliReportedFailure)
        var answers = [snapshot(40, resetsAt: reset, dataAsOf: readAt), snapshot(0, resetsAt: nil, dataAsOf: reset),
                       snapshot(0, resetsAt: nil, dataAsOf: reset), weekly]
        let coordinator = RateLimitCoordinator(appState: appState, fetchCLIQuotas: { _, _, _ in [answers.removeFirst()] })
        await coordinator.refreshCLIProviders([.antigravity])
        #expect(appState.rateLimits.first { $0.provider == .antigravity }?.meters.first?.window.utilization == 40)
        await coordinator.refreshCLIProviders([.antigravity])
        #expect(appState.rateLimits.first { $0.provider == .antigravity }?.meters.first?.window.utilization == 0)
        await coordinator.refreshCLIProviders([.antigravity])
        var card = appState.rateLimits.first { $0.provider == .antigravity }
        #expect(card?.meters.first?.window.utilization == 0)
        #expect(card?.liveFailure == nil)
        await coordinator.refreshCLIProviders([.antigravity])
        card = appState.rateLimits.first { $0.provider == .antigravity }
        #expect(card?.meters.map(\.id) == ["gemini-weekly"])
        #expect(card?.liveFailure == .cliReportedFailure)
    }
}
