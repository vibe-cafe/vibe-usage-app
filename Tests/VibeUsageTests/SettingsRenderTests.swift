// Debug only: the fixtures use Debug-only hooks (a forced interface style,
// sample usage, the test-build diagnostic export row).
#if DEBUG
import AppKit
import SwiftUI
import Testing
@testable import VibeUsage

/// Off-screen renders of the Settings window, one PNG per page and state, for
/// design review. Opt-in:
///
///     VIBE_USAGE_RENDER_SETTINGS=<dir> swift test --filter SettingsRenderTests
///
/// Fixtures only: in-memory preferences, a fake Keychain and CLI, no shared
/// config, no desktop picture (the preview draws its fallback gradient), no
/// network. Each window is drawn with `NSHostingView.cacheDisplay`, so text
/// fields and scroll views render like the real window, with the bundled
/// fonts the modern style uses.
@MainActor
@Suite(.serialized)
struct SettingsRenderTests {
    nonisolated static let outputDirectory = ProcessInfo.processInfo.environment["VIBE_USAGE_RENDER_SETTINGS"]
    nonisolated static let lightDirectory = ProcessInfo.processInfo.environment["VIBE_USAGE_RENDER_SETTINGS_LIGHT"]
    nonisolated static let classicLightDirectory = ProcessInfo.processInfo.environment["VIBE_USAGE_RENDER_SETTINGS_CLASSIC_LIGHT"]

    @Test
    func mountedSettingsViewsHaveIndependentPalettes() async throws {
        let state = SettingsRenderState(name: "appearance", page: .appearance, appearancePicker: true)
        let first = try SettingsRenderFixture(style: .classic, state: state)
        defer { first.cleanUp() }
        let second = try SettingsRenderFixture(style: .modern, state: state)
        defer { second.cleanUp() }
        second.appState.appearance.select(.light)
        let pair = HStack(spacing: 0) {
            first.window.frame(width: 700)
            second.window.frame(width: 700)
        }
        let host = OffscreenHost(pair, size: CGSize(width: 1400, height: 460))

        func check(firstLight: Bool, secondLight: Bool) async throws {
            try await host.settle()
            let pixels = try #require(NSBitmapImageRep(data: host.png(scale: 2)))
            for (x, light) in [(6, firstLight), (1406, secondLight)] {
                let color = try #require(pixels.colorAt(x: x, y: 600)?.usingColorSpace(.sRGB))
                #expect(color.alphaComponent > 0.99)
                #expect(light ? color.redComponent > 0.85 : color.redComponent < 0.15)
            }
        }
        try await check(firstLight: false, secondLight: true)
        first.appState.appearance.select(.light)
        second.appState.appearance.select(.dark)
        try await check(firstLight: true, secondLight: false)
    }

