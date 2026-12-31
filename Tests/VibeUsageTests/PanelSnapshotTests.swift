import AppKit
import Sparkle
import SwiftUI
import Testing
@testable import VibeUsage

/// Off-screen renderer for the new panel. Each scene is fixed data named after
/// the finalized design's id (`定稿-12-04/深色/` etc.); the
/// output is the real `ModernPanelView` with the bundled fonts and the app's
/// own icons, at 2×, on the design board's background so it can sit next to
/// the design screenshot. Visual tickets add their scenes to `scenes`.
///
/// Opt-in, skipped by default and in CI:
///
///     VIBE_USAGE_RENDER_PANEL=1 swift test --scratch-path .build --filter PanelSnapshotTests/renderScenes
///
/// `VIBE_USAGE_RENDER_SCENES=11-点开详情` renders only those ids;
/// `VIBE_USAGE_RENDER_PANEL_LIGHT=1` also renders each scene under `浅色/`.
/// `VIBE_USAGE_SNAPSHOT_DIR` overrides the output directory
/// (default `.build/screenshots/panel/` in this checkout).
///
/// Nothing real is read: isolated preferences, a fixture config that is never
/// written, no quota coordinator, no sync.
struct PanelSnapshotTests {
    private var plotY: CGFloat {
        RecentUsageStripLayout.stripTop + RecentUsageStripLayout.stripHeight + RecentUsageStripLayout.stripGap
    }

    @MainActor private func recentUsageBitmap(_ fixture: PanelFixture, preview: RecentUsagePreview,
                                               scale: CGFloat = 1) async throws -> NSBitmapImageRep {
        let body = ModernRecentUsageBody()
            .environment(fixture.state)
            .environment(\.modernTheme, .light)
            .environment(\.recentUsagePreview, preview)
            .background(Color.gray)
        let size = CGSize(width: RecentUsageStrip.width, height: RecentUsageStripLayout.bodyHeight)
        let host = OffscreenHost(body, size: size, appearance: .aqua)
        try await host.settle()
        try await host.settle()
        return try #require(NSBitmapImageRep(data: host.png(scale: scale)))
    }

    /// Read the actual ink bounds before hovering. The light hover's white top padding
    /// must then span both ends of that label, including after sibling preferences reduce.
    @Test(arguments: RecentUsageMetric.allCases)
    @MainActor func figureHoverCoversTheRenderedPeak(metric: RecentUsageMetric) async throws {
        let active = metric == .activeTime
        let usage = RecentUsageScene(range: metric == .cost ? .sevenDays : .thirtyDays,
                                     hero: active ? .token : metric, chineseTokens: active)
        let fixture = PanelFixture(.init(id: "peak-hover", recent: usage))
        defer { fixture.tearDown() }
        try await fixture.prepare()

        let now = RecentUsageFixtures.now
        let bare = try await recentUsageBitmap(fixture, preview: .init(now: now))
        let covered = try await recentUsageBitmap(fixture, preview: .init(now: now, heroHovered: !active, activityHovered: active))
        let labelRows = Int(plotY + RecentUsagePlotLayout.labelTop)..<Int(plotY + RecentUsagePlotLayout.labelBottom)
        let ink = (0..<bare.pixelsWide).filter { x in
            labelRows.contains { y in
                (bare.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.redComponent ?? 1) < 0.4
            }
        }
        let left = try #require(ink.first)
        let right = try #require(ink.last)
        #expect(right > left)
        #expect(metric == .cost ? right < bare.pixelsWide / 2 : left > bare.pixelsWide / 2)
        for x in [left, right] {
            let padding = try #require(covered.colorAt(x: x, y: Int(plotY))?.usingColorSpace(.sRGB))
            #expect(padding.redComponent > 0.98)
        }
    }

