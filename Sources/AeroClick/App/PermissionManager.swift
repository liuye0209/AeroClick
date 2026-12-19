import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation
import Speech

public struct PermissionSnapshot: Sendable, Equatable {
    public let accessibilityGranted: Bool
    public let screenRecordingGranted: Bool
    public let microphoneGranted: Bool

    public init(
        accessibilityGranted: Bool,
        screenRecordingGranted: Bool,
        microphoneGranted: Bool
    ) {
        self.accessibilityGranted = accessibilityGranted
        self.screenRecordingGranted = screenRecordingGranted
        self.microphoneGranted = microphoneGranted
    }

    public var allGranted: Bool {
        accessibilityGranted && screenRecordingGranted && microphoneGranted
    }

    public func isGranted(_ kind: PermissionKind) -> Bool {
        switch kind {
        case .microphone: return microphoneGranted
        case .accessibility: return accessibilityGranted
        case .screenRecording: return screenRecordingGranted
        case .inputMonitoring: return accessibilityGranted
        }
    }
}

public enum PermissionKind: String, Codable, Sendable, Equatable, CaseIterable {
    case microphone
    case accessibility
    case screenRecording
    case inputMonitoring

    public var displayName: String {
        switch self {
        case .microphone: return "麦克风"
        case .accessibility: return "辅助功能"
        case .screenRecording: return "录屏"
        case .inputMonitoring: return "输入监控"
        }
    }

    public var errorCode: AeroErrorCode {
        switch self {
        case .microphone: return .tccMicDenied
        case .accessibility: return .tccAXDenied
        case .screenRecording: return .tccScreenDenied
        case .inputMonitoring: return .tccInputMonitoringNeeded
        }
    }

    public var systemSettingsURL: URL? {
        switch self {
        case .accessibility:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        case .screenRecording:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        case .microphone:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        case .inputMonitoring:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")
        }
    }
}

public enum InspectPermissionDecision: Sendable, Equatable {
    case allowed
    case missingAccessibility(message: String)
    case missingScreenRecording(message: String)
    case missingBoth(message: String)
}

public enum PermissionRequestOutcome: Sendable, Equatable {
    case alreadyGranted
    case prompted(granted: Bool)
    case suppressedConcurrentPrompt
}

public struct PendingRecheckReport: Sendable, Equatable {
    public let checkedKinds: [PermissionKind]
    public let stillMissing: [PermissionKind]
    public let errorCodes: [AeroErrorCode]

    public var allResolved: Bool {
        stillMissing.isEmpty
    }

    public init(
        checkedKinds: [PermissionKind],
        stillMissing: [PermissionKind],
        errorCodes: [AeroErrorCode]
    ) {
        self.checkedKinds = checkedKinds
        self.stillMissing = stillMissing
        self.errorCodes = errorCodes
    }
}

/// Single authoritative TCC permission gate for the entire application.
/// - Serializes permission prompts with an in-flight latch (forbidding concurrent system popups).
/// - Guides onboarding strictly in order: Microphone -> Accessibility -> Screen Recording.
/// - Wraps all callback-based TCC APIs in `nonisolated` static methods to prevent Swift 6 `@MainActor` dispatch crashes.
/// - Tracks pending post-restart permission re-verification in `UserDefaults` (never blindly trusts restart).
@MainActor
public final class PermissionGate {
    public static let shared = PermissionGate()
    nonisolated public static let pendingRecheckDefaultsKey = "aeroclick.pendingPermissionRecheck"
    nonisolated public static let onboardingOrder: [PermissionKind] = [.microphone, .accessibility, .screenRecording]

    private let snapshotProvider: @Sendable () -> PermissionSnapshot
    private let microphoneRequester: @Sendable () async -> Bool
    private let accessibilityPrompter: @MainActor () -> Void
    private let screenRecordingPrompter: @MainActor () -> Void
    private let settingsOpener: @MainActor (PermissionKind) -> Void
    private let defaults: UserDefaults

    public private(set) var isPromptInFlight = false
    /// Hook invoked right before any system prompt so the host can display its own guidance window,
    /// promote activation policy to `.regular`, and activate the app.
    public var onPreparePromptPresentation: (@MainActor (PermissionKind) -> Void)?

