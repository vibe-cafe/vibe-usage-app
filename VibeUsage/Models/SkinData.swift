import Foundation

/// The data interface skins read (#189). The page's `vibeUsage` object
/// carries this interface's `interfaceVersion` and `capabilities` at the top
/// and the snapshot under `data`. Field meanings, units and the null rules
/// are frozen in docs/SKIN_DATA_INTERFACE.zh-CN.md: later versions only add
/// keys, enum values and capabilities.
extension SkinInterface {
    private struct Payload: Encodable {
        let interfaceVersion: Int
        let capabilities: [String]
        let data: SkinData
    }

    /// Sorted keys and ISO 8601 instants, so equal snapshots give equal bytes.
    func json(_ data: SkinData) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(Payload(interfaceVersion: version, capabilities: capabilities.sorted(), data: data))
    }
}

/// Encodes nil as an explicit JSON `null`: synthesized coding would omit the
/// key, and the interface promises every key (`null` means unknown).
@propertyWrapper
struct ExplicitNull<Value: Encodable & Equatable>: Encodable, Equatable {
    var wrappedValue: Value?

    init(wrappedValue: Value?) {
        self.wrappedValue = wrappedValue
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        if let wrappedValue { try container.encode(wrappedValue) } else { try container.encodeNil() }
    }
}

extension QuotaDisplayMode: Encodable {}

/// One read-only snapshot of what the panels already show, at one instant,
/// with the new panel's usage rules whatever the base style.
struct SkinData: Encodable, Equatable {
    var meta: Meta
    var app: App
    var account: Account
    var sync: Sync
    var usage: Usage
    var activity: Activity
    var quota: [Quota]

    typealias Appearance = ResolvedAppearance

    struct Meta: Encodable, Equatable {
        var generatedAt: Date
        var timezone: String
        var appearance: Appearance
        var quotaDisplayMode: QuotaDisplayMode
        var cnyPerUsd: Double
        var appVersion: String
    }

    struct App: Encodable, Equatable {
        var updateAvailable: Bool
        @ExplicitNull var updateVersion: String?
    }

    struct Account: Encodable, Equatable {
        var linked: Bool
    }

    struct Sync: Encodable, Equatable {
        enum State: String, Encodable { case idle, syncing, failed }
        var state: State
        @ExplicitNull var lastSuccessAt: Date?
    }

    // MARK: Usage

    struct Period: Encodable, Equatable {
        enum Granularity: String, Encodable { case hour, day, week }
        /// `today`, `24h`, `7d`, `30d`, `90d` or `custom`.
        var id: String
        var start: Date
        var end: Date
        var granularity: Granularity
    }

    struct Amount: Encodable, Equatable {
        var costUsd: Double
        var tokens: Int
        var input: Int
        var output: Int
        var cached: Int
    }

    struct SeriesPoint: Encodable, Equatable {
        var start: Date
        var end: Date
        var costUsd: Double
        var tokens: Int
        var input: Int
        var output: Int
        var cached: Int
    }

    struct Filters: Encodable, Equatable {
        var tools: [String]
        var models: [String]
        var terminals: [String]
    }

    struct Option: Encodable, Equatable {
        var id: String
        var name: String
    }

    struct Options: Encodable, Equatable {
        var tools: [Option]
        var models: [Option]
        var terminals: [Option]
    }

    struct RankingRow: Encodable, Equatable {
        var id: String
        var name: String
        var costUsd: Double
        var tokens: Int
        var costShare: Double
        var tokenShare: Double
    }

    struct Rankings: Encodable, Equatable {
        var tool: [RankingRow]
        var model: [RankingRow]
        var terminal: [RankingRow]
        var project: [RankingRow]
    }

