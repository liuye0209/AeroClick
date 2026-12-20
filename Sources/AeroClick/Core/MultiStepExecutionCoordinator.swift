import Foundation

struct ConfirmationWindow: Sendable, Equatable {
    let bundle: String?
    let app: String
    let title: String?
    let frame: CGRect

    init(_ perception: CompiledPerception) {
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
    static let maxPlanningRounds = 5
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
            return clicked.contains { $0 == (window, target.label, target.axFrame) }
        case let .typeText(text, _):
            return history.contains { if case let .typeText(old, _) = $0 { old == text } else { false } }
        default:
            return history.contains(action)
        }
    }

    private func prompt(for screen: CompiledPerception) -> String {
        guard screen.frameHash != nil else { return command }
        let completed = history.compactMap { try? JSONEncoder().encode($0) }
            .map { String(decoding: $0, as: UTF8.self) }.joined(separator: ",")
        return """
        \(command)
        Return only the next single action on this screen. Never repeat completed effects.
        For send, delete, pay, confirm or allow set highRisk:true. When finished return [{"action":"done"}].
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
        validate: @MainActor () throws -> Void,
        execute: @MainActor ([AssistantAction]) async throws -> ActionBatchOutcome
    ) async throws -> Outcome {
        if plans == 0 { executor.beginTracking(progress) }
        let limit = Outcome.stopped("planningLimit", "已达到 5 轮规划上限，已停止")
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
            if let previous {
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
            var actions = try await planner.planActions(userCommand: request, perception: screen, optionalVisionJPEG: nil)
            try validate()
            try checkForeground()
            if let action = actions.first(where: { if case .look = $0 { true } else { false } }),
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
                actions = try await planner.planActions(userCommand: request, perception: screen, optionalVisionJPEG: jpeg)
                try validate()
                if actions.contains(where: { if case .look = $0 { true } else { false } }) {
                    return .repeatedLook
                }
            }
            guard let next = actions.first else { return .finished }
            try checkForeground()
            let first = requiringApproval(next)
            if automate && executor.userMoved(progress) { return .paused }
            if let hash = screen.frameHash, automate {
                // Never carry a second action or a stale SoM ID across a UI change.
                actions = [first]
                if repeated(first, in: screen) { return .stopped("repeatedAction", "已停止，避免重复操作") }
                previous = (window, hash)
                history.append(first)
                if case let .clickElement(id, _, _) = first, let target = screen.elementMap.element(for: id) {
                    clicked.append((window, target.label, target.axFrame))
                }
            }
            failureStage = "actionFailed"
            executor.updateElementMap(screen.elementMap)
            lastActions = actions
            let outcome = try await execute(actions)
            try validate()
            switch outcome {
            case let .completed(executed, _):
                count += executed
                guard previous != nil else { return .finished }
            case let .awaitingConfirmation(executed, pending, reason):
                count += executed
                return .confirm(pending, reason, window)
            case .stoppedDueToNoVisualChange:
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
