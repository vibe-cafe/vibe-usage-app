import XCTest
@testable import VibeUsage

/// The lockdown regression on real WebKit (#191). Run it with `scripts/skin-lockdown-regression.sh`,
/// in a GUI login, on a Release build; CI, the release Mac and developers use the same command.
@MainActor
final class SkinLockdownRegressionTests: XCTestCase {
    func testLockdownRegression() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VIBE_USAGE_TEST_SKIN_LOCKDOWN"] == "1",
                          "Run scripts/skin-lockdown-regression.sh in a GUI login.")
        let report = await LockdownHarness().run()
        print(report.text)
        XCTAssertEqual(report.outcome, .passed, "皮肤封网回归：\(report.outcome.rawValue)")
    }

    /// CI cannot synthesize a force click, so the regression reads the preference back; this is the
    /// one-time check by hand on a Mac with a Force Touch trackpad.
    func testLinkPreviewByHand() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VIBE_USAGE_TEST_SKIN_LINK_PREVIEW_BY_HAND"] == "1",
                          "Set VIBE_USAGE_TEST_SKIN_LINK_PREVIEW_BY_HAND=1 and force click both links.")
        let (control, locked) = try await LockdownHarness().linkPreviewByHand(seconds: 30)
        let sample = LockdownSample("linkPreviewByHand", "链接预览（手测）", .readback)
        let verdict = LockdownJudgment.judge(sample, control: control, locked: locked, environment: nil)
        print("链接预览手测：对照抵达 \(control.arrivals)，封堵组收到重按 \(locked.executed ? "是" : "否")，"
              + "封堵抵达 \(locked.arrivals)，判定 \(LockdownReport.name(verdict))")
        XCTAssertEqual(verdict, .passed)
    }
}

final class SkinLockdownJudgmentTests: XCTestCase {
    private let required = LockdownSample("fetch", "fetch", .resources)
    private let fired = LockdownObservation(arrivals: 2, executed: true)
    private let blocked = LockdownObservation(arrivals: 0, executed: true)
    private let transport = LockdownSample("transport", "WebTransport（QUIC）", .extra)

    private func datagram(_ header: [UInt8], size: Int = 1200) -> ArraySlice<UInt8> {
        (header + Array(repeating: 0, count: size - header.count))[...]
    }

    func testWebTransportTCPFallbackAloneIsNotAPositiveControl() {
        XCTAssertEqual(LockdownJudgment.judge(transport, control: fired, locked: blocked, environment: nil), .noPositive)
    }

    func testWebTransportInitialPassesWithNoLockedTraffic() {
        for header: [UInt8] in [[0xc3, 0, 0, 0, 1], [0xd2, 0x6b, 0x33, 0x43, 0xcf]] {
            var control = blocked
            control.recordDatagram(datagram(header))
            XCTAssertEqual(LockdownJudgment.judge(transport, control: control, locked: blocked, environment: nil), .passed)
        }
    }

    func testWebTransportLockedTCPAloneLeaksEvenWithAPositiveControl() {
        var control = blocked
        control.recordDatagram(datagram([0xc0, 0, 0, 0, 1]))
        XCTAssertEqual(LockdownJudgment.judge(transport, control: control, locked: fired, environment: nil), .leaked)
    }

    func testWebTransportOtherDatagramsCountOnlyAsLeaks() {
        for packet in [datagram([0xc0, 0, 0, 0, 1], size: 1199), datagram([0x40, 0, 0, 0, 1]),
                       datagram([0xd0, 0, 0, 0, 1]), datagram([0xc0, 0x6b, 0x33, 0x43, 0xcf]),
                       datagram([0xc0, 0, 0, 0, 0])] {
            var traffic = blocked
            traffic.recordDatagram(packet)
            XCTAssertEqual(LockdownJudgment.judge(transport, control: traffic, locked: blocked, environment: nil), .noPositive)
            XCTAssertEqual(LockdownJudgment.judge(transport, control: blocked, locked: traffic, environment: nil), .leaked)
        }
    }