    struct Usage: Encodable, Equatable {
        enum Figures: String, Encodable { case fresh, stale, noFigures = "none" }
        enum ReadError: String, Encodable { case readFailed }
        var period: Period
        var filters: Filters
        var options: Options
        var loading: Bool
        var figures: Figures
        @ExplicitNull var figuresPeriod: Period?
        @ExplicitNull var error: ReadError?
        @ExplicitNull var total: Amount?
        var series: [SeriesPoint]
        var rankings: Rankings
    }

    // MARK: Activity

    struct ActivityPoint: Encodable, Equatable {
        var start: Date
        var end: Date
        @ExplicitNull var activeSeconds: Int?
        @ExplicitNull var workSeconds: Int?
    }

    struct Activity: Encodable, Equatable {
        var loading: Bool
        var available: Bool
        @ExplicitNull var activeSeconds: Int?
        @ExplicitNull var workSeconds: Int?
        @ExplicitNull var parallel: Double?
        @ExplicitNull var since: Date?
        var series: [ActivityPoint]
    }

    // MARK: Quota

    struct Read: Encodable, Equatable {
        enum State: String, Encodable {
            case normal, loading, needsLogin, loginExpired, readFailed, paused, organizationPolicy, nonSubscriptionLogin
        }
        enum Reason: String, Encodable {
            // Paused before anything was sent.
            case egressRegionUnsupported, egressUnconfirmed, proxyNotDetected, proxyUnsupported, proxyUnresolved
            case vendorTrafficDisabled
            // The read could not use a sign-in or a program.
            case signInRequired, signInExpired, credentialsUnreadable, programNotFound, programOutdated, runtimeMissing
            case timedOut, unreachable, readFailed
            // The source answered without numbers.
            case limitReached, noWindow, notEntitled, notSubscriptionLogin, periodEnded, noLocalRecord
            case notRead, notInstalled, noData
        }
        enum Source: String, Encodable { case live, cache, desktopRecord, localLog }
        var state: State
        @ExplicitNull var reason: Reason?
        var refreshing: Bool
        @ExplicitNull var source: Source?
        @ExplicitNull var fetchedAt: Date?
        @ExplicitNull var dataAsOf: Date?
    }

    struct Alert: Encodable, Equatable {
        enum Tone: String, Encodable { case neutral, amber, red }
        var tone: Tone
        @ExplicitNull var comment: String?
    }

    struct MeterPart: Encodable, Equatable {
        var label: String
        var utilization: Double
    }

    struct Meter: Encodable, Equatable {
        var id: String
        var label: String
        @ExplicitNull var utilization: Double?
        @ExplicitNull var resetsAt: Date?
        @ExplicitNull var windowSeconds: Double?
        @ExplicitNull var expectedUtilization: Double?
        var breakdown: [MeterPart]
    }

    struct ExtraUsage: Encodable, Equatable {
        var enabled: Bool
        @ExplicitNull var spend: Double?
        @ExplicitNull var limit: Double?
        @ExplicitNull var utilization: Double?
    }

    struct Quota: Encodable, Equatable {
        var provider: String
        var name: String
        @ExplicitNull var plan: String?
        var read: Read
        var alert: Alert
        @ExplicitNull var tightestMeterId: String?
        var meters: [Meter]
        var modelMeters: [Meter]
        @ExplicitNull var extraUsage: ExtraUsage?
    }

    /// A model name falls back to the id a tool reported, which can be a
    /// local path, an address or a key. Mask path-like names as a whole
    /// (provider-prefixed ids such as `anthropic/claude-sonnet-4` are not
    /// paths); other names go through the diagnostics redactor. Names masked
    /// alike share one option and one ranking row (`***` stands for all fully
    /// masked names), so a model filter given `***` must select every display
    /// name that masks to it.
    static func scrubbed(_ modelName: String) -> String {
        if isLocalPath(modelName) { return DiagnosticRedactor.mask }
        return DiagnosticRedactor.redact(modelName)
    }

