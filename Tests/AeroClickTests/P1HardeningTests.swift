import CoreGraphics
import Foundation
import Testing
@testable import AeroClick

@Suite("P1 Hardening: Error Codes, Signing, Permissions, Audio, Screen & Diagnostics")
struct P1HardeningTests {
    @Test("AeroErrorCode exposes all required P1 strong-typed codes with non-empty messages")
    func aeroErrorCodesComplete() {
        let expectedRawValues: [String] = [
            "TCC_MIC_DENIED",
            "TCC_AX_DENIED",
            "TCC_SCREEN_DENIED",
            "TCC_INPUT_MONITORING_NEEDED",
            "APP_TRANSLOCATED",
            "SIGNING_IDENTITY_CHANGED",
            "MIC_ZERO_SAMPLES",
            "MIC_SIGNAL_TOO_LOW",
            "AUDIO_ROUTE_LOST",
            "SCREEN_CAPTURE_BLACK_FRAME",
            "TAP_CREATE_FAILED",
            "TAP_NO_EVENTS_RECEIVED",
            "SAFE_MODE_ACTIVE",
        ]

        let allRawValues = Set(AeroErrorCode.allCases.map(\.rawValue))
        for code in expectedRawValues {
            #expect(allRawValues.contains(code), "Missing AeroErrorCode: \(code)")
            let parsed = AeroErrorCode(rawValue: code)
            #expect(parsed != nil)
            if let parsed {
                #expect(!parsed.userMessage.isEmpty)
                #expect(!parsed.remediationHint.isEmpty)
            }
        }

        // Neutral multi-cause hint for MIC_ZERO_SAMPLES (TCC / mute / wake / empty route)
        let zeroHint = AeroErrorCode.micZeroSamples.userMessage + AeroErrorCode.micZeroSamples.remediationHint
        #expect(zeroHint.contains("TCC") || zeroHint.contains("权限"))
        #expect(zeroHint.contains("静音") || zeroHint.contains("唤醒") || zeroHint.contains("路由"))
    }

    @Test("AeroLogger provides exactly the 4 core subsystem categories")
    func aeroLoggerCoreCategories() {
        #expect(AeroLogger.subsystem == "com.local.aeroclick")
        #expect(AeroLogger.coreCategories == ["trigger", "audio", "perception", "tcc"])
        _ = AeroLogger.trigger
        _ = AeroLogger.audio
        _ = AeroLogger.perception
        _ = AeroLogger.tcc
    }

    @Test("SigningIdentityTracker detects signing identity change across launches and ad-hoc cdhash drift")
    func signingIdentityTrackerDetectsChanges() throws {
        let suiteName = "com.local.aeroclick.test.signing.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let stableReq = #"designated => identifier "com.local.aeroclick" and certificate leaf = H"6fc968434ccb73ac5f9e1a38af6cca2ded415229""#
        let changedReq = #"designated => identifier "com.local.aeroclick" and certificate leaf = H"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa""#
        let adhocReq = #"designated => cdhash H"1111222233334444555566667777888899990000""#

        // First launch records baseline with no change alert
        let first = SigningIdentityTracker.evaluate(
            info: CodeSigningSnapshot(
                identifier: "com.local.aeroclick",
                designatedRequirement: stableReq,
                cdHashHex: "1111",
                teamIdentifier: nil
            ),
            defaults: defaults
        )
        #expect(first.errorCode == nil)
        #expect(first.identityChanged == false)

        // Rebuild with same certificate (new cdHash, same designatedRequirement) -> no false alarm
        let rebuildSameCert = SigningIdentityTracker.evaluate(
            info: CodeSigningSnapshot(
                identifier: "com.local.aeroclick",
                designatedRequirement: stableReq,
                cdHashHex: "2222",
                teamIdentifier: nil
            ),
            defaults: defaults
        )
        #expect(rebuildSameCert.errorCode == nil)
        #expect(rebuildSameCert.identityChanged == false)

        // Different certificate -> SIGNING_IDENTITY_CHANGED
        let certChanged = SigningIdentityTracker.evaluate(
            info: CodeSigningSnapshot(
                identifier: "com.local.aeroclick",
                designatedRequirement: changedReq,
                cdHashHex: "3333",
                teamIdentifier: nil
            ),
            defaults: defaults
        )
        #expect(certChanged.errorCode == .signingIdentityChanged)
        #expect(certChanged.identityChanged == true)

        // Ad-hoc cdhash requirement -> detected as ad-hoc drift
        let adhocEval = SigningIdentityTracker.evaluate(
            info: CodeSigningSnapshot(
                identifier: "com.local.aeroclick",
                designatedRequirement: adhocReq,
                cdHashHex: "4444",
                teamIdentifier: nil
            ),
            defaults: defaults
        )
        #expect(adhocEval.isAdhoc == true)
        #expect(adhocEval.errorCode == .signingIdentityChanged || adhocEval.errorCode == .signingAdhocDrift)
    }

