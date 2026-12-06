import AppKit
import Observation
import Testing
@testable import VibeUsage

@MainActor
struct InterfaceStyleTests {
    /// A domain in a temporary folder (`TestPreferences`, issue #126).
    private func withPreferences(_ run: (String, UserDefaults) -> Void) {
        let domain = TestPreferences.makeDomain("InterfaceStyleTests")
        let defaults = UserDefaults(suiteName: domain)!
        defer { TestPreferences.remove(domain) }
        run(domain, defaults)
    }

    @Test func aFreshInstallBeforeTheGateOpensDefaultsToDarkOnUpgrade() {
        withPreferences { domain, defaults in
            let first = InterfaceStylePreference(domain: domain, rollout: .released, appliesAppearancePreference: false)
            #expect(first.appearance.mode == .system)
            #expect(defaults.string(forKey: "interfaceStyle") == "modern")
            #expect(defaults.string(forKey: AppearancePreference.key) == nil)

            let upgrade = InterfaceStylePreference(domain: domain, rollout: .released, appliesAppearancePreference: true)
            #expect(upgrade.appearance.mode == .dark)
            #expect(defaults.string(forKey: AppearancePreference.key) == "dark")
        }
    }

    @Test func freshAppearanceIsChosenBeforeStyleAndOtherStartupWrites() {
        withPreferences { domain, defaults in
            let first = InterfaceStylePreference(domain: domain, rollout: .released, appliesAppearancePreference: true)
            #expect(first.appearance.mode == .system)
            #expect(defaults.string(forKey: "interfaceStyle") == "modern")
            #expect(defaults.string(forKey: AppearancePreference.key) == "system")
            defaults.set(true, forKey: "quotaSelectionInitialized")
            let next = InterfaceStylePreference(domain: domain, rollout: .released, appliesAppearancePreference: true)
            #expect(next.appearance.mode == .system)
        }
    }

    @Test(arguments: AppearanceMode.allCases)
    func anExplicitAppearanceChoiceBeforeTheGateOpensSurvivesUpgrade(choice: AppearanceMode) {
        withPreferences { domain, defaults in
            let first = InterfaceStylePreference(domain: domain, rollout: .released, appliesAppearancePreference: false)
            first.appearance.select(choice)
            #expect(defaults.string(forKey: AppearancePreference.key) == choice.rawValue)

            let upgrade = InterfaceStylePreference(domain: domain, rollout: .released, appliesAppearancePreference: true)
            #expect(upgrade.appearance.mode == choice)
        }
    }

    @Test(arguments: [nil, "classic", "modern"] as [String?])
    func anUnlinkedUpgradeOrSaved09StyleDefaultsToDark(style: String?) {
        withPreferences { domain, defaults in
            if let style {
                defaults.set(style, forKey: "interfaceStyle")
            } else {
                defaults.set([String](), forKey: "selectedQuotaProductIds")
            }
            let first = InterfaceStylePreference(domain: domain, rollout: .released, appliesAppearancePreference: true)
            #expect(first.appearance.mode == .dark)
            #expect(defaults.string(forKey: AppearancePreference.key) == "dark")
            for choice in AppearanceMode.allCases {
                first.appearance.select(choice)
                let next = InterfaceStylePreference(domain: domain, rollout: .released, appliesAppearancePreference: true)
                #expect(next.appearance.mode == choice)
            }
        }
    }