    private static let modelFileExtensions: Set<String> = [
        "gguf", "ggml", "safetensors", "bin", "pt", "pth", "onnx", "mlmodel", "mlpackage", "llamafile",
    ]

    private static func isLocalPath(_ name: String) -> Bool {
        if name.hasPrefix("/") || name.hasPrefix("~") || name.hasPrefix("./") || name.hasPrefix("../")
            || name.contains("\\") {
            return true
        }
        guard name.contains("/") else { return false }
        return modelFileExtensions.contains((name as NSString).pathExtension.lowercased())
    }
}

extension AppState {
    /// The skin snapshot at `usageNow()`. A projection of state already in
    /// memory: it starts no read, reloads no config and changes nothing.
    ///
    /// The new panel's usage rules hold only while they are on
    /// (`usesModernUsageRules`: a selected skin or the new base style). On
    /// the classic base without a selected skin (a preview window, say), the
    /// read error, the activity filters and a single day's granularity follow
    /// the classic reads, so such a caller must turn the new rules on first.
    func skinData(appearance: SkinData.Appearance, updateVersion: String?) -> SkinData {
        let now = usageNow()
        return SkinData(meta: skinMeta(at: now, appearance: appearance), app: skinApp(updateVersion: updateVersion),
                        account: skinAccount(), sync: skinSync(), usage: skinUsage(at: now),
                        activity: skinActivity(at: now), quota: skinQuota(at: now))
    }

    // MARK: Blocks
    //
    // One per top-level key, so a caller can keep each block until something
    // it shows changes (the panel's pushes, #193). Each reads only the state
    // its block shows.

    func skinMeta(at now: Date, appearance: SkinData.Appearance) -> SkinData.Meta {
        SkinData.Meta(generatedAt: now, timezone: TimeZone.current.identifier, appearance: appearance,
                      quotaDisplayMode: interfaceStyle.quotaDisplayMode, cnyPerUsd: Formatters.cnyPerUsd,
                      appVersion: AppConfig.version)
    }

    func skinApp(updateVersion: String?) -> SkinData.App {
        SkinData.App(updateAvailable: updateVersion != nil, updateVersion: updateVersion)
    }

    func skinAccount() -> SkinData.Account {
        SkinData.Account(linked: isConfigured)
    }

    func skinSync() -> SkinData.Sync {
        // A paused sync stays `failed`, as before it was named: the frozen v1
        // contract has no other state for one that did not go through.
        SkinData.Sync(state: syncStatus == .syncing ? .syncing : (syncStatus.message != nil ? .failed : .idle),
                      lastSuccessAt: lastSuccessfulSyncAt)
    }

    var skinUsageFilters: UsagePanelFilters {
        UsagePanelFilters(sources: filters.sources, models: filters.models, hostnames: filters.hostnames)
    }

