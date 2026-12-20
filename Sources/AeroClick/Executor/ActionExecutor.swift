import AppKit
import CoreGraphics
import Foundation

public enum MouseButton: String, Codable, Sendable, Equatable {
    case left
    case right
}

public enum KeyModifier: String, Codable, Sendable, Equatable {
    case command
    case shift
    case option
    case control
}

/// Semantic search-first and navigation shortcuts (e.g. `⌘F` to find contacts/content before scrolling).
public enum SystemShortcut: String, Codable, Sendable, Equatable {
    case find
    case spotlight
    case commandPalette
    case quickOpen
    case focusAddressBar
    case newTab
    case copy
    case paste
    case selectAll
    case undo
    case escape

    public var keyBinding: (key: String, modifiers: [KeyModifier]) {
        switch self {
        case .find: ("f", [.command])
        case .spotlight: ("space", [.command])
        case .commandPalette: ("p", [.shift, .command])
        case .quickOpen: ("p", [.command])
        case .focusAddressBar: ("l", [.command])
        case .newTab: ("t", [.command])
        case .copy: ("c", [.command])
        case .paste: ("v", [.command])
        case .selectAll: ("a", [.command])
        case .undo: ("z", [.command])
        case .escape: ("escape", [])
        }
    }
}

public enum ScrollDirection: String, Codable, Sendable, Equatable {
    case down
    case up
    case left
    case right
}

/// Lightweight perceptual hash probe used by `scrollStep` to verify whether scrolling changed the screen.
public protocol ScreenHashProbe: Sendable {
    func captureCurrentFrameHash() async throws -> UInt64?
}

/// Production `ScreenHashProbe` backed by single-active-window `ScreenCapturer` + `ImageHasher.dHash`.
public struct ActiveWindowHashProbe: ScreenHashProbe {
    private let excludingWindowID: CGWindowID
    private let display: DisplayBounds

    public init(excludingWindowID: CGWindowID, display: DisplayBounds) {
        self.excludingWindowID = excludingWindowID
        self.display = display
    }

    public func captureCurrentFrameHash() async throws -> UInt64? {
        let capture = try await ScreenCapturer.captureActiveWindowROI(
            excludingWindowID: excludingWindowID,
            display: display,
            previousHash: nil
        )
        return capture.dHash
    }
}

/// Single-frame local Vision OCR scan output used by `scrollUntilText` (zero LLM calls).
public struct LocalOCRScanSnapshot: Sendable, Equatable {
    public let elementMap: SoMElementMap
    public let frameHash: UInt64?
    public let ocrElapsedMilliseconds: Double

    public init(
        elementMap: SoMElementMap,
        frameHash: UInt64?,
        ocrElapsedMilliseconds: Double
    ) {
        self.elementMap = elementMap
        self.frameHash = frameHash
        self.ocrElapsedMilliseconds = ocrElapsedMilliseconds
    }
}

/// Injectable local Vision OCR scanner used by `ActionExecutor.scrollUntilText`.
public protocol LocalOCRScanner: Sendable {
    func scanActiveWindowOCR() async throws -> LocalOCRScanSnapshot
}

/// Production `LocalOCRScanner` backed by single-frame `ScreenCaptureKit` + Apple Vision `.accurate` OCR.
/// Immediately releases `CGImage` buffers inside `autoreleasepool` after each scroll step.
public struct ActiveWindowLocalOCRScanner: LocalOCRScanner {
    private let excludingWindowID: CGWindowID
    private let display: DisplayBounds
    private let policy: PerceptionCompilerPolicy

    public init(
        excludingWindowID: CGWindowID,
        display: DisplayBounds,
        policy: PerceptionCompilerPolicy = .default
    ) {
        self.excludingWindowID = excludingWindowID
        self.display = display
        self.policy = policy
    }

    public func scanActiveWindowOCR() async throws -> LocalOCRScanSnapshot {
        let scan = try await VisionOCR.recognizeActiveWindow(
            excludingWindowID: excludingWindowID,
            display: display,
            computeFrameHash: true
        )
        let elementMap = PerceptionCompiler.compileOCRScan(
            ocrResult: scan.ocrResult,
            windowAXFrame: scan.windowAXFrame,
            display: display,
            policy: policy
        )
        return LocalOCRScanSnapshot(
            elementMap: elementMap,
            frameHash: scan.frameHash,
            ocrElapsedMilliseconds: scan.ocrResult.elapsedMilliseconds
        )
    }
}

public enum ScrollStopReason: String, Sendable, Equatable {
    case reachedMaxSteps
    case noVisualChange
    case scannerUnavailable
    case downgradedGuideOnly
    case cancelled
    case userMouseMoved
}

public enum ScrollUntilTextOutcome: Sendable, Equatable {
    case found(element: SoMElement, stepsPerformed: Int, updatedElementMap: SoMElementMap)
    case notFound(stepsPerformed: Int, stoppedReason: ScrollStopReason, updatedElementMap: SoMElementMap)
}

public enum ActionExecutionError: Error, Sendable, Equatable {
    case unsupportedKey(String)
    case eventCreationFailed(String)
    case elementNotFound(Int)
    case invalidURL(String)
    case appLaunchFailed(String)
    case safeModeActive(AeroErrorCode)
}

/// Injectable macOS application & URL launcher backed by `NSWorkspace`.
public protocol WorkspaceAppLaunching: Sendable {
    @discardableResult
    func openApp(nameOrBundleId: String) throws -> String
    func openURL(_ url: URL) throws
    func canResolveApp(nameOrBundleId: String) -> Bool
}

public extension WorkspaceAppLaunching {
    func canResolveApp(nameOrBundleId: String) -> Bool {
        true
    }
}

/// Production `NSWorkspace` launcher with Chinese/English alias resolution.
public struct NSWorkspaceAppLauncher: WorkspaceAppLaunching {
    private enum ResolvedAppTarget {
        case running(NSRunningApplication, displayName: String)
        case bundleURL(URL, displayName: String)
    }

    public init() {}

    public func canResolveApp(nameOrBundleId: String) -> Bool {
        Self.resolveTarget(for: nameOrBundleId) != nil
    }

    @discardableResult
    public func openApp(nameOrBundleId: String) throws -> String {
        guard let target = Self.resolveTarget(for: nameOrBundleId) else {
            throw ActionExecutionError.appLaunchFailed(nameOrBundleId)
        }

        let workspace = NSWorkspace.shared
        switch target {
        case let .running(running, displayName):
            running.unhide()
            running.activate(options: [.activateAllWindows])
            if let url = running.bundleURL {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                workspace.openApplication(at: url, configuration: config, completionHandler: nil)
            }
            return displayName
        case let .bundleURL(appURL, displayName):
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            workspace.openApplication(at: appURL, configuration: config, completionHandler: nil)
            return displayName
        }
    }

    private static func resolveTarget(for nameOrBundleId: String) -> ResolvedAppTarget? {
        let resolution = AppAliasResolver.resolve(nameOrBundleId)
        guard !resolution.bundleIdentifiers.isEmpty || !resolution.appNames.isEmpty else {
            return nil
        }

        let workspace = NSWorkspace.shared
        let runningApps = workspace.runningApplications

        for bundleID in resolution.bundleIdentifiers {
            if let running = runningApps.first(where: { $0.bundleIdentifier?.caseInsensitiveCompare(bundleID) == .orderedSame }) {
                return .running(running, displayName: resolution.displayName)
            }
            if let appURL = workspace.urlForApplication(withBundleIdentifier: bundleID) {
                return .bundleURL(appURL, displayName: resolution.displayName)
            }
        }

        guard resolution.bundleIdentifiers.isEmpty else { return nil }
        for appName in resolution.appNames {
            if let running = runningApps.first(where: {
                $0.localizedName?.caseInsensitiveCompare(appName) == .orderedSame
            }) {
                return .running(running, displayName: resolution.displayName)
            }
            if let appURL = Self.findApplicationURL(named: appName) {
                return .bundleURL(appURL, displayName: resolution.displayName)
            }
        }

        return nil
    }