    /// Each figure dims for its own emptiness, read from the drawn ink (#286):
    /// with usage and zero active time only 「0.0h」 dims, with 活跃 as the
    /// curve (its plot says 「暂无数据」) as with 费用.
    @Test(arguments: [RecentUsageMetric.activeTime, .cost])
    @MainActor func onlyTheEmptyFigureDimsWhateverTheCurve(hero: RecentUsageMetric) async throws {
        let fixture = PanelFixture(.init(id: "dim-\(hero)", recent: .init(hero: hero, noActiveTime: true)))
        defer { fixture.tearDown() }
        try await fixture.prepare()
        var shown: RecentUsageActivityShown?
        var preview = RecentUsagePreview(now: RecentUsageFixtures.now)
        preview.onActivityNumbers = { shown = $0 }
        let bitmap = try await recentUsageBitmap(fixture, preview: preview, scale: 2)
        #expect(shown?.active == "0.0h")
        let top = Int((RecentUsageStripLayout.stripTop + RecentUsageStripLayout.stripNameHeight) * 2)
        let rows = top..<(top + Int(RecentUsageStripLayout.stripValueHeight * 2))
        func red(_ x: Int, _ y: Int) -> CGFloat { bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.redComponent ?? 1 }
        // The strip's background, right of 「0.0h」 in the last column.
        let background = red(bitmap.pixelsWide - 4, rows.lowerBound + rows.count / 2)
        // The darkest ink in each figure's digits: full ink in the light
        // palette is near black, the dimmed figure (46 %) stays gray.
        let darkest = RecentUsageMetric.allCases.map { metric -> CGFloat in
            let left = Int(CGFloat(RecentUsageMetric.allCases.firstIndex(of: metric)!) * RecentUsageStrip.columnStep * 2)
            let columns = left..<(left + Int(RecentUsageStrip.columnWidth * 2))
            return columns.flatMap { x in rows.map { y in red(x, y) } }.min() ?? 1
        }
        // Every figure is drawn: a column of background alone would pass for dimmed.
        #expect(darkest.allSatisfy { $0 < background - 0.1 }, "background \(background), darkest red per figure: \(darkest)")
        let dimmed = darkest.map { $0 > 0.25 }
        #expect(dimmed == [false, false, false, true], "background \(background), darkest red per figure: \(darkest)")
    }

    @Test @MainActor func zeroCostCurveStillDrawsItsTimeTicks() async throws {
        let fixture = PanelFixture(.init(id: "zero-cost", recent: .init(range: .thirtyDays, thirtyDaySpend: 0)))
        defer { fixture.tearDown() }
        try await fixture.prepare()
        let now = RecentUsageFixtures.now
        let snapshot = try #require(fixture.state.usageDisplaySnapshot(filters: .init(), now: now))
        let chart = RecentUsageChart(snapshot: snapshot, metric: .cost, activity: [], units: .init(), rolling: false, now: now)
        let bitmap = try await recentUsageBitmap(fixture, preview: .init(now: now), scale: 2)
        // Sample the upper half of each 4 pt tick, above the flat curve's stroke.
        let y = Int((plotY + RecentUsageStripLayout.stripCurveHeight - 3) * 2)
        #expect(!chart.ticks.isEmpty)
        for tick in chart.ticks {
            let x = Int((tick.x * RecentUsageStrip.width).rounded()) * 2
            let mark = try #require(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
            let beside = try #require(bitmap.colorAt(x: x - 2, y: y)?.usingColorSpace(.sRGB))
            #expect(mark.redComponent < beside.redComponent)
        }
    }

