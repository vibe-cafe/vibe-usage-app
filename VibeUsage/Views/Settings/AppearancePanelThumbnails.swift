import AppKit
import SwiftUI

/// Only the bitmaps join the Settings hierarchy. The render hosts never inherit
/// its AppState, skin, updater, input, or accessibility environment.
@MainActor
struct AppearancePanelThumbnails {
    let light: CGImage?
    let dark: CGImage?

    /// How many thumbnail pictures have been captured (tests only; also compiled in Release,
    /// where the skin lockdown regression builds the test target).
    private(set) static var captureCount = 0

    static func render(style: InterfaceStyle) async -> Self {
        let now = Date()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeUsage.AppearanceThumbnails-\(UUID().uuidString)", isDirectory: true)
        // A temporary absolute suite path keeps even future writes out of ~/Library/Preferences.
        let domain = directory.appendingPathComponent("preferences").path
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaults = UserDefaults(suiteName: domain)!
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: directory)
        }
        let sample = AppState(thumbnail: AppearancePanelSample(now: now), style: style, defaults: defaults)
        let updater = UpdaterViewModel(defaults: defaults) // No Sparkle controller.

        func capture(_ theme: ModernTheme) async -> CGImage? {
            let size = CGSize(width: ModernTheme.panelWidth, height: 620)
            let panel = Group {
                switch style {
                case .classic: PopoverView()
                case .modern: ModernPanelView()
                }
            }
            .frame(width: size.width, height: size.height, alignment: .top)
            .environment(sample)
            .environmentObject(updater)
            .environment(\.modernTheme, theme)
            .environment(\.modernQuotaPreview, ModernQuotaPreview(now: now))
            .environment(\.colorScheme, theme.colorScheme)
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            let host = NSHostingView(rootView: panel)
            host.sizingOptions = []
            // The native scroll views need a backing window for cacheDisplay.
            // This window is never ordered in or given focus.
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless,
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded()
            // Allow the panel's measured scroll height to reach SwiftUI.
            await Task.yield()
            guard !Task.isCancelled else { return nil }
            host.layoutSubtreeIfNeeded()
            // 520 source pixels already exceed a Retina tile's width. Avoid
            // retaining full Retina panel captures for these small illustrations.
            guard let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ) else { return nil }
            bitmap.size = size
            host.cacheDisplay(in: host.bounds, to: bitmap)
            Self.captureCount += 1
            return bitmap.cgImage
        }

        let dark = await capture(.dark)
        let light: CGImage?
        if style == .modern && !Task.isCancelled {
            light = await capture(.light)
        } else {
            light = dark
        }
        return Self(light: light, dark: dark)
    }
}
