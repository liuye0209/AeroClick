import CoreGraphics
import Foundation
import Testing
@testable import AeroClick

@MainActor
private final class MockSilentHUD: SilentHUDFeedback {
    struct Entry: Equatable {
        let text: String
        let durationSeconds: Double?
    }

    var entries: [Entry] = []
    var clearCount = 0

    func showStatus(_ text: String, durationSeconds: Double?) {
        entries.append(Entry(text: text, durationSeconds: durationSeconds))
    }

    func clear() {
        clearCount += 1
    }
}

@MainActor
private final class PipelineMockOverlaySink: OverlayActionSink {
    func point(to localPoint: CGPoint, on display: DisplayBounds) {}
    func showBox(_ localRect: CGRect, label: String?) {}
    func showArrow(from start: CGPoint, to end: CGPoint) {}
    func showCaption(_ text: String, anchor: CGPoint, on display: DisplayBounds) {}
}

private final class PipelineMockRecorder: VoiceRecorder, @unchecked Sendable {
    var prepareCount = 0
    var startCount = 0
    var stopCount = 0
    var wavToReturn: Data

    init(wavToReturn: Data = WAVEncoder.encodePCM16Mono(pcmData: Data(repeating: 0x05, count: 640))) {
        self.wavToReturn = wavToReturn
    }

    func prepare() throws { prepareCount += 1 }
    func startRecording() throws { startCount += 1 }
    func stopRecording() -> Data {
        stopCount += 1
        return wavToReturn
    }
}

private actor PipelineMockSTT: STTProvider {
    var callCount = 0
    var transcript: String

    init(transcript: String) {
        self.transcript = transcript
    }

    func transcribe(wavData: Data) async throws -> STTResult {
        callCount += 1
        return STTResult(text: transcript, detectedLanguage: .zh, provider: .cloudOpenAICompatible)
    }
}

private actor PipelineMockLLM: PureActionLLMProvider {
    var callCount = 0
    var receivedVisionFlags: [Bool] = []
    var responses: [[AssistantAction]]

    init(responses: [[AssistantAction]]) {
        self.responses = responses
    }

    func planActions(
        userCommand: String,
        perception: CompiledPerception,
        optionalVisionJPEG: Data?
    ) async throws -> [AssistantAction] {
        callCount += 1
        receivedVisionFlags.append(optionalVisionJPEG != nil)
        guard !responses.isEmpty else { return [] }
        return responses.removeFirst()
    }
}

private final class PipelineMockLauncher: WorkspaceAppLaunching, @unchecked Sendable {
    var openedApps: [String] = []
    var openedURLs: [URL] = []
    var openAppError: Error?
    var openURLError: Error?
    var resolvableApps: Set<String>?

    func canResolveApp(nameOrBundleId: String) -> Bool {
        if let resolvableApps {
            return resolvableApps.contains(nameOrBundleId)
        }
        return true
    }

    func openApp(nameOrBundleId: String) throws -> String {
        if let openAppError {
            throw openAppError
        }
        openedApps.append(nameOrBundleId)
        return AppAliasResolver.resolve(nameOrBundleId).displayName
    }

    func openURL(_ url: URL) throws {
        if let openURLError {
            throw openURLError
        }
        openedURLs.append(url)
    }
}

private final class PipelineMockInputDriver: SystemInputDriver, @unchecked Sendable {
    var clickedPoints: [CGPoint] = []
    var typedTexts: [String] = []

    func click(at axPoint: CGPoint, button: MouseButton) throws { clickedPoints.append(axPoint) }
    func doubleClick(at axPoint: CGPoint) throws {}
    func typeText(_ text: String) throws { typedTexts.append(text) }
    func hotkey(key: String, modifiers: [KeyModifier]) throws {}
    func scroll(at axPoint: CGPoint?, deltaX: Int32, deltaY: Int32) throws {}
    func sleep(milliseconds: Int) async {}
}

private actor CounterBox {
    private(set) var count = 0
    func increment() { count += 1 }
}