    /// A live dashboard beside an independently themed panel in the same window.
    @Test(arguments: [false, true])
    @MainActor func panelPaletteTracksAppearanceInPlace(gate: Bool) async throws {
        let fixture = PanelFixture(.init(id: "appearance"), appliesAppearance: gate)
        defer { fixture.tearDown() }
        let preference = fixture.state.appearance
        preference.select(.system)
        let pair = HStack(spacing: 0) {
            PanelRootView(layout: ModernPanelLayout())
            ModernPanelView().environment(\.modernTheme, .light)
        }.environment(fixture.state).environmentObject(fixture.updater)
        let host = OffscreenHost(pair, size: CGSize(width: 2 * ModernTheme.panelWidth, height: 620))
        let menu = fixture.state.modernPanel.filterMenu
        menu.open(.time)
        menu.customDraft = (RecentUsageFixtures.now, RecentUsageFixtures.now)

        func check(dashboardIsLight: Bool) async throws {
            try await host.settle()
            let pixels = try #require(NSBitmapImageRep(data: host.png(scale: 2)))
            for (x, light) in [(10, dashboardIsLight), (1050, true)] {
                let color = try #require(pixels.colorAt(x: x, y: 32)?.usingColorSpace(.sRGB))
                let red = color.redComponent
                #expect(color.alphaComponent > 0.99)
                #expect(light ? red > 0.85 : red < 0.15, "At x=\(x), red=\(red), expected light=\(light)")
            }
            // Both panels have the custom-date menu open. Already-mounted AppKit
            // fields must also change ink when the SwiftUI environment changes.
            let fields = host.dateFields
            #expect(fields.count == 4)
            let darkInk = fields.filter { ($0.textColor.usingColorSpace(.sRGB)?.redComponent ?? 1) < 0.2 }
            #expect(darkInk.count == (dashboardIsLight ? 4 : 2))
        }

        preference.updateSystem(try #require(NSAppearance(named: .aqua)))
        try await check(dashboardIsLight: gate)
        preference.updateSystem(try #require(NSAppearance(named: .darkAqua)))
        try await check(dashboardIsLight: false)
        preference.select(.light)
        try await check(dashboardIsLight: gate)
        preference.select(.dark)
        try await check(dashboardIsLight: false)
    }

    @Test(.enabled(if: PanelSnapshot.isEnabled))
    @MainActor func quotaSectionResizesAnOpenPanel() async throws {
        let fixture = PanelFixture(PanelScene(id: "quota-section-toggle", title: "订阅配额开关"))
        defer { fixture.tearDown() }
        let height = HeightBox()
        let panel = PanelRootView(layout: ModernPanelLayout()) { height.value = $0 }
            .environment(fixture.state)
            .environmentObject(fixture.updater)
        let host = OffscreenHost(panel, size: CGSize(width: ModernTheme.panelWidth, height: 620))

        for (visible, expectedHeight) in [(true, CGFloat(605)), (false, 394), (true, 605)] {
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
            ModernSyncStatus()
            ModernSpinner(size: 13)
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
                                                       height: RecentUsageStripLayout.bodyHeight + 2 * margin))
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
            let y = Int((margin + RecentUsageStripLayout.stripTop + RecentUsageStripLayout.stripHeight + RecentUsageStripLayout.stripGap + endY) * 2)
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
        try await renderScenes(theme: .dark, to: directory)
        if ProcessInfo.processInfo.environment["VIBE_USAGE_RENDER_PANEL_LIGHT"] == "1" {
            try await renderScenes(theme: .light, to: directory.appendingPathComponent("浅色", isDirectory: true))
        }
    }

    @MainActor private func renderScenes(theme: ModernTheme, to directory: URL) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let wanted = ProcessInfo.processInfo.environment["VIBE_USAGE_RENDER_SCENES"]
            .map { Set($0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }) }
        // The quota samples were observed at 11:53 (Codex resets at 13:20).
        // The usage chart in the design looks back from the fixture’s 15:42.
        let sampleTime = try #require(Calendar.current.date(bySettingHour: 11, minute: 53, second: 0,
                                                            of: RecentUsageFixtures.now))
        for var scene in PanelScene.scenes where wanted?.contains(scene.id) ?? true {
            scene.quotaPreview.now = sampleTime
            let fixture = PanelFixture(scene, now: sampleTime)
            defer { fixture.tearDown() }
            try await fixture.prepare()
            let png = try await PanelSnapshot.render(fixture: fixture, maxHeight: scene.maxHeight,
                                                     scrolledToEnd: scene.scrolledToEnd, theme: theme)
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
            var distributionMetric: MetricMode = .tokens
            /// The height of a scrolling area around the grid (a short screen).
            var viewport: CGFloat?
        }
        let crops = [
            Crop(id: "135d", usage: .today, open: .model),
            Crop(id: "135d-viewport", usage: .today, open: .model, viewport: 252),
            Crop(id: "135d-up", usage: .many, open: .tool),
            Crop(id: "135d-scroll", usage: .many, open: .model),
            Crop(id: "135-faded", usage: .today, faded: true),
            // Large spends in the rings' centers and the rows.
            Crop(id: "135-cost-5", usage: .spend(71_711.27), distributionMetric: .cost),
            Crop(id: "135-cost-6", usage: .spend(123_456.78), distributionMetric: .cost),
            Crop(id: "135-cost-7", usage: .spend(1_234_567.89), distributionMetric: .cost),
            Crop(id: "135-cost-empty", usage: PanelUsage.none, distributionMetric: .cost),
            // A card over a billion Token (#298), its small rows at their own
            // size (#307), and a card in thousands.
            Crop(id: "298-billion", usage: .billion),
            Crop(id: "307-billion", usage: .billionSmallRows, open: .model),
            Crop(id: "307-thousand", usage: .thousands),
        ]
        let wanted = ProcessInfo.processInfo.environment["VIBE_USAGE_RENDER_SCENES"]
            .map { Set($0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }) }
        var themes: [(ModernTheme, URL)] = [(.dark, directory)]
        if ProcessInfo.processInfo.environment["VIBE_USAGE_RENDER_PANEL_LIGHT"] == "1" {
            let light = directory.appendingPathComponent("浅色", isDirectory: true)
            try FileManager.default.createDirectory(at: light, withIntermediateDirectories: true)
            themes.append((.light, light))
        }
        for (theme, directory) in themes {
            for crop in crops where wanted?.contains(crop.id) ?? true {
                let fixture = PanelFixture(PanelScene(id: crop.id, title: crop.id, usage: crop.usage, distributionMetric: crop.distributionMetric))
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
                                                                viewport: crop.viewport, theme: theme, change: fade)
                let url = directory.appendingPathComponent("\(crop.id).png")
                try png.write(to: url)
                print("[panel-snapshot] \(crop.id) → \(url.path)")
            }
        }
    }

    /// The classic panel without a linked account, 520 wide at its own
    /// height (#303), in the three sign-in steps it shares with the new panel.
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
                size: CGSize(width: ModernTheme.panelWidth, height: try await fixture.classicWindowHeight())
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
    var title: String = ""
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
    /// The year-end review switch every usage answer of the scene carries.
    var yearReview: YearReview?
    var refreshing: Set<ProviderRateLimit.Provider> = []
    /// The screen's limit; finite values show the scrolling middle.
    var maxHeight: CGFloat = .infinity
    /// The device sign-in's step (unlinked scenes).
    var signIn: SignIn = .idle
    /// Usage the fixture server answers with; nil = never asked (no figures).
    var usage: PanelUsage?
    /// 12-04 起默认 24H（Hogan）。
    var timeRange: TimeRange = .oneDay
    var filters: FilterState = .init()
    /// Token / 费用 of the details cards; unset ones are Token.
    var distributionMetric: MetricMode = .tokens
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

    private static let eight: [ProviderRateLimit.Provider] = [
        .claudeCode, .codex, .antigravity, .kimiCode, .cursor, .grok, .opencodeGo, .zCode,
    ]

    static let scenes: [PanelScene] = [
        PanelScene(id: "01-平时（4 个订阅）",
                   recent: .init()),
        PanelScene(id: "02-点了 Codex-近期消耗只算 Codex",
                   selected: .codex, recent: .init()),
        PanelScene(id: "03-2 个订阅",
                   subscriptions: [.codex, .claudeCode], recent: .init(), quotas: .codexRedClaudeNormal),
        PanelScene(id: "04-8 个订阅-收起成其余 5 个",
                   subscriptions: eight, recent: .init()),
        PanelScene(id: "05-用完了、要登录、读不到、不走订阅",
                   subscriptions: [.codex, .claudeCode, .cursor, .kimiCode], recent: .init(), quotas: .special),
        PanelScene(id: "06-还没有订阅",
                   subscriptions: [], recent: .init()),
        PanelScene(id: "07-8 个订阅-点开其余",
                   subscriptions: eight, recent: .init(), quotaPreview: .init(overviewExpanded: true)),
        PanelScene(id: "08-点开其余后指着 Kimi",
                   subscriptions: eight, recent: .init(), quotaPreview: .init(hoveredOverviewBadge: .kimiCode, overviewExpanded: true)),
        PanelScene(id: "09-指着 Codex-浮层",
                   recent: .init(), quotaPreview: .init(hoveredOverviewBadge: .codex)),
        PanelScene(id: "10-指着 Claude-5h、7d、Fable、额外",
                   recent: .init(), quotas: .claudeExtra, quotaPreview: .init(hoveredOverviewBadge: .claudeCode)),
        PanelScene(id: "11-点开详情",
                   expanded: true, recent: .init()),
        PanelScene(id: "12-详情切到费用",
                   expanded: true, usage: .today, distributionMetric: .cost),
        PanelScene(id: "13-模型分布点开其余 3 个",
                   expanded: true, usage: .today, quotaPreview: .init(detailsOpenRemainder: .model)),
        PanelScene(id: "14-曲线是 Token",
                   recent: .init(hero: .token)),
        PanelScene(id: "15-曲线是活跃",
                   recent: .init(hero: .activeTime)),
        PanelScene(id: "16-30 天-数字较长",
                   recent: .init(range: .thirtyDays)),
        PanelScene(id: "17-费用换成人民币",
                   recent: .init(range: .thirtyDays, cny: true)),
        PanelScene(id: "18-指着曲线画的那个数字",
                   recent: .init(preview: .init(heroHovered: true))),
        PanelScene(id: "19-指着曲线",
                   recent: .init(preview: .init(hoveredSlot: 2))),
        PanelScene(id: "20-指着活跃",
                   recent: .init(preview: .init(activityHovered: true))),
        PanelScene(id: "21-换周期-旧的变淡",
                   recent: .init(loading: .switching(.sevenDays))),
        PanelScene(id: "22-第一次打开-还没读出来",
                   expanded: true, loading: true),
        PanelScene(id: "23-这段时间没有用量",
                   expanded: true, usage: PanelUsage.none),
        PanelScene(id: "24-读取失败",
                   expanded: true, failedRead: true),
        PanelScene(id: "25-花了 71711 美元",
                   expanded: true, usage: .spend(71_711.27), distributionMetric: .cost),
        PanelScene(id: "26-没登录",
                   linked: false, lastSyncMinutesAgo: nil),
        PanelScene(id: "27-登录-等浏览器确认",
                   linked: false, lastSyncMinutesAgo: nil, signIn: .waiting),
        PanelScene(id: "28-登录没成功",
                   linked: false, lastSyncMinutesAgo: nil, signIn: .failed),
        PanelScene(id: "29-顶栏-发现更新",
                   hasUpdate: true),
        PanelScene(id: "30-页脚-同步中",
                   syncStatus: .syncing, recent: .init()),
        PanelScene(id: "31-页脚-同步出错",
                   syncStatus: .error("同步失败: 连不上服务器"), recent: .init()),
        PanelScene(id: "32-放不下时-中间滚动",
                   expanded: true, maxHeight: 640, usage: .today),
        PanelScene(id: "33-放不下时-滚到底",
                   expanded: true, maxHeight: 640, usage: .today, scrolledToEnd: true),
        PanelScene(id: "34-网络暂停且无数字", recent: .init(), quotas: .codexPausedEmpty),
        PanelScene(id: "35-组织策略关闭读取且无数字", recent: .init(), quotas: .claudePolicy),
        PanelScene(id: "36-网络暂停并保留缓存", recent: .init(), quotas: .codexPausedKept,
                   quotaPreview: .init(hoveredOverviewBadge: .codex)),
        PanelScene(id: "37-组织策略关闭读取并保留桌面端记录", recent: .init(), quotas: .claudePolicyKept,
                   quotaPreview: .init(hoveredOverviewBadge: .claudeCode)),
        PanelScene(id: "38-读取超时后显示缓存", recent: .init(), quotas: .claudeStale,
                   quotaPreview: .init(hoveredOverviewBadge: .claudeCode)),
        PanelScene(id: "39-读取超时后显示桌面端记录", recent: .init(), quotas: .savedReading(.claudeCode, .desktopRecord, timedOut: true),
                   quotaPreview: .init(hoveredOverviewBadge: .claudeCode)),
        PanelScene(id: "40-读取超时后显示本地日志", recent: .init(), quotas: .savedReading(.grok, .localLog, timedOut: true),
                   quotaPreview: .init(hoveredOverviewBadge: .grok)),
        PanelScene(id: "41-正常显示缓存", recent: .init(), quotas: .savedReading(.codex, .cache, timedOut: false),
                   quotaPreview: .init(hoveredOverviewBadge: .codex)),
        PanelScene(id: "42-正常显示桌面端记录", recent: .init(), quotas: .savedReading(.claudeCode, .desktopRecord, timedOut: false),
                   quotaPreview: .init(hoveredOverviewBadge: .claudeCode)),
        PanelScene(id: "43-正常显示本地日志", recent: .init(), quotas: .savedReading(.grok, .localLog, timedOut: false),
                   quotaPreview: .init(hoveredOverviewBadge: .grok)),
        PanelScene(id: "44-读取超时且无数字", recent: .init(), quotas: .cursorReadFailed,
                   quotaPreview: .init(hoveredOverviewBadge: .cursor)),
        PanelScene(id: "45-配额 CLI 版本不兼容", subscriptions: [.codex, .kimiCode], recent: .init(), quotas: .kimiIncompatible,
                   quotaPreview: .init(hoveredOverviewBadge: .kimiCode)),
        PanelScene(id: "46-首次读取额度中", refreshing: [.cursor], recent: .init(), quotas: .cursorLoading),
        PanelScene(id: "47-单订阅行内短名和浮层全名", subscriptions: [.opencodeGo], recent: .init(),
                   quotaPreview: .init(hoveredOverviewRow: .opencodeGo, hoveredOverviewBadge: .opencodeGo)),
        PanelScene(id: "48-指着 Cursor-额度拆分", recent: .init(), quotas: .cursorBreakdown,
                   quotaPreview: .init(hoveredOverviewRow: .cursor, hoveredOverviewBadge: .cursor)),
        // Collapsed, pointing at 「其余 N 个」: the popover belongs to the first
        // hidden row's anchor (#255; `PanelInteractionTests` checks the ids).
        PanelScene(id: "49-收起时指着其余 2 个-都只有 7d", subscriptions: [.claudeCode, .codex, .antigravity, .cursor, .grok],
                   recent: .init(), quotas: .foldedWeekly, quotaPreview: .init(hoveredOverviewBadge: .cursor)),
        PanelScene(id: "50-8 个订阅收起时指着其余 5 个", subscriptions: eight, recent: .init(),
                   quotaPreview: .init(hoveredOverviewBadge: .kimiCode)),
        // #257: the big numbers' one decimal and the 平均并行 hovers.
        PanelScene(id: "51-曲线是活跃-指着某个小时",
                   recent: .init(hero: .activeTime, preview: .init(hoveredSlot: 19))),
        PanelScene(id: "52-90 天-指着活跃-时长较长",
                   recent: .init(range: .ninetyDays, preview: .init(activityHovered: true))),
        PanelScene(id: "53-30 天-Token 换成万、亿",
                   recent: .init(range: .thirtyDays, hero: .token, chineseTokens: true)),
        PanelScene(id: "54-指着活跃-浮层盖住峰值标签",
                   recent: .init(range: .today, hero: .token, chineseTokens: true, onlyActiveHour: 10,
                                 preview: .init(activityHovered: true))),
        PanelScene(id: "55-页脚-未链接", linked: false, syncStatus: .error("同步超时")),
        PanelScene(id: "56-页脚-同步出错长原因", syncStatus: .error(
            "同步失败: 本地同步工具读取历史记录时崩溃（RangeError: Invalid string length）。请更新 @vibe-cafe/vibe-usage 后重试；订阅配额监控可在设置中单独开启或关闭。"
        ), recent: .init()),
        PanelScene(id: "57-曲线是缓存", recent: .init(hero: .cached, preview: .init(hoveredSlot: 18))),
        PanelScene(id: "58-30 天-峰在中间偏右时指着活跃",
                   recent: .init(range: .thirtyDays, hero: .token, chineseTokens: true,
                                 preview: .init(activityHovered: true))),
        PanelScene(id: "59-今天-峰值标签贴左边",
                   recent: .init(range: .today, peakAtMidnight: true)),
        PanelScene(id: "60-7 天-指着费用",
                   recent: .init(range: .sevenDays, preview: .init(heroHovered: true))),
        PanelScene(id: "61-30 天-指着 Token",
                   recent: .init(range: .thirtyDays, hero: .token, preview: .init(heroHovered: true))),
        PanelScene(id: "62-30 天-指着缓存",
                   recent: .init(range: .thirtyDays, hero: .cached, preview: .init(heroHovered: true))),
        PanelScene(id: "63-30 天-有 Token 但费用全零",
                   recent: .init(range: .thirtyDays, thirtyDaySpend: 0)),
        PanelScene(id: "64-30 天-指着 Token 峰顶",
                   recent: .init(range: .thirtyDays, hero: .token, preview: .init(hoveredSlot: 18))),
        PanelScene(id: "65-有用量但活跃为零-曲线是活跃",
                   recent: .init(hero: .activeTime, noActiveTime: true)),
        PanelScene(id: "66-要在各家应用里登录",
                   subscriptions: [.claudeCode, .codex, .kimiCode, .antigravity], recent: .init(),
                   quotas: .vendorSignIns),
        PanelScene(id: "67-Grok、OpenCode 要登录-Cursor 去登录-ZCode 去设置",
                   subscriptions: [.grok, .opencodeGo, .cursor, .zCode], recent: .init(),
                   quotas: .grokOpenCodeCursorZCodeSignIns),
        PanelScene(id: "68-OpenCode 登录过期-打开后自动显示", subscriptions: [.opencodeGo], recent: .init(),
                   quotas: .openCodeExpired),
        PanelScene(id: "69-顶栏-年终总结",
                   yearReview: YearReview(year: 2026, show: true), recent: .init()),
        PanelScene(id: "70-顶栏-发现更新和年终总结",
                   hasUpdate: true, yearReview: YearReview(year: 2026, show: true), recent: .init()),
        PanelScene(id: "71-系统代理没响应-没有旧数字",
                   syncStatus: .paused("系统代理没响应，已暂停同步"), recent: .init(), quotas: .proxyUnresolvedEmpty),
        PanelScene(id: "72-系统代理没响应-保留旧数字",
                   syncStatus: .paused("系统代理没响应，已暂停同步"), recent: .init(), quotas: .proxyUnresolvedKept(.cache)),
        PanelScene(id: "73-系统代理没响应-保留旧数字-指着 Codex",
                   syncStatus: .paused("系统代理没响应，已暂停同步"), recent: .init(), quotas: .proxyUnresolvedKept(.cache),
                   quotaPreview: .init(hoveredOverviewBadge: .codex)),
        PanelScene(id: "74-Antigravity 没有返回额度-指着看旧数字多久前",
                   subscriptions: [.claudeCode, .codex, .antigravity, .cursor], recent: .init(),
                   quotas: .antigravityNoAnswer, quotaPreview: .init(hoveredOverviewBadge: .antigravity)),
        PanelScene(id: "75-Antigravity 没有返回额度-显示两小时前的数字",
                   subscriptions: [.claudeCode, .codex, .antigravity, .cursor], recent: .init(),
                   quotas: .antigravityNoAnswer),
    ]
}

