import Foundation

/// Mirrors ~/.vibe-usage/config.json structure
struct VibeUsageConfig: Codable {
    var apiKey: String?
    var apiUrl: String?
    var lastSync: String?
    var codexExtraHome: String?
}

enum ConfigManager {
    private static let configDir = ProcessInfo.processInfo.environment["VIBE_USAGE_CONFIG_DIR"]
        .map { URL(fileURLWithPath: $0, isDirectory: true) }
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".vibe-usage")
    static let configFile = configDir.appendingPathComponent(AppConfig.configFileName)

    static func load() -> VibeUsageConfig? {
        load(from: configFile)
    }

    static func load(from configFile: URL) -> VibeUsageConfig? {
        guard FileManager.default.fileExists(atPath: configFile.path) else {
            return nil
        }
        do {
            let data = try Data(contentsOf: configFile)
            return try JSONDecoder().decode(VibeUsageConfig.self, from: data)
        } catch {
            print("Failed to load config: \(error)")
            return nil
        }
    }

    /// Merge app-owned values into the shared CLI config without dropping
    /// fields introduced by newer CLI versions (privacy controls, device id,
    /// cached server settings, and future additions).
    static func save(_ config: VibeUsageConfig) {
        do {
            try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
            let existingData = try? Data(contentsOf: configFile)
            let data = try mergedConfigData(config, existingData: existingData)
            try data.write(to: configFile, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: configFile.path
            )
        } catch {
            print("Failed to save config: \(error)")
        }
    }

    static func mergedConfigData(
        _ config: VibeUsageConfig,
        existingData: Data?
    ) throws -> Data {
        var merged: [String: Any] = [:]
        if let existingData,
           let object = try? JSONSerialization.jsonObject(with: existingData),
           let existing = object as? [String: Any] {
            merged = existing
        }

        let encoded = try JSONEncoder().encode(config)
        let appValues = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] ?? [:]
        for (key, value) in appValues {
            merged[key] = value
        }

        return try JSONSerialization.data(
            withJSONObject: merged,
            options: [.prettyPrinted, .sortedKeys]
        )
    }

    /// What 「重置配置」 keeps in the shared config: this Mac's upload hostname
    /// and the two cuts that decide under which model name its history was
    /// uploaded. The CLI's `init` keeps these three too (and `codexExtraHome`
    /// and `extraRoots`, which a reset removes); without them the next link
    /// picks a new hostname or cut and uploads part of the history a second
    /// time under other names (vibe-cafe/vibe-usage#163).
    static let keysKeptOnReset = ["hostname", "kikiStartAt", "magpieStartAt"]

    /// 「重置配置」: remove the key and everything else, keeping only
    /// `keysKeptOnReset`. The file is deleted when none of them is there, when
    /// it cannot be read, or when the smaller file cannot be written; only if
    /// that delete fails too can the old file, key included, remain.
    static func reset(at configFile: URL) {
        let existing = try? Data(contentsOf: configFile)
        guard let kept = existing.flatMap(keptOnReset) else {
            try? FileManager.default.removeItem(at: configFile)
            return
        }
        do {
            try kept.write(to: configFile, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: configFile.path
            )
        } catch {
            try? FileManager.default.removeItem(at: configFile)
        }
    }

    /// The config a reset leaves, or nil when nothing is to be kept.
    static func keptOnReset(_ existingData: Data) -> Data? {
        guard let object = try? JSONSerialization.jsonObject(with: existingData),
              let existing = object as? [String: Any] else {
            return nil
        }
        let kept = existing.filter { key, value in
            keysKeptOnReset.contains(key) && !(value is NSNull)
        }
        guard !kept.isEmpty else { return nil }
        return try? JSONSerialization.data(
            withJSONObject: kept,
            options: [.prettyPrinted, .sortedKeys]
        )
    }

    /// Check if config exists and has an API key
    static var isConfigured: Bool {
        load()?.apiKey != nil
    }
}
