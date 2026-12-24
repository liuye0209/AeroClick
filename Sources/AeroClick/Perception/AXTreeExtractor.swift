import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import os

/// Raw Accessibility node representation decoupled from `AXUIElement` for deterministic unit testing.
public struct AXRawNode: Sendable, Equatable {
    public let role: String
    public let subrole: String?
    public let title: String?
    public let value: String?
    public let axDescription: String?
    public let frame: CGRect
    public let isHidden: Bool
    public let isEnabled: Bool
    public let actions: [String]
    public let children: [AXRawNode]

    public init(
        role: String,
        subrole: String? = nil,
        title: String? = nil,
        value: String? = nil,
        axDescription: String? = nil,
        frame: CGRect,
        isHidden: Bool = false,
        isEnabled: Bool = true,
        actions: [String] = [],
        children: [AXRawNode] = []
    ) {
        self.role = role
        self.subrole = subrole
        self.title = title
        self.value = value
        self.axDescription = axDescription
        self.frame = frame
        self.isHidden = isHidden
        self.isEnabled = isEnabled
        self.actions = actions
        self.children = children
    }
}

/// Token-efficient indexed UI control in `0...1000` display coordinates.
public struct AXCompactNode: Codable, Sendable, Equatable, Identifiable {
    public let id: Int
    public let role: String
    public let title: String
    public let center: NormalizedPoint
    public let frame: NormalizedRect

    public init(
        id: Int,
        role: String,
        title: String,
        center: NormalizedPoint,
        frame: NormalizedRect
    ) {
        self.id = id
        self.role = role
        self.title = title
        self.center = center
        self.frame = frame
    }

    public var formattedLine: String {
        let cx = Int(center.clamped().x.rounded())
        let cy = Int(center.clamped().y.rounded())
        let escapedTitle = title.replacingOccurrences(of: "\"", with: "'")
        return "[\(id)] \(role) \"\(escapedTitle)\" (\(cx),\(cy))"
    }
}

/// Compressed Accessibility UI tree snapshot ready for Tier-1 zero-image LLM prompts.
public struct AXTreeSnapshot: Codable, Sendable, Equatable {
    public let appName: String
    public let windowTitle: String?
    public let nodes: [AXCompactNode]
    public let compactText: String
    public let estimatedTokens: Int

    public init(
        appName: String,
        windowTitle: String?,
        nodes: [AXCompactNode],
        compactText: String,
        estimatedTokens: Int
    ) {
        self.appName = appName
        self.windowTitle = windowTitle
        self.nodes = nodes
        self.compactText = compactText
        self.estimatedTokens = estimatedTokens
    }
}

/// Raw foreground window capture bundle shared between `AXTreeExtractor` and `PerceptionCompiler`.
public struct AXFocusedWindowRaw: Sendable, Equatable {
    public let appName: String
    public let bundleIdentifier: String?
    public let windowTitle: String?
    public let windowFrame: CGRect
    public let rawRoot: AXRawNode

    public init(
        appName: String,
        bundleIdentifier: String?,
        windowTitle: String?,
        windowFrame: CGRect,
        rawRoot: AXRawNode
    ) {
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.windowTitle = windowTitle
        self.windowFrame = windowFrame
        self.rawRoot = rawRoot
    }
}

/// Explicit outcome of foreground `AXSecureTextField` lookup so callers never conflate
/// a verified empty list (`.verified([])`) with a timed-out or failed Accessibility query.
public enum SecureFieldLookupResult: Sendable, Equatable {
    case verified([CGRect])
    case unavailable(String)
}

/// Monotonic deadline and cooperative cancellation token shared between `AXExtractorRunner`
/// and in-flight Accessibility tree traversals so timed-out or cancelled queries stop early.
public struct AXExtractionBudget: Sendable {
    public enum StopReason: Sendable, Equatable {
        case none
        case timedOut
        case cancelled
    }

    public let deadline: ContinuousClock.Instant
    private let stopState: OSAllocatedUnfairLock<StopReason>
    private let nowProvider: @Sendable () -> ContinuousClock.Instant

    public init(
        timeoutSeconds: Double,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        let clamped = max(0.0, timeoutSeconds)
        self.nowProvider = now
        self.deadline = now() + .seconds(clamped)
        self.stopState = OSAllocatedUnfairLock(initialState: .none)
    }

    public var stopReason: StopReason {
        let locked = stopState.withLock { $0 }
        if locked != .none {
            return locked
        }
        return nowProvider() >= deadline ? .timedOut : .none
    }

    public var isStopped: Bool {
        stopReason != .none
    }

    public func markTimedOut() {
        stopState.withLock { state in
            if state == .none {
                state = .timedOut
            }
        }
    }

    public func markCancelled() {
        stopState.withLock { state in
            if state == .none {
                state = .cancelled
            }
        }
    }

