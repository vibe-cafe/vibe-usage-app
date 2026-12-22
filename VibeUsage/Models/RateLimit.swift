import Foundation

/// Provider-neutral meaning of a failed live refresh. Concrete transports
/// conform to `RateLimitFetchError` so the coordinator can decide whether a
/// card stays neutral, requests login, or offers retry without knowing each
/// provider's private error enum.
enum RateLimitFetchFailure: Equatable {
    case absent
    case notApplicable
    case unauthorized
    case transient
}

protocol RateLimitFetchError: Error {
    var rateLimitFailure: RateLimitFetchFailure { get }
    /// The fixed, user-facing reason for this failure, when the adapter can
    /// name one. Never derived from raw process or server text.
    var liveFailure: ProviderRateLimit.LiveFailure? { get }
}

extension RateLimitFetchError {
    var liveFailure: ProviderRateLimit.LiveFailure? { nil }
}

/// One subscription window (e.g. 5h or 7d) for a single provider.
struct RateLimitWindow: Equatable {
    var utilization: Double  // 0-100
    var resetsAt: Date?
    /// Total length of the rolling window (5 hours, 7 days, etc.). Used to
    /// compute "% time elapsed" for the secondary bar by combining with `resetsAt`.
    var windowDuration: TimeInterval?
}

/// A provider-neutral quota meter. New providers are not required to expose
/// Codex's exact 5h/7d shape; the desktop can render the first two important
/// meters and summarize the remainder without changing its card layout.
struct RateLimitMeter: Equatable, Identifiable {
    var id: String
    var label: String
    var window: RateLimitWindow
    /// Optional split of this meter's allowance (Cursor's own vs third-party
    /// models). It explains the row and only appears in its tooltip.
    var breakdown: [Part] = []

    struct Part: Equatable {
        var label: String
        var utilization: Double
    }
}

/// Provider-neutral display order shared by every CLI-backed quota card.
/// Generic time windows lead from shortest to longest; model-specific and
/// feature meters retain the order in which their provider supplied them.
enum QuotaMeterLayout {
    private struct Period {
        var label: String
        var seconds: TimeInterval
        var inferredWindowDuration: TimeInterval?
    }

    private struct RankedMeter {
        var meter: RateLimitMeter
        var periodSeconds: TimeInterval?
        var originalIndex: Int
    }

    static func canonicalMeters(_ meters: [RateLimitMeter], inferWindowDurations: Bool = true) -> [RateLimitMeter] {
        meters.enumerated().map { index, original in
            var meter = original
            let period = period(for: meter)
            if let period {
                meter.label = period.label
                if inferWindowDurations, meter.window.windowDuration == nil,
                   let duration = period.inferredWindowDuration {
                    meter.window.windowDuration = duration
                }
            }
            return RankedMeter(
                meter: meter,
                periodSeconds: period?.seconds,
                originalIndex: index
            )
        }
        .sorted { left, right in
            switch (left.periodSeconds, right.periodSeconds) {
            case let (lhs?, rhs?) where lhs != rhs:
                return lhs < rhs
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                return left.originalIndex < right.originalIndex
            }
        }
        .map(\.meter)
    }

    /// Calendar months have a display order even when the provider supplies no duration for a forecast.
    static func genericSortDuration(of meter: RateLimitMeter) -> TimeInterval? {
        period(for: meter)?.seconds
    }

