import AppKit
import SwiftUI
import Testing
@testable import VibeUsage

/// Fixture-only classic panels in a 520 × 620 window matching each appearance.
struct ClassicPanelSnapshotTests {
    private enum Scene: String, CaseIterable {
        case normal = "01-四个订阅-24H"
        case scrolled = "02-八个订阅-横滑到底"
        case quotaFailure = "03-订阅需登录和读取失败"
        case unlinked = "04-未登录"
        case filter = "05-工具筛选菜单"
        case cost = "06-费用趋势"
        case syncing = "07-同步中"
        case syncError = "08-同步出错"
        case distributions = "09-分布图"
        case customDates = "10-自定义日期"
        case trendTooltip = "11-趋势提示框"

        var panel: PanelScene {
            var panel = PanelScene(id: rawValue, lastSyncMinutesAgo: nil, recent: .init(), styleRollout: .released)
            switch self {
            case .scrolled: panel.subscriptions = ProviderRateLimit.Provider.allCases
            case .quotaFailure:
                panel.subscriptions = [.claudeCode, .cursor]
                panel.quotas = .dots
            case .unlinked: panel.linked = false
            case .syncing: panel.syncStatus = .syncing
            case .syncError: panel.syncStatus = .error("同步出错：连接超时")
            case .customDates: panel.recent?.range = .custom
            default: break
            }
            return panel
        }
    }

    /// Render the two palettes side by side to catch a card ignoring its environment.
    @Test @MainActor func cardsTakeTheirOwnPalette() async throws {
        let fixture = PanelFixture(Scene.normal.panel)
        defer { fixture.tearDown() }
        let snapshot = try #require(fixture.state.rateLimits.first)
        let sample = ClassicPalette.light
        let cards = HStack(spacing: 0) {
            ProviderCard(snapshot: snapshot).frame(width: 240).environment(\.classicPalette, .dark)
            ProviderCard(snapshot: snapshot).frame(width: 240).environment(\.classicPalette, sample)
            sample.card.frame(width: 12)
        }
        .environment(fixture.state)
        .environmentObject(fixture.updater)
        let host = OffscreenHost(cards, size: CGSize(width: 492, height: 120))
        try await host.settle()
        let pixels = try #require(NSBitmapImageRep(data: host.png(scale: 2)))
        // Just inside each card's leading padding, clear of text and meters.
        let dark = try #require(pixels.colorAt(x: 12, y: 120))
        let custom = try #require(pixels.colorAt(x: 492, y: 120))
        // Compare with the reference painted into the same device RGB bitmap.
        let swatch = try #require(pixels.colorAt(x: 972, y: 120))
        #expect(custom == swatch)
        #expect(dark != swatch)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VIBE_USAGE_RENDER_CLASSIC"] == "1"))
    @MainActor func renderScenes() async throws {
        let environment = ProcessInfo.processInfo.environment
        let directory = URL(fileURLWithPath: environment["VIBE_USAGE_SNAPSHOT_DIR"] ?? ".build/screenshots/classic",
                            isDirectory: true)
        try await renderScenes(appearance: .dark, to: directory)
        if environment["VIBE_USAGE_RENDER_CLASSIC_LIGHT"] == "1" {
            try await renderScenes(appearance: .light, to: directory.appendingPathComponent("浅色", isDirectory: true))
        }
    }

    @MainActor private func renderScenes(appearance: ResolvedAppearance, to directory: URL) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for scene in Scene.allCases {
            let fixture = PanelFixture(scene.panel)
            defer { fixture.tearDown() }
            try #require(fixture.state.interfaceStyle.current == .classic)
            try await fixture.prepare()
            if scene == .cost { fixture.state.chartMode = .cost }
            fixture.state.selectQuotaTab(scene.panel.subscriptions[0])
            let view = PopoverView(initiallyOpenFilter: scene == .filter ? .source : nil,
                                   initiallyHoveredBar: scene == .trendTooltip ? 8 : nil)
                .environment(\.classicPalette, appearance == .light ? .light : .dark)
                .environment(fixture.state)
                .environmentObject(fixture.updater)
            let host = OffscreenHost(view, size: CGSize(width: 520, height: 620),
                                     appearance: appearance == .light ? .aqua : .darkAqua)
            try await host.settle()
            if scene == .customDates {
                let fields = host.dateFields
                #expect(fields.count == 2)
                for field in fields {
                    #expect(field.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == appearance.appKit?.name)
                }
            }
            if scene == .scrolled {
                // Use the real clip view and the same notification as a horizontal swipe.
                func cardRow(in view: NSView) -> NSScrollView? {
                    if let row = view as? NSScrollView,
                       let width = row.documentView?.bounds.width, width > row.contentSize.width + 1 { return row }
                    return view.subviews.lazy.compactMap { cardRow(in: $0) }.first
                }
                let row = try #require(cardRow(in: host.host))
                let document = try #require(row.documentView)
                row.contentView.scroll(to: NSPoint(x: document.bounds.maxX - row.contentSize.width, y: 0))
                row.reflectScrolledClipView(row.contentView)
                NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: row)
                try #require(fixture.state.selectedQuotaTab == scene.panel.subscriptions.last)
            }
            if scene == .distributions { host.scrollToEnd() }
            try await host.settle()
            try host.png(scale: 2).write(to: directory.appendingPathComponent(scene.rawValue + ".png"))
        }
    }
}
