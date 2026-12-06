import AppKit
import Foundation
import SwiftUI
import Testing
@testable import VibeUsage

/// The Settings window's themes: classic keeps the 2026-11-20
/// metrics, modern lines up with the panel, and the rules the modern look
/// adds (number runs, menu placement) hold without rendering.
struct SettingsThemeTests {
    /// The base style picks the layout and the appearance its colors (#274:
    /// classic light used to borrow modern light).
    @Test
    func eachStyleHasADarkAndALightTheme() {
        for style in [InterfaceStyle.classic, .modern] {
            for appearance in [ResolvedAppearance.dark, .light] {
                let theme = SettingsTheme.of(style, appearance: appearance)
                #expect(theme.style == style)
                #expect(theme.appearance == appearance)
                #expect(theme.isModern == (style == .modern))
                #expect(theme.colorScheme == (appearance == .light ? .light : .dark))
            }
        }
    }

    /// Every combination of release gate, panel style, appearance choice and
    /// system appearance, through the preference the window reads and the
    /// window the controller themes. With the gate closed both styles keep
    /// their original dark Settings.
    @Test(arguments: [false, true]) @MainActor
    func themeRuleCoversEveryCombination(gate: Bool) throws {
        let domain = TestPreferences.makeDomain("SettingsThemeRule")
        defer { TestPreferences.remove(domain) }
        let preference = InterfaceStylePreference(domain: domain, rollout: .externalTest, appliesAppearancePreference: gate)
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        for style in [InterfaceStyle.classic, .modern] {
            preference.select(style)
            for mode in [AppearanceMode.light, .dark, .system] {
                preference.appearance.select(mode)
                for system in [ResolvedAppearance.light, .dark] {
                    preference.appearance.updateSystem(try #require(system.appKit))
                    let resolved = mode.resolved(system: system)
                    let expected: SettingsTheme = switch (gate, style, resolved) {
                    case (false, .classic, _), (true, .classic, .dark): .classic
                    case (true, .classic, .light): .classicLight
                    case (false, .modern, _), (true, .modern, .dark): .modern
                    case (true, .modern, .light): .modernLight
                    }
                    let context = "gate \(gate), \(style), \(mode), system \(system)"
                    let theme = preference.settingsTheme
                    #expect(theme.style == expected.style, "\(context)")
                    #expect(theme.appearance == expected.appearance, "\(context)")
                    SettingsWindowController().followTheme(preference, in: window)
                    #expect(window.appearance?.name == expected.appearance.appKit?.name, "\(context)")
                    #expect(window.backgroundColor == expected.contentNSColor, "\(context)")
                }
            }
        }
    }

    @Test(arguments: [false, true]) @MainActor
    func openWindowTracksSystemAndExplicitChoices(gate: Bool) async throws {
        let domain = TestPreferences.makeDomain("SettingsAppearance")
        defer { TestPreferences.remove(domain) }
        let style = InterfaceStylePreference(domain: domain, rollout: .externalTest, appliesAppearancePreference: gate)
        style.select(.classic)
        let source = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        source.appearance = NSAppearance(named: .darkAqua)
        style.appearance.followSystem(source)
        let controller = SettingsWindowController()
        controller.followTheme(style, in: window)
        func check(_ expected: SettingsTheme) async throws {
            try await waitForDashboard {
                window.appearance?.name == expected.appearance.appKit?.name &&
                window.backgroundColor == expected.contentNSColor
            }
        }
        try await check(.classic)
        source.appearance = NSAppearance(named: .aqua)
        try await waitForDashboard { style.appearance.system == .light }
        try await check(gate ? .classicLight : .classic)
        style.appearance.select(.dark)
        try await check(.classic)
        style.select(.modern)
        try await check(.modern)
        style.appearance.select(.light)
        // Synchronous too: with the switch off a stored light choice must not reach the theme.
        #expect(style.settingsTheme.appearance == (gate ? .light : .dark))
        try await check(gate ? .modernLight : .modern)
    }

    @Test
    func classicKeepsTheFinalizedLayout() {
        let theme = SettingsTheme.classic
        #expect(theme.sidebarWidth == 168)
        #expect(theme.windowButtonCenter == CGPoint(x: 22, y: 24))
        #expect(theme.pageTopInset == 20)
        #expect(theme.pageHorizontalInset == 22)
        #expect(theme.rowHeight == 44)
        #expect(theme.tallRowHeight == 52)
        #expect(theme.rowLeading == 14)
        #expect(theme.cardPadding == EdgeInsets())
    }

    /// Classic dark's paints stay the finalized ones, including the control
    /// colors that #274 moved from the controls into the theme.
    @Test
    func classicDarkKeepsItsColors() throws {
        let theme = SettingsTheme.classic
        let hex: [(Color, UInt32)] = [
            (theme.background, 0x1E1E1E), (theme.sidebarBackground, 0x181818),
            (theme.cardTop, 0x292929), (theme.cardBottom, 0x292929), (theme.raised, 0x383838),
            (theme.configBlock, 0x323232), (theme.inset, 0x1B1B1B), (theme.band, 0x222222),
            (theme.text, 0xE9E9E9), (theme.secondaryText, 0x9C9C9C), (theme.tertiaryText, 0x6A6A6A),
            (theme.ok, 0x3CCB7F), (theme.success, 0x3CCB7F), (theme.amber, 0xE5A43B), (theme.red, 0xF0645D),
            (theme.dropLine, 0x3CCB7F), (theme.tint, 0x3CCB7F),
            (theme.switchOn, 0x3CCB7F), (theme.switchKnob, 0xF4F4F4), (theme.segmentSelected, 0x505050),
            (theme.primaryFill, 0xE9E9E9), (theme.primaryLabel, 0x1E1E1E),
        ]
        for (color, value) in hex {
            #expect(try Self.rgba(color) == Self.rgba(Color(settingsHex: value)), "\(String(value, radix: 16))")
        }
        let white: [(Color, Double)] = [
            (theme.line, 0.075), (theme.strongLine, 0.14), (theme.selection, 0.11),
            (theme.switchOff, 0.17), (theme.buttonFill, 0.10), (theme.buttonBorder, 0.10),
            (theme.segmentTrack, 0.07), (theme.clearButton, 0.17),
        ]
        for (color, opacity) in white {
            #expect(try Self.rgba(color) == Self.rgba(Color.white.opacity(opacity)), "white \(opacity)")
        }
        #expect(theme.appearance == .dark && theme.style == .classic)
    }

    /// Classic light is classic with other colors: every metric and font is
    /// classic's, and the page's own structural switches (which read
    /// `isModern`) see classic.
    @Test
    func classicLightOnlyChangesColors() {
        let dark = SettingsTheme.classic
        let light = SettingsTheme.classicLight
        #expect(light.style == .classic && light.appearance == .light)
        #expect(!light.isModern && light.isLight)
        #expect(light.sidebarWidth == dark.sidebarWidth)
        #expect(light.windowButtonCenter == dark.windowButtonCenter)
        #expect(light.pageTopInset == dark.pageTopInset)
        #expect(light.pageHorizontalInset == dark.pageHorizontalInset)
        #expect(light.pageBottomInset == dark.pageBottomInset)
        #expect(light.cardGap == dark.cardGap)
        #expect(light.cardPadding == dark.cardPadding)
        #expect(light.rowLeading == dark.rowLeading)
        #expect(light.rowTrailing == dark.rowTrailing)
        #expect(light.rowHeight == dark.rowHeight)
        #expect(light.tallRowHeight == dark.tallRowHeight)
        #expect(light.pageTitle == dark.pageTitle)
        #expect(light.pageTitleTracking == dark.pageTitleTracking)
        #expect(light.label == dark.label)
        #expect(light.body == dark.body)
        #expect(light.mono == dark.mono)
        #expect(light.caption == dark.caption)
        #expect(light.tag == dark.tag)
        #expect(light.sectionTitle == dark.sectionTitle)
        #expect(light.status == dark.status)
        #expect(light.fieldText == dark.fieldText)
        #expect(light.fieldPrompt == dark.fieldPrompt)
        #expect(light.numberFont == nil && dark.numberFont == nil)
        #expect(QuotaProductRow.statusWidth(light) == QuotaProductRow.statusWidth(dark))
        #expect(QuotaProductRow.nameInset(light) == QuotaProductRow.nameInset(dark))
        #expect(QuotaProductRow.rowHeight(light) == QuotaProductRow.rowHeight(dark))
        #expect(QuotaProductRow.expansionLeading(light) == QuotaProductRow.expansionLeading(dark))
    }

    /// Text in classic light holds 4.5:1 on every surface it is drawn on:
    /// the page, the sidebar, the cards, the 「未开启」 band, the expanded
    /// block, fields and wells, buttons and segments.
    @Test
    func classicLightTextHoldsContrast() throws {
        let theme = SettingsTheme.classicLight
        let pairs: [(String, Color, Color)] = [
            ("text on page", theme.text, theme.background),
            ("text on sidebar", theme.text, theme.sidebarBackground),
            ("text on card", theme.text, theme.cardTop),
            ("secondary on page", theme.secondaryText, theme.background),
            ("secondary on sidebar", theme.secondaryText, theme.sidebarBackground),
            ("secondary on card", theme.secondaryText, theme.cardTop),
            ("secondary on band", theme.secondaryText, theme.band),
            ("secondary on block", theme.secondaryText, theme.configBlock),
            ("secondary on well", theme.secondaryText, theme.inset),
            ("tertiary on page", theme.tertiaryText, theme.background),
            ("tertiary on card", theme.tertiaryText, theme.cardTop),
            ("tertiary on field", theme.tertiaryText, theme.inset),
            ("amber on card", theme.amber, theme.cardTop),
            ("amber on block", theme.amber, theme.configBlock),
            ("red on page", theme.red, theme.background),
            ("red on card", theme.red, theme.cardTop),
            ("red on block", theme.red, theme.configBlock),
            ("success on card", theme.success, theme.cardTop),
            ("text on button", theme.text, theme.buttonFill),
            ("red on button", theme.red, theme.buttonFill),
            ("primary label", theme.primaryLabel, theme.primaryFill),
            ("text on segment", theme.text, theme.segmentSelected),
            ("text on segment track", theme.text, theme.segmentTrack),
        ]
        for (name, foreground, background) in pairs {
            let ratio = try Self.contrast(foreground, background)
            #expect(ratio >= 4.5, "\(name): \(ratio)")
        }
    }

    private static func rgba(_ color: Color) throws -> [Int] {
        let ns = try #require(NSColor(color).usingColorSpace(.sRGB))
        return [ns.redComponent, ns.greenComponent, ns.blueComponent, ns.alphaComponent].map { Int(($0 * 1000).rounded()) }
    }

    /// WCAG 2 contrast of two opaque sRGB colors.
    private static func contrast(_ a: Color, _ b: Color) throws -> Double {
        func luminance(_ color: Color) throws -> Double {
            let ns = try #require(NSColor(color).usingColorSpace(.sRGB))
            #expect(ns.alphaComponent == 1)
            let linear = [ns.redComponent, ns.greenComponent, ns.blueComponent].map { value -> Double in
                let c = Double(value)
                return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        }
        let (x, y) = (try luminance(a), try luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    /// The modern page column is a panel's width (520) and its text sits on
    /// the panel's 28 pt line; rows are 37 pt (36 + rule), the design's
    /// overview line (the panel's overview has spaced its rows since
    /// 2026-11-28; Settings kept 37).
    @Test
    func modernLinesUpWithThePanel() {
        let theme = SettingsTheme.modern
        #expect(SettingsTheme.windowSize.width == 700)
        #expect(SettingsTheme.windowSize.width - theme.sidebarWidth == 520)
        #expect(theme.pageHorizontalInset == 12)
        #expect(theme.pageHorizontalInset + theme.cardPadding.leading == 28)
        #expect(theme.rowHeight + 1 == 37)
        #expect(theme.cardGap == 8)
        #expect(QuotaProductRow.statusWidth(theme) == 96)
        #expect(QuotaProductRow.nameInset(theme) == 36)
        #expect(QuotaProductRow.rowHeight(theme) == 37)
        #expect(QuotaProductRow.expansionLeading(theme) == QuotaProductRow.nameInset(theme))
    }

    @Test
    func digitsBecomeNumberRunsAndVersionsStayWhole() {
        func runs(_ string: String) -> [String] {
            SettingsNumberText.runs(string).map { $0.isNumber ? "[\($0.text)]" : $0.text }
        }
        #expect(runs("正常 · 26 分钟前") == ["正常 · ", "[26]", " 分钟前"])
        #expect(runs("版本 0.8.1 (47)") == ["版本 ", "[0.8.1 (47)]"])
        #expect(runs("版本 0.8.1 (47) · 外测") == ["版本 ", "[0.8.1 (47)]", " · 外测"])
        #expect(runs("4 / 8 已开启 · 拖动排序") == ["[4]", " / ", "[8]", " 已开启 · 拖动排序"])
        #expect(runs("© 2026 VibeCafé · MIT 许可证") == ["© ", "[2026]", " VibeCafé · MIT 许可证"])
        #expect(runs("同步中…") == ["同步中…"])
        #expect(runs("") == [])
    }

    // MARK: - Menu placement

    private let window = CGSize(width: 700, height: 460)

    @Test
    func menuHangsUnderItsButtonRightAligned() {
        let anchor = CGRect(x: 500, y: 200, width: 150, height: 24)
        let size = SettingsMenuPlacement.size(rows: 3)
        #expect(size == CGSize(width: 172, height: 90))
        let origin = SettingsMenuPlacement.origin(anchor: anchor, menuSize: size, container: window)
        #expect(origin == CGPoint(x: 650 - 172, y: 228))
    }

    @Test
    func menuFlipsAboveWhenTheWindowIsTooShort() {
        let anchor = CGRect(x: 500, y: 400, width: 150, height: 24)
        let size = SettingsMenuPlacement.size(rows: 3)
        let origin = SettingsMenuPlacement.origin(anchor: anchor, menuSize: size, container: window)
        #expect(origin.y == 306, "got \(origin)")
    }

    @Test
    func menuStaysInsideTheWindow() {
        let size = SettingsMenuPlacement.size(rows: 3)
        let nearLeft = SettingsMenuPlacement.origin(
            anchor: CGRect(x: 10, y: 100, width: 60, height: 24), menuSize: size, container: window
        )
        #expect(nearLeft.x == 8)
        // No room above either: stays below rather than leaving the top edge.
        let tiny = CGSize(width: 700, height: 120)
        let cramped = SettingsMenuPlacement.origin(
            anchor: CGRect(x: 500, y: 40, width: 150, height: 24), menuSize: size, container: tiny
        )
        #expect(cramped.y == 68)
    }

    // MARK: - Style switch keeps the window's state

    /// Switching the style only changes the theme the window reads: the
    /// per-window model (drafts, re-link) and navigation are the same objects
    /// with the same contents afterwards.
    @Test @MainActor
    func switchingStyleKeepsDraftsAndNavigation() async throws {
        let suite = TestPreferences.makeDomain("SettingsThemeTests")
        let defaults = UserDefaults(suiteName: suite)!
        defer { TestPreferences.remove(suite) }
        // An external-test build in its own preferences domain: the choice is
        // offered and starts on modern.
        let appState = AppState(
            loadConfig: { nil },
            quotaDefaults: defaults,
            quotaProductDiscoverer: { [] },
            interfaceStyle: InterfaceStylePreference(domain: suite, rollout: .externalTest),
            deviceLinkService: .awaitingApproval
        )
        let model = SettingsModel(appState: appState)
        defer { model.relink.cancel() }
        let navigation = SettingsNavigation()
        navigation.page = .directories
        navigation.expandedProviders = [.zCode]
        model.codexExtraHome = "~/work/codex"
        model.zCodeAPIKeyDraft = "draft-key"
        model.relink.start()
        for _ in 0..<200 where model.relinkUserCode == nil {
            try await Task.sleep(for: .milliseconds(5))
        }

        #expect(appState.interfaceStyle.canSelect)
        #expect(SettingsTheme.of(appState.interfaceStyle.current).isModern)
        appState.interfaceStyle.select(.classic)
        #expect(!SettingsTheme.of(appState.interfaceStyle.current).isModern)

        #expect(navigation.page == .directories)
        #expect(navigation.expandedProviders == [.zCode])
        #expect(model.codexExtraHome == "~/work/codex")
        #expect(model.zCodeAPIKeyDraft == "draft-key")
        #expect(model.isRelinking)
        #expect(model.relinkUserCode == "WDJB-MJHT")
    }
}

private extension DeviceLinkService {
    /// Hands out a code, then waits for an approval that never comes. No
    /// server, browser or real wait is involved.
    static let awaitingApproval = DeviceLinkService(
        requestCode: { _, _, _ in
            DeviceCodeResponse(deviceCode: "fixture", userCode: "WDJB-MJHT", verificationUri: "",
                               verificationUriComplete: "", expiresIn: 900, interval: 5)
        },
        poll: { _, _ in DevicePollResponse(apiKey: nil, apiUrl: nil, error: "authorization_pending") },
        sleep: { _ in try await Task.sleep(for: .seconds(3_600)) },
        now: { Date() },
        openURL: { _ in },
        hostname: { nil }
    )
}