    private static func period(for meter: RateLimitMeter) -> Period? {
        let compact = meter.label
            .lowercased()
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
        let day: TimeInterval = 24 * 60 * 60
        switch compact {
        case "daily", "day":
            return Period(label: "1d", seconds: meter.window.windowDuration ?? day,
                          inferredWindowDuration: day)
        case "weekly", "week":
            return Period(label: "7d", seconds: meter.window.windowDuration ?? 7 * day,
                          inferredWindowDuration: 7 * day)
        case "monthly", "month":
            return Period(label: "Month", seconds: meter.window.windowDuration ?? 30 * day,
                          inferredWindowDuration: nil)
        default:
            break
        }

        guard let suffix = compact.last,
              "mhdw".contains(suffix),
              let amount = Double(compact.dropLast()),
              amount > 0
        else { return nil }
        let multiplier: TimeInterval
        switch suffix {
        case "m": multiplier = 60
        case "h": multiplier = 60 * 60
        case "d": multiplier = day
        case "w": multiplier = 7 * day
        default: return nil
        }
        let seconds = meter.window.windowDuration ?? amount * multiplier
        return Period(
            label: compact == "1w" ? "7d" : compact,
            seconds: seconds,
            inferredWindowDuration: seconds
        )
    }
}

/// Pay-as-you-go credits beyond the base subscription quota (Claude only).
struct ExtraUsage: Equatable {
    var isEnabled: Bool
    var spend: Double
    var limit: Double
}

/// Aggregate rate-limit snapshot for one provider. All sub-windows are optional —
/// a provider may report fewer windows depending on plan tier or configuration.
struct ProviderRateLimit: Equatable, Identifiable {
    enum Provider: String, CaseIterable, Codable {
        case codex = "codex"
        case claudeCode = "claude-code"
        case kimiCode = "kimi-code"
        case zCode = "zcode"
        case grok = "grok"
        case cursor = "cursor"
        case antigravity = "antigravity"
        // The OpenCode *Go* subscription, not the OpenCode CLI as a whole: the
        // quota endpoint only answers for Go accounts, so the card is named
        // after the plan users bought.
        case opencodeGo = "opencode-go"

        var displayName: String {
            switch self {
            case .codex: return "Codex"
            case .claudeCode: return "Claude"
            case .kimiCode: return "Kimi Code"
            case .zCode: return "ZCode"
            case .grok: return "Grok"
            case .cursor: return "Cursor"
            case .antigravity: return "Antigravity / AGY"
            case .opencodeGo: return "OpenCode Go"
            }
        }
    }

    enum Status: Equatable {
        case ok
        case noData                    // provider isn't installed or has no recent activity
        case disabled                  // user hasn't opted into this provider's monitoring yet
        case unauthorized              // tried to fetch but token missing/expired/keychain denied
        case retryableError             // concrete read failed; UI supplies localized retry copy
        case error(String)
    }

    var id: String { provider.rawValue }
    var provider: Provider
    /// Preferred provider-neutral representation. Existing native Codex and
    /// Claude readers continue filling their typed fields below; CLI-backed
    /// providers can populate this collection directly.
    var meters: [RateLimitMeter] = []
    /// Claude's named allowances, separate from the generic meters that
    /// select the classic card's row layout.
    var modelScopedMeters: [RateLimitMeter] = []
    /// An explicit limits list is authoritative even when it has no model rows.
    var hasClaudeLimits = false
    var claudeAccountScope: ClaudeQuotaAccountScope?
    var fiveHour: RateLimitWindow?
    var sevenDay: RateLimitWindow?
    var sevenDayOpus: RateLimitWindow?     // Claude Max plan only
    var sevenDaySonnet: RateLimitWindow?   // Claude Max plan only
    var extraUsage: ExtraUsage?
    var planLabel: String?                 // e.g. "free", "Plus", "Pro", "Max"
    var status: Status
    var fetchedAt: Date?

    /// When the numbers were actually *produced*, as opposed to `fetchedAt`
    /// (when we read them). Live network snapshots set this to now; file-based
    /// snapshots inherit the event/capture timestamp, so the card can say
    /// 「数据截至 N 分钟前」 instead of presenting idle-era data as current.
    var dataAsOf: Date?

    /// Codex only: the usage endpoint reports enforced windows exhaustively,
    /// so a missing 5h window there means the limit is switched off (OpenAI
    /// removed it on 2026-07-12), not "no recent activity". Drives the 5h
    /// placeholder copy. Always false for file-based snapshots, which cannot
    /// tell the two apart.
    var fiveHourNotEnforced: Bool = false

