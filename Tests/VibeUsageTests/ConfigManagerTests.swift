import XCTest
@testable import VibeUsage

final class ConfigManagerTests: XCTestCase {
    func testMergedConfigPreservesCLIFieldsWhileUpdatingAppValues() throws {
        let existing = try JSONSerialization.data(withJSONObject: [
            "apiKey": "vbu_old",
            "apiUrl": "https://old.example",
            "hostname": "private-workstation",
            "uploadProject": false,
            "uploadHostname": false,
            "deviceId": "device-0011223344556677",
            "lastUploadProject": true,
            "futureCLIField": "keep-me",
        ])
        let config = VibeUsageConfig(
            apiKey: "vbu_new",
            apiUrl: "https://new.example",
            lastSync: nil,
            codexExtraHome: "/tmp/extra-codex"
        )

        let data = try ConfigManager.mergedConfigData(config, existingData: existing)
        let result = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )

        XCTAssertEqual(result["apiKey"] as? String, "vbu_new")
        XCTAssertEqual(result["apiUrl"] as? String, "https://new.example")
        XCTAssertEqual(result["codexExtraHome"] as? String, "/tmp/extra-codex")
        XCTAssertEqual(result["hostname"] as? String, "private-workstation")
        XCTAssertEqual(result["uploadProject"] as? Bool, false)
        XCTAssertEqual(result["uploadHostname"] as? Bool, false)
        XCTAssertEqual(result["deviceId"] as? String, "device-0011223344556677")
        XCTAssertEqual(result["lastUploadProject"] as? Bool, true)
        XCTAssertEqual(result["futureCLIField"] as? String, "keep-me")
    }

    // vibe-cafe/vibe-usage#163: 「重置配置」 used to delete the whole file, so
    // the next link picked a new hostname and new Magpie / Kiki cuts and
    // uploaded part of the history again under other names.
    func testResetKeepsOnlyTheUploadHostnameAndTheCuts() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let configFile = folder.appendingPathComponent("config.json")
        try JSONSerialization.data(withJSONObject: [
            "apiKey": "vbu_old",
            "apiUrl": "https://old.example",
            "hostname": "private-workstation",
            "magpieStartAt": "2026-11-06T10:30:00.000Z",
            "kikiStartAt": "none",
            "codexExtraHome": "/tmp/extra-codex",
            "extraRoots": ["codex": ["/tmp/orca-home"]],
            "lastUploadProject": true,
            "futureCLIField": "drop-me",
        ]).write(to: configFile)

        ConfigManager.reset(at: configFile)

        let kept = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: configFile)) as? [String: Any]
        )
        XCTAssertEqual(Set(kept.keys), ["hostname", "magpieStartAt", "kikiStartAt"])
        XCTAssertEqual(kept["hostname"] as? String, "private-workstation")
        XCTAssertEqual(kept["magpieStartAt"] as? String, "2026-11-06T10:30:00.000Z")
        XCTAssertEqual(kept["kikiStartAt"] as? String, "none")
        let mode = try FileManager.default.attributesOfItem(atPath: configFile.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
        // Signed out: no key, so the app and the CLI both read it as not configured.
        XCTAssertNil(ConfigManager.load(from: configFile)?.apiKey)

        // Linking again (AppState.configure) merges into what the reset kept.
        let relinked = try ConfigManager.mergedConfigData(
            VibeUsageConfig(apiKey: "vbu_new", apiUrl: "https://new.example"),
            existingData: Data(contentsOf: configFile)
        )
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: relinked) as? [String: Any])
        XCTAssertEqual(result["apiKey"] as? String, "vbu_new")
        XCTAssertEqual(result["hostname"] as? String, "private-workstation")
        XCTAssertEqual(result["magpieStartAt"] as? String, "2026-11-06T10:30:00.000Z")
        XCTAssertEqual(result["kikiStartAt"] as? String, "none")
    }

    func testResetDeletesAConfigWithNothingToKeep() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let configFile = folder.appendingPathComponent("config.json")
        for contents in [
            #"{"apiKey":"vbu_old","apiUrl":"https://old.example"}"#,
            #"{"apiKey":"vbu_old","magpieStartAt":null}"#,
            "not json",
        ] {
            try Data(contents.utf8).write(to: configFile)
            ConfigManager.reset(at: configFile)
            XCTAssertFalse(FileManager.default.fileExists(atPath: configFile.path), contents)
        }
        // No file at all stays no file.
        ConfigManager.reset(at: configFile)
        XCTAssertFalse(FileManager.default.fileExists(atPath: configFile.path))
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ConfigManagerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}
