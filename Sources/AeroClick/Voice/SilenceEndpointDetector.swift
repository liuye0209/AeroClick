import Foundation
import os

enum RecordingEndReason: Sendable, Equatable {
    case speechEnded
    case noSpeechTimeout
    case manualStop
    case escapeCancelled
    case maxDuration
}

/// 20 ms frames of little-endian 16 kHz mono PCM16. No audio retained between frames.
struct SilenceEndpointDetector: Sendable {
    static let defaultNoSpeechTimeoutSeconds: Double = 6.0

    let noSpeechTimeoutSeconds: Double
    private let silenceLimit: Int
    private var peak = 0.0
    private var lastRMS = 0.0
    private var steadyFrames = 0
    private var lowByte: UInt8?
    private var energy = 0.0
    private var samples = 0
    private var noise = 110.0
    private var voicedFrames = 0
    private var speaking = false
    private var silence = 0
    private(set) var silenceResetCount = 0
    var trailingSilenceMs: Int { silence / 16 }
    private var totalBytes = 0
    private var finished = false
    private(set) var endReason: RecordingEndReason?

    var hasDetectedSpeech: Bool { speaking }

    init(noSpeechTimeoutSeconds: Double = Self.defaultNoSpeechTimeoutSeconds,
         silenceMs: Int = 800) {
        silenceLimit = min(6000, max(200, silenceMs)) * 16
        self.noSpeechTimeoutSeconds = noSpeechTimeoutSeconds
    }

    mutating func consume(_ data: Data) -> Bool {
        consumeWithReason(data) != nil
    }

    mutating func consumeWithReason(_ data: Data) -> RecordingEndReason? {
        guard !finished else { return nil }
        for byte in data {
            totalBytes += 1
            guard let lowByte else { self.lowByte = byte; continue }
            self.lowByte = nil
            let value = Double(Int16(bitPattern: UInt16(lowByte) | UInt16(byte) << 8))
            energy += value * value
            samples += 1
            guard samples == 320 else { continue }
            let rms = (energy / 320).squareRoot()
            energy = 0
            samples = 0
            // A sustained drop is likely a raised ambient floor. A new rise resets the tail.
            let stable = abs(rms - lastRMS) <= max(20, lastRMS * 0.08)
            steadyFrames = stable ? steadyFrames + 1 : 0
            let rising = rms > max(180, lastRMS * 1.35)
            lastRMS = rms
            let stableDrop = (steadyFrames >= 25 && rms < peak * 0.85)
                || (steadyFrames >= 50 && rms < peak * 0.95)
            let tail = speaking && !rising && (rms < peak * 0.32 || stableDrop)
            if !tail && (rms > max(180, noise * (speaking ? 1.8 : 3)) || (speaking && rising)) {
                peak = max(steadyFrames > 0 ? peak : peak * 0.99, rms)
                voicedFrames += 1
                if voicedFrames >= 3 { speaking = true }
                if silence > 0 && voicedFrames >= 2 {
                    silenceResetCount += 1
                    silence = 0
                }
            } else {
                noise += (rms - noise) * 0.06
                voicedFrames = 0
                if speaking { silence += 320 }
                if silence >= silenceLimit {
                    finished = true
                    endReason = .speechEnded
                    return .speechEnded
                }
            }
            if !speaking, noSpeechTimeoutSeconds > 0, Double(totalBytes) / 32_000.0 >= noSpeechTimeoutSeconds {
                finished = true
                endReason = .noSpeechTimeout
                return .noSpeechTimeout
            }
        }
        if !finished, !speaking, noSpeechTimeoutSeconds > 0, Double(totalBytes) / 32_000.0 >= noSpeechTimeoutSeconds {
            finished = true
            endReason = .noSpeechTimeout
            return .noSpeechTimeout
        }
        return nil
    }
}

/// One endpoint per recording. Guarantees single-settlement across PCM VAD, no-speech timeout,
/// manual stop, Escape, and max-duration timers so a recording emits at most one finish callback.
final class RecordingEndpoint: Sendable {
    private struct State: Sendable {
        var detector: SilenceEndpointDetector
        var settled = false
        var speechDetected = false
        var noSpeechTask: Task<Void, Never>?
        var limitTask: Task<Void, Never>?
    }

    private let state: OSAllocatedUnfairLock<State>
    private let finish: @MainActor @Sendable (RecordingEndReason) -> Void
    let automatic: Bool

    func recordEnd(in trace: TurnLatency) {
        let detector = state.withLock { $0.detector }
        trace.set("trailingSilenceMs", String(detector.trailingSilenceMs))
        trace.set("silenceResetCount", String(detector.silenceResetCount))
    }

