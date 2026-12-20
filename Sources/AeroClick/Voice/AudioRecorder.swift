import AppKit
import AVFoundation
import CoreAudio
import os
import Foundation

/// Ultra-short macOS system sound cue player for Push-to-Talk start/stop timing (zero external assets).
public protocol RecordingCuePlayer: Sendable {
    func playStartCue()
    func playStopCue()
}

/// Built-in macOS `NSSound` cue player (`Tink` on start, `Pop` on stop) signaling when to speak
/// without bundling any audio files or keeping hardware audio open at idle.
public struct SystemSoundCuePlayer: RecordingCuePlayer {
    public let startSoundName: String
    public let stopSoundName: String

    public init(startSoundName: String = "Tink", stopSoundName: String = "Pop") {
        self.startSoundName = startSoundName
        self.stopSoundName = stopSoundName
    }

    public func playStartCue() {
        play(named: startSoundName)
    }

    public func playStopCue() {
        play(named: stopSoundName)
    }

    private func play(named name: String) {
        let soundName = NSSound.Name(name)
        Task { @MainActor in
            guard let sound = NSSound(named: soundName) else { return }
            sound.volume = 0.55
            sound.play()
        }
    }
}

public enum AudioRecorderError: Error, Sendable, Equatable {
    case microphonePermissionDenied
    case audioRouteLost
    case converterCreationFailed
    case invalidInputFormat
    case engineStartFailed(String)

    public var errorCode: AeroErrorCode? {
        switch self {
        case .microphonePermissionDenied: return .tccMicDenied
        case .audioRouteLost, .invalidInputFormat: return .audioRouteLost
        case .converterCreationFailed, .engineStartFailed: return nil
        }
    }
}

/// Snapshot of the current macOS default audio input device queried via CoreAudio.
public struct AudioInputDeviceInfo: Sendable, Equatable {
    public let deviceID: AudioDeviceID
    public let name: String
    public let nominalSampleRate: Double
    public let inputChannelCount: Int

    public var isAvailable: Bool {
        deviceID != AudioObjectID(kAudioObjectUnknown) && inputChannelCount > 0 && nominalSampleRate > 0
    }

    public static let unavailable = AudioInputDeviceInfo(
        deviceID: AudioObjectID(kAudioObjectUnknown),
        name: "(无可用输入设备)",
        nominalSampleRate: 0,
        inputChannelCount: 0
    )

    public init(
        deviceID: AudioDeviceID,
        name: String,
        nominalSampleRate: Double,
        inputChannelCount: Int
    ) {
        self.deviceID = deviceID
        self.name = name
        self.nominalSampleRate = nominalSampleRate
        self.inputChannelCount = inputChannelCount
    }
}

/// Lightweight CoreAudio default input device inspector (zero AVAudioEngine side effects).
public enum AudioInputDeviceInspector: Sendable {
    public static func currentDefaultInputDevice() -> AudioInputDeviceInfo {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceID
        )
        guard status == noErr, deviceID != AudioObjectID(kAudioObjectUnknown) else {
            return .unavailable
        }

        let name = deviceName(for: deviceID) ?? "Input Device #\(deviceID)"
        let sampleRate = nominalSampleRate(for: deviceID)
        let channels = inputChannelCount(for: deviceID)
        return AudioInputDeviceInfo(
            deviceID: deviceID,
            name: name,
            nominalSampleRate: sampleRate,
            inputChannelCount: channels
        )
    }

    public static func hasValidDefaultInputDevice() -> Bool {
        currentDefaultInputDevice().isAvailable
    }

    private static func deviceName(for deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfName: Unmanaged<CFString>?
        var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &cfName)
        guard status == noErr, let unwrapped = cfName?.takeRetainedValue() else {
            return nil
        }
        return unwrapped as String
    }

    private static func nominalSampleRate(for deviceID: AudioDeviceID) -> Double {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var dataSize = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &rate)
        return status == noErr ? rate : 0
    }

    private static func inputChannelCount(for deviceID: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr,
              dataSize > 0
        else {
            return 0
        }

        let rawBuffer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawBuffer.deallocate() }

        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, rawBuffer) == noErr else {
            return 0
        }
        let bufferListPointer = rawBuffer.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(bufferListPointer)
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}

