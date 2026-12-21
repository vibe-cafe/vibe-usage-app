import Foundation
import Testing
@testable import VibeUsage

struct UsageSourceCLIBridgeTests {
    @Test
    func decodesSourcesAndIgnoresUnknownAdditiveFields() throws {
        let json = """
        {
          "schemaVersion": 1,
          "futureEnvelopeField": true,
          "sources": [
            {
              "id": "codex",
              "name": "Codex CLI",
              "detected": true,
              "mergedInto": null,
              "futureSourceField": "ignored"
            },
            {
              "id": "mcode",
              "name": "MiniMax Code",
              "detected": true
            },
            {
              "id": "cindy",
              "name": "Cindy",
              "detected": false,
              "mergedInto": ["codex", "pi-coding-agent"]
            },
            {
              "id": "future-tool-38",
              "name": "Future Tool 38",
              "detected": false,
              "mergedInto": null
            }
          ]
        }
        """
        let sources = try UsageSourceCLIBridge.decode(json)
        #expect(sources == [
            .init(id: "codex", name: "Codex CLI", detected: true, mergedInto: nil),
            .init(id: "mcode", name: "MiniMax Code", detected: true, mergedInto: nil),
            .init(id: "cindy", name: "Cindy", detected: false, mergedInto: ["codex", "pi-coding-agent"]),
            .init(id: "future-tool-38", name: "Future Tool 38", detected: false, mergedInto: nil),
        ])
    }

    @Test
    func rejectsUnsupportedSchemaAndMalformedOutput() {
        #expect(throws: UsageSourceCLIBridge.LoadFailure.unsupportedSchema(2)) {
            try UsageSourceCLIBridge.decode(#"{"schemaVersion":2,"sources":[]}"#)
        }
        #expect(throws: UsageSourceCLIBridge.LoadFailure.unsupportedSchema(2)) {
            try UsageSourceCLIBridge.decode(#"{"schemaVersion":2,"sources":{"codex":true}}"#)
        }
        #expect(throws: UsageSourceCLIBridge.LoadFailure.unrecognizedOutput) {
            try UsageSourceCLIBridge.decode(#"{"schemaVersion":1,"sources":{"codex":true}}"#)
        }
        #expect(throws: UsageSourceCLIBridge.LoadFailure.unrecognizedOutput) {
            try UsageSourceCLIBridge.decode("not json")
        }
    }

    @Test
    func classifiesProcessErrorsWithoutLeakingStderrPaths() async {
        let outdated = await UsageSourceCLIBridge.discover { args in
            #expect(args == ["source", "discover", "--json"])
            throw CLIBridge.CLIError.processFailure("Unknown command: source\nRun `vibe-usage help` to see available commands.")
        }
        #expect(outdated == .failure(.cliOutdated))
        #expect(UsageSourceCLIBridge.LoadFailure.cliOutdated.displayText == "CLI 版本较旧，联网后点重新检测更新")

        let secretFailure = await UsageSourceCLIBridge.discover { _ in
            throw CLIBridge.CLIError.processFailure("Error reading /Users/private-user/.secret-path")
        }
        #expect(secretFailure == .failure(.cliFailed))
        #expect(!UsageSourceCLIBridge.LoadFailure.cliFailed.displayText.contains("private-user"))

        let timeout = await UsageSourceCLIBridge.discover { _ in
            throw CLIBridge.CLIError.timeout
        }
        #expect(timeout == .failure(.timedOut))

        let noRuntime = await UsageSourceCLIBridge.discover { _ in
            throw CLIBridge.CLIError.noRuntime
        }
        #expect(noRuntime == .failure(.runtimeMissing))
    }

    enum DirectoryChange: CaseIterable {
        case save, clear, add, remove
    }

    @MainActor
    private final class Probe {
        var calls = 0
        var hold: AsyncStream<Void>?

        func discover() async -> Result<[UsageSourceCLIBridge.Source], UsageSourceCLIBridge.LoadFailure> {
            calls += 1
            if let hold { for await _ in hold {} }
            return .success([])
        }
    }

    @Test(arguments: DirectoryChange.allCases, [false, true]) @MainActor
    func directorySyncDoesNotWaitForDiscovery(_ change: DirectoryChange, visited: Bool) async throws {
        let suite = TestPreferences.makeDomain("UsageSourceDirectories")
        defer { TestPreferences.remove(suite) }
        let config = VibeUsageConfig(apiKey: "fixture", codexExtraHome: change == .clear ? "/fixture" : nil)
        let state = AppState(
            initialConfig: config, loadConfig: { config },
            quotaDefaults: try #require(UserDefaults(suiteName: suite))
        )
        var syncs = 0
        state.runSync = {
            syncs += 1
            return (.failure(.timeout), nil)
        }
        let probe = Probe()
        let model = SettingsModel(appState: state, configAccess: .init(
            load: { config }, roots: { [:] }, set: { _, _ in }, addRoot: { _, _ in }, removeRoot: { _, _ in }
        )) { await probe.discover() }
        model.load()
        if visited { await model.loadUsageSourcesIfNeeded() }
        let (hold, release) = AsyncStream<Void>.makeStream()
        probe.hold = hold
        defer { release.finish() }
        let task = Task {
            switch change {
            case .save, .clear:
                model.codexExtraHome = change == .save ? "/fixture" : ""
                #expect(model.canSaveCodexHome)
                await model.saveCodexHome()
            case .add: await model.addExtraRoot(source: "codex", path: "/fixture")
            case .remove: await model.removeExtraRoot(source: "codex", path: "/fixture")
            }
        }

        // Neither starting sync nor finishing the edit depends on the held probe.
        try await waitForDashboard {
            syncs == 1 && !model.isSavingCodexHome && !model.editingExtraRoots && (!visited || probe.calls == 2)
        }
        #expect(probe.calls == (visited ? 2 : 0))
        #expect(model.isDiscoveringUsageSources == visited)
        release.finish()
        await task.value
        try await waitForDashboard { !model.isDiscoveringUsageSources }
    }

    @Test(arguments: [false, true]) @MainActor
    func relinkAndResetRefreshOnlyAfterVisitingSources(visited: Bool) async throws {
        let suite = TestPreferences.makeDomain("UsageSourceLink")
        defer { TestPreferences.remove(suite) }
        let folder = URL(fileURLWithPath: suite).deletingLastPathComponent()
        var config = VibeUsageConfig(apiKey: "previous")
        let state = AppState(
            initialConfig: config, loadConfig: { config },
            usageFetcher: { _, _, _ in throw CancellationError() },
            activityFetcher: { _, _, _, _, _ in throw CancellationError() },
            quotaDefaults: try #require(UserDefaults(suiteName: suite)),
            deviceLinkService: DeviceLinkService(
                requestCode: { _, _, _ in DeviceLinkFlowTests.device() },
                poll: { _, _ in DeviceLinkFlowTests.reply(apiKey: "replacement") },
                sleep: { _ in }, now: { Date() }, openURL: { _ in }, hostname: { nil }
            )
        )
        state.saveConfig = { config = $0 }
        state.runSync = { (.failure(.timeout), nil) }
        defer { state.applyConfig(nil) }
        let probe = Probe()
        let model = SettingsModel(appState: state, configAccess: .init(
            load: { config }, roots: { [:] }
        )) { await probe.discover() }
        if visited { await model.loadUsageSourcesIfNeeded() }

        model.startRelink()
        try await waitForDashboard { !model.isRelinking && (!visited || probe.calls == 2) }
        #expect(model.apiKeyDisplay == "replacement")
        #expect(probe.calls == (visited ? 2 : 0))

        model.resetConfig(configPath: folder.appending(path: "config.json"),
                          skinStorage: SkinStorage(root: folder.appending(path: "storage")))
        if visited { try await waitForDashboard { probe.calls == 3 && !model.isDiscoveringUsageSources } }
        #expect(!state.isConfigured)
        #expect(probe.calls == (visited ? 3 : 0))
    }

    @Test @MainActor
    func settingsModelKeepsLoadedListDuringRefreshAndDropsStaleAnswers() async {
        let suite = TestPreferences.makeDomain("UsageSourcesModelTests")
        defer { TestPreferences.remove(suite) }
        let appState = AppState(
            loadConfig: { nil },
            usageFetcher: { _, _, _ in throw CancellationError() },
            quotaDefaults: UserDefaults(suiteName: suite)!
        )

        actor ProbeGate {
            private var callCount = 0
            private var firstContinuation: CheckedContinuation<Void, Never>?

            func next() async -> Result<[UsageSourceCLIBridge.Source], UsageSourceCLIBridge.LoadFailure> {
                callCount += 1
                if callCount == 1 {
                    return .success([.init(id: "kilo", name: "Kilo", detected: true)])
                }
                if callCount == 2 {
                    await withCheckedContinuation { continuation in
                        firstContinuation = continuation
                    }
                    return .failure(.timedOut)
                }
                return .success([
                    .init(id: "kilo", name: "Kilo", detected: true),
                    .init(id: "mcode", name: "MiniMax Code", detected: true),
                ])
            }

            func releaseStaleCall() {
                firstContinuation?.resume()
                firstContinuation = nil
            }
        }

        let gate = ProbeGate()
        let model = SettingsModel(appState: appState) {
            await gate.next()
        }

        await model.rediscoverUsageSources()
        #expect(model.usageSourcesState == .loaded([.init(id: "kilo", name: "Kilo", detected: true)]))
        #expect(!model.isDiscoveringUsageSources)

        let staleTask = Task { await model.rediscoverUsageSources() }
        for _ in 0..<50 where !model.isDiscoveringUsageSources { await Task.yield() }
        // While refreshing, the previously loaded list remains visible.
        #expect(model.usageSourcesState == .loaded([.init(id: "kilo", name: "Kilo", detected: true)]))

        // A newer rediscover wins; the stale one finishing later is ignored.
        await model.rediscoverUsageSources()
        #expect(model.usageSourcesState == .loaded([
            .init(id: "kilo", name: "Kilo", detected: true),
            .init(id: "mcode", name: "MiniMax Code", detected: true),
        ]))
        #expect(!model.isDiscoveringUsageSources)

        await gate.releaseStaleCall()
        await staleTask.value
        #expect(model.usageSourcesState == .loaded([
            .init(id: "kilo", name: "Kilo", detected: true),
            .init(id: "mcode", name: "MiniMax Code", detected: true),
        ]))
    }
}
