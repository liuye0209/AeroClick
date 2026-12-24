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

/// Dedicated serial background executor for Accessibility IPC with hard timeout abandonment.
/// Prevents slow or unresponsive apps (e.g. Electron/Chrome) from stalling `@MainActor` or perception pipelines.
public enum AXExtractorRunner: Sendable {
    private static let serialQueue = DispatchQueue(
        label: "com.local.aeroclick.ax-extractor",
        qos: .userInitiated
    )

    public static func runWithTimeout<T: Sendable>(
        timeoutSeconds: Double,
        operation: @escaping @Sendable () -> T?
    ) async -> T? {
        let clampedTimeout = max(0.01, timeoutSeconds)
        return await withCheckedContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable (T?) -> Void = { value in
                let shouldResume = resumed.withLock { alreadyResumed -> Bool in
                    if alreadyResumed { return false }
                    alreadyResumed = true
                    return true
                }
                if shouldResume {
                    continuation.resume(returning: value)
                }
            }

            let timeoutNs = UInt64(clampedTimeout * 1_000_000_000)
            let timeoutTask = Task {
                try? await Task.sleep(nanoseconds: timeoutNs)
                if !Task.isCancelled {
                    finish(nil)
                }
            }

            serialQueue.async {
                let result = autoreleasepool { operation() }
                timeoutTask.cancel()
                finish(result)
            }
        }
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
/// `0.15s` IPC messaging timeouts on an isolated serial queue without forcing `AXEnhancedUserInterface`.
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

    private enum RawCaptureOutcome: Sendable {
        case captured(AXFocusedWindowRaw)
        case unavailable(String)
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
        let raw = await AXExtractorRunner.runWithTimeout(timeoutSeconds: Double(effectiveTimeout)) {
            captureRawSync(
                pid: appInfo.pid,
                appName: appInfo.appName,
                bundleIdentifier: appInfo.bundleIdentifier,
                maxDepth: maxDepth,
                timeoutSeconds: effectiveTimeout,
                rejectPartialTimeout: rejectPartialTimeout
            )
        }
        guard let raw else {
            return .unavailable("ax_lookup_timed_out_or_failed")
        }
        return .captured(raw)
    }

    /// Safely captures the foreground focused window's raw AX hierarchy on an isolated serial queue
    /// with a strict `0.15s` `AXUIElementSetMessagingTimeout` + deadline budget. Never sets `AXEnhancedUserInterface`.
    /// Returns `nil` immediately if the app stalls or exceeds the timeout budget.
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

