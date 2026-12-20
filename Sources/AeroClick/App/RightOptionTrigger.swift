import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import os

/// Snapshot of the pipeline's live phase mirrored into the background `.defaultTap`
/// so active-state `Esc` and confirming-state `Return` interception is instant and lock-safe.
public enum TriggerPipelineActivity: Sendable, Equatable {
    case idle
    case listening
    case busy
    case confirming
}

/// High-level semantic action emitted from the Right Option event tap to `@MainActor`.
public enum RightOptionTriggerEvent: Sendable, Equatable {
    case beginListening
    case endListening
    case cancelHold
    case escapePressed
    case returnPressed
}

/// Pure output of feeding one event into `RightOptionStateMachine`.
public struct RightOptionTransition: Sendable, Equatable {
    static let swallowed = RightOptionTransition(
        shouldSwallow: true, scheduleHoldTimerToken: nil, cancelHoldTimer: false, emittedEvent: nil
    )
    public let shouldSwallow: Bool
    public let scheduleHoldTimerToken: UInt64?
    public let cancelHoldTimer: Bool
    public let emittedEvent: RightOptionTriggerEvent?

    public static let passthrough = RightOptionTransition(
        shouldSwallow: false,
        scheduleHoldTimerToken: nil,
        cancelHoldTimer: false,
        emittedEvent: nil
    )

    public init(
        shouldSwallow: Bool = false,
        scheduleHoldTimerToken: UInt64? = nil,
        cancelHoldTimer: Bool = false,
        emittedEvent: RightOptionTriggerEvent? = nil
    ) {
        self.shouldSwallow = shouldSwallow
        self.scheduleHoldTimerToken = scheduleHoldTimerToken
        self.cancelHoldTimer = cancelHoldTimer
        self.emittedEvent = emittedEvent
    }
}

/// Deterministic, lock-friendly state machine for Right Option Push-to-Talk:
/// - Hold Right Option (`keyCode == 61` or device flag `0x40`, optional JIS fallback keyCode `54` via UserDefaults)
///   for `holdConfirmDelayNanoseconds` without pressing other keys/modifiers/mouse -> `.beginListening`.
/// - Pressing any other key, modifier, or mouse button while holding invalidates the hold (`dirty = true`)
///   so Option combos (`⌥C`, `⌥Click`, etc.) pass through cleanly without triggering voice.
/// - Releasing after confirmation -> `.endListening`.
/// - Active-state (`listening` / `busy` / `confirming`) `Esc` is intercepted and swallowed.
/// - Confirming-state `Return`/`Enter` (unmodified) is intercepted and swallowed.
public struct RightOptionStateMachine: Sendable, Equatable {
    public static let rightOptionKeyCode: UInt16 = 61       // kVK_RightOption
    public static let leftOptionKeyCode: UInt16 = 58        // kVK_Option
    public static let rightCommandKeyCode: UInt16 = 54      // kVK_RightCommand (JIS fallback)
    public static let leftCommandKeyCode: UInt16 = 55       // kVK_Command
    public static let escapeKeyCode: UInt16 = 53            // kVK_Escape
    public static let returnKeyCode: UInt16 = 36            // kVK_Return
    public static let keypadEnterKeyCode: UInt16 = 76       // kVK_ANSI_KeypadEnter

    public static let rightOptionDeviceFlag: UInt64 = 0x0000_0040   // NX_DEVICERALTKEYMASK
    public static let leftOptionDeviceFlag: UInt64 = 0x0000_0020    // NX_DEVICELALTKEYMASK
    public static let rightCommandDeviceFlag: UInt64 = 0x0000_0010  // NX_DEVICERCMDKEYMASK
    public static let leftCommandDeviceFlag: UInt64 = 0x0000_0008   // NX_DEVICELCMDKEYMASK

    public static let defaultHoldConfirmNanoseconds: UInt64 = 180_000_000 // 180 ms
    public static let defaultTapDebounceNanoseconds: UInt64 = 250_000_000 // 250 ms
    public static let defaultMaxTapHoldNanoseconds: UInt64 = 400_000_000 // 400 ms
    public static let fallbackKeyCodeDefaultsKey = "aeroclick.fallbackPTTKeyCode"

