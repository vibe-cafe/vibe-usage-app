import Foundation
import Testing
@testable import VibeUsage

/// The skin data interface v1 (#189): what `AppState.skinData` projects and
/// how `SkinInterface.current.json` writes it. Fake readers only; nothing here is
/// real data.
@MainActor
struct SkinDataTests {
    typealias Provider = ProviderRateLimit.Provider

    // MARK: Usage figures

    @Test func figuresAreFreshStaleOrNoneByTheThreeRules() async throws {
        let f = SkinFixture()
        defer { f.clean() }
        let state = f.makeState()
        await state.fetchUsageData()
        let today = f.data(state).usage
        #expect(today.figures == .fresh && today.error == nil && today.figuresPeriod == today.period)
        #expect(today.period.id == "today" && today.total?.costUsd == 6.5 && today.total?.tokens == 6_000)

        // The same period's refresh fails: its figures stay fresh, with the error.
        f.usage = { _ in throw URLError(.timedOut) }
        await state.fetchUsageData()
        let failed = f.data(state).usage
        #expect(failed.figures == .fresh && failed.error == .readFailed)
        #expect(failed.total == today.total && failed.series == today.series && failed.rankings == today.rankings)

        // Another period is being read: the previous figures, all from the same response.
        let gate = AsyncGate()
        f.usage = { range in
            await gate.wait()
            return SkinFixture.response(for: range)
        }
        state.selectUsagePeriod(.sevenDays)
        let waiting = f.data(state).usage
        #expect(waiting.loading && waiting.figures == .stale)
        #expect(waiting.period.id == "7d" && waiting.figuresPeriod == today.period)
        #expect(waiting.total == today.total && waiting.series == today.series && waiting.rankings == today.rankings)
        await gate.open()
        try await waitForDashboard { !state.isLoadingData }
        #expect(f.data(state).usage.figures == .fresh && f.data(state).usage.period.id == "7d")

        // A new period's read fails with nothing to show: no figures, never zero.
        f.usage = { _ in throw URLError(.timedOut) }
        state.selectUsagePeriod(.thirtyDays)
        try await waitForDashboard { !state.isLoadingData }
        let none = f.data(state).usage
        #expect(!none.loading && none.figures == .noFigures && none.error == .readFailed)
        #expect(none.total == nil && none.figuresPeriod == nil && none.series.isEmpty && none.rankings.tool.isEmpty)
    }

