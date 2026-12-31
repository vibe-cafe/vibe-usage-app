import AppKit
import SwiftUI
import XCTest
@testable import VibeUsage

/// #255, from the external-test build: the panel's controls take real AppKit
/// clicks in both palettes, 「其余 N 个」's popover keeps each row on one
/// line, the window moves with the cards when a disclosure opens or closes,
/// and the classic card row has no scroller in either appearance.
///
/// The panel is a real `PopoverPanel` hosting `PanelRootView` the way
/// `MenuBarController` builds it, placed off screen and never shown; clicks go
/// through the target panel's AppKit mouse event dispatch. All reads use fixtures.
@MainActor
final class PanelInteractionTests: XCTestCase {
    // MARK: - Clicks (issue 2)

    /// Before the fix, in light only, every control in 近期消耗's title row
    /// (the five periods, the filter icon, the subscription chip's ×) was dead:
    /// the light card's 260 pt top gradient hung below the shorter 订阅配额
    /// card, which sits above 近期消耗 (`zIndex(1)` for its hover popovers),
    /// and `clipShape` hides that overflow but does not stop it taking clicks.
    func testEveryControlTakesAClickInBothPalettes() async throws {
        for mode in [AppearanceMode.light, .dark] {
            try await checkControls(mode)
        }
    }

    private func checkControls(_ mode: AppearanceMode) async throws {
        let rig = try await PanelRig(PanelScene(id: "clicks", recent: .init()), appearance: mode)
        defer { rig.close() }
        let state = rig.state
        let context = "\(mode)"

        // Click each figure in the real panel, including the third column for cached Token.
        let figures = rig.controls { $0.height.near(54) }
        XCTAssertEqual(figures.count, 4, context)
        guard figures.count == 4 else { return }
        for (index, metric) in [(1, RecentUsageMetric.token), (2, .cached), (3, .activeTime), (0, .cost)] {
            try await rig.click(figures[index]) { state.modernPanel.hero == metric }
            XCTAssertEqual(state.modernPanel.hero, metric, "Figure \(index), \(context)")
        }

        // The quick periods and the filter icon share the title row.
        let titleRow = rig.controls { $0.height.near(20) && $0.width < 45 }
        XCTAssertEqual(titleRow.count, 6, context)
        for (index, period) in [(4, TimeRange.ninetyDays), (3, .thirtyDays), (2, .sevenDays), (0, .today), (1, .oneDay)] {
            try await rig.click(titleRow[index]) { state.timeRange == period }
            XCTAssertEqual(state.timeRange, period, "Period chip \(index), \(context)")
        }
        try await rig.click(titleRow[5]) { state.modernPanel.filterMenu.isOpen }
        XCTAssertTrue(state.modernPanel.filterMenu.isOpen, "Filter icon, \(context)")
        state.modernPanel.filterMenu.close()
        try await rig.settle()

        // 刷新额度: the press lands (the icon dims while held). No coordinator
        // exists in the fixture, so the release reads nothing.
        let refresh = try XCTUnwrap(rig.controls { rig.isInScroll($0.view) && $0.width.near(14) && $0.height.near(14) }.first, context)
        let pressed = try await rig.pressChangesPixels(refresh)
        XCTAssertTrue(pressed, "刷新额度, \(context)")

        // 「› 详情」, then its Token / 费用 switch once the window has followed.
        let details = try XCTUnwrap(rig.controls { $0.height.near(16) && $0.width > 200 }.first, context)
        try await rig.click(details) { state.modernPanel.detailsExpanded }
        XCTAssertTrue(state.modernPanel.detailsExpanded, "详情, \(context)")
        try await rig.followReportedHeight()
        // Token and 费用 sit at the end of 「› 详情」's row once it is open.
        let metricChips = rig.controls { $0.height.near(20) && $0.width < 60 && abs($0.frame.midY - details.frame.midY) < 4 }
        XCTAssertEqual(metricChips.count, 2, context)
        let cost = try XCTUnwrap(metricChips.last, context)
        try await rig.click(cost) { state.modernPanel.distributionMetric == .cost }
        XCTAssertEqual(state.modernPanel.distributionMetric, .cost, "详情里的费用, \(context)")
        try await rig.click(try XCTUnwrap(rig.controls { $0.height.near(16) && $0.width > 100 }.first, context)) {
            !state.modernPanel.detailsExpanded
        }
        XCTAssertFalse(state.modernPanel.detailsExpanded, "收起详情, \(context)")
        try await rig.followReportedHeight()

        // A subscription row filters 近期消耗; the chip's × in the title row clears it.
        let rows = rig.controls { $0.height.near(28) && $0.width > 400 }
        XCTAssertEqual(rows.count, 4, context)
        try await rig.click(rows[0]) { state.modernPanel.selectedSubscription != nil }
        let selected = try XCTUnwrap(state.modernPanel.selectedSubscription, "订阅行, \(context)")
        XCTAssertEqual(selected, state.quotaPanelDisplay(now: rig.now).overview.rows[0].provider, context)
        let clear = try XCTUnwrap(rig.controls { $0.width.near(12) && $0.height.near(12) && $0.minY < rows[0].frame.minY + 300 }
            .first { rig.isInScroll($0.view) }, context)
        try await rig.click(clear) { state.modernPanel.selectedSubscription == nil }
        XCTAssertNil(state.modernPanel.selectedSubscription, "订阅标签的 ×, \(context)")
    }

    /// The year-end review chip after the title (2026-12-09) takes a real
    /// click in both palettes, opens the configured server's page and goes
    /// once an answer turns it off.
    func testYearReviewChipOpensThePageAndFollowsTheServer() async throws {
        for mode in [AppearanceMode.light, .dark] {
            let scene = PanelScene(id: "year-review", yearReview: YearReview(year: 2026, show: true), recent: .init())
            let rig = try await PanelRig(scene, appearance: mode)
            defer { rig.close() }
            var opened: [URL] = []
            rig.state.openURL = { opened.append($0) }
            // The header's left half holds only the title (text) and the chip;
            // a removed control leaves its proxy behind, hidden.
            let chips = {
                rig.controls { $0.minY < 40 && $0.frame.maxX < 260 && !$0.view.isHidden && !rig.isInScroll($0.view) }
            }
            XCTAssertEqual(chips().count, 1, "\(mode)")
            let chip = try XCTUnwrap(chips().first, "\(mode)")
            XCTAssertEqual(chip.height, 18, accuracy: 1, "\(mode)")
            try await rig.click(chip) { !opened.isEmpty }
            XCTAssertEqual(opened.map(\.absoluteString), ["https://example.test/usage/2026"], "\(mode)")

            rig.state.yearReview = YearReview(year: 2026, show: false)
            try await rig.waitUntil { chips().isEmpty }
            XCTAssertTrue(chips().isEmpty, "\(mode)")
            try await rig.click(chip) { true }
            XCTAssertEqual(opened.count, 1, "Nothing left where the chip was, \(mode)")
            rig.state.yearReview = YearReview(year: 2026, show: true)
            try await rig.waitUntil { chips().count == 1 }
            XCTAssertEqual(chips().count, 1, "\(mode)")
        }
    }