    public func openURL(_ url: URL) throws {
        guard NSWorkspace.shared.open(url) else {
            throw ActionExecutionError.invalidURL(url.absoluteString)
        }
    }

    private static func findApplicationURL(named appName: String) -> URL? {
        let fileName = appName.hasSuffix(".app") ? appName : "\(appName).app"
        let homeApps = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
        let searchRoots = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications/Utilities", isDirectory: true),
            URL(fileURLWithPath: "/System/Library/CoreServices", isDirectory: true),
            homeApps,
        ]
        for root in searchRoots {
            let candidate = root.appendingPathComponent(fileName, isDirectory: true)
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }
}

/// Lightweight local expectation verified after executing an action batch or recipe (0 LLM tokens).
public enum ActionExpectation: Codable, Sendable, Equatable {
    case frontmostApp(bundleIdentifierOrName: String)
    case windowTitleContains(String)
    case ocrContains(String)
}

public struct ForegroundAppInfoSnapshot: Sendable, Equatable {
    public let bundleIdentifier: String?
    public let appName: String
    public let windowTitle: String?
    public let windowID: CGWindowID?

    public init(bundleIdentifier: String?, appName: String, windowTitle: String?, windowID: CGWindowID? = nil) {
        self.windowID = windowID
        self.bundleIdentifier = bundleIdentifier
        self.appName = appName
        self.windowTitle = windowTitle
    }
}

public protocol ForegroundAppProbing: Sendable {
    func currentForegroundApp() async -> ForegroundAppInfoSnapshot?
}

public struct LiveForegroundAppProbe: ForegroundAppProbing {
    public init() {}

    public func currentForegroundApp() async -> ForegroundAppInfoSnapshot? {
        let frontApp = await MainActor.run { () -> (String?, String, CGWindowID?)? in
            guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
            return (app.bundleIdentifier, app.localizedName ?? "Unknown", ForegroundWindow.id(pid: app.processIdentifier))
        }
        guard let frontApp else { return nil }
        let raw = await AXTreeExtractor.captureFocusedWindowRawAsync(
            timeoutSeconds: AXTreeExtractor.defaultMessagingTimeoutSeconds
        )
        return ForegroundAppInfoSnapshot(
            bundleIdentifier: frontApp.0,
            appName: frontApp.1,
            windowTitle: raw?.windowTitle, windowID: frontApp.2
        )
    }
}

public struct ActionVerificationResult: Sendable, Equatable {
    public let passed: Bool
    public let failedExpectation: ActionExpectation?
    public let detail: String?
    public let perceptionError: AeroErrorCode?

    public static let ok = ActionVerificationResult(passed: true, failedExpectation: nil, detail: nil)

    public init(passed: Bool, failedExpectation: ActionExpectation?, detail: String?,
                perceptionError: AeroErrorCode? = nil) {
        self.passed = passed
        self.failedExpectation = failedExpectation
        self.detail = detail
        self.perceptionError = perceptionError
    }
}

/// Structured batch action schema executed by `ActionExecutor`.
public enum AssistantAction: Codable, Sendable, Equatable {
    case openApp(nameOrBundleId: String)
    case openURL(url: String)
    case appAdapter(AppAdapterCommand)
    case look(roi: NormalizedRect? = nil)
    case point(NormalizedPoint)
    case box(NormalizedRect, label: String? = nil)
    case arrow(from: NormalizedPoint, to: NormalizedPoint)
    case caption(text: String, anchor: NormalizedPoint? = nil)
    case clickElement(id: Int, button: MouseButton = .left, highRisk: Bool = false)
    case click(at: NormalizedPoint, button: MouseButton = .left, highRisk: Bool = false)
    case doubleClick(at: NormalizedPoint, highRisk: Bool = false)
    case clickAtPointer(button: MouseButton = .left, clickCount: Int = 1, highRisk: Bool = false)
    case typeText(String, highRisk: Bool = false)
    case hotkey(key: String, modifiers: [KeyModifier] = [], highRisk: Bool = false)
    case shortcut(SystemShortcut, query: String? = nil, submit: Bool = false, highRisk: Bool = false)
    case scroll(at: NormalizedPoint? = nil, deltaX: Int32 = 0, deltaY: Int32 = 0)
    case scrollStep(
        at: NormalizedPoint? = nil,
        direction: ScrollDirection = .down,
        viewportFraction: Double = 0.85,
        settleMilliseconds: Int = 350,
        hammingThreshold: Int = ImageHasher.defaultUnchangedThreshold
    )
    case scrollUntilText(
        query: String,
        direction: ScrollDirection = .down,
        at: NormalizedPoint? = nil,
        maxSteps: Int = 5,
        settleMilliseconds: Int = 220
    )
    case wait(milliseconds: Int)
}

/// On-demand global AX mouse cursor reader (zero background polling timer).
public protocol MouseLocationProviding: Sendable {
    @MainActor func currentMouseAXLocation() -> CGPoint?
}

/// Live macOS cursor position reader using `CGEvent(source: nil)?.location` (global AX coordinates).
public struct LiveMouseLocationProvider: MouseLocationProviding {
    public init() {}

    @MainActor
    public func currentMouseAXLocation() -> CGPoint? {
        CGEvent(source: nil)?.location
    }
}

public enum ActionBatchOutcome: Sendable, Equatable {
    case completed(executedCount: Int, downgradedCount: Int)
    case awaitingConfirmation(executedCount: Int, pendingActions: [AssistantAction], reason: String)
    case stoppedDueToNoVisualChange(executedCount: Int, remainingActions: [AssistantAction], dHash: UInt64)
    case pausedByUserMouseMovement(executedCount: Int, remainingActions: [AssistantAction], distancePoints: Double)
}

@MainActor
public protocol OverlayActionSink: AnyObject {
    func point(to localPoint: CGPoint, on display: DisplayBounds)
    func showBox(_ localRect: CGRect, label: String?)
    func showArrow(from start: CGPoint, to end: CGPoint)
    func showCaption(_ text: String, anchor: CGPoint, on display: DisplayBounds)
}

/// Default bridge from `ActionExecutor` to the live SwiftUI `OverlayState`.
@MainActor
public final class OverlayStateActionSink: OverlayActionSink {
    private let state: OverlayState

    public init(state: OverlayState) {
        self.state = state
    }

    public func point(to localPoint: CGPoint, on display: DisplayBounds) {
        let start = state.cursor?.currentPosition
            ?? CGPoint(x: display.frame.width * 0.5, y: display.frame.height * 0.5)
        state.flyCursor(from: start, to: localPoint)
    }

    public func showBox(_ localRect: CGRect, label: String?) {
        state.showBox(localRect, label: label)
    }

    public func showArrow(from start: CGPoint, to end: CGPoint) {
        state.showArrow(from: start, to: end)
    }

    public func showCaption(_ text: String, anchor: CGPoint, on display: DisplayBounds) {
        state.showSubtitle(text, anchor: anchor, display: display)
    }
}