    @Test func twoCustomRangesStayApartAndARelinkDropsTheHeldFigures() async throws {
        let f = SkinFixture()
        defer { f.clean() }
        let state = f.makeState()
        state.customRangeFrom = SkinFixture.day(-9)
        state.customRangeTo = SkinFixture.day(-3)
        state.selectUsagePeriod(.custom)
        try await waitForDashboard { !state.isLoadingData && state.hasLoadedUsageData }
        let first = f.data(state).usage
        #expect(first.figures == .fresh && first.period.id == "custom" && first.total?.costUsd == 6.5)

        let gate = AsyncGate()
        f.usage = { range in
            await gate.wait()
            return SkinFixture.response(for: range)
        }
        state.customRangeFrom = SkinFixture.day(-20)
        state.customRangeTo = SkinFixture.day(-12)
        state.selectUsagePeriod(.custom)
        let second = f.data(state).usage
        #expect(second.figures == .stale && second.period.id == "custom" && second.figuresPeriod == first.period)
        #expect(second.period.start != first.period.start && second.period.end != first.period.end)

        // Relinked while that read runs: nothing of the previous account is left to show.
        f.config = VibeUsageConfig(apiKey: "vbu_other", apiUrl: "https://other.example")
        state.applyConfig(f.config)
        let relinked = f.data(state)
        #expect(relinked.usage.figures == .noFigures && relinked.usage.total == nil)
        #expect(relinked.usage.options.tools.isEmpty && relinked.usage.rankings.project.isEmpty)
        let json = try SkinFixture.text(relinked)
        for previous in ["alpha", "GPT-6", "studio", "codex"] { #expect(!json.contains(previous)) }
        await gate.open()
    }

    // MARK: Activity

    @Test func activityIsReadOnItsOwnAndUnknownBeforeTheFirstRecord() async throws {
        let f = SkinFixture()
        defer { f.clean() }
        f.usage = { _ in throw URLError(.notConnectedToInternet) }
        let state = f.makeState()
        await state.fetchUsageData()
        try await waitForDashboard { state.activity != nil }
        let data = f.data(state)
        #expect(data.usage.figures == .noFigures && data.usage.error == .readFailed)

        let activity = data.activity
        #expect(activity.available && !activity.loading)
        #expect(activity.activeSeconds == 1_500 && activity.workSeconds == 2_400 && activity.parallel == 1.6)
        // Recorded from 10:00 on: earlier slots unknown, covered idle ones zero.
        #expect(activity.since == SkinFixture.today(10))
        #expect(activity.series.first?.start == SkinFixture.today(0) && activity.series.last?.end == f.now)
        #expect(SkinFixture.point(activity, at: 9)?.activeSeconds == nil)
        #expect(SkinFixture.point(activity, at: 10)?.activeSeconds == 900)
        #expect(SkinFixture.point(activity, at: 10)?.workSeconds == 1_500)
        #expect(SkinFixture.point(activity, at: 11)?.activeSeconds == 0)
        #expect(SkinFixture.point(activity, at: 14)?.activeSeconds == 600)
        #expect(SkinFixture.point(activity, at: 15)?.activeSeconds == 0)

        // Records from before the period: covered from its start.
        f.activity = { _ in SkinFixture.recorded(first: SkinFixture.day(-2)) }
        await state.fetchUsageData()
        try await waitForDashboard { state.activity?.firstRecorded == SkinFixture.day(-2) }
        let covered = f.data(state).activity
        #expect(covered.since == SkinFixture.today(0))
        #expect(covered.series.allSatisfy { $0.activeSeconds != nil })
    }

    @Test func aFailedActivityRefreshKeepsOnlyTheHoursTheReportCovered() async throws {
        let f = SkinFixture()
        defer { f.clean() }
        f.now = SkinFixture.today(10, 30)
        f.activity = { _ in
            UsageActivity(activeSeconds: 60, workSeconds: 90, parallel: 1.5,
                          series: [.init(periodStart: SkinFixture.today(10).formatted(.iso8601),
                                         activeSeconds: 60, workSeconds: 90)],
                          firstBucketStart: SkinFixture.today(8).formatted(.iso8601))
        }
        let state = f.makeState()
        await state.fetchUsageData()
        try await waitForDashboard { state.activity != nil }

        f.now = SkinFixture.today(12, 5)
        // A failed usage read also keeps this open from prefetching other periods.
        f.usage = { _ in throw URLError(.timedOut) }
        f.activity = { _ in throw URLError(.timedOut) }
        await state.panelWillOpen().value
        #expect(f.reads.activity == 2)
        let report = f.data(state).activity
        #expect(report.activeSeconds == 60 && report.workSeconds == 90)
        let idle = try #require(SkinFixture.point(report, at: 9))
        #expect(idle.activeSeconds == 0 && idle.workSeconds == 0)
        let partial = try #require(SkinFixture.point(report, at: 10))
        #expect(partial.activeSeconds == 60 && partial.workSeconds == 90)
        let unread = report.series.filter { !($0.start < SkinFixture.today(11)) }
        #expect(unread.map(\.start) == [SkinFixture.today(11), SkinFixture.today(12)])
        #expect(unread.allSatisfy { $0.activeSeconds == nil && $0.workSeconds == nil })
    }

    // MARK: Rankings and filters

    @Test func rankingsKeepToolIdsApartMergeModelNamesAndAddProjects() async throws {
        let f = SkinFixture()
        defer { f.clean() }
        let state = f.makeState()
        await state.fetchUsageData()
        let rankings = f.data(state).usage.rankings

        // Two source ids share 「Codex」: still two rows.
        #expect(rankings.tool.map(\.id) == ["claude-code", "codex", "codex-cli"])
        #expect(rankings.tool.map(\.name) == ["Claude Code", "Codex", "Codex"])
        // Two model ids named 「GPT-6」: one row.
        #expect(rankings.model.map(\.id) == ["GPT-6", "Opus 5.5"])
        #expect(rankings.model.first?.costUsd == 3.5 && rankings.model.first?.tokens == 4_000)
        #expect(rankings.project.map(\.id) == ["alpha", "beta"] && rankings.project.first?.tokens == 3_000)
        #expect(rankings.terminal.map(\.id) == ["studio", "laptop"])
        let model = try #require(rankings.model.first)
        #expect(abs(model.costShare - 3.5 / 6.5) < 1e-9 && abs(model.tokenShare - 4_000.0 / 6_000) < 1e-9)
        for rows in [rankings.tool, rankings.model, rankings.terminal, rankings.project] {
            #expect(abs(rows.map(\.costShare).reduce(0, +) - 1) < 1e-9)
            #expect(abs(rows.map(\.tokenShare).reduce(0, +) - 1) < 1e-9)
        }

        // Nothing priced: every cost share is zero, Token shares unchanged.
        f.usage = { range in SkinFixture.response(for: range, priced: false) }
        await state.fetchUsageData()
        let unpriced = f.data(state).usage
        #expect(unpriced.total?.costUsd == 0)
        #expect(unpriced.rankings.tool.allSatisfy { $0.costShare == 0 && $0.costUsd == 0 })
        #expect(abs(unpriced.rankings.tool.map(\.tokenShare).reduce(0, +) - 1) < 1e-9)

        // Options list every value of the period, whatever is selected.
        state.filters = FilterState(sources: ["codex"], projects: ["beta"])
        let filtered = f.data(state).usage
        #expect(filtered.filters.tools == ["codex"] && filtered.filters.models.isEmpty)
        #expect(filtered.options.tools.map(\.id) == ["claude-code", "codex", "codex-cli"])
        #expect(filtered.options.models.map(\.id) == ["GPT-6", "Opus 5.5"])
        #expect(filtered.options.terminals.map(\.id) == ["laptop", "studio"])
        // Projects are not a filter here: the classic project selection is ignored.
        #expect(filtered.rankings.tool.map(\.id) == ["codex"] && filtered.rankings.project.map(\.id) == ["alpha"])
    }

    @Test func maskedModelNamesShareOneRowAndEmptyNamesKeepTheirFilterValue() async throws {
        let f = SkinFixture()
        defer { f.clean() }
        f.usage = { _ in
            UsageResponse(buckets: [
                SkinFixture.bucket(SkinFixture.today(9), source: "codex", model: "/Users/someone/models/a.gguf",
                                   project: "alpha", host: "studio", tokens: 1_000, cost: 1),
                SkinFixture.bucket(SkinFixture.today(10), source: "codex", model: "someone@example.com",
                                   project: "alpha", host: "studio", tokens: 3_000, cost: 2),
                SkinFixture.bucket(SkinFixture.today(11), source: "claude-code", model: "opus",
                                   project: "beta", host: "laptop", tokens: 2_000, cost: 3),
                SkinFixture.bucket(SkinFixture.today(12), source: "", model: "", project: "", host: "",
                                   tokens: 500, cost: 0.5),
            ], hasAnyData: true, names: SkinFixture.names)
        }
        let state = f.makeState()
        await state.fetchUsageData()
        let usage = f.data(state).usage

        // Two different names masked to `***`: one row with both amounts, as in the options.
        let masked = try #require(usage.rankings.model.first)
        #expect(usage.rankings.model.map(\.id) == ["***", "Opus 5.5", ""])
        #expect(masked.name == "***" && masked.costUsd == 3 && masked.tokens == 4_000)
        #expect(abs(masked.costShare - 3 / 6.5) < 1e-9 && abs(masked.tokenShare - 4_000.0 / 6_500) < 1e-9)
        #expect(Set(usage.options.models.map(\.id)) == ["***", "Opus 5.5", ""])

        // An empty name keeps its filter value as the id and reads 「未知」.
        for (rows, options) in [(usage.rankings.tool, usage.options.tools), (usage.rankings.model, usage.options.models),
                                (usage.rankings.terminal, usage.options.terminals)] {
            #expect(Set(rows.map(\.id)) == Set(options.map(\.id)))
            #expect(rows.first { $0.id.isEmpty }?.name == "未知" && options.first { $0.id.isEmpty }?.name == "未知")
        }
        #expect(usage.rankings.project.first { $0.id.isEmpty }?.name == "未知")
        #expect(!usage.rankings.tool.contains { $0.id == "未知" })
    }

    // MARK: Quota

    @Test func quotaListsEveryEnabledSubscriptionInSettingsOrder() async throws {
        let f = SkinFixture()
        defer { f.clean() }
        let order: [Provider] = [.cursor, .codex, .claudeCode, .kimiCode, .grok, .opencodeGo]
        let state = f.makeState(providers: order)
        state.rateLimits = SkinFixture.quotas(now: f.now)
        state.isCodexRateLimitRefreshing = true
        let quota = f.data(state).quota
        #expect(quota.map(\.provider) == order.map(\.rawValue))
        #expect(state.quotaPanelDisplay(now: f.now).overview.rows.count == 3)

        // Paused, refreshing and nearly out, all at once.
        let codex = try #require(quota.first { $0.provider == "codex" })
        #expect(codex.read.state == .paused && codex.read.reason == .egressRegionUnsupported)
        #expect(codex.read.refreshing && codex.read.source == .cache)
        #expect(codex.alert.tone == .red && codex.alert.comment == "已暂停读取")
        #expect(codex.meters.map(\.id) == ["5h"] && codex.meters.first?.utilization == 95 && codex.extraUsage == nil)

        // The tightest allowance can be a model allowance; model rows and
        // spend stay out of the generic windows.
        let claude = try #require(quota.first { $0.provider == "claude-code" })
        #expect(claude.tightestMeterId == "fable" && claude.alert.tone == .red)
        #expect(claude.meters.map(\.id) == ["5h", "7d"])
        #expect(claude.modelMeters.map(\.id) == ["fable", "opus", "sonnet"])
        #expect(claude.meters.first?.windowSeconds == 5 * 3_600 && claude.meters.first?.expectedUtilization == 60)
        let opus = try #require(claude.modelMeters.first { $0.id == "opus" })
        #expect(opus.utilization == 30 && opus.resetsAt == nil && opus.windowSeconds == nil)
        #expect(claude.modelMeters.first { $0.id == "sonnet" }?.utilization == nil)
        #expect(claude.extraUsage == .init(enabled: true, spend: 18.5, limit: 100, utilization: 18.5))
        #expect(claude.read.state == .normal && claude.read.reason == nil && claude.plan == "Max")

        // Cursor's on-demand spend: only a percentage, under extraUsage.
        let cursor = try #require(quota.first { $0.provider == "cursor" })
        #expect(cursor.meters.map(\.id) == ["plan"] && cursor.meters.first?.breakdown.count == 2)
        #expect(cursor.extraUsage == .init(enabled: true, spend: nil, limit: nil, utilization: 25))

        let grok = try #require(quota.first { $0.provider == "grok" })
        #expect(grok.meters.first?.utilization == nil && grok.tightestMeterId == nil && grok.alert.comment == "已重置")
        let kimi = try #require(quota.first { $0.provider == "kimi-code" })
        #expect(kimi.meters.first?.resetsAt == nil && kimi.meters.first?.windowSeconds == nil)
        let openCode = try #require(quota.first { $0.provider == "opencode-go" })
        #expect(openCode.read.state == .normal && openCode.read.reason == .notRead)
        #expect(openCode.read.source == nil && openCode.read.fetchedAt == nil && openCode.meters.isEmpty)
    }

    // MARK: Privacy

    @Test func providerPrefixedModelIdsAreNotTreatedAsPaths() {
        #expect(SkinData.scrubbed("anthropic/claude-sonnet-4") == "anthropic/claude-sonnet-4")
        #expect(SkinData.scrubbed("openai/gpt-5.1-codex") == "openai/gpt-5.1-codex")
        #expect(SkinData.scrubbed("/Volumes/AI/llama.gguf") == "***")
        #expect(SkinData.scrubbed("models/llama-3.gguf") == "***")
    }

    @Test func sentinelsInAllowedSourcesNeverReachTheJSON() async throws {
        let f = SkinFixture()
        defer { f.clean() }
        let models = ["/Users/sentinel-model/llama.gguf", "/Volumes/AI/llama.gguf", "~sentinel-model",
                      "relative/sentinel-model.gguf", #"relative\sentinel-model.gguf"#, "sentinel-mail@example.com"]
        f.usage = { _ in
            UsageResponse(buckets: models.map {
                SkinFixture.bucket(SkinFixture.today(9), source: "codex", model: $0,
                                   project: "secret-project", host: "Sentinel-Mac-Studio")
            }, hasAnyData: true, names: nil)
        }
        let state = f.makeState(providers: [.codex])
        await state.fetchUsageData()
        state.filters = FilterState(models: Set(models))
        state.syncStatus = .error("SENTINEL-SYNC-ERROR /Users/sentinel-sync/log")
        state.lastSyncMessage = "SENTINEL-SYNC-ERROR"
        var codex = ProviderRateLimit(provider: .codex, fiveHour: .init(utilization: 40), status: .ok, fetchedAt: f.now)
        codex.liveFailure = .egressRegionUnsupported("XSENTINELX")
        state.rateLimits = [codex]
        #if DEBUG
        // A device code only exists in a linking attempt; the preview hook is Debug-only.
        state.deviceLink.showForPreview(.awaitingApproval(userCode: "SENTINEL-DEVICE-CODE"))
        #endif

        let data = f.data(state)
        let json = try SkinFixture.text(data)
        for sentinel in ["sentinel-model", "sentinel-mail", "SENTINEL-SYNC", "sentinel-sync", "XSENTINELX", "中国大陆",
                         "SENTINEL-DEVICE", SkinFixture.apiKey, "sentinel-server", "/Users/"] {
            #expect(!json.contains(sentinel), "\(sentinel)")
        }
        #expect(data.sync.state == .failed && data.quota.first?.read.reason == .egressRegionUnsupported)
        // A sync held back by the system proxy stays `failed`; the read names its pause.
        state.syncStatus = .paused("系统代理没响应，已暂停同步")
        state.rateLimits[0].liveFailure = .proxyUnresolved
        let paused = f.data(state)
        #expect(paused.sync.state == .failed)
        #expect(paused.quota.first?.read.state == .paused && paused.quota.first?.read.reason == .proxyUnresolved)
        #expect(data.usage.filters.models == ["***"] && data.usage.figures == .fresh)
        #expect(data.usage.options.models.map(\.name) == ["***"] && data.usage.options.models.map(\.id) == ["***"])
        #expect(data.usage.rankings.model.map(\.name) == ["***"] && data.usage.rankings.model.map(\.id) == ["***"])
        #expect(data.usage.rankings.model.first?.tokens == models.count * 1_000)
        // Project and computer names are given as they are.
        #expect(json.contains("secret-project") && json.contains("Sentinel-Mac-Studio"))
    }

    // MARK: Golden

    @Test func goldenFieldsKeepTheirTypesUnitsAndExplicitNulls() async throws {
        var coverage: [String: (values: Int, nulls: Int)] = [:]
        for json in try await SkinFixture.goldenStates() {
            let root = try JSONSerialization.jsonObject(with: json)
            // The page is told what the library checks manifests against.
            #expect((root as? [String: Any])?["interfaceVersion"] as? Int == SkinInterface.current.version)
            #expect((root as? [String: Any])?["capabilities"] as? [String] == SkinInterface.current.capabilities.sorted())
            #expect(SkinInterface.current.version == 1 && SkinInterface.current.capabilities.isSuperset(
                of: ["meta", "app", "account", "sync", "usage", "activity", "quota"]))
            for (path, shape) in SkinGolden.fields {
                let found = SkinGolden.find(path, in: root)
                #expect(found.missing == 0, "\(path) is missing")
                for value in found.values {
                    #expect(SkinGolden.matches(value, shape), "\(path): \(value)")
                    coverage[path, default: (0, 0)].values += 1
                    if value is NSNull { coverage[path, default: (0, 0)].nulls += 1 }
                }
            }
        }
        for (path, shape) in SkinGolden.fields {
            let seen = coverage[path] ?? (0, 0)
            #expect(seen.values > 0, "\(path) never appeared")
            if case .nullable = shape {
                #expect(seen.nulls > 0 && seen.nulls < seen.values, "\(path) needs both null and a value")
            }
        }
    }

