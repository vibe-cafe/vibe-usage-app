import AppKit
import SwiftUI
import Testing
@testable import VibeUsage

/// The classic panel in `MenuBarController`'s window (a borderless
/// `PopoverPanel` whose content view pins an `NSHostingView` with `.minSize` /
/// `.maxSize`; after the first layout it takes 520 × 620, or the signed-out
/// view's reported height), drawn off screen at 2×. The header and footer
/// must sit whole inside the window, each centered in its band.
///
/// Two roots. `.shipped` is what `MenuBarController` really builds: every
/// shipped build hands `PanelRootView` a skin panel even with no skin
/// selected (`SkinFeatureEnvironment`), and the root then lets the window
/// decide the height. `.withoutSkins` is an ineligible launch (skins switched
/// off), where the content's own size reaches the window. Until 2026-12-11 the
/// dashboard's stack (header, a fixed 560 pt scroll view, footer) was 635 pt:
/// on the shipped root the 620 pt window cut 7.5 pt off its top and bottom
/// (header buttons 4 pt below the top edge, footer text 1.5 pt above the
/// bottom edge); without skins the window grew to 635 pt.
struct ClassicPanelChromeTests {
    private enum Scene: String, CaseIterable {
        case subscriptions = "四个订阅-滚动前"
        case noSubscriptions = "无订阅卡-滚动前"
        case empty = "暂无数据-无订阅卡-不满一屏"
        case scrolledToEnd = "分布图-滚到底"
        case unlinked = "未登录"
        case unlinkedWaiting = "未登录-等待浏览器确认"
        case unlinkedFailed = "未登录-登录失败"

        var panel: PanelScene {
            var panel = PanelScene(id: rawValue, lastSyncMinutesAgo: nil, recent: .init(), styleRollout: .released)
            switch self {
            case .noSubscriptions, .empty: panel.showQuotaSection = false
            case .unlinked: panel.linked = false
            case .unlinkedWaiting:
                panel.linked = false
                panel.signIn = .waiting
            case .unlinkedFailed:
                panel.linked = false
                panel.signIn = .failed
            default: break
            }
            return panel
        }
    }

    @Test @MainActor func headerAndFooterSitWholeAndCentered() async throws {
        for root in ClassicPanelWindow.Root.allCases {
            for appearance in [AppearanceMode.dark, .light] {
                for scene in Scene.allCases where scene.panel.linked {
                    let window = try await ClassicPanelWindow(scene.panel, root: root, appearance: appearance,
                                                             scrolledToEnd: scene == .scrolledToEnd,
                                                             hasNoData: scene == .empty)
                    defer { window.close() }
                    let label = "\(root) \(appearance) \(scene.rawValue)"
                    #expect(window.panel.frame.size == NSSize(width: 520, height: PopoverPanelSize.classicHeight), "\(label)")
                    let chrome = try #require(ChromeMeasurement(try window.bitmap()), "\(label)")
                    #expect(chrome.transparentPixels == 0, "\(label)")
                    #expect(chrome.top == 0 && chrome.headerRule == 2 * Int(PopoverView.headerHeight), "\(label) \(chrome)")
                    // One pixel at 2× of slack for antialiased edges. The
                    // footer's ink (25 px) cannot split its 62 px band
                    // evenly (19 / 18 today), so it gets three: a glyph a
                    // pixel off must not fail it, and the old 19 / 3 still does.
                    #expect(abs(chrome.header.top - chrome.header.bottom) <= 1, "\(label) header \(chrome.header)")
                    let footer = try #require(chrome.footer, "\(label)")
                    #expect(abs(footer.top - footer.bottom) <= 3, "\(label) footer \(footer)")
                }
            }
        }
    }

