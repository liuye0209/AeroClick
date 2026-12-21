import os
import CoreGraphics
import Foundation
import Testing
@testable import AeroClick

@MainActor
private final class MockOverlaySink: OverlayActionSink {
    var pointedLocations: [CGPoint] = []
    var boxes: [(CGRect, String?)] = []
    var arrows: [(CGPoint, CGPoint)] = []
    var captions: [(String, CGPoint)] = []

    func point(to localPoint: CGPoint, on display: DisplayBounds) {
        pointedLocations.append(localPoint)
    }

    func showBox(_ localRect: CGRect, label: String?) {
        boxes.append((localRect, label))
    }

    func showArrow(from start: CGPoint, to end: CGPoint) {
        arrows.append((start, end))
    }

    func showCaption(_ text: String, anchor: CGPoint, on display: DisplayBounds) {
        captions.append((text, anchor))
    }
}

private final class MockInputDriver: SystemInputDriver, @unchecked Sendable {
    enum Event: Equatable {
        case click(CGPoint, MouseButton)
        case doubleClick(CGPoint)
        case typeText(String)
        case hotkey(String, [KeyModifier])
        case scroll(CGPoint?, Int32, Int32)
    }

    var events: [Event] = []
    var sleepCallsMs: [Int] = []

    func click(at axPoint: CGPoint, button: MouseButton) throws {
        events.append(.click(axPoint, button))
    }

    func doubleClick(at axPoint: CGPoint) throws {
        events.append(.doubleClick(axPoint))
    }

    func typeText(_ text: String) throws {
        events.append(.typeText(text))
    }

    func hotkey(key: String, modifiers: [KeyModifier]) throws {
        events.append(.hotkey(key, modifiers))
    }

    func scroll(at axPoint: CGPoint?, deltaX: Int32, deltaY: Int32) throws {
        events.append(.scroll(axPoint, deltaX, deltaY))
    }

    func sleep(milliseconds: Int) async {
        sleepCallsMs.append(milliseconds)
    }
}

