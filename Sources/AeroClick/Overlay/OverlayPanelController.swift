import AppKit
import CoreGraphics
import SwiftUI

@MainActor
protocol OverlayWindowControlling: AnyObject {
    var frame: CGRect { get }
    var ignoresMouseEvents: Bool { get set }
    var windowNumber: Int { get }
    func setFrame(_ frameRect: CGRect, display flag: Bool)
    func orderFrontRegardless()
    func orderOut(_ sender: Any?)
}

/// Non-activating transparent borderless panel that sits above normal and full-screen spaces
/// without stealing focus or capturing mouse events in default passthrough mode.
@MainActor
final class OverlayPanel: NSPanel, OverlayWindowControlling {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(contentRect: CGRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovable = false
        isMovableByWindowBackground = false
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.assistiveTechHighWindow)))
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }
}

@MainActor
public final class OverlayPanelController: NSObject {
    public let state: OverlayState
    public private(set) var isPanelVisible: Bool = false
    private let panel: any OverlayWindowControlling
    private var currentScreen: NSScreen?

    public convenience init(state: OverlayState = OverlayState()) {
        let screen = Self.resolveActiveScreen()
        let initialFrame = screen?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let realPanel = OverlayPanel(contentRect: initialFrame)
        let hostingView = NSHostingView(rootView: OverlayCanvasView(state: state))
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        realPanel.contentView = hostingView
        self.init(state: state, window: realPanel, initialScreen: screen)
    }

    init(
        state: OverlayState,
        window: any OverlayWindowControlling,
        initialScreen: NSScreen? = nil
    ) {
        self.state = state
        self.panel = window
        self.currentScreen = initialScreen
        super.init()

        self.state.onVisibilityChanged = { [weak self] visible in
            self?.applyPanelVisibility(visible)
        }

        if state.hasVisibleContent {
            applyPanelVisibility(true)
        } else {
            panel.orderOut(nil)
            isPanelVisible = false
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    @objc private func handleScreenParametersChanged() {
        syncToActiveScreen()
    }

    /// Stable CGWindowID used by `SCContentFilter` to exclude AeroClick's own overlay.
    public var windowID: CGWindowID {
        CGWindowID(panel.windowNumber)
    }

    public var currentDisplayBounds: DisplayBounds {
        let screen = currentScreen ?? Self.resolveActiveScreen()
        if let screen {
            return DisplayBounds.from(screen: screen)
        }
        return DisplayBounds(
            frame: panel.frame,
            visibleFrame: panel.frame,
            primaryScreenHeight: panel.frame.height,
            safeTopInset: 0
        )
    }

    public func syncToActiveScreen() {
        guard let screen = Self.resolveActiveScreen() else { return }
        currentScreen = screen
        if panel.frame != screen.frame {
            panel.setFrame(screen.frame, display: true)
        }
        if state.hasVisibleContent && !isPanelVisible {
            panel.orderFrontRegardless()
            isPanelVisible = true
        }
    }

    public func setInteractionMode(_ mode: OverlayInteractionMode) {
        state.interactionMode = mode
        panel.ignoresMouseEvents = (mode == .passthrough)
        if mode == .passthrough {
            state.clearAnnotations()
        }
        applyPanelVisibility(state.hasVisibleContent)
    }

    public func playDemo() {
        syncToActiveScreen()
        state.playDemo(on: currentDisplayBounds)
        applyPanelVisibility(state.hasVisibleContent)
    }

    public func showTransientHUD(
        _ text: String,
        durationSeconds: Double = 1.5,
        clearAllOnDismiss: Bool = false
    ) {
        syncToActiveScreen()
        state.showTransientHUD(
            text,
            on: currentDisplayBounds,
            durationSeconds: durationSeconds,
            clearAllOnDismiss: clearAllOnDismiss
        )
        applyPanelVisibility(state.hasVisibleContent)
    }

    public func showPinnedHUD(_ text: String) {
        syncToActiveScreen()
        let display = currentDisplayBounds
        let anchor = CoordinateMapper.normalizedToOverlayLocal(NormalizedPoint(x: 500, y: 72), on: display)
        state.showSubtitle(text, anchor: anchor, display: display)
        applyPanelVisibility(state.hasVisibleContent)
    }

    public func showStartupHUD(hotkeyDisplay: String = "右 ⌥") {
        showTransientHUD("AeroClick 已就绪 (按住 \(hotkeyDisplay))", durationSeconds: 1.5)
    }

    public func clearAll() {
        state.clearAll()
        applyPanelVisibility(state.hasVisibleContent)
    }

    private func applyPanelVisibility(_ visible: Bool) {
        if visible {
            if let screen = Self.resolveActiveScreen() {
                currentScreen = screen
                if panel.frame != screen.frame {
                    panel.setFrame(screen.frame, display: true)
                }
            }
            if !isPanelVisible {
                panel.orderFrontRegardless()
                isPanelVisible = true
            }
        } else {
            if isPanelVisible {
                panel.orderOut(nil)
                isPanelVisible = false
            }
        }
    }

    private static func resolveActiveScreen() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        if let screenUnderCursor = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) }) {
            return screenUnderCursor
        }
        return NSScreen.main ?? NSScreen.screens.first
    }
}

extension OverlayPanelController: SilentHUDFeedback {
    public func showStatus(_ text: String, durationSeconds: Double?) {
        if let durationSeconds {
            showTransientHUD(text, durationSeconds: durationSeconds)
        } else {
            showPinnedHUD(text)
        }
    }

    public func clear() {
        clearAll()
    }
}
