import AppKit
import CoreGraphics
import Darwin
import Foundation

/// Single entry returned by CoreGraphics `CGGetEventTapList` for diagnosing input tap conflicts.
public struct EventTapEntry: Sendable, Equatable, Identifiable {
    public var id: UInt32 { tapID }
    public let tapID: UInt32
    public let tappingPID: pid_t
    public let processName: String
    public let enabled: Bool
    public let isListenOnly: Bool
    public let eventsOfInterest: UInt64

    public init(
        tapID: UInt32,
        tappingPID: pid_t,
        processName: String,
        enabled: Bool,
        isListenOnly: Bool,
        eventsOfInterest: UInt64
    ) {
        self.tapID = tapID
        self.tappingPID = tappingPID
        self.processName = processName
        self.enabled = enabled
        self.isListenOnly = isListenOnly
        self.eventsOfInterest = eventsOfInterest
    }
}

public enum EventTapInspector: Sendable {
    /// Lists currently registered macOS CGEventTaps via `CGGetEventTapList` without requiring elevated privileges.
    public static func listActiveTaps() -> [EventTapEntry] {
        var count: UInt32 = 0
        guard CGGetEventTapList(0, nil, &count) == .success, count > 0 else {
            return []
        }

        var buffer = Array<CGEventTapInformation>(
            repeating: CGEventTapInformation(
                eventTapID: 0,
                tapPoint: .cghidEventTap,
                options: .defaultTap,
                eventsOfInterest: 0,
                tappingProcess: 0,
                processBeingTapped: 0,
                enabled: false,
                minUsecLatency: 0,
                avgUsecLatency: 0,
                maxUsecLatency: 0
            ),
            count: Int(count)
        )
        var actualCount: UInt32 = 0
        let status = CGGetEventTapList(count, &buffer, &actualCount)
        guard status == .success else { return [] }

        return buffer.prefix(Int(actualCount)).map { info in
            let pid = info.tappingProcess
            let name = resolveProcessName(pid: pid)
            return EventTapEntry(
                tapID: info.eventTapID,
                tappingPID: pid,
                processName: name,
                enabled: info.enabled,
                isListenOnly: info.options == .listenOnly,
                eventsOfInterest: info.eventsOfInterest
            )
        }
    }

    private static func resolveProcessName(pid: pid_t) -> String {
        if let app = NSRunningApplication(processIdentifier: pid),
           let localized = app.localizedName, !localized.isEmpty
        {
            return localized
        }
        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
        if length > 0 {
            let bytes = pathBuffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }
            let path = String(decoding: bytes, as: UTF8.self)
            let base = URL(fileURLWithPath: path).lastPathComponent
            if !base.isEmpty {
                return base
            }
        }
        return "PID \(pid)"
    }
}

public struct MicDiagnosticResult: Sendable, Equatable {
    public let deviceName: String
    public let sampleRateHz: Int
    public let durationSeconds: Double
    public let peakDBFS: Double
    public let rmsDBFS: Double
    public let wavPath: String?
    public let errorCode: AeroErrorCode?
    public let detailMessage: String

    public init(
        deviceName: String,
        sampleRateHz: Int,
        durationSeconds: Double,
        peakDBFS: Double,
        rmsDBFS: Double,
        wavPath: String?,
        errorCode: AeroErrorCode?,
        detailMessage: String
    ) {
        self.deviceName = deviceName
        self.sampleRateHz = sampleRateHz
        self.durationSeconds = durationSeconds
        self.peakDBFS = peakDBFS
        self.rmsDBFS = rmsDBFS
        self.wavPath = wavPath
        self.errorCode = errorCode
        self.detailMessage = detailMessage
    }
}

public struct ScreenDiagnosticResult: Sendable, Equatable {
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let maxRGB: UInt8
    public let maxAlpha: UInt8
    public let meanLuminance: Double
    public let errorCode: AeroErrorCode?
    public let thumbnailJPEGData: Data?
    public let detailMessage: String

    public init(
        pixelWidth: Int,
        pixelHeight: Int,
        maxRGB: UInt8,
        maxAlpha: UInt8,
        meanLuminance: Double,
        errorCode: AeroErrorCode?,
        thumbnailJPEGData: Data?,
        detailMessage: String
    ) {
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.maxRGB = maxRGB
        self.maxAlpha = maxAlpha
        self.meanLuminance = meanLuminance
        self.errorCode = errorCode
        self.thumbnailJPEGData = thumbnailJPEGData
        self.detailMessage = detailMessage
    }
}

public enum DryRunMatchedStage: String, Sendable, Equatable {
    case empty
    case appAdapter
    case localFastPath
    case recipeCache
    case requiresPerception
}

public struct DryRunEvaluationResult: Sendable, Equatable {
    public let command: String
    public let matchedStage: DryRunMatchedStage
    public let summary: String
    public let perceptionManifestPreview: String?
    public let errorCode: AeroErrorCode?

