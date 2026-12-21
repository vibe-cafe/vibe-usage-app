import Foundation

/// Typed boundary for the CLI's versioned, local-only usage-source discovery
/// protocol (`vibe-usage source discover --json`, schemaVersion 1).
enum UsageSourceCLIBridge {
    static let schemaVersion = 1

    private struct Version: Decodable {
        let schemaVersion: Int
    }

    struct Envelope: Decodable, Equatable, Sendable {
        var schemaVersion: Int
        var sources: [Source]
    }

    struct Source: Decodable, Equatable, Identifiable, Sendable {
        var id: String
        var name: String
        var detected: Bool
        var mergedInto: [String]?
    }

    enum LoadFailure: Equatable, Error, Sendable {
        case runtimeMissing
        case cliOutdated
        case unsupportedSchema(Int)
        case timedOut
        case unrecognizedOutput
        case cliFailed

        var isWarning: Bool {
            switch self {
            case .cliOutdated, .unsupportedSchema: true
            case .runtimeMissing, .timedOut, .unrecognizedOutput, .cliFailed: false
            }
        }

        var displayText: String {
            switch self {
            case .runtimeMissing:
                return RuntimeDetector.unavailableMessage
            case .cliOutdated:
                return "CLI 版本较旧，联网后点重新检测更新"
            case .unsupportedSchema(let received):
                return "本地来源协议版本不兼容（收到 \(received)，需要 \(schemaVersion)）"
            case .timedOut:
                return "CLI 操作超时"
            case .unrecognizedOutput:
                return "CLI 返回数据无法识别"
            case .cliFailed:
                return "CLI 检测失败"
            }
        }
    }

    static func discover(
        run: @Sendable ([String]) async throws -> String = { try await CLIBridge.runCLI(args: $0) }
    ) async -> Result<[Source], LoadFailure> {
        do {
            let output = try await run(["source", "discover", "--json"])
            return .success(try decode(output))
        } catch let failure as LoadFailure {
            return .failure(failure)
        } catch {
            return .failure(classify(error))
        }
    }

    static func decode(_ output: String) throws(LoadFailure) -> [Source] {
        let data = Data(output.utf8)
        let decoder = JSONDecoder()
        guard let version = try? decoder.decode(Version.self, from: data) else {
            throw .unrecognizedOutput
        }
        guard version.schemaVersion == schemaVersion else {
            throw .unsupportedSchema(version.schemaVersion)
        }
        guard let envelope = try? decoder.decode(Envelope.self, from: data) else {
            throw .unrecognizedOutput
        }
        return envelope.sources
    }

    /// Fixed failure reason for process errors. Raw CLI output is inspected
    /// only for the fixed unknown-command prefix and never shown verbatim,
    /// because process stderr may carry local paths.
    static func classify(_ error: Error) -> LoadFailure {
        if let failure = error as? LoadFailure { return failure }
        switch error {
        case CLIBridge.CLIError.noRuntime:
            return .runtimeMissing
        case CLIBridge.CLIError.timeout:
            return .timedOut
        case CLIBridge.CLIError.processFailure(let message):
            if message.contains("Unknown command: source") {
                return .cliOutdated
            }
            return .cliFailed
        case is DecodingError:
            return .unrecognizedOutput
        default:
            return .cliFailed
        }
    }
}
