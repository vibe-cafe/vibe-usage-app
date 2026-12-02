import AppKit
import Sparkle
import SwiftUI
import Testing
@testable import VibeUsage

/// Off-screen renderer for the new panel. Each scene is fixed data named after
/// the finalized design's id (`VibeUsage界面改版/深色/131-首屏.png` etc.); the
/// output is the real `ModernPanelView` with the bundled fonts and the app's
/// own icons, at 2×, on the design board's background so it can sit next to
/// the design screenshot. Visual tickets add their scenes to `scenes`.
///
/// Opt-in, skipped by default and in CI:
///
///     VIBE_USAGE_RENDER_PANEL=1 swift test --scratch-path .build --filter PanelSnapshotTests
///
/// `VIBE_USAGE_RENDER_SCENES=131a,136f` renders only those ids;
/// `VIBE_USAGE_SNAPSHOT_DIR` overrides the output directory
/// (default `.build/screenshots/panel/` in this checkout).
///
/// Nothing real is read: isolated preferences, a fixture config that is never
/// written, no quota coordinator, no sync.
struct PanelSnapshotTests {
    @Test(.enabled(if: PanelSnapshot.isEnabled))
    @MainActor func quotaSectionResizesAnOpenPanel() async throws {
        let fixture = PanelFixture(PanelScene(id: "quota-section-toggle", title: "订阅配额开关"))
        defer { fixture.tearDown() }
        let height = HeightBox()
        let panel = PanelRootView(layout: ModernPanelLayout()) { height.value = $0 }
            .environment(fixture.state)
            .environmentObject(fixture.updater)
        let host = OffscreenHost(panel, size: CGSize(width: ModernTheme.panelWidth, height: 620))

        for (visible, expectedHeight) in [(true, CGFloat(548)), (false, 290), (true, 548)] {
            fixture.state.showQuotaSection = visible
            for _ in 0..<40 where height.value != expectedHeight {
                try await host.settle()
            }
            #expect(height.value == expectedHeight)
        }
    }

    /// The panel keeps its SwiftUI host after orderOut, including any busy
    /// indicators. Compare frames from the same host before and after hiding it.
    @Test(.enabled(if: PanelSnapshot.isEnabled))
    @MainActor func hiddenLoadingIndicatorsKeepTheSameFrame() async throws {
        let fixture = PanelFixture(PanelScene(id: "hidden-sync", title: "同步中", syncStatus: .syncing))
        defer { fixture.tearDown() }
        let state = fixture.state
        state.rateLimitPanelVisibilityChanged(visible: true)
        let indicators = HStack {
            ModernSyncButton()
            ModernRingSpinner()
        }.environment(state)
        let host = OffscreenHost(indicators, size: CGSize(width: 180, height: 40))
        try await host.settle()
        let visible = try host.png(scale: 2)
        try await host.settle()
        #expect(try host.png(scale: 2) != visible, "Loading indicators animate while visible")

        state.rateLimitPanelVisibilityChanged(visible: false)
        try await host.settle()
        let hidden = try host.png(scale: 2)
        try await host.settle()
        #expect(try host.png(scale: 2) == hidden)

        state.rateLimitPanelVisibilityChanged(visible: true)
        try await host.settle()
        let reopened = try host.png(scale: 2)
        try await host.settle()
        #expect(try host.png(scale: 2) != reopened, "Loading indicators resume after reopening")
    }

    /// One host switches between all five quick periods, including a final slot at zero.
    @Test(.enabled(if: PanelSnapshot.isEnabled))
    @MainActor func endDotCoversTheCurveEndpointWhenSwitchingPeriods() async throws {
        _ = NSApplication.shared
        let now = RecentUsageFixtures.now
        let domain = TestPreferences.makeDomain("ChartEnd")
        defer { TestPreferences.remove(domain) }
        let config = VibeUsageConfig(apiKey: "fixture", apiUrl: "https://example.test")
        let state = AppState(
            initialConfig: config, loadConfig: { config },
            usageFetcher: { _, _, range in
                let response = RecentUsageFixtures.response(for: range, empty: false)
                guard range == .days(30) else { return response }
                // Reproduce the report: a steep final descent to an idle day.
                let today = Calendar.current.startOfDay(for: now)
                return UsageResponse(buckets: response.buckets.filter { ($0.date ?? now) < today },
                                     hasAnyData: true, names: response.names)
            },
            activityFetcher: { _, _, range, _, hourly in
                RecentUsageFixtures.activity(for: range, hourly: hourly, empty: false)
            },
            quotaDefaults: UserDefaults(suiteName: domain)!,
            interfaceStyle: InterfaceStylePreference(domain: domain, rollout: .externalTest)
        )
        let periods: [TimeRange] = [.today, .oneDay, .sevenDays, .thirtyDays, .ninetyDays]
        for period in periods {
            state.timeRange = period
            await state.fetchUsageData()
        }
        let width: CGFloat = 464
        let margin: CGFloat = 8
        let content = ModernRecentUsageBody()
            .environment(state)
            .environment(\.recentUsagePreview, RecentUsagePreview(now: now))
            .frame(width: width)
            .padding(margin)
            .background(Color.black)
        let host = OffscreenHost(content, size: CGSize(width: width + 2 * margin,
                                                       height: ModernTheme.cardBodyHeight + 2 * margin))
        let directory = PanelSnapshot.outputDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try await host.settle()
        for period in periods {
            state.selectUsagePeriod(period)
            try await host.settle()
            let snapshot = try #require(state.usageDisplaySnapshot(filters: .init(), now: now))
            let last = try #require(snapshot.series.last)
            let endY = RecentUsagePlotLayout.y(last.amount.cost, peak: snapshot.peakCost,
                                               height: RecentUsagePlotLayout.curveHeight)
            // 2× pixels in the host. Both halves of the 6 pt dot surround the
            // final Bézier point, including the half outside the plot bounds.
            let x = Int((margin + width) * 2)
            let y = Int((margin + endY) * 2)
            let frame = try #require(NSBitmapImageRep(data: host.png(scale: 2)))
            let rect = CGRect(x: x - 52, y: y - 46, width: 66, height: 64)
            let crop = try #require(frame.cgImage?.cropping(to: rect))
            let png = try #require(NSBitmapImageRep(cgImage: crop).representation(using: .png, properties: [:]))
            let name = period == .oneDay ? "24H" : period.rawValue
            try png.write(to: directory.appendingPathComponent("\(name)-switch.png"))
            for dx in [-3, 3] {
                let color = try #require(frame.colorAt(x: x + dx, y: y)?.usingColorSpace(.deviceRGB))
                #expect(color.redComponent > 0.8, "\(period) at endpoint + \(dx) px")
            }
        }
    }