/// Strict P1 silence dichotomy result:
/// - All samples `0.0` -> `MIC_ZERO_SAMPLES`
/// - Non-zero floor with peak `< -50 dBFS` -> `MIC_SIGNAL_TOO_LOW`
/// - Peak `>= -50 dBFS` -> valid (`errorCode == nil`)
public struct AudioSampleAnalysis: Sendable, Equatable {
    public let sampleCount: Int
    public let allZero: Bool
    public let peakAmplitude: Int32
    public let peakDBFS: Double
    public let rmsDBFS: Double
    public let errorCode: AeroErrorCode?

    public init(
        sampleCount: Int,
        allZero: Bool,
        peakAmplitude: Int32,
        peakDBFS: Double,
        rmsDBFS: Double,
        errorCode: AeroErrorCode?
    ) {
        self.sampleCount = sampleCount
        self.allZero = allZero
        self.peakAmplitude = peakAmplitude
        self.peakDBFS = peakDBFS
        self.rmsDBFS = rmsDBFS
        self.errorCode = errorCode
    }
}

public enum AudioSampleAnalyzer: Sendable {
    public static let minimumSpeechPeakDBFS: Double = -50.0
    public static let silenceFloorDBFS: Double = -120.0

    public static func analyze(pcm16Data: Data) -> AudioSampleAnalysis {
        let sampleCount = pcm16Data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else {
            return AudioSampleAnalysis(
                sampleCount: 0,
                allZero: true,
                peakAmplitude: 0,
                peakDBFS: silenceFloorDBFS,
                rmsDBFS: silenceFloorDBFS,
                errorCode: .micZeroSamples
            )
        }

        var peakAbs: Int32 = 0
        var sumSquares: Double = 0
        var allZero = true

        pcm16Data.withUnsafeBytes { rawBytes in
            guard let base = rawBytes.baseAddress else { return }
            for index in 0..<sampleCount {
                let sample = Int16(littleEndian: base.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))
                if sample != 0 {
                    allZero = false
                    let magnitude = abs(Int32(sample))
                    if magnitude > peakAbs {
                        peakAbs = magnitude
                    }
                    let normalized = Double(magnitude) / 32768.0
                    sumSquares += normalized * normalized
                }
            }
        }

        if allZero || peakAbs == 0 {
            return AudioSampleAnalysis(
                sampleCount: sampleCount,
                allZero: true,
                peakAmplitude: 0,
                peakDBFS: silenceFloorDBFS,
                rmsDBFS: silenceFloorDBFS,
                errorCode: .micZeroSamples
            )
        }

        let normalizedPeak = Double(peakAbs) / 32768.0
        let peakDB = max(silenceFloorDBFS, 20.0 * log10(normalizedPeak))
        let rms = sqrt(sumSquares / Double(sampleCount))
        let rmsDB = rms > 0 ? max(silenceFloorDBFS, 20.0 * log10(rms)) : silenceFloorDBFS

        let code: AeroErrorCode? = (peakDB < minimumSpeechPeakDBFS) ? .micSignalTooLow : nil
        return AudioSampleAnalysis(
            sampleCount: sampleCount,
            allZero: false,
            peakAmplitude: peakAbs,
            peakDBFS: peakDB,
            rmsDBFS: rmsDB,
            errorCode: code
        )
    }

    public static func analyzeWAV(_ wavData: Data) -> AudioSampleAnalysis {
        guard wavData.count > 44 else {
            return analyze(pcm16Data: Data())
        }
        return analyze(pcm16Data: wavData.subdata(in: 44..<wavData.count))
    }

    public static func wavDurationSeconds(_ wavData: Data) -> Double {
        guard wavData.count > 44 else { return 0 }
        let sampleRate = wavData.subdata(in: 24..<28).withUnsafeBytes { raw -> UInt32 in
            guard let base = raw.baseAddress else { return 16_000 }
            return UInt32(littleEndian: base.loadUnaligned(as: UInt32.self))
        }
        let effectiveRate = sampleRate > 0 ? Double(sampleRate) : 16_000.0
        let sampleCount = (wavData.count - 44) / MemoryLayout<Int16>.size
        return Double(sampleCount) / effectiveRate
    }

    public static func chunkPeakDBFS(int16Pointer: UnsafePointer<Int16>, frameCount: Int) -> Double {
        guard frameCount > 0 else { return silenceFloorDBFS }
        var peakAbs: Int32 = 0
        for i in 0..<frameCount {
            let magnitude = abs(Int32(int16Pointer[i]))
            if magnitude > peakAbs {
                peakAbs = magnitude
            }
        }
        guard peakAbs > 0 else { return silenceFloorDBFS }
        return max(silenceFloorDBFS, 20.0 * log10(Double(peakAbs) / 32768.0))
    }
}