    func skinUsage(at now: Date) -> SkinData.Usage {
        // Every read that ends counts, as for the new panel: a failed refresh
        // of figures already shown changes no other value an observer sees.
        _ = usageReadsFinished
        let filters = skinUsageFilters
        let range = currentQueryRange
        let loading = isLoadingData || isUsageReadPending
        let current = usageDisplaySnapshot(filters: filters, now: now)
        // While another period's read runs, the previous period's figures
        // stay, the same rule as the new panel's faded figures (134r).
        var held: (snapshot: UsageDisplaySnapshot, range: UsageQueryRange)?
        if current == nil, loading, let previous = loadedUsageRange, previous != range {
            held = (UsageDisplaySnapshot(buckets: buckets, dataRange: previous, filters: filters,
                                         modelName: modelName, toolName: toolName, now: now), previous)
        }
        var shown: UsageDisplaySnapshot?
        var figures = SkinData.Usage.Figures.noFigures
        var figuresPeriod: SkinData.Period?
        switch UsageFigures.resolve(current: current, retained: held?.snapshot, isLoading: loading,
                                    hasFinishedRead: hasLoadedUsageData) {
        case .figures(let snapshot, let faded):
            shown = snapshot
            figures = faded ? .stale : .fresh
            figuresPeriod = (faded ? held?.range : range).map { SkinData.Period($0, now: now) }
        case .loading, .unavailable:
            break
        }

        let modelNames = Set(buckets.map { modelName($0.model) })
        let options = SkinData.Options(
            tools: SkinData.options(Set(buckets.map(\.source))) { toolName($0) },
            models: SkinData.options(Set(modelNames.map(SkinData.scrubbed))) { $0 },
            terminals: SkinData.options(Set(buckets.map(\.hostname))) { $0 }
        )
        return SkinData.Usage(
            period: SkinData.Period(range, now: now),
            // Names masked alike are one value here too, as in the options.
            filters: .init(tools: filters.sources.sorted(), models: Set(filters.models.map(SkinData.scrubbed)).sorted(),
                           terminals: filters.hostnames.sorted()),
            options: options,
            loading: loading,
            figures: figures,
            figuresPeriod: figuresPeriod,
            error: usageReadFailed ? .readFailed : nil,
            total: shown.map { SkinData.Amount($0.total) },
            series: shown?.series.map(SkinData.SeriesPoint.init) ?? [],
            rankings: shown.map { snapshot in
                SkinData.Rankings(
                    tool: SkinData.rows(snapshot.amountsByValue[.source]) { toolName($0) },
                    model: SkinData.rows(snapshot.amountsByValue[.model], id: SkinData.scrubbed) { $0 },
                    terminal: SkinData.rows(snapshot.amountsByValue[.terminal]) { $0 },
                    project: SkinData.rows(snapshot.amountsByValue[.project]) { $0 })
            } ?? SkinData.Rankings(tool: [], model: [], terminal: [], project: [])
        )
    }

    func skinActivity(at now: Date, preview: Bool = false) -> SkinData.Activity {
        let (activity, loading) = preview ? previewActivity : (self.activity, isLoadingActivity)
        let filters = skinUsageFilters
        let period = UsagePlotGrid(dataRange: currentQueryRange, now: now, calendar: .current)
        // The new panel's activity slots; the period's own when usage has none.
        let grid = activityPlotGrid(filters: filters, now: now) ?? period
        let times = RecentUsageChart.activity(activity, grid: grid)
        let coverageEnd = activity?.coverageEnd ?? .distantPast
        let summary = activity?.summary
        return SkinData.Activity(
            loading: loading,
            available: summary != nil,
            activeSeconds: summary?.activeSeconds,
            workSeconds: summary?.workSeconds,
            parallel: summary?.parallel,
            since: activity?.firstRecorded.map { max($0, period.bounds.start) },
            series: zip(grid.slots, times).map { slot, time in
                let covered = slot.start < coverageEnd ? time : nil
                return SkinData.ActivityPoint(start: slot.start, end: slot.end,
                                              activeSeconds: covered?.activeSeconds, workSeconds: covered?.workSeconds)
            }
        )
    }

    func skinQuota(at now: Date) -> [SkinData.Quota] {
        let detected = Set(quotaProducts.filter(\.isDetected).map(\.provider))
        return quotaPanelDisplay(now: now).subscriptions.map { subscription in
            let provider = subscription.provider
            let snapshot = rateLimits.first { $0.provider == provider } ?? .init(provider: provider, status: .noData)
            return SkinData.Quota(subscription, snapshot: snapshot, refreshing: isRateLimitRefreshing(provider),
                                  detected: detected.contains(provider))
        }
    }
}