    @Test(.enabled(if: PanelSnapshot.isEnabled))
    @MainActor func renderScenes() async throws {
        let bundle = try #require(PanelTestResources.bundle)
        #expect(AppFonts.register(from: bundle) == AppFonts.fileNames)
        let directory = PanelSnapshot.outputDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let wanted = ProcessInfo.processInfo.environment["VIBE_USAGE_RENDER_SCENES"]
            .map { Set($0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }) }
        for scene in PanelScene.scenes where wanted?.contains(scene.id) ?? true {
            let fixture = PanelFixture(scene)
            defer { fixture.tearDown() }
            try await fixture.prepare()
            let png = try await PanelSnapshot.render(fixture: fixture, maxHeight: scene.maxHeight,
                                                     scrolledToEnd: scene.scrolledToEnd)
            let url = directory.appendingPathComponent("\(scene.id).png")
            try png.write(to: url)
            print("[panel-snapshot] \(scene.id) \(scene.title) → \(url.path)")
        }
    }

    @Test(.enabled(if: PanelSnapshot.isEnabled))
    @MainActor func renderCostPeriodSwitch() async throws {
        let bundle = try #require(PanelTestResources.bundle)
        AppFonts.register(from: bundle)
        let directory = PanelSnapshot.outputDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let fixture = PanelFixture(PanelScene(id: "154", title: "费用：30D → 今天",
                                                  recent: .init(range: .thirtyDays, thirtyDaySpend: 125)))
            defer { fixture.tearDown() }
            try await fixture.prepare()
            let frames = try await PanelSnapshot.renderCostPeriodSwitch(fixture: fixture, appearance: appearance)
            try frames.before.write(to: directory.appendingPathComponent("154-\(name)-before.png"))
            try frames.after.write(to: directory.appendingPathComponent("154-\(name)-after.png"))
        }
    }

    /// One hosting view, as in the app: switching the style in memory swaps
    /// the panel without rebuilding the window.
    @Test(.enabled(if: PanelSnapshot.isEnabled))
    @MainActor func renderStyleSwitch() async throws {
        let bundle = try #require(PanelTestResources.bundle)
        AppFonts.register(from: bundle)
        let directory = PanelSnapshot.outputDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fixture = PanelFixture(PanelScene(id: "switch", title: "切换样式"))
        defer { fixture.tearDown() }
        let root = PanelRootView(layout: ModernPanelLayout())
            .environment(fixture.state)
            .environmentObject(fixture.updater)
        let host = OffscreenHost(root, size: CGSize(width: ModernTheme.panelWidth, height: 620))
        try await host.settle()
        let modern = try host.png(scale: 1)
        fixture.state.interfaceStyle.select(.classic)
        try await host.settle()
        let classic = try host.png(scale: 1)
        #expect(modern != classic)
        try modern.write(to: directory.appendingPathComponent("switch-modern.png"))
        try classic.write(to: directory.appendingPathComponent("switch-classic.png"))
    }

    @Test(.enabled(if: PanelSnapshot.isEnabled))
    @MainActor func renderQuotaDisplayModes() async throws {
        let bundle = try #require(PanelTestResources.bundle)
        AppFonts.register(from: bundle)
        let directory = PanelSnapshot.outputDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fixture = PanelFixture(PanelScene(id: "quota-mode", title: "订阅额度显示",
                                              subscriptions: [.codex, .claudeCode], selected: .codex,
                                              recent: .init()))
        defer { fixture.tearDown() }
        try await fixture.prepare()
        let codex = try #require(fixture.state.rateLimits.firstIndex { $0.provider == .codex })
        fixture.state.rateLimits[codex].fiveHour?.utilization = 99.5
        for style in [InterfaceStyle.modern, .classic] {
            fixture.state.interfaceStyle.select(style)
            for mode in QuotaDisplayMode.allCases {
                fixture.state.interfaceStyle.quotaDisplayMode = mode
                let png: Data
                if style == .modern {
                    png = try await PanelSnapshot.render(fixture: fixture, maxHeight: .infinity)
                } else {
                    let host = OffscreenHost(PanelRootView(layout: ModernPanelLayout())
                        .environment(fixture.state).environmentObject(fixture.updater),
                        size: CGSize(width: ModernTheme.panelWidth, height: 620))
                    try await host.settle()
                    png = try host.png(scale: 2)
                }
                try png.write(to: directory.appendingPathComponent("quota-\(style.rawValue)-\(mode.rawValue).png"))
            }
        }
    }

    /// The round buttons alone, enlarged, to judge the provider marks next to
    /// the design (133a): every product unselected, then selected, at 2× and
    /// 3× (`buttons-2x.png`, `buttons-3x.png`).
    @Test(.enabled(if: PanelSnapshot.isEnabled))
    @MainActor func renderRoundButtons() async throws {
        let bundle = try #require(PanelTestResources.bundle)
        AppFonts.register(from: bundle)
        let directory = PanelSnapshot.outputDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let order: [(ProviderRateLimit.Provider, Double)] = [
            (.claudeCode, 31), (.codex, 12), (.cursor, 41), (.grok, 88),
            (.antigravity, 9), (.kimiCode, 40), (.opencodeGo, 22), (.zCode, 72),
        ]
        let rows = VStack(alignment: .leading, spacing: 10) {
            ForEach([false, true], id: \.self) { selected in
                HStack(spacing: 6) {
                    ForEach(order, id: \.0) { provider, remaining in
                        ModernRoundButtonFace(provider: provider, percent: remaining, isExhausted: false,
                                              isSelected: selected, showsDot: false)
                    }
                }
            }
        }
        .padding(12)
        .background(ModernTheme.panel)
        let size = CGSize(width: 24 + 8 * ModernRoundButtonFace.size + 7 * 6, height: 24 + 2 * ModernRoundButtonFace.size + 10)
        let host = OffscreenHost(rows, size: size)
        try await host.settle()
        for scale in [2, 3] {
            try host.png(scale: CGFloat(scale)).write(to: directory.appendingPathComponent("buttons-\(scale)x.png"))
        }
    }

    /// Crops of the details cards (135d, the faded figures of 134r): states
    /// held inside the view, which a whole-panel scene cannot set.
    @Test(.enabled(if: PanelSnapshot.isEnabled))
    @MainActor func renderDetailCrops() async throws {
        let bundle = try #require(PanelTestResources.bundle)
        AppFonts.register(from: bundle)
        let directory = PanelSnapshot.outputDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        struct Crop {
            let id: String
            let usage: PanelUsage
            var open: UsageRanking.Dimension?
            var faded = false
            var metrics: [UsageRanking.Dimension: MetricMode] = [:]
            /// The height of a scrolling area around the grid (a short screen).
            var viewport: CGFloat?
        }
        let allCost: [UsageRanking.Dimension: MetricMode] = [.model: .cost, .terminal: .cost, .tool: .cost]
        let crops = [
            Crop(id: "135d", usage: .today, open: .model),
            Crop(id: "135d-viewport", usage: .today, open: .model, viewport: 252),
            Crop(id: "135d-up", usage: .many, open: .tool),
            Crop(id: "135d-scroll", usage: .many, open: .model),
            Crop(id: "135-faded", usage: .today, faded: true),
            // Large spends in the rings' centers and the rows.
            Crop(id: "135-cost-5", usage: .spend(71_711.27), metrics: allCost),
            Crop(id: "135-cost-6", usage: .spend(123_456.78), metrics: allCost),
            Crop(id: "135-cost-7", usage: .spend(1_234_567.89), metrics: allCost),
            Crop(id: "135-cost-empty", usage: PanelUsage.none, metrics: allCost),
        ]
        let wanted = ProcessInfo.processInfo.environment["VIBE_USAGE_RENDER_SCENES"]
            .map { Set($0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }) }
        for crop in crops where wanted?.contains(crop.id) ?? true {
            let fixture = PanelFixture(PanelScene(id: crop.id, title: crop.id, usage: crop.usage, metrics: crop.metrics))
            defer { fixture.tearDown() }
            try await fixture.prepare()
            // A new period whose response has not come back yet.
            var fade: (@MainActor (AppState) -> Void)?
            if crop.faded {
                fade = { state in
                    state.timeRange = .sevenDays
                    state.isLoadingData = true
                }
            }
            let png = try await PanelSnapshot.renderDetails(fixture: fixture, openRemainder: crop.open,
                                                            viewport: crop.viewport, change: fade)
            let url = directory.appendingPathComponent("\(crop.id).png")
            try png.write(to: url)
            print("[panel-snapshot] \(crop.id) → \(url.path)")
        }
    }

    /// The classic panel without a linked account, at its 520 × 620 size,
    /// in the three sign-in steps it shares with the new panel.
    @Test(.enabled(if: PanelSnapshot.isEnabled))
    @MainActor func renderClassicSignIn() async throws {
        let bundle = try #require(PanelTestResources.bundle)
        AppFonts.register(from: bundle)
        let directory = PanelSnapshot.outputDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for step in [PanelScene.SignIn.idle, .waiting, .failed] {
            let fixture = PanelFixture(PanelScene(id: "classic-signin", title: "经典：没登录", linked: false, signIn: step))
            defer { fixture.tearDown() }
            fixture.state.interfaceStyle.select(.classic)
            try await fixture.prepare()
            let host = OffscreenHost(
                PanelRootView(layout: ModernPanelLayout())
                    .environment(fixture.state)
                    .environmentObject(fixture.updater),
                size: CGSize(width: ModernTheme.panelWidth, height: 620)
            )
            try await host.settle()
            try await host.settle()
            try host.png(scale: 2).write(to: directory.appendingPathComponent("classic-signin-\(step).png"))
        }
    }
}

