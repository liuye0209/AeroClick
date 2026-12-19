import Foundation
import Security

/// Strong-typed diagnostic and runtime error codes surfaced across AeroClick (no silent failures).
public enum AeroErrorCode: String, Codable, Sendable, Equatable, CaseIterable, LocalizedError {
    case tccMicDenied = "TCC_MIC_DENIED"
    case tccAXDenied = "TCC_AX_DENIED"
    case tccScreenDenied = "TCC_SCREEN_DENIED"
    case tccInputMonitoringNeeded = "TCC_INPUT_MONITORING_NEEDED"
    case appTranslocated = "APP_TRANSLOCATED"
    case signingAdhocDrift = "SIGNING_ADHOC_DRIFT"
    case signingIdentityChanged = "SIGNING_IDENTITY_CHANGED"
    case micZeroSamples = "MIC_ZERO_SAMPLES"
    case micSignalTooLow = "MIC_SIGNAL_TOO_LOW"
    case audioRouteLost = "AUDIO_ROUTE_LOST"
    case screenCaptureBlackFrame = "SCREEN_CAPTURE_BLACK_FRAME"
    case perceptionFailed = "PERCEPTION_FAILED"
    case tapCreateFailed = "TAP_CREATE_FAILED"
    case tapNoEventsReceived = "TAP_NO_EVENTS_RECEIVED"
    case safeModeActive = "SAFE_MODE_ACTIVE"

    public var userMessage: String {
        switch self {
        case .tccMicDenied:
            return "未获得麦克风权限，无法启动录音管线。"
        case .tccAXDenied:
            return "未获得辅助功能权限，无法读取界面控件或发送键鼠事件。"
        case .tccScreenDenied:
            return "未获得录屏与系统音频录制权限，无法执行视觉感知与 OCR。"
        case .tccInputMonitoringNeeded:
            return "全局事件监听未收到键盘事件，可能需要补授「输入监控」权限。"
        case .appTranslocated:
            return "检测到应用正在 App Translocation 临时路径运行，TCC 权限与 URL 路由将不可靠。"
        case .signingAdhocDrift:
            return "检测到应用使用 ad-hoc 签名（存在 cdhash 漂移），重编后权限将失效。"
        case .signingIdentityChanged:
            return "签名身份已变化，原有 TCC 权限可能失效，请核对权限并按需重新授权。"
        case .micZeroSamples:
            return "录音采样全为 0.0（可能原因：TCC 麦克风权限异常、系统静音/输入增益为 0、睡眠唤醒后路由假死或空路由）。"
        case .micSignalTooLow:
            return "检测到麦克风底噪但峰值低于 -50 dBFS，音量过低无法可靠识别。"
        case .audioRouteLost:
            return "当前无可用音频输入设备或音频路由已断开，已暂停录音。"
        case .screenCaptureBlackFrame:
            return "截图校验命中全黑或全透明帧（常见于 macOS 15+ 录屏权限静默失效），已自动进入安全模式。"
        case .perceptionFailed:
            return "界面识别失败，已暂停自动键鼠操作。"
        case .tapCreateFailed:
            return "无法创建全局 CGEventTap，请检查辅助功能权限或冲突软件。"
        case .tapNoEventsReceived:
            return "CGEventTap 已创建但未收到任何键盘事件，请检查「输入监控」权限或拦截进程。"
        case .safeModeActive:
            return "安全模式已激活：为防止对着黑屏或异常状态误点击，已禁用自动化点击执行。"
        }
    }

