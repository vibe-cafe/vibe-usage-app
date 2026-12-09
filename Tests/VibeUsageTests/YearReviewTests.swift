import AppKit
import Foundation
import Testing
@testable import VibeUsage

/// The year-end review entry (2026-12-09): a switch on the `/api/usage`
/// answer the app already reads; the app opens `<server>/usage/<year>` itself.
@MainActor
@Suite struct YearReviewTests {
    // MARK: Decoding

    private static let bucket = """
    {"source":"claude-code","model":"m","project":"p","hostname":"h","bucketStart":"2026-12-09T00:00:00.000Z",
     "inputTokens":1,"outputTokens":2,"cachedInputTokens":3,"reasoningOutputTokens":0,"totalTokens":6,"estimatedCost":0.5}
    """
    private static let names = """
    {"sources":{"claude-code":"Claude Code"},"models":{},"modelFamilies":{},"families":[]}
    """

    private func decode(yearReview: String?) throws -> UsageResponse {
        let field = yearReview.map { ",\"yearReview\":\($0)" } ?? ""
        let json = "{\"buckets\":[\(Self.bucket)],\"hasAnyData\":true,\"names\":\(Self.names)\(field)}"
        return try JSONDecoder().decode(UsageResponse.self, from: Data(json.utf8))
    }

