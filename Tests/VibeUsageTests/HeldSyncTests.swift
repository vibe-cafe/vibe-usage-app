import Foundation
import Testing
@testable import VibeUsage

/// #312: a sync that failed because the user's proxy was not ready is run once
/// more as soon as the route to the server is a proxy that answers. The CLI is
/// a stand-in, and so is the route check or the settings it reads; nothing
/// reads the machine's proxy settings and nothing leaves the Mac.
@MainActor
struct HeldSyncTests {
    /// What a sync ends with, from the CLI output it would come from.
    enum Ending {
        case unresolved, refused, launcherOffline, timedOut
        case keyRejected, serverError, crashed, notRun, success

        var result: (result: Result<String, SyncEngine.SyncError>, outcome: SyncEngine.Outcome?) {
            func failed(_ stderr: String, timedOut: Bool = false) -> SyncEngine.Outcome {
                SyncEngine.outcome(for: .init(stdout: "", stderr: stderr, exitCode: 1, timedOut: timedOut))
            }
            let refused = "✗ 同步失败: connect ECONNREFUSED 127.0.0.1:7890"
            switch self {
            case .unresolved: return (.failure(.proxyUnresolved), failed(refused))
            case .refused: return (.failure(.processFailure("x")), failed(refused))
            case .launcherOffline: return (.failure(.processFailure("x")), failed("vibe-usage launcher: TypeError: fetch failed"))
            case .timedOut: return (.failure(.timeout), failed("", timedOut: true))
            case .keyRejected: return (.failure(.processFailure("x")), failed("✗ API Key 无效，请重新配置"))
            case .serverError: return (.failure(.processFailure("x")), failed("✗ 同步失败: HTTP 502: bad gateway"))
            case .crashed: return (.failure(.processFailure("x")), failed("RangeError: Invalid string length"))
            case .notRun: return (.failure(.processFailure("x")), nil)
            case .success: return (.success("ok"), SyncEngine.Outcome(result: .success))
            }
        }
    }

    /// An `AppState` whose syncs end as listed (the last one repeats) and
    /// whose proxy is ready when the test says, or (`shippedChecks`) when the
    /// real checks say so of the routes bound for the test.
    @MainActor
    private final class Fixture {
        let domain = TestPreferences.makeDomain("HeldSync")
        let state: AppState
        var endings: [Ending]
        var routeReady = false
        private(set) var runs = 0
        private(set) var checks = 0

        init(_ endings: Ending..., checkEvery: Duration = .milliseconds(1), shippedChecks: Bool = false) {
            self.endings = endings
            state = AppState(
                initialConfig: VibeUsageConfig(apiKey: "fixture", apiUrl: "https://example.test"), loadConfig: { nil },
                usageFetcher: { _, _, _ in UsageResponse(buckets: [], hasAnyData: false, names: nil) },
                activityFetcher: { _, _, _, _, _ in throw URLError(.notConnectedToInternet) },
                quotaDefaults: UserDefaults(suiteName: domain)!, notificationCenter: NotificationCenter()
            )
            state.runSync = { [unowned self] in
                self.runs += 1
                return (self.endings.count > 1 ? self.endings.removeFirst() : self.endings[0]).result
            }
            if !shippedChecks {
                state.serverRouteIsReady = { [unowned self] _ in
                    self.checks += 1
                    return self.routeReady
                }
            }
            let shipped = state.serverProxyIsReady
            state.serverProxyIsReady = { [unowned self] server in
                self.checks += 1
                if shippedChecks { return await shipped(server) }
                return self.routeReady
            }
            state.routeRecoveryTiming = RouteRecovery.Timing(
                sleep: { _ in try? await Task.sleep(for: checkEvery) }, watchProxy: { _ in {} }
            )
        }

        func clean() {
            state.applyConfig(nil)
            TestPreferences.remove(domain)
        }
    }

    /// Every way a proxy that is down ends a sync: nothing runs while the
    /// route stays unready, then one sync, recorded as what it makes up for.
    @Test(arguments: [Ending.unresolved, .refused, .launcherOffline, .timedOut])
    func aSyncHeldForTheProxyRunsOnceWhenTheRouteIsBack(_ ending: Ending) async throws {
        let f = Fixture(ending, .success)
        defer { f.clean() }
        await f.state.triggerSync(.scheduled)
        #expect(f.runs == 1 && f.state.isSyncWaitingForServerRoute)
        try await waitForDashboard { f.checks >= 3 }
        #expect(f.runs == 1)

        f.routeReady = true
        try await waitForDashboard { f.runs == 2 && f.state.lastSuccessfulSyncAt != nil }
        #expect(!f.state.isSyncWaitingForServerRoute)
        try await Task.sleep(for: .milliseconds(50))
        #expect(f.runs == 2)
        #expect(f.state.syncHistory.records().map(\.trigger) == [.scheduled, .scheduled])
    }