/// One rendered state of the panel.
struct PanelScene {
    let id: String
    let title: String
    /// Enabled subscriptions, in Settings order (131a: Claude, Codex, Cursor, Grok).
    var subscriptions: [ProviderRateLimit.Provider] = [.claudeCode, .codex, .cursor, .grok]
    var showQuotaSection = true
    var linked = true
    var syncStatus: SyncStatus = .idle
    /// Minutes since the last successful sync; nil = never synced.
    var lastSyncMinutesAgo: Double? = 26.5
    var selected: ProviderRateLimit.Provider?
    var expanded = false
    var hasUpdate = false
    var refreshing: Set<ProviderRateLimit.Provider> = []
    /// The screen's limit; finite values show the scrolling middle.
    var maxHeight: CGFloat = .infinity
    /// The device sign-in's step (unlinked scenes).
    var signIn: SignIn = .idle
    /// Usage the fixture server answers with; nil = never asked (no figures).
    var usage: PanelUsage?
    var timeRange: TimeRange = .today
    var filters: FilterState = .init()
    /// Token / 费用 of the details cards; unset ones are Token.
    var metrics: [UsageRanking.Dimension: MetricMode] = [:]
    /// The first usage read is still on its way.
    var loading = false
    /// The usage read failed (no figures for the period).
    var failedRead = false
    /// Drawn with the scrolling middle at its end (`maxHeight` scenes).
    var scrolledToEnd = false
    /// 近期消耗's data, period, filters, units and forced hover (134 scenes,
    /// `RecentUsageFixtures`); nil for the other scenes.
    var recent: RecentUsageScene?
    /// The quota readings on screen.
    var quotas: PanelQuotas = .design
    /// 订阅配额 hover and fold states the renderer cannot reach with a pointer.
    var quotaPreview = ModernQuotaPreview()
    /// The interface-style rollout of the scene's own preference domain.
    /// `.released` makes it an upgrade (the fixture writes the old app's
    /// quota keys first): classic, with the classic banner pending (#113).
    var styleRollout: InterfaceStylePreference.Rollout = .externalTest

    enum SignIn: String {
        /// 「登录并链接数据」.
        case idle
        /// Asked the server for a code, no answer yet.
        case asking
        /// Code shown, waiting for the browser.
        case waiting
        /// The code expired.
        case failed
    }

    static let scenes: [PanelScene] = shell + quota + quotaStates

