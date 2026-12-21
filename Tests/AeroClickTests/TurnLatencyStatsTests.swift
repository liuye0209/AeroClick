import Foundation
import Testing
@testable import AeroClick

struct TurnLatencyStatsTests {
    @Test func percentilesAndOutliers() {
        #expect(TurnLatencyStats.percentile([], 0.95) == nil)
        #expect(TurnLatencyStats.percentile([8], 0.5) == 8)
        let times = [9000.0] + (1...19).map { Double($0) }
        #expect(TurnLatencyStats.percentile(times, 0.95) == 19)
        #expect(TurnLatencyStats.percentile(times, 0.5) == 10)
    }

    @Test func compactAndNDJSON() {
        let stats = TurnLatencyStats("""
        unrelated log
        12:20 trigger Turn timing totalMs=42 turnOutcome=success llmTTFBMs=na>20 earlySTTHit=hit promptTokens=14
        {"eventMessage":"Turn timing totalMs=78 turnOutcome=failed llmTTFBMs=na earlySTTHit=cancelled promptTokens=na"}
        {"message":"Turn timing totalMs=na turnOutcome=success"}
        """)
        #expect(stats.samples("totalMs") == [42,78])
        #expect(stats.samples("llmTTFBMs") == [20])
        #expect(stats.samples("promptTokens") == [14])
        #expect(stats.markdown.contains("| totalMs | 2 | 50.0% |"))
        #expect(stats.markdown.contains("6s"))
        #expect(stats.markdown.contains("14s"))
    }

    @Test func confirmationDoesNotCountAsWork() async throws {
        let trace = TurnLatency()
        trace.publish(start: .now)
        trace.beginConfirmation()
        try await Task.sleep(for: .milliseconds(10))
        trace.finish("cancelled")
        let stats = TurnLatencyStats("Turn timing " + trace.summary)
        let wait = try #require(stats.samples("confirmationMs").first)
        let work = try #require(stats.samples("processingMs").first)
        let total = try #require(stats.samples("totalMs").first)
        #expect(wait >= 9)
        #expect(abs(total - work - wait) < 0.01)
    }

    @Test func cappedRecommendationAndTiming() {
        let stats = TurnLatencyStats("Turn timing totalMs=37000 llmAttemptMs=12046 llmPlanMs=17333 turnOutcome=cancelled")
        #expect(stats.markdown.contains("6.00s、总计 14.00s"))
        let trace = TurnLatency()
        trace.publish(start: .now)
        trace.finish("success")
        for field in ["recordingMs=", "processingMs=", "confirmationMs="] {
            #expect(trace.summary.contains(field))
        }
    }

    @Test func timeoutDefaultsAndOverrides() throws {
        let data = try JSONEncoder().encode(AppConfig.default)
        let old = try JSONDecoder().decode(AppConfig.self, from: data)
        #expect(old.plannerBudget.attempt == 6)
        #expect(old.plannerBudget.total == 14)
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json["plannerPerAttemptTimeoutSec"] = 4.5
        json["plannerTotalTimeoutSec"] = 10
        let custom = try JSONDecoder().decode(AppConfig.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(custom.plannerBudget.attempt == 4.5)
        #expect(custom.plannerBudget.total == 10)
    }
}