    /// The light design sheets, plus the lifted quota row. Both user
    /// channels and both base panel styles use the production theme selection.
    @Test(.enabled(if: lightDirectory != nil))
    func renderLightSettings() async throws {
        let directory = URL(fileURLWithPath: Self.lightDirectory!, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        NSApp.applicationIconImage = Self.appIcon
        #expect(AppFonts.register(from: .appResources) == AppFonts.fileNames)
        let pages: [(name: String, fixture: String, height: CGFloat)] = [
            ("通用", "general", 460),
            ("外观-皮肤关闭", "appearance", 460),
            ("外观-皮肤关闭选了经典", "appearance-picker", 460),
            ("外观-原生面板", "appearance-native", 460),
            ("外观-自定义皮肤", "appearance-skins", 600),
            ("外观-皮肤出问题", "appearance-failed", 600),
            ("外观-选着皮肤-真实窗口高度第一屏", "appearance-first-screen", 460),
            ("订阅配额", "quotas", 520),
            ("订阅配额-各种状态", "quotas-status", 520),
            ("订阅配额-展开Cursor", "quotas-cursor", 560),
            ("订阅配额-下拉菜单", "quotas-menu", 620),
            ("用量来源", "sources", 560),
            ("用量来源-正在收集反馈", "sources-feedback", 560),
            ("数据同步", "sync", 460),
            ("数据同步-出错", "sync-error", 460),
            ("数据目录", "directories-roots", 520),
            ("关于", "about", 790),
        ]
        for page in pages {
            var state = try #require(SettingsRenderState.all.first { $0.name == page.fixture })
            state.appearancePicker = true
            let style: InterfaceStyle = page.fixture == "appearance-picker" ? .classic : .modern
            let fixture = try SettingsRenderFixture(style: style, state: state)
            defer { fixture.cleanUp() }
            fixture.appState.appearance.select(.light)
            await fixture.prepare()
            let host = OffscreenHost(fixture.window, size: CGSize(width: 700, height: page.height), appearance: .aqua)
            try await host.settle()
            try host.png(scale: 2).write(to: directory.appending(path: "\(page.name).png"))
        }
        let theme = SettingsTheme.modernLight
        let drag = QuotaDragPreview(provider: .codex, isOn: true, status: (.ok, "已检测"), theme: theme)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(theme.background)
        let host = OffscreenHost(drag, size: CGSize(width: 500, height: 100), appearance: .aqua)
        try await host.settle()
        try host.png(scale: 2).write(to: directory.appending(path: "订阅配额-拖动预览.png"))
    }

    /// Classic light (#274): every page and state of the classic window with
    /// the appearance picker shown and 浅色 chosen, both drag previews, and
    /// the window beside the light classic panel (订阅配额 and 外观). The
    /// classic egress menu and the skin ⋯ menu are native menus, which do
    /// not draw off screen; they follow the window's aqua appearance.
    @Test(.enabled(if: classicLightDirectory != nil))
    func renderClassicLightSettings() async throws {
        let directory = URL(fileURLWithPath: Self.classicLightDirectory!, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        NSApp.applicationIconImage = Self.appIcon
        #expect(AppFonts.register(from: .appResources) == AppFonts.fileNames)

        for (index, base) in SettingsRenderState.all.enumerated() {
            var state = base
            state.appearancePicker = true
            // The picker adds its card above 面板.
            let extra: CGFloat = base.page == .appearance && !base.appearancePicker ? 130 : 0
            let fixture = try SettingsRenderFixture(style: .classic, state: state)
            defer { fixture.cleanUp() }
            fixture.appState.appearance.select(.light)
            let theme = fixture.appState.interfaceStyle.settingsTheme
            #expect(theme.style == .classic && theme.appearance == .light)
            await fixture.prepare()
            let captures = AppearancePanelThumbnails.captureCount
            let host = OffscreenHost(fixture.window, size: CGSize(width: 700, height: state.height + extra), appearance: .aqua)
            try await Self.settle(host, thumbnailsSince: state.page == .appearance ? captures : nil)
            let name = String(format: "%02d", index + 1) + "-\(state.page.title)-\(state.name).png"
            try host.png(scale: 2).write(to: directory.appending(path: name))
        }

        let theme = SettingsTheme.classicLight
        let drags = VStack(spacing: 20) {
            QuotaDragPreview(provider: .codex, isOn: true, status: (.ok, "已检测"), theme: theme)
            QuotaDragPreview(provider: .grok, isOn: false, status: (.warning, "需登录"), theme: theme)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.background)
        let dragHost = OffscreenHost(drags, size: CGSize(width: 500, height: 160), appearance: .aqua)
        try await dragHost.settle()
        try dragHost.png(scale: 2).write(to: directory.appending(path: "订阅配额-拖动预览.png"))

        for (page, fixtureName) in [(SettingsPage.quotas, "quotas"), (.appearance, "appearance-picker")] {
            let panel = PanelFixture(PanelScene(id: "classic-light", lastSyncMinutesAgo: nil, recent: .init(), styleRollout: .released))
            defer { panel.tearDown() }
            try #require(panel.state.interfaceStyle.current == .classic)
            try await panel.prepare()
            panel.state.selectQuotaTab(panel.scene.subscriptions[0])
            var state = try #require(SettingsRenderState.all.first { $0.name == fixtureName })
            state.appearancePicker = true
            let settings = try SettingsRenderFixture(style: .classic, state: state)
            defer { settings.cleanUp() }
            settings.appState.appearance.select(.light)
            await settings.prepare()
            let pair = HStack(alignment: .top, spacing: 40) {
                PopoverView()
                    .environment(\.classicPalette, .light)
                    .environment(panel.state)
                    .environmentObject(panel.updater)
                    .frame(width: 520, height: 620)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                settings.window
                    .frame(width: 700, height: 620)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .padding(40)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(white: 0.62))
            let captures = AppearancePanelThumbnails.captureCount
            let host = OffscreenHost(pair, size: CGSize(width: 1340, height: 700), appearance: .aqua)
            try await Self.settle(host, thumbnailsSince: page == .appearance ? captures : nil)
            try host.png(scale: 2).write(to: directory.appending(path: "并排-经典浅色面板与设置-\(page.title).png"))
        }
    }

    /// Settles a render; on 外观 also waits (up to 5 s) for the picker's two
    /// panel illustrations captured after `thumbnailsSince`.
    private static func settle<V: View>(_ host: OffscreenHost<V>, thumbnailsSince captures: Int?) async throws {
        try await host.settle()
        if let captures {
            let deadline = ContinuousClock.now + .seconds(5)
            while AppearancePanelThumbnails.captureCount - captures < 2, ContinuousClock.now < deadline {
                try await host.settle()
            }
        }
        try await host.settle()
    }

    @Test(arguments: [false, true])
    func usageSourcesLoadOnlyOnFirstVisit(opensDirectly: Bool) async throws {
        let fixture = try SettingsRenderFixture(
            style: .modern, state: .init(name: "first-visit", page: .general), updatesEnabled: false
        )
        defer { fixture.cleanUp() }
        actor Probe {
            var calls = 0
            func discover() -> Result<[UsageSourceCLIBridge.Source], UsageSourceCLIBridge.LoadFailure> {
                calls += 1
                return calls == 1 ? .failure(.timedOut) : .success([])
            }
        }
        let probe = Probe()
        let model = SettingsModel(appState: fixture.appState, configAccess: .init(
            load: { nil }, roots: { ["codex": ["/fixture"]] }
        )) { await probe.discover() }
        let navigation = fixture.navigation
        if opensDirectly { navigation.open(.page(.sources), zCodeKeyConfigured: false) }
        let view = SettingsView()
            .environment(fixture.appState)
            .environment(navigation)
            .environment(model)
            .environmentObject(fixture.updater)
            .environment(\.settingsStaticPreview, true)
        let host = OffscreenHost(view, size: SettingsTheme.windowSize)
        try await host.settle()
        try await waitForDashboard { model.extraRoots["codex"] == ["/fixture"] }
        if !opensDirectly {
            #expect(await probe.calls == 0)
            navigation.page = .sources
            try await host.settle()
        }
        try await waitForDashboard { model.usageSourcesState == .failed(.timedOut) }
        navigation.page = .general
        try await host.settle()
        navigation.page = .sources
        try await host.settle()
        #expect(await probe.calls == 1)
        await model.rediscoverUsageSources()
        #expect(model.usageSourcesState == .loaded([]))
        #expect(await probe.calls == 2)
    }

    @Test
    func duplicateSourceIDsKeepTheFirstRowAndRender() async throws {
        let fixture = try SettingsRenderFixture(
            style: .modern, state: .init(name: "duplicate-ids", page: .sources), updatesEnabled: false
        )
        defer { fixture.cleanUp() }
        let first = UsageSourceCLIBridge.Source(id: "codex", name: "First", detected: false)
        let duplicate = UsageSourceCLIBridge.Source(id: "codex", name: "Duplicate", detected: true)
        let merged = UsageSourceCLIBridge.Source(id: "cindy", name: "Cindy", detected: true, mergedInto: ["codex"])
        let rows = [first, duplicate, merged]
        let model = SettingsModel(appState: fixture.appState) { .success(rows) }
        await model.rediscoverUsageSources()
        #expect(model.usageSourcesState == .loaded([first, merged]))

        // Exercise the table's name lookup even when a fixture bypasses model filtering.
        fixture.model.usageSourcesState = .loaded(rows)
        let host = OffscreenHost(fixture.window, size: SettingsTheme.windowSize)
        try await host.settle()
        #expect(try !host.png(scale: 1).isEmpty)
    }

    @Test(arguments: [false, true])
    func cursorSignInBecomesAvailableWhenEnteringQuotas(opensDirectly: Bool) async throws {
        _ = NSApplication.shared
        let fixture = try SettingsRenderFixture(
            style: .modern, state: .init(name: "cursor-support", page: .general), updatesEnabled: false
        )
        defer { fixture.cleanUp() }

        if opensDirectly {
            fixture.navigation.open(.quotas(focus: .cursor), zCodeKeyConfigured: false)
        }

        let frame = CGRect(origin: .zero, size: SettingsTheme.windowSize)
        let host = NSHostingView(rootView: fixture.window)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }

        let login = fixture.appState.cursorLogin
        if !opensDirectly {
            for _ in 0..<4 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(!login.isAvailable)
            fixture.navigation.page = .quotas
        }
        for _ in 0..<100 where !login.isAvailable {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(login.isAvailable)
    }

    @Test(arguments: [InterfaceStyle.classic, .modern])
    func appearanceButtonsSwitchTheModeAndPanel(style: InterfaceStyle) async throws {
        _ = NSApplication.shared
        let f = SkinPanelFixture(style: style, appliesAppearancePreference: true)
        defer { f.clean() }
        await f.panel.refreshList()
        f.state.filters.models = ["private-model"]
        f.state.modernPanel.filterMenu.open(.time)
        f.state.modernPanel.selectedSubscription = .codex
        // Host the production controls directly so the off-screen scroll view does not virtualize its AX children.
        let controls = VStack {
            AppearanceChoices(preference: f.state.appearance, panelStyle: style)
            SettingsPanelTabs(panel: f.panel)
        }
        .environment(\.settingsTheme, SettingsTheme.of(style))
        .environment(f.state)
        .environment(\.skinPanel, f.panel)
        .environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: controls)
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 520, height: 800),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }

