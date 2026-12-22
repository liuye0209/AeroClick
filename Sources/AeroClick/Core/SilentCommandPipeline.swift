import CoreGraphics
import Foundation
import os

/// Minimal visual HUD feedback sink for silent voice direct-control (no chat text, no token stats).
@MainActor
public protocol SilentHUDFeedback: AnyObject {
    /// Displays a brief status pill at the top of the active display.
    /// Pass `nil` for `durationSeconds` to pin until replaced or cleared (e.g. while `⌥Space` is held).
    func showStatus(_ text: String, durationSeconds: Double?)
    func clear()
}

public enum SilentCommandResult: Sendable, Equatable {
    case emptyTranscript
    case fastPathExecuted(FastPathMatch)
    case appAdapterExecuted(AppAdapterMatch)
    case recipeExecuted(RecipeMatch)
    case slowBrainDispatched
    case llmExecuted(actionCount: Int, usedVisionLook: Bool)
    case awaitingConfirmation(reason: String)
    case cancelled
    case noActions
    case failed(String)
}

public enum PipelineExecutionRoute: String, Sendable, Equatable {
    case appAdapter = "app-adapter"
    case fastPath = "fast-path"
    case recipe = "recipe"
    case slowBrain = "slow-brain"
    case llm = "llm"
    case confirmation = "confirm"
}

public struct AdapterExecutionMetric: Sendable, Equatable {
    public let adapter: String
    public let elapsedMs: Int
    public let succeeded: Bool

    public init(adapter: String, elapsedMs: Int, succeeded: Bool) {
        self.adapter = adapter
        self.elapsedMs = elapsedMs
        self.succeeded = succeeded
    }
}

public struct ExecutionFailureDescriptor: Sendable, Equatable {
    public let category: String
    public let hudMessage: String
    public let isCancellation: Bool

    public init(category: String, hudMessage: String, isCancellation: Bool = false) {
        self.category = category
        self.hudMessage = hudMessage
        self.isCancellation = isCancellation
    }
}

/// A single consumer owns session creation, FIFO sends and finish. Closing the
/// stream after stopRecording() drains even a tail queued during the last send.
private final class LiveAudioPump: Sendable {
    private let input: AsyncStream<Data>.Continuation
    private let worker: Task<STTResult, Error>
    private let budget: OSAllocatedUnfairLock<PCMByteBudget>
    var recordingLimitExceeded: Bool { budget.withLock { $0.exceeded } }

    init(provider: any LiveSTTProvider, maxPCMBytes: Int) {
        self.budget = OSAllocatedUnfairLock(initialState: PCMByteBudget(limit: maxPCMBytes))
        let (chunks, input) = AsyncStream<Data>.makeStream()
        self.input = input
        worker = Task {
            defer { input.finish() }
            let session = try await Self.connect(provider)
            return try await withTaskCancellationHandler {
                do {
                    for await chunk in chunks {
                        try Task.checkCancellation()
                        await session.sendPCMChunk(chunk)
                    }
                    try Task.checkCancellation()
                    return try await session.finish()
                } catch {
                    await session.cancel()
                    throw error
                }
            } onCancel: {
                Task { await session.cancel() }
            }
        }
    }

    // Bound provider creation even if a connector ignores task cancellation.
    // The native session owns the handshake deadline once the socket exists.
    private static func connect(_ provider: any LiveSTTProvider) async throws -> any LiveSTTSession {
        let (sessions, result) = AsyncThrowingStream<any LiveSTTSession, Error>.makeStream()
        let starter = Task {
            do {
                try Task.checkCancellation()
                let session = try await provider.startSession()
                if case .terminated = result.yield(session) { await session.cancel() }
                result.finish()
            } catch {
                result.finish(throwing: error)
            }
        }
        let timeout = Task {
            try await Task.sleep(nanoseconds: GeminiLiveSTTProvider.defaultSetupTimeoutNanoseconds)
            result.finish(throwing: STTError.networkTimeout)
        }
        defer {
            result.finish()
            starter.cancel()
            timeout.cancel()
        }
        var iterator = sessions.makeAsyncIterator()
        guard let session = try await iterator.next() else { throw CancellationError() }
        return session
    }

    func enqueueSync(_ chunk: Data) {
        let accepted = budget.withLock { $0.accept(chunk) }
        if !accepted.isEmpty { input.yield(accepted) }
    }

    func finish() async throws -> STTResult {
        input.finish()
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            self.cancel()
        }
    }

    func cancel() {
        worker.cancel()
        input.finish()
    }
}

@MainActor
final class LiveCircuit {
    private enum State {
        case closed(failures: Int)
        case open(until: ContinuousClock.Instant)
        case halfOpen
    }

    private var state = State.closed(failures: 0)
    private let now: () -> ContinuousClock.Instant

    init(now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.now = now
    }

    func acquire() -> Bool {
        switch state {
        case .closed: return true
        case .halfOpen: return false
        case .open(let until):
            guard now() >= until else { return false }
            state = .halfOpen
            return true
        }
    }

    func fail() {
        switch state {
        case .closed(0): state = .closed(failures: 1)
        case .closed, .halfOpen: state = .open(until: now() + .seconds(60))
        case .open: break
        }
    }

    func succeed() { state = .closed(failures: 0) }

    func cancel() {
        // An interrupted probe gives the next turn its slot back.
        if case .halfOpen = state { state = .open(until: now()) }
    }
}

/// End-to-end silent voice direct-control pipeline:
/// Push-to-Talk listen -> Live/Batch STT -> local routing -> on-demand SoM + Pure-Action LLM ->
/// `ActionExecutor` silent execution -> 1.5s minimal top HUD flash.
@MainActor
public final class SilentCommandPipeline {
    public static let defaultHUDDurationSeconds: Double = 1.5
    public static let failureHUDDurationSeconds: Double = 2.5
    public static let defaultTapMaxRecordingDuration: Duration = .seconds(30)
    public static let defaultNoSpeechTimeoutSeconds: Double = 6.0

    private var wechatRunning = false
    var wechatUI: any WeChatUI = WeChatAX()
    private let searchEngine: String
    private let recorder: any VoiceRecorder
    private let sttProvider: any STTProvider
    private let liveCircuit = LiveCircuit()
    private(set) var latency = TurnLatency()
    // A cancelled provider can ignore cancellation until long after the next press.
    private weak var executingTrace: TurnLatency?

    private func noteLiveFailure(_ error: Error, turn: UUID) {
        guard turn == activeTurnID, !Task.isCancelled else { return }
        let reason: String
        switch error {
        case is CancellationError: reason = "cancelled"
        case STTError.networkError(URLError.cancelled.rawValue, _): reason = "cancelled"
        case STTError.networkTimeout: reason = "timeout"
        case STTError.emptyTranscript: reason = "missingFinalTranscript"
        case let STTError.httpError(code, _): reason = "http_\(code)"
        case let STTError.networkError(code, _): reason = "network_\(code)"
        case STTError.liveRecognitionFailed: reason = "socketFailure"
        case STTError.missingAPIKey: reason = "missingKey"
        case STTError.invalidEndpoint: reason = "invalidEndpoint"
        default: reason = "transportFailure"
        }
        if reason == "cancelled" { liveCircuit.cancel() } else { liveCircuit.fail() }
        latency.setIfAbsent("liveFailureStage", "handshake")
        latency.setIfAbsent("liveFallbackReason", reason)
    }

    private let liveSTTProvider: (any LiveSTTProvider)?
    private let aiProvider: any PureActionLLMProvider
    private let actionExecutor: ActionExecutor
    private let hud: any SilentHUDFeedback
    private let onBeginListeningPrewarm: (@Sendable () -> Void)?
    private let displayProvider: @MainActor () -> DisplayBounds
    private let activeBundleProvider: @MainActor () -> String?
    private let perceptionProvider: @Sendable (DisplayBounds) async -> CompiledPerception
    private let visionLookProvider: @Sendable (NormalizedRect?, DisplayBounds) async throws -> Data?
    private let micPermissionCheck: @MainActor () -> Bool
    private let onMissingMicPermission: @MainActor () -> Void
    private var activeTurnID = UUID()
    private var recipeCache: RecipeCache
    private let recipePersistenceURL: URL?

    private struct PendingRecipe: Sendable {
        let match: RecipeMatch
        let transcript: String
        let progress: ExecutionProgress
    }

    private struct PendingConfirmation: Sendable {
        let actions: [AssistantAction]
        let display: DisplayBounds
        let reason: String
        let hudSummary: String?
        let window: ConfirmationWindow?
        let target: SoMElement?
        let loop: MultiStepExecutionCoordinator?
        let recipe: PendingRecipe?
        let trace = TurnLatency.current

        init(actions: [AssistantAction], display: DisplayBounds, reason: String, hudSummary: String?,
             window: ConfirmationWindow? = nil, map: SoMElementMap = .empty, recipe: PendingRecipe? = nil,
             loop: MultiStepExecutionCoordinator? = nil) {
            self.actions = actions
            self.display = display
            self.reason = reason
            self.hudSummary = hudSummary
            self.window = window
            self.loop = loop
            self.recipe = recipe
            if case let .clickElement(id, _, _) = actions.first {
                target = map.element(for: id)
            } else {
                target = nil
            }
        }
    }

    public var stateMachine: AssistantStateMachine
    public var onSafeModeChanged: (@MainActor (AeroErrorCode?) -> Void)?
    public var onActivityChanged: (@MainActor (TriggerPipelineActivity) -> Void)?
    public private(set) var lastAdapterMetric: AdapterExecutionMetric?
    private var continuousRound = 0
    var isContinuousMode: Bool { continuousRound > 0 }
    private let triggerMode: VoiceTriggerMode
    private let tapMaxRecordingDuration: Duration?
    private let tapTimerSleep: @Sendable (Duration) async throws -> Void
    private let noSpeechTimeoutSeconds: Double
    private let noSpeechTimerSleep: @Sendable (Duration) async throws -> Void
    private let silenceEndpointMs: Int
    private var endpoint: RecordingEndpoint?
    private var tapMaxDurationTask: Task<Void, Never>?
    private var isRecording = false {
        didSet {
            if !isRecording {
                endpoint?.recordEnd(in: latency)
                endpoint?.cancel()
                endpoint = nil
                cancelTapMaxDurationTimer()
            }
        }
    }