@Suite("SilentCommandPipeline End-to-End")
struct SilentCommandPipelineTests {
    private let display = DisplayBounds(
        frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 863),
        primaryScreenHeight: 900,
        safeTopInset: 37
    )

    private func makeSamplePerception() -> CompiledPerception {
        let sendBtn = SoMElement(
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
            elementMap: SoMElementMap(elements: [sendBtn]),
            manifest: "[1] btn \"发送\"",
            estimatedTokens: 6,
            axNodeCount: 1,
            ocrLineCount: 0,
            fusedElementCount: 1,
            ocrElapsedMilliseconds: 8,
            axTimedOutOrUnavailable: false
        )
    }

    @Test("Push-to-Talk '打开微信' hits 0-Token LocalFastPath with zero perception and zero LLM calls")
    @MainActor
    func voiceOpenWeChatHitsZeroTokenFastPath() async {
        let recorder = PipelineMockRecorder()
        let stt = PipelineMockSTT(transcript: "打开微信")
        let llm = PipelineMockLLM(responses: [])
        let launcher = PipelineMockLauncher()
        let driver = PipelineMockInputDriver()
        let hud = MockSilentHUD()
        let perceptionCounter = CounterBox()
        let executor = ActionExecutor(
            overlay: PipelineMockOverlaySink(),
            inputDriver: driver,
            appLauncher: launcher
        )

        let pipeline = SilentCommandPipeline(
            recorder: recorder,
            sttProvider: stt,
            aiProvider: llm,
            actionExecutor: executor,
            hud: hud,
            displayProvider: { self.display },
            perceptionProvider: { _ in
                await perceptionCounter.increment()
                return self.makeSamplePerception()
            },
            visionLookProvider: { _, _ in nil },
            micPermissionCheck: { true },
            onMissingMicPermission: {}
        )

        pipeline.prepare()
        #expect(recorder.prepareCount == 1)

        pipeline.beginListening()
        #expect(recorder.startCount == 1)
        #expect(hud.entries.last == MockSilentHUD.Entry(text: "🎙️ 聆听中", durationSeconds: nil))

        let task = pipeline.endListeningAndExecute()
        await task?.value

        #expect(recorder.stopCount == 1)
        #expect(await stt.callCount == 1)
        #expect(await perceptionCounter.count == 0)
        #expect(await llm.callCount == 0)
        #expect(launcher.openedApps == ["微信"])
        #expect(hud.entries.last == MockSilentHUD.Entry(text: "✓ 已打开 微信", durationSeconds: 1.5))
    }

    @Test("Complex command misses LocalFastPath, compiles SoM perception, invokes LLM, and executes silently")
    @MainActor
    func complexCommandRunsSoMAndPureActionLLM() async {
        let recorder = PipelineMockRecorder()
        let stt = PipelineMockSTT(transcript: "点击发送")
        let llm = PipelineMockLLM(responses: [[.clickElement(id: 1)]])
        let launcher = PipelineMockLauncher()
        let driver = PipelineMockInputDriver()
        let hud = MockSilentHUD()
        let perceptionCounter = CounterBox()
        let executor = ActionExecutor(
            overlay: PipelineMockOverlaySink(),
            inputDriver: driver,
            appLauncher: launcher
        )

        let pipeline = SilentCommandPipeline(
            recorder: recorder,
            sttProvider: stt,
            aiProvider: llm,
            actionExecutor: executor,
            hud: hud,
            displayProvider: { self.display },
            perceptionProvider: { _ in
                await perceptionCounter.increment()
                return self.makeSamplePerception()
            },
            visionLookProvider: { _, _ in nil },
            micPermissionCheck: { true },
            onMissingMicPermission: {}
        )

        let result = await pipeline.executeTranscript("点击发送")
        #expect(await perceptionCounter.count == 1)
        #expect(await llm.callCount == 1)
        #expect(await llm.receivedVisionFlags == [false])
        #expect(driver.clickedPoints == [CGPoint(x: 840, y: 616)])
        #expect(hud.entries.last?.durationSeconds == 1.5)
        if case let .llmExecuted(actionCount, usedVisionLook) = result {
            #expect(actionCount == 1)
            #expect(usedVisionLook == false)
        } else {
            Issue.record("Expected .llmExecuted, got \(result)")
        }
    }

    @Test("On-demand look(roi?) triggers exactly one JPEG vision hop then executes returned actions")
    @MainActor
    func onDemandLookTriggersSingleVisionHop() async {
        let recorder = PipelineMockRecorder()
        let stt = PipelineMockSTT(transcript: "点那个蓝色图标")
        let llm = PipelineMockLLM(responses: [
            [.look(roi: NormalizedRect(x: 500, y: 500, width: 300, height: 300))],
            [.clickElement(id: 1)],
        ])
        let driver = PipelineMockInputDriver()
        let hud = MockSilentHUD()
        let visionCounter = CounterBox()
        let executor = ActionExecutor(
            overlay: PipelineMockOverlaySink(),
            inputDriver: driver,
            appLauncher: PipelineMockLauncher()
        )

        let pipeline = SilentCommandPipeline(
            recorder: recorder,
            sttProvider: stt,
            aiProvider: llm,
            actionExecutor: executor,
            hud: hud,
            displayProvider: { self.display },
            perceptionProvider: { _ in self.makeSamplePerception() },
            visionLookProvider: { _, _ in
                await visionCounter.increment()
                return Data([0xFF, 0xD8, 0xFF, 0xD9])
            },
            micPermissionCheck: { true },
            onMissingMicPermission: {}
        )

        let result = await pipeline.executeTranscript("点那个蓝色图标")
        #expect(await visionCounter.count == 1)
        #expect(await llm.callCount == 2)
        #expect(await llm.receivedVisionFlags == [false, true])
        #expect(driver.clickedPoints == [CGPoint(x: 840, y: 616)])
        if case let .llmExecuted(actionCount, usedVisionLook) = result {
            #expect(actionCount == 1)
            #expect(usedVisionLook == true)
        } else {
            Issue.record("Expected .llmExecuted(usedVisionLook: true), got \(result)")
        }
    }

    @Test("Empty audio recording resets cleanly without calling STT or LLM")
    @MainActor
    func emptyAudioSkipsSTTAndLLM() async {
        let recorder = PipelineMockRecorder(wavToReturn: Data())
        let stt = PipelineMockSTT(transcript: "unused")
        let llm = PipelineMockLLM(responses: [])
        let hud = MockSilentHUD()
        let executor = ActionExecutor(
            overlay: PipelineMockOverlaySink(),
            inputDriver: PipelineMockInputDriver(),
            appLauncher: PipelineMockLauncher()
        )

        let pipeline = SilentCommandPipeline(
            recorder: recorder,
            sttProvider: stt,
            aiProvider: llm,
            actionExecutor: executor,
            hud: hud,
            displayProvider: { self.display },
            perceptionProvider: { _ in self.makeSamplePerception() },
            visionLookProvider: { _, _ in nil },
            micPermissionCheck: { true },
            onMissingMicPermission: {}
        )

        pipeline.beginListening()
        let task = pipeline.endListeningAndExecute()
        await task?.value

        #expect(await stt.callCount == 0)
        #expect(await llm.callCount == 0)
        #expect(hud.clearCount >= 1)
    }

    @Test("High-risk confirming state approves on Return and cancels to idle on Esc")
    @MainActor
    func highRiskConfirmationReturnAndEscapeFlows() async {
        let recorder = PipelineMockRecorder()
        let stt = PipelineMockSTT(transcript: "删除文件")
        let llm = PipelineMockLLM(responses: [
            [.clickElement(id: 1, button: .left, highRisk: true)],
            [.clickElement(id: 1, button: .left, highRisk: true)],
        ])
        let driver = PipelineMockInputDriver()
        let hud = MockSilentHUD()
        let executor = ActionExecutor(
            overlay: PipelineMockOverlaySink(),
            inputDriver: driver,
            appLauncher: PipelineMockLauncher()
        )

        let pipeline = SilentCommandPipeline(
            recorder: recorder,
            sttProvider: stt,
            aiProvider: llm,
            actionExecutor: executor,
            hud: hud,
            displayProvider: { self.display },
            perceptionProvider: { _ in self.makeSamplePerception() },
            visionLookProvider: { _, _ in nil },
            micPermissionCheck: { true },
            onMissingMicPermission: {}
        )

        // Flow 1: confirming -> Return approves and executes
        let firstResult = await pipeline.executeTranscript("删除文件")
        if case .awaitingConfirmation = firstResult {
            #expect(pipeline.stateMachine.phase == .confirming)
            #expect(driver.clickedPoints.isEmpty)
            #expect(hud.entries.last?.durationSeconds == nil)
        } else {
            Issue.record("Expected .awaitingConfirmation, got \(firstResult)")
        }

        let confirmResult = await pipeline.confirmPendingActions()
        if case let .llmExecuted(actionCount, _) = confirmResult {
            #expect(actionCount == 1)
        } else {
            Issue.record("Expected .llmExecuted after Return confirmation, got \(confirmResult)")
        }
        #expect(pipeline.stateMachine.phase == .idle)
        #expect(driver.clickedPoints == [CGPoint(x: 840, y: 616)])

        // Flow 2: confirming -> Esc cancels and resets to idle without executing
        let secondResult = await pipeline.executeTranscript("删除文件")
        if case .awaitingConfirmation = secondResult {
            #expect(pipeline.stateMachine.phase == .confirming)
        } else {
            Issue.record("Expected second .awaitingConfirmation, got \(secondResult)")
        }

        let handledEsc = pipeline.handleEscapeKey()
        #expect(handledEsc == true)
        #expect(pipeline.stateMachine.phase == .idle)
        #expect(driver.clickedPoints.count == 1)
        #expect(hud.clearCount >= 1)

        // Pressing Esc when completely idle is a no-op
        #expect(pipeline.handleEscapeKey() == false)
    }

    @Test("Global Esc emergency brake cancels in-flight task, clears overlay, and displays stopped HUD")
    @MainActor
    func globalEscapeCancelsRunningTask() async {
        final class SlowInputDriver: SystemInputDriver, @unchecked Sendable {
            var typedTexts: [String] = []
            func click(at axPoint: CGPoint, button: MouseButton) throws {}
            func doubleClick(at axPoint: CGPoint) throws {}
            func typeText(_ text: String) throws { typedTexts.append(text) }
            func hotkey(key: String, modifiers: [KeyModifier]) throws {}
            func scroll(at axPoint: CGPoint?, deltaX: Int32, deltaY: Int32) throws {}
            func sleep(milliseconds: Int) async {
                try? await Task.sleep(nanoseconds: UInt64(max(0, milliseconds)) * 1_000_000)
            }
        }

        let recorder = PipelineMockRecorder()
        let stt = PipelineMockSTT(transcript: "执行长任务")
        let llm = PipelineMockLLM(responses: [
            [.wait(milliseconds: 500), .typeText("should-not-run")],
        ])
        let driver = SlowInputDriver()
        let hud = MockSilentHUD()
        let executor = ActionExecutor(
            overlay: PipelineMockOverlaySink(),
            inputDriver: driver,
            appLauncher: PipelineMockLauncher()
        )

        let pipeline = SilentCommandPipeline(
            recorder: recorder,
            sttProvider: stt,
            aiProvider: llm,
            actionExecutor: executor,
            hud: hud,
            displayProvider: { self.display },
            perceptionProvider: { _ in self.makeSamplePerception() },
            visionLookProvider: { _, _ in nil },
            micPermissionCheck: { true },
            onMissingMicPermission: {}
        )

        pipeline.beginListening()
        let runningTask = pipeline.endListeningAndExecute()
        try? await Task.sleep(nanoseconds: 40_000_000)

        let stopped = pipeline.handleEscapeKey()
        await runningTask?.value

        #expect(stopped == true)
        #expect(pipeline.stateMachine.phase == .idle)
        #expect(driver.typedTexts.isEmpty)
        #expect(hud.clearCount >= 1)
        #expect(hud.entries.last?.text == "⏹ 已中止")
    }

    @Test("Slow-brain CLIBridge task runs asynchronously without blocking foreground state and supports Esc cancellation")
    @MainActor
    func slowBrainDispatchesNonBlockingAndSupportsEscapeCancel() async {
        actor SlowBrainMockLLM: PureActionLLMProvider {
            nonisolated var isSlowBrain: Bool { true }
            var cancelled = false
            func planActions(
                userCommand: String,
                perception: CompiledPerception,
                optionalVisionJPEG: Data?
            ) async throws -> [AssistantAction] {
                do {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                } catch {
                    cancelled = true
                    throw error
                }
                return [.typeText("done")]
            }
        }

        let slowLLM = SlowBrainMockLLM()
        let driver = PipelineMockInputDriver()
        let hud = MockSilentHUD()
        let executor = ActionExecutor(
            overlay: PipelineMockOverlaySink(),
            inputDriver: driver,
            appLauncher: PipelineMockLauncher()
        )
        let pipeline = SilentCommandPipeline(
            recorder: PipelineMockRecorder(),
            sttProvider: PipelineMockSTT(transcript: "帮我重构这个模块并跑测试"),
            aiProvider: slowLLM,
            actionExecutor: executor,
            hud: hud,
            displayProvider: { self.display },
            perceptionProvider: { _ in self.makeSamplePerception() },
            visionLookProvider: { _, _ in nil },
            micPermissionCheck: { true },
            onMissingMicPermission: {}
        )

        let result = await pipeline.executeTranscript("帮我重构这个模块并跑测试")
        #expect(result == .slowBrainDispatched)
        // Foreground state must remain idle (non-blocking)
        #expect(pipeline.stateMachine.phase == .idle)
        #expect(hud.entries.last?.text == "⏳ 后台执行中")

        try? await Task.sleep(nanoseconds: 40_000_000)
        let stopped = pipeline.handleEscapeKey()
        #expect(stopped == true)
        #expect(hud.entries.last?.text == "⏹ 已中止")

        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(await slowLLM.cancelled == true)
        #expect(driver.typedTexts.isEmpty)
    }

    @Test("STT failures and silent audio propagate specific user-facing reasons to HUD instead of generic failure")
    @MainActor
    func sttFailuresPropagateSpecificReasonsToHUD() async {
        actor FailingMockSTT: STTProvider {
            var errorToThrow: Error
            var callCount = 0
            init(error: Error) { self.errorToThrow = error }
            func setError(_ error: Error) { errorToThrow = error }
            func transcribe(wavData: Data) async throws -> STTResult {
                callCount += 1
                throw errorToThrow
            }
        }

        let failingSTT = FailingMockSTT(error: STTError.missingAPIKey(envVar: "GROQ_API_KEY"))
        let recorder = PipelineMockRecorder()
        let hud = MockSilentHUD()
        let executor = ActionExecutor(
            overlay: PipelineMockOverlaySink(),
            inputDriver: PipelineMockInputDriver(),
            appLauncher: PipelineMockLauncher()
        )
        let pipeline = SilentCommandPipeline(
            recorder: recorder,
            sttProvider: failingSTT,
            aiProvider: PipelineMockLLM(responses: []),
            actionExecutor: executor,
            hud: hud,
            displayProvider: { self.display },
            perceptionProvider: { _ in self.makeSamplePerception() },
            visionLookProvider: { _, _ in nil },
            micPermissionCheck: { true },
            onMissingMicPermission: {}
        )

        // Case 1: Missing API key surfaces env var name instead of generic "语音识别失败"
        pipeline.beginListening()
        await pipeline.endListeningAndExecute()?.value
        let missingKeyHUD = hud.entries.last?.text ?? ""
        #expect(missingKeyHUD != "语音识别失败")
        #expect(missingKeyHUD.contains("GROQ_API_KEY"))

        // Case 2: Network timeout surfaces timeout reason
        await failingSTT.setError(STTError.networkTimeout)
        pipeline.beginListening()
        await pipeline.endListeningAndExecute()?.value
        #expect((hud.entries.last?.text ?? "").contains("超时"))

        // Case 3: HTTP 401 surfaces status code
        await failingSTT.setError(STTError.httpError(statusCode: 401, message: "invalid api key"))
        pipeline.beginListening()
        await pipeline.endListeningAndExecute()?.value
        #expect((hud.entries.last?.text ?? "").contains("401"))

        // Case 4: All-zero silent audio is blocked locally before STT
        let callsBeforeSilence = await failingSTT.callCount
        recorder.wavToReturn = WAVEncoder.encodePCM16Mono(pcmData: Data(repeating: 0x00, count: 640), sampleRate: 16_000)
        pipeline.beginListening()
        await pipeline.endListeningAndExecute()?.value
        #expect(await failingSTT.callCount == callsBeforeSilence)
        #expect((hud.entries.last?.text ?? "").contains("MIC_ZERO_SAMPLES"))
    }

    @Test("describeExecutionFailure classifies all LLM, action, safe-mode, app-launch, and cancellation errors into distinct Chinese HUD messages")
    func describeExecutionFailureMapsAllErrorCategories() {
        let missingKey = SilentCommandPipeline.describeExecutionFailure(
            AIProviderError.missingAPIKey("OPENAI_API_KEY"),
            via: .llm
        )
        #expect(missingKey.category == "llm_missing_api_key")
        #expect(missingKey.hudMessage.contains("OPENAI_API_KEY"))

        let timeout = SilentCommandPipeline.describeExecutionFailure(URLError(.timedOut), via: .llm)
        #expect(timeout.category == "llm_timeout")
        #expect(timeout.hudMessage.contains("超时"))

        let http401 = SilentCommandPipeline.describeExecutionFailure(
            AIProviderError.httpError(statusCode: 401, message: "unauthorized"),
            via: .llm
        )
        #expect(http401.category == "llm_http_401")
        #expect(http401.hudMessage.contains("401"))

        let http502 = SilentCommandPipeline.describeExecutionFailure(
            AIProviderError.httpError(statusCode: 502, message: "bad gateway"),
            via: .llm
        )
        #expect(http502.category == "llm_http_502")
        #expect(http502.hudMessage.contains("502"))

        let parseErr = SilentCommandPipeline.describeExecutionFailure(
            AIProviderError.invalidActionJSON("not json"),
            via: .llm
        )
        #expect(parseErr.category == "llm_parse_failed")
        #expect(parseErr.hudMessage.contains("解析失败"))

        let elementMissing = SilentCommandPipeline.describeExecutionFailure(
            ActionExecutionError.elementNotFound(7),
            via: .llm
        )
        #expect(elementMissing.category == "element_not_found")
        #expect(elementMissing.hudMessage.contains("未找到目标元素"))
        #expect(elementMissing.hudMessage.contains("7"))

        let safeMode = SilentCommandPipeline.describeExecutionFailure(
            ActionExecutionError.safeModeActive(.screenCaptureBlackFrame),
            via: .llm
        )
        #expect(safeMode.category == "safe_mode_blocked")
        #expect(safeMode.hudMessage.contains("安全模式"))
        #expect(safeMode.hudMessage.contains("SCREEN_CAPTURE_BLACK_FRAME"))

        let appMissing = SilentCommandPipeline.describeExecutionFailure(
            ActionExecutionError.appLaunchFailed("GhostApp"),
            via: .fastPath
        )
        #expect(appMissing.category == "app_not_found")
        #expect(appMissing.hudMessage.contains("GhostApp"))
        #expect(appMissing.hudMessage != "打开失败")

        let cancelled = SilentCommandPipeline.describeExecutionFailure(CancellationError(), via: .llm)
        #expect(cancelled.category == "user_cancelled")
        #expect(cancelled.isCancellation == true)
        #expect(cancelled.hudMessage.contains("取消"))

        let visionMissingGemini = SilentCommandPipeline.describeExecutionFailure(
            AIProviderError.missingVisionAPIKey(provider: .gemini, envVar: "GEMINI_API_KEY"),
            via: .llm
        )
        #expect(visionMissingGemini.category == "llm_vision_missing_api_key")
        #expect(visionMissingGemini.hudMessage == "缺少 Gemini API Key（视觉模式）")

        let unsupportedClaude = SilentCommandPipeline.describeExecutionFailure(
            AIProviderError.unsupportedProvider("Claude 原生协议暂未实现，请改用 openAICompatible 中转或 cliBridge"),
            via: .llm
        )
        #expect(unsupportedClaude.category == "llm_unsupported_provider")
        #expect(unsupportedClaude.hudMessage.contains("Claude"))
    }

    @Test("SilentCommandPipeline propagates specific execution failure HUD messages across fast-path, llm, confirm, and slow-brain stages")
    @MainActor
    func pipelinePropagatesSpecificExecutionErrorsAcrossAllStages() async {
        actor ErrorThrowingLLM: PureActionLLMProvider {
            nonisolated let isSlowBrain: Bool
            var nextError: Error?
            var nextActions: [AssistantAction] = []

            init(isSlowBrain: Bool = false) {
                self.isSlowBrain = isSlowBrain
            }

            func setError(_ error: Error?) { nextError = error }
            func setActions(_ actions: [AssistantAction]) {
                nextError = nil
                nextActions = actions
            }

            func planActions(
                userCommand: String,
                perception: CompiledPerception,
                optionalVisionJPEG: Data?
            ) async throws -> [AssistantAction] {
                if let nextError { throw nextError }
                return nextActions
            }
        }

        // 1. FastPath missing app falls back to LLM; LLM-stage appLaunchFailed still surfaces specific app-not-found HUD
        let launcher = PipelineMockLauncher()
        launcher.openAppError = ActionExecutionError.appLaunchFailed("不存在的App")
        let hud = MockSilentHUD()
        let llm = ErrorThrowingLLM(isSlowBrain: false)
        await llm.setActions([.openApp(nameOrBundleId: "不存在的App")])
        let executor = ActionExecutor(
            overlay: PipelineMockOverlaySink(),
            inputDriver: PipelineMockInputDriver(),
            appLauncher: launcher
        )
        let pipeline = SilentCommandPipeline(
            recorder: PipelineMockRecorder(),
            sttProvider: PipelineMockSTT(transcript: "打开不存在的App"),
            aiProvider: llm,
            actionExecutor: executor,
            hud: hud,
            displayProvider: { self.display },
            perceptionProvider: { _ in self.makeSamplePerception() },
            visionLookProvider: { _, _ in nil },
            micPermissionCheck: { true },
            onMissingMicPermission: {}
        )

        let fastFallbackFail = await pipeline.executeTranscript("打开不存在的App")
        if case .failed = fastFallbackFail {
            let text = hud.entries.last?.text ?? ""
            #expect(text != "打开失败")
            #expect(text.contains("不存在的App"))
        } else {
            Issue.record("Expected LLM-stage .failed after fast-path fallback, got \(fastFallbackFail)")
        }

        // 2. Main LLM missing key, timeout, HTTP 502, parse failure, elementNotFound
        await llm.setError(AIProviderError.missingAPIKey("OPENAI_API_KEY"))
        _ = await pipeline.executeTranscript("帮我点发送按钮")
        let missingKeyHUD = hud.entries.last?.text ?? ""
        #expect(missingKeyHUD != "执行失败")
        #expect(missingKeyHUD.contains("OPENAI_API_KEY"))

        await llm.setError(URLError(.timedOut))
        _ = await pipeline.executeTranscript("帮我点发送按钮")
        let timeoutHUD = hud.entries.last?.text ?? ""
        #expect(timeoutHUD.contains("超时"))

        await llm.setError(AIProviderError.httpError(statusCode: 502, message: "bad gateway"))
        _ = await pipeline.executeTranscript("帮我点发送按钮")
        let http502HUD = hud.entries.last?.text ?? ""
        #expect(http502HUD.contains("502"))

        await llm.setError(AIProviderError.invalidActionJSON("corrupted"))
        _ = await pipeline.executeTranscript("帮我点发送按钮")
        let parseHUD = hud.entries.last?.text ?? ""
        #expect(parseHUD.contains("解析失败"))

        await llm.setActions([.clickElement(id: 99)])
        _ = await pipeline.executeTranscript("帮我点发送按钮")
        let elementHUD = hud.entries.last?.text ?? ""
        #expect(elementHUD.contains("未找到目标元素"))
        #expect(elementHUD.contains("99"))

        // 3. Confirmed high-risk action failure -> specific elementNotFound HUD (never generic "执行失败")
        await llm.setActions([.clickElement(id: 42, button: .left, highRisk: true)])
        let awaiting = await pipeline.executeTranscript("删除项目")
        if case .awaitingConfirmation = awaiting {
            _ = await pipeline.confirmPendingActions()
            let confirmHUD = hud.entries.last?.text ?? ""
            #expect(confirmHUD != "执行失败")
            #expect(confirmHUD.contains("42"))
        } else {
            Issue.record("Expected .awaitingConfirmation, got \(awaiting)")
        }

        // 4. Slow-brain failure -> specific timeout HUD (never generic "后台执行失败")
        let slowLLM = ErrorThrowingLLM(isSlowBrain: true)
        await slowLLM.setError(AIProviderError.cliTimedOut)
        let slowHUD = MockSilentHUD()
        let slowPipeline = SilentCommandPipeline(
            recorder: PipelineMockRecorder(),
            sttProvider: PipelineMockSTT(transcript: "重构代码"),
            aiProvider: slowLLM,
            actionExecutor: executor,
            hud: slowHUD,
            displayProvider: { self.display },
            perceptionProvider: { _ in self.makeSamplePerception() },
            visionLookProvider: { _, _ in nil },
            micPermissionCheck: { true },
            onMissingMicPermission: {}
        )
        let slowDispatched = await slowPipeline.executeTranscript("重构代码")
        #expect(slowDispatched == .slowBrainDispatched)
        try? await Task.sleep(nanoseconds: 50_000_000)
        let slowFailHUD = slowHUD.entries.last?.text ?? ""
        #expect(slowFailHUD != "后台执行失败")
        #expect(slowFailHUD.contains("超时"))
    }

    @Test("Fast-path openApp miss falls back seamlessly to LLM without showing app-not-found or cancelling parallel perception")
    @MainActor
    func fastPathMissingAppFallsBackWithoutCancellingParallelPerception() async {
        actor PerceptionTracker {
            var startCount = 0
            var cancelledCount = 0
            func markStart() { startCount += 1 }
            func markCancelled() { cancelledCount += 1 }
        }

        let launcher = PipelineMockLauncher()
        launcher.openAppError = ActionExecutionError.appLaunchFailed("Muse")
        let driver = PipelineMockInputDriver()
        let hud = MockSilentHUD()
        let llm = PipelineMockLLM(responses: [[.clickElement(id: 1)]])
        let tracker = PerceptionTracker()

        let executor = ActionExecutor(
            overlay: PipelineMockOverlaySink(),
            inputDriver: driver,
            appLauncher: launcher
        )
        let pipeline = SilentCommandPipeline(
            recorder: PipelineMockRecorder(),
            sttProvider: PipelineMockSTT(transcript: "打开我电脑当中的 Muse"),
            aiProvider: llm,
            actionExecutor: executor,
            hud: hud,
            enableParallelPerception: true,
            displayProvider: { self.display },
            perceptionProvider: { _ in
                await tracker.markStart()
                do {
                    try await Task.sleep(nanoseconds: 40_000_000)
                } catch {
                    await tracker.markCancelled()
                }
                return self.makeSamplePerception()
            },
            visionLookProvider: { _, _ in nil },
            micPermissionCheck: { true },
            onMissingMicPermission: {}
        )

        pipeline.beginListening()
        await pipeline.endListeningAndExecute()?.value

        #expect(await tracker.startCount == 1)
        #expect(await tracker.cancelledCount == 0)
        #expect(await llm.callCount == 1)
        #expect(driver.clickedPoints == [CGPoint(x: 840, y: 616)])
        #expect(hud.entries.allSatisfy { !$0.text.contains("目标应用不存在") })
    }

    @Test("Fast-path precheck miss (canResolveApp == false) skips launch, preserves parallel perception, and falls back to LLM")
    @MainActor
    func fastPathPrecheckMissPreservesParallelPerceptionAndFallsBack() async {
        actor PerceptionTracker {
            var startCount = 0
            var cancelledCount = 0
            func markStart() { startCount += 1 }
            func markCancelled() { cancelledCount += 1 }
        }

        let launcher = PipelineMockLauncher()
        launcher.resolvableApps = ["微信"] // Muse is NOT installed locally
        let driver = PipelineMockInputDriver()
        let hud = MockSilentHUD()
        let llm = PipelineMockLLM(responses: [[.clickElement(id: 1)]])
        let tracker = PerceptionTracker()

        let executor = ActionExecutor(
            overlay: PipelineMockOverlaySink(),
            inputDriver: driver,
            appLauncher: launcher
        )
        let pipeline = SilentCommandPipeline(
            recorder: PipelineMockRecorder(),
            sttProvider: PipelineMockSTT(transcript: "打开我电脑当中的 Muse"),
            aiProvider: llm,
            actionExecutor: executor,
            hud: hud,
            enableParallelPerception: true,
            displayProvider: { self.display },
            perceptionProvider: { _ in
                await tracker.markStart()
                do {
                    try await Task.sleep(nanoseconds: 40_000_000)
                } catch {
                    await tracker.markCancelled()
                }
                return self.makeSamplePerception()
            },
            visionLookProvider: { _, _ in nil },
            micPermissionCheck: { true },
            onMissingMicPermission: {}
        )

        pipeline.beginListening()
        await pipeline.endListeningAndExecute()?.value

        #expect(launcher.openedApps.isEmpty)
        #expect(await tracker.startCount == 1)
        #expect(await tracker.cancelledCount == 0)
        #expect(await llm.callCount == 1)
        #expect(driver.clickedPoints == [CGPoint(x: 840, y: 616)])
        #expect(hud.entries.allSatisfy { !$0.text.contains("目标应用不存在") })
    }
}