    private let mode: VoiceTriggerMode
    public let triggerKeyCode: UInt16
    public let tapDebounceNanoseconds: UInt64
    public let maxTapHoldNanoseconds: UInt64
    public private(set) var activity: TriggerPipelineActivity = .idle
    public private(set) var isHoldingTrigger = false
    public private(set) var isHoldDirty = false
    public private(set) var isHoldConfirmedListening = false
    public private(set) var activeHoldToken: UInt64 = 0
    public private(set) var pressedAtNanoseconds: UInt64?
    private var lastTapEmittedUptimeNanoseconds: UInt64?
    private var downKeys: Set<UInt16> = []
    private var heldConfirmations: Set<UInt16> = []

    public init(
        triggerKeyCode: UInt16 = RightOptionStateMachine.rightOptionKeyCode,
        mode: VoiceTriggerMode = .pushToTalk,
        tapDebounceNanoseconds: UInt64 = RightOptionStateMachine.defaultTapDebounceNanoseconds,
        maxTapHoldNanoseconds: UInt64 = RightOptionStateMachine.defaultMaxTapHoldNanoseconds
    ) {
        self.mode = mode
        self.triggerKeyCode = triggerKeyCode
        self.tapDebounceNanoseconds = tapDebounceNanoseconds
        self.maxTapHoldNanoseconds = maxTapHoldNanoseconds
    }

    public static func resolvedTriggerKeyCode(defaults: UserDefaults = .standard) -> UInt16 {
        let configured = defaults.integer(forKey: fallbackKeyCodeDefaultsKey)
        if configured == Int(rightCommandKeyCode) {
            return rightCommandKeyCode
        }
        return rightOptionKeyCode
    }

    public var displayShortcut: String {
        triggerKeyCode == Self.rightCommandKeyCode ? "右 ⌘" : "右 ⌥"
    }

    mutating func clearHeldConfirmations() { heldConfirmations.removeAll() }

    public mutating func setActivity(_ newActivity: TriggerPipelineActivity) {
        activity = newActivity
        if newActivity == .busy || newActivity == .confirming {
            pressedAtNanoseconds = nil
        }
        if newActivity == .idle { clearHeldConfirmations() }
        if newActivity == .idle && !isHoldingTrigger {
            isHoldConfirmedListening = false
        }
    }

