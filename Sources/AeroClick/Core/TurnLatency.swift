import Foundation
import os

/// One instance per press, inherited by the socket, foreground and background tasks.
final class TurnLatency: Sendable {
    @TaskLocal static var current: TurnLatency?
    private static let latest = OSAllocatedUnfairLock<TurnLatency?>(initialState: nil)
    private let values = OSAllocatedUnfairLock(initialState: [String: String]())
    private let durations = OSAllocatedUnfairLock(initialState: [String: Duration]())

    func publish() { Self.latest.withLock { $0 = self } }
    static var latestSummary: String { latest.withLock { $0 }?.summary ?? "none" }

    func set(_ key: String, _ value: String) {
        values.withLock { $0[key] = value }
    }

    func record(_ key: String, since start: ContinuousClock.Instant) {
        let elapsed = start.duration(to: .now)
        durations.withLock { $0[key, default: .zero] += elapsed }
    }

    var summary: String {
        let labels = values.withLock { $0 }
        let times = durations.withLock { $0 }
        let metrics = ["audioStopMs", "liveSetupMs", "liveFinalizeMs", "sttFallbackMs",
                       "sttTotalMs", "perceptionMs", "llmMs", "actionMs"].map { key in
            let c = times[key, default: .zero].components
            let ms = Double(c.seconds) * 1000 + Double(c.attoseconds) / 1e15
            return key + "=" + String(format: "%.3f", ms)
        }
        return (metrics + ["liveFallbackReason", "sttTransport", "plannerModel"].map {
            $0 + "=" + (labels[$0] ?? "none")
        }).joined(separator: " ")
    }

    func log() { AeroLogger.trigger.info("Turn timing \(self.summary, privacy: .public)") }
}
