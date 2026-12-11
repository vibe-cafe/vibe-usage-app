import AppKit
import SwiftUI
import Testing
@testable import VibeUsage

/// The classic panel set up as `MenuBarController` sets it up (a borderless
/// 520 × 620 `PopoverPanel` whose content view pins an `NSHostingView` with
/// `.minSize` / `.maxSize`), drawn off screen at 2×. The header and footer
/// must sit whole inside the window, each centered in its band.
///
/// Until 2026-12-11 the dashboard's stack (header, a fixed 560 pt scroll
/// view, footer) was 15 pt taller than the window, which cut 7.5 pt off the
/// top and the bottom: the header's buttons sat 4 pt below the window's top
/// edge and 7.5 pt above its rule, the footer's text 9.5 pt below its rule
/// and 1.5 pt above the window's bottom edge.
struct ClassicPanelChromeTests {
    private enum Scene: String, CaseIterable {
        case subscriptions = "四个订阅-滚动前"
        case noSubscriptions = "无订阅卡-滚动前"
        case empty = "暂无数据-无订阅卡-不满一屏"
        case scrolledToEnd = "分布图-滚到底"
        case unlinked = "未登录"

        var panel: PanelScene {
            var panel = PanelScene(id: rawValue, lastSyncMinutesAgo: nil, recent: .init(), styleRollout: .released)
            switch self {
            case .noSubscriptions, .empty: panel.showQuotaSection = false
            case .unlinked: panel.linked = false
            default: break
            }
            return panel
        }
    }

    @Test @MainActor func headerAndFooterSitWholeAndCentered() async throws {
        for appearance in [AppearanceMode.dark, .light] {
            for scene in Scene.allCases where scene != .unlinked {
                let window = try await ClassicPanelWindow(scene.panel, appearance: appearance,
                                                         scrolledToEnd: scene == .scrolledToEnd, hasNoData: scene == .empty)
                defer { window.close() }
                let label = "\(appearance) \(scene.rawValue)"
                #expect(window.panel.frame.size == NSSize(width: 520, height: PopoverPanelSize.classicHeight), "\(label)")
                let chrome = try #require(ChromeMeasurement(try window.bitmap()), "\(label)")
                #expect(chrome.transparentPixels == 0, "\(label)")
                // One pixel at 2× of slack for antialiased edges.
                #expect(abs(chrome.header.top - chrome.header.bottom) <= 1, "\(label) header \(chrome.header)")
                #expect(abs(chrome.footer.top - chrome.footer.bottom) <= 1, "\(label) footer \(chrome.footer)")
            }
        }
    }

    /// `VIBE_USAGE_RENDER_CLASSIC_CHROME=<dir>`: the scenes above, dark and
    /// light, as PNGs at 2×, with the measured gaps printed in points.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VIBE_USAGE_RENDER_CLASSIC_CHROME"] != nil))
    @MainActor func renderChrome() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["VIBE_USAGE_RENDER_CLASSIC_CHROME"]),
                       isDirectory: true)
        for appearance in [AppearanceMode.dark, .light] {
            let directory = root.appendingPathComponent(appearance == .dark ? "深色" : "浅色", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for scene in Scene.allCases {
                let window = try await ClassicPanelWindow(scene.panel, appearance: appearance,
                                                         scrolledToEnd: scene == .scrolledToEnd, hasNoData: scene == .empty)
                defer { window.close() }
                let bitmap = try window.bitmap()
                try #require(bitmap.representation(using: .png, properties: [:]))
                    .write(to: directory.appendingPathComponent(scene.rawValue + ".png"))
                if let chrome = ChromeMeasurement(bitmap) {
                    print("classic chrome \(appearance) \(scene.rawValue): window \(window.panel.frame.size), \(chrome)")
                } else {
                    print("classic chrome \(appearance) \(scene.rawValue): window \(window.panel.frame.size), no rules found")
                }
            }
        }
    }
}

