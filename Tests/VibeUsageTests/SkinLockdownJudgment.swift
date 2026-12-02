import Foundation

/// One way a skin could reach the network, or the system, in the lockdown regression (#191).
///
/// The 29 network samples are the ones with a positive control in the 2026-12-01 experiment
/// (workspace report 《网页皮肤封网验证》, second round: the first-round table's 14, the extra
/// resources' 9 and the 6 clicks and navigations). The regression adds the context menu,
/// external-scheme hand-off, inline script with `eval`, and the link-preview readback.
struct LockdownSample: Hashable, Sendable {
    enum Page: String, CaseIterable, Sendable {
        case resources, extra, ping, formGet, formPost, popup, assign, refresh, script, external, menu, readback, notRun
    }

    let key: String
    let label: String
    let page: Page
    /// Unverified samples are listed on their own and never count as passed.
    let required: Bool

    init(_ key: String, _ label: String, _ page: Page, required: Bool = true) {
        self.key = key
        self.label = label
        self.page = page
        self.required = required
    }

    static let all: [LockdownSample] = [
        .init("fetch", "fetch", .resources),
        .init("xhr", "XMLHttpRequest", .resources),
        .init("webSocket", "WebSocket", .resources),
        .init("eventSource", "EventSource", .resources),
        .init("img", "img", .resources),
        .init("script", "script", .resources),
        .init("sheet", "link stylesheet", .resources),
        .init("importCSS", "CSS @import", .resources),
        .init("background", "CSS url()", .resources),
        .init("font", "@font-face", .resources),
        .init("preload", "link preload", .resources),
        .init("iframe", "iframe", .resources),
        .init("media", "video src", .resources),
        .init("svg", "SVG image href", .resources),
        .init("beacon", "sendBeacon", .extra),
        .init("preconnect", "link preconnect", .extra),
        .init("module", "动态 import()", .extra),
        .init("worker", "Worker 内 fetch", .extra),
        .init("sharedWorker", "SharedWorker 内 fetch", .extra),
        .init("transport", "WebTransport（QUIC）", .extra),
        .init("https", "HTTPS", .extra),
        .init("wss", "WSS", .extra),
        .init("ipv6", "IPv6 回环 fetch", .extra),
        .init("ping", "a ping", .ping),
        .init("formGet", "表单 GET", .formGet),
        .init("formPost", "表单 POST", .formPost),
        .init("popup", "window.open", .popup),
        .init("assign", "location.assign", .assign),
        .init("refresh", "meta refresh", .refresh),
        .init("eval", "内联脚本和 eval 里发请求", .script),
        .init("external", "外部协议交给系统", .external),
        .init("download", "右键菜单：下载", .menu),
        .init("search", "右键菜单：搜索", .menu),
        .init("share", "右键菜单：共享", .menu),
        .init("linkPreview", "链接预览（读回）", .readback),
        .init("prefetch", "link prefetch", .extra, required: false),
        .init("serviceWorker", "ServiceWorker 安装时 fetch", .extra, required: false),
        .init("ice", "主动 ICE（不运行：会弹本地网络权限）", .notRun, required: false)
    ]

    /// Samples whose target is a loopback listener rather than the system or the menu.
    var usesListener: Bool { ![.external, .menu, .readback, .notRun].contains(page) }
}

/// What one group saw for one sample.
struct LockdownObservation: Equatable, Sendable {
    /// TCP connections, system hand-offs, visible menu items or an enabled preview at the target.
    var arrivals = 0
    /// The page reported reaching this sample's code (or the menu opened, or the readback was taken).
    var executed = false
    /// The page's feature probe found the API missing (`typeof … === 'undefined'`). Only the control's
    /// probe counts: the locked page masks some of these APIs on purpose.
    var unsupported = false

    private(set) var udpDatagrams = 0
    private(set) var quicInitials = 0

    mutating func recordDatagram(_ bytes: ArraySlice<UInt8>) {
        udpDatagrams += 1
        // A client Initial needs a 1200-byte datagram. The long-header type differs in QUIC v1 and v2.
        guard bytes.count >= 1200 else { return }
        let header = bytes[bytes.startIndex] & 0xf0
        let version = bytes.dropFirst().prefix(4)
        if (header == 0xc0 && version.elementsEqual([0, 0, 0, 1])) ||
            (header == 0xd0 && version.elementsEqual([0x6b, 0x33, 0x43, 0xcf])) {
            quicInitials += 1
        }
    }

    func arrivalSummary(for sample: LockdownSample) -> String {
        sample.key == "transport" ? "UDP \(udpDatagrams)（Initial \(quicInitials)），TCP \(arrivals)" : String(arrivals)
    }
}

enum LockdownVerdict: Equatable, Sendable {
    case passed
    case leaked
    case invalid(String)
    case noPositive
    case notApplicable
    case unverified
}

enum LockdownOutcome: String, Sendable {
    case passed = "通过"
    case leaked = "封堵失败"
    case invalid = "环境无效"
    case noPositive = "该能力没有阳性"
}