public protocol SystemInputDriver: Sendable {
    func click(at axPoint: CGPoint, button: MouseButton) throws
    func doubleClick(at axPoint: CGPoint) throws
    func typeText(_ text: String) throws
    func hotkey(key: String, modifiers: [KeyModifier]) throws
    func scroll(at axPoint: CGPoint?, deltaX: Int32, deltaY: Int32) throws
    func sleep(milliseconds: Int) async
}

/// Production macOS `CGEvent` input driver supporting Unicode zh/en/ja text via `CGEventKeyboardSetUnicodeString`.
public struct CGEventInputDriver: SystemInputDriver {
    // The event tap must never treat a submitted shortcut as user confirmation.
    static let eventMarker: Int64 = 0x4165726F436C6963

    private let emit: @Sendable (CGEvent) -> Void

    public init() { emit = { $0.post(tap: .cghidEventTap) } }
    init(post: @escaping @Sendable (CGEvent) -> Void) { emit = post }

    private func post(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: Self.eventMarker)
        emit(event)
    }

    public func click(at axPoint: CGPoint, button: MouseButton) throws {
        let downType: CGEventType = (button == .left) ? .leftMouseDown : .rightMouseDown
        let upType: CGEventType = (button == .left) ? .leftMouseUp : .rightMouseUp
        let cgButton: CGMouseButton = (button == .left) ? .left : .right

        guard let down = CGEvent(
            mouseEventSource: nil,
            mouseType: downType,
            mouseCursorPosition: axPoint,
            mouseButton: cgButton
        ),
              let up = CGEvent(
                  mouseEventSource: nil,
                  mouseType: upType,
                  mouseCursorPosition: axPoint,
                  mouseButton: cgButton
              )
        else {
            throw ActionExecutionError.eventCreationFailed("click")
        }

        post(down)
        post(up)
    }

    public func doubleClick(at axPoint: CGPoint) throws {
        for clickState in Int64(1)...Int64(2) {
            guard let down = CGEvent(
                mouseEventSource: nil,
                mouseType: .leftMouseDown,
                mouseCursorPosition: axPoint,
                mouseButton: .left
            ),
                  let up = CGEvent(
                      mouseEventSource: nil,
                      mouseType: .leftMouseUp,
                      mouseCursorPosition: axPoint,
                      mouseButton: .left
                  )
            else {
                throw ActionExecutionError.eventCreationFailed("doubleClick")
            }
            down.setIntegerValueField(.mouseEventClickState, value: clickState)
            up.setIntegerValueField(.mouseEventClickState, value: clickState)
            post(down)
            post(up)
        }
    }

    public func typeText(_ text: String) throws {
        for chunk in Self.utf16Chunks(for: text) {
            guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)
            else {
                throw ActionExecutionError.eventCreationFailed("typeText")
            }
            chunk.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                down.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: base)
                up.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: base)
            }
            post(down)
            post(up)
        }
    }

    public func hotkey(key: String, modifiers: [KeyModifier]) throws {
        guard let code = Self.keyCode(for: key) else {
            throw ActionExecutionError.unsupportedKey(key)
        }

        var flags: CGEventFlags = []
        for modifier in modifiers {
            switch modifier {
            case .command: flags.insert(.maskCommand)
            case .shift: flags.insert(.maskShift)
            case .option: flags.insert(.maskAlternate)
            case .control: flags.insert(.maskControl)
            }
        }

        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
        else {
            throw ActionExecutionError.eventCreationFailed("hotkey")
        }
        down.flags = flags
        up.flags = flags
        post(down)
        post(up)
    }

    public func scroll(at axPoint: CGPoint?, deltaX: Int32, deltaY: Int32) throws {
        if let axPoint,
           let move = CGEvent(
               mouseEventSource: nil,
               mouseType: .mouseMoved,
               mouseCursorPosition: axPoint,
               mouseButton: .left
           )
        {
            post(move)
        }
        guard let scrollEvent = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: deltaY,
            wheel2: deltaX,
            wheel3: 0
        ) else {
            throw ActionExecutionError.eventCreationFailed("scroll")
        }
        post(scrollEvent)
    }

    public func sleep(milliseconds: Int) async {
        let clamped = min(max(milliseconds, 0), 10_000)
        guard clamped > 0 else { return }
        try? await Task.sleep(nanoseconds: UInt64(clamped) * 1_000_000)
    }

    /// Splits arbitrary Unicode text (zh/en/ja/emoji) into safe UTF-16 chunks without breaking surrogate pairs.
    public static func utf16Chunks(for text: String, maxUnitsPerEvent: Int = 20) -> [[UniChar]] {
        guard !text.isEmpty, maxUnitsPerEvent > 0 else { return [] }
        let limit = max(2, maxUnitsPerEvent)
        var chunks: [[UniChar]] = []
        var current: [UniChar] = []
        current.reserveCapacity(limit)

        for scalar in text.unicodeScalars {
            let units = Array(scalar.utf16)
            if current.count + units.count > limit, !current.isEmpty {
                chunks.append(current)
                current.removeAll(keepingCapacity: true)
            }
            current.append(contentsOf: units)
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }

    /// Maps normalized key names to macOS ANSI virtual key codes.
    public static func keyCode(for rawKey: String) -> CGKeyCode? {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let table: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
            "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
            "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
            "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
            "return": 36, "enter": 36, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42,
            ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50,
            "delete": 51, "backspace": 51, "escape": 53, "esc": 53,
            "pageup": 116, "pagedown": 121,
            "forwarddelete": 117,
            "left": 123, "right": 124, "down": 125, "up": 126,
            "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
            "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
        ]
        return table[key]
    }
}

/// Shared only by the steps and confirmations of a single local plan.
@MainActor
final class ExecutionProgress {
    var expectedCursor: CGPoint?
    var window: ConfirmationWindow?
    var missingFrameHash = false
    var isCrossApp = false
    var completed = 0
    var nextStep: ((Int, AssistantAction) -> Void)?
    var onCompleted: ((Int, AssistantAction) -> Void)?
    var hasSideEffects = false
}

/// Safe batch executor that enforces `Guide Only` downgrade and `Authorized Execute` high-risk confirmation gating.
@MainActor
public final class ActionExecutor {
    /// Physical user mouse displacement (> 24pt) immediately pauses automation so the user always wins control.
    public static let userMouseInterruptThresholdPoints: CGFloat = 24.0

    private let overlay: any OverlayActionSink
    private let inputDriver: any SystemInputDriver
    private let appLauncher: any WorkspaceAppLaunching
    private let appAdapter: AppAdapterExecutor
    private let hashProbe: (any ScreenHashProbe)?
    private let ocrScanner: (any LocalOCRScanner)?
    private let foregroundProbe: (any ForegroundAppProbing)?
    private let mouseLocationProvider: (any MouseLocationProviding)?
    private let clipboardTextProvider: @MainActor () -> String?
    public private(set) var currentElementMap: SoMElementMap

