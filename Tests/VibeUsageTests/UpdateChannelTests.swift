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

    @Test func turningOffAutomaticChecksAfterChangingChannelsRejectsOnlyBackgroundChecks() async throws {
        defer { TestPreferences.remove(domain) }
        let host = try UpdateTestHost(domain: domain)
        let driver = host.makeUpdater()
        let route = UpdateRouteStandIn(ready: true)
        let model = route.model(host: host, updater: driver)

        model.selectUpdateChannel(.preview)
        model.setAutomaticallyChecksForUpdates(false)
        // The route is confirmed for the preview feed now in use.
        await model.refreshRouteVerdict()
        #expect(!allowsUpdateCheck(.updatesInBackground, updater: driver, delegate: model))
        #expect(allowsUpdateCheck(.updates, updater: driver, delegate: model))

        model.setAutomaticallyChecksForUpdates(true)
        #expect(allowsUpdateCheck(.updatesInBackground, updater: driver, delegate: model))
        #expect(allowsUpdateCheck(.updates, updater: driver, delegate: model))
    }

    // MARK: - Route gate (#146)

    /// A background check whose route cannot be confirmed (a PAC that
    /// cannot be read, a proxy that is down) is not made: Sparkle's
    /// permission callback refuses it, the route is checked again with the
    /// usual waits, and once it can be followed one background check runs,
    /// which the callback then lets through.
    @Test func aBackgroundCheckOnAnUnsureRouteIsHeldAndMadeUpOnce() async throws {
        defer { TestPreferences.remove(domain) }
        let host = try UpdateTestHost(domain: domain)
        let driver = host.makeUpdater()
        let route = UpdateRouteStandIn(ready: false)
        let model = route.model(host: host, updater: driver)

        #expect(updateCheckError(.updatesInBackground, updater: driver, delegate: model)?.code == 2)
        #expect(model.owesBackgroundCheck)
        try await waitForDashboard { model.isWaitingForRoute && route.asked.count >= 3 }
        #expect(route.backgroundChecks == 0)
        // A second refusal meanwhile makes no second wait.
        #expect(updateCheckError(.updatesInBackground, updater: driver, delegate: model)?.code == 2)

        route.ready = true
        try await waitForDashboard { route.backgroundChecks == 1 }
        #expect(!model.owesBackgroundCheck && !model.isWaitingForRoute)
        #expect(updateCheckError(.updatesInBackground, updater: driver, delegate: model) == nil)
        try await Task.sleep(for: .milliseconds(30))
        #expect(route.backgroundChecks == 1)

        // The feed and both release file hosts, every time.
        let hosts = route.asked.map { Set($0.compactMap(\.host)) }
        #expect(hosts.allSatisfy { $0 == ["github.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com"] })
        #expect(route.asked.last?.first?.absoluteString == UpdaterViewModel.stableFeedURL)
    }

    /// A route that is fine still answers through the same path: the first
    /// background check is refused while the route is asked, then runs.
    @Test func aBackgroundCheckOnAFollowableRouteRunsAtOnce() async throws {
        defer { TestPreferences.remove(domain) }
        let host = try UpdateTestHost(domain: domain)
        let driver = host.makeUpdater()
        let route = UpdateRouteStandIn(ready: true)
        let model = route.model(host: host, updater: driver)

        #expect(updateCheckError(.updatesInBackground, updater: driver, delegate: model)?.code == 2)
        try await waitForDashboard { route.backgroundChecks == 1 }
        #expect(route.asked.count == 1 && !model.isWaitingForRoute && !model.owesBackgroundCheck)
        #expect(updateCheckError(.updatesInBackground, updater: driver, delegate: model) == nil)
    }

    /// 「检查更新…」 on an unsure route shows our own alert (maintainer
    /// 2026-12-15) and never calls Sparkle, so nothing is sent or owed. On a
    /// followable route Sparkle checks, and its permission callback lets the
    /// check through on the fresh answer. A confirmation lasts only a moment.
    @Test func aManualCheckOnAnUnsureRouteShowsOurAlertAndNotSparkle() async throws {
        defer { TestPreferences.remove(domain) }
        let host = try UpdateTestHost(domain: domain)
        let driver = host.makeUpdater()
        let route = UpdateRouteStandIn(ready: false)
        let model = route.model(host: host, updater: driver)

        await model.startManualCheck(driver)
        #expect(route.alerts == [RouteNotReadyAlert.text()])
        #expect(route.manualChecks == 0)
        #expect(!model.owesBackgroundCheck && !model.isWaitingForRoute)
        // Should Sparkle ever ask on an unsure route, the text is the alert's.
        let refused = updateCheckError(.updates, updater: driver, delegate: model)
        #expect(refused?.code == 2 && refused?.localizedDescription == RouteNotReadyAlert.text().message)

        route.ready = true
        await model.startManualCheck(driver)
        #expect(route.manualChecks == 1 && route.alerts.count == 1)
        #expect(updateCheckError(.updates, updater: driver, delegate: model) == nil)
        route.now += UpdaterViewModel.routeVerdictLifetime
        #expect(updateCheckError(.updates, updater: driver, delegate: model)?.code == 2)
        #expect(!model.owesBackgroundCheck)

        // Direct settings: no route check, straight to Sparkle.
        route.ready = false
        route.directAtOnce = true
        let asked = route.asked.count
        await model.startManualCheck(driver)
        #expect(route.manualChecks == 2 && route.alerts.count == 1 && route.asked.count == asked)
    }

    /// A manual check while a background check reads the feed: Sparkle turns
    /// it away and, when that check finds nothing, ends its session without
    /// calling the user driver. The popup's level comes back with the end of
    /// the session (#227).
    @Test func aManualCheckTurnedAwayByABackgroundCheckGivesThePopupBack() async throws {
        defer { TestPreferences.remove(domain) }
        let host = try UpdateTestHost(domain: domain)
        let driver = host.makeUpdater()
        let route = UpdateRouteStandIn(ready: true)
        let model = route.model(host: host, updater: driver)

        model.sessionDidChange(true)
        await model.startManualCheck(driver)
        #expect(route.manualChecks == 1 && route.updateWindowVisible)
        model.sessionDidChange(false)
        #expect(!route.updateWindowVisible)

        // The background check ends while the route is asked: Sparkle takes
        // this one, and its windows still open above the popup.
        model.sessionDidChange(true)
        route.onAsk = { model.sessionDidChange(false) }
        await model.startManualCheck(driver)
        #expect(route.manualChecks == 2 && route.updateWindowVisible)
    }

    /// The alert's words, in the app's language like the main menu.
    @Test func theRouteAlertReadsInTheAppsLanguage() {
        #expect(RouteNotReadyAlert.text(language: "zh-Hans")
            == RouteNotReadyAlert(title: "暂时无法检查更新", message: "代理还没准备好，请稍后再试。", button: "好"))
        let english = RouteNotReadyAlert(title: "Can't Check for Updates Right Now",
                                         message: "Your proxy isn't ready yet. Please try again later.", button: "OK")
        #expect(RouteNotReadyAlert.text(language: "en") == english)
        #expect(RouteNotReadyAlert.text(language: nil) == english)
    }

    /// With 「自动检查更新」 off a held background check is not made up, and a
    /// new one is refused before the route is asked (the existing rule).
    @Test func turningAutomaticChecksOffDropsAHeldBackgroundCheck() async throws {
        defer { TestPreferences.remove(domain) }
        let host = try UpdateTestHost(domain: domain)
        let driver = host.makeUpdater()
        let route = UpdateRouteStandIn(ready: false)
        let model = route.model(host: host, updater: driver)

        _ = updateCheckError(.updatesInBackground, updater: driver, delegate: model)
        try await waitForDashboard { model.isWaitingForRoute }
        model.setAutomaticallyChecksForUpdates(false)
        #expect(!model.owesBackgroundCheck && !model.isWaitingForRoute)

        route.ready = true
        let asked = route.asked.count
        try await Task.sleep(for: .milliseconds(30))
        #expect(route.backgroundChecks == 0)
        #expect(updateCheckError(.updatesInBackground, updater: driver, delegate: model)?.code == 1)
        #expect(route.asked.count == asked)
    }

    /// A confirmation is for the feed it was asked for: switching channels
    /// voids it, and an answer that comes back after a switch counts as
    /// unsure, so the other feed is never let through on it.
    @Test func aConfirmedRouteIsForItsChannelOnly() async throws {
        defer { TestPreferences.remove(domain) }
        let host = try UpdateTestHost(domain: domain)
        let driver = host.makeUpdater()
        let route = UpdateRouteStandIn(ready: true)
        let model = route.model(host: host, updater: driver)

        #expect(await model.refreshRouteVerdict())
        #expect(updateCheckError(.updates, updater: driver, delegate: model) == nil)
        model.selectUpdateChannel(.preview)
        #expect(updateCheckError(.updates, updater: driver, delegate: model)?.code == 2)
        #expect(await model.refreshRouteVerdict())
        #expect(updateCheckError(.updates, updater: driver, delegate: model) == nil)
        #expect(route.asked.last?.first?.absoluteString == UpdaterViewModel.previewFeedURL)

        // The channel changes while the routes are asked.
        route.onAsk = { model.selectUpdateChannel(.stable) }
        #expect(await model.refreshRouteVerdict() == false)
        route.onAsk = nil
        #expect(updateCheckError(.updates, updater: driver, delegate: model)?.code == 2)
    }

    /// With no PAC and fixed settings that send all three URLs direct (most
    /// users), a background check goes ahead at once: no refusal, no route
    /// check, nothing owed. A proxy in the settings goes the usual way.
    @Test func directSettingsLetABackgroundCheckThroughAtOnce() async throws {
        defer { TestPreferences.remove(domain) }
        let host = try UpdateTestHost(domain: domain)
        let driver = host.makeUpdater()
        let route = UpdateRouteStandIn(ready: true)
        route.directAtOnce = true
        let model = route.model(host: host, updater: driver)

        #expect(updateCheckError(.updatesInBackground, updater: driver, delegate: model) == nil)
        #expect(updateCheckError(.updates, updater: driver, delegate: model) == nil)
        try await Task.sleep(for: .milliseconds(20))
        #expect(route.asked.isEmpty && route.backgroundChecks == 0 && !model.owesBackgroundCheck)

        route.directAtOnce = false
        #expect(updateCheckError(.updatesInBackground, updater: driver, delegate: model)?.code == 2)
        try await waitForDashboard { route.backgroundChecks == 1 }
    }

    /// The routes asked follow the channel in use.
    @Test func theRouteAskedFollowsTheChannel() throws {
        defer { TestPreferences.remove(domain) }
        let host = try UpdateTestHost(domain: domain)
        let model = UpdateRouteStandIn(ready: true).model(host: host, updater: host.makeUpdater())
        #expect(model.updateRouteURLs.first?.absoluteString == UpdaterViewModel.stableFeedURL)
        model.selectUpdateChannel(.preview)
        #expect(model.updateRouteURLs.first?.absoluteString == UpdaterViewModel.previewFeedURL)
    }

    private func allowsUpdateCheck(
        _ check: SPUUpdateCheck, updater: SPUUpdater, delegate: UpdaterViewModel
    ) -> Bool {
        updateCheckError(check, updater: updater, delegate: delegate) == nil
    }

    /// Nil when the check may go ahead.
    private func updateCheckError(
        _ check: SPUUpdateCheck, updater: SPUUpdater, delegate: UpdaterViewModel
    ) -> NSError? {
        // Xcode 27.2 crashes compiling a Swift call to this optional throwing method.
        // Use the Objective-C selector as Sparkle does, including permission when absent.
        let selector = #selector(SPUUpdaterDelegate.updater(_:mayPerform:))
        guard delegate.responds(to: selector) else { return nil }

        typealias Callback = @convention(c) (
            AnyObject, Selector, SPUUpdater, Int, AutoreleasingUnsafeMutablePointer<NSError?>
        ) -> ObjCBool
        let callback = unsafeBitCast(delegate.method(for: selector), to: Callback.self)
        var error: NSError?
        let allowed = callback(delegate, selector, updater, check.rawValue, &error).boolValue
        return allowed ? nil : (error ?? NSError(domain: "UpdateChannelTests", code: -1))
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

/// Stands in for the routes an update check reaches, a clock, and Sparkle's
/// background check. Route checks wait a millisecond instead of seconds.
@MainActor
final class UpdateRouteStandIn {
    var ready: Bool
    /// The fixed settings send everything direct (no PAC): no route check.
    var directAtOnce = false
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    /// Runs while the routes are asked (a channel switch in the meantime).
    var onAsk: (@MainActor () -> Void)?
    private(set) var asked: [[URL]] = []
    private(set) var backgroundChecks = 0
    private(set) var manualChecks = 0
    private(set) var alerts: [RouteNotReadyAlert] = []
    /// The popup is lowered for Sparkle's windows.
    private(set) var updateWindowVisible = false

    init(ready: Bool) { self.ready = ready }

    func model(host: UpdateTestHost, updater: SPUUpdater) -> UpdaterViewModel {
        UpdaterViewModel(
            defaults: host.defaults, updater: updater,
            routeIsReady: { [unowned self] urls in
                self.asked.append(urls)
                self.onAsk?()
                return self.ready
            },
            routesAreDirectAtOnce: { [unowned self] _ in self.directAtOnce },
            recoveryTiming: RouteRecovery.Timing(
                sleep: { _ in try? await Task.sleep(for: .milliseconds(1)) },
                watchProxy: { _ in {} }
            ),
            now: { [unowned self] in self.now },
            runBackgroundCheck: { [unowned self] _ in self.backgroundChecks += 1 },
            runManualCheck: { [unowned self] _ in self.manualChecks += 1 },
            showRouteNotReady: { [unowned self] in self.alerts.append($0) },
            setUpdateWindowVisible: { [unowned self] in self.updateWindowVisible = $0 }
        )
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
