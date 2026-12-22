import Foundation
import Network
import Testing
@testable import VibeUsage

/// #146: the four requests to our own server (usage, active time, the device
/// sign-in's code and poll) follow the system route, pinned, and are held
/// while that route cannot be followed; a held dashboard read is made up once.
/// The system settings are dictionaries of the shape the system returns
/// (`FakeProxySettings`); a local server, a PAC it serves and the stand-in
/// proxy (`StandInProxy`) stand in for the network. Nothing reads or changes
/// the machine's settings, and nothing leaves 127.0.0.1.
struct ServerRouteTests {

    // MARK: - The four requests

    /// No proxy, the user's bypass list and a PAC's `DIRECT`: sent, direct.
    @Test(arguments: ServerRequest.allCases)
    func directRoutesReachTheServer(_ request: ServerRequest) async throws {
        let server = try await LocalUsageServer.start()
        defer { server.stop() }
        let settings: [FakeProxySettings] = [
            .none,
            .http(1, except: ["127.0.0.1"]),
            .pacScript(#"function FindProxyForURL(u, h) { return "DIRECT"; }"#),
        ]
        for setting in settings {
            try await request.send(to: UsageServer(server.baseURL), transport: SettingsBox(setting).transport)
        }
        #expect(server.apiPaths == Array(repeating: request.path, count: settings.count))
    }

    /// A proxy that answers carries the request (HTTP, SOCKS, a PAC's
    /// proxy). The stand-in proxy answers 502, so the request itself fails.
    /// The target is a name that never resolves (`ServerRouteTests.elsewhere`):
    /// under fixed proxy settings the system sends loopback addresses direct
    /// (seen on macOS 26 in CI), so a fixed proxy is only exercised for a
    /// server that is not on this Mac.
    @Test(arguments: ServerRequest.allCases)
    func aProxyThatAnswersCarriesTheRequest(_ request: ServerRequest) async throws {
        let http = try await StandInProxy.start()
        let socks = try await StandInProxy.start()
        let pac = try await StandInProxy.start()
        defer { http.stop(); socks.stop(); pac.stop() }
        let target = Self.elsewhere

        _ = try? await request.send(to: target, transport: SettingsBox(.http(http.port)).transport)
        _ = try? await request.send(to: target, transport: SettingsBox(.socks(socks.port)).transport)
        _ = try? await request.send(to: target, transport: SettingsBox(.pacScript(
            "function FindProxyForURL(u, h) { return \"PROXY 127.0.0.1:\(pac.port)\"; }"
        )).transport)

        // The route check's own connection (opened and closed, no bytes) is
        // recorded as an empty chunk.
        func received(_ proxy: StandInProxy) throws -> Data { try #require(proxy.firstChunks().first { !$0.isEmpty }) }
        let line = "\(request.method) \(target.baseURL)\(request.path)"
        #expect(String(decoding: try received(http), as: UTF8.self).hasPrefix(line))
        #expect(try received(socks).first == 0x05) // SOCKS5 greeting
        #expect(String(decoding: try received(pac), as: UTF8.self).hasPrefix(line))
    }

    /// Every unsure route holds the request: nothing reaches the server, and
    /// nothing goes direct. `URLSession.shared` sends all the PAC cases direct
    /// (measured 2026-12-14). A PAC applies to the local server too; fixed
    /// proxies do not (loopback goes direct under them, the system's rule),
    /// so they are checked for a server elsewhere, where they must hold too.
    @Test(arguments: ServerRequest.allCases)
    func anUnsureRouteHoldsTheRequest(_ request: ServerRequest) async throws {
        let server = try await LocalUsageServer.start()
        defer { server.stop() }
        let pac: [FakeProxySettings] = [
            // The PAC names a proxy that is not running.
            .pacScript(#"function FindProxyForURL(u, h) { return "PROXY 127.0.0.1:1"; }"#),
            // Also with its own fallback: the first answer is the route.
            .pacScript(#"function FindProxyForURL(u, h) { return "PROXY 127.0.0.1:1; DIRECT"; }"#),
            // A broken PAC, a PAC address that answers 404, one that does not
            // answer (the proxy client serving it is not up).
            .pacScript("function ("),
            .pacURL("\(server.baseURL)/missing.pac"),
            .pacURL("http://127.0.0.1:1/proxy.pac"),
        ]
        // Fixed proxies that are not running.
        let fixed: [FakeProxySettings] = [.http(1), .socks(1)]
        for setting in pac {
            await #expect(throws: SystemProxy.RouteNotReady.self, "\(setting)") {
                try await request.send(to: UsageServer(server.baseURL), transport: SettingsBox(setting).transport)
            }
        }
        for setting in pac + fixed {
            await #expect(throws: SystemProxy.RouteNotReady.self, "\(setting), server elsewhere") {
                try await request.send(to: Self.elsewhere, transport: SettingsBox(setting).transport)
            }
        }
        #expect(server.apiPaths.isEmpty)
    }

    /// A server that is not on this Mac, by a name that never resolves: the
    /// tests only look at what reaches the stand-in proxy, or at a request
    /// held before anything is sent.
    static let elsewhere = UsageServer("http://vibe-usage-server.invalid")

    /// The shipped entry points (default transport, the live sign-in
    /// service, `AppState`'s default readers) go through the pinned route:
    /// with an unsure route bound for this task nothing reaches the server.
    /// Fails if any of them is put back on `URLSession.shared`.
    @Test @MainActor
    func theShippedEntryPointsHoldOnAnUnsureRoute() async throws {
        let server = try await LocalUsageServer.start()
        defer { server.stop() }
        let target = UsageServer(server.baseURL)
        let domain = TestPreferences.makeDomain("ShippedEntry")
        defer { TestPreferences.remove(domain) }
        let unsure: @Sendable ([URL]) async -> [SystemProxy.Route] = { urls in urls.map { _ in .unresolved } }
        try await SystemProxy.$serverRoutes.withValue(unsure) {
            let client = APIClient(server: target, apiKey: "fixture")
            await #expect(throws: SystemProxy.RouteNotReady.self) { _ = try await client.fetchUsage(range: .days(1)) }
            await #expect(throws: SystemProxy.RouteNotReady.self) {
                _ = try await client.fetchActivity(range: .days(1), filters: FilterState())
            }
            // A PAC that cannot be read or evaluated is named (#317).
            let held = await #expect(throws: SystemProxy.RouteNotReady.self) {
                _ = try await DeviceLinkService.live.requestCode(target, "fixture", nil)
            }
            #expect(held?.localizedDescription == "系统代理没响应")
            await #expect(throws: SystemProxy.RouteNotReady.self) {
                _ = try await DeviceLinkService.live.poll(target, "fixture")
            }

            let state = AppState(
                initialConfig: VibeUsageConfig(apiKey: "fixture", apiUrl: server.baseURL), loadConfig: { nil },
                quotaDefaults: UserDefaults(suiteName: domain)!, notificationCenter: NotificationCenter()
            )
            state.routeRecoveryTiming = RouteRecovery.Timing(
                sleep: { _ in try? await Task.sleep(for: .seconds(3_600)) }, watchProxy: { _ in {} }
            )
            await state.fetchUsageData()
            try await waitForDashboard { state.isWaitingForServerRoute && !state.isLoadingData && !state.isLoadingActivity }
            state.applyConfig(nil)
        }
        // A proxy that is read but does not answer: still a refused connection.
        let dead: @Sendable ([URL]) async -> [SystemProxy.Route] = { urls in urls.map { _ in .http(host: "127.0.0.1", port: 1) } }
        await SystemProxy.$serverRoutes.withValue(dead) {
            let refused = await #expect(throws: URLError.self) {
                _ = try await DeviceLinkService.live.requestCode(target, "fixture", nil)
            }
            #expect(refused?.code == .cannotConnectToHost)
        }
        #expect(server.apiPaths.isEmpty)
    }

    /// The route is read for every request: a proxy switched from A to B
    /// carries the next request on B, never A (each route has its session).
    /// A server elsewhere, as fixed proxies leave loopback direct.
    @Test func aProxySwitchedFromAToBIsFollowed() async throws {
        let a = try await StandInProxy.start()
        let b = try await StandInProxy.start()
        defer { a.stop(); b.stop() }
        let settings = SettingsBox(.http(a.port))
        func requests(_ proxy: StandInProxy) -> Int { proxy.firstChunks().filter { !$0.isEmpty }.count }

        _ = try? await ServerRequest.usage.send(to: Self.elsewhere, transport: settings.transport)
        #expect(requests(a) == 1 && requests(b) == 0)
        settings.current = .http(b.port)
        _ = try? await ServerRequest.usage.send(to: Self.elsewhere, transport: settings.transport)
        #expect(requests(a) == 1 && requests(b) == 1)
    }

    /// A custom server follows its own route: a PAC that sends it direct is
    /// the user's rule even when everything else goes through a proxy.
    @Test(arguments: ServerRequest.allCases)
    func aCustomServerFollowsItsOwnRoute(_ request: ServerRequest) async throws {
        let server = try await LocalUsageServer.start()
        defer { server.stop() }
        let pac = SettingsBox(.pacScript(
            #"function FindProxyForURL(u, h) { return h == "127.0.0.1" ? "DIRECT" : "PROXY 127.0.0.1:1"; }"#
        ))
        try await request.send(to: UsageServer("\(server.baseURL)/team/"), transport: pac.transport)
        #expect(server.apiPaths == ["/team\(request.path)"])
        #expect(await pac.followable([URL(string: "https://vibefriends.com/api/usage")!]) == false)
    }

    @Test func routesAreFollowableOnlyWhenEveryOneIs() async throws {
        let proxy = try await StandInProxy.start()
        defer { proxy.stop() }
        let urls = [URL(string: "https://github.com/a")!, URL(string: "https://objects.githubusercontent.com/")!]
        let up = SystemProxy.Route.http(host: "127.0.0.1", port: proxy.port)
        func routes(_ list: [SystemProxy.Route]) -> @Sendable ([URL]) async -> [SystemProxy.Route] {
            { _ in list }
        }
        #expect(await SystemProxy.followableRoutes(for: urls, routes: routes([.direct, up])) == [.direct, up])
        #expect(await SystemProxy.followableRoutes(for: urls, routes: routes([.direct, .unresolved])) == nil)
        #expect(await SystemProxy.followableRoutes(for: urls, routes: routes([up, .http(host: "127.0.0.1", port: 1)])) == nil)
        #expect(await SystemProxy.followableRoutes(for: urls, routes: routes([.direct])) == nil)
    }

    /// Known at once only with no PAC, no automatic discovery and fixed
    /// settings that send every URL direct.
    @Test @MainActor
    func directAtOnceOnlyWithoutPACAndWithEveryURLDirect() {
        let urls = UpdaterViewModel.downloadHosts.map { URL(string: "https://\($0)/")! }
            + [URL(string: UpdaterViewModel.stableFeedURL)!]
        #expect(SystemProxy.routesAreDirectAtOnce(urls, settings: [:]))
        #expect(SystemProxy.routesAreDirectAtOnce(urls, settings: FakeProxySettings.http(7890, except: [
            "github.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com",
        ]).dictionary))
        #expect(!SystemProxy.routesAreDirectAtOnce(urls, settings: FakeProxySettings.http(7890).dictionary))
        #expect(!SystemProxy.routesAreDirectAtOnce(urls, settings: FakeProxySettings.http(7890, except: ["github.com"]).dictionary))
        #expect(!SystemProxy.routesAreDirectAtOnce(urls, settings: FakeProxySettings.socks(7891).dictionary))
        #expect(!SystemProxy.routesAreDirectAtOnce(urls, settings: FakeProxySettings.pacScript(
            #"function FindProxyForURL(u, h) { return "DIRECT"; }"#).dictionary))
        #expect(!SystemProxy.routesAreDirectAtOnce(urls, settings: FakeProxySettings.pacURL("http://127.0.0.1:1/p.pac").dictionary))
        #expect(!SystemProxy.routesAreDirectAtOnce(urls, settings: ["ProxyAutoDiscoveryEnable": 1]))
        #expect(!SystemProxy.routesAreDirectAtOnce(urls, settings: nil))
    }

    // MARK: - The dashboard

    /// A login launch whose wait for the proxy ran out no longer sends as
    /// before: the reads are held, the panel ends its loading state (figures
    /// unavailable, no spinner), and once the route can be followed the
    /// period is read again, once, in both styles.
    @Test(arguments: [InterfaceStyle.modern, .classic]) @MainActor
    func aLoginLaunchThatRanOutHoldsTheReadsAndReadsOnceWhenTheRouteIsBack(_ style: InterfaceStyle) async throws {
        let server = try await LocalUsageServer.start()
        defer { server.stop() }
        // The proxy client serves the PAC and has not started yet.
        let settings = SettingsBox(.pacURL("http://127.0.0.1:1/proxy.pac"))
        let f = HeldReadFixture(server: server, settings: settings, style: style)
        defer { f.clean() }
        let state = f.state
        let waited = Task.detached {
            await LoginLaunch.waitForProxy(
                urls: [URL(string: server.baseURL)!], limit: 0.05, interval: 0.01,
                routes: { await SystemProxy.routes(for: $0, settings: { settings.current.dictionary }) }
            )
        }
        state.launchProxyWait = Task { _ = await waited.value }

        await state.fetchUsageData()
        try await waitForDashboard { !state.isLoadingData && !state.isLoadingActivity && state.isWaitingForServerRoute }
        #expect(await waited.value == false)
        #expect(server.apiPaths.isEmpty)
        #expect(state.hasLoadedUsageData && state.usageReadFailed && !state.isUsageReadPending)
        #expect(!state.isInitialDataLoad && state.activity == nil)

        // Still unsure at the next checks: still nothing.
        try await waitForDashboard { f.checks >= 3 }
        #expect(server.apiPaths.isEmpty)

        // The proxy client is up and its PAC answers.
        settings.current = .pacScript(#"function FindProxyForURL(u, h) { return "DIRECT"; }"#)
        try await waitForDashboard { server.apiPaths.count == 2 && !state.isLoadingData && state.activity != nil }
        #expect(Set(server.apiPaths) == ["/api/usage", "/api/usage/activity"])
        #expect(!state.usageReadFailed && !state.isWaitingForServerRoute)
        try await Task.sleep(for: .milliseconds(50))
        #expect(server.apiPaths.count == 2)
    }

    /// Several held reads (an open, a refresh, a period change) make one
    /// recovery and one re-read of the selected period.
    @Test @MainActor
    func heldReadsAreMadeUpTogetherOnce() async throws {
        let server = try await LocalUsageServer.start()
        defer { server.stop() }
        let settings = SettingsBox(.pacScript("function ("))
        let f = HeldReadFixture(server: server, settings: settings, style: .modern)
        defer { f.clean() }
        let state = f.state

        await state.panelWillOpen().value
        await state.fetchUsageData()
        state.selectUsagePeriod(.sevenDays)
        try await waitForDashboard { !state.isLoadingData && !state.isLoadingActivity && state.isWaitingForServerRoute }
        #expect(server.apiPaths.isEmpty)

        settings.current = .none
        try await waitForDashboard { server.apiPaths.count == 2 && state.activity != nil }
        try await Task.sleep(for: .milliseconds(50))
        #expect(server.apiQueries.count == 2)
        #expect(server.apiQueries.allSatisfy { $0.contains("days=7") })
        #expect(!state.isWaitingForServerRoute)
    }

    /// 「重置配置」 or a relink stops the wait: nothing is read for the old
    /// account once the route is back.
    @Test @MainActor
    func unlinkingStopsTheHeldRead() async throws {
        let server = try await LocalUsageServer.start()
        defer { server.stop() }
        // The PAC's proxy is down (a fixed proxy would leave the local server direct).
        let settings = SettingsBox(.pacScript(#"function FindProxyForURL(u, h) { return "PROXY 127.0.0.1:1"; }"#))
        let f = HeldReadFixture(server: server, settings: settings, style: .modern)
        defer { f.clean() }
        let state = f.state

        await state.fetchUsageData()
        try await waitForDashboard { state.isWaitingForServerRoute }
        state.applyConfig(nil)
        #expect(!state.isWaitingForServerRoute)
        settings.current = .none
        try await Task.sleep(for: .milliseconds(100))
        #expect(server.apiPaths.isEmpty)
    }

    /// Only one of the two reads held (the other answered): the recovery
    /// re-reads the period once and the held one arrives.
    @Test(arguments: [DashboardRead.usage, .activity]) @MainActor
    func onlyOneHeldReadIsMadeUp(_ held: DashboardRead) async throws {
        let f = StandInReads(style: .modern)
        defer { f.clean() }
        let state = f.state
        f.holding = [held]

        await state.fetchUsageData()
        try await waitForDashboard { state.isWaitingForServerRoute && !state.isLoadingData && !state.isLoadingActivity }
        let other: DashboardRead = held == .usage ? .activity : .usage
        #expect(f.answered == [other])

        f.holding = []
        f.routeReady = true
        try await waitForDashboard { !state.isWaitingForServerRoute && f.answered.contains(held) }
        try await waitForDashboard { state.activity != nil && !state.usageReadFailed }
        try await Task.sleep(for: .milliseconds(50))
        #expect(f.answered.filter { $0 == held }.count == 1)
    }

    /// The period's usage and active time arriving by another way (a refresh,
    /// an open, a sync) ends a wait that has backed off: no extra read later.
    /// One of them alone does not.
    @Test @MainActor
    func aReadThatArrivesOtherwiseEndsTheWait() async throws {
        let f = StandInReads(style: .modern, sleep: { _ in try? await Task.sleep(for: .seconds(3_600)) })
        defer { f.clean() }
        let state = f.state
        f.holding = [.usage, .activity]
        await state.fetchUsageData()
        try await waitForDashboard { state.isWaitingForServerRoute && !state.isLoadingActivity }

        // The route is back; usage answers, active time is still held.
        f.holding = [.activity]
        await state.fetchUsageData()
        try await waitForDashboard { !state.isLoadingActivity && f.answered == [.usage] }
        #expect(state.isWaitingForServerRoute)

        f.holding = []
        await state.fetchUsageData()
        try await waitForDashboard { state.activity != nil && !state.isWaitingForServerRoute }
        #expect(f.answered.sorted { "\($0)" < "\($1)" } == [.activity, .usage, .usage])
        #expect(f.checks == 0)
    }

    // MARK: - The wait

    @Test func checksComeEveryTwoSecondsThenLessOftenUpToAMinute() {
        let waits = (0..<22).map(RouteRecovery.interval(afterRound:))
        #expect(waits.prefix(15).allSatisfy { $0 == 2 })
        #expect(Array(waits[15...19]) == [4, 8, 16, 32, 60])
        #expect(waits.last == 60)
    }

    /// A change of the system proxy settings checks at once; a second start
    /// while it waits changes nothing; a stop ends it without `onReady`.
    @Test @MainActor
    func aProxySettingsChangeChecksAtOnce() async throws {
        let watch = ProxyWatchStandIn()
        let probe = RecoveryProbe()
        let recovery = RouteRecovery(timing: RouteRecovery.Timing(
            sleep: { _ in try? await Task.sleep(for: .seconds(3_600)) },
            watchProxy: watch.start
        )) {
            probe.checks += 1
            return probe.ready
        } onReady: {
            probe.readied += 1
        }
        recovery.start()
        recovery.start()
        try await waitForDashboard { watch.watching }
        #expect(probe.checks == 0)
        watch.change()
        try await waitForDashboard { probe.checks == 1 && watch.watching }
        probe.ready = true
        watch.change()
        try await waitForDashboard { probe.readied == 1 }
        #expect(probe.checks == 2 && !recovery.isWaiting && !watch.watching)

        probe.ready = false
        recovery.start()
        try await waitForDashboard { watch.watching }
        recovery.stop()
        try await waitForDashboard { !watch.watching }
        watch.change()
        try await Task.sleep(for: .milliseconds(20))
        #expect(probe.checks == 2 && probe.readied == 1)
    }
}

// MARK: - Fixtures

/// One of the four requests to our own server.
enum ServerRequest: CaseIterable, Sendable, CustomTestStringConvertible {
    case usage, activity, deviceCode, devicePoll

    var path: String {
        switch self {
        case .usage: "/api/usage"
        case .activity: "/api/usage/activity"
        case .deviceCode: "/api/usage/device/code"
        case .devicePoll: "/api/usage/device/poll"
        }
    }

    var method: String {
        switch self {
        case .usage, .activity: "GET"
        case .deviceCode, .devicePoll: "POST"
        }
    }

    var testDescription: String { path }

    func send(to server: UsageServer, transport: ServerTransport) async throws {
        let client = APIClient(server: server, apiKey: "fixture", transport: transport)
        switch self {
        case .usage: _ = try await client.fetchUsage(range: .days(1))
        case .activity: _ = try await client.fetchActivity(range: .days(1), filters: FilterState())
        case .deviceCode:
            _ = try await requestDeviceCode(server: server, clientName: "fixture", hostname: nil, transport: transport)
        case .devicePoll: _ = try await pollDeviceCode(server: server, deviceCode: "fixture", transport: transport)
        }
    }
}

/// macOS proxy settings, as the system hands them out.
enum FakeProxySettings: Sendable, CustomStringConvertible {
    case none
    case http(Int, except: [String] = [])
    case socks(Int)
    case pacScript(String)
    case pacURL(String)

    var dictionary: [String: Any] {
        switch self {
        case .none:
            return [:]
        case let .http(port, except):
            return [
                "HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": port,
                "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": port,
                "ExceptionsList": except,
            ]
        case let .socks(port):
            return ["SOCKSEnable": 1, "SOCKSProxy": "127.0.0.1", "SOCKSPort": port]
        case let .pacScript(script):
            return ["ProxyAutoConfigEnable": 1, "ProxyAutoConfigJavaScript": script]
        case let .pacURL(url):
            return ["ProxyAutoConfigEnable": 1, "ProxyAutoConfigURLString": url]
        }
    }

    var description: String {
        switch self {
        case .none: "no proxy"
        case let .http(port, except): "HTTP 127.0.0.1:\(port) except \(except)"
        case let .socks(port): "SOCKS 127.0.0.1:\(port)"
        case let .pacScript(script): "PAC script \(script)"
        case let .pacURL(url): "PAC at \(url)"
        }
    }
}

/// Settings a test can change while a read is held.
final class SettingsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: FakeProxySettings

    init(_ value: FakeProxySettings) { self.value = value }

    var current: FakeProxySettings {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }

    var routes: @Sendable ([URL]) async -> [SystemProxy.Route] {
        { urls in await SystemProxy.routes(for: urls, settings: { self.current.dictionary }) }
    }

    /// `ServerTransport.pinned` under these settings.
    var transport: ServerTransport {
        let routes = self.routes
        return ServerTransport { try await SystemProxy.serverData(for: $0, routes: routes) }
    }

    func followable(_ urls: [URL]) async -> Bool {
        await SystemProxy.followableRoutes(for: urls, routes: routes) != nil
    }
}

/// An `AppState` whose reads go through the real client and pinned transport
/// under `settings`, to the local server, with route checks every millisecond.
@MainActor
final class HeldReadFixture {
    let domain = TestPreferences.makeDomain("HeldRead")
    let state: AppState
    private(set) var checks = 0

    init(server: LocalUsageServer, settings: SettingsBox, style: InterfaceStyle) {
        let preference = InterfaceStylePreference(domain: domain, rollout: .externalTest)
        preference.select(style)
        let transport = settings.transport
        state = AppState(
            initialConfig: VibeUsageConfig(apiKey: "fixture", apiUrl: server.baseURL), loadConfig: { nil },
            usageFetcher: { server, key, range in
                try await APIClient(server: server, apiKey: key, transport: transport).fetchUsage(range: range)
            },
            activityFetcher: { server, key, range, filters, hourly in
                try await APIClient(server: server, apiKey: key, transport: transport)
                    .fetchActivity(range: range, filters: filters, hourly: hourly)
            },
            quotaDefaults: UserDefaults(suiteName: domain)!, interfaceStyle: preference,
            notificationCenter: NotificationCenter()
        )
        state.applyDefaultTimeRange()
        state.serverRouteIsReady = { [unowned self] server in
            self.checks += 1
            return await settings.followable([server.url(for: "api/usage")!])
        }
        state.routeRecoveryTiming = RouteRecovery.Timing(
            sleep: { _ in try? await Task.sleep(for: .milliseconds(1)) },
            watchProxy: { _ in {} }
        )
    }

    func clean() { TestPreferences.remove(domain) }
}

/// An `AppState` whose reads answer or are held as the test says, with a
/// stand-in route check (no network at all).
@MainActor
final class StandInReads {
    let domain = TestPreferences.makeDomain("StandInReads")
    let state: AppState
    var holding: Set<DashboardRead> = []
    var routeReady = false
    private(set) var answered: [DashboardRead] = []
    private(set) var checks = 0

    init(style: InterfaceStyle,
         sleep: @escaping @Sendable (TimeInterval) async -> Void = { _ in try? await Task.sleep(for: .milliseconds(1)) }) {
        let preference = InterfaceStylePreference(domain: domain, rollout: .externalTest)
        preference.select(style)
        weak var me: StandInReads?
        state = AppState(
            initialConfig: VibeUsageConfig(apiKey: "fixture", apiUrl: "https://example.test"), loadConfig: { nil },
            usageFetcher: { _, _, _ in
                guard let me, !me.holding.contains(.usage) else { throw SystemProxy.RouteNotReady() }
                me.answered.append(.usage)
                return UsageResponse(buckets: [], hasAnyData: false, names: nil)
            },
            activityFetcher: { _, _, _, _, _ in
                guard let me, !me.holding.contains(.activity) else { throw SystemProxy.RouteNotReady() }
                me.answered.append(.activity)
                return UsageActivity(activeSeconds: 60, workSeconds: 60, parallel: 1, series: [],
                                     firstBucketStart: "2020-01-01T00:00:00Z")
            },
            quotaDefaults: UserDefaults(suiteName: domain)!, interfaceStyle: preference,
            notificationCenter: NotificationCenter()
        )
        me = self
        state.applyDefaultTimeRange()
        state.serverRouteIsReady = { [unowned self] _ in
            self.checks += 1
            return self.routeReady
        }
        state.routeRecoveryTiming = RouteRecovery.Timing(sleep: sleep, watchProxy: { _ in {} })
    }

    func clean() { TestPreferences.remove(domain) }
}

@MainActor
final class RecoveryProbe {
    var checks = 0
    var ready = false
    var readied = 0
}

/// Stands in for `SystemProxyWatch`: a test reports a change.
@MainActor
final class ProxyWatchStandIn {
    private var onChange: (@MainActor () -> Void)?
    var watching: Bool { onChange != nil }

    var start: ProxyChangeWatch {
        { [unowned self] onChange in
            self.onChange = onChange
            return { [weak self] in self?.onChange = nil }
        }
    }

    func change() {
        let notify = onChange
        onChange = nil
        notify?()
    }
}

/// A local HTTP server for our server's four paths (404 otherwise). Records
/// the path and query of every request.
final class LocalUsageServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "local-usage-server")
    private let lock = NSLock()
    private var requests: [(path: String, query: String)] = []
    private(set) var port = 0

    var baseURL: String { "http://127.0.0.1:\(port)" }
    /// What reached an `/api/` path, in order.
    var apiPaths: [String] { lock.withLock { requests.map(\.path).filter { $0.contains("/api/") } } }
    var apiQueries: [String] { lock.withLock { requests.filter { $0.path.contains("/api/") }.map(\.query) } }

    private init(listener: NWListener) { self.listener = listener }

    static func start() async throws -> LocalUsageServer {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let server = LocalUsageServer(listener: try NWListener(using: parameters))
        server.listener.newConnectionHandler = { [server] connection in
            connection.start(queue: server.queue)
            server.read(connection, buffer: Data())
        }
        let port: Int = try await withCheckedThrowingContinuation { continuation in
            let once = OnceFlag()
            server.listener.stateUpdateHandler = { [server] state in
                switch state {
                case .ready:
                    if once.claim() { continuation.resume(returning: Int(server.listener.port?.rawValue ?? 0)) }
                case let .failed(error):
                    if once.claim() { continuation.resume(throwing: error) }
                default: break
                }
            }
            server.listener.start(queue: server.queue)
        }
        server.port = port
        return server
    }

    func stop() { listener.cancel() }

    /// Reads the head and a `Content-Length` body, answers and closes.
    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
            let buffer = buffer + (data ?? Data())
            guard let headEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if isComplete || error != nil { connection.cancel() } else { read(connection, buffer: buffer) }
                return
            }
            let head = String(decoding: buffer[..<headEnd.lowerBound], as: UTF8.self)
            let length = head.split(separator: "\r\n").lazy
                .compactMap { line -> Int? in
                    let parts = line.split(separator: ":", maxSplits: 1)
                    guard parts.count == 2, parts[0].lowercased() == "content-length" else { return nil }
                    return Int(parts[1].trimmingCharacters(in: .whitespaces))
                }.first ?? 0
            if buffer.count - headEnd.upperBound < length, !isComplete, error == nil {
                read(connection, buffer: buffer)
                return
            }
            let target = head.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            let parts = target.split(separator: "?", maxSplits: 1).map(String.init)
            let path = parts.first ?? "/"
            lock.withLock { requests.append((path, parts.count > 1 ? parts[1] : "")) }
            let (status, body) = Self.answer(path)
            let reply = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    private static func answer(_ path: String) -> (String, String) {
        if path.hasSuffix("/api/usage/activity") {
            return ("200 OK", #"{"activeSeconds":60,"workSeconds":60,"parallel":1,"series":[],"firstBucketStart":"2020-01-01T00:00:00Z"}"#)
        }
        if path.hasSuffix("/api/usage/device/code") {
            return ("200 OK", #"{"deviceCode":"d","userCode":"U","verificationUri":"https://x.invalid","verificationUriComplete":"https://x.invalid","expiresIn":60,"interval":5}"#)
        }
        if path.hasSuffix("/api/usage/device/poll") {
            return ("200 OK", #"{"error":"authorization_pending"}"#)
        }
        if path.hasSuffix("/api/usage") {
            return ("200 OK", #"{"buckets":[],"hasAnyData":false}"#)
        }
        return ("404 Not Found", "{}")
    }
}

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
        lock.withLock {
            defer { claimed = true }
            return !claimed
        }
    }
}
