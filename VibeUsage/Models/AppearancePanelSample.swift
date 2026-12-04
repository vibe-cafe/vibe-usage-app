import Foundation

/// Fictional readings for Settings. All windows and hourly buckets are relative
/// to one instant so neither palette can age out a reading from the example.
struct AppearancePanelSample {
    let now: Date
    let quotas: [ProviderRateLimit]
    let buckets: [UsageBucket]
    let activity: ActivityReport

    init(now: Date) {
        self.now = now
        func window(_ used: Double, hours: Double, remaining: Double) -> RateLimitWindow {
            RateLimitWindow(utilization: used, resetsAt: now.addingTimeInterval(remaining * 3600),
                            windowDuration: hours * 3600)
        }
        quotas = [
            ProviderRateLimit(provider: .claudeCode, fiveHour: window(64, hours: 5, remaining: 3),
                              sevenDay: window(69, hours: 168, remaining: 64), planLabel: "Max", status: .ok),
            ProviderRateLimit(provider: .codex, fiveHour: window(88, hours: 5, remaining: 3),
                              sevenDay: window(21, hours: 168, remaining: 88), planLabel: "Plus",
                              status: .ok, resetCreditsCount: 2),
            ProviderRateLimit(provider: .cursor, meters: [
                RateLimitMeter(id: "month", label: "mo", window: window(59, hours: 720, remaining: 300))
            ], status: .ok),
            ProviderRateLimit(provider: .grok, sevenDay: window(12, hours: 168, remaining: 105), status: .ok)
        ]

        let hour = Calendar.current.dateInterval(of: .hour, for: now)?.start ?? now
        let weights = [1, 3, 2, 5, 4, 2, 3] // 20 shares of the same daily total.
        buckets = weights.enumerated().map { index, weight in
            let start = hour.addingTimeInterval(TimeInterval(index + 1 - weights.count) * 3600)
            return UsageBucket(source: "codex", model: "Example", project: "Demo", hostname: "Mac",
                               bucketStart: start.formatted(.iso8601), inputTokens: weight * 120_000,
                               outputTokens: weight * 45_000, cacheCreation5mTokens: nil, cacheCreation1hTokens: nil,
                               cachedInputTokens: weight * 3_375_000, reasoningOutputTokens: 0,
                               totalTokens: weight * 3_540_000, estimatedCost: Double(weight) * 44.5 / 20)
        }
        let start = now.addingTimeInterval(-86400)
        let periods = zip(buckets, weights).map { bucket, weight in
            UsageActivity.Period(periodStart: bucket.bucketStart, activeSeconds: weight * 666, workSeconds: weight * 666)
        }
        activity = ActivityReport(UsageActivity(activeSeconds: 13320, workSeconds: 13320, parallel: 1,
                                                series: periods, firstBucketStart: start.formatted(.iso8601)),
                                  rangeStart: start, hourly: true, coverageEnd: now)
    }
}