/// What 近期消耗 shows in a scene.
struct RecentUsageScene {
    var range: TimeRange = .oneDay  // 12-04 起默认 24H
    var hero: RecentUsageMetric = .cost
    var cny = false
    var chineseTokens = false
    var filters = FilterState()
    /// No usage in the period (134s).
    var empty = false
    /// The custom range is a single day (`RecentUsageFixtures.customDay`).
    var singleCustomDay = false
    /// The active-time read fails.
    var activityFails = false
    /// Usage as usual, but the active-time read answers zero.
    var noActiveTime = false
    /// Limit today's activity to one hourly slot (10:00 has 48m at 1.4×).
    var onlyActiveHour: Int?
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
    let updater: UpdaterViewModel
    let scene: PanelScene
    private let reads: FixtureReads
    private var pending: [Task<Void, Never>] = []
    /// Runs once the rendered view has laid out with the loaded data: the
    /// switch to a period that is still loading (134r) must find the view
    /// already showing the previous one.
    private(set) var afterFirstLayout: (@MainActor () async throws -> Void)?
    private let defaults: UserDefaults
    private let suite: String

    init(_ scene: PanelScene, now: Date = Date(), appliesAppearance: Bool = AppConfig.appliesAppearancePreference) {
        self.scene = scene
        // A domain in a temporary folder, not ~/Library/Preferences (#126).
        suite = TestPreferences.makeDomain("PanelSnapshot")
        defaults = UserDefaults(suiteName: suite)!
        updater = UpdaterViewModel(defaults: defaults)
        defaults.set(true, forKey: QuotaSelectionPreferences.initializedKey)
        defaults.set(scene.subscriptions.map(\.rawValue), forKey: QuotaSelectionPreferences.selectedIDsKey)
        defaults.set(scene.subscriptions.map(\.rawValue), forKey: QuotaSelectionPreferences.orderKey)
        if let minutes = scene.lastSyncMinutesAgo {
            defaults.set((scene.quotaPreview.now == nil ? now : Date()).addingTimeInterval(-minutes * 60), forKey: AppState.lastSuccessfulSyncKey)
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
            usageFetcher: { [yearReview = scene.yearReview] _, _, range in
                var response: UsageResponse
                if let recent {
                    try await reads.waitIfHanging()
                    if await reads.fails { throw URLError(.timedOut) }
                    if range == .days(30), let cost = recent.thirtyDaySpend {
                        response = PanelUsage.spend(cost).response(for: range, now: RecentUsageFixtures.now)
                    } else {
                        response = RecentUsageFixtures.response(for: range, empty: reads.empty,
                                                                peakAtMidnight: reads.peakAtMidnight)
                    }
                } else {
                    guard let usage else { throw URLError(.notConnectedToInternet) }
                    response = usage.response(for: range, now: now)
                }
                response.yearReview = yearReview
                return response
            },
            activityFetcher: { _, _, range, _, hourly in
                guard let recent else { throw URLError(.notConnectedToInternet) }
                try await reads.waitIfHanging()
                if await reads.activityFails { throw URLError(.timedOut) }
                return RecentUsageFixtures.activity(for: range, hourly: hourly, empty: reads.empty || recent.noActiveTime,
                                                    peakAtMidnight: reads.peakAtMidnight, onlyActiveHour: recent.onlyActiveHour)
            },
            quotaDefaults: defaults,
            zCodeAPIKeyStore: FixtureZCodeKeys(),
            quotaProductDiscoverer: {
                QuotaProductRegistry.catalog.map { QuotaProduct(provider: $0.0, availability: $0.1, isDetected: true) }
            },
            // Its own preference domain with the external-test rollout (a
            // fresh domain starts on the new panel, in Debug and Release)
            // unless the scene names another (`styleRollout`).
            interfaceStyle: InterfaceStylePreference(domain: suite, rollout: scene.styleRollout,
                                                     appliesAppearancePreference: appliesAppearance),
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
        state.modernPanel.distributionMetric = scene.distributionMetric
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

extension PanelFixture {
    /// The height `MenuBarController` gives this fixture's classic window:
    /// 620 pt, or the signed-out view's own height (#303), as reported by
    /// the view after a layout.
    @MainActor func classicWindowHeight() async throws -> CGFloat {
        guard !state.isConfigured else { return PopoverPanelSize.classicHeight }
        final class Report { var height: CGFloat? }
        let report = Report()
        let host = OffscreenHost(PanelRootView(layout: ModernPanelLayout(), onClassicHeightChange: { report.height = $0 })
            .environment(state).environmentObject(updater),
            size: CGSize(width: PopoverPanelSize.baseWidth, height: PopoverPanelSize.classicHeight))
        try await host.settle()
        return PopoverPanelSize.target(skin: nil, style: .classic, modernHeight: 0,
                                       classicSignedOutHeight: report.height, maxHeight: .infinity).height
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
                       scale: CGFloat = 2, theme: ModernTheme = .dark) async throws -> Data {
        let host = try await panelHost(fixture: fixture, maxHeight: maxHeight, theme: theme,
                                       appearance: theme == .light ? .aqua : .darkAqua)
        if scrolledToEnd {
            host.scrollToEnd()
            try await host.settle()
        }
        return try host.png(scale: scale)
    }

    static func renderCostPeriodSwitch(fixture: PanelFixture, appearance: NSAppearance.Name) async throws
        -> (before: Data, after: Data) {
        // Exercise the gate-closed dark panel in both host appearances.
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
        fixture: PanelFixture, maxHeight: CGFloat, theme: ModernTheme = .dark,
        appearance: NSAppearance.Name = .darkAqua,
        onPreferredHeightChange: @escaping (CGFloat) -> Void = { _ in }
    ) async throws -> OffscreenHost<some View> {
        var preview = fixture.scene.recent?.preview ?? RecentUsagePreview()
        preview.now = RecentUsageFixtures.now
        let reported = HeightBox()
        let measuring = ModernPanelView(maxHeight: maxHeight) { reported.value = $0 }
            .environment(\.modernTheme, theme)
            .environment(fixture.state)
            .environment(\.displayScale, 2)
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
            .environment(\.modernTheme, theme)
            .environment(fixture.state)
            .environment(\.displayScale, 2)
            .environment(\.recentUsagePreview, preview)
            .environmentObject(fixture.updater)
            .environment(\.modernQuotaPreview, fixture.scene.quotaPreview)
            .frame(width: ModernTheme.panelWidth, height: height)
            .clipShape(RoundedRectangle(cornerRadius: ModernTheme.panelCornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: ModernTheme.panelCornerRadius, style: .continuous)
                    .stroke(theme == .light ? theme.text.opacity(0.1) : Color.black.opacity(0.5), lineWidth: 1)
            )
            .shadow(color: .black.opacity(theme == .light ? 0.14 : 0.28), radius: 16, y: 12)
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
                              viewport: CGFloat? = nil, theme: ModernTheme = .dark,
                              change: (@MainActor (AppState) -> Void)? = nil) async throws -> Data {
        let grid = ModernDetailsSection(openRemainder: openRemainder)
            .padding(.horizontal, ModernTheme.textInset)
            .padding(.vertical, 12)
            .frame(width: ModernTheme.panelWidth, alignment: .top)
        let fullHeight: CGFloat = 469 + 24
        let details = Group {
            if let viewport {
                ScrollView(.vertical) { grid }
                    .scrollIndicators(.never)
                    .frame(height: viewport)
            } else {
                grid
            }
        }
        .background(theme.panel)
        .environment(\.modernTheme, theme)
        .environment(\.colorScheme, theme == .light ? .light : .dark)
        .environment(fixture.state)
        .padding(margin)
        .background(board)
        let size = CGSize(width: ModernTheme.panelWidth + 2 * margin, height: (viewport ?? fullHeight) + 2 * margin)
        let host = OffscreenHost(details, size: size, appearance: theme == .light ? .aqua : .darkAqua)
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

/// Use the design board’s 2× backing even on a headless or 1× display.
private final class PanelSnapshotWindow: NSWindow {
    override var backingScaleFactor: CGFloat { 2 }
}

/// A borderless window that is never ordered on screen, hosting SwiftUI the
/// way the app does (an `NSHostingView` content view, no intrinsic sizing).
/// `cacheDisplay` draws it into a bitmap; AppKit-backed views such as the
/// panel's `ScrollView` draw too, which `ImageRenderer` cannot do.
@MainActor
final class OffscreenHost<Content: View> {
    private let window: NSWindow
    let host: NSHostingView<Content>

    init(_ content: Content, size: CGSize, appearance: NSAppearance.Name = .darkAqua) {
        _ = NSApplication.shared
        host = NSHostingView(rootView: content)
        host.sizingOptions = []
        window = PanelSnapshotWindow(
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

    var dateFields: [NSDatePicker] {
        func collect(in view: NSView) -> [NSDatePicker] {
            if let picker = view as? NSDatePicker { return [picker] }
            return view.subviews.flatMap { collect(in: $0) }
        }
        return collect(in: host)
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
