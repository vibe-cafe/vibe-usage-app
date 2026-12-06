import AppKit
import SwiftUI
import Testing
@testable import VibeUsage

/// The ways back from a skin (#195) that need no page: the status item's
/// clicks, the panel's keys, the native pause line.
@MainActor
@Suite struct SkinFallbackTests {
    // MARK: Status item

    /// No skin selected (or web skins off): exactly today's behavior. The
    /// button keeps its own events, so a right click never reaches it, and a
    /// left click, Control-click included, opens or closes the panel.
    @Test func withoutASkinTheStatusItemBehavesAsBefore() {
        let base = NSEvent.EventTypeMask.leftMouseUp
        #expect(StatusItemClick.mask(base: base, skinSelected: false) == base)
        for modifiers: NSEvent.ModifierFlags in [[], [.control], [.option], [.command]] {
            #expect(StatusItemClick.action(type: .leftMouseUp, modifiers: modifiers, skinSelected: false) == .togglePanel)
        }
        #expect(StatusItemClick.action(type: nil, modifiers: [], skinSelected: false) == .togglePanel)
    }

    @Test func withASkinARightOrControlClickOpensOnlyTheMenu() {
        let base = NSEvent.EventTypeMask.leftMouseUp
        #expect(StatusItemClick.mask(base: base, skinSelected: true) == [.leftMouseUp, .rightMouseUp])
        #expect(StatusItemClick.action(type: .rightMouseUp, modifiers: [], skinSelected: true) == .showMenu)
        #expect(StatusItemClick.action(type: .leftMouseUp, modifiers: [.control], skinSelected: true) == .showMenu)
        #expect(StatusItemClick.action(type: .leftMouseUp, modifiers: [], skinSelected: true) == .togglePanel)
        #expect(StatusItemClick.action(type: .leftMouseUp, modifiers: [.option], skinSelected: true) == .togglePanel)
    }