    /// Returns a strictly positive IPC timeout in `(0, maxTimeout]` bounded by the remaining
    /// monotonic budget, or `0` once stopped/expired (never pass `0` to `AXUIElementSetMessagingTimeout`).
    public func remainingTimeoutSeconds(cappedAt maxTimeout: Float) -> Float {
        guard !isStopped, maxTimeout > 0 else { return 0 }
        let remaining = nowProvider().duration(to: deadline)
        let seconds = Double(remaining.components.seconds)
            + Double(remaining.components.attoseconds) / 1e18
        guard seconds > 0 else { return 0 }
        return min(maxTimeout, max(0.01, Float(seconds)))
    }
}

/// Explicit outcome of an `AXExtractorRunner` execution so callers can distinguish
/// completion from timeout, cancellation, and concurrency saturation.
public enum AXRunOutcome<T: Sendable>: Sendable {
    case completed(T?)
    case timedOut
    case saturated
    case cancelled
}

extension AXRunOutcome: Equatable where T: Equatable {}

/// Bounded concurrent background executor for Accessibility IPC with monotonic deadline,
/// cooperative cancellation, and fail-fast saturation.
/// Prevents one stalled app (e.g. Electron/Chrome) from head-of-line blocking subsequent
/// queries while strictly capping concurrent background worker slots.
public enum AXExtractorRunner: Sendable {
    /// Hard upper bound on concurrently executing AX IPC workers.
    /// Allows simultaneous perception + secure-field lookup with headroom while preventing thread explosion.
    public static let defaultMaxConcurrentOperations = 3

    private struct WaitState<T: Sendable>: Sendable {
        var continuation: CheckedContinuation<AXRunOutcome<T>, Never>?
        var pendingOutcome: AXRunOutcome<T>?
        var resolved = false
        var timeoutTask: Task<Void, Never>?
    }

    public final class Pool: Sendable {
        public let maxConcurrentOperations: Int
        private let workerQueue: DispatchQueue
        private let inFlightCount = OSAllocatedUnfairLock(initialState: 0)

        public init(
            maxConcurrentOperations: Int = AXExtractorRunner.defaultMaxConcurrentOperations,
            label: String = "com.local.aeroclick.ax-extractor.concurrent"
        ) {
            self.maxConcurrentOperations = max(1, maxConcurrentOperations)
            self.workerQueue = DispatchQueue(
                label: label,
                qos: .userInitiated,
                attributes: .concurrent
            )
        }

        public var currentInFlightCount: Int {
            inFlightCount.withLock { $0 }
        }

        private func tryAcquireSlot() -> Bool {
            inFlightCount.withLock { count in
                guard count < maxConcurrentOperations else { return false }
                count += 1
                return true
            }
        }

        private func releaseSlot() {
            inFlightCount.withLock { count in
                count = max(0, count - 1)
            }
        }

        public func runOutcomeWithTimeout<T: Sendable>(
            timeoutSeconds: Double,
            operation: @escaping @Sendable (AXExtractionBudget) -> T?
        ) async -> AXRunOutcome<T> {
            if Task.isCancelled {
                return .cancelled
            }
            guard tryAcquireSlot() else {
                return .saturated
            }

            let clampedTimeout = max(0.01, timeoutSeconds)
            let budget = AXExtractionBudget(timeoutSeconds: clampedTimeout)
            let state = OSAllocatedUnfairLock(initialState: WaitState<T>())

            let resolve: @Sendable (AXRunOutcome<T>) -> Void = { outcome in
                let action = state.withLock { s -> (CheckedContinuation<AXRunOutcome<T>, Never>?, Task<Void, Never>?) in
                    guard !s.resolved else { return (nil, nil) }
                    s.resolved = true
                    let taskToCancel = s.timeoutTask
                    s.timeoutTask = nil
                    if let cont = s.continuation {
                        s.continuation = nil
                        return (cont, taskToCancel)
                    } else {
                        s.pendingOutcome = outcome
                        return (nil, taskToCancel)
                    }
                }
                action.1?.cancel()
                action.0?.resume(returning: outcome)
            }

            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let immediateOutcome = state.withLock { s -> AXRunOutcome<T>? in
                        if s.resolved {
                            return s.pendingOutcome
                        }
                        s.continuation = continuation
                        return nil
                    }
                    if let immediateOutcome {
                        self.releaseSlot()
                        continuation.resume(returning: immediateOutcome)
                        return
                    }

                    let timeoutTask = Task {
                        try? await Task.sleep(for: .seconds(clampedTimeout), clock: .continuous)
                        if !Task.isCancelled {
                            budget.markTimedOut()
                            resolve(.timedOut)
                        }
                    }

                    let alreadyResolved = state.withLock { s -> Bool in
                        if s.resolved {
                            return true
                        }
                        s.timeoutTask = timeoutTask
                        return false
                    }
                    if alreadyResolved {
                        timeoutTask.cancel()
                        self.releaseSlot()
                        return
                    }

                    let pool = self
                    workerQueue.async {
                        defer {
                            pool.releaseSlot()
                        }
                        switch budget.stopReason {
                        case .timedOut:
                            resolve(.timedOut)
                            return
                        case .cancelled:
                            resolve(.cancelled)
                            return
                        case .none:
                            break
                        }

                        let result = autoreleasepool {
                            operation(budget)
                        }

                        switch budget.stopReason {
                        case .timedOut:
                            resolve(.timedOut)
                        case .cancelled:
                            resolve(.cancelled)
                        case .none:
                            resolve(.completed(result))
                        }
                    }
                }
            } onCancel: {
                budget.markCancelled()
                resolve(.cancelled)
            }
        }

        public func runWithTimeout<T: Sendable>(
            timeoutSeconds: Double,
            operation: @escaping @Sendable () -> T?
        ) async -> T? {
            switch await runOutcomeWithTimeout(timeoutSeconds: timeoutSeconds, operation: { _ in operation() }) {
            case let .completed(value):
                return value
            case .timedOut, .saturated, .cancelled:
                return nil
            }
        }
    }

    private static let sharedPool = Pool(maxConcurrentOperations: defaultMaxConcurrentOperations)

    public static func runOutcomeWithTimeout<T: Sendable>(
        timeoutSeconds: Double,
        operation: @escaping @Sendable (AXExtractionBudget) -> T?
    ) async -> AXRunOutcome<T> {
        await sharedPool.runOutcomeWithTimeout(timeoutSeconds: timeoutSeconds, operation: operation)
    }

    public static func runWithTimeout<T: Sendable>(
        timeoutSeconds: Double,
        operation: @escaping @Sendable () -> T?
    ) async -> T? {
        await sharedPool.runWithTimeout(timeoutSeconds: timeoutSeconds, operation: operation)
    }
}

