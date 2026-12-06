import AppKit
import Observation

enum AppearanceMode: String, CaseIterable {
    case system, light, dark

    func resolved(system: ResolvedAppearance) -> ResolvedAppearance {
        switch self {
        case .system: system
        case .light: .light
        case .dark: .dark
        }
    }
}

enum ResolvedAppearance: String, Encodable {
    case light, dark

    var displayName: String { self == .light ? "浅色" : "深色" }
    var appKit: NSAppearance? { NSAppearance(named: self == .light ? .aqua : .darkAqua) }
}

@Observable @MainActor
final class AppearancePreference {
    static let key = "appearancePreference"
    private let defaults: UserDefaults?
    let appliesToWindows: Bool
    private(set) var mode: AppearanceMode
    private(set) var system: ResolvedAppearance = .dark
    @ObservationIgnored private var observation: NSKeyValueObservation?

    init(defaults: UserDefaults? = nil, stored: [String: Any] = [:], isUpgrade: Bool = false,
         appliesToWindows: Bool = AppConfig.appliesAppearancePreference) {
        self.defaults = defaults
        self.appliesToWindows = appliesToWindows
        if let raw = stored[Self.key] as? String, let saved = AppearanceMode(rawValue: raw) {
            mode = saved
        } else {
            mode = isUpgrade ? .dark : .system
            if appliesToWindows {
                defaults?.set(mode.rawValue, forKey: Self.key)
            }
        }
    }

    func select(_ choice: AppearanceMode) {
        if mode != choice { mode = choice }
        defaults?.set(choice.rawValue, forKey: Self.key)
    }

    /// The live source is NSApplication; tests can change a single window's appearance.
    func followSystem<Source: NSObject & NSAppearanceCustomization & Sendable>(_ source: Source) {
        updateSystem(source.effectiveAppearance)
        observation = source.observe(\.effectiveAppearance) { [weak self] source, _ in
            Task { @MainActor in self?.updateSystem(source.effectiveAppearance) }
        }
    }

    func updateSystem(_ appearance: NSAppearance) {
        let current: ResolvedAppearance = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
        if current != system { system = current }
    }

    var resolved: ResolvedAppearance { mode.resolved(system: system) }
    var skinAppearance: ResolvedAppearance { windowOverride(for: .skin) ?? system }

    enum Surface { case skin, classicPanel, modernPanel, settings }

    /// nil preserves the host's inherited appearance during the storage-only rollout.
    func windowOverride(for surface: Surface) -> ResolvedAppearance? {
        #if DEBUG
        if surface == .classicPanel, appliesToWindows,
           ProcessInfo.processInfo.environment["VIBE_USAGE_FORCE_CLASSIC_PALETTE"] == "light" {
            return .light
        }
        #endif
        switch surface {
        case .skin, .classicPanel, .modernPanel: return appliesToWindows ? resolved : nil
        case .settings: return appliesToWindows ? resolved : .dark
        }
    }

    /// Bind once when creating a skin page or preview window. A prepared
    /// WKWebView can evaluate media queries before it joins any window.
    func followSkinAppearance<Host: NSAppearanceCustomization & Sendable>(on host: Host) {
        withObservationTracking {
            host.appearance = windowOverride(for: .skin)?.appKit
        } onChange: { [weak self, weak host] in
            Task { @MainActor in
                if let host { self?.followSkinAppearance(on: host) }
            }
        }
    }
}
