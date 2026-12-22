import Foundation
import Testing
@testable import VibeUsage

/// A system proxy that is a PAC the system cannot work out (#317): what failed
/// only for that reason says 「系统代理没响应」, everything else keeps its reason.
/// Judged from the route each request or child was given; no test reads or
/// changes the machine's settings, and nothing leaves the Mac.
struct ProxyUnresolvedTests {
    /// What the app hands a CLI child whose hosts resolved to these routes.
    private func cliEnvironment(_ answers: [String: SystemProxy.Route] = [:]) -> [String: String] {
        SystemProxy.proxyVariables(
            routes: SystemProxy.cliHosts.map { (host: $0, route: answers[$0] ?? .unresolved) },
            base: [:], allowSOCKS: true, nodeSwitch: true
        )
    }

    private var proxied: [String: String] {
        cliEnvironment(Dictionary(uniqueKeysWithValues: SystemProxy.cliHosts.map { ($0, .http(host: "127.0.0.1", port: 7890)) }))
    }

    @Test func onlyAHostLeftWithTheClosedPortFailsClosed() {
        let unresolved = cliEnvironment(["open.bigmodel.cn": .direct])
        #expect(SystemProxy.failsClosed(unresolved, host: "api.kimi.com"))
        // Sent direct by the PAC; a domain on the user's own list.
        #expect(!SystemProxy.failsClosed(unresolved, host: "open.bigmodel.cn"))
        let listed = ["HTTPS_PROXY": SystemProxy.failClosedURL, "NO_PROXY": "localhost,.kimi.com"]
        #expect(!SystemProxy.failsClosed(listed, host: "api.kimi.com"))
        // One proxy was found, or there is none.
        #expect(!SystemProxy.failsClosed(proxied, host: "api.kimi.com"))
        #expect(!SystemProxy.failsClosed([:], host: "api.kimi.com"))
    }

    // MARK: - The app's own vendor requests