    public var remediationHint: String {
        switch self {
        case .tccMicDenied:
            return "请在「系统设置 → 隐私与安全性 → 麦克风」中勾选 AeroClick，必要时重启应用复验。"
        case .tccAXDenied:
            return "请在「系统设置 → 隐私与安全性 → 辅助功能」中勾选 AeroClick，必要时重启应用复验。"
        case .tccScreenDenied:
            return "请在「系统设置 → 隐私与安全性 → 录屏与系统音频录制」中允许 AeroClick，并在修改后重启应用。"
        case .tccInputMonitoringNeeded:
            return "请在「系统设置 → 隐私与安全性 → 输入监控」中勾选 AeroClick，并重启应用复验。"
        case .appTranslocated:
            return "请通过 ./scripts/build_app.sh 安装到 ~/Applications/AeroClick.app，并执行 xattr -dr com.apple.quarantine 后重新打开。"
        case .signingAdhocDrift:
            return "请使用钥匙串中的 \"AeroClick Dev\" 证书重新执行 ./scripts/build_app.sh 打包签名。"
        case .signingIdentityChanged:
            return "请确认使用固定证书 SHA-1 打包，并在诊断页复验麦克风/辅助功能/录屏权限。"
        case .micZeroSamples:
            return "请依次检查：1) 麦克风 TCC 权限；2) 系统声音输入设备与音量未静音；3) 唤醒后点击「3 秒试录」重建音频引擎；4) 外接麦/蓝牙耳机是否断开。"
        case .micSignalTooLow:
            return "请调高系统设置中的输入音量、靠近麦克风或在声音设置中切换正确的输入设备。"
        case .audioRouteLost:
            return "请重新连接麦克风或在「系统设置 → 声音 → 输入」中选择有效的输入设备后重试。"
        case .screenCaptureBlackFrame:
            return "请前往「系统设置 → 隐私与安全性 → 录屏」取消并重新勾选 AeroClick，重启后在诊断页点击「截图校验」解除安全模式。"
        case .perceptionFailed:
            return "请确认目标窗口可见，在诊断面板运行截图校验后重试。"
        case .tapCreateFailed:
            return "请授予辅助功能权限，并检查诊断页中的 CGGetEventTapList 是否存在冲突进程。"
        case .tapNoEventsReceived:
            return "请补授「输入监控」权限，并确认无安全软件/键位工具独占事件流。"
        case .safeModeActive:
            return "修复触发原因（如录屏非黑校验通过）后，在诊断面板解除安全模式即可恢复执行。"
        }
    }

    public var errorDescription: String? {
        "[\(rawValue)] \(userMessage)"
    }
}

/// Pure bundle-path environment checks run at app startup and in diagnostics.
public enum AppBundleEnvironment: Sendable {
    public static let expectedInstallPathSuffix = "/Applications/AeroClick.app"

    public static func isTranslocated(bundlePath: String) -> Bool {
        bundlePath.contains("/AppTranslocation/")
    }

    public static func validateBundlePath(_ bundlePath: String) -> AeroErrorCode? {
        if isTranslocated(bundlePath: bundlePath) {
            return .appTranslocated
        }
        return nil
    }
}

/// Snapshot of the current running process's code signing identity from `SecCodeCopySigningInformation`.
public struct CodeSigningSnapshot: Sendable, Equatable {
    public let identifier: String?
    public let designatedRequirement: String?
    public let cdHashHex: String?
    public let teamIdentifier: String?

    public init(
        identifier: String?,
        designatedRequirement: String?,
        cdHashHex: String?,
        teamIdentifier: String?
    ) {
        self.identifier = identifier
        self.designatedRequirement = designatedRequirement
        self.cdHashHex = cdHashHex
        self.teamIdentifier = teamIdentifier
    }

    public var isAdhoc: Bool {
        guard let req = designatedRequirement?.lowercased(), !req.isEmpty else {
            return true
        }
        return req.contains("cdhash")
    }

    /// Stable identity key across rebuilds signed by the same certificate.
    /// Uses normalized designated requirement when certificate-backed; falls back to cdHash when ad-hoc/unsigned.
    public var stableFingerprint: String {
        if let req = designatedRequirement?.trimmingCharacters(in: .whitespacesAndNewlines), !req.isEmpty {
            return req
        }
        if let cdHashHex, !cdHashHex.isEmpty {
            return "cdhash:\(cdHashHex)"
        }
        return "unsigned:\(identifier ?? "unknown")"
    }
}