    /// Signed out, the window takes the content's own height (#303): idle,
    /// waiting for the browser and failed, against the window's top edge with
    /// nothing transparent. Until 2026-12-11 the shipped root centered the
    /// content in a 620 pt window, with 151 pt (idle) of empty window above
    /// and below it. The header is the dashboard's, centered the same way.
    @Test @MainActor func signedOutWindowTakesTheContentsHeight() async throws {
        for root in ClassicPanelWindow.Root.allCases {
            for appearance in [AppearanceMode.dark, .light] {
                for scene in Scene.allCases where !scene.panel.linked {
                    let window = try await ClassicPanelWindow(scene.panel, root: root, appearance: appearance,
                                                             scrolledToEnd: false, hasNoData: false)
                    defer { window.close() }
                    let label = "\(root) \(appearance) \(scene.rawValue)"
                    let reported = try #require(window.reportedSignedOutHeight, "\(label)")
                    #expect(reported > 200 && reported < PopoverPanelSize.classicHeight, "\(label) \(reported)")
                    #expect(window.panel.frame.size == NSSize(width: 520, height: reported), "\(label)")
                    let chrome = try #require(ChromeMeasurement(try window.bitmap()), "\(label)")
                    #expect(chrome.transparentPixels == 0, "\(label)")
                    #expect(chrome.top == 0 && chrome.headerRule == 2 * Int(PopoverView.headerHeight), "\(label) \(chrome)")
                    #expect(abs(chrome.header.top - chrome.header.bottom) <= 1, "\(label) header \(chrome.header)")
                }
            }
        }
    }

    /// Signing in while the panel shows takes the window to the dashboard's
    /// 620 pt and signing out back to the signed-out height, each on the next
    /// report, with the top edge (under the icon) where it was.
    @Test @MainActor func signingInAndOutMovesOnlyTheBottomEdge() async throws {
        for root in ClassicPanelWindow.Root.allCases {
            let window = try await ClassicPanelWindow(Scene.unlinkedWaiting.panel, root: root, appearance: .dark,
                                                     scrolledToEnd: false, hasNoData: false)
            defer { window.close() }
            let top = window.panel.frame.maxY
            let signedOut = window.panel.frame.height
            window.state.deviceLink.cancel()
            window.state.isConfigured = true
            try await window.followReportedHeight()
            #expect(window.reportedSignedOutHeight == nil, "\(root)")
            #expect(window.panel.frame.height == PopoverPanelSize.classicHeight && window.panel.frame.maxY == top, "\(root)")
            let signedIn = try #require(ChromeMeasurement(try window.bitmap()), "\(root)")
            #expect(signedIn.transparentPixels == 0 && signedIn.top == 0 && signedIn.footer != nil, "\(root) \(signedIn)")

            window.state.isConfigured = false
            try await window.followReportedHeight()
            let back = try #require(window.reportedSignedOutHeight, "\(root)")
            #expect(back < signedOut, "\(root): idle \(back), waiting was \(signedOut)")
            #expect(window.panel.frame.height == back && window.panel.frame.maxY == top, "\(root)")
            let signedOutAgain = try #require(ChromeMeasurement(try window.bitmap()), "\(root)")
            #expect(signedOutAgain.transparentPixels == 0 && signedOutAgain.top == 0, "\(root) \(signedOutAgain)")
        }
    }

    /// `VIBE_USAGE_RENDER_CLASSIC_CHROME=<dir>`: the scenes above, on both
    /// roots, dark and light, as PNGs at 2×, with the window's size and the
    /// measured gaps printed in points. `发行版-带皮肤环境/` is what users
    /// see; `无皮肤环境/` is a launch with skins switched off.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VIBE_USAGE_RENDER_CLASSIC_CHROME"] != nil))
    @MainActor func renderChrome() async throws {
        let output = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["VIBE_USAGE_RENDER_CLASSIC_CHROME"]),
                         isDirectory: true)
        for root in ClassicPanelWindow.Root.allCases {
            for appearance in [AppearanceMode.dark, .light] {
                let directory = output.appendingPathComponent(root.rawValue, isDirectory: true)
                    .appendingPathComponent(appearance == .dark ? "深色" : "浅色", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                for scene in Scene.allCases {
                    let window = try await ClassicPanelWindow(scene.panel, root: root, appearance: appearance,
                                                             scrolledToEnd: scene == .scrolledToEnd,
                                                             hasNoData: scene == .empty)
                    defer { window.close() }
                    let bitmap = try window.bitmap()
                    try #require(bitmap.representation(using: .png, properties: [:]))
                        .write(to: directory.appendingPathComponent(scene.rawValue + ".png"))
                    let chrome = ChromeMeasurement(bitmap).map(String.init(describing:)) ?? "no header rule found"
                    print("classic chrome \(root.rawValue) \(appearance) \(scene.rawValue): window \(window.panel.frame.size), \(chrome)")
                }
            }
        }
    }
}

