import AppKit
import Darwin
import Foundation
import OSLog

@MainActor
public final class MenuBarController: NSObject, NSMenuDelegate {
    private static let logger = Logger(subsystem: "com.local.aeroclick", category: "MenuBar")
    private let statusItem: NSStatusItem
    private let overlayController: OverlayPanelController
    private var stateMachine: AssistantStateMachine
    private var config: AppConfig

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
        config: AppConfig,
        stateMachine: AssistantStateMachine = AssistantStateMachine()
    ) {
        self.overlayController = overlayController
        self.config = config
        self.stateMachine = stateMachine
        self.stateMachine.setSafetyMode(config.interactionMode)
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        configureStatusButton()
        buildMenu()
        refreshMenuState()
    }

    private func configureStatusButton() {
        guard let button = statusItem.button else { return }
        let symbolName = "cursorarrow.motionlines"
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "AeroClick")
        image?.isTemplate = true
        button.image = image
        button.toolTip = "AeroClick — Desktop AI Assistant"
    }

    private func buildMenu() {
        menu.delegate = self

        statusHeaderItem.isEnabled = false
        memoryItem.isEnabled = false
        menu.addItem(statusHeaderItem)
        menu.addItem(memoryItem)
        menu.addItem(.separator())

        safetyModeItem.target = self
        menu.addItem(safetyModeItem)

        annotationModeItem.target = self
        menu.addItem(annotationModeItem)

        let demoItem = NSMenuItem(title: "Demo Overlay Animation", action: #selector(runDemoOverlay), keyEquivalent: "d")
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
        refreshMenuState()
    }

    private func refreshMenuState() {
        let modeLabel = stateMachine.safetyMode == .guideOnly ? "Guide Only" : "Authorized Execute"
        statusHeaderItem.title = "AeroClick · \(stateMachine.phase.rawValue.capitalized) (\(modeLabel))"

        if let rssMB = Self.currentResidentMemoryMB() {
            memoryItem.title = String(format: "Memory: %.1f MB (Idle Target < 80 MB)", rssMB)
        } else {
            memoryItem.title = "Memory: N/A"
        }

        safetyModeItem.title = stateMachine.safetyMode == .guideOnly
            ? "Switch to Authorized Execute Mode"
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
        stateMachine.toggleSafetyMode()
        config.interactionMode = stateMachine.safetyMode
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

    @objc private func runDemoOverlay() {
        overlayController.playDemo()
    }

    @objc private func clearOverlay() {
        overlayController.clearAll()
    }

    @objc private func openAccessibilitySettings() {
        PermissionManager.promptAccessibility()
        PermissionManager.openSystemSettings(for: .accessibility)
    }

    @objc private func openScreenRecordingSettings() {
        PermissionManager.promptScreenRecording()
        PermissionManager.openSystemSettings(for: .screenRecording)
    }

    @objc private func openMicrophoneSettings() {
        PermissionManager.promptMicrophone()
        PermissionManager.openSystemSettings(for: .microphone)
    }

    @objc private func openConfigFolder() {
        let configURL = AppConfigStore.defaultConfigURL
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
