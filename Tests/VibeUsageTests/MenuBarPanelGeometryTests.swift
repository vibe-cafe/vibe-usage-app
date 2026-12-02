import AppKit
import Testing
@testable import VibeUsage

struct MenuBarPanelGeometryTests {
    @Test func statusItemActivatesOnlyWhenAnotherWindowWouldObscureThePanel() {
        #expect(!DashboardOpenRequest.statusItemClickRequiresActivation(dashboardIsUnobstructed: true))
        #expect(DashboardOpenRequest.statusItemClickRequiresActivation(dashboardIsUnobstructed: false))
    }

    @Test func explicitReopenWorksWithTheDockIconHidden() {
        #expect(DashboardOpenRequest.reopen.canPresent(showInDock: false, policy: .accessory, unobstructed: true))
        #expect(!DashboardOpenRequest.activation.canPresent(showInDock: false, policy: .accessory, unobstructed: true))
        #expect(DashboardOpenRequest.activation.canPresent(showInDock: true, policy: .regular, unobstructed: true))
        for request in [DashboardOpenRequest.activation, .reopen] {
            #expect(!request.canPresent(showInDock: true, policy: .regular, unobstructed: false))
        }
    }

    @Test func positionsAnUnanchoredReopenOnThePointersDisplay() throws {
        let external = NSRect(x: 0, y: 0, width: 2_560, height: 1_080)
        let builtIn = NSRect(x: -1_352, y: 0, width: 1_352, height: 878)
        let visible = NSRect(x: builtIn.minX, y: 60, width: 1_352, height: 789.5)
        let screens: [MenuBarPanelGeometry.Screen] = [(external, external), (builtIn, visible)]
        let pointer = NSPoint(x: -200, y: 33)
        let stale = NSRect(x: 3_000, y: 1_080, width: 80, height: 22)
        for frame in [nil, stale, NSRect.zero] {
            let placement = try #require(MenuBarPanelGeometry.placement(buttonFrame: frame, screens: screens, pointer: pointer))
            #expect(placement.visibleFrame == visible)
            let size = NSSize(width: 520, height: 548)
            let top = MenuBarPanelGeometry.topLeftPoint(anchorFrame: placement.anchor, panelSize: size,
                                                        visibleFrame: visible, topGap: 6, edgeInset: 8)
            #expect(top == NSPoint(x: visible.maxX - 8 - size.width, y: visible.maxY - 6))
        }
        // A real status button on the other screen still wins over the pointer.
        let button = NSRect(x: 1_600, y: 1_058, width: 80, height: 22)
        let anchored = try #require(MenuBarPanelGeometry.placement(buttonFrame: button, screens: screens, pointer: pointer))
        #expect(anchored.anchor == button)
        #expect(anchored.visibleFrame == external)
    }

    @Test func rightAlignsPanelBelowStatusItem() {
        let point = MenuBarPanelGeometry.topLeftPoint(
            anchorFrame: NSRect(x: 1_300, y: 877, width: 24, height: 23),
            panelSize: NSSize(width: 520, height: 620),
            visibleFrame: NSRect(x: 0, y: 0, width: 1_440, height: 877),
            topGap: 6,
            edgeInset: 8
        )

        #expect(point.x == 804)
        #expect(point.y == 871)
    }

    @Test func clampsPanelToLeftEdgeOfSecondaryDisplay() {
        let point = MenuBarPanelGeometry.topLeftPoint(
            anchorFrame: NSRect(x: -1_910, y: 1_057, width: 24, height: 23),
            panelSize: NSSize(width: 520, height: 620),
            visibleFrame: NSRect(x: -1_920, y: 0, width: 1_920, height: 1_057),
            topGap: 6,
            edgeInset: 8
        )

        #expect(point.x == -1_912)
        #expect(point.y == 1_051)
    }

    @Test func keepsPanelInsideShortVisibleFrame() {
        let point = MenuBarPanelGeometry.topLeftPoint(
            anchorFrame: NSRect(x: 990, y: 700, width: 24, height: 23),
            panelSize: NSSize(width: 520, height: 620),
            visibleFrame: NSRect(x: 0, y: 90, width: 1_000, height: 610),
            topGap: 6,
            edgeInset: 8
        )

        #expect(point.x == 472)
        #expect(point.y == 700)
    }
}

// MARK: - Popover dismissal trigger

extension MenuBarPanelGeometryTests {
    /// The popover closes when focus lands on another application. Our own
    /// activation is the "user came back" direction, and an unknown bundle id
    /// is not evidence of a switch — the regression this pins: the app used to
    /// dismiss on `applicationWillResignActive`, which also fires when our own
    /// Settings window closes and flips the activation policy.
    @Test
    func popoverDismissesOnlyForAnotherApplication() {
        #expect(MenuBarController.shouldDismissPopover(
            forActivatedBundleID: "com.apple.finder",
            ownBundleID: "ai.vibecafe.vibe-usage"
        ))
        #expect(MenuBarController.shouldDismissPopover(
            forActivatedBundleID: "ai.vibecafe.vibe-usage",
            ownBundleID: "ai.vibecafe.vibe-usage"
        ) == false)
        #expect(MenuBarController.shouldDismissPopover(
            forActivatedBundleID: nil,
            ownBundleID: "ai.vibecafe.vibe-usage"
        ) == false)
    }
}