    public init(
        overlay: any OverlayActionSink,
        inputDriver: any SystemInputDriver = CGEventInputDriver(),
        appLauncher: any WorkspaceAppLaunching = NSWorkspaceAppLauncher(),
        appAdapter: AppAdapterExecutor = AppAdapterExecutor(),
        hashProbe: (any ScreenHashProbe)? = nil,
        ocrScanner: (any LocalOCRScanner)? = nil,
        foregroundProbe: (any ForegroundAppProbing)? = nil,
        mouseLocationProvider: (any MouseLocationProviding)? = nil,
        clipboardTextProvider: @escaping @MainActor () -> String? = { NSPasteboard.general.string(forType: .string) },
        elementMap: SoMElementMap = .empty
    ) {
        self.overlay = overlay
        self.inputDriver = inputDriver
        self.appLauncher = appLauncher
        self.appAdapter = appAdapter
        self.hashProbe = hashProbe
        self.ocrScanner = ocrScanner
        self.foregroundProbe = foregroundProbe
        self.mouseLocationProvider = mouseLocationProvider
        self.clipboardTextProvider = clipboardTextProvider
        self.currentElementMap = elementMap
    }

    /// Lightweight local post-action verification (checks foreground app, window title, or local Vision OCR).
    /// A mismatch after dispatch must never trigger a replay.
    public func verifyExpectations(_ expectations: [ActionExpectation]) async -> ActionVerificationResult {
        guard !expectations.isEmpty else { return .ok }

        var cachedForeground: ForegroundAppInfoSnapshot?
        var fetchedForeground = false
        var cachedOCRMap: SoMElementMap?

        for expectation in expectations {
            if Task.isCancelled {
                return ActionVerificationResult(
                    passed: false,
                    failedExpectation: expectation,
                    detail: "Verification cancelled"
                )
            }
            switch expectation {
            case let .frontmostApp(target):
                if !fetchedForeground {
                    cachedForeground = await foregroundProbe?.currentForegroundApp()
                    fetchedForeground = true
                }
                guard let fg = cachedForeground else {
                    return ActionVerificationResult(
                        passed: false,
                        failedExpectation: expectation,
                        detail: "Foreground app probe unavailable"
                    )
                }
                let resolved = AppAliasResolver.resolve(target)
                let bundleMatched = fg.bundleIdentifier.map { bid in
                    resolved.bundleIdentifiers.contains { $0.caseInsensitiveCompare(bid) == .orderedSame }
                        || bid.caseInsensitiveCompare(target) == .orderedSame
                } ?? false
                let nameMatched = resolved.appNames.contains { $0.caseInsensitiveCompare(fg.appName) == .orderedSame }
                    || fg.appName.caseInsensitiveCompare(target) == .orderedSame
                    || fg.appName.caseInsensitiveCompare(resolved.displayName) == .orderedSame
                if !bundleMatched && !nameMatched {
                    return ActionVerificationResult(
                        passed: false,
                        failedExpectation: expectation,
                        detail: "Frontmost app '\(fg.appName)' did not match '\(target)'"
                    )
                }

            case let .windowTitleContains(expectedTitle):
                if !fetchedForeground {
                    cachedForeground = await foregroundProbe?.currentForegroundApp()
                    fetchedForeground = true
                }
                guard let actualTitle = cachedForeground?.windowTitle,
                      SoMElementMap.fuzzyMatches(text: actualTitle, query: expectedTitle)
                else {
                    return ActionVerificationResult(
                        passed: false,
                        failedExpectation: expectation,
                        detail: "Window title did not contain '\(expectedTitle)'"
                    )
                }

            case let .ocrContains(expectedText):
                if cachedOCRMap == nil {
                    guard let ocrScanner else {
                        return ActionVerificationResult(
                            passed: false, failedExpectation: expectation, detail: "OCR unavailable"
                        )
                    }
                    do {
                        let scan = try await ocrScanner.scanActiveWindowOCR()
                        try Task.checkCancellation()
                        currentElementMap = scan.elementMap
                        cachedOCRMap = scan.elementMap
                    } catch {
                        let reason = (error as? ScreenCaptureError)?.errorCode ?? .perceptionFailed
                        return ActionVerificationResult(
                            passed: false, failedExpectation: expectation, detail: reason.rawValue,
                            perceptionError: reason
                        )
                    }
                }
                guard let map = cachedOCRMap, map.fuzzyFind(text: expectedText) != nil else {
                    return ActionVerificationResult(
                        passed: false,
                        failedExpectation: expectation,
                        detail: "Local OCR did not contain '\(expectedText)'"
                    )
                }
            }
        }
        return .ok
    }

    public func canResolveApp(nameOrBundleId: String) -> Bool {
        appLauncher.canResolveApp(nameOrBundleId: nameOrBundleId)
    }

    public func openApp(
        nameOrBundleId: String,
        on display: DisplayBounds,
        stateMachine: inout AssistantStateMachine
    ) async throws -> ActionBatchOutcome {
        try await execute([.openApp(nameOrBundleId: nameOrBundleId)], on: display, stateMachine: &stateMachine)
    }

    public func openURL(
        url: String,
        on display: DisplayBounds,
        stateMachine: inout AssistantStateMachine
    ) async throws -> ActionBatchOutcome {
        try await execute([.openURL(url: url)], on: display, stateMachine: &stateMachine)
    }

    public func updateElementMap(_ map: SoMElementMap) {
        currentElementMap = map
    }

    /// Precision-clicks the exact AX center of a SoM-indexed element from `currentElementMap`.
    public func clickElement(
        id: Int,
        button: MouseButton = .left,
        highRisk: Bool = false,
        on display: DisplayBounds,
        stateMachine: inout AssistantStateMachine,
        allowHighRisk: Bool = false
    ) async throws -> ActionBatchOutcome {
        try await execute(
            [.clickElement(id: id, button: button, highRisk: highRisk)],
            on: display,
            stateMachine: &stateMachine,
            confirmFirstAction: allowHighRisk
        )
    }

