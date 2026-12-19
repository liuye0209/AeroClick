import CoreGraphics
import Foundation
import Testing
@testable import AeroClick

@Suite("RightOptionTrigger & PermissionGate")
struct GlobalHotKeyTests {
    private let rightOptFlags: UInt64 = CGEventFlags.maskAlternate.rawValue | RightOptionStateMachine.rightOptionDeviceFlag
    private let leftOptFlags: UInt64 = CGEventFlags.maskAlternate.rawValue | RightOptionStateMachine.leftOptionDeviceFlag

    @Test("Right Option press + hold confirmation starts listening and release ends listening")
    func rightOptionHoldAndReleaseFlow() {
        var machine = RightOptionStateMachine()

        let down = machine.handleFlagsChanged(keyCode: RightOptionStateMachine.rightOptionKeyCode, rawFlags: rightOptFlags)
        #expect(!down.shouldSwallow)
        #expect(down.scheduleHoldTimerToken != nil)
        #expect(down.emittedEvent == nil)
        #expect(machine.isHoldingTrigger)

        let token = down.scheduleHoldTimerToken!
        let confirmed = machine.handleHoldTimerFired(token: token)
        #expect(confirmed.emittedEvent == .beginListening)
        #expect(machine.isHoldConfirmedListening)

        let up = machine.handleFlagsChanged(keyCode: RightOptionStateMachine.rightOptionKeyCode, rawFlags: 0)
        #expect(up.emittedEvent == .endListening)
        #expect(up.cancelHoldTimer)
        #expect(!machine.isHoldingTrigger)
    }

    @Test("Quick Right Option tap released before hold confirmation does not start listening")
    func quickTapBeforeThresholdIsIgnored() {
        var machine = RightOptionStateMachine()

        let down = machine.handleFlagsChanged(keyCode: RightOptionStateMachine.rightOptionKeyCode, rawFlags: rightOptFlags)
        let staleToken = down.scheduleHoldTimerToken!

        let up = machine.handleFlagsChanged(keyCode: RightOptionStateMachine.rightOptionKeyCode, rawFlags: 0)
        #expect(up.emittedEvent == nil)
        #expect(up.cancelHoldTimer)

        // Late timer fire with stale token must be ignored
        let lateFire = machine.handleHoldTimerFired(token: staleToken)
        #expect(lateFire.emittedEvent == nil)
    }

    @Test("Left Option never triggers Right Option push-to-talk")
    func leftOptionDoesNotTrigger() {
        var machine = RightOptionStateMachine()
        let leftDown = machine.handleFlagsChanged(keyCode: RightOptionStateMachine.leftOptionKeyCode, rawFlags: leftOptFlags)
        #expect(leftDown == .passthrough)
        #expect(!machine.isHoldingTrigger)
    }

    @Test("Combo keyDown, modifier, or mouse click while holding Right Option invalidates hold")
    func comboInputsInvalidateHoldBeforeAndAfterConfirm() {
        // 1. KeyDown before hold confirmation (e.g. Right Option + C)
        var machine1 = RightOptionStateMachine()
        let down1 = machine1.handleFlagsChanged(keyCode: RightOptionStateMachine.rightOptionKeyCode, rawFlags: rightOptFlags)
        let token1 = down1.scheduleHoldTimerToken!

        let keyC = machine1.handleKeyDown(keyCode: 8, rawFlags: rightOptFlags)
        #expect(!keyC.shouldSwallow)
        #expect(keyC.cancelHoldTimer)
        #expect(keyC.emittedEvent == nil)
        #expect(machine1.isHoldDirty)
        #expect(machine1.handleHoldTimerFired(token: token1).emittedEvent == nil)
        #expect(machine1.handleFlagsChanged(keyCode: RightOptionStateMachine.rightOptionKeyCode, rawFlags: 0).emittedEvent == nil)

        // 2. Modifier combo after confirmation emits .cancelHold and release does not execute
        var machine2 = RightOptionStateMachine()
        let down2 = machine2.handleFlagsChanged(keyCode: RightOptionStateMachine.rightOptionKeyCode, rawFlags: rightOptFlags)
        _ = machine2.handleHoldTimerFired(token: down2.scheduleHoldTimerToken!)

        let shiftAdded = machine2.handleFlagsChanged(
            keyCode: 56,
            rawFlags: rightOptFlags | CGEventFlags.maskShift.rawValue
        )
        #expect(shiftAdded.emittedEvent == .cancelHold)
        #expect(machine2.handleFlagsChanged(keyCode: RightOptionStateMachine.rightOptionKeyCode, rawFlags: 0).emittedEvent == nil)

        // 3. Option+Click mouse combo invalidates without swallowing
        var machine3 = RightOptionStateMachine()
        let down3 = machine3.handleFlagsChanged(keyCode: RightOptionStateMachine.rightOptionKeyCode, rawFlags: rightOptFlags)
        _ = machine3.handleHoldTimerFired(token: down3.scheduleHoldTimerToken!)

        let click = machine3.handleMouseDown()
        #expect(!click.shouldSwallow)
        #expect(click.emittedEvent == .cancelHold)
        #expect(machine3.handleFlagsChanged(keyCode: RightOptionStateMachine.rightOptionKeyCode, rawFlags: 0).emittedEvent == nil)
    }