    @Test func aRequestWithoutARouteSaysSoAndADeadProxyDoesNot() async throws {
        let request = URLRequest(url: URL(string: "https://vibe-usage-proxy-test.invalid/x")!)
        let unresolved = await #expect(throws: SystemProxy.Unresolved.self) {
            try await SystemProxy.data(for: request) { $0.map { _ in .unresolved } }
        }
        let error = try #require(unresolved)
        // The system's own failure for a proxy that refuses, as for a real one
        // that is down; retried as before for whatever it is.
        let dead = await #expect(throws: (any Error).self) {
            try await SystemProxy.data(for: request) { $0.map { _ in .http(host: "127.0.0.1", port: 1) } }
        }
        let refusal = try #require(dead)
        #expect(!(refusal is SystemProxy.Unresolved))
        #expect((error.underlying as NSError).domain == (refusal as NSError).domain
            && (error.underlying as NSError).code == (refusal as NSError).code)
        for underlying in [error.underlying, URLError(.cannotConnectToHost), URLError(.badServerResponse)] {
            let wrapped = SystemProxy.Unresolved(underlying: underlying)
            #expect(CodexUsageAPI.isRetryable(error: wrapped) == CodexUsageAPI.isRetryable(error: underlying))
            #expect(OpenCodeGoUsageAPI.isRetryable(error: wrapped) == OpenCodeGoUsageAPI.isRetryable(error: underlying))
        }

        let paused: [any RateLimitFetchError] = [
            CodexUsageAPI.FetchError.transport(error), OpenCodeGoUsageAPI.FetchError.transport(error),
        ]
        for failure in paused {
            #expect(failure.liveFailure == .proxyUnresolved && failure.rateLimitFailure == .absent)
        }
        let refused = CodexUsageAPI.FetchError.transport(refusal)
        #expect(refused.liveFailure == .endpointUnreachable && refused.rateLimitFailure == .transient)
    }

    // MARK: - Claude Code

    @Test func claudeWithoutARouteIsNamedOnlyWhenItGaveNoAnswer() async throws {
        func launch(_ route: @escaping (String) -> SystemProxy.Route) async -> [String: String] {
            await SystemProxy.claudeLaunch(base: [:], routes: { $0.map { (host: $0, route: route($0)) } }).environment
        }
        typealias ProbeError = ClaudeUsageProbe.ProbeError
        func reason(_ error: ProbeError, _ environment: [String: String]) -> ProviderRateLimit.LiveFailure? {
            (ClaudeUsageProbe.naming(error, environment: environment) as? any RateLimitFetchError)?.liveFailure
        }
        let closed = await launch { _ in .unresolved }
        let unanswered: [ProbeError] = [.timedOut, .noResponse, .limitsUnavailable]
        for error in unanswered {
            #expect(reason(.allCandidatesFailed(error), closed) == .proxyUnresolved)
        }
        for error in [ProbeError.noBinary, .allCandidatesFailed(ProbeError.launchFailed("x")),
                      .limitsNotApplicable, .nonessentialTrafficDisabled] {
            #expect(reason(error, closed) == error.liveFailure)
        }
        // A host the PAC answered for, a proxy that was found, and one set in
        // Claude Code's own settings.json.
        let partly = await launch { $0 == "claude.ai" ? .direct : .unresolved }
        let found = await launch { _ in .http(host: "127.0.0.1", port: 7890) }
        let own = closed.merging(["HTTPS_PROXY": "http://127.0.0.1:7890"]) { _, setting in setting }
        for environment in [partly, found, own] {
            #expect(reason(.allCandidatesFailed(ProbeError.timedOut), environment) == .claudeTimedOut)
        }
    }

    // MARK: - The quota CLI

    private func answers(
        _ fields: String, provider: ProviderRateLimit.Provider = .grok, environment: [String: String],
        region: ZCodeQuotaRegion = .zAI
    ) throws -> ProviderRateLimit {
        let output = CLIProcessRunner.Output(
            stdout: #"{"schemaVersion":1,"products":[{"id":"\#(provider.rawValue)","fetchedAt":"2026-12-22T00:00:00Z",\#(fields)}]}"#,
            stderr: "", exitCode: 0, timedOut: false
        )
        return try #require(try QuotaCLIBridge.results(
            of: output, environment: environment, providers: [provider], zCodeRegion: region, registryHost: ""
        ).first)
    }

    @Test func anUnansweredProductWithoutARouteIsPausedWithItsNumbers() throws {
        let closed = cliEnvironment()
        let meter = #""meters":[{"id":"m","label":"7d","utilization":30}]"#
        for reason in ["unreachable", "timedOut", "programNoAnswer", "loginRefreshFailed"] {
            let failed = #""status":"retryable_error","source":"live","meters":[],"failureReason":"\#(reason)""#
            let empty = try answers(failed, environment: closed)
            #expect(empty.status == .noData && empty.liveFailure == .proxyUnresolved)
            // With a proxy, the same failure is a failure.
            #expect(try answers(failed, environment: proxied).status == .retryableError)
            // The pause comes before what the local record lacks.
            for lacking in ["noLocalRecord", "periodEnded"] {
                let record = try answers(
                    #""status":"no_data","source":"local","meters":[],"emptyReason":"\#(lacking)","failureReason":"\#(reason)""#,
                    environment: closed
                )
                #expect(record.status == .noData && record.liveFailure == .proxyUnresolved)
                #expect(QuotaStatusText.emptyStateText(for: record, isDetected: true) == "系统代理没响应，已暂停读取")
            }
            let kept = try answers(#""status":"ok","source":"cache",\#(meter),"failureReason":"\#(reason)""#, environment: closed)
            #expect(kept.status == .ok && kept.liveFailure == .proxyUnresolved && kept.source == .cache)
            #expect(kept.meters.first?.window.utilization == 30)
        }
        // Reasons a missing route does not explain, and a read that needed none.
        for (fields, status, reason) in [
            (#""status":"missing_credentials","source":"live","meters":[]"#, ProviderRateLimit.Status.unauthorized,
             ProviderRateLimit.LiveFailure?.some(.credentialsNotFound)),
            (#""status":"no_data","source":"local","meters":[],"failureReason":"programNotFound""#, .noData, .programNotFound),
            (#""status":"retryable_error","source":"live","meters":[],"failureReason":"httpStatus","httpStatus":502"#,
             .retryableError, .endpointHTTPStatus(502)),
            (#""status":"ok","source":"live",\#(meter)"#, .ok, nil),
        ] {
            let result = try answers(fields, environment: closed)
            #expect(result.status == status && result.liveFailure == reason)
        }
    }

    @Test func aProductHasNoRouteOnlyWhenNoneOfItsHostsHad() throws {
        for provider in ProviderRateLimit.Provider.allCases where provider.usesQuotaCLI {
            for region in ZCodeQuotaRegion.allCases {
                let hosts = QuotaCLIBridge.vendorHosts(provider, zCodeRegion: region)
                #expect(!hosts.isEmpty && hosts.allSatisfy(SystemProxy.cliHosts.contains))
            }
        }
        let failed = #""status":"retryable_error","source":"live","meters":[],"failureReason":"unreachable""#
        let partly = cliEnvironment(["open.bigmodel.cn": .direct, "cursor.com": .direct])
        #expect(try answers(failed, provider: .zCode, environment: partly, region: .bigModel).liveFailure == .endpointUnreachable)
        #expect(try answers(failed, provider: .zCode, environment: partly, region: .zAI).liveFailure == .proxyUnresolved)
        #expect(try answers(failed, provider: .cursor, environment: partly).liveFailure == .endpointUnreachable)
        #expect(try answers(failed, provider: .kimiCode, environment: partly).liveFailure == .proxyUnresolved)
    }

    @Test func aWholeCallIsNamedOnlyWhenTheRouteStoppedIt() {
        func reason(stderr: String = "", timedOut: Bool = false, environment: [String: String],
                    providers: [ProviderRateLimit.Provider] = [.kimiCode, .zCode]) -> ProviderRateLimit.LiveFailure? {
            do {
                _ = try QuotaCLIBridge.results(
                    of: .init(stdout: "", stderr: stderr, exitCode: 1, timedOut: timedOut), environment: environment,
                    providers: providers, zCodeRegion: .bigModel, registryHost: "registry.npmjs.org"
                )
                return nil
            } catch {
                return QuotaCLIBridge.liveFailure(for: error)
            }
        }
        let closed = cliEnvironment()
        let noCLI = "vibe-usage launcher: TypeError: fetch failed"
        #expect(reason(stderr: noCLI, environment: closed) == .proxyUnresolved)
        #expect(reason(timedOut: true, environment: closed) == .proxyUnresolved)
        #expect(reason(stderr: noCLI, environment: proxied) == .cliFailed)
        #expect(reason(stderr: noCLI, environment: cliEnvironment(["registry.npmjs.org": .direct])) == .cliFailed)
        #expect(reason(timedOut: true, environment: proxied) == .cliTimedOut)
        #expect(reason(timedOut: true, environment: cliEnvironment(["open.bigmodel.cn": .direct])) == .cliTimedOut)
        #expect(reason(stderr: "vibe-usage launcher: registry returned 503 for @vibe-cafe/vibe-usage@latest", environment: closed) == .cliFailed)
        #expect(reason(stderr: "TypeError: x is not a function", environment: closed) == .cliFailed)
    }

    // MARK: - Sync

    private func run(_ stderr: String, exit: Int32 = 1, timedOut: Bool = false) -> CLIProcessRunner.Output {
        .init(stdout: "Vibe Usage · by VibeCafé", stderr: stderr, exitCode: exit, timedOut: timedOut)
    }

    @Test func aSyncIsHeldOnlyWhenItsRouteStoppedIt() {
        func held(_ output: CLIProcessRunner.Output, _ environment: [String: String]) -> Bool {
            SyncEngine.heldByProxy(output, environment: environment, server: "vibefriends.com", registry: "registry.npmjs.org")
        }
        // The CLI's and the launcher's own lines (0.15.21), most of them
        // measured against a closed port, sandboxed to this Mac.
        let noCLI = run("vibe-usage launcher: TypeError: fetch failed")
        let unanswered = [
            run("✗ 暂时无法读取上传设置，本次同步已安全取消（未上传数据）。请稍后重试。"),
            run("✗ 同步失败: connect ECONNREFUSED 127.0.0.1:1"),
            // npm had no route either, so the cached CLI ran.
            run("vibe-usage launcher notice: stage=network; running cached @vibe-cafe/vibe-usage@0.15.21 because latest is unavailable (fetch failed: ECONNREFUSED)\n\n✗ 同步失败: connect ECONNREFUSED 127.0.0.1:1"),
            run("✗ 同步失败: Request timed out (60s)"),
            run("✗ 同步未完成: Codex 本次未上传：服务端暂时没有答复这台设备的 Ultrafast 档位起点，其他工具已正常同步，下次同步自动补传。"),
            // Cached settings, and only windows a server check protects changed.
            // The same line follows an HTTP 400 for the settings, which takes a route.
            run("✗ 同步未完成: antigravity 暂未更新的时间段 1 个（上传设置不可用 1）"),
            run("", timedOut: true),
        ]
        let closed = cliEnvironment()
        let serverDirect = cliEnvironment(["vibefriends.com": .direct])
        for output in unanswered {
            #expect(held(output, closed), "\(output.stderr)")
            #expect(!held(output, proxied) && !held(output, serverDirect) && !held(output, [:]), "\(output.stderr)")
        }
        #expect(held(noCLI, closed) && held(noCLI, serverDirect))
        #expect(!held(noCLI, proxied) && !held(noCLI, cliEnvironment(["registry.npmjs.org": .direct])))
        // Not the route: the key, the server's answer, a crash, a tool's
        // warning before another failure, a sync that went through.
        for output in [
            run("✗ API Key 无效，请运行 `npx @vibe-cafe/vibe-usage init` 重新配置。"),
            run("✗ 同步失败: HTTP 502: bad gateway"),
            run("RangeError: Invalid string length\n    at node:internal/readline"),
            run("  cursor: Cursor usage export skipped (network: ECONNREFUSED). 请检查终端网络和代理配置；浏览器能访问 Cursor 不代表 Node.js 使用了相同代理。\n✗ 同步失败: Invalid JSON response: <html>"),
            run("vibe-usage launcher: could not install @vibe-cafe/vibe-usage@0.15.21: ENOSPC: no space left on device"),
            run("", exit: 0),
        ] {
            #expect(!held(output, closed), "\(output.stderr)")
        }
    }

    /// The line says so until the next sync starts; the history records the
    /// run exactly as before.
    @Test @MainActor func aHeldSyncShowsAsPausedUntilTheNextOne() async throws {
        let domain = TestPreferences.makeDomain("ProxyUnresolvedTests")
        defer { TestPreferences.remove(domain) }
        let state = AppState(
            initialConfig: VibeUsageConfig(apiKey: "fixture", apiUrl: "https://example.test"), loadConfig: { nil },
            usageFetcher: { _, _, _ in UsageResponse(buckets: [], hasAnyData: false, names: nil) },
            activityFetcher: { _, _, _, _, _ in throw URLError(.notConnectedToInternet) },
            quotaDefaults: try #require(UserDefaults(suiteName: domain))
        )
        // The wait for the route is `HeldSyncTests`' subject.
        state.serverRouteIsReady = { _ in false }
        state.routeRecoveryTiming = RouteRecovery.Timing(
            sleep: { _ in try? await Task.sleep(for: .seconds(3_600)) }, watchProxy: { _ in {} }
        )
        defer { state.applyConfig(nil) }
        let failed = run("✗ 同步失败: connect ECONNREFUSED 127.0.0.1:1")
        state.runSync = { (.failure(.proxyUnresolved), SyncEngine.outcome(for: failed)) }
        await state.triggerSync()
        #expect(state.syncStatus == .paused("系统代理没响应，已暂停同步"))
        let record = try #require(state.syncHistory.records().first)
        #expect(record.result == .failure && record.reason == .network)

        state.runSync = {
            #expect(state.syncStatus == .syncing)
            return (.failure(.timeout), nil)
        }
        await state.triggerSync()
        #expect(state.syncStatus == .error("同步超时"))
    }
}
