import AppKit
import Foundation
import OSLog

@MainActor
final class AeroClickAppDelegate: NSObject, NSApplicationDelegate {
    private static let logger = Logger(subsystem: "com.local.aeroclick", category: "App")
    private var overlayController: OverlayPanelController?
    private var notchCapsuleController: NotchCapsuleController?
    private var menuBarController: MenuBarController?
    private var controlPanelController: ControlPanelWindowController?
    private let urlRouter = AppleEventURLRouter()
    private var rightOptionTrigger: RightOptionEventTapController?
    private var pipeline: SilentCommandPipeline?

    func applicationWillFinishLaunching(_ notification: Notification) {
        urlRouter.register()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let startupError = AppBundleEnvironment.validateBundlePath(Bundle.main.bundlePath)
        if let startupError {
            AeroLogger.tcc.error("Startup environment check failed: \(startupError.rawValue, privacy: .public) at \(Bundle.main.bundlePath, privacy: .public)")
        }

        let signingSnapshot = CodeSigningInspector.inspectCurrentProcess()
        let signingEvaluation = SigningIdentityTracker.evaluate(info: signingSnapshot)
        if let signingError = signingEvaluation.errorCode {
            AeroLogger.tcc.warning("Signing identity check alert: \(signingError.rawValue, privacy: .public)")
        }

        let pendingRecheckReport = PermissionGate.shared.consumeAndVerifyPendingRecheck()
        let (config, configLoadFailed) = AppConfigStore.loadForStartup()
        if configLoadFailed {
            Self.logger.error("Configuration unavailable. Locked to guideOnly until restart.")
        }

        let recipeCache: RecipeCache
        do {
            recipeCache = try RecipeCacheStore.loadOrCreateDefault()
        } catch {
            Self.logger.error("Failed to load recipe cache, using built-in recipes: \(String(describing: error), privacy: .public)")
            recipeCache = .withBuiltInRecipes
        }

        let overlay = OverlayPanelController()
        let notchCapsule = NotchCapsuleController()
        let triggerDisplay = RightOptionStateMachine().displayShortcut
        let menuBar = MenuBarController(
            overlayController: overlay,
            hudFeedback: notchCapsule,
            triggerDisplay: triggerDisplay,
            config: config,
            configLoadFailed: configLoadFailed
        )

        let sharedTransport = URLSessionHTTPTransport.shared
        let recorder = AudioRecorder(config: .default)
        let secrets = AppConfigStore.secretStore(preferSecretsFile: config.preferSecretsFile != false)
        let sttProvider = HybridSTTProvider(config: config.voice, secretStore: secrets, transport: sharedTransport)
        let sharedGeminiAccount = config.voice.sttAPIKeyEnv == "GEMINI_API_KEY"
            && config.providers.gemini.apiKeyEnv == "GEMINI_API_KEY"
        AeroLogger.trigger.notice(
            "Planner routing textAX=\(config.effectiveTextProvider.rawValue, privacy: .public) vision=\(config.effectiveVisionProvider.rawValue, privacy: .public) sharedGeminiAccount=\(sharedGeminiAccount, privacy: .public)"
        )
        let aiProvider = ConfiguredAIProviderRouter(config: config, secretStore: secrets, transport: sharedTransport)
        let prewarmEndpointURL = URL(string: config.providers.gemini.baseURL)
        let excludedWindowID = overlay.windowID
        let actionExecutor = ActionExecutor(
            overlay: OverlayStateActionSink(state: overlay.state),
            inputDriver: CGEventInputDriver(),
            appLauncher: NSWorkspaceAppLauncher(),
            appAdapter: AppAdapterExecutor(),
            hashProbe: ActiveWindowHashProbe(
                excludingWindowID: excludedWindowID,
                display: overlay.currentDisplayBounds
            ),
            ocrScanner: ActiveWindowLocalOCRScanner(
                excludingWindowID: excludedWindowID,
                display: overlay.currentDisplayBounds
            ),
            foregroundProbe: LiveForegroundAppProbe(),
            mouseLocationProvider: LiveMouseLocationProvider()
        )

        let commandPipeline = SilentCommandPipeline(
            recorder: recorder,
            sttProvider: sttProvider,
            aiProvider: aiProvider,
            actionExecutor: actionExecutor,
            hud: notchCapsule,
            searchEngine: config.effectiveSearchEngine,
            triggerMode: config.voice.triggerMode,
            silenceEndpointMs: config.voice.silenceEndpointMs,
            safetyMode: config.interactionMode,
            recipeCache: recipeCache,
            recipePersistenceURL: RecipeCacheStore.defaultRecipesURL,
            onBeginListeningPrewarm: {
                if let url = prewarmEndpointURL {
                    sharedTransport.prewarm(endpointURL: url)
                }
            },
            displayProvider: { [weak overlay] in
                overlay?.syncToActiveScreen()
                return overlay?.currentDisplayBounds ?? DisplayBounds(
                    frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                    visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 863),
                    primaryScreenHeight: 900,
                    safeTopInset: 0
                )
            },
            activeBundleProvider: {
                NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            },
            perceptionProvider: { display in
                await PerceptionCompiler.compileActiveWindow(
                    excludingWindowID: excludedWindowID,
                    display: display,
                    includeOCR: true
                )
            },
            visionLookProvider: { roi, display in
                let secureFieldLookup: @Sendable () async -> SecureFieldLookupResult = {
                    await AXTreeExtractor.captureFocusedWindowSecureFieldFramesAsync()
                }
                if let roi {
                    let result = try await ScreenCapturer.captureNormalizedROI(
                        region: roi,
                        excludingWindowID: excludedWindowID,
                        display: display,
                        secureFieldLookup: secureFieldLookup
                    )
                    return result.jpegData
                } else {
                    let result = try await ScreenCapturer.captureActiveWindowROI(
                        excludingWindowID: excludedWindowID,
                        display: display,
                        previousHash: nil,
                        secureFieldLookup: secureFieldLookup
                    )
                    return result.jpegData
                }
            }
        )
        recorder.setRouteLostHandler { [weak recorder, weak commandPipeline] _, lostSession in
            Task { @MainActor in
                guard recorder?.currentSessionID == lostSession else { return }
                commandPipeline?.handleAudioRouteLost()
            }
        }
        // P1 Hard Invariant #3: Never call commandPipeline.prepare() unconditionally on launch;
        // AudioRecorder only prepares/starts AVAudioEngine after verifying microphone TCC `.authorized`.