    /// Local closed-loop scroll search: scrolls 1 viewport -> settles -> runs local Apple Vision OCR ONLY ->
    /// stops immediately when `predicate` matches a recognized label and returns its SoM element (0 extra LLM calls).
    public func scrollUntilText(
        predicate: @Sendable (String) -> Bool,
        direction: ScrollDirection = .down,
        at target: NormalizedPoint? = nil,
        maxSteps: Int = 5,
        viewportFraction: Double = 0.85,
        settleMilliseconds: Int = 220,
        hammingThreshold: Int = ImageHasher.defaultUnchangedThreshold,
        on display: DisplayBounds,
        stateMachine: inout AssistantStateMachine
    ) async throws -> ScrollUntilTextOutcome {
        if let safeReason = stateMachine.safeModeReason {
            AeroLogger.perception.error("Blocked scrollUntilText under Safe Mode: \(safeReason.rawValue, privacy: .public)")
            throw ActionExecutionError.safeModeActive(safeReason)
        }

        if let existing = currentElementMap.findFirst(matching: { predicate($0.label) }) {
            return .found(element: existing, stepsPerformed: 0, updatedElementMap: currentElementMap)
        }

        if stateMachine.safetyMode == .guideOnly {
            if let target {
                let local = CoordinateMapper.normalizedToOverlayLocal(target, on: display)
                overlay.point(to: local, on: display)
            }
            overlay.showCaption(
                "Scroll \(direction.rawValue) to locate target text",
                anchor: defaultCaptionAnchor(on: display),
                on: display
            )
            stateMachine.resetToIdle()
            return .notFound(
                stepsPerformed: 0,
                stoppedReason: .downgradedGuideOnly,
                updatedElementMap: currentElementMap
            )
        }

        guard let ocrScanner else {
            stateMachine.resetToIdle()
            return .notFound(
                stepsPerformed: 0,
                stoppedReason: .scannerUnavailable,
                updatedElementMap: currentElementMap
            )
        }

        if stateMachine.phase == .idle {
            try stateMachine.transition(to: .thinking)
        }
        if stateMachine.phase != .acting {
            try stateMachine.transition(to: .acting)
        }

        let clampedMaxSteps = max(1, maxSteps)
        let (deltaX, deltaY) = Self.scrollStepDelta(
            direction: direction,
            viewportFraction: viewportFraction,
            display: display
        )
        let axPoint = target.map { CoordinateMapper.normalizedToAX($0, on: display) }
        var previousFrameHash: UInt64?
        var expectedCursorLocation = mouseLocationProvider?.currentMouseAXLocation()

        for step in 1...clampedMaxSteps {
            if Task.isCancelled {
                try stateMachine.transition(to: .idle)
                return .notFound(
                    stepsPerformed: step - 1,
                    stoppedReason: .cancelled,
                    updatedElementMap: currentElementMap
                )
            }

            if let movedDistance = detectUserMouseMovement(from: expectedCursorLocation) {
                AeroLogger.trigger.warning("Paused scrollUntilText due to user mouse movement (\(movedDistance, privacy: .public)pt > 24pt)")
                stateMachine.emergencyStop()
                return .notFound(
                    stepsPerformed: step - 1,
                    stoppedReason: .userMouseMoved,
                    updatedElementMap: currentElementMap
                )
            }

            try inputDriver.scroll(at: axPoint, deltaX: deltaX, deltaY: deltaY)
            if let axPoint {
                expectedCursorLocation = axPoint
            }
            await inputDriver.sleep(milliseconds: max(0, settleMilliseconds))

            if Task.isCancelled {
                try stateMachine.transition(to: .idle)
                return .notFound(
                    stepsPerformed: step,
                    stoppedReason: .cancelled,
                    updatedElementMap: currentElementMap
                )
            }

            if let movedDistance = detectUserMouseMovement(from: expectedCursorLocation) {
                AeroLogger.trigger.warning("Paused scrollUntilText after settle due to user mouse movement (\(movedDistance, privacy: .public)pt > 24pt)")
                stateMachine.emergencyStop()
                return .notFound(
                    stepsPerformed: step,
                    stoppedReason: .userMouseMoved,
                    updatedElementMap: currentElementMap
                )
            }

            let scan: LocalOCRScanSnapshot
            do {
                scan = try await requirePerception { try await ocrScanner.scanActiveWindowOCR() }
            } catch let ActionExecutionError.safeModeActive(reason) {
                stateMachine.enterSafeMode(reason: reason)
                throw ActionExecutionError.safeModeActive(reason)
            }
            currentElementMap = scan.elementMap

            if let matched = scan.elementMap.findFirst(matching: { predicate($0.label) }) {
                let localRect = CoordinateMapper.normalizedRectToOverlayLocal(matched.normalizedFrame, on: display)
                overlay.showBox(localRect, label: "[\(matched.id)] \(matched.label)")
                try stateMachine.transition(to: .idle)
                return .found(
                    element: matched,
                    stepsPerformed: step,
                    updatedElementMap: scan.elementMap
                )
            }

            if let prevHash = previousFrameHash,
               let currHash = scan.frameHash,
               ImageHasher.isUnchanged(prevHash, currHash, threshold: hammingThreshold)
            {
                overlay.showCaption(
                    "画面未变化（已到底/不可滚动），停止本地OCR寻字",
                    anchor: defaultCaptionAnchor(on: display),
                    on: display
                )
                try stateMachine.transition(to: .idle)
                return .notFound(
                    stepsPerformed: step,
                    stoppedReason: .noVisualChange,
                    updatedElementMap: scan.elementMap
                )
            }
            previousFrameHash = scan.frameHash
        }

        try stateMachine.transition(to: .idle)
        return .notFound(
            stepsPerformed: clampedMaxSteps,
            stoppedReason: .reachedMaxSteps,
            updatedElementMap: currentElementMap
        )
    }

    private static let highRiskLabelKeywords = [
        "发送", "确认", "允许", "删除", "彻底删除", "清空", "销毁", "卸载",
        "付款", "支付", "转账", "确认付款", "立即支付", "下单", "结算",
        "send", "confirm", "allow", "delete", "remove", "erase", "uninstall", "pay", "payment", "purchase", "transfer", "checkout",
    ]

    public static func highRiskReason(
        for action: AssistantAction,
        elementMap: SoMElementMap = .empty
    ) -> String? {
        if let risk = ExecutionSafetyPolicy.risk(action) { return risk }
        let summary = ExecutionSafetyPolicy.actionSummary(for: action, elementMap: elementMap)
        switch action {
        case .appAdapter(.runShortcut):
            return "运行快捷指令 · \(summary)"
        case let .clickElement(id, _, highRisk):
            if highRisk {
                return "高危点击 · \(summary)"
            }
            if let label = elementMap.element(for: id)?.label,
               isHighRiskLabel(label)
            {
                return "高危操作 · \(summary)"
            }
            return nil
        case let .click(_, _, highRisk):
            return highRisk ? "高危点击 · \(summary)" : nil
        case let .doubleClick(_, highRisk):
            return highRisk ? "高危双击 · \(summary)" : nil
        case let .clickAtPointer(_, _, highRisk):
            return highRisk ? "高危指针点击 · \(summary)" : nil
        case let .typeText(_, highRisk):
            return highRisk ? "高危输入 · \(summary)" : nil
        case let .hotkey(key, modifiers, highRisk):
            let normalizedKey = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let modSet = Set(modifiers)
            if highRisk {
                return "高危按键 · \(summary)"
            }
            if modSet.contains(.command) {
                if normalizedKey == "q" {
                    return "退出应用 · \(summary)"
                }
                if normalizedKey == "w" {
                    return "关闭窗口/标签 · \(summary)"
                }
                if normalizedKey == "delete" || normalizedKey == "backspace" || normalizedKey == "forwarddelete" {
                    return "删除项目 · \(summary)"
                }
                if modSet.contains(.option) && (normalizedKey == "esc" || normalizedKey == "escape") {
                    return "强制退出 · \(summary)"
                }
            }
            return nil
        case let .shortcut(_, _, _, highRisk):
            guard highRisk else { return nil }
            return "高危快捷键 · \(summary)"
        default:
            return nil
        }
    }

    static func confirmationReason(
        for action: AssistantAction,
        elementMap: SoMElementMap = .empty,
        window: ConfirmationWindow? = nil,
        fallbackBundle: String? = nil,
        fallbackAppName: String? = nil,
        missingFrameHash: Bool = false,
        isCrossApp: Bool = false,
        clipboardText: String? = nil
    ) -> String? {
        let base = highRiskReason(for: action, elementMap: elementMap)
            ?? ExecutionSafetyPolicy.terminalOrPasteRisk(
                action,
                bundle: window?.bundle ?? fallbackBundle,
                appName: window?.app ?? fallbackAppName,
                windowTitle: window?.title,
                clipboardText: clipboardText,
                crossApp: isCrossApp,
                elementMap: elementMap
            )
        if missingFrameHash, ExecutionSafetyPolicy.isClickOrInputAction(action) {
            if let base {
                return base.contains("当前画面指纹缺失") ? base : "\(base)（当前画面指纹缺失）"
            }
            let summary = ExecutionSafetyPolicy.actionSummary(
                for: action,
                elementMap: elementMap,
                clipboardText: clipboardText
            )
            return "当前画面指纹缺失 · \(summary)"
        }
        return base
    }