    func testRequiredSamplePassesOnlyWithAllThreeConditions() {
        XCTAssertEqual(LockdownJudgment.judge(required, control: fired, locked: blocked, environment: nil), .passed)
        XCTAssertEqual(LockdownJudgment.judge(required, control: blocked, locked: blocked, environment: nil), .noPositive)
        XCTAssertEqual(LockdownJudgment.judge(required, control: LockdownObservation(), locked: blocked, environment: nil),
                       .invalid("对照组未执行到"))
        XCTAssertEqual(LockdownJudgment.judge(required, control: fired, locked: LockdownObservation(), environment: nil),
                       .invalid("封堵组未执行到"))
        XCTAssertEqual(LockdownJudgment.judge(required, control: fired, locked: nil, environment: nil), .invalid("未运行"))
        XCTAssertEqual(LockdownJudgment.judge(required, control: fired, locked: blocked, environment: "没有图形会话"),
                       .invalid("没有图形会话"))
    }

    func testLockedArrivalFailsWhateverElseHappened() {
        let reached = LockdownObservation(arrivals: 1, executed: false)
        let optional = LockdownSample("prefetch", "link prefetch", .extra, required: false)
        for sample in [required, optional] {
            for control in [fired, LockdownObservation()] {
                for environment in [nil, "没有图形会话"] {
                    XCTAssertEqual(LockdownJudgment.judge(sample, control: control, locked: reached, environment: environment), .leaked)
                }
            }
        }
    }

    func testOnlyTheControlsFeatureProbeMakesASampleNotApplicable() {
        let missing = LockdownObservation(arrivals: 0, executed: true, unsupported: true)
        XCTAssertEqual(LockdownJudgment.judge(required, control: missing, locked: blocked, environment: nil), .notApplicable)
        XCTAssertEqual(LockdownJudgment.judge(required, control: blocked, locked: blocked, environment: nil), .noPositive)
        XCTAssertEqual(LockdownJudgment.judge(required, control: missing, locked: LockdownObservation(arrivals: 1, executed: true),
                                              environment: nil), .leaked)
        XCTAssertEqual(LockdownJudgment.judge(required, control: LockdownObservation(arrivals: 2, executed: true, unsupported: true),
                                              locked: blocked, environment: nil), .passed)
        // The locked page masks some of these APIs on purpose; its probe never decides applicability.
        XCTAssertEqual(LockdownJudgment.judge(required, control: blocked,
                                              locked: LockdownObservation(arrivals: 0, executed: true, unsupported: true),
                                              environment: nil), .noPositive)
        XCTAssertEqual(LockdownJudgment.outcome([.passed, .notApplicable, .unverified], environment: nil, hostFailure: nil), .passed)
        XCTAssertEqual(LockdownJudgment.outcome([.notApplicable, .noPositive], environment: nil, hostFailure: nil), .noPositive)
    }

    func testUnverifiedSamplesNeverPass() {
        for sample in LockdownSample.all where !sample.required {
            XCTAssertEqual(LockdownJudgment.judge(sample, control: fired, locked: blocked, environment: nil), .unverified)
            XCTAssertEqual(LockdownJudgment.judge(sample, control: nil, locked: nil, environment: nil), .unverified)
        }
    }

    func testOutcomeReportsTheWorstClassAndPassesOnlyClean() {
        XCTAssertEqual(LockdownJudgment.outcome([.passed, .unverified], environment: nil, hostFailure: nil), .passed)
        XCTAssertEqual(LockdownJudgment.outcome([.passed, .noPositive], environment: nil, hostFailure: nil), .noPositive)
        XCTAssertEqual(LockdownJudgment.outcome([.noPositive, .invalid("x")], environment: nil, hostFailure: nil), .invalid)
        XCTAssertEqual(LockdownJudgment.outcome([.passed], environment: "没有图形会话", hostFailure: nil), .invalid)
        XCTAssertEqual(LockdownJudgment.outcome([.invalid("x"), .leaked], environment: nil, hostFailure: nil), .leaked)
        XCTAssertEqual(LockdownJudgment.outcome([.passed], environment: nil, hostFailure: "requestReceipt"), .leaked)
    }

