import Foundation
import os

/// 20 ms frames of little-endian 16 kHz mono PCM16. No audio retained between frames.
struct SilenceEndpointDetector: Sendable {
    private var lowByte: UInt8?
    private var energy = 0.0
    private var samples = 0
    private var noise = 110.0
    private var voicedFrames = 0
    private var speaking = false
    private var silence = 0
    private var finished = false

    mutating func consume(_ data: Data) -> Bool {
        guard !finished else { return false }
        for byte in data {
            guard let lowByte else { self.lowByte = byte; continue }
            self.lowByte = nil
            let value = Double(Int16(bitPattern: UInt16(lowByte) | UInt16(byte) << 8))
            energy += value * value
            samples += 1
            guard samples == 320 else { continue }
            let rms = (energy / 320).squareRoot()
            energy = 0
            samples = 0
            if rms > max(180, noise * (speaking ? 1.8 : 3)) {
                voicedFrames += 1
                if voicedFrames >= 3 { speaking = true }
                silence = 0
            } else {
                noise += (rms - noise) * 0.06
                voicedFrames = 0
                if speaking { silence += 320 }
                if silence >= 19_200 {
                    finished = true
                    return true
                }
            }
        }
        return false
    }
}

/// One endpoint per recording. A cancelled session cannot finish the next recording.
final class RecordingEndpoint: Sendable {
    private let detector = OSAllocatedUnfairLock(initialState: SilenceEndpointDetector())
    private let finish: @MainActor @Sendable () -> Void
    private let limit: Task<Void, Never>
    let automatic: Bool

    init(mode: VoiceTriggerMode, maxBytes: Int, finish: @escaping @MainActor @Sendable () -> Void) {
        automatic = mode == .tapToTalk
        self.finish = finish
        limit = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(Double(maxBytes) / 32_000)) } catch { return }
            finish()
        }
    }

    func consume(_ chunk: Data) {
        if automatic && detector.withLock({ $0.consume(chunk) }) {
            Task { @MainActor [finish] in finish() }
        }
    }

    func cancel() { limit.cancel() }
    deinit { limit.cancel() }
}
