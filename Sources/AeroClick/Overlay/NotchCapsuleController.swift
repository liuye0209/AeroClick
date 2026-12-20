import AppKit
import CoreGraphics
import Foundation
import SwiftUI

/// Pure snapshot of a macOS screen's geometry used to position the Notch Capsule deterministically.
public struct NotchDisplayMetrics: Sendable, Equatable {
    public let frame: CGRect
    public let visibleFrame: CGRect
    public let safeTopInset: CGFloat
    public let auxiliaryTopLeftWidth: CGFloat
    public let auxiliaryTopRightWidth: CGFloat
    public let isBuiltin: Bool
    public let menuBarThickness: CGFloat

    public init(
        frame: CGRect,
        visibleFrame: CGRect,
        safeTopInset: CGFloat,
        auxiliaryTopLeftWidth: CGFloat = 0,
        auxiliaryTopRightWidth: CGFloat = 0,
        isBuiltin: Bool = false,
        menuBarThickness: CGFloat = 24
    ) {
        self.frame = frame
        self.visibleFrame = visibleFrame
        self.safeTopInset = safeTopInset
        self.auxiliaryTopLeftWidth = auxiliaryTopLeftWidth
        self.auxiliaryTopRightWidth = auxiliaryTopRightWidth
        self.isBuiltin = isBuiltin
        self.menuBarThickness = menuBarThickness
    }

    @MainActor
    public static func from(screen: NSScreen) -> NotchDisplayMetrics {
        let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) }
        let isBuiltin = displayID.map { CGDisplayIsBuiltin($0) != 0 } ?? false
        return NotchDisplayMetrics(
            frame: screen.frame,
            visibleFrame: screen.visibleFrame,
            safeTopInset: screen.safeAreaInsets.top,
            auxiliaryTopLeftWidth: screen.auxiliaryTopLeftArea?.width ?? 0,
            auxiliaryTopRightWidth: screen.auxiliaryTopRightArea?.width ?? 0,
            isBuiltin: isBuiltin,
            menuBarThickness: max(22, NSStatusBar.system.thickness)
        )
    }
}

/// Pure coordinate calculator for positioning the independent Notch Capsule directly below the MacBook notch
/// (or top-center below the menu bar on non-notch / clamshell external displays).
public enum NotchCapsuleGeometry: Sendable {
    public static let verticalGapBelowNotch: CGFloat = 6
    public static let horizontalEdgePadding: CGFloat = 12

    /// Prefers the built-in MacBook display when present; falls back to primary/first display in clamshell mode.
    public static func selectPreferredDisplay(
        from displays: [NotchDisplayMetrics],
        mainDisplayFrame: CGRect? = nil
    ) -> NotchDisplayMetrics? {
        if let builtin = displays.first(where: \.isBuiltin) {
            return builtin
        }
        if let mainDisplayFrame,
           let main = displays.first(where: { $0.frame == mainDisplayFrame })
        {
            return main
        }
        return displays.first
    }

    /// Computes the AppKit global window frame (bottom-left origin) for the capsule panel.
    /// Uses only widths of `auxiliaryTopLeftArea` / `auxiliaryTopRightArea` relative to `frame`.
    public static func computeCapsuleFrame(
        size: CGSize,
        on metrics: NotchDisplayMetrics
    ) -> CGRect {
        let f = metrics.frame
        let centerX: CGFloat
        let topEdgeY: CGFloat

        if metrics.safeTopInset > 0 {
            let hasAuxiliary = metrics.auxiliaryTopLeftWidth > 0 && metrics.auxiliaryTopRightWidth > 0
            if hasAuxiliary {
                let notchMinX = f.minX + metrics.auxiliaryTopLeftWidth
                let notchWidth = max(0, f.width - metrics.auxiliaryTopLeftWidth - metrics.auxiliaryTopRightWidth)
                centerX = notchMinX + notchWidth * 0.5
            } else {
                centerX = f.midX
            }
            topEdgeY = f.maxY - metrics.safeTopInset - verticalGapBelowNotch
        } else {
            centerX = f.midX
            let menuBarAutoHidden = abs(metrics.visibleFrame.maxY - f.maxY) < 1.0
            if menuBarAutoHidden {
                topEdgeY = f.maxY - metrics.menuBarThickness - verticalGapBelowNotch
            } else {
                topEdgeY = metrics.visibleFrame.maxY - verticalGapBelowNotch
            }
        }

        let minX = f.minX + horizontalEdgePadding
        let maxX = max(minX, f.maxX - size.width - horizontalEdgePadding)
        let originX = min(max(centerX - size.width * 0.5, minX), maxX)
        let originY = topEdgeY - size.height

        return CGRect(
            x: originX.rounded(),
            y: originY.rounded(),
            width: ceil(size.width),
            height: ceil(size.height)
        )
    }
}

public enum NotchCapsuleTone: Sendable, Equatable {
    case listening
    case working
    case confirming
    case warning
    case success
    case neutral