    // MARK: Base styles and reads

    @Test func bothBaseStylesGiveTheSameSnapshot() async throws {
        var outputs: [Data] = []
        var snapshots: [SkinData] = []
        for style in [InterfaceStyle.classic, .modern] {
            let f = SkinFixture()
            defer { f.clean() }
            // The activity answer tells whether a project reached its request.
            f.activity = { filters in SkinFixture.recorded(seconds: filters.projects.isEmpty ? 1_500 : 99) }
            let state = f.makeState(style: style, providers: [.codex, .claudeCode])
            #expect(state.interfaceStyle.current == style && state.usesModernUsageRules)
            state.timeRange = .custom
            state.customRangeFrom = SkinFixture.day(-4)
            state.customRangeTo = SkinFixture.day(-4)
            state.filters = FilterState(sources: ["codex", "codex-cli"], models: ["GPT-6"], projects: ["alpha"])
            state.rateLimits = SkinFixture.quotas(now: f.now)
            await state.fetchUsageData()
            try await waitForDashboard { state.activity != nil }
            let data = f.data(state)
            #expect(data.activity.activeSeconds == 1_500 && data.usage.period.granularity == .hour)
            snapshots.append(data)
            outputs.append(try SkinInterface.current.json(data))
        }
        #expect(snapshots[0] == snapshots[1])
        #expect(outputs[0] == outputs[1])
    }