    public mutating func handleFlagsChanged(
        keyCode: UInt16,
        rawFlags: UInt64,
        uptimeNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> RightOptionTransition {
        let targetDown = isTriggerModifierDown(keyCode: keyCode, rawFlags: rawFlags)
        let otherModDown = hasDisallowedOtherModifier(keyCode: keyCode, rawFlags: rawFlags)
        let triggerGroupFlag: UInt64 = (triggerKeyCode == Self.rightCommandKeyCode)
            ? CGEventFlags.maskCommand.rawValue
            : CGEventFlags.maskAlternate.rawValue

        if isHoldingTrigger && otherModDown && (rawFlags & triggerGroupFlag) != 0 {
            return invalidateCurrentHold()
        }

        if targetDown {
            // In tap-to-talk mode, ignore Right Option presses while busy or waiting for confirmation.
            if mode == .tapToTalk && (activity == .busy || activity == .confirming) {
                return .passthrough
            }
            // Releasing another modifier must not turn a chord into a fresh tap.
            if mode == .tapToTalk && !isHoldingTrigger && keyCode != triggerKeyCode { return .passthrough }
            if otherModDown {
                if isHoldingTrigger {
                    return invalidateCurrentHold()
                }
                return .passthrough
            }

            if !isHoldingTrigger {
                isHoldingTrigger = true
                let dirty = mode == .tapToTalk && !downKeys.isEmpty
                isHoldDirty = dirty
                pressedAtNanoseconds = (mode == .tapToTalk && !dirty) ? uptimeNanoseconds : nil
                isHoldConfirmedListening = false
                activeHoldToken &+= 1
                return RightOptionTransition(
                    shouldSwallow: false,
                    scheduleHoldTimerToken: mode == .pushToTalk ? activeHoldToken : nil,
                    cancelHoldTimer: false,
                    emittedEvent: nil
                )
            }

            return .passthrough
        }

        // Trigger modifier is no longer down (or another modifier changed while not holding).
        guard isHoldingTrigger else {
            return .passthrough
        }

        let wasConfirmed = isHoldConfirmedListening
        let wasDirty = isHoldDirty
        let pressedAt = pressedAtNanoseconds
        isHoldingTrigger = false
        isHoldDirty = false
        isHoldConfirmedListening = false
        pressedAtNanoseconds = nil
        activeHoldToken &+= 1

        if mode == .tapToTalk, !wasDirty, !otherModDown, keyCode == triggerKeyCode {
            guard activity == .idle || activity == .listening, let pressedAt else {
                return .passthrough
            }
            let held = uptimeNanoseconds >= pressedAt ? uptimeNanoseconds - pressedAt : 0
            guard held <= maxTapHoldNanoseconds else {
                return .passthrough
            }
            if let last = lastTapEmittedUptimeNanoseconds,
               uptimeNanoseconds >= last,
               uptimeNanoseconds - last < tapDebounceNanoseconds
            {
                return .passthrough
            }
            lastTapEmittedUptimeNanoseconds = uptimeNanoseconds
            return RightOptionTransition(emittedEvent: activity == .listening ? .endListening : .beginListening)
        }

        if wasConfirmed && !wasDirty {
            return RightOptionTransition(
                shouldSwallow: false,
                scheduleHoldTimerToken: nil,
                cancelHoldTimer: true,
                emittedEvent: .endListening
            )
        }

        return RightOptionTransition(
            shouldSwallow: false,
            scheduleHoldTimerToken: nil,
            cancelHoldTimer: true,
            emittedEvent: nil
        )
    }

    public mutating func handleHoldTimerFired(token: UInt64) -> RightOptionTransition {
        guard mode == .pushToTalk, token == activeHoldToken, isHoldingTrigger, !isHoldDirty, !isHoldConfirmedListening else {
            return .passthrough
        }
        isHoldConfirmedListening = true
        return RightOptionTransition(
            shouldSwallow: false,
            scheduleHoldTimerToken: nil,
            cancelHoldTimer: false,
            emittedEvent: .beginListening
        )
    }

    public mutating func handleKeyDown(keyCode: UInt16, rawFlags: UInt64) -> RightOptionTransition {
        handleKeyDown(keyCode: keyCode, rawFlags: rawFlags, isRepeat: false)
    }

    mutating func handleKeyDown(keyCode: UInt16, rawFlags: UInt64, isRepeat: Bool) -> RightOptionTransition {
        if mode == .tapToTalk { downKeys.insert(keyCode) }
        // Active-state Escape interception takes priority and swallows Escape.
        if keyCode == Self.escapeKeyCode {
            clearHeldConfirmations()
            let isActive = (activity != .idle) || isHoldConfirmedListening
            if isActive {
                if isHoldingTrigger {
                    isHoldDirty = true
                    isHoldConfirmedListening = false
                    pressedAtNanoseconds = nil
                    activeHoldToken &+= 1
                }
                return RightOptionTransition(
                    shouldSwallow: true,
                    scheduleHoldTimerToken: nil,
                    cancelHoldTimer: true,
                    emittedEvent: .escapePressed
                )
            }
            if isHoldingTrigger {
                return invalidateCurrentHold()
            }
            return .passthrough
        }

        // Confirming-state unmodified Return / Keypad Enter interception.
        if keyCode == Self.returnKeyCode || keyCode == Self.keypadEnterKeyCode {
            let modifierMask: UInt64 =
                CGEventFlags.maskCommand.rawValue
                | CGEventFlags.maskAlternate.rawValue
                | CGEventFlags.maskControl.rawValue
                | CGEventFlags.maskShift.rawValue
            let hasModifiers = (rawFlags & modifierMask) != 0
            if !hasModifiers && heldConfirmations.contains(keyCode) {
                if isHoldingTrigger { pressedAtNanoseconds = nil }
                return .swallowed
            }
            if activity == .confirming && !hasModifiers && !isHoldingTrigger {
                guard !isRepeat else { return .swallowed }
                heldConfirmations.insert(keyCode)
                return RightOptionTransition(
                    shouldSwallow: true,
                    scheduleHoldTimerToken: nil,
                    cancelHoldTimer: false,
                    emittedEvent: .returnPressed
                )
            }
        }

        // Any non-Escape key pressed while holding Right Option invalidates the PTT hold (combo key).
        if isHoldingTrigger {
            return invalidateCurrentHold()
        }

        return .passthrough
    }

    mutating func handleKeyUp(keyCode: UInt16) -> RightOptionTransition {
        downKeys.remove(keyCode)
        return heldConfirmations.remove(keyCode) == nil ? .passthrough : .swallowed
    }

    public mutating func handleMouseDown() -> RightOptionTransition {
        guard isHoldingTrigger else {
            return .passthrough
        }
        return invalidateCurrentHold()
    }

    private mutating func invalidateCurrentHold() -> RightOptionTransition {
        clearHeldConfirmations()
        let wasConfirmed = isHoldConfirmedListening
        isHoldDirty = true
        isHoldConfirmedListening = false
        pressedAtNanoseconds = nil
        activeHoldToken &+= 1
        return RightOptionTransition(
            shouldSwallow: false,
            scheduleHoldTimerToken: nil,
            cancelHoldTimer: true,
            emittedEvent: wasConfirmed ? .cancelHold : nil
        )
    }

    private func isTriggerModifierDown(keyCode: UInt16, rawFlags: UInt64) -> Bool {
        if triggerKeyCode == Self.rightCommandKeyCode {
            let cmdDown = (rawFlags & CGEventFlags.maskCommand.rawValue) != 0
            guard cmdDown else { return false }
            let rightFlag = (rawFlags & Self.rightCommandDeviceFlag) != 0
            let leftFlag = (rawFlags & Self.leftCommandDeviceFlag) != 0
            if rightFlag { return true }
            if keyCode == Self.leftCommandKeyCode || leftFlag { return false }
            return keyCode == Self.rightCommandKeyCode || isHoldingTrigger
        }

        // Default: Right Option (keyCode == 61 or device bit 0x40; tolerates virtual keyboards like Karabiner).
        let optionDown = (rawFlags & CGEventFlags.maskAlternate.rawValue) != 0
        guard optionDown else { return false }
        let rightFlag = (rawFlags & Self.rightOptionDeviceFlag) != 0
        let leftFlag = (rawFlags & Self.leftOptionDeviceFlag) != 0
        if rightFlag { return true }
        if keyCode == Self.leftOptionKeyCode || leftFlag { return false }
        return keyCode == Self.rightOptionKeyCode || isHoldingTrigger
    }

    private func hasDisallowedOtherModifier(keyCode: UInt16, rawFlags: UInt64) -> Bool {
        if triggerKeyCode == Self.rightCommandKeyCode {
            let otherMask: UInt64 =
                CGEventFlags.maskAlternate.rawValue
                | CGEventFlags.maskControl.rawValue
                | CGEventFlags.maskShift.rawValue
            let leftCmdPressed = (rawFlags & Self.leftCommandDeviceFlag) != 0 || keyCode == Self.leftCommandKeyCode
            return (rawFlags & otherMask) != 0 || leftCmdPressed
        }

        let otherMask: UInt64 =
            CGEventFlags.maskCommand.rawValue
            | CGEventFlags.maskControl.rawValue
            | CGEventFlags.maskShift.rawValue
        let leftOptionPressed = (rawFlags & Self.leftOptionDeviceFlag) != 0 || keyCode == Self.leftOptionKeyCode
        return (rawFlags & otherMask) != 0 || leftOptionPressed
    }
}

public enum RightOptionTapStatus: Sendable, Equatable {
    case stopped
    case running
    case failedToCreateTap
}

/// Single dedicated background-thread `.defaultTap` controller implementing:
/// - Right Option press-and-hold PTT + combo-key invalidation
/// - Active-state `Esc` interception (swallowed)
/// - Confirming-state `Return` interception (swallowed)
/// Uses zero Carbon `RegisterEventHotKey` APIs and never blocks the main thread on shutdown.
public final class RightOptionEventTapController: @unchecked Sendable {
    private struct LockedState: @unchecked Sendable {
        var stateMachine: RightOptionStateMachine
        var status: RightOptionTapStatus = .stopped
        var eventTap: CFMachPort?
        var runLoop: CFRunLoop?
        var pendingTimer: DispatchWorkItem?
    }