    /// The shell (#122): header, footer, sign-in, overflow; 展开详情 (135)
    /// and 近期消耗 (134).
    static let shell: [PanelScene] = [
        PanelScene(id: "136b", title: "顶栏：发现更新", hasUpdate: true),
        PanelScene(id: "136e", title: "底栏：同步中", syncStatus: .syncing),
        PanelScene(id: "136f", title: "底栏：同步出错", syncStatus: .error("同步失败: 连不上服务器")),
        PanelScene(id: "136f-long", title: "底栏：同步出错，原因很长时只截断原因", syncStatus: .error(
            "同步失败: 本地同步工具读取历史记录时崩溃（RangeError: Invalid string length）。请更新 @vibe-cafe/vibe-usage 后重试"
        )),
        PanelScene(id: "136g", title: "底栏：还没同步过", lastSyncMinutesAgo: nil),
        PanelScene(id: "136i", title: "展开以后：收起详情", expanded: true, usage: .today),
        PanelScene(id: "quota-section-hidden", title: "隐藏订阅配额：只显示近期消耗", showQuotaSection: false, recent: .init()),
        PanelScene(id: "136j", title: "没登录：近期消耗换成登录，底栏只剩关闭", linked: false, lastSyncMinutesAgo: nil),
        PanelScene(id: "136k", title: "登录：等浏览器里确认", linked: false, lastSyncMinutesAgo: nil, signIn: .waiting),
        PanelScene(id: "136k-asking", title: "登录：验证码还没拿到", linked: false, lastSyncMinutesAgo: nil, signIn: .asking),
        PanelScene(id: "136l", title: "登录没成功：原因和重新登录", linked: false, lastSyncMinutesAgo: nil, signIn: .failed),
        PanelScene(id: "overflow", title: "展开后超过屏幕：顶栏底栏固定、中间滚动", expanded: true, maxHeight: 640,
                   usage: .today),
        PanelScene(id: "overflow-end", title: "展开后超过屏幕：中间滚到底，底栏仍在", expanded: true, maxHeight: 640,
                   usage: .today, scrolledToEnd: true),
        // 135: 展开详情.
        PanelScene(id: "135a", title: "展开详情：今天，四张卡，都按 Token", expanded: true, usage: .today),
        PanelScene(id: "135b", title: "周期 7D、工具 Codex，再展开：只算 Codex 这 7 天", expanded: true,
                   usage: .week, timeRange: .sevenDays, filters: FilterState(sources: ["codex"])),
        PanelScene(id: "135c", title: "模型分布换成费用：按钱排名次", expanded: true, usage: .today,
                   metrics: [.model: .cost]),
        PanelScene(id: "135c-all", title: "三个分布都按费用", expanded: true, usage: .today,
                   metrics: [.model: .cost, .terminal: .cost, .tool: .cost]),
        PanelScene(id: "135-cost-large", title: "花了 $71,711.27：环中心和近期消耗都写 $71711", expanded: true,
                   usage: .spend(71_711.27), metrics: [.model: .cost, .terminal: .cost, .tool: .cost]),
        PanelScene(id: "135e", title: "名字太长：中间省略", expanded: true, usage: .longNames),
        PanelScene(id: "135-selected", title: "点进 Claude：四张卡只算 Claude Code", selected: .claudeCode,
                   expanded: true, usage: .today),
        PanelScene(id: "135-single", title: "只有一个订阅：四张卡仍是全部用量", subscriptions: [.claudeCode],
                   expanded: true, usage: .today),
        PanelScene(id: "135-filter", title: "终端筛选 Mac-Studio", expanded: true, usage: .today,
                   filters: FilterState(hostnames: ["Mac-Studio"])),
        PanelScene(id: "135-filter-empty", title: "筛选后没有用量", expanded: true, usage: .today,
                   filters: FilterState(hostnames: ["Mac-mini"])),
        PanelScene(id: "135-empty", title: "这段时间没有用量", expanded: true, usage: PanelUsage.none),
        PanelScene(id: "135-loading", title: "第一次打开，用量还没读出来", expanded: true, loading: true),
        PanelScene(id: "135-unavailable", title: "读取失败：写「—」，不写 0", expanded: true, failedRead: true),
        PanelScene(id: "135-many", title: "模型、工具很多：前三名加其余", expanded: true, usage: .many),
    ] + recentUsageScenes

    /// 近期消耗 (134a–134s) and a few states the design did not draw.
    static let recentUsageScenes: [PanelScene] = {
        func scene(_ id: String, _ title: String, _ usage: RecentUsageScene, selected: ProviderRateLimit.Provider? = nil) -> PanelScene {
            PanelScene(id: id, title: title, selected: selected, recent: usage)
        }
        let codex = FilterState(sources: ["codex"])
        return [
            scene("134a", "平时：今天", .init()),
            scene("134b", "鼠标停在曲线上", .init(preview: .init(hoveredSlot: 2))),
            scene("134c", "24H：鼠标停在昨晚", .init(range: .oneDay, preview: .init(hoveredSlot: 6))),
            scene("134d", "7D：一天一个点", .init(range: .sevenDays)),
            scene("134e", "筛选菜单：四行", .init(preview: .init(menu: .some(nil)))),
            scene("134f", "工具那一行，选了 Codex", .init(range: .sevenDays, filters: codex, preview: .init(menu: .tool))),
            scene("134g", "选好以后：7D、Codex", .init(range: .sevenDays, filters: codex)),
            scene("134h", "自定义日期", .init(range: .custom, preview: .init(menu: .time))),
            scene("134i", "自定义日期选好以后", .init(range: .custom)),
            scene("134j", "工具多选：Codex +1", .init(filters: FilterState(sources: ["codex", "cursor"]),
                                                  preview: .init(menu: .tool))),
            scene("134k", "模型按家族分组", .init(filters: FilterState(models: ["Opus 5.5", "Sonnet 5.5"]),
                                                  preview: .init(menu: .model, expandedFamilies: ["claude"]))),
            scene("134l", "Token 当大数字，悬停看细分", .init(hero: .token, preview: .init(hoveredSlot: 5))),
            scene("134m", "活跃当大数字", .init(hero: .activeTime)),
            scene("134n", "费用换成人民币", .init(cny: true)),
            scene("134o", "Token 换成万、亿", .init(hero: .token, chineseTokens: true)),
            scene("134p", "鼠标停在大数字上", .init(preview: .init(heroHovered: true))),
            scene("134q", "第一次打开，还没读出来", .init(loading: .initial)),
            scene("134r", "换了周期，旧的变淡", .init(loading: .switching(.sevenDays))),
            scene("134s", "这段时间没有用量", .init(empty: true)),
            scene("134s-subscription", "点进 Cursor：这 7 天没有用量", .init(range: .sevenDays, empty: true),
                  selected: .cursor),
            scene("134-active-hover", "活跃当大数字，悬停看 AI 工时", .init(hero: .activeTime, preview: .init(hoveredSlot: 1))),
            scene("134-active-row", "悬停小数字「活跃」", .init(preview: .init(activityHovered: true))),
            scene("134-active-hero-hover", "活跃当大数字，悬停大数字", .init(hero: .activeTime, preview: .init(heroHovered: true))),
            scene("134-90d", "90D：按周", .init(range: .ninetyDays)),
            scene("134-30d", "30D", .init(range: .thirtyDays, hero: .token)),
            scene("134-30d-hover", "30D 费用：悬停第 3 天，小块不盖峰值标签",
                  .init(range: .thirtyDays, preview: .init(hoveredSlot: 2))),
            scene("134-locked", "点进 Codex：工具一行锁定", .init(preview: .init(menu: .some(nil))), selected: .codex),
            scene("134-custom-day", "自定义只选一天：按小时，活跃曲线", .init(range: .custom, hero: .activeTime,
                                                                       singleCustomDay: true, preview: .init(hoveredSlot: 15))),
            scene("134-unavailable", "读取失败：数字写「—」，不画曲线", .init(loading: .failed)),
            scene("134-active-missing", "活跃当大数字，活跃时长没读到：不印峰值", .init(hero: .activeTime, activityFails: true)),
            scene("134-subscription-active-row", "点进 Codex：活跃小数字读取中", .init(loading: .subscription(.codex))),
            scene("134-subscription-active-hero", "点进 Codex：活跃大数字读取中",
                  .init(hero: .activeTime, loading: .subscription(.codex))),
            scene("134-peak-left", "峰值在最左边：今天 0 点最贵，标签不压曲线", .init(peakAtMidnight: true)),
            scene("134-peak-left-hover", "峰值在最左边，鼠标停在峰值上", .init(peakAtMidnight: true,
                                                                       preview: .init(hoveredSlot: 0))),
            scene("134-chips", "条件很多时标题那一行；所选模型没用量时活跃照画", .init(
                range: .custom, hero: .activeTime,
                filters: FilterState(sources: ["codex", "cursor"], models: ["Opus 5.5"], hostnames: ["Hogans-MacBook-Pro"])
            )),
        ]
    }()