    @Test("PermissionGate enforces sequential Mic -> AX -> Screen order and blocks concurrent popups")
    @MainActor
    func permissionGateSequentialAndSinglePromptLatch() async {
        #expect(PermissionGate.onboardingOrder == [.microphone, .accessibility, .screenRecording])

        let none = PermissionSnapshot(accessibilityGranted: false, screenRecordingGranted: false, microphoneGranted: false)
        #expect(PermissionGate.nextMissingPermission(in: none) == .microphone)

        let micOnly = PermissionSnapshot(accessibilityGranted: false, screenRecordingGranted: false, microphoneGranted: true)
        #expect(PermissionGate.nextMissingPermission(in: micOnly) == .accessibility)

        let micAndAX = PermissionSnapshot(accessibilityGranted: true, screenRecordingGranted: false, microphoneGranted: true)
        #expect(PermissionGate.nextMissingPermission(in: micAndAX) == .screenRecording)

        let all = PermissionSnapshot(accessibilityGranted: true, screenRecordingGranted: true, microphoneGranted: true)
        #expect(PermissionGate.nextMissingPermission(in: all) == nil)

        // Single-prompt latch prevents concurrent system dialogs
        final class Counter: @unchecked Sendable { var prompts = 0 }
        let counter = Counter()
        let gate = PermissionGate(
            snapshotProvider: { none },
            microphoneRequester: {
                counter.prompts += 1
                try? await Task.sleep(for: .milliseconds(40))
                return false
            },
            accessibilityPrompter: {
                counter.prompts += 1
            },
            screenRecordingPrompter: {
                counter.prompts += 1
            },
            settingsOpener: { _ in }
        )

        async let firstOutcome = gate.request(.microphone)
        try? await Task.sleep(for: .milliseconds(5))
        let secondOutcome = await gate.request(.accessibility)
        let first = await firstOutcome

        #expect(first == .prompted(granted: false))
        #expect(secondOutcome == .suppressedConcurrentPrompt)
        #expect(counter.prompts == 1)
    }

    @Test("PermissionGate writes pending recheck before restart and re-verifies real TCC on cold launch")
    @MainActor
    func permissionGatePendingRecheckAfterRestart() throws {
        let suiteName = "com.local.aeroclick.test.recheck.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let gate = PermissionGate(
            snapshotProvider: {
                PermissionSnapshot(accessibilityGranted: true, screenRecordingGranted: false, microphoneGranted: true)
            },
            defaults: defaults
        )

        gate.markPendingRecheck(for: [.accessibility, .screenRecording])
        #expect(gate.pendingRecheckKinds() == [.accessibility, .screenRecording])