/// Privacy filter blocking password inputs, `AXSecureTextField`, and obvious OTP/verification codes
/// from ever entering AI prompts or SoM perception manifests.
public enum SensitiveContentFilter: Sendable {
    private static let passwordFieldKeywords: [String] = [
        "password", "passcode", "passwd", "pwd", "pin code", "secret key", "private key",
        "密码", "口令", "支付密码", "登录密码", "交易密码", "手势密码", "解锁密码", "安全口令",
    ]

    private static let otpKeywords: [String] = [
        "验证码", "校验码", "动态码", "安全码", "短信码", "一次性密码", "登录码", "确认码",
        "verification code", "security code", "one-time code", "one time code", "passcode",
        "auth code", "otp", "2fa", "totp",
    ]

    private static let inputRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXSecureTextField",
    ]

    public static func isSecureNode(_ node: AXRawNode) -> Bool {
        if node.role == "AXSecureTextField" || node.subrole == "AXSecureTextField" {
            return true
        }
        if [node.title, node.axDescription, node.value].compactMap({ $0 }).contains(where: isSensitiveText) { return true }
        if inputRoles.contains(node.role) {
            let metadata = [node.title, node.axDescription, node.subrole]
                .compactMap { $0?.lowercased() }
                .joined(separator: " ")
            if (passwordFieldKeywords + otpKeywords).contains(where: { metadata.contains($0) }) {
                return true
            }
        }
        return false
    }

    public static func isSensitiveText(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        // 1. Masked password bullet/asterisk runs (e.g. "••••••", "******")
        let maskChars = CharacterSet(charactersIn: "•●*·◦▪︎ ")
        let strippedMask = trimmed.unicodeScalars.filter { !maskChars.contains($0) }
        if strippedMask.isEmpty, trimmed.replacingOccurrences(of: " ", with: "").count >= 4 {
            return true
        }

        let lower = trimmed.lowercased()

        // 2. OTP / verification code keyword accompanied by a 4-8 digit or alphanumeric code
        if otpKeywords.contains(where: { lower.contains($0) }) {
            if containsDigitRun(in: trimmed, minLength: 4, maxLength: 8) ||
                trimmed.split(whereSeparator: { !$0.isASCII || (!$0.isLetter && !$0.isNumber) })
                    .contains(where: { (4...8).contains($0.count) && $0.contains(where: \.isNumber) }) {
                return true
            }
        }

        // 3. Standalone authenticator-style 6-digit split code ("482 910" or "482-910")
        if (trimmed.count == 6 && trimmed.allSatisfy(\.isNumber)) || isStandaloneSplitSixDigitCode(trimmed) {
            return true
        }

        return false
    }

    private static func containsDigitRun(in text: String, minLength: Int, maxLength: Int) -> Bool {
        var runLength = 0
        for scalar in text.unicodeScalars {
            if CharacterSet.decimalDigits.contains(scalar) {
                runLength += 1
            } else {
                if runLength >= minLength && runLength <= maxLength {
                    return true
                }
                runLength = 0
            }
        }
        return runLength >= minLength && runLength <= maxLength
    }

    private static func isStandaloneSplitSixDigitCode(_ text: String) -> Bool {
        let chars = Array(text)
        guard chars.count == 7 else { return false }
        let sep = chars[3]
        guard sep == " " || sep == "-" else { return false }
        let digits = chars[0..<3] + chars[4..<7]
        return digits.allSatisfy { $0.isASCII && $0.isNumber }
    }
}