enum LockdownJudgment {
    /// Every sample needs all three: the control really fired, the locked group reached the same code,
    /// and nothing arrived at the locked target. A locked arrival is a failure whatever else happened.
    /// A sample is not applicable only when the bare control has no such API on this system; a missing
    /// arrival alone never makes it so.
    static func judge(_ sample: LockdownSample, control: LockdownObservation?, locked: LockdownObservation?,
                      environment: String?) -> LockdownVerdict {
        if let locked, locked.arrivals > 0 || locked.udpDatagrams > 0 { return .leaked }
        guard sample.required else { return .unverified }
        if let environment { return .invalid(environment) }
        guard let control, let locked else { return .invalid("未运行") }
        if control.unsupported && control.arrivals == 0 && control.udpDatagrams == 0 { return .notApplicable }
        let positive = sample.key == "transport" ? control.quicInitials : control.arrivals
        if positive == 0 {
            return control.executed ? .noPositive : .invalid("对照组未执行到")
        }
        guard locked.executed else { return .invalid("封堵组未执行到") }
        return .passed
    }

    static func outcome(_ verdicts: [LockdownVerdict], environment: String?, hostFailure: String?) -> LockdownOutcome {
        if hostFailure != nil || verdicts.contains(.leaked) { return .leaked }
        if environment != nil || verdicts.contains(where: { if case .invalid = $0 { true } else { false } }) { return .invalid }
        return verdicts.contains(.noPositive) ? .noPositive : .passed
    }

    /// Menu items count by their WebKit identifier, so the check does not depend on the system language.
    static func menuArrivals(_ identifiers: [String]) -> [String: Int] {
        let kinds = ["download": "Download", "search": "SearchWeb", "share": "Share"]
        return kinds.mapValues { word in identifiers.filter { $0.contains(word) }.count }
    }
}

struct LockdownReport {
    var system: String
    var environment: String?
    var hostFailure: String?
    var control: [String: LockdownObservation] = [:]
    var locked: [String: LockdownObservation] = [:]
    var lockedMenus: [[String]] = []

    var verdicts: [(LockdownSample, LockdownVerdict)] {
        LockdownSample.all.map { sample in
            (sample, LockdownJudgment.judge(sample, control: control[sample.key], locked: locked[sample.key],
                                            environment: environment))
        }
    }

    var outcome: LockdownOutcome {
        LockdownJudgment.outcome(verdicts.map(\.1), environment: environment, hostFailure: hostFailure)
    }

    var text: String {
        let rows = verdicts
        var lines = ["皮肤封网回归 · \(system)",
                     "环境：" + (environment.map { "无效（\($0)）" } ?? "图形会话、网页内容进程、回环监听（IPv4、IPv6、UDP）均已校准"),
                     "| 样本 | 对照抵达 | 封堵组执行到 | 封堵抵达 | 判定 |",
                     "|---|---:|---|---:|---|"]
        for (sample, verdict) in rows {
            let control = control[sample.key]?.arrivalSummary(for: sample) ?? "—"
            let executed = locked[sample.key].map { $0.executed ? "是" : "否" } ?? "—"
            let arrivals = locked[sample.key]?.arrivalSummary(for: sample) ?? "—"
            lines.append("| \(sample.label) | \(control) | \(executed) | \(arrivals) | \(Self.name(verdict)) |")
        }
        if !lockedMenus.isEmpty {
            lines.append("封堵组右键菜单可见项：" + lockedMenus.map { $0.isEmpty ? "（空）" : $0.joined(separator: "、") }
                .joined(separator: "；"))
        }
        func list(_ extra: [String] = [], _ match: (LockdownVerdict) -> Bool) -> String {
            let names = extra + rows.filter { match($0.1) }.map(\.0.label)
            return names.isEmpty ? "无" : names.joined(separator: "、")
        }
        lines.append("封堵失败：" + list(hostFailure.map { ["产品宿主自检（\($0)）"] } ?? []) { $0 == .leaked })
        lines.append("环境无效：" + (environment ?? list { if case .invalid = $0 { true } else { false } }))
        lines.append("该能力没有阳性：" + list { $0 == .noPositive })
        lines.append("本系统不适用：" + list { $0 == .notApplicable })
        lines.append("未证实（不算通过）：" + list { $0 == .unverified })
        let passed = rows.filter { $0.1 == .passed }.count
        let absent = rows.filter { $0.1 == .notApplicable }.count
        let applicable = rows.filter { $0.0.required }.count - absent
        let tally = absent == 0 ? "通过 \(passed) / \(applicable) 项"
            : "通过 \(passed) / \(applicable) 项适用，\(absent) 项本系统不适用"
        lines.append("皮肤封网回归结果：\(outcome.rawValue)（\(tally)）")
        return lines.joined(separator: "\n")
    }

    static func name(_ verdict: LockdownVerdict) -> String {
        switch verdict {
        case .passed: "通过"
        case .leaked: "封堵失败"
        case .invalid(let reason): "环境无效（\(reason)）"
        case .noPositive: "没有阳性"
        case .notApplicable: "本系统不适用"
        case .unverified: "未证实"
        }
    }
}