    private static let eight: [ProviderRateLimit.Provider] = [
        .claudeCode, .codex, .antigravity, .kimiCode, .cursor, .grok, .opencodeGo, .zCode,
    ]

    /// Quota scenes show the whole panel: a linked scene without usage of
    /// its own gets 近期消耗's fixed day (134a), as in the design.
    private static func withRecentUsage(_ scenes: [PanelScene]) -> [PanelScene] {
        scenes.map { scene in
            var scene = scene
            if scene.linked, scene.usage == nil, scene.recent == nil { scene.recent = RecentUsageScene() }
            return scene
        }
    }

    /// 订阅配额 (#109), one scene per drawing of 131–133. Pointer-only states
    /// (native tooltips, dragging) render as their resting state.
    static let quota: [PanelScene] = withRecentUsage([
        PanelScene(id: "131a", title: "概览：4 个订阅，两家要留意"),
        PanelScene(id: "131b", title: "点 Codex 的圆钮", selected: .codex),
        PanelScene(id: "131c", title: "点 Claude：第三行是 Fable", selected: .claudeCode),
        PanelScene(id: "131d", title: "点 Cursor：只有一个额度", selected: .cursor),
        PanelScene(id: "131e", title: "概览：都正常", quotas: .normal),
        PanelScene(id: "131f", title: "概览里鼠标停在 Claude 那一行",
                   quotaPreview: ModernQuotaPreview(hoveredOverviewRow: .claudeCode)),
        PanelScene(id: "132a", title: "概览：2 个订阅", subscriptions: [.codex, .claudeCode],
                   quotas: .codexRedClaudeNormal),
        PanelScene(id: "132b", title: "概览：3 个订阅", subscriptions: [.claudeCode, .codex, .cursor],
                   quotas: .claudeFastCodexNormal),
        PanelScene(id: "132c", title: "概览：5 个订阅，其余收成一行",
                   subscriptions: [.claudeCode, .codex, .cursor, .kimiCode, .grok], quotas: .fiveCalm),
        PanelScene(id: "132d", title: "概览：8 个订阅", subscriptions: eight),
        PanelScene(id: "132e", title: "概览：用完了、要登录、读不到、不走订阅",
                   subscriptions: [.codex, .claudeCode, .cursor, .kimiCode], quotas: .special),
        PanelScene(id: "132c-agy", title: "概览：5 个订阅，Antigravity 名字最长、两个 100%（外测截图 11-28）",
                   subscriptions: [.claudeCode, .codex, .antigravity, .cursor, .grok], quotas: .agyCrowded),
        PanelScene(id: "132f", title: "还没有订阅", subscriptions: []),
        PanelScene(id: "132g", title: "只有一个订阅：没有概览那一排", subscriptions: [.claudeCode]),
        PanelScene(id: "132h", title: "Fable 快用完：概览里多一个红色的 Fable", quotas: .fableAlert),
        PanelScene(id: "132i", title: "点进 Claude：中间是最紧的 Fable", selected: .claudeCode, quotas: .fableAlert),
        PanelScene(id: "132j", title: "三个额度：OpenCode Go", subscriptions: [.claudeCode, .codex, .cursor, .opencodeGo],
                   selected: .opencodeGo),
        PanelScene(id: "132k", title: "四个额度：另有 1 项", selected: .claudeCode, quotas: .claudeExtra),
        PanelScene(id: "132l", title: "点另有 1 项：全部列出", selected: .claudeCode, quotas: .claudeExtra,
                   quotaPreview: ModernQuotaPreview(expanded: true)),
        PanelScene(id: "132m", title: "点进一家：还在读", selected: .cursor, refreshing: [.cursor],
                   quotas: .cursorLoading),
        PanelScene(id: "132n", title: "点进一家：读取失败，可以重试", selected: .cursor, quotas: .cursorReadFailed),
        PanelScene(id: "132o", title: "点进一家：要重新登录", selected: .claudeCode, quotas: .claudeLoginExpired),
        PanelScene(id: "132p", title: "点进一家：未订阅", selected: .cursor, quotas: .cursorNotEntitled),
        PanelScene(id: "132q", title: "读到的是旧数据：来源和原因", selected: .claudeCode, quotas: .claudeStale),
        PanelScene(id: "132r", title: "鼠标停在 7d 那一行", selected: .codex,
                   quotaPreview: ModernQuotaPreview(hoveredDetailRow: "7d")),
        PanelScene(id: "132s", title: "刷新额度（悬停是系统提示）"),
        PanelScene(id: "132t", title: "刷新额度：读取中转圈，数字留着", refreshing: [.claudeCode]),
        PanelScene(id: "132u", title: "只看一家时刷新：只读这一家", selected: .codex, refreshing: [.codex]),
        PanelScene(id: "133a", title: "概览和圆钮：平时"),
        PanelScene(id: "133b", title: "点了 Codex：圆钮亮起来，概览灯灭", selected: .codex),
        PanelScene(id: "133c", title: "圆钮悬停（系统提示：名字、套餐、状态）"),
        PanelScene(id: "133d", title: "读不到数据：圆钮右上角白点", quotas: .dots),
        PanelScene(id: "133e", title: "拖动圆钮（实际窗口验收）"),
        PanelScene(id: "133f", title: "8 个订阅：一排放得下", subscriptions: eight, selected: .antigravity),
        PanelScene(id: "133g", title: "齿轮（系统提示：打开订阅配额设置）"),
    ])

