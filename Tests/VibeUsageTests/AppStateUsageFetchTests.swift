import Foundation
import Testing
@testable import VibeUsage

private actor UsageFetchStub {
    private struct PendingRequest {
        let continuation: CheckedContinuation<UsageResponse, any Error>
    }

    private var requests: [PendingRequest] = []

    func fetch(_ range: UsageQueryRange) async throws -> UsageResponse {
        try await withCheckedThrowingContinuation { continuation in
            requests.append(PendingRequest(continuation: continuation))
        }
    }

    func waitForRequestCount(_ count: Int) async {
        while requests.count < count {
            await Task.yield()
        }
    }

    var requestCount: Int {
        requests.count
    }

    func resolveRequest(at index: Int, with response: UsageResponse) {
        requests[index].continuation.resume(returning: response)
    }
}

struct AppStateUsageFetchTests {
    @Test @MainActor
    func slowActivityDoesNotDelayUsageRefreshOrRestoreAnUnlinkedAccount() async throws {
        var pending: CheckedContinuation<UsageActivity, Never>?
        var finished = false
        let state = AppState(
            initialConfig: VibeUsageConfig(apiKey: "fixture", apiUrl: "https://example.test"),
            loadConfig: { nil },
            usageFetcher: { _, _, _ in UsageResponse(buckets: [], hasAnyData: true, names: nil) },
            activityFetcher: { _, _, _, _, _ in await withCheckedContinuation { pending = $0 } }
        )
        let refresh = Task {
            await state.fetchUsageData()
            finished = true
        }
        try await waitForDashboard { pending != nil && state.hasLoadedUsageData }
        #expect(finished)
        state.applyConfig(nil)
        pending?.resume(returning: UsageActivity(activeSeconds: 60, workSeconds: 60, parallel: 1,
                                                 series: [], firstBucketStart: "2026-01-01T00:00:00Z"))
        await refresh.value
        await Task.yield()
        #expect(state.activity == nil)
    }

    @Test @MainActor
    func activityFailureLeavesCostAndTokensVisibleAndOnlySupportedFiltersRefetch() async throws {
        let sample = bucket(source: "fixture")
        let activity = UsageActivity(activeSeconds: 60, workSeconds: 120, parallel: 2,
                                     series: [], firstBucketStart: "2026-01-01T00:00:00Z")
        var requests: [FilterState] = []
        var usageReads = 0
        let state = AppState(
            initialConfig: VibeUsageConfig(apiKey: "test-key", apiUrl: "https://example.test"),
            loadConfig: { nil },
            usageFetcher: { _, _, _ in
                usageReads += 1
                return UsageResponse(buckets: [sample], hasAnyData: true, names: nil)
            },
            activityFetcher: { _, _, _, filters, _ in
                requests.append(filters)
                if [2, 4, 5].contains(requests.count) { throw URLError(.timedOut) }
                return activity
            }
        )
        await state.fetchUsageData()
        try await waitForDashboard { state.activity != nil }
        #expect(state.activity?.summary?.activeText == "1m")
        state.filters.models = ["test-model"]
        await Task.yield()
        #expect(requests.count == 1)
        state.filters.projects = ["test-project"]
        try await waitForDashboard { requests.count == 2 }
        #expect(state.activity == nil)
        #expect(state.matchesFilters(sample))
        #expect(state.buckets.first?.computedTotal == 10)
        #expect(state.buckets.first?.estimatedCost == 0.01)

        #expect(requests.last?.projects == ["test-project"])
        #expect(usageReads == 1)
        await state.fetchUsageData()
        try await waitForDashboard { state.activity != nil }
        #expect(requests.count == 3)
        // A failed refresh of the same query keeps the report, as cost and
        // Tokens keep their figures (#313).
        await state.fetchUsageData()
        try await waitForDashboard { !state.isLoadingActivity }
        #expect(requests.count == 4)
        #expect(state.activity?.summary?.activeText == "1m")
        // Another period keeps nothing of the previous one.
        state.timeRange = .sevenDays
        await state.fetchUsageData()
        try await waitForDashboard { !state.isLoadingActivity }
        #expect(requests.count == 5)
        #expect(state.activity == nil)
    }