    @Test func aPresentSwitchDecodes() throws {
        let response = try decode(yearReview: #"{"year":2026,"show":true}"#)
        #expect(response.yearReview == YearReview(year: 2026, show: true))
        #expect(response.buckets.count == 1 && response.names?.sources["claude-code"] == "Claude Code")
        #expect(try decode(yearReview: #"{"year":2026,"show":false}"#).yearReview == YearReview(year: 2026, show: false))
        // A field the server adds later does not break it.
        #expect(try decode(yearReview: #"{"year":2026,"show":true,"extra":1}"#).yearReview?.show == true)
    }

    @Test func anOlderServerWithoutTheFieldDecodesAsBefore() throws {
        let response = try decode(yearReview: nil)
        #expect(response.yearReview == nil)
        #expect(response.buckets.count == 1 && response.hasAnyData && response.names != nil)
    }

    @Test(arguments: [
        "null", #""yes""#, "true", "[]", "2026",
        #"{"year":"2026","show":true}"#, #"{"year":2026,"show":"true"}"#, #"{"year":2026.5,"show":true}"#,
        #"{"show":true}"#, #"{"year":2026}"#, "{}",
    ])
    func aMalformedSwitchReadsAsMissingAndFailsNothingElse(_ value: String) throws {
        let response = try decode(yearReview: value)
        #expect(response.yearReview == nil)
        #expect(response.buckets.count == 1 && response.hasAnyData && response.names?.sources.count == 1)
    }

    // MARK: Entry and address

    @Test func theEntryShowsOnlyWhenTheServerSaysSoForALinkedAccount() {
        let server = UsageServer(nil)
        let on = YearReview(year: 2026, show: true)
        #expect(YearReviewEntry.make(on, isConfigured: true, server: server)?.title == "2026 年终总结")
        #expect(YearReviewEntry.make(YearReview(year: 2026, show: false), isConfigured: true, server: server) == nil)
        #expect(YearReviewEntry.make(nil, isConfigured: true, server: server) == nil)
        #expect(YearReviewEntry.make(on, isConfigured: false, server: server) == nil)
        for year in [0, -2026, 1999, 2101, 20_260] {
            #expect(YearReviewEntry.make(YearReview(year: year, show: true), isConfigured: true, server: server) == nil)
        }
    }

    @Test(arguments: [
        ("https://vibefriends.com", "https://vibefriends.com/usage/2026"),
        ("https://vibecafe.ai/", "https://vibefriends.com/usage/2026"),
        ("http://localhost:3000", "http://localhost:3000/usage/2026"),
        ("https://usage.example.com/vibe", "https://usage.example.com/vibe/usage/2026"),
        ("https://usage.example.com/vibe/", "https://usage.example.com/vibe/usage/2026"),
        ("https://usage.example.com/team/vibe", "https://usage.example.com/team/vibe/usage/2026"),
    ] as [(String?, String)])
    func theAddressIsBuiltFromTheConfiguredServer(_ address: String?, _ expected: String) throws {
        let entry = try #require(YearReviewEntry.make(YearReview(year: 2026, show: true), isConfigured: true,
                                                      server: UsageServer(address)))
        #expect(entry.url.absoluteString == expected)
    }

    // MARK: AppState

    /// The shared config file the CLI may rewrite, and the server's answers.
    @MainActor private final class Fixture {
        var file: VibeUsageConfig? = VibeUsageConfig(apiKey: "fixture", apiUrl: "https://usage.example.com/vibe")
        /// The switch each usage answer carries.
        var next: YearReview? = YearReview(year: 2026, show: true)
        /// Server address and key of each usage read, in order.
        var usageReads: [String] = []
        var activityReads = 0
        var opened: [URL] = []
        let suite = TestPreferences.makeDomain("YearReview")
        private(set) var state: AppState!

        init(modern: Bool) {
            state = AppState(
                initialConfig: file,
                loadConfig: { [unowned self] in self.file },
                usageFetcher: { [unowned self] server, key, _ in
                    self.usageReads.append("\(server.baseURL) \(key)")
                    return UsageResponse(buckets: [], hasAnyData: true, names: nil, yearReview: self.next)
                },
                activityFetcher: { [unowned self] _, _, _, _, _ in
                    self.activityReads += 1
                    return UsageActivity(activeSeconds: 0, workSeconds: 0, parallel: nil, series: [], firstBucketStart: nil)
                },
                quotaDefaults: UserDefaults(suiteName: suite)!,
                interfaceStyle: InterfaceStylePreference(domain: suite, rollout: modern ? .externalTest : .unreleased,
                                                         appliesAppearancePreference: false)
            )
            state.openURL = { [unowned self] in self.opened.append($0) }
        }

        func tearDown() { TestPreferences.remove(suite) }
    }

    /// Both usage paths (classic and the new panel's) take the switch from
    /// each fresh answer, so the server turning it off withdraws the entry.
    @Test(arguments: [false, true])
    func theEntryFollowsEachUsageAnswer(modern: Bool) async throws {
        let f = Fixture(modern: modern)
        defer { f.tearDown() }
        let state = f.state!
        #expect(state.usesModernUsageRules == modern)
        #expect(state.yearReviewEntry == nil)

        await state.fetchUsageData()
        #expect(state.yearReviewEntry?.url.absoluteString == "https://usage.example.com/vibe/usage/2026")

        // Opening it is the browser's request, not one of ours. (The
        // classic path's activity read finishes on its own; let it settle.)
        try await Task.sleep(for: .milliseconds(100))
        let reads = (f.usageReads.count, f.activityReads)
        state.openYearReview()
        #expect(f.opened.map(\.absoluteString) == ["https://usage.example.com/vibe/usage/2026"])
        try await Task.sleep(for: .milliseconds(100))
        #expect(f.usageReads.count == reads.0 && f.activityReads == reads.1)

        f.next = YearReview(year: 2026, show: false)
        await state.fetchUsageData()
        #expect(state.yearReviewEntry == nil)
        state.openYearReview()
        #expect(f.opened.count == 1)

        f.next = nil
        await state.fetchUsageData()
        #expect(state.yearReview == nil && state.yearReviewEntry == nil)

        f.next = YearReview(year: 2026, show: true)
        await state.fetchUsageData()
        #expect(state.yearReviewEntry != nil)

        // Another key forgets it until the new account's own answer.
        f.file = VibeUsageConfig(apiKey: "other", apiUrl: "https://usage.example.com/vibe")
        state.applyConfig(f.file)
        #expect(state.yearReview == nil && state.yearReviewEntry == nil)
        await state.fetchUsageData()
        #expect(f.usageReads.last == "https://usage.example.com/vibe other")
        #expect(state.yearReviewEntry?.url.absoluteString == "https://usage.example.com/vibe/usage/2026")

        // Another server with the same key forgets it too.
        f.file = VibeUsageConfig(apiKey: "other", apiUrl: "https://other.example.com")
        state.applyConfig(f.file)
        #expect(state.yearReview == nil && state.yearReviewEntry == nil)
        await state.fetchUsageData()
        #expect(f.usageReads.last == "https://other.example.com other")
        #expect(state.yearReviewEntry?.url.absoluteString == "https://other.example.com/usage/2026")

        // Signing out hides it.
        f.file = nil
        state.applyConfig(nil)
        #expect(state.yearReviewEntry == nil)
    }

    /// The CLI moved the shared config to another server (or account) and the
    /// app has not read it yet: a click reads it first, the entry goes and
    /// nothing opens, rather than the previous server's page.
    @Test(arguments: [false, true])
    func aClickAfterTheCLIMovedTheConfigOpensNothing(sameKey: Bool) async throws {
        let f = Fixture(modern: true)
        defer { f.tearDown() }
        let state = f.state!
        await state.fetchUsageData()
        #expect(state.yearReviewEntry != nil)
        let reads = f.usageReads.count

        f.file = VibeUsageConfig(apiKey: sameKey ? "fixture" : "other", apiUrl: "https://other.example.com")
        state.openYearReview()
        #expect(f.opened.isEmpty)
        #expect(state.yearReview == nil && state.yearReviewEntry == nil)
        #expect(state.usageServer.baseURL == "https://other.example.com")
        try await Task.sleep(for: .milliseconds(50))
        #expect(f.usageReads.count == reads)
    }

    /// 7D cached with the entry on, then 24H answers with it off: going back
    /// to 7D shows its cached figures but keeps the entry off.
    @Test func aCachedPeriodDoesNotBringBackAWithdrawnEntry() async throws {
        let f = Fixture(modern: true)
        defer { f.tearDown() }
        let state = f.state!
        state.timeRange = .sevenDays
        await state.fetchUsageData()
        #expect(state.yearReviewEntry != nil)

        f.next = YearReview(year: 2026, show: false)
        state.selectUsagePeriod(.oneDay)
        try await waitForDashboard { state.loadedUsageRange == .days(1) && state.yearReview?.show == false }
        #expect(state.yearReviewEntry == nil)

        let reads = f.usageReads.count
        state.selectUsagePeriod(.sevenDays)
        #expect(state.loadedUsageRange == .days(7))
        #expect(state.yearReviewEntry == nil)
        try await Task.sleep(for: .milliseconds(50))
        // The cached period is fresh enough not to be read again, and the
        // entry stays off.
        #expect(f.usageReads.count == reads)
        #expect(state.yearReviewEntry == nil)
    }

    // MARK: Status item menu (the classic panel's way in; always there since 2026-12-09)

    private func titles(_ menu: NSMenu) -> [String] {
        menu.items.map { $0.isSeparatorItem ? "—" : $0.title }
    }

    /// Off: only 设置… and 退出 (and 恢复原生面板 with a skin). On: 「2026 年终总结」
    /// and a separator on top. The entry comes from the app state, so an
    /// unlinked account or a switched-off review gives the plain menu.
    @Test func theMenuGainsTheReviewOnlyWhileItIsOffered() throws {
        _ = NSApplication.shared
        let suite = TestPreferences.makeDomain("YearReviewMenu")
        defer { TestPreferences.remove(suite) }
        let config = VibeUsageConfig(apiKey: "fixture", apiUrl: "https://example.test")
        let state = AppState(initialConfig: config, loadConfig: { config },
                             quotaDefaults: UserDefaults(suiteName: suite)!,
                             interfaceStyle: InterfaceStylePreference(domain: suite, rollout: .unreleased,
                                                                      appliesAppearancePreference: false))
        var reviews = 0, restores = 0, settings = 0, quits = 0
        let owner = StatusItemMenu(restoreDefault: { restores += 1 }, openSettings: { settings += 1 },
                                   quit: { quits += 1 }, openYearReview: { reviews += 1 })

        for review in [nil, YearReview(year: 2026, show: false)] {
            state.yearReview = review
            #expect(titles(owner.make(yearReview: state.yearReviewEntry, skinSelected: false)) == ["设置…", "—", "退出"])
            #expect(titles(owner.make(yearReview: state.yearReviewEntry, skinSelected: true))
                == ["恢复原生面板", "设置…", "—", "退出"])
        }

        state.yearReview = YearReview(year: 2026, show: true)
        let plain = owner.make(yearReview: state.yearReviewEntry, skinSelected: false)
        #expect(titles(plain) == ["2026 年终总结", "—", "设置…", "—", "退出"])
        #expect(plain.items[0].keyEquivalent.isEmpty)
        plain.performActionForItem(at: 0)
        plain.performActionForItem(at: 2)
        plain.performActionForItem(at: 4)
        #expect(reviews == 1 && settings == 1 && quits == 1 && restores == 0)

        let skin = owner.make(yearReview: state.yearReviewEntry, skinSelected: true)
        #expect(titles(skin) == ["2026 年终总结", "—", "恢复原生面板", "设置…", "—", "退出"])
        skin.performActionForItem(at: 2)
        #expect(restores == 1 && reviews == 1)

        // Signed out: the review goes, the menu stays.
        state.applyConfig(nil)
        #expect(titles(owner.make(yearReview: state.yearReviewEntry, skinSelected: false)) == ["设置…", "—", "退出"])
        withExtendedLifetime(owner) {}
    }
}