    /// Every row of #98's special-state table, plus Claude without 5h and
    /// Claude Pro.
    static let quotaStates: [PanelScene] = withRecentUsage([
        PanelScene(id: "state-loading-overview", title: "读取中：概览行灰块、圆钮无圈", refreshing: [.cursor],
                   quotas: .cursorLoading),
        PanelScene(id: "state-cursor-signin-overview", title: "Cursor 需要登录：概览写原因、白点", quotas: .cursorSignIn),
        PanelScene(id: "state-cursor-signin-detail", title: "Cursor 需要登录：点了到设置的登录行", selected: .cursor,
                   quotas: .cursorSignIn),
        PanelScene(id: "state-cursor-expired-detail", title: "Cursor 登录已失效", selected: .cursor,
                   quotas: .cursorSignInExpired),
        PanelScene(id: "state-readfailed-overview", title: "读取失败：概览写原因、白点", quotas: .cursorReadFailed),
        PanelScene(id: "state-paused-kept-overview", title: "已暂停读取（有旧数字）：照常画、白点", quotas: .codexPausedKept),
        PanelScene(id: "state-paused-kept-detail", title: "已暂停读取（有旧数字）：底下写原因和来源", selected: .codex,
                   quotas: .codexPausedKept),
        PanelScene(id: "state-paused-empty-overview", title: "已暂停读取（没有数字）", quotas: .codexPausedEmpty),
        PanelScene(id: "state-paused-empty-detail", title: "已暂停读取（没有数字）：一句原因", selected: .codex,
                   quotas: .codexPausedEmpty),
        PanelScene(id: "state-policy-overview", title: "组织策略：概览写原因、白点", quotas: .claudePolicy),
        PanelScene(id: "state-policy-detail", title: "组织策略：一句原因", selected: .claudeCode, quotas: .claudePolicy),
        PanelScene(id: "state-policy-kept-detail", title: "组织策略：桌面端记录照常画", selected: .claudeCode,
                   quotas: .claudePolicyKept),
        PanelScene(id: "state-nonsub-overview", title: "未使用订阅登录：概览、无圈", quotas: .claudeNonSubscription),
        PanelScene(id: "state-nonsub-detail", title: "未使用订阅登录：一句原因", selected: .claudeCode,
                   quotas: .claudeNonSubscription),
        PanelScene(id: "state-exhausted-detail", title: "已用完：照常画", subscriptions: [.codex, .claudeCode, .cursor, .kimiCode],
                   selected: .codex, quotas: .special),
        PanelScene(id: "state-exhausted-nowindow-overview", title: "已用完（没有窗口）：红色已用完", quotas: .codexExhaustedNoWindow),
        PanelScene(id: "state-exhausted-nowindow-detail", title: "已用完（没有窗口）", selected: .codex,
                   quotas: .codexExhaustedNoWindow),
        PanelScene(id: "state-expired-overview", title: "已过重置时间：不算要留意", quotas: .grokExpired),
        PanelScene(id: "state-expired-detail", title: "已过重置时间：写已重置、等下次读取", selected: .grok, quotas: .grokExpired),
        PanelScene(id: "claude-no5h-fable-overview", title: "Claude 没有 5h、有 Fable：概览", quotas: .claudeWeeklyFable),
        PanelScene(id: "claude-no5h-fable-detail", title: "Claude 没有 5h、有 Fable：只画外圈", selected: .claudeCode,
                   quotas: .claudeWeeklyFable),
        PanelScene(id: "claude-pro-detail", title: "Claude Pro：没有 Fable", selected: .claudeCode, quotas: .claudePro),
        PanelScene(id: "claude-pro-single", title: "只开 Claude Pro 一家", subscriptions: [.claudeCode], quotas: .claudePro),
    ])
}

/// What 近期消耗 shows in a scene.
struct RecentUsageScene {
    var range: TimeRange = .today
    var hero: ChartMode = .cost
    var cny = false
    var chineseTokens = false
    var filters = FilterState()
    /// No usage in the period (134s).
    var empty = false
    /// The custom range is a single day (`RecentUsageFixtures.customDay`).
    var singleCustomDay = false
    /// The active-time read fails.
    var activityFails = false
    /// Today peaks at its first hour (`RecentUsageFixtures`).
    var peakAtMidnight = false
    var thirtyDaySpend: Double?
    var loading: Loading = .none
    var preview = RecentUsagePreview()

    enum Loading {
        case none
        /// The first read has not answered (134q).
        case initial
        /// Loaded, then switched to another period that has not answered (134r).
        case switching(TimeRange)
        /// Open a subscription while its activity read is held.
        case subscription(ProviderRateLimit.Provider)
        /// The first read failed.
        case failed
    }
}

/// An AppState (and updater) holding a scene's data.
@MainActor
final class PanelFixture {
    let state: AppState
    let updater = UpdaterViewModel()
    let scene: PanelScene
    private let reads: FixtureReads
    private var pending: [Task<Void, Never>] = []
    /// Runs once the rendered view has laid out with the loaded data: the
    /// switch to a period that is still loading (134r) must find the view
    /// already showing the previous one.
    private(set) var afterFirstLayout: (@MainActor () async throws -> Void)?
    private let defaults: UserDefaults
    private let suite: String

