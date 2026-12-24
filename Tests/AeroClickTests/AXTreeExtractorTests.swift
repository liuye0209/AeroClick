import ApplicationServices
import CoreGraphics
import Foundation
import os
import Testing
@testable import AeroClick

@Suite("AXTreeExtractor")
struct AXTreeExtractorTests {
    private let display = DisplayBounds(
        frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 863),
        primaryScreenHeight: 900,
        safeTopInset: 37
    )

    @Test("Compresses interactive controls into indexed 0..1000 format and filters invisible, zero-size, and pure containers")
    func compressesAndFiltersNodes() {
        let rawTree = AXRawNode(
            role: "AXWindow",
            title: "Main Window",
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            children: [
                AXRawNode(
                    role: "AXGroup",
                    frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
                    children: [
                        AXRawNode(
                            role: "AXButton",
                            title: "Send",
                            frame: CGRect(x: 670, y: 425, width: 100, height: 50)
                        ),
                        AXRawNode(
                            role: "AXButton",
                            title: "Hidden",
                            frame: CGRect(x: 100, y: 100, width: 80, height: 30),
                            isHidden: true
                        ),
                        AXRawNode(
                            role: "AXTextField",
                            title: "ZeroSize",
                            frame: CGRect(x: 200, y: 200, width: 0, height: 24)
                        ),
                        AXRawNode(
                            role: "AXTextField",
                            title: "Search",
                            frame: CGRect(x: 100, y: 80, width: 200, height: 40)
                        ),
                    ]
                ),
            ]
        )

        let snapshot = AXTreeExtractor.buildSnapshot(
            from: rawTree,
            appName: "Safari",
            windowTitle: "Main Window",
            display: display
        )

        #expect(snapshot.nodes.count == 2)
        #expect(snapshot.nodes[0].id == 1)
        #expect(snapshot.nodes[0].role == "Button")
        #expect(snapshot.nodes[0].title == "Send")
        #expect(snapshot.nodes[0].center == NormalizedPoint(x: 500, y: 500))

        #expect(snapshot.nodes[1].id == 2)
        #expect(snapshot.nodes[1].role == "TextField")
        #expect(snapshot.nodes[1].title == "Search")
        // Center is (200, 100) on 1440x900 -> (138.89, 111.11) -> formatted ints (139,111)
        #expect(snapshot.compactText.contains("[1] Button \"Send\" (500,500)"))
        #expect(snapshot.compactText.contains("[2] TextField \"Search\" (139,111)"))
        #expect(!snapshot.compactText.contains("Hidden"))
        #expect(!snapshot.compactText.contains("ZeroSize"))
        #expect(!snapshot.compactText.contains("Group"))
        #expect(snapshot.estimatedTokens > 0)
    }

    @Test("Enforces maximum depth <= 12 and maximum nodes <= 120")
    func enforcesDepthAndNodeLimits() {
        // Build a 15-level deep chain ending in a button at depth 14 (must be pruned)
        var deepNode = AXRawNode(
            role: "AXButton",
            title: "TooDeep",
            frame: CGRect(x: 10, y: 10, width: 40, height: 20)
        )
        for _ in 0..<14 {
            deepNode = AXRawNode(
                role: "AXGroup",
                frame: CGRect(x: 0, y: 0, width: 500, height: 500),
                children: [deepNode]
            )
        }

        let shallowButtons = (1...140).map { idx in
            AXRawNode(
                role: "AXButton",
                title: "Btn\(idx)",
                frame: CGRect(x: Double(idx * 5), y: 20, width: 30, height: 20)
            )
        }

        let root = AXRawNode(
            role: "AXWindow",
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            children: [deepNode] + shallowButtons
        )

        let snapshot = AXTreeExtractor.buildSnapshot(
            from: root,
            appName: "TestApp",
            windowTitle: "Stress",
            display: display
        )

        #expect(snapshot.nodes.count == AXTreeExtractor.defaultMaxNodes)
        #expect(snapshot.nodes.count == 120)
        #expect(!snapshot.nodes.contains(where: { $0.title == "TooDeep" }))
    }

    @Test("Enforces 0.15s AX messaging timeout and abandons stalled extraction in bounded concurrent runner")
    func enforcesTimeoutAndAbandonsSlowExtraction() async {
        #expect(abs(AXTreeExtractor.defaultMessagingTimeoutSeconds - 0.15) < 0.0001)

        let fastResult: String? = await AXExtractorRunner.runWithTimeout(timeoutSeconds: 0.15) {
            "ok"
        }
        #expect(fastResult == "ok")

        // A delayed timeout task must not race a fixed-duration worker sleep.
        let releaseWorker = DispatchSemaphore(value: 0)
        let timedOutResult: String? = await AXExtractorRunner.runWithTimeout(timeoutSeconds: 0.05) {
            _ = releaseWorker.wait(timeout: .now() + 3)
            return "too-late"
        }
        releaseWorker.signal()
        #expect(timedOutResult == nil)
    }

    @Test("Estimates tokens conservatively for ASCII and CJK text")
    func estimatesTokensForAsciiAndCJK() {
        #expect(AXTreeExtractor.estimateTokens(for: "") == 0)
        let asciiTokens = AXTreeExtractor.estimateTokens(for: "[1] Button \"Send Message\" (500,500)")
        #expect(asciiTokens >= 8 && asciiTokens <= 16)
        let cjkTokens = AXTreeExtractor.estimateTokens(for: "[1] Button \"立即发送消息\" (500,500)")
        #expect(cjkTokens >= asciiTokens - 2)
    }

    @Test("Empty or container-only tree produces zero nodes and zero-overhead compact text")
    func emptyContainerOnlyTree() {
        let root = AXRawNode(
            role: "AXWindow",
            frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            children: [
                AXRawNode(role: "AXGroup", frame: CGRect(x: 0, y: 0, width: 800, height: 600)),
                AXRawNode(role: "AXScrollArea", frame: CGRect(x: 0, y: 0, width: 800, height: 600)),
            ]
        )

        let snapshot = AXTreeExtractor.buildSnapshot(
            from: root,
            appName: "EmptyApp",
            windowTitle: nil,
            display: display
        )

        #expect(snapshot.nodes.isEmpty)
        #expect(snapshot.compactText.isEmpty)
        #expect(snapshot.estimatedTokens == 0)
    }

    @Test("Redacts AXSecureTextField, password inputs, and obvious OTP verification codes from AI context")
    func redactsSecureFieldsPasswordsAndOTPCodes() {
        let root = AXRawNode(
            role: "AXWindow",
            title: "Login",
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            children: [
                AXRawNode(
                    role: "AXTextField",
                    title: "Username",
                    value: "alice@example.com",
                    frame: CGRect(x: 100, y: 100, width: 240, height: 36)
                ),
                AXRawNode(
                    role: "AXSecureTextField",
                    title: "Password",
                    value: "SuperSecret123!",
                    frame: CGRect(x: 100, y: 160, width: 240, height: 36)
                ),
                AXRawNode(
                    role: "AXTextField",
                    subrole: "AXSecureTextField",
                    title: "支付密码",
                    value: "654321",
                    frame: CGRect(x: 100, y: 220, width: 240, height: 36)
                ),
                AXRawNode(
                    role: "AXStaticText",
                    value: "您的短信验证码是 482910，5分钟内有效",
                    frame: CGRect(x: 100, y: 280, width: 320, height: 24)
                ),
                AXRawNode(
                    role: "AXButton",
                    title: "登录",
                    frame: CGRect(x: 100, y: 340, width: 120, height: 40)
                ),
            ]
        )

        let snapshot = AXTreeExtractor.buildSnapshot(
            from: root,
            appName: "AuthApp",
            windowTitle: "Login",
            display: display
        )

        #expect(snapshot.nodes.count == 2)
        #expect(snapshot.compactText.contains("Username"))
        #expect(snapshot.compactText.contains("登录"))
        #expect(!snapshot.compactText.contains("SuperSecret123!"))
        #expect(!snapshot.compactText.contains("Password"))
        #expect(!snapshot.compactText.contains("支付密码"))
        #expect(!snapshot.compactText.contains("654321"))
        #expect(!snapshot.compactText.contains("482910"))
        #expect(SensitiveContentFilter.isSensitiveText("Verification code: 739104"))
        #expect(SensitiveContentFilter.isSensitiveText("••••••"))
        #expect(!SensitiveContentFilter.isSensitiveText("发送消息"))
    }

    @Test("Async secure-field lookup returns unavailable on failure or timeout instead of empty array")
    func secureFieldAsyncLookupFailsClosedOnFailureAndTimeout() async {
        let nilProvider: @Sendable (Int, Float) async -> AXFocusedWindowRaw? = { _, _ in
            nil
        }
        let nilResult: SecureFieldLookupResult = await AXTreeExtractor.captureFocusedWindowSecureFieldFramesAsync(
            timeoutSeconds: 0.08,
            rawProvider: nilProvider
        )
        if case let .unavailable(reason) = nilResult {
            #expect(!reason.isEmpty)
        } else {
            Issue.record("Expected .unavailable on nil AX lookup, got \(nilResult)")
        }

        let releaseWorker = DispatchSemaphore(value: 0)
        let timedOutProvider: @Sendable (Int, Float) async -> AXFocusedWindowRaw? = { _, timeout in
            await AXExtractorRunner.runWithTimeout(timeoutSeconds: Double(timeout)) {
                _ = releaseWorker.wait(timeout: .now() + 3)
                let root = AXRawNode(role: "AXWindow", frame: CGRect(x: 0, y: 0, width: 100, height: 100))
                return AXFocusedWindowRaw(
                    appName: "SlowApp",
                    bundleIdentifier: "com.example.slow",
                    windowTitle: "Slow",
                    windowFrame: root.frame,
                    rawRoot: root
                )
            }
        }
        let timedOutResult: SecureFieldLookupResult = await AXTreeExtractor.captureFocusedWindowSecureFieldFramesAsync(
            timeoutSeconds: 0.05,
            rawProvider: timedOutProvider
        )
        releaseWorker.signal()
        if case let .unavailable(reason) = timedOutResult {
            #expect(!reason.isEmpty)
        } else {
            Issue.record("Expected .unavailable on timed-out AX lookup, got \(timedOutResult)")
        }

        let cleanRoot = AXRawNode(
            role: "AXWindow",
            frame: CGRect(x: 0, y: 0, width: 400, height: 300),
            children: [
                AXRawNode(role: "AXTextField", title: "Search", frame: CGRect(x: 20, y: 20, width: 200, height: 30)),
            ]
        )
        let cleanWindow = AXFocusedWindowRaw(
            appName: "CleanApp",
            bundleIdentifier: "com.example.clean",
            windowTitle: "Clean",
            windowFrame: cleanRoot.frame,
            rawRoot: cleanRoot
        )
        let emptyResult: SecureFieldLookupResult = await AXTreeExtractor.captureFocusedWindowSecureFieldFramesAsync(
            timeoutSeconds: 0.08,
            rawProvider: { _, _ in cleanWindow }
        )
        #expect(emptyResult == .verified([]))

        let visibleSecureRect = CGRect(x: 100, y: 80, width: 180, height: 32)
        let secureRoot = AXRawNode(
            role: "AXWindow",
            frame: CGRect(x: 0, y: 0, width: 400, height: 300),
            children: [
                AXRawNode(role: "AXSecureTextField", frame: visibleSecureRect),
                AXRawNode(role: "AXSecureTextField", frame: CGRect(x: 10, y: 10, width: 50, height: 20), isHidden: true),
            ]
        )
        let secureWindow = AXFocusedWindowRaw(
            appName: "AuthApp",
            bundleIdentifier: "com.example.auth",
            windowTitle: "Login",
            windowFrame: secureRoot.frame,
            rawRoot: secureRoot
        )
        let populatedResult: SecureFieldLookupResult = await AXTreeExtractor.captureFocusedWindowSecureFieldFramesAsync(
            timeoutSeconds: 0.08,
            rawProvider: { _, _ in secureWindow }
        )
        #expect(populatedResult == .verified([visibleSecureRect]))
    }

    @Test("A stalled AX extraction does not block subsequent fast extractions")
    func stalledExtractionDoesNotBlockSubsequentFastExtraction() async {
        #expect(AXExtractorRunner.defaultMaxConcurrentOperations == 3)
        let pool = AXExtractorRunner.Pool(
            maxConcurrentOperations: AXExtractorRunner.defaultMaxConcurrentOperations,
            label: "com.local.aeroclick.test.non-blocking"
        )
        let workerStarted = OSAllocatedUnfairLock(initialState: false)
        let releaseWorker = DispatchSemaphore(value: 0)
        defer { releaseWorker.signal() }

        let stalledTask = Task {
            await pool.runWithTimeout(timeoutSeconds: 2.0) {
                workerStarted.withLock { $0 = true }
                _ = releaseWorker.wait(timeout: .now() + 5)
                return "stalled"
            }
        }

        // Wait deterministically until the stalled worker is actively running.
        let startedDeadline = ContinuousClock.now + .seconds(5)
        while !workerStarted.withLock({ $0 }),
              !Task.isCancelled,
              ContinuousClock.now < startedDeadline
        {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(workerStarted.withLock { $0 })

        let fastResult: String? = await pool.runWithTimeout(timeoutSeconds: 0.5) {
            "fast-ok"
        }
        #expect(fastResult == "fast-ok")

        releaseWorker.signal()
        _ = await stalledTask.value
    }

    @Test("Bounded AXExtractorRunner fails fast when concurrency slots are saturated and recovers once released")
    func runnerFailsFastWhenSaturatedAndRecoversAfterRelease() async {
        let pool = AXExtractorRunner.Pool(
            maxConcurrentOperations: 2,
            label: "com.local.aeroclick.test.saturation"
        )
        let startedCount = OSAllocatedUnfairLock(initialState: 0)
        let releaseGate = DispatchSemaphore(value: 0)
        defer {
            releaseGate.signal()
            releaseGate.signal()
        }

        let worker1 = Task {
            await pool.runOutcomeWithTimeout(timeoutSeconds: 2.0) { _ in
                startedCount.withLock { $0 += 1 }
                _ = releaseGate.wait(timeout: .now() + 5)
                return "w1"
            }
        }
        let worker2 = Task {
            await pool.runOutcomeWithTimeout(timeoutSeconds: 2.0) { _ in
                startedCount.withLock { $0 += 1 }
                _ = releaseGate.wait(timeout: .now() + 5)
                return "w2"
            }
        }

        let startDeadline = ContinuousClock.now + .seconds(5)
        while startedCount.withLock({ $0 }) < 2,
              !Task.isCancelled,
              ContinuousClock.now < startDeadline
        {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(startedCount.withLock { $0 } == 2)
        #expect(pool.currentInFlightCount == 2)

        let thirdRan = OSAllocatedUnfairLock(initialState: false)
        let failFastStart = ContinuousClock.now
        let saturatedOutcome: AXRunOutcome<String> = await pool.runOutcomeWithTimeout(timeoutSeconds: 2.0) { _ in
            thirdRan.withLock { $0 = true }
            return "should-not-run"
        }
        let elapsed = failFastStart.duration(to: .now)
        #expect(saturatedOutcome == .saturated)
        #expect(!thirdRan.withLock { $0 })
        #expect(elapsed < .milliseconds(500))

        let saturatedOptional: String? = await pool.runWithTimeout(timeoutSeconds: 2.0) {
            "should-not-run"
        }
        #expect(saturatedOptional == nil)

        releaseGate.signal()
        releaseGate.signal()
        #expect(await worker1.value == .completed("w1"))
        #expect(await worker2.value == .completed("w2"))

        let drainDeadline = ContinuousClock.now + .seconds(5)
        while pool.currentInFlightCount > 0,
              !Task.isCancelled,
              ContinuousClock.now < drainDeadline
        {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(pool.currentInFlightCount == 0)

        let recovered: AXRunOutcome<String> = await pool.runOutcomeWithTimeout(timeoutSeconds: 0.5) { _ in
            "recovered"
        }
        #expect(recovered == .completed("recovered"))
    }

    @Test("AXExtractorRunner signals cooperative stop on deadline and never leaks a post-deadline result")
    func runnerStopsCooperativelyOnDeadlineAndNeverLeaksLateResult() async {
        let pool = AXExtractorRunner.Pool(
            maxConcurrentOperations: 2,
            label: "com.local.aeroclick.test.deadline"
        )
        let releaseWorker = DispatchSemaphore(value: 0)
        defer { releaseWorker.signal() }
        let observedStop = OSAllocatedUnfairLock(initialState: false)
        let stopReasonSeen = OSAllocatedUnfairLock(initialState: AXExtractionBudget.StopReason.none)

        let outcome: AXRunOutcome<String> = await pool.runOutcomeWithTimeout(timeoutSeconds: 0.05) { budget in
            _ = releaseWorker.wait(timeout: .now() + 5)
            observedStop.withLock { $0 = budget.isStopped }
            stopReasonSeen.withLock { $0 = budget.stopReason }
            return "late-result-must-not-leak"
        }

        #expect(outcome == .timedOut)
        releaseWorker.signal()

        let waitDeadline = ContinuousClock.now + .seconds(5)
        while pool.currentInFlightCount > 0,
              !Task.isCancelled,
              ContinuousClock.now < waitDeadline
        {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(pool.currentInFlightCount == 0)
        #expect(observedStop.withLock { $0 })
        #expect(stopReasonSeen.withLock { $0 } == .timedOut)
    }

    @Test("AXExtractorRunner propagates parent Task cancellation cooperatively and frees its slot")
    func runnerPropagatesTaskCancellationAndReleasesSlot() async {
        let pool = AXExtractorRunner.Pool(
            maxConcurrentOperations: 2,
            label: "com.local.aeroclick.test.cancel"
        )
        let workerStarted = OSAllocatedUnfairLock(initialState: false)
        let releaseWorker = DispatchSemaphore(value: 0)
        defer { releaseWorker.signal() }
        let observedCancel = OSAllocatedUnfairLock(initialState: false)

        let parentTask = Task {
            await pool.runOutcomeWithTimeout(timeoutSeconds: 2.0) { budget in
                workerStarted.withLock { $0 = true }
                _ = releaseWorker.wait(timeout: .now() + 5)
                observedCancel.withLock { $0 = (budget.stopReason == .cancelled) }
                return "cancelled-result-must-not-leak"
            }
        }

        let startDeadline = ContinuousClock.now + .seconds(5)
        while !workerStarted.withLock({ $0 }),
              !Task.isCancelled,
              ContinuousClock.now < startDeadline
        {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(workerStarted.withLock { $0 })

        parentTask.cancel()
        let outcome = await parentTask.value
        #expect(outcome == .cancelled)
        releaseWorker.signal()

        let drainDeadline = ContinuousClock.now + .seconds(5)
        while pool.currentInFlightCount > 0,
              !Task.isCancelled,
              ContinuousClock.now < drainDeadline
        {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(pool.currentInFlightCount == 0)
        #expect(observedCancel.withLock { $0 })
    }

    @Test("AX traversal sets per-element IPC timeout on children and halts early on monotonic deadline or cancellation")
    func traversalSetsChildTimeoutsAndStopsEarlyOnDeadlineOrCancellation() {
        struct FakeElement {
            let id: String
            let role: String
            let children: [FakeElement]
        }

        let tree = FakeElement(
            id: "window",
            role: "AXWindow",
            children: [
                FakeElement(
                    id: "group-1",
                    role: "AXGroup",
                    children: [
                        FakeElement(id: "btn-1", role: "AXButton", children: []),
                        FakeElement(id: "btn-2", role: "AXButton", children: []),
                        FakeElement(id: "btn-3", role: "AXButton", children: []),
                    ]
                ),
                FakeElement(
                    id: "group-2",
                    role: "AXGroup",
                    children: [
                        FakeElement(id: "btn-4", role: "AXButton", children: []),
                        FakeElement(id: "btn-5", role: "AXButton", children: []),
                    ]
                ),
            ]
        )

        // 1. Full traversal configures positive IPC timeout on root and every child element.
        let baseInstant = ContinuousClock.now
        let fullClock = OSAllocatedUnfairLock(initialState: baseInstant)
        let fullBudget = AXExtractionBudget(timeoutSeconds: 0.15) {
            fullClock.withLock { $0 }
        }
        var configuredTimeouts: [(String, Float)] = []
        var fullVisited = 0
        var fullTimedOut = false

        let fullRoot = AXTreeExtractor.traverseRawNode(
            from: tree,
            depth: 0,
            maxDepth: AXTreeExtractor.defaultMaxDepth,
            visitedCount: &fullVisited,
            budget: fullBudget,
            maxTimeout: 0.15,
            timedOut: &fullTimedOut,
            configureTimeout: { element, timeout in
                configuredTimeouts.append((element.id, timeout))
            },
            readAttributes: { element, _, _ in
                AXTreeExtractor.AXNodeAttributes(
                    role: element.role,
                    subrole: nil,
                    title: element.id,
                    value: nil,
                    axDescription: nil,
                    frame: CGRect(x: 0, y: 0, width: 100, height: 40),
                    isHidden: false,
                    isEnabled: true,
                    actions: ["AXPress"]
                )
            },
            readChildren: { element, _, _ in
                element.children
            }
        )

        #expect(!fullTimedOut)
        #expect(fullVisited == 8)
        #expect(configuredTimeouts.map(\.0) == ["window", "group-1", "btn-1", "btn-2", "btn-3", "group-2", "btn-4", "btn-5"])
        #expect(configuredTimeouts.allSatisfy { $0.1 > 0 && $0.1 <= 0.15 })
        #expect(fullRoot.children.count == 2)

        // 2. Advancing the monotonic clock past deadline stops traversal immediately.
        let clock = OSAllocatedUnfairLock(initialState: baseInstant)
        let expiringBudget = AXExtractionBudget(timeoutSeconds: 0.10) {
            clock.withLock { $0 }
        }
        var visitedOnTimeout: [String] = []
        var timeoutVisitedCount = 0
        var didTimeOut = false

        _ = AXTreeExtractor.traverseRawNode(
            from: tree,
            depth: 0,
            maxDepth: AXTreeExtractor.defaultMaxDepth,
            visitedCount: &timeoutVisitedCount,
            budget: expiringBudget,
            maxTimeout: 0.10,
            timedOut: &didTimeOut,
            configureTimeout: { element, _ in
                visitedOnTimeout.append(element.id)
                // Advance monotonic clock past deadline on the 3rd element.
                if visitedOnTimeout.count == 3 {
                    clock.withLock { $0 = baseInstant + .milliseconds(120) }
                }
            },
            readAttributes: { element, budget, timedOut in
                if budget.isStopped {
                    timedOut = true
                }
                return AXTreeExtractor.AXNodeAttributes(
                    role: element.role,
                    subrole: nil,
                    title: element.id,
                    value: nil,
                    axDescription: nil,
                    frame: CGRect(x: 0, y: 0, width: 100, height: 40),
                    isHidden: false,
                    isEnabled: true,
                    actions: []
                )
            },
            readChildren: { element, _, _ in
                element.children
            }
        )

        #expect(didTimeOut)
        #expect(timeoutVisitedCount == 3)
        #expect(visitedOnTimeout == ["window", "group-1", "btn-1"])

        // 3. Cooperative cancellation stops traversal even before the deadline elapses.
        let cancelBudget = AXExtractionBudget(timeoutSeconds: 1.0) { baseInstant }
        var visitedOnCancel: [String] = []
        var cancelVisitedCount = 0
        var didCancelStop = false

        _ = AXTreeExtractor.traverseRawNode(
            from: tree,
            depth: 0,
            maxDepth: AXTreeExtractor.defaultMaxDepth,
            visitedCount: &cancelVisitedCount,
            budget: cancelBudget,
            maxTimeout: 0.15,
            timedOut: &didCancelStop,
            configureTimeout: { element, _ in
                visitedOnCancel.append(element.id)
                if visitedOnCancel.count == 2 {
                    cancelBudget.markCancelled()
                }
            },
            readAttributes: { element, budget, timedOut in
                if budget.isStopped {
                    timedOut = true
                }
                return AXTreeExtractor.AXNodeAttributes(
                    role: element.role,
                    subrole: nil,
                    title: element.id,
                    value: nil,
                    axDescription: nil,
                    frame: CGRect(x: 0, y: 0, width: 100, height: 40),
                    isHidden: false,
                    isEnabled: true,
                    actions: []
                )
            },
            readChildren: { element, _, _ in
                element.children
            }
        )

        #expect(didCancelStop)
        #expect(cancelVisitedCount == 2)
        #expect(visitedOnCancel == ["window", "group-1"])
        #expect(cancelBudget.remainingTimeoutSeconds(cappedAt: 0.15) == 0)
    }

    @Test("AXExtractionBudget clamps remaining IPC timeout to [0.01, maxTimeout] and returns 0 once expired")
    func extractionBudgetClampsRemainingTimeoutAndZeroesOnExpiry() {
        let baseInstant = ContinuousClock.now
        let clock = OSAllocatedUnfairLock(initialState: baseInstant)
        let budget = AXExtractionBudget(timeoutSeconds: 0.10) {
            clock.withLock { $0 }
        }

        // Ceiling clamp when remaining exceeds maxTimeout.
        #expect(abs(budget.remainingTimeoutSeconds(cappedAt: 0.08) - 0.08) < 0.0001)

        // Floor clamp to 0.01s when remaining is tiny (1ms) so AXUIElementSetMessagingTimeout never receives 0.
        clock.withLock { $0 = baseInstant + .milliseconds(99) }
        #expect(!budget.isStopped)
        #expect(abs(budget.remainingTimeoutSeconds(cappedAt: 0.15) - 0.01) < 0.0001)

        // Respects maxTimeout even when maxTimeout itself is smaller than 0.01s.
        #expect(abs(budget.remainingTimeoutSeconds(cappedAt: 0.005) - 0.005) < 0.0001)

        // Exact deadline and post-deadline both report stopped and return 0.
        clock.withLock { $0 = baseInstant + .milliseconds(100) }
        #expect(budget.isStopped)
        #expect(budget.stopReason == .timedOut)
        #expect(budget.remainingTimeoutSeconds(cappedAt: 0.15) == 0)

        clock.withLock { $0 = baseInstant + .milliseconds(150) }
        #expect(budget.remainingTimeoutSeconds(cappedAt: 0.15) == 0)

        // Non-positive initial budgets start expired and return 0.
        let zeroBudget = AXExtractionBudget(timeoutSeconds: 0) { baseInstant }
        #expect(zeroBudget.isStopped)
        #expect(zeroBudget.remainingTimeoutSeconds(cappedAt: 0.15) == 0)

        let negativeBudget = AXExtractionBudget(timeoutSeconds: -0.5) { baseInstant }
        #expect(negativeBudget.isStopped)
        #expect(negativeBudget.remainingTimeoutSeconds(cappedAt: 0.15) == 0)
    }

    @Test("Fatal AX IPC errors (.cannotComplete / .apiDisabled) mark traversal timed out and fail closed before budget expiry")
    func fatalAXIPCErrorsFailClosedBeforeBudgetExpiry() async {
        // Fatal IPC errors must trigger fail-closed timeout handling; normal missing attributes must not.
        #expect(AXTreeExtractor.isFatalIPCError(.cannotComplete))
        #expect(AXTreeExtractor.isFatalIPCError(.apiDisabled))
        #expect(!AXTreeExtractor.isFatalIPCError(.success))
        #expect(!AXTreeExtractor.isFatalIPCError(.attributeUnsupported))
        #expect(!AXTreeExtractor.isFatalIPCError(.noValue))
        #expect(!AXTreeExtractor.isFatalIPCError(.actionUnsupported))

        struct FakeElement {
            let id: String
            let role: String
            let childrenStatus: AXError
            let children: [FakeElement]
        }

        let tree = FakeElement(
            id: "window",
            role: "AXWindow",
            childrenStatus: .success,
            children: [
                FakeElement(id: "group-1", role: "AXGroup", childrenStatus: .cannotComplete, children: []),
                FakeElement(id: "group-2", role: "AXGroup", childrenStatus: .success, children: []),
            ]
        )

        let baseInstant = ContinuousClock.now
        let activeBudget = AXExtractionBudget(timeoutSeconds: 1.0) { baseInstant }
        var visited: [String] = []
        var visitedCount = 0
        var timedOut = false

        let rawRoot = AXTreeExtractor.traverseRawNode(
            from: tree,
            depth: 0,
            maxDepth: AXTreeExtractor.defaultMaxDepth,
            visitedCount: &visitedCount,
            budget: activeBudget,
            maxTimeout: 0.15,
            timedOut: &timedOut,
            configureTimeout: { element, _ in
                visited.append(element.id)
            },
            readAttributes: { element, _, _ in
                AXTreeExtractor.AXNodeAttributes(
                    role: element.role,
                    subrole: nil,
                    title: element.id,
                    value: nil,
                    axDescription: nil,
                    frame: CGRect(x: 0, y: 0, width: 400, height: 300),
                    isHidden: false,
                    isEnabled: true,
                    actions: []
                )
            },
            readChildren: { element, _, timedOut in
                if AXTreeExtractor.isFatalIPCError(element.childrenStatus) {
                    timedOut = true
                    return nil
                }
                return element.children
            }
        )

        #expect(!activeBudget.isStopped)
        #expect(timedOut)
        // Must stop immediately after group-1 fails without visiting sibling group-2.
        #expect(visited == ["window", "group-1"])

        // When rejectPartialTimeout is enforced (secure-field lookup), timedOut turns partial root into nil -> .unavailable.
        let didTimeOut = timedOut
        let secureResult = await AXTreeExtractor.captureFocusedWindowSecureFieldFramesAsync(
            timeoutSeconds: 0.08,
            rawProvider: { _, _ in
                guard !didTimeOut else { return nil }
                return AXFocusedWindowRaw(
                    appName: "PartialApp",
                    bundleIdentifier: "com.example.partial",
                    windowTitle: "Partial",
                    windowFrame: rawRoot.frame,
                    rawRoot: rawRoot
                )
            }
        )
        #expect(secureResult == .unavailable("ax_lookup_timed_out_or_failed"))
    }

    @Test("Secure-field lookup remains fail-closed when AXExtractorRunner saturates, times out, or cancels")
    func secureFieldLookupRemainsFailClosedOnSaturationTimeoutAndCancellation() async {
        // 1. Direct outcome mapping preserves fail-closed `.unavailable` for all non-complete runner states.
        #expect(AXTreeExtractor.mapRunOutcome(.saturated) == .unavailable("ax_runner_saturated"))
        #expect(AXTreeExtractor.mapRunOutcome(.timedOut) == .unavailable("ax_lookup_timed_out"))
        #expect(AXTreeExtractor.mapRunOutcome(.cancelled) == .unavailable("ax_lookup_cancelled"))
        #expect(AXTreeExtractor.mapRunOutcome(.completed(nil)) == .unavailable("ax_lookup_timed_out_or_failed"))

        // 2. End-to-end saturated pool forces `captureFocusedWindowSecureFieldFramesAsync` to return `.unavailable`, never `.verified([])`.
        let pool = AXExtractorRunner.Pool(
            maxConcurrentOperations: 1,
            label: "com.local.aeroclick.test.secure-saturation"
        )
        let blockerStarted = OSAllocatedUnfairLock(initialState: false)
        let releaseBlocker = DispatchSemaphore(value: 0)
        defer { releaseBlocker.signal() }

        let blockerTask = Task {
            await pool.runOutcomeWithTimeout(timeoutSeconds: 2.0) { _ in
                blockerStarted.withLock { $0 = true }
                _ = releaseBlocker.wait(timeout: .now() + 5)
                return "blocked"
            }
        }

        let startDeadline = ContinuousClock.now + .seconds(5)
        while !blockerStarted.withLock({ $0 }),
              !Task.isCancelled,
              ContinuousClock.now < startDeadline
        {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(blockerStarted.withLock { $0 })

        let saturatedResult = await AXTreeExtractor.captureFocusedWindowSecureFieldFramesAsync(
            timeoutSeconds: 0.2,
            rawProvider: { _, timeout in
                await pool.runWithTimeout(timeoutSeconds: Double(timeout)) {
                    let root = AXRawNode(role: "AXWindow", frame: CGRect(x: 0, y: 0, width: 100, height: 100))
                    return AXFocusedWindowRaw(
                        appName: "CleanApp",
                        bundleIdentifier: "com.example.clean",
                        windowTitle: "Clean",
                        windowFrame: root.frame,
                        rawRoot: root
                    )
                }
            }
        )

        if case let .unavailable(reason) = saturatedResult {
            #expect(!reason.isEmpty)
        } else {
            Issue.record("Expected .unavailable when runner is saturated, got \(saturatedResult)")
        }

        releaseBlocker.signal()
        _ = await blockerTask.value
    }
}
