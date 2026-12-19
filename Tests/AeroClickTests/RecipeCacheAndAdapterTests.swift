import CoreGraphics
import Foundation
import Testing
@testable import AeroClick

private actor MockAdapterRunner: AppAdapterProcessRunning {
    struct Call: Equatable {
        let executablePath: String
        let arguments: [String]
        let stdinText: String?
    }

    var calls: [Call] = []
    var outputToReturn: String = "ok"

    func run(
        executablePath: String,
        arguments: [String],
        stdinData: Data?,
        timeoutSeconds: Int
    ) async throws -> String {
        let stdinText = stdinData.flatMap { String(data: $0, encoding: .utf8) }
        calls.append(Call(executablePath: executablePath, arguments: arguments, stdinText: stdinText))
        return outputToReturn
    }
}

private struct MockForegroundProbe: ForegroundAppProbing {
    let snapshot: ForegroundAppInfoSnapshot?
    func currentForegroundApp() async -> ForegroundAppInfoSnapshot? { snapshot }
}

private final class MockRecipeOCRScanner: LocalOCRScanner, @unchecked Sendable {
    var labels: [String]
    var scanCount = 0

    init(labels: [String]) {
        self.labels = labels
    }

    func scanActiveWindowOCR() async throws -> LocalOCRScanSnapshot {
        scanCount += 1
        let elements = labels.enumerated().map { idx, text in
            SoMElement(
                id: idx + 1,
                kind: .text,
                label: text,
                source: .ocr,
                axFrame: CGRect(x: 100, y: CGFloat(100 + idx * 40), width: 120, height: 28),
                axCenter: CGPoint(x: 160, y: CGFloat(114 + idx * 40)),
                normalizedFrame: NormalizedRect(x: 70, y: Double(110 + idx * 44), width: 80, height: 30),
                normalizedCenter: NormalizedPoint(x: 110, y: Double(125 + idx * 44))
            )
        }
        return LocalOCRScanSnapshot(
            elementMap: SoMElementMap(elements: elements),
            frameHash: 0x1234,
            ocrElapsedMilliseconds: 18
        )
    }
}

@MainActor
private final class RecipeTestHUD: SilentHUDFeedback {
    var messages: [String] = []
    func showStatus(_ text: String, durationSeconds: Double?) { messages.append(text) }
    func clear() {}
}

@MainActor
private final class RecipeTestOverlay: OverlayActionSink {
    func point(to localPoint: CGPoint, on display: DisplayBounds) {}
    func showBox(_ localRect: CGRect, label: String?) {}
    func showArrow(from start: CGPoint, to end: CGPoint) {}
    func showCaption(_ text: String, anchor: CGPoint, on display: DisplayBounds) {}
}

private final class RecipeTestRecorder: VoiceRecorder, @unchecked Sendable {
    func prepare() throws {}
    func startRecording() throws {}
    func stopRecording() -> Data { Data() }
}

private actor RecipeTestSTT: STTProvider {
    func transcribe(wavData: Data) async throws -> STTResult {
        STTResult(text: "", detectedLanguage: .zh, provider: .cloudOpenAICompatible)
    }
}

private actor RecipeTestLLM: PureActionLLMProvider {
    var callCount = 0
    var actionsToReturn: [AssistantAction]
    init(actionsToReturn: [AssistantAction] = [.wait(milliseconds: 1)]) {
        self.actionsToReturn = actionsToReturn
    }
    func planActions(userCommand: String, perception: CompiledPerception, optionalVisionJPEG: Data?) async throws -> [AssistantAction] {
        callCount += 1
        return actionsToReturn
    }
}

private final class RecipeTestLauncher: WorkspaceAppLaunching, @unchecked Sendable {
    var openedApps: [String] = []
    func openApp(nameOrBundleId: String) throws -> String {
        openedApps.append(nameOrBundleId)
        return AppAliasResolver.resolve(nameOrBundleId).displayName
    }
    func openURL(_ url: URL) throws {}
}

private final class RecipeTestInputDriver: SystemInputDriver, @unchecked Sendable {
    var typedTexts: [String] = []
    var hotkeys: [(String, [KeyModifier])] = []
    func click(at axPoint: CGPoint, button: MouseButton) throws {}
    func doubleClick(at axPoint: CGPoint) throws {}
    func typeText(_ text: String) throws { typedTexts.append(text) }
    func hotkey(key: String, modifiers: [KeyModifier]) throws { hotkeys.append((key, modifiers)) }
    func scroll(at axPoint: CGPoint?, deltaX: Int32, deltaY: Int32) throws {}
    func sleep(milliseconds: Int) async {}
}

