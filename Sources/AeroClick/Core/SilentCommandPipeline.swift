import CoreGraphics
import Foundation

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

/// End-to-end silent voice direct-control orchestrator (只干活、不说话):
/// Hold Right Option -> 16kHz mono WAV capture -> Cloud-first STT ->
/// 0-Token `LocalFastPath` -> (miss) `PerceptionCompiler` SoM manifest + Pure-Action LLM ->
/// Lock-safe FIFO PCM pump bridging synchronous audio-tap callbacks into an async `LiveSTTSession`.
private final class LiveAudioPump: @unchecked Sendable {
    private let provider: any LiveSTTProvider
    private let lock = NSLock()
    private var pendingChunks: [Data] = []
    private var drainScheduled = false
    private var isCancelled = false

    private actor SessionCoordinator {
        private let provider: any LiveSTTProvider
        private var session: (any LiveSTTSession)?
        private var startTask: Task<(any LiveSTTSession)?, Never>?
        private var cancelled = false

        init(provider: any LiveSTTProvider) {
            self.provider = provider
        }

        func start() {
            let prov = provider
            startTask = Task {
                do {
                    return try await prov.startSession()
                } catch {
                    AeroLogger.audio.warning(
                        "Live STT session start failed (will fallback to batch STT): \(String(describing: error), privacy: .public)"
                    )
                    return nil
                }
            }
        }

        func ensureSession() async -> (any LiveSTTSession)? {
            guard !cancelled else { return nil }
            if let session { return session }
            if startTask == nil {
                start()
            }
            guard let startTask else { return nil }
            let created = await startTask.value
            if cancelled {
                if let created { await created.cancel() }
                return nil
            }
            self.session = created
            return created
        }

        func send(_ chunks: [Data]) async {
            guard !cancelled, !chunks.isEmpty, let active = await ensureSession() else { return }
            for chunk in chunks {
                guard !cancelled else { return }
                await active.sendPCMChunk(chunk)
            }
        }

        func finish(remainingChunks: [Data]) async throws -> STTResult {
            guard !cancelled else { throw CancellationError() }
            guard let active = await ensureSession() else {
                throw STTError.recognitionFailed("Live STT session unavailable")
            }
            for chunk in remainingChunks {
                guard !cancelled else { throw CancellationError() }
                await active.sendPCMChunk(chunk)
            }
            return try await active.finish()
        }

        func cancel() async {
            cancelled = true
            startTask?.cancel()
            if let session {
                await session.cancel()
                self.session = nil
            }
        }
    }

    private let coordinator: SessionCoordinator

    init(provider: any LiveSTTProvider) {
        self.provider = provider
        self.coordinator = SessionCoordinator(provider: provider)
    }

    func start() {
        let coord = coordinator
        Task {
            await coord.start()
        }
    }

    func enqueueSync(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        guard !isCancelled else {
            lock.unlock()
            return
        }
        pendingChunks.append(chunk)
        let shouldSchedule = !drainScheduled
        if shouldSchedule {
            drainScheduled = true
        }
        lock.unlock()

        if shouldSchedule {
            Task { [weak self] in
                await self?.drainLoop()
            }
        }
    }

    private func drainLoop() async {
        while true {
            let batch = takePendingChunks(resetScheduleIfEmpty: true)
            if batch.isEmpty {
                return
            }
            await coordinator.send(batch)
        }
    }

    private func takePendingChunks(resetScheduleIfEmpty: Bool) -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        if pendingChunks.isEmpty {
            if resetScheduleIfEmpty {
                drainScheduled = false
            }
            return []
        }
        let chunks = pendingChunks
        pendingChunks.removeAll(keepingCapacity: true)
        return chunks
    }

    func finish() async throws -> STTResult {
        let tail = takePendingChunks(resetScheduleIfEmpty: true)
        return try await coordinator.finish(remainingChunks: tail)
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        pendingChunks.removeAll(keepingCapacity: false)
        drainScheduled = false
        lock.unlock()

        let coord = coordinator
        Task {
            await coord.cancel()
        }
    }
}

/// End-to-end silent voice direct-control pipeline:
/// Push-to-Talk listen -> Live/Batch STT -> 0-Token Fast Path OR Parallel SoM + Pure-Action LLM ->
/// `ActionExecutor` silent execution -> 1.5s minimal top HUD flash.
@MainActor
public final class SilentCommandPipeline {
    public static let defaultHUDDurationSeconds: Double = 1.5
    public static let failureHUDDurationSeconds: Double = 2.5

