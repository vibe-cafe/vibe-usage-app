import Sparkle
import Testing
@testable import VibeUsage

@MainActor
struct UpdateChannelTests {
    private let domain = TestPreferences.makeDomain("UpdateChannel")

    @Test func automaticChecksDefaultOnAndHonorTheSavedChoice() throws {
        defer { TestPreferences.remove(domain) }
        let host = try UpdateTestHost(domain: domain)
        let driver = host.makeUpdater()
        let model = UpdaterViewModel(defaults: host.defaults, updater: driver)

        #expect(model.automaticallyChecksForUpdates)
        #expect(host.defaults.object(forKey: "SUEnableAutomaticChecks") == nil)
        model.setAutomaticallyChecksForUpdates(false)
        #expect(!model.automaticallyChecksForUpdates)
        #expect(!driver.automaticallyChecksForUpdates)
        #expect(host.defaults.object(forKey: "SUEnableAutomaticChecks") as? Bool == false)

        let relaunched = UpdaterViewModel(defaults: host.defaults, updater: host.makeUpdater())
        #expect(!relaunched.automaticallyChecksForUpdates)
        relaunched.setAutomaticallyChecksForUpdates(true)
        #expect(host.makeUpdater().automaticallyChecksForUpdates)
    }

    @Test func changingChannelsKeepsAutomaticChecksOff() throws {
        defer { TestPreferences.remove(domain) }
        let host = try UpdateTestHost(domain: domain)
        let driver = host.makeUpdater()
        let model = UpdaterViewModel(defaults: host.defaults, updater: driver)
        model.setAutomaticallyChecksForUpdates(false)

        model.selectUpdateChannel(.preview)
        #expect(model.updateChannel == .preview)
        #expect(!driver.automaticallyChecksForUpdates)
        model.selectUpdateChannel(.stable)
        #expect(model.updateChannel == .stable)
        #expect(!model.automaticallyChecksForUpdates)
        #expect(!host.makeUpdater().automaticallyChecksForUpdates)
    }

    @Test func turningOffAutomaticChecksAfterChangingChannelsRejectsOnlyBackgroundChecks() throws {
        defer { TestPreferences.remove(domain) }
        let host = try UpdateTestHost(domain: domain)
        let driver = host.makeUpdater()
        let model = UpdaterViewModel(defaults: host.defaults, updater: driver)

        model.selectUpdateChannel(.preview)
        model.setAutomaticallyChecksForUpdates(false)
        #expect(!allowsUpdateCheck(.updatesInBackground, updater: driver, delegate: model))
        #expect(allowsUpdateCheck(.updates, updater: driver, delegate: model))

        model.setAutomaticallyChecksForUpdates(true)
        #expect(allowsUpdateCheck(.updatesInBackground, updater: driver, delegate: model))
        #expect(allowsUpdateCheck(.updates, updater: driver, delegate: model))
    }

    private func allowsUpdateCheck(
        _ check: SPUUpdateCheck, updater: SPUUpdater, delegate: UpdaterViewModel
    ) -> Bool {
        // Xcode 27.2 crashes compiling a Swift call to this optional throwing method.
        // Use the Objective-C selector as Sparkle does, including permission when absent.
        let selector = #selector(SPUUpdaterDelegate.updater(_:mayPerform:))
        guard delegate.responds(to: selector) else { return true }

        typealias Callback = @convention(c) (
            AnyObject, Selector, SPUUpdater, Int, AutoreleasingUnsafeMutablePointer<NSError?>
        ) -> ObjCBool
        let callback = unsafeBitCast(delegate.method(for: selector), to: Callback.self)
        var error: NSError?
        return callback(delegate, selector, updater, check.rawValue, &error).boolValue
    }

