import AppKit
import AVFoundation
import Foundation
import Observation
import SwiftUI

@MainActor
@Observable
public final class ControlPanelViewModel {
    public var bundleIdentifier: String
    public var bundlePath: String
    public var startupError: AeroErrorCode?
    public var signingEvaluation: SigningIdentityEvaluation?
    public var pendingRecheckReport: PendingRecheckReport?
    public var safeModeReason: AeroErrorCode?

    public var selectedDiagnostic: DiagnosticSection?
    public var diagnosticQuery: String?
    public var diagnosticDryRun: Bool = false

    public var permissions: PermissionSnapshot = PermissionGate.shared.currentSnapshot()
    public var activeEventTaps: [EventTapEntry] = []
    public var audioDevice: AudioInputDeviceInfo = AudioInputDeviceInspector.currentDefaultInputDevice()

    public var isMicTesting = false
    public var liveMicDBFS: Double = AudioSampleAnalyzer.silenceFloorDBFS
    public var micResult: MicDiagnosticResult?
    public var isPlayingLastWAV = false

    public var isScreenTesting = false
    public var screenResult: ScreenDiagnosticResult?

    public var commandInputText: String = ""
    public var isDryRunning = false
    public var dryRunResult: DryRunEvaluationResult?

    public var statusMessage: String = "就绪"
    public var copiedReportNotice: String?
    var configLoadFailed = false
    public var configSnapshot: AppConfig

    public init(
        bundleIdentifier: String = Bundle.main.bundleIdentifier ?? "(unknown)",
        bundlePath: String = Bundle.main.bundlePath,
        startupError: AeroErrorCode? = nil,
        signingEvaluation: SigningIdentityEvaluation? = nil,
        pendingRecheckReport: PendingRecheckReport? = nil,
        config: AppConfig = .default
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.bundlePath = bundlePath
        self.startupError = startupError
        self.signingEvaluation = signingEvaluation
        self.pendingRecheckReport = pendingRecheckReport
        self.configSnapshot = config
    }

    public func refreshAll() {
        permissions = PermissionGate.shared.currentSnapshot()
        activeEventTaps = EventTapInspector.listActiveTaps()
        audioDevice = AudioInputDeviceInspector.currentDefaultInputDevice()
    }

    public func refreshPermissions() {
        permissions = PermissionGate.shared.currentSnapshot()
    }

    public var nextOnboardingPermission: PermissionKind? {
        PermissionGate.nextMissingPermission(in: permissions)
    }

    public var activeAlertErrors: [AeroErrorCode] {
        var codes: [AeroErrorCode] = []
        if let startupError { codes.append(startupError) }
        if let signingError = signingEvaluation?.errorCode, !codes.contains(signingError) {
            codes.append(signingError)
        }
        if let safeModeReason, !codes.contains(safeModeReason) {
            codes.append(safeModeReason)
        }
        if let pending = pendingRecheckReport {
            for code in pending.errorCodes where !codes.contains(code) {
                codes.append(code)
            }
        }
        return codes
    }
}

private struct ControlPanelView: View {
    @Bindable var model: ControlPanelViewModel
    let onListen: () -> Void
    let onOpenConfig: () -> Void
    let onRequestPermission: (PermissionKind) -> Void
    let onOpenSettings: (PermissionKind) -> Void
    let onRelaunchWithRecheck: () -> Void
    let onRunMicTest: () -> Void
    let onPlayLastWAV: () -> Void
    let onRunScreenTest: () -> Void
    let onClearSafeMode: () -> Void
    let onRunDryRun: (String) -> Void
    let onCopyRedactedReport: () -> Void
    let onQuit: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            if model.configLoadFailed {
                Text("配置加载失败，已锁定为仅引导模式。请修复 config.json 后完全退出并重启 AeroClick。")
                    .foregroundStyle(.red)
                    .padding(.horizontal)
            }
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if !model.activeAlertErrors.isEmpty {
                            alertsSection
                        }

                        environmentAndSigningSection
                            .id(DiagnosticSection.env)

                        permissionsAndTapsSection

                        micSelfTestSection
                            .id(DiagnosticSection.mic)

                        screenValidationSection
                            .id(DiagnosticSection.stt)

