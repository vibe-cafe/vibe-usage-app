import AppKit

enum SkinAuthorGuide {
    /// The copy button needs only bundled text and this fictional snapshot.
    /// Keep an element in every array so the index includes nested fields.
    static var example: SkinData {
        let start = Date(timeIntervalSince1970: 1_735_689_600)
        let now = start.addingTimeInterval(1800)
        let period = SkinData.Period(id: "today", start: start, end: now, granularity: .hour)
        let tool = SkinData.Option(id: "codex", name: "Codex")
        let model = SkinData.Option(id: "虚构模型", name: "虚构模型")
        let terminal = SkinData.Option(id: "虚构电脑", name: "虚构电脑")
        let total = SkinData.Amount(costUsd: 12.5, tokens: 8400, input: 5000, output: 2400, cached: 1000)
        func rank(_ id: String, _ name: String) -> [SkinData.RankingRow] {
            [.init(id: id, name: name, costUsd: total.costUsd, tokens: total.tokens, costShare: 1, tokenShare: 1)]
        }
        let meter = SkinData.Meter(id: "5h", label: "5h", utilization: 18, resetsAt: now.addingTimeInterval(14400),
                                   windowSeconds: 18000, expectedUtilization: 20,
                                   breakdown: [.init(label: "示例分类", utilization: 18)])
        var modelMeter = meter
        modelMeter.id = "demo-model"
        modelMeter.label = model.name
        return SkinData(
            meta: .init(generatedAt: now, timezone: "UTC", appearance: .dark, quotaDisplayMode: .used,
                        cnyPerUsd: 7, appVersion: "1.0.0"),
            app: .init(updateAvailable: false, updateVersion: nil), account: .init(linked: true),
            sync: .init(state: .idle, lastSuccessAt: start),
            usage: .init(period: period, filters: .init(tools: [tool.id], models: [model.id], terminals: [terminal.id]),
                         options: .init(tools: [tool], models: [model], terminals: [terminal]), loading: false,
                         figures: .fresh, figuresPeriod: period, error: nil, total: total,
                         series: [.init(start: start, end: now, costUsd: total.costUsd, tokens: total.tokens,
                                        input: total.input, output: total.output, cached: total.cached)],
                         rankings: .init(tool: rank(tool.id, tool.name), model: rank(model.id, model.name),
                                         terminal: rank(terminal.id, terminal.name), project: rank("虚构项目", "虚构项目"))),
            activity: .init(loading: false, available: true, activeSeconds: 600, workSeconds: 900, parallel: 1.5,
                            since: start, series: [.init(start: start, end: now, activeSeconds: 600, workSeconds: 900)]),
            quota: [.init(provider: "claude-code", name: "Claude Code", plan: "示例套餐",
                          read: .init(state: .normal, reason: nil, refreshing: false, source: .live,
                                      fetchedAt: now, dataAsOf: now), alert: .init(tone: .neutral, comment: "进度正常"),
                          tightestMeterId: meter.id, meters: [meter], modelMeters: [modelMeter],
                          extraUsage: .init(enabled: true, spend: 3, limit: 20, utilization: 15))]
        )
    }

    @MainActor
    static func copy(write: (NSPasteboardItem) -> Bool = { item in
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.writeObjects([item])
    }) -> Bool {
        let item = NSPasteboardItem()
        guard let text = try? text(), item.setString(text, forType: .string) else { return false }
        return write(item)
    }

    private static func text() throws -> String {
        func resource(_ name: String) throws -> String {
            guard let url = Bundle.appResources.url(forResource: name, withExtension: "md") else {
                throw CocoaError(.fileNoSuchFile)
            }
            return try String(contentsOf: url, encoding: .utf8)
        }
        let payload = try SkinInterface.current.json(example)
        let root = try JSONSerialization.jsonObject(with: payload)
        let pretty = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return try resource("SkinAuthorGuide.zh-CN")
            .replacingOccurrences(of: "{{fields}}", with: fieldRows(root, path: "vibeUsage").joined(separator: "\n"))
            .replacingOccurrences(of: "{{snapshot}}", with: String(decoding: pretty, as: UTF8.self))
            .replacingOccurrences(of: "{{contract}}", with: resource("SKIN_DATA_INTERFACE.zh-CN").trimmingCharacters(in: .newlines))
    }

    private static func fieldRows(_ value: Any, path: String) -> [String] {
        guard let object = value as? [String: Any] else { return [] }
        let keys = object.keys.sorted()
        let columns = keys.map { object[$0] is [Any] ? "`\($0)[]`" : "`\($0)`" }
        var rows = ["| `\(path)` | " + columns.joined(separator: "、") + " |"]
        for key in keys {
            if let array = object[key] as? [Any] {
                if let first = array.first { rows += fieldRows(first, path: path + "." + key + "[]") }
            } else if let child = object[key] {
                rows += fieldRows(child, path: path + "." + key)
            }
        }
        return rows
    }
}