/// `MenuBarController.ensurePanel()`'s window and host, off screen and never
/// ordered in.
@MainActor
private final class ClassicPanelWindow {
    enum Root: String, CaseIterable, CustomStringConvertible {
        /// What every shipped build gets: a skin panel, no skin selected
        /// (`.base`), so the root takes the window's height.
        case shipped = "发行版-带皮肤环境"
        /// Skins switched off: no skin panel in the environment.
        case withoutSkins = "无皮肤环境"

        var description: String { rawValue }
    }

    let panel: PopoverPanel
    private let host: NSView
    private let fixture: PanelFixture
    private let report = Report()

    private final class Report { var signedOutHeight: CGFloat? }

    var state: AppState { fixture.state }
    /// The classic view's last report: its signed-out height, nil once the
    /// dashboard shows.
    var reportedSignedOutHeight: CGFloat? { report.signedOutHeight }
    private let skin: SkinPanel?
    private let skinLibrary = FileManager.default.temporaryDirectory
        .appending(path: "ClassicPanelChrome-\(UUID().uuidString)")
    private let animator = PanelHeightAnimator()

    /// `hasNoData`: an account with nothing recorded yet (「暂无数据」).
    init(_ scene: PanelScene, root: Root, appearance: AppearanceMode, scrolledToEnd: Bool, hasNoData: Bool) async throws {
        _ = NSApplication.shared
        fixture = PanelFixture(scene, appliesAppearance: true)
        fixture.state.appearance.select(appearance)
        try #require(fixture.state.interfaceStyle.current == .classic)
        try await fixture.prepare()
        if hasNoData { fixture.state.hasAnyData = false }
        if scene.linked { fixture.state.lastSyncTime = Date().addingTimeInterval(-11 * 60) }
        if let first = scene.subscriptions.first { fixture.state.selectQuotaTab(first) }
        switch root {
        case .shipped:
            let skin = SkinPanel(appState: fixture.state,
                                 library: SkinLibrary(root: skinLibrary, builtIns: BuiltInSkins.folders(includingFixtures: false),
                                                      interface: .current),
                                 host: StubSkinHost())
            try #require(skin.phase == .base && skin.stagedSize == nil)
            self.skin = skin
        case .withoutSkins:
            skin = nil
        }
        let report = report
        let view = PanelRootView(layout: ModernPanelLayout(), onClassicHeightChange: { report.signedOutHeight = $0 })
            .environment(\.skinPanel, skin)
            .environment(fixture.state)
            .environmentObject(fixture.updater)
        let hosting = NSHostingView(rootView: view)
        hosting.translatesAutoresizingMaskIntoConstraints = false
        hosting.sizingOptions = [.minSize, .maxSize]
        host = hosting
        panel = PopoverPanel(contentRect: NSRect(x: -20_000, y: -20_000, width: PopoverPanelSize.baseWidth,
                                                 height: PopoverPanelSize.classicHeight),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.isReleasedWhenClosed = false
        panel.appearance = fixture.state.appearance.windowOverride(for: .classicPanel)?.appKit
        let content = try #require(panel.contentView)
        content.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: content.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        content.wantsLayer = true
        try await settle()
        // What `positionPanel` does on every open: the classic size, after
        // the host's first layout delivered the signed-out height.
        animator.panelWillOpen(panel, size: size)
        try await settle()
        if scrolledToEnd {
            try scrollToEnd()
            try await settle()
        }
    }

    /// `MenuBarController.panelSize(for:)` for the classic panel.
    private var size: NSSize {
        PopoverPanelSize.target(skin: nil, style: .classic, modernHeight: 0,
                                classicSignedOutHeight: state.isConfigured ? nil : report.signedOutHeight,
                                maxHeight: .infinity)
    }

    /// What `MenuBarController.classicHeightDidChange` does with a new report
    /// while the panel shows: the new size, at once, keeping the top edge.
    func followReportedHeight() async throws {
        try await settle()
        animator.apply(panel, size: size, disclosureStart: nil, canAnimate: false, cap: .infinity)
        try await settle()
    }

    func close() {
        animator.stop()
        fixture.tearDown()
        try? FileManager.default.removeItem(at: skinLibrary)
    }

    private func settle() async throws {
        for _ in 0..<3 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    /// The dashboard's vertical scroll view (the tallest one) to its end.
    private func scrollToEnd() throws {
        func scrollViews(_ view: NSView) -> [NSScrollView] {
            ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
        }
        let scroll = try #require(scrollViews(host).max { $0.frame.height < $1.frame.height })
        let document = try #require(scroll.documentView)
        let clip = scroll.contentView
        let y = document.isFlipped ? document.bounds.height - clip.bounds.height : 0
        clip.scroll(to: CGPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(clip)
    }

    /// The window's content at 2×, as the screen would show it (unpainted
    /// parts stay transparent).
    func bitmap() throws -> NSBitmapImageRep {
        let content = try #require(panel.contentView)
        let size = content.bounds.size
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        rep.size = size
        content.cacheDisplay(in: content.bounds, to: rep)
        return rep
    }
}

/// Header and footer gaps on a 2× render, in pixels: the ink (anything that
/// differs from the panel's color in RGB) between the panel's top edge (its
/// first opaque row) and the header's rule, and between the footer's rule
/// and the bottom edge.
private struct ChromeMeasurement: CustomStringConvertible {
    struct Gaps: CustomStringConvertible {
        var top, bottom, left, right: Int
        var description: String {
            "top \(Double(top) / 2) pt, bottom \(Double(bottom) / 2) pt, left \(Double(left) / 2) pt, right \(Double(right) / 2) pt"
        }
    }

    var header: Gaps
    /// Nil without a second full-width rule (the unlinked view).
    var footer: Gaps?
    /// The panel's first opaque row and the header rule's top, in pixels.
    var top: Int
    var headerRule: Int
    var footerRule: Int?
    var transparentPixels: Int

    var description: String {
        let footerText = footer.map { "footer [\($0)], footer rule ends \(Double((footerRule ?? 0) + 1) / 2) pt" } ?? "no footer"
        return "panel top \(Double(top) / 2) pt, header [\(header)], header rule at \(Double(headerRule) / 2) pt, "
            + "\(footerText), transparent pixels \(transparentPixels)"
    }

    init?(_ rep: NSBitmapImageRep) {
        guard let data = rep.bitmapData else { return nil }
        let (width, height, stride) = (rep.pixelsWide, rep.pixelsHigh, rep.bytesPerRow)
        let step = rep.bitsPerPixel / 8
        func pixel(_ x: Int, _ y: Int) -> (Int, Int, Int, Int) {
            let offset = y * stride + x * step
            return (Int(data[offset]), Int(data[offset + 1]), Int(data[offset + 2]), Int(data[offset + 3]))
        }
        func distance(_ a: (Int, Int, Int, Int), _ b: (Int, Int, Int, Int)) -> Int {
            max(abs(a.0 - b.0), abs(a.1 - b.1), abs(a.2 - b.2))
        }
        var transparent = 0
        for y in 0..<height {
            for x in 0..<width where pixel(x, y).3 < 255 { transparent += 1 }
        }
        guard let top = (0..<height).first(where: { pixel(6, $0).3 == 255 }) else { return nil }
        // The panel's color: 3 pt in from the left, 2 pt into the panel.
        let panel = pixel(6, top + 4)
        // A rule: one opaque color across the whole width, not the panel's.
        func isRule(_ y: Int) -> Bool {
            let first = pixel(0, y)
            guard first.3 == 255, distance(first, panel) > 3 else { return false }
            return (0..<width).allSatisfy { distance(pixel($0, y), first) <= 3 }
        }
        func gaps(_ rows: Range<Int>) -> Gaps? {
            var (minY, maxY, minX, maxX) = (Int.max, Int.min, Int.max, Int.min)
            for y in rows {
                for x in 0..<width where pixel(x, y).3 == 255 && distance(pixel(x, y), panel) > 14 {
                    (minY, maxY) = (min(minY, y), max(maxY, y))
                    (minX, maxX) = (min(minX, x), max(maxX, x))
                }
            }
            guard minY <= maxY else { return nil }
            return Gaps(top: minY - rows.lowerBound, bottom: rows.upperBound - 1 - maxY, left: minX, right: width - 1 - maxX)
        }
        guard let headerRule = (top..<height).first(where: isRule), let header = gaps(top..<headerRule) else { return nil }
        self.top = top
        self.headerRule = headerRule
        self.header = header
        // The footer's rule: the last one, below the header's own band.
        if let last = (0..<height).reversed().first(where: isRule), last > headerRule + 2,
           let bottom = (last..<height).last(where: { pixel(6, $0).3 == 255 }) {
            footerRule = last
            footer = gaps((last + 1)..<(bottom + 1))
        } else {
            footerRule = nil
            footer = nil
        }
        transparentPixels = transparent
    }
}