    private struct UncheckedBox<T>: @unchecked Sendable {
        let value: T
    }

    private let lock: OSAllocatedUnfairLock<LockedState>
    private let timerQueue = DispatchQueue(label: "com.local.aeroclick.right-option.timer", qos: .userInteractive)
    private let holdConfirmNanoseconds: UInt64
    private let onEvent: @Sendable (RightOptionTriggerEvent) -> Void
    private var tapThread: Thread?
    private var screenLockObserver: NSObjectProtocol?

    public let displayShortcut: String

    public init(
        triggerKeyCode: UInt16 = RightOptionStateMachine.resolvedTriggerKeyCode(),
        mode: VoiceTriggerMode = .pushToTalk,
        holdConfirmNanoseconds: UInt64 = RightOptionStateMachine.defaultHoldConfirmNanoseconds,
        onEvent: @escaping @Sendable (RightOptionTriggerEvent) -> Void
    ) {
        let machine = RightOptionStateMachine(triggerKeyCode: triggerKeyCode, mode: mode)
        self.displayShortcut = machine.displayShortcut
        self.holdConfirmNanoseconds = holdConfirmNanoseconds
        self.onEvent = onEvent
        self.lock = OSAllocatedUnfairLock(initialState: LockedState(stateMachine: machine))
        screenLockObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: nil
        ) { [weak self] _ in
            self?.lock.withLock { $0.stateMachine.clearHeldConfirmations() }
        }
    }