    /// Codex only: available rate-limit reset credits (nil when unknown or 0).
    var resetCreditsCount: Int?

    /// Why a source that *did* answer had no window to draw, when it can say.
    ///
    /// Codex's live usage endpoint reports enforced windows exhaustively and
    /// its `rate_limit` object carries `allowed` / `limit_reached`, so an
    /// answer without any window is a fact — "used up for this period" or
    /// "nothing enforced right now". CLI adapters may likewise name a known
    /// empty reason. A source without that evidence leaves the reason nil.
    enum EmptyReason: Equatable {
        /// `limit_reached == true`: this period's quota is consumed.
        case limitReached
        /// The endpoint answered without enforcing any window.
        case noWindow
        /// The endpoint answered but the account doesn't own the subscription
        /// (OpenCode Go returns 403 `EntitlementError` for a Zen/free key).
        /// A retry cannot change it, so the card must not offer one.
        case notEntitled
        /// Claude Code answered `rate_limits_available: false`: this session is
        /// authenticated with an API key, Bedrock, or Vertex, where plan windows
        /// genuinely do not apply. Also a definitive answer — retrying cannot
        /// produce windows, so the card explains instead of offering one.
        case sessionWithoutPlanLimits
        case periodEnded
        case noLocalRecord
        /// The organization's managed settings force Claude Code's
        /// nonessential traffic off, which also blocks its usage read, so the
        /// app did not start Claude Code (`ClaudeNonessentialTraffic`). Not a
        /// failure and not something a retry can change: the card names the
        /// policy and shows no older numbers. A user's own switch does not
        /// lead here — the probe keeps it off and still reads the quota.
        /// App-local; the shared pause vocabulary (#190) calls this
        /// `vendorTrafficDisabled`.
        case nonessentialTrafficDisabled
    }

    var emptyReason: EmptyReason?

    /// Which kind of source produced the numbers. Set by the producer, so a
    /// card can say whether it is showing a live reading or something older
    /// (only after a live read failed — a successful live card stays quiet).
    enum Source: Equatable {
        /// This refresh's live read: the Claude Code probe, the Codex /
        /// OpenCode Go endpoint, or the CLI reporting `source: "live"`.
        case live
        /// A stored earlier result: Codex's last-live snapshot file, Claude
        /// Code's `cachedUsageUtilization`, or the CLI's quota cache.
        case cache
        /// Claude Desktop's `plan-usage-history.json` samples.
        case desktopRecord
        /// A local log: Codex session JSONL, or the CLI reporting
        /// `source: "local"` (Grok's own log).
        case localLog
    }

    var source: Source?

