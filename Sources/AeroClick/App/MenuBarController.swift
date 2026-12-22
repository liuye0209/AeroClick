import AppKit
import Darwin
import Foundation
import OSLog

@MainActor
public final class MenuBarController: NSObject, NSMenuDelegate {
    private static let logger = Logger(subsystem: "com.local.aeroclick", category: "MenuBar")
    private let statusItem: NSStatusItem
    private let overlayController: OverlayPanelController
    private let hudFeedback: any SilentHUDFeedback
    private let triggerDisplay: String
    private var stateMachine: AssistantStateMachine
    private var config: AppConfig
    private let configLoadFailed: Bool
    private var inspectTask: Task<Void, Never>?
    public var onOpenControlPanel: (@MainActor () -> Void)?
    public var onListenRequested: (@MainActor () -> Void)?
    public var onSafetyModeChanged: (@MainActor (ExecutionSafetyMode) -> Void)?

    private let history = NSMenu(title: "动作流水")
    private let menu = NSMenu()
    private let statusHeaderItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let memoryItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let safetyModeItem = NSMenuItem(title: "", action: #selector(toggleSafetyMode), keyEquivalent: "")
    private let annotationModeItem = NSMenuItem(title: "", action: #selector(toggleAnnotationMode), keyEquivalent: "")

    private let axPermissionItem = NSMenuItem(title: "", action: #selector(openAccessibilitySettings), keyEquivalent: "")
    private let screenPermissionItem = NSMenuItem(title: "", action: #selector(openScreenRecordingSettings), keyEquivalent: "")
    private let micPermissionItem = NSMenuItem(title: "", action: #selector(openMicrophoneSettings), keyEquivalent: "")

    public init(
        overlayController: OverlayPanelController,
        hudFeedback: (any SilentHUDFeedback)? = nil,
        triggerDisplay: String = "右 ⌥",
        config: AppConfig,
        configLoadFailed: Bool = false,
        stateMachine: AssistantStateMachine = AssistantStateMachine()
    ) {
        self.overlayController = overlayController
        self.hudFeedback = hudFeedback ?? overlayController
        self.triggerDisplay = triggerDisplay
        self.config = config
        self.configLoadFailed = configLoadFailed
        self.stateMachine = stateMachine
        self.stateMachine.setSafetyMode(config.interactionMode)
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        configureStatusButton()
        buildMenu()
        refreshMenuState()
    }

    private func configureStatusButton() {
        statusItem.isVisible = true
        statusItem.autosaveName = "AeroClickStatusItem"
        guard let button = statusItem.button else { return }
        let candidateSymbols = ["cursorarrow.motionlines", "cursorarrow.rays", "sparkles"]
        let image = candidateSymbols.compactMap {
            NSImage(systemSymbolName: $0, accessibilityDescription: "AeroClick")
        }.first
        if let image {
            image.isTemplate = true
            button.image = image
            button.title = ""
        } else {
            button.title = "AC"
        }
        button.toolTip = "AeroClick — 静默语音直控 (\(config.voice.triggerMode.hint) \(triggerDisplay))"
    }

    private func buildMenu() {
        menu.delegate = self

        statusHeaderItem.isEnabled = false
        memoryItem.isEnabled = false
        menu.addItem(statusHeaderItem)
        menu.addItem(memoryItem)

        let pttItem = NSMenuItem(title: "开始语音聆听 (\(config.voice.triggerMode.hint) \(triggerDisplay))", action: #selector(startVoiceListening), keyEquivalent: "")
        pttItem.target = self
        menu.addItem(pttItem)
        menu.addItem(withTitle: history.title, action: nil, keyEquivalent: "").submenu = history
        menu.addItem(.separator())

        let panelItem = NSMenuItem(title: "打开控制面板 (AeroClick Panel)", action: #selector(openControlPanel), keyEquivalent: "p")
        panelItem.keyEquivalentModifierMask = [.command]
        panelItem.target = self
        menu.addItem(panelItem)
        menu.addItem(.separator())

        safetyModeItem.target = self
        if !configLoadFailed { menu.addItem(safetyModeItem) }

        annotationModeItem.target = self
        menu.addItem(annotationModeItem)

        let inspectTreeItem = NSMenuItem(title: "Inspect Active Window (⌥⌘I)", action: #selector(inspectUITree), keyEquivalent: "i")
        inspectTreeItem.keyEquivalentModifierMask = [.option, .command]
        inspectTreeItem.target = self
        menu.addItem(inspectTreeItem)

        let demoItem = NSMenuItem(title: "Demo Overlay Animation (⌥⌘D)", action: #selector(runDemoOverlay), keyEquivalent: "d")
        demoItem.keyEquivalentModifierMask = [.option, .command]
        demoItem.target = self
        menu.addItem(demoItem)

        let clearItem = NSMenuItem(title: "Clear Overlay", action: #selector(clearOverlay), keyEquivalent: "k")
        clearItem.target = self
        menu.addItem(clearItem)

        menu.addItem(.separator())

        let permissionsHeader = NSMenuItem(title: "Permissions (Click to Configure)", action: nil, keyEquivalent: "")
        permissionsHeader.isEnabled = false
        menu.addItem(permissionsHeader)

        axPermissionItem.target = self
        screenPermissionItem.target = self
        micPermissionItem.target = self
        menu.addItem(axPermissionItem)
        menu.addItem(screenPermissionItem)
        menu.addItem(micPermissionItem)

        menu.addItem(.separator())

        let openConfigItem = NSMenuItem(title: "Open Config (~/.config/aeroclick)", action: #selector(openConfigFolder), keyEquivalent: ",")
        openConfigItem.target = self
        menu.addItem(openConfigItem)

        let quitItem = NSMenuItem(title: "Quit AeroClick", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    public func menuWillOpen(_ menu: NSMenu) {
        history.removeAllItems()
        let entries = ActionJournal.shared.entries
        for entry in entries.isEmpty ? ["暂无动作"] : entries.reversed() {
            history.addItem(withTitle: entry, action: nil, keyEquivalent: "")
        }
        refreshMenuState()
    }

    private func refreshMenuState() {
        let modeLabel = stateMachine.safetyMode == .guideOnly ? "Guide Only" : "Execute"
        statusHeaderItem.title = "AeroClick · \(stateMachine.phase.rawValue.capitalized) (\(modeLabel))"

        if let rssMB = Self.currentResidentMemoryMB() {
            memoryItem.title = String(format: "Memory: %.1f MB (Idle Target < 80 MB)", rssMB)
        } else {
            memoryItem.title = "Memory: N/A"
        }

        safetyModeItem.title = stateMachine.safetyMode == .guideOnly
            ? "Switch to Execute Mode"
            : "Switch to Guide Only Mode"

        annotationModeItem.title = stateMachine.overlayMode == .passthrough
            ? "Enable Screen Annotation Mode"
            : "Disable Screen Annotation Mode (Passthrough)"

        let permissions = PermissionManager.currentSnapshot()
        axPermissionItem.title = "\(permissions.accessibilityGranted ? "✓" : "○") Accessibility"
        screenPermissionItem.title = "\(permissions.screenRecordingGranted ? "✓" : "○") Screen Recording"
        micPermissionItem.title = "\(permissions.microphoneGranted ? "✓" : "○") Microphone"
    }

    @objc private func toggleSafetyMode() {
        guard !configLoadFailed else { return }
        stateMachine.toggleSafetyMode()
        config.interactionMode = stateMachine.safetyMode
        onSafetyModeChanged?(stateMachine.safetyMode)
        do {
            try AppConfigStore.save(config)
        } catch {
            Self.logger.error("Failed to persist safety mode: \(String(describing: error), privacy: .public)")
        }
        refreshMenuState()
    }

    @objc private func toggleAnnotationMode() {
        stateMachine.toggleOverlayMode()
        overlayController.setInteractionMode(stateMachine.overlayMode)
        refreshMenuState()
    }

    public func triggerDemoOverlay() {
        overlayController.playDemo()
    }

    public func triggerSmartInspect() {
        inspectUITree()
    }

    @objc private func inspectUITree() {
        inspectTask?.cancel()
        overlayController.syncToActiveScreen()
        let display = overlayController.currentDisplayBounds
        let permissions = PermissionGate.shared.currentSnapshot()
        let permissionDecision = PermissionGate.evaluateInspectPermissions(
            permissions,
            needsScreenRecording: true
        )
        switch permissionDecision {
        case let .missingBoth(message):
            overlayController.clearAll()
            hudFeedback.showStatus(message, durationSeconds: 3.5)
            // Single-latch: request only Accessibility first (never concurrent popups)
            Task { @MainActor in
                _ = await PermissionGate.shared.request(.accessibility, openSettingsAfterPrompt: true)
            }
            AeroLogger.tcc.warning("Inspect skipped: missing Accessibility and Screen Recording permissions")
            return
        case let .missingAccessibility(message):
            overlayController.clearAll()
            hudFeedback.showStatus(message, durationSeconds: 3.5)
            Task { @MainActor in
                _ = await PermissionGate.shared.request(.accessibility, openSettingsAfterPrompt: true)
            }
            AeroLogger.tcc.warning("Inspect skipped: missing Accessibility permission")
            return
        case let .missingScreenRecording(message):
            overlayController.clearAll()
            hudFeedback.showStatus(message, durationSeconds: 3.5)
            Task { @MainActor in
                _ = await PermissionGate.shared.request(.screenRecording, openSettingsAfterPrompt: true)
            }
            AeroLogger.tcc.warning("Inspect skipped: missing Screen Recording permission")
            return
        case .allowed:
            break
        }

        let excludedID = overlayController.windowID
        inspectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let compiled = await PerceptionCompiler.compileActiveWindow(
                excludingWindowID: excludedID,
                display: display,
                includeOCR: true
            )
            guard !Task.isCancelled else { return }

            let windowSuffix = compiled.windowTitle.map { " — \($0)" } ?? ""
            let ocrMs = Int(compiled.ocrElapsedMilliseconds.rounded())
            let axTag = compiled.axTimedOutOrUnavailable ? "AX 超时/无" : "AX \(compiled.axNodeCount)"
            let header = "# \(compiled.appName)\(windowSuffix) | SoM \(compiled.fusedElementCount) nodes (\(axTag) + OCR \(compiled.ocrLineCount)) | OCR \(ocrMs)ms"
            let payload = compiled.manifest.isEmpty ? header : "\(header)\n\(compiled.manifest)"

            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(payload, forType: .string)

            Self.logger.info("\(header, privacy: .public)")

            self.overlayController.clearAll()
            for element in compiled.elementMap.elements.prefix(40) {
                let mappedRect = CoordinateMapper.normalizedRectToOverlayLocal(element.normalizedFrame, on: display)
                let localRect: CGRect
                if mappedRect.width >= 4 && mappedRect.height >= 4 {
                    localRect = mappedRect
                } else {
                    let center = CoordinateMapper.normalizedToOverlayLocal(element.normalizedCenter, on: display)
                    localRect = CGRect(x: center.x - 14, y: center.y - 14, width: 28, height: 28)
                }
                self.overlayController.state.showBox(localRect, label: "[\(element.id)] \(element.kind.rawValue)")
            }

            let hudText = "SoM: \(compiled.fusedElementCount) 节点 (\(axTag)+OCR \(compiled.ocrLineCount)) · \(ocrMs)ms"
            self.overlayController.showTransientHUD(
                hudText,
                durationSeconds: 1.5,
                clearAllOnDismiss: true
            )
        }
    }

    @objc private func runDemoOverlay() {
        triggerDemoOverlay()
    }

    @objc private func clearOverlay() {
        overlayController.clearAll()
    }

    @objc private func openAccessibilitySettings() {
        Task { @MainActor in
            _ = await PermissionGate.shared.request(.accessibility, openSettingsAfterPrompt: true)
        }
    }

    @objc private func openScreenRecordingSettings() {
        Task { @MainActor in
            _ = await PermissionGate.shared.request(.screenRecording, openSettingsAfterPrompt: true)
        }
    }

    @objc private func openMicrophoneSettings() {
        Task { @MainActor in
            _ = await PermissionGate.shared.request(.microphone, openSettingsAfterPrompt: true)
        }
    }

    @objc private func startVoiceListening() {
        onListenRequested?()
    }

    @objc private func openControlPanel() {
        onOpenControlPanel?()
    }

    public func triggerOpenConfigFolder() {
        openConfigFolder()
    }

    @objc private func openConfigFolder() {
        let configURL = AppConfigStore.defaultConfigURL
        if configLoadFailed && !FileManager.default.fileExists(atPath: configURL.path) {
            NSWorkspace.shared.open(configURL.deletingLastPathComponent())
            return
        }
        if !FileManager.default.fileExists(atPath: configURL.path) {
            do {
                try AppConfigStore.save(config, to: configURL)
            } catch {
                Self.logger.error("Failed to create initial config file: \(String(describing: error), privacy: .public)")
            }
        }
        NSWorkspace.shared.activateFileViewerSelecting([configURL])
    }

    @objc private func quitApp() {
        overlayController.clearAll()
        NSApplication.shared.terminate(nil)
    }

    private static func currentResidentMemoryMB() -> Double? {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return Double(info.resident_size) / (1024.0 * 1024.0)
    }
}