    var hasActiveTapMaxDurationTimer: Bool {
        tapMaxDurationTask != nil
    }

    private var resolvedTapMaxRecordingDuration: Duration {
        if let configured = tapMaxRecordingDuration, configured > .zero {
            return configured
        }
        let bytes = recorder.maxPCMBytes
        if bytes > 0 {
            return .seconds(Double(bytes) / 32_000.0)
        }
        return Self.defaultTapMaxRecordingDuration
    }

    private func cancelTapMaxDurationTimer() {
        tapMaxDurationTask?.cancel()
        tapMaxDurationTask = nil
    }

    private func startTapMaxDurationTimer(turnID: UUID) {
        cancelTapMaxDurationTimer()
        let duration = resolvedTapMaxRecordingDuration
        let sleepFn = tapTimerSleep
        tapMaxDurationTask = Task { @MainActor [weak self] in
            do {
                try await sleepFn(duration)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.isRecording, self.activeTurnID == turnID else { return }
            self.tapMaxDurationTask = nil
            self.latency.set("recordingEndReason", "maxDuration")
            self.endListeningAndExecute()
        }
    }

    deinit {
        tapMaxDurationTask?.cancel()
        endpoint?.cancel()
    }
    private var isExecutingForegroundTurn = false
    private var activeExecutionTask: Task<Void, Never>?
    private var slowBrainTask: Task<Void, Never>?
    private var activeLiveAudioPump: LiveAudioPump?
    private weak var currentLoop: MultiStepExecutionCoordinator?
    private var pendingConfirmation: PendingConfirmation? {
        didSet {
            oldValue?.trace?.endConfirmation()
            pendingConfirmation?.trace?.beginConfirmation()
        }
    }
    private var lastFastPathScroll: ScrollMemory?
    private let nowProvider: @Sendable () -> Date
    private var lastReportedActivity: TriggerPipelineActivity = .idle

    public var currentTriggerActivity: TriggerPipelineActivity {
        if stateMachine.phase == .confirming || pendingConfirmation != nil {
            return .confirming
        }
        if isRecording || stateMachine.phase == .listening {
            return .listening
        }
        if wechatRunning || isExecutingForegroundTurn || stateMachine.isBusy || activeExecutionTask != nil || slowBrainTask != nil {
            return .busy
        }
        return .idle
    }

    private func notifyActivityChanged() {
        // Keep the settle delay busy so Esc and emergency stop cancel it like any other turn.
        if currentTriggerActivity == .idle, isContinuousMode {
            if latency.succeeded, continuousRound < 8, !Task.isCancelled, stateMachine.safeModeReason == nil {
                activeExecutionTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(450))
                    guard !Task.isCancelled, let self, self.isContinuousMode else { return }
                    self.activeExecutionTask = nil
                    self.beginListening(round: self.continuousRound + 1)
                }
            } else {
                continuousRound = 0
            }
        }
        let next = currentTriggerActivity
        guard next != lastReportedActivity else { return }
        lastReportedActivity = next
        onActivityChanged?(next)
    }

    public init(
        recorder: any VoiceRecorder,
        sttProvider: any STTProvider,
        liveSTTProvider: (any LiveSTTProvider)? = nil,
        aiProvider: any PureActionLLMProvider,
        actionExecutor: ActionExecutor,
        hud: any SilentHUDFeedback,
        searchEngine: String = "google",
        triggerMode: VoiceTriggerMode = .tapToTalk,
        silenceEndpointMs: Int = 800,
        safetyMode: ExecutionSafetyMode = .execute,
        recipeCache: RecipeCache = .withBuiltInRecipes,
        recipePersistenceURL: URL? = nil,
        enableParallelPerception _: Bool = false, // Compatibility only. Local routing must precede capture.
        onBeginListeningPrewarm: (@Sendable () -> Void)? = nil,
        displayProvider: @escaping @MainActor () -> DisplayBounds,
        activeBundleProvider: @escaping @MainActor () -> String? = { nil },
        perceptionProvider: @escaping @Sendable (DisplayBounds) async -> CompiledPerception,
        visionLookProvider: @escaping @Sendable (NormalizedRect?, DisplayBounds) async throws -> Data?,
        micPermissionCheck: @escaping @MainActor () -> Bool = { PermissionGate.shared.currentSnapshot().microphoneGranted },
        onMissingMicPermission: @escaping @MainActor () -> Void = {
            Task { @MainActor in
                _ = await PermissionGate.shared.request(.microphone, openSettingsAfterPrompt: true)
            }
        },
        nowProvider: @escaping @Sendable () -> Date = Date.init,
        tapMaxRecordingDuration: Duration? = nil,
        tapTimerSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        noSpeechTimeoutSeconds: Double = SilentCommandPipeline.defaultNoSpeechTimeoutSeconds,
        noSpeechTimerSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.searchEngine = searchEngine
        self.recorder = recorder
        self.sttProvider = sttProvider
        self.liveSTTProvider = liveSTTProvider
        self.aiProvider = aiProvider
        self.actionExecutor = actionExecutor
        self.triggerMode = triggerMode
        self.silenceEndpointMs = silenceEndpointMs
        self.tapMaxRecordingDuration = tapMaxRecordingDuration
        self.tapTimerSleep = tapTimerSleep
        self.noSpeechTimeoutSeconds = noSpeechTimeoutSeconds
        self.noSpeechTimerSleep = noSpeechTimerSleep
        self.hud = hud
        self.stateMachine = AssistantStateMachine(phase: .idle, safetyMode: safetyMode)
        self.recipeCache = recipeCache
        self.recipePersistenceURL = recipePersistenceURL
        self.onBeginListeningPrewarm = onBeginListeningPrewarm
        self.displayProvider = displayProvider
        self.activeBundleProvider = activeBundleProvider
        self.perceptionProvider = perceptionProvider
        self.visionLookProvider = visionLookProvider
        self.micPermissionCheck = micPermissionCheck
        self.onMissingMicPermission = onMissingMicPermission
        self.nowProvider = nowProvider
    }

    public func setSafetyMode(_ mode: ExecutionSafetyMode) {
        guard mode != stateMachine.safetyMode else { return }
        stateMachine.setSafetyMode(mode)
        if mode == .guideOnly && !isRecording {
            stopAutomation()
        }
    }

    public func enterSafeMode(reason: AeroErrorCode) {
        if isContinuousMode { cancelListeningWithoutExecution() }
        stateMachine.enterSafeMode(reason: reason)
        stopAutomation(outcome: "safeMode")
        AeroLogger.perception.error("Entered Safe Mode: \(reason.rawValue, privacy: .public)")
        onSafeModeChanged?(reason)
    }

    private func cancelExecutionTasks(outcome: String = "cancelled") {
        continuousRound = 0
        liveCircuit.cancel()
        activeTurnID = UUID()
        if let loop = currentLoop {
            executingTrace?.set("planningRounds", String(loop.plans))
            executingTrace?.set("executedSteps", String(loop.count))
        }
        executingTrace?.finish(outcome)
        executingTrace = nil
        pendingConfirmation?.trace?.finish(outcome)
        pendingConfirmation = nil
        activeExecutionTask?.cancel()
        activeExecutionTask = nil
        slowBrainTask?.cancel()
        slowBrainTask = nil
        isExecutingForegroundTurn = false
    }

    private func stopAutomation(outcome: String = "cancelled") {
        let wasRunning = activeExecutionTask != nil || slowBrainTask != nil || pendingConfirmation != nil
        cancelExecutionTasks(outcome: outcome)
        stateMachine.resetToIdle()
        if wasRunning { hud.clear() }
        notifyActivityChanged()
    }

    private func executeBatch(
        _ actions: [AssistantAction], on display: DisplayBounds, confirmFirstAction: Bool = false,
        progress: ExecutionProgress = ExecutionProgress()
    ) async throws -> ActionBatchOutcome {
        let actionStart = ContinuousClock.now
        defer { TurnLatency.current?.record("actionMs", since: actionStart) }
        var machine = stateMachine
        let mode = machine.safetyMode
        let reason = machine.safeModeReason
        let turn = activeTurnID
        let validate: @MainActor () throws -> Void = {
            try Task.checkCancellation()
            guard self.activeTurnID == turn, self.stateMachine.safetyMode == mode,
                  self.stateMachine.safeModeReason == reason else { throw CancellationError() }
        }
        progress.onCompleted = ActionJournal.shared.record
        let outcome = try await actionExecutor.execute(
            actions, on: display, stateMachine: &machine,
            confirmFirstAction: confirmFirstAction, progress: progress, validate: validate
        )
        try validate()
        // Only the phase belongs to the batch. Policy changes belong to the live pipeline.
        stateMachine = AssistantStateMachine(
            phase: machine.phase, safetyMode: stateMachine.safetyMode,
            overlayMode: stateMachine.overlayMode, safeModeReason: stateMachine.safeModeReason
        )
        return outcome
    }

    public func clearSafeMode() {
        stateMachine.exitSafeMode()
        AeroLogger.perception.info("Exited Safe Mode")
        onSafeModeChanged?(nil)
    }

    /// Prepares the audio engine at app startup without activating hardware input (zero idle mic dot).
    public func prepare() {
        do {
            try recorder.prepare()
        } catch {
            AeroLogger.audio.error("AudioRecorder prepare failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Routes high-level Right Option trigger events to the pipeline while enforcing tap-mode state guards.
    public func handleRightOptionEvent(_ event: RightOptionTriggerEvent) {
        switch event {
        case .beginListening:
            if triggerMode == .tapToTalk,
               currentTriggerActivity == .busy || currentTriggerActivity == .confirming
            {
                return
            }
            beginListening()
        case .enableContinuous:
            guard triggerMode == .tapToTalk, isRecording, stateMachine.safeModeReason == nil else { return }
            continuousRound = 1
            hud.showStatus("🎙️ 连说中", durationSeconds: nil)
        case .endListening:
            if isContinuousMode && !isRecording { _ = handleEscapeKey(); return }
            continuousRound = 0
            endListeningAndExecute()
        case .cancelHold:
            cancelListeningWithoutExecution()
        case .escapePressed:
            _ = handleEscapeKey()
        case .returnPressed:
            _ = handleReturnKey()
        }
    }

    /// Triggered on Push-to-Talk press.
    public func beginListening() { beginListening(round: 0) }

    private func beginListening(round: Int) {
        guard !isRecording else { return }

        cancelExecutionTasks()
        continuousRound = round
        stateMachine.resetToIdle()

        latency = TurnLatency()
        guard micPermissionCheck() else {
            latency.publish()
            latency.finish("micDenied")
            notifyActivityChanged()
            hud.showStatus("缺少麦克风权限", durationSeconds: Self.defaultHUDDurationSeconds)
            onMissingMicPermission()
            return
        }

        activeLiveAudioPump?.cancel()
        activeLiveAudioPump = nil

        onBeginListeningPrewarm?()

        let livePump: LiveAudioPump?
        if let liveProvider = liveSTTProvider, liveCircuit.acquire() {
            let pump = TurnLatency.$current.withValue(latency) {
                LiveAudioPump(provider: liveProvider, maxPCMBytes: recorder.maxPCMBytes)
            }
            livePump = pump
        } else {
            livePump = nil
            if liveSTTProvider != nil {
                latency.set("liveFallbackReason", "circuitOpen")
                AeroLogger.audio.warning("Live STT bypassed: circuitOpen")
            }
        }

        let turn = activeTurnID
        let endpoint = RecordingEndpoint(
            mode: triggerMode,
            maxBytes: recorder.maxPCMBytes,
            noSpeechTimeoutSeconds: noSpeechTimeoutSeconds,
            silenceMs: silenceEndpointMs,
            noSpeechSleep: noSpeechTimerSleep,
            enableMaxDurationTimer: triggerMode != .tapToTalk
        ) { [weak self] reason in
            guard let self, self.activeTurnID == turn else { return }
            self.latency.set("recordingEndReason", String(describing: reason))
            switch reason {
            case .noSpeechTimeout:
                self.handleNoSpeechTimeout(turnID: turn)
            case .speechEnded, .maxDuration, .manualStop:
                self.endListeningAndExecute()
            case .escapeCancelled:
                break
            }
        }
        self.endpoint = endpoint
        recorder.setPCMChunkHandler { chunk in
            livePump?.enqueueSync(chunk)
            endpoint.consume(chunk)
        }
        do {
            try recorder.startRecording()
            activeLiveAudioPump = livePump
            isRecording = true
            if triggerMode == .tapToTalk {
                startTapMaxDurationTimer(turnID: turn)
            }
            stateMachine.resetToIdle()
            try? stateMachine.transition(to: .listening)
            notifyActivityChanged()
            hud.showStatus(isContinuousMode ? "🎙️ 连说中" : "🎙️ 聆听中", durationSeconds: nil)
        } catch {
            recorder.setPCMChunkHandler(nil)
            livePump?.cancel()
            activeLiveAudioPump = nil
            isRecording = false
            stateMachine.resetToIdle()
            notifyActivityChanged()
            latency.publish()
            latency.finish("audioStartFailed")
            AeroLogger.audio.error("Failed to start audio recording: \(String(describing: error), privacy: .public)")
            let noInput = (error as? AudioRecorderError)?.errorCode == .audioRouteLost
            hud.showStatus(noInput ? "[AUDIO_ROUTE_LOST] 麦克风不可用" : "录音启动失败",
                           durationSeconds: Self.failureHUDDurationSeconds)
        }
    }

    func handleAudioRouteLost() {
        guard isRecording else { return }
        latency.set("failure", "audioRouteLost")
        cancelListeningWithoutExecution()
        hud.showStatus("[AUDIO_ROUTE_LOST] 输入设备已变更，请重新按键", durationSeconds: Self.failureHUDDurationSeconds)
    }

    private func discardRecording() {
        let start = ContinuousClock.now
        latency.publish(start: start)
        _ = recorder.stopRecording()
        latency.record("audioStopMs", since: start)
        latency.finish("cancelled")
    }

    /// Cancels an active voice capture silently when Right Option turns into a combo shortcut (`dirty`).
    public func cancelListeningWithoutExecution() {
        guard isRecording else { return }
        latency.setIfAbsent("recordingEndReason", "cancelled")
        isRecording = false
        recorder.setPCMChunkHandler(nil)
        activeLiveAudioPump?.cancel()
        activeLiveAudioPump = nil
        discardRecording()
        stateMachine.resetToIdle()
        hud.clear()
        notifyActivityChanged()
    }

    /// Cancels tap-to-talk capture cleanly when no speech onset occurred within the VAD timeout.
    private func handleNoSpeechTimeout(turnID: UUID) {
        guard isRecording, activeTurnID == turnID else { return }
        isRecording = false
        recorder.setPCMChunkHandler(nil)
        activeLiveAudioPump?.cancel()
        activeLiveAudioPump = nil
        let start = ContinuousClock.now
        latency.publish(start: start)
        _ = recorder.stopRecording()
        latency.record("audioStopMs", since: start)
        latency.finish("noSpeechTimeout")
        stateMachine.resetToIdle()
        if isContinuousMode { hud.clear() }
        else { hud.showStatus("未检测到语音，已取消", durationSeconds: Self.defaultHUDDurationSeconds) }
        notifyActivityChanged()
    }

    /// Triggered on Push-to-Talk release. Immediately stops capture, frees PCM buffers,
    /// finalizes streaming STT and routes the transcript before any screen capture.
    @discardableResult
    public func endListeningAndExecute() -> Task<Void, Never>? {
        guard isRecording else { return nil }
        latency.setIfAbsent("recordingEndReason", "manualStop")
        isRecording = false

        let turnStart = ContinuousClock.now
        let livePump = activeLiveAudioPump
        activeLiveAudioPump = nil
        let latency = self.latency
        latency.publish(start: turnStart)
        let wavData = recorder.stopRecording()
        latency.record("audioStopMs", since: turnStart)
        recorder.setPCMChunkHandler(nil)

        if recorder.recordingLimitExceeded || livePump?.recordingLimitExceeded == true ||
            wavData.count - 44 > recorder.maxPCMBytes {
            livePump?.cancel()
            stateMachine.resetToIdle()
            notifyActivityChanged()
            hud.showStatus("录音过长，已取消，请缩短指令", durationSeconds: Self.failureHUDDurationSeconds)
            latency.finish("audioLimit")
            return nil
        }

        let durationSeconds = AudioSampleAnalyzer.wavDurationSeconds(wavData)
        guard wavData.count > 44 else {
            livePump?.cancel()
            AeroLogger.audio.warning(
                "Rejected captured audio: empty WAV (bytes=\(wavData.count, privacy: .public), duration=0.00s)"
            )
            stateMachine.resetToIdle()
            hud.clear()
            hud.showStatus("识别失败：未录到音频", durationSeconds: 2.0)
            notifyActivityChanged()
            latency.finish("emptyAudio")
            return nil
        }

        let audioAnalysis = AudioSampleAnalyzer.analyzeWAV(wavData)
        AeroLogger.audio.info(
            "Captured audio ready for STT: bytes=\(wavData.count, privacy: .public) duration=\(String(format: "%.2f", durationSeconds), privacy: .public)s samples=\(audioAnalysis.sampleCount, privacy: .public) peak=\(String(format: "%.1f", audioAnalysis.peakDBFS), privacy: .public)dBFS rms=\(String(format: "%.1f", audioAnalysis.rmsDBFS), privacy: .public)dBFS"
        )
        if let audioError = audioAnalysis.errorCode {
            livePump?.cancel()
            AeroLogger.audio.warning(
                "Rejected captured audio [\(audioError.rawValue, privacy: .public)] (bytes=\(wavData.count, privacy: .public), duration=\(String(format: "%.2f", durationSeconds), privacy: .public)s, peakDBFS=\(String(format: "%.1f", audioAnalysis.peakDBFS), privacy: .public), rmsDBFS=\(String(format: "%.1f", audioAnalysis.rmsDBFS), privacy: .public))"
            )
            stateMachine.resetToIdle()
            notifyActivityChanged()
            let detail = (audioError == .micZeroSamples)
                ? "录到静音(全零)"
                : "音量过低(\(String(format: "%.0f", audioAnalysis.peakDBFS))dB)"
            hud.showStatus("[\(audioError.rawValue)] \(detail)", durationSeconds: 2.5)
            latency.finish("invalidAudio")
            return nil
        }

        try? stateMachine.transition(to: .thinking)
        hud.showStatus("⏳ 识别中", durationSeconds: nil)
        let stt = sttProvider
        let turnID = activeTurnID
        // Each task cancels only its own runner, never the next press.
        let runner = ActiveTurnRunner()
        isExecutingForegroundTurn = true
        notifyActivityChanged()

        let outerTask = Task { @MainActor [weak self] in
            defer { if Task.isCancelled { latency.finish("cancelled") } }
            guard !Task.isCancelled, self?.activeTurnID == turnID else {
                livePump?.cancel()
                latency.finish("cancelled")
                return
            }
            let innerTask = await TurnLatency.$current.withValue(latency) {
                await runner.startNewTurn { [weak self] in
                    guard !Task.isCancelled, await self?.activeTurnID == turnID else {
                        latency.finish("cancelled")
                        return
                    }
                    do {
                        let sttStart = ContinuousClock.now
                        let result: STTResult
                        let sttModeLabel: String
                        do {
                            defer { latency.record("sttTotalMs", since: sttStart) }
                            if let livePump {
                                do {
                                    defer { latency.record("liveFinalizeMs", since: sttStart) }
                                    result = try await livePump.finish()
                                    sttModeLabel = "live"
                                } catch {
                                    try Task.checkCancellation()
                                    guard await self?.activeTurnID == turnID else { throw CancellationError() }
                                    await self?.noteLiveFailure(error, turn: turnID)
                                    try Task.checkCancellation()
                                    let fallback = ContinuousClock.now
                                    defer { latency.record("sttFallbackMs", since: fallback) }
                                    AeroLogger.audio.warning("Live STT unavailable, retrying with complete batch WAV")
                                    result = try await stt.transcribe(wavData: wavData)
                                    sttModeLabel = "batch_fallback"
                                }
                            } else {
                                result = try await stt.transcribe(wavData: wavData)
                                sttModeLabel = "batch"
                            }
                        }
                        latency.set("sttTransport", result.provider.rawValue)
                        let sttMs = Self.elapsedMilliseconds(since: sttStart)
                        guard !Task.isCancelled else { return }
                        guard STTTranscriptCleaner.cleanAndValidate(result.text) != nil else {
                            throw STTError.emptyTranscript
                        }
                        let outcome = await self?.executeTranscriptInternal(
                            result.text,
                            sttMs: sttMs,
                            sttMode: sttModeLabel,
                            turnStart: turnStart,
                            turnID: turnID
                        )
                        latency.finish(outcome ?? .cancelled)
                    } catch {
                        livePump?.cancel()
                        guard !Task.isCancelled else { return }
                        latency.finish(error is CancellationError ? "cancelled" : "sttFailed")
                        let hudMessage = STTError.hudMessage(for: error)
                        AeroLogger.audio.error(
                            "STT pipeline failed: hud=\(hudMessage, privacy: .public) detail=\(String(describing: error), privacy: .public)"
                        )
                        await MainActor.run {
                            guard self?.activeTurnID == turnID, !Task.isCancelled else { return }
                            self?.stateMachine.resetToIdle()
                            self?.notifyActivityChanged()
                            self?.hud.showStatus(hudMessage, durationSeconds: 2.5)
                        }
                    }
                }
            }
            await withTaskCancellationHandler {
                await innerTask.value
            } onCancel: {
                livePump?.cancel()
                innerTask.cancel()
            }
            guard self?.activeTurnID == turnID else { return }
            self?.isExecutingForegroundTurn = false
            self?.activeExecutionTask = nil
            self?.notifyActivityChanged()
        }
        executingTrace = latency
        activeExecutionTask = outerTask
        notifyActivityChanged()
        return outerTask
    }

    /// Triggered on `Return` key press: executes pending high-risk actions ONLY while in `confirming` phase.
    @discardableResult
    public func handleReturnKey() -> Task<Void, Never>? {
        guard stateMachine.phase == .confirming, pendingConfirmation != nil, !isExecutingForegroundTurn else {
            return nil
        }
        // Reserve this prompt synchronously so queued Return events cannot
        // authorize the next prompt before it has been displayed.
        isExecutingForegroundTurn = true
        let task = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            _ = await self?.confirmPendingActions()
        }
        activeExecutionTask = task
        return task
    }

    /// Approves and executes the stored high-risk pending actions after explicit user confirmation (`Return`).
    @discardableResult
    public func confirmPendingActions() async -> SilentCommandResult {
        guard stateMachine.phase == .confirming, let pending = pendingConfirmation else {
            return .noActions
        }
        return await TurnLatency.$current.withValue(pending.trace) {
            let result = await confirm(pending)
            pending.trace?.finish(result)
            notifyActivityChanged()
            return result
        }
    }

    private func confirm(_ pending: PendingConfirmation) async -> SilentCommandResult {
        executingTrace = pending.trace
        let progress = pending.loop?.progress ?? pending.recipe?.progress ?? ExecutionProgress()
        let turnID = activeTurnID
        var current: Bool { !Task.isCancelled && activeTurnID == turnID }
        pendingConfirmation = nil
        isExecutingForegroundTurn = true
        notifyActivityChanged()
        defer {
            if current {
                isExecutingForegroundTurn = false
                activeExecutionTask = nil
            }
        }

        let stageStart = ContinuousClock.now
        do {
            try stateMachine.approveConfirmation()
            notifyActivityChanged()
            pending.loop?.resumeBudgetAfterConfirmation()
            if pending.loop?.isBudgetExhausted == true {
                stateMachine.resetToIdle()
                hud.showStatus("已达到90秒上限，已停止", durationSeconds: Self.failureHUDDurationSeconds)
                return .failed("timeout")
            }
            if pending.actions.isEmpty, let loop = pending.loop {
                return await runLoop(loop, display: pending.display, turnID: turnID)
            }
            progress.window = pending.window
            if case let .clickElement(id, _, _) = pending.actions.first, pending.target == nil {
                throw ActionExecutionError.elementNotFound(id)
            }
            if let window = pending.window {
                let scanStart = ContinuousClock.now
                let fresh = await perceptionProvider(pending.display)
                pending.trace?.record("perceptionMs", since: scanStart)
                guard current else { return .cancelled }
                if let reason = fresh.perceptionError { throw ActionExecutionError.safeModeActive(reason) }
                let foreground = activeBundleProvider()
                let unchanged: Bool
                if let target = pending.target {
                    unchanged = fresh.elementMap.element(for: target.id) == target &&
                        actionExecutor.currentElementMap.element(for: target.id) == target
                } else {
                    unchanged = fresh.elementMap == actionExecutor.currentElementMap
                }
                guard displayProvider() == pending.display,
                      foreground == nil || foreground == fresh.bundleIdentifier,
                      pending.loop?.matchesApprovalFrame(fresh) != false,
                      window == ConfirmationWindow(fresh), unchanged else {
                    stateMachine.resetToIdle()
                    hud.showStatus("目标已变化，请重新发出指令", durationSeconds: Self.failureHUDDurationSeconds)
                    return .cancelled
                }
            }
            let outcome = try await executeBatch(pending.actions, on: pending.display, confirmFirstAction: true, progress: progress)
            guard current else { return .cancelled }
            switch outcome {
            case let .completed(executedCount, _):
                if let recipe = pending.recipe {
                    return await finishRecipe(recipe.match, progress: progress, transcript: recipe.transcript, turnID: turnID,
                                              sttMs: 0, sttMode: "confirmed_recipe", turnStart: stageStart)
                }
                if let loop = pending.loop, loop.resumeAfterApproval(executedCount) {
                    return await runLoop(loop, display: pending.display, turnID: turnID)
                }
                let summary = pending.hudSummary ?? Self.summaryHUD(for: pending.actions)
                hud.showStatus(summary, durationSeconds: Self.defaultHUDDurationSeconds)
                return .llmExecuted(actionCount: executedCount, usedVisionLook: pending.loop?.usedVision ?? false)
            case let .awaitingConfirmation(_, remaining, reason):
                pending.loop?.pauseBudgetForConfirmation()
                pendingConfirmation = PendingConfirmation(
                    actions: remaining,
                    display: pending.display,
                    reason: reason,
                    hudSummary: pending.hudSummary,
                    window: pending.window, map: actionExecutor.currentElementMap, recipe: pending.recipe, loop: pending.loop
                )
                hud.showStatus("⚠️ 需确认: \(reason) (↵ 放行 / Esc 取消)", durationSeconds: nil)
                return .awaitingConfirmation(reason: reason)
            case let .stoppedDueToNoVisualChange(executedCount, _, _):
                hud.showStatus("已停止：画面未变化", durationSeconds: Self.defaultHUDDurationSeconds)
                return .llmExecuted(actionCount: executedCount, usedVisionLook: false)
            case .pausedByUserMouseMovement:
                hud.showStatus("⏸ 检测到鼠标移动，已暂停", durationSeconds: Self.defaultHUDDurationSeconds)
                return .cancelled
            }
        } catch let ActionExecutionError.safeModeActive(reason) {
            guard current else { return .cancelled }
            let descriptor = Self.describeExecutionFailure(
                ActionExecutionError.safeModeActive(reason),
                via: .confirmation
            )
            enterSafeMode(reason: reason)
            if progress.hasSideEffects { return stopPartialExecution(reason.rawValue) }
            Self.logExecutionFailure(
                descriptor,
                error: ActionExecutionError.safeModeActive(reason),
                via: .confirmation,
                elapsedMs: Self.elapsedMilliseconds(since: stageStart)
            )
            hud.showStatus(descriptor.hudMessage, durationSeconds: 3.5)
            return .failed(AeroErrorCode.safeModeActive.rawValue)
        } catch is CancellationError {
            guard current else { return .cancelled }
            stateMachine.emergencyStop()
            return .cancelled
        } catch {
            guard current else { return .cancelled }
            if progress.hasSideEffects { return stopPartialExecution() }
            let descriptor = Self.describeExecutionFailure(error, via: .confirmation)
            let elapsedMs = Self.elapsedMilliseconds(since: stageStart)
            if descriptor.isCancellation {
                stateMachine.emergencyStop()
                if !Task.isCancelled {
                    Self.logExecutionFailure(descriptor, error: error, via: .confirmation, elapsedMs: elapsedMs)
                    hud.showStatus(descriptor.hudMessage, durationSeconds: Self.defaultHUDDurationSeconds)
                }
                return .cancelled
            }
            stateMachine.resetToIdle()
            Self.logExecutionFailure(descriptor, error: error, via: .confirmation, elapsedMs: elapsedMs)
            hud.showStatus(descriptor.hudMessage, durationSeconds: Self.failureHUDDurationSeconds)
            return .failed(String(describing: error))
        }
    }

    /// Global `Esc` emergency brake:
    /// - Cancels pending high-risk confirmation and resets to `idle`.
    /// - Cancels any in-flight voice recording, STT/LLM turn, or macro execution via `Task.cancel()`,
    ///   clears the overlay, and flashes `⏹ 已中止`.
    /// - Returns `false` (no-op) when completely idle.
    @discardableResult
    public func handleEscapeKey() -> Bool {
        let wasConfirming = (stateMachine.phase == .confirming || pendingConfirmation != nil)
        let hadSlowBrain = (slowBrainTask != nil)
        let hadActiveWork = wechatRunning || isRecording || isExecutingForegroundTurn || stateMachine.isBusy || activeExecutionTask != nil || hadSlowBrain

        guard wasConfirming || hadActiveWork else {
            return false
        }

        if isRecording {
            latency.set("recordingEndReason", "escapeCancelled")
            isRecording = false
            recorder.setPCMChunkHandler(nil)
            discardRecording()
        }
        activeLiveAudioPump?.cancel()
        activeLiveAudioPump = nil

        let completed = currentLoop?.progress.completed ?? 0
        cancelExecutionTasks()

        if wasConfirming {
            stateMachine.cancelConfirmation()
        } else {
            stateMachine.emergencyStop()
        }
        notifyActivityChanged()
        hud.clear()
        hud.showStatus(completed > 0 ? "⏹ 已中止，已完成\(completed)步" : "⏹ 已中止", durationSeconds: Self.defaultHUDDurationSeconds)
        return true
    }

    /// Executes a recognized text command silently: 0-Token LocalFastPath first, then SoM + Pure-Action LLM.
    @discardableResult
    public func executeTranscript(_ rawTranscript: String) async -> SilentCommandResult {
        let trace = TurnLatency()
        trace.publish()
        return await TurnLatency.$current.withValue(trace) {
            let result = await executeTranscriptInternal(
                rawTranscript, sttMs: 0, sttMode: "text", turnStart: .now, turnID: activeTurnID
            )
            trace.finish(result)
            return result
        }
    }

    private func runWeChat(_ draft: WeChatDraft, display: DisplayBounds, turnID: UUID) async -> SilentCommandResult {
        guard !wechatRunning else { return .failed("blocked:busy") }
        wechatRunning = true
        defer { wechatRunning = false }
        AeroLogger.trigger.info("route=wechatRecipe")
        let check: TurnCheck = { [weak self] in
            guard let self, !Task.isCancelled, self.activeTurnID == turnID else { throw CancellationError() }
            guard self.stateMachine.safetyMode == .execute, self.stateMachine.safeModeReason == nil else {
                throw WeChatBlock.unsafeMode
            }
        }
        do {
            try check()
            guard !draft.message.isEmpty, draft.contact.count <= 64,
                  draft.contact.rangeOfCharacter(from: .controlCharacters) == nil else { throw WeChatBlock.invalidDraft }
            if stateMachine.phase == .listening { try stateMachine.transition(to: .thinking) }
            guard case .completed = try await executeBatch([.openApp(nameOrBundleId: "微信")], on: display)
            else { throw WeChatBlock.activation }
            let steps: [(Int, WeChatStep)] = [
                (350, .find), (150, .search(draft.contact)), (400, .enter(draft.contact)),
                (300, .draft(draft.contact, draft.message))
            ]
            for (delay, step) in steps {
                try check()
                try await Task.sleep(for: .milliseconds(delay))
                try check()
                try await wechatUI.perform(step, check: check)
            }
            try check()
            stateMachine.resetToIdle()
            let summary = "已填入微信，请核对（未发送）"
            hud.showStatus(summary, durationSeconds: Self.defaultHUDDurationSeconds)
            return .recipeExecuted(RecipeMatch(key: RecipeKey(bundleIdentifier: WeChatAX.bundle, intent: "wechatRecipe"),
                                               steps: [], hudSummary: summary))
        } catch {
            guard !Task.isCancelled, activeTurnID == turnID, !(error is CancellationError) else { return .cancelled }
            let reason = (error as? WeChatBlock) ?? .activation
            stateMachine.resetToIdle()
            AeroLogger.trigger.info("route=wechatRecipe blocked=\(reason.rawValue, privacy: .public)")
            hud.showStatus("微信操作已阻止，未发送", durationSeconds: Self.failureHUDDurationSeconds)
            return .failed("blocked:" + reason.rawValue)
        }
    }

    private func executeTranscriptInternal(
        _ rawTranscript: String,
        sttMs: Int,
        sttMode: String,
        turnStart: ContinuousClock.Instant,
        turnID: UUID
    ) async -> SilentCommandResult {
        var current: Bool { !Task.isCancelled && turnID == activeTurnID }
        defer {
            if current { notifyActivityChanged() }
        }
        guard current else { return .cancelled }
        let transcript = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !transcript.isEmpty else {
            stateMachine.resetToIdle()
            hud.showStatus("未识别到指令", durationSeconds: Self.defaultHUDDurationSeconds)
            return .emptyTranscript
        }

        if sttMode == "live" { liveCircuit.succeed() }
        let display = displayProvider()
        let activeBundleID = activeBundleProvider()

        if let draft = WeChatDraft.parse(transcript) {
            return await runWeChat(draft, display: display, turnID: turnID)
        }
        let local = LocalCommandRouter.match(transcript, activeBundleIdentifier: activeBundleID,
                                             lastScroll: lastFastPathScroll, now: nowProvider(), searchEngine: searchEngine,
                                             isApplication: { actionExecutor.canResolveApp(nameOrBundleId: $0) })
        if let search = local, search.searchURL != nil {
            AeroLogger.trigger.info("route=browserSearch")
            defer { stateMachine.resetToIdle() }
            do {
                try actionExecutor.openSearch(search, state: stateMachine)
                hud.showStatus(search.hudSummary, durationSeconds: Self.defaultHUDDurationSeconds)
                return .fastPathExecuted(search)
            } catch is CancellationError {
                return .cancelled
            } catch {
                let reason = stateMachine.safeModeReason != nil || stateMachine.safetyMode != .execute
                    ? "unsafeMode" : "openFailed"
                AeroLogger.trigger.info("route=browserSearch blocked=\(reason, privacy: .public)")
                hud.showStatus("未打开搜索", durationSeconds: Self.failureHUDDurationSeconds)
                return .failed("blocked:" + reason)
            }
        }
        hud.showStatus(transcript, durationSeconds: Self.defaultHUDDurationSeconds)
        let progress = ExecutionProgress()
        progress.fallbackBundle = activeBundleID
        // Stage 1: 0-Token Lightweight AppAdapter (native NSWorkspace fast-path or bounded osascript/shortcuts)
        if let adapterMatch = AppAdapter.match(transcript: transcript, activeBundleIdentifier: activeBundleID) {
            let adapterName = adapterMatch.command.adapterName
            let stageStart = ContinuousClock.now
            do {
                stateMachine.resetToIdle()
                try? stateMachine.transition(to: .thinking)
                let outcome = try await executeBatch([.appAdapter(adapterMatch.command)], on: display, progress: progress)
                guard current else { return .cancelled }
                let adapterMs = Self.elapsedMilliseconds(since: stageStart)
                lastAdapterMetric = AdapterExecutionMetric(adapter: adapterName, elapsedMs: adapterMs, succeeded: true)
                switch outcome {
                case .completed:
                    let totalMs = Self.elapsedMilliseconds(since: turnStart)
                    AeroLogger.trigger.info(
                        "Pipeline timing: via=app_adapter adapter=\(adapterName, privacy: .public) adapterMs=\(adapterMs, privacy: .public) sttMs=\(sttMs, privacy: .public) perceiveMs=0 planningWithLookMs=0 totalMs=\(totalMs, privacy: .public) sttMode=\(sttMode, privacy: .public)"
                    )
                    hud.showStatus(adapterMatch.hudSummary, durationSeconds: Self.defaultHUDDurationSeconds)
                    return .appAdapterExecuted(adapterMatch)
                case let .awaitingConfirmation(_, pendingActions, reason):
                    return await requestLocalConfirmation(pendingActions, on: display, reason: reason,
                            summary: adapterMatch.hudSummary, bundle: activeBundleID, turnID: turnID)
                case .stoppedDueToNoVisualChange:
                    hud.showStatus(adapterMatch.hudSummary, durationSeconds: Self.defaultHUDDurationSeconds)
                    return .appAdapterExecuted(adapterMatch)
                case .pausedByUserMouseMovement:
                    hud.showStatus("⏸ 检测到鼠标移动，已暂停", durationSeconds: Self.defaultHUDDurationSeconds)
                    return .cancelled
                }
            } catch is CancellationError {
                guard current else { return .cancelled }
                stateMachine.emergencyStop()
                return .cancelled
            } catch {
                guard current else { return .cancelled }
                let adapterMs = Self.elapsedMilliseconds(since: stageStart)
                lastAdapterMetric = AdapterExecutionMetric(adapter: adapterName, elapsedMs: adapterMs, succeeded: false)
                if progress.hasSideEffects { return stopPartialExecution() }
                if case let ActionExecutionError.safeModeActive(reason) = error {
                    enterSafeMode(reason: reason)
                    hud.showStatus("安全模式已阻止操作", durationSeconds: Self.failureHUDDurationSeconds)
                    return .failed(reason.rawValue)
                }
                let descriptor = Self.describeExecutionFailure(error, via: .appAdapter)
                Self.logExecutionFailure(
                    descriptor,
                    error: error,
                    via: .appAdapter,
                    elapsedMs: adapterMs,
                    fallingBack: true,
                    adapterName: adapterName
                )
                stateMachine.resetToIdle()
            }
        }

        // Stage 1.5: 0-Token Local Command Router (zero perception, zero screen capture, zero LLM)
        if let fastMatch = local {
            if case .openApp = fastMatch.action { AeroLogger.trigger.info("route=appFastPath") }
            if fastMatch.isStopCommand {
                let totalMs = Self.elapsedMilliseconds(since: turnStart)
                AeroLogger.trigger.info(
                    "Pipeline timing: via=fast-path sttMs=\(sttMs, privacy: .public) perceiveMs=0 planningWithLookMs=0 totalMs=\(totalMs, privacy: .public) sttMode=\(sttMode, privacy: .public)"
                )
                pendingConfirmation?.trace?.finish("cancelled")
                pendingConfirmation = nil
                slowBrainTask?.cancel()
                slowBrainTask = nil
                stateMachine.emergencyStop()
                hud.clear()
                hud.showStatus(fastMatch.hudSummary, durationSeconds: Self.defaultHUDDurationSeconds)
                return .cancelled
            }

            var shouldAttemptFastPath = true
            if case let .openApp(target) = fastMatch.action,
               stateMachine.safetyMode != .guideOnly,
               !actionExecutor.canResolveApp(nameOrBundleId: target)
            {
                AeroLogger.trigger.info(
                    "Fast-path fallback: fastPathMiss=app_not_found phase=precheck"
                )
                shouldAttemptFastPath = false
            }

            if shouldAttemptFastPath {
                let stageStart = ContinuousClock.now
                do {
                    if stateMachine.phase == .listening {
                        try stateMachine.transition(to: .thinking)
                    }
                    let outcome = try await executeBatch([fastMatch.action], on: display, progress: progress)
                    guard current else { return .cancelled }
                    switch outcome {
                    case .completed:
                        if case let .scroll(_, deltaX, deltaY) = fastMatch.action {
                            lastFastPathScroll = ScrollMemory(
                                deltaX: deltaX,
                                deltaY: deltaY,
                                timestamp: nowProvider(),
                                hudSummary: fastMatch.hudSummary
                            )
                        }
                        let totalMs = Self.elapsedMilliseconds(since: turnStart)
                        AeroLogger.trigger.info(
                            "Pipeline timing: via=fast-path sttMs=\(sttMs, privacy: .public) perceiveMs=0 planningWithLookMs=0 totalMs=\(totalMs, privacy: .public) sttMode=\(sttMode, privacy: .public)"
                        )
                        hud.showStatus(fastMatch.hudSummary, durationSeconds: Self.defaultHUDDurationSeconds)
                        return .fastPathExecuted(fastMatch)
                    case let .awaitingConfirmation(_, pendingActions, reason):
                        return await requestLocalConfirmation(pendingActions, on: display, reason: reason,
                            summary: fastMatch.hudSummary, bundle: activeBundleID, turnID: turnID)
                    case .stoppedDueToNoVisualChange:
                        hud.showStatus("已停止", durationSeconds: Self.defaultHUDDurationSeconds)
                        return .fastPathExecuted(fastMatch)
                    case .pausedByUserMouseMovement:
                        hud.showStatus("⏸ 检测到鼠标移动，已暂停", durationSeconds: Self.defaultHUDDurationSeconds)
                        return .cancelled
                    }
                } catch ActionExecutionError.appLaunchFailed {
                    guard current else { return .cancelled }
                    stateMachine.resetToIdle()
                    AeroLogger.trigger.info(
                        "Fast-path fallback: fastPathMiss=app_not_found phase=launch_failed elapsedMs=\(Self.elapsedMilliseconds(since: stageStart), privacy: .public)"
                    )
                } catch let ActionExecutionError.safeModeActive(reason) {
                    guard current else { return .cancelled }
                    let descriptor = Self.describeExecutionFailure(
                        ActionExecutionError.safeModeActive(reason),
                        via: .fastPath
                    )
                    enterSafeMode(reason: reason)
                    Self.logExecutionFailure(
                        descriptor,
                        error: ActionExecutionError.safeModeActive(reason),
                        via: .fastPath,
                        elapsedMs: Self.elapsedMilliseconds(since: stageStart)
                    )
                    hud.showStatus(descriptor.hudMessage, durationSeconds: 3.5)
                    return .failed(AeroErrorCode.safeModeActive.rawValue)
                } catch is CancellationError {
                    guard current else { return .cancelled }
                    stateMachine.emergencyStop()
                    return .cancelled
                } catch {
                    guard current else { return .cancelled }
                    let descriptor = Self.describeExecutionFailure(error, via: .fastPath)
                    let elapsedMs = Self.elapsedMilliseconds(since: stageStart)
                    if descriptor.isCancellation {
                        stateMachine.emergencyStop()
                        if !Task.isCancelled {
                            Self.logExecutionFailure(descriptor, error: error, via: .fastPath, elapsedMs: elapsedMs)
                            hud.showStatus(descriptor.hudMessage, durationSeconds: Self.defaultHUDDurationSeconds)
                        }
                        return .cancelled
                    }
                    stateMachine.resetToIdle()
                    Self.logExecutionFailure(descriptor, error: error, via: .fastPath, elapsedMs: elapsedMs)
                    hud.showStatus(descriptor.hudMessage, durationSeconds: Self.failureHUDDurationSeconds)
                    return .failed(String(describing: error))
                }
            }
        }

        // Stage 2: 0-Token Local Recipe Cache Replay + Local Post-Action Verification
        if let recipeMatch = recipeCache.match(transcript: transcript, activeBundleIdentifier: activeBundleID),
           !recipeMatch.actions.isEmpty
        {
            let stageStart = ContinuousClock.now
            do {
                stateMachine.resetToIdle()
                try? stateMachine.transition(to: .thinking)
                let actions = recipeMatch.actions
                var recipeWindow: ConfirmationWindow?
                let needsElements = actions.contains { action in
                    if case .clickElement = action { return true }
                    return false
                }
                if needsElements {
                    // An element ID is meaningful only in the map for this replay.
                    let scanStart = ContinuousClock.now
                    let snapshot = await perceptionProvider(display)
                    TurnLatency.current?.record("perceptionMs", since: scanStart)
                    guard current else { return .cancelled }
                    if let reason = snapshot.perceptionError { throw ActionExecutionError.safeModeActive(reason) }
                    guard displayProvider() == display, activeBundleProvider() == activeBundleID,
                          activeBundleID == nil || activeBundleID == snapshot.bundleIdentifier else {
                        stateMachine.resetToIdle()
                        hud.showStatus("目标已变化，请重新发出指令", durationSeconds: Self.failureHUDDurationSeconds)
                        return .cancelled
                    }
                    recipeWindow = ConfirmationWindow(snapshot)
                    progress.window = recipeWindow
                    actionExecutor.updateElementMap(snapshot.elementMap)
                }
                let outcome = try await executeBatch(actions, on: display, progress: progress)
                guard current else { return .cancelled }
                switch outcome {
                case .completed:
                    return await finishRecipe(recipeMatch, progress: progress, transcript: transcript, turnID: turnID,
                                              sttMs: sttMs, sttMode: sttMode, turnStart: turnStart)
                case let .awaitingConfirmation(_, pendingActions, reason):
                    pendingConfirmation = PendingConfirmation(
                        actions: pendingActions,
                        display: display,
                        reason: reason,
                        hudSummary: recipeMatch.hudSummary,
                        window: recipeWindow, map: actionExecutor.currentElementMap,
                        recipe: PendingRecipe(match: recipeMatch, transcript: transcript, progress: progress)
                    )
                    hud.showStatus("⚠️ 需确认: \(reason) (↵ 放行 / Esc 取消)", durationSeconds: nil)
                    return .awaitingConfirmation(reason: reason)
                case .stoppedDueToNoVisualChange:
                    hud.showStatus("已停止：画面未变化", durationSeconds: Self.defaultHUDDurationSeconds)
                    return .recipeExecuted(recipeMatch)
                case .pausedByUserMouseMovement:
                    hud.showStatus("⏸ 检测到鼠标移动，已暂停", durationSeconds: Self.defaultHUDDurationSeconds)
                    return .cancelled
                }
            } catch ActionExecutionError.destructiveCommand {
                guard current else { return .cancelled }
                stateMachine.resetToIdle()
                hud.showStatus("已阻止危险命令", durationSeconds: Self.failureHUDDurationSeconds)
                return .failed("command_blocked")
            } catch let ActionExecutionError.safeModeActive(reason) {
                guard current else { return .cancelled }
                enterSafeMode(reason: reason)
                if progress.hasSideEffects { return stopPartialExecution(reason.rawValue) }
                hud.showStatus("⚠️ 安全模式 [\(reason.rawValue)] 已禁用点击", durationSeconds: 3.5)
                return .failed(reason.rawValue)
            } catch is CancellationError {
                guard current else { return .cancelled }
                stateMachine.emergencyStop()
                return .cancelled
            } catch {
                guard current else { return .cancelled }
                if progress.hasSideEffects { return stopPartialExecution() }
                let descriptor = Self.describeExecutionFailure(error, via: .recipe)
                Self.logExecutionFailure(
                    descriptor,
                    error: error,
                    via: .recipe,
                    elapsedMs: Self.elapsedMilliseconds(since: stageStart),
                    fallingBack: true
                )
                stateMachine.resetToIdle()
            }
        }

        return await executeModel(transcript, on: display, sttMs: sttMs, sttMode: sttMode,
                                  turnStart: turnStart, turnID: turnID)
    }

    private func requestLocalConfirmation(
        _ actions: [AssistantAction], on display: DisplayBounds, reason: String,
        summary: String, bundle: String?, turnID: UUID
    ) async -> SilentCommandResult {
        let start = ContinuousClock.now
        let snapshot = await perceptionProvider(display)
        TurnLatency.current?.record("perceptionMs", since: start)
        guard !Task.isCancelled, activeTurnID == turnID else { return .cancelled }
        if let error = snapshot.perceptionError {
            enterSafeMode(reason: error)
            hud.showStatus("安全模式已阻止操作", durationSeconds: Self.failureHUDDurationSeconds)
            return .failed(error.rawValue)
        }
        guard display == displayProvider(), activeBundleProvider() == bundle,
              bundle == nil || snapshot.bundleIdentifier == bundle,
              !snapshot.windowAXFrame.isEmpty, stateMachine.phase == .confirming else {
            stateMachine.resetToIdle()
            hud.showStatus("目标已变化，请重新发出指令", durationSeconds: Self.failureHUDDurationSeconds)
            return .cancelled
        }
        actionExecutor.updateElementMap(snapshot.elementMap)
        pendingConfirmation = PendingConfirmation(actions: actions, display: display, reason: reason,
            hudSummary: summary, window: ConfirmationWindow(snapshot), map: snapshot.elementMap)
        hud.showStatus("⚠️ 需确认: \(reason) (↵ 放行 / Esc 取消)", durationSeconds: nil)
        return .awaitingConfirmation(reason: reason)
    }

    private func stopPartialExecution(_ reason: String = "partialExecution") -> SilentCommandResult {
        stateMachine.resetToIdle()
        hud.showStatus("已执行部分步骤，校验未通过，已停止以防重复操作", durationSeconds: Self.failureHUDDurationSeconds)
        return .failed(reason)
    }

    private func finishRecipe(
        _ match: RecipeMatch, progress: ExecutionProgress, transcript: String, turnID: UUID, sttMs: Int, sttMode: String,
        turnStart: ContinuousClock.Instant
    ) async -> SilentCommandResult {
        let verifyStart = ContinuousClock.now
        let verification = await actionExecutor.verifyExpectations(match.expectations)
        TurnLatency.current?.record("perceptionMs", since: verifyStart)
        guard !Task.isCancelled, turnID == activeTurnID else { return .cancelled }
        if let reason = verification.perceptionError {
            enterSafeMode(reason: reason)
            if progress.hasSideEffects { return stopPartialExecution(reason.rawValue) }
            hud.showStatus("⚠️ 安全模式 [\(reason.rawValue)] 已禁用点击", durationSeconds: 3.5)
            return .failed(reason.rawValue)
        }
        guard verification.passed else {
            if progress.hasSideEffects { return stopPartialExecution() }
            AeroLogger.trigger.info("Recipe verification mismatch; refreshing perception")
            return await executeModel(transcript, on: displayProvider(), sttMs: sttMs, sttMode: sttMode,
                                      turnStart: turnStart, turnID: turnID)
        }
        recipeCache.recordHit(for: match.key)
        if let url = recipePersistenceURL { try? RecipeCacheStore.save(recipeCache, to: url) }
        let totalMs = Self.elapsedMilliseconds(since: turnStart)
        AeroLogger.trigger.info(
            "Pipeline timing: via=recipe sttMs=\(sttMs, privacy: .public) perceiveMs=0 planningWithLookMs=0 totalMs=\(totalMs, privacy: .public) sttMode=\(sttMode, privacy: .public)"
        )
        hud.showStatus(match.hudSummary, durationSeconds: Self.defaultHUDDurationSeconds)
        return .recipeExecuted(match)
    }

    private func executeModel(
        _ transcript: String, on display: DisplayBounds, sttMs: Int, sttMode: String,
        turnStart: ContinuousClock.Instant, turnID: UUID
    ) async -> SilentCommandResult {
        var current: Bool { !Task.isCancelled && activeTurnID == turnID }
        guard current else { return .cancelled }
        // Stage 3: Slow-Brain Async Background Dispatch (`CLIBridgeProvider` — non-blocking, cancellable via `Esc`)
        if aiProvider.isSlowBrain {
            stateMachine.resetToIdle()
            slowBrainTask?.cancel()
            hud.showStatus("⏳ 后台执行中", durationSeconds: nil)

            let provider = aiProvider
            let perceptionFn = perceptionProvider
            let executor = actionExecutor

            executingTrace = TurnLatency.current
            slowBrainTask = Task { @MainActor [weak self] in
                let stageStart = ContinuousClock.now
                var terminal: String? = "cancelled"
                defer {
                    if let terminal { TurnLatency.current?.finish(terminal) }
                    if !Task.isCancelled {
                        self?.slowBrainTask = nil
                        self?.notifyActivityChanged()
                    }
                }
                do {
                    let firstScan = ContinuousClock.now
                    let perception = await perceptionFn(display)
                    TurnLatency.current?.record("perceptionMs", since: firstScan)
                    try Task.checkCancellation()
                    if let reason = perception.perceptionError {
                        throw ActionExecutionError.safeModeActive(reason)
                    }

                    terminal = "planningFailed"
                    let actions = try await provider.planActions(
                        userCommand: transcript,
                        perception: perception,
                        optionalVisionJPEG: nil
                    )
                    terminal = "cancelled"
                    try Task.checkCancellation()
                    guard !actions.isEmpty else {
                        terminal = "noActions"
                        self?.hud.showStatus("无可执行动作", durationSeconds: Self.defaultHUDDurationSeconds)
                        return
                    }

                    let secondScan = ContinuousClock.now
                    let fresh = await perceptionFn(display)
                    TurnLatency.current?.record("perceptionMs", since: secondScan)
                    try Task.checkCancellation()
                    guard let pipeline = self, pipeline.activeTurnID == turnID else { return }
                    if let reason = fresh.perceptionError {
                        throw ActionExecutionError.safeModeActive(reason)
                    }
                    let targetsUnchanged = actions.allSatisfy { action in
                        switch action {
                        case let .clickElement(id, _, _):
                            guard let old = perception.elementMap.element(for: id) else { return false }
                            return fresh.elementMap.element(for: id) == old
                        case .typeText, .hotkey, .shortcut, .click, .doubleClick, .clickAtPointer,
                             .scroll, .scrollStep, .scrollUntilText:
                            // Without a target ID, a changed screen invalidates the plan.
                            return fresh.elementMap == perception.elementMap
                        default:
                            return true
                        }
                    }
                    let foreground = pipeline.activeBundleProvider()
                    guard pipeline.displayProvider() == display,
                          foreground == nil || foreground == fresh.bundleIdentifier,
                          ConfirmationWindow(fresh) == ConfirmationWindow(perception),
                          targetsUnchanged else {
                        pipeline.hud.showStatus("目标已变化，请重新发出指令", durationSeconds: Self.failureHUDDurationSeconds)
                        return
                    }
                    executor.updateElementMap(fresh.elementMap)
                    terminal = "actionFailed"
                    let outcome = try await pipeline.executeBatch(actions, on: display)
                    try Task.checkCancellation()
                    switch outcome {
                    case .completed:
                        terminal = "success"
                        self?.hud.showStatus(Self.summaryHUD(for: actions), durationSeconds: Self.defaultHUDDurationSeconds)
                    case let .awaitingConfirmation(_, pendingActions, reason):
                        terminal = nil
                        self?.pendingConfirmation = PendingConfirmation(
                            actions: pendingActions,
                            display: display,
                            reason: reason,
                            hudSummary: Self.summaryHUD(for: actions),
                            window: ConfirmationWindow(fresh), map: executor.currentElementMap
                        )
                        self?.hud.showStatus("⚠️ 需确认: \(reason) (↵ 放行 / Esc 取消)", durationSeconds: nil)
                    case .stoppedDueToNoVisualChange:
                        terminal = "success"
                        self?.hud.showStatus("已停止：画面未变化", durationSeconds: Self.defaultHUDDurationSeconds)
                    case .pausedByUserMouseMovement:
                        terminal = "cancelled"
                        self?.hud.showStatus("⏸ 检测到鼠标移动，已暂停", durationSeconds: Self.defaultHUDDurationSeconds)
                    }
                } catch let ActionExecutionError.safeModeActive(reason) {
                    guard !Task.isCancelled else { terminal = "cancelled"; return }
                    let descriptor = Self.describeExecutionFailure(
                        ActionExecutionError.safeModeActive(reason),
                        via: .slowBrain
                    )
                    terminal = "safeMode"
                    self?.enterSafeMode(reason: reason)
                    Self.logExecutionFailure(
                        descriptor,
                        error: ActionExecutionError.safeModeActive(reason),
                        via: .slowBrain,
                        elapsedMs: Self.elapsedMilliseconds(since: stageStart)
                    )
                    self?.hud.showStatus(descriptor.hudMessage, durationSeconds: 3.5)
                } catch is CancellationError {
                    terminal = "cancelled"
                    return
                } catch {
                    guard !Task.isCancelled else { terminal = "cancelled"; return }
                    let descriptor = Self.describeExecutionFailure(error, via: .slowBrain)
                    let elapsedMs = Self.elapsedMilliseconds(since: stageStart)
                    if descriptor.isCancellation {
                        terminal = "cancelled"
                        return
                    }
                    Self.logExecutionFailure(descriptor, error: error, via: .slowBrain, elapsedMs: elapsedMs)
                    self?.hud.showStatus(descriptor.hudMessage, durationSeconds: Self.failureHUDDurationSeconds)
                }
            }
            return .slowBrainDispatched
        }

        let loop = MultiStepExecutionCoordinator(transcript)
        currentLoop = loop
        loop.startDeadline { [weak self, weak loop] in
            guard let self, let loop, self.currentLoop === loop, self.activeTurnID == turnID else { return }
            self.stopAutomation(outcome: "timeout")
            self.hud.showStatus("已达到90秒上限，已停止", durationSeconds: Self.failureHUDDurationSeconds)
        }
        return await runLoop(loop, display: display, turnID: turnID)
    }

    private func runLoop(_ loop: MultiStepExecutionCoordinator, display: DisplayBounds, turnID: UUID) async -> SilentCommandResult {
        var current: Bool { !Task.isCancelled && activeTurnID == turnID }
        let stageStart = ContinuousClock.now
        defer {
            TurnLatency.current?.set("planningRounds", String(loop.plans))
            TurnLatency.current?.set("executedSteps", String(loop.count))
        }
        do {
            stateMachine.resetToIdle()
            try stateMachine.transition(to: .thinking)
            let outcome = try await loop.run(
                display: display, planner: aiProvider, executor: actionExecutor,
                automate: stateMachine.safetyMode == .execute, foreground: activeBundleProvider,
                perceive: perceptionProvider, look: visionLookProvider, hud: hud,
                validate: {
                    guard current, self.displayProvider() == display else { throw CancellationError() }
                    if self.stateMachine.phase == .idle { try self.stateMachine.transition(to: .thinking) }
                }, execute: { actions in
                    try await self.executeBatch(actions, on: display, progress: loop.progress)
                })
            guard current else { return .cancelled }
            if case let .confirm(actions, reason, window) = outcome {
                if actions.isEmpty { try stateMachine.transition(to: .confirming) }
                pendingConfirmation = PendingConfirmation(
                    actions: actions, display: display, reason: reason, hudSummary: Self.summaryHUD(for: actions),
                    window: window, map: actionExecutor.currentElementMap, loop: loop
                )
                hud.showStatus(actions.isEmpty ? reason : "⚠️ 需确认: \(reason) (↵ 放行 / Esc 取消)", durationSeconds: nil)
                return .awaitingConfirmation(reason: reason)
            }
            stateMachine.resetToIdle()
            switch outcome {
            case .finished where !loop.evidence.isEmpty:
                hud.showStatus("✓ " + loop.evidence, durationSeconds: Self.defaultHUDDurationSeconds)
                return .llmExecuted(actionCount: loop.count, usedVisionLook: loop.usedVision)
            case .finished where loop.count > 0:
                hud.showStatus(Self.summaryHUD(for: loop.lastActions), durationSeconds: Self.defaultHUDDurationSeconds)
                return .llmExecuted(actionCount: loop.count, usedVisionLook: loop.usedVision)
            case .stopped(let reason, let message):
                TurnLatency.current?.set("failure", reason)
                hud.showStatus(message, durationSeconds: Self.failureHUDDurationSeconds)
                return .failed(reason)
            case .paused:
                hud.showStatus("⏸ 检测到鼠标移动，已暂停", durationSeconds: Self.defaultHUDDurationSeconds)
                return .cancelled
            case .repeatedLook:
                hud.showStatus("已补看一次，仍无法确定操作，已停止", durationSeconds: Self.failureHUDDurationSeconds)
                return .noActions
            default:
                hud.showStatus("无可执行动作", durationSeconds: Self.defaultHUDDurationSeconds)
                return .noActions
            }
        } catch let ActionExecutionError.safeModeActive(reason) {
            guard current else { return .cancelled }
            enterSafeMode(reason: reason)
            hud.showStatus("⚠️ 安全模式 [\(reason.rawValue)] 已禁用点击", durationSeconds: 3.5)
            return .failed(reason.rawValue)
        } catch is CancellationError {
            guard current else { return .cancelled }
            stateMachine.emergencyStop()
            return .cancelled
        } catch {
            guard current else { return .cancelled }
            let descriptor = Self.describeExecutionFailure(error, via: .llm, isVisionTurn: loop.usedVision)
            let elapsedMs = Self.elapsedMilliseconds(since: stageStart)
            if descriptor.isCancellation {
                stateMachine.emergencyStop()
                if !Task.isCancelled {
                    Self.logExecutionFailure(descriptor, error: error, via: .llm, elapsedMs: elapsedMs)
                    hud.showStatus(descriptor.hudMessage, durationSeconds: Self.defaultHUDDurationSeconds)
                }
                return .cancelled
            }
            stateMachine.resetToIdle()
            TurnLatency.current?.set("failure", loop.failureStage)
            Self.logExecutionFailure(descriptor, error: error, via: .llm, elapsedMs: elapsedMs)
            hud.showStatus(descriptor.hudMessage, durationSeconds: Self.failureHUDDurationSeconds)
            return .failed(String(describing: error))
        }
    }

    /// Maps any pipeline execution error to a concise, user-facing Chinese HUD phrase and structured failure category.
    public nonisolated static func describeExecutionFailure(
        _ error: Error,
        via route: PipelineExecutionRoute = .llm,
        isVisionTurn: Bool = false
    ) -> ExecutionFailureDescriptor {
        if error is CancellationError {
            return ExecutionFailureDescriptor(
                category: "user_cancelled",
                hudMessage: "操作已取消",
                isCancellation: true
            )
        }

        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled:
                return ExecutionFailureDescriptor(
                    category: "user_cancelled",
                    hudMessage: "操作已取消",
                    isCancellation: true
                )
            case .timedOut:
                return ExecutionFailureDescriptor(category: "llm_timeout", hudMessage: "LLM 请求超时")
            case .notConnectedToInternet, .networkConnectionLost:
                return ExecutionFailureDescriptor(category: "llm_network_offline", hudMessage: "LLM 网络未连接")
            case .cannotFindHost, .cannotConnectToHost:
                return ExecutionFailureDescriptor(category: "llm_host_unreachable", hudMessage: "无法连接 LLM 服务")
            case .secureConnectionFailed, .serverCertificateUntrusted:
                return ExecutionFailureDescriptor(category: "llm_tls_error", hudMessage: "LLM TLS/代理证书错误")
            default:
                return ExecutionFailureDescriptor(
                    category: "llm_network_error",
                    hudMessage: "LLM 网络错误(\(urlError.code.rawValue))"
                )
            }
        }

        if let aiError = error as? AIProviderError {
            switch aiError {
            case let .missingAPIKey(envVar):
                let trimmed = envVar.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed == "GEMINI_API_KEY" {
                    return ExecutionFailureDescriptor(
                        category: isVisionTurn ? "llm_vision_missing_api_key" : "llm_missing_api_key",
                        hudMessage: AppConfigStore.missingGeminiKey(stage: isVisionTurn ? "视觉" : "文本/AX")
                    )
                }
                if isVisionTurn {
                    let msg = trimmed.isEmpty ? "缺少视觉模型 API Key（视觉模式）" : "缺少 \(trimmed)（视觉模式）"
                    return ExecutionFailureDescriptor(category: "llm_vision_missing_api_key", hudMessage: msg)
                }
                let msg = trimmed.isEmpty ? "缺少 LLM API Key" : "缺少 LLM API Key (\(trimmed))"
                return ExecutionFailureDescriptor(category: "llm_missing_api_key", hudMessage: msg)
            case let .missingVisionAPIKey(provider, envVar):
                if provider == .gemini {
                    return ExecutionFailureDescriptor(
                        category: "llm_vision_missing_api_key",
                        hudMessage: AppConfigStore.missingGeminiKey(stage: "视觉")
                    )
                }
                let trimmed = envVar.trimmingCharacters(in: .whitespacesAndNewlines)
                let msg = trimmed.isEmpty ? "缺少视觉模型 API Key（视觉模式）" : "缺少 \(trimmed)（视觉模式）"
                return ExecutionFailureDescriptor(category: "llm_vision_missing_api_key", hudMessage: msg)
            case let .unsupportedProvider(detail):
                let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
                let msg = trimmed.isEmpty ? "当前模型路由暂未实现，请改用 OpenAI 兼容中转或 CLI 桥" : trimmed
                return ExecutionFailureDescriptor(category: "llm_unsupported_provider", hudMessage: msg)
            case .invalidEndpoint:
                return ExecutionFailureDescriptor(category: "llm_invalid_endpoint", hudMessage: "LLM 接口地址无效")
            case let .httpError(statusCode, _):
                let hudMsg = "LLM \(HTTPFailureKind.message(statusCode))"
                return ExecutionFailureDescriptor(category: "llm_http_\(statusCode)", hudMessage: hudMsg)
            case .emptyResponse:
                return ExecutionFailureDescriptor(category: "llm_empty_response", hudMessage: "LLM 响应为空")
            case .invalidActionJSON:
                return ExecutionFailureDescriptor(category: "llm_parse_failed", hudMessage: "LLM 响应解析失败")
            case let .plannerTimedOut(count):
                return ExecutionFailureDescriptor(category: "llm_timeout", hudMessage: "Gemini 规划超时（\(count) 次）")
            case .cliTimedOut:
                return ExecutionFailureDescriptor(category: "slow_brain_timeout", hudMessage: "后台指令超时")
            case .cliProcessFailed:
                return ExecutionFailureDescriptor(category: "slow_brain_process_failed", hudMessage: "后台命令执行出错")
            }
        }

        if error is DecodingError {
            return ExecutionFailureDescriptor(category: "llm_parse_failed", hudMessage: "LLM 响应解析失败")
        }

        if let sttError = error as? STTError {
            let category = switch sttError {
            case let .httpError(status, _): "stt_http_\(status)"
            case .decodingFailed: "stt_parse_failed"
            case .liveRecognitionFailed: "stt_live_failed"
            default: "stt_error"
            }
            return ExecutionFailureDescriptor(category: category, hudMessage: STTError.hudMessage(for: sttError))
        }

        if let actionError = error as? ActionExecutionError {
            switch actionError {
            case let .elementNotFound(id):
                return ExecutionFailureDescriptor(category: "element_not_found", hudMessage: "未找到目标元素 #\(id)")
            case let .safeModeActive(reason):
                return ExecutionFailureDescriptor(
                    category: "safe_mode_blocked",
                    hudMessage: "⚠️ 安全模式 [\(reason.rawValue)] 已拦截"
                )
            case .quitUnavailable:
                return ExecutionFailureDescriptor(category: "quit_unavailable", hudMessage: "应用未运行或无法退出")
            case .destructiveCommand:
                return ExecutionFailureDescriptor(category: "command_blocked", hudMessage: "已阻止危险命令")
            case let .appLaunchFailed(target):
                let resolved = AppAliasResolver.resolve(target).displayName
                let name = resolved.isEmpty ? target.trimmingCharacters(in: .whitespacesAndNewlines) : resolved
                let msg = name.isEmpty ? "目标应用不存在" : "目标应用不存在：\(name)"
                return ExecutionFailureDescriptor(category: "app_not_found", hudMessage: msg)
            case .invalidURL:
                return ExecutionFailureDescriptor(category: "invalid_url", hudMessage: "网址无效，无法打开")
            case let .unsupportedKey(key):
                return ExecutionFailureDescriptor(category: "unsupported_key", hudMessage: "不支持的按键：\(key)")
            case .eventCreationFailed:
                return ExecutionFailureDescriptor(category: "input_event_failed", hudMessage: "键鼠事件发送失败")
            }
        }

        if let captureError = error as? ScreenCaptureError {
            switch captureError {
            case .blackOrTransparentFrame:
                return ExecutionFailureDescriptor(
                    category: "screen_capture_black_frame",
                    hudMessage: "⚠️ 安全模式 [SCREEN_CAPTURE_BLACK_FRAME] 已拦截"
                )
            case .displayNotFound:
                return ExecutionFailureDescriptor(category: "display_not_found", hudMessage: "未找到目标显示器")
            default:
                return ExecutionFailureDescriptor(category: "screen_capture_failed", hudMessage: "屏幕捕获失败")
            }
        }

        if let aeroCode = error as? AeroErrorCode {
            if aeroCode == .safeModeActive {
                return ExecutionFailureDescriptor(
                    category: "safe_mode_blocked",
                    hudMessage: "⚠️ 安全模式 [SAFE_MODE_ACTIVE] 已拦截"
                )
            }
            return ExecutionFailureDescriptor(
                category: aeroCode.rawValue.lowercased(),
                hudMessage: "[\(aeroCode.rawValue)] \(aeroCode.userMessage)"
            )
        }

        if error is AssistantTransitionError {
            return ExecutionFailureDescriptor(category: "state_transition_error", hudMessage: "状态忙碌，请重试")
        }

        return ExecutionFailureDescriptor(
            category: "unexpected_\(route.rawValue)_error",
            hudMessage: "执行出错（详见日志）"
        )
    }

    private nonisolated static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let duration = start.duration(to: .now)
        let (seconds, attoseconds) = duration.components
        return max(0, Int(seconds * 1_000 + attoseconds / 1_000_000_000_000_000))
    }

    private nonisolated static func logExecutionFailure(
        _ descriptor: ExecutionFailureDescriptor,
        error: Error,
        via route: PipelineExecutionRoute,
        elapsedMs: Int,
        fallingBack: Bool = false,
        adapterName: String? = nil
    ) {
        let safeDetail = DiagnosticReportRedactor.redact(String(describing: error))
        let adapterSuffix = adapterName.map { " adapter=\($0) adapterMs=\(elapsedMs)" } ?? ""
        if fallingBack {
            AeroLogger.trigger.warning(
                "Pipeline stage failed (fallback): via=\(route.rawValue, privacy: .public)\(adapterSuffix, privacy: .public) category=\(descriptor.category, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public) hud=\(descriptor.hudMessage, privacy: .public) detail=\(safeDetail, privacy: .public)"
            )
        } else {
            AeroLogger.trigger.error(
                "Pipeline execution failed: via=\(route.rawValue, privacy: .public)\(adapterSuffix, privacy: .public) category=\(descriptor.category, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public) hud=\(descriptor.hudMessage, privacy: .public) detail=\(safeDetail, privacy: .public)"
            )
        }
    }

    private static func summaryHUD(for actions: [AssistantAction]) -> String {
        if actions.count == 1, case let .openApp(target) = actions[0] {
            let name = AppAliasResolver.resolve(target).displayName
            return "✓ 已打开 \(name)"
        }
        if actions.count == 1, case .openURL = actions[0] {
            return "✓ 已打开网页"
        }
        return "✓ 已执行"
    }
}