    deinit {
        if let screenLockObserver { DistributedNotificationCenter.default().removeObserver(screenLockObserver) }
    }

    public var status: RightOptionTapStatus {
        lock.withLock { $0.status }
    }

    public static func isSecureEventInputActive() -> Bool {
        IsSecureEventInputEnabled()
    }

    public func updatePipelineActivity(_ activity: TriggerPipelineActivity) {
        lock.withLock { state in
            state.stateMachine.setActivity(activity)
        }
    }

    /// Starts the single background `.defaultTap` thread. Returns `true` if the tap was created on the thread.
    @discardableResult
    public func start() -> Bool {
        let alreadyRunning = lock.withLock { $0.status == .running }
        if alreadyRunning {
            return true
        }

        let ready = DispatchSemaphore(value: 0)
        let creationResult = OSAllocatedUnfairLock(initialState: false)

        let thread = Thread { [weak self] in
            guard let self else {
                ready.signal()
                return
            }
            self.runEventTapLoop(ready: ready, creationResult: creationResult)
        }
        thread.name = "com.local.aeroclick.event-tap"
        thread.qualityOfService = .userInteractive
        self.tapThread = thread
        thread.start()

        _ = ready.wait(timeout: .now() + .seconds(2))
        return creationResult.withLock { $0 }
    }