    public func execute(
        _ actions: [AssistantAction],
        on display: DisplayBounds,
        stateMachine: inout AssistantStateMachine,
        confirmFirstAction: Bool = false
    ) async throws -> ActionBatchOutcome {
        try await execute(actions, on: display, stateMachine: &stateMachine,
                          confirmFirstAction: confirmFirstAction, validate: { try Task.checkCancellation() })
    }

    // The pipeline owns the live safety state. A batch only owns its local phase.
    func execute(
        _ actions: [AssistantAction],
        on display: DisplayBounds,
        stateMachine: inout AssistantStateMachine,
        confirmFirstAction: Bool,
        progress: ExecutionProgress = ExecutionProgress(),
        validate: @MainActor () throws -> Void
    ) async throws -> ActionBatchOutcome {
        guard !actions.isEmpty else {
            stateMachine.resetToIdle()
            return .completed(executedCount: 0, downgradedCount: 0)
        }

        if stateMachine.phase == .idle {
            try stateMachine.transition(to: .thinking)
        }

        var executedCount = 0
        var downgradedCount = 0
        var expectedCursorLocation = progress.expectedCursor ?? mouseLocationProvider?.currentMouseAXLocation()

        defer {
            progress.expectedCursor = expectedCursorLocation
            if Task.isCancelled { stateMachine.emergencyStop() }
        }
        for (index, action) in actions.enumerated() {
            try validate()

            if index > 0 { progress.nextStep?(progress.completed + 1, action) }
            if let expected = progress.window, let foregroundProbe, Self.isAutomatedInputAction(action) {
                let fresh = await foregroundProbe.currentForegroundApp()
                try validate()
                guard let fresh, expected.bundle == fresh.bundleIdentifier, expected.title == fresh.windowTitle,
                      expected.id == fresh.windowID else { throw CancellationError() }
            }
            if stateMachine.safetyMode == .execute,
               Self.isAutomatedInputAction(action),
               let movedDistance = detectUserMouseMovement(from: expectedCursorLocation)
            {
                AeroLogger.trigger.warning("Paused automation due to user mouse movement (\(movedDistance, privacy: .public)pt > 24pt)")
                stateMachine.emergencyStop()
                return .pausedByUserMouseMovement(
                    executedCount: executedCount,
                    remainingActions: Array(actions[index...]),
                    distancePoints: movedDistance
                )
            }

            if let safeReason = stateMachine.safeModeReason, Self.isAutomatedInputAction(action) {
                AeroLogger.perception.error("Blocked automated input action under Safe Mode: \(safeReason.rawValue, privacy: .public)")
                stateMachine.resetToIdle()
                throw ActionExecutionError.safeModeActive(safeReason)
            }

            let clipboardText = ExecutionSafetyPolicy.isPasteAction(action) ? clipboardTextProvider() : nil
            let frontmost = progress.window == nil ? NSWorkspace.shared.frontmostApplication : nil
            if stateMachine.safetyMode == .execute,
               !(index == 0 && confirmFirstAction),
               let reason = Self.confirmationReason(
                for: action,
                elementMap: currentElementMap,
                window: progress.window,
                fallbackBundle: frontmost?.bundleIdentifier,
                fallbackAppName: frontmost?.localizedName,
                missingFrameHash: progress.missingFrameHash,
                isCrossApp: progress.isCrossApp,
                clipboardText: clipboardText
               )
            {
                try transitionToConfirming(&stateMachine)
                let anchor = defaultCaptionAnchor(on: display)
                overlay.showCaption("Confirm: \(reason)", anchor: anchor, on: display)
                return .awaitingConfirmation(
                    executedCount: executedCount,
                    pendingActions: Array(actions[index...]),
                    reason: reason
                )
            }

            if stateMachine.phase != .acting {
                try stateMachine.transition(to: .acting)
            }

            let stepResult: StepResult
            do {
                stepResult = try await perform(
                    action,
                    on: display,
                    safetyMode: stateMachine.safetyMode,
                    progress: progress,
                    validate: validate,
                    expectedCursorLocation: &expectedCursorLocation
                )
            } catch let ActionExecutionError.safeModeActive(reason) {
                try validate()
                stateMachine.enterSafeMode(reason: reason)
                throw ActionExecutionError.safeModeActive(reason)
            }
            try validate()
            if let movedDistance = stepResult.userMouseMovedDistance {
                AeroLogger.trigger.warning("Paused automation mid-step due to user mouse movement (\(movedDistance, privacy: .public)pt > 24pt)")
                stateMachine.emergencyStop()
                let remaining = (index + 1 < actions.count) ? Array(actions[(index + 1)...]) : []
                return .pausedByUserMouseMovement(
                    executedCount: executedCount,
                    remainingActions: remaining,
                    distancePoints: movedDistance
                )
            }
            executedCount += 1
            progress.completed += 1
            progress.onCompleted?(progress.completed, action)
            if stepResult.downgraded {
                downgradedCount += 1
            }
            if let unchangedHash = stepResult.unchangedStopHash {
                try stateMachine.transition(to: .idle)
                let remaining = (index + 1 < actions.count) ? Array(actions[(index + 1)...]) : []
                return .stoppedDueToNoVisualChange(
                    executedCount: executedCount,
                    remainingActions: remaining,
                    dHash: unchangedHash
                )
            }
        }

        try stateMachine.transition(to: .idle)
        return .completed(executedCount: executedCount, downgradedCount: downgradedCount)
    }

    // MARK: - Private Execution Helpers

    private static func isAutomatedInputAction(_ action: AssistantAction) -> Bool {
        switch action {
        case .openApp, .openURL, .appAdapter, .clickElement, .click, .doubleClick, .clickAtPointer, .typeText, .hotkey, .shortcut, .scroll, .scrollStep, .scrollUntilText:
            return true
        case .look, .point, .box, .arrow, .caption, .wait:
            return false
        }
    }

    func beginTracking(_ progress: ExecutionProgress) {
        progress.expectedCursor = mouseLocationProvider?.currentMouseAXLocation()
    }

    func userMoved(_ progress: ExecutionProgress) -> Bool {
        detectUserMouseMovement(from: progress.expectedCursor) != nil
    }

    private func detectUserMouseMovement(from baseline: CGPoint?) -> Double? {
        guard let mouseLocationProvider else { return nil }
        guard let baseline, let current = mouseLocationProvider.currentMouseAXLocation(),
              baseline.x.isFinite, baseline.y.isFinite, current.x.isFinite, current.y.isFinite
        else { return .infinity }
        let distance = hypot(Double(current.x - baseline.x), Double(current.y - baseline.y))
        return distance > Double(Self.userMouseInterruptThresholdPoints) ? distance : nil
    }

    private struct StepResult {
        let downgraded: Bool
        let unchangedStopHash: UInt64?
        let userMouseMovedDistance: Double?

        init(
            downgraded: Bool,
            unchangedStopHash: UInt64?,
            userMouseMovedDistance: Double? = nil
        ) {
            self.downgraded = downgraded
            self.unchangedStopHash = unchangedStopHash
            self.userMouseMovedDistance = userMouseMovedDistance
        }

        static let executed = StepResult(downgraded: false, unchangedStopHash: nil)
        static let downgradedResult = StepResult(downgraded: true, unchangedStopHash: nil)
    }