    private let recorder: any VoiceRecorder
    private let sttProvider: any STTProvider
    private let liveSTTProvider: (any LiveSTTProvider)?
    private let aiProvider: any PureActionLLMProvider
    private let actionExecutor: ActionExecutor
    private let hud: any SilentHUDFeedback
    private let enableParallelPerception: Bool
    private let onBeginListeningPrewarm: (@Sendable () -> Void)?
    private let displayProvider: @MainActor () -> DisplayBounds
    private let activeBundleProvider: @MainActor () -> String?
    private let perceptionProvider: @Sendable (DisplayBounds) async -> CompiledPerception
    private let visionLookProvider: @Sendable (NormalizedRect?, DisplayBounds) async throws -> Data?
    private let micPermissionCheck: @MainActor () -> Bool
    private let onMissingMicPermission: @MainActor () -> Void
    private let turnRunner = ActiveTurnRunner()
    private var recipeCache: RecipeCache
    private let recipePersistenceURL: URL?

    private struct PendingConfirmation: Sendable {
        let actions: [AssistantAction]
        let display: DisplayBounds
        let reason: String
        let hudSummary: String?
    }

    public var stateMachine: AssistantStateMachine
    public var onSafeModeChanged: (@MainActor (AeroErrorCode?) -> Void)?
    public var onActivityChanged: (@MainActor (TriggerPipelineActivity) -> Void)?
    public private(set) var lastAdapterMetric: AdapterExecutionMetric?
    private var isRecording = false
    private var isExecutingForegroundTurn = false
    private var activeExecutionTask: Task<Void, Never>?
    private var slowBrainTask: Task<Void, Never>?
    private var activeLiveAudioPump: LiveAudioPump?
    private var pendingConfirmation: PendingConfirmation?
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
        if isExecutingForegroundTurn || stateMachine.isBusy || activeExecutionTask != nil || slowBrainTask != nil {
            return .busy
        }
        return .idle
    }

    private func notifyActivityChanged() {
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
        safetyMode: ExecutionSafetyMode = .execute,
        recipeCache: RecipeCache = .withBuiltInRecipes,
        recipePersistenceURL: URL? = nil,
        enableParallelPerception: Bool = false,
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
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.recorder = recorder
        self.sttProvider = sttProvider
        self.liveSTTProvider = liveSTTProvider
        self.aiProvider = aiProvider
        self.actionExecutor = actionExecutor
        self.hud = hud
        self.stateMachine = AssistantStateMachine(phase: .idle, safetyMode: safetyMode)
        self.recipeCache = recipeCache
        self.recipePersistenceURL = recipePersistenceURL
        self.enableParallelPerception = enableParallelPerception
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
        stateMachine.setSafetyMode(mode)
    }

    public func enterSafeMode(reason: AeroErrorCode) {
        stateMachine.enterSafeMode(reason: reason)
        AeroLogger.perception.error("Entered Safe Mode: \(reason.rawValue, privacy: .public)")
        onSafeModeChanged?(reason)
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

    /// Triggered on Push-to-Talk press.
    public func beginListening() {
        guard !isRecording else { return }

        pendingConfirmation = nil
        activeExecutionTask?.cancel()
        activeExecutionTask = nil
        Task {
            await turnRunner.cancelActiveTurn()
        }

        guard micPermissionCheck() else {
            hud.showStatus("缺少麦克风权限", durationSeconds: Self.defaultHUDDurationSeconds)
            onMissingMicPermission()
            return
        }

        activeLiveAudioPump?.cancel()
        activeLiveAudioPump = nil

        onBeginListeningPrewarm?()

        let livePump: LiveAudioPump?
        if let liveProvider = liveSTTProvider {
            let pump = LiveAudioPump(provider: liveProvider)
            pump.start()
            recorder.setPCMChunkHandler { chunk in
                pump.enqueueSync(chunk)
            }
            livePump = pump
        } else {
            recorder.setPCMChunkHandler(nil)
            livePump = nil
        }

        do {
            try recorder.startRecording()
            activeLiveAudioPump = livePump
            isRecording = true
            stateMachine.resetToIdle()
            try? stateMachine.transition(to: .listening)
            notifyActivityChanged()
            hud.showStatus("🎙️ 聆听中", durationSeconds: nil)
        } catch {
            recorder.setPCMChunkHandler(nil)
            livePump?.cancel()
            activeLiveAudioPump = nil
            isRecording = false
            stateMachine.resetToIdle()
            notifyActivityChanged()
            AeroLogger.audio.error("Failed to start audio recording: \(String(describing: error), privacy: .public)")
            hud.showStatus("录音启动失败", durationSeconds: Self.defaultHUDDurationSeconds)
        }
    }

    /// Cancels an active voice capture silently when Right Option turns into a combo shortcut (`dirty`).
    public func cancelListeningWithoutExecution() {
        guard isRecording else { return }
        isRecording = false
        recorder.setPCMChunkHandler(nil)
        activeLiveAudioPump?.cancel()
        activeLiveAudioPump = nil
        _ = recorder.stopRecording()
        stateMachine.resetToIdle()
        hud.clear()
        notifyActivityChanged()
    }

    /// Triggered on Push-to-Talk release. Immediately stops capture, frees PCM buffers,
    /// finalizes streaming STT (with seamless batch fallback), and optionally overlaps foreground perception.
    @discardableResult
    public func endListeningAndExecute() -> Task<Void, Never>? {
        guard isRecording else { return nil }
        isRecording = false

        let turnStart = ContinuousClock.now
        let livePump = activeLiveAudioPump
        activeLiveAudioPump = nil
        let wavData = recorder.stopRecording()
        recorder.setPCMChunkHandler(nil)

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
            return nil
        }

        try? stateMachine.transition(to: .thinking)
        hud.showStatus("⏳ 识别中", durationSeconds: nil)
        let stt = sttProvider
        let runner = turnRunner
        let shouldSpeculatePerception = enableParallelPerception && !aiProvider.isSlowBrain
        let capturedDisplay = displayProvider()
        let perceptionFn = perceptionProvider
        isExecutingForegroundTurn = true
        notifyActivityChanged()

        let outerTask = Task { @MainActor [weak self] in
            let innerTask = await runner.startNewTurn { [weak self] in
                let speculativePerception: Task<CompiledPerception, Never>? = shouldSpeculatePerception
                    ? Task { await perceptionFn(capturedDisplay) }
                    : nil

                do {
                    let sttStart = ContinuousClock.now
                    let result: STTResult
                    let sttModeLabel: String
                    if let livePump {
                        do {
                            result = try await livePump.finish()
                            sttModeLabel = "live"
                        } catch is CancellationError {
                            speculativePerception?.cancel()
                            throw CancellationError()
                        } catch {
                            guard !Task.isCancelled else {
                                speculativePerception?.cancel()
                                throw CancellationError()
                            }
                            AeroLogger.audio.warning(
                                "STT live failed (\(String(describing: error), privacy: .public)); seamlessly falling back to batch STT"
                            )
                            result = try await stt.transcribe(wavData: wavData)
                            sttModeLabel = "batch_fallback"
                        }
                    } else {
                        result = try await stt.transcribe(wavData: wavData)
                        sttModeLabel = "batch"
                    }
                    let sttMs = Self.elapsedMilliseconds(since: sttStart)
                    guard !Task.isCancelled else {
                        speculativePerception?.cancel()
                        return
                    }
                    _ = await self?.executeTranscriptInternal(
                        result.text,
                        precomputedDisplay: capturedDisplay,
                        speculativePerception: speculativePerception,
                        sttMs: sttMs,
                        sttMode: sttModeLabel,
                        turnStart: turnStart
                    )
                } catch is CancellationError {
                    speculativePerception?.cancel()
                    livePump?.cancel()
                    return
                } catch {
                    speculativePerception?.cancel()
                    livePump?.cancel()
                    guard !Task.isCancelled else { return }
                    let hudMessage = STTError.hudMessage(for: error)
                    AeroLogger.audio.error(
                        "STT pipeline failed: hud=\(hudMessage, privacy: .public) detail=\(String(describing: error), privacy: .public)"
                    )
                    await MainActor.run {
                        self?.stateMachine.resetToIdle()
                        self?.notifyActivityChanged()
                        self?.hud.showStatus(hudMessage, durationSeconds: 2.5)
                    }
                }
            }
            await withTaskCancellationHandler {
                await innerTask.value
            } onCancel: {
                livePump?.cancel()
                innerTask.cancel()
            }
            self?.isExecutingForegroundTurn = false
            self?.activeExecutionTask = nil
            self?.notifyActivityChanged()
        }
        activeExecutionTask = outerTask
        notifyActivityChanged()
        return outerTask
    }

    /// Triggered on `Return` key press: executes pending high-risk actions ONLY while in `confirming` phase.
    @discardableResult
    public func handleReturnKey() -> Task<Void, Never>? {
        guard stateMachine.phase == .confirming, pendingConfirmation != nil else {
            return nil
        }
        let task = Task { @MainActor [weak self] in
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
        pendingConfirmation = nil
        isExecutingForegroundTurn = true
        notifyActivityChanged()
        defer {
            isExecutingForegroundTurn = false
            activeExecutionTask = nil
            notifyActivityChanged()
        }

        let stageStart = ContinuousClock.now
        do {
            try stateMachine.approveConfirmation()
            var machine = stateMachine
            let outcome = try await actionExecutor.execute(
                pending.actions,
                on: pending.display,
                stateMachine: &machine,
                allowHighRisk: true
            )
            stateMachine = machine
            switch outcome {
            case let .completed(executedCount, _):
                let summary = pending.hudSummary ?? Self.summaryHUD(for: pending.actions)
                hud.showStatus(summary, durationSeconds: Self.defaultHUDDurationSeconds)
                return .llmExecuted(actionCount: executedCount, usedVisionLook: false)
            case let .awaitingConfirmation(_, remaining, reason):
                pendingConfirmation = PendingConfirmation(
                    actions: remaining,
                    display: pending.display,
                    reason: reason,
                    hudSummary: pending.hudSummary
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
            let descriptor = Self.describeExecutionFailure(
                ActionExecutionError.safeModeActive(reason),
                via: .confirmation
            )
            enterSafeMode(reason: reason)
            Self.logExecutionFailure(
                descriptor,
                error: ActionExecutionError.safeModeActive(reason),
                via: .confirmation,
                elapsedMs: Self.elapsedMilliseconds(since: stageStart)
            )
            hud.showStatus(descriptor.hudMessage, durationSeconds: 3.5)
            return .failed(AeroErrorCode.safeModeActive.rawValue)
        } catch is CancellationError {
            stateMachine.emergencyStop()
            return .cancelled
        } catch {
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
        let hadActiveWork = isRecording || isExecutingForegroundTurn || stateMachine.isBusy || activeExecutionTask != nil || hadSlowBrain

        guard wasConfirming || hadActiveWork else {
            return false
        }

        if isRecording {
            isRecording = false
            recorder.setPCMChunkHandler(nil)
            _ = recorder.stopRecording()
        }
        activeLiveAudioPump?.cancel()
        activeLiveAudioPump = nil

        pendingConfirmation = nil
        activeExecutionTask?.cancel()
        activeExecutionTask = nil
        slowBrainTask?.cancel()
        slowBrainTask = nil
        isExecutingForegroundTurn = false
        Task {
            await turnRunner.cancelActiveTurn()
        }

        if wasConfirming {
            stateMachine.cancelConfirmation()
        } else {
            stateMachine.emergencyStop()
        }
        notifyActivityChanged()
        hud.clear()
        hud.showStatus("⏹ 已中止", durationSeconds: Self.defaultHUDDurationSeconds)
        return true
    }

    /// Executes a recognized text command silently: 0-Token LocalFastPath first, then SoM + Pure-Action LLM.
    @discardableResult
    public func executeTranscript(_ rawTranscript: String) async -> SilentCommandResult {
        await executeTranscriptInternal(
            rawTranscript,
            precomputedDisplay: nil,
            speculativePerception: nil,
            sttMs: 0,
            sttMode: "text",
            turnStart: ContinuousClock.now
        )
    }

    private func executeTranscriptInternal(
        _ rawTranscript: String,
        precomputedDisplay: DisplayBounds?,
        speculativePerception: Task<CompiledPerception, Never>?,
        sttMs: Int,
        sttMode: String,
        turnStart: ContinuousClock.Instant
    ) async -> SilentCommandResult {
        defer { notifyActivityChanged() }
        let transcript = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !transcript.isEmpty else {
            speculativePerception?.cancel()
            stateMachine.resetToIdle()
            hud.showStatus("未识别到指令", durationSeconds: Self.defaultHUDDurationSeconds)
            return .emptyTranscript
        }

        let display = precomputedDisplay ?? displayProvider()
        let activeBundleID = activeBundleProvider()

        // Stage 1: 0-Token Lightweight AppAdapter (native NSWorkspace fast-path or bounded osascript/shortcuts)
        if let adapterMatch = AppAdapter.match(transcript: transcript, activeBundleIdentifier: activeBundleID) {
            let adapterName = adapterMatch.command.adapterName
            let stageStart = ContinuousClock.now
            do {
                stateMachine.resetToIdle()
                try? stateMachine.transition(to: .thinking)
                var machine = stateMachine
                let outcome = try await actionExecutor.execute(
                    [.appAdapter(adapterMatch.command)],
                    on: display,
                    stateMachine: &machine
                )
                stateMachine = machine
                let adapterMs = Self.elapsedMilliseconds(since: stageStart)
                lastAdapterMetric = AdapterExecutionMetric(adapter: adapterName, elapsedMs: adapterMs, succeeded: true)
                speculativePerception?.cancel()
                switch outcome {
                case .completed:
                    let totalMs = Self.elapsedMilliseconds(since: turnStart)
                    AeroLogger.trigger.info(
                        "Pipeline timing: via=app_adapter adapter=\(adapterName, privacy: .public) adapterMs=\(adapterMs, privacy: .public) sttMs=\(sttMs, privacy: .public) perceiveMs=0 llmMs=0 totalMs=\(totalMs, privacy: .public) sttMode=\(sttMode, privacy: .public)"
                    )
                    hud.showStatus(adapterMatch.hudSummary, durationSeconds: Self.defaultHUDDurationSeconds)
                    return .appAdapterExecuted(adapterMatch)
                case let .awaitingConfirmation(_, pendingActions, reason):
                    pendingConfirmation = PendingConfirmation(
                        actions: pendingActions,
                        display: display,
                        reason: reason,
                        hudSummary: adapterMatch.hudSummary
                    )
                    hud.showStatus("⚠️ 需确认: \(reason) (↵ 放行 / Esc 取消)", durationSeconds: nil)
                    return .awaitingConfirmation(reason: reason)
                case .stoppedDueToNoVisualChange:
                    hud.showStatus(adapterMatch.hudSummary, durationSeconds: Self.defaultHUDDurationSeconds)
                    return .appAdapterExecuted(adapterMatch)
                case .pausedByUserMouseMovement:
                    hud.showStatus("⏸ 检测到鼠标移动，已暂停", durationSeconds: Self.defaultHUDDurationSeconds)
                    return .cancelled
                }
            } catch is CancellationError {
                speculativePerception?.cancel()
                stateMachine.emergencyStop()
                return .cancelled
            } catch {
                let adapterMs = Self.elapsedMilliseconds(since: stageStart)
                lastAdapterMetric = AdapterExecutionMetric(adapter: adapterName, elapsedMs: adapterMs, succeeded: false)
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
        if let fastMatch = LocalCommandRouter.match(
            transcript,
            activeBundleIdentifier: activeBundleID,
            lastScroll: lastFastPathScroll,
            now: nowProvider()
        ) {
            if fastMatch.isStopCommand {
                speculativePerception?.cancel()
                let totalMs = Self.elapsedMilliseconds(since: turnStart)
                AeroLogger.trigger.info(
                    "Pipeline timing: via=fast-path sttMs=\(sttMs, privacy: .public) perceiveMs=0 llmMs=0 totalMs=\(totalMs, privacy: .public) sttMode=\(sttMode, privacy: .public)"
                )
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
                    "Fast-path fallback: fastPathMiss=app_not_found target=\(target, privacy: .public) phase=precheck"
                )
                shouldAttemptFastPath = false
            }

            if shouldAttemptFastPath {
                let stageStart = ContinuousClock.now
                do {
                    if stateMachine.phase == .listening {
                        try stateMachine.transition(to: .thinking)
                    }
                    var machine = stateMachine
                    let outcome = try await actionExecutor.execute(
                        [fastMatch.action],
                        on: display,
                        stateMachine: &machine
                    )
                    stateMachine = machine
                    speculativePerception?.cancel()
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
                            "Pipeline timing: via=fast-path sttMs=\(sttMs, privacy: .public) perceiveMs=0 llmMs=0 totalMs=\(totalMs, privacy: .public) sttMode=\(sttMode, privacy: .public) hud=\(fastMatch.hudSummary, privacy: .public)"
                        )
                        hud.showStatus(fastMatch.hudSummary, durationSeconds: Self.defaultHUDDurationSeconds)
                        return .fastPathExecuted(fastMatch)
                    case let .awaitingConfirmation(_, pendingActions, reason):
                        pendingConfirmation = PendingConfirmation(
                            actions: pendingActions,
                            display: display,
                            reason: reason,
                            hudSummary: fastMatch.hudSummary
                        )
                        hud.showStatus("⚠️ 需确认: \(reason) (↵ 放行 / Esc 取消)", durationSeconds: nil)
                        return .awaitingConfirmation(reason: reason)
                    case .stoppedDueToNoVisualChange:
                        hud.showStatus("已停止", durationSeconds: Self.defaultHUDDurationSeconds)
                        return .fastPathExecuted(fastMatch)
                    case .pausedByUserMouseMovement:
                        hud.showStatus("⏸ 检测到鼠标移动，已暂停", durationSeconds: Self.defaultHUDDurationSeconds)
                        return .cancelled
                    }
                } catch let ActionExecutionError.appLaunchFailed(failedTarget) {
                    // Seamlessly fall back to downstream stages while preserving speculativePerception.
                    stateMachine.resetToIdle()
                    AeroLogger.trigger.info(
                        "Fast-path fallback: fastPathMiss=app_not_found target=\(failedTarget, privacy: .public) phase=launch_failed elapsedMs=\(Self.elapsedMilliseconds(since: stageStart), privacy: .public)"
                    )
                } catch let ActionExecutionError.safeModeActive(reason) {
                    speculativePerception?.cancel()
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
                    speculativePerception?.cancel()
                    stateMachine.emergencyStop()
                    return .cancelled
                } catch {
                    speculativePerception?.cancel()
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
                var machine = stateMachine
                let outcome = try await actionExecutor.execute(
                    recipeMatch.actions,
                    on: display,
                    stateMachine: &machine
                )
                stateMachine = machine
                switch outcome {
                case .completed:
                    let verification = await actionExecutor.verifyExpectations(recipeMatch.expectations)
                    if verification.passed {
                        recipeCache.recordHit(for: recipeMatch.key)
                        if let persistURL = recipePersistenceURL {
                            try? RecipeCacheStore.save(recipeCache, to: persistURL)
                        }
                        speculativePerception?.cancel()
                        let totalMs = Self.elapsedMilliseconds(since: turnStart)
                        AeroLogger.trigger.info(
                            "Pipeline timing: via=recipe sttMs=\(sttMs, privacy: .public) perceiveMs=0 llmMs=0 totalMs=\(totalMs, privacy: .public) sttMode=\(sttMode, privacy: .public)"
                        )
                        hud.showStatus(recipeMatch.hudSummary, durationSeconds: Self.defaultHUDDurationSeconds)
                        return .recipeExecuted(recipeMatch)
                    }
                    AeroLogger.trigger.info(
                        "Recipe verification failed (via=recipe, elapsedMs=\(Self.elapsedMilliseconds(since: stageStart), privacy: .public), detail=\(verification.detail ?? "mismatch", privacy: .public)); falling back to LLM"
                    )
                case let .awaitingConfirmation(_, pendingActions, reason):
                    pendingConfirmation = PendingConfirmation(
                        actions: pendingActions,
                        display: display,
                        reason: reason,
                        hudSummary: recipeMatch.hudSummary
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
            } catch is CancellationError {
                stateMachine.emergencyStop()
                return .cancelled
            } catch {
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

        // Stage 3: Slow-Brain Async Background Dispatch (`CLIBridgeProvider` — non-blocking, cancellable via `Esc`)
        if aiProvider.isSlowBrain {
            speculativePerception?.cancel()
            stateMachine.resetToIdle()
            slowBrainTask?.cancel()
            hud.showStatus("⏳ 后台执行中", durationSeconds: nil)

            let provider = aiProvider
            let perceptionFn = perceptionProvider
            let executor = actionExecutor
            let safetyMode = stateMachine.safetyMode

            slowBrainTask = Task { @MainActor [weak self] in
                let stageStart = ContinuousClock.now
                defer {
                    self?.slowBrainTask = nil
                    self?.notifyActivityChanged()
                }
                do {
                    let perception = await perceptionFn(display)
                    try Task.checkCancellation()
                    executor.updateElementMap(perception.elementMap)

                    let actions = try await provider.planActions(
                        userCommand: transcript,
                        perception: perception,
                        optionalVisionJPEG: nil
                    )
                    try Task.checkCancellation()
                    guard !actions.isEmpty else {
                        self?.hud.showStatus("无可执行动作", durationSeconds: Self.defaultHUDDurationSeconds)
                        return
                    }

                    var bgMachine = AssistantStateMachine(phase: .thinking, safetyMode: safetyMode)
                    let outcome = try await executor.execute(actions, on: display, stateMachine: &bgMachine)
                    try Task.checkCancellation()
                    switch outcome {
                    case .completed:
                        self?.hud.showStatus(Self.summaryHUD(for: actions), durationSeconds: Self.defaultHUDDurationSeconds)
                    case let .awaitingConfirmation(_, pendingActions, reason):
                        self?.stateMachine = bgMachine
                        self?.pendingConfirmation = PendingConfirmation(
                            actions: pendingActions,
                            display: display,
                            reason: reason,
                            hudSummary: Self.summaryHUD(for: actions)
                        )
                        self?.hud.showStatus("⚠️ 需确认: \(reason) (↵ 放行 / Esc 取消)", durationSeconds: nil)
                    case .stoppedDueToNoVisualChange:
                        self?.hud.showStatus("已停止：画面未变化", durationSeconds: Self.defaultHUDDurationSeconds)
                    case .pausedByUserMouseMovement:
                        self?.hud.showStatus("⏸ 检测到鼠标移动，已暂停", durationSeconds: Self.defaultHUDDurationSeconds)
                    }
                } catch let ActionExecutionError.safeModeActive(reason) {
                    let descriptor = Self.describeExecutionFailure(
                        ActionExecutionError.safeModeActive(reason),
                        via: .slowBrain
                    )
                    self?.enterSafeMode(reason: reason)
                    Self.logExecutionFailure(
                        descriptor,
                        error: ActionExecutionError.safeModeActive(reason),
                        via: .slowBrain,
                        elapsedMs: Self.elapsedMilliseconds(since: stageStart)
                    )
                    self?.hud.showStatus(descriptor.hudMessage, durationSeconds: 3.5)
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    let descriptor = Self.describeExecutionFailure(error, via: .slowBrain)
                    let elapsedMs = Self.elapsedMilliseconds(since: stageStart)
                    if descriptor.isCancellation {
                        return
                    }
                    Self.logExecutionFailure(descriptor, error: error, via: .slowBrain, elapsedMs: elapsedMs)
                    self?.hud.showStatus(descriptor.hudMessage, durationSeconds: Self.failureHUDDurationSeconds)
                }
            }
            return .slowBrainDispatched
        }

        // Stage 4: Fast-Brain Local Perception Compiler (SoM) + Pure-Action LLM
        let stageStart = ContinuousClock.now
        var usedVisionLook = false
        do {
            stateMachine.resetToIdle()
            try? stateMachine.transition(to: .thinking)

            let perceiveStart = ContinuousClock.now
            let perception: CompiledPerception
            if let speculativePerception {
                perception = await speculativePerception.value
            } else {
                perception = await perceptionProvider(display)
            }
            let perceiveMs = Self.elapsedMilliseconds(since: perceiveStart)
            guard !Task.isCancelled else {
                stateMachine.resetToIdle()
                return .noActions
            }
            if let perceptionError = perception.perceptionError {
                enterSafeMode(reason: perceptionError)
                hud.showStatus("⚠️ 安全模式 [\(perceptionError.rawValue)] 已禁用点击", durationSeconds: 3.5)
                return .failed(perceptionError.rawValue)
            }
            actionExecutor.updateElementMap(perception.elementMap)

            let llmStart = ContinuousClock.now
            var actions = try await aiProvider.planActions(
                userCommand: transcript,
                perception: perception,
                optionalVisionJPEG: nil
            )
            guard !Task.isCancelled else {
                stateMachine.resetToIdle()
                return .noActions
            }

            if let lookROI = Self.extractVisionLookROI(from: actions) {
                usedVisionLook = true
                let jpegData: Data?
                do {
                    jpegData = try await visionLookProvider(lookROI, display)
                } catch ScreenCaptureError.blackOrTransparentFrame {
                    enterSafeMode(reason: .screenCaptureBlackFrame)
                    hud.showStatus("⚠️ 安全模式 [SCREEN_CAPTURE_BLACK_FRAME] 已禁用点击", durationSeconds: 3.5)
                    return .failed(AeroErrorCode.screenCaptureBlackFrame.rawValue)
                }
                guard !Task.isCancelled else {
                    stateMachine.resetToIdle()
                    return .noActions
                }
                let replanned = try await aiProvider.planActions(
                    userCommand: transcript,
                    perception: perception,
                    optionalVisionJPEG: jpegData
                )
                actions = replanned.filter { action in
                    if case .look = action { return false }
                    return true
                }
            }
            let llmMs = Self.elapsedMilliseconds(since: llmStart)

            guard !actions.isEmpty else {
                let totalMs = Self.elapsedMilliseconds(since: turnStart)
                AeroLogger.trigger.info(
                    "Pipeline timing: via=llm_empty sttMs=\(sttMs, privacy: .public) perceiveMs=\(perceiveMs, privacy: .public) llmMs=\(llmMs, privacy: .public) totalMs=\(totalMs, privacy: .public) sttMode=\(sttMode, privacy: .public)"
                )
                stateMachine.resetToIdle()
                hud.showStatus("无可执行动作", durationSeconds: Self.defaultHUDDurationSeconds)
                return .noActions
            }

            var machine = stateMachine
            let outcome = try await actionExecutor.execute(
                actions,
                on: display,
                stateMachine: &machine
            )
            stateMachine = machine

            switch outcome {
            case let .completed(executedCount, _):
                let totalMs = Self.elapsedMilliseconds(since: turnStart)
                AeroLogger.trigger.info(
                    "Pipeline timing: via=llm sttMs=\(sttMs, privacy: .public) perceiveMs=\(perceiveMs, privacy: .public) llmMs=\(llmMs, privacy: .public) totalMs=\(totalMs, privacy: .public) sttMode=\(sttMode, privacy: .public) vision=\(usedVisionLook, privacy: .public)"
                )
                hud.showStatus(Self.summaryHUD(for: actions), durationSeconds: Self.defaultHUDDurationSeconds)
                return .llmExecuted(actionCount: executedCount, usedVisionLook: usedVisionLook)
            case let .awaitingConfirmation(_, pendingActions, reason):
                pendingConfirmation = PendingConfirmation(
                    actions: pendingActions,
                    display: display,
                    reason: reason,
                    hudSummary: Self.summaryHUD(for: actions)
                )
                hud.showStatus("⚠️ 需确认: \(reason) (↵ 放行 / Esc 取消)", durationSeconds: nil)
                return .awaitingConfirmation(reason: reason)
            case let .stoppedDueToNoVisualChange(executedCount, _, _):
                hud.showStatus("已停止：画面未变化", durationSeconds: Self.defaultHUDDurationSeconds)
                return .llmExecuted(actionCount: executedCount, usedVisionLook: usedVisionLook)
            case .pausedByUserMouseMovement:
                hud.showStatus("⏸ 检测到鼠标移动，已暂停", durationSeconds: Self.defaultHUDDurationSeconds)
                return .cancelled
            }
        } catch let ActionExecutionError.safeModeActive(reason) {
            let descriptor = Self.describeExecutionFailure(
                ActionExecutionError.safeModeActive(reason),
                via: .llm
            )
            enterSafeMode(reason: reason)
            Self.logExecutionFailure(
                descriptor,
                error: ActionExecutionError.safeModeActive(reason),
                via: .llm,
                elapsedMs: Self.elapsedMilliseconds(since: stageStart)
            )
            hud.showStatus(descriptor.hudMessage, durationSeconds: 3.5)
            return .failed(AeroErrorCode.safeModeActive.rawValue)
        } catch is CancellationError {
            stateMachine.emergencyStop()
            return .cancelled
        } catch {
            let descriptor = Self.describeExecutionFailure(error, via: .llm, isVisionTurn: usedVisionLook)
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
                if isVisionTurn {
                    if trimmed.uppercased().contains("GEMINI") {
                        return ExecutionFailureDescriptor(
                            category: "llm_vision_missing_api_key",
                            hudMessage: "缺少 Gemini API Key（视觉模式）"
                        )
                    }
                    let msg = trimmed.isEmpty ? "缺少视觉模型 API Key（视觉模式）" : "缺少 \(trimmed)（视觉模式）"
                    return ExecutionFailureDescriptor(category: "llm_vision_missing_api_key", hudMessage: msg)
                }
                let msg = trimmed.isEmpty ? "缺少 LLM API Key" : "缺少 LLM API Key (\(trimmed))"
                return ExecutionFailureDescriptor(category: "llm_missing_api_key", hudMessage: msg)
            case let .missingVisionAPIKey(provider, envVar):
                if provider == .gemini {
                    return ExecutionFailureDescriptor(
                        category: "llm_vision_missing_api_key",
                        hudMessage: "缺少 Gemini API Key（视觉模式）"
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
                let hudMsg: String
                switch statusCode {
                case 401, 403:
                    hudMsg = "LLM HTTP \(statusCode) Key 无效"
                case 429:
                    hudMsg = "LLM HTTP 429 触发限流"
                case 400..<500:
                    hudMsg = "LLM HTTP \(statusCode) 请求错误"
                case 500..<600:
                    hudMsg = "LLM HTTP \(statusCode) 服务异常"
                default:
                    hudMsg = "LLM HTTP \(statusCode)"
                }
                return ExecutionFailureDescriptor(category: "llm_http_\(statusCode)", hudMessage: hudMsg)
            case .emptyResponse:
                return ExecutionFailureDescriptor(category: "llm_empty_response", hudMessage: "LLM 响应为空")
            case .invalidActionJSON:
                return ExecutionFailureDescriptor(category: "llm_parse_failed", hudMessage: "LLM 响应解析失败")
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
            if case .decodingFailed = sttError {
                return ExecutionFailureDescriptor(category: "llm_parse_failed", hudMessage: "LLM 响应解析失败")
            }
            return ExecutionFailureDescriptor(category: "stt_error", hudMessage: STTError.hudMessage(for: sttError))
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

    private static func extractVisionLookROI(from actions: [AssistantAction]) -> NormalizedRect?? {
        for action in actions {
            if case let .look(roi) = action {
                return .some(roi)
            }
        }
        return nil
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
