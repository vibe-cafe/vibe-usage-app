import Foundation

enum AppConfig {
    static let version = "0.10.0"
    static let interfaceStyleReleased = true
    /// The appearance preference (浅色 / 深色 / 跟随系统) drives both native panels, Settings and skins.
    /// Open since the 外观 page shipped (#245); closing it keeps the panels and Settings dark
    /// while skins still follow the system appearance.
    static let appliesAppearancePreference = true
    /// Web skins. Opened to everyone on 2026-12-06 (maintainer): both update
    /// channels and builds without an update feed (external test, `swift run`)
    /// have them, and switching channels never hides them.
    static let skinsReleased = true
    /// Skins on the preview channel only. No effect while `skinsReleased` is on;
    /// kept on so that withdrawing to preview users changes only `skinsReleased`
    /// here (plus the tests that pin it). Both off withdraws skins from every
    /// distribution build (docs/RELEASING.md).
    static let skinsPreview = true
    /// The classic panel's 「Vibe Usage 有新版皮肤了」 banner. Paused 2026-12-01
    /// (maintainer): upgraded users are no longer nudged toward the new panel.
    /// The pending state is kept, so turning this back on shows it to users
    /// who never answered it.
    static let showsNewStyleReminder = false

    #if VIBE_USAGE_EXTERNAL_TEST
    static let displayName = "Vibe Usage Test"
    static let isExternalTest = true
    #else
    static let displayName = "Vibe Usage"
    static let isExternalTest = false
    #endif

    static let cliIdentityEnvironment = [
        "VIBE_USAGE_SURFACE": "mac-app",
        "VIBE_USAGE_SURFACE_VERSION": version,
    ]

    static let productionApiUrl = "https://vibefriends.com"

    #if DEBUG
    static let defaultApiUrl = "http://localhost:3000"
    static let configFileName = "config.dev.json"
    static let isDev = true
    #else
    static let defaultApiUrl = productionApiUrl
    static let configFileName = "config.json"
    static let isDev = false
    #endif
}

/// The configured Vibe Usage server for API requests, device linking and web pages.
struct UsageServer: Sendable, Equatable {
    private static let legacyOrigins = ["https://vibecafe.ai", "https://www.vibecafe.ai"]
    let baseURL: String

    init(_ address: String?) {
        guard let address, !address.isEmpty else {
            baseURL = AppConfig.defaultApiUrl
            return
        }
        baseURL = Self.legacyOrigins.contains(Self.comparisonForm(address)) ? AppConfig.productionApiUrl : address
    }

    private static func comparisonForm(_ address: String) -> String {
        address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacing(/\/+$/, with: "")
    }

    var siteURL: URL? { URL(string: baseURL) }

    func url(for path: String) -> URL? {
        siteURL?.appendingPathComponent(path)
    }

    /// Device authorization supplies a complete URL, including the user code.
    /// A custom server owns its approval URL, which can use a separate identity host.
    func verificationURL(_ address: String) -> URL? {
        guard Self.comparisonForm(baseURL) == AppConfig.productionApiUrl else { return URL(string: address) }
        for origin in Self.legacyOrigins where address.lowercased().hasPrefix(origin) {
            let suffix = address.dropFirst(origin.count)
            if let first = suffix.first, !"/?#".contains(first) { continue }
            return URL(string: AppConfig.productionApiUrl + suffix)
        }
        return URL(string: address)
    }
}
