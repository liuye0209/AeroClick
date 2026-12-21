import Foundation
import os

/// One instance per press, inherited by the socket, foreground and background tasks.
final class TurnLatency: Sendable {
    @TaskLocal static var batchStart: ContinuousClock.Instant?
    @TaskLocal static var current: TurnLatency?
    private static let latest = OSAllocatedUnfairLock<TurnLatency?>(initialState: nil)
    private let values = OSAllocatedUnfairLock(initialState: [String: String]())
    private let durations = OSAllocatedUnfairLock(initialState: [String: Duration]())

    let turnId = UUID().uuidString
    private let created = ContinuousClock.now
    private let release = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)

    private let confirmation = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)

    func beginConfirmation() { confirmation.withLock { $0 = .now } }

    func endConfirmation() {
        confirmation.withLock { start in
            if let start { record("confirmationMs", since: start) }
            start = nil
        }
    }

    func publish(start: ContinuousClock.Instant? = nil) {
        if let start { durations.withLock { $0["recordingMs"] = created.duration(to: start) } }
        release.withLock { $0 = start }
        Self.latest.withLock { $0 = self }
    }
    static var latestSummary: String { latest.withLock { $0 }?.summary ?? "none" }

    func set(_ key: String, _ value: String) {
        values.withLock { $0[key] = value }
    }

    var succeeded: Bool { values.withLock { $0["turnOutcome"] == "success" } }
    var hasReleased: Bool { release.withLock { $0 != nil } }

    func setIfAbsent(_ key: String, _ value: String) {
        values.withLock { if $0[key] == nil { $0[key] = value } }
    }

    func append(_ key: String, _ value: String) {
        values.withLock { fields in
            fields[key] = fields[key].map { $0 + ">" + value } ?? value
        }
    }

    func appendElapsed(_ key: String, since start: ContinuousClock.Instant) {
        let c = start.duration(to: .now).components
        append(key, String(format: "%.3f", Double(c.seconds) * 1000 + Double(c.attoseconds) / 1e15))
    }

    func record(_ key: String, since start: ContinuousClock.Instant) {
        let elapsed = start.duration(to: .now)
        durations.withLock { $0[key, default: .zero] += elapsed }
    }

    func recordUsage(_ data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = json["usageMetadata"] as? [String: Any] else { return }
        let usage = raw.compactMapValues { $0 as? Int }
        values.withLock { fields in
            for (key, source) in [("promptTokens", "promptTokenCount"), ("outputTokens", "candidatesTokenCount"),
                                  ("thoughtTokens", "thoughtsTokenCount")] {
                guard let count = usage[source], count >= 0 else { continue }
                let prior = Int(fields[key] ?? "") ?? 0
                if count <= Int.max - prior { fields[key] = String(prior + count) }
            }
        }
    }

    var summary: String {
        let labels = values.withLock { $0 }
        if let completed = labels["completed"] { return completed }
        let times = durations.withLock { $0 }
        let metrics = ["totalMs", "recordingMs", "processingMs", "confirmationMs", "audioStopMs",
                       "sttTotalMs", "perceptionMs", "llmMs", "actionMs"].map { key in
            let c = times[key, default: .zero].components
            let ms = Double(c.seconds) * 1000 + Double(c.attoseconds) / 1e15
            return key + "=" + String(format: "%.3f", ms)
        }
        let network = ["llmAttemptMs", "llmPlanMs", "promptTokens", "thoughtTokens", "outputTokens", "dnsMs", "tcpMs", "tlsMs", "ttfbMs", "requestSendMs", "serverWaitMs", "responseReadMs",
                       "llmAttemptCount", "llmHTTPStatus", "fallbackModelUsed", "demotedModels", "llmRequestBytes", "llmTTFBMs", "llmRequestSendMs", "llmServerWaitMs", "llmResponseReadMs",
                       "protocol", "reused", "httpStatus"].map {
            $0 + "=" + (labels[$0] ?? "na")
        } + ["retryCount=" + (labels["retryCount"] ?? "0")]
        let turn = ["turnId=" + turnId, "plannerRoute=" + (labels["plannerRoute"] ?? "none"),
                    "planningRounds=" + (labels["planningRounds"] ?? "0"),
                    "executedSteps=" + (labels["executedSteps"] ?? "0"),
                    "stopReason=" + (labels["turnOutcome"] ?? "pending")]
        let extra = ["recordingEndReason", "trailingSilenceMs", "silenceResetCount",
                     "sttPreHTTPMs", "secretResolveMs", "secretCacheHit", "turnOutcome", "sttTransport", "plannerModel", "retryReason", "liveFailureStage",
                     "serverError", "liveFallbackReason", "closeCode", "upgradeStatus", "liveBeforeRelease"].compactMap { key in
            labels[key].map { key + "=" + $0 }
        }
        return (turn + metrics + extra + network).joined(separator: " ")
    }

    func finish(_ result: SilentCommandResult) {
        switch result {
        case .slowBrainDispatched, .awaitingConfirmation: return // Ownership transferred.
        case .cancelled: finish("cancelled")
        case .emptyTranscript: finish("emptyTranscript")
        case .noActions: finish("noActions")
        case .failed: finish("failed")
        case .llmExecuted(let count, _):
            set("executedSteps", String(count))
            finish("success")
        case .fastPathExecuted, .appAdapterExecuted:
            set("executedSteps", "1")
            finish("success")
        case .recipeExecuted(let match):
            set("executedSteps", String(match.actions.count))
            finish("success")
        }
    }

    func finish(_ outcome: String) {
        // Cancellation can race completion. Only the first terminal event owns the log.
        let first = values.withLock { fields in
            guard fields["turnOutcome"] == nil else { return false }
            fields["turnOutcome"] = fields["failure"] ?? outcome
            return true
        }
        guard first else { return }
        endConfirmation()
        record("totalMs", since: release.withLock { $0 } ?? created)
        durations.withLock { times in
            times["processingMs"] = max(.zero, times["totalMs", default: .zero] - times["confirmationMs", default: .zero])
        }
        let completed = summary
        set("completed", completed)
        AeroLogger.trigger.info("Turn timing \(completed, privacy: .public)")
    }
}