/// Safe Accessibility perception engine: extracts foreground window controls under strict
/// `0.15s` IPC messaging timeouts on a bounded concurrent runner without forcing `AXEnhancedUserInterface`.
public enum AXTreeExtractor: Sendable {
    public static let defaultMaxDepth = 12
    public static let defaultMaxNodes = 120
    public static let defaultMessagingTimeoutSeconds: Float = 0.15
    private static let maxRawVisits = 2_000
    private static let maxTitleLength = 64

    private static let alwaysContainerRoles: Set<String> = [
        "AXApplication",
        "AXWindow",
        "AXSheet",
        "AXDrawer",
        "AXScrollArea",
        "AXSplitGroup",
        "AXSplitter",
        "AXLayoutArea",
        "AXLayoutItem",
        "AXWebArea",
        "AXToolbar",
        "AXGrowArea",
        "AXMatte",
        "AXRuler",
        "AXRulerMarker",
        "AXUnknown",
    ]

    private static let passiveContainerRoles: Set<String> = [
        "AXGroup",
        "AXGenericElement",
        "AXList",
        "AXOutline",
        "AXTable",
        "AXRow",
        "AXColumn",
        "AXSection",
        "AXStaticText",
        "AXImage",
    ]

    /// Lightweight local token estimator covering ASCII and CJK/Japanese text without external tokenizers.
    public static func estimateTokens(for text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var cjkScalars = 0
        var otherScalars = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v)
                || (0x3400...0x4DBF).contains(v)
                || (0x3040...0x30FF).contains(v)
                || (0x3000...0x303F).contains(v)
                || (0xFF00...0xFFEF).contains(v)
            {
                cjkScalars += 1
            } else {
                otherScalars += 1
            }
        }
        let estimate = Double(cjkScalars) * 1.1 + Double(otherScalars) / 4.0
        return max(1, Int(ceil(estimate)))
    }

    /// Compresses a raw AX node tree into an indexed `AXTreeSnapshot` under strict depth/node budgets.
    public static func buildSnapshot(
        from root: AXRawNode,
        appName: String,
        windowTitle: String?,
        display: DisplayBounds,
        maxDepth: Int = defaultMaxDepth,
        maxNodes: Int = defaultMaxNodes
    ) -> AXTreeSnapshot {
        let effectiveMaxDepth = max(0, maxDepth)
        let effectiveMaxNodes = max(0, maxNodes)
        var collected: [AXCompactNode] = []
        collected.reserveCapacity(min(effectiveMaxNodes, 64))

        func traverse(_ node: AXRawNode, depth: Int) {
            guard depth <= effectiveMaxDepth, collected.count < effectiveMaxNodes else { return }
            guard !node.isHidden else { return }

            if isInteractiveCandidate(node), let compact = makeCompactNode(node, id: collected.count + 1, display: display) {
                collected.append(compact)
            }

            guard depth < effectiveMaxDepth else { return }
            for child in node.children {
                if collected.count >= effectiveMaxNodes { break }
                traverse(child, depth: depth + 1)
            }
        }

        traverse(root, depth: 0)

        let compactText = collected.map(\.formattedLine).joined(separator: "\n")
        let tokens = estimateTokens(for: compactText)
        return AXTreeSnapshot(
            appName: appName,
            windowTitle: windowTitle,
            nodes: collected,
            compactText: compactText,
            estimatedTokens: tokens
        )
    }

    private struct FrontmostAppInfo: Sendable {
        let pid: pid_t
        let appName: String
        let bundleIdentifier: String?
    }

    enum RawCaptureOutcome: Sendable, Equatable {
        case captured(AXFocusedWindowRaw)
        case unavailable(String)
    }

    static func mapRunOutcome(_ outcome: AXRunOutcome<AXFocusedWindowRaw>) -> RawCaptureOutcome {
        switch outcome {
        case let .completed(raw?):
            return .captured(raw)
        case .completed(nil):
            return .unavailable("ax_lookup_timed_out_or_failed")
        case .timedOut:
            return .unavailable("ax_lookup_timed_out")
        case .saturated:
            return .unavailable("ax_runner_saturated")
        case .cancelled:
            return .unavailable("ax_lookup_cancelled")
        }
    }

    private static func captureFocusedWindowRawOutcomeAsync(
        maxDepth: Int,
        timeoutSeconds: Float,
        rejectPartialTimeout: Bool
    ) async -> RawCaptureOutcome {
        guard PermissionGate.isAccessibilityTrusted() else {
            return .unavailable("accessibility_untrusted")
        }
        let appInfo = await MainActor.run { () -> FrontmostAppInfo? in
            guard let frontApp = NSWorkspace.shared.frontmostApplication,
                  frontApp.bundleIdentifier != Bundle.main.bundleIdentifier
            else {
                return nil
            }
            return FrontmostAppInfo(
                pid: frontApp.processIdentifier,
                appName: frontApp.localizedName ?? frontApp.bundleIdentifier ?? "Unknown",
                bundleIdentifier: frontApp.bundleIdentifier
            )
        }
        guard let appInfo else {
            return .unavailable("frontmost_app_unavailable")
        }

        let effectiveTimeout = max(0.02, timeoutSeconds)
        let outcome = await AXExtractorRunner.runOutcomeWithTimeout(timeoutSeconds: Double(effectiveTimeout)) { budget in
            captureRawSync(
                pid: appInfo.pid,
                appName: appInfo.appName,
                bundleIdentifier: appInfo.bundleIdentifier,
                maxDepth: maxDepth,
                timeoutSeconds: effectiveTimeout,
                budget: budget,
                rejectPartialTimeout: rejectPartialTimeout
            )
        }
        return mapRunOutcome(outcome)
    }

    /// Safely captures the foreground focused window's raw AX hierarchy on a bounded concurrent runner
    /// with a strict `0.15s` `AXUIElementSetMessagingTimeout` + monotonic deadline budget. Never sets `AXEnhancedUserInterface`.
    /// Returns `nil` immediately if the app stalls, exceeds the timeout budget, or the runner is saturated.
    public static func captureFocusedWindowRawAsync(
        maxDepth: Int = defaultMaxDepth,
        timeoutSeconds: Float = defaultMessagingTimeoutSeconds
    ) async -> AXFocusedWindowRaw? {
        switch await captureFocusedWindowRawOutcomeAsync(
            maxDepth: maxDepth,
            timeoutSeconds: timeoutSeconds,
            rejectPartialTimeout: false
        ) {
        case let .captured(raw):
            return raw
        case .unavailable:
            return nil
        }
    }

    /// Captures the foreground focused window's raw AX node hierarchy synchronously under `timeoutSeconds`.
    /// Never enables `AXEnhancedUserInterface`.
    @MainActor
    public static func captureFocusedWindowRaw(
        maxDepth: Int = defaultMaxDepth,
        timeoutSeconds: Float = defaultMessagingTimeoutSeconds
    ) -> AXFocusedWindowRaw? {
        guard PermissionGate.isAccessibilityTrusted() else { return nil }
        guard let frontApp = NSWorkspace.shared.frontmostApplication,
              frontApp.bundleIdentifier != Bundle.main.bundleIdentifier
        else {
            return nil
        }

        let effectiveTimeout = max(0.02, timeoutSeconds)
        return captureRawSync(
            pid: frontApp.processIdentifier,
            appName: frontApp.localizedName ?? frontApp.bundleIdentifier ?? "Unknown",
            bundleIdentifier: frontApp.bundleIdentifier,
            maxDepth: maxDepth,
            timeoutSeconds: effectiveTimeout,
            budget: AXExtractionBudget(timeoutSeconds: Double(effectiveTimeout))
        )
    }

    private static func captureRawSync(
        pid: pid_t,
        appName: String,
        bundleIdentifier: String?,
        maxDepth: Int,
        timeoutSeconds: Float,
        budget: AXExtractionBudget,
        rejectPartialTimeout: Bool = false
    ) -> AXFocusedWindowRaw? {
        autoreleasepool {
            let appElement = AXUIElementCreateApplication(pid)
            guard applyMessagingTimeout(to: appElement, budget: budget, maxTimeout: timeoutSeconds),
                  let windowElement = resolveFocusedWindow(for: appElement, budget: budget, maxTimeout: timeoutSeconds)
            else {
                return nil
            }
            guard applyMessagingTimeout(to: windowElement, budget: budget, maxTimeout: timeoutSeconds) else {
                return nil
            }

            var timedOut = false
            let windowTitle = copyStringAttribute(windowElement, kAXTitleAttribute, budget: budget, timedOut: &timedOut)
            guard !timedOut, !budget.isStopped else {
                return nil
            }

            var visitedCount = 0
            let rawRoot = readRawNode(
                from: windowElement,
                depth: 0,
                maxDepth: max(0, maxDepth),
                visitedCount: &visitedCount,
                budget: budget,
                maxTimeout: timeoutSeconds,
                timedOut: &timedOut
            )
            if budget.isStopped {
                timedOut = true
            }
            if timedOut && (rejectPartialTimeout || (rawRoot.children.isEmpty && rawRoot.frame.isEmpty)) {
                return nil
            }
            return AXFocusedWindowRaw(
                appName: appName,
                bundleIdentifier: bundleIdentifier,
                windowTitle: windowTitle,
                windowFrame: rawRoot.frame,
                rawRoot: rawRoot
            )
        }
    }

    /// Collects non-hidden `AXSecureTextField` global AX bounding rectangles from a raw AX hierarchy
    /// so screenshots can mask password fields opaque black before OCR or vision upload.
    public static func collectSecureTextFieldFrames(from root: AXRawNode) -> [CGRect] {
        var rects: [CGRect] = []
        func traverse(_ node: AXRawNode) {
            guard !node.isHidden else { return }
            let isSecureField = (node.role == "AXSecureTextField" || node.subrole == "AXSecureTextField")
            if isSecureField,
               node.frame.width.isFinite, node.frame.height.isFinite,
               node.frame.width > 0, node.frame.height > 0
            {
                rects.append(node.frame)
            }
            for child in node.children {
                traverse(child)
            }
        }
        traverse(root)
        return rects
    }

    /// Timeout-guarded async lookup of visible `AXSecureTextField` frames in the frontmost app.
    /// Uses `AXExtractorRunner` with a strict IPC timeout and never sets `AXEnhancedUserInterface`.
    /// Returns `.unavailable` instead of `[]` whenever Accessibility cannot be verified completely.
    public static func captureFocusedWindowSecureFieldFramesAsync(
        timeoutSeconds: Float = 0.08
    ) async -> SecureFieldLookupResult {
        switch await captureFocusedWindowRawOutcomeAsync(
            maxDepth: defaultMaxDepth,
            timeoutSeconds: timeoutSeconds,
            rejectPartialTimeout: true
        ) {
        case let .captured(raw):
            return .verified(collectSecureTextFieldFrames(from: raw.rawRoot))
        case let .unavailable(reason):
            return .unavailable(reason)
        }
    }

    static func captureFocusedWindowSecureFieldFramesAsync(
        timeoutSeconds: Float = 0.08,
        rawProvider: @Sendable (Int, Float) async -> AXFocusedWindowRaw?
    ) async -> SecureFieldLookupResult {
        guard let raw = await rawProvider(defaultMaxDepth, timeoutSeconds) else {
            return .unavailable("ax_lookup_timed_out_or_failed")
        }
        return .verified(collectSecureTextFieldFrames(from: raw.rawRoot))
    }

    /// Captures the foreground focused window's compressed AX tree on macOS.
    @MainActor
    public static func captureFocusedWindow(
        display: DisplayBounds,
        maxDepth: Int = defaultMaxDepth,
        maxNodes: Int = defaultMaxNodes
    ) -> AXTreeSnapshot? {
        guard let rawWindow = captureFocusedWindowRaw(maxDepth: maxDepth) else {
            return nil
        }
        return buildSnapshot(
            from: rawWindow.rawRoot,
            appName: rawWindow.appName,
            windowTitle: rawWindow.windowTitle,
            display: display,
            maxDepth: maxDepth,
            maxNodes: maxNodes
        )
    }

    // MARK: - Pure Filtering & Normalization Helpers

    static func isInteractiveCandidate(_ node: AXRawNode) -> Bool {
        guard !node.isHidden else { return false }
        guard !SensitiveContentFilter.isSecureNode(node) else { return false }
        guard node.frame.width.isFinite, node.frame.height.isFinite,
              node.frame.width > 0, node.frame.height > 0
        else {
            return false
        }

        if let value = node.value, SensitiveContentFilter.isSensitiveText(value) {
            return false
        }
        if let title = node.title, SensitiveContentFilter.isSensitiveText(title) {
            return false
        }

        if alwaysContainerRoles.contains(node.role) {
            return false
        }

        if passiveContainerRoles.contains(node.role) {
            let hasPressAction = node.actions.contains("AXPress")
            let label = bestLabel(for: node)
            return hasPressAction && !label.isEmpty
        }

        return true
    }

    static func makeCompactNode(
        _ node: AXRawNode,
        id: Int,
        display: DisplayBounds
    ) -> AXCompactNode? {
        let centerAX = CGPoint(x: node.frame.midX, y: node.frame.midY)
        let centerNorm = CoordinateMapper.axToNormalized(centerAX, on: display)

        let topLeftNorm = CoordinateMapper.axToNormalized(
            CGPoint(x: node.frame.minX, y: node.frame.minY),
            on: display
        )
        let bottomRightNorm = CoordinateMapper.axToNormalized(
            CGPoint(x: node.frame.maxX, y: node.frame.maxY),
            on: display
        )
        let normRect = NormalizedRect(
            x: topLeftNorm.x,
            y: topLeftNorm.y,
            width: max(0, bottomRightNorm.x - topLeftNorm.x),
            height: max(0, bottomRightNorm.y - topLeftNorm.y)
        ).clamped()

        let compactRole = node.role.hasPrefix("AX") ? String(node.role.dropFirst(2)) : node.role
        let label = bestLabel(for: node)

        return AXCompactNode(
            id: id,
            role: compactRole.isEmpty ? "Control" : compactRole,
            title: label,
            center: centerNorm,
            frame: normRect
        )
    }

    static func bestLabel(for node: AXRawNode) -> String {
        guard !SensitiveContentFilter.isSecureNode(node) else { return "" }
        let candidates = [node.title, node.axDescription, node.value]
        for candidate in candidates {
            guard let raw = candidate else { continue }
            let cleaned = raw
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty, !SensitiveContentFilter.isSensitiveText(cleaned) {
                if cleaned.count > maxTitleLength {
                    return String(cleaned.prefix(maxTitleLength - 1)) + "…"
                }
                return cleaned
            }
        }
        return ""
    }

    // MARK: - Live AXUIElement Bridges

    struct AXNodeAttributes: Sendable {
        let role: String
        let subrole: String?
        let title: String?
        let value: String?
        let axDescription: String?
        let frame: CGRect
        let isHidden: Bool
        let isEnabled: Bool
        let actions: [String]
    }

    static func traverseRawNode<Element>(
        from element: Element,
        depth: Int,
        maxDepth: Int,
        maxVisits: Int = maxRawVisits,
        visitedCount: inout Int,
        budget: AXExtractionBudget,
        maxTimeout: Float,
        timedOut: inout Bool,
        configureTimeout: (Element, Float) -> Void,
        readAttributes: (Element, AXExtractionBudget, inout Bool) -> AXNodeAttributes,
        readChildren: (Element, AXExtractionBudget, inout Bool) -> [Element]?
    ) -> AXRawNode {
        let remaining = budget.remainingTimeoutSeconds(cappedAt: maxTimeout)
        guard remaining > 0, !budget.isStopped else {
            timedOut = true
            return AXRawNode(role: "AXUnknown", frame: .zero)
        }

        configureTimeout(element, remaining)
        visitedCount += 1

        let attrs = readAttributes(element, budget, &timedOut)
        var children: [AXRawNode] = []

        if timedOut || budget.isStopped {
            timedOut = true
        } else if !attrs.isHidden, depth < maxDepth, visitedCount < maxVisits,
                  let axChildren = readChildren(element, budget, &timedOut)
        {
            if timedOut || budget.isStopped {
                timedOut = true
            } else {
                children.reserveCapacity(min(axChildren.count, 32))
                for child in axChildren {
                    if visitedCount >= maxVisits {
                        break
                    }
                    children.append(
                        traverseRawNode(
                            from: child,
                            depth: depth + 1,
                            maxDepth: maxDepth,
                            maxVisits: maxVisits,
                            visitedCount: &visitedCount,
                            budget: budget,
                            maxTimeout: maxTimeout,
                            timedOut: &timedOut,
                            configureTimeout: configureTimeout,
                            readAttributes: readAttributes,
                            readChildren: readChildren
                        )
                    )
                    if timedOut || budget.isStopped {
                        timedOut = true
                        break
                    }
                }
            }
        } else if budget.isStopped {
            timedOut = true
        }

        return AXRawNode(
            role: attrs.role,
            subrole: attrs.subrole,
            title: attrs.title,
            value: attrs.value,
            axDescription: attrs.axDescription,
            frame: attrs.frame,
            isHidden: attrs.isHidden,
            isEnabled: attrs.isEnabled,
            actions: attrs.actions,
            children: children
        )
    }

    private static func applyMessagingTimeout(
        to element: AXUIElement,
        budget: AXExtractionBudget,
        maxTimeout: Float
    ) -> Bool {
        let remaining = budget.remainingTimeoutSeconds(cappedAt: maxTimeout)
        guard remaining > 0, !budget.isStopped else { return false }
        AXUIElementSetMessagingTimeout(element, remaining)
        return true
    }

    private static func resolveFocusedWindow(
        for appElement: AXUIElement,
        budget: AXExtractionBudget,
        maxTimeout: Float
    ) -> AXUIElement? {
        var timedOut = false
        if let focused = copyElementAttribute(appElement, kAXFocusedWindowAttribute, budget: budget, timedOut: &timedOut) {
            return focused
        }
        guard !timedOut, !budget.isStopped,
              applyMessagingTimeout(to: appElement, budget: budget, maxTimeout: maxTimeout)
        else { return nil }
        if let main = copyElementAttribute(appElement, kAXMainWindowAttribute, budget: budget, timedOut: &timedOut) {
            return main
        }
        guard !timedOut, !budget.isStopped,
              applyMessagingTimeout(to: appElement, budget: budget, maxTimeout: maxTimeout)
        else { return nil }
        if let windows = copyElementArrayAttribute(appElement, kAXWindowsAttribute, budget: budget, timedOut: &timedOut),
           let first = windows.first
        {
            return first
        }
        return nil
    }

    private static func readRawNode(
        from element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        visitedCount: inout Int,
        budget: AXExtractionBudget,
        maxTimeout: Float,
        timedOut: inout Bool
    ) -> AXRawNode {
        traverseRawNode(
            from: element,
            depth: depth,
            maxDepth: maxDepth,
            visitedCount: &visitedCount,
            budget: budget,
            maxTimeout: maxTimeout,
            timedOut: &timedOut,
            configureTimeout: { axElement, timeout in
                AXUIElementSetMessagingTimeout(axElement, timeout)
            },
            readAttributes: { axElement, budget, timedOut in
                let role = copyStringAttribute(axElement, kAXRoleAttribute, budget: budget, timedOut: &timedOut) ?? "AXUnknown"
                let subrole = copyStringAttribute(axElement, kAXSubroleAttribute, budget: budget, timedOut: &timedOut)
                let title = copyStringAttribute(axElement, kAXTitleAttribute, budget: budget, timedOut: &timedOut)
                let axDesc = copyStringAttribute(axElement, kAXDescriptionAttribute, budget: budget, timedOut: &timedOut)
                let isSecureRole = (role == "AXSecureTextField" || subrole == "AXSecureTextField")
                let value = isSecureRole ? nil : copyStringAttribute(axElement, kAXValueAttribute, budget: budget, timedOut: &timedOut)
                let isHidden = copyBoolAttribute(axElement, "AXHidden", budget: budget, timedOut: &timedOut) ?? false
                let isEnabled = copyBoolAttribute(axElement, kAXEnabledAttribute, budget: budget, timedOut: &timedOut) ?? true
                let frame = copyFrame(from: axElement, budget: budget, timedOut: &timedOut)
                let actions = copyActionNames(from: axElement, budget: budget, timedOut: &timedOut)
                return AXNodeAttributes(
                    role: role,
                    subrole: subrole,
                    title: title,
                    value: value,
                    axDescription: axDesc,
                    frame: frame,
                    isHidden: isHidden,
                    isEnabled: isEnabled,
                    actions: actions
                )
            },
            readChildren: { axElement, budget, timedOut in
                copyElementArrayAttribute(axElement, kAXChildrenAttribute, budget: budget, timedOut: &timedOut)
            }
        )
    }

    static func isFatalIPCError(_ status: AXError) -> Bool {
        status == .cannotComplete || status == .apiDisabled
    }

    private static func copyAttribute(
        _ element: AXUIElement,
        _ attribute: String,
        budget: AXExtractionBudget,
        timedOut: inout Bool
    ) -> CFTypeRef? {
        if timedOut || budget.isStopped {
            timedOut = true
            return nil
        }
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        if isFatalIPCError(status) || budget.isStopped {
            timedOut = true
            return nil
        }
        guard status == .success else { return nil }
        return value
    }

    private static func copyStringAttribute(
        _ element: AXUIElement,
        _ attribute: String,
        budget: AXExtractionBudget,
        timedOut: inout Bool
    ) -> String? {
        guard let raw = copyAttribute(element, attribute, budget: budget, timedOut: &timedOut) else { return nil }
        if let number = raw as? NSNumber { return number.stringValue }
        if let str = raw as? String {
            return str
        }
        if let attributed = raw as? NSAttributedString {
            return attributed.string
        }
        return nil
    }

    private static func copyBoolAttribute(
        _ element: AXUIElement,
        _ attribute: String,
        budget: AXExtractionBudget,
        timedOut: inout Bool
    ) -> Bool? {
        guard let raw = copyAttribute(element, attribute, budget: budget, timedOut: &timedOut) else { return nil }
        return raw as? Bool
    }

    private static func copyElementAttribute(
        _ element: AXUIElement,
        _ attribute: String,
        budget: AXExtractionBudget,
        timedOut: inout Bool
    ) -> AXUIElement? {
        guard let raw = copyAttribute(element, attribute, budget: budget, timedOut: &timedOut),
              CFGetTypeID(raw) == AXUIElementGetTypeID()
        else {
            return nil
        }
        return unsafeDowncast(raw as AnyObject, to: AXUIElement.self)
    }

    private static func copyElementArrayAttribute(
        _ element: AXUIElement,
        _ attribute: String,
        budget: AXExtractionBudget,
        timedOut: inout Bool
    ) -> [AXUIElement]? {
        guard let raw = copyAttribute(element, attribute, budget: budget, timedOut: &timedOut),
              let array = raw as? [AnyObject]
        else {
            return nil
        }
        var result: [AXUIElement] = []
        result.reserveCapacity(array.count)
        for item in array where CFGetTypeID(item) == AXUIElementGetTypeID() {
            result.append(unsafeDowncast(item, to: AXUIElement.self))
        }
        return result
    }

    private static func copyFrame(
        from element: AXUIElement,
        budget: AXExtractionBudget,
        timedOut: inout Bool
    ) -> CGRect {
        var position = CGPoint.zero
        var size = CGSize.zero

        if let posRaw = copyAttribute(element, kAXPositionAttribute, budget: budget, timedOut: &timedOut),
           CFGetTypeID(posRaw) == AXValueGetTypeID()
        {
            let axVal = unsafeDowncast(posRaw as AnyObject, to: AXValue.self)
            AXValueGetValue(axVal, .cgPoint, &position)
        }

        if let sizeRaw = copyAttribute(element, kAXSizeAttribute, budget: budget, timedOut: &timedOut),
           CFGetTypeID(sizeRaw) == AXValueGetTypeID()
        {
            let axVal = unsafeDowncast(sizeRaw as AnyObject, to: AXValue.self)
            AXValueGetValue(axVal, .cgSize, &size)
        }

        return CGRect(origin: position, size: size)
    }

    private static func copyActionNames(
        from element: AXUIElement,
        budget: AXExtractionBudget,
        timedOut: inout Bool
    ) -> [String] {
        if timedOut || budget.isStopped {
            timedOut = true
            return []
        }
        var namesRef: CFArray?
        let status = AXUIElementCopyActionNames(element, &namesRef)
        if isFatalIPCError(status) || budget.isStopped {
            timedOut = true
            return []
        }
        guard status == .success, let names = namesRef as? [String] else {
            return []
        }
        return names
    }
}