    init(_ scene: PanelScene, now: Date = Date()) {
        self.scene = scene
        // A domain in a temporary folder, not ~/Library/Preferences (#126).
        suite = TestPreferences.makeDomain("PanelSnapshot")
        defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: QuotaSelectionPreferences.initializedKey)
        defaults.set(scene.subscriptions.map(\.rawValue), forKey: QuotaSelectionPreferences.selectedIDsKey)
        defaults.set(scene.subscriptions.map(\.rawValue), forKey: QuotaSelectionPreferences.orderKey)
        if let minutes = scene.lastSyncMinutesAgo {
            defaults.set(now.addingTimeInterval(-minutes * 60), forKey: AppState.lastSuccessfulSyncKey)
        }
        let config = scene.linked ? VibeUsageConfig(apiKey: "fixture", apiUrl: "https://example.test") : nil
        let usage = scene.usage
        let recent = scene.recent
        let reads = FixtureReads(empty: recent?.empty ?? false, peakAtMidnight: recent?.peakAtMidnight ?? false)
        reads.activityFails = recent?.activityFails ?? false
        self.reads = reads
        state = AppState(
            initialConfig: config,
            loadConfig: { config },
            usageFetcher: { _, _, range in
                if let recent {
                    try await reads.waitIfHanging()
                    if await reads.fails { throw URLError(.timedOut) }
                    if range == .days(30), let cost = recent.thirtyDaySpend {
                        return PanelUsage.spend(cost).response(for: range, now: RecentUsageFixtures.now)
                    }
                    return RecentUsageFixtures.response(for: range, empty: reads.empty,
                                                        peakAtMidnight: reads.peakAtMidnight)
                }
                guard let usage else { throw URLError(.notConnectedToInternet) }
                return usage.response(for: range, now: now)
            },
            activityFetcher: { _, _, range, _, hourly in
                guard recent != nil else { throw URLError(.notConnectedToInternet) }
                try await reads.waitIfHanging()
                if await reads.activityFails { throw URLError(.timedOut) }
                return RecentUsageFixtures.activity(for: range, hourly: hourly, empty: reads.empty,
                                                    peakAtMidnight: reads.peakAtMidnight)
            },
            quotaDefaults: defaults,
            zCodeAPIKeyStore: FixtureZCodeKeys(),
            quotaProductDiscoverer: {
                QuotaProductRegistry.catalog.map { QuotaProduct(provider: $0.0, availability: $0.1, isDetected: true) }
            },
            // Its own preference domain with the external-test rollout (a
            // fresh domain starts on the new panel, in Debug and Release)
            // unless the scene names another (`styleRollout`).
            interfaceStyle: InterfaceStylePreference(domain: suite, rollout: scene.styleRollout),
            deviceLinkService: .fixture(scene.signIn)
        )
        state.initializeQuotaProducts()
        state.rateLimits = scene.quotas.snapshots(now: now)
        state.syncStatus = scene.syncStatus
        state.modernPanel.selectedSubscription = scene.selected
        state.showQuotaSection = scene.showQuotaSection
        state.modernPanel.detailsExpanded = scene.expanded
        state.timeRange = scene.timeRange
        state.filters = scene.filters
        for (dimension, metric) in scene.metrics { state.modernPanel[metricFor: dimension] = metric }
        for provider in scene.refreshing {
            switch provider {
            case .codex: state.isCodexRateLimitRefreshing = true
            case .claudeCode: state.isClaudeRateLimitRefreshing = true
            case .opencodeGo: state.isOpenCodeGoRateLimitRefreshing = true
            default: state.cliQuotaRefreshingProviders.insert(provider)
            }
        }
        if scene.hasUpdate { updater.availableUpdate = SUAppcastItem.empty() }
    }

    /// Loads the scene's usage from the fixture server (or leaves a 近期消耗
    /// read hanging), or walks the sign-in to the scene's step against it.
    func prepare() async throws {
        if scene.linked, scene.recent != nil {
            try await prepareRecentUsage()
            return
        }
        if scene.linked, scene.usage != nil || scene.failedRead { await state.fetchUsageData() }
        if scene.loading { state.isLoadingData = true }
        guard !scene.linked, scene.signIn != .idle else { return }
        state.deviceLink.start()
        for _ in 0..<200 {
            switch (scene.signIn, state.deviceLink.phase) {
            case (.asking, .requestingCode), (.waiting, .awaitingApproval), (.failed, .failed): return
            default: try await Task.sleep(for: .milliseconds(5))
            }
        }
        Issue.record("sign-in did not reach \(scene.signIn)")
    }

    private func prepareRecentUsage() async throws {
        guard let usage = scene.recent else { return }
        let custom = RecentUsageFixtures.customRange
        state.customRangeFrom = usage.singleCustomDay ? RecentUsageFixtures.customDay : custom.from
        state.customRangeTo = usage.singleCustomDay ? RecentUsageFixtures.customDay : custom.to
        state.filters = usage.filters
        state.modernPanel.hero = usage.hero
        if usage.cny {
            state.modernPanel.hero = .cost
            state.modernPanel.usage.toggleHeroUnit()
        }
        if usage.chineseTokens {
            state.modernPanel.hero = .token
            state.modernPanel.usage.toggleHeroUnit()
        }
        state.modernPanel.hero = usage.hero
        switch usage.loading {
        case .none, .subscription:
            state.timeRange = usage.range
            await state.fetchUsageData()
            if !usage.activityFails { try await waitFor { self.state.activity != nil } }
            if case .subscription(let provider) = usage.loading {
                reads.hangs = true
                state.modernPanel.selectedSubscription = provider
                #expect(state.isLoadingActivity && state.activity == nil)
            }
        case .initial:
            state.timeRange = usage.range
            reads.hangs = true
            pending.append(Task { await self.state.fetchUsageData() })
            try await waitFor { self.state.isLoadingData }
        case .switching(let next):
            state.timeRange = usage.range
            await state.fetchUsageData()
            try await waitFor { self.state.activity != nil }
            afterFirstLayout = { [self] in
                reads.hangs = true
                state.timeRange = next
                pending.append(Task { await self.state.fetchUsageData() })
                try await waitFor { self.state.isLoadingData }
            }
        case .failed:
            state.timeRange = usage.range
            reads.fails = true
            await state.fetchUsageData()
            try await waitFor { self.state.activity != nil }
        }
    }

    private func waitFor(_ condition: @escaping @MainActor () -> Bool) async throws {
        for _ in 0..<400 where !condition() {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }

    func tearDown() {
        pending.forEach { $0.cancel() }
        reads.release()
        state.deviceLink.cancel()
        TestPreferences.remove(suite)
    }
}

/// The fixture server's reads: answered at once, or left hanging until the
/// scene is torn down (a read still loading).
@MainActor
private final class FixtureReads: Sendable {
    let empty: Bool
    let peakAtMidnight: Bool
    var hangs = false
    /// Usage reads fail (active time still answers).
    var fails = false
    /// Active-time reads fail (usage still answers).
    var activityFails = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(empty: Bool, peakAtMidnight: Bool) {
        self.empty = empty
        self.peakAtMidnight = peakAtMidnight
    }

    func waitIfHanging() async throws {
        guard hangs else { return }
        await withCheckedContinuation { waiters.append($0) }
        throw CancellationError()
    }

