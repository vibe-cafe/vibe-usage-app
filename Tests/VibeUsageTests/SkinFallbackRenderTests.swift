import AppKit
import SwiftUI
import Testing
@testable import VibeUsage

/// Off-screen renders of the skin fallback's native parts (#195), opt-in:
///
///     VIBE_USAGE_RENDER_SKIN_FALLBACK=<dir> swift test --filter SkinFallbackRenderTests
///
/// The base panels after a skin failed (the notice and 「重试」 on top), and
/// a 360 × 420 skin panel with and without the pause line, light and dark.
/// The skin is a stand-in drawn natively (no WebKit off screen) with a bottom
/// bar, to show the bar moving up. Fixtures only: isolated preferences,
/// a stand-in host, no network.
@MainActor
struct SkinFallbackRenderTests {
    nonisolated static let outputDirectory = ProcessInfo.processInfo.environment["VIBE_USAGE_RENDER_SKIN_FALLBACK"]

    @Test(.enabled(if: outputDirectory != nil))
    func renderFallback() async throws {
        let bundle = try #require(PanelTestResources.bundle)
        AppFonts.register(from: bundle)
        let directory = URL(fileURLWithPath: Self.outputDirectory!, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // 1. The base panels after the skin failed.
        for style in [InterfaceStyle.classic, .modern] {
            let fixture = PanelFixture(PanelScene(id: "skin-fallback", title: "皮肤退回", recent: RecentUsageScene()))
            defer { fixture.tearDown() }
            fixture.state.interfaceStyle.select(style)
            try await fixture.prepare()
            let skin = try await Self.failedSkin(on: fixture.state)
            #expect(skin.showsFailureNotice && skin.phase == .base)
            let png = style == .classic
                ? try await Self.render(PanelRootView(layout: ModernPanelLayout()).environment(\.skinPanel, skin), fixture: fixture,
                                        size: CGSize(width: 520, height: 620), corner: 12)
                : try await Self.renderModern(skin: skin, fixture: fixture)
            try Self.write(png, "1-退回提示-\(style == .classic ? "经典" : "新版").png", to: directory)
        }

        // 2. A skin panel, with the pause line and without, both appearances.
        for (paused, name) in [(true, "2-暂停提示行"), (false, "对照-无暂停")] {
            for dark in [true, false] {
                let fixture = PanelFixture(PanelScene(id: "skin-pause", title: "皮肤暂停行"))
                defer { fixture.tearDown() }
                if paused {
                    for index in fixture.state.rateLimits.indices where fixture.state.rateLimits[index].provider == .codex {
                        fixture.state.rateLimits[index].liveFailure = .egressRegionUnsupported("CN")
                    }
                }
                let skin = try await Self.shownSkin(on: fixture.state)
                let png = try await Self.render(
                    PanelRootView(layout: ModernPanelLayout()).environment(\.skinPanel, skin), fixture: fixture,
                    size: CGSize(width: 360, height: 420), corner: 16, dark: dark
                )
                try Self.write(png, "\(name)-\(dark ? "深色" : "浅色").png", to: directory)
            }
        }
    }

    // MARK: Skin states

    /// A skin whose page did not load in time: the base panel, with the notice.
    private static func failedSkin(on state: AppState) async throws -> SkinPanel {
        let skin = SkinPanel(appState: state, library: library(), host: StubSkinHost(), appearance: { .dark },
                             loadTimeout: .milliseconds(1))
        await skin.refreshList()
        skin.select(BuiltInSkins.fixtures.keys.sorted().first)
        skin.panelWillOpen()
        for _ in 0..<500 where !skin.showsFailureNotice { try await Task.sleep(for: .milliseconds(2)) }
        return skin
    }

    /// The 360 fixture skin, ready, drawn by the stand-in page.
    private static func shownSkin(on state: AppState) async throws -> SkinPanel {
        let host = RenderSkinHost()
        let skin = SkinPanel(appState: state, library: library(), host: host, appearance: { .dark })
        await skin.refreshList()
        skin.select(BuiltInSkins.fixtures.keys.sorted().first)
        skin.panelWillOpen()
        for _ in 0..<500 where host.surface.onPageEvent == nil { try await Task.sleep(for: .milliseconds(2)) }
        host.surface.onPageEvent?(.ready)
        #expect(skin.phase == .ready)
        return skin
    }

    private static func library() -> SkinLibrary {
        SkinLibrary(root: FileManager.default.temporaryDirectory.appending(path: "SkinFallbackRender-\(UUID().uuidString)"),
                    builtIns: BuiltInSkins.folders(includingFixtures: true), interface: .current)
    }

    // MARK: Drawing

    private static func write(_ png: Data, _ name: String, to directory: URL) throws {
        let url = directory.appendingPathComponent(name)
        try png.write(to: url)
        print("[skin-fallback] \(url.path)")
    }

    private static let margin: CGFloat = 24

    private static func render(_ root: some View, fixture: PanelFixture, size: CGSize, corner: CGFloat,
                               dark: Bool = true) async throws -> Data {
        let framed = root
            .environment(fixture.state)
            .environmentObject(fixture.updater)
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: corner, style: .continuous)
                .stroke(dark ? Color.white.opacity(0.12) : Color.black.opacity(0.2), lineWidth: 1))
            .padding(margin)
            .background(dark ? Color(white: 0.17) : Color(white: 0.9))
        let host = SkinRenderHost(framed, size: CGSize(width: size.width + 2 * margin, height: size.height + 2 * margin),
                                  appearance: dark ? .darkAqua : .aqua)
        for _ in 0..<3 { try await host.settle() }
        return try host.png(scale: 2)
    }

    /// The new panel at the height it asks for.
    private static func renderModern(skin: SkinPanel, fixture: PanelFixture) async throws -> Data {
        var preview = RecentUsagePreview()
        preview.now = RecentUsageFixtures.now
        let reported = HeightBox()
        let probe = SkinRenderHost(
            PanelRootView(layout: ModernPanelLayout()) { reported.value = $0 }
                .environment(\.skinPanel, skin)
                .environment(fixture.state).environment(\.recentUsagePreview, preview).environmentObject(fixture.updater),
            size: CGSize(width: 520, height: 2_000), appearance: .darkAqua
        )
        for _ in 0..<40 where reported.value == nil { try await probe.settle() }
        try await probe.settle()
        let height = try #require(reported.value)
        print("[skin-fallback] 新版面板带退回提示：\(height) pt")
        return try await render(
            PanelRootView(layout: ModernPanelLayout()).environment(\.skinPanel, skin).environment(\.recentUsagePreview, preview),
            fixture: fixture, size: CGSize(width: 520, height: height), corner: 16
        )
    }
}

