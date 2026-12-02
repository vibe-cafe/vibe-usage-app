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
                let output = try await CLIProcessRunner.run(
                    executable: "/bin/sh",
                    arguments: ["-c", "printf 'sync\\n' >> \"$1\"", "fixture-cli", launches.path],
                    environment: [:], timeout: 2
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
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(15)
        while clock.now < deadline {
            if state.syncStatus != .syncing { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("The sync running at reset did not finish before the deadline")
        throw CancellationError()
    }

    private func requireScheduledSuccess(_ state: AppState) async throws {
        let clock = ContinuousClock()
        // An upper bound only: the loop returns as soon as the sync lands.
        let deadline = clock.now + .seconds(15)
        while clock.now < deadline {
            if state.syncHistory.records().contains(where: { $0.trigger == .scheduled && $0.result == .success }) {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("No scheduled sync completed before the deadline")
        throw CancellationError()
    }
}
