import SwiftUI
import Testing
@testable import VibeUsage

/// The actual titled preview window, with a fixture page in place of WebKit's
/// remote layer (cacheDisplay cannot capture that layer off screen).
@MainActor
struct SkinPreviewRenderTests {
    nonisolated static let directory = ProcessInfo.processInfo.environment["VIBE_USAGE_RENDER_SKIN_PREVIEW"]

    @Test(.enabled(if: directory != nil))
    func twoWindowStates() async throws {
        _ = NSApplication.shared
        let f = SkinPanelFixture()
        defer { f.clean() }
        await f.panel.refreshList()
        let skin = try #require(f.panel.skins.first { $0.id == "vibe-usage.minimal" })
        let preview = try #require(f.panel.preview(skin))
        defer { preview.close() }
        try await waitForDashboard { preview.surface != nil }
        let page = try #require(preview.surface as? StubSkinSurface)
        page.onPageEvent?(.ready)
        let fixture = NSHostingView(rootView: VStack(alignment: .leading, spacing: 4) {
            Text("今天").foregroundStyle(.secondary)
            Text("$12.40").font(.system(size: 44, weight: .light, design: .monospaced))
            Text("421K Token").foregroundStyle(.secondary)
            Spacer()
            HStack { Text("Codex · 5h"); Spacer(); Text("32%").monospacedDigit() }
            ProgressView(value: 0.32).tint(.primary)
        }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(nsColor: .controlBackgroundColor)))
        fixture.autoresizingMask = [.width, .height]
        page.view.addSubview(fixture)
        let controller = SkinPreviewWindow(preview: preview)
        let window = controller.window
        window.appearance = NSAppearance(named: .aqua)
        let frame = try #require(window.contentView?.superview)
        let directory = URL(fileURLWithPath: Self.directory!, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in ["preview", "preview-errors"] {
            if name == "preview-errors" {
                page.onPageEvent?(.issue(.init(kind: .script, detail: "ReferenceError: total is not defined",
                                               path: "scripts/usage.js", line: 18)))
                page.onPageEvent?(.issue(.init(kind: .policy, detail: "font-src · https://fonts.example.test")))
            }
            for _ in 0..<3 {
                frame.layoutSubtreeIfNeeded()
                fixture.frame = page.view.bounds
                try await Task.sleep(for: .milliseconds(30))
            }
            let rep = try #require(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
            frame.cacheDisplay(in: frame.bounds, to: rep)
            let png = try #require(rep.representation(using: .png, properties: [:]))
            try png.write(to: directory.appending(path: name + ".png"))
        }
    }
}