        func button(_ label: String, in element: AnyObject) -> AnyObject? {
            if element.accessibilityRole?() == .button,
               element.accessibilityLabel?() == label || element.accessibilityTitle?() == label {
                return element
            }
            for child in element.accessibilityChildren?() ?? [] {
                if let match = button(label, in: child as AnyObject) { return match }
            }
            return nil
        }
        func control(_ label: String) async throws -> AnyObject {
            host.layoutSubtreeIfNeeded()
            _ = host.accessibilityChildren()
            try await Task.sleep(for: .milliseconds(50))
            host.displayIfNeeded()
            return try #require(button(label, in: host), "Missing accessibility button: \(label)")
        }

        // `select` changes the mode and saves the choice in the same call, so a passing mode
        // check means the write was made. On CI the saved value has still read as the
        // previous choice at least 50 ms later (#292); why is not established. Give it up
        // to ten seconds to show, as `control(_:)` gives layout time. A write that never
        // lands still fails.
        func saved(_ expected: AppearanceMode) async throws -> String? {
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while true {
                let value = f.defaults.string(forKey: AppearancePreference.key)
                if value == expected.rawValue || ContinuousClock.now > deadline { return value }
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        for (label, mode) in [("浅色", AppearanceMode.light), ("深色", .dark), ("跟随系统", .system)] {
            let choice = try await control(label)
            #expect(choice.accessibilityPerformPress?() == true)
            let selected = try await control(label)
            #expect(selected.isAccessibilitySelected?() == true)
            #expect(f.state.appearance.mode == mode)
            let savedValue = try await saved(mode)
            #expect(savedValue == mode.rawValue)
        }
        #expect(f.reads.usage == 0 && f.reads.activity == 0)
        #expect(f.host.checksStarted == 0 && f.host.surfaces.isEmpty)
        #expect(f.state.filters.models == ["private-model"])
        #expect(f.state.modernPanel.selectedSubscription == .codex)
        #expect(f.state.modernPanel.filterMenu.submenu == .time)
        let custom = try await control("自定义皮肤")
        #expect(custom.accessibilityPerformPress?() == true)
        let selected = try await control("自定义皮肤")
        #expect(selected.isAccessibilitySelected?() == true)
        #expect(f.state.selectedSkinID == BuiltInSkins.minimalID)
        let native = try await control("原生面板")
        #expect(native.accessibilityPerformPress?() == true)
        let restored = try await control("原生面板")
        #expect(restored.isAccessibilitySelected?() == true)
        #expect(f.state.selectedSkinID == nil)
    }

    /// The fixture alone opens the gate. At the normal 700 pt window width the
    /// first tile spans x=211…351 (classic 207…346); the shared interior below
    /// its header must contain actual panel ink before any screenshot is saved.
    @Test
    func renderAppearanceThumbnails() async throws {
        _ = AppFonts.register(from: .appResources)
        let fixture = try SettingsRenderFixture(style: .modern, state: .init(
            name: "thumbnails", page: .appearance, appearancePicker: true
        ), updatesEnabled: false)
        defer { fixture.cleanUp() }
        // If the classic renderer takes its AppState from Settings, it draws a
        // wide white sign-in button near the top of the unlinked panel.
        fixture.appState.isConfigured = false
        fixture.appState.showQuotaSection = false
        let initialCaptures = AppearancePanelThumbnails.captureCount
        let host = OffscreenHost(fixture.window, size: SettingsTheme.windowSize)

        func red(_ bitmap: NSBitmapImageRep, _ x: Int, _ y: Int) throws -> CGFloat {
            let color = try #require(bitmap.colorAt(x: 2 * x, y: 2 * y)?.usingColorSpace(.sRGB))
            return color.redComponent
        }

        func checkTiles(style: InterfaceStyle, mode: AppearanceMode) async throws {
            var rendered: NSBitmapImageRep?
            let deadline = ContinuousClock.now + .seconds(3)
            repeat {
                try await host.settle()
                let bitmap = try #require(NSBitmapImageRep(data: host.png(scale: 2)))
                let hasInk = try (82...124).contains { y in
                    try (234...317).contains { x in try red(bitmap, x, y) < 0.5 }
                }
                if hasInk { rendered = bitmap }
            } while rendered == nil && ContinuousClock.now < deadline
            let bitmap = try #require(rendered, "Missing panel in the light tile")

            // Check the inset background and the panel inside each classic tile.
            if style == .classic {
                let showsSignIn = try (85...124).contains { y in
                    try (413...459).allSatisfy { x in try red(bitmap, x, y) > 0.85 }
                }
                #expect(!showsSignIn, "The classic thumbnail shows the Settings account's sign-in button")
                #expect(try red(bitmap, 215, 100) > 0.85)
                #expect(try red(bitmap, 373, 100) < 0.15)
                #expect(try red(bitmap, 530, 100) > 0.85)
                #expect(try red(bitmap, 652, 100) < 0.15)
                #expect(try red(bitmap, 277, 88) > 0.8)
                #expect(try red(bitmap, 435, 88) < 0.2)
                #expect(try red(bitmap, 572, 88) > 0.8)
                #expect(try red(bitmap, 612, 88) < 0.2)
            } else {
                #expect(try red(bitmap, 260, 68) > 0.85)
                #expect(try red(bitmap, 420, 68) < 0.15)
                #expect(try red(bitmap, 580, 68) > 0.85)
                #expect(try red(bitmap, 610, 68) < 0.15)
            }

            if let path = Self.outputDirectory {
                let directory = URL(fileURLWithPath: path, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let theme = fixture.appState.interfaceStyle.settingsTheme
                let left = theme.sidebarWidth * 2
                let crop = CGRect(x: left, y: 0, width: CGFloat(bitmap.pixelsWide) - left,
                                  height: theme.isModern ? 364 : 384)
                let header = try #require(bitmap.cgImage?.cropping(to: crop))
                let png = try #require(NSBitmapImageRep(cgImage: header).representation(using: .png, properties: [:]))
                try png.write(to: directory.appendingPathComponent("\(style.rawValue)-\(mode.rawValue).png"))
            }
        }

        for style in [InterfaceStyle.modern, .classic] {
            fixture.appState.selectInterfaceStyle(style)
            let expectedCaptures = style == .modern ? 2 : 4
            for mode in [AppearanceMode.light, .dark, .system] {
                fixture.appState.appearance.select(mode)
                try await checkTiles(style: style, mode: mode)
                #expect(AppearancePanelThumbnails.captureCount - initialCaptures == expectedCaptures,
                        "Unexpected capture count for \(style.rawValue) / \(mode.rawValue)")
            }
        }
    }

    @Test(.enabled(if: outputDirectory != nil))
    func renderEveryPageInBothStyles() async throws {
        let directory = URL(fileURLWithPath: Self.outputDirectory!, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        NSApp.applicationIconImage = Self.appIcon
        #expect(AppFonts.register(from: .appResources) == AppFonts.fileNames)

        for style in [InterfaceStyle.classic, .modern] {
            for state in SettingsRenderState.all {
                let fixture = try SettingsRenderFixture(style: style, state: state)
                defer { fixture.cleanUp() }
                await fixture.prepare()
                let name = "\(style.rawValue)-\(state.name)"
                try Self.render(fixture.window, size: CGSize(width: 700, height: state.height),
                                to: directory.appendingPathComponent("\(name).png"))
            }
            // A dragged 订阅配额 row (140a).
            let theme = SettingsTheme.of(style)
            try Self.render(
                QuotaDragPreview(provider: .codex, isOn: true, status: (.ok, "已检测"), theme: theme)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(theme.background),
                size: CGSize(width: 500, height: 100),
                to: directory.appendingPathComponent("\(style.rawValue)-quotas-drag-preview.png")
            )
        }
    }

    private static var appIcon: NSImage? {
        let icon = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("VibeUsage/Resources/Assets.xcassets/AppIcon.appiconset/icon_512x512.png")
        return NSImage(contentsOf: icon)
    }

    @Test(.enabled(if: outputDirectory != nil))
    func renderUpdateChannels() throws {
        let directory = URL(fileURLWithPath: Self.outputDirectory!, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        NSApp.applicationIconImage = Self.appIcon
        #expect(AppFonts.register(from: .appResources) == AppFonts.fileNames)

        for style in [InterfaceStyle.classic, .modern] {
            let fixture = try SettingsRenderFixture(style: style, state: .init(name: "about", page: .about))
            defer { fixture.cleanUp() }
            fixture.updater.canCheckForUpdates = true
            for channel in [UpdateChannel.preview, .stable] {
                fixture.updater.selectUpdateChannel(channel)
                for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                    let file = "\(style.rawValue)-\(channel.rawValue)-\(name).png"
                    try Self.render(fixture.window, size: CGSize(width: 700, height: 460),
                                    to: directory.appendingPathComponent(file), appearance: appearance)
                }
            }
        }
    }

    @Test(.enabled(if: outputDirectory != nil))
    func renderAutomaticUpdateChecks() throws {
        let directory = URL(fileURLWithPath: Self.outputDirectory!, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        NSApp.applicationIconImage = Self.appIcon
        #expect(AppFonts.register(from: .appResources) == AppFonts.fileNames)

        let state = SettingsRenderState(name: "about", page: .about)
        for style in [InterfaceStyle.classic, .modern] {
            let fixture = try SettingsRenderFixture(style: style, state: state)
            defer { fixture.cleanUp() }
            fixture.updater.canCheckForUpdates = true
            let size = CGSize(width: 700, height: state.height)
            let on = directory.appendingPathComponent("\(style.rawValue)-about-auto-check-on.png")
            let off = directory.appendingPathComponent("\(style.rawValue)-about-auto-check-off.png")
            try Self.render(fixture.window, size: size, to: on)
            fixture.updater.setAutomaticallyChecksForUpdates(false)
            try Self.render(fixture.window, size: size, to: off)
            #expect(try Data(contentsOf: on) != Data(contentsOf: off))

            let external = try SettingsRenderFixture(style: style, state: state, updatesEnabled: false)
            defer { external.cleanUp() }
            try Self.render(external.window, size: size,
                            to: directory.appendingPathComponent("\(style.rawValue)-about-no-updater.png"))
        }
    }

    static func render<V: View>(_ view: V, size: CGSize, to url: URL,
                                appearance: NSAppearance.Name = .darkAqua) throws {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try data.write(to: url)
        window.contentView = nil
    }
}

/// One page in one state.
struct SettingsRenderState: Sendable {
    let name: String
    let page: SettingsPage
    var height: CGFloat = 460
    var selected: [ProviderRateLimit.Provider] = [.claudeCode, .codex, .cursor, .grok]
    var expanded: Set<ProviderRateLimit.Provider> = []
    var zCodeKey = false
    var cursor: CursorFixture = .signedOut
    var warnings = false
    var appearancePicker = false
    var showTokens = false
    /// Opens the egress menu once laid out (modern; classic draws the system pop-up).
    var menuOpen = false
    /// The skin picker is available in this state.
    var skins: SkinsFixture?
    var apply: (@MainActor @Sendable (SettingsModel, AppState) -> Void)?

    enum CursorFixture: Sendable { case signedOut, waiting, signedIn, expired, failed }
    /// The default panel chosen; the draft chosen with a fixture that timed
    /// out; the host check failed; two imported skins, one of them chosen
    /// (#196); an imported skin whose files broke and a failed import.
    enum SkinsFixture: Sendable { case listed, unsupported, imported, failed }

    static let all: [SettingsRenderState] = [
        // 通用 (138a, 139)
        .init(name: "general", page: .general),
        .init(name: "general-usage", page: .general) { _, appState in
            appState.isConfigured = true
        },
        .init(name: "general-both", page: .general, showTokens: true),
        .init(name: "general-usage-both", page: .general, showTokens: true) { _, appState in
            appState.isConfigured = true
        },
        .init(name: "appearance", page: .appearance),
        .init(name: "appearance-native", page: .appearance, skins: .listed),
        .init(name: "appearance-skins", page: .appearance, height: 550, skins: .imported),
        .init(name: "appearance-picker", page: .appearance, appearancePicker: true),
        .init(name: "appearance-native-picker", page: .appearance, appearancePicker: true, skins: .listed),
        .init(name: "appearance-skins-picker", page: .appearance, height: 710, appearancePicker: true, skins: .imported),
        .init(name: "appearance-first-screen", page: .appearance, appearancePicker: true, skins: .imported),
        .init(name: "appearance-unsupported", page: .appearance, height: 540, skins: .unsupported),
        .init(name: "appearance-failed", page: .appearance, height: 580, skins: .failed),
        // 订阅配额 (138b, 138f, 140)
        .init(name: "quotas", page: .quotas, height: 560),
        .init(name: "quotas-zcode", page: .quotas, height: 600, expanded: [.zCode]),
        .init(name: "quotas-zcode-saved", page: .quotas, height: 600, expanded: [.zCode], zCodeKey: true),
        .init(name: "quotas-zcode-error", page: .quotas, height: 620, expanded: [.zCode]) { model, _ in
            model.zCodeAPIKeyDraft = "fixture-key-0000000000"
            model.zCodeAPIKeyError = "无法访问钥匙串（-25308）"
        },
        .init(name: "quotas-cursor", page: .quotas, height: 600, expanded: [.cursor]),
        .init(name: "quotas-cursor-waiting", page: .quotas, height: 620, expanded: [.cursor], cursor: .waiting),
        .init(name: "quotas-cursor-signed-in", page: .quotas, height: 600, expanded: [.cursor], cursor: .signedIn),
        .init(name: "quotas-cursor-expired", page: .quotas, height: 600, expanded: [.cursor], cursor: .expired),
        .init(name: "quotas-cursor-failed", page: .quotas, height: 620, expanded: [.cursor], cursor: .failed),
        .init(name: "quotas-menu", page: .quotas, height: 660, menuOpen: true),
        .init(name: "quotas-menu-short", page: .quotas, height: 560, menuOpen: true),
        .init(name: "quotas-all-on", page: .quotas, height: 560,
              selected: [.claudeCode, .codex, .cursor, .grok, .antigravity, .kimiCode, .zCode, .opencodeGo],
              zCodeKey: true),
        .init(name: "quotas-status", page: .quotas, height: 560,
              selected: [.claudeCode, .codex, .cursor, .grok, .antigravity, .kimiCode], warnings: true),
        // 用量来源 (#282)
        .init(name: "sources", page: .sources, height: 560),
        .init(name: "sources-outdated", page: .sources) { model, _ in
            model.usageSourcesState = .failed(.cliOutdated)
        },
        .init(name: "sources-detecting", page: .sources) { model, _ in
            model.usageSourcesState = .loading
            model.isDiscoveringUsageSources = true
        },
        .init(name: "sources-rediscovering", page: .sources, height: 560) { model, _ in
            model.isDiscoveringUsageSources = true
        },
        .init(name: "sources-feedback", page: .sources, height: 560) { model, _ in
            model.isPreparingFeedback = true
        },
        // 数据同步 (138c, 141)
        .init(name: "sync", page: .sync) { model, appState in
            Self.linked(model, appState)
        },
        .init(name: "sync-unlinked", page: .sync) { model, _ in
            model.apiKeyDisplay = "未配置"
        },
        .init(name: "sync-relinking", page: .sync) { model, appState in
            Self.linked(model, appState)
            model.relink.showForPreview(.awaitingApproval(userCode: "WDJB-MJHT"))
        },
        .init(name: "sync-relink-error", page: .sync) { model, appState in
            Self.linked(model, appState)
            model.relink.showForPreview(.failed(reason: "验证码已过期，请重新登录。"))
        },
        .init(name: "sync-syncing", page: .sync) { model, appState in
            Self.linked(model, appState)
            appState.syncStatus = .syncing
        },
        .init(name: "sync-error", page: .sync) { model, appState in
            Self.linked(model, appState, failures: 2)
            appState.syncStatus = .error("API Key 无效，请重新配置")
        },
        .init(name: "sync-paused", page: .sync) { model, appState in
            Self.linked(model, appState, failures: 1)
            appState.syncStatus = .paused("系统代理没响应，已暂停同步")
        },
        // 数据目录 (138d, 142)
        .init(name: "directories", page: .directories) { model, _ in
            model.extraRoots = ["codex": [Self.home("work/sandbox-a/.codex")]]
        },
        .init(name: "directories-saved", page: .directories) { model, _ in
            model.codexExtraHome = "~/work/sandbox-a/.codex"
            model.codexHomeMessage = "已保存，正在同步"
        },
        .init(name: "directories-error", page: .directories) { model, _ in
            model.codexExtraHome = "~/work/sandbox-a/.codex"
            model.codexHomeError = "CLI 操作超时"
        },
        .init(name: "directories-roots", page: .directories, height: 520) { model, _ in
            model.extraRoots = [
                "codex": [
                    Self.home("work/sandbox-a/.codex"),
                    Self.home("Library/Application Support/agents/workspace-0042/sandbox/profile-3/.codex"),
                ],
                "grok": [Self.home("work/sandbox-a/.grok")],
            ]
        },
        .init(name: "directories-editing", page: .directories) { model, _ in
            model.extraRoots = ["codex": [Self.home("work/sandbox-a/.codex")]]
            model.editingExtraRoots = true
        },
        .init(name: "directories-roots-error", page: .directories) { model, _ in
            model.extraRoots = ["codex": [Self.home("work/sandbox-a/.codex")]]
            model.extraRootsError = "CLI 操作超时"
        },
        // 关于 (138e, 143)
        .init(name: "about", page: .about, height: 620),
        .init(name: "about-copying", page: .about, height: 620) { model, _ in
            model.isGeneratingDiagnostics = true
        },
        .init(name: "about-copied", page: .about, height: 760) { model, _ in
            model.copiedDiagnosticSummary = Self.diagnosticSample
        },
        .init(name: "about-exported", page: .about, height: 620) { model, _ in
            model.diagnosticExportMessage = "诊断日志已导出"
        },
    ]

    @MainActor
    private static func linked(_ model: SettingsModel, _ appState: AppState, failures: Int = 0) {
        model.hasAPIKey = true
        model.apiKeyDisplay = "vbu_k3f9...a41c"
        appState.isConfigured = true
        appState.syncStatus = .success
        let now = Date()
        appState.lastSyncTime = now.addingTimeInterval(-26 * 60)
        for index in 0..<10 {
            // Appended oldest first; the newest `failures` runs failed.
            let failed = index >= 10 - failures
            appState.syncHistory.append(SyncRecord(
                startedAt: now.addingTimeInterval(Double(index - 10) * 1800),
                duration: 4, trigger: .scheduled,
                result: failed ? .failure : .success,
                reason: failed ? .keyRejected : nil
            ))
        }
    }

    private static func home(_ path: String) -> String {
        (NSHomeDirectory() as NSString).appendingPathComponent(path)
    }

    static let diagnosticSample = """
    Vibe Usage 诊断报告 v1 · 2026-11-26 14:32（UTC+8）
    环境：macOS 26.1.0 arm64 · App 0.7.6（42）正式版
    运行环境：App 自带 Node 24.22.3
    自带 Node：能启动（24.22.3）
    CLI：启动正常 · 0.14.11 · 启动脚本正常
    账号：已配置 Key · 最近一次同步未被服务器拒绝
    后台：App 定时同步（每 30 分钟）已开启
    订阅配额：Claude 已开启 · 正常
    """
}

/// The app state, model and navigation one render draws from.
@MainActor
final class SettingsRenderFixture {
    private final class MemoryKeys: ZCodeAPIKeyStoring {
        var values: [ZCodeQuotaRegion: String] = [:]
        func load(for region: ZCodeQuotaRegion) throws -> String? { values[region] }
        func store(_ value: String?, for region: ZCodeQuotaRegion) throws { values[region] = value }
    }

    static let order: [ProviderRateLimit.Provider] = [
        .claudeCode, .codex, .cursor, .grok, .antigravity, .kimiCode, .zCode, .opencodeGo,
    ]

    private let suite = TestPreferences.makeDomain("SettingsRender")
    private let state: SettingsRenderState
    private let cursorCLI = CursorLoginTests.FakeCLI()
    /// `showTokensInMenuBar` writes `UserDefaults.standard` (the test
    /// runner's own domain); the value it had is put back in `cleanUp`.
    private let savedShowTokens = UserDefaults.standard.object(forKey: "showTokensInMenuBar")
    private let proxyWatch = CursorLoginTests.ProxyWatchStub()
    let appState: AppState
    let model: SettingsModel
    let navigation: SettingsNavigation
    let updater: UpdaterViewModel
    private let skinHost = StubSkinHost()
    private let skinRoot = FileManager.default.temporaryDirectory.appending(path: "SettingsRenderSkins-\(UUID().uuidString)")
    let skinPanel: SkinPanel?

    init(style: InterfaceStyle, state: SettingsRenderState, updatesEnabled: Bool = true) throws {
        self.state = state
        let updateHost = try UpdateTestHost(domain: suite)
        let defaults = updateHost.defaults
        updater = UpdaterViewModel(defaults: defaults, updater: updatesEnabled ? updateHost.makeUpdater() : nil)
        defaults.set(true, forKey: QuotaSelectionPreferences.initializedKey)
        defaults.set(state.selected.map(\.rawValue), forKey: QuotaSelectionPreferences.selectedIDsKey)
        defaults.set(Self.order.map(\.rawValue), forKey: QuotaSelectionPreferences.orderKey)

        let keys = MemoryKeys()
        if state.zCodeKey { keys.values[.bigModel] = "fixture-key" }

        let record: Data? = switch state.cursor {
        case .signedIn: CursorLoginTests.credential(email: "name@example.com")
        case .expired: CursorLoginRecord.ended(email: "name@example.com", at: Date()).data
        case .signedOut, .waiting, .failed: nil
        }
        let login = CursorLogin(
            store: CursorLoginTests.MemoryStore(record), cli: cursorCLI,
            openURL: { _ in }, watchProxy: proxyWatch.watch
        )
        login.load()

        let preference = InterfaceStylePreference(rollout: .forced(style), appliesAppearancePreference: state.appearancePicker)
        if state.appearancePicker { preference.appearance.select(.dark) }

        let detected = Set(Self.order).subtracting([.opencodeGo])
        appState = AppState(
            loadConfig: { nil },
            usageFetcher: { _, _, _ in throw CancellationError() },
            quotaDefaults: defaults,
            zCodeAPIKeyStore: keys,
            quotaProductDiscoverer: {
                QuotaProductRegistry.catalog.map { provider, availability in
                    QuotaProduct(provider: provider, availability: availability, isDetected: detected.contains(provider))
                }
            },
            cursorLogin: login,
            interfaceStyle: preference
        )
        appState.initializeQuotaProducts()
        appState.buckets = AppState.sampleUsageBuckets()
        navigation = SettingsNavigation()
        navigation.page = state.page
        navigation.expandedProviders = state.expanded
        model = SettingsModel(appState: appState) {
            .success(Self.sampleUsageSources)
        }
        model.usageSourcesState = .loaded(Self.sampleUsageSources)
        model.apiKeyDisplay = "未配置"
        if state.skins != nil {
            let library = SkinLibrary(root: skinRoot.appending(path: "Library"),
                                      builtIns: BuiltInSkins.folders(includingFixtures: false), interface: .current)
            skinPanel = SkinPanel(appState: appState, library: library, host: skinHost,
                                  appearance: { .dark }, loadTimeout: .milliseconds(1))
        } else {
            skinPanel = nil
        }
        if state.warnings { appState.rateLimits = Self.warnings }
        if state.showTokens { appState.showTokensInMenuBar = true }
        state.apply?(model, appState)
    }

    /// Async parts of a state: the CLI support check, a Cursor sign-in, the skins.
    func prepare() async {
        let login = appState.cursorLogin
        await login.checkCLISupport()
        if let skinPanel {
            await skinPanel.refreshList()
            switch state.skins {
            case .unsupported:
                skinHost.failure = .ruleProbe
                for _ in 0..<200 where !skinPanel.unsupported { try? await Task.sleep(nanoseconds: 2_000_000) }
                skinPanel.selectAppearanceTab(.skins)
            case .imported:
                await skinPanel.importSkin(at: skinSource("Night", name: "夜间", author: "Lin", version: "1.2.0"))
                await skinPanel.importSkin(at: skinSource("Bars", name: "长条额度", author: "Hogan", version: "0.3.0"))
                skinPanel.select("Bars")
            case .failed:
                let night = skinSource("Night", name: "夜间", author: "Lin", version: "1.2.0")
                await skinPanel.importSkin(at: night)
                try? FileManager.default.removeItem(at: await skinPanel.library.folder(for: "Night").appending(path: "index.html"))
                await skinPanel.refreshList()
                skinPanel.selectAppearanceTab(.skins)
                let broken = skinRoot.appending(path: "Download/Broken")
                try? FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
                await skinPanel.importDroppedSkins([broken, night])
            case .listed, nil:
                break
            }
        }
        switch state.cursor {
        case .waiting:
            cursorCLI.signInGate = { try? await Task.sleep(nanoseconds: 60_000_000_000) }
            login.signIn()
            for _ in 0..<100 where login.phase != .waiting { await Task.yield() }
        case .failed:
            cursorCLI.signInAnswer = .failed(.timedOut)
            login.signIn()
            for _ in 0..<200 where login.errorText == nil { try? await Task.sleep(nanoseconds: 2_000_000) }
        case .signedOut, .signedIn, .expired:
            break
        }
    }

    /// A skin folder to import, with the id `folder`.
    private func skinSource(_ folder: String, name: String, author: String, version: String) -> URL {
        let url = skinRoot.appending(path: "Download/\(folder)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let manifest: [String: Any] = ["id": folder, "name": name, "author": author, "version": version,
                                       "interfaceVersion": 1, "entry": "index.html", "width": 360, "height": 240]
        try? JSONSerialization.data(withJSONObject: manifest).write(to: url.appending(path: "manifest.json"))
        try? Data("<p>\(name)</p>".utf8).write(to: url.appending(path: "index.html"))
        return url
    }

    var window: some View {
        SettingsWindowContent(menu: SettingsMenuState(opensOnLayout: state.menuOpen ? "egressMode" : nil))
            .environment(appState)
            .environment(navigation)
            .environment(model)
            .environmentObject(updater)
            .environment(\.settingsStaticPreview, true)
            .environment(\.skinPanel, skinPanel)
    }

    func cleanUp() {
        appState.cursorLogin.cancelSignIn()
        if state.showTokens {
            if let savedShowTokens {
                UserDefaults.standard.set(savedShowTokens, forKey: "showTokensInMenuBar")
            } else {
                UserDefaults.standard.removeObject(forKey: "showTokensInMenuBar")
            }
        }
        TestPreferences.remove(suite)
        try? FileManager.default.removeItem(at: skinRoot)
    }

    nonisolated private static let sampleUsageSources: [UsageSourceCLIBridge.Source] = [
        .init(id: "claude-code", name: "Claude Code", detected: true),
        .init(id: "codex", name: "Codex CLI", detected: true),
        .init(id: "cursor", name: "Cursor", detected: true),
        .init(id: "grok", name: "Grok", detected: true),
        .init(id: "kilo", name: "Kilo", detected: true),
        .init(id: "mcode", name: "MiniMax Code", detected: true),
        .init(id: "qwen-code", name: "Qwen Code", detected: true),
        .init(id: "dsh", name: "DeepSeek Harness", detected: true),
        .init(id: "workbuddy", name: "WorkBuddy", detected: true),
        .init(id: "alma", name: "Alma", detected: false),
        .init(id: "cindy", name: "Cindy", detected: false, mergedInto: ["codex", "pi-coding-agent"]),
        .init(id: "cline", name: "Cline", detected: false),
        .init(id: "hermes", name: "Hermes", detected: false),
        .init(id: "omp", name: "Oh My Pi", detected: false),
        .init(id: "pi-coding-agent", name: "pi", detected: false),
    ]

    private static let warnings: [ProviderRateLimit] = [
        ProviderRateLimit(provider: .codex, status: .unauthorized, fetchedAt: Date()),
        ProviderRateLimit(provider: .cursor, status: .noData, fetchedAt: Date(), liveFailure: .signInExpired),
        ProviderRateLimit(provider: .grok, status: .ok, fetchedAt: Date(), liveFailure: .egressRegionUnsupported("CN")),
        ProviderRateLimit(provider: .antigravity, status: .retryableError, fetchedAt: Date(), liveFailure: .cliTimedOut),
        ProviderRateLimit(provider: .kimiCode, status: .error("fixture"), fetchedAt: Date()),
    ]
}
#endif
