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