@MainActor
private final class HeightBox {
    var value: CGFloat?
}

/// A stand-in skin page: its own background, a figure, and a bottom bar of
/// buttons, the part a pause line pushes up.
private struct StandInSkin: View {
    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("今天").font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
                Text("$12.40").font(.system(size: 40, weight: .light, design: .monospaced)).foregroundStyle(.white)
                Text("皮肤自己画的内容").font(.system(size: 12)).foregroundStyle(.white.opacity(0.5))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(20)
            HStack {
                Text("同步用量").font(.system(size: 12)).foregroundStyle(.white.opacity(0.8))
                Spacer()
                Text("设置").font(.system(size: 12)).foregroundStyle(.white.opacity(0.8))
            }
            .padding(.horizontal, 20)
            .frame(height: 40)
            .background(Color.white.opacity(0.08))
        }
        .background(Color(red: 0.11, green: 0.13, blue: 0.2))
    }
}

@MainActor
private final class RenderSkinSurface: SkinPanelSurface {
    let view: NSView = NSHostingView(rootView: StandInSkin())
    let isVerified = true
    var onPageEvent: ((SkinPageEvent) -> Void)?
    var onAction: ((Any) -> SkinActionReceipt)?
    func show(_ package: SkinPackage, preview: Bool) throws {}
    func deliver(_ payload: Data) {}
    func heartbeat(_ answered: @escaping @MainActor () -> Void) { answered() }
}

@MainActor
private final class RenderSkinHost: SkinViewHost {
    let surface = RenderSkinSurface()
    var failure: SkinHostError? { nil }
    func preflightWhenIdle() async throws {}
    func makeSurface() async throws -> any SkinPanelSurface { surface }
    func releaseIdleSurface() {}
}

/// A borderless window never ordered on screen; `cacheDisplay` draws the hosting view.
@MainActor
private final class SkinRenderHost<Content: View> {
    private let window: NSWindow
    private let host: NSHostingView<Content>

    init(_ content: Content, size: CGSize, appearance: NSAppearance.Name) {
        _ = NSApplication.shared
        host = NSHostingView(rootView: content)
        host.sizingOptions = []
        window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -20_000, y: -20_000), size: size),
                          styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
    }

    func settle() async throws {
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(30))
        host.layoutSubtreeIfNeeded()
    }

    func png(scale: CGFloat) throws -> Data {
        let size = host.bounds.size
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        return try #require(rep.representation(using: .png, properties: [:]))
    }
}