    public static func infer(from text: String, pinned: Bool) -> NotchCapsuleTone {
        if text.contains("聆听") || text.contains("🎙") {
            return .listening
        }
        if text.contains("需确认") || text.contains("↵") {
            return .confirming
        }
        if text.contains("安全模式") || text.contains("失败") || text.contains("冲突") || text.contains("缺少") || text.contains("过低") || text.contains("全零") || text.contains("暂停") {
            return .warning
        }
        if text.contains("✓") || text.contains("已就绪") {
            return .success
        }
        if pinned || text.contains("识别中") || text.contains("执行中") || text.contains("⏳") {
            return .working
        }
        return .neutral
    }
}

@MainActor
@Observable
public final class NotchCapsuleState {
    public var text: String?
    public var tone: NotchCapsuleTone = .neutral
    public var isPinned: Bool = false

    public var isVisible: Bool {
        guard let text else { return false }
        return !text.isEmpty
    }

    public init() {}
}

@MainActor
protocol NotchCapsuleWindowControlling: AnyObject {
    var frame: CGRect { get }
    var level: NSWindow.Level { get }
    var hidesOnDeactivate: Bool { get }
    var canBecomeKey: Bool { get }
    var isFloatingPanel: Bool { get }
    func setFrame(_ frameRect: CGRect, display flag: Bool)
    func orderFrontRegardless()
    func orderOut(_ sender: Any?)
}

/// Non-activating borderless floating panel anchored beneath the MacBook notch at `.statusBar` level.
/// Decoupled completely from the fullscreen `OverlayPanel`.
@MainActor
final class NotchCapsulePanel: NSPanel, NotchCapsuleWindowControlling {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(contentRect: CGRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isMovable = false
        isMovableByWindowBackground = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        ignoresMouseEvents = false
    }
}

/// Hosting view overriding `acceptsFirstMouse(for:)` so clicking the capsule while another app is active
/// immediately triggers emergency stop on the very first click without stealing focus.
@MainActor
final class NotchCapsuleHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

private struct NotchCapsuleView: View {
    let state: NotchCapsuleState
    let onEmergencyStop: () -> Void

    var body: some View {
        Group {
            if let text = state.text, !text.isEmpty {
                Button(action: onEmergencyStop) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(indicatorColor)
                            .frame(width: 7, height: 7)

                        Text(text)
                            .font(.system(size: 12.5, weight: .medium, design: .default))
                            .foregroundStyle(Color.white.opacity(0.95))
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if state.isPinned {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(Color.white.opacity(0.62))
                                .padding(.leading, 2)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color(red: 0.06, green: 0.07, blue: 0.09).opacity(0.92))
                            .overlay(
                                Capsule(style: .continuous)
                                    .strokeBorder(borderColor, lineWidth: 1)
                            )
                    )
                    .shadow(color: .black.opacity(0.32), radius: 10, y: 4)
                }
                .buttonStyle(.plain)
                .help(state.isPinned ? "点击急停 (Esc)" : "AeroClick 状态")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var indicatorColor: Color {
        switch state.tone {
        case .listening:
            return Color(red: 0.16, green: 0.84, blue: 0.62)
        case .working:
            return Color(red: 0.96, green: 0.72, blue: 0.22)
        case .confirming:
            return Color(red: 0.98, green: 0.56, blue: 0.18)
        case .warning:
            return Color(red: 0.94, green: 0.34, blue: 0.32)
        case .success:
            return Color(red: 0.20, green: 0.78, blue: 0.76)
        case .neutral:
            return Color.white.opacity(0.75)
        }
    }

    private var borderColor: Color {
        switch state.tone {
        case .listening:
            return Color(red: 0.16, green: 0.84, blue: 0.62).opacity(0.38)
        case .confirming, .warning:
            return Color(red: 0.96, green: 0.52, blue: 0.24).opacity(0.45)
        default:
            return Color.white.opacity(0.14)
        }
    }
}

/// Independent Notch Capsule controller conforming to `SilentHUDFeedback`.
/// Strictly orders out when idle, debounces screen parameter changes by 200ms,
/// and re-asserts visibility across full-screen Space switches.
@MainActor
public final class NotchCapsuleController: NSObject, SilentHUDFeedback {
    public static let screenChangeDebounceNanoseconds: UInt64 = 200_000_000 // 200 ms

    public let state: NotchCapsuleState
    public private(set) var isVisible: Bool = false
    public var onEmergencyStopRequested: (@MainActor () -> Void)?

    private let panel: any NotchCapsuleWindowControlling
    private let metricsProvider: @MainActor () -> NotchDisplayMetrics
    private var dismissTask: Task<Void, Never>?
    private var screenChangeDebounceTask: Task<Void, Never>?
    private var statusToken: UInt64 = 0