    var hasActiveNoSpeechTimer: Bool {
        state.withLock { $0.noSpeechTask != nil }
    }

    var isSettled: Bool {
        state.withLock { $0.settled }
    }

    init(
        mode: VoiceTriggerMode,
        maxBytes: Int,
        noSpeechTimeoutSeconds: Double = SilenceEndpointDetector.defaultNoSpeechTimeoutSeconds,
        silenceMs: Int = 800,
        noSpeechSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        maxDurationSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        enableMaxDurationTimer: Bool = true,
        finish: @escaping @MainActor @Sendable (RecordingEndReason) -> Void
    ) {
        automatic = mode == .tapToTalk
        self.finish = finish
        self.state = OSAllocatedUnfairLock(
            initialState: State(detector: SilenceEndpointDetector(noSpeechTimeoutSeconds: noSpeechTimeoutSeconds, silenceMs: silenceMs))
        )

        if automatic && noSpeechTimeoutSeconds > 0 {
            let task = Task { @MainActor [weak self] in
                do {
                    try await noSpeechSleep(.seconds(noSpeechTimeoutSeconds))
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                if self.settleFromNoSpeechTimer() {
                    self.finish(.noSpeechTimeout)
                }
            }
            let shouldCancel = state.withLock { s -> Bool in
                if s.settled || s.speechDetected {
                    return true
                }
                s.noSpeechTask = task
                return false
            }
            if shouldCancel { task.cancel() }
        }

        if enableMaxDurationTimer && maxBytes > 0 {
            let seconds = Double(maxBytes) / 32_000.0
            let task = Task { @MainActor [weak self] in
                do {
                    try await maxDurationSleep(.seconds(seconds))
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                if self.trySettle() {
                    self.finish(.maxDuration)
                }
            }
            let shouldCancel = state.withLock { s -> Bool in
                if s.settled {
                    return true
                }
                s.limitTask = task
                return false
            }
            if shouldCancel { task.cancel() }
        }
    }

    func consume(_ chunk: Data) {
        guard automatic else { return }
        let outcome = state.withLock { s -> (RecordingEndReason?, Task<Void, Never>?, Task<Void, Never>?) in
            guard !s.settled else { return (nil, nil, nil) }
            let reason = s.detector.consumeWithReason(chunk)
            var noSpeechToCancel: Task<Void, Never>?
            var limitToCancel: Task<Void, Never>?
            if s.detector.hasDetectedSpeech && !s.speechDetected {
                s.speechDetected = true
                noSpeechToCancel = s.noSpeechTask
                s.noSpeechTask = nil
            }
            if reason != nil {
                s.settled = true
                if noSpeechToCancel == nil {
                    noSpeechToCancel = s.noSpeechTask
                    s.noSpeechTask = nil
                }
                limitToCancel = s.limitTask
                s.limitTask = nil
            }
            return (reason, noSpeechToCancel, limitToCancel)
        }
        outcome.1?.cancel()
        outcome.2?.cancel()
        if let reason = outcome.0 {
            Task { @MainActor [finish] in finish(reason) }
        }
    }

    @discardableResult
    func settleManually(_ reason: RecordingEndReason = .manualStop) -> Bool {
        guard trySettle() else { return false }
        Task { @MainActor [finish] in finish(reason) }
        return true
    }

    func cancel() {
        let tasks = state.withLock { s -> (Task<Void, Never>?, Task<Void, Never>?) in
            s.settled = true
            let pair = (s.noSpeechTask, s.limitTask)
            s.noSpeechTask = nil
            s.limitTask = nil
            return pair
        }
        tasks.0?.cancel()
        tasks.1?.cancel()
    }

    deinit { cancel() }

    private func settleFromNoSpeechTimer() -> Bool {
        let limitToCancel = state.withLock { s -> (Bool, Task<Void, Never>?) in
            guard !s.settled, !s.speechDetected, !s.detector.hasDetectedSpeech else {
                s.noSpeechTask = nil
                return (false, nil)
            }
            s.settled = true
            s.noSpeechTask = nil
            let limit = s.limitTask
            s.limitTask = nil
            return (true, limit)
        }
        limitToCancel.1?.cancel()
        return limitToCancel.0
    }

    private func trySettle() -> Bool {
        let tasks = state.withLock { s -> (Bool, Task<Void, Never>?, Task<Void, Never>?) in
            guard !s.settled else { return (false, nil, nil) }
            s.settled = true
            let t1 = s.noSpeechTask
            let t2 = s.limitTask
            s.noSpeechTask = nil
            s.limitTask = nil
            return (true, t1, t2)
        }
        tasks.1?.cancel()
        tasks.2?.cancel()
        return tasks.0
    }
}