/// `MenuBarController.ensurePanel()`'s window and host, off screen and never
/// ordered in.
@MainActor
private final class ClassicPanelWindow {
    let panel: PopoverPanel
    private let host: NSView
    private let fixture: PanelFixture
    private let animator = PanelHeightAnimator()

    /// `hasNoData`: an account with nothing recorded yet (「暂无数据」).
    init(_ scene: PanelScene, appearance: AppearanceMode, scrolledToEnd: Bool, hasNoData: Bool) async throws {
        _ = NSApplication.shared
        fixture = PanelFixture(scene, appliesAppearance: true)
        fixture.state.appearance.select(appearance)
        try #require(fixture.state.interfaceStyle.current == .classic)
        try await fixture.prepare()
        if hasNoData { fixture.state.hasAnyData = false }
        if scene.linked { fixture.state.lastSyncTime = Date().addingTimeInterval(-11 * 60) }
        if let first = scene.subscriptions.first { fixture.state.selectQuotaTab(first) }
        let root = PanelRootView(layout: ModernPanelLayout())
            .environment(fixture.state)
            .environmentObject(fixture.updater)
        let hosting = NSHostingView(rootView: root)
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
        // the host's first layout.
        animator.panelWillOpen(panel, size: PopoverPanelSize.target(skin: nil, style: .classic, modernHeight: 0,
                                                                     maxHeight: .infinity))
        try await settle()
        if scrolledToEnd {
            try scrollToEnd()
            try await settle()
        }
    }

    func close() {
        animator.stop()
        fixture.tearDown()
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
/// differs from the panel's color in RGB) between the window's top edge and
/// the header's rule, and between the footer's rule and the bottom edge.
private struct ChromeMeasurement: CustomStringConvertible {
    struct Gaps: CustomStringConvertible {
        var top, bottom, left, right: Int
        var description: String {
            "top \(Double(top) / 2) pt, bottom \(Double(bottom) / 2) pt, left \(Double(left) / 2) pt, right \(Double(right) / 2) pt"
        }
    }

    var header: Gaps
    var footer: Gaps
    /// The header rule's top and the footer rule's bottom, in pixels.
    var rules: (Int, Int)
    var transparentPixels: Int

    var description: String {
        "header [\(header)], footer [\(footer)], rules at \(Double(rules.0) / 2) pt and \(Double(rules.1) / 2) pt, transparent pixels \(transparentPixels)"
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
        // The panel's color: 3 pt in from the left, half way down (the
        // scroll view's leading padding).
        let panel = pixel(6, height / 2)
        var transparent = 0
        for y in 0..<height {
            for x in 0..<width where pixel(x, y).3 < 255 { transparent += 1 }
        }
        // A rule: one color across the whole width, not the panel's.
        func isRule(_ y: Int) -> Bool {
            let first = pixel(0, y)
            guard first.3 == 255, distance(first, panel) > 3 else { return false }
            return (0..<width).allSatisfy { distance(pixel($0, y), first) <= 3 }
        }
        guard let headerRule = (0..<height).first(where: isRule),
              let footerRule = (0..<height).reversed().first(where: isRule), footerRule > headerRule + 2 else { return nil }
        func gaps(_ rows: Range<Int>) -> Gaps? {
            var (top, bottom, left, right) = (Int.max, Int.min, Int.max, Int.min)
            for y in rows {
                for x in 0..<width where pixel(x, y).3 == 255 && distance(pixel(x, y), panel) > 14 {
                    (top, bottom) = (min(top, y), max(bottom, y))
                    (left, right) = (min(left, x), max(right, x))
                }
            }
            guard top <= bottom else { return nil }
            return Gaps(top: top - rows.lowerBound, bottom: rows.upperBound - 1 - bottom, left: left, right: width - 1 - right)
        }
        guard let header = gaps(0..<headerRule), let footer = gaps((footerRule + 1)..<height) else { return nil }
        self.header = header
        self.footer = footer
        rules = (headerRule, footerRule + 1)
        transparentPixels = transparent
    }
}