    public init(
        snapshotProvider: (@Sendable () -> PermissionSnapshot)? = nil,
        microphoneRequester: (@Sendable () async -> Bool)? = nil,
        accessibilityPrompter: (@MainActor () -> Void)? = nil,
        screenRecordingPrompter: (@MainActor () -> Void)? = nil,
        settingsOpener: (@MainActor (PermissionKind) -> Void)? = nil,
        defaults: UserDefaults = .standard
    ) {
        self.snapshotProvider = snapshotProvider ?? { PermissionGate.liveSnapshot() }
        self.microphoneRequester = microphoneRequester ?? { await PermissionGate.requestMicrophoneAccess() }
        self.accessibilityPrompter = accessibilityPrompter ?? { PermissionGate.triggerAccessibilityPrompt() }
        self.screenRecordingPrompter = screenRecordingPrompter ?? { PermissionGate.triggerScreenRecordingPrompt() }
        self.settingsOpener = settingsOpener ?? { PermissionGate.openSystemSettingsDirect(for: $0) }
        self.defaults = defaults
    }

    // MARK: - Nonisolated TCC System Wrappers (Swift 6 safe)

    nonisolated public static func isMicrophoneAuthorized() -> Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    nonisolated public static func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    nonisolated public static func isScreenRecordingGranted() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    nonisolated public static func liveSnapshot() -> PermissionSnapshot {
        PermissionSnapshot(
            accessibilityGranted: isAccessibilityTrusted(),
            screenRecordingGranted: isScreenRecordingGranted(),
            microphoneGranted: isMicrophoneAuthorized()
        )
    }

