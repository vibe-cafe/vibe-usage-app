import CryptoKit
import Foundation

/// Each skin's small store (`vibeUsage.storage`, #196): one JSON file per
/// skin under Application Support, apart from the skin library (an upgrade
/// swaps the whole slot), so a copy starts empty and an upgrade keeps it.
///
/// Values are JSON text, exactly as the page's `JSON.stringify` wrote them;
/// the complete JSON object fits in `limit` UTF-8 bytes. Each file
/// carries the account and server it was written under (`scope`, a one-way
/// tag: `AppState.accountFingerprint`); a read under another one clears it,
/// since the skin may have kept the previous account's numbers there.
struct SkinStorage: Sendable {
    /// The compact key/value JSON object, in UTF-8 bytes.
    static let limit = 64 * 1024

    enum Failure: Error, Equatable {
        /// The write would take the skin over `limit`; the old values stay.
        case full
    }

    private struct File: Codable {
        let scope: String
        let values: [String: String]
    }

    let root: URL

    func perform(_ action: SkinAction, skin: String, scope: String) -> SkinActionReceipt {
        switch action {
        case .storageGet(let key):
            return .value(get(key, skin: skin, scope: scope))
        case .storageSet(let key, let json):
            do {
                try set(key, json: json, skin: skin, scope: scope)
                return .ok
            } catch Failure.full {
                return .rejected(.storageFull)
            } catch {
                return .rejected(.unavailable)
            }
        default: return .rejected(.unavailable)
        }
    }

    init(root: URL = URL.applicationSupportDirectory.appending(path: "Vibe Usage/Skin Storage")) {
        self.root = root
    }

    /// The key's JSON text; nil for a missing key.
    func get(_ key: String, skin: String, scope: String) -> String? {
        values(skin: skin, scope: scope)[key]
    }

    /// Writes the key's JSON text, or removes the key for nil.
    func set(_ key: String, json: String?, skin: String, scope: String) throws {
        var values = values(skin: skin, scope: scope)
        values[key] = json
        // The values already are JSON. Escape the keys and count the complete
        // object, including its punctuation, without quoting the values twice.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let entries = try values.map { key, value in
            String(decoding: try encoder.encode(key), as: UTF8.self) + ":" + value
        }
        let object = "{" + entries.joined(separator: ",") + "}"
        guard object.utf8.count <= Self.limit else {
            throw Failure.full
        }
        let url = file(skin)
        if values.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(File(scope: scope, values: values))
        try data.write(to: url, options: .atomic)
    }

    /// Deleting the skin deletes its store.
    func remove(skin: String) {
        try? FileManager.default.removeItem(at: file(skin))
    }

    /// 「重置配置」: every skin's store.
    func removeAll() {
        try? FileManager.default.removeItem(at: root)
    }

    /// The stored values under `scope`. A file written under another
    /// account or server is removed; an unreadable one counts as empty.
    private func values(skin: String, scope: String) -> [String: String] {
        let url = file(skin)
        guard let data = try? Data(contentsOf: url) else { return [:] }
        guard let stored = try? JSONDecoder().decode(File.self, from: data), stored.scope == scope else {
            try? FileManager.default.removeItem(at: url)
            return [:]
        }
        return stored.values
    }

    // A skin id is opaque. It never becomes a filesystem path component.
    private func file(_ skin: String) -> URL {
        let key = SHA256.hash(data: Data(skin.precomposedStringWithCanonicalMapping.utf8))
        return root.appending(path: key.map { String(format: "%02x", $0) }.joined() + ".json")
    }
}
