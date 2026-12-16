import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation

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
}

public enum PermissionKind: String, Sendable {
    case accessibility
    case screenRecording
    case microphone

    var systemSettingsURL: URL? {
        switch self {
        case .accessibility:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        case .screenRecording:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        case .microphone:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        }
    }
}

@MainActor
public enum PermissionManager {
    /// Non-intrusive status snapshot (never opens system dialogs on startup).
    public static func currentSnapshot() -> PermissionSnapshot {
        let ax = AXIsProcessTrusted()
        let screen = CGPreflightScreenCaptureAccess()
        let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        return PermissionSnapshot(
            accessibilityGranted: ax,
            screenRecordingGranted: screen,
            microphoneGranted: mic
        )
    }

    public static func promptAccessibility() {
        let options: NSDictionary = ["AXTrustedCheckOptionPrompt": true]
        _ = AXIsProcessTrustedWithOptions(options)
    }

    public static func promptScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
    }

    public static func promptMicrophone() {
        Task {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }
    }

    public static func openSystemSettings(for kind: PermissionKind) {
        guard let url = kind.systemSettingsURL else { return }
        NSWorkspace.shared.open(url)
    }
}
