import AppKit
import SwiftUI
import Testing
@testable import VibeUsage

/// Fixture-only classic panels in a window matching each appearance: 520 ×
/// 620, signed out 520 wide at the content's own height (#303).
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
        case unlinkedWaiting = "12-未登录-等待浏览器确认"
        case unlinkedFailed = "13-未登录-登录失败"
        case unlinkedKey = "14-未登录-面板在焦点"
        case unlinkedWaitingKey = "15-未登录-等待浏览器确认-面板在焦点"
        case noSubscriptions = "16-无订阅卡"
        case empty = "17-暂无数据"
        case emptyNoSubscriptions = "18-暂无数据-无订阅卡"
        case proxyUnresolved = "19-系统代理没响应-没有旧数字"
        case proxyUnresolvedKept = "20-系统代理没响应-保留旧数字"
        case proxyUnresolvedLive = "21-系统代理没响应-保留上次实时读取的数字"

        /// An off-screen window is never key, so the other scenes show the
        /// inactive panel (as behind the browser during a sign-in); these
        /// two are drawn as the key panel.
        var isKey: Bool { self == .unlinkedKey || self == .unlinkedWaitingKey }

        var panel: PanelScene {
            var panel = PanelScene(id: rawValue, lastSyncMinutesAgo: nil, recent: .init(), styleRollout: .released)
            switch self {
            case .scrolled: panel.subscriptions = ProviderRateLimit.Provider.allCases
            case .quotaFailure:
                panel.subscriptions = [.claudeCode, .cursor]
                panel.quotas = .dots
            case .unlinked, .unlinkedKey: panel.linked = false
            case .unlinkedWaiting, .unlinkedWaitingKey:
                panel.linked = false
                panel.signIn = .waiting
            case .unlinkedFailed:
                panel.linked = false
                panel.signIn = .failed
            case .syncing: panel.syncStatus = .syncing
            case .syncError: panel.syncStatus = .error("同步出错：连接超时")
            case .proxyUnresolved, .proxyUnresolvedKept, .proxyUnresolvedLive:
                panel.syncStatus = .paused("系统代理没响应，已暂停同步")
                panel.quotas = self == .proxyUnresolved ? .proxyUnresolvedEmpty
                    : .proxyUnresolvedKept(self == .proxyUnresolvedKept ? .cache : .live)
            case .customDates: panel.recent?.range = .custom
            case .noSubscriptions, .emptyNoSubscriptions: panel.showQuotaSection = false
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

    /// 「登录并链接数据」 (#273): black on the dark palette's white fill while
    /// the panel is key or active; once it is inactive the system draws its
    /// own gray, so the dark palette turns the label white and the light one
    /// leaves it to the system.
    @Test @MainActor func signInLabelFollowsTheWindowState() {
        #expect(ClassicPalette.dark.signInLabel(.key) == .black)
        #expect(ClassicPalette.dark.signInLabel(.active) == .black)
        #expect(ClassicPalette.dark.signInLabel(.inactive) == .white)
        for state in [ControlActiveState.key, .active, .inactive] {
            #expect(ClassicPalette.light.signInLabel(state) == nil)
        }
    }

    /// The real button, drawn off screen in every sign-in step: in the window
    /// as it is (never key, so inactive, like the panel behind the browser)
    /// and with each window state set. Its label must read at 4.5:1 or more
    /// wherever it is enabled or the window is inactive; the key and active
    /// panel keep the tinted fill, and their waiting button stays disabled.
    @Test @MainActor func signInButtonReadsInEveryWindowState() async throws {
        for (palette, appearance) in [(ClassicPalette.dark, NSAppearance.Name.darkAqua), (.light, .aqua)] {
            let name = appearance == .darkAqua ? "dark" : "light"
            let tint = SignInButtonProbe.RGB(palette.prominentFill)
            var keyIdleFill: SignInButtonProbe.RGB?
            func measure(_ step: SignInButtonProbe.Step, _ state: ControlActiveState?) async throws -> SignInButtonProbe.Reading {
                try await SignInButtonProbe.withButton(step, palette: palette, appearance: appearance, state: state,
                                                       SignInButtonProbe.pixels)
            }
            for step in SignInButtonProbe.Step.allCases {
                let window = try await measure(step, nil)
                let inactive = try await measure(step, .inactive)
                // The window's own state is the inactive one.
                #expect(window == inactive, "\(name) \(step)")
                #expect(inactive.contrast >= 4.5, "\(name) \(step) inactive: \(inactive)")
                for state in [ControlActiveState.active, .key] {
                    let focused = try await measure(step, state)
                    if step == .waiting {
                        #expect(focused.fill != keyIdleFill, "\(name) waiting \(state) is not disabled")
                    } else {
                        #expect(focused.contrast >= 4.5, "\(name) \(step) \(state): \(focused)")
                        #expect(focused.fill.isNear(tint), "\(name) \(step) \(state) fill: \(focused)")
                        if step == .idle { keyIdleFill = focused.fill }
                    }
                }
            }
        }
    }

    /// Whatever it looks like, assistive technologies meet the button's name
    /// and, while it waits for the browser, a disabled element, in every
    /// window state (the inactive panel draws it enabled so it can be read).
    @Test @MainActor func signInButtonAccessibilityInEveryWindowState() async throws {
        for step in SignInButtonProbe.Step.allCases {
            let expected = step == .waiting ? (name: "等待浏览器确认…", enabled: false) : (name: "登录并链接数据", enabled: true)
            for state in [ControlActiveState?.none, .inactive, .active, .key] {
                let element = try await SignInButtonProbe.withButton(step, state: state, accessibility: true,
                                                                     SignInButtonProbe.accessibility)
                #expect(element.name == expected.name, "\(step) \(String(describing: state))")
                #expect(element.enabled == expected.enabled, "\(step) \(String(describing: state))")
            }
        }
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
            // An account with nothing recorded yet: 「暂无数据」 in place of the dashboard.
            if scene == .empty || scene == .emptyNoSubscriptions { fixture.state.hasAnyData = false }
            fixture.state.selectQuotaTab(scene.panel.subscriptions[0])
            let view = PopoverView(initiallyOpenFilter: scene == .filter ? .source : nil,
                                   initiallyHoveredBar: scene == .trendTooltip ? 8 : nil)
                .environment(\.classicPalette, appearance == .light ? .light : .dark)
                .transformEnvironment(\.controlActiveState) { if scene.isKey { $0 = .key } }
                .environment(fixture.state)
                .environmentObject(fixture.updater)
            // Signed out, the window takes the content's own height (#303).
            let host = OffscreenHost(view, size: CGSize(width: 520, height: try await fixture.classicWindowHeight()),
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

/// 「登录并链接数据」 alone in a 520 × 80 off-screen window, at a sign-in step
/// the flow really reached against a stand-in server.
@MainActor
private enum SignInButtonProbe {
    enum Step: CaseIterable { case idle, waiting, failed }

    struct RGB: Equatable, CustomStringConvertible {
        var r, g, b: Double

        init(r: Double, g: Double, b: Double) { (self.r, self.g, self.b) = (r, g, b) }

        init(_ color: Color) {
            let resolved = NSColor(color).usingColorSpace(.sRGB) ?? .black
            self.init(r: resolved.redComponent * 255, g: resolved.greenComponent * 255, b: resolved.blueComponent * 255)
        }

        /// WCAG relative luminance.
        var luminance: Double {
            func channel(_ value: Double) -> Double {
                let v = value / 255
                return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * channel(r) + 0.7152 * channel(g) + 0.0722 * channel(b)
        }

        func contrast(with other: RGB) -> Double {
            let (a, b) = (luminance, other.luminance)
            return (max(a, b) + 0.05) / (min(a, b) + 0.05)
        }

        func isNear(_ other: RGB) -> Bool {
            abs(r - other.r) <= 8 && abs(g - other.g) <= 8 && abs(b - other.b) <= 8
        }

        var description: String { "(\(Int(r)), \(Int(g)), \(Int(b)))" }
    }

    struct Reading: Equatable, CustomStringConvertible {
        var fill: RGB
        var label: RGB
        var contrast: Double { fill.contrast(with: label) }
        var description: String { "fill \(fill), label \(label), \(String(format: "%.2f", contrast)):1" }
    }

    /// Hosts the button at `step` and hands the host to `read`. `state` nil
    /// keeps the off-screen window's own state. The attempt is cancelled
    /// afterwards.
    static func withButton<T>(_ step: Step, palette: ClassicPalette = .dark,
                              appearance: NSAppearance.Name = .darkAqua, state: ControlActiveState?,
                              accessibility: Bool = false,
                              _ read: (OffscreenHost<AnyView>) async throws -> T) async throws -> T {
        let link = DeviceLinkFlow(service: service(for: step), server: { UsageServer("https://example.test") },
                                  save: { _, _ in })
        defer { link.cancel() }
        if step != .idle {
            link.start()
            for _ in 0..<400 where !reached(step, link.phase) {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(reached(step, link.phase), "sign-in did not reach \(step): \(link.phase)")
        }
        let view = ClassicSignInButton(link: link)
            .padding(.horizontal, 16)
            .frame(width: 520, height: 80)
            .background(palette.panel)
            .environment(\.classicPalette, palette)
            .environment(\.accessibilityEnabled, accessibility)
            .transformEnvironment(\.controlActiveState) { if let state { $0 = state } }
        let host = OffscreenHost(AnyView(view), size: CGSize(width: 520, height: 80), appearance: appearance)
        try await host.settle()
        return try await read(host)
    }

    /// At 2×: the fill beside the label and the label pixel that stands out
    /// most against it.
    static func pixels(_ host: OffscreenHost<AnyView>) throws -> Reading {
        let rep = try #require(NSBitmapImageRep(data: host.png(scale: 2)))
        let data = try #require(rep.bitmapData)
        func pixel(_ x: Int, _ y: Int) -> RGB {
            let offset = y * rep.bytesPerRow + x * rep.bitsPerPixel / 8
            return RGB(r: Double(data[offset]), g: Double(data[offset + 1]), b: Double(data[offset + 2]))
        }
        // 30 pt in, half way down: inside the 488 pt button, clear of the
        // centered label.
        let fill = pixel(60, 80)
        var label = fill
        var strongest = 1.0
        for y in 56..<104 {
            for x in 200..<840 {
                let candidate = pixel(x, y)
                let ratio = candidate.contrast(with: fill)
                if ratio > strongest { (label, strongest) = (candidate, ratio) }
            }
        }
        return Reading(fill: fill, label: label)
    }

    /// The one named accessibility element: its name and whether it is
    /// enabled (needs `accessibility: true`).
    static func accessibility(_ host: OffscreenHost<AnyView>) async throws -> (name: String, enabled: Bool) {
        _ = host.host.accessibilityChildren()
        try await Task.sleep(for: .milliseconds(50))
        host.host.displayIfNeeded()
        // SwiftUI nodes implement the AppKit selectors without declaring NSAccessibilityProtocol.
        func elements(_ node: AnyObject) -> [AnyObject] {
            [node] + (node.accessibilityChildren?() ?? []).flatMap { elements($0 as AnyObject) }
        }
        let named = elements(host.host).filter { !($0.accessibilityLabel?() ?? "").isEmpty }
        try #require(named.count == 1, "named elements: \(named.map { $0.accessibilityLabel?() ?? "" })")
        return (named[0].accessibilityLabel?() ?? "", named[0].isAccessibilityEnabled?() ?? true)
    }

    private static func reached(_ step: Step, _ phase: DeviceLinkFlow.Phase) -> Bool {
        switch (step, phase) {
        case (.waiting, .awaitingApproval), (.failed, .failed): true
        default: false
        }
    }

    /// Hands out a code and then never answers (waiting) or says it expired
    /// (failed). No browser is opened.
    private static func service(for step: Step) -> DeviceLinkService {
        let waits = step == .waiting
        return DeviceLinkService(
            requestCode: { _, _, _ in
                DeviceCodeResponse(deviceCode: "fixture", userCode: "WDJB-MJHT", verificationUri: "",
                                   verificationUriComplete: "", expiresIn: 900, interval: 5)
            },
            poll: { _, _ in DevicePollResponse(apiKey: nil, apiUrl: nil, error: "expired_token") },
            sleep: { _ in if waits { try await Task.sleep(for: .seconds(3_600)) } },
            now: { Date() },
            openURL: { _ in },
            hostname: { nil }
        )
    }
}
