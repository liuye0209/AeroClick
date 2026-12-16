import Foundation

public enum AssistantPhase: String, Codable, Sendable, Equatable {
    case idle
    case listening
    case thinking
    case confirming
    case acting
}

public enum ExecutionSafetyMode: String, Codable, Sendable, Equatable {
    case guideOnly
    case authorizedExecute
}

public enum OverlayInteractionMode: String, Codable, Sendable, Equatable {
    case passthrough
    case annotation
}

public enum AssistantTransitionError: Error, Sendable, Equatable {
    case invalidTransition(from: AssistantPhase, to: AssistantPhase)
}

public struct AssistantStateMachine: Sendable, Equatable {
    public private(set) var phase: AssistantPhase
    public private(set) var safetyMode: ExecutionSafetyMode
    public private(set) var overlayMode: OverlayInteractionMode

    public init(
        phase: AssistantPhase = .idle,
        safetyMode: ExecutionSafetyMode = .guideOnly,
        overlayMode: OverlayInteractionMode = .passthrough
    ) {
        self.phase = phase
        self.safetyMode = safetyMode
        self.overlayMode = overlayMode
    }

    public mutating func transition(to next: AssistantPhase) throws {
        guard Self.isValidTransition(from: phase, to: next) else {
            throw AssistantTransitionError.invalidTransition(from: phase, to: next)
        }
        phase = next
    }

    public mutating func resetToIdle() {
        phase = .idle
    }

    public mutating func toggleSafetyMode() {
        safetyMode = (safetyMode == .guideOnly) ? .authorizedExecute : .guideOnly
    }

    public mutating func setSafetyMode(_ mode: ExecutionSafetyMode) {
        safetyMode = mode
    }

    public mutating func toggleOverlayMode() {
        overlayMode = (overlayMode == .passthrough) ? .annotation : .passthrough
    }

    public mutating func setOverlayMode(_ mode: OverlayInteractionMode) {
        overlayMode = mode
    }

    private static func isValidTransition(from current: AssistantPhase, to next: AssistantPhase) -> Bool {
        if current == next { return true }
        switch (current, next) {
        case (.idle, .listening), (.idle, .thinking):
            return true
        case (.listening, .thinking), (.listening, .idle):
            return true
        case (.thinking, .acting), (.thinking, .confirming), (.thinking, .idle):
            return true
        case (.confirming, .acting), (.confirming, .idle):
            return true
        case (.acting, .idle), (.acting, .thinking):
            return true
        default:
            return false
        }
    }
}
