import CoreGraphics
import Foundation

struct ConfirmationWindow: Sendable, Equatable {
    let id: CGWindowID?
    let bundle: String?
    let app: String
    let title: String?
    let frame: CGRect

    init(_ perception: CompiledPerception) {
        id = perception.windowID
        bundle = perception.bundleIdentifier
        app = perception.appName
        title = perception.windowTitle
        frame = perception.windowAXFrame
    }
}

/// Bounded multi-step execution coordinator ("perceive -> plan -> execute -> verify UI change -> next").
/// Lives for one foreground command, including time spent waiting for a high-risk confirmation.
@MainActor
final class MultiStepExecutionCoordinator {
    static let maxPlanningRounds = 15
    static let timeLimit: Duration = .seconds(90)
    let deadline = ContinuousClock.now + timeLimit
    private var timeout: Task<Void, Never>?
    private(set) var evidence = ""
    private var rechecking = false
    private var expectedBundles: Set<String> = []
    private var lastObservation: ConfirmationWindow?
    private var awaitingSwitch: ConfirmationWindow?

    func startDeadline(_ expire: @escaping @MainActor () -> Void) {
        timeout = Task { [deadline] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            expire()
        }
    }

    deinit { timeout?.cancel() }
    static let maxConsecutiveUnchangedRounds = 2

    enum Outcome {
        case finished
        case confirm([AssistantAction], String, ConfirmationWindow)
        case stopped(String, String)
        case paused
        case repeatedLook
    }

    let command: String
    let progress = ExecutionProgress()
    private(set) var usedVision = false
    private(set) var count = 0
    private(set) var lastActions: [AssistantAction] = []
    private(set) var failureStage = "planningFailed"
    private var plans = 0
    private var unchanged = 0
    private var previous: (window: ConfirmationWindow, hash: UInt64)?
    private var history: [AssistantAction] = []
    private var clicked: [(ConfirmationWindow, String, CGRect)] = []
    private let postActionSettleDelay: @Sendable (AssistantAction) -> Duration

    init(
        _ command: String,
        postActionSettleDelay: @escaping @Sendable (AssistantAction) -> Duration = MultiStepExecutionCoordinator.defaultSettleDelay
    ) {
        self.command = command
        self.postActionSettleDelay = postActionSettleDelay
    }

    nonisolated static func defaultSettleDelay(for action: AssistantAction) -> Duration {
        switch action {
        case .openApp, .openURL:
            return .milliseconds(350)
        default:
            return .milliseconds(160)
        }
    }

    func matchesApprovalFrame(_ screen: CompiledPerception) -> Bool {
        guard let previous else { return true }
        guard let hash = screen.frameHash else { return false }
        return ImageHasher.isUnchanged(previous.hash, hash)
    }

    private func requiringApproval(_ action: AssistantAction) -> AssistantAction {
        switch action {
        case let .hotkey(key, modifiers, _) where ["return", "enter", "delete", "forwarddelete"].contains(
            key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()):
            return .hotkey(key: key, modifiers: modifiers, highRisk: true)
        case let .shortcut(shortcut, query, true, _) where shortcut != .find:
            return .shortcut(shortcut, query: query, submit: true, highRisk: true)
        default:
            return action
        }
    }

    private func repeated(_ action: AssistantAction, in screen: CompiledPerception) -> Bool {
        switch action {
        case .wait, .scroll, .scrollStep, .scrollUntilText:
            return false
        case let .clickElement(id, _, _):
            guard let target = screen.elementMap.element(for: id) else { return false }
            let window = ConfirmationWindow(screen)
            return clicked.filter { $0 == (window, target.label, target.axFrame) }.count >= 3
        case let .typeText(text, _):
            return history.contains { if case let .typeText(old, _) = $0 { old == text } else { false } }
        default:
            return history.contains(action)
        }
    }

    private func prompt(for screen: CompiledPerception) -> String {

        let completed = history.compactMap { try? JSONEncoder().encode($0) }
            .map { String(decoding: $0, as: UTF8.self) }.joined(separator: ",")
        return """
        \(command)
        \(unchanged > 0 ? "上一步似乎未生效，请换一种方式或确认状态" : "")
        \(rechecking ? "请重新核查当前画面，完成必须给出 doneEvidence，否则继续或说明受阻原因。" : "")
        Completed actions (old element IDs are invalid): [\(completed)]
        """
    }