    @Test func buildingSnapshotsStartsNoRead() async throws {
        let f = SkinFixture()
        defer { f.clean() }
        let state = f.makeState(providers: [.codex, .claudeCode, .cursor, .opencodeGo])
        state.rateLimits = SkinFixture.quotas(now: f.now)
        f.countQuotaReads(state)
        await state.fetchUsageData()
        try await waitForDashboard { state.activity != nil && !state.isLoadingActivity }
        let before = f.reads
        #expect(before.usage == 1 && before.activity == 1 && before.quota == 0 && before.sync == 0)

        for appearance in [SkinData.Appearance.dark, .light] {
            _ = try SkinInterface.current.json(state.skinData(appearance: appearance, updateVersion: "9.9.9"))
            _ = try SkinInterface.current.json(state.skinData(appearance: appearance, updateVersion: nil))
        }
        await Task.yield()
        #expect(f.reads == before)
    }
}

// MARK: - Fixture

@MainActor
final class SkinFixture {
    typealias Provider = ProviderRateLimit.Provider

    static let apiKey = "vbu_SENTINELKEY0123456789abcdef"
    static let names = UsageNames(
        sources: ["codex": "Codex", "codex-cli": "Codex", "claude-code": "Claude Code"],
        models: ["gpt-a": "GPT-6", "gpt-a-high": "GPT-6", "opus": "Opus 5.5"],
        modelFamilies: [:], families: []
    )