private extension SkinData {
    static func options(_ ids: Set<String>, name: (String) -> String) -> [Option] {
        ids.map { Option(id: $0, name: $0.isEmpty ? "未知" : name($0)) }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    /// One row per filter value with both metrics and their shares, dearest
    /// first, then most Token. Values that give the same `id` (masked model
    /// names) add up into one row; an empty value is named 「未知」.
    static func rows(_ amounts: [String: UsageAmount]?, id: (String) -> String = { $0 },
                     name: (String) -> String) -> [RankingRow] {
        var merged: [String: (cost: Double, tokens: Int)] = [:]
        for (value, amount) in amounts ?? [:] {
            merged[id(value), default: (0, 0)].cost += amount.cost
            merged[id(value), default: (0, 0)].tokens += amount.totalTokens
        }
        let cost = merged.values.reduce(0) { $0 + $1.cost }
        let tokens = merged.values.reduce(0) { $0 + $1.tokens }
        return merged.map { id, sum in
            RankingRow(id: id, name: id.isEmpty ? "未知" : name(id), costUsd: sum.cost, tokens: sum.tokens,
                       costShare: cost == 0 ? 0 : sum.cost / cost,
                       tokenShare: tokens == 0 ? 0 : Double(sum.tokens) / Double(tokens))
        }.sorted {
            if $0.costUsd != $1.costUsd { return $0.costUsd > $1.costUsd }
            if $0.tokens != $1.tokens { return $0.tokens > $1.tokens }
            return $0.id < $1.id
        }
    }
}

private extension SkinData.Period {
    init(_ range: UsageQueryRange, now: Date) {
        let grid = UsagePlotGrid(dataRange: range, now: now, calendar: .current)
        switch range {
        case .from: id = "today"
        case .days(1): id = "24h"
        case .days(let count): id = "\(count)d"
        case .custom: id = "custom"
        }
        start = grid.bounds.start
        end = grid.bounds.end
        granularity = switch grid.granularity {
        case .hour: .hour
        case .day: .day
        case .week: .week
        }
    }
}

private extension SkinData.Amount {
    init(_ amount: UsageAmount) {
        self.init(costUsd: amount.cost, tokens: amount.totalTokens, input: amount.input,
                  output: amount.output, cached: amount.cached)
    }
}

private extension SkinData.SeriesPoint {
    init(_ point: UsageSeriesPoint) {
        let amount = point.amount
        self.init(start: point.start, end: point.end, costUsd: amount.cost, tokens: amount.totalTokens,
                  input: amount.input, output: amount.output, cached: amount.cached)
    }
}

private extension SkinData.Quota {
    init(_ subscription: QuotaSubscriptionDisplay, snapshot: ProviderRateLimit, refreshing: Bool, detected: Bool) {
        let extraRow = subscription.rows.first(where: \.isExtra)
        self.init(
            provider: snapshot.provider.rawValue,
            name: snapshot.provider.displayName,
            plan: subscription.planLabel,
            read: SkinData.Read(
                state: .init(subscription.readState),
                reason: SkinData.Read.Reason(snapshot, detected: detected),
                refreshing: refreshing,
                source: snapshot.source.map { SkinData.Read.Source($0) },
                fetchedAt: snapshot.fetchedAt,
                dataAsOf: snapshot.dataAsOf
            ),
            alert: SkinData.Alert(tone: .init(subscription.tone), comment: subscription.comment),
            tightestMeterId: subscription.tightest?.id,
            meters: subscription.rows.filter { !$0.isModel && !$0.isExtra }.map(SkinData.Meter.init),
            modelMeters: subscription.rows.filter(\.isModel).map(SkinData.Meter.init),
            // Claude's spend in the account's currency; Cursor's on-demand
            // reports only a percentage.
            extraUsage: snapshot.extraUsage != nil || extraRow != nil
                ? SkinData.ExtraUsage(enabled: snapshot.extraUsage?.isEnabled ?? true, spend: snapshot.extraUsage?.spend,
                                      limit: snapshot.extraUsage?.limit, utilization: extraRow?.usedPercent)
                : nil
        )
    }
}

private extension SkinData.Meter {
    init(_ meter: QuotaPanelMeter) {
        self.init(id: meter.id, label: meter.label, utilization: meter.usedPercent, resetsAt: meter.resetsAt,
                  windowSeconds: meter.windowDuration, expectedUtilization: meter.expectedRemaining.map { 100 - $0 },
                  breakdown: meter.breakdown.map {
                      SkinData.MeterPart(label: $0.label, utilization: min(100, max(0, $0.utilization)))
                  })
    }
}

private extension SkinData.Read.State {
    init(_ state: QuotaSubscriptionDisplay.ReadState) {
        self = switch state {
        case .normal: .normal
        case .loading: .loading
        case .needsLogin: .needsLogin
        case .loginExpired: .loginExpired
        case .readFailed: .readFailed
        case .paused: .paused
        case .organizationPolicy: .organizationPolicy
        case .nonSubscriptionLogin: .nonSubscriptionLogin
        }
    }
}

private extension SkinData.Read.Source {
    init(_ source: ProviderRateLimit.Source) {
        self = switch source {
        case .live: .live
        case .cache: .cache
        case .desktopRecord: .desktopRecord
        case .localLog: .localLog
        }
    }
}

private extension SkinData.Alert.Tone {
    init(_ tone: QuotaPaceTone) {
        self = switch tone {
        case .neutral: .neutral
        case .amber: .amber
        case .red: .red
        }
    }
}

private extension SkinData.Read.Reason {
    /// The typed cause, in the card's order: a pause, then what the source
    /// answered, then why the read failed. Never a region or a message.
    init?(_ snapshot: ProviderRateLimit, detected: Bool) {
        if let failure = snapshot.liveFailure, failure.isPause {
            self.init(failure)
            return
        }
        if let empty = snapshot.emptyReason {
            self = switch empty {
            case .limitReached: .limitReached
            case .noWindow: .noWindow
            case .notEntitled: .notEntitled
            case .sessionWithoutPlanLimits: .notSubscriptionLogin
            case .periodEnded: .periodEnded
            case .noLocalRecord: .noLocalRecord
            case .nonessentialTrafficDisabled: .vendorTrafficDisabled
            }
            return
        }
        if let failure = snapshot.liveFailure {
            self.init(failure)
            return
        }
        switch snapshot.status {
        case .ok: return nil
        case .unauthorized: self = .signInExpired
        case .retryableError, .error: self = .readFailed
        case .noData, .disabled:
            self = snapshot.fetchedAt == nil ? .notRead : (detected ? .noData : .notInstalled)
        }
    }