    /// A proxy client that restarts takes the system proxy away for a moment:
    /// a sync started then would go out without the proxy, with the user's
    /// Cursor login in it. Only the proxy coming back starts it, once.
    @Test func aProxyThatIsGoneForAMomentIsWaitedFor() async throws {
        let proxy = try await StandInProxy.start()
        defer { proxy.stop() }
        let settings = SettingsBox(.http(1)) // a proxy that is not running
        let f = Fixture(.refused, .success, shippedChecks: true)
        defer { f.clean() }
        try await SystemProxy.$serverRoutes.withValue(settings.routes) {
            await f.state.triggerSync(.scheduled)
            #expect(f.runs == 1 && f.state.isSyncWaitingForServerRoute)

            settings.current = .none
            let checks = f.checks
            try await waitForDashboard { f.checks >= checks + 3 }
            #expect(f.runs == 1 && f.state.isSyncWaitingForServerRoute)

            settings.current = .http(proxy.port)
            try await waitForDashboard { f.runs == 2 && f.state.lastSuccessfulSyncAt != nil }
            #expect(!f.state.isSyncWaitingForServerRoute)
            try await Task.sleep(for: .milliseconds(50))
            #expect(f.runs == 2)
        }
    }

    /// The user turned the proxy off: nothing is made up, and the next
    /// scheduled sync ends the wait.
    @Test func aProxyTurnedOffIsLeftToTheNextTick() async throws {
        let settings = SettingsBox(.http(1))
        let f = Fixture(.refused, .keyRejected, shippedChecks: true)
        defer { f.clean() }
        try await SystemProxy.$serverRoutes.withValue(settings.routes) {
            await f.state.triggerSync(.scheduled)
            settings.current = .none
            let checks = f.checks
            try await waitForDashboard { f.checks >= checks + 5 }
            #expect(f.runs == 1 && f.state.isSyncWaitingForServerRoute)

            await f.state.triggerSync(.scheduled)
            #expect(f.runs == 2 && !f.state.isSyncWaitingForServerRoute)
        }
    }

    /// An answer, or a failure of this Mac's, is not the proxy's: not even
    /// the route is looked at.
    @Test(arguments: [Ending.keyRejected, .serverError, .crashed, .notRun])
    func otherFailuresAreLeftToTheNextTick(_ ending: Ending) async throws {
        let f = Fixture(ending)
        defer { f.clean() }
        await f.state.triggerSync(.scheduled)
        #expect(!f.state.isSyncWaitingForServerRoute)
        try await Task.sleep(for: .milliseconds(30))
        #expect(f.runs == 1 && f.checks == 0)
    }

    /// Over a route that can be followed, no answer is the server's own
    /// failure: looked at once, never retried.
    @Test(arguments: [Ending.refused, .launcherOffline, .timedOut])
    func aServerThatDoesNotAnswerOverAReadyRouteIsNotRetried(_ ending: Ending) async throws {
        let f = Fixture(ending)
        defer { f.clean() }
        f.routeReady = true
        await f.state.triggerSync(.scheduled)
        #expect(!f.state.isSyncWaitingForServerRoute)
        try await Task.sleep(for: .milliseconds(30))
        #expect(f.runs == 1 && f.checks == 1)
    }

    /// The made-up sync fails the same way while the route looks ready: that
    /// is the end of it, for a run without a route too.
    @Test(arguments: [Ending.unresolved, .refused])
    func aMadeUpSyncThatFailsOverAReadyRouteDoesNotStartAnother(_ ending: Ending) async throws {
        let f = Fixture(ending)
        defer { f.clean() }
        await f.state.triggerSync(.scheduled)
        #expect(f.state.isSyncWaitingForServerRoute)
        f.routeReady = true
        try await waitForDashboard { f.runs == 2 && f.state.syncStatus != .syncing && !f.state.isSyncWaitingForServerRoute }
        try await Task.sleep(for: .milliseconds(50))
        #expect(f.runs == 2)
    }

    /// 「更新数据」 syncs at once and takes the place of the wait.
    @Test func aManualSyncReplacesTheWait() async throws {
        let f = Fixture(.unresolved, .keyRejected, checkEvery: .seconds(3_600))
        defer { f.clean() }
        await f.state.triggerSync(.scheduled)
        #expect(f.state.isSyncWaitingForServerRoute)
        await f.state.triggerSync()
        #expect(f.runs == 2 && !f.state.isSyncWaitingForServerRoute)
        #expect(f.state.syncHistory.records().first?.trigger == .manual)
    }

    /// 「重置配置」 ends the wait, also while the route is checked: nothing is
    /// synced for the old account.
    @Test(arguments: [true, false])
    func anAccountChangeEndsTheWait(whileChecking: Bool) async throws {
        let f = Fixture(.refused)
        defer { f.clean() }
        if whileChecking {
            f.state.serverRouteIsReady = { _ in
                f.state.applyConfig(nil)
                return false
            }
        }
        await f.state.triggerSync(.scheduled)
        #expect(f.state.isSyncWaitingForServerRoute == !whileChecking)
        f.state.applyConfig(nil)
        #expect(!f.state.isSyncWaitingForServerRoute)
        f.routeReady = true
        try await Task.sleep(for: .milliseconds(30))
        #expect(f.runs == 1)
    }

    /// A relink that lands after the last check, before the sync it starts:
    /// that sync belonged to the old account.
    @Test func aRelinkAfterTheLastCheckDropsTheSync() async throws {
        let f = Fixture(.refused)
        defer { f.clean() }
        await f.state.triggerSync(.scheduled)
        #expect(f.state.isSyncWaitingForServerRoute)
        f.state.serverProxyIsReady = { _ in
            Task { f.state.applyConfig(VibeUsageConfig(apiKey: "other", apiUrl: "https://other.test")) }
            return true
        }
        try await waitForDashboard { f.state.usageServer == UsageServer("https://other.test") }
        try await Task.sleep(for: .milliseconds(30))
        #expect(f.runs == 1 && !f.state.isSyncWaitingForServerRoute)
    }
}