    struct Reads: Equatable {
        var usage = 0, activity = 0, config = 0, quota = 0, sync = 0
    }

    let domain = TestPreferences.makeDomain("SkinData")
    var now = SkinFixture.today(15, 42)
    var config: VibeUsageConfig? = VibeUsageConfig(apiKey: SkinFixture.apiKey, apiUrl: "https://sentinel-server.example")
    var usage: (UsageQueryRange) async throws -> UsageResponse = { SkinFixture.response(for: $0) }
    var activity: (FilterState) async throws -> UsageActivity = { _ in SkinFixture.recorded() }
    var reads = Reads()

    func makeState(style: InterfaceStyle = .modern, providers: [Provider] = [],
                   lastSync: Date? = nil) -> AppState {
        let defaults = UserDefaults(suiteName: domain)!
        defaults.set(true, forKey: QuotaSelectionPreferences.initializedKey)
        defaults.set(providers.map(\.rawValue), forKey: QuotaSelectionPreferences.selectedIDsKey)
        defaults.set(providers.map(\.rawValue), forKey: QuotaSelectionPreferences.orderKey)
        if let lastSync { defaults.set(lastSync, forKey: AppState.lastSuccessfulSyncKey) }
        let preference = InterfaceStylePreference(domain: domain, rollout: .externalTest)
        preference.select(style)
        let state = AppState(
            initialConfig: config,
            loadConfig: {
                self.reads.config += 1
                return self.config
            },
            usageFetcher: { _, _, range in
                self.reads.usage += 1
                return try await self.usage(range)
            },
            activityFetcher: { _, _, _, filters, _ in
                self.reads.activity += 1
                return try await self.activity(filters)
            },
            quotaDefaults: defaults,
            zCodeAPIKeyStore: NoZCodeKeys(),
            quotaProductDiscoverer: {
                QuotaProductRegistry.catalog.map { QuotaProduct(provider: $0.0, availability: $0.1, isDetected: true) }
            },
            interfaceStyle: preference
        )
        state.usageNow = { self.now }
        state.runSync = {
            self.reads.sync += 1
            return (.failure(.timeout), nil)
        }
        state.initializeQuotaProducts()
        state.selectSkin("fixture")
        state.timeRange = .today
        return state
    }