    init(_ failure: ProviderRateLimit.LiveFailure) {
        self = switch failure {
        case .egressRegionUnsupported: .egressRegionUnsupported
        case .egressUnconfirmed: .egressUnconfirmed
        case .proxyNotDetected: .proxyNotDetected
        case .proxyUnsupported: .proxyUnsupported
        case .proxyUnresolved: .proxyUnresolved
        case .claudeBlockedByPolicy: .vendorTrafficDisabled
        case .credentialsNotFound, .signInRequired: .signInRequired
        case .credentialsRejected, .credentialsExpired, .signInExpired, .loginRefreshFailed: .signInExpired
        case .credentialsUnreadable, .credentialsEncrypted: .credentialsUnreadable
        case .claudeBinaryNotFound, .programNotFound: .programNotFound
        case .programOutdated: .programOutdated
        case .cliRuntimeMissing: .runtimeMissing
        case .claudeTimedOut, .endpointTimedOut, .cliTimedOut: .timedOut
        case .endpointUnreachable: .unreachable
        case .claudeLaunchFailed, .claudeNoResponse, .claudeNoWindows, .endpointHTTPStatus, .endpointUnrecognized,
             .programNoAnswer, .localRecordUnreadable, .cliFailed, .cliUnrecognizedOutput, .cliSchemaMismatch,
             .cliNoResult, .cliReportedFailure: .readFailed
        }
    }
}