    @Test(arguments: [false, true], AppearanceMode.allCases)
    func windowAppearanceTracksModeAndGate(enabled: Bool, mode: AppearanceMode) throws {
        let preference = AppearancePreference(appliesToWindows: enabled)
        preference.select(mode)
        for system in [ResolvedAppearance.light, .dark] {
            preference.updateSystem(try #require(system.appKit))
            let expected = mode == .system ? system : (mode == .light ? .light : .dark)
            #expect(preference.windowOverride(for: .classicPanel) == (enabled ? expected : nil))
            #expect(preference.windowOverride(for: .modernPanel) == (enabled ? expected : nil))
            #expect(preference.windowOverride(for: .skin) == (enabled ? expected : nil))
            #expect(preference.windowOverride(for: .settings) == (enabled ? expected : .dark))
        }
    }

    @Test func systemAppearanceObservationTracksChangesWhileAFixedChoiceStaysFixed() async throws {
        let window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        let preference = AppearancePreference()
        preference.followSystem(window)
        #expect(preference.resolved == .light)
        window.appearance = NSAppearance(named: .darkAqua)
        try await waitForDashboard { preference.resolved == .dark }
        preference.select(.dark)
        window.appearance = NSAppearance(named: .aqua)
        try await waitForDashboard { preference.system == .light }
        #expect(preference.resolved == .dark)
    }

    @Test
    func firstLaunchKeepsModernAfterStartupWritesOldAppKeys() {
        withPreferences { domain, defaults in
            let first = InterfaceStylePreference(domain: domain, rollout: .released)
            #expect(first.current == .modern)
            #expect(first.canSelect)
            #expect(first.quotaDisplayMode == .used)

            defaults.set(true, forKey: "showCostInMenuBar")
            defaults.set(true, forKey: "quotaSelectionInitialized")
            let next = InterfaceStylePreference(domain: domain, rollout: .released)
            #expect(next.current == .modern)
            #expect(next.quotaDisplayMode == .used)
        }
    }

    @Test
    func unrecognizedQuotaDisplayModeFallsBackToUsed() {
        withPreferences { domain, defaults in
            defaults.set("unknown", forKey: "quotaDisplayMode")
            #expect(InterfaceStylePreference(domain: domain, rollout: .released).quotaDisplayMode == .used)
        }
    }

    @Test(arguments: [nil, "classic", "modern"] as [String?])
    func existingInstallStartsOnUsedAndKeepsTheExplicitQuotaChoice(savedStyle: String?) {
        withPreferences { domain, defaults in
            defaults.set(true, forKey: "quotaSelectionInitialized")
            defaults.set(savedStyle, forKey: "interfaceStyle")
            let first = InterfaceStylePreference(domain: domain, rollout: .released)
            #expect(first.quotaDisplayMode == .used)
            first.select(.modern)
            #expect(first.quotaDisplayMode == .used)
            first.quotaDisplayMode = .remaining
            first.select(.classic)
            let next = InterfaceStylePreference(domain: domain, rollout: .released)
            #expect(next.quotaDisplayMode == .remaining)
        }
    }

    @Test(arguments: ["showTokensInMenuBar", "claudeRateLimitEnabled", "quotaSelectionInitialized", "selectedQuotaProductIds", "settingsLastPage"])
    func existingInstallKeepsClassicEvenIfUnlinkedOrAllQuotasAreOff(key: String) {
        withPreferences { domain, defaults in
            if key == "selectedQuotaProductIds" {
                defaults.set([String](), forKey: key)
            } else if key == "settingsLastPage" {
                defaults.set("directories", forKey: key)
            } else {
                defaults.set(false, forKey: key)
            }
            #expect(InterfaceStylePreference(domain: domain, rollout: .released).current == .classic)
            defaults.removeObject(forKey: key)
            #expect(InterfaceStylePreference(domain: domain, rollout: .released).current == .classic)
        }
    }

    @Test
    func closedRolloutAlwaysUsesClassicAndLeavesPreferencesUntouched() {
        withPreferences { domain, defaults in
            for stored in [nil, "modern"] as [String?] {
                defaults.set(stored, forKey: "interfaceStyle")
                let before = defaults.persistentDomain(forName: domain) as NSDictionary?
                let preference = InterfaceStylePreference(domain: domain, rollout: .unreleased)
                preference.select(.modern)
                #expect(preference.current == .classic)
                #expect(!preference.canSelect)
                #expect(defaults.persistentDomain(forName: domain) as NSDictionary? == before)
            }
        }
    }

    @Test
    func externalTestDefaultsToModernEvenAfterUsingAnOlderTestBuild() {
        withPreferences { domain, defaults in
            defaults.set(true, forKey: "showInDock")
            let preference = InterfaceStylePreference(domain: domain, rollout: .externalTest)
            #expect(preference.appearance.mode == .system)
            preference.appearance.select(.dark)
            #expect(InterfaceStylePreference(domain: domain, rollout: .externalTest).appearance.mode == .dark)
            #expect(preference.current == .modern)
            #expect(preference.canSelect)
            #expect(preference.quotaDisplayMode == .used)
            preference.quotaDisplayMode = .remaining
            preference.select(.classic)
            let next = InterfaceStylePreference(domain: domain, rollout: .externalTest)
            #expect(next.current == .classic)
            #expect(next.quotaDisplayMode == .remaining)
        }
    }

    @Test
    func cliOnlyInstallStartsModernAndObserversSeeManualSelection() async {
        await confirmation { styleChanged in
            withPreferences { domain, defaults in
                defaults.set("en", forKey: "AppleLocale")
                let state = AppState(
                    initialConfig: VibeUsageConfig(apiKey: "fixture-cli-key"),
                    quotaDefaults: defaults,
                    interfaceStyle: InterfaceStylePreference(domain: domain, rollout: .released)
                )
                #expect(state.interfaceStyle.current == .modern)
                #expect(state.appearance.mode == .system)
                withObservationTracking {
                    _ = state.interfaceStyle.current
                } onChange: {
                    styleChanged()
                }
                state.interfaceStyle.select(.classic)
                #expect(state.interfaceStyle.current == .classic)
                #expect(InterfaceStylePreference(domain: domain, rollout: .released).current == .classic)
            }
        }
    }

    @Test
    func upgradeCanSwitchToModernAndRetainsItsClassicCardPreferences() {
        withPreferences { domain, defaults in
            defaults.set(["codex", "cursor"], forKey: "selectedQuotaProductIds")
            defaults.set(["cursor", "codex"], forKey: "quotaProductOrder")
            defaults.set("cursor", forKey: "quotaSelectedTabId")
            let preference = InterfaceStylePreference(domain: domain, rollout: .released)
            #expect(preference.current == .classic)
            preference.select(.modern)
            #expect(InterfaceStylePreference(domain: domain, rollout: .released).current == .modern)
            #expect(defaults.stringArray(forKey: "selectedQuotaProductIds") == ["codex", "cursor"])
            #expect(defaults.stringArray(forKey: "quotaProductOrder") == ["cursor", "codex"])
            #expect(defaults.string(forKey: "quotaSelectedTabId") == "cursor")
        }
    }

    #if DEBUG
    @Test(arguments: ["modern", "classic"])
    func debugOverrideSwitchesInMemoryWithoutReplacingTheSavedChoice(raw: String) throws {
        let opposite: InterfaceStyle = raw == "modern" ? .classic : .modern
        let forced = try #require(InterfaceStylePreference.Rollout.debugOverride(
            environment: ["VIBE_USAGE_FORCE_INTERFACE_STYLE": raw]
        ))
        withPreferences { domain, defaults in
            defaults.set(opposite.rawValue, forKey: "interfaceStyle")
            let preview = InterfaceStylePreference(domain: domain, rollout: forced)
            #expect(preview.current.rawValue == raw)
            #expect(preview.canSelect)
            #expect(preview.quotaDisplayMode == .used)
            preview.select(opposite)
            #expect(preview.current == opposite)
            #expect(InterfaceStylePreference(domain: domain, rollout: .released).current == opposite)
        }
    }

    @Test
    func testsThatNameNoRolloutKeepTheClosedOne() {
        // Most tests build `AppState()` with the shared preference; they must
        // not depend on what earlier runs left in the runner's preferences.
        #expect(InterfaceStylePreference.Rollout.isTestProcess)
        #expect(InterfaceStylePreference.Rollout.current == .unreleased)
        withPreferences { domain, defaults in
            defaults.set("dark", forKey: AppearancePreference.key)
            let test = InterfaceStylePreference(domain: domain)
            #expect(test.appearance.mode == .system)
            test.appearance.select(.light)
            #expect(defaults.string(forKey: AppearancePreference.key) == "dark")
        }
    }
    #else
    @Test
    func distributionBuildUsesItsOwnRollout() {
        // Both distribution builds are open: a fresh domain starts modern.
        withPreferences { domain, _ in
            let preference = InterfaceStylePreference(domain: domain)
            #expect(preference.current == .modern)
            #expect(preference.canSelect)
            #expect(!preference.showsClassicReminder)
        }
    }
    #endif

    // MARK: - The two one-time banners (#113)

    /// An install that used a pre-style version (any of its keys), so the
    /// first judgment keeps it on classic.
    private func upgrade(_ defaults: UserDefaults) {
        defaults.set(true, forKey: "showInDock")
    }

    @Test
    func upgradeShowsTheClassicBannerUntilAnsweredAcrossRelaunches() {
        withPreferences { domain, defaults in
            upgrade(defaults)
            let first = InterfaceStylePreference(domain: domain, rollout: .released)
            #expect(first.current == .classic)
            #expect(first.showsClassicReminder)
            #expect(!first.showsSwitchBackReminder)
            // Closing the panel without an answer changes nothing; the next
            // launch reads the banner back.
            let relaunched = InterfaceStylePreference(domain: domain, rollout: .released)
            #expect(relaunched.current == .classic)
            #expect(relaunched.showsClassicReminder)
        }
    }

    @Test
    func freshInstallAndExternalTestNeverSeeTheClassicBanner() {
        withPreferences { domain, _ in
            let fresh = InterfaceStylePreference(domain: domain, rollout: .released)
            #expect(fresh.current == .modern)
            #expect(!fresh.showsClassicReminder)
            #expect(!fresh.showsSwitchBackReminder)
            fresh.select(.classic)
            #expect(!fresh.showsClassicReminder)
            #expect(!InterfaceStylePreference(domain: domain, rollout: .released).showsClassicReminder)
        }
        withPreferences { domain, defaults in
            upgrade(defaults)
            let external = InterfaceStylePreference(domain: domain, rollout: .externalTest)
            #expect(external.current == .modern)
            external.select(.classic)
            #expect(!external.showsClassicReminder)
            #expect(!external.showsSwitchBackReminder)
        }
    }

    @Test
    func notNowEndsTheClassicBannerForGood() {
        withPreferences { domain, defaults in
            upgrade(defaults)
            let preference = InterfaceStylePreference(domain: domain, rollout: .released)
            preference.dismissClassicReminder()
            #expect(preference.current == .classic)
            #expect(!preference.showsClassicReminder)
            #expect(!preference.showsSwitchBackReminder)
            #expect(defaults.object(forKey: InterfaceStylePreference.classicReminderKey) == nil)

            let relaunched = InterfaceStylePreference(domain: domain, rollout: .released)
            #expect(!relaunched.showsClassicReminder)
            relaunched.select(.modern)
            #expect(!relaunched.showsSwitchBackReminder)
            relaunched.select(.classic)
            #expect(!relaunched.showsClassicReminder)
        }
    }

    @Test
    func switchToModernShowsTheSwitchBackBannerUntilClosed() {
        withPreferences { domain, defaults in
            upgrade(defaults)
            let preference = InterfaceStylePreference(domain: domain, rollout: .released)
            preference.acceptClassicReminder()
            #expect(preference.current == .modern)
            #expect(!preference.showsClassicReminder)
            #expect(preference.showsSwitchBackReminder)

            let relaunched = InterfaceStylePreference(domain: domain, rollout: .released)
            #expect(relaunched.current == .modern)
            #expect(relaunched.showsSwitchBackReminder)
            // × and the path to Settings both end it.
            relaunched.dismissSwitchBackReminder()
            #expect(!relaunched.showsSwitchBackReminder)
            #expect(defaults.object(forKey: InterfaceStylePreference.switchBackReminderKey) == nil)
            #expect(!InterfaceStylePreference(domain: domain, rollout: .released).showsSwitchBackReminder)
        }
    }

    @Test
    func switchingTheStyleInSettingsEndsBothBanners() {
        // Before the classic banner was answered.
        withPreferences { domain, defaults in
            upgrade(defaults)
            let preference = InterfaceStylePreference(domain: domain, rollout: .released)
            preference.select(.modern)
            #expect(!preference.showsSwitchBackReminder)
            preference.select(.classic)
            #expect(!preference.showsClassicReminder)
        }
        // While the switch-back banner shows.
        withPreferences { domain, defaults in
            upgrade(defaults)
            let preference = InterfaceStylePreference(domain: domain, rollout: .released)
            preference.acceptClassicReminder()
            preference.select(.classic)
            #expect(!preference.showsClassicReminder)
            preference.select(.modern)
            #expect(!preference.showsSwitchBackReminder)
            let relaunched = InterfaceStylePreference(domain: domain, rollout: .released)
            #expect(!relaunched.showsClassicReminder)
            #expect(!relaunched.showsSwitchBackReminder)
        }
    }

    @Test
    func choosingTheCurrentStyleAgainKeepsTheBanner() {
        // The segmented control sends its current value again on a click.
        withPreferences { domain, defaults in
            upgrade(defaults)
            let preference = InterfaceStylePreference(domain: domain, rollout: .released)
            preference.select(.classic)
            #expect(preference.showsClassicReminder)
        }
    }

    @Test
    func closedRolloutNeverShowsOrWritesABanner() {
        withPreferences { domain, defaults in
            upgrade(defaults)
            let before = defaults.persistentDomain(forName: domain) as NSDictionary?
            let preference = InterfaceStylePreference(domain: domain, rollout: .unreleased)
            #expect(!preference.showsClassicReminder)
            preference.acceptClassicReminder()
            preference.dismissClassicReminder()
            preference.dismissSwitchBackReminder()
            #expect(preference.current == .classic)
            #expect(!preference.showsSwitchBackReminder)
            #expect(defaults.persistentDomain(forName: domain) as NSDictionary? == before)
        }
    }

    @Test
    func switchToModernFromTheBannerPutsThePeriodOnTheNewPanelsDefault() {
        withPreferences { domain, defaults in
            upgrade(defaults)
            let state = AppState(
                loadConfig: { nil },
                usageFetcher: { _, _, _ in throw URLError(.notConnectedToInternet) },
                activityFetcher: { _, _, _, _, _ in throw URLError(.notConnectedToInternet) },
                quotaDefaults: defaults,
                interfaceStyle: InterfaceStylePreference(domain: domain, rollout: .released)
            )
            state.applyDefaultTimeRange()
            #expect(state.timeRange == .oneDay)
            #expect(state.interfaceStyle.showsClassicReminder)

            state.acceptClassicStyleReminder()
            #expect(state.interfaceStyle.current == .modern)
            #expect(state.timeRange == .oneDay)  // 12-04 起新版也默认 24H
            #expect(state.interfaceStyle.showsSwitchBackReminder)

            state.selectInterfaceStyle(.classic)
            #expect(state.timeRange == .oneDay)
            #expect(!state.interfaceStyle.showsClassicReminder)
            #expect(!state.interfaceStyle.showsSwitchBackReminder)
        }
    }
}