    /// Filters picked on one account go with it (#214): the next account's
    /// figures are not narrowed by them, and its server never sees the
    /// previous account's computer, tool or project names.
    @Test(arguments: [InterfaceStyle.classic, .modern]) @MainActor
    func anAccountOrServerChangeResetsTheManualFilters(style: InterfaceStyle) async throws {
        var config = VibeUsageConfig(apiKey: "one", apiUrl: "https://one.example.test")
        var asked: [(account: String, filters: FilterState)] = []
        let state = AppState(
            initialConfig: config,
            loadConfig: { config },
            usageFetcher: { _, _, _ in UsageResponse(buckets: [], hasAnyData: true, names: nil) },
            activityFetcher: { server, key, _, filters, _ in
                asked.append(("\(key)@\(server.baseURL)", filters))
                return UsageActivity(activeSeconds: 60, workSeconds: 60, parallel: 1,
                                     series: [], firstBucketStart: "2026-01-01T00:00:00Z")
            },
            interfaceStyle: InterfaceStylePreference(previewing: style)
        )
        let picked = FilterState(sources: ["codex"], models: ["m"], projects: ["p"], hostnames: ["old-mac"])
        func pick() async throws {
            state.filters = picked
            try await waitForDashboard { asked.last?.filters.hostnames == ["old-mac"] && !state.isLoadingActivity }
        }

        await state.fetchUsageData()
        try await pick()

        // Another account, then another server, linked by the CLI: the next
        // read picks the change up from the shared config.
        let changes = [("two", "https://one.example.test"), ("two", "https://two.example.test")]
        for (key, server) in changes {
            config = VibeUsageConfig(apiKey: key, apiUrl: server)
            await state.fetchUsageData()
            try await waitForDashboard { !state.isLoadingActivity }
            #expect(state.filters.isEmpty)
            let sent = asked.filter { $0.account == "\(key)@\(server)" }.map(\.filters)
            #expect(sent == [FilterState()])
            try await pick()
        }

        // The change is first noticed by a click on a filter.
        config.apiKey = "three"
        state.filters.hostnames.insert("other-old-mac")
        try await waitForDashboard { asked.last?.account.hasPrefix("three@") == true && !state.isLoadingActivity }
        #expect(state.filters.isEmpty)
        #expect(asked.filter { $0.account.hasPrefix("three@") }.map(\.filters) == [FilterState()])

        // An unchanged config keeps the selection; 「重置配置」 clears it.
        try await pick()
        await state.fetchUsageData()
        #expect(state.filters == picked)
        state.applyConfig(nil)
        #expect(state.filters.isEmpty)
    }

    @Test @MainActor
    func refreshReadsDiskAndRetainsTheLastReadableConfig() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        var servers: [String] = []
        var keys: [String] = []
        let state = AppState(
            loadConfig: { ConfigManager.load(from: file) },
            usageFetcher: { server, key, _ in
                servers.append(server.baseURL)
                keys.append(key)
                return UsageResponse(buckets: [], hasAnyData: false, names: nil)
            },
            activityFetcher: { _, _, _, _, _ in throw URLError(.notConnectedToInternet) }
        )