    @Test("Supports virtual keyboard Right Option without device flag and JIS Right Command fallback")
    func supportsKarabinerAndJISFallback() {
        // Virtual keyboard sends keyCode == 61 with maskAlternate only (no 0x40 device bit)
        var virtualMachine = RightOptionStateMachine()
        let down = virtualMachine.handleFlagsChanged(
            keyCode: RightOptionStateMachine.rightOptionKeyCode,
            rawFlags: CGEventFlags.maskAlternate.rawValue
        )
        #expect(down.scheduleHoldTimerToken != nil)
        #expect(virtualMachine.handleHoldTimerFired(token: down.scheduleHoldTimerToken!).emittedEvent == .beginListening)
        // Pressing Left Option while holding virtual Right Option invalidates instead of ending
        let leftConflict = virtualMachine.handleFlagsChanged(
            keyCode: RightOptionStateMachine.leftOptionKeyCode,
            rawFlags: CGEventFlags.maskAlternate.rawValue | RightOptionStateMachine.leftOptionDeviceFlag
        )
        #expect(leftConflict.emittedEvent == .cancelHold)

        // JIS fallback to Right Command (keyCode 54)
        var jisMachine = RightOptionStateMachine(triggerKeyCode: RightOptionStateMachine.rightCommandKeyCode)
        #expect(jisMachine.displayShortcut == "右 ⌘")
        let cmdDown = jisMachine.handleFlagsChanged(
            keyCode: RightOptionStateMachine.rightCommandKeyCode,
            rawFlags: CGEventFlags.maskCommand.rawValue | RightOptionStateMachine.rightCommandDeviceFlag
        )
        #expect(cmdDown.scheduleHoldTimerToken != nil)
    }

    @Test("Intercepts and swallows Esc only when active, and Return only when confirming")
    func interceptsEscWhenActiveAndReturnWhenConfirming() {
        var machine = RightOptionStateMachine()

        // Idle: neither Esc nor Return is swallowed (never breaks IME or apps)
        let idleEsc = machine.handleKeyDown(keyCode: RightOptionStateMachine.escapeKeyCode, rawFlags: 0)
        #expect(!idleEsc.shouldSwallow)
        #expect(idleEsc.emittedEvent == nil)

        let idleReturn = machine.handleKeyDown(keyCode: RightOptionStateMachine.returnKeyCode, rawFlags: 0)
        #expect(!idleReturn.shouldSwallow)
        #expect(idleReturn.emittedEvent == nil)

        // Listening / Busy: Esc is swallowed, Return passes through
        machine.setActivity(.busy)
        let busyEsc = machine.handleKeyDown(keyCode: RightOptionStateMachine.escapeKeyCode, rawFlags: 0)
        #expect(busyEsc.shouldSwallow)
        #expect(busyEsc.emittedEvent == .escapePressed)

        let busyReturn = machine.handleKeyDown(keyCode: RightOptionStateMachine.returnKeyCode, rawFlags: 0)
        #expect(!busyReturn.shouldSwallow)
        #expect(busyReturn.emittedEvent == nil)

        // Confirming: unmodified Return / Keypad Enter and Esc are both swallowed; modified Cmd+Return passes through
        machine.setActivity(.confirming)
        let confirmReturn = machine.handleKeyDown(keyCode: RightOptionStateMachine.returnKeyCode, rawFlags: 0)
        #expect(confirmReturn.shouldSwallow)
        #expect(confirmReturn.emittedEvent == .returnPressed)

        let confirmKeypadEnter = machine.handleKeyDown(keyCode: RightOptionStateMachine.keypadEnterKeyCode, rawFlags: 0)
        #expect(confirmKeypadEnter.shouldSwallow)
        #expect(confirmKeypadEnter.emittedEvent == .returnPressed)

        let modifiedReturn = machine.handleKeyDown(
            keyCode: RightOptionStateMachine.returnKeyCode,
            rawFlags: CGEventFlags.maskCommand.rawValue
        )
        #expect(!modifiedReturn.shouldSwallow)
        #expect(modifiedReturn.emittedEvent == nil)

        let confirmEsc = machine.handleKeyDown(keyCode: RightOptionStateMachine.escapeKeyCode, rawFlags: 0)
        #expect(confirmEsc.shouldSwallow)
        #expect(confirmEsc.emittedEvent == .escapePressed)
    }

    @Test("Permission gate evaluates Accessibility and Screen Recording states accurately")
    func evaluatesPermissionGateDecisions() {
        let allGranted = PermissionSnapshot(accessibilityGranted: true, screenRecordingGranted: true, microphoneGranted: false)
        #expect(PermissionManager.evaluateInspectPermissions(allGranted, needsScreenRecording: false) == .allowed)
        #expect(PermissionManager.evaluateInspectPermissions(allGranted, needsScreenRecording: true) == .allowed)

        let onlyScreen = PermissionSnapshot(accessibilityGranted: false, screenRecordingGranted: true, microphoneGranted: false)
        if case .missingAccessibility = PermissionManager.evaluateInspectPermissions(onlyScreen, needsScreenRecording: false) {
            // expected
        } else {
            Issue.record("Expected .missingAccessibility")
        }

        let onlyAX = PermissionSnapshot(accessibilityGranted: true, screenRecordingGranted: false, microphoneGranted: false)
        #expect(PermissionManager.evaluateInspectPermissions(onlyAX, needsScreenRecording: false) == .allowed)
        if case .missingScreenRecording = PermissionManager.evaluateInspectPermissions(onlyAX, needsScreenRecording: true) {
            // expected
        } else {
            Issue.record("Expected .missingScreenRecording when vision fallback needs screen capture")
        }

        let noneGranted = PermissionSnapshot(accessibilityGranted: false, screenRecordingGranted: false, microphoneGranted: false)
        if case .missingBoth = PermissionManager.evaluateInspectPermissions(noneGranted, needsScreenRecording: true) {
            // expected
        } else {
            Issue.record("Expected .missingBoth")
        }
    }
}