    private func requirePerception<T>(_ read: @MainActor () async throws -> T?) async throws -> T {
        do {
            try Task.checkCancellation()
            guard let result = try await read() else { throw ScreenCaptureError.hashingFailed }
            try Task.checkCancellation()
            return result
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            let reason = (error as? ScreenCaptureError)?.errorCode ?? (error as? AeroErrorCode) ?? .perceptionFailed
            throw ActionExecutionError.safeModeActive(reason)
        }
    }

    private func perform(
        _ action: AssistantAction,
        on display: DisplayBounds,
        safetyMode: ExecutionSafetyMode,
        progress: ExecutionProgress,
        validate: @MainActor () throws -> Void,
        expectedCursorLocation: inout CGPoint?
    ) async throws -> StepResult {
        switch action {
        case let .openApp(nameOrBundleId):
            if safetyMode == .guideOnly {
                overlay.showCaption("Open \(nameOrBundleId)", anchor: defaultCaptionAnchor(on: display), on: display)
                return .downgradedResult
            }
            _ = try appLauncher.openApp(nameOrBundleId: nameOrBundleId)
            progress.hasSideEffects = true
            return .executed

        case let .openURL(rawURL):
            guard let sanitized = LocalFastPath.sanitizeWebURL(rawURL) else {
                throw ActionExecutionError.invalidURL(rawURL)
            }
            if safetyMode == .guideOnly {
                overlay.showCaption("Open \(sanitized.absoluteString)", anchor: defaultCaptionAnchor(on: display), on: display)
                return .downgradedResult
            }
            try appLauncher.openURL(sanitized)
            progress.hasSideEffects = true
            return .executed

        case let .appAdapter(command):
            if safetyMode == .guideOnly {
                overlay.showCaption("AppAdapter: \(command)", anchor: defaultCaptionAnchor(on: display), on: display)
                return .downgradedResult
            }
            do {
                _ = try await appAdapter.execute(command)
            } catch is AdapterNotStarted {
                throw AdapterNotStarted()
            } catch {
                // A timeout or nonzero exit cannot prove the child did nothing.
                progress.hasSideEffects = true
                throw error
            }
            progress.hasSideEffects = true
            return .executed

        case .look:
            // Handled at the pipeline orchestration layer (on-demand vision hop).
            return .executed

        case let .point(target):
            let local = CoordinateMapper.normalizedToOverlayLocal(target, on: display)
            overlay.point(to: local, on: display)
            return .executed

        case let .box(rect, label):
            let localRect = CoordinateMapper.normalizedRectToOverlayLocal(rect, on: display)
            overlay.showBox(localRect, label: label)
            return .executed

        case let .arrow(from, to):
            let localFrom = CoordinateMapper.normalizedToOverlayLocal(from, on: display)
            let localTo = CoordinateMapper.normalizedToOverlayLocal(to, on: display)
            overlay.showArrow(from: localFrom, to: localTo)
            return .executed

        case let .caption(text, anchor):
            let localAnchor = anchor.map { CoordinateMapper.normalizedToOverlayLocal($0, on: display) }
                ?? defaultCaptionAnchor(on: display)
            overlay.showCaption(text, anchor: localAnchor, on: display)
            return .executed

        case let .wait(milliseconds):
            await inputDriver.sleep(milliseconds: milliseconds)
            if safetyMode == .execute,
               let moved = detectUserMouseMovement(from: expectedCursorLocation)
            {
                return StepResult(downgraded: false, unchangedStopHash: nil, userMouseMovedDistance: moved)
            }
            return .executed

        case let .clickElement(id, button, _):
            guard let element = currentElementMap.element(for: id) else {
                throw ActionExecutionError.elementNotFound(id)
            }
            if safetyMode == .guideOnly {
                let localPoint = CoordinateMapper.normalizedToOverlayLocal(element.normalizedCenter, on: display)
                let localRect = CoordinateMapper.normalizedRectToOverlayLocal(element.normalizedFrame, on: display)
                overlay.showBox(localRect, label: "[\(element.id)] \(element.label)")
                overlay.point(to: localPoint, on: display)
                let verb = button == .left ? "Click" : "Right-click"
                overlay.showCaption("\(verb) [\(element.id)] \(element.label)", anchor: defaultCaptionAnchor(on: display), on: display)
                return .downgradedResult
            }
            progress.hasSideEffects = true
            try inputDriver.click(at: element.axCenter, button: button)
            expectedCursorLocation = element.axCenter
            return .executed

        case let .click(target, button, _):
            if safetyMode == .guideOnly {
                let local = CoordinateMapper.normalizedToOverlayLocal(target, on: display)
                overlay.point(to: local, on: display)
                let label = button == .left ? "Click here" : "Right-click here"
                overlay.showCaption(label, anchor: defaultCaptionAnchor(on: display), on: display)
                return .downgradedResult
            }
            let axPoint = CoordinateMapper.normalizedToAX(target, on: display)
            progress.hasSideEffects = true
            try inputDriver.click(at: axPoint, button: button)
            expectedCursorLocation = axPoint
            return .executed

        case let .doubleClick(target, _):
            if safetyMode == .guideOnly {
                let local = CoordinateMapper.normalizedToOverlayLocal(target, on: display)
                overlay.point(to: local, on: display)
                overlay.showCaption("Double-click here", anchor: defaultCaptionAnchor(on: display), on: display)
                return .downgradedResult
            }
            let axPoint = CoordinateMapper.normalizedToAX(target, on: display)
            progress.hasSideEffects = true
            try inputDriver.doubleClick(at: axPoint)
            expectedCursorLocation = axPoint
            return .executed

        case let .clickAtPointer(button, clickCount, _):
            if safetyMode == .guideOnly {
                let label: String
                if button == .right {
                    label = "Right-click at pointer"
                } else if clickCount >= 2 {
                    label = "Double-click at pointer"
                } else {
                    label = "Click at pointer"
                }
                overlay.showCaption(label, anchor: defaultCaptionAnchor(on: display), on: display)
                return .downgradedResult
            }
            guard let axPoint = mouseLocationProvider?.currentMouseAXLocation() ?? CGEvent(source: nil)?.location else {
                throw ActionExecutionError.eventCreationFailed("clickAtPointer")
            }
            if button == .left, clickCount >= 2 {
                progress.hasSideEffects = true
                try inputDriver.doubleClick(at: axPoint)
            } else {
                progress.hasSideEffects = true
                try inputDriver.click(at: axPoint, button: button)
            }
            expectedCursorLocation = axPoint
            return .executed

        case let .typeText(text, _):
            if safetyMode == .guideOnly {
                overlay.showCaption("Type: \(text)", anchor: defaultCaptionAnchor(on: display), on: display)
                return .downgradedResult
            }
            progress.hasSideEffects = true
            try inputDriver.typeText(text)
            return .executed

        case let .hotkey(key, modifiers, _):
            if safetyMode == .guideOnly {
                let formatted = Self.formatHotkey(key: key, modifiers: modifiers)
                overlay.showCaption("Press \(formatted)", anchor: defaultCaptionAnchor(on: display), on: display)
                return .downgradedResult
            }
            progress.hasSideEffects = true
            try inputDriver.hotkey(key: key, modifiers: modifiers)
            return .executed

        case let .shortcut(shortcut, query, submit, _):
            let binding = shortcut.keyBinding
            if safetyMode == .guideOnly {
                let formatted = Self.formatHotkey(key: binding.key, modifiers: binding.modifiers)
                let caption: String
                if let query, !query.isEmpty {
                    caption = "Press \(formatted) → \"\(query)\""
                } else {
                    caption = "Press \(formatted)"
                }
                overlay.showCaption(caption, anchor: defaultCaptionAnchor(on: display), on: display)
                return .downgradedResult
            }
            progress.hasSideEffects = true
            try inputDriver.hotkey(key: binding.key, modifiers: binding.modifiers)
            if let query, !query.isEmpty {
                await inputDriver.sleep(milliseconds: 80)
                try validate()
                try inputDriver.typeText(query)
                if submit {
                    try validate()
                    try inputDriver.hotkey(key: "return", modifiers: [])
                }
            }
            return .executed

        case let .scroll(target, deltaX, deltaY):
            if safetyMode == .guideOnly {
                if let target {
                    let local = CoordinateMapper.normalizedToOverlayLocal(target, on: display)
                    overlay.point(to: local, on: display)
                }
                let direction = deltaY < 0 ? "down" : (deltaY > 0 ? "up" : "horizontally")
                overlay.showCaption("Scroll \(direction)", anchor: defaultCaptionAnchor(on: display), on: display)
                return .downgradedResult
            }
            let axPoint = target.map { CoordinateMapper.normalizedToAX($0, on: display) }
            progress.hasSideEffects = true
            try inputDriver.scroll(at: axPoint, deltaX: deltaX, deltaY: deltaY)
            if let axPoint {
                expectedCursorLocation = axPoint
            }
            return .executed

        case let .scrollStep(target, direction, viewportFraction, settleMilliseconds, hammingThreshold):
            if safetyMode == .guideOnly {
                if let target {
                    let local = CoordinateMapper.normalizedToOverlayLocal(target, on: display)
                    overlay.point(to: local, on: display)
                }
                overlay.showCaption("Scroll \(direction.rawValue) 1 page", anchor: defaultCaptionAnchor(on: display), on: display)
                return .downgradedResult
            }

            let beforeHash = try await requirePerception { try await hashProbe?.captureCurrentFrameHash() }
            try validate()
            let (deltaX, deltaY) = Self.scrollStepDelta(
                direction: direction,
                viewportFraction: viewportFraction,
                display: display
            )
            let axPoint = target.map { CoordinateMapper.normalizedToAX($0, on: display) }
            progress.hasSideEffects = true
            try inputDriver.scroll(at: axPoint, deltaX: deltaX, deltaY: deltaY)
            if let axPoint {
                expectedCursorLocation = axPoint
            }
            await inputDriver.sleep(milliseconds: max(0, settleMilliseconds))
            try validate()
            if let moved = detectUserMouseMovement(from: expectedCursorLocation) {
                return StepResult(downgraded: false, unchangedStopHash: nil, userMouseMovedDistance: moved)
            }
            let afterHash = try await requirePerception { try await hashProbe?.captureCurrentFrameHash() }
            try validate()

            if ImageHasher.isUnchanged(beforeHash, afterHash, threshold: hammingThreshold) {
                overlay.showCaption(
                    "画面未变化（已到底/不可滚动），停止继续滚动",
                    anchor: defaultCaptionAnchor(on: display),
                    on: display
                )
                return StepResult(downgraded: false, unchangedStopHash: afterHash)
            }
            return .executed

        case let .scrollUntilText(query, direction, target, maxSteps, settleMilliseconds):
            if let existing = currentElementMap.fuzzyFind(text: query) {
                let localRect = CoordinateMapper.normalizedRectToOverlayLocal(existing.normalizedFrame, on: display)
                overlay.showBox(localRect, label: "[\(existing.id)] \(existing.label)")
                return .executed
            }
            if safetyMode == .guideOnly {
                if let target {
                    let local = CoordinateMapper.normalizedToOverlayLocal(target, on: display)
                    overlay.point(to: local, on: display)
                }
                overlay.showCaption("Scroll \(direction.rawValue) until \"\(query)\"", anchor: defaultCaptionAnchor(on: display), on: display)
                return .downgradedResult
            }
            guard let ocrScanner else { throw ActionExecutionError.safeModeActive(.perceptionFailed) }
            let clampedSteps = max(1, maxSteps)
            let (deltaX, deltaY) = Self.scrollStepDelta(direction: direction, viewportFraction: 0.85, display: display)
            let axPoint = target.map { CoordinateMapper.normalizedToAX($0, on: display) }
            var previousHash: UInt64?
            for _ in 1...clampedSteps {
                try validate()
                if let moved = detectUserMouseMovement(from: expectedCursorLocation) {
                    return StepResult(downgraded: false, unchangedStopHash: nil, userMouseMovedDistance: moved)
                }
                progress.hasSideEffects = true
                try inputDriver.scroll(at: axPoint, deltaX: deltaX, deltaY: deltaY)
                if let axPoint {
                    expectedCursorLocation = axPoint
                }
                await inputDriver.sleep(milliseconds: max(0, settleMilliseconds))
                try validate()
                if let moved = detectUserMouseMovement(from: expectedCursorLocation) {
                    return StepResult(downgraded: false, unchangedStopHash: nil, userMouseMovedDistance: moved)
                }
                let scan = try await requirePerception { try await ocrScanner.scanActiveWindowOCR() }
                try validate()
                currentElementMap = scan.elementMap
                if let matched = scan.elementMap.fuzzyFind(text: query) {
                    let localRect = CoordinateMapper.normalizedRectToOverlayLocal(matched.normalizedFrame, on: display)
                    overlay.showBox(localRect, label: "[\(matched.id)] \(matched.label)")
                    return .executed
                }
                if let prev = previousHash, let curr = scan.frameHash,
                   ImageHasher.isUnchanged(prev, curr)
                {
                    return StepResult(downgraded: false, unchangedStopHash: curr)
                }
                previousHash = scan.frameHash
            }
            return .executed
        }
    }