        let controlPanel = ControlPanelWindowController(
            startupError: startupError,
            signingEvaluation: signingEvaluation,
            pendingRecheckReport: pendingRecheckReport,
            config: config
        )
        controlPanel.model.configLoadFailed = configLoadFailed
        PermissionGate.shared.onPreparePromptPresentation = { [weak controlPanel] kind in
            controlPanel?.presentForPermissionPrompt(kind)
        }
        commandPipeline.onSafeModeChanged = { [weak controlPanel] reason in
            controlPanel?.model.safeModeReason = reason
        }
        controlPanel.onListenRequested = { [weak commandPipeline] in
            commandPipeline?.beginListening()
        }
        controlPanel.onOpenConfigRequested = { [weak menuBar] in
            menuBar?.triggerOpenConfigFolder()
        }
        controlPanel.onClearSafeModeRequested = { [weak commandPipeline] in
            commandPipeline?.clearSafeMode()
        }
        controlPanel.onRunMicTestRequested = { [weak controlPanel] in
            let device = AudioInputDeviceInspector.currentDefaultInputDevice()
            guard PermissionGate.isMicrophoneAuthorized() else {
                return MicDiagnosticResult(
                    deviceName: device.name,
                    sampleRateHz: Int(device.nominalSampleRate),
                    durationSeconds: 0,
                    peakDBFS: AudioSampleAnalyzer.silenceFloorDBFS,
                    rmsDBFS: AudioSampleAnalyzer.silenceFloorDBFS,
                    wavPath: nil,
                    errorCode: .tccMicDenied,
                    detailMessage: AeroErrorCode.tccMicDenied.userMessage
                )
            }
            guard device.isAvailable else {
                return MicDiagnosticResult(
                    deviceName: device.name,
                    sampleRateHz: 0,
                    durationSeconds: 0,
                    peakDBFS: AudioSampleAnalyzer.silenceFloorDBFS,
                    rmsDBFS: AudioSampleAnalyzer.silenceFloorDBFS,
                    wavPath: nil,
                    errorCode: .audioRouteLost,
                    detailMessage: AeroErrorCode.audioRouteLost.userMessage
                )
            }

            let diagRecorder = AudioRecorder(config: .default, installSystemObservers: false)
            diagRecorder.setLevelUpdateHandler { [weak controlPanel] db in
                Task { @MainActor in
                    controlPanel?.model.liveMicDBFS = db
                }
            }
            do {
                try diagRecorder.startRecording()
                try? await Task.sleep(for: .seconds(3.0))
                let wavData = diagRecorder.stopRecording()
                let analysis = AudioSampleAnalyzer.analyzeWAV(wavData)
                var savedPath: String?
                if wavData.count > 44 {
                    savedPath = (try? AudioRecorder.saveDiagnosticWAV(wavData))?.path
                }
                let message = analysis.errorCode?.userMessage ?? "录音正常，已落盘 last.wav，可点击「回放 last.wav」试听。"
                return MicDiagnosticResult(
                    deviceName: device.name,
                    sampleRateHz: AudioCaptureConfig.default.sampleRateHz,
                    durationSeconds: 3.0,
                    peakDBFS: analysis.peakDBFS,
                    rmsDBFS: analysis.rmsDBFS,
                    wavPath: savedPath,
                    errorCode: analysis.errorCode,
                    detailMessage: message
                )
            } catch let recError as AudioRecorderError {
                let code = recError.errorCode ?? .audioRouteLost
                return MicDiagnosticResult(
                    deviceName: device.name,
                    sampleRateHz: Int(device.nominalSampleRate),
                    durationSeconds: 0,
                    peakDBFS: AudioSampleAnalyzer.silenceFloorDBFS,
                    rmsDBFS: AudioSampleAnalyzer.silenceFloorDBFS,
                    wavPath: nil,
                    errorCode: code,
                    detailMessage: code.userMessage
                )
            } catch {
                return MicDiagnosticResult(
                    deviceName: device.name,
                    sampleRateHz: Int(device.nominalSampleRate),
                    durationSeconds: 0,
                    peakDBFS: AudioSampleAnalyzer.silenceFloorDBFS,
                    rmsDBFS: AudioSampleAnalyzer.silenceFloorDBFS,
                    wavPath: nil,
                    errorCode: .audioRouteLost,
                    detailMessage: error.localizedDescription
                )
            }
        }
        controlPanel.onRunScreenTestRequested = { [weak overlay, weak commandPipeline] in
            guard PermissionGate.isScreenRecordingGranted() else {
                commandPipeline?.enterSafeMode(reason: .tccScreenDenied)
                return ScreenDiagnosticResult(
                    pixelWidth: 0,
                    pixelHeight: 0,
                    maxRGB: 0,
                    maxAlpha: 0,
                    meanLuminance: 0,
                    errorCode: .tccScreenDenied,
                    thumbnailJPEGData: nil,
                    detailMessage: AeroErrorCode.tccScreenDenied.userMessage
                )
            }
            overlay?.syncToActiveScreen()
            let display = overlay?.currentDisplayBounds ?? DisplayBounds(
                frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 863),
                primaryScreenHeight: 900,
                safeTopInset: 0
            )
            do {
                let secureFieldLookup: @Sendable () async -> SecureFieldLookupResult = {
                    await AXTreeExtractor.captureFocusedWindowSecureFieldFramesAsync()
                }
                let payload = try await ScreenCapturer.withActiveWindowFrame(
                    excludingWindowID: excludedWindowID,
                    display: display,
                    maxLongEdge: 640,
                    secureFieldLookup: secureFieldLookup
                ) { @Sendable cgImage, _ -> ScreenDiagnosticResult in
                    let validation = ScreenFrameValidator.validate(cgImage)
                    let processed = try? ScreenCapturer.processCapturedImage(
                        cgImage,
                        previousHash: nil,
                        maxLongEdge: 480,
                        jpegQuality: 0.65
                    )
                    return ScreenDiagnosticResult(
                        pixelWidth: cgImage.width,
                        pixelHeight: cgImage.height,
                        maxRGB: validation.maxRGB,
                        maxAlpha: validation.maxAlpha,
                        meanLuminance: validation.meanLuminance,
                        errorCode: validation.errorCode,
                        thumbnailJPEGData: processed?.jpegData,
                        detailMessage: validation.isValid ? "截图包含有效画面，非黑帧校验通过。" : AeroErrorCode.screenCaptureBlackFrame.userMessage
                    )
                }
                if let code = payload.errorCode {
                    commandPipeline?.enterSafeMode(reason: code)
                }
                return payload
            } catch ScreenCaptureError.blackOrTransparentFrame {
                commandPipeline?.enterSafeMode(reason: .screenCaptureBlackFrame)
                return ScreenDiagnosticResult(
                    pixelWidth: 0,
                    pixelHeight: 0,
                    maxRGB: 0,
                    maxAlpha: 0,
                    meanLuminance: 0,
                    errorCode: .screenCaptureBlackFrame,
                    thumbnailJPEGData: nil,
                    detailMessage: AeroErrorCode.screenCaptureBlackFrame.userMessage
                )
            } catch let ScreenCaptureError.secureFieldRedactionUnavailable(reason) {
                AeroLogger.perception.error(
                    "Diagnostic screenshot blocked [PERCEPTION_FAILED] secure-field redaction unavailable (reason=\(reason, privacy: .public))"
                )
                commandPipeline?.enterSafeMode(reason: .perceptionFailed)
                return ScreenDiagnosticResult(
                    pixelWidth: 0,
                    pixelHeight: 0,
                    maxRGB: 0,
                    maxAlpha: 0,
                    meanLuminance: 0,
                    errorCode: .perceptionFailed,
                    thumbnailJPEGData: nil,
                    detailMessage: "安全脱敏校验不可用（\(reason)），已阻断截图并进入安全模式。"
                )
            } catch {
                commandPipeline?.enterSafeMode(reason: .tccScreenDenied)
                return ScreenDiagnosticResult(
                    pixelWidth: 0,
                    pixelHeight: 0,
                    maxRGB: 0,
                    maxAlpha: 0,
                    meanLuminance: 0,
                    errorCode: .tccScreenDenied,
                    thumbnailJPEGData: nil,
                    detailMessage: "截图失败：\(error.localizedDescription)"
                )
            }
        }
        controlPanel.onRunDryRunRequested = { [weak overlay, weak commandPipeline] command in
            let activeBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            let local = DiagnosticDryRunEvaluator.evaluateLocal(
                command: command,
                activeBundleID: activeBundle,
                recipeCache: recipeCache
            )
            guard local.matchedStage == .requiresPerception else {
                return local
            }
            overlay?.syncToActiveScreen()
            let display = overlay?.currentDisplayBounds ?? DisplayBounds(
                frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 863),
                primaryScreenHeight: 900,
                safeTopInset: 0
            )
            let compiled = await PerceptionCompiler.compileActiveWindow(
                excludingWindowID: excludedWindowID,
                display: display,
                includeOCR: PermissionGate.isScreenRecordingGranted()
            )
            if let error = compiled.perceptionError {
                commandPipeline?.enterSafeMode(reason: error)
                return DryRunEvaluationResult(
                    command: command,
                    matchedStage: .requiresPerception,
                    summary: "感知采集触发异常 [\(error.rawValue)]，已进入安全模式。",
                    perceptionManifestPreview: nil,
                    errorCode: error
                )
            }
            return DryRunEvaluationResult(
                command: command,
                matchedStage: .requiresPerception,
                summary: "感知 Dry-Run 完成：\(compiled.appName) · SoM \(compiled.fusedElementCount) 节点 (AX \(compiled.axNodeCount) + OCR \(compiled.ocrLineCount))，未执行点击。",
                perceptionManifestPreview: String(compiled.manifest.prefix(320)),
                errorCode: nil
            )
        }
        controlPanel.onQuitRequested = { [weak overlay, weak notchCapsule] in
            notchCapsule?.clear()
            overlay?.clearAll()
            NSApplication.shared.terminate(nil)
        }

        notchCapsule.onEmergencyStopRequested = { [weak commandPipeline, weak overlay] in
            _ = commandPipeline?.handleEscapeKey()
            overlay?.clearAll()
        }

        menuBar.onOpenControlPanel = { [weak controlPanel] in
            controlPanel?.showPanel()
        }
        menuBar.onListenRequested = { [weak commandPipeline] in
            commandPipeline?.beginListening()
        }
        menuBar.onSafetyModeChanged = { [weak commandPipeline] mode in
            commandPipeline?.setSafetyMode(mode)
        }

        let trigger = RightOptionEventTapController(mode: config.voice.triggerMode) { [weak commandPipeline, weak overlay] event in
            Task { @MainActor in
                commandPipeline?.handleRightOptionEvent(event)
                if event == .escapePressed {
                    overlay?.clearAll()
                }
            }
        }
        commandPipeline.onActivityChanged = { [weak trigger] activity in
            trigger?.updatePipelineActivity(activity)
        }
        let tapStarted = trigger.start()

        self.overlayController = overlay
        self.notchCapsuleController = notchCapsule
        self.menuBarController = menuBar
        self.controlPanelController = controlPanel
        self.rightOptionTrigger = trigger
        self.pipeline = commandPipeline
        DispatchQueue.global(qos: .userInitiated).async { sttProvider.prewarmSecret() }

        let allowExternalListenURL = config.voice.allowExternalListenURL
        urlRouter.allowExternalListenURL = allowExternalListenURL
        urlRouter.setRouteHandler { [weak controlPanel, weak commandPipeline] route in
            switch route {
            case .panel:
                controlPanel?.showPanel()
            case .listen:
                guard allowExternalListenURL else {
                    AeroLogger.trigger.warning(
                        "Blocked external URL trigger: aeroclick://listen (disabled by default)"
                    )
                    return
                }
                commandPipeline?.beginListening()
            case let .diagnostic(section, query, dryRun):
                controlPanel?.showPanel(diagnosticSection: section, query: query, dryRun: dryRun)
            }
        }

        if let startupError {
            notchCapsule.showStatus("[\(startupError.rawValue)] 请从 ~/Applications/AeroClick.app 打开", durationSeconds: 5.0)
            controlPanel.showPanel(diagnosticSection: .env)
        } else if let signingError = signingEvaluation.errorCode {
            notchCapsule.showStatus("[\(signingError.rawValue)] 签名身份已变化，请核对权限", durationSeconds: 5.0)
            controlPanel.showPanel(diagnosticSection: .env)
        } else if let pending = pendingRecheckReport, !pending.allResolved {
            notchCapsule.showStatus("重启后仍有未授权权限，请查看诊断页", durationSeconds: 4.0)
            controlPanel.showPanel(diagnosticSection: .env)
        } else if configLoadFailed {
            controlPanel.showPanel(diagnosticSection: .env)
        } else if !tapStarted {
            Self.logger.error("Right Option .defaultTap failed to start (missing Accessibility / Input Monitoring)")
            notchCapsule.showStatus("⚠️ \(triggerDisplay) 监听未启动：请检查辅助功能权限", durationSeconds: 5.0)
        } else {
            notchCapsule.showStartupHUD(triggerDisplay: triggerDisplay, mode: config.voice.triggerMode)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        controlPanelController?.showPanel()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        urlRouter.unregister()
        rightOptionTrigger?.stop()
        rightOptionTrigger = nil
        notchCapsuleController?.clear()
        overlayController?.clearAll()
    }
}

@main
@MainActor
enum AeroClickApp {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AeroClickAppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