/// Pure RIFF/WAVE encoder for 16-bit signed linear PCM mono audio (default 16kHz).
public enum WAVEncoder: Sendable {
    public static func encodePCM16Mono(pcmData: Data, sampleRate: Int = 16_000) -> Data {
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let clampedRate = UInt32(max(8_000, sampleRate))
        let byteRate = clampedRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = UInt32(min(pcmData.count, Int(UInt32.max) - 36))
        let riffChunkSize = 36 &+ dataSize

        var wav = Data()
        wav.reserveCapacity(44 + Int(dataSize))

        wav.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendLittleEndian(riffChunkSize, to: &wav)
        wav.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        wav.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendLittleEndian(UInt32(16), to: &wav)         // PCM fmt chunk size
        appendLittleEndian(UInt16(1), to: &wav)          // PCM format = 1
        appendLittleEndian(channels, to: &wav)
        appendLittleEndian(clampedRate, to: &wav)
        appendLittleEndian(byteRate, to: &wav)
        appendLittleEndian(blockAlign, to: &wav)
        appendLittleEndian(bitsPerSample, to: &wav)
        wav.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendLittleEndian(dataSize, to: &wav)
        wav.append(pcmData.prefix(Int(dataSize)))
        return wav
    }

    private static func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { bytes in
            data.append(contentsOf: bytes)
        }
    }
}

/// Pure value representation of an audio format's sample rate and channel count for deterministic format guarding.
public struct AudioFormatMetrics: Sendable, Equatable {
    public let sampleRate: Double
    public let channelCount: UInt32

    public var isValid: Bool {
        sampleRate > 0 && channelCount > 0
    }

    public init(sampleRate: Double, channelCount: UInt32) {
        self.sampleRate = sampleRate
        self.channelCount = channelCount
    }

    public init(_ format: AVAudioFormat) {
        self.sampleRate = format.sampleRate
        self.channelCount = format.channelCount
    }
}

public enum AudioTapFormatSource: Sendable, Equatable {
    case hardwareInput
    case fallbackOutput
    case none
}