        // Cold launch re-measures real status (AX granted, Screen STILL missing -> never blindly trusts restart)
        let report = gate.consumeAndVerifyPendingRecheck()
        #expect(report?.checkedKinds == [.accessibility, .screenRecording])
        #expect(report?.stillMissing == [.screenRecording])
        #expect(report?.errorCodes == [.tccScreenDenied])
        // Flag consumed cleanly
        #expect(gate.pendingRecheckKinds().isEmpty)
        #expect(gate.consumeAndVerifyPendingRecheck() == nil)
    }

    @Test("AudioSampleAnalyzer strictly separates MIC_ZERO_SAMPLES from MIC_SIGNAL_TOO_LOW (< -50 dBFS)")
    func audioSampleAnalyzerSilenceDichotomy() {
        func makePCM16(_ samples: [Int16]) -> Data {
            var data = Data(capacity: samples.count * 2)
            for s in samples {
                var le = s.littleEndian
                withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
            }
            return data
        }

        // All zero samples -> MIC_ZERO_SAMPLES
        let zeros = AudioSampleAnalyzer.analyze(pcm16Data: makePCM16([0, 0, 0, 0, 0, 0]))
        #expect(zeros.allZero == true)
        #expect(zeros.errorCode == .micZeroSamples)

        // Non-zero noise floor below -50 dBFS (103 / 32768 ≈ -50.05 dBFS) -> MIC_SIGNAL_TOO_LOW
        let tooLow = AudioSampleAnalyzer.analyze(pcm16Data: makePCM16([0, 12, -103, 5, 0]))
        #expect(tooLow.allZero == false)
        #expect(tooLow.peakDBFS < -50.0)
        #expect(tooLow.errorCode == .micSignalTooLow)

        // Valid speech amplitude >= -50 dBFS (104 / 32768 ≈ -49.97 dBFS, and 4000 ≈ -18.3 dBFS) -> nil error
        let boundaryValid = AudioSampleAnalyzer.analyze(pcm16Data: makePCM16([0, 104, -50, 0]))
        #expect(boundaryValid.allZero == false)
        #expect(boundaryValid.peakDBFS >= -50.0)
        #expect(boundaryValid.errorCode == nil)

        let speech = AudioSampleAnalyzer.analyze(pcm16Data: makePCM16([0, 4000, -3200, 1500]))
        #expect(speech.errorCode == nil)
        #expect(speech.peakDBFS > -20.0)

        // WAV wrapper analysis works identically
        let wav = WAVEncoder.encodePCM16Mono(pcmData: makePCM16([0, 0, 0, 0]), sampleRate: 16_000)
        #expect(AudioSampleAnalyzer.analyzeWAV(wav).errorCode == .micZeroSamples)
    }

    @Test("AudioRecorder blocks prepare/start when mic is unauthorized or input route is lost")
    func audioRecorderEnforcesPermissionAndRouteGuards() {
        let unauthorized = AudioRecorder(
            config: .default,
            micAuthorizationProvider: { false },
            inputDeviceAvailabilityProvider: { true },
            installSystemObservers: false
        )
        #expect(throws: AudioRecorderError.microphonePermissionDenied) {
            try unauthorized.prepare()
        }
        #expect(throws: AudioRecorderError.microphonePermissionDenied) {
            try unauthorized.startRecording()
        }

        let noRoute = AudioRecorder(
            config: .default,
            micAuthorizationProvider: { true },
            inputDeviceAvailabilityProvider: { false },
            installSystemObservers: false
        )
        #expect(throws: AudioRecorderError.audioRouteLost) {
            try noRoute.prepare()
        }
        #expect(throws: AudioRecorderError.audioRouteLost) {
            try noRoute.startRecording()
        }
    }

    @Test("Cloud-first HybridSTTProvider never invokes Apple Speech when API key is absent or cloud fails")
    func cloudFirstSTTNeverLeaksToAppleSpeech() async {
        actor CountingFallback: STTProvider {
            var calls = 0
            func transcribe(wavData: Data) async throws -> STTResult {
                calls += 1
                return STTResult(text: "should-never-run", provider: .appleSpeechFallback)
            }
        }

        let wav = WAVEncoder.encodePCM16Mono(pcmData: Data(repeating: 0x10, count: 640), sampleRate: 16_000)
        let spyFallback = CountingFallback()
        let cloudOnly = HybridSTTProvider(
            config: AppConfig.default.voice, // .cloudFirst
            environment: [:],
            fallbackProvider: spyFallback
        )

        await #expect(throws: STTError.missingAPIKey(envVar: "GEMINI_API_KEY")) {
            _ = try await cloudOnly.transcribe(wavData: wav)
        }
        #expect(await spyFallback.calls == 0)
    }

    private func makeRGBAImage(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8, a: UInt8) -> CGImage {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for i in stride(from: 0, to: bytes.count, by: 4) {
            bytes[i] = r
            bytes[i + 1] = g
            bytes[i + 2] = b
            bytes[i + 3] = a
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        return context.makeImage()!
    }

    @Test("ScreenFrameValidator intercepts all-black and all-transparent frames while allowing dark-mode UI")
    func screenFrameValidatorDetectsBlackAndTransparentFrames() {
        let allBlack = makeRGBAImage(width: 64, height: 64, r: 0, g: 0, b: 0, a: 255)
        let blackResult = ScreenFrameValidator.validate(allBlack)
        #expect(blackResult.isValid == false)
        #expect(blackResult.isAllBlack == true)
        #expect(blackResult.errorCode == .screenCaptureBlackFrame)
        #expect(throws: ScreenCaptureError.blackOrTransparentFrame) {
            _ = try ScreenCapturer.processCapturedImage(allBlack, previousHash: nil)
        }

        let allTransparent = makeRGBAImage(width: 64, height: 64, r: 0, g: 0, b: 0, a: 0)
        let transparentResult = ScreenFrameValidator.validate(allTransparent)
        #expect(transparentResult.isValid == false)
        #expect(transparentResult.isAllTransparent == true)
        #expect(transparentResult.errorCode == .screenCaptureBlackFrame)
        #expect(throws: ScreenCaptureError.blackOrTransparentFrame) {
            _ = try ScreenCapturer.processCapturedImage(allTransparent, previousHash: nil)
        }

        // Real dark-mode window (#202020) passes non-black validation
        let darkModeWindow = makeRGBAImage(width: 64, height: 64, r: 32, g: 32, b: 32, a: 255)
        let darkResult = ScreenFrameValidator.validate(darkModeWindow)
        #expect(darkResult.isValid == true)
        #expect(darkResult.errorCode == nil)
    }

    @Test("Safe Mode blocks automated clicks in ActionExecutor and auto-engages on black-frame perception")
    @MainActor
    func safeModeBlocksAutomatedClicks() async throws {
        final class NoOpOverlay: OverlayActionSink {
            func point(to localPoint: CGPoint, on display: DisplayBounds) {}
            func showBox(_ localRect: CGRect, label: String?) {}
            func showArrow(from start: CGPoint, to end: CGPoint) {}
            func showCaption(_ text: String, anchor: CGPoint, on display: DisplayBounds) {}
        }
        final class RecordingDriver: SystemInputDriver, @unchecked Sendable {
            var clickCount = 0
            func click(at axPoint: CGPoint, button: MouseButton) throws { clickCount += 1 }
            func doubleClick(at axPoint: CGPoint) throws { clickCount += 1 }
            func typeText(_ text: String) throws { clickCount += 1 }
            func hotkey(key: String, modifiers: [KeyModifier]) throws { clickCount += 1 }
            func scroll(at axPoint: CGPoint?, deltaX: Int32, deltaY: Int32) throws { clickCount += 1 }
            func sleep(milliseconds: Int) async {}
        }

        let display = DisplayBounds(
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 863),
            primaryScreenHeight: 900,
            safeTopInset: 37
        )
        let driver = RecordingDriver()
        let executor = ActionExecutor(overlay: NoOpOverlay(), inputDriver: driver)
        var sm = AssistantStateMachine(phase: .thinking, safetyMode: .execute)
        sm.enterSafeMode(reason: .screenCaptureBlackFrame)
        #expect(sm.isSafeModeActive == true)

        await #expect(throws: ActionExecutionError.safeModeActive(.screenCaptureBlackFrame)) {
            _ = try await executor.execute([.click(at: NormalizedPoint(x: 500, y: 500))], on: display, stateMachine: &sm)
        }
        #expect(driver.clickCount == 0)
    }

    @Test("DiagnosticReportRedactor masks all API keys and bearer tokens while keeping report readable")
    func diagnosticReportRedactorMasksSecrets() {
        let raw = """
        Bundle: /Users/test/Applications/AeroClick.app
        Authorization: Bearer gsk_super_secret_1234567890abcdef
        "apiKey": "sk-proj-secret-abcdef1234567890"
        "sttAPIKey": "gsk_another_secret_key_99999"
        GEMINI_API_KEY=AIzaSyDummySecretValue1234567890
        """
        let redacted = DiagnosticReportRedactor.redact(raw)

        #expect(redacted.contains("~/Applications/AeroClick.app"))
        #expect(!redacted.contains("gsk_super_secret"))
        #expect(!redacted.contains("sk-proj-secret"))
        #expect(!redacted.contains("gsk_another_secret"))
        #expect(!redacted.contains("AIzaSyDummySecret"))
        #expect(redacted.contains("[REDACTED]"))
    }

    @Test("DiagnosticDryRunEvaluator routes local commands without executing and flags perception commands")
    func diagnosticDryRunEvaluatesWithoutExecuting() {
        let fast = DiagnosticDryRunEvaluator.evaluateLocal(
            command: "打开微信",
            activeBundleID: nil,
            recipeCache: .withBuiltInRecipes
        )
        #expect(fast.matchedStage == .localFastPath)
        #expect(fast.summary.contains("微信") || fast.summary.contains("WeChat"))

        let needsPerception = DiagnosticDryRunEvaluator.evaluateLocal(
            command: "点击右上角的导出按钮",
            activeBundleID: "com.apple.Safari",
            recipeCache: RecipeCache()
        )
        #expect(needsPerception.matchedStage == .requiresPerception)
    }

    @Test("Route logs use only known categories")
    func routeLogPrivacy() throws {
        let url = try #require(URL(string: "aeroclick://diag/act?q=PrivateQuery&dryRun=1"))
        let route = try AeroClickURLParser.parse(url).get()
        #expect(route.logCategory == "diag/act")
    }

    @Test("DiagnosticReportBuilder emits structured report with zero leaked secrets")
    func diagnosticReportBuilderIsRedacted() {
        var config = AppConfig.default
        config.voice.sttAPIKey = "gsk_must_never_leak_987654321"
        config.voice.sttEndpointURL = "https://PrivateLogin:PrivatePass@example.org:8443/PrivatePath?x=PrivateQuery#PrivateFragment"
        let report = DiagnosticReportBuilder.buildReport(
            bundleIdentifier: "com.local.aeroclick",
            bundlePath: "/Users/test/Applications/AeroClick.app",
            startupError: nil,
            signingEvaluation: nil,
            permissions: PermissionSnapshot(accessibilityGranted: true, screenRecordingGranted: false, microphoneGranted: true),
            pendingRecheckReport: nil,
            safeModeReason: .screenCaptureBlackFrame,
            eventTaps: [],
            audioDevice: AudioInputDeviceInfo(deviceID: 1, name: "PrivateHeadset", nominalSampleRate: 48000, inputChannelCount: 1),
            micResult: MicDiagnosticResult(deviceName: "PrivateHeadset", sampleRateHz: 16000, durationSeconds: 3,
                peakDBFS: -10, rmsDBFS: -20, wavPath: NSHomeDirectory() + "/Library/Logs/AeroClick/last.wav",
                errorCode: nil, detailMessage: "PrivateHeadset"),
            screenResult: nil,
            dryRunResult: DryRunEvaluationResult(command: "PrivateCmd", matchedStage: .localFastPath,
                summary: "PrivateSummary", perceptionManifestPreview: nil, errorCode: nil),
            config: config
        )
        #expect(report.contains("~/Applications/AeroClick.app"))
        #expect(report.contains("~/Library/Logs/AeroClick/last.wav"))
        #expect(report.contains("Endpoint: https://example.org\n"))
        #expect(report.contains("stage=localFastPath chars=10 status=OK"))
        #expect(!report.contains("Private"))
        #expect(report.contains("AeroClick Diagnostic Report"))
        #expect(report.contains("SCREEN_CAPTURE_BLACK_FRAME"))
        #expect(report.contains("TCC_SCREEN_DENIED"))
        #expect(!report.contains("gsk_must_never_leak"))
    }
}