    /// Every quota reader counts; none may run while snapshots are built.
    func countQuotaReads(_ state: AppState) {
        state.makeRateLimitCoordinator = { appState in
            RateLimitCoordinator(
                appState: appState,
                fetchCodexLive: { self.reads.quota += 1; throw URLError(.cancelled) },
                loadCodexCache: { self.reads.quota += 1; return nil },
                readCodexFallback: { self.reads.quota += 1; return ProviderRateLimit(provider: .codex, status: .noData) },
                claudeNonessentialTrafficDisabled: { self.reads.quota += 1; return false },
                loadClaudeDesktopRecord: { self.reads.quota += 1; return nil },
                fetchClaudeLive: { self.reads.quota += 1; throw URLError(.cancelled) },
                loadClaudeCache: { self.reads.quota += 1; return nil },
                fetchOpenCodeGoLive: { self.reads.quota += 1; throw URLError(.cancelled) },
                fetchCLIQuotas: { _, _, _ in self.reads.quota += 1; return [] }
            )
        }
        state.startRateLimitCoordinator()
    }

    func data(_ state: AppState, update: String? = nil) -> SkinData {
        state.skinData(appearance: .dark, updateVersion: update)
    }

    func clean() { TestPreferences.remove(domain) }

    // MARK: Values

    static func today(_ hour: Int, _ minute: Int = 0) -> Date {
        Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: Date())!
    }

    static func day(_ offset: Int) -> Date {
        Calendar.current.date(byAdding: .day, value: offset, to: today(0))!
    }

    static func text(_ data: SkinData) throws -> String {
        String(decoding: try SkinInterface.current.json(data), as: UTF8.self)
    }

    static func point(_ activity: SkinData.Activity, at hour: Int) -> SkinData.ActivityPoint? {
        let instant = today(hour, 30)
        return activity.series.first { !(instant < $0.start) && instant < $0.end }
    }

    static func bucket(_ start: Date, source: String, model: String, project: String, host: String,
                       tokens: Int = 1_000, cost: Double? = 1) -> UsageBucket {
        UsageBucket(source: source, model: model, project: project, hostname: host,
                    bucketStart: start.formatted(.iso8601), inputTokens: tokens / 5, outputTokens: tokens / 10,
                    cacheCreation5mTokens: nil, cacheCreation1hTokens: nil,
                    cachedInputTokens: tokens - tokens / 5 - tokens / 10, reasoningOutputTokens: 0,
                    totalTokens: tokens, estimatedCost: cost)
    }

    /// Three buckets on the range's first day (today for the quick periods):
    /// $6.50 and 6,000 Token in all.
    static func response(for range: UsageQueryRange, priced: Bool = true) -> UsageResponse {
        var day = today(0)
        if case .custom(let days, _) = range { day = days.start }
        func at(_ hour: Int) -> Date { day.addingTimeInterval(Double(hour) * 3_600) }
        return UsageResponse(buckets: [
            bucket(at(9), source: "codex", model: "gpt-a", project: "alpha", host: "studio",
                   tokens: 1_000, cost: priced ? 2 : nil),
            bucket(at(10), source: "codex-cli", model: "gpt-a-high", project: "beta", host: "laptop",
                   tokens: 3_000, cost: priced ? 1.5 : nil),
            bucket(at(14), source: "claude-code", model: "opus", project: "alpha", host: "studio",
                   tokens: 2_000, cost: priced ? 3 : nil),
        ], hasAnyData: true, names: names)
    }

    /// Active from 10:00 today (or `first`), idle in between.
    static func recorded(first: Date = today(10), seconds: Int = 1_500) -> UsageActivity {
        UsageActivity(
            activeSeconds: seconds, workSeconds: 2_400, parallel: 1.6,
            series: [
                .init(periodStart: today(10).formatted(.iso8601), activeSeconds: 900, workSeconds: 1_500),
                .init(periodStart: today(14).formatted(.iso8601), activeSeconds: 600, workSeconds: 900),
            ],
            firstBucketStart: first.formatted(.iso8601)
        )
    }

    /// `remaining` percent left; `due` percent of the window still to go.
    static func window(_ remaining: Double, hours: Double, due: Double, now: Date) -> RateLimitWindow {
        RateLimitWindow(utilization: 100 - remaining, resetsAt: now.addingTimeInterval(hours * 3_600 * due / 100),
                        windowDuration: hours * 3_600)
    }

    static func quotas(now: Date, claudeExtraEnabled: Bool = true) -> [ProviderRateLimit] {
        var codex = ProviderRateLimit(provider: .codex, fiveHour: .init(utilization: 95), status: .ok, fetchedAt: now)
        codex.source = .cache
        codex.liveFailure = .egressRegionUnsupported("CN")

        var claude = ProviderRateLimit(provider: .claudeCode,
                                       fiveHour: window(64, hours: 5, due: 40, now: now),
                                       sevenDay: window(70, hours: 168, due: 60, now: now),
                                       sevenDayOpus: .init(utilization: 30),
                                       sevenDaySonnet: .init(utilization: 50, resetsAt: now.addingTimeInterval(-60),
                                                             windowDuration: 168 * 3_600),
                                       extraUsage: ExtraUsage(isEnabled: claudeExtraEnabled, spend: 18.5, limit: 100),
                                       planLabel: "Max", status: .ok, fetchedAt: now, dataAsOf: now)
        claude.modelScopedMeters = [RateLimitMeter(id: "fable", label: "Fable",
                                                   window: window(4, hours: 168, due: 60, now: now),
                                                   breakdown: [.init(label: "Fable", utilization: 96)])]
        claude.source = .live

        var cursor = ProviderRateLimit(provider: .cursor, meters: [
            RateLimitMeter(id: "plan", label: "Month", window: window(59, hours: 720, due: 42, now: now),
                           breakdown: [.init(label: "Cursor 模型", utilization: 30), .init(label: "第三方模型", utilization: 11)]),
            RateLimitMeter(id: "on-demand", label: "额外", window: .init(utilization: 25)),
        ], planLabel: "Pro", status: .ok, fetchedAt: now)
        cursor.source = .live

        let kimi = ProviderRateLimit(provider: .kimiCode, meters: [
            RateLimitMeter(id: "month", label: "Month", window: .init(utilization: 20)),
        ], status: .ok, fetchedAt: now)
        let grok = ProviderRateLimit(provider: .grok, sevenDay: .init(utilization: 40, resetsAt: now.addingTimeInterval(-3_600),
                                                                      windowDuration: 168 * 3_600),
                                     status: .ok, fetchedAt: now)
        return [codex, claude, cursor, kimi, grok]
    }

    /// The three snapshots the golden test walks: everything filled, nothing
    /// linked, and a failed period with filters.
    static func goldenStates() async throws -> [Data] {
        var outputs: [Data] = []

        let rich = SkinFixture()
        defer { rich.clean() }
        let richState = rich.makeState(providers: [.cursor, .codex, .claudeCode, .kimiCode, .grok, .opencodeGo],
                                       lastSync: rich.now.addingTimeInterval(-600))
        await richState.fetchUsageData()
        try await waitForDashboard { richState.activity != nil }
        richState.rateLimits = quotas(now: rich.now)
        richState.isCodexRateLimitRefreshing = true
        richState.syncStatus = .error("x")
        outputs.append(try SkinInterface.current.json(rich.data(richState, update: "0.9.4")))

        let unlinked = SkinFixture()
        defer { unlinked.clean() }
        unlinked.config = nil
        outputs.append(try SkinInterface.current.json(unlinked.data(unlinked.makeState())))

        let failed = SkinFixture()
        defer { failed.clean() }
        let failedState = failed.makeState(providers: [.claudeCode])
        failedState.filters = FilterState(sources: ["codex"], models: ["GPT-6"], hostnames: ["studio"])
        await failedState.fetchUsageData()
        failedState.rateLimits = quotas(now: failed.now, claudeExtraEnabled: false)
        failed.usage = { _ in throw URLError(.timedOut) }
        failedState.selectUsagePeriod(.ninetyDays)
        try await waitForDashboard { !failedState.isLoadingData }
        outputs.append(try SkinInterface.current.json(failed.data(failedState)))
        return outputs
    }
}