    func release() {
        hangs = false
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

private extension DeviceLinkService {
    /// A server that never hands out a code (asking), or hands out the
    /// design's code and then never answers (waiting) or says it expired
    /// (failed). No browser is opened.
    static func fixture(_ step: PanelScene.SignIn) -> DeviceLinkService {
        DeviceLinkService(
            requestCode: { _, _, _ in
                if step == .asking { try await Task.sleep(for: .seconds(3_600)) }
                return DeviceCodeResponse(
                    deviceCode: "fixture", userCode: "WDJB-MJHT", verificationUri: "",
                    verificationUriComplete: "", expiresIn: 900, interval: 5
                )
            },
            poll: { _, _ in DevicePollResponse(apiKey: nil, apiUrl: nil, error: "expired_token") },
            sleep: { _ in
                if step == .waiting { try await Task.sleep(for: .seconds(3_600)) }
            },
            now: { Date() },
            openURL: { _ in },
            hostname: { nil }
        )
    }
}

private final class FixtureZCodeKeys: ZCodeAPIKeyStoring {
    func load(for region: ZCodeQuotaRegion) throws -> String? { nil }
    func store(_ value: String?, for region: ZCodeQuotaRegion) throws {}
}

@MainActor
enum PanelSnapshot {
    nonisolated static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["VIBE_USAGE_RENDER_PANEL"] == "1"
    }

    nonisolated static var outputDirectory: URL {
        if let custom = ProcessInfo.processInfo.environment["VIBE_USAGE_SNAPSHOT_DIR"], !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/screenshots/panel", isDirectory: true)
    }

    /// Margin of design-board background around the panel.
    static let margin: CGFloat = 24
    /// The design board's background (`#e9e7e2`).
    static let board = Color(settingsHex: 0xE9E7E2)

    /// Lays the panel out once to learn the height it asks for (the same
    /// number `MenuBarController` would size the window to), then draws it at
    /// that height with the window's 16 pt corners and shadow.
    static func render(fixture: PanelFixture, maxHeight: CGFloat, scrolledToEnd: Bool = false,
                       scale: CGFloat = 2) async throws -> Data {
        let host = try await panelHost(fixture: fixture, maxHeight: maxHeight)
        if scrolledToEnd {
            host.scrollToEnd()
            try await host.settle()
        }
        return try host.png(scale: scale)
    }

    static func renderCostPeriodSwitch(fixture: PanelFixture, appearance: NSAppearance.Name) async throws
        -> (before: Data, after: Data) {
        // The host follows the requested appearance. The panel itself pins
        // its dark palette in both appearances, as it does on screen.
        let reported = HeightBox()
        let host = try await panelHost(fixture: fixture, maxHeight: .infinity, appearance: appearance) {
            reported.value = $0
        }
        let beforeHeight = try #require(reported.value)
        let before = try host.png(scale: 2)
        fixture.state.selectUsagePeriod(.today)
        try await waitForDashboard { !fixture.state.isLoadingData && fixture.state.activity?.isHourly == true }
        try await host.settle()
        try await Task.sleep(for: .milliseconds(300))
        try await host.settle()
        #expect(reported.value == beforeHeight)
        return (before, try host.png(scale: 2))
    }

    private static func panelHost(
        fixture: PanelFixture, maxHeight: CGFloat, appearance: NSAppearance.Name = .darkAqua,
        onPreferredHeightChange: @escaping (CGFloat) -> Void = { _ in }
    ) async throws -> OffscreenHost<some View> {
        var preview = fixture.scene.recent?.preview ?? RecentUsagePreview()
        preview.now = RecentUsageFixtures.now
        let reported = HeightBox()
        let measuring = ModernPanelView(maxHeight: maxHeight) { reported.value = $0 }
            .environment(fixture.state)
            .environment(\.recentUsagePreview, preview)
            .environmentObject(fixture.updater)
            .environment(\.modernQuotaPreview, fixture.scene.quotaPreview)
        let probe = OffscreenHost(measuring, size: CGSize(width: ModernTheme.panelWidth, height: 2_000),
                                  appearance: appearance)
        for _ in 0..<40 where reported.value == nil {
            try await probe.settle()
        }
        try await probe.settle()
        let height = try #require(reported.value)

        let framed = ModernPanelView(maxHeight: maxHeight, onPreferredHeightChange: onPreferredHeightChange)
            .environment(fixture.state)
            .environment(\.recentUsagePreview, preview)
            .environmentObject(fixture.updater)
            .environment(\.modernQuotaPreview, fixture.scene.quotaPreview)
            .frame(width: ModernTheme.panelWidth, height: height)
            .clipShape(RoundedRectangle(cornerRadius: ModernTheme.panelCornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: ModernTheme.panelCornerRadius, style: .continuous)
                    .stroke(Color.black.opacity(0.5), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.28), radius: 16, y: 12)
            .padding(margin)
            .background(board)
        let size = CGSize(width: ModernTheme.panelWidth + 2 * margin, height: height + 2 * margin)
        let host = OffscreenHost(framed, size: size, appearance: appearance)
        try await host.settle()
        try await host.settle()
        if let action = fixture.afterFirstLayout {
            try await action()
            try await host.settle()
            try await host.settle()
        }
        return host
    }

    /// The details cards alone (135c–135e crops): the grid at the panel's
    /// width on the panel's background. `change` runs after a first pass,
    /// for states that need a previous one (the faded figures of 134r).
    static func renderDetails(fixture: PanelFixture, openRemainder: UsageRanking.Dimension? = nil,
                              viewport: CGFloat? = nil,
                              change: (@MainActor (AppState) -> Void)? = nil) async throws -> Data {
        let grid = ModernDetailsSection(openRemainder: openRemainder)
            .padding(.horizontal, ModernTheme.cardInset)
            .padding(.vertical, 12)
            .frame(width: ModernTheme.panelWidth, alignment: .top)
        let fullHeight: CGFloat = 2 * 252 + 8 + 24
        let details = Group {
            if let viewport {
                ScrollView(.vertical) { grid }
                    .scrollIndicators(.never)
                    .frame(height: viewport)
            } else {
                grid
            }
        }
        .background(ModernTheme.panel)
        .environment(\.colorScheme, .dark)
        .environment(fixture.state)
        .padding(margin)
        .background(board)
        let size = CGSize(width: ModernTheme.panelWidth + 2 * margin, height: (viewport ?? fullHeight) + 2 * margin)
        let host = OffscreenHost(details, size: size)
        try await host.settle()
        try await host.settle()
        if let change {
            change(fixture.state)
            try await host.settle()
            try await host.settle()
        }
        return try host.png(scale: 2)
    }
}

/// Written by the view on the main actor.
@MainActor
private final class HeightBox {
    var value: CGFloat?
}

/// A borderless window that is never ordered on screen, hosting SwiftUI the
/// way the app does (an `NSHostingView` content view, no intrinsic sizing).
/// `cacheDisplay` draws it into a bitmap; AppKit-backed views such as the
/// panel's `ScrollView` draw too, which `ImageRenderer` cannot do.
@MainActor
private final class OffscreenHost<Content: View> {
    private let window: NSWindow
    private let host: NSHostingView<Content>

    init(_ content: Content, size: CGSize, appearance: NSAppearance.Name = .darkAqua) {
        _ = NSApplication.shared
        host = NSHostingView(rootView: content)
        host.sizingOptions = []
        window = NSWindow(
            contentRect: NSRect(origin: CGPoint(x: -20_000, y: -20_000), size: size),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.appearance = NSAppearance(named: appearance)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
    }

    /// Lets SwiftUI finish a pass (state written from geometry callbacks,
    /// `onChange`) before the next read.
    func settle() async throws {
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(30))
        host.layoutSubtreeIfNeeded()
    }

    /// Scrolls the panel's middle (the one `NSScrollView`) to its end.
    func scrollToEnd() {
        func find(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap(find).first
        }
        guard let scroll = find(host), let document = scroll.documentView else { return }
        let clip = scroll.contentView
        let y = document.isFlipped ? document.bounds.height - clip.bounds.height : 0
        clip.scroll(to: CGPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(clip)
    }

    func png(scale: CGFloat) throws -> Data {
        let size = host.bounds.size
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        return try #require(rep.representation(using: .png, properties: [:]))
    }
}
