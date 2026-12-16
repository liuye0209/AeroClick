import Testing
@testable import AeroClick

@Suite("AssistantStateMachine")
struct AssistantStateTests {
    @Test("Standard lifecycle transitions succeed")
    func standardLifecycleTransitionsSucceed() throws {
        var machine = AssistantStateMachine()
        #expect(machine.phase == .idle)

        try machine.transition(to: .listening)
        #expect(machine.phase == .listening)

        try machine.transition(to: .thinking)
        #expect(machine.phase == .thinking)

        try machine.transition(to: .acting)
        #expect(machine.phase == .acting)

        try machine.transition(to: .idle)
        #expect(machine.phase == .idle)
    }

    @Test("High-risk confirmation lifecycle succeeds")
    func highRiskConfirmationLifecycleSucceeds() throws {
        var machine = AssistantStateMachine()
        try machine.transition(to: .listening)
        try machine.transition(to: .thinking)
        try machine.transition(to: .confirming)
        #expect(machine.phase == .confirming)

        try machine.transition(to: .acting)
        #expect(machine.phase == .acting)

        machine.resetToIdle()
        #expect(machine.phase == .idle)
    }

    @Test("Illegal transitions are rejected without mutating state")
    func illegalTransitionsAreRejected() {
        var machine = AssistantStateMachine()

        #expect(throws: AssistantTransitionError.invalidTransition(from: .idle, to: .acting)) {
            try machine.transition(to: .acting)
        }
        #expect(machine.phase == .idle)

        #expect(throws: AssistantTransitionError.invalidTransition(from: .idle, to: .confirming)) {
            try machine.transition(to: .confirming)
        }
        #expect(machine.phase == .idle)
    }

    @Test("Reset to idle works from any active phase")
    func resetToIdleWorksFromAnyPhase() throws {
        var machine = AssistantStateMachine()
        try machine.transition(to: .listening)
        try machine.transition(to: .thinking)
        machine.resetToIdle()
        #expect(machine.phase == .idle)
    }

    @Test("Safety and overlay interaction modes toggle cleanly")
    func safetyAndOverlayModeToggles() {
        var machine = AssistantStateMachine()
        #expect(machine.safetyMode == .guideOnly)
        #expect(machine.overlayMode == .passthrough)

        machine.toggleSafetyMode()
        #expect(machine.safetyMode == .authorizedExecute)
        machine.toggleSafetyMode()
        #expect(machine.safetyMode == .guideOnly)

        machine.toggleOverlayMode()
        #expect(machine.overlayMode == .annotation)
        machine.toggleOverlayMode()
        #expect(machine.overlayMode == .passthrough)
    }
}
