import Foundation

struct UsageAmount: Equatable {
    private(set) var input = 0
    private(set) var output = 0
    private(set) var cached = 0
    fileprivate(set) var cost = 0.0
    var totalTokens: Int { input + output + cached }

    fileprivate mutating func add(_ bucket: UsageBucket) {
        input += bucket.inputIncludingCacheWrites
        output += bucket.outputTokens + bucket.reasoningOutputTokens
        cached += bucket.cachedInputTokens
        cost += bucket.estimatedCost ?? 0
    }

    /// Active time comes from the dedicated activity series, independently of token usage.
    func value(for metric: RecentUsageMetric) -> Double? {
        switch metric {
        case .cost: cost
        case .token: Double(totalTokens)
        case .cached: Double(cached)
        case .activeTime: nil
        }
    }
}

struct UsageSeriesPoint {
    let start: Date
    let end: Date
    let amount: UsageAmount
}

/// Built from one response and a fixed clock. Hover reads an existing point by index.
struct UsageDisplaySnapshot {
    let grid: UsagePlotGrid
    private(set) var total = UsageAmount()
    private(set) var series: [UsageSeriesPoint] = []
    private(set) var peakTokens = 0
    private(set) var peakCost = 0.0
    private(set) var tokenComposition = UsageRanking.empty
    private var rankings: [UsageRanking.Dimension: (tokens: UsageRanking, cost: UsageRanking)] = [:]
    /// What each value counted, keyed as filters compare it (an empty name
    /// stays empty): tools by source id, models by display name, terminals
    /// and projects. For skins (#189); the panel's rankings above group by
    /// name, with 「未知」 for an empty one.
    private(set) var amountsByValue: [UsageRanking.Dimension: [String: UsageAmount]] = [:]

    init(buckets: [UsageBucket], dataRange: UsageQueryRange,
         filters: UsagePanelFilters = .init(), modelName: (String) -> String = { $0 },
         toolName: (String) -> String = { $0 },
         now: Date, calendar: Calendar = .current) {
        var grid = UsagePlotGrid(dataRange: dataRange, now: now, calendar: calendar)
        var amounts: [Date: UsageAmount] = [:]
        var groups: [UsageRanking.Dimension: [String: UsageAmount]] = [:]
        // The total and each slot add their costs in decimal: a total on a
        // midpoint ($1.45 from four buckets) must not read $1.4 in one order
        // and $1.5 in another, as binary sums can (#286).
        var slotCosts: [Date: Decimal] = [:]
        var totalCost: Decimal = 0
        for bucket in buckets {
            let model = modelName(bucket.model)
            guard filters.includes(bucket, modelName: model), let date = bucket.date,
                  let slot = grid.index(for: date) else { continue }
            let start = grid.slots[slot].start
            amounts[start, default: UsageAmount()].add(bucket)
            total.add(bucket)
            let cost = RecentUsageNumber.decimal(bucket.estimatedCost ?? 0)
            slotCosts[start, default: 0] += cost
            totalCost += cost
            let tool = toolName(bucket.source)
            let terminal = bucket.hostname
            groups[.model, default: [:]][model.isEmpty ? "未知" : model, default: .init()].add(bucket)
            groups[.tool, default: [:]][tool.isEmpty ? "未知" : tool, default: .init()].add(bucket)
            groups[.terminal, default: [:]][terminal.isEmpty ? "未知" : terminal, default: .init()].add(bucket)
            amountsByValue[.source, default: [:]][bucket.source, default: .init()].add(bucket)
            amountsByValue[.model, default: [:]][model, default: .init()].add(bucket)
            amountsByValue[.terminal, default: [:]][terminal, default: .init()].add(bucket)
            amountsByValue[.project, default: [:]][bucket.project, default: .init()].add(bucket)
        }
        total.cost = RecentUsageNumber.double(totalCost)
        for (start, cost) in slotCosts { amounts[start]?.cost = RecentUsageNumber.double(cost) }

        grid.trim(toFirstUsage: amounts.keys.min(), dataRange: dataRange)
        self.grid = grid
        guard !grid.slots.isEmpty else { return }
        // Always 缓存, 输入, 输出, whichever is largest.
        tokenComposition = UsageRanking(ordered: [("缓存", Double(total.cached)), ("输入", Double(total.input)),
                                                  ("输出", Double(total.output))])
        rankings = groups.mapValues { names in
            (tokens: UsageRanking(values: names.mapValues { Double($0.totalTokens) }),
             cost: UsageRanking(values: names.mapValues(\.cost)))
        }
        for slot in grid.slots {
            let amount = amounts[slot.start] ?? UsageAmount()
            series.append(UsageSeriesPoint(start: slot.start, end: slot.end, amount: amount))
            peakTokens = max(peakTokens, amount.totalTokens)
            peakCost = max(peakCost, amount.cost)
        }
    }

