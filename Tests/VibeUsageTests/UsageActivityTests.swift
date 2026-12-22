import Foundation
import Testing
@testable import VibeUsage

@MainActor
func waitForDashboard(sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(30)
    while !condition() && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(1))
    }
    try #require(condition(), "Timed out waiting for the dashboard", sourceLocation: sourceLocation)
}

private final class ActivityProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let isActivity = url.path == "/team/api/usage/activity"
        #expect(url.host == "example.test" && (isActivity || url.path == "/team/api/usage"))
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        let parameters = Dictionary(grouping: items, by: \.name).mapValues { $0.compactMap(\.value).sorted() }
        if let from = request.value(forHTTPHeaderField: "Fixture-From"),
           let to = request.value(forHTTPHeaderField: "Fixture-To"),
           let zone = request.value(forHTTPHeaderField: "Fixture-Zone") {
            var expected = ["from": [from], "to": [to], "tz": [zone]]
            if isActivity { expected["granularity"] = ["day"] }
            #expect(parameters == expected)
        } else {
            #expect(isActivity)
            #expect(parameters == [
                "days": ["1"], "tz": [TimeZone.current.identifier], "granularity": ["hour"],
                "source": ["codex", "cursor"], "project": ["测试 & C++"], "hostname": ["Mac"],
            ])
            #expect(url.absoluteString.contains("C%2B%2B"))
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: nil, headerFields: nil
        )!, cacheStoragePolicy: .notAllowed)
        let body = isActivity
            ? #"{"activeSeconds":60,"workSeconds":90,"parallel":1.5,"series":[{"periodStart":"2026-11-25T00:00:00.000Z","activeSeconds":60,"workSeconds":90}],"firstBucketStart":"2026-11-24T00:30:00.000Z"}"#
            : #"{"buckets":[],"hasAnyData":false}"#
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

struct UsageActivityTests {
    @Test func summaryAndTrendDistinguishMissingHistoryFromIdleTime() throws {
        let start = try #require(Formatters.dateFromISO8601("2026-11-25T00:00:00Z"))
        let first = "2026-11-25T03:30:00.000Z"
        let period = UsageActivity.Period(periodStart: "2026-11-25T03:00:00.000Z", activeSeconds: 40, workSeconds: 70)
        func report(first: String?, periods: [UsageActivity.Period]) -> ActivityReport {
            ActivityReport(UsageActivity(activeSeconds: periods.isEmpty ? 0 : 40, workSeconds: periods.isEmpty ? 0 : 70,
                                         parallel: periods.isEmpty ? nil : 1.8, series: periods, firstBucketStart: first),
                           rangeStart: start, hourly: true, timeZone: .gmt)
        }
        let full = report(first: "2026-11-24T20:00:00Z", periods: [period])
        #expect(full.summary?.activeText == "40s")
        #expect(full.summary?.workText == "AI 工时 1m")
        #expect(full.summary?.parallelText == "平均并行 1.8 个 AI")
        #expect(full.summaryHelp == "AI 工时 1m · 平均并行 1.8 个 AI")

        let partial = report(first: first, periods: [period])
        #expect(partial.summary == full.summary)
        #expect(partial.summaryHelp == "AI 工时 1m · 平均并行 1.8 个 AI · 2026-11-25 之前的记录无法重算")
        #expect(partial.time(in: "2026-11-25T02") == nil)
        #expect(partial.time(in: "2026-11-25T03") == full.summary)
        #expect(partial.time(in: "2026-11-25T03")?.chartWorkText == "AI 工时: 1m")
        #expect(partial.time(in: "2026-11-25T04")?.activeText == "0s")
        #expect(partial.time(in: "2026-11-25T04")?.chartWorkText == nil)
        #expect(partial.time(in: "2026-11-25T04")?.parallelText == nil)

        for missing in [report(first: nil, periods: []), report(first: first, periods: [])] {
            #expect(missing.summary == nil)
            #expect(missing.summaryHelp == "更新后显示")
        }
        let idle = report(first: "2026-11-24T20:00:00Z", periods: [])
        #expect(idle.summary?.activeText == "0s")
        #expect(idle.summary?.workText == "AI 工时 0s")
        #expect(idle.summary?.parallelText == nil)
        #expect(idle.summaryHelp.isEmpty)
    }