                        textDryRunSection
                            .id(DiagnosticSection.act)
                    }
                    .padding(18)
                }
                .onChange(of: model.selectedDiagnostic) { _, target in
                    if let target {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(target, anchor: .top)
                        }
                    }
                }
            }
            Divider()
            footerBar
        }
        .frame(minWidth: 640, idealWidth: 700, minHeight: 620, idealHeight: 740)
    }

    // MARK: - Header & Alerts

    private var headerBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("AeroClick 状态与一页诊断")
                    .font(.system(size: 16, weight: .semibold))
                Text("单门闩权限 · 音频路由自检 · 非黑校验 · 脱敏导出")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()

            if let safeReason = model.safeModeReason {
                HStack(spacing: 6) {
                    Image(systemName: "shield.lefthalf.filled.trianglebadge.exclamationmark")
                        .foregroundStyle(.orange)
                    Text("安全模式 (\(safeReason.rawValue))")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    Button("解除") { onClearSafeMode() }
                        .controlSize(.mini)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.orange.opacity(0.14), in: Capsule())
            }

            Button("刷新") {
                model.refreshAll()
            }
            .controlSize(.small)

            Button {
                onCopyRedactedReport()
            } label: {
                Label(model.copiedReportNotice ?? "一键复制脱敏诊断报告", systemImage: "doc.on.doc")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var alertsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(model.activeAlertErrors, id: \.self) { error in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text(error.rawValue)
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(.red)
                    }
                    Text(error.userMessage)
                        .font(.system(size: 12, weight: .medium))
                    Text(error.remediationHint)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(Color.red.opacity(0.28), lineWidth: 1)
                )
            }
        }
    }

    // MARK: - Section 1: Env & Signing

    private var environmentAndSigningSection: some View {
        sectionCard(title: "1 · 身份与签名校验 (diag/env)", highlighted: model.selectedDiagnostic == .env) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow {
                    Text("Bundle ID").foregroundStyle(.secondary)
                    Text(model.bundleIdentifier).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                }
                GridRow {
                    Text("Bundle 路径").foregroundStyle(.secondary)
                    Text(model.bundlePath)
                        .font(.system(size: 11, design: .monospaced))
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                GridRow {
                    Text("签名身份").foregroundStyle(.secondary)
                    let req = model.signingEvaluation?.snapshot.designatedRequirement ?? "(未读取)"
                    Text(req)
                        .font(.system(size: 11, design: .monospaced))
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                GridRow {
                    Text("签名状态").foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        let isAdhoc = model.signingEvaluation?.isAdhoc ?? true
                        let changed = model.signingEvaluation?.identityChanged ?? false
                        statusChip(isAdhoc ? "AD-HOC 漂移风险" : "固定证书签名", ok: !isAdhoc)
                        statusChip(changed ? "签名身份已变更" : "签名身份稳定", ok: !changed)
                    }
                }
            }
            .font(.system(size: 12))
        }
    }

    // MARK: - Section 2: Permissions + 3-Step Sequential Guide + EventTap List

    private var permissionsAndTapsSection: some View {
        sectionCard(title: "2 · 权限矩阵、三步引导与 EventTap 冲突排查", highlighted: false) {
            if let next = model.nextOnboardingPermission {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("顺序引导（麦克风 → 辅助功能 → 录屏）：下一步请授权「\(next.displayName)」")
                            .font(.system(size: 12, weight: .semibold))
                        Text("每次仅弹出一个系统授权框；修改系统设置后可点击右侧重启并自动复验。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("授权 \(next.displayName)") {
                        onRequestPermission(next)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(10)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            }

            HStack(spacing: 10) {
                permissionRow(.microphone, granted: model.permissions.microphoneGranted)
                permissionRow(.accessibility, granted: model.permissions.accessibilityGranted)
                permissionRow(.screenRecording, granted: model.permissions.screenRecordingGranted)
            }

            HStack(spacing: 8) {
                Button("输入监控设置") { onOpenSettings(.inputMonitoring) }
                    .controlSize(.small)
                Spacer()
                Button("写入待复验并重启 AeroClick") {
                    onRelaunchWithRecheck()
                }
                .controlSize(.small)
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("CGGetEventTapList 活跃监听 (\(model.activeEventTaps.count))")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                if model.activeEventTaps.isEmpty {
                    Text("当前未检测到其他活跃 EventTap（或受系统隐私策略限制）。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(model.activeEventTaps.prefix(8)) { tap in
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(tap.enabled ? Color.green : Color.gray)
                                    .frame(width: 6, height: 6)
                                Text("\(tap.processName) (PID \(tap.tappingPID))")
                                    .font(.system(size: 11, design: .monospaced))
                                Spacer()
                                Text(tap.isListenOnly ? "listenOnly" : "defaultTap")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
    }

    private func permissionRow(_ kind: PermissionKind, granted: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Circle()
                    .fill(granted ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                Text(kind.displayName)
                    .font(.system(size: 12, weight: .medium))
                Spacer()
                Text(granted ? "已授权" : "未授权")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(granted ? .green : .orange)
            }
            HStack(spacing: 6) {
                Button("请求") { onRequestPermission(kind) }
                    .controlSize(.mini)
                    .disabled(granted)
                Button("系统设置") { onOpenSettings(kind) }
                    .controlSize(.mini)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
    }

    // MARK: - Section 3: 3-Second Mic Self-Test

    private var micSelfTestSection: some View {
        sectionCard(title: "3 · 3 秒麦克风试录与回放 (diag/mic)", highlighted: model.selectedDiagnostic == .mic) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("默认输入设备：\(model.audioDevice.name)")
                        .font(.system(size: 12, weight: .medium))
                    Text("采样率：\(Int(model.audioDevice.nominalSampleRate)) Hz · 声道：\(model.audioDevice.inputChannelCount) · 落盘：~/Library/Logs/AeroClick/last.wav")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(model.isMicTesting ? "试录中 (3s)..." : "3 秒试录") {
                    onRunMicTest()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(model.isMicTesting)

                Button(model.isPlayingLastWAV ? "回放中..." : "回放 last.wav") {
                    onPlayLastWAV()
                }
                .controlSize(.small)
                .disabled(model.isMicTesting || model.isPlayingLastWAV)
            }

            if model.isMicTesting {
                let normalizedLevel = min(1.0, max(0.0, (model.liveMicDBFS + 80.0) / 80.0))
                HStack(spacing: 8) {
                    ProgressView(value: normalizedLevel)
                        .tint(model.liveMicDBFS >= -50.0 ? .green : .orange)
                    Text(String(format: "%.1f dBFS", model.liveMicDBFS))
                        .font(.system(size: 11, design: .monospaced))
                        .frame(width: 72, alignment: .trailing)
                }
            }

            if let mic = model.micResult {
                HStack(spacing: 10) {
                    statusChip(mic.errorCode?.rawValue ?? "PASS (≥ -50 dBFS)", ok: mic.errorCode == nil)
                    Text("峰值 \(String(format: "%.1f", mic.peakDBFS)) dBFS · RMS \(String(format: "%.1f", mic.rmsDBFS)) dBFS · \(mic.sampleRateHz) Hz")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Text(mic.detailMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(mic.errorCode == nil ? Color.secondary : Color.red)
            }
        }
    }

    // MARK: - Section 4: Screen Non-Black Validation

    private var screenValidationSection: some View {
        sectionCard(title: "4 · 截图非黑校验与缩略图 (SCScreenshotManager)", highlighted: model.selectedDiagnostic == .stt) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Button(model.isScreenTesting ? "截图中..." : "截图并校验非黑") {
                            onRunScreenTest()
                        }
                        .controlSize(.small)
                        .disabled(model.isScreenTesting)

                        if let screen = model.screenResult {
                            statusChip(screen.errorCode?.rawValue ?? "非黑帧通过", ok: screen.errorCode == nil)
                        }
                    }

                    if let screen = model.screenResult {
                        Text("\(screen.pixelWidth)×\(screen.pixelHeight) · maxRGB=\(screen.maxRGB) · maxAlpha=\(screen.maxAlpha) · 均值亮度=\(String(format: "%.1f", screen.meanLuminance))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Text(screen.detailMessage)
                            .font(.system(size: 11))
                            .foregroundStyle(screen.errorCode == nil ? Color.secondary : Color.red)
                    } else {
                        Text("点击校验当前活动窗口截图是否为全黑/全透明帧；命中黑帧将自动锁定安全模式。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                if let jpegData = model.screenResult?.thumbnailJPEGData,
                   let nsImage = NSImage(data: jpegData)
                {
                    Image(nsImage: nsImage)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 150, height: 92)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(Color.secondary.opacity(0.25), lineWidth: 1)
                        )
                }
            }
        }
    }

    // MARK: - Section 5: Text Command Dry-Run

    private var textDryRunSection: some View {
        sectionCard(title: "5 · 文本指令 Dry-Run (diag/act · 绕过语音不点击)", highlighted: model.selectedDiagnostic == .act) {
            HStack(spacing: 8) {
                TextField("输入指令测试路由与感知，例如：打开微信 或 点击发送", text: $model.commandInputText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .onSubmit {
                        onRunDryRun(model.commandInputText)
                    }

                Button(model.isDryRunning ? "测试中..." : "执行 Dry-Run") {
                    onRunDryRun(model.commandInputText)
                }
                .controlSize(.small)
                .disabled(model.isDryRunning)
            }

            if let dry = model.dryRunResult {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        statusChip(dry.matchedStage.rawValue, ok: dry.errorCode == nil)
                        if let code = dry.errorCode {
                            statusChip(code.rawValue, ok: false)
                        }
                    }
                    Text(dry.summary)
                        .font(.system(size: 11))
                    if let preview = dry.perceptionManifestPreview, !preview.isEmpty {
                        Text(preview)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(4)
                            .textSelection(.enabled)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
            }
        }
    }

    // MARK: - Footer & Helpers

    private var footerBar: some View {
        HStack {
            Button("开始语音聆听") { onListen() }
                .buttonStyle(.bordered)
            Button("打开配置目录") { onOpenConfig() }
                .buttonStyle(.bordered)
            Spacer()
            Text(model.statusMessage)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
            Button("退出 AeroClick", role: .destructive) { onQuit() }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func sectionCard<Content: View>(
        title: String,
        highlighted: Bool,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(highlighted ? Color.accentColor : Color.secondary)
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(highlighted ? Color.accentColor.opacity(0.6) : Color.secondary.opacity(0.14), lineWidth: 1)
        )
    }

    private func statusChip(_ text: String, ok: Bool) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundStyle(ok ? Color.green : Color.red)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background((ok ? Color.green : Color.red).opacity(0.12), in: Capsule())
    }
}

/// Manages the single-page Status & Diagnostics window opened via `applicationShouldHandleReopen`,
/// `aeroclick://panel`, `aeroclick://diag/*`, PermissionGate onboarding, or MenuBar.
/// Promotes app activation policy to `.regular` while visible and restores `.accessory` on close.
@MainActor
public final class ControlPanelWindowController: NSObject, NSWindowDelegate {
    public let model: ControlPanelViewModel
    private var window: NSWindow?
    private var audioPlayer: AVAudioPlayer?

    public var onListenRequested: (@MainActor () -> Void)?
    public var onOpenConfigRequested: (@MainActor () -> Void)?
    public var onRunMicTestRequested: (@MainActor () async -> MicDiagnosticResult)?
    public var onRunScreenTestRequested: (@MainActor () async -> ScreenDiagnosticResult)?
    public var onClearSafeModeRequested: (@MainActor () -> Void)?
    public var onRunDryRunRequested: (@MainActor (String) async -> DryRunEvaluationResult)?
    public var onQuitRequested: (@MainActor () -> Void)?

    public init(
        startupError: AeroErrorCode? = nil,
        signingEvaluation: SigningIdentityEvaluation? = nil,
        pendingRecheckReport: PendingRecheckReport? = nil,
        config: AppConfig = .default
    ) {
        self.model = ControlPanelViewModel(
            startupError: startupError,
            signingEvaluation: signingEvaluation,
            pendingRecheckReport: pendingRecheckReport,
            config: config
        )
        super.init()
    }

    /// Shows the guidance window and promotes to `.regular` + active foreground before any TCC system dialog appears.
    public func presentForPermissionPrompt(_ kind: PermissionKind) {
        showPanel(diagnosticSection: .env)
        model.statusMessage = "引导授权：\(kind.displayName)"
    }

    public func showPanel(
        diagnosticSection: DiagnosticSection? = nil,
        query: String? = nil,
        dryRun: Bool = false
    ) {
        model.refreshAll()
        model.selectedDiagnostic = diagnosticSection
        model.diagnosticQuery = query
        model.diagnosticDryRun = dryRun
        if let query, !query.isEmpty {
            model.commandInputText = query
        }

        if let diagnosticSection {
            model.statusMessage = "diag/\(diagnosticSection.rawValue)"
        } else if let startupError = model.startupError {
            model.statusMessage = startupError.rawValue
        } else {
            model.statusMessage = "panel"
        }

        let targetWindow = ensureWindow()
        NSApp.setActivationPolicy(.regular)
        targetWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        if diagnosticSection == .act, let query, !query.isEmpty, dryRun {
            triggerDryRun(command: query)
        }
    }

    private func ensureWindow() -> NSWindow {
        if let window {
            return window
        }

        let rootView = ControlPanelView(
            model: model,
            onListen: { [weak self] in
                self?.onListenRequested?()
            },
            onOpenConfig: { [weak self] in
                self?.onOpenConfigRequested?()
            },
            onRequestPermission: { [weak self] kind in
                Task { @MainActor [weak self] in
                    _ = await PermissionGate.shared.request(kind, openSettingsAfterPrompt: true)
                    self?.model.refreshAll()
                }
            },
            onOpenSettings: { kind in
                PermissionGate.shared.openSystemSettings(for: kind)
            },
            onRelaunchWithRecheck: {
                PermissionGate.shared.relaunchAppWithPendingRecheck()
            },
            onRunMicTest: { [weak self] in
                self?.triggerMicTest()
            },
            onPlayLastWAV: { [weak self] in
                self?.playLastDiagnosticWAV()
            },
            onRunScreenTest: { [weak self] in
                self?.triggerScreenTest()
            },
            onClearSafeMode: { [weak self] in
                self?.onClearSafeModeRequested?()
                self?.model.safeModeReason = nil
                self?.model.statusMessage = "安全模式已解除"
            },
            onRunDryRun: { [weak self] command in
                self?.triggerDryRun(command: command)
            },
            onCopyRedactedReport: { [weak self] in
                self?.copyRedactedReport()
            },
            onQuit: { [weak self] in
                self?.onQuitRequested?()
            }
        )

        let hostingController = NSHostingController(rootView: rootView)
        let newWindow = NSWindow(contentViewController: hostingController)
        newWindow.title = "AeroClick 状态与诊断"
        newWindow.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        newWindow.isReleasedWhenClosed = false
        newWindow.center()
        newWindow.delegate = self
        self.window = newWindow
        return newWindow
    }

    private func triggerMicTest() {
        guard !model.isMicTesting else { return }
        model.isMicTesting = true
        model.liveMicDBFS = AudioSampleAnalyzer.silenceFloorDBFS
        model.statusMessage = "3 秒试录中..."
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.model.isMicTesting = false }
            if let handler = self.onRunMicTestRequested {
                let result = await handler()
                self.model.micResult = result
                self.model.statusMessage = result.errorCode?.rawValue ?? "试录通过"
            }
            self.model.refreshAll()
        }
    }

    private func playLastDiagnosticWAV() {
        let wavURL = AudioRecorder.defaultDiagnosticWAVURL
        guard FileManager.default.fileExists(atPath: wavURL.path) else {
            model.statusMessage = "尚未生成 last.wav"
            return
        }
        do {
            let player = try AVAudioPlayer(contentsOf: wavURL)
            audioPlayer = player
            model.isPlayingLastWAV = true
            model.statusMessage = "正在回放 last.wav"
            player.play()
            let duration = max(0.3, player.duration + 0.1)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(duration))
                self?.model.isPlayingLastWAV = false
                self?.model.statusMessage = "回放完成"
            }
        } catch {
            model.isPlayingLastWAV = false
            model.statusMessage = "回放失败: \(error.localizedDescription)"
        }
    }

    private func triggerScreenTest() {
        guard !model.isScreenTesting else { return }
        model.isScreenTesting = true
        model.statusMessage = "截图校验中..."
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.model.isScreenTesting = false }
            if let handler = self.onRunScreenTestRequested {
                let result = await handler()
                self.model.screenResult = result
                if let code = result.errorCode {
                    self.model.safeModeReason = code
                    self.model.statusMessage = code.rawValue
                } else {
                    self.model.statusMessage = "非黑校验通过"
                }
            }
            self.model.refreshAll()
        }
    }

    private func triggerDryRun(command: String) {
        guard !model.isDryRunning else { return }
        model.isDryRunning = true
        model.statusMessage = "Dry-Run 中..."
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.model.isDryRunning = false }
            if let handler = self.onRunDryRunRequested {
                let result = await handler(command)
                self.model.dryRunResult = result
                self.model.statusMessage = "Dry-Run: \(result.matchedStage.rawValue)"
            }
        }
    }

    private func copyRedactedReport() {
        model.refreshAll()
        let report = DiagnosticReportBuilder.buildReport(
            bundleIdentifier: model.bundleIdentifier,
            bundlePath: model.bundlePath,
            startupError: model.startupError,
            signingEvaluation: model.signingEvaluation,
            permissions: model.permissions,
            pendingRecheckReport: model.pendingRecheckReport,
            safeModeReason: model.safeModeReason,
            eventTaps: model.activeEventTaps,
            audioDevice: model.audioDevice,
            micResult: model.micResult,
            screenResult: model.screenResult,
            dryRunResult: model.dryRunResult,
            config: model.configSnapshot
        )
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(report, forType: .string)
        model.copiedReportNotice = "已复制脱敏报告"
        model.statusMessage = "已复制脱敏报告"
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.0))
            self?.model.copiedReportNotice = nil
        }
    }

    public func windowWillClose(_ notification: Notification) {
        audioPlayer?.stop()
        audioPlayer = nil
        model.isPlayingLastWAV = false
        NSApp.setActivationPolicy(.accessory)
    }
}