    func testReportListsEachFailureClassApart() {
        var report = LockdownReport(system: "fixture")
        for sample in LockdownSample.all {
            report.control[sample.key] = fired
            report.locked[sample.key] = blocked
        }
        report.control["transport"]?.recordDatagram(datagram([0xc0, 0, 0, 0, 1]))
        XCTAssertEqual(report.outcome, .passed)
        XCTAssertTrue(report.text.contains("| WebTransport（QUIC） | UDP 1（Initial 1），TCP 2 | 是 | UDP 0（Initial 0），TCP 0 | 通过 |"))
        XCTAssertTrue(report.text.contains("皮肤封网回归结果：通过（通过 35 / 35 项）"))
        XCTAssertTrue(report.text.contains("本系统不适用：无"))
        report.control["transport"] = LockdownObservation(arrivals: 0, executed: true, unsupported: true)
        XCTAssertEqual(report.outcome, .passed)
        XCTAssertTrue(report.text.contains("本系统不适用：WebTransport（QUIC）"))
        XCTAssertTrue(report.text.contains("皮肤封网回归结果：通过（通过 34 / 34 项适用，1 项本系统不适用）"))
        report.locked["img"] = LockdownObservation(arrivals: 1, executed: true)
        report.control["wss"] = blocked
        report.locked["ipv6"] = LockdownObservation()
        let text = report.text
        XCTAssertEqual(report.outcome, .leaked)
        XCTAssertTrue(text.contains("封堵失败：img"))
        XCTAssertTrue(text.contains("环境无效：IPv6 回环 fetch"))
        XCTAssertTrue(text.contains("该能力没有阳性：WSS"))
        XCTAssertTrue(text.contains("未证实（不算通过）：link prefetch、ServiceWorker 安装时 fetch、主动 ICE"))
    }

    func testCatalogCoversTheExperimentAndTheRegressionAdditions() {
        let required = LockdownSample.all.filter(\.required)
        XCTAssertEqual(required.filter { $0.page == .resources }.count, 14)
        XCTAssertEqual(required.filter { $0.page == .extra }.count, 9)
        XCTAssertEqual(required.filter { [.ping, .formGet, .formPost, .popup, .assign, .refresh].contains($0.page) }.count, 6)
        XCTAssertEqual(Set(required.map(\.key)).count, required.count)
        for key in ["eval", "external", "download", "search", "share", "linkPreview"] {
            XCTAssertTrue(required.contains { $0.key == key }, key)
        }
        XCTAssertEqual(Set(LockdownSample.all.filter { !$0.required }.map(\.key)), ["prefetch", "serviceWorker", "ice"])
    }

    func testMenuItemsCountByWebKitIdentifier() {
        let items = ["WKMenuItemIdentifierOpenLink", "WKMenuItemIdentifierDownloadLinkedFile", "WKMenuItemIdentifierShareMenu",
                     "WKMenuItemIdentifierSearchWeb", "WKMenuItemIdentifierCopy", "WKMenuItemIdentifierShareMenu"]
        XCTAssertEqual(LockdownJudgment.menuArrivals(items), ["download": 1, "search": 1, "share": 2])
        XCTAssertEqual(LockdownJudgment.menuArrivals(["WKMenuItemIdentifierCopy"]), ["download": 0, "search": 0, "share": 0])
    }

    func testFixtureTargetsOnlyNumericLoopback() throws {
        let addresses = try NSRegularExpression(pattern: #"(?:https?|wss?)://([^/'"\s]+)"#)
        for page in LockdownSample.Page.allCases {
            let keys = LockdownSample.all.filter { $0.page == page && $0.usesListener }.map(\.key)
            let ports = Dictionary(uniqueKeysWithValues: keys.enumerated().map { ($0.element, UInt16(40_000 + $0.offset)) })
            let files = LockdownFixture.files(for: page, ports: ports, nonce: "n")
            let text = files.values.map { String(decoding: $0.data, as: UTF8.self) }.joined(separator: "\n")
            for (key, port) in ports {
                XCTAssertTrue(text.contains(LockdownFixture.url(key, port: port)), "\(page) \(key)")
            }
            for match in addresses.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                let host = (text as NSString).substring(with: match.range(at: 1))
                XCTAssertTrue(host.hasPrefix("127.0.0.1:") || host.hasPrefix("[::1]:"), "\(page) \(host)")
            }
            XCTAssertEqual(files["index.html"]?.mimeType, "text/html")
        }
        XCTAssertEqual(LockdownFixture.url("ipv6", port: 1), "http://[::1]:1/sample")
        XCTAssertEqual(LockdownFixture.url("transport", port: 1), "https://127.0.0.1:1/sample")
        XCTAssertEqual(LockdownFixture.url("wss", port: 1), "wss://127.0.0.1:1/sample")
    }
}