    func run(
        display: DisplayBounds,
        planner: any PureActionLLMProvider,
        executor: ActionExecutor,
        automate: Bool,
        foreground: @MainActor () -> String?,
        perceive: @Sendable (DisplayBounds) async -> CompiledPerception,
        look: @Sendable (NormalizedRect?, DisplayBounds) async throws -> Data?,
        hud: any SilentHUDFeedback,
        validate: @MainActor () throws -> Void,
        execute: @MainActor ([AssistantAction]) async throws -> ActionBatchOutcome
    ) async throws -> Outcome {
        if plans == 0 { executor.beginTracking(progress) }
        let limit = Outcome.stopped("planningLimit", "已达到 15 轮规划上限，已停止")
        while true {
            try validate()
            if previous != nil, let last = history.last {
                let delay = postActionSettleDelay(last)
                if delay > .zero {
                    try await Task.sleep(for: delay)
                }
            }
            try validate()
            let start = ContinuousClock.now
            let screen = await perceive(display)
            TurnLatency.current?.record("perceptionMs", since: start)
            try validate()
            if let error = screen.perceptionError { throw ActionExecutionError.safeModeActive(error) }
            if automate && executor.userMoved(progress) { return .paused }
            func checkForeground() throws {
                if screen.frameHash != nil, let bundle = foreground(), bundle != screen.bundleIdentifier {
                    throw CancellationError()
                }
            }
            try checkForeground()
            let window = ConfirmationWindow(screen)
            if let awaitingSwitch {
                guard awaitingSwitch == window else { return .stopped("targetChanged", "确认期间目标已变化") }
                self.awaitingSwitch = nil
                previous = nil
                unchanged = 0
            } else if let lastObservation, lastObservation.bundle != window.bundle,
                      !expectedBundles.contains(window.bundle?.lowercased() ?? "") {
                awaitingSwitch = window
                let name = String((window.bundle ?? window.app).prefix(60))
                return .confirm([], "已切换到 \(name)，按 ↵ 继续或 Esc 取消", window)
            }
            lastObservation = window
            expectedBundles.removeAll()
            if let previous, !rechecking {
                guard let hash = screen.frameHash else { throw ActionExecutionError.safeModeActive(.perceptionFailed) }
                unchanged = previous.window == window && ImageHasher.isUnchanged(previous.hash, hash) ? unchanged + 1 : 0
                if unchanged >= Self.maxConsecutiveUnchangedRounds {
                    return .stopped("unchangedWindow", "连续两轮画面未变化，已停止")
                }
            }
            guard plans < Self.maxPlanningRounds else { return limit }
            failureStage = "planningFailed"
            let request = prompt(for: screen)
            plans += 1
            var plan = try await planner.planTask(userCommand: request, perception: screen, optionalVisionJPEG: nil)
            try validate()
            try checkForeground()
            if let action = plan.actions.first(where: { if case .look = $0 { true } else { false } }),
               case let .look(roi) = action
            {
                guard plans < Self.maxPlanningRounds else { return limit }
                usedVision = true
                failureStage = "visionFailed"
                let lookStart = ContinuousClock.now
                let jpeg: Data?
                do {
                    defer { TurnLatency.current?.record("perceptionMs", since: lookStart) }
                    jpeg = try await look(roi, display)
                } catch is CancellationError {
                    throw CancellationError()
                } catch ScreenCaptureError.blackOrTransparentFrame {
                    throw ActionExecutionError.safeModeActive(.screenCaptureBlackFrame)
                } catch {
                    throw ActionExecutionError.safeModeActive(.perceptionFailed)
                }
                try validate()
                failureStage = "planningFailed"
                plans += 1
                plan = try await planner.planTask(userCommand: request, perception: screen, optionalVisionJPEG: jpeg)
                try validate()
                if plan.actions.contains(where: { if case .look = $0 { true } else { false } }) {
                    return .repeatedLook
                }
            }
            try checkForeground()
            switch plan.status {
            case .blocked: return .stopped("blocked", plan.blockedReason)
            case .done where !plan.doneEvidence.isEmpty:
                evidence = plan.doneEvidence
                return .finished
            default: break
            }
            guard !plan.actions.isEmpty else {
                if rechecking { return .stopped("missingEvidence", "未能核实任务完成，已停止") }
                rechecking = true
                continue
            }
            rechecking = false
            if automate && executor.userMoved(progress) { return .paused }
            let proposed = automate ? plan.actions : Array(plan.actions.prefix(1))
            let actions = screen.frameHash == nil ? plan.actions :
                ExecutionSafetyPolicy.batch(proposed, screen: screen).map(requiringApproval)
            progress.window = window
            if let hash = screen.frameHash {
                for action in actions {
                    if automate && repeated(action, in: screen) { return .stopped("repeatedAction", "已停止，避免重复操作") }
                    history.append(action)
                    if case let .clickElement(id, _, _) = action, let target = screen.elementMap.element(for: id) {
                        clicked.append((window, target.label, target.axFrame))
                    }
                }
                previous = (window, hash)
            }
            let caption = plan.progress.isEmpty ? ActionJournal.label(actions[0]) : plan.progress
            let step = "[第\(progress.completed + 1)步] \(caption)"
            hud.showStatus(step, durationSeconds: nil)
            progress.nextStep = { [weak hud] number, action in
                hud?.showStatus("[第\(number)步] \(ActionJournal.label(action))", durationSeconds: nil)
            }
            failureStage = "actionFailed"
            executor.updateElementMap(screen.elementMap)
            lastActions = actions
            expectedBundles = ExecutionSafetyPolicy.expectedBundles(after: actions.last)
            let outcome = try await execute(actions)
            try validate()
            switch outcome {
            case let .completed(executed, _):
                count += executed
                guard previous != nil else { return .finished }
                if !automate { return .confirm([], step + "，完成后按 ↵", window) }
            case let .awaitingConfirmation(executed, pending, reason):
                count += executed
                return .confirm(pending, reason, window)
            case let .stoppedDueToNoVisualChange(executed, _, _):
                count += executed
                if previous != nil { continue }
                return .stopped("unchangedWindow", "已停止：画面未变化")
            case .pausedByUserMouseMovement:
                return .paused
            }
        }
    }

    func resumeAfterApproval(_ executed: Int) -> Bool {
        count += executed
        return previous != nil
    }
}
