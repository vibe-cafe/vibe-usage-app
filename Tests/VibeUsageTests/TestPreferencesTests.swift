import Foundation
import Testing

struct TestPreferencesTests {
    @Test
    func cleanupRemovesOnlyItsOwnTemporaryPreferences() throws {
        let otherSuite = TestPreferences.makeDomain("TestPreferencesTests")
        defer { TestPreferences.remove(otherSuite) }
        let otherDefaults = try #require(UserDefaults(suiteName: otherSuite))
        let otherPlist = URL(fileURLWithPath: otherSuite).appendingPathExtension("plist")
        let emptyPlist = try PropertyListSerialization.data(
            fromPropertyList: [String: String](), format: .binary, options: 0
        )
        try emptyPlist.write(to: otherPlist)
        otherDefaults.set("other", forKey: "fixture")

        let suite = TestPreferences.makeDomain("TestPreferencesTests")
        let folder = URL(fileURLWithPath: suite).deletingLastPathComponent()
        let defaults: UserDefaults
        do {
            defer { TestPreferences.remove(suite) }
            defaults = try #require(UserDefaults(suiteName: suite))
            let plist = URL(fileURLWithPath: suite).appendingPathExtension("plist")
            // Stand in for the empty plist even when the test sandbox blocks cfprefsd writes.
            try emptyPlist.write(to: plist)
            defaults.set("own", forKey: "fixture")
            #expect(defaults.string(forKey: "fixture") == "own")
        }

        #expect(defaults.string(forKey: "fixture") == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(FileManager.default.fileExists(atPath: otherPlist.path))
        #expect(otherDefaults.string(forKey: "fixture") == "other")
    }
}