    func testFooterUpdateRetryAndQuotaCardInBothPalettes() async throws {
        let previousDelegate = NSApplication.shared.delegate
        let quit = QuitRecorder()
        NSApp.delegate = quit
        defer { NSApp.delegate = previousDelegate }
        for mode in [AppearanceMode.light, .dark] {
            let enabled: [ProviderRateLimit.Provider] = [.kimiCode, .grok]
            let scene = PanelScene(id: "linked-footer", subscriptions: enabled, recent: .init())
            let rig = try await PanelRig(scene, appearance: mode)
            defer { rig.close() }
            var reads: [[ProviderRateLimit.Provider]] = []
            rig.state.makeRateLimitCoordinator = { state in
                RateLimitCoordinator(appState: state, fetchCLIQuotas: { providers, _, _ in
                    reads.append(providers)
                    return providers.map { ProviderRateLimit(provider: $0, status: .noData, fetchedAt: nil) }
                })
            }
            rig.state.startRateLimitCoordinator()
            try await rig.settle()
            let card = try XCTUnwrap(rig.controls { rig.isInScroll($0.view) && $0.width.near(14) && $0.height.near(14) }.first)
            try await rig.click(card) { reads.count == 1 && !rig.state.isRefreshingQuotas(.all) }
            XCTAssertEqual(reads, [enabled], "刷新额度, \(mode)")
            XCTAssertEqual(rig.syncs, 0)

            XCTAssertEqual(rig.footerControls.count, 2)
            let update = try XCTUnwrap(rig.footerControls.first)
            // Keep the first sync pending to prove the quota read starts independently,
            // and click the same position while the update button is disabled.
            var pending: CheckedContinuation<Void, Never>?
            defer { pending?.resume() }
            var syncs = 0
            rig.state.runSync = {
                syncs += 1
                if syncs == 1 { await withCheckedContinuation { pending = $0 } }
                return (.failure(.timeout), nil)
            }
            let point = rig.center(update)
            try await rig.click(at: point) { pending != nil && reads.count == 2 && !rig.state.isRefreshingQuotas(.all) }
            XCTAssertEqual(syncs, 1)
            XCTAssertEqual(rig.state.syncStatus, .syncing)
            XCTAssertEqual(reads, [enabled, enabled], "更新数据, \(mode)")
            try await rig.click(at: point)
            XCTAssertEqual(syncs, 1)
            XCTAssertEqual(reads.count, 2, "同步中禁止再次更新额度, \(mode)")
            pending?.resume()
            pending = nil
            try await rig.waitUntil { rig.state.syncStatus == .error("同步超时") }
            XCTAssertEqual(rig.state.syncStatus, .error("同步超时"))
            rig.host.layoutSubtreeIfNeeded()
            try await rig.click(at: point) { syncs == 2 && reads.count == 3 }
            XCTAssertEqual(syncs, 2)
            XCTAssertEqual(reads, [enabled, enabled, enabled], "重试更新, \(mode)")
            XCTAssertEqual(quit.requests, 0)
        }
    }

    func testClassicSignedOutFooterRefreshesOnlyEnabledQuotasAndQuits() async throws {
        let previousDelegate = NSApplication.shared.delegate
        let quit = QuitRecorder()
        NSApp.delegate = quit
        defer { NSApp.delegate = previousDelegate }
        let enabled: [ProviderRateLimit.Provider] = [.kimiCode, .grok]
        // From 「关闭」 to 「更新数据」.
        var updateOffset: CGFloat = 0
        for showQuotas in [true, false] {
            let scene = PanelScene(id: "classic-unlinked-footer", subscriptions: enabled, showQuotaSection: showQuotas,
                                   linked: false, styleRollout: .released)
            let rig = try await PanelRig(scene, appearance: .dark)
            defer { rig.close() }
            var reads: [[ProviderRateLimit.Provider]] = []
            rig.state.makeRateLimitCoordinator = { state in
                RateLimitCoordinator(appState: state, fetchCLIQuotas: { providers, _, _ in
                    reads.append(providers)
                    return providers.map { ProviderRateLimit(provider: $0, status: .noData, fetchedAt: nil) }
                })
            }
            rig.state.startRateLimitCoordinator()
            let controls = rig.footerControls
            // With the quotas hidden there is nothing to update: it is disabled.
            XCTAssertEqual(controls.count, showQuotas ? 2 : 1)
            var update = rig.center(try XCTUnwrap(controls.last))
            if showQuotas { updateOffset = rig.center(controls[0]).x - update.x }
            XCTAssertLessThan(updateOffset, 0)
            update.x += updateOffset
            try await rig.click(at: update) { !showQuotas || !reads.isEmpty && !rig.state.isRefreshingQuotas(.all) }
            XCTAssertEqual(reads, showQuotas ? [enabled] : [])
            XCTAssertEqual(rig.syncs, 0)
            XCTAssertEqual(rig.state.syncStatus, .idle)
            XCTAssertNil(rig.state.lastSyncMessage)
            XCTAssertTrue(rig.state.syncHistory.records().isEmpty)

            // The fixture's empty quota cards can change the signed-out height.
            try await rig.followReportedHeight()
            let before = quit.requests
            try await rig.click(try XCTUnwrap(rig.footerControls.last)) { quit.requests > before }
            XCTAssertEqual(quit.requests, before + 1)
        }
    }

