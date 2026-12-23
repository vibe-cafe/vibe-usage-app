import AppKit
import Foundation
import Observation
import Testing
@testable import VibeUsage

/// Whether the panel's size changed after it was made.
@MainActor
final class SizeWatch {
    private(set) var changed = false

    init(_ panel: SkinPanel) {
        withObservationTracking { _ = panel.size } onChange: { [weak self] in
            Task { @MainActor in self?.changed = true }
        }
    }
}

/// #194: the action bridge's rules on the app's side, with a stand-in view,
/// a stand-in for the user's inputs, a clock the test moves and a browser
/// that only counts.
@MainActor
@Suite(.serialized)
struct SkinActionTests {
    // MARK: Parsing and receipts

    @Test func callsAreParsedAndCheckedAgainOnTheAppsSide() {
        func parse(_ name: Any?, _ args: Any? = nil) -> Result<SkinAction, SkinActionReceipt.Reason> {
            var body: [String: Any] = [:]
            if let name { body["name"] = name }
            if let args { body["args"] = args }
            return SkinAction.parse(body)
        }
        #expect(parse("resizeHeight", ["height": 480]) == .success(.resizeHeight(480)))
        #expect(parse("resizeHeight", ["height": 480.5]) == .success(.resizeHeight(480.5)))
        #expect(parse("useDefaultPanel") == .success(.useDefaultPanel))
        #expect(parse("useDefaultPanel", NSNull()) == .success(.useDefaultPanel))
        #expect(parse("useDefaultPanel", [String: Any]()) == .success(.useDefaultPanel))
        #expect(parse("openWeb", ["id": "dashboard"]) == .success(.openWeb(.dashboard)))
        #expect(parse("openWeb", ["id": "leaderboard"]) == .success(.openWeb(.leaderboard)))
        #expect(parse("setPeriod", ["id": "today"]) == .success(.setPeriod(.quick(.today))))
        #expect(parse("setPeriod", ["id": "24h"]) == .success(.setPeriod(.quick(.oneDay))))
        #expect(parse("setPeriod", ["id": "90d"]) == .success(.setPeriod(.quick(.ninetyDays))))
        #expect(parse("setFilters", ["tools": ["codex"], "models": [String](), "terminals": ["mac", "mac"]])
            == .success(.setFilters(SkinFilterChange(tools: ["codex"], models: [], terminals: ["mac"]))))
        #expect(parse("setFilters", [String: Any]()) == .success(.setFilters(SkinFilterChange())))
        for name in ["syncUsage", "checkForUpdates", "quit"] {
            #expect(parse(name) == parse(name, [String: Any]()))
        }
        #expect(parse("syncUsage", NSNull()) == .success(.syncUsage))
        #expect(parse("checkForUpdates") == .success(.checkForUpdates) && parse("quit") == .success(.quit))
        #expect(parse("refreshQuotas") == .success(.refreshQuotas(nil)))
        #expect(parse("refreshQuotas", [String: Any]()) == .success(.refreshQuotas(nil)))
        #expect(parse("refreshQuotas", ["provider": "kimi-code"]) == .success(.refreshQuotas(.kimiCode)))
        #expect(parse("openSettings") == .success(.openSettings(.standard)))
        for page in SettingsPage.allCases {
            #expect(parse("openSettings", ["page": page.rawValue]) == .success(.openSettings(.page(page))))
        }

