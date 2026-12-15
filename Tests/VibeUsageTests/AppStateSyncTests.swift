import Foundation
import Testing
@testable import VibeUsage

@MainActor
struct AppStateSyncTests {
    private let server = UsageServer("https://example.test")

    @Test
    func resetStopsScheduledSyncAndLinkingAgainRestartsIt() async throws {
        let domain = TestPreferences.makeDomain("AppStateSyncTests")
        defer { TestPreferences.remove(domain) }
        let folder = URL(fileURLWithPath: domain).deletingLastPathComponent()
        let configFile = folder.appendingPathComponent(AppConfig.configFileName)
        let launches = folder.appendingPathComponent("launches")
        let state = AppState(
            loadConfig: { ConfigManager.load(from: configFile) },
            usageFetcher: { _, _, _ in UsageResponse(buckets: [], hasAnyData: false, names: nil) },
            activityFetcher: { _, _, _, _, _ in throw URLError(.notConnectedToInternet) },
            quotaDefaults: try #require(UserDefaults(suiteName: domain)),
            syncInterval: 0.25
        )
        state.saveConfig = { config in
            do {
                try JSONEncoder().encode(config).write(to: configFile)
            } catch {
                Issue.record("Could not write fixture config: \(error)")
            }
        }
        let engine = SyncEngine()
        state.runSync = {
            do {
                // Generous: on a loaded CI runner this one-line shell has taken
                // 1.8 s, and a timed-out run would cost the test another tick.
                let output = try await CLIProcessRunner.run(
                    executable: "/bin/sh",
                    arguments: ["-c", "printf 'sync\\n' >> \"$1\"", "fixture-cli", launches.path],
                    environment: [:], timeout: 30
                )
                return (await engine.interpret(output), SyncEngine.outcome(for: output))
            } catch {
                Issue.record("Could not run fixture CLI: \(error)")
                return (.failure(.processFailure(error.localizedDescription)), nil)
            }
        }
        let settings = SettingsModel(appState: state)
        let storage = SkinStorage(root: folder.appending(path: "Skin Storage"))
        defer { settings.resetConfig(configPath: configFile, skinStorage: storage) }

        state.configure(apiKey: "fixture", server: server)
        try await requireScheduledSuccess(state)

        settings.resetConfig(configPath: configFile, skinStorage: storage)
        // A tick that was already running the CLI when reset landed still
        // finishes that one run (its result is dropped); count after it.
        try await requireIdle(state)
        let launchesAtReset = try Data(contentsOf: launches)
        #expect(!state.isConfigured)
        #expect(!state.isSyncSchedulerRunning)
        #expect(!FileManager.default.fileExists(atPath: configFile.path))

        // Wait through three periods of the real scheduler with a shorter interval.
        try await Task.sleep(for: .milliseconds(750))
        #expect(try Data(contentsOf: launches) == launchesAtReset)
        #expect(state.syncHistory.records().isEmpty)

        state.configure(apiKey: "fixture", server: server)
        try await requireScheduledSuccess(state)
        #expect(try Data(contentsOf: launches).count > launchesAtReset.count)
    }

    @Test
    func anUnconfiguredSyncDoesNotLaunchOrRecordAnything() async throws {
        let domain = TestPreferences.makeDomain("AppStateSyncTests")
        defer { TestPreferences.remove(domain) }
        let state = AppState(loadConfig: { nil }, quotaDefaults: try #require(UserDefaults(suiteName: domain)))
        state.runSync = {
            Issue.record("Unconfigured sync reached the CLI")
            return (.failure(.timeout), SyncEngine.Outcome(result: .timedOut))
        }

        await state.triggerSync(.launch)
        await state.triggerSync(.scheduled)
        await state.triggerSync()

        #expect(state.syncStatus == .idle)
        #expect(state.syncHistory.records().isEmpty)
    }

    @Test
    func reloadingAConfigWithoutAKeyStopsScheduledSync() throws {
        let domain = TestPreferences.makeDomain("AppStateSyncTests")
        defer { TestPreferences.remove(domain) }
        var config = VibeUsageConfig()
        let state = AppState(loadConfig: { config }, quotaDefaults: try #require(UserDefaults(suiteName: domain)))
        state.saveConfig = { config = $0 }
        state.runSync = {
            Issue.record("Unconfigured sync reached the CLI")
            return (.failure(.timeout), nil)
        }

        state.configure(apiKey: "fixture", server: server)
        #expect(state.isSyncSchedulerRunning)
        config.apiKey = nil
        state.reloadConfig()

        #expect(!state.isConfigured)
        #expect(!state.isSyncSchedulerRunning)
    }

    private func requireIdle(_ state: AppState) async throws {
        try await waitUntil("The sync running at reset did not finish before the deadline") {
            state.syncStatus != .syncing
        }
    }

    private func requireScheduledSuccess(_ state: AppState) async throws {
        try await waitUntil("No scheduled sync completed before the deadline") {
            state.syncHistory.records().contains { $0.trigger == .scheduled && $0.result == .success }
        }
    }

    // vibe-cafe/vibe-usage#163: 「重置配置」 through Settings keeps this Mac's
    // upload hostname and the Magpie / Kiki cuts and removes the key. Deleting
    // the whole file again (the call before #163) fails this test.
    @Test
    func resetKeepsTheUploadHostnameAndCutsButNotTheKey() throws {
        let domain = TestPreferences.makeDomain("AppStateResetIdentity")
        defer { TestPreferences.remove(domain) }
        let folder = URL(fileURLWithPath: domain).deletingLastPathComponent()
        let configFile = folder.appendingPathComponent(AppConfig.configFileName)
        try JSONSerialization.data(withJSONObject: [
            "apiKey": "vbu_fixture",
            "apiUrl": "https://example.test",
            "hostname": "kept-host",
            "magpieStartAt": "none",
            "kikiStartAt": "2026-11-20T08:30:00.000Z",
        ]).write(to: configFile)
        let state = AppState(
            initialConfig: ConfigManager.load(from: configFile),
            loadConfig: { ConfigManager.load(from: configFile) },
            quotaDefaults: try #require(UserDefaults(suiteName: domain))
        )
        #expect(state.isConfigured)
        let storage = SkinStorage(root: folder.appending(path: "Skin Storage"))

        SettingsModel(appState: state).resetConfig(configPath: configFile, skinStorage: storage)

        let data = try Data(contentsOf: configFile)
        let object = try JSONSerialization.jsonObject(with: data)
        let kept = try #require(object as? [String: Any])
        #expect(Set(kept.keys) == ["hostname", "magpieStartAt", "kikiStartAt"])
        #expect(kept["hostname"] as? String == "kept-host")
        #expect(kept["apiKey"] == nil)
        #expect(!state.isConfigured)
    }

    /// Polls until `condition` holds. The deadline is an upper bound only: the
    /// loop returns as soon as the condition holds. It is wide because this
    /// test shares the runner with the whole parallel suite: on CI the first
    /// linked phase (a launch sync, then a scheduled one, each a subprocess
    /// and several main-actor hops) has taken 9.4 s, its first run starting
    /// 3.5 s after linking. The last check runs after the deadline too, so a
    /// sync that lands while the main actor is busy past it still counts.
    private func waitUntil(_ failure: Comment, condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(60)
        while !condition() {
            guard clock.now < deadline else {
                Issue.record(failure)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
