import Foundation
import os

/// One instance per press, inherited by the socket, foreground and background tasks.
final class TurnLatency: Sendable {
    @TaskLocal static var current: TurnLatency?
    private static let latest = OSAllocatedUnfairLock<TurnLatency?>(initialState: nil)
    private let values = OSAllocatedUnfairLock(initialState: [String: String]())
    private let durations = OSAllocatedUnfairLock(initialState: [String: Duration]())

    private let created = ContinuousClock.now
    private let release = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)

    func publish(start: ContinuousClock.Instant? = nil) {
        release.withLock { $0 = start }
        Self.latest.withLock { $0 = self }
    }
    static var latestSummary: String { latest.withLock { $0 }?.summary ?? "none" }

    func set(_ key: String, _ value: String) {
        values.withLock { $0[key] = value }
    }

    var hasReleased: Bool { release.withLock { $0 != nil } }

    func setIfAbsent(_ key: String, _ value: String) {
        values.withLock { if $0[key] == nil { $0[key] = value } }
    }

    func append(_ key: String, _ value: String) {
        values.withLock { fields in
            fields[key] = fields[key].map { $0 + ">" + value } ?? value
        }
    }

    func record(_ key: String, since start: ContinuousClock.Instant) {
        let elapsed = start.duration(to: .now)
        durations.withLock { $0[key, default: .zero] += elapsed }
    }

    var summary: String {
        let labels = values.withLock { $0 }
        if let completed = labels["completed"] { return completed }
        let times = durations.withLock { $0 }
        let metrics = ["totalMs", "audioStopMs", "liveSetupMs", "liveFinalizeMs", "sttFallbackMs",
                       "sttTotalMs", "perceptionMs", "llmMs", "actionMs"].map { key in
            let c = times[key, default: .zero].components
            let ms = Double(c.seconds) * 1000 + Double(c.attoseconds) / 1e15
            return key + "=" + String(format: "%.3f", ms)
        }
        let network = ["dnsMs", "tcpMs", "tlsMs", "ttfbMs", "requestSendMs", "serverWaitMs", "responseReadMs",
                       "llmAttemptCount", "llmHTTPStatus", "fallbackModelUsed", "llmRequestBytes", "llmTTFBMs", "llmRequestSendMs", "llmServerWaitMs", "llmResponseReadMs",
                       "reused", "httpStatus", "closeCode", "upgradeStatus", "liveBeforeRelease"].map {
            $0 + "=" + (labels[$0] ?? "na")
        } + ["retryCount=" + (labels["retryCount"] ?? "0")]
        return (metrics + network + ["turnOutcome", "retryReason", "liveFailureStage", "serverError", "liveFallbackReason", "sttTransport", "plannerModel"].map {
            $0 + "=" + (labels[$0] ?? "none")
        }).joined(separator: " ")
    }

    func finish(_ result: SilentCommandResult) {
        switch result {
        case .slowBrainDispatched, .awaitingConfirmation: return // Ownership transferred.
        case .cancelled: finish("cancelled")
        case .emptyTranscript: finish("emptyTranscript")
        case .noActions: finish("noActions")
        case .failed: finish("failed")
        case .fastPathExecuted, .recipeExecuted, .appAdapterExecuted, .llmExecuted: finish("success")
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
        record("totalMs", since: release.withLock { $0 } ?? created)
        let completed = summary
        set("completed", completed)
        AeroLogger.trigger.info("Turn timing \(completed, privacy: .public)")
    }
}