@Suite("M4 RecipeCache, AppAdapter & Post-Action Verification")
struct RecipeCacheAndAdapterTests {
    private let display = DisplayBounds(
        frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 863),
        primaryScreenHeight: 900,
        safeTopInset: 37
    )

    @Test("RecipeCacheStore targets ~/.config/aeroclick/recipes.json and round-trips persisted recipes")
    func recipeCacheStoreRoundTrips() throws {
        #expect(RecipeCacheStore.defaultRecipesURL.path.hasSuffix("/.config/aeroclick/recipes.json"))

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aeroclick-recipes-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("recipes.json")
        var cache = RecipeCache.withBuiltInRecipes
        let customKey = RecipeKey(bundleIdentifier: "com.apple.Safari", intent: "打开书签")
        cache.store(CachedRecipe(key: customKey, steps: [.action(.hotkey(key: "b", modifiers: [.command, .option]))]))

        try RecipeCacheStore.save(cache, to: fileURL)
        let loaded = try RecipeCacheStore.load(from: fileURL)
        #expect(loaded.lookup(bundleIdentifier: "com.apple.Safari", intent: "打开书签") != nil)
    }

    @Test("Built-in WeChat contact search recipe matches parameterized intents and expands macro steps")
    func builtInWeChatContactSearchRecipe() {
        let cache = RecipeCache.withBuiltInRecipes
        let match = cache.match(transcript: "微信搜张三", activeBundleIdentifier: nil)
        #expect(match != nil)
        #expect(match?.parameters["contact"] == "张三")
        #expect(match?.actions.contains(.openApp(nameOrBundleId: "WeChat")) == true)
        #expect(match?.actions.contains(.typeText("张三")) == true)
        #expect(match?.expectations.contains(.ocrContains("张三")) == true)

        let contextualMatch = cache.match(transcript: "找文件传输助手", activeBundleIdentifier: "com.tencent.xinWeChat")
        #expect(contextualMatch?.parameters["contact"] == "文件传输助手")

        let unrelated = cache.match(transcript: "随便聊两句天气", activeBundleIdentifier: nil)
        #expect(unrelated == nil)
    }

    @Test("AppAdapter matches Safari/Chrome/Finder/Notes/Shortcuts intents and safely builds process invocations")
    func appAdapterMatchesAndExecutes() async throws {
        let chromeSearch = AppAdapter.match(transcript: "Chrome 搜索 Swift 6")
        #expect(chromeSearch?.command == .browserSearch(browser: .chrome, query: "Swift 6"))

        let safariNewTab = AppAdapter.match(transcript: "Safari 新建标签页")
        #expect(safariNewTab?.command == .browserNewTab(browser: .safari, url: nil))

        let noteCmd = AppAdapter.match(transcript: "新建备忘录 明天九点开会")
        #expect(noteCmd?.command == .notesCreate(title: "明天九点开会", body: "明天九点开会"))

        let shortcutCmd = AppAdapter.match(transcript: "运行快捷指令 早安打卡")
        #expect(shortcutCmd?.command == .runShortcut(name: "早安打卡", input: nil))

        let runner = MockAdapterRunner()
        let adapter = AppAdapterExecutor(runner: runner)
        try await adapter.execute(.notesCreate(title: "Quote \"Test\"", body: "Line 1"))
        try await adapter.execute(.runShortcut(name: "早安打卡", input: nil))

        let calls = await runner.calls
        #expect(calls.count == 2)
        #expect(calls[0].executablePath == "/usr/bin/osascript")
        #expect(calls[0].arguments.joined(separator: " ").contains("Quote \\\"Test\\\""))
        #expect(calls[1].executablePath == "/usr/bin/shortcuts")
        #expect(calls[1].arguments == ["run", "早安打卡"])
    }

    @Test("ActionExecutor verifies post-action frontmostApp, windowTitle, and local OCR expectations")
    @MainActor
    func postActionLocalVerification() async {
        let ocr = MockRecipeOCRScanner(labels: ["张三", "发送"])
        let probe = MockForegroundProbe(
            snapshot: ForegroundAppInfoSnapshot(
                bundleIdentifier: "com.tencent.xinWeChat",
                appName: "WeChat",
                windowTitle: "微信 - 张三"
            )
        )
        let executor = ActionExecutor(
            overlay: RecipeTestOverlay(),
            inputDriver: RecipeTestInputDriver(),
            appLauncher: RecipeTestLauncher(),
            ocrScanner: ocr,
            foregroundProbe: probe
        )

        let pass = await executor.verifyExpectations([
            .frontmostApp(bundleIdentifierOrName: "WeChat"),
            .windowTitleContains("张三"),
            .ocrContains("张三"),
        ])
        #expect(pass.passed == true)
        #expect(pass.failedExpectation == nil)

        let fail = await executor.verifyExpectations([.ocrContains("不存在的联系人")])
        #expect(fail.passed == false)
        #expect(fail.failedExpectation == .ocrContains("不存在的联系人"))
    }

    @Test("SilentCommandPipeline replays WeChat recipe with 0 LLM calls on OCR pass, and falls back to LLM on OCR miss")
    @MainActor
    func pipelineRecipeHitZeroTokenAndFallbackOnVerifyFail() async {
        // Case 1: OCR verification passes -> 0 LLM calls!
        let passOCR = MockRecipeOCRScanner(labels: ["张三", "聊天记录"])
        let passLLM = RecipeTestLLM()
        let passLauncher = RecipeTestLauncher()
        let passDriver = RecipeTestInputDriver()
        let passHUD = RecipeTestHUD()
        let passExecutor = ActionExecutor(
            overlay: RecipeTestOverlay(),
            inputDriver: passDriver,
            appLauncher: passLauncher,
            ocrScanner: passOCR
        )
        let passPipeline = SilentCommandPipeline(
            recorder: RecipeTestRecorder(),
            sttProvider: RecipeTestSTT(),
            aiProvider: passLLM,
            actionExecutor: passExecutor,
            hud: passHUD,
            recipeCache: .withBuiltInRecipes,
            displayProvider: { self.display },
            perceptionProvider: { _ in
                CompiledPerception(
                    appName: "WeChat",
                    bundleIdentifier: "com.tencent.xinWeChat",
                    windowTitle: "微信",
                    windowAXFrame: CGRect(x: 0, y: 0, width: 1000, height: 700),
                    elementMap: .empty,
                    manifest: "",
                    estimatedTokens: 0,
                    axNodeCount: 0,
                    ocrLineCount: 0,
                    fusedElementCount: 0,
                    ocrElapsedMilliseconds: 0,
                    axTimedOutOrUnavailable: false
                )
            },
            visionLookProvider: { _, _ in nil },
            micPermissionCheck: { true },
            onMissingMicPermission: {}
        )

        let hitResult = await passPipeline.executeTranscript("微信搜张三")
        #expect(await passLLM.callCount == 0)
        #expect(passLauncher.openedApps == ["WeChat"])
        #expect(passDriver.typedTexts == ["张三"])
        #expect(passOCR.scanCount == 1)
        if case .recipeExecuted = hitResult {
            // expected 0-token recipe replay
        } else {
            Issue.record("Expected .recipeExecuted, got \(hitResult)")
        }

        // Case 2: OCR verification fails -> falls back to LLM!
        let failOCR = MockRecipeOCRScanner(labels: ["无搜索结果"])
        let failLLM = RecipeTestLLM(actionsToReturn: [.wait(milliseconds: 1)])
        let failExecutor = ActionExecutor(
            overlay: RecipeTestOverlay(),
            inputDriver: RecipeTestInputDriver(),
            appLauncher: RecipeTestLauncher(),
            ocrScanner: failOCR
        )
        let failPipeline = SilentCommandPipeline(
            recorder: RecipeTestRecorder(),
            sttProvider: RecipeTestSTT(),
            aiProvider: failLLM,
            actionExecutor: failExecutor,
            hud: RecipeTestHUD(),
            recipeCache: .withBuiltInRecipes,
            displayProvider: { self.display },
            perceptionProvider: { _ in
                CompiledPerception(
                    appName: "WeChat",
                    bundleIdentifier: "com.tencent.xinWeChat",
                    windowTitle: "微信",
                    windowAXFrame: CGRect(x: 0, y: 0, width: 1000, height: 700),
                    elementMap: .empty,
                    manifest: "",
                    estimatedTokens: 0,
                    axNodeCount: 0,
                    ocrLineCount: 0,
                    fusedElementCount: 0,
                    ocrElapsedMilliseconds: 0,
                    axTimedOutOrUnavailable: false
                )
            },
            visionLookProvider: { _, _ in nil },
            micPermissionCheck: { true },
            onMissingMicPermission: {}
        )

        let fallbackResult = await failPipeline.executeTranscript("微信搜张三")
        #expect(await failLLM.callCount == 1)
        if case .llmExecuted = fallbackResult {
            // expected fallback to LLM after verification miss
        } else {
            Issue.record("Expected .llmExecuted fallback when recipe verification fails, got \(fallbackResult)")
        }
    }

    @Test("Plain '新建标签页' in active browser yields to fast-path Cmd+T instead of osascript AppAdapter, while explicit browser new-tab still matches")
    func plainNewTabDoesNotHijackIntoOsascript() {
        #expect(AppAdapter.match(transcript: "新建标签页", activeBundleIdentifier: "com.google.Chrome") == nil)
        #expect(AppAdapter.match(transcript: "新建标签页", activeBundleIdentifier: "com.apple.Safari") == nil)
        #expect(AppAdapter.match(transcript: "Safari 新建标签页", activeBundleIdentifier: nil)?.command == .browserNewTab(browser: .safari, url: nil))
        #expect(AppAdapter.match(transcript: "Chrome 搜索 Swift 6", activeBundleIdentifier: nil)?.command == .browserSearch(browser: .chrome, query: "Swift 6"))
        #expect(AppAdapter.match(transcript: "搜索 Swift 6", activeBundleIdentifier: "com.google.Chrome")?.command == .browserSearch(browser: .chrome, query: "Swift 6"))
    }

    @Test("LocalSubprocessRunner enforces timeout without blocking and supports prompt Task cancellation")
    func localSubprocessRunnerTimeoutAndCancellation() async {
        let runner = LocalSubprocessRunner()

        // 1. Prompt Task cancellation terminates sleeping process quickly
        let cancelStart = ContinuousClock.now
        let task = Task {
            try await runner.run(
                executablePath: "/bin/sleep",
                arguments: ["10"],
                stdinData: nil,
                timeoutSeconds: 10
            )
        }
        try? await Task.sleep(nanoseconds: 60_000_000)
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected cancelled subprocess to throw")
        } catch {
            // Expected cancellation or termination error
        }
        let cancelElapsed = cancelStart.duration(to: .now)
        let cancelMs = Double(cancelElapsed.components.seconds) * 1000.0 + Double(cancelElapsed.components.attoseconds) / 1e15
        #expect(cancelMs < 1_000.0, "Expected cancelled subprocess to abort promptly (<1s), got \(cancelMs)ms")

        // 2. Timeout terminates hung subprocess with AppAdapterError.timedOut
        let timeoutStart = ContinuousClock.now
        await #expect(throws: AppAdapterError.timedOut) {
            _ = try await runner.run(
                executablePath: "/bin/sleep",
                arguments: ["10"],
                stdinData: nil,
                timeoutSeconds: 1
            )
        }
        let timeoutElapsed = timeoutStart.duration(to: .now)
        let timeoutMs = Double(timeoutElapsed.components.seconds) * 1000.0 + Double(timeoutElapsed.components.attoseconds) / 1e15
        #expect(timeoutMs < 2_000.0, "Expected 1s timeout to trigger promptly, got \(timeoutMs)ms")
    }

    @Test("AppAdapterExecutor uses native fast-path without osascript for browserSearch/finderOpenFolder and records adapterMs metrics in pipeline")
    @MainActor
    func appAdapterNativeFastPathAndPipelineMetrics() async throws {
        final class MockNativeOpener: AppAdapterNativeOpening, @unchecked Sendable {
            var openedURLs: [(URL, AppAdapterBrowser)] = []
            var openedFolders: [String] = []
            var shouldSucceed = true

            func openURL(_ url: URL, in browser: AppAdapterBrowser) -> Bool {
                guard shouldSucceed else { return false }
                openedURLs.append((url, browser))
                return true
            }

            func openFolder(at path: String) -> Bool {
                guard shouldSucceed else { return false }
                openedFolders.append(path)
                return true
            }
        }

        let runner = MockAdapterRunner()
        let native = MockNativeOpener()
        let adapter = AppAdapterExecutor(runner: runner, nativeOpener: native)

        #expect(AppAdapterExecutor.defaultTimeoutSeconds == 3)
        #expect(AppAdapterCommand.browserSearch(browser: .chrome, query: "Swift 6").adapterName == "browser_search")
        #expect(AppAdapterCommand.finderOpenFolder(path: "~/Downloads").adapterName == "finder_open_folder")

        try await adapter.execute(.browserSearch(browser: .chrome, query: "Swift 6"))
        try await adapter.execute(.finderOpenFolder(path: "~/Downloads"))
        #expect(native.openedURLs.count == 1)
        #expect(native.openedURLs[0].1 == .chrome)
        #expect(native.openedURLs[0].0.absoluteString.contains("Swift%206"))
        #expect(native.openedFolders == ["~/Downloads"])
        #expect(await runner.calls.isEmpty)

        // End-to-end pipeline records adapter name and elapsedMs cleanly
        let executor = ActionExecutor(
            overlay: RecipeTestOverlay(),
            inputDriver: RecipeTestInputDriver(),
            appLauncher: RecipeTestLauncher(),
            appAdapter: adapter
        )
        let pipeline = SilentCommandPipeline(
            recorder: RecipeTestRecorder(),
            sttProvider: RecipeTestSTT(),
            aiProvider: RecipeTestLLM(),
            actionExecutor: executor,
            hud: RecipeTestHUD(),
            displayProvider: { self.display },
            perceptionProvider: { _ in
                CompiledPerception(
                    appName: "Finder",
                    bundleIdentifier: "com.apple.finder",
                    windowTitle: "Finder",
                    windowAXFrame: CGRect(x: 0, y: 0, width: 1000, height: 700),
                    elementMap: .empty,
                    manifest: "",
                    estimatedTokens: 0,
                    axNodeCount: 0,
                    ocrLineCount: 0,
                    fusedElementCount: 0,
                    ocrElapsedMilliseconds: 0,
                    axTimedOutOrUnavailable: false
                )
            },
            visionLookProvider: { _, _ in nil },
            micPermissionCheck: { true },
            onMissingMicPermission: {}
        )

        let result = await pipeline.executeTranscript("打开下载文件夹")
        if case let .appAdapterExecuted(match) = result {
            #expect(match.command == .finderOpenFolder(path: "~/Downloads"))
        } else {
            Issue.record("Expected .appAdapterExecuted, got \(result)")
        }
        let metric = try #require(pipeline.lastAdapterMetric)
        #expect(metric.adapter == "finder_open_folder")
        #expect(metric.succeeded == true)
        #expect(metric.elapsedMs >= 0)
        #expect(metric.elapsedMs < 500)
    }

    @Test("AppAdapter timeout falls back to LLM without losing parallel perception and records failed adapter metric")
    @MainActor
    func appAdapterTimeoutFallsBackAndRecordsMetric() async throws {
        actor FailingRunner: AppAdapterProcessRunning {
            func run(executablePath: String, arguments: [String], stdinData: Data?, timeoutSeconds: Int) async throws -> String {
                throw AppAdapterError.timedOut
            }
        }

        let adapter = AppAdapterExecutor(runner: FailingRunner(), nativeOpener: nil, timeoutSeconds: 1)
        let llm = RecipeTestLLM(actionsToReturn: [.wait(milliseconds: 1)])
        let executor = ActionExecutor(
            overlay: RecipeTestOverlay(),
            inputDriver: RecipeTestInputDriver(),
            appLauncher: RecipeTestLauncher(),
            appAdapter: adapter
        )
        let pipeline = SilentCommandPipeline(
            recorder: RecipeTestRecorder(),
            sttProvider: RecipeTestSTT(),
            aiProvider: llm,
            actionExecutor: executor,
            hud: RecipeTestHUD(),
            displayProvider: { self.display },
            perceptionProvider: { _ in
                CompiledPerception(
                    appName: "Notes",
                    bundleIdentifier: "com.apple.Notes",
                    windowTitle: "Notes",
                    windowAXFrame: CGRect(x: 0, y: 0, width: 1000, height: 700),
                    elementMap: .empty,
                    manifest: "",
                    estimatedTokens: 0,
                    axNodeCount: 0,
                    ocrLineCount: 0,
                    fusedElementCount: 0,
                    ocrElapsedMilliseconds: 0,
                    axTimedOutOrUnavailable: false
                )
            },
            visionLookProvider: { _, _ in nil },
            micPermissionCheck: { true },
            onMissingMicPermission: {}
        )

        let result = await pipeline.executeTranscript("新建备忘录 测试超时回退")
        if case .llmExecuted = result {
            // Expected fallback to LLM after AppAdapter timeout
        } else {
            Issue.record("Expected .llmExecuted fallback after AppAdapter timeout, got \(result)")
        }
        #expect(await llm.callCount == 1)
        let metric = try #require(pipeline.lastAdapterMetric)
        #expect(metric.adapter == "notes_create")
        #expect(metric.succeeded == false)
        #expect(metric.elapsedMs >= 0)
    }
}