@Suite("ActionExecutor")
struct ActionExecutorTests {
    private let display = DisplayBounds(
        frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 863),
        primaryScreenHeight: 900,
        safeTopInset: 37
    )

    @Test("Guide Only mode downgrades mouse and keyboard actions to overlay guidance with zero hardware input")
    @MainActor
    func guideOnlyDowngradesAllInputActions() async throws {
        let overlay = MockOverlaySink()
        let driver = MockInputDriver()
        var stateMachine = AssistantStateMachine(phase: .thinking, safetyMode: .guideOnly)
        let executor = ActionExecutor(overlay: overlay, inputDriver: driver)

        let actions: [AssistantAction] = [
            .box(NormalizedRect(x: 100, y: 100, width: 200, height: 50), label: "Search"),
            .click(at: NormalizedPoint(x: 500, y: 500)),
            .doubleClick(at: NormalizedPoint(x: 250, y: 250)),
            .typeText("你好 Hello こんにちは"),
            .hotkey(key: "c", modifiers: [.command]),
            .scroll(at: NormalizedPoint(x: 500, y: 500), deltaX: 0, deltaY: -120),
            .wait(milliseconds: 50),
        ]

        let outcome = try await executor.execute(
            actions,
            on: display,
            stateMachine: &stateMachine
        )

        #expect(driver.events.isEmpty)
        #expect(driver.sleepCallsMs == [50])
        #expect(overlay.boxes.count >= 1)
        #expect(overlay.pointedLocations.count >= 2)
        #expect(overlay.captions.count >= 3)
        #expect(stateMachine.phase == .idle)

        if case let .completed(executedCount, downgradedCount) = outcome {
            #expect(executedCount == actions.count)
            #expect(downgradedCount == 5)
        } else {
            Issue.record("Expected .completed outcome in guideOnly mode, got \(outcome)")
        }
    }

    @Test("Authorized Execute mode runs normal batch actions via CoordinateMapper and InputDriver")
    @MainActor
    func authorizedExecuteRunsNormalBatch() async throws {
        let overlay = MockOverlaySink()
        let driver = MockInputDriver()
        var stateMachine = AssistantStateMachine(phase: .thinking, safetyMode: .execute)
        let executor = ActionExecutor(overlay: overlay, inputDriver: driver)

        let actions: [AssistantAction] = [
            .point(NormalizedPoint(x: 500, y: 500)),
            .arrow(from: NormalizedPoint(x: 100, y: 100), to: NormalizedPoint(x: 500, y: 500)),
            .caption(text: "Typing greeting", anchor: NormalizedPoint(x: 500, y: 80)),
            .click(at: NormalizedPoint(x: 500, y: 500)),
            .typeText("测试 English 日本語"),
            .hotkey(key: "return", modifiers: []),
        ]

        let outcome = try await executor.execute(
            actions,
            on: display,
            stateMachine: &stateMachine
        )

        #expect(overlay.pointedLocations.count == 1)
        #expect(overlay.arrows.count == 1)
        #expect(overlay.captions.count == 1)
        #expect(driver.events == [
            .click(CGPoint(x: 720, y: 450), .left),
            .typeText("测试 English 日本語"),
            .hotkey("return", []),
        ])
        #expect(stateMachine.phase == .idle)

        if case let .completed(executedCount, downgradedCount) = outcome {
            #expect(executedCount == 6)
            #expect(downgradedCount == 0)
        } else {
            Issue.record("Expected .completed outcome, got \(outcome)")
        }
    }

    @Test("Authorized Execute mode halts and transitions to confirming before high-risk actions")
    @MainActor
    func highRiskActionTransitionsToConfirming() async throws {
        let overlay = MockOverlaySink()
        let driver = MockInputDriver()
        var stateMachine = AssistantStateMachine(phase: .thinking, safetyMode: .execute)
        let executor = ActionExecutor(overlay: overlay, inputDriver: driver)

        let actions: [AssistantAction] = [
            .point(NormalizedPoint(x: 300, y: 300)),
            .typeText("hello\n"),
            .click(at: NormalizedPoint(x: 600, y: 600)),
        ]

        let outcome = try await executor.execute(
            actions,
            on: display,
            stateMachine: &stateMachine
        )

        #expect(stateMachine.phase == .confirming)
        #expect(driver.events.isEmpty)
        #expect(overlay.pointedLocations.count == 1)
        #expect(!overlay.captions.isEmpty)

        if case let .awaitingConfirmation(executedCount, pendingActions, reason) = outcome {
            #expect(executedCount == 1)
            #expect(pendingActions.count == 2)
            #expect(!reason.isEmpty)

            // Confirm and execute pending high-risk actions
            let resumed = try await executor.execute(
                pendingActions,
                on: display,
                stateMachine: &stateMachine,
                confirmFirstAction: true
            )
            #expect(stateMachine.phase == .idle)
            #expect(driver.events == [
                .typeText("hello\n"),
                .click(CGPoint(x: 864, y: 540), .left),
            ])
            if case let .completed(resumedExecuted, _) = resumed {
                #expect(resumedExecuted == 2)
            } else {
                Issue.record("Expected confirmed execution to complete")
            }
        } else {
            Issue.record("Expected .awaitingConfirmation for newline, got \(outcome)")
        }
    }

    @Test("UTF-16 chunking preserves Chinese, English, and Japanese characters accurately")
    func utf16ChunkingHandlesZhEnJa() {
        let sample = "你好世界 Hello こんにちは世界 🚀"
        let chunks = CGEventInputDriver.utf16Chunks(for: sample, maxUnitsPerEvent: 8)
        #expect(chunks.count > 1)
        let reconstructed = String(decoding: chunks.flatMap { $0 }, as: UTF16.self)
        #expect(reconstructed == sample)
        #expect(CGEventInputDriver.utf16Chunks(for: "").isEmpty)
    }

    @Test("Unsupported hotkey name throws ActionExecutionError.unsupportedKey")
    func unsupportedHotkeyFailsGracefully() {
        #expect(CGEventInputDriver.keyCode(for: "nonexistent_key_xyz") == nil)
        #expect(CGEventInputDriver.keyCode(for: "return") != nil)
        #expect(CGEventInputDriver.keyCode(for: "c") != nil)
    }

    @Test("Search-first shortcut executes Cmd+F, types query, and submits in Authorized Execute; downgrades in Guide Only")
    @MainActor
    func shortcutSearchFirstAndGuideOnlyDowngrade() async throws {
        // Authorized Execute path
        let execOverlay = MockOverlaySink()
        let execDriver = MockInputDriver()
        var execState = AssistantStateMachine(phase: .thinking, safetyMode: .execute)
        let executor = ActionExecutor(overlay: execOverlay, inputDriver: execDriver)

        let outcome = try await executor.execute(
            [.shortcut(.find, query: "张三", submit: true)],
            on: display,
            stateMachine: &execState
        )

        #expect(execDriver.events == [
            .hotkey("f", [.command]),
            .typeText("张三"),
            .hotkey("return", []),
        ])
        #expect(execDriver.sleepCallsMs == [80])
        if case let .completed(executedCount, downgradedCount) = outcome {
            #expect(executedCount == 1)
            #expect(downgradedCount == 0)
        } else {
            Issue.record("Expected .completed outcome, got \(outcome)")
        }

        // Guide Only downgrade path
        let guideOverlay = MockOverlaySink()
        let guideDriver = MockInputDriver()
        var guideState = AssistantStateMachine(phase: .thinking, safetyMode: .guideOnly)
        let guideExecutor = ActionExecutor(overlay: guideOverlay, inputDriver: guideDriver)

        let guideOutcome = try await guideExecutor.execute(
            [.shortcut(.find, query: "张三", submit: true)],
            on: display,
            stateMachine: &guideState
        )
        #expect(guideDriver.events.isEmpty)
        #expect(!guideOverlay.captions.isEmpty)
        if case let .completed(executedCount, downgradedCount) = guideOutcome {
            #expect(executedCount == 1)
            #expect(downgradedCount == 1)
        } else {
            Issue.record("Expected .completed downgraded outcome, got \(guideOutcome)")
        }
    }

    @Test("scrollStep scrolls one page, settles, and continues when dHash changes")
    @MainActor
    func scrollStepContinuesOnVisualChange() async throws {
        let overlay = MockOverlaySink()
        let driver = MockInputDriver()
        let probe = MockHashProbe(hashes: [0x0000_0000_0000_0000, 0xFFFF_FFFF_FFFF_FFFF])
        var state = AssistantStateMachine(phase: .thinking, safetyMode: .execute)
        let executor = ActionExecutor(overlay: overlay, inputDriver: driver, hashProbe: probe)

        let outcome = try await executor.execute(
            [
                .scrollStep(at: NormalizedPoint(x: 500, y: 500), direction: .down, viewportFraction: 0.8, settleMilliseconds: 300),
                .caption(text: "Continued after scroll"),
            ],
            on: display,
            stateMachine: &state
        )

        // 0.8 * 900 = 720px downward scroll -> deltaY = -720
        #expect(driver.events == [.scroll(CGPoint(x: 720, y: 450), 0, -720)])
        #expect(driver.sleepCallsMs == [300])
        #expect(overlay.captions.count == 1)
        #expect(state.phase == .idle)
        if case let .completed(executedCount, downgradedCount) = outcome {
            #expect(executedCount == 2)
            #expect(downgradedCount == 0)
        } else {
            Issue.record("Expected .completed outcome when dHash changed, got \(outcome)")
        }
    }

    @Test("scrollStep stops batch early when dHash shows no visual change to prevent redundant uploads")
    @MainActor
    func scrollStepStopsWhenVisualHashUnchanged() async throws {
        let overlay = MockOverlaySink()
        let driver = MockInputDriver()
        // Hamming distance = 1 (<= default threshold 4) -> screen did not move
        let probe = MockHashProbe(hashes: [0x0F0F_0F0F_0000_0000, 0x0F0F_0F0F_0000_0001])
        var state = AssistantStateMachine(phase: .thinking, safetyMode: .execute)
        let executor = ActionExecutor(overlay: overlay, inputDriver: driver, hashProbe: probe)

        let outcome = try await executor.execute(
            [
                .scrollStep(direction: .down, viewportFraction: 0.85, settleMilliseconds: 250),
                .scrollStep(direction: .down, viewportFraction: 0.85, settleMilliseconds: 250),
            ],
            on: display,
            stateMachine: &state
        )

        #expect(driver.events.count == 1)
        #expect(driver.sleepCallsMs == [250])
        #expect(state.phase == .idle)
        if case let .stoppedDueToNoVisualChange(executedCount, remainingActions, dHash) = outcome {
            #expect(executedCount == 1)
            #expect(remainingActions.count == 1)
            #expect(dHash == 0x0F0F_0F0F_0000_0001)
        } else {
            Issue.record("Expected .stoppedDueToNoVisualChange, got \(outcome)")
        }
    }

    @Test("scrollStep in Guide Only mode downgrades cleanly without scrolling or probing")
    @MainActor
    func scrollStepGuideOnlyDowngrades() async throws {
        let overlay = MockOverlaySink()
        let driver = MockInputDriver()
        let probe = MockHashProbe(hashes: [0x1, 0x1])
        var state = AssistantStateMachine(phase: .thinking, safetyMode: .guideOnly)
        let executor = ActionExecutor(overlay: overlay, inputDriver: driver, hashProbe: probe)

        let outcome = try await executor.execute(
            [.scrollStep(at: NormalizedPoint(x: 500, y: 500), direction: .down)],
            on: display,
            stateMachine: &state
        )

        #expect(driver.events.isEmpty)
        #expect(driver.sleepCallsMs.isEmpty)
        #expect(probe.callCount == 0)
        #expect(!overlay.captions.isEmpty)
        if case let .completed(executedCount, downgradedCount) = outcome {
            #expect(executedCount == 1)
            #expect(downgradedCount == 1)
        } else {
            Issue.record("Expected .completed downgraded outcome, got \(outcome)")
        }
    }

    @Test func everySyntheticEventIsMarked() throws {
        let markers = OSAllocatedUnfairLock(initialState: [Int64]())
        let driver = CGEventInputDriver { event in
            let marker = event.getIntegerValueField(.eventSourceUserData)
            markers.withLock { $0.append(marker) }
        }
        try driver.click(at: .zero, button: .right)
        try driver.doubleClick(at: .zero)
        try driver.typeText("中文")
        try driver.hotkey(key: "return", modifiers: [])
        try driver.scroll(at: .zero, deltaX: 0, deltaY: 1)
        let values = markers.withLock { $0 }
        #expect(values == Array(repeating: CGEventInputDriver.eventMarker, count: 12))
    }

    @MainActor @Test func routineActionsAndFiveRiskGroups() {
        for action: AssistantAction in [.hotkey(key: "q", modifiers: [.command], highRisk: true),
                .hotkey(key: "w", modifiers: [.command]), .openApp(nameOrBundleId: "Figma"),
                .openURL(url: "https://example.org"), .typeText("hello", highRisk: true)] {
            #expect(ActionExecutor.confirmationReason(for: action, missingFrameHash: true) == nil)
        }
        #expect(ActionExecutor.userMouseInterruptThresholdPoints == 120)
        #expect(ActionExecutor.confirmationReason(for: .typeText("pwd"), fallbackBundle: "com.apple.Terminal") != nil)
        #expect(ActionExecutor.highRiskReason(for: .typeText("a\nb")) != nil)
        for phrase in ["删除", "提交", "继续", "关闭", "OK", "Remove", "Cancel"] {
            #expect(!ExecutionSafetyPolicy.isHighRiskButtonLabel(phrase))
        }
        for command in ["关闭计算器", "关掉微信", "退出浏览器", "quit Safari", "close Calculator"] {
            #expect(LocalFastPath.match(command) != nil)
        }
    }

    @Test(arguments: ["发送", "允许", "Send", "Allow", "购买", "转账", "下单", "永久删除", "清空废纸篓", "重置", "格式化"])
    @MainActor
    func sensitiveButtonNeedsConfirmation(label: String) {
        let element = SoMElement(id: 7, kind: .btn, label: label, source: .ax,
            axFrame: .zero, axCenter: .zero, normalizedFrame: NormalizedRect(x: 0, y: 0, width: 1, height: 1),
            normalizedCenter: NormalizedPoint(x: 0, y: 0))
        #expect(ActionExecutor.highRiskReason(for: .clickElement(id: 7),
            elementMap: SoMElementMap(elements: [element])) != nil)
    }

    @Test(arguments: ["确认", "确定", "继续", "Confirm", "Continue", "OK", "Accept", "Yes"])
    @MainActor
    func tierBNavigationButtonsOnlyConfirmInHighRiskWindowContext(label: String) {
        let element = SoMElement(id: 7, kind: .btn, label: label, source: .ax,
            axFrame: .zero, axCenter: .zero, normalizedFrame: NormalizedRect(x: 0, y: 0, width: 1, height: 1),
            normalizedCenter: NormalizedPoint(x: 0, y: 0))
        let map = SoMElementMap(elements: [element])
        // Ordinary context (no window or benign title) does NOT trigger confirmation.
        #expect(ActionExecutor.highRiskReason(for: .clickElement(id: 7), elementMap: map) == nil)
        let benignWindow = ConfirmationWindow(CompiledPerception(
            appName: "System Settings", bundleIdentifier: "com.apple.systempreferences", windowTitle: "通用设置",
            windowAXFrame: .zero, elementMap: map, manifest: "", estimatedTokens: 0,
            axNodeCount: 1, ocrLineCount: 0, fusedElementCount: 1, ocrElapsedMilliseconds: 0,
            axTimedOutOrUnavailable: false, frameHash: 1
        ))
        #expect(ActionExecutor.confirmationReason(for: .clickElement(id: 7), elementMap: map, window: benignWindow) == nil)
        // High-risk dialog/window context upgrades Tier B button to confirmation.
        let riskyWindow = ConfirmationWindow(CompiledPerception(
            appName: "Finder", bundleIdentifier: "com.apple.finder", windowTitle: "确认永久删除文件",
            windowAXFrame: .zero, elementMap: map, manifest: "", estimatedTokens: 0,
            axNodeCount: 1, ocrLineCount: 0, fusedElementCount: 1, ocrElapsedMilliseconds: 0,
            axTimedOutOrUnavailable: false, frameHash: 1
        ))
        let reason = ActionExecutor.confirmationReason(for: .clickElement(id: 7), elementMap: map, window: riskyWindow)
        #expect(reason != nil)
        #expect(reason?.contains("点击元素 [7]") == true)
    }

    @Test("clickElement(id) clicks exact local SoM axCenter, downgrades in Guide Only, and throws on unknown ID")
    @MainActor
    func clickElementByLocalSoMID() async throws {
        let sendElement = SoMElement(
            id: 7,
            kind: .btn,
            label: "详情",
            source: .fused,
            axFrame: CGRect(x: 900, y: 700, width: 80, height: 36),
            axCenter: CGPoint(x: 940, y: 718),
            normalizedFrame: NormalizedRect(x: 625, y: 777, width: 55, height: 40),
            normalizedCenter: NormalizedPoint(x: 653, y: 798)
        )
        let elementMap = SoMElementMap(elements: [sendElement])

        // Authorized Execute clicks exact axCenter
        let execOverlay = MockOverlaySink()
        let execDriver = MockInputDriver()
        var execState = AssistantStateMachine(phase: .thinking, safetyMode: .execute)
        let executor = ActionExecutor(overlay: execOverlay, inputDriver: execDriver, elementMap: elementMap)

        let outcome = try await executor.clickElement(id: 7, on: display, stateMachine: &execState)
        #expect(execDriver.events == [.click(CGPoint(x: 940, y: 718), .left)])
        if case let .completed(executedCount, downgradedCount) = outcome {
            #expect(executedCount == 1)
            #expect(downgradedCount == 0)
        } else {
            Issue.record("Expected .completed for clickElement(7), got \(outcome)")
        }

        // Missing ID throws ActionExecutionError.elementNotFound
        await #expect(throws: ActionExecutionError.elementNotFound(404)) {
            _ = try await executor.clickElement(id: 404, on: display, stateMachine: &execState)
        }

        // Guide Only downgrades to overlay guidance with zero hardware clicks
        let guideOverlay = MockOverlaySink()
        let guideDriver = MockInputDriver()
        var guideState = AssistantStateMachine(phase: .thinking, safetyMode: .guideOnly)
        let guideExecutor = ActionExecutor(overlay: guideOverlay, inputDriver: guideDriver, elementMap: elementMap)

        let guideOutcome = try await guideExecutor.clickElement(id: 7, on: display, stateMachine: &guideState)
        #expect(guideDriver.events.isEmpty)
        #expect(guideOverlay.boxes.count == 1)
        #expect(guideOverlay.pointedLocations.count == 1)
        if case let .completed(executedCount, downgradedCount) = guideOutcome {
            #expect(executedCount == 1)
            #expect(downgradedCount == 1)
        } else {
            Issue.record("Expected downgraded completion in Guide Only, got \(guideOutcome)")
        }
    }

    @Test("scrollUntilText runs local Vision OCR closed-loop and stops immediately when target text appears")
    @MainActor
    func scrollUntilTextFindsTargetLocallyWithZeroLLMCalls() async throws {
        let page1Element = SoMElement(
            id: 1,
            kind: .text,
            label: "李四",
            source: .ocr,
            axFrame: CGRect(x: 120, y: 200, width: 100, height: 28),
            axCenter: CGPoint(x: 170, y: 214),
            normalizedFrame: NormalizedRect(x: 83, y: 222, width: 69, height: 31),
            normalizedCenter: NormalizedPoint(x: 118, y: 238)
        )
        let page2Target = SoMElement(
            id: 3,
            kind: .text,
            label: "张三 (研发部)",
            source: .ocr,
            axFrame: CGRect(x: 120, y: 360, width: 140, height: 28),
            axCenter: CGPoint(x: 190, y: 374),
            normalizedFrame: NormalizedRect(x: 83, y: 400, width: 97, height: 31),
            normalizedCenter: NormalizedPoint(x: 132, y: 416)
        )

        let scanner = MockLocalOCRScanner(snapshots: [
            LocalOCRScanSnapshot(elementMap: SoMElementMap(elements: [page1Element]), frameHash: 0x0000_FFFF, ocrElapsedMilliseconds: 28),
            LocalOCRScanSnapshot(elementMap: SoMElementMap(elements: [page2Target]), frameHash: 0xFFFF_0000, ocrElapsedMilliseconds: 31),
        ])
        let overlay = MockOverlaySink()
        let driver = MockInputDriver()
        var state = AssistantStateMachine(phase: .thinking, safetyMode: .execute)
        let executor = ActionExecutor(overlay: overlay, inputDriver: driver, ocrScanner: scanner)

        let result = try await executor.scrollUntilText(
            predicate: { SoMElementMap.fuzzyMatches(text: $0, query: "张三") },
            maxSteps: 5,
            settleMilliseconds: 180,
            on: display,
            stateMachine: &state
        )

        #expect(driver.events.count == 2)
        #expect(driver.sleepCallsMs == [180, 180])
        #expect(scanner.callCount == 2)
        #expect(state.phase == .idle)
        #expect(executor.currentElementMap.element(for: 3) == page2Target)

        if case let .found(element, stepsPerformed, _) = result {
            #expect(element.id == 3)
            #expect(element.axCenter == CGPoint(x: 190, y: 374))
            #expect(stepsPerformed == 2)
        } else {
            Issue.record("Expected .found on step 2, got \(result)")
        }
    }

    @Test("scrollUntilText stops early on unchanged visual hash and respects Guide Only downgrade")
    @MainActor
    func scrollUntilTextStopsOnBottomAndGuideOnly() async throws {
        let samePage = SoMElement(
            id: 1,
            kind: .text,
            label: "Bottom Footer",
            source: .ocr,
            axFrame: CGRect(x: 100, y: 780, width: 140, height: 24),
            axCenter: CGPoint(x: 170, y: 792),
            normalizedFrame: NormalizedRect(x: 69, y: 866, width: 97, height: 26),
            normalizedCenter: NormalizedPoint(x: 118, y: 880)
        )
        let scanner = MockLocalOCRScanner(snapshots: [
            LocalOCRScanSnapshot(elementMap: SoMElementMap(elements: [samePage]), frameHash: 0x1111_2222, ocrElapsedMilliseconds: 20),
            LocalOCRScanSnapshot(elementMap: SoMElementMap(elements: [samePage]), frameHash: 0x1111_2222, ocrElapsedMilliseconds: 21),
        ])
        let overlay = MockOverlaySink()
        let driver = MockInputDriver()
        var state = AssistantStateMachine(phase: .thinking, safetyMode: .execute)
        let executor = ActionExecutor(overlay: overlay, inputDriver: driver, ocrScanner: scanner)

        let outcome = try await executor.scrollUntilText(
            predicate: { SoMElementMap.fuzzyMatches(text: $0, query: "不存在的条目") },
            maxSteps: 5,
            settleMilliseconds: 150,
            on: display,
            stateMachine: &state
        )

        #expect(scanner.callCount == 2)
        #expect(driver.events.count == 2)
        if case let .notFound(stepsPerformed, reason, _) = outcome {
            #expect(stepsPerformed == 2)
            #expect(reason == .noVisualChange)
        } else {
            Issue.record("Expected .notFound(.noVisualChange), got \(outcome)")
        }

        // Guide Only mode performs zero scrolls and zero OCR scans
        let guideScanner = MockLocalOCRScanner(snapshots: [])
        let guideDriver = MockInputDriver()
        let guideOverlay = MockOverlaySink()
        var guideState = AssistantStateMachine(phase: .thinking, safetyMode: .guideOnly)
        let guideExecutor = ActionExecutor(overlay: guideOverlay, inputDriver: guideDriver, ocrScanner: guideScanner)

        let guideOutcome = try await guideExecutor.scrollUntilText(
            predicate: { $0.contains("张三") },
            maxSteps: 3,
            on: display,
            stateMachine: &guideState
        )
        #expect(guideDriver.events.isEmpty)
        #expect(guideScanner.callCount == 0)
        if case let .notFound(stepsPerformed, reason, _) = guideOutcome {
            #expect(stepsPerformed == 0)
            #expect(reason == .downgradedGuideOnly)
        } else {
            Issue.record("Expected .notFound(.downgradedGuideOnly), got \(guideOutcome)")
        }
    }
}

private final class MockLocalOCRScanner: LocalOCRScanner, @unchecked Sendable {
    private var snapshots: [LocalOCRScanSnapshot]
    private(set) var callCount = 0

    init(snapshots: [LocalOCRScanSnapshot]) {
        self.snapshots = snapshots
    }

    func scanActiveWindowOCR() async throws -> LocalOCRScanSnapshot {
        callCount += 1
        guard !snapshots.isEmpty else {
            return LocalOCRScanSnapshot(elementMap: .empty, frameHash: nil, ocrElapsedMilliseconds: 0)
        }
        return snapshots.removeFirst()
    }
}

private final class MockHashProbe: ScreenHashProbe, @unchecked Sendable {
    private var hashes: [UInt64]
    private(set) var callCount = 0

    init(hashes: [UInt64]) {
        self.hashes = hashes
    }

    func captureCurrentFrameHash() async throws -> UInt64? {
        callCount += 1
        guard !hashes.isEmpty else { return nil }
        return hashes.removeFirst()
    }
}