    private static func scrollStepDelta(
        direction: ScrollDirection,
        viewportFraction: Double,
        display: DisplayBounds
    ) -> (deltaX: Int32, deltaY: Int32) {
        let fraction = min(max(viewportFraction, 0.2), 1.0)
        let verticalPixels = max(120, Int32((Double(display.frame.height) * fraction).rounded()))
        let horizontalPixels = max(120, Int32((Double(display.frame.width) * fraction).rounded()))
        switch direction {
        case .down: return (0, -verticalPixels)
        case .up: return (0, verticalPixels)
        case .right: return (-horizontalPixels, 0)
        case .left: return (horizontalPixels, 0)
        }
    }

    private func transitionToConfirming(_ stateMachine: inout AssistantStateMachine) throws {
        switch stateMachine.phase {
        case .confirming:
            return
        case .thinking:
            try stateMachine.transition(to: .confirming)
        case .acting, .idle, .listening:
            try stateMachine.transition(to: .thinking)
            try stateMachine.transition(to: .confirming)
        }
    }

    private func defaultCaptionAnchor(on display: DisplayBounds) -> CGPoint {
        CoordinateMapper.normalizedToOverlayLocal(NormalizedPoint(x: 500, y: 80), on: display)
    }

    private static func isHighRiskLabel(_ label: String) -> Bool {
        let lower = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        return highRiskLabelKeywords.contains { lower.contains($0) }
    }

    private static func formatHotkey(key: String, modifiers: [KeyModifier]) -> String {
        let modLabels = modifiers.map { mod -> String in
            switch mod {
            case .command: "⌘"
            case .shift: "⇧"
            case .option: "⌥"
            case .control: "⌃"
            }
        }
        return (modLabels + [key.uppercased()]).joined(separator: "+")
    }
}