/// Listen-only on-demand Push-to-Talk microphone recorder.
/// - Strictly verifies microphone TCC `.authorized` and valid input device BEFORE touching `AVAudioEngine`.
/// - Watches `AVAudioEngineConfigurationChange`, `NSWorkspace.didWakeNotification`, and CoreAudio
///   `kAudioHardwarePropertyDefaultInputDevice` to automatically tear down and rebuild stale audio engines.
/// - Emits real-time chunk peak dBFS callbacks and releases all PCM buffers inside `autoreleasepool`.
public final class AudioRecorder: VoiceRecorder, @unchecked Sendable {
    public static var defaultDiagnosticWAVURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("AeroClick", isDirectory: true)
            .appendingPathComponent("last.wav", isDirectory: false)
    }

    @discardableResult
    public static func saveDiagnosticWAV(_ wavData: Data, to url: URL = defaultDiagnosticWAVURL) throws -> URL {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try wavData.write(to: url, options: .atomic)
        return url
    }

    private let config: AudioCaptureConfig
    private let cuePlayer: any RecordingCuePlayer
    private let micAuthorizationProvider: @Sendable () -> Bool
    private let inputDeviceAvailabilityProvider: @Sendable () -> Bool
    private let lock = NSLock()
    private let observerQueue = DispatchQueue(label: "com.local.aeroclick.audio.observers", qos: .utility)

    private var engine: AVAudioEngine?
    private var activeConverter: AVAudioConverter?
    private var activeTargetFormat: AVAudioFormat?
    private var engineConfigObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var coreAudioListenerBlock: AudioObjectPropertyListenerBlock?
    // The engine queue serializes lifecycle operations. Neither taps nor notification
    // callbacks wait for it. The buffer lock only protects shared capture state.
    private let engineQueue = DispatchQueue(label: "com.local.aeroclick.audio.engine", qos: .userInitiated)
    private var engineGeneration: UInt64 = 0
    private var engineDevice: AudioInputDeviceInfo?
    private var configInvalidated = OSAllocatedUnfairLock(initialState: false)
    private var generation: UInt64 = 0
    var routeGeneration: UInt64 { lock.withLock { generation } }
    private var pcmBuffer = Data()
    private var isRecording = false
    private var tapInstalled = false
    private var recordingSessionID: UInt64 = 0
    private var byteBudget: PCMByteBudget
    public var maxPCMBytes: Int { config.maxPCMBytes }
    public var recordingLimitExceeded: Bool { lock.withLock { byteBudget.exceeded } }
    public static let defaultTailDelayNanoseconds: UInt64 = 70_000_000 // 70ms tail drain (60-80ms target)

    private var onLevelUpdate: (@Sendable (Double) -> Void)?
    private var onRouteLost: (@Sendable (AeroErrorCode, UInt64) -> Void)?
    private var onPCMChunk: (@Sendable (Data) -> Void)?

    public var currentSessionID: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return recordingSessionID
    }

    /// Pure format selection guard: prefers hardware `inputFormat(forBus: 0)` when valid (`sr > 0 && ch > 0`),
    /// safely falling back to `outputFormat(forBus: 0)` during transient route switches, or `.none` if both invalid.
    public static func chooseValidFormatSource(
        hardware: AudioFormatMetrics,
        fallbackOutput: AudioFormatMetrics
    ) -> AudioTapFormatSource {
        if hardware.isValid {
            return .hardwareInput
        }
        if fallbackOutput.isValid {
            return .fallbackOutput
        }
        return .none
    }

    public static func selectTapFormat(
        hardwareFormat: AVAudioFormat,
        fallbackOutputFormat: AVAudioFormat
    ) -> (format: AVAudioFormat, usedFallback: Bool)? {
        switch chooseValidFormatSource(
            hardware: AudioFormatMetrics(hardwareFormat),
            fallbackOutput: AudioFormatMetrics(fallbackOutputFormat)
        ) {
        case .hardwareInput:
            return (hardwareFormat, false)
        case .fallbackOutput:
            return (fallbackOutputFormat, true)
        case .none:
            return nil
        }
    }

    /// Multi-channel / discrete input layouts explicitly map channel 0 to mono output (`[0]`).
    public static func recommendedChannelMap(for inputFormat: AVAudioFormat) -> [NSNumber]? {
        guard inputFormat.channelCount > 1 else { return nil }
        return [NSNumber(value: 0)]
    }

    public static func configureChannelMapIfNeeded(
        converter: AVAudioConverter,
        inputFormat: AVAudioFormat
    ) {
        if let map = recommendedChannelMap(for: inputFormat) {
            converter.channelMap = map
        }
    }

    /// Drains any buffered resampler tail frames from `AVAudioConverter` via `.endOfStream`.
    public static func drainConverter(
        _ converter: AVAudioConverter,
        targetFormat: AVAudioFormat,
        chunkFrames: AVAudioFrameCount = 512,
        maxIterations: Int = 8
    ) -> Data {
        var drained = Data()
        for _ in 0..<max(1, maxIterations) {
            guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: chunkFrames) else {
                break
            }
            var conversionError: NSError?
            let status = converter.convert(to: outBuffer, error: &conversionError) { _, outStatus in
                outStatus.pointee = .endOfStream
                return nil
            }
            if status == .error || conversionError != nil {
                break
            }
            if outBuffer.frameLength > 0, let int16Channel = outBuffer.int16ChannelData {
                let byteCount = Int(outBuffer.frameLength) * MemoryLayout<Int16>.size
                drained.append(Data(bytes: int16Channel[0], count: byteCount))
            }
            if status == .endOfStream || outBuffer.frameLength == 0 {
                break
            }
        }
        return drained
    }

    public init(
        config: AudioCaptureConfig = .default,
        cuePlayer: any RecordingCuePlayer = SystemSoundCuePlayer(),
        micAuthorizationProvider: @escaping @Sendable () -> Bool = { PermissionGate.isMicrophoneAuthorized() },
        inputDeviceAvailabilityProvider: @escaping @Sendable () -> Bool = { AudioInputDeviceInspector.hasValidDefaultInputDevice() },
        installSystemObservers: Bool = true
    ) {
        self.config = config
        self.cuePlayer = cuePlayer
        self.micAuthorizationProvider = micAuthorizationProvider
        self.inputDeviceAvailabilityProvider = inputDeviceAvailabilityProvider
        self.byteBudget = PCMByteBudget(limit: config.maxPCMBytes)

        if installSystemObservers {
            installRecoveryObservers()
        }
    }

    deinit {
        removeRecoveryObservers()
    }

    public func setLevelUpdateHandler(_ handler: (@Sendable (Double) -> Void)?) {
        lock.lock()
        onLevelUpdate = handler
        lock.unlock()
    }

    public func setRouteLostHandler(_ handler: (@Sendable (AeroErrorCode, UInt64) -> Void)?) {
        lock.lock()
        onRouteLost = handler
        lock.unlock()
    }

    public func setPCMChunkHandler(_ handler: (@Sendable (Data) -> Void)?) {
        lock.lock()
        onPCMChunk = handler
        lock.unlock()
    }

    public func prepare() throws {
        guard micAuthorizationProvider() else {
            AeroLogger.audio.warning("Blocked AVAudioEngine.prepare(): microphone TCC not authorized")
            throw AudioRecorderError.microphonePermissionDenied
        }
        guard inputDeviceAvailabilityProvider() else {
            AeroLogger.audio.warning("Blocked AVAudioEngine.prepare(): no available audio input route")
            throw AudioRecorderError.audioRouteLost
        }

        try engineQueue.sync {
            guard !lock.withLock({ isRecording }) else { return }
            let audioEngine = try acquireEngine()
            observeConfiguration(audioEngine)
            audioEngine.prepare()
        }
    }

    public func startRecording() throws {
        guard micAuthorizationProvider() else {
            AeroLogger.audio.warning("Blocked AVAudioEngine.start(): microphone TCC not authorized")
            throw AudioRecorderError.microphonePermissionDenied
        }
        guard inputDeviceAvailabilityProvider() else {
            AeroLogger.audio.warning("Blocked AVAudioEngine.start(): AUDIO_ROUTE_LOST")
            let routeCallback = currentRouteLostCallback()
            routeCallback?(.audioRouteLost, currentSessionID)
            throw AudioRecorderError.audioRouteLost
        }

        try engineQueue.sync { try startEngine() }
    }

    private func startEngine() throws {
        guard !lock.withLock({ isRecording }) else { return }
        let audioEngine = try acquireEngine()
        lock.withLock {
            pcmBuffer = Data()
            byteBudget = PCMByteBudget(limit: maxPCMBytes)
        }

        let inputNode = audioEngine.inputNode
        let hardwareFormat = inputNode.inputFormat(forBus: 0)
        let fallbackOutputFormat = inputNode.outputFormat(forBus: 0)
        guard let selectedTap = Self.selectTapFormat(
            hardwareFormat: hardwareFormat,
            fallbackOutputFormat: fallbackOutputFormat
        ) else {
            AeroLogger.audio.error(
                "AudioRecorder aborted: invalid input format (hw=\(hardwareFormat.sampleRate, privacy: .public)Hz/\(hardwareFormat.channelCount, privacy: .public)ch, out=\(fallbackOutputFormat.sampleRate, privacy: .public)Hz/\(fallbackOutputFormat.channelCount, privacy: .public)ch)"
            )
            tearDownEngine()
            throw AudioRecorderError.invalidInputFormat
        }
        let inputFormat = selectedTap.format
        if selectedTap.usedFallback {
            AeroLogger.audio.warning(
                "AudioRecorder transient invalid hardware inputFormat (hw=\(hardwareFormat.sampleRate, privacy: .public)Hz/\(hardwareFormat.channelCount, privacy: .public)ch); safely falling back to outputFormat (\(Int(inputFormat.sampleRate), privacy: .public)Hz/\(inputFormat.channelCount, privacy: .public)ch)"
            )
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(config.sampleRateHz),
            channels: 1,
            interleaved: true
        ),
              let converter = AVAudioConverter(from: inputFormat, to: targetFormat)
        else {
            throw AudioRecorderError.converterCreationFailed
        }
        Self.configureChannelMapIfNeeded(converter: converter, inputFormat: inputFormat)

        if tapInstalled {
            inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }

        let activeSession = lock.withLock {
            recordingSessionID &+= 1
            return recordingSessionID
        }
        observeConfiguration(audioEngine)
        guard routeIsCurrent(),
              let currentTap = Self.selectTapFormat(hardwareFormat: inputNode.inputFormat(forBus: 0),
                                                    fallbackOutputFormat: inputNode.outputFormat(forBus: 0)),
              currentTap.format == inputFormat else {
            tearDownEngine()
            throw AudioRecorderError.audioRouteLost
        }
        activeConverter = converter
        activeTargetFormat = targetFormat

        let sampleRateRatio = targetFormat.sampleRate / inputFormat.sampleRate
        final class ConversionLogThrottle: @unchecked Sendable {
            var loggedError = false
        }
        let logThrottle = ConversionLogThrottle()
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            autoreleasepool {
                let estimatedFrames = max(1, AVAudioFrameCount((Double(buffer.frameLength) * sampleRateRatio).rounded(.up)) + 32)
                guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: estimatedFrames) else {
                    return
                }
                var conversionError: NSError?
                final class InputConsumptionFlag: @unchecked Sendable {
                    var consumed = false
                }
                let flag = InputConsumptionFlag()
                let status = converter.convert(to: converted, error: &conversionError) { _, outStatus in
                    if flag.consumed {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    flag.consumed = true
                    outStatus.pointee = .haveData
                    return buffer
                }
                guard status != .error, conversionError == nil, converted.frameLength > 0,
                      let int16Channel = converted.int16ChannelData
                else {
                    if (status == .error || conversionError != nil), !logThrottle.loggedError {
                        logThrottle.loggedError = true
                        AeroLogger.audio.error(
                            "AudioRecorder resample failed: status=\(status.rawValue, privacy: .public) error=\(conversionError?.localizedDescription ?? "none", privacy: .public)"
                        )
                    }
                    return
                }
                let frameCount = Int(converted.frameLength)
                let chunkPeak = AudioSampleAnalyzer.chunkPeakDBFS(int16Pointer: int16Channel[0], frameCount: frameCount)
                let byteCount = frameCount * MemoryLayout<Int16>.size
                let chunk = Data(bytes: int16Channel[0], count: byteCount)
                self.appendPCMChunk(chunk, chunkPeakDBFS: chunkPeak, sessionID: activeSession)
            }
        }
        tapInstalled = true

        do {
            audioEngine.prepare()
            lock.withLock { isRecording = true }
            try audioEngine.start()
            guard routeIsCurrent() else { throw AudioRecorderError.audioRouteLost }
            cuePlayer.playStartCue()
            AeroLogger.audio.info(
                "AudioRecorder started (session=\(activeSession, privacy: .public), input=\(Int(inputFormat.sampleRate), privacy: .public)Hz/\(inputFormat.channelCount, privacy: .public)ch -> target=\(self.config.sampleRateHz, privacy: .public)Hz/1ch)"
            )
        } catch {
            lock.withLock {
                isRecording = false
                pcmBuffer = Data()
            }
            tearDownEngine()
            if let routeError = error as? AudioRecorderError { throw routeError }
            AeroLogger.audio.error("AVAudioEngine.start() failed: \(error.localizedDescription, privacy: .public)")
            throw AudioRecorderError.engineStartFailed(error.localizedDescription)
        }
    }

    public func stopRecording() -> Data {
        stopRecording(expectedSessionID: nil) ?? Data()
    }

    /// Stops recording only if `expectedSessionID` is `nil` or matches the active recording session,
    /// drains buffered `AVAudioConverter` tail frames, and releases engine/PCM resources.
    public func stopRecording(expectedSessionID: UInt64?) -> Data? {
        engineQueue.sync { stopEngine(expectedSessionID: expectedSessionID) }
    }

    private func stopEngine(expectedSessionID: UInt64?) -> Data? {
        lock.lock()
        if let expectedSessionID, expectedSessionID != recordingSessionID || !isRecording {
            lock.unlock()
            AeroLogger.audio.info(
                "AudioRecorder ignored stale stop request (expectedSession=\(expectedSessionID, privacy: .public), currentSession=\(self.currentSessionID, privacy: .public))"
            )
            return nil
        }
        let activeEngine = engine
        let converterToDrain = activeConverter
        let targetFormatForDrain = activeTargetFormat
        let wasTapInstalled = tapInstalled
        let wasRecording = isRecording
        tapInstalled = false
        activeConverter = nil
        activeTargetFormat = nil
        lock.unlock()

        if wasRecording {
            cuePlayer.playStopCue()
        }

        // Remove tap and stop engine BEFORE draining converter and pcmBuffer (outside lock to avoid audio-thread deadlock)
        if let activeEngine {
            if wasTapInstalled {
                activeEngine.inputNode.removeTap(onBus: 0)
            }
            activeEngine.stop()
        }

        let drainedTail: Data
        if wasRecording, let converterToDrain, let targetFormatForDrain {
            drainedTail = Self.drainConverter(converterToDrain, targetFormat: targetFormatForDrain)
        } else {
            drainedTail = Data()
        }

        lock.lock()
        isRecording = false
        let pcmCallback = onPCMChunk
        var capturedPCM = pcmBuffer
        pcmBuffer.removeAll(keepingCapacity: false)
        let acceptedTail = byteBudget.accept(drainedTail)
        capturedPCM.append(acceptedTail)
        let truncated = byteBudget.exceeded
        lock.unlock()

        if wasRecording && !acceptedTail.isEmpty {
            pcmCallback?(acceptedTail)
        }

        return autoreleasepool {
            activeEngine?.reset()
            guard !truncated else {
                AeroLogger.audio.warning("AudioRecorder discarded overlong capture")
                return Data()
            }
            guard !capturedPCM.isEmpty else {
                if wasRecording {
                    AeroLogger.audio.warning("AudioRecorder stopped: empty PCM buffer (bytes=0, duration=0.00s)")
                }
                return Data()
            }
            let wavData = WAVEncoder.encodePCM16Mono(pcmData: capturedPCM, sampleRate: config.sampleRateHz)
            let analysis = AudioSampleAnalyzer.analyze(pcm16Data: capturedPCM)
            let durationSeconds = Double(analysis.sampleCount) / Double(config.sampleRateHz)
            AeroLogger.audio.info(
                "AudioRecorder stopped: bytes=\(wavData.count, privacy: .public) samples=\(analysis.sampleCount, privacy: .public) tailBytes=\(drainedTail.count, privacy: .public) duration=\(String(format: "%.2f", durationSeconds), privacy: .public)s peak=\(String(format: "%.1f", analysis.peakDBFS), privacy: .public)dBFS rms=\(String(format: "%.1f", analysis.rmsDBFS), privacy: .public)dBFS status=\(analysis.errorCode?.rawValue ?? "OK", privacy: .public)"
            )
            return wavData
        }
    }

    /// Optional tail-capture stop helper bound strictly to `expectedSessionID`.
    /// Prevents rapid Right Option re-presses from stopping a newly started recording session.
    public func stopRecordingAfterTailDelay(
        expectedSessionID: UInt64,
        delayNanoseconds: UInt64 = defaultTailDelayNanoseconds
    ) async -> Data? {
        if delayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: delayNanoseconds)
        }
        guard !Task.isCancelled else { return nil }
        return stopRecording(expectedSessionID: expectedSessionID)
    }

    /// Keep route probing and engine disposal off the notification thread.
    public func handleAudioEnvironmentChanged(reason: String) {
        // Invalidate synchronously, even if route probing is queued behind other work.
        let session = lock.withLock {
            generation &+= 1
            return recordingSessionID
        }
        observerQueue.async { [weak self] in
            self?.recoverAudioEnvironment(reason: reason, session: session)
        }
    }

    private func recoverAudioEnvironment(reason: String, session: UInt64, source: ObjectIdentifier? = nil) {
        dispatchPrecondition(condition: .onQueue(observerQueue))
        let routeAvailable = inputDeviceAvailabilityProvider()
        let routeCallback = engineQueue.sync { () -> (@Sendable (AeroErrorCode, UInt64) -> Void)? in
            guard session == currentSessionID, let engine,
                  source == nil || source == ObjectIdentifier(engine),
                  engineGeneration != routeGeneration || configInvalidated.withLock({ $0 }) else { return nil }
            let callback = lock.withLock {
                let callback = isRecording ? onRouteLost : nil
                isRecording = false
                pcmBuffer = Data()
                return callback
            }
            tearDownEngine()
            return callback
        }
        AeroLogger.audio.warning(
            "Audio route/environment changed (\(reason, privacy: .public)); routeAvailable=\(routeAvailable, privacy: .public)"
        )
        routeCallback?(.audioRouteLost, session)
    }

    // MARK: - Engine Lifecycle & Observers

    private func routeIsCurrent() -> Bool {
        guard let engineDevice, engineDevice.isAvailable,
              engineDevice == AudioInputDeviceInspector.currentDefaultInputDevice() else { return false }
        return engineGeneration == routeGeneration && !configInvalidated.withLock { $0 }
    }

    private func acquireEngine() throws -> AVAudioEngine {
        if let engine, routeIsCurrent() { return engine }
        tearDownEngine()
        engineGeneration = routeGeneration
        let device = AudioInputDeviceInspector.currentDefaultInputDevice()
        guard device.isAvailable else { throw AudioRecorderError.audioRouteLost }
        engineDevice = device
        configInvalidated = OSAllocatedUnfairLock(initialState: false)
        let fresh = AVAudioEngine()
        engine = fresh
        return fresh
    }

    private func observeConfiguration(_ active: AVAudioEngine) {
        let invalidated = configInvalidated
        if let engineConfigObserver { NotificationCenter.default.removeObserver(engineConfigObserver) }
        let source = ObjectIdentifier(active)
        let session = currentSessionID
        let queue = observerQueue
        engineConfigObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: active, queue: nil
        ) { [weak self] _ in
            // AVAudioEngine delivers this on an internal queue. Do not even acquire the
            // recorder lock here: start/stop may be waiting for this notification to return.
            invalidated.withLock { $0 = true }
            queue.async { [weak self] in
                self?.recoverAudioEnvironment(reason: "AVAudioEngineConfigurationChange",
                                              session: session, source: source)
            }
        }
    }

    private func tearDownEngine() {
        if let observer = engineConfigObserver {
            NotificationCenter.default.removeObserver(observer)
            engineConfigObserver = nil
        }
        if let active = engine {
            if tapInstalled {
                active.inputNode.removeTap(onBus: 0)
                tapInstalled = false
            }
            active.stop()
            active.reset()
            engine = nil
        }
        activeConverter = nil
        activeTargetFormat = nil
    }

    private func installRecoveryObservers() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleAudioEnvironmentChanged(reason: "NSWorkspace.didWakeNotification")
        }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleAudioEnvironmentChanged(reason: "kAudioHardwarePropertyDefaultInputDevice")
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            observerQueue,
            listener
        )
        if status == noErr {
            coreAudioListenerBlock = listener
        } else {
            AeroLogger.audio.error("Failed to attach CoreAudio default-input listener (status=\(status, privacy: .public))")
        }
    }

    private func removeRecoveryObservers() {
        tearDownEngine()
        let wake = wakeObserver
        wakeObserver = nil
        let listener = coreAudioListenerBlock
        coreAudioListenerBlock = nil

        if let wake {
            NSWorkspace.shared.notificationCenter.removeObserver(wake)
        }
        if let listener {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultInputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                observerQueue,
                listener
            )
        }
    }

    private func currentRouteLostCallback() -> (@Sendable (AeroErrorCode, UInt64) -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        return onRouteLost
    }

    private func appendPCMChunk(_ chunk: Data, chunkPeakDBFS: Double, sessionID: UInt64) {
        lock.lock()
        let recording = isRecording && (recordingSessionID == sessionID)
        let levelCallback = onLevelUpdate
        let pcmCallback = onPCMChunk
        let accepted = recording ? byteBudget.accept(chunk) : Data()
        if !accepted.isEmpty { pcmBuffer.append(accepted) }
        lock.unlock()

        if recording {
            levelCallback?(chunkPeakDBFS)
            if !accepted.isEmpty {
                pcmCallback?(accepted)
            }
        }
    }
}