        return captureRawSync(
            pid: frontApp.processIdentifier,
            appName: frontApp.localizedName ?? frontApp.bundleIdentifier ?? "Unknown",
            bundleIdentifier: frontApp.bundleIdentifier,
            maxDepth: maxDepth,
            timeoutSeconds: max(0.02, timeoutSeconds)
        )
    }

    private static func captureRawSync(
        pid: pid_t,
        appName: String,
        bundleIdentifier: String?,
        maxDepth: Int,
        timeoutSeconds: Float,
        rejectPartialTimeout: Bool = false
    ) -> AXFocusedWindowRaw? {
        autoreleasepool {
            let deadline = CFAbsoluteTimeGetCurrent() + Double(timeoutSeconds)
            let appElement = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appElement, timeoutSeconds)

            guard CFAbsoluteTimeGetCurrent() < deadline,
                  let windowElement = resolveFocusedWindow(for: appElement)
            else {
                return nil
            }
            AXUIElementSetMessagingTimeout(windowElement, timeoutSeconds)

            let windowTitle = copyStringAttribute(windowElement, kAXTitleAttribute)
            var visitedCount = 0
            var timedOut = false
            let rawRoot = readRawNode(
                from: windowElement,
                depth: 0,
                maxDepth: max(0, maxDepth),
                visitedCount: &visitedCount,
                deadline: deadline,
                timedOut: &timedOut
            )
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

    private static func resolveFocusedWindow(for appElement: AXUIElement) -> AXUIElement? {
        if let focused = copyElementAttribute(appElement, kAXFocusedWindowAttribute) {
            return focused
        }
        if let main = copyElementAttribute(appElement, kAXMainWindowAttribute) {
            return main
        }
        if let windows = copyElementArrayAttribute(appElement, kAXWindowsAttribute),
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
        deadline: CFAbsoluteTime,
        timedOut: inout Bool
    ) -> AXRawNode {
        if CFAbsoluteTimeGetCurrent() >= deadline {
            timedOut = true
            return AXRawNode(role: "AXUnknown", frame: .zero)
        }

        visitedCount += 1
        let role = copyStringAttribute(element, kAXRoleAttribute) ?? "AXUnknown"
        let subrole = copyStringAttribute(element, kAXSubroleAttribute)
        let title = copyStringAttribute(element, kAXTitleAttribute)
        let axDesc = copyStringAttribute(element, kAXDescriptionAttribute)
        let isSecureRole = (role == "AXSecureTextField" || subrole == "AXSecureTextField")
        let value = isSecureRole ? nil : copyStringAttribute(element, kAXValueAttribute)
        let isHidden = copyBoolAttribute(element, "AXHidden") ?? false
        let isEnabled = copyBoolAttribute(element, kAXEnabledAttribute) ?? true
        let frame = copyFrame(from: element)
        let actions = copyActionNames(from: element)

        var children: [AXRawNode] = []
        if !isHidden, depth < maxDepth, visitedCount < maxRawVisits,
           CFAbsoluteTimeGetCurrent() < deadline,
           let axChildren = copyElementArrayAttribute(element, kAXChildrenAttribute)
        {
            children.reserveCapacity(min(axChildren.count, 32))
            for child in axChildren {
                if visitedCount >= maxRawVisits || CFAbsoluteTimeGetCurrent() >= deadline {
                    if CFAbsoluteTimeGetCurrent() >= deadline {
                        timedOut = true
                    }
                    break
                }
                children.append(
                    readRawNode(
                        from: child,
                        depth: depth + 1,
                        maxDepth: maxDepth,
                        visitedCount: &visitedCount,
                        deadline: deadline,
                        timedOut: &timedOut
                    )
                )
            }
        }

        return AXRawNode(
            role: role,
            subrole: subrole,
            title: title,
            value: value,
            axDescription: axDesc,
            frame: frame,
            isHidden: isHidden,
            isEnabled: isEnabled,
            actions: actions,
            children: children
        )
    }

    private static func copyAttribute(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard status == .success else { return nil }
        return value
    }

    private static func copyStringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        guard let raw = copyAttribute(element, attribute) else { return nil }
        if let number = raw as? NSNumber { return number.stringValue }
        if let str = raw as? String {
            return str
        }
        if let attributed = raw as? NSAttributedString {
            return attributed.string
        }
        return nil
    }

    private static func copyBoolAttribute(_ element: AXUIElement, _ attribute: String) -> Bool? {
        guard let raw = copyAttribute(element, attribute) else { return nil }
        return raw as? Bool
    }

    private static func copyElementAttribute(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let raw = copyAttribute(element, attribute),
              CFGetTypeID(raw) == AXUIElementGetTypeID()
        else {
            return nil
        }
        return unsafeDowncast(raw as AnyObject, to: AXUIElement.self)
    }

    private static func copyElementArrayAttribute(_ element: AXUIElement, _ attribute: String) -> [AXUIElement]? {
        guard let raw = copyAttribute(element, attribute),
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

    private static func copyFrame(from element: AXUIElement) -> CGRect {
        var position = CGPoint.zero
        var size = CGSize.zero

        if let posRaw = copyAttribute(element, kAXPositionAttribute),
           CFGetTypeID(posRaw) == AXValueGetTypeID()
        {
            let axVal = unsafeDowncast(posRaw as AnyObject, to: AXValue.self)
            AXValueGetValue(axVal, .cgPoint, &position)
        }

        if let sizeRaw = copyAttribute(element, kAXSizeAttribute),
           CFGetTypeID(sizeRaw) == AXValueGetTypeID()
        {
            let axVal = unsafeDowncast(sizeRaw as AnyObject, to: AXValue.self)
            AXValueGetValue(axVal, .cgSize, &size)
        }

        return CGRect(origin: position, size: size)
    }

    private static func copyActionNames(from element: AXUIElement) -> [String] {
        var namesRef: CFArray?
        let status = AXUIElementCopyActionNames(element, &namesRef)
        guard status == .success, let names = namesRef as? [String] else {
            return []
        }
        return names
    }
}