        for name: Any? in [nil, 7, "", "OpenWeb", "sync", "Quit", "setperiod"] {
            #expect(parse(name) == .failure(.unknownAction))
        }
        #expect(SkinAction.parse("openWeb") == .failure(.unknownAction))
        let invalid: [(String, Any?)] = [
            ("resizeHeight", nil), ("resizeHeight", ["height": "480"]), ("resizeHeight", ["height": true]),
            ("resizeHeight", ["h": 480]), ("resizeHeight", 480), ("useDefaultPanel", ["now": true]),
            ("useDefaultPanel", "yes"), ("openWeb", nil), ("openWeb", ["id": "https://example.invalid"]),
            ("openWeb", ["id": "usage"]), ("openWeb", ["url": "dashboard"]), ("openWeb", "dashboard"),
            ("setPeriod", nil), ("setPeriod", ["id": "1D"]), ("setPeriod", ["id": "7D"]), ("setPeriod", ["id": "week"]),
            ("setPeriod", "7d"), ("setPeriod", ["id": "custom"]),
            ("setFilters", nil), ("setFilters", ["projects": ["p"]]), ("setFilters", ["tools": "codex"]),
            ("setFilters", ["tools": [1]]), ("setFilters", ["models": NSNull()]), ("setFilters", [["codex"]]),
            ("syncUsage", ["now": true]), ("checkForUpdates", "yes"), ("quit", ["force": true]),
            ("refreshQuotas", ["provider": "Codex"]), ("refreshQuotas", ["provider": "all"]), ("refreshQuotas", "codex"),
            ("openSettings", ["page": "advanced"]), ("openSettings", ["page": "通用"]), ("openSettings", "sync"),
        ]
        for (name, args) in invalid { #expect(parse(name, args) == .failure(.invalidArgs), "\(name) \(String(describing: args))") }

        #expect(SkinActionReceipt.ok.reply as? [String: Bool] == ["ok": true])
        let refused = SkinActionReceipt.rejected(.needsUserActivation).reply
        #expect(refused["ok"] as? Bool == false && refused["reason"] as? String == "needsUserActivation")
        #expect(SkinActionReceipt.Reason.allCases.map(\.rawValue)
            == ["needsUserActivation", "cooldown", "invalidArgs", "unknownAction", "unavailable", "storageFull"])
    }

    @Test func everyActionHasACapabilityAndOnlyPanelAndStorageCallsCanSkipAPress() {
        #expect(SkinAction.Name.allCases.map(\.rawValue) == ["resizeHeight", "useDefaultPanel", "openWeb", "setPeriod",
            "setFilters", "syncUsage", "refreshQuotas", "openSettings", "checkForUpdates", "quit", "storage.get", "storage.set"])
        #expect(SkinInterface.current.capabilities.isSuperset(of: SkinAction.Name.allCases.map(\.capability)))
        #expect(SkinAction.Name.allCases.filter { !$0.reachesOutside } == [.resizeHeight, .useDefaultPanel, .storageGet, .storageSet])
    }

    /// Local calendar days, `YYYY-MM-DD`, both included, not after today.
    @Test func aCustomPeriodTakesRealLocalDaysInOrderUpToToday() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let today = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 15)))
        func day(_ month: Int, _ day: Int) throws -> Date {
            try #require(calendar.date(from: DateComponents(year: 2026, month: month, day: day)))
        }
        func parse(_ from: Any?, _ to: Any?) -> Result<SkinAction, SkinActionReceipt.Reason> {
            var args: [String: Any] = ["id": "custom"]
            if let from { args["from"] = from }
            if let to { args["to"] = to }
            return SkinAction.parse(["name": "setPeriod", "args": args], today: today, calendar: calendar)
        }
        #expect(parse("2026-11-03", "2026-11-18") == .success(.setPeriod(.custom(from: try day(11, 3), to: try day(11, 18)))))
        #expect(parse("2026-12-02", "2026-12-02") == .success(.setPeriod(.custom(from: try day(12, 2), to: try day(12, 2)))))
        let leap = try #require(calendar.date(from: DateComponents(year: 2024, month: 2, day: 29)))
        #expect(parse("2024-02-29", "2024-02-29") == .success(.setPeriod(.custom(from: leap, to: leap))))
        for (from, to) in [("2026-11-18", "2026-11-03"), ("2026-12-01", "2026-12-03"), ("2026-02-30", "2026-03-01"),
                           ("2025-02-29", "2025-03-01"), ("2026-11-3", "2026-11-18"), ("2026/11/03", "2026-11-18"),
                           ("20261103", "2026-11-18"), ("２０２６-11-03", "2026-11-18"), ("2026-11-03T00:00", "2026-11-18"),
                           ("2026-00-10", "2026-11-18"), ("+026-11-03", "2026-11-18"),
                           ("2026-1\u{0301}1-03", "2026-11-18"), ("2026-11-03", "2026-11-１８")] {
            #expect(parse(from, to) == .failure(.invalidArgs), "\(from) \(to)")
        }
        #expect(parse("2026-11-03", nil) == .failure(.invalidArgs))
        #expect(parse(nil, "2026-11-03") == .failure(.invalidArgs))
        #expect(parse(20261103, "2026-11-18") == .failure(.invalidArgs))
    }

    @Test func aCustomPeriodUsesGregorianDatesInTheUsersTimeZoneWithABuddhistCalendar() throws {
        var buddhist = Calendar(identifier: .buddhist)
        buddhist.timeZone = try #require(TimeZone(identifier: "Asia/Bangkok"))
        let midnight = try #require(ISO8601DateFormatter().date(from: "2026-12-01T17:00:00Z"))
        let args = ["id": "custom", "from": "2026-12-02", "to": "2026-12-02"]
        func parse(at instant: Date) -> Result<SkinAction, SkinActionReceipt.Reason> {
            SkinAction.parse(["name": "setPeriod", "args": args], today: instant, calendar: buddhist)
        }
        #expect(parse(at: midnight) == .success(.setPeriod(.custom(from: midnight, to: midnight))))
        #expect(parse(at: midnight.addingTimeInterval(-1)) == .failure(.invalidArgs))
    }

    @Test func cooldownsLastFifteenSecondsFromAcceptanceAndAreSharedPerSubscription() {
        let start = ContinuousClock.now
        var cooldowns = SkinCooldowns()
        #expect(cooldowns.allowsSync(at: start) && cooldowns.allowsQuotas([.codex, .kimiCode], at: start))
        cooldowns.acceptSync(at: start)
        #expect(!cooldowns.allowsSync(at: start + .milliseconds(14_999)))
        #expect(cooldowns.allowsSync(at: start + .seconds(15)))

        cooldowns.acceptQuotas([.kimiCode], at: start)
        #expect(!cooldowns.allowsQuotas([.codex, .kimiCode], at: start + .seconds(10)))
        #expect(cooldowns.allowsQuotas([.codex], at: start + .seconds(10)))
        #expect(cooldowns.allowsQuotas([.codex, .kimiCode], at: start + .seconds(15)))
        cooldowns.acceptQuotas([.codex, .kimiCode], at: start + .seconds(15))
        #expect(!cooldowns.allowsQuotas([.codex], at: start + .seconds(29)))
        #expect(cooldowns.allowsSync(at: start + .seconds(29)), "quotas and sync are apart")
    }

    @Test func onlyTheViewsOwnMainFrameOnTheCurrentEntryDocumentMayAct() {
        let entry = URL(string: "vuskin://bundle/A/index.html")
        func accepts(sameView: Bool = true, mainFrame: Bool = true, url: URL? = entry, current: URL? = entry,
                     navigating: Bool = false, verified: Bool = true) -> Bool {
            SkinSurface.acceptsAction(sameView: sameView, mainFrame: mainFrame, url: url, entry: current,
                                      navigating: navigating, verified: verified)
        }
        #expect(accepts())
        // `history.replaceState(null, '', '#tab')`: the same document.
        #expect(accepts(url: URL(string: "vuskin://bundle/A/index.html#tab")))
        #expect(accepts(url: URL(string: "vuskin://bundle/A/index.html#")))
        #expect(!accepts(url: URL(string: "vuskin://bundle/A/index.html?tab=1")))
        #expect(!accepts(sameView: false))
        #expect(!accepts(mainFrame: false))
        #expect(!accepts(url: URL(string: "vuskin://bundle/A/other.html")))
        #expect(!accepts(url: URL(string: "about:blank")))
        // An earlier install of the same package has another entry.
        #expect(!accepts(url: URL(string: "vuskin://bundle/B/index.html")))
        #expect(!accepts(current: nil))
        #expect(!accepts(navigating: true))
        #expect(!accepts(verified: false))
    }

    // MARK: Presses

    @Test func aPressCountsForOneSecondAndForEachActionOnce() {
        let start = ContinuousClock.now
        var presses = SkinActivations()
        #expect(!presses.allows(.openWeb, at: start))
        presses.hold(at: start)
        #expect(!presses.allows(.openWeb, at: start), "a mouse-up without a press is nothing")

        presses.press(at: start)
        #expect(presses.allows(.openWeb, at: start + .seconds(1)))
        #expect(!presses.allows(.openWeb, at: start + .milliseconds(1001)))
        presses.use(.openWeb)
        #expect(!presses.allows(.openWeb, at: start))
        #expect(presses.allows(.useDefaultPanel, at: start), "another action on the same press")

        // The same click's mouse-up restarts the second but is not a new press.
        presses.hold(at: start + .milliseconds(900))
        #expect(presses.allows(.useDefaultPanel, at: start + .milliseconds(1800)))
        #expect(!presses.allows(.openWeb, at: start + .milliseconds(1800)))

        presses.press(at: start + .seconds(5))
        #expect(presses.allows(.openWeb, at: start + .seconds(5)))
        presses.reset()
        #expect(!presses.allows(.openWeb, at: start + .seconds(5)))
    }

    // MARK: resizeHeight

    @Test func resizeHeightTakesTheLastOfABurstOnTheNextTurnAndAtLeast200() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        for height in [480, 500, 510.4] { #expect(surface.call("resizeHeight", ["height": height]) == .ok) }
        #expect(f.panel.pageHeight == nil && f.panel.size == CGSize(width: 360, height: 420))
        try await waitForDashboard { f.panel.pageHeight != nil }
        #expect(f.panel.size == CGSize(width: 360, height: 510))

        #expect(surface.call("resizeHeight", ["height": 120]) == .ok)
        try await waitForDashboard { f.panel.pageHeight == 200 }
        #expect(surface.call("resizeHeight", ["height": -5]) == .ok)
        #expect(surface.call("resizeHeight", ["height": "tall"]) == .rejected(.invalidArgs))

        // The same height again changes nothing the panel watches.
        let watch = SizeWatch(f.panel)
        #expect(surface.call("resizeHeight", ["height": 200]) == .ok)
        try await Task.sleep(for: .milliseconds(50))
        #expect(!watch.changed && f.panel.pageHeight == 200)
    }

    @Test func aHeightRequestedDuringLoadingAppliesAndTheManifestHeightIsNoChange() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        await f.panel.refreshList()
        f.panel.select(SkinPanelFixture.narrow)
        f.panel.panelWillOpen()
        try await waitForDashboard { f.host.surfaces.first?.shown != nil }
        let surface = try #require(f.host.surfaces.first)
        surface.onPageEvent?(.loading)
        let watch = SizeWatch(f.panel)
        #expect(surface.call("resizeHeight", ["height": 420]) == .ok)
        try await Task.sleep(for: .milliseconds(50))
        #expect(!watch.changed && f.panel.pageHeight == nil)

        // The page's own start-up script, before it finished loading.
        #expect(surface.call("resizeHeight", ["height": 300]) == .ok)
        try await waitForDashboard { f.panel.size == CGSize(width: 360, height: 300) }
        surface.onPageEvent?(.ready)
        #expect(f.panel.size == CGSize(width: 360, height: 300))
    }

    @Test func closingDropsAQueuedHeightAndOneAskedWhileClosedWaitsForTheNextOpen() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        #expect(surface.call("resizeHeight", ["height": 480]) == .ok)
        f.panel.panelDidClose()
        try await Task.sleep(for: .milliseconds(50))
        #expect(f.panel.pageHeight == nil)

        #expect(surface.call("resizeHeight", ["height": 500]) == .ok)
        try await Task.sleep(for: .milliseconds(50))
        #expect(f.panel.pageHeight == nil)
        // Applied before the panel is placed.
        f.panel.panelWillOpen()
        #expect(f.panel.size == CGSize(width: 360, height: 500))

        // A new page starts from its manifest again.
        let next = try await f.showReady(SkinPanelFixture.wide)
        #expect(f.panel.size == CGSize(width: 640, height: 420))
        #expect(next.call("resizeHeight", ["height": 500]) == .ok)
        surface.onPageEvent?(.ready)
        #expect(surface.call("resizeHeight", ["height": 600]) == .rejected(.unavailable))
        try await waitForDashboard { f.panel.pageHeight == 500 }
    }

    @Test func aReloadDropsAHeightTheOldDocumentQueued() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        #expect(surface.call("resizeHeight", ["height": 480]) == .ok)
        surface.onPageEvent?(.loading)
        try await Task.sleep(for: .milliseconds(50))
        #expect(f.panel.pageHeight == nil)
    }

    // MARK: useDefaultPanel

    @Test func useDefaultPanelFallsBackForThisOpenAndKeepsTheChoice() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        #expect(surface.call("useDefaultPanel") == .ok)
        #expect(f.panel.phase == .base && f.panel.surface == nil && f.panel.size == nil)
        #expect(f.state.selectedSkinID == SkinPanelFixture.narrow)
        #expect(f.defaults.string(forKey: AppState.selectedSkinKey) == SkinPanelFixture.narrow)
        #expect(f.panel.problems.isEmpty && !f.panel.showsFailureNotice)
        #expect(surface.call("useDefaultPanel") == .rejected(.unavailable))

        // This open stays on the default panel; the next one loads the skin again.
        f.panel.dataDidChange()
        #expect(f.panel.phase == .base && f.host.surfaces.count == 1)
        f.panel.panelDidClose()
        f.panel.panelWillOpen()
        #expect(f.panel.phase == .loading)
        try await waitForDashboard { f.host.surfaces.count == 2 && f.host.surfaces[1].shown != nil }

        // From the page's start-up script too.
        let loading = f.host.surfaces[1]
        loading.onPageEvent?(.loading)
        #expect(loading.call("useDefaultPanel") == .ok)
        #expect(f.panel.phase == .base && f.state.selectedSkinID == SkinPanelFixture.narrow)
    }

    /// Not a failure: after two load timeouts, a page that leaves on its
    /// own does not make the third in a row, so the next open still tries.
    @Test func useDefaultPanelLeavesTheFailureCountAsItWas() async throws {
        let f = SkinPanelFixture(loadTimeout: .milliseconds(60))
        defer { f.clean() }
        await f.panel.refreshList()
        f.panel.select(SkinPanelFixture.narrow)
        for attempt in 1...2 {
            f.panel.panelWillOpen()
            try await waitForDashboard { f.host.surfaces.count == attempt && f.panel.phase == .base }
            f.panel.panelDidClose()
        }
        f.panel.panelWillOpen()
        try await waitForDashboard { f.host.surfaces.count == 3 && f.host.surfaces[2].shown != nil }
        let surface = f.host.surfaces[2]
        surface.onPageEvent?(.ready)
        #expect(surface.call("useDefaultPanel") == .ok)
        #expect(f.panel.phase == .base && !f.panel.showsFailureNotice && f.panel.problems.isEmpty)
        f.panel.panelDidClose()
        f.panel.panelWillOpen()
        #expect(f.panel.phase == .loading && !f.panel.showsFailureNotice)
        try await waitForDashboard { f.host.surfaces.count == 4 }
    }

    @Test func useDefaultPanelWhileClosedIsUnavailable() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        f.panel.panelDidClose()
        #expect(surface.call("useDefaultPanel") == .rejected(.unavailable))
        #expect(f.panel.phase == .ready && f.panel.surface === surface)
    }

    // MARK: openWeb

    @Test func openWebNeedsAFreshPressOncePerActionAndOpensTheServersPage() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        #expect(f.user.watched === surface.view)
        let dashboard = ["id": "dashboard"], leaderboard = ["id": "leaderboard"]
        #expect(surface.call("openWeb", dashboard) == .rejected(.needsUserActivation))
        #expect(f.world.opened.isEmpty)

        f.user.send(.pressed)
        #expect(surface.call("openWeb", ["id": "elsewhere"]) == .rejected(.invalidArgs))
        #expect(surface.call("openWeb", dashboard) == .ok)
        #expect(surface.call("openWeb", leaderboard) == .rejected(.needsUserActivation))
        #expect(surface.call("renameSkin") == .rejected(.unknownAction))
        #expect(f.world.opened == [URL(string: "https://example.test/usage")!])

        f.user.send(.pressed)
        #expect(surface.call("openWeb", leaderboard) == .ok)
        #expect(f.world.opened.last == URL(string: "https://example.test/rank")!)

        f.user.send(.pressed)
        f.world.now += .milliseconds(1001)
        #expect(surface.call("openWeb", dashboard) == .rejected(.needsUserActivation))
        // A long click: its mouse-up restarts the second.
        f.user.send(.pressed)
        f.world.now += .milliseconds(1500)
        f.user.send(.held)
        f.world.now += .milliseconds(900)
        #expect(surface.call("openWeb", dashboard) == .ok)
        #expect(f.world.opened.count == 3)
    }

    @Test func thePressesWatchedAreTheShownPagesOnly() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        await f.panel.refreshList()
        f.panel.select(SkinPanelFixture.narrow)
        f.panel.panelWillOpen()
        try await waitForDashboard { f.host.surfaces.first?.shown != nil }
        let surface = try #require(f.host.surfaces.first)
        #expect(f.user.watched == nil)
        surface.onPageEvent?(.ready)
        #expect(f.user.watched === surface.view)
        f.panel.panelDidClose()
        #expect(f.user.watched == nil)
        f.panel.panelWillOpen()
        #expect(f.user.watched === surface.view)
        surface.onPageEvent?(.loading)
        #expect(f.user.watched == nil)
        surface.onPageEvent?(.ready)
        f.panel.select(nil)
        #expect(f.user.watched == nil)
    }

    /// Every action that reaches outside the panel, with valid arguments.
    static let outside: [(name: String, args: [String: Any]?)] = [
        ("openWeb", ["id": "dashboard"]), ("setPeriod", ["id": "7d"]), ("setFilters", ["tools": ["codex"]]),
        ("syncUsage", nil), ("refreshQuotas", nil), ("openSettings", ["page": "sync"]), ("checkForUpdates", nil),
        ("quit", nil),
    ]

    /// The moments a skin could try to act on its own: loading, an update,
    /// after the panel closed, a reload, after falling back. Nothing outside
    /// the panel happens (no browser, read, sync, quota read, Settings,
    /// Sparkle or quit), even right after a real press.
    @Test func noMomentWithoutAFreshPressInTheShownPageReachesOutside() async throws {
        #expect(Self.outside.map(\.name) == SkinAction.Name.allCases.filter(\.reachesOutside).map(\.rawValue))
        let f = SkinPanelFixture(providers: [.kimiCode])
        defer { f.clean() }
        let quotas = QuotaReads(f.state)
        var syncs = 0
        f.state.runSync = {
            syncs += 1
            return (.failure(.timeout), nil)
        }
        f.inputs.update = "9.9.9"
        func callEach(_ surface: StubSkinSurface, expecting reason: SkinActionReceipt.Reason,
                      sourceLocation: SourceLocation = #_sourceLocation) {
            for (name, args) in Self.outside {
                #expect(surface.call(name, args) == .rejected(reason), "\(name)", sourceLocation: sourceLocation)
            }
        }
        await f.panel.refreshList()
        f.panel.select(SkinPanelFixture.narrow)
        f.panel.panelWillOpen()
        try await waitForDashboard { f.host.surfaces.first?.shown != nil }
        let surface = try #require(f.host.surfaces.first)

        // Loading: the page's start-up script.
        surface.onPageEvent?(.loading)
        callEach(surface, expecting: .needsUserActivation)
        surface.onPageEvent?(.ready)

        // Updates: pushing starts nothing (the bridge refuses calls from update callbacks, see SkinWebKitTests).
        f.state.syncStatus = .syncing
        f.panel.dataDidChange()
        _ = try await f.push(2, on: surface)

        // After the panel closed, with a press just before.
        f.user.send(.pressed)
        f.panel.panelDidClose()
        callEach(surface, expecting: .unavailable)
        f.panel.panelWillOpen()
        callEach(surface, expecting: .needsUserActivation)

        // A reload, with a press just before: the new document starts with none.
        f.user.send(.pressed)
        surface.onPageEvent?(.loading)
        callEach(surface, expecting: .needsUserActivation)
        f.user.send(.pressed)
        surface.onPageEvent?(.ready)
        callEach(surface, expecting: .needsUserActivation)

        // Falling back, with a press just before.
        f.user.send(.pressed)
        #expect(surface.call("useDefaultPanel") == .ok)
        callEach(surface, expecting: .unavailable)

        await f.settle()
        #expect(f.world.opened.isEmpty && f.world.settings.isEmpty && f.world.updateChecks == 0 && f.world.quits == 0)
        #expect(syncs == 0 && quotas.calls.isEmpty && f.reads.usage == 0 && f.reads.activity == 0)
        #expect(f.state.timeRange == .oneDay && f.state.filters.isEmpty)
    }

    // MARK: setPeriod

    /// On the classic base too: a selected skin brings the new usage rules.
    @Test func setPeriodReadsANewPeriodOnceAndTheMenuBarFollows() async throws {
        let f = SkinPanelFixture(style: .classic)
        defer { f.clean() }
        let now = f.inputs.now
        f.reads.rows = { range in [SkinPanelFixture.bucket(at: now, cost: range == .days(7) ? 4 : 1.5)] }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        await f.state.fetchUsageData()
        try await waitForDashboard { f.reads.activity == 1 }
        #expect(f.state.timeRange == .oneDay && f.state.menuBarCost == 1.5)

        #expect(surface.call("setPeriod", ["id": "7d"]) == .rejected(.needsUserActivation))
        f.user.send(.pressed)
        #expect(surface.call("setPeriod", ["id": "week"]) == .rejected(.invalidArgs))
        #expect(surface.call("setPeriod", ["id": "7d"]) == .ok)
        #expect(f.state.timeRange == .sevenDays)
        try await waitForDashboard { f.reads.usage == 2 && f.reads.activity == 2 && f.state.menuBarCost == 4 }
        #expect(surface.call("setPeriod", ["id": "24h"]) == .rejected(.needsUserActivation), "once per press")

        // The same period again: no read and no push.
        try await settlePushes(f, on: surface)
        let pushed = surface.delivered.count
        f.user.send(.pressed)
        #expect(surface.call("setPeriod", ["id": "7d"]) == .ok)
        try await settlePushes(f, on: surface)
        #expect(f.reads.usage == 2 && f.reads.activity == 2 && surface.delivered.count == pushed)
    }

    @Test func aCustomPeriodComparesBothDays() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        let today = Calendar.current.startOfDay(for: f.inputs.now)
        func day(_ offset: Int) -> Date { Calendar.current.date(byAdding: .day, value: offset, to: today)! }
        func custom(_ from: Int, _ to: Int) -> [String: Any] {
            ["id": "custom", "from": Self.text(day(from)), "to": Self.text(day(to))]
        }
        f.user.send(.pressed)
        #expect(surface.call("setPeriod", custom(-6, 1)) == .rejected(.invalidArgs), "not after today")
        #expect(surface.call("setPeriod", custom(-6, -2)) == .ok)
        #expect(f.state.timeRange == .custom && f.state.normalizedCustomRange == (day(-6), day(-2)))
        try await waitForDashboard { f.reads.usage == 1 }

        f.user.send(.pressed)
        #expect(surface.call("setPeriod", custom(-6, -2)) == .ok)
        await f.settle()
        #expect(f.reads.usage == 1)

        // The same first day with another last day is another period.
        f.user.send(.pressed)
        #expect(surface.call("setPeriod", custom(-6, 0)) == .ok)
        #expect(f.state.normalizedCustomRange == (day(-6), day(0)))
        try await waitForDashboard { f.reads.usage == 2 }

        // Days before the earliest one move to it (#327). The same call is then
        // the same period: no read, though the first one is older than a minute.
        for _ in 0..<2 {
            f.later(61)
            f.user.send(.pressed)
            #expect(surface.call("setPeriod", ["id": "custom", "from": "0002-01-01", "to": "0002-01-31"]) == .ok)
            let earliest = f.state.customRangeLimits.lowerBound
            #expect(f.state.normalizedCustomRange == (earliest, earliest))
            try await waitForDashboard { f.reads.usage == 3 }
            await f.settle()
        }
        #expect(f.reads.usage == 3)
    }

    // MARK: setFilters

    @Test(arguments: [false, true])
    func skinToolFiltersApplyToUsageAndActivityAfterLeavingACodexDetail(cachedOverview: Bool) async throws {
        let f = SkinPanelFixture(providers: [.codex, .claudeCode])
        defer { f.clean() }
        let now = f.inputs.now
        f.reads.rows = { _ in [
            SkinPanelFixture.bucket(at: now, source: "codex", cost: 1),
            SkinPanelFixture.bucket(at: now, source: "claude-code", cost: 4),
        ] }
        f.reads.activeSeconds = { filters in
            if filters.sources == ["codex"] { return 10 }
            if filters.sources == ["claude-code"] { return 40 }
            return 50
        }
        await f.panel.refreshList()
        f.panel.panelWillOpen()
        f.state.rateLimitPanelVisibilityChanged(visible: true)
        if cachedOverview {
            await f.state.fetchUsageData()
            try await waitForDashboard { f.state.activity?.summary?.activeSeconds == 50 }
        }
        f.state.modernPanel.selectedSubscription = .codex
        if !cachedOverview { await f.state.fetchUsageData() }
        try await waitForDashboard { f.state.activity?.summary?.activeSeconds == 10 }
        let readsBeforeSwitch = f.reads.activity

        f.panel.select(SkinPanelFixture.narrow)
        try await waitForDashboard { f.host.surfaces.first?.shown != nil }
        let surface = try #require(f.host.surfaces.first)
        surface.onPageEvent?(.ready)
        let first = try #require(try surface.lastData()["activity"] as? [String: Any])
        #expect(first["available"] as? Bool == cachedOverview)
        #expect(first["activeSeconds"] as? Int == (cachedOverview ? 50 : nil))
        #expect(f.reads.activity == readsBeforeSwitch)
        f.user.send(.pressed)
        #expect(surface.call("setFilters", ["tools": ["claude-code"]]) == .ok)
        try await settlePushes(f, on: surface)
        let data = try surface.lastData()
        let usage = try #require(data["usage"] as? [String: Any])
        #expect((usage["filters"] as? [String: [String]])?["tools"] == ["claude-code"])
        #expect((usage["total"] as? [String: Any])?["costUsd"] as? Double == 4)
        #expect((data["activity"] as? [String: Any])?["activeSeconds"] as? Int == 40)
        #expect(f.reads.usage == 1 && f.reads.activity == readsBeforeSwitch + 1)

        #expect(surface.call("useDefaultPanel") == .ok)
        #expect(f.state.modernPanel.selectedSubscription == .codex)
        #expect(f.state.activity?.summary?.activeSeconds == 10)
    }

    @Test func setFiltersTakesOptionsCheckedTogetherAndKeepsTheProjectsAndTheMenuBar() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let now = f.inputs.now
        f.reads.rows = { _ in [
            SkinPanelFixture.bucket(at: now, source: "codex", model: "gpt", project: "alpha", host: "studio", cost: 1),
            SkinPanelFixture.bucket(at: now, source: "claude-code", model: "/Users/someone/models/a.gguf",
                                    project: "beta", host: "laptop", cost: 2),
            SkinPanelFixture.bucket(at: now, source: "claude-code", model: "someone@example.com",
                                    project: "beta", host: "laptop", cost: 3),
        ] }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        await f.state.fetchUsageData()
        try await waitForDashboard { f.reads.activity == 1 }
        f.state.filters.projects = ["alpha"]
        let menuBar = f.state.menuBarCost
        #expect(menuBar == 6)

        // One id not offered and nothing changes, the valid ones included.
        f.user.send(.pressed)
        #expect(surface.call("setFilters", ["tools": ["codex"], "terminals": ["elsewhere"]]) == .rejected(.invalidArgs))
        #expect(surface.call("setFilters", ["models": ["/Users/someone/models/a.gguf"]]) == .rejected(.invalidArgs),
                "a masked name is known by its mask only")
        #expect(f.state.filters == FilterState(projects: ["alpha"]))

        // `***` selects every model name masked to it; projects stay; the menu bar ignores filters.
        #expect(surface.call("setFilters", ["tools": ["claude-code"], "models": ["***"], "terminals": ["laptop"]]) == .ok)
        #expect(f.state.filters == FilterState(sources: ["claude-code"],
                                               models: ["/Users/someone/models/a.gguf", "someone@example.com"],
                                               projects: ["alpha"], hostnames: ["laptop"]))
        try await waitForDashboard { f.reads.activity == 2 }
        #expect(f.reads.usage == 1 && f.state.menuBarCost == menuBar)
        try await settlePushes(f, on: surface)
        let usage = try #require(try surface.lastData()["usage"] as? [String: Any])
        let filters = try #require(usage["filters"] as? [String: [String]])
        #expect(filters == ["tools": ["claude-code"], "models": ["***"], "terminals": ["laptop"]])

        // Only models: no request at all. A dimension left out stays.
        f.user.send(.pressed)
        #expect(surface.call("setFilters", ["models": ["gpt"]]) == .ok)
        #expect(f.state.filters.models == ["gpt"] && f.state.filters.sources == ["claude-code"])
        await f.settle()
        #expect(f.reads.usage == 1 && f.reads.activity == 2)

        // The same filters: nothing read or pushed.
        try await settlePushes(f, on: surface)
        let pushed = surface.delivered.count
        f.user.send(.pressed)
        #expect(surface.call("setFilters", ["tools": ["claude-code"], "models": ["gpt"]]) == .ok)
        try await settlePushes(f, on: surface)
        #expect(f.reads.usage == 1 && f.reads.activity == 2 && surface.delivered.count == pushed)

        // A value already in effect stays acceptable after it left the options; empty clears.
        f.reads.rows = { _ in [SkinPanelFixture.bucket(at: now, source: "codex", host: "studio")] }
        await f.state.fetchUsageData()
        f.user.send(.pressed)
        #expect(surface.call("setFilters", ["tools": ["claude-code", "codex"], "terminals": []]) == .ok)
        #expect(f.state.filters.sources == ["claude-code", "codex"] && f.state.filters.hostnames.isEmpty)
        #expect(f.state.filters.projects == ["alpha"] && f.state.menuBarCost == 1.5)
    }

    // MARK: syncUsage

    @Test func syncUsageRunsTheFootersSyncOnceAndWaitsFifteenSeconds() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let gate = AsyncGate()
        var syncs = 0
        f.state.runSync = {
            syncs += 1
            await gate.wait()
            return (.failure(.timeout), nil)
        }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        #expect(surface.call("syncUsage") == .rejected(.needsUserActivation))
        f.user.send(.pressed)
        #expect(surface.call("syncUsage", ["now": true]) == .rejected(.invalidArgs))
        #expect(surface.call("syncUsage") == .ok)
        try await waitForDashboard { syncs == 1 && f.state.syncStatus == .syncing }

        // While it runs, not again, even past the cooldown.
        f.world.now += .seconds(20)
        f.user.send(.pressed)
        #expect(surface.call("syncUsage") == .rejected(.cooldown))
        await gate.open()
        try await waitForDashboard { f.state.syncStatus != .syncing }

        // Fifteen seconds from the acceptance, a reload notwithstanding.
        #expect(surface.call("syncUsage") == .ok)
        try await waitForDashboard { syncs == 2 && f.state.syncStatus != .syncing }
        surface.onPageEvent?(.loading)
        surface.onPageEvent?(.ready)
        f.world.now += .milliseconds(14_999)
        f.user.send(.pressed)
        #expect(surface.call("syncUsage") == .rejected(.cooldown))
        f.world.now += .milliseconds(1)
        f.user.send(.pressed)
        #expect(surface.call("syncUsage") == .ok)
        try await waitForDashboard { syncs == 3 }
    }

    /// Not linked: no sync, but 数据同步 (where 「链接」 is) opens from the skin.
    @Test func withoutALinkedAccountSyncIsUnavailableAndTheSyncPageOpens() async throws {
        let f = SkinPanelFixture(linked: false)
        defer { f.clean() }
        var syncs = 0
        f.state.runSync = {
            syncs += 1
            return (.failure(.timeout), nil)
        }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        f.user.send(.pressed)
        #expect(surface.call("syncUsage") == .rejected(.unavailable))
        #expect(surface.call("openSettings", ["page": "sync"]) == .ok)
        #expect(f.world.settings == [.page(.sync)])
        let navigation = SettingsNavigation()
        navigation.open(.page(.sync), zCodeKeyConfigured: false)
        #expect(navigation.page == .sync)
        await f.settle()
        #expect(syncs == 0)
    }

    // MARK: refreshQuotas

    @Test func oneSubscriptionThenAllSharesTheCooldown() async throws {
        let f = SkinPanelFixture(providers: [.kimiCode, .grok])
        defer { f.clean() }
        let quotas = QuotaReads(f.state)
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        #expect(surface.call("refreshQuotas") == .rejected(.needsUserActivation))
        f.user.send(.pressed)
        #expect(surface.call("refreshQuotas", ["provider": "kimi"]) == .rejected(.invalidArgs))
        #expect(surface.call("refreshQuotas", ["provider": "codex"]) == .rejected(.unavailable), "not enabled")
        #expect(surface.call("refreshQuotas", ["provider": "kimi-code"]) == .ok)
        try await waitForDashboard { quotas.calls == [[.kimiCode]] && !f.state.isRefreshingQuotas(.all) }

        // The native button has no cooldown: one, then all at once.
        await f.state.refreshQuotas(.all)
        #expect(quotas.calls.count == 2)

        // All includes Kimi: refused as a whole; another single one is free.
        f.world.now += .milliseconds(14_999)
        f.user.send(.pressed)
        #expect(surface.call("refreshQuotas") == .rejected(.cooldown))
        #expect(surface.call("refreshQuotas", ["provider": "grok"]) == .ok)
        try await waitForDashboard { quotas.calls.count == 3 && !f.state.isRefreshingQuotas(.all) }
        #expect(quotas.calls.last == [.grok])
        f.world.now += .milliseconds(1)
        f.user.send(.pressed)
        #expect(surface.call("refreshQuotas") == .rejected(.cooldown), "Grok's own fifteen seconds")
        f.world.now += .seconds(15)
        f.user.send(.pressed)
        #expect(surface.call("refreshQuotas") == .ok)
        try await waitForDashboard { quotas.calls.count == 4 }
        #expect(quotas.calls.last.map(Set.init) == [.kimiCode, .grok])
    }

    @Test func allThenOneSubscriptionSharesTheCooldownAcrossReloadsAndSkins() async throws {
        let f = SkinPanelFixture(providers: [.kimiCode, .grok])
        defer { f.clean() }
        let quotas = QuotaReads(f.state)
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        f.user.send(.pressed)
        #expect(surface.call("refreshQuotas", [String: Any]()) == .ok)
        try await waitForDashboard { quotas.calls.count == 1 && !f.state.isRefreshingQuotas(.all) }

        f.world.now += .seconds(10)
        f.user.send(.pressed)
        #expect(surface.call("refreshQuotas", ["provider": "kimi-code"]) == .rejected(.cooldown))
        #expect(surface.call("refreshQuotas", ["provider": "grok"]) == .rejected(.cooldown))
        surface.onPageEvent?(.loading)
        surface.onPageEvent?(.ready)
        f.user.send(.pressed)
        #expect(surface.call("refreshQuotas", ["provider": "grok"]) == .rejected(.cooldown), "a reload")
        let other = try await f.showReady(SkinPanelFixture.wide)
        f.user.send(.pressed)
        #expect(other.call("refreshQuotas", ["provider": "grok"]) == .rejected(.cooldown), "another skin")

        f.world.now += .seconds(5)
        f.user.send(.pressed)
        #expect(other.call("refreshQuotas", ["provider": "grok"]) == .ok)
        try await waitForDashboard { quotas.calls.count == 2 }
        #expect(quotas.calls.last == [.grok])
    }

    @Test func aTargetStillReadingRefusesTheWholeCallAndNoSubscriptionIsUnavailable() async throws {
        let f = SkinPanelFixture(providers: [.kimiCode, .grok])
        defer { f.clean() }
        let quotas = QuotaReads(f.state)
        quotas.hold = true
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        f.user.send(.pressed)
        #expect(surface.call("refreshQuotas", ["provider": "kimi-code"]) == .ok)
        try await waitForDashboard { quotas.isHolding }

        f.world.now += .seconds(20)
        f.user.send(.pressed)
        #expect(surface.call("refreshQuotas") == .rejected(.cooldown))
        #expect(surface.call("refreshQuotas", ["provider": "kimi-code"]) == .rejected(.cooldown))
        #expect(quotas.calls == [[.kimiCode]])
        #expect(surface.call("refreshQuotas", ["provider": "grok"]) == .ok)
        quotas.release()
        try await waitForDashboard { quotas.calls.count == 2 && !f.state.isRefreshingQuotas(.all) }
        #expect(quotas.calls.last == [.grok])

        // Every subscription turned off.
        f.defaults.set([String](), forKey: QuotaSelectionPreferences.selectedIDsKey)
        f.state.initializeQuotaProducts()
        #expect(f.state.quotaCardProviders.isEmpty)
        f.world.now += .seconds(20)
        f.user.send(.pressed)
        #expect(surface.call("refreshQuotas") == .rejected(.unavailable))
        #expect(surface.call("refreshQuotas", ["provider": "grok"]) == .rejected(.unavailable))
    }

    // MARK: openSettings, checkForUpdates, quit

    @Test func openSettingsOpensTheCurrentPageOrTheOneNamed() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        #expect(surface.call("openSettings") == .rejected(.needsUserActivation))
        f.user.send(.pressed)
        #expect(surface.call("openSettings", ["page": "billing"]) == .rejected(.invalidArgs))
        #expect(surface.call("openSettings") == .ok)
        for page in SettingsPage.allCases {
            f.user.send(.pressed)
            #expect(surface.call("openSettings", ["page": page.rawValue]) == .ok)
        }
        f.user.send(.pressed)
        #expect(surface.call("openSettings", ["page": "skins"]) == .ok)
        #expect(f.world.settings == [.standard] + SettingsPage.allCases.map(SettingsDestination.page) + [.skins])
    }

    @Test func checkForUpdatesOpensSparkleOnlyForAnUpdateItFound() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        f.user.send(.pressed)
        #expect(surface.call("checkForUpdates") == .rejected(.unavailable))
        #expect(f.world.updateChecks == 0)
        f.inputs.update = "9.9.9"
        #expect(surface.call("checkForUpdates", ["force": true]) == .rejected(.invalidArgs))
        // The refused call did not use up the press.
        #expect(surface.call("checkForUpdates") == .ok)
        #expect(surface.call("checkForUpdates") == .rejected(.needsUserActivation))
        #expect(f.world.updateChecks == 1)
    }

    @Test func quitNeedsAPressAndQuits() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let surface = try await f.showReady(SkinPanelFixture.narrow)
        #expect(surface.call("quit") == .rejected(.needsUserActivation))
        #expect(f.world.quits == 0)
        f.user.send(.pressed)
        #expect(surface.call("quit") == .ok)
        #expect(f.world.quits == 1)
    }

    // MARK: Helpers

    /// `YYYY-MM-DD` of a local day.
    private static func text(_ day: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let parts = calendar.dateComponents([.year, .month, .day], from: day)
        return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }

    /// Lets every owed push go out, so a later count starts from rest.
    private func settlePushes(_ f: SkinPanelFixture, on surface: StubSkinSurface) async throws {
        for _ in 0..<3 { await f.advance(.milliseconds(250)) }
    }
}

/// A quota coordinator whose CLI reader only counts its calls (and holds
/// them while `hold` is set); Codex's readers are stand-ins too.
@MainActor
final class QuotaReads {
    private(set) var calls: [[ProviderRateLimit.Provider]] = []
    var hold = false
    private var held: [CheckedContinuation<Void, Never>] = []
    var isHolding: Bool { !held.isEmpty }

    init(_ state: AppState) {
        state.makeRateLimitCoordinator = { [unowned self] appState in
            RateLimitCoordinator(
                appState: appState,
                fetchCodexLive: { ProviderRateLimit(provider: .codex, status: .noData, fetchedAt: Date()) },
                loadCodexCache: { nil },
                readCodexFallback: { ProviderRateLimit(provider: .codex, status: .noData, fetchedAt: nil) },
                fetchCLIQuotas: { providers, _, _ in
                    self.calls.append(providers)
                    if self.hold { await withCheckedContinuation { self.held.append($0) } }
                    return providers.map { ProviderRateLimit(provider: $0, status: .noData, fetchedAt: Date()) }
                }
            )
        }
        state.startRateLimitCoordinator()
    }

    func release() {
        hold = false
        held.forEach { $0.resume() }
        held.removeAll()
    }
}
