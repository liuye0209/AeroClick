import CoreGraphics
import Foundation
import Testing
@testable import AeroClick

@MainActor
private final class LatencyMockHUD: SilentHUDFeedback {
    var entries: [String] = []
    func showStatus(_ text: String, durationSeconds: Double?) { entries.append(text) }
    func clear() {}
}

@MainActor
private final class LatencyMockOverlay: OverlayActionSink {
    func point(to localPoint: CGPoint, on display: DisplayBounds) {}
    func showBox(_ localRect: CGRect, label: String?) {}
    func showArrow(from start: CGPoint, to end: CGPoint) {}
    func showCaption(_ text: String, anchor: CGPoint, on display: DisplayBounds) {}
}

private final class StreamingMockRecorder: VoiceRecorder, @unchecked Sendable {
    private let lock = NSLock()
    private var pcmHandler: (@Sendable (Data) -> Void)?
    private let chunksToEmit: [Data]
    private let wavData: Data
    private let tail: Data
    let maxPCMBytes: Int

    init(chunks: [Data] = [Data(repeating: 0x10, count: 3200)], tail: Data = Data(),
         wavLimit: Int? = nil, maxPCMBytes: Int = AudioCaptureConfig.default.maxPCMBytes) {
        self.maxPCMBytes = maxPCMBytes
        self.chunksToEmit = chunks
        self.tail = tail
        let combined = chunks.reduce(into: Data()) { $0.append($1) } + tail
        let pcm = combined.isEmpty ? Data(repeating: 0x08, count: 640) : combined
        self.wavData = WAVEncoder.encodePCM16Mono(pcmData: Data(pcm.prefix(wavLimit ?? pcm.count)))
    }

    func prepare() throws {}
    func setPCMChunkHandler(_ handler: (@Sendable (Data) -> Void)?) {
        lock.lock()
        pcmHandler = handler
        lock.unlock()
    }

    func startRecording() throws {
        lock.lock()
        let handler = pcmHandler
        lock.unlock()
        for chunk in chunksToEmit {
            handler?(chunk)
        }
    }

    func stopRecording() -> Data {
        let handler = lock.withLock { pcmHandler }
        if !tail.isEmpty { handler?(tail) }
        return wavData
    }
}

private actor ScriptedLiveSession: LiveSTTSession {
    private(set) var receivedChunks: [Data] = []
    private(set) var cancelled = false
    private let delayNs: UInt64
    private let outcome: Result<STTResult, Error>

    init(delayNanoseconds: UInt64 = 0, outcome: Result<STTResult, Error>) {
        self.delayNs = delayNanoseconds
        self.outcome = outcome
    }

    func sendPCMChunk(_ pcmData: Data) async {
        receivedChunks.append(pcmData)
    }

    func finish() async throws -> STTResult {
        if delayNs > 0 {
            try await Task.sleep(nanoseconds: delayNs)
        }
        return try outcome.get()
    }

    func cancel() async {
        cancelled = true
    }
}

private actor ScriptedLiveSTTProvider: LiveSTTProvider {
    private let session: ScriptedLiveSession
    private(set) var startCount = 0

    init(session: ScriptedLiveSession) {
        self.session = session
    }

    func startSession() async throws -> any LiveSTTSession {
        startCount += 1
        return session
    }
}

private actor DelayedBatchSTT: STTProvider {
    private(set) var receivedWAV: Data?
    private(set) var callCount = 0
    private let transcript: String
    private let delayNs: UInt64

    init(transcript: String, delayNanoseconds: UInt64 = 0) {
        self.transcript = transcript
        self.delayNs = delayNanoseconds
    }

    func transcribe(wavData: Data) async throws -> STTResult {
        callCount += 1
        receivedWAV = wavData
        if delayNs > 0 {
            try await Task.sleep(nanoseconds: delayNs)
        }
        return STTResult(text: transcript, detectedLanguage: .zh, provider: .cloudGemini)
    }
}

private actor LatencyMockLLM: PureActionLLMProvider {
    private(set) var callCount = 0
    private let actions: [AssistantAction]

    init(actions: [AssistantAction]) {
        self.actions = actions
    }

    func planActions(
        userCommand: String,
        perception: CompiledPerception,
        optionalVisionJPEG: Data?
    ) async throws -> [AssistantAction] {
        callCount += 1
        return actions
    }
}