    /// `nonisolated` wrapper around `AVCaptureDevice.requestAccess(for: .audio)` to avoid Swift 6 `@MainActor` closure crash.
    nonisolated public static func requestMicrophoneAccess() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            return true
        case .denied, .restricted:
            return false
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        @unknown default:
            return false
        }
    }

    /// `nonisolated` wrapper around `SFSpeechRecognizer.requestAuthorization`.
    /// IMPORTANT: Never invoked on startup or default cloud-first STT path; only called if user explicitly enables `.appleNative` STT.
    nonisolated public static func requestSpeechRecognitionAccess() async -> SFSpeechRecognizerAuthorizationStatus {
        let current = SFSpeechRecognizer.authorizationStatus()
        if current != .notDetermined {
            return current
        }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    nonisolated public static func nextMissingPermission(in snapshot: PermissionSnapshot) -> PermissionKind? {
        for kind in onboardingOrder {
            if !snapshot.isGranted(kind) {
                return kind
            }
        }
        return nil
    }

    nonisolated public static func evaluateInspectPermissions(
        _ snapshot: PermissionSnapshot,
        needsScreenRecording: Bool
    ) -> InspectPermissionDecision {
        if !snapshot.accessibilityGranted && needsScreenRecording && !snapshot.screenRecordingGranted {
            return .missingBoth(
                message: "缺少辅助功能与录屏权限：请按引导先授权辅助功能，再授权录屏"
            )
        }
        if !snapshot.accessibilityGranted {
            return .missingAccessibility(
                message: "缺少辅助功能权限：已打开系统设置，请勾选 AeroClick"
            )
        }
        if needsScreenRecording && !snapshot.screenRecordingGranted {
            return .missingScreenRecording(
                message: "缺少录屏权限：已打开系统设置，请允许 AeroClick 录制屏幕"
            )
        }
        return .allowed
    }

    // MARK: - Single-Latch Requests & Guidance

    public func currentSnapshot() -> PermissionSnapshot {
        snapshotProvider()
    }

    @discardableResult
    public func request(_ kind: PermissionKind, openSettingsAfterPrompt: Bool = false) async -> PermissionRequestOutcome {
        let snapshot = currentSnapshot()
        if kind != .inputMonitoring && snapshot.isGranted(kind) {
            return .alreadyGranted
        }
        guard !isPromptInFlight else {
            AeroLogger.tcc.info("Suppressed concurrent TCC prompt for \(kind.rawValue, privacy: .public)")
            return .suppressedConcurrentPrompt
        }

        isPromptInFlight = true
        defer { isPromptInFlight = false }

        onPreparePromptPresentation?(kind)
        AeroLogger.tcc.info("Requesting TCC permission via single gate: \(kind.rawValue, privacy: .public)")

        switch kind {
        case .microphone:
            let granted = await microphoneRequester()
            if !granted && openSettingsAfterPrompt {
                settingsOpener(.microphone)
            }
            return .prompted(granted: granted)

        case .accessibility:
            accessibilityPrompter()
            if openSettingsAfterPrompt {
                settingsOpener(.accessibility)
            }
            return .prompted(granted: currentSnapshot().accessibilityGranted)

        case .screenRecording:
            screenRecordingPrompter()
            if openSettingsAfterPrompt {
                settingsOpener(.screenRecording)
            }
            return .prompted(granted: currentSnapshot().screenRecordingGranted)

        case .inputMonitoring:
            settingsOpener(.inputMonitoring)
            return .prompted(granted: false)
        }
    }

    /// Requests only the single next missing permission in strict order: Mic -> AX -> Screen.
    @discardableResult
    public func requestNextMissingPermission(openSettingsAfterPrompt: Bool = true) async -> (kind: PermissionKind?, outcome: PermissionRequestOutcome) {
        let snapshot = currentSnapshot()
        guard let next = Self.nextMissingPermission(in: snapshot) else {
            return (nil, .alreadyGranted)
        }
        let outcome = await request(next, openSettingsAfterPrompt: openSettingsAfterPrompt)
        return (next, outcome)
    }

    public func openSystemSettings(for kind: PermissionKind) {
        settingsOpener(kind)
    }

    // MARK: - Post-Restart Pending Recheck Persistence

    public func markPendingRecheck(for kinds: [PermissionKind]) {
        let unique = kinds.reduce(into: [String]()) { result, kind in
            if !result.contains(kind.rawValue) {
                result.append(kind.rawValue)
            }
        }
        defaults.set(unique, forKey: Self.pendingRecheckDefaultsKey)
        AeroLogger.tcc.info("Saved pending TCC recheck before restart: \(unique.joined(separator: ","), privacy: .public)")
    }

    public func pendingRecheckKinds() -> [PermissionKind] {
        let raw = defaults.stringArray(forKey: Self.pendingRecheckDefaultsKey) ?? []
        return raw.compactMap(PermissionKind.init(rawValue:))
    }

    /// Cold-launch verification: reads & clears pending recheck list and re-measures actual TCC status.
    public func consumeAndVerifyPendingRecheck() -> PendingRecheckReport? {
        let kinds = pendingRecheckKinds()
        guard !kinds.isEmpty else { return nil }
        defaults.removeObject(forKey: Self.pendingRecheckDefaultsKey)

        let snapshot = currentSnapshot()
        let missing = kinds.filter { !snapshot.isGranted($0) }
        let errors = missing.map(\.errorCode)
        AeroLogger.tcc.info(
            "Verified pending TCC recheck after launch: checked=\(kinds.map(\.rawValue).joined(separator: ","), privacy: .public), missing=\(missing.map(\.rawValue).joined(separator: ","), privacy: .public)"
        )
        return PendingRecheckReport(checkedKinds: kinds, stillMissing: missing, errorCodes: errors)
    }

    /// Persists pending recheck marker(s) and relaunches the installed `.app` bundle cleanly.
    public func relaunchAppWithPendingRecheck(kinds: [PermissionKind]? = nil) {
        let snapshot = currentSnapshot()
        let targetKinds = kinds ?? Self.onboardingOrder.filter { !snapshot.isGranted($0) }
        markPendingRecheck(for: targetKinds.isEmpty ? Self.onboardingOrder : targetKinds)

        let bundleURL = Bundle.main.bundleURL
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.activates = true
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: config) { _, error in
            if let error {
                AeroLogger.tcc.error("Relaunch failed: \(error.localizedDescription, privacy: .public)")
            }
            Task { @MainActor in
                NSApplication.shared.terminate(nil)
            }
        }
    }

    // MARK: - Private Native Prompt Implementations

    private static func triggerAccessibilityPrompt() {
        let options: NSDictionary = ["AXTrustedCheckOptionPrompt": true]
        _ = AXIsProcessTrustedWithOptions(options)
    }

    private static func triggerScreenRecordingPrompt() {
        _ = CGRequestScreenCaptureAccess()
    }

    private static func openSystemSettingsDirect(for kind: PermissionKind) {
        guard let url = kind.systemSettingsURL else { return }
        NSWorkspace.shared.open(url)
    }
}

/// Thin backward-compatible facade forwarding all TCC operations to the single `PermissionGate.shared`.
@MainActor
public enum PermissionManager {
    nonisolated public static func evaluateInspectPermissions(
        _ snapshot: PermissionSnapshot,
        needsScreenRecording: Bool
    ) -> InspectPermissionDecision {
        PermissionGate.evaluateInspectPermissions(snapshot, needsScreenRecording: needsScreenRecording)
    }

    public static func currentSnapshot() -> PermissionSnapshot {
        PermissionGate.shared.currentSnapshot()
    }

    public static func promptAccessibility() {
        Task { @MainActor in
            _ = await PermissionGate.shared.request(.accessibility, openSettingsAfterPrompt: false)
        }
    }

    public static func promptScreenRecording() {
        Task { @MainActor in
            _ = await PermissionGate.shared.request(.screenRecording, openSettingsAfterPrompt: false)
        }
    }

    public static func promptMicrophone() {
        Task { @MainActor in
            _ = await PermissionGate.shared.request(.microphone, openSettingsAfterPrompt: false)
        }
    }

    public static func openSystemSettings(for kind: PermissionKind) {
        PermissionGate.shared.openSystemSettings(for: kind)
    }
}