    public init(
        command: String,
        matchedStage: DryRunMatchedStage,
        summary: String,
        perceptionManifestPreview: String? = nil,
        errorCode: AeroErrorCode? = nil
    ) {
        self.command = command
        self.matchedStage = matchedStage
        self.summary = summary
        self.perceptionManifestPreview = perceptionManifestPreview
        self.errorCode = errorCode
    }
}

/// Evaluates a text command locally (zero clicks, zero LLM calls) to verify routing & perception readiness.
public enum DiagnosticDryRunEvaluator: Sendable {
    public static func evaluateLocal(
        command rawCommand: String,
        activeBundleID: String?,
        recipeCache: RecipeCache
    ) -> DryRunEvaluationResult {
        let trimmed = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return DryRunEvaluationResult(
                command: "",
                matchedStage: .empty,
                summary: "请输入指令文本后再执行 Dry-Run。"
            )
        }

        if let adapter = AppAdapter.match(transcript: trimmed, activeBundleIdentifier: activeBundleID) {
            return DryRunEvaluationResult(
                command: trimmed,
                matchedStage: .appAdapter,
                summary: "命中 AppAdapter (0-Token)：\(adapter.hudSummary) [Dry-Run 未执行]"
            )
        }

        if let fast = LocalFastPath.match(trimmed) {
            return DryRunEvaluationResult(
                command: trimmed,
                matchedStage: .localFastPath,
                summary: "命中 LocalFastPath (0-Token)：\(fast.hudSummary) [Dry-Run 未执行]"
            )
        }

        if let recipe = recipeCache.match(transcript: trimmed, activeBundleIdentifier: activeBundleID) {
            return DryRunEvaluationResult(
                command: trimmed,
                matchedStage: .recipeCache,
                summary: "命中 RecipeCache (0-Token)：\(recipe.hudSummary)（共 \(recipe.actions.count) 步）[Dry-Run 未执行]"
            )
        }

        return DryRunEvaluationResult(
            command: trimmed,
            matchedStage: .requiresPerception,
            summary: "未命中本地快路径，需要采集当前窗口 SoM 感知并交由模型规划（Dry-Run 仅测试感知，不点击）。"
        )
    }
}