private final class LatencyMockLauncher: WorkspaceAppLaunching, @unchecked Sendable {
    var openedApps: [String] = []
    func openApp(nameOrBundleId: String) throws -> String {
        openedApps.append(nameOrBundleId)
        return AppAliasResolver.resolve(nameOrBundleId).displayName
    }
    func openURL(_ url: URL) throws {}
}

private final class LatencyMockInputDriver: SystemInputDriver, @unchecked Sendable {
    var clickedPoints: [CGPoint] = []
    func click(at axPoint: CGPoint, button: MouseButton) throws { clickedPoints.append(axPoint) }
    func doubleClick(at axPoint: CGPoint) throws {}
    func typeText(_ text: String) throws {}
    func hotkey(key: String, modifiers: [KeyModifier]) throws {}
    func scroll(at axPoint: CGPoint?, deltaX: Int32, deltaY: Int32) throws {}
    func sleep(milliseconds: Int) async {}
}

private actor AtomicCounter {
    private(set) var count = 0
    private(set) var cancelledCount = 0
    func increment() { count += 1 }
    func markCancelled() { cancelledCount += 1 }
}

@Suite("Phase 2B: End-to-End Latency Optimizations")
struct LatencyOptimizationTests {
    private let display = DisplayBounds(
        frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 863),
        primaryScreenHeight: 900,
        safeTopInset: 37
    )

    private func makeSamplePerception() -> CompiledPerception {
        let btn = SoMElement(
            id: 1,
            kind: .btn,
            label: "发送",
            source: .ax,
            axFrame: CGRect(x: 800, y: 600, width: 80, height: 32),
            axCenter: CGPoint(x: 840, y: 616),
            normalizedFrame: NormalizedRect(x: 555, y: 666, width: 55, height: 35),
            normalizedCenter: NormalizedPoint(x: 583, y: 684)
        )
        return CompiledPerception(
            appName: "WeChat",
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowAXFrame: CGRect(x: 0, y: 0, width: 1000, height: 700),
            elementMap: SoMElementMap(elements: [btn]),
            manifest: #"[1] btn "发送""#,
            estimatedTokens: 6,
            axNodeCount: 1,
            ocrLineCount: 0,
            fusedElementCount: 1,
            ocrElapsedMilliseconds: 5,
            axTimedOutOrUnavailable: false
        )
    }

    @Test(arguments: ["success", "noActions", "planningFailed", "sttFailed", "cancelled", "confirmed", "declined"])
    @MainActor
    func terminalTimingCoversEveryExit(exit: String) async throws {
        struct Planner: PureActionLLMProvider {
            let exit: String
            func planActions(userCommand: String, perception: CompiledPerception,
                             optionalVisionJPEG: Data?) async throws -> [AssistantAction] {
                if exit == "planningFailed" { throw AIProviderError.emptyResponse }
                if exit == "confirmed" || exit == "declined" { return [.clickElement(id: 1)] }
                return []
            }
        }
        let command = exit == "success" ? "打开 Safari" : exit == "sttFailed" ? "" : "查看当前内容"
        let pipeline = SilentCommandPipeline(
            recorder: StreamingMockRecorder(), sttProvider: DelayedBatchSTT(transcript: command),
            aiProvider: Planner(exit: exit), actionExecutor: ActionExecutor(overlay: LatencyMockOverlay(),
                inputDriver: LatencyMockInputDriver(), appLauncher: LatencyMockLauncher()),
            hud: LatencyMockHUD(), displayProvider: { self.display },
            perceptionProvider: { _ in self.makeSamplePerception() }, visionLookProvider: { _, _ in nil },
            micPermissionCheck: { true })
        pipeline.beginListening()
        if exit == "cancelled" {
            _ = pipeline.handleEscapeKey()
        } else {
            await pipeline.endListeningAndExecute()?.value
            if exit == "confirmed" { await pipeline.handleReturnKey()?.value }
            if exit == "declined" { _ = pipeline.handleEscapeKey() }
        }
        let expected = exit == "confirmed" ? "success" : exit == "declined" ? "cancelled" : exit == "noActions" ? "missingEvidence" : exit
        let summary = pipeline.latency.summary
        #expect(summary.contains("turnOutcome=" + expected))
        let total = try #require(summary.split(separator: " ").first { $0.hasPrefix("totalMs=") })
        #expect(Double(total.dropFirst(8)) != nil)
        #expect(!summary.contains("查看当前内容"))
    }

    @Test("Live streaming STT streams PCM chunks during recording and bypasses batch STT on success")
    @MainActor
    func liveSTTSucceedsWithoutBatchFallback() async {
        let recorder = StreamingMockRecorder(chunks: [Data(repeating: 0x12, count: 3200)])
        let liveSession = ScriptedLiveSession(
            outcome: .success(STTResult(text: "打开 Safari。", provider: .cloudGeminiLive))
        )
        let liveProvider = ScriptedLiveSTTProvider(session: liveSession)
        let batchSTT = DelayedBatchSTT(transcript: "不应调用批量STT")
        let launcher = LatencyMockLauncher()
        let prewarmCounter = AtomicCounter()

        let pipeline = SilentCommandPipeline(
            recorder: recorder,
            sttProvider: batchSTT,
            liveSTTProvider: liveProvider,
            aiProvider: LatencyMockLLM(actions: []),
            actionExecutor: ActionExecutor(
                overlay: LatencyMockOverlay(),
                inputDriver: LatencyMockInputDriver(),
                appLauncher: launcher
            ),
            hud: LatencyMockHUD(),
            enableParallelPerception: false,
            onBeginListeningPrewarm: {
                Task { await prewarmCounter.increment() }
            },
            displayProvider: { self.display },
            perceptionProvider: { _ in self.makeSamplePerception() },
            visionLookProvider: { _, _ in nil },
            micPermissionCheck: { true },
            onMissingMicPermission: {}
        )

        pipeline.beginListening()
        await pipeline.endListeningAndExecute()?.value

        #expect(await liveProvider.startCount == 1)
        #expect(await liveSession.receivedChunks.count == 1)
        #expect(await batchSTT.callCount == 0)
        #expect(launcher.openedApps == ["Safari"])
        try? await Task.sleep(nanoseconds: 20_000_000)
        #expect(await prewarmCounter.count == 1)
    }

    @Test("Live STT failure seamlessly falls back to batch STT without breaking execution",
          arguments: [false, true])
    @MainActor
    func liveSTTFailureFallsBackToBatchSTT(internalCancellation: Bool) async {
        let recorder = StreamingMockRecorder()
        let error: any Error = internalCancellation ? CancellationError() : STTError.networkTimeout
        let failingLive = ScriptedLiveSession(outcome: .failure(error))
        let liveProvider = ScriptedLiveSTTProvider(session: failingLive)
        let batchSTT = DelayedBatchSTT(transcript: "打开微信")
        let launcher = LatencyMockLauncher()

        let pipeline = SilentCommandPipeline(
            recorder: recorder,
            sttProvider: batchSTT,
            liveSTTProvider: liveProvider,
            aiProvider: LatencyMockLLM(actions: []),
            actionExecutor: ActionExecutor(
                overlay: LatencyMockOverlay(),
                inputDriver: LatencyMockInputDriver(),
                appLauncher: launcher
            ),
            hud: LatencyMockHUD(),
            displayProvider: { self.display },
            perceptionProvider: { _ in self.makeSamplePerception() },
            visionLookProvider: { _, _ in nil },
            micPermissionCheck: { true },
            onMissingMicPermission: {}
        )

        pipeline.beginListening()
        await pipeline.endListeningAndExecute()?.value

        #expect(await liveProvider.startCount == 1)
        #expect(await batchSTT.callCount == 1)
        #expect(launcher.openedApps == ["微信"])
    }

    @Test(arguments: [false, true])
    @MainActor
    func liveCircuitSkipsOnlyRepeatedFailures(cancel: Bool) async {
        let error: any Error = cancel ? CancellationError() : STTError.networkTimeout
        let live = ScriptedLiveSTTProvider(session: ScriptedLiveSession(outcome: .failure(error)))
        let batch = DelayedBatchSTT(transcript: "打开微信")
        let pipeline = streamingPipeline(StreamingMockRecorder(), batch: batch, live: live,
                                         launcher: LatencyMockLauncher(), hud: LatencyMockHUD())
        for _ in 0..<3 {
            pipeline.beginListening()
            await pipeline.endListeningAndExecute()?.value
        }
        #expect(await live.startCount == (cancel ? 3 : 2))
        #expect(await batch.callCount == 3)
        let summary = pipeline.latency.summary
        #expect(summary.contains("sttTransport=cloudGemini "))
        #expect(summary.contains(cancel ? "liveFallbackReason=cancelled" : "liveFallbackReason=circuitOpen"))
        #expect(!summary.contains("打开微信"))
    }

    @Test(arguments: ["bad", "{}", #"{"setupComplete":false}"#, #"{"serverContent":{"turnComplete":"yes"}}"#])
    func malformedLiveIsTerminal(frame: String) {
        #expect(GeminiLiveServerEvent.parse(message: .string(frame)) == [.malformedResponse])
    }

    @MainActor
    private func streamingPipeline(
        _ recorder: StreamingMockRecorder,
        batch: any STTProvider,
        live: (any LiveSTTProvider)? = nil,
        launcher: LatencyMockLauncher,
        hud: LatencyMockHUD
    ) -> SilentCommandPipeline {
        SilentCommandPipeline(
            recorder: recorder, sttProvider: batch, liveSTTProvider: live,
            aiProvider: LatencyMockLLM(actions: []),
            actionExecutor: ActionExecutor(
                overlay: LatencyMockOverlay(), inputDriver: LatencyMockInputDriver(), appLauncher: launcher
            ),
            hud: hud, displayProvider: { self.display },
            perceptionProvider: { _ in self.makeSamplePerception() },
            visionLookProvider: { _, _ in nil }, micPermissionCheck: { true }
        )
    }

    @Test("Release during handshake sends the exact recorder tail. Loss after partial text retries the entire WAV",
          arguments: [true, false])
    @MainActor
    func releaseBeforeSetup(disconnect: Bool) async throws {
        let frame = Data(repeating: 0x11, count: 3200)
        let tail = Data(repeating: 0x22, count: 300)
        let recorder = StreamingMockRecorder(chunks: [frame], tail: tail)
        let socket = MockLiveWebSocketTask(receiveSteps: [
            .message(#"{"setupComplete":{}}"#),
            .afterEnd(#"{"serverContent":{"interimInputTranscription":{"text":"打开微信"}}}"#),
            disconnect ? .error(URLError(.networkConnectionLost)) :
                .message(#"{"serverContent":{"inputTranscription":{"text":"打开 Safari"},"turnComplete":true}}"#),
        ], blockSend: "setup")
        let live = GeminiLiveSTTProvider(
            endpointURL: URL(string: "wss://mock.invalid")!, apiKey: "mock",
            connector: MockLiveWebSocketConnector(tasks: [socket])
        )
        let batch = DelayedBatchSTT(transcript: "打开 Safari")
        let launcher = LatencyMockLauncher()
        let pipeline = streamingPipeline(recorder, batch: batch, live: live, launcher: launcher, hud: LatencyMockHUD())
        pipeline.beginListening()
        try await socket.waitForBlockedSend()
        let turn = try #require(pipeline.endListeningAndExecute())
        await socket.unblock()
        await turn.value
        let sent = await socket.sentStrings
        try #require(sent.count == 5)
        #expect(sent[2].contains(frame.base64EncodedString()))
        #expect(sent[3].contains(tail.base64EncodedString()))
        #expect(sent[4].contains("activityEnd"))
        #expect(await batch.callCount == (disconnect ? 1 : 0))
        if disconnect {
            let expectedWAV = WAVEncoder.encodePCM16Mono(pcmData: frame + tail)
            #expect(await batch.receivedWAV == expectedWAV)
        }
        #expect(launcher.openedApps == ["Safari"])
        await socket.checkClosedOnce()
    }

    @Test("Escape during a suspended send aborts streaming without batch fallback or a late HUD")
    @MainActor
    func escapeDuringLive() async throws {
        let socket = MockLiveWebSocketTask(receiveSteps: [.message(#"{"setupComplete":{}}"#), .hang],
                                           blockSend: "audio/pcm")
        let live = GeminiLiveSTTProvider(
            endpointURL: URL(string: "wss://mock.invalid")!, apiKey: "mock",
            connector: MockLiveWebSocketConnector(tasks: [socket])
        )
        let batch = DelayedBatchSTT(transcript: "打开微信")
        let launcher = LatencyMockLauncher()
        let hud = LatencyMockHUD()
        let pipeline = streamingPipeline(StreamingMockRecorder(), batch: batch, live: live, launcher: launcher, hud: hud)
        pipeline.beginListening()
        let turn = try #require(pipeline.endListeningAndExecute())
        try await socket.waitForBlockedSend()
        #expect(pipeline.handleEscapeKey())
        await turn.value
        await socket.checkClosedOnce()
        #expect(await batch.callCount == 0)
        #expect(launcher.openedApps.isEmpty)
        #expect(hud.entries.last == "⏹ 已中止")
        #expect(pipeline.latency.summary.contains("turnOutcome=cancelled"))
        #expect(pipeline.currentTriggerActivity == .idle)
    }

    @Test("A stale turn finishing after a quick second press cannot clear or cancel the new turn")
    @MainActor
    func rapidPressOwnsCleanup() async throws {
        actor SuspendedBatch: STTProvider {
            var waits: [CheckedContinuation<Void, Never>] = []
            var cancelled: [Bool] = []
            func transcribe(wavData: Data) async throws -> STTResult {
                await withCheckedContinuation { waits.append($0) }
                cancelled.append(Task.isCancelled)
                return STTResult(text: "打开微信", provider: .cloudGemini)
            }
            func waitForTurns(_ count: Int) async throws {
                let deadline = ContinuousClock.now + .seconds(5)
                while waits.count < count, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
                try #require(waits.count == count)
            }
            func resumeOldest() { waits.removeFirst().resume() }
        }
        let batch = SuspendedBatch()
        let launcher = LatencyMockLauncher()
        let hud = LatencyMockHUD()
        let pipeline = streamingPipeline(StreamingMockRecorder(), batch: batch, launcher: launcher, hud: hud)
        pipeline.beginListening()
        let first = try #require(pipeline.endListeningAndExecute())
        try await batch.waitForTurns(1)
        let oldTrace = pipeline.latency
        pipeline.beginListening()
        #expect(oldTrace.summary.contains("turnOutcome=cancelled"))
        let second = try #require(pipeline.endListeningAndExecute())
        try await batch.waitForTurns(2)
        await batch.resumeOldest()
        await first.value
        #expect(pipeline.currentTriggerActivity == .busy)
        #expect(hud.entries.last == "⏳ 识别中")
        #expect(pipeline.handleEscapeKey())
        #expect(pipeline.latency.summary.contains("turnOutcome=cancelled"))
        await batch.resumeOldest()
        await second.value
        #expect(await batch.cancelled == [true, true])
        #expect(launcher.openedApps.isEmpty)
        #expect(pipeline.currentTriggerActivity == .idle)
    }

    @Test("分离的结束消息不能把早到的转写当成整句话，回退完整 WAV")
    @MainActor
    func p1UncertainFinalFallsBack() async {
        let pcm = Data(repeating: 0x22, count: 3300)
        let socket = MockLiveWebSocketTask(receiveSteps: [
            .message(#"{"setupComplete":{}}"#),
            .afterEnd(#"{"serverContent":{"inputTranscription":{"text":"打开 Safari"}}}"#),
            .message(#"{"serverContent":{"generationComplete":true}}"#),
            .message(#"{"serverContent":{"turnComplete":true}}"#),
            .message(#"{"serverContent":{"inputTranscription":{"text":"取消"}}}"#)
        ])
        let live = GeminiLiveSTTProvider(endpointURL: URL(string: "wss://mock.invalid")!, apiKey: "mock",
                                         connector: MockLiveWebSocketConnector(tasks: [socket]))
        let batch = DelayedBatchSTT(transcript: "停止")
        let launcher = LatencyMockLauncher()
        let pipeline = streamingPipeline(StreamingMockRecorder(chunks: [pcm]), batch: batch, live: live,
                                         launcher: launcher, hud: LatencyMockHUD())
        pipeline.beginListening()
        await pipeline.endListeningAndExecute()?.value
        #expect(launcher.openedApps.isEmpty)
        #expect(await batch.callCount == 1)
        let wav = await batch.receivedWAV
        #expect(wav == WAVEncoder.encodePCM16Mono(pcmData: pcm))
    }

    @Test("录音超限不得继续转写或执行，恰好到达边界仍可完整回退",
          arguments: ["exact", "live", "fallback", "batch"])
    @MainActor
    func p1RecordingLimit(mode: String) async {
        let exact = mode == "exact"
        // Exercise the inclusive edge at the shortest supported duration to avoid
        // running a 30-second PCM analysis on the main actor during other UI tests.
        let limit = AudioCaptureConfig(maxDurationSeconds: exact ? 2 : 30).maxPCMBytes
        let recorder = StreamingMockRecorder(chunks: [Data(repeating: 0x13, count: limit - 2)],
                                            tail: Data(repeating: 0x27, count: exact ? 2 : 4),
                                            wavLimit: mode == "batch" ? nil : limit, maxPCMBytes: limit)
        let batch = DelayedBatchSTT(transcript: "打开 Safari")
        let session = ScriptedLiveSession(outcome: mode == "live"
            ? .success(STTResult(text: "打开 Safari", provider: .cloudGeminiLive))
            : .failure(STTError.networkTimeout))
        let launcher = LatencyMockLauncher()
        let hud = LatencyMockHUD()
        let pipeline = streamingPipeline(recorder, batch: batch,
            live: mode == "batch" ? nil : ScriptedLiveSTTProvider(session: session), launcher: launcher, hud: hud)
        pipeline.beginListening()
        await pipeline.endListeningAndExecute()?.value
        let sent = await session.receivedChunks.reduce(0) { $0 + $1.count }
        #expect(sent <= limit)
        #expect(await batch.callCount == (exact ? 1 : 0))
        #expect(launcher.openedApps == (exact ? ["Safari"] : []))
        #expect(pipeline.currentTriggerActivity == .idle)
        if exact {
            #expect(sent == limit)
            #expect(await batch.receivedWAV?.count == limit + 44)
        } else {
            #expect(hud.entries.last?.contains("过长") == true)
        }
    }

    @Test("转写后先判断本地路由，模型路径感知一次，本地命中完全不截图")
    @MainActor
    func p1LocalRouteBeforePerception() async {
        let perceptionCounter = AtomicCounter()
        let driver = LatencyMockInputDriver()
        let llm = LatencyMockLLM(actions: [.clickElement(id: 1)])
        let pipeline = SilentCommandPipeline(
            recorder: StreamingMockRecorder(),
            sttProvider: DelayedBatchSTT(transcript: "点击发送", delayNanoseconds: 120_000_000),
            aiProvider: llm,
            actionExecutor: ActionExecutor(
                overlay: LatencyMockOverlay(),
                inputDriver: driver,
                appLauncher: LatencyMockLauncher()
            ),
            hud: LatencyMockHUD(),
            enableParallelPerception: true,
            displayProvider: { self.display },
            perceptionProvider: { _ in
                await perceptionCounter.increment()
                try? await Task.sleep(nanoseconds: 120_000_000)
                return self.makeSamplePerception()
            },
            visionLookProvider: { _, _ in nil },
            micPermissionCheck: { true },
            onMissingMicPermission: {}
        )

        pipeline.beginListening()
        await pipeline.endListeningAndExecute()?.value

        #expect(await perceptionCounter.count == 1)
        #expect(await llm.callCount == 1)
        #expect(driver.clickedPoints.isEmpty)
        _ = await pipeline.confirmPendingActions()
        #expect(driver.clickedPoints == [CGPoint(x: 840, y: 616)])

        // A slow capture must never even start on a local hit.
        let slowCounter = AtomicCounter()
        let launcher = LatencyMockLauncher()
        let fastPipeline = SilentCommandPipeline(
            recorder: StreamingMockRecorder(),
            sttProvider: DelayedBatchSTT(transcript: "打开 Safari。", delayNanoseconds: 20_000_000),
            aiProvider: LatencyMockLLM(actions: []),
            actionExecutor: ActionExecutor(
                overlay: LatencyMockOverlay(),
                inputDriver: LatencyMockInputDriver(),
                appLauncher: launcher
            ),
            hud: LatencyMockHUD(),
            enableParallelPerception: true,
            displayProvider: { self.display },
            perceptionProvider: { _ in
                await slowCounter.increment()
                do {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                } catch {
                    await slowCounter.markCancelled()
                }
                return self.makeSamplePerception()
            },
            visionLookProvider: { _, _ in nil },
            micPermissionCheck: { true },
            onMissingMicPermission: {}
        )

        let tFast = ContinuousClock.now
        fastPipeline.beginListening()
        await fastPipeline.endListeningAndExecute()?.value
        let fastDur = tFast.duration(to: .now)
        let fastMs = Double(fastDur.components.seconds) * 1000.0 + Double(fastDur.components.attoseconds) / 1e15

        #expect(launcher.openedApps == ["Safari"])
        #expect(await slowCounter.count == 0)
        #expect(fastMs < 300.0, "Expected fast-path short-circuit without awaiting slow perception, got \(fastMs)ms")
    }

    @Test("LocalCommandRouter handles trailing punctuation and terminal-gated shortcuts without breaking browser gates")
    func localCommandRouterPunctuationAndTerminalShortcuts() {
        #expect(LocalCommandRouter.match("打开 Safari。")?.action == .openApp(nameOrBundleId: "Safari"))
        #expect(LocalCommandRouter.match("打开 Safari！")?.action == .openApp(nameOrBundleId: "Safari"))
        #expect(LocalCommandRouter.match("打开终端。")?.action == .openApp(nameOrBundleId: "终端"))

        let terminals = ["com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.mitchellh.ghostty"]
        for term in terminals {
            #expect(LocalCommandRouter.match("清屏。", activeBundleIdentifier: term)?.action == .hotkey(key: "k", modifiers: [.command]))
            #expect(LocalCommandRouter.match("clear", activeBundleIdentifier: term)?.action == .hotkey(key: "k", modifiers: [.command]))
            #expect(LocalCommandRouter.match("中断命令", activeBundleIdentifier: term)?.action == .hotkey(key: "c", modifiers: [.control]))
            #expect(LocalCommandRouter.match("新建终端窗口", activeBundleIdentifier: term)?.action == .hotkey(key: "n", modifiers: [.command]))
            #expect(LocalCommandRouter.match("新建终端标签", activeBundleIdentifier: term)?.action == .hotkey(key: "t", modifiers: [.command]))
        }

        // Terminal-gated commands must NOT trigger in Safari or WeChat
        #expect(LocalCommandRouter.match("清屏", activeBundleIdentifier: "com.apple.Safari") == nil)
        #expect(LocalCommandRouter.match("中断命令", activeBundleIdentifier: "com.tencent.xinWeChat") == nil)
    }

    @Test("PerceptionCompiler strips decorative punctuation-only OCR noise and enforces tightened default budgets")
    func perceptionSlimmingAndAudioTailBudget() {
        #expect(PerceptionCompilerPolicy.default.maxElements == 60)
        #expect(AudioRecorder.defaultTailDelayNanoseconds >= 60_000_000)
        #expect(AudioRecorder.defaultTailDelayNanoseconds <= 80_000_000)

        let windowFrame = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let ocrResult = VisionOCRResult(
            lines: [
                VisionOCRLine(
                    text: "---",
                    confidence: 0.9,
                    boundingBoxAX: CGRect(x: 10, y: 10, width: 100, height: 12),
                    normalizedFrame: NormalizedRect(x: 10, y: 10, width: 80, height: 15),
                    normalizedCenter: NormalizedPoint(x: 50, y: 17)
                ),
                VisionOCRLine(
                    text: "|",
                    confidence: 0.9,
                    boundingBoxAX: CGRect(x: 20, y: 40, width: 10, height: 20),
                    normalizedFrame: NormalizedRect(x: 20, y: 40, width: 10, height: 20),
                    normalizedCenter: NormalizedPoint(x: 25, y: 50)
                ),
                VisionOCRLine(
                    text: "提交订单",
                    confidence: 0.95,
                    boundingBoxAX: CGRect(x: 200, y: 200, width: 120, height: 30),
                    normalizedFrame: NormalizedRect(x: 200, y: 200, width: 100, height: 30),
                    normalizedCenter: NormalizedPoint(x: 250, y: 215)
                ),
            ],
            elapsedMilliseconds: 10,
            imagePixelWidth: 1200,
            imagePixelHeight: 800
        )

        let compiled = PerceptionCompiler.compile(
            appName: "Safari",
            bundleIdentifier: "com.apple.Safari",
            windowTitle: "Checkout",
            windowAXFrame: windowFrame,
            rawRoot: nil,
            ocrResult: ocrResult,
            display: display
        )

        #expect(compiled.fusedElementCount == 1)
        #expect(compiled.manifest == #"[1] text "提交订单" enabled=true layer=main"#)
    }
}