    func testUnlinkedFooterHasOnlyQuitInBothPalettes() async throws {
        let previousDelegate = NSApplication.shared.delegate
        let delegate = QuitRecorder()
        NSApp.delegate = delegate
        defer { NSApp.delegate = previousDelegate }
        for mode in [AppearanceMode.light, .dark] {
            let rig = try await PanelRig(PanelScene(id: "unlinked-footer", linked: false), appearance: mode)
            defer { rig.close() }
            XCTAssertEqual(rig.footerControls.count, 1)
            let quit = try XCTUnwrap(rig.footerControls.last)
            let before = delegate.requests
            try await rig.click(quit) { delegate.requests == before + 1 }
            XCTAssertEqual(delegate.requests, before + 1, "退出, \(mode)")
            XCTAssertEqual(rig.syncs, 0)
        }
    }

    // MARK: - 「其余 N 个」's popover (issue 1)

    /// Cursor and Grok folded, each with a single 7d window (the 12-05
    /// screenshot). Before the fix the table always had a second column;
    /// with nothing but blank cells in it, the window column was laid out too
    /// narrow, 「7d」 and the percentages broke over two lines and were drawn
    /// past the popover's own frame (its background ended above them).
    func testRemainderPopoverKeepsSingleWindowRowsOnOneLine() async throws {
        _ = NSApplication.shared
        AppFonts.register(from: try XCTUnwrap(PanelTestResources.bundle))
        let now = Date()
        let enabled: [ProviderRateLimit.Provider] = [.claudeCode, .codex, .antigravity, .cursor, .grok]
        let weekly = PanelQuotas.foldedWeekly.snapshots(now: now)
        var twoWindows = weekly
        let cursor = try XCTUnwrap(twoWindows.firstIndex { $0.provider == .cursor })
        twoWindows[cursor].fiveHour = RateLimitWindow(utilization: 20, resetsAt: now.addingTimeInterval(9_000),
                                                      windowDuration: 18_000)

        /// The popover's frame and how far down its ink reaches, drawn light
        /// on black with room to spare below.
        func popover(_ snapshots: [ProviderRateLimit]) async throws -> (frame: CGRect, inkBottom: CGFloat, slots: Int) {
            let display = QuotaPanelDisplay(snapshots: snapshots, enabled: enabled, selected: nil, now: now)
            let remainder = try XCTUnwrap(display.overview.remainder)
            XCTAssertEqual(remainder.providers, [.cursor, .grok])
            let measured = SizeBox()
            let content = ModernQuotaRemainderPopoverContent(remainder: remainder)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { measured.frame = $0 }
                .frame(width: 400, height: 200, alignment: .topLeading)
                .background(Color.black)
                .environment(\.modernTheme, .dark)
            let host = OffscreenHost(content, size: CGSize(width: 400, height: 200))
            try await host.settle()
            let frame = try XCTUnwrap(measured.frame)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: host.png(scale: 1)))
            var inkBottom: CGFloat = 0
            for y in 0..<bitmap.pixelsHigh {
                for x in stride(from: 0, to: bitmap.pixelsWide, by: 1) {
                    if let color = bitmap.colorAt(x: x, y: y), color.redComponent > 0.3 {
                        inkBottom = CGFloat(y + 1)
                        break
                    }
                }
            }
            return (frame, inkBottom, ModernQuotaRemainderPopoverContent.slotCount(remainder))
        }
        let single = try await popover(weekly)
        let double = try await popover(twoWindows)
        XCTAssertEqual(single.slots, 1)
        XCTAssertEqual(double.slots, 2)
        for (name, result) in [("single", single), ("double", double)] {
            XCTAssertLessThanOrEqual(result.inkBottom, result.frame.maxY + 1,
                                     "\(name): drawn past its frame \(result.frame), ink to \(result.inkBottom)")
        }
        XCTAssertEqual(single.frame.height, double.frame.height, accuracy: 0.5)
    }

    /// Collapsed, pointing at 「其余 N 个」 shows the popover of the first
    /// hidden row's anchor; the two scenes that draw it point there.
    func testRemainderHoverScenesPointAtTheFirstHiddenRow() throws {
        let scenes = PanelScene.scenes.filter { $0.id.hasPrefix("49-") || $0.id.hasPrefix("50-") }
        XCTAssertEqual(scenes.count, 2)
        for scene in scenes {
            let fixture = PanelFixture(scene)
            defer { fixture.tearDown() }
            let overview = fixture.state.quotaPanelDisplay(now: Date()).overview
            XCTAssertFalse(scene.quotaPreview.overviewExpanded, scene.id)
            XCTAssertEqual(scene.quotaPreview.hoveredOverviewBadge, overview.remainder?.hiddenRows.first?.provider, scene.id)
        }
    }

    // MARK: - The window follows a disclosure (issue 3)

    /// 「› 详情」 and 「› 其余 N 个」 note when they started, and the window then
    /// moves on the cards' spring from that instant, top edge fixed, footer on
    /// the bottom edge all the way. Before the fix nothing was noted and the
    /// window took the final height on the next run-loop turn.
    func testDisclosuresMoveTheWindowWithTheCards() async throws {
        let rig = try await PanelRig(PanelScene(id: "motion", recent: .init()), appearance: .dark)
        defer { rig.close() }
        let details = try XCTUnwrap(rig.controls { $0.height.near(16) && $0.width > 200 }.first)
        try await rig.checkDisclosure(details, opens: true)
        try await rig.checkDisclosure(try XCTUnwrap(rig.controls { $0.height.near(16) && $0.width > 100 }.first),
                                      opens: false)

        let eight: [ProviderRateLimit.Provider] = [.claudeCode, .codex, .antigravity, .kimiCode, .cursor, .grok,
                                                   .opencodeGo, .zCode]
        let folded = try await PanelRig(PanelScene(id: "fold", subscriptions: eight, recent: .init()), appearance: .light)
        defer { folded.close() }
        let remainder = try XCTUnwrap(folded.controls { $0.height.near(20) && $0.width > 400 }.first)
        try await folded.checkDisclosure(remainder, opens: true)
    }

    /// The window side alone: the spring's value at each frame, the top edge
    /// and the content layer's anchor kept, a new target mid-way continuing
    /// from where the window is, and changes without a disclosure at once.
    func testHeightAnimatorFollowsTheSpringAndRetargetsWithoutAJump() throws {
        _ = NSApplication.shared
        let panel = PopoverPanel(contentRect: NSRect(x: 800, y: 300, width: 520, height: 605),
                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let content = try XCTUnwrap(panel.contentView)
        content.wantsLayer = true
        let layer = try XCTUnwrap(content.layer)
        PopoverPanelResize.setAnchorPoint(CGPoint(x: 1, y: 1), for: layer)
        let top = panel.frame.maxY
        let animator = PanelHeightAnimator()
        let spring = ModernPanelMotion.disclosure
        XCTAssertEqual(animator.spring, spring, "The window and the cards use one spring")

        let start: CFTimeInterval = 100
        animator.apply(panel, size: NSSize(width: 520, height: 1_141), disclosureStart: start, canAnimate: true,
                       cap: .infinity, now: start, drivesItself: false)
        XCTAssertEqual(panel.frame.height, 605, "Nothing moves before the first frame")
        for time in [0.02, 0.05, 0.1] {
            XCTAssertTrue(animator.step(at: start + time))
            let expected = 605 + spring.value(target: 536.0, time: time)
            // AppKit keeps window frames on whole points.
            XCTAssertEqual(Double(panel.frame.height), expected, accuracy: 1, "At \(time) s")
            XCTAssertEqual(panel.frame.maxY, top)
            XCTAssertEqual(layer.anchorPoint, CGPoint(x: 1, y: 1))
        }
        // Closed again before arriving: from the current height and speed.
        let atRetarget = panel.frame.height
        animator.apply(panel, size: NSSize(width: 520, height: 605), disclosureStart: start + 0.1, canAnimate: true,
                       cap: .infinity, now: start + 0.1, drivesItself: false)
        XCTAssertEqual(try XCTUnwrap(animator.height(at: start + 0.1)), atRetarget, accuracy: 1)
        XCTAssertGreaterThan(try XCTUnwrap(animator.height(at: start + 0.11)), atRetarget - 40)
        XCTAssertFalse(animator.step(at: start + 0.1 + spring.settlingDuration))
        XCTAssertEqual(panel.frame.height, 605)
        XCTAssertFalse(animator.isRunning)

        // A reading arriving (no disclosure): at once, as before.
        animator.apply(panel, size: NSSize(width: 520, height: 700), disclosureStart: nil, canAnimate: true,
                       cap: .infinity, now: start + 1, drivesItself: false)
        XCTAssertEqual(panel.frame.height, 700)
        XCTAssertFalse(animator.isRunning)
        // Hidden, opening or a skin: at once too.
        animator.apply(panel, size: NSSize(width: 520, height: 900), disclosureStart: start + 2, canAnimate: false,
                       cap: .infinity, now: start + 2, drivesItself: false)
        XCTAssertEqual(panel.frame.height, 900)
        XCTAssertEqual(panel.frame.maxY, top)
    }

    /// A new target while moving continues from the frame on screen. The
    /// display link stamps frames ahead of `CACurrentMediaTime()`, so the
    /// click that retargets reads an earlier clock than the frame just set;
    /// continuing from that earlier instant pulled the window back a frame
    /// (4–26 pt for a quick second click on 详情). Held at the screen's limit,
    /// it continues from the limit.
    func testRetargetContinuesFromTheLastFrameEvenWhenTheClockIsBehind() throws {
        _ = NSApplication.shared
        let frame = 1.0 / 60
        for cap in [CGFloat.infinity, 1_000] {
            let panel = PopoverPanel(contentRect: NSRect(x: 800, y: 300, width: 520, height: 605),
                                     styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            let animator = PanelHeightAnimator()
            let start: CFTimeInterval = 100
            animator.apply(panel, size: NSSize(width: 520, height: 1_141), disclosureStart: start, canAnimate: true,
                           cap: cap, now: start, drivesItself: false)
            // The link's frame for start + 0.1, set while the clock reads a frame earlier.
            XCTAssertTrue(animator.step(at: start + 0.1))
            let shown = panel.frame.height
            if cap < .infinity { XCTAssertEqual(shown, cap) }
            animator.apply(panel, size: NSSize(width: 520, height: 605), disclosureStart: start + 0.1 - frame,
                           canAnimate: true, cap: cap, now: start + 0.1 - frame, drivesItself: false)
            XCTAssertEqual(try XCTUnwrap(animator.height(at: start + 0.1)), shown, accuracy: 1, "cap \(cap)")
            XCTAssertEqual(panel.frame.height, shown, accuracy: 1, "cap \(cap)")
            // From there on: the spring from the height on screen with the
            // speed it had at that frame (none when held at the limit).
            let spring = animator.spring
            let speed = cap < .infinity ? 0 : spring.velocity(target: 536.0, time: 0.1)
            var previous = shown
            for step in 1...6 {
                let time = Double(step) * frame
                animator.step(at: start + 0.1 + time)
                let expected = Double(shown) + spring.value(target: Double(605 - shown), initialVelocity: speed, time: time)
                XCTAssertEqual(Double(panel.frame.height), expected, accuracy: 1, "Frame \(step), cap \(cap)")
                if cap < .infinity {
                    XCTAssertLessThan(panel.frame.height, previous, "From the limit it moves down at once, frame \(step)")
                }
                previous = panel.frame.height
            }
        }
    }

    /// Esc or a click outside 80 ms into 详情 (605 → 1141 pt): the window stays
    /// at the frame on screen while it fades, the display link stops, a
    /// height reported while fading moves nothing, and the next open takes
    /// the reported size. Before #262 the close first put the window at the
    /// target, moving the bottom edge about 115 pt in one frame.
    ///
    /// Every frame is set at an instant counted from the click's own start,
    /// never from the clock when the test gets there: on a busy machine the
    /// click's settle took longer than the spring (0.38 s), so the first
    /// frame was already the last one (the CI failure after #262 merged).
    func testClosingMidDisclosureFreezesTheWindowAndReopensAtTheReportedSize() async throws {
        let rig = try await PanelRig(PanelScene(id: "close", recent: .init()), appearance: .dark)
        defer { rig.close() }
        let restingGap = try XCTUnwrap(rig.footerGap())
        let details = try XCTUnwrap(rig.controls { $0.height.near(16) && $0.width > 200 }.first)
        let resting = rig.panel.frame.height
        let (start, target) = try rig.clickDisclosure(details)
        XCTAssertGreaterThan(target, 1_000)
        let animator = rig.animator
        // Driving itself, as in the app; no frame can arrive before the close
        // below, which runs in the same turn.
        animator.apply(rig.panel, size: NSSize(width: 520, height: target), disclosureStart: start, canAnimate: true,
                       cap: .infinity, now: start + 0.02)
        XCTAssertTrue(animator.isTicking)
        let firstHeight = resting + ModernPanelMotion.disclosure.value(target: Double(target - resting), time: 0.02)
        XCTAssertEqual(rig.panel.frame.height, firstHeight, accuracy: 1)
        animator.step(at: start + 0.08)
        let shown = rig.panel.frame.height
        XCTAssertLessThan(shown, target - 50)

        animator.panelWillClose()
        XCTAssertEqual(rig.panel.frame.height, shown, "The fade starts from the frame on screen")
        XCTAssertFalse(animator.isTicking)
        XCTAssertFalse(animator.isRunning)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(rig.panel.frame.height, shown)
        // A height reported while fading (here: something collapsed) is only recorded.
        animator.apply(rig.panel, size: NSSize(width: 520, height: 700), disclosureStart: nil, canAnimate: false,
                       cap: .infinity)
        XCTAssertEqual(rig.panel.frame.height, shown)
        animator.panelDidClose()

        // The next real open collapses 详情 and lays the panel out at the report.
        rig.state.modernPanel.panelDidOpen()
        rig.host.layoutSubtreeIfNeeded()
        let reopened = try XCTUnwrap(rig.reportedHeight)
        XCTAssertLessThan(reopened, target)
        animator.panelWillOpen(rig.panel, size: NSSize(width: 520, height: reopened))
        try await rig.settle()
        XCTAssertEqual(rig.panel.frame.height, reopened)
        XCTAssertFalse(animator.isClosing)
        XCTAssertEqual(try XCTUnwrap(rig.footerGap()), restingGap, accuracy: 0.5)
    }

    /// Disclosure starts are taken once and only while fresh.
    func testDisclosureStartIsTakenOnceWhileFresh() {
        let state = ModernPanelState()
        var clock: CFTimeInterval = 10
        state.clock = { clock }
        XCTAssertNil(state.takeDisclosureStart(now: 10))
        state.noteDisclosure()
        XCTAssertEqual(state.takeDisclosureStart(now: 10.1), 10)
        XCTAssertNil(state.takeDisclosureStart(now: 10.1))
        clock = 20
        state.noteDisclosure()
        XCTAssertNil(state.takeDisclosureStart(now: 20.6))
    }

    // MARK: - Custom dates (#327)

    private func dateFields(in rig: PanelRig) -> [NSDatePicker] {
        func collect(_ view: NSView) -> [NSDatePicker] {
            (view as? NSDatePicker).map { [$0] } ?? view.subviews.flatMap(collect)
        }
        return collect(rig.host).sorted { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }
    }

    /// What a date field does when a typed or picked date is written.
    private func pick(_ date: Date, in field: NSDatePicker) {
        field.dateValue = date
        field.sendAction(field.action, to: field.target)
    }

    /// The same month and day in another year.
    private func year(_ year: Int, of date: Date) -> Date {
        let calendar = Calendar(identifier: .gregorian)
        var parts = calendar.dateComponents([.year, .month, .day], from: date)
        parts.year = year
        return calendar.date(from: parts)!
    }

    /// 「应用」 on the classic panel's row of dates.
    private func classicApply(in rig: PanelRig) throws -> PanelRig.Control {
        let field = try XCTUnwrap(dateFields(in: rig).last)
        let frame = field.convert(field.bounds, to: nil)
        let row = rig.host.bounds.height - frame.midY
        return try XCTUnwrap(rig.controls { abs($0.frame.midY - row) < 4 && $0.frame.minX > frame.maxX }.last)
    }

    /// 「应用」 under the new panel's dates.
    private func modernApply(in rig: PanelRig) throws -> PanelRig.Control {
        let field = try XCTUnwrap(dateFields(in: rig).last)
        let below = rig.host.bounds.height - field.convert(field.bounds, to: nil).minY
        return try XCTUnwrap(rig.controls {
            $0.height.near(22) && $0.minY > below && $0.minY < below + 24
        }.last)
    }

    /// The classic fields wrote every date straight into the range the chart
    /// draws, so 「2」 typed for the year drew a bar for each of 739,000 days.
    func testClassicCustomDatesAreDraftsUntilApplied() async throws {
        let scene = PanelScene(id: "classic-dates", showQuotaSection: false, recent: .init(range: .custom))
        let rig = try await PanelRig(scene, appearance: .dark)
        defer { rig.close() }
        let state = rig.state
        // One day for the whole test, also across midnight.
        let now = Date()
        state.usageNow = { now }
        func day(_ offset: Int) -> Date {
            let calendar = Calendar.current
            return calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: now))!
        }
        state.interfaceStyle.select(.classic)
        try await rig.waitUntil { dateFields(in: rig).count == 2 }
        try await rig.settle()
        let fields = dateFields(in: rig)
        XCTAssertEqual(fields.count, 2)
        guard fields.count == 2 else { return }
        let shown = { fields.map(\.dateValue) }
        let effective = { [state.normalizedCustomRange.from, state.normalizedCustomRange.to] }
        func apply(_ expected: [Date]) async throws {
            try await rig.click(try classicApply(in: rig)) {
                state.loadedUsageRange == .custom(from: expected[0], to: expected[1]) && !state.isLoadingData
            }
            XCTAssertEqual(effective(), expected)
            XCTAssertEqual(state.loadedUsageRange, state.currentQueryRange, "应用 reads the range")
            try await rig.waitUntil { shown() == expected }
            XCTAssertEqual(shown(), expected, "The fields show the range in effect")
        }
        let initial = effective()
        XCTAssertEqual(shown(), initial)
        for field in fields { XCTAssertEqual(field.maxDate, state.customRangeLimits.upperBound) }

        // A draft changes neither the chart nor the next request, and a new open drops it.
        pick(day(-40), in: fields[0])
        try await rig.settle()
        XCTAssertEqual(shown(), [day(-40), initial[1]])
        XCTAssertEqual(effective(), initial)
        state.modernPanel.panelDidOpen()
        try await rig.waitUntil { shown() == initial }
        XCTAssertEqual(shown(), initial, "A new open")

        pick(day(-40), in: fields[0])
        try await rig.settle()
        try await apply([day(-40), initial[1]])
        // The last day before the first one.
        pick(day(-50), in: fields[1])
        try await rig.settle()
        XCTAssertEqual(effective(), [day(-40), initial[1]])
        try await apply([day(-50), day(-40)])

        // A range set elsewhere replaces the draft.
        pick(day(-45), in: fields[0])
        try await rig.settle()
        state.customRangeFrom = day(-9)
        state.customRangeTo = day(-3)
        try await rig.waitUntil { shown() == [day(-9), day(-3)] }
        XCTAssertEqual(shown(), [day(-9), day(-3)], "Set elsewhere")

        // 「2」, on the way to 2025, keeps the month and day for the whole year
        // to come. Applied as it is, it is the first day of the limits.
        let half = year(2, of: day(-9))
        pick(half, in: fields[0])
        try await rig.settle()
        XCTAssertEqual(shown(), [half, day(-3)])
        XCTAssertEqual(effective(), [day(-9), day(-3)])
        pick(year(2025, of: fields[0].dateValue), in: fields[0])
        try await rig.settle()
        XCTAssertEqual(shown(), [year(2025, of: day(-9)), day(-3)])
        pick(half, in: fields[0])
        try await rig.settle()
        let earliest = state.customRangeLimits.lowerBound
        try await apply([earliest, day(-3)])

        // The field itself stops at today.
        pick(.distantFuture, in: fields[1])
        try await rig.settle()
        XCTAssertEqual(shown(), [earliest, day(0)])
        for field in fields { pick(.distantPast, in: field) }
        try await rig.settle()
        try await apply([earliest, earliest])
        XCTAssertEqual(state.visibleDayCount, 1)
    }

    /// The new panel's dates come within the same limits when applied.
    func testModernCustomDatesKeepToTheLimits() async throws {
        let rig = try await PanelRig(PanelScene(id: "modern-dates", recent: .init()), appearance: .dark)
        defer { rig.close() }
        let state = rig.state
        let initial = state.normalizedCustomRange
        let menu = state.modernPanel.filterMenu
        menu.open(.time)
        menu.customDraft = initial
        try await rig.waitUntil { dateFields(in: rig).count == 2 }
        try await rig.settle()
        let fields = dateFields(in: rig)
        XCTAssertEqual(fields.count, 2)
        guard fields.count == 2 else { return }

        // 「2」, on the way to 2025, keeps the month and day.
        let half = year(2, of: initial.from)
        pick(half, in: fields[0])
        try await rig.settle()
        XCTAssertEqual(fields[0].dateValue, half)
        pick(year(2025, of: fields[0].dateValue), in: fields[0])
        try await rig.settle()
        XCTAssertEqual(menu.customDraft?.from, year(2025, of: initial.from))

        // Both fields write before the panel draws again.
        for field in fields { pick(half, in: field) }
        XCTAssertTrue(try XCTUnwrap(menu.customDraft) == (half, half))
        try await rig.settle()
        XCTAssertTrue(state.normalizedCustomRange == initial && state.timeRange == .oneDay, "A draft")

        try await rig.click(try modernApply(in: rig)) { state.timeRange == .custom }
        let earliest = state.customRangeLimits.lowerBound
        XCTAssertTrue(state.normalizedCustomRange == (earliest, earliest))
        XCTAssertEqual(state.timeRange, .custom)
        XCTAssertFalse(menu.isOpen)
    }

    /// A date field writes a digit a second after the key, or when it loses
    /// the focus, which a SwiftUI button does not take. 「应用」 right after the
    /// key still applies it. The panel is not `NSApp.keyWindow` here, nor when
    /// the menu bar item opens it.
    func testApplyTakesTheDigitJustTyped() async throws {
        let from = try XCTUnwrap(Formatters.dateFromDayKey("2025-11-17"))
        for style in [InterfaceStyle.classic, .modern] {
            let scene = style == .classic
                ? PanelScene(id: "typed-classic", showQuotaSection: false, recent: .init(range: .custom))
                : PanelScene(id: "typed-modern", recent: .init())
            let rig = try await PanelRig(scene, appearance: .dark)
            defer { rig.close() }
            let state = rig.state
            state.customRangeFrom = from
            state.customRangeTo = from
            state.interfaceStyle.select(style)
            if style == .modern {
                state.modernPanel.filterMenu.open(.time)
                state.modernPanel.filterMenu.customDraft = (from, from)
            }
            try await rig.waitUntil { dateFields(in: rig).first?.dateValue == from }
            try await rig.settle()
            let field = try XCTUnwrap(dateFields(in: rig).first)
            let button = try style == .classic ? classicApply(in: rig) : modernApply(in: rig)

            XCTAssertTrue(rig.panel.makeFirstResponder(field))
            try rig.press("1", keyCode: 18)
            try await rig.click(button) { state.normalizedCustomRange.from != from }
            // The field starts at its first part: the year, the month or the
            // day, as the system's language orders them.
            let typed = ["2023-01-01", "2025-01-17", "2025-11-01"].compactMap(Formatters.dateFromDayKey)
            XCTAssertTrue(typed.contains(state.normalizedCustomRange.from),
                          "\(style): \(state.normalizedCustomRange.from)")
        }
    }

    // MARK: - Classic card row

    private func classicCardRow(in root: NSView) throws -> NSScrollView {
        func scrollViews(_ view: NSView) -> [NSScrollView] {
            ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
        }
        return try XCTUnwrap(scrollViews(root).first {
            ($0.documentView?.frame.width ?? 0) > $0.contentSize.width + 1
        }, "The quota cards overflow horizontally")
    }

    func testClassicQuotaTabsFollowClicksAndManualScrolling() async throws {
        let providers: [ProviderRateLimit.Provider] = [.codex, .claudeCode, .grok, .cursor]
        let rig = try await PanelRig(PanelScene(id: "classic-tabs", subscriptions: providers, recent: .init()),
                                     appearance: .dark)
        defer { rig.close() }
        rig.state.interfaceStyle.select(.classic)
        try await rig.settle()

        let row = try classicCardRow(in: rig.host)
        let tabs = rig.controls { $0.width.near(30) && $0.height.near(30) }
        let cursor = try XCTUnwrap(tabs.dropFirst(3).first)
        let grok = try XCTUnwrap(tabs.dropFirst(2).first)
        let document = try XCTUnwrap(row.documentView)

        let rightEdge = document.bounds.width - row.contentSize.width
        // Drive the clip view directly so the regression also runs without a
        // display clock. AppKit posts didLiveScroll only for user input.
        func scroll(to x: CGFloat, userInitiated: Bool) async throws {
            row.contentView.scroll(to: NSPoint(x: x, y: 0))
            row.reflectScrolledClipView(row.contentView)
            XCTAssertEqual(row.documentVisibleRect.minX, x, accuracy: 0.5)
            if userInitiated {
                NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: row)
            }
            try await rig.settle()
        }

        try await rig.click(cursor) { rig.state.selectedQuotaTab == .cursor }
        try await scroll(to: rightEdge / 2, userInitiated: false)
        XCTAssertEqual(rig.state.selectedQuotaTab, .cursor)
        try await scroll(to: rightEdge, userInitiated: false)
        XCTAssertEqual(rig.state.selectedQuotaTab, .cursor)
        // These two tabs share the same final scroll position.
        try await rig.click(grok) { rig.state.selectedQuotaTab == .grok }
        XCTAssertEqual(rig.state.selectedQuotaTab, .grok)

        try await scroll(to: rightEdge / 2, userInitiated: true)
        XCTAssertEqual(rig.state.selectedQuotaTab, .claudeCode)
        try await scroll(to: rightEdge, userInitiated: true)
        XCTAssertEqual(rig.state.selectedQuotaTab, .cursor)
    }

    /// The native scroll view follows the window while the cards follow the
    /// classic palette. Neither appearance needs an extra scroller under the tabs.
    func testClassicCardRowHasNoScroller() async throws {
        let five: [ProviderRateLimit.Provider] = [.claudeCode, .codex, .antigravity, .cursor, .grok]
        // With the gate closed the window inherits its surroundings. Exercise
        // a light host there, where a palette taken from the host would be wrong.
        for (mode, gate) in [(AppearanceMode.dark, true), (.light, true), (.light, false)] {
            let fixture = PanelFixture(PanelScene(id: "classic-row", subscriptions: five, recent: .init()),
                                       appliesAppearance: gate)
            defer { fixture.tearDown() }
            fixture.state.interfaceStyle.select(.classic)
            fixture.state.appearance.select(mode)
            let appearance = fixture.state.appearance.windowOverride(for: .classicPanel)?.appKit?.name ?? .aqua
            try await fixture.prepare()
            let host = OffscreenHost(PanelRootView(layout: ModernPanelLayout())
                .environment(fixture.state).environmentObject(fixture.updater),
                size: CGSize(width: 520, height: 620), appearance: appearance)
            try await host.settle()
            try await host.settle()
            let row = try classicCardRow(in: host.host)
            XCTAssertEqual(row.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), appearance)
            let pixels = try XCTUnwrap(NSBitmapImageRep(data: host.png(scale: 1)))
            let panel = try XCTUnwrap(pixels.colorAt(x: 3, y: 10)?.usingColorSpace(.sRGB))
            XCTAssertTrue(gate && mode == .light ? panel.redComponent > 0.85 : panel.redComponent < 0.15)
            XCTAssertFalse(row.hasHorizontalScroller, "\(appearance.rawValue)")
            XCTAssertFalse(row.hasVerticalScroller)
        }
    }
}