    public convenience init(
        state: NotchCapsuleState = NotchCapsuleState(),
        onEmergencyStopRequested: (@MainActor () -> Void)? = nil
    ) {
        let initialFrame = CGRect(x: 0, y: 0, width: 220, height: 36)
        let realPanel = NotchCapsulePanel(contentRect: initialFrame)
        let controllerBox = StopHandlerBox()
        let hostingView = NotchCapsuleHostingView(
            rootView: NotchCapsuleView(state: state) {
                controllerBox.handler?()
            }
        )
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        realPanel.contentView = hostingView

        self.init(
            state: state,
            panel: realPanel,
            metricsProvider: { Self.resolveLiveDisplayMetrics() }
        )
        self.onEmergencyStopRequested = onEmergencyStopRequested
        controllerBox.handler = { [weak self] in
            self?.handleCapsuleClicked()
        }
    }

    init(
        state: NotchCapsuleState,
        panel: any NotchCapsuleWindowControlling,
        metricsProvider: @escaping @MainActor () -> NotchDisplayMetrics
    ) {
        self.state = state
        self.panel = panel
        self.metricsProvider = metricsProvider
        super.init()

        panel.orderOut(nil)
        isVisible = false

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleActiveSpaceNotification),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    @objc nonisolated private func handleActiveSpaceNotification() {
        Task { @MainActor [weak self] in
            self?.handleActiveSpaceDidChange()
        }
    }

    public func showStatus(_ text: String, durationSeconds: Double?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            clear()
            return
        }

        dismissTask?.cancel()
        dismissTask = nil
        statusToken &+= 1
        let currentToken = statusToken

        let pinned = (durationSeconds == nil)
        state.text = trimmed
        state.isPinned = pinned
        state.tone = NotchCapsuleTone.infer(from: trimmed, pinned: pinned)

        repositionPanel(for: trimmed, isPinned: pinned)
        panel.orderFrontRegardless()
        isVisible = true

        if let durationSeconds, durationSeconds > 0 {
            let delayNs = UInt64(max(0.02, durationSeconds) * 1_000_000_000)
            dismissTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled, let self, self.statusToken == currentToken else { return }
                self.clear()
            }
        }
    }

    public func showStartupHUD(triggerDisplay: String = "右 ⌥", mode: VoiceTriggerMode = .tapToTalk) {
        showStatus("AeroClick 已就绪 (\(mode.hint) \(triggerDisplay))", durationSeconds: 1.5)
    }

    public func clear() {
        dismissTask?.cancel()
        dismissTask = nil
        statusToken &+= 1
        state.text = nil
        state.isPinned = false
        state.tone = .neutral
        if isVisible {
            panel.orderOut(nil)
            isVisible = false
        }
    }

    public func handleCapsuleClicked() {
        if state.isPinned {
            onEmergencyStopRequested?()
        } else {
            clear()
        }
    }

    @objc private func handleScreenParametersChanged() {
        screenChangeDebounceTask?.cancel()
        screenChangeDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.screenChangeDebounceNanoseconds)
            guard !Task.isCancelled, let self else { return }
            if let text = self.state.text, !text.isEmpty {
                self.repositionPanel(for: text, isPinned: self.state.isPinned)
            }
        }
    }

    private func handleActiveSpaceDidChange() {
        guard isVisible, let text = state.text, !text.isEmpty else { return }
        repositionPanel(for: text, isPinned: state.isPinned)
        panel.orderFrontRegardless()
    }

    private func repositionPanel(for text: String, isPinned: Bool) {
        let metrics = metricsProvider()
        let size = Self.estimatedCapsuleSize(for: text, isPinned: isPinned, maxScreenWidth: metrics.frame.width)
        let targetFrame = NotchCapsuleGeometry.computeCapsuleFrame(size: size, on: metrics)
        if panel.frame != targetFrame {
            panel.setFrame(targetFrame, display: true)
        }
    }

    static func estimatedCapsuleSize(for text: String, isPinned: Bool, maxScreenWidth: CGFloat) -> CGSize {
        let font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        let measuredWidth = (text as NSString).size(withAttributes: [.font: font]).width
        let extraChrome: CGFloat = 14 + 14 + 7 + 8 + (isPinned ? 18 : 0) + 12
        let maxWidth = max(240, min(520, maxScreenWidth - 32))
        let width = min(max(132, ceil(measuredWidth + extraChrome)), maxWidth)
        return CGSize(width: width, height: 36)
    }

    private static func resolveLiveDisplayMetrics() -> NotchDisplayMetrics {
        let screens = NSScreen.screens
        let allMetrics = screens.map { NotchDisplayMetrics.from(screen: $0) }
        if let preferred = NotchCapsuleGeometry.selectPreferredDisplay(
            from: allMetrics,
            mainDisplayFrame: NSScreen.main?.frame
        ) {
            return preferred
        }
        return NotchDisplayMetrics(
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 863),
            safeTopInset: 0
        )
    }
}

@MainActor
private final class StopHandlerBox {
    var handler: (@MainActor () -> Void)?
}
