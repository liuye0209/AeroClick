import Foundation

public enum AssistantLanguage: String, Codable, Sendable, Equatable, CaseIterable {
    case zh
    case en
    case ja
}

/// On-demand silent audio capture configuration (zero always-on microphone ring buffer at idle):
/// prepares `AVAudioEngine` at launch without opening hardware input (preventing macOS orange mic dot
/// and Bluetooth HFP switching), then records 16kHz mono PCM WAV only while Push-to-Talk (`⌥Space`) is held.
public struct AudioCaptureConfig: Codable, Sendable, Equatable {
    public let prepareEngineOnLaunch: Bool
    public let sampleRateHz: Int
    public let channelCount: Int
    public let maxDurationSeconds: Int

    public init(
        prepareEngineOnLaunch: Bool = true,
        sampleRateHz: Int = 16_000,
        channelCount: Int = 1,
        maxDurationSeconds: Int = 30
    ) {
        self.prepareEngineOnLaunch = prepareEngineOnLaunch
        self.sampleRateHz = min(max(sampleRateHz, 8_000), 48_000)
        self.channelCount = min(max(channelCount, 1), 2)
        self.maxDurationSeconds = min(max(maxDurationSeconds, 2), 60)
    }

    public static let `default` = AudioCaptureConfig()

    var maxPCMBytes: Int { sampleRateHz * MemoryLayout<Int16>.size * maxDurationSeconds }
}

/// One budget per utterance, including the converter's drained tail.
struct PCMByteBudget: Sendable {
    private(set) var remaining: Int
    private(set) var exceeded = false

    init(limit: Int) { remaining = max(0, limit) }

    mutating func accept(_ pcm: Data) -> Data {
        guard pcm.count <= remaining else {
            exceeded = true
            defer { remaining = 0 }
            return Data(pcm.prefix(remaining))
        }
        remaining -= pcm.count
        return pcm
    }
}

/// Listen-only voice recording contract (no TTS, no filler audio).
public protocol VoiceRecorder: Sendable {
    var maxPCMBytes: Int { get }
    var recordingLimitExceeded: Bool { get }
    func prepare() throws
    func startRecording() throws
    func stopRecording() -> Data
    func setPCMChunkHandler(_ handler: (@Sendable (Data) -> Void)?)
}

public extension VoiceRecorder {
    var maxPCMBytes: Int { AudioCaptureConfig.default.maxPCMBytes }
    var recordingLimitExceeded: Bool { false }
    func setPCMChunkHandler(_ handler: (@Sendable (Data) -> Void)?) {}
}

/// Real-time streaming STT session that accepts 16kHz 16-bit mono PCM chunks while speaking
/// and resolves immediately upon Push-to-Talk release.
public protocol LiveSTTSession: Sendable {
    func sendPCMChunk(_ pcmData: Data) async
    func finish() async throws -> STTResult
    func cancel() async
}

/// Optional real-time streaming STT capability with automatic batch fallback handled by the pipeline.
public protocol LiveSTTProvider: Sendable {
    func startSession() async throws -> any LiveSTTSession
}

/// Speech-to-text backend modes for silent voice direct-control.
public enum STTTransportMode: String, Codable, Sendable, Equatable {
    /// Real-time WebSocket streaming Gemini Live transcription (`gemini-transcribe-live-1`).
    case cloudGeminiLive
    /// Cloud-first Gemini native `generateContent` audio transcription (`gemini-transcribe-1`).
    case cloudGemini
    /// Legacy cloud OpenAI-compatible `/audio/transcriptions` (e.g. Groq Whisper / OpenAI Whisper).
    case cloudOpenAICompatible
    /// Local loopback Whisper server fallback (`127.0.0.0/8` or `::1`, no proxy, no redirects).
    case localWhisper
    /// Zero-key macOS native `SFSpeechRecognizer` fallback.
    case appleSpeechFallback
}

public struct STTResult: Sendable, Equatable {
    public let text: String
    public let detectedLanguage: AssistantLanguage?
    public let provider: STTTransportMode

    public init(
        text: String,
        detectedLanguage: AssistantLanguage? = nil,
        provider: STTTransportMode
    ) {
        self.text = text
        self.detectedLanguage = detectedLanguage
        self.provider = provider
    }
}

public protocol STTProvider: Sendable {
    func transcribe(wavData: Data) async throws -> STTResult
}

/// Structured concurrency turn coordinator: interrupts any prior in-flight turn immediately via `Task.cancel()`
/// without manual `generation_id` plumbing across stages.
public actor ActiveTurnRunner {
    private var activeTask: Task<Void, Never>?

    public init() {}

    @discardableResult
    public func startNewTurn(_ operation: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        activeTask?.cancel()
        let task = Task {
            await operation()
        }
        activeTask = task
        return task
    }

    public func cancelActiveTurn() {
        activeTask?.cancel()
        activeTask = nil
    }
}

/// Pure-action AI planner contract (strictly forbids conversational/explanation text):
/// consumes compact SoM manifest from `CompiledPerception` and returns a pure `[AssistantAction]` array.
/// Low-res JPEG is passed ONLY on follow-up after an explicit `.look(roi:)` action.
public protocol PureActionLLMProvider: Sendable {
    /// Indicates an asynchronous background "slow-brain" provider (e.g. `CLIBridgeProvider`)
    /// that must not block foreground interactive state and supports `Esc` cancellation.
    var isSlowBrain: Bool { get }

    func planTask(userCommand: String, perception: CompiledPerception, optionalVisionJPEG: Data?) async throws -> TaskPlan

    func planActions(
        userCommand: String,
        perception: CompiledPerception,
        optionalVisionJPEG: Data?
    ) async throws -> [AssistantAction]
}

public extension PureActionLLMProvider {
    var isSlowBrain: Bool { false }
    func planTask(userCommand: String, perception: CompiledPerception, optionalVisionJPEG: Data?) async throws -> TaskPlan {
        let actions = try await planActions(userCommand: userCommand, perception: perception, optionalVisionJPEG: optionalVisionJPEG)
        return TaskPlan(status: .continue, actions: actions)
    }
}

// MARK: - Dual-Brain Slow Async Worker (Background Coding CLIs)

public enum SlowBrainBackend: String, Codable, Sendable, Equatable {
    case claudeCode
    case geminiCLI
    case codex
}

public struct SlowBrainTaskRequest: Codable, Sendable, Equatable {
    public let backend: SlowBrainBackend
    public let prompt: String
    public let workingDirectory: String?

    public init(backend: SlowBrainBackend, prompt: String, workingDirectory: String? = nil) {
        self.backend = backend
        self.prompt = prompt
        self.workingDirectory = workingDirectory
    }
}

public enum SlowBrainTaskUpdate: Sendable, Equatable {
    case started(backend: SlowBrainBackend)
    case progress(summary: String)
    case completed(summary: String)
    case failed(reason: String)
}

public protocol SlowBrainWorker: Sendable {
    func submit(_ request: SlowBrainTaskRequest) -> AsyncStream<SlowBrainTaskUpdate>
}
