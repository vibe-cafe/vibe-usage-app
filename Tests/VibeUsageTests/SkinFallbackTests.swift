import AppKit
import SwiftUI
import Testing
@testable import VibeUsage

/// The ways back from a skin (#195) that need no page: the status item's
/// clicks, the panel's keys, the native pause line.
@MainActor
@Suite struct SkinFallbackTests {
    // MARK: Status item

    /// The menu is always there (maintainer 2026-12-09, with the year-end
    /// review): the right button reaches the action, and a right or
    /// Control click opens only the menu, with or without a skin.
    @Test func aRightOrControlClickAlwaysOpensTheMenu() {
        let base = NSEvent.EventTypeMask.leftMouseUp
        #expect(StatusItemClick.mask(base: base) == [.leftMouseUp, .rightMouseUp])
        #expect(StatusItemClick.action(type: .rightMouseUp, modifiers: []) == .showMenu)
        #expect(StatusItemClick.action(type: .rightMouseUp, modifiers: [.option]) == .showMenu)
        #expect(StatusItemClick.action(type: .leftMouseUp, modifiers: [.control]) == .showMenu)
    }

    /// The left button opens or closes the panel as it always did.
    @Test func aLeftClickStillOpensOrClosesThePanel() {
        for modifiers: NSEvent.ModifierFlags in [[], [.option], [.command], [.shift]] {
            #expect(StatusItemClick.action(type: .leftMouseUp, modifiers: modifiers) == .togglePanel)
        }
        #expect(StatusItemClick.action(type: nil, modifiers: []) == .togglePanel)
    }

    @Test func aRealStatusButtonTakesTheRightButtonOnTopOfItsOwnEvents() {
        _ = NSApplication.shared
        let button = NSStatusBarButton(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
        let base = NSEvent.EventTypeMask(rawValue: UInt64(button.sendAction(on: .leftMouseUp)))
        #expect(base.contains(.leftMouseUp) && !base.contains(.rightMouseUp))
        button.sendAction(on: StatusItemClick.mask(base: base))
        let set = NSEvent.EventTypeMask(rawValue: UInt64(button.sendAction(on: base)))
        #expect(set == base.union(.rightMouseUp))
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

    @Test func thePauseLineCoversOnlyTheNetworkReasons() {
        let enabled: [ProviderRateLimit.Provider] = [.claudeCode, .codex]
        for (failure, text) in [
            (ProviderRateLimit.LiveFailure.egressRegionUnsupported("CN"), "网络出口在中国大陆，已暂停读取"),
            (.egressUnconfirmed, "无法确认网络出口，已暂停读取"),
            (.proxyNotDetected, "未检测到代理，已暂停读取"),
            (.proxyUnsupported, "代理无法照着走，已暂停读取"),
            (.proxyUnresolved, "系统代理没响应，已暂停读取"),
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
