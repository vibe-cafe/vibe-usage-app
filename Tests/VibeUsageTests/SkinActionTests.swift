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

        for name: Any? in [nil, 7, "", "OpenWeb", "syncUsage", "quit"] {
            #expect(parse(name) == .failure(.unknownAction))
        }
        #expect(SkinAction.parse("openWeb") == .failure(.unknownAction))
        let invalid: [(String, Any?)] = [
            ("resizeHeight", nil), ("resizeHeight", ["height": "480"]), ("resizeHeight", ["height": true]),
            ("resizeHeight", ["h": 480]), ("resizeHeight", 480), ("useDefaultPanel", ["now": true]),
            ("useDefaultPanel", "yes"), ("openWeb", nil), ("openWeb", ["id": "https://example.invalid"]),
            ("openWeb", ["id": "usage"]), ("openWeb", ["url": "dashboard"]), ("openWeb", "dashboard"),
        ]
        for (name, args) in invalid { #expect(parse(name, args) == .failure(.invalidArgs), "\(name) \(String(describing: args))") }

        #expect(SkinActionReceipt.ok.reply as? [String: Bool] == ["ok": true])
        let refused = SkinActionReceipt.rejected(.needsUserActivation).reply
        #expect(refused["ok"] as? Bool == false && refused["reason"] as? String == "needsUserActivation")
        #expect(SkinActionReceipt.Reason.allCases.map(\.rawValue)
            == ["needsUserActivation", "cooldown", "invalidArgs", "unknownAction", "unavailable"])
    }

    @Test func theShippedActionsAreCapabilitiesAndOnlyOpenWebReachesOutside() {
        #expect(SkinInterface.current.capabilities.isSuperset(of: ["resizeHeight", "useDefaultPanel", "openWeb"]))
        #expect(SkinAction.Name.allCases.filter(\.reachesOutside) == [.openWeb])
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
        #expect(f.panel.problems.isEmpty)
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
        #expect(f.input.watched === surface.view)
        let dashboard = ["id": "dashboard"], leaderboard = ["id": "leaderboard"]
        #expect(surface.call("openWeb", dashboard) == .rejected(.needsUserActivation))
        #expect(f.world.opened.isEmpty)

        f.input.send(.pressed)
        #expect(surface.call("openWeb", ["id": "elsewhere"]) == .rejected(.invalidArgs))
        #expect(surface.call("openWeb", dashboard) == .ok)
        #expect(surface.call("openWeb", leaderboard) == .rejected(.needsUserActivation))
        #expect(surface.call("syncUsage") == .rejected(.unknownAction))
        #expect(f.world.opened == [URL(string: "https://example.test/usage")!])

        f.input.send(.pressed)
        #expect(surface.call("openWeb", leaderboard) == .ok)
        #expect(f.world.opened.last == URL(string: "https://example.test/rank")!)

        f.input.send(.pressed)
        f.world.now += .milliseconds(1001)
        #expect(surface.call("openWeb", dashboard) == .rejected(.needsUserActivation))
        // A long click: its mouse-up restarts the second.
        f.input.send(.pressed)
        f.world.now += .milliseconds(1500)
        f.input.send(.held)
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
        #expect(f.input.watched == nil)
        surface.onPageEvent?(.ready)
        #expect(f.input.watched === surface.view)
        f.panel.panelDidClose()
        #expect(f.input.watched == nil)
        f.panel.panelWillOpen()
        #expect(f.input.watched === surface.view)
        surface.onPageEvent?(.loading)
        #expect(f.input.watched == nil)
        surface.onPageEvent?(.ready)
        f.panel.select(nil)
        #expect(f.input.watched == nil)
    }

    /// The moments a skin could try to act on its own: loading, an update,
    /// after the panel closed, a reload, after falling back. The browser
    /// never opens, even right after a real press.
    @Test func noMomentWithoutAFreshPressInTheShownPageOpensTheBrowser() async throws {
        let f = SkinPanelFixture()
        defer { f.clean() }
        let dashboard = ["id": "dashboard"]
        await f.panel.refreshList()
        f.panel.select(SkinPanelFixture.narrow)
        f.panel.panelWillOpen()
        try await waitForDashboard { f.host.surfaces.first?.shown != nil }
        let surface = try #require(f.host.surfaces.first)

        // Loading: the page's start-up script.
        surface.onPageEvent?(.loading)
        #expect(surface.call("openWeb", dashboard) == .rejected(.needsUserActivation))
        surface.onPageEvent?(.ready)

        // Updates: pushing starts nothing (the bridge refuses calls from update callbacks, see SkinWebKitTests).
        f.state.syncStatus = .syncing
        f.panel.dataDidChange()
        try await waitForDashboard { surface.delivered.count == 2 }

        // After the panel closed, with a press just before.
        f.input.send(.pressed)
        f.panel.panelDidClose()
        #expect(surface.call("openWeb", dashboard) == .rejected(.unavailable))
        f.panel.panelWillOpen()
        #expect(surface.call("openWeb", dashboard) == .rejected(.needsUserActivation))

        // A reload, with a press just before: the new document starts with none.
        f.input.send(.pressed)
        surface.onPageEvent?(.loading)
        #expect(surface.call("openWeb", dashboard) == .rejected(.needsUserActivation))
        f.input.send(.pressed)
        surface.onPageEvent?(.ready)
        #expect(surface.call("openWeb", dashboard) == .rejected(.needsUserActivation))

        // Falling back, with a press just before.
        f.input.send(.pressed)
        #expect(surface.call("useDefaultPanel") == .ok)
        #expect(surface.call("openWeb", dashboard) == .rejected(.unavailable))

        #expect(f.world.opened.isEmpty)
    }
}