/// Scrubs API keys, bearer tokens, and secret key-value fields before copying diagnostic reports.
public enum DiagnosticReportRedactor: Sendable {
    private static let patterns: [(regex: String, replacement: String)] = [
        (#"(?i)((?:\b(?:x-goog-api-key|gemini[_-]?api[_-]?key)|[?&]key)["']?\s*[:=]\s*["']?)[^\s"',;&}]+"#, "$1[REDACTED]"),
        (#"(?i)(Authorization\s*:\s*Bearer\s+)[^\s\"']+"#, "$1[REDACTED]"),
        (#"(?i)(Bearer\s+)[A-Za-z0-9._\-]{8,}"#, "$1[REDACTED]"),
        (#"(?i)(\"(?:apiKey|sttAPIKey|token|secret|password)\"\s*:\s*\")[^\"]*(\")"#, "$1[REDACTED]$2"),
        (#"(?i)((?:API_KEY|TOKEN|SECRET)\s*=\s*)[^\s\"']+"#, "$1[REDACTED]"),
        (#"\b(?:sk|gsk|pk)_[A-Za-z0-9_\-]{8,}\b"#, "[REDACTED]"),
        (#"\bsk-[A-Za-z0-9_\-]{8,}\b"#, "[REDACTED]"),
        (#"\bAIza[0-9A-Za-z_\-]{12,}\b"#, "[REDACTED]"),
    ]

    public static func redact(_ input: String) -> String {
        var output = input.replacingOccurrences(of: NSHomeDirectory() + "/", with: "~/")
            .replacingOccurrences(of: #"/Users/[^/\r\n]+/"#, with: "~/", options: .regularExpression)
        for entry in patterns {
            guard let regex = try? NSRegularExpression(pattern: entry.regex) else { continue }
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = regex.stringByReplacingMatches(
                in: output,
                options: [],
                range: range,
                withTemplate: entry.replacement
            )
        }
        return output
    }
}

/// Builds a compact, redacted plaintext diagnostic report for one-click clipboard copy.
public enum DiagnosticReportBuilder: Sendable {
    private static func endpointOrigin(_ raw: String) -> String {
        guard let url = URLComponents(string: raw), let scheme = url.scheme?.lowercased(),
              ["https", "http"].contains(scheme), let host = url.percentEncodedHost, !host.isEmpty
        else { return "[REDACTED]" }
        return "\(scheme)://\(host)"
    }

    public static func buildReport(
        bundleIdentifier: String,
        bundlePath: String,
        startupError: AeroErrorCode?,
        signingEvaluation: SigningIdentityEvaluation?,
        permissions: PermissionSnapshot,
        pendingRecheckReport: PendingRecheckReport?,
        safeModeReason: AeroErrorCode?,
        eventTaps: [EventTapEntry],
        audioDevice: AudioInputDeviceInfo,
        micResult: MicDiagnosticResult?,
        screenResult: ScreenDiagnosticResult?,
        dryRunResult: DryRunEvaluationResult?,
        config: AppConfig
    ) -> String {
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let timestamp = ISO8601DateFormatter().string(from: Date())
        var lines: [String] = [
            "=== AeroClick Diagnostic Report ===",
            "Turn timing: \(TurnLatency.latestSummary)",
            "Timestamp: \(timestamp)",
            "macOS: \(osVersion)",
            "Bundle ID: \(bundleIdentifier)",
            "Bundle Path: \(bundlePath)",
            "AppTranslocation: \(AppBundleEnvironment.isTranslocated(bundlePath: bundlePath) ? "YES [APP_TRANSLOCATED]" : "NO")",
            "Startup Error: \(startupError?.rawValue ?? "NONE")",
            "Safe Mode: \(safeModeReason.map { "ACTIVE [\($0.rawValue)]" } ?? "INACTIVE")",
            "",
            "--- Signing Identity ---",
            "Designated Requirement: \(signingEvaluation?.snapshot.designatedRequirement ?? "(unavailable)")",
            "Ad-hoc Drift: \((signingEvaluation?.isAdhoc ?? true) ? "YES" : "NO")",
            "Identity Changed: \((signingEvaluation?.identityChanged ?? false) ? "YES [SIGNING_IDENTITY_CHANGED]" : "NO")",
            "",
            "--- Permissions (Single PermissionGate) ---",
            "Microphone: \(permissions.microphoneGranted ? "GRANTED" : "DENIED [TCC_MIC_DENIED]")",
            "Accessibility: \(permissions.accessibilityGranted ? "GRANTED" : "DENIED [TCC_AX_DENIED]")",
            "Screen Recording: \(permissions.screenRecordingGranted ? "GRANTED" : "DENIED [TCC_SCREEN_DENIED]")",
            "Next Onboarding Step: \(PermissionGate.nextMissingPermission(in: permissions)?.rawValue ?? "DONE")",
        ]

        if let pending = pendingRecheckReport {
            let missingStr = pending.stillMissing.map(\.rawValue).joined(separator: ",")
            lines.append("Post-Restart Recheck: checked=\(pending.checkedKinds.map(\.rawValue).joined(separator: ",")) missing=\(missingStr.isEmpty ? "NONE" : missingStr)")
        }

        lines.append("")
        lines.append("--- Active CGEventTaps (\(eventTaps.count)) ---")
        if eventTaps.isEmpty {
            lines.append("(none or restricted)")
        } else {
            for tap in eventTaps.prefix(15) {
                lines.append("• PID \(tap.tappingPID) (\(tap.processName)) enabled=\(tap.enabled) mode=\(tap.isListenOnly ? "listenOnly" : "defaultTap")")
            }
        }

        lines.append("")
        lines.append("--- Audio & 3s Mic Self-Test ---")
        lines.append("Default Input: [REDACTED] (\(Int(audioDevice.nominalSampleRate)) Hz, \(audioDevice.inputChannelCount) ch, available=\(audioDevice.isAvailable))")
        if let mic = micResult {
            lines.append("Last Mic Test: code=\(mic.errorCode?.rawValue ?? "OK") peak=\(String(format: "%.1f", mic.peakDBFS)) dBFS rms=\(String(format: "%.1f", mic.rmsDBFS)) dBFS wav=\(mic.wavPath ?? "none")")
        } else {
            lines.append("Last Mic Test: (not run)")
        }

        lines.append("")
        lines.append("--- Screen Non-Black Validation ---")
        if let screen = screenResult {
            lines.append("Last Capture: code=\(screen.errorCode?.rawValue ?? "OK") \(screen.pixelWidth)x\(screen.pixelHeight) maxRGB=\(screen.maxRGB) maxAlpha=\(screen.maxAlpha) meanLum=\(String(format: "%.1f", screen.meanLuminance))")
        } else {
            lines.append("Last Capture: (not run)")
        }

        lines.append("")
        lines.append("--- Routing & Config Summary (Redacted) ---")
        lines.append("Interaction Mode: \(config.interactionMode.rawValue)")
        lines.append("STT Strategy: \(config.voice.sttStrategy.rawValue) | Model: \(config.voice.sttModel) | Endpoint: \(endpointOrigin(config.voice.sttEndpointURL))")
        let textModel = switch config.effectiveTextProvider {
        case .openAICompatible: config.providers.openAICompatible.model
        case .gemini: config.providers.gemini.model
        case .claude: config.providers.claude.model
        case .cliBridge: "default"
        }
        lines.append("LLM Provider: \(config.effectiveTextProvider.rawValue) | Text Model: \(textModel)")
        if let dry = dryRunResult {
            lines.append("Last Dry-Run: stage=\(dry.matchedStage.rawValue) chars=\(dry.command.count) status=\(dry.errorCode?.rawValue ?? "OK")")
        }

        return DiagnosticReportRedactor.redact(lines.joined(separator: "\n"))
    }
}
