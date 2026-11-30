import Sparkle
import Testing
@testable import VibeUsage

@MainActor
struct UpdateChannelTests {
    private let domain = TestPreferences.makeDomain("UpdateChannel")

    private func model(enabled: Bool = true) -> UpdaterViewModel {
        UpdaterViewModel(defaults: UserDefaults(suiteName: domain)!, updatesEnabled: enabled, startingUpdater: false)
    }

    @Test func selectionSurvivesRelaunchAndConfiguresSparkle() {
        defer { TestPreferences.remove(domain) }
        let defaults = UserDefaults(suiteName: domain)!
        defaults.set(false, forKey: "SUEnableAutomaticChecks")
        let updater = model()
        let driver = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil).updater
        #expect(updater.updateChannel == .stable)
        #expect(updater.channelCaption == nil)
        #expect(updater.feedURLString(for: driver) == nil)
        #expect(updater.allowedChannels(for: driver).isEmpty)

        updater.selectUpdateChannel(.preview)
        let next = model()
        let delegate: any SPUUpdaterDelegate = next
        #expect(next.updateChannel == .preview)
        #expect(next.channelCaption == "同时接收公测版和正式版。")
        #expect(delegate.feedURLString?(for: driver) == "https://github.com/vibe-cafe/vibe-usage-app/releases/latest/download/preview-appcast.xml")
        #expect(delegate.allowedChannels?(for: driver) == ["preview"])
        next.selectUpdateChannel(.stable)
        #expect(next.channelCaption == "保留当前版本，等更新的正式版。")
        #expect(model().updateChannel == .stable)
        #expect(next.feedURLString(for: driver) == nil)
        #expect(next.allowedChannels(for: driver).isEmpty)
        #expect(defaults.object(forKey: "SUEnableAutomaticChecks") as? Bool == false)
    }

    @Test func switchDuringSessionKeepsItsFeedUntilItEnds() throws {
        defer { TestPreferences.remove(domain) }
        let updater = model()
        let driver = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil).updater
        updater.selectUpdateChannel(.preview)
        updater.sessionDidChange(true)
        let preview = try #require(SUAppcastItem(dictionary: [
            "sparkle:version": "50", "sparkle:channel": "preview",
            "enclosure": ["url": "https://example.invalid/v50.zip"],
        ]))
        updater.updater(driver, didFindValidUpdate: preview)
        updater.selectUpdateChannel(.stable)
        #expect(updater.availableUpdate === preview)
        #expect(model().updateChannel == .stable)
        #expect(updater.allowedChannels(for: driver) == ["preview"])
        #expect(updater.feedURLString(for: driver) != nil)
        updater.sessionDidChange(false)
        #expect(updater.availableUpdate == nil)
        #expect(updater.allowedChannels(for: driver).isEmpty)
        #expect(updater.feedURLString(for: driver) == nil)
        // Sparkle may resume this one deferred download. Fresh checks use stable.
        updater.updater(driver, didFindValidUpdate: preview)
        #expect(updater.availableUpdate === preview)
        updater.selectUpdateChannel(.preview)
        updater.selectUpdateChannel(.stable)
        #expect(updater.availableUpdate == nil)
    }

    @Test func switchingBackKeepsAStableOfferAndDisabledBuildCannotOptIn() {
        defer { TestPreferences.remove(domain) }
        let updater = model()
        updater.selectUpdateChannel(.preview)
        let stable = SUAppcastItem.empty()
        updater.availableUpdate = stable
        updater.selectUpdateChannel(.stable)
        #expect(updater.availableUpdate === stable)
        let external = model(enabled: false)
        #expect(!external.isAvailable)
        external.selectUpdateChannel(.preview)
        #expect(model().updateChannel == .stable)
    }
}
