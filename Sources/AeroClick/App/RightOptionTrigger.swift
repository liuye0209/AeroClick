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
    case enableContinuous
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

/// Tap starts immediately. A chord cancels the provisional capture. Only push-to-talk uses a timer.
public struct RightOptionStateMachine: Sendable, Equatable {
    public static let rightOptionKeyCode: UInt16 = 61       // kVK_RightOption
    public static let leftOptionKeyCode: UInt16 = 58        // kVK_Option
    public static let escapeKeyCode: UInt16 = 53            // kVK_Escape
    public static let returnKeyCode: UInt16 = 36            // kVK_Return
    public static let keypadEnterKeyCode: UInt16 = 76       // kVK_ANSI_KeypadEnter

    public static let rightOptionDeviceFlag: UInt64 = 0x0000_0040   // NX_DEVICERALTKEYMASK
    public static let leftOptionDeviceFlag: UInt64 = 0x0000_0020    // NX_DEVICELALTKEYMASK
    public static let defaultHoldConfirmNanoseconds: UInt64 = 180_000_000 // 180 ms
    private let mode: VoiceTriggerMode
    public let displayShortcut = "右 ⌥"
    public private(set) var activity: TriggerPipelineActivity = .idle
    public private(set) var isHoldingTrigger = false
    public private(set) var isHoldDirty = false
    public private(set) var isHoldConfirmedListening = false
    public private(set) var activeHoldToken: UInt64 = 0
    private var firstPress: UInt64?
    private var doubleTap = false
    private var continuous = false
    private var downKeys: Set<UInt16> = []

    public init(mode: VoiceTriggerMode = .pushToTalk) { self.mode = mode }

    public mutating func setActivity(_ newActivity: TriggerPipelineActivity) {
        activity = newActivity
        if activity != .listening { firstPress = nil }
        if activity == .idle { continuous = false }
    }

    public mutating func handleFlagsChanged(
        keyCode: UInt16, rawFlags: UInt64, uptimeNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> RightOptionTransition {
        guard keyCode == Self.rightOptionKeyCode else {
            return isHoldingTrigger ? invalidateCurrentHold() : .passthrough
        }
        let other = CGEventFlags([.maskCommand, .maskShift, .maskControl, .maskSecondaryFn]).rawValue | Self.leftOptionDeviceFlag
        let down = rawFlags & Self.rightOptionDeviceFlag != 0 ||
            (rawFlags & CGEventFlags.maskAlternate.rawValue != 0 && rawFlags & Self.leftOptionDeviceFlag == 0)
        if down {
            guard !isHoldingTrigger else { return .passthrough }
            isHoldingTrigger = true
            isHoldDirty = !downKeys.isEmpty || rawFlags & other != 0
            activeHoldToken &+= 1
            if mode == .tapToTalk && !isHoldDirty {
                // The audio engine may still be starting when the second press arrives.
                doubleTap = firstPress.map { uptimeNanoseconds &- $0 <= 350_000_000 } ?? false
                if activity == .idle && !doubleTap {
                    firstPress = uptimeNanoseconds
                    isHoldConfirmedListening = true
                    return RightOptionTransition(emittedEvent: .beginListening)
                }
                firstPress = nil
            }
            return RightOptionTransition(scheduleHoldTimerToken: mode == .pushToTalk && !isHoldDirty ? activeHoldToken : nil)
        }
        guard isHoldingTrigger else { return .passthrough }
        defer {
            isHoldingTrigger = false
            isHoldDirty = false
            isHoldConfirmedListening = false
        }
        if mode == .pushToTalk {
            return RightOptionTransition(cancelHoldTimer: true, emittedEvent: isHoldConfirmedListening ? .endListening : nil)
        }
        guard !isHoldDirty, rawFlags & other == 0, !isHoldConfirmedListening else { return .passthrough }
        if doubleTap && (activity == .listening || activity == .idle) {
            continuous = true
            return RightOptionTransition(emittedEvent: .enableContinuous)
        }
        guard activity == .listening || continuous else { return .passthrough }
        continuous = false
        return RightOptionTransition(emittedEvent: .endListening)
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
        if keyCode == Self.escapeKeyCode && (activity != .idle || isHoldConfirmedListening) {
            if isHoldingTrigger { _ = invalidateCurrentHold() }
            return RightOptionTransition(shouldSwallow: true, cancelHoldTimer: true, emittedEvent: .escapePressed)
        }
        let modifiers = CGEventFlags([.maskCommand, .maskAlternate, .maskControl, .maskShift]).rawValue
        if activity == .confirming && !isHoldingTrigger && rawFlags & modifiers == 0 &&
            (keyCode == Self.returnKeyCode || keyCode == Self.keypadEnterKeyCode) {
            return isRepeat ? .swallowed : RightOptionTransition(shouldSwallow: true, emittedEvent: .returnPressed)
        }
        downKeys.insert(keyCode)
        return isHoldingTrigger ? invalidateCurrentHold() : .passthrough
    }

    mutating func handleKeyUp(keyCode: UInt16) -> RightOptionTransition {
        downKeys.remove(keyCode)
        return .passthrough
    }

    private mutating func invalidateCurrentHold() -> RightOptionTransition {
        firstPress = nil
        let listening = isHoldConfirmedListening
        isHoldDirty = true
        isHoldConfirmedListening = false
        return RightOptionTransition(cancelHoldTimer: true, emittedEvent: listening ? .cancelHold : nil)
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

    public let displayShortcut: String

    public init(
        mode: VoiceTriggerMode = .pushToTalk,
        holdConfirmNanoseconds: UInt64 = RightOptionStateMachine.defaultHoldConfirmNanoseconds,
        onEvent: @escaping @Sendable (RightOptionTriggerEvent) -> Void
    ) {
        let machine = RightOptionStateMachine(mode: mode)
        self.displayShortcut = machine.displayShortcut
        self.holdConfirmNanoseconds = holdConfirmNanoseconds
        self.onEvent = onEvent
        self.lock = OSAllocatedUnfairLock(initialState: LockedState(stateMachine: machine))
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

        let (transition, timerToCancel): (RightOptionTransition, DispatchWorkItem?) = lock.withLockUnchecked { state in
            let next: RightOptionTransition
            switch type {
            case .flagsChanged:
                next = state.stateMachine.handleFlagsChanged(keyCode: keyCode, rawFlags: rawFlags, uptimeNanoseconds: event.timestamp)
            case .keyDown:
                next = state.stateMachine.handleKeyDown(keyCode: keyCode, rawFlags: rawFlags, isRepeat: isRepeat)
            case .keyUp:
                next = state.stateMachine.handleKeyUp(keyCode: keyCode)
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