    /// A refresh that failed keeps the older report (#313): the hour that
    /// began after that report was read is unknown, not idle.
    @Test func aPeriodThatBeganAfterTheReadIsUnknownNotIdle() throws {
        func at(_ iso: String) throws -> Date { try #require(Formatters.dateFromISO8601(iso)) }
        let response = UsageActivity(activeSeconds: 40, workSeconds: 70, parallel: 1.8, series: [
            .init(periodStart: "2026-11-25T03:00:00.000Z", activeSeconds: 40, workSeconds: 70),
        ], firstBucketStart: "2026-11-24T20:00:00Z")
        let report = ActivityReport(response, rangeStart: try at("2026-11-25T00:00:00Z"), hourly: true,
                                    coverageEnd: try at("2026-11-25T04:30:00Z"), timeZone: .gmt)
        #expect(report.time(in: "2026-11-25T03", startingAt: try at("2026-11-25T03:00:00Z"))?.activeText == "40s")
        #expect(report.time(in: "2026-11-25T04", startingAt: try at("2026-11-25T04:00:00Z"))?.activeText == "0s")
        #expect(report.time(in: "2026-11-25T05", startingAt: try at("2026-11-25T05:00:00Z")) == nil)
    }

    @Test func dailyActivityBelongsToLocalMidnight() throws {
        let date = "2026-11-24T16:00:00.000Z"
        let response = UsageActivity(activeSeconds: 3600, workSeconds: 5400, parallel: 1.5, series: [
            .init(periodStart: date, activeSeconds: 3600, workSeconds: 5400),
        ], firstBucketStart: date)
        let report = ActivityReport(response, rangeStart: .distantPast, hourly: false,
                                    timeZone: try #require(TimeZone(identifier: "Asia/Singapore")))
        #expect(report.time(in: "2026-11-24") == nil)
        #expect(report.time(in: "2026-11-25")?.activeText == "1h")
        #expect(report.time(in: "2026-11-25")?.workText == "AI 工时 1h 30m")
        #expect(report.summaryHelp == "AI 工时 1h 30m · 平均并行 1.5 个 AI · 2026-11-25 之前的记录无法重算")
    }

    @Test func filteredRequestReadsModelTimeFromConfiguredServer() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ActivityProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = APIClient(server: UsageServer("https://example.test/team/"), apiKey: "fixture", session: session)
        let filters = FilterState(sources: ["cursor", "codex"], models: ["ignored"],
                                  projects: ["测试 & C++"], hostnames: ["Mac"])
        let result = try await client.fetchActivity(range: .days(1), filters: filters)
        #expect(result.activeSeconds == 60)
        #expect(result.workSeconds == 90)
        #expect(result.parallel == 1.5)
        #expect(result.series.first?.periodStart == "2026-11-25T00:00:00.000Z")
    }

    @Test(arguments: [
        ("Asia/Shanghai", "2026-11-03", "2026-11-03", "2026-11-02T16:00:00.000Z", "2026-11-03T15:59:59.999Z"),
        ("America/New_York", "2026-11-03", "2026-11-03", "2026-11-03T05:00:00.000Z", "2026-11-04T04:59:59.999Z"),
        ("America/New_York", "2026-11-01", "2026-11-01", "2026-11-01T04:00:00.000Z", "2026-11-02T04:59:59.999Z"),
        ("Asia/Shanghai", "2026-11-03", "2026-11-18", "2026-11-02T16:00:00.000Z", "2026-11-18T15:59:59.999Z"),
    ])
    func customDatesCoverWholeLocalDaysForUsageAndActivity(
        zone: String, firstDay: String, lastDay: String, expectedFrom: String, expectedTo: String
    ) async throws {
        let picker = DateFormatter()
        picker.locale = Locale(identifier: "en_US_POSIX")
        let timeZone = try #require(TimeZone(identifier: zone))
        picker.timeZone = timeZone
        picker.dateFormat = "yyyy-MM-dd"
        let range = UsageQueryRange.custom(from: try #require(picker.date(from: firstDay)),
                                           to: try #require(picker.date(from: lastDay)), timeZone: timeZone)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ActivityProtocol.self]
        config.httpAdditionalHeaders = ["Fixture-From": expectedFrom, "Fixture-To": expectedTo, "Fixture-Zone": zone]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = APIClient(server: UsageServer("https://example.test/team/"), apiKey: "fixture", session: session)
        _ = try await client.fetchUsage(range: range)
        _ = try await client.fetchActivity(range: range, filters: FilterState())
        #expect(range.start(at: .now) == Formatters.dateFromISO8601(expectedFrom))
    }
}
