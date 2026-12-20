import AVFoundation
import Foundation
import Testing
@testable import AeroClick

@Suite("Step 4: appleNative On-Device Constraints & AudioRecorder Safety")
struct Step4AudioAndAppleNativeTests {
    @Test("同一字节预算限制所有 PCM 块和尾帧，下一次录音独立计算")
    func p1PCMBudget() {
        var full = PCMByteBudget(limit: AudioCaptureConfig.default.maxPCMBytes)
        #expect(full.accept(Data(repeating: 1, count: 960_000)).count == 960_000)
        #expect(!full.exceeded)
        #expect(full.accept(Data([0, 0])).isEmpty)
        #expect(full.exceeded)
        let config = AudioCaptureConfig(sampleRateHz: 8_000, maxDurationSeconds: 2)
        var budget = PCMByteBudget(limit: config.maxPCMBytes)
        let chunk = Data(repeating: 1, count: 31_998)
        #expect(budget.accept(chunk) == chunk)
        #expect(!budget.exceeded)
        #expect(budget.accept(Data([2, 3, 4, 5])) == Data([2, 3]))
        #expect(budget.exceeded)
        #expect(budget.accept(Data([6, 7])).isEmpty)
        budget = PCMByteBudget(limit: config.maxPCMBytes)
        #expect(budget.remaining == 32_000)
        #expect(!budget.exceeded)
    }

    @Test func queuedRecoveryInvalidatesRouteBeforeProbe() {
        let recorder = AudioRecorder(micAuthorizationProvider: { false },
            inputDeviceAvailabilityProvider: { false }, installSystemObservers: false)
        let before = recorder.routeGeneration
        recorder.handleAudioEnvironmentChanged(reason: "route")
        #expect(recorder.routeGeneration != before)
        #expect(recorder.currentSessionID == 0)
    }

    @Test("设备变化的路由检查和拆卸离开通知线程，无需打开麦克风")
    @MainActor
    func p1DeferredAudioRecovery() async {
        let calls = LockedCounter()
        let onPostingThread = LockedCounter()
        let recorder = AudioRecorder(
            micAuthorizationProvider: { false },
            inputDeviceAvailabilityProvider: {
                if Thread.isMainThread { onPostingThread.increment() }
                calls.increment()
                return false
            },
            installSystemObservers: false
        )
        recorder.handleAudioEnvironmentChanged(reason: "test")
        let deadline = ContinuousClock.now + .seconds(2)
        while calls.value == 0 && ContinuousClock.now < deadline { await Task.yield() }
        #expect(calls.value == 1)
        #expect(onPostingThread.value == 0)
        #expect(recorder.currentSessionID == 0)
    }

    @Test("Once guard executes closure strictly once even under concurrent calls")
    func onceGuardPreventsDoubleResumeConcurrently() async {
        let once = Once()
        let counter = LockedCounter()

        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<64 {
                group.addTask {
                    once.perform {
                        counter.increment()
                    }
                }
            }
            var trueCount = 0
            for await ran in group {
                if ran { trueCount += 1 }
            }
            #expect(trueCount == 1)
        }