    @Test func aRealStatusButtonKeepsItsOwnEventsWithoutASkin() {
        _ = NSApplication.shared
        let button = NSStatusBarButton(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
        let base = NSEvent.EventTypeMask(rawValue: UInt64(button.sendAction(on: .leftMouseUp)))
        button.sendAction(on: base)
        // The mask the controller sets is the default, read back unchanged.
        let previous = button.sendAction(on: StatusItemClick.mask(base: base, skinSelected: false))
        #expect(NSEvent.EventTypeMask(rawValue: UInt64(previous)) == base)
        #expect(!base.contains(.rightMouseUp))
    }

    // MARK: Keys

    @Test func withoutASkinEscapeAndOtherKeysBehaveAsBefore() {
        #expect(key(53, menuOpen: true, skin: false) == .closeFilterMenu)
        #expect(key(53, menuOpen: false, skin: false) == .closePanel)
        #expect(key(43, ",", [.command], menuOpen: false, skin: false) == .pass)
        #expect(key(0, "a", menuOpen: false, skin: false) == .pass)
    }

    @Test func withASkinEscapeClosesThePanelAndCommandCommaOpensSettings() {
        #expect(key(53, menuOpen: false, skin: true) == .closePanel)
        #expect(key(53, menuOpen: true, skin: true) == .closePanel)
        #expect(key(43, ",", [.command], menuOpen: false, skin: true) == .openSettings)
        #expect(key(43, ",", [.command, .shift], menuOpen: false, skin: true) == .pass)
        #expect(key(43, ",", [], menuOpen: false, skin: true) == .pass)
        #expect(key(12, "q", [.command], menuOpen: false, skin: true) == .pass)
        // Caps Lock, the function key and keypad flags do not change it.
        #expect(key(43, ",", [.command, .capsLock], menuOpen: false, skin: true) == .openSettings)
        #expect(key(43, ",", [.command, .function, .numericPad], menuOpen: false, skin: true) == .openSettings)
        #expect(key(43, ",", [.command, .option], menuOpen: false, skin: true) == .pass)
        #expect(key(43, ",", [.command, .control, .capsLock], menuOpen: false, skin: true) == .pass)
    }

    private func key(_ code: UInt16, _ characters: String? = nil, _ modifiers: NSEvent.ModifierFlags = [],
                     menuOpen: Bool, skin: Bool) -> PanelKey {
        PanelKey.action(keyCode: code, characters: characters, modifiers: modifiers,
                        filterMenuOpen: menuOpen, skinShown: skin)
    }

    @Test(arguments: [InterfaceStyle.classic, .modern])
    func failureNoticeFollowsItsNativePanelPalette(style: InterfaceStyle) throws {
        func render(classic: ClassicPalette, modern: ModernTheme) throws -> Data {
            let notice = SkinFailureNotice(style: style, retry: {})
                .environment(\.classicPalette, classic)
                .environment(\.modernTheme, modern)
                .frame(width: 480)
            let image = try #require(ImageRenderer(content: notice).cgImage)
            return try #require(image.dataProvider?.data) as Data
        }
        let dark = try render(classic: .dark, modern: .dark)
        let light = try render(classic: style == .classic ? .light : .dark,
                               modern: style == .modern ? .light : .dark)
        #expect(light != dark)
    }

    // MARK: Pause line

    @Test func thePauseLineCoversOnlyTheFourNetworkReasons() {
        let enabled: [ProviderRateLimit.Provider] = [.claudeCode, .codex]
        for (failure, text) in [
            (ProviderRateLimit.LiveFailure.egressRegionUnsupported("CN"), "网络出口在中国大陆，已暂停读取"),
            (.egressUnconfirmed, "无法确认网络出口，已暂停读取"),
            (.proxyNotDetected, "未检测到代理，已暂停读取"),
            (.proxyUnsupported, "代理无法照着走，已暂停读取"),
        ] {
            let snapshots = [ProviderRateLimit(provider: .codex, status: .noData, liveFailure: failure)]
            #expect(QuotaStatusText.networkPauseLine(snapshots, enabled: enabled) == text)
        }
        // An organization's policy, a failed read, nothing at all: no line.
        for failure in [ProviderRateLimit.LiveFailure.claudeBlockedByPolicy, .endpointTimedOut, .credentialsNotFound] {
            let snapshots = [ProviderRateLimit(provider: .claudeCode, status: .ok, liveFailure: failure)]
            #expect(QuotaStatusText.networkPauseLine(snapshots, enabled: enabled) == nil)
        }
        #expect(QuotaStatusText.networkPauseLine([], enabled: enabled) == nil)
    }

    @Test func thePauseLineCountsEnabledSubscriptionsKeptNumbersAndRunningReadsIncluded() {
        var kept = ProviderRateLimit(provider: .codex, status: .ok, liveFailure: .egressRegionUnsupported("CN"))
        kept.fiveHour = RateLimitWindow(utilization: 40, resetsAt: nil, windowDuration: 5 * 3600)
        let empty = ProviderRateLimit(provider: .claudeCode, status: .noData, liveFailure: .egressRegionUnsupported("CN"))
        let off = ProviderRateLimit(provider: .grok, status: .ok, liveFailure: .proxyNotDetected)
        // Same reason for both enabled ones: the reason; Grok is off and not counted.
        #expect(QuotaStatusText.networkPauseLine([kept, empty, off], enabled: [.codex, .claudeCode])
                == "网络出口在中国大陆，已暂停读取")
        // Different reasons: how many.
        #expect(QuotaStatusText.networkPauseLine([kept, empty, off], enabled: [.codex, .claudeCode, .grok])
                == "已暂停读取 3 个订阅")
        let hongKong = ProviderRateLimit(provider: .claudeCode, status: .noData, liveFailure: .egressRegionUnsupported("HK"))
        #expect(QuotaStatusText.networkPauseLine([kept, hongKong], enabled: [.codex, .claudeCode]) == "已暂停读取 2 个订阅")
    }

    /// The line follows the app state: shown while a read is paused, gone
    /// once it resumes. The skin's data never carries the region.
    @Test func thePauseLineFollowsTheStateAndOnlyItNamesTheRegion() throws {
        let fixture = SkinFixture()
        defer { fixture.clean() }
        let state = fixture.makeState(providers: [.codex])
        #expect(state.quotaCardProviders == [.codex])
        let line = { QuotaStatusText.networkPauseLine(state.rateLimits, enabled: state.quotaCardProviders) }
        state.rateLimits = [ProviderRateLimit(provider: .codex, status: .ok, liveFailure: .egressRegionUnsupported("CN"))]
        #expect(line() == "网络出口在中国大陆，已暂停读取")
        let json = try SkinInterface.current.json(state.skinData(appearance: .dark, updateVersion: nil))
        let text = String(decoding: json, as: UTF8.self)
        #expect(!text.contains("CN") && !text.contains("中国大陆"))
        state.rateLimits = [ProviderRateLimit(provider: .codex, status: .ok)]
        #expect(line() == nil)
    }
}