public struct SigningIdentityEvaluation: Sendable, Equatable {
    public let snapshot: CodeSigningSnapshot
    public let previousFingerprint: String?
    public let identityChanged: Bool
    public let isAdhoc: Bool
    public let errorCode: AeroErrorCode?

    public init(
        snapshot: CodeSigningSnapshot,
        previousFingerprint: String?,
        identityChanged: Bool,
        isAdhoc: Bool,
        errorCode: AeroErrorCode?
    ) {
        self.snapshot = snapshot
        self.previousFingerprint = previousFingerprint
        self.identityChanged = identityChanged
        self.isAdhoc = isAdhoc
        self.errorCode = errorCode
    }
}

/// Reads current process signing metadata via Security.framework without spawning subprocesses.
public enum CodeSigningInspector: Sendable {
    public static func inspectCurrentProcess() -> CodeSigningSnapshot {
        var selfCode: SecCode?
        let copyStatus = SecCodeCopySelf(SecCSFlags(), &selfCode)
        guard copyStatus == errSecSuccess, let selfCode else {
            return CodeSigningSnapshot(identifier: nil, designatedRequirement: nil, cdHashHex: nil, teamIdentifier: nil)
        }

        var staticCode: SecStaticCode?
        let staticStatus = SecCodeCopyStaticCode(selfCode, SecCSFlags(), &staticCode)
        guard staticStatus == errSecSuccess, let staticCode else {
            return CodeSigningSnapshot(identifier: nil, designatedRequirement: nil, cdHashHex: nil, teamIdentifier: nil)
        }

        var infoCF: CFDictionary?
        let infoFlags = SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSRequirementInformation)
        let infoStatus = SecCodeCopySigningInformation(staticCode, infoFlags, &infoCF)
        guard infoStatus == errSecSuccess, let info = infoCF as? [String: Any] else {
            return CodeSigningSnapshot(identifier: nil, designatedRequirement: nil, cdHashHex: nil, teamIdentifier: nil)
        }

        let identifier = info[kSecCodeInfoIdentifier as String] as? String
        let teamIdentifier = info[kSecCodeInfoTeamIdentifier as String] as? String

        var cdHashHex: String?
        if let uniqueData = info[kSecCodeInfoUnique as String] as? Data {
            cdHashHex = uniqueData.map { String(format: "%02x", $0) }.joined()
        }

        var designatedRequirementString: String?
        if let reqObj = info[kSecCodeInfoDesignatedRequirement as String] {
            let requirement = reqObj as! SecRequirement
            var reqCFString: CFString?
            if SecRequirementCopyString(requirement, SecCSFlags(), &reqCFString) == errSecSuccess,
               let reqCFString
            {
                designatedRequirementString = reqCFString as String
            }
        }

        return CodeSigningSnapshot(
            identifier: identifier,
            designatedRequirement: designatedRequirementString,
            cdHashHex: cdHashHex,
            teamIdentifier: teamIdentifier
        )
    }
}

/// Persists the last observed signing identity fingerprint and alerts when it changes across launches.
public enum SigningIdentityTracker: Sendable {
    public static let defaultsKey = "aeroclick.lastSigningIdentityFingerprint"

    public static func evaluate(
        info: CodeSigningSnapshot,
        defaults: UserDefaults = .standard
    ) -> SigningIdentityEvaluation {
        let current = info.stableFingerprint
        let previous = defaults.string(forKey: defaultsKey)
        let changed = (previous != nil && previous != current)
        defaults.set(current, forKey: defaultsKey)

        let errorCode: AeroErrorCode?
        if changed {
            errorCode = .signingIdentityChanged
        } else if info.isAdhoc {
            errorCode = .signingAdhocDrift
        } else {
            errorCode = nil
        }

        return SigningIdentityEvaluation(
            snapshot: info,
            previousFingerprint: previous,
            identityChanged: changed,
            isAdhoc: info.isAdhoc,
            errorCode: errorCode
        )
    }
}