        let old = Data(#"{"apiKey":"one","apiUrl":"https://WWW.VibeCafe.ai///","cliField":1}"#.utf8)
        try old.write(to: file)
        await state.fetchUsageData()
        #expect(try Data(contentsOf: file) == old)

        let production = "https://vibefriends.com"
        let migrated = VibeUsageConfig(apiKey: "one", apiUrl: production)
        try JSONEncoder().encode(migrated).write(to: file, options: .atomic)
        await state.fetchUsageData()

        let custom = "http://localhost:4321/Dev/"
        let replacement = VibeUsageConfig(apiKey: "two", apiUrl: custom)
        try JSONEncoder().encode(replacement).write(to: file, options: .atomic)
        await state.fetchUsageData()
        #expect(state.usageServer.siteURL?.absoluteString == custom)

        try Data("{".utf8).write(to: file)
        await state.fetchUsageData()
        try FileManager.default.removeItem(at: file)
        await state.fetchUsageData()
        #expect(servers == [production, production, custom, custom, custom])
        #expect(keys == ["one", "one", "two", "two", "two"])
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test @MainActor
    func passivePopoverRefreshDoesNotDuplicateInflightLaunchFetch() async {
        let stub = UsageFetchStub()
        let state = AppState(
            initialConfig: VibeUsageConfig(apiKey: "test-key", apiUrl: "https://example.test"),
            loadConfig: { nil },
            usageFetcher: { _, _, range in
                try await stub.fetch(range)
            },
            activityFetcher: { _, _, _, _, _ in throw URLError(.notConnectedToInternet) }
        )

        let launchRequest = Task { @MainActor in
            await state.fetchUsageData()
        }
        await stub.waitForRequestCount(1)

        await state.fetchUsageDataIfNeeded()
        #expect(await stub.requestCount == 1)

        await stub.resolveRequest(
            at: 0,
            with: UsageResponse(buckets: [], hasAnyData: false, names: nil)
        )
        await launchRequest.value
    }

    @Test @MainActor
    func olderResponseCannotOverwriteNewerRange() async {
        let stub = UsageFetchStub()
        let state = AppState(
            initialConfig: VibeUsageConfig(apiKey: "test-key", apiUrl: "https://example.test"),
            loadConfig: { nil },
            usageFetcher: { _, _, range in
                try await stub.fetch(range)
            },
            activityFetcher: { _, _, _, _, _ in throw URLError(.notConnectedToInternet) }
        )

        let olderRequest = Task { @MainActor in
            await state.fetchUsageData()
        }
        await stub.waitForRequestCount(1)

        state.timeRange = .sevenDays
        let newerRequest = Task { @MainActor in
            await state.fetchUsageData()
        }
        await stub.waitForRequestCount(2)

        let newestBucket = bucket(source: "newest")
        await stub.resolveRequest(
            at: 1,
            with: UsageResponse(buckets: [newestBucket], hasAnyData: true, names: nil)
        )
        await newerRequest.value

        #expect(state.buckets == [newestBucket])
        #expect(!state.isLoadingData)

        let staleBucket = bucket(source: "stale")
        await stub.resolveRequest(
            at: 0,
            with: UsageResponse(buckets: [staleBucket], hasAnyData: true, names: nil)
        )
        await olderRequest.value

        #expect(state.buckets == [newestBucket])
        #expect(!state.isLoadingData)
    }

    @Test @MainActor
    func staleCompletionDoesNotEndLatestLoadingState() async {
        let stub = UsageFetchStub()
        let state = AppState(
            initialConfig: VibeUsageConfig(apiKey: "test-key", apiUrl: "https://example.test"),
            loadConfig: { nil },
            usageFetcher: { _, _, range in
                try await stub.fetch(range)
            },
            activityFetcher: { _, _, _, _, _ in throw URLError(.notConnectedToInternet) }
        )

        let olderRequest = Task { @MainActor in
            await state.fetchUsageData()
        }
        await stub.waitForRequestCount(1)

        state.timeRange = .thirtyDays
        let newerRequest = Task { @MainActor in
            await state.fetchUsageData()
        }
        await stub.waitForRequestCount(2)

        await stub.resolveRequest(
            at: 0,
            with: UsageResponse(buckets: [bucket(source: "stale")], hasAnyData: true, names: nil)
        )
        await olderRequest.value

        #expect(state.buckets.isEmpty)
        #expect(state.isLoadingData)

        let newestBucket = bucket(source: "newest")
        await stub.resolveRequest(
            at: 1,
            with: UsageResponse(buckets: [newestBucket], hasAnyData: true, names: nil)
        )
        await newerRequest.value

        #expect(state.buckets == [newestBucket])
        #expect(!state.isLoadingData)
    }

    private func bucket(source: String) -> UsageBucket {
        UsageBucket(
            source: source,
            model: "test-model",
            project: "test-project",
            hostname: "test-host",
            bucketStart: "2026-07-22T00:00:00Z",
            inputTokens: 1,
            outputTokens: 2,
            cacheCreation5mTokens: 0,
            cacheCreation1hTokens: 0,
            cachedInputTokens: 3,
            reasoningOutputTokens: 4,
            totalTokens: 10,
            estimatedCost: 0.01
        )
    }
}