private final class NoZCodeKeys: ZCodeAPIKeyStoring {
    func load(for region: ZCodeQuotaRegion) throws -> String? { nil }
    func store(_ value: String?, for region: ZCodeQuotaRegion) throws {}
}

// MARK: - Golden

/// The v1 fields by path (`[]` walks every element). Keys may be added later;
/// these must keep their type, unit and explicit null.
enum SkinGolden {
    indirect enum Shape: Sendable {
        case string, bool, instant, object
        /// Whole number from zero (Token, seconds).
        case count
        /// US dollars or another amount, from zero.
        case amount
        case positive
        /// Used percent, 0–100.
        case percent
        /// Fraction of a total, 0–1.
        case share
        case oneOf(Set<String>)
        case nullable(Shape)
    }

    static let periods: Set = ["today", "24h", "7d", "30d", "90d", "custom"]
    static let granularities: Set = ["hour", "day", "week"]
    static let readStates: Set = ["normal", "loading", "needsLogin", "loginExpired", "readFailed", "paused",
                                  "organizationPolicy", "nonSubscriptionLogin"]
    static let reasons: Set = [
        "egressRegionUnsupported", "egressUnconfirmed", "proxyNotDetected", "proxyUnsupported", "proxyUnresolved",
        "vendorTrafficDisabled",
        "signInRequired", "signInExpired", "credentialsUnreadable", "programNotFound", "programOutdated",
        "runtimeMissing", "timedOut", "unreachable", "readFailed", "limitReached", "noWindow", "notEntitled",
        "notSubscriptionLogin", "periodEnded", "noLocalRecord", "notRead", "notInstalled", "noData",
    ]

