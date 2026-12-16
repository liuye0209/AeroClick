import AppKit
import CoreGraphics
import SwiftUI

/// Non-activating transparent borderless panel that sits above normal and full-screen spaces
/// without stealing focus or capturing mouse events in default passthrough mode.
@MainActor
final class OverlayPanel: NSPanel {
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
    private let panel: OverlayPanel
    private var currentScreen: NSScreen?

    public init(state: OverlayState = OverlayState()) {
        self.state = state
        let screen = Self.resolveActiveScreen()
        self.currentScreen = screen
        let initialFrame = screen?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        self.panel = OverlayPanel(contentRect: initialFrame)
        super.init()

        let hostingView = NSHostingView(rootView: OverlayCanvasView(state: state))
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = hostingView
        panel.orderFrontRegardless()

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

    /// Stable CGWindowID used by Milestone 2's `SCContentFilter` to exclude AeroClick's own overlay.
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
        panel.orderFrontRegardless()
    }

    public func setInteractionMode(_ mode: OverlayInteractionMode) {
        state.interactionMode = mode
        panel.ignoresMouseEvents = (mode == .passthrough)
        if mode == .passthrough {
            state.clearAnnotations()
        }
    }

    public func playDemo() {
        syncToActiveScreen()
        state.playDemo(on: currentDisplayBounds)
    }

    public func clearAll() {
        state.clearAll()
    }

    private static func resolveActiveScreen() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        if let screenUnderCursor = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) }) {
            return screenUnderCursor
        }
        return NSScreen.main ?? NSScreen.screens.first
    }
}