        #expect(counter.value == 1)
    }

    @Test("AppleSpeechSTTProvider locale selection prioritizes configured -> zh-CN -> Locale.current")
    func appleNativeLocaleSelectionPriority() {
        let enUS = Locale(identifier: "en_US")

        // 1. Configured locale wins over zh-CN and Locale.current
        let configuredOrder = AppleSpeechSTTProvider.candidateLocaleIdentifiers(
            configured: "ja-JP",
            current: enUS
        )
        #expect(configuredOrder.prefix(3) == ["ja-JP", "zh-CN", "en_US"])

        // 2. Short "zh" normalizes to zh-CN ahead of Locale.current
        let zhOrder = AppleSpeechSTTProvider.candidateLocaleIdentifiers(
            configured: "zh",
            current: enUS
        )
        #expect(zhOrder.first == "zh-CN")
        #expect(zhOrder.contains("en_US"))

        // 3. "auto" or nil falls back to zh-CN BEFORE Locale.current
        let autoOrder = AppleSpeechSTTProvider.candidateLocaleIdentifiers(
            configured: "auto",
            current: enUS
        )
        #expect(autoOrder.first == "zh-CN")
        #expect(autoOrder.dropFirst().first == "en_US")

        let nilOrder = AppleSpeechSTTProvider.candidateLocaleIdentifiers(
            configured: nil,
            current: enUS
        )
        #expect(nilOrder.first == "zh-CN")

        // 4. selectLocaleIdentifier respects priority when availability varies
        let pickedConfigured = AppleSpeechSTTProvider.selectLocaleIdentifier(
            configured: "fr-FR",
            current: enUS,
            isSupported: { $0 == "fr-FR" || $0 == "zh-CN" || $0 == "en_US" }
        )
        #expect(pickedConfigured == "fr-FR")

        let pickedZhWhenConfiguredUnavailable = AppleSpeechSTTProvider.selectLocaleIdentifier(
            configured: "xx-INVALID",
            current: enUS,
            isSupported: { $0 == "zh-CN" || $0 == "en_US" }
        )
        #expect(pickedZhWhenConfiguredUnavailable == "zh-CN")

        let pickedCurrentWhenZhUnavailable = AppleSpeechSTTProvider.selectLocaleIdentifier(
            configured: nil,
            current: enUS,
            isSupported: { $0 == "en_US" }
        )
        #expect(pickedCurrentWhenZhUnavailable == "en_US")
    }

    @Test("AudioRecorder tap format guard validates hardware sampleRate > 0 && channelCount > 0 with safe output fallback")
    func audioTapFormatSelectionGuard() throws {
        let valid48kStereo = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let valid44kMono = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))

        // Valid hardware format is preferred directly
        let hardwareSelected = AudioRecorder.selectTapFormat(
            hardwareFormat: valid48kStereo,
            fallbackOutputFormat: valid44kMono
        )
        #expect(hardwareSelected?.format.sampleRate == 48_000)
        #expect(hardwareSelected?.format.channelCount == 2)
        #expect(hardwareSelected?.usedFallback == false)

        // Zero-rate / zero-channel hardware descriptor safely falls back to valid output format
        let zeroHardware = AudioFormatMetrics(sampleRate: 0, channelCount: 0)
        let validFallback = AudioFormatMetrics(sampleRate: 48_000, channelCount: 1)
        let fallbackChoice = AudioRecorder.chooseValidFormatSource(
            hardware: zeroHardware,
            fallbackOutput: validFallback
        )
        #expect(fallbackChoice == .fallbackOutput)

        // Zero-channel hardware with positive sampleRate also falls back
        let zeroChHardware = AudioFormatMetrics(sampleRate: 48_000, channelCount: 0)
        #expect(
            AudioRecorder.chooseValidFormatSource(hardware: zeroChHardware, fallbackOutput: validFallback)
                == .fallbackOutput
        )

        // Both invalid -> nil (must abort cleanly without crashing installTap)
        #expect(
            AudioRecorder.chooseValidFormatSource(hardware: zeroHardware, fallbackOutput: zeroHardware)
                == .none
        )
    }

    @Test("AudioRecorder applies channelMap = [0] for multi-channel discrete layouts and drains AVAudioConverter tail")
    func multiChannelMapAndConverterTailDrain() throws {
        let discreteLayout = try #require(
            AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 4)
        )
        let inputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            interleaved: false,
            channelLayout: discreteLayout
        )
        let targetFormat = try #require(
            AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: 16_000,
                channels: 1,
                interleaved: true
            )
        )
        let converter = try #require(AVAudioConverter(from: inputFormat, to: targetFormat))

        #expect(AudioRecorder.recommendedChannelMap(for: inputFormat) == [NSNumber(value: 0)])
        AudioRecorder.configureChannelMapIfNeeded(converter: converter, inputFormat: inputFormat)
        #expect(converter.channelMap == [NSNumber(value: 0)])

        // Feed a 48kHz 4-channel buffer with a 440Hz tone on channel 0, then drain tail
        let frameCount: AVAudioFrameCount = 2400
        let inBuffer = try #require(AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: frameCount))
        inBuffer.frameLength = frameCount
        if let floatData = inBuffer.floatChannelData {
            for i in 0..<Int(frameCount) {
                floatData[0][i] = Float(sin(2.0 * Double.pi * 440.0 * Double(i) / 48_000.0) * 0.5)
                floatData[1][i] = 0
                floatData[2][i] = 0
                floatData[3][i] = 0
            }
        }

        let outBuffer = try #require(AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 1024))
        var err: NSError?
        let consumed = Once()
        let status = converter.convert(to: outBuffer, error: &err) { _, outStatus in
            if consumed.perform({}) {
                outStatus.pointee = .haveData
                return inBuffer
            }
            outStatus.pointee = .noDataNow
            return nil
        }
        #expect(status != .error)
        #expect(err == nil)
        #expect(outBuffer.frameLength > 0)

        // Tail drain must not crash and returns valid PCM16-aligned byte count (even number of bytes)
        let drained = AudioRecorder.drainConverter(converter, targetFormat: targetFormat)
        #expect(drained.count % MemoryLayout<Int16>.size == 0)

        // Mono input does not require explicit channelMap override
        let monoFormat = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        #expect(AudioRecorder.recommendedChannelMap(for: monoFormat) == nil)
    }

    @Test("AudioRecorder sessionID guard prevents stale delayed stop from stopping a newer recording session")
    func sessionIDGuardBlocksStaleStop() async {
        let recorder = AudioRecorder(
            config: .default,
            cuePlayer: NoopCuePlayer(),
            micAuthorizationProvider: { false },
            inputDeviceAvailabilityProvider: { false },
            installSystemObservers: false
        )

        let staleResult = await recorder.stopRecordingAfterTailDelay(
            expectedSessionID: 999,
            delayNanoseconds: 5_000_000
        )
        #expect(staleResult == nil)
        #expect(recorder.currentSessionID == 0)
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0
    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return _value
    }
    func increment() {
        lock.lock()
        _value += 1
        lock.unlock()
    }
}

private struct NoopCuePlayer: RecordingCuePlayer {
    func playStartCue() {}
    func playStopCue() {}
}
