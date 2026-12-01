import Foundation
import Testing
@testable import VibeUsage

struct UsageBucketTests {
    // The same usage before and after cache writes were split out of input.
    private let responseJSON = """
    {
      "hasAnyData": true,
      "buckets": [
        {"source": "claude-code", "model": "test", "project": "p", "hostname": "h",
         "bucketStart": "2026-09-16T00:00:00Z", "inputTokens": 100,
         "cacheCreation5mTokens": 7, "cacheCreation1hTokens": 13,
         "outputTokens": 20, "reasoningOutputTokens": 5, "cachedInputTokens": 40, "totalTokens": 145},
        {"source": "claude-code", "model": "test", "project": "p", "hostname": "h",
         "bucketStart": "2026-09-15T00:00:00Z", "inputTokens": 120,
         "outputTokens": 20, "reasoningOutputTokens": 5, "cachedInputTokens": 40, "totalTokens": 145}
      ]
    }
    """

    @Test(arguments: [
        #"[{"source":"codex","project":"p","hostname":"h","firstMessageAt":"2026-09-16T00:00:00Z","lastMessageAt":"2026-09-16T00:01:00Z","durationSeconds":60,"activeSeconds":60,"messageCount":2,"userMessageCount":1}]"#,
        #"[{"source":"codex"}]"#,
    ])
    func usageResponseKeepsBucketsAndNamesRegardlessOfSessionFields(sessions: String) throws {
        let json = """
        {
          "hasAnyData": true,
          "buckets": [
            {"source": "codex", "model": "test", "project": "p", "hostname": "h",
             "bucketStart": "2026-09-16T00:00:00Z", "inputTokens": 10, "outputTokens": 2,
             "cachedInputTokens": 0, "reasoningOutputTokens": 0, "totalTokens": 12}
          ],
          "sessions": \(sessions),
          "names": {"sources": {"codex": "Codex"}, "models": {}, "modelFamilies": {}, "families": []}
        }
        """
        let response = try JSONDecoder().decode(UsageResponse.self, from: Data(json.utf8))
        #expect(response.hasAnyData)
        #expect(response.buckets.map(\.computedTotal) == [12])
        #expect(response.names?.sources == ["codex": "Codex"])
    }

    @Test @MainActor
    func panelAndMenuBarCountCacheWritesOnceAcrossBothBucketFormats() throws {
        let response = try JSONDecoder().decode(UsageResponse.self, from: Data(responseJSON.utf8))
        #expect(response.buckets.map(\.computedTotal) == [185, 185])

        let state = AppState(loadConfig: { nil })
        state.timeRange = .sevenDays
        state.buckets = response.buckets
        #expect(state.menuBarTokens == 370)
    }

    @Test
    func trendCountsCacheWritesAsInputAndOnlyReadsAsCached() throws {
        let response = try JSONDecoder().decode(UsageResponse.self, from: Data(responseJSON.utf8))
        for bucket in response.buckets {
            var bar = BarData(id: bucket.dayKey)
            bar.add(bucket)
            #expect(bar.input == 120)
            #expect(bar.output == 25)
            #expect(bar.cached == 40)
            #expect(bar.total == bucket.computedTotal)
        }
    }
}