    /// Why the most recent live read failed, as one of our own fixed reasons.
    ///
    /// Only the classification travels: never the child process's stderr, an
    /// HTTP body, or the CLI's free-text `message`, any of which can carry
    /// paths, account names, or credentials. A successful live read produces a
    /// snapshot without it, so the annotation clears itself.
    enum LiveFailure: Equatable {
        // Claude Code probe (`ClaudeUsageProbe.ProbeError`)
        case claudeBinaryNotFound
        case claudeLaunchFailed
        case claudeTimedOut
        case claudeNoResponse
        case claudeNoWindows
        /// The organization's policy forces Claude Code's nonessential traffic
        /// off, so the live read was not attempted; the card shows Claude
        /// Desktop's own (offline) record.
        case claudeBlockedByPolicy
        // Native HTTP providers (Codex, OpenCode Go)
        case credentialsNotFound
        case credentialsRejected
        /// A saved sign-in whose token lapsed and that only its own app may
        /// renew (OpenCode account): opening that app renews it.
        case credentialsExpired
        case endpointTimedOut
        case endpointUnreachable
        case endpointHTTPStatus(Int?)
        case endpointUnrecognized
        // Shared quota CLI
        case credentialsUnreadable
        case credentialsEncrypted
        case loginRefreshFailed
        /// Cursor: its own login cannot be read (encrypted since 3.27, or
        /// none) and Vibe Usage has no sign-in of its own; the card leads to
        /// the Settings row that signs in (`CursorLogin`).
        case signInRequired
        /// Cursor: the sign-in Vibe Usage keeps was ended by Cursor (revoked
        /// on cursor.com) or lapsed; sign in again.
        case signInExpired
        case programNotFound
        case programOutdated
        case programNoAnswer
        case localRecordUnreadable
        case cliRuntimeMissing
        case cliTimedOut
        case cliFailed
        case cliUnrecognizedOutput
        case cliSchemaMismatch
        case cliNoResult
        /// A failed live CLI read with no known structured reason.
        case cliReportedFailure
        // Paused on purpose (network-privacy principle, rule 3; `EgressCheck`,
        // or the CLI's `pauseReason`): the read went out direct and the egress
        // check said no. Nothing was sent; the next read checks again.
        /// The egress is in a region the vendor does not serve (two letters).
        case egressRegionUnsupported(String)
        /// The egress could not be confirmed (no answer, unknown country).
        case egressUnconfirmed
        /// No proxy detected and the user chose 「暂停读取」 for 「没检测到代理时」
        /// (Settings → 订阅配额 → 隐私保护).
        case proxyNotDetected
        case proxyUnsupported
        /// The system proxy is a PAC the system could not work out, so the
        /// read had only the closed local port to go to (`SystemProxy.Unresolved`).
        case proxyUnresolved
    }

    var liveFailure: LiveFailure?
}

extension ProviderRateLimit.LiveFailure {
    /// The card and the Settings row lead to signing in to Cursor.
    var isCursorSignIn: Bool {
        self == .signInRequired || self == .signInExpired
    }

    /// A read stopped on purpose before it was sent (a policy, the egress
    /// check or a proxy that cannot be followed), not one that failed:
    /// diagnostics say 「已暂停」.
    var isPause: Bool {
        self == .claudeBlockedByPolicy || isNetworkPause
    }

    /// Paused cards keep the network warning even when they have numbers.
    var isNetworkPause: Bool {
        self == .proxyUnsupported || self == .proxyUnresolved || isEgressPause
    }

    /// Paused by the egress check (`EgressCheck`): the next read checks again.
    var isEgressPause: Bool {
        switch self {
        case .egressRegionUnsupported, .egressUnconfirmed, .proxyNotDetected: return true
        default: return false
        }
    }

    /// URLSession failures split only into "timed out" and "could not
    /// connect", beside a route that could not be resolved; the error's own
    /// description is not kept.
    static func transport(_ error: Error) -> Self {
        if error is SystemProxy.Unresolved { return .proxyUnresolved }
        return (error as? URLError)?.code == .timedOut ? .endpointTimedOut : .endpointUnreachable
    }
}

extension ProviderRateLimit {
    /// Claude's window rule for a reading kept past a reset (`ClaudeUsageProbe.window`,
    /// `ClaudeUsageCache.window`): a window whose reset has passed keeps its percentage
    /// but loses `windowDuration`, so the classic card does not draw a full time bar for
    /// it. A kept snapshot is not parsed again, so the coordinator applies this itself.
    mutating func dropWindowLengthsPastReset(now: Date) {
        func drop(_ window: inout RateLimitWindow) {
            if let resetsAt = window.resetsAt, !(resetsAt > now) { window.windowDuration = nil }
        }
        for keyPath in [\ProviderRateLimit.fiveHour, \.sevenDay, \.sevenDayOpus, \.sevenDaySonnet] {
            if var window = self[keyPath: keyPath] {
                drop(&window)
                self[keyPath: keyPath] = window
            }
        }
        for index in meters.indices { drop(&meters[index].window) }
        for index in modelScopedMeters.indices { drop(&modelScopedMeters[index].window) }
    }
}