@MainActor
private final class SizeBox { var frame: CGRect? }

private extension CGFloat {
    func near(_ value: CGFloat) -> Bool { abs(self - value) < 0.6 }
}

@MainActor
private final class QuitRecorder: NSObject, NSApplicationDelegate {
    var requests = 0

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        requests += 1
        return .terminateCancel
    }
}

/// A real panel window around `PanelRootView`, as `MenuBarController` builds
/// it, with the controller's resizing done by hand.
@MainActor
private final class PanelRig {
    struct Control {
        let view: NSView
        /// In the window, top-left origin.
        let frame: CGRect
        var width: CGFloat { frame.width }
        var height: CGFloat { frame.height }
        var minY: CGFloat { frame.minY }
    }

    let fixture: PanelFixture
    let panel: PopoverPanel
    let host: NSView
    let animator = PanelHeightAnimator()
    let now = Date()
    private let report = Report()
    private(set) var syncs = 0
    var state: AppState { fixture.state }
    var reportedHeight: CGFloat? { report.height }

    private final class Report { var height: CGFloat? }

    init(_ scene: PanelScene, appearance: AppearanceMode) async throws {
        _ = NSApplication.shared
        AppFonts.register(from: try XCTUnwrap(PanelTestResources.bundle))
        fixture = PanelFixture(scene, appliesAppearance: true)
        try await fixture.prepare()
        fixture.state.appearance.select(appearance)
        let report = report
        let root = PanelRootView(layout: ModernPanelLayout(), onModernHeightChange: { report.height = $0 },
                                 onClassicHeightChange: { report.height = $0 ?? PopoverPanelSize.classicHeight })
            .environment(fixture.state)
            .environmentObject(fixture.updater)
        let hosting = NSHostingView(rootView: root)
        hosting.translatesAutoresizingMaskIntoConstraints = false
        hosting.sizingOptions = [.minSize, .maxSize]
        host = hosting
        panel = PopoverPanel(contentRect: NSRect(x: -20_000, y: -20_000, width: 520, height: 620),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.appearance = fixture.state.appearance.windowOverride(for: .modernPanel)?.appKit
        let content = try XCTUnwrap(panel.contentView)
        content.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: content.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        content.wantsLayer = true
        if let layer = content.layer { PopoverPanelResize.setAnchorPoint(CGPoint(x: 1, y: 1), for: layer) }
        fixture.state.runSync = { [weak self] in
            self?.syncs += 1
            return (.failure(.timeout), nil)
        }
        hosting.layoutSubtreeIfNeeded()
        // Ordered in far off every screen: events need a window on the
        // window server's list; nothing is shown.
        panel.orderFrontRegardless()
        try await followReportedHeight()
        // The controls are found by SwiftUI's key-view proxies (present with
        // or without keyboard navigation on macOS 27); a system without them
        // cannot run these checks.
        if controls({ _ in true }).isEmpty {
            close()
            throw XCTSkip("SwiftUI exposes no key-view proxies for the panel's controls here")
        }
    }

    func close() {
        animator.stop()
        panel.orderOut(nil)
        fixture.tearDown()
    }

    func settle() async throws {
        for _ in 0..<3 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    /// Lays out until `condition` holds or `deadline` passes (a busy machine
    /// may take a while; the assertion that follows reports a miss).
    func waitUntil(_ condition: () -> Bool, deadline: Duration = .seconds(10)) async throws {
        let end = ContinuousClock.now + deadline
        while !condition(), ContinuousClock.now < end {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// What `MenuBarController` does with a height report when nothing animates.
    func followReportedHeight() async throws {
        try await settle()
        let height = try XCTUnwrap(report.height)
        animator.apply(panel, size: NSSize(width: 520, height: height), disclosureStart: nil, canAnimate: false,
                       cap: .infinity)
        try await settle()
    }

    /// SwiftUI's focusable controls each have an AppKit key-view proxy over
    /// their frame; sorted top to bottom, then left to right.
    func controls(_ matching: (Control) -> Bool) -> [Control] {
        func proxies(_ view: NSView) -> [NSView] {
            (String(describing: type(of: view)).contains("KeyViewProxy") ? [view] : []) + view.subviews.flatMap(proxies)
        }
        let height = host.bounds.height
        return proxies(host).map { view in
            let rect = view.convert(view.bounds, to: nil)
            return Control(view: view, frame: CGRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height))
        }
        .filter(matching)
        .sorted { $0.frame.minY.near($1.frame.minY) ? $0.frame.minX < $1.frame.minX : $0.frame.minY < $1.frame.minY }
    }

    func isInScroll(_ view: NSView) -> Bool {
        var ancestor = view.superview
        while let current = ancestor {
            if current is NSScrollView || current is NSClipView { return true }
            ancestor = current.superview
        }
        return false
    }

    func center(_ control: Control) -> NSPoint {
        control.view.convert(NSPoint(x: control.view.bounds.midX, y: control.view.bounds.midY), to: nil)
    }

    func click(_ control: Control, until effect: () -> Bool) async throws {
        try await click(at: center(control), until: effect)
    }

    /// Target the window directly. In a background login its window number
    /// can be zero, so NSApp cannot look up the destination for a synthetic event.
    func click(at point: NSPoint, until effect: () -> Bool = { true }) async throws {
        try sendClick(at: point)
        try await settle()
        try await waitUntil(effect)
    }

    /// A key press for the panel's first responder, in the same turn.
    func press(_ character: String, keyCode: UInt16) throws {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            panel.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, characters: character,
                charactersIgnoringModifiers: character, isARepeat: false, keyCode: keyCode)))
        }
    }

    /// Clicks a disclosure and returns the instant it noted and the height
    /// reported for it, in the same turn: no wall-clock time enters what the
    /// tests then do with the window.
    func clickDisclosure(_ control: Control) throws -> (start: CFTimeInterval, target: CGFloat) {
        try sendClick(at: center(control))
        host.layoutSubtreeIfNeeded()
        let start = try XCTUnwrap(state.modernPanel.disclosureStartedAt, "The disclosure noted its start")
        XCTAssertEqual(state.modernPanel.takeDisclosureStart(now: start), start)
        return (start, try XCTUnwrap(report.height))
    }

    private func sendClick(at point: NSPoint) throws {
        try send(.leftMouseDown, at: point)
        try send(.leftMouseUp, at: point)
    }

    private func send(_ type: NSEvent.EventType, at point: NSPoint) throws {
        panel.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                         timestamp: ProcessInfo.processInfo.systemUptime,
                                                         windowNumber: panel.windowNumber, context: nil, eventNumber: 0,
                                                         clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
    }

    /// Mouse down, compare the control's pixels, mouse up.
    func pressChangesPixels(_ control: Control) async throws -> Bool {
        let rect = control.view.convert(control.view.bounds, to: host).insetBy(dx: -2, dy: -2)
        func pixels() throws -> Data? {
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: rect))
            host.cacheDisplay(in: rect, to: rep)
            return rep.tiffRepresentation
        }
        let before = try pixels()
        let point = center(control)
        try send(.leftMouseDown, at: point)
        try await settle()
        var pressed = try pixels()
        let end = ContinuousClock.now + .seconds(10)
        while pressed == before, ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(20))
            pressed = try pixels()
        }
        try send(.leftMouseUp, at: point)
        try await settle()
        return before != pressed
    }

    var footerControls: [Control] {
        controls { !isInScroll($0.view) && $0.frame.midY > host.bounds.height - 38 }
            .sorted { $0.frame.minX < $1.frame.minX }
    }

    /// The footer's distance from the window's bottom edge.
    func footerGap() -> CGFloat? {
        footerControls.last.map { host.bounds.height - $0.frame.maxY }
    }

    /// Click a disclosure, then step the window as the controller would on
    /// each display frame.
    func checkDisclosure(_ control: Control, opens: Bool) async throws {
        let restingGap = try XCTUnwrap(footerGap())
        let top = panel.frame.maxY
        let before = panel.frame.height
        let (start, target) = try clickDisclosure(control)
        XCTAssertNotEqual(target, before, "The disclosure changes the reported height")
        // The controller applies the reported height on a later turn. Frames are timed from the click.
        animator.apply(panel, size: NSSize(width: 520, height: target), disclosureStart: start, canAnimate: true,
                       cap: .infinity, now: start + 0.02, drivesItself: false)
        XCTAssertTrue(animator.isRunning)
        let spring = ModernPanelMotion.disclosure
        for time in [0.03, 0.08] {
            animator.step(at: start + time)
            host.layoutSubtreeIfNeeded()
            let height = panel.frame.height
            XCTAssertTrue(opens ? (before < height && height < target) : (target < height && height < before),
                          "At \(time) s the window is between \(before) and \(target): \(height)")
            XCTAssertEqual(Double(height), Double(before) + spring.value(target: Double(target - before), time: time),
                           accuracy: 1)
            XCTAssertEqual(panel.frame.maxY, top)
            XCTAssertEqual(try XCTUnwrap(footerGap()), restingGap, accuracy: 0.5, "Footer on the bottom edge at \(time) s")
        }
        animator.step(at: start + spring.settlingDuration)
        XCTAssertFalse(animator.isRunning)
        XCTAssertEqual(panel.frame.height, target)
        try await settle()
        XCTAssertEqual(try XCTUnwrap(footerGap()), restingGap, accuracy: 0.5)
    }
}