    func ranking(_ dimension: UsageRanking.Dimension, by metric: MetricMode) -> UsageRanking {
        guard let pair = rankings[dimension] else { return .empty }
        return metric == .cost ? pair.cost : pair.tokens
    }
}

/// The same interval boundaries drive every hero, including hourly or daily activity samples.
struct UsagePlotGrid {
    private(set) var slots: [DateInterval] = []
    /// The whole queried period up to `now`, kept when today's slots are
    /// trimmed to the first usage.
    let bounds: DateInterval
    let granularity: RecentUsageChart.SlotKind
    private let now: Date
    private let endExclusive: Date
    private let firstServerHour: Date

    init(dataRange: UsageQueryRange, now: Date, calendar: Calendar) {
        self.now = now
        let today = calendar.startOfDay(for: now)
        let start: Date
        let lastDay: Date
        let hourly: Bool
        switch dataRange {
        case .from(let from):
            start = from
            lastDay = calendar.startOfDay(for: from)
            hourly = true
        case .days(1):
            start = now.addingTimeInterval(-24 * 3600)
            lastDay = today
            hourly = true
        case .custom(let days, _):
            start = calendar.startOfDay(for: days.start)
            lastDay = calendar.startOfDay(for: days.end.addingTimeInterval(-1))
            hourly = start == lastDay
        case .days(let count):
            start = calendar.startOfDay(offsetBy: 1 - count, from: today)
            lastDay = today
            hourly = false
        }
        endExclusive = calendar.startOfDay(offsetBy: 1, from: lastDay)
        firstServerHour = Date(timeIntervalSince1970: floor(start.timeIntervalSince1970 / 3600) * 3600)

        let weekly = !hourly && calendar.startOfDay(offsetBy: 60, from: start) <= lastDay
        bounds = DateInterval(start: start, end: max(start, min(endExclusive, now)))
        granularity = hourly ? .hour : (weekly ? .week : .day)
        // A short *first* week ends on the same weekday as every subsequent week.
        let weekBoundary = calendar.component(.weekday, from: endExclusive)
        let firstWeekDays = (weekBoundary - calendar.component(.weekday, from: start) + 6) % 7 + 1
        var days = weekly ? firstWeekDays : 1
        var cursor = hourly ? firstServerHour : start
        while max(cursor, start) <= now && cursor < endExclusive {
            let next: Date
            if hourly {
                next = cursor.addingTimeInterval(3600)
            } else {
                next = calendar.startOfDay(offsetBy: days, from: cursor)
                days = weekly ? 7 : 1
            }
            slots.append(DateInterval(start: max(start, cursor), end: min(next, endExclusive, now)))
            cursor = next
        }
    }

    fileprivate mutating func trim(toFirstUsage first: Date?, dataRange: UsageQueryRange) {
        guard let first else { slots = []; return }
        if case .from = dataRange { slots.removeAll { $0.start < first } }
    }

    fileprivate func index(for date: Date) -> Int? {
        guard let first = slots.first, date <= now, date < endExclusive else { return nil }
        // A clipped UTC hour is labelled at its original start by the server.
        if date < first.start {
            return date == firstServerHour && first.start.timeIntervalSince(date) < 3600 ? slots.startIndex : nil
        }
        var low = slots.startIndex
        var high = slots.endIndex
        while low + 1 < high {
            let mid = low + (high - low) / 2
            if slots[mid].start <= date { low = mid } else { high = mid }
        }
        return low
    }

    /// One sum per visible slot, in chart order. Missing coverage stays nil, explicit zero stays zero.
    func sums(_ secondsByPeriodStart: [Date: Int]) -> [Int?] {
        var values = [Int?](repeating: nil, count: slots.count)
        for (date, seconds) in secondsByPeriodStart {
            guard let slot = index(for: date) else { continue }
            values[slot] = (values[slot] ?? 0) + seconds
        }
        return values
    }
}

private extension Calendar {
    /// A DST transition can move one day's start to 01:00. Find each day's actual start.
    func startOfDay(offsetBy days: Int, from date: Date) -> Date {
        startOfDay(for: self.date(byAdding: .day, value: days, to: date)!)
    }
}