    /// Disables the tap and stops the background CFRunLoop without blocking on thread join.
    public func stop() {
        let handles = lock.withLockUnchecked { state -> (CFMachPort?, CFRunLoop?, DispatchWorkItem?) in
            let t = state.eventTap
            let rl = state.runLoop
            let timer = state.pendingTimer
            state.eventTap = nil
            state.runLoop = nil
            state.pendingTimer = nil
            state.stateMachine.clearHeldConfirmations()
            state.status = .stopped
            return (t, rl, timer)
        }

        handles.2?.cancel()
        if let tap = handles.0 {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let runLoop = handles.1 {
            CFRunLoopStop(runLoop)
        }
        tapThread = nil
    }

    private func runEventTapLoop(
        ready: DispatchSemaphore,
        creationResult: OSAllocatedUnfairLock<Bool>
    ) {
        let mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue)
            | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.rightMouseDown.rawValue)
            | (1 << CGEventType.otherMouseDown.rawValue)
            | (1 << CGEventType.scrollWheel.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
                guard let refcon else {
                    return Unmanaged.passUnretained(event)
                }
                let controller = Unmanaged<RightOptionEventTapController>.fromOpaque(refcon).takeUnretainedValue()
                return controller.handleTapCallback(type: type, event: event)
            },
            userInfo: userInfo
        ) else {
            lock.withLock { $0.status = .failedToCreateTap }
            AeroLogger.trigger.error("Failed to create Right Option .defaultTap (check Accessibility / Input Monitoring permissions)")
            creationResult.withLock { $0 = false }
            ready.signal()
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        let currentRunLoop = CFRunLoopGetCurrent()
        CFRunLoopAddSource(currentRunLoop, source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        let tapBox = UncheckedBox(value: tap)
        let rlBox = UncheckedBox(value: currentRunLoop)
        lock.withLock { state in
            state.eventTap = tapBox.value
            state.runLoop = rlBox.value
            state.status = .running
        }
        AeroLogger.trigger.info("Right Option .defaultTap started on dedicated background thread")
        creationResult.withLock { $0 = true }
        ready.signal()

        CFRunLoopRun()

        // Clean up runloop source & mach port on exit
        if let source {
            CFRunLoopRemoveSource(currentRunLoop, source, .commonModes)
        }
        CFMachPortInvalidate(tap)
    }

    private func handleTapCallback(
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let tap = lock.withLockUnchecked { $0.eventTap }
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            AeroLogger.trigger.warning("Re-enabled Right Option event tap after system disable (\(type.rawValue, privacy: .public))")
            return Unmanaged.passUnretained(event)
        }

        if (type == .keyDown || type == .keyUp) &&
            event.getIntegerValueField(.eventSourceUserData) == CGEventInputDriver.eventMarker {
            return Unmanaged.passUnretained(event)
        }
        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let rawFlags = event.flags.rawValue
        let isRepeat = type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0

        let mouseHeld = type == .flagsChanged && [.left, .right, .center].contains { (button: CGMouseButton) in
            CGEventSource.buttonState(.combinedSessionState, button: button)
        }
        let (transition, timerToCancel): (RightOptionTransition, DispatchWorkItem?) = lock.withLockUnchecked { state in
            let next: RightOptionTransition
            switch type {
            case .flagsChanged:
                let nowNs = DispatchTime.now().uptimeNanoseconds
                let change = state.stateMachine.handleFlagsChanged(
                    keyCode: keyCode,
                    rawFlags: rawFlags,
                    uptimeNanoseconds: nowNs
                )
                next = mouseHeld && state.stateMachine.isHoldingTrigger ? state.stateMachine.handleMouseDown() : change
            case .keyDown:
                next = state.stateMachine.handleKeyDown(keyCode: keyCode, rawFlags: rawFlags, isRepeat: isRepeat)
            case .keyUp:
                next = state.stateMachine.handleKeyUp(keyCode: keyCode)
            case .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel:
                next = state.stateMachine.handleMouseDown()
            default:
                next = .passthrough
            }

            var cancelledTimer: DispatchWorkItem?
            if next.cancelHoldTimer || next.scheduleHoldTimerToken != nil {
                cancelledTimer = state.pendingTimer
                state.pendingTimer = nil
            }
            return (next, cancelledTimer)
        }

        // Execute all side effects strictly outside OSAllocatedUnfairLock.
        timerToCancel?.cancel()

        if let token = transition.scheduleHoldTimerToken {
            scheduleHoldConfirmationTimer(token: token)
        }

        if let emitted = transition.emittedEvent {
            onEvent(emitted)
        }

        return transition.shouldSwallow ? nil : Unmanaged.passUnretained(event)
    }

    private func scheduleHoldConfirmationTimer(token: UInt64) {
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let emitted: RightOptionTriggerEvent? = self.lock.withLock { state in
                let transition = state.stateMachine.handleHoldTimerFired(token: token)
                if state.stateMachine.activeHoldToken == token {
                    state.pendingTimer = nil
                }
                return transition.emittedEvent
            }
            if let emitted {
                self.onEvent(emitted)
            }
        }

        let itemBox = UncheckedBox(value: item)
        let shouldSchedule = lock.withLock { state -> Bool in
            guard state.stateMachine.activeHoldToken == token,
                  state.stateMachine.isHoldingTrigger,
                  !state.stateMachine.isHoldDirty
            else {
                return false
            }
            state.pendingTimer = itemBox.value
            return true
        }

        if shouldSchedule {
            let delayMs = Int(holdConfirmNanoseconds / 1_000_000)
            timerQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: item)
        }
    }
}