    static let fields: [(String, Shape)] = {
        var fields: [(String, Shape)] = [
            ("interfaceVersion", .count),
            ("capabilities[]", .string),
            ("data.meta.generatedAt", .instant),
            ("data.meta.timezone", .string),
            ("data.meta.appearance", .oneOf(["dark", "light"])),
            ("data.meta.quotaDisplayMode", .oneOf(["used", "remaining"])),
            ("data.meta.cnyPerUsd", .positive),
            ("data.meta.appVersion", .string),
            ("data.app.updateAvailable", .bool),
            ("data.app.updateVersion", .nullable(.string)),
            ("data.account.linked", .bool),
            ("data.sync.state", .oneOf(["idle", "syncing", "failed"])),
            ("data.sync.lastSuccessAt", .nullable(.instant)),
            ("data.usage.loading", .bool),
            ("data.usage.figures", .oneOf(["fresh", "stale", "none"])),
            ("data.usage.figuresPeriod", .nullable(.object)),
            ("data.usage.error", .nullable(.oneOf(["readFailed"]))),
            ("data.usage.total", .nullable(.object)),
            ("data.activity.loading", .bool),
            ("data.activity.available", .bool),
            ("data.activity.activeSeconds", .nullable(.count)),
            ("data.activity.workSeconds", .nullable(.count)),
            ("data.activity.parallel", .nullable(.positive)),
            ("data.activity.since", .nullable(.instant)),
            ("data.activity.series[].start", .instant),
            ("data.activity.series[].end", .instant),
            ("data.activity.series[].activeSeconds", .nullable(.count)),
            ("data.activity.series[].workSeconds", .nullable(.count)),
            ("data.quota[].provider", .string),
            ("data.quota[].name", .string),
            ("data.quota[].plan", .nullable(.string)),
            ("data.quota[].read.state", .oneOf(readStates)),
            ("data.quota[].read.reason", .nullable(.oneOf(reasons))),
            ("data.quota[].read.refreshing", .bool),
            ("data.quota[].read.source", .nullable(.oneOf(["live", "cache", "desktopRecord", "localLog"]))),
            ("data.quota[].read.fetchedAt", .nullable(.instant)),
            ("data.quota[].read.dataAsOf", .nullable(.instant)),
            ("data.quota[].alert.tone", .oneOf(["neutral", "amber", "red"])),
            ("data.quota[].alert.comment", .nullable(.string)),
            ("data.quota[].tightestMeterId", .nullable(.string)),
            ("data.quota[].extraUsage", .nullable(.object)),
            ("data.quota[].extraUsage.enabled", .bool),
            ("data.quota[].extraUsage.spend", .nullable(.amount)),
            ("data.quota[].extraUsage.limit", .nullable(.amount)),
            ("data.quota[].extraUsage.utilization", .nullable(.percent)),
        ]
        for period in ["data.usage.period", "data.usage.figuresPeriod"] {
            fields += [("\(period).id", .oneOf(periods)), ("\(period).start", .instant),
                       ("\(period).end", .instant), ("\(period).granularity", .oneOf(granularities))]
        }
        for list in ["tools", "models", "terminals"] {
            fields += [("data.usage.filters.\(list)[]", .string),
                       ("data.usage.options.\(list)[].id", .string), ("data.usage.options.\(list)[].name", .string)]
        }
        let amounts: [(String, Shape)] = [("costUsd", .amount), ("tokens", .count), ("input", .count),
                                          ("output", .count), ("cached", .count)]
        for (key, shape) in amounts {
            fields += [("data.usage.total.\(key)", shape), ("data.usage.series[].\(key)", shape)]
        }
        fields += [("data.usage.series[].start", .instant), ("data.usage.series[].end", .instant)]
        for dimension in ["tool", "model", "terminal", "project"] {
            let row = "data.usage.rankings.\(dimension)[]"
            fields += [("\(row).id", .string), ("\(row).name", .string), ("\(row).costUsd", .amount),
                       ("\(row).tokens", .count), ("\(row).costShare", .share), ("\(row).tokenShare", .share)]
        }
        for list in ["meters", "modelMeters"] {
            let meter = "data.quota[].\(list)[]"
            fields += [("\(meter).id", .string), ("\(meter).label", .string),
                       ("\(meter).utilization", .nullable(.percent)), ("\(meter).resetsAt", .nullable(.instant)),
                       ("\(meter).windowSeconds", .nullable(.positive)),
                       ("\(meter).expectedUtilization", .nullable(.percent)),
                       ("\(meter).breakdown[].label", .string), ("\(meter).breakdown[].utilization", .percent)]
        }
        return fields
    }()

    struct Found {
        var values: [Any] = []
        var missing = 0
    }

    /// The values at `path`; a parent object without the key counts as
    /// missing (a null parent has no children to check).
    static func find(_ path: String, in root: Any) -> Found {
        var found = Found()
        var nodes: [Any] = [root]
        for part in path.split(separator: ".").map(String.init) {
            let isList = part.hasSuffix("[]")
            let key = isList ? String(part.dropLast(2)) : part
            var next: [Any] = []
            for node in nodes {
                guard let object = node as? [String: Any] else { continue }
                guard let value = object[key] else {
                    found.missing += 1
                    continue
                }
                if !isList {
                    next.append(value)
                } else if let list = value as? [Any] {
                    next += list
                } else {
                    found.missing += 1
                }
            }
            nodes = next
        }
        found.values = nodes
        return found
    }

    static func matches(_ value: Any, _ shape: Shape) -> Bool {
        if case .nullable(let inner) = shape { return value is NSNull || matches(value, inner) }
        let number = (value as? NSNumber).flatMap { isBool($0) ? nil : $0.doubleValue }
        switch shape {
        case .string: return value is String
        case .bool: return (value as? NSNumber).map(isBool) ?? false
        case .instant: return (value as? String).flatMap(Formatters.dateFromISO8601) != nil
        case .object: return value is [String: Any]
        case .count: return number.map { $0 >= 0 && $0 == $0.rounded() } ?? false
        case .amount: return number.map { $0 >= 0 } ?? false
        case .positive: return number.map { $0 > 0 } ?? false
        case .percent: return number.map { (0...100).contains($0) } ?? false
        case .share: return number.map { (0...1).contains($0) } ?? false
        case .oneOf(let allowed): return (value as? String).map(allowed.contains) ?? false
        case .nullable: return false
        }
    }

    private static func isBool(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }
}
