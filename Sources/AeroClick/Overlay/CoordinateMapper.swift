import AppKit
import CoreGraphics

/// Screen geometry snapshot in AppKit global coordinates (origin at primary display's bottom-left, Y upward),
/// paired with the primary display's height for deterministic conversion to Quartz/AX coordinates.
public struct DisplayBounds: Sendable, Equatable {
    public let frame: CGRect
    public let visibleFrame: CGRect
    public let primaryScreenHeight: CGFloat
    public let safeTopInset: CGFloat

    public init(
        frame: CGRect,
        visibleFrame: CGRect,
        primaryScreenHeight: CGFloat,
        safeTopInset: CGFloat = 0
    ) {
        self.frame = frame
        self.visibleFrame = visibleFrame
        self.primaryScreenHeight = primaryScreenHeight
        self.safeTopInset = max(0, safeTopInset)
    }

    @MainActor
    public static func from(screen: NSScreen, primaryScreen: NSScreen? = nil) -> DisplayBounds {
        let primary = primaryScreen ?? NSScreen.screens.first ?? screen
        return DisplayBounds(
            frame: screen.frame,
            visibleFrame: screen.visibleFrame,
            primaryScreenHeight: primary.frame.height,
            safeTopInset: screen.safeAreaInsets.top
        )
    }
}

/// Normalized coordinate in `0...1000` top-left display space (matching AI JSON action schema).
public struct NormalizedPoint: Codable, Sendable, Equatable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public func clamped() -> NormalizedPoint {
        NormalizedPoint(
            x: Self.clampAxis(x),
            y: Self.clampAxis(y)
        )
    }

    private static func clampAxis(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1000)
    }
}

/// Normalized bounding rectangle in `0...1000` top-left display space.
public struct NormalizedRect: Codable, Sendable, Equatable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public func clamped() -> NormalizedRect {
        let safeX = x.isFinite ? min(max(x, 0), 1000) : 0
        let safeY = y.isFinite ? min(max(y, 0), 1000) : 0
        let safeW = width.isFinite ? min(max(width, 0), 1000 - safeX) : 0
        let safeH = height.isFinite ? min(max(height, 0), 1000 - safeY) : 0
        return NormalizedRect(x: safeX, y: safeY, width: safeW, height: safeH)
    }
}

/// Pure, thread-safe coordinate transformations between:
/// - Normalized AI space (`0...1000`, top-left origin per display)
/// - AX / Quartz / ScreenCaptureKit global space (top-left origin of primary display, Y downward)
/// - AppKit global space (bottom-left origin of primary display, Y upward)
/// - SwiftUI Overlay local space (top-left origin inside target display's `NSPanel`)
public enum CoordinateMapper: Sendable {
    public static func axToAppKit(_ point: CGPoint, primaryScreenHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryScreenHeight - point.y)
    }

    public static func appKitToAX(_ point: CGPoint, primaryScreenHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryScreenHeight - point.y)
    }

    public static func displayAXFrame(for display: DisplayBounds) -> CGRect {
        CGRect(
            x: display.frame.minX,
            y: display.primaryScreenHeight - display.frame.maxY,
            width: display.frame.width,
            height: display.frame.height
        )
    }

    public static func normalizedToAX(_ point: NormalizedPoint, on display: DisplayBounds) -> CGPoint {
        let clamped = point.clamped()
        let axFrame = displayAXFrame(for: display)
        return CGPoint(
            x: axFrame.minX + (CGFloat(clamped.x) / 1000.0) * axFrame.width,
            y: axFrame.minY + (CGFloat(clamped.y) / 1000.0) * axFrame.height
        )
    }

    public static func axToNormalized(_ point: CGPoint, on display: DisplayBounds) -> NormalizedPoint {
        let axFrame = displayAXFrame(for: display)
        guard axFrame.width > 0, axFrame.height > 0 else {
            return NormalizedPoint(x: 0, y: 0)
        }
        let nx = Double((point.x - axFrame.minX) / axFrame.width) * 1000.0
        let ny = Double((point.y - axFrame.minY) / axFrame.height) * 1000.0
        return NormalizedPoint(x: nx, y: ny).clamped()
    }

    public static func normalizedToAppKit(_ point: NormalizedPoint, on display: DisplayBounds) -> CGPoint {
        let axPoint = normalizedToAX(point, on: display)
        return axToAppKit(axPoint, primaryScreenHeight: display.primaryScreenHeight)
    }

    public static func normalizedToOverlayLocal(_ point: NormalizedPoint, on display: DisplayBounds) -> CGPoint {
        let clamped = point.clamped()
        return CGPoint(
            x: (CGFloat(clamped.x) / 1000.0) * display.frame.width,
            y: (CGFloat(clamped.y) / 1000.0) * display.frame.height
        )
    }

    public static func normalizedRectToOverlayLocal(_ rect: NormalizedRect, on display: DisplayBounds) -> CGRect {
        let clamped = rect.clamped()
        return CGRect(
            x: (CGFloat(clamped.x) / 1000.0) * display.frame.width,
            y: (CGFloat(clamped.y) / 1000.0) * display.frame.height,
            width: (CGFloat(clamped.width) / 1000.0) * display.frame.width,
            height: (CGFloat(clamped.height) / 1000.0) * display.frame.height
        )
    }

    public static func normalizedRectToAX(_ rect: NormalizedRect, on display: DisplayBounds) -> CGRect {
        let clamped = rect.clamped()
        let axFrame = displayAXFrame(for: display)
        return CGRect(
            x: axFrame.minX + (CGFloat(clamped.x) / 1000.0) * axFrame.width,
            y: axFrame.minY + (CGFloat(clamped.y) / 1000.0) * axFrame.height,
            width: (CGFloat(clamped.width) / 1000.0) * axFrame.width,
            height: (CGFloat(clamped.height) / 1000.0) * axFrame.height
        )
    }

    /// Clamps a local SwiftUI overlay point (e.g. floating subtitle bubble) inside the display's
    /// notch-safe region so HUD chrome never collides with the MacBook camera housing.
    public static func clampToSafeOverlayLocal(
        _ point: CGPoint,
        on display: DisplayBounds,
        margin: CGFloat = 12
    ) -> CGPoint {
        let minX = min(margin, display.frame.width)
        let maxX = max(minX, display.frame.width - margin)
        let minY = min(display.safeTopInset + margin, display.frame.height)
        let maxY = max(minY, display.frame.height - margin)
        return CGPoint(
            x: min(max(point.x, minX), maxX),
            y: min(max(point.y, minY), maxY)
        )
    }
}