    @Test func selectionSurvivesRelaunchAndConfiguresSparkle() throws {
        defer { TestPreferences.remove(domain) }
        let host = try UpdateTestHost(domain: domain)
        let defaults = host.defaults
        defaults.set(false, forKey: "SUEnableAutomaticChecks")
        let driver = host.makeUpdater()
        let updater = UpdaterViewModel(defaults: defaults, updater: driver)
        #expect(updater.updateChannel == .stable)
        #expect(updater.channelCaption == nil)
        #expect(!updater.automaticallyChecksForUpdates)
        #expect(updater.feedURLString(for: driver) == nil)
        #expect(updater.allowedChannels(for: driver).isEmpty)

        updater.selectUpdateChannel(.preview)
        let next = UpdaterViewModel(defaults: defaults, updater: host.makeUpdater())
        let delegate: any SPUUpdaterDelegate = next
        #expect(next.updateChannel == .preview)
        #expect(next.channelCaption == "同时接收公测版和正式版。")
        #expect(delegate.feedURLString?(for: driver) == "https://github.com/vibe-cafe/vibe-usage-app/releases/latest/download/preview-appcast.xml")
        #expect(delegate.allowedChannels?(for: driver) == ["preview"])
        next.selectUpdateChannel(.stable)
        #expect(next.channelCaption == "保留当前版本，等更新的正式版。")
        #expect(UpdaterViewModel(defaults: defaults).updateChannel == .stable)
        #expect(next.feedURLString(for: driver) == nil)
        #expect(next.allowedChannels(for: driver).isEmpty)
        #expect(defaults.object(forKey: "SUEnableAutomaticChecks") as? Bool == false)
    }

    @Test func switchDuringSessionKeepsItsFeedUntilItEnds() throws {
        defer { TestPreferences.remove(domain) }
        let host = try UpdateTestHost(domain: domain)
        let driver = host.makeUpdater()
        let updater = UpdaterViewModel(defaults: host.defaults, updater: driver)
        updater.selectUpdateChannel(.preview)
        updater.sessionDidChange(true)
        let preview = try #require(SUAppcastItem(dictionary: [
            "sparkle:version": "50", "sparkle:channel": "preview",
            "enclosure": ["url": "https://example.invalid/v50.zip"],
        ]))
        updater.updater(driver, didFindValidUpdate: preview)
        updater.selectUpdateChannel(.stable)
        #expect(updater.availableUpdate === preview)
        #expect(UpdaterViewModel(defaults: host.defaults).updateChannel == .stable)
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

    @Test func switchingBackKeepsAStableOfferAndDisabledBuildCannotOptIn() throws {
        defer { TestPreferences.remove(domain) }
        let host = try UpdateTestHost(domain: domain)
        let updater = UpdaterViewModel(defaults: host.defaults, updater: host.makeUpdater())
        updater.selectUpdateChannel(.preview)
        let stable = SUAppcastItem.empty()
        updater.availableUpdate = stable
        updater.selectUpdateChannel(.stable)
        #expect(updater.availableUpdate === stable)
        let external = UpdaterViewModel(defaults: host.defaults)
        #expect(!external.isAvailable)
        external.selectUpdateChannel(.preview)
        external.setAutomaticallyChecksForUpdates(false)
        #expect(UpdaterViewModel(defaults: host.defaults).updateChannel == .stable)
        #expect(host.defaults.object(forKey: "SUEnableAutomaticChecks") == nil)
    }
}

/// An unstarted Sparkle updater with a synthetic bundle and temporary preferences.
@MainActor
struct UpdateTestHost {
    let defaults: UserDefaults
    private let bundle: Bundle

    init(domain: String) throws {
        defaults = try #require(UserDefaults(suiteName: domain))
        let sourcePlist = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("VibeUsage/Info.plist")
        let source = try PropertyListSerialization.propertyList(from: Data(contentsOf: sourcePlist), format: nil)
        let sourceInfo = try #require(source as? [String: Any])
        let automaticChecks = try #require(sourceInfo["SUEnableAutomaticChecks"] as? Bool)

        let url = URL(fileURLWithPath: domain).deletingLastPathComponent()
            .appendingPathComponent("UpdateFixture.app", isDirectory: true)
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleIdentifier": "ai.vibecafe.update-fixture",
            "CFBundlePackageType": "APPL",
            "CFBundleVersion": "1",
            "SUDefaultsDomain": domain,
            "SUEnableAutomaticChecks": automaticChecks,
        ]
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plist.write(to: contents.appendingPathComponent("Info.plist"))
        bundle = try #require(Bundle(url: url))
    }

    func makeUpdater() -> SPUUpdater {
        SPUUpdater(hostBundle: bundle, applicationBundle: bundle,
                   userDriver: SPUStandardUserDriver(hostBundle: bundle, delegate: nil), delegate: nil)
    }
}
