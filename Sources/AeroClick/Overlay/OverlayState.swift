import CoreGraphics
import Foundation
import Observation

public enum OverlayGeometry: Sendable {
    public static func quadraticBezier(
        start: CGPoint,
        control: CGPoint,
        end: CGPoint,
        t: CGFloat
    ) -> CGPoint {
        let clampedT = min(max(t, 0), 1)
        let oneMinusT = 1 - clampedT
        let x = oneMinusT * oneMinusT * start.x
            + 2 * oneMinusT * clampedT * control.x
            + clampedT * clampedT * end.x
        let y = oneMinusT * oneMinusT * start.y
            + 2 * oneMinusT * clampedT * control.y
            + clampedT * clampedT * end.y
        return CGPoint(x: x, y: y)
    }

    /// Computes a gentle upward-lifted control point so cursor motion arcs naturally instead of skating linearly.
    public static func arcControlPoint(from start: CGPoint, to end: CGPoint) -> CGPoint {
        let midX = (start.x + end.x) * 0.5
        let midY = (start.y + end.y) * 0.5
        let distance = hypot(end.x - start.x, end.y - start.y)
        let lift = min(max(distance * 0.22, 24), 140)
        return CGPoint(x: midX, y: midY - lift)
    }

    public static func easeOutCubic(_ t: CGFloat) -> CGFloat {
        let clamped = min(max(t, 0), 1)
        let inv = 1 - clamped
        return 1 - inv * inv * inv
    }
}

public struct FlyingCursor: Sendable, Equatable {
    public let start: CGPoint
    public let control: CGPoint
    public let end: CGPoint
    public var progress: CGFloat

    public init(start: CGPoint, end: CGPoint, control: CGPoint? = nil, progress: CGFloat = 0) {
        self.start = start
        self.end = end
        self.control = control ?? OverlayGeometry.arcControlPoint(from: start, to: end)
        self.progress = progress
    }

    public var currentPosition: CGPoint {
        let eased = OverlayGeometry.easeOutCubic(progress)
        return OverlayGeometry.quadraticBezier(start: start, control: control, end: end, t: eased)
    }
}

public struct ArrivalRipple: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let center: CGPoint
    public var progress: CGFloat

    public init(id: UUID = UUID(), center: CGPoint, progress: CGFloat = 0) {
        self.id = id
        self.center = center
        self.progress = progress
    }
}

public struct OverlayBox: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let rect: CGRect
    public let label: String?

    public init(id: UUID = UUID(), rect: CGRect, label: String? = nil) {
        self.id = id
        self.rect = rect
        self.label = label
    }
}

public struct OverlayArrow: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let from: CGPoint
    public let to: CGPoint

    public init(id: UUID = UUID(), from: CGPoint, to: CGPoint) {
        self.id = id
        self.from = from
        self.to = to
    }
}

public struct OverlaySubtitle: Sendable, Equatable {
    public let text: String
    public let anchor: CGPoint

    public init(text: String, anchor: CGPoint) {
        self.text = text
        self.anchor = anchor
    }
}

public struct AnnotationStroke: Identifiable, Sendable, Equatable {
    public let id: UUID
    public var points: [CGPoint]

    public init(id: UUID = UUID(), points: [CGPoint] = []) {
        self.id = id
        self.points = points
    }
}

/// MainActor-isolated visual state for the full-screen click-through Overlay.
/// Holds zero timers or background polling when idle to honor MacBook Air thermal budgets.
@MainActor
@Observable
public final class OverlayState {
    public var cursor: FlyingCursor?
    public var ripple: ArrivalRipple?
    public var boxes: [OverlayBox] = []
    public var arrows: [OverlayArrow] = []
    public var subtitle: OverlaySubtitle?
    public var annotationStrokes: [AnnotationStroke] = []
    public var interactionMode: OverlayInteractionMode = .passthrough {
        didSet {
            notifyVisibilityIfNeeded()
        }
    }

    /// MainActor callback triggered whenever `hasVisibleContent` transitions between idle (`false`) and active (`true`).
    @ObservationIgnored
    public var onVisibilityChanged: (@MainActor (Bool) -> Void)?

    @ObservationIgnored
    private var lastReportedVisibility = false
    @ObservationIgnored
    private var animationTask: Task<Void, Never>?
    @ObservationIgnored
    private var hudTask: Task<Void, Never>?
    @ObservationIgnored
    private var activeHUDToken: UUID?

    public init() {}

    public var hasVisibleContent: Bool {
        cursor != nil
            || ripple != nil
            || !boxes.isEmpty
            || !arrows.isEmpty
            || subtitle != nil
            || !annotationStrokes.isEmpty
            || interactionMode == .annotation
    }

    public func showBox(_ rect: CGRect, label: String? = nil) {
        boxes.append(OverlayBox(rect: rect, label: label))
        notifyVisibilityIfNeeded()
    }

    public func showArrow(from: CGPoint, to: CGPoint) {
        arrows.append(OverlayArrow(from: from, to: to))
        notifyVisibilityIfNeeded()
    }

    public func showSubtitle(_ text: String, anchor: CGPoint, display: DisplayBounds? = nil) {
        hudTask?.cancel()
        hudTask = nil
        activeHUDToken = nil
        let safeAnchor: CGPoint
        if let display {
            safeAnchor = CoordinateMapper.clampToSafeOverlayLocal(anchor, on: display, margin: 18)
        } else {
            safeAnchor = anchor
        }
        subtitle = OverlaySubtitle(text: text, anchor: safeAnchor)
        notifyVisibilityIfNeeded()
    }

    /// Displays a notch-safe floating HUD pill near the top of the active display and auto-dismisses it.
    public func showTransientHUD(
        _ text: String,
        on display: DisplayBounds,
        durationSeconds: Double = 2.0,
        clearAllOnDismiss: Bool = false
    ) {
        hudTask?.cancel()
        let token = UUID()
        activeHUDToken = token

        let rawAnchor = CoordinateMapper.normalizedToOverlayLocal(NormalizedPoint(x: 500, y: 72), on: display)
        let safeAnchor = CoordinateMapper.clampToSafeOverlayLocal(rawAnchor, on: display, margin: 22)
        subtitle = OverlaySubtitle(text: text, anchor: safeAnchor)
        notifyVisibilityIfNeeded()

        let clampedDuration = max(0.01, durationSeconds)
        let sleepNs = UInt64(clampedDuration * 1_000_000_000)
        hudTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: sleepNs)
            guard let self, !Task.isCancelled, self.activeHUDToken == token else { return }
            if clearAllOnDismiss {
                self.clearAll()
            } else {
                self.subtitle = nil
                self.activeHUDToken = nil
                self.hudTask = nil
                self.notifyVisibilityIfNeeded()
            }
        }
    }

    public func beginAnnotationStroke(at point: CGPoint) {
        annotationStrokes.append(AnnotationStroke(points: [point]))
        notifyVisibilityIfNeeded()
    }

    public func appendAnnotationPoint(_ point: CGPoint) {
        guard !annotationStrokes.isEmpty else {
            beginAnnotationStroke(at: point)
            return
        }
        annotationStrokes[annotationStrokes.count - 1].points.append(point)
    }

    public func clearAnnotations() {
        annotationStrokes.removeAll(keepingCapacity: false)
        notifyVisibilityIfNeeded()
    }

    /// Releases every active visual element and cancels in-flight animations immediately.
    public func clearAll() {
        animationTask?.cancel()
        animationTask = nil
        hudTask?.cancel()
        hudTask = nil
        activeHUDToken = nil
        cursor = nil
        ripple = nil
        boxes.removeAll(keepingCapacity: false)
        arrows.removeAll(keepingCapacity: false)
        subtitle = nil
        annotationStrokes.removeAll(keepingCapacity: false)
        notifyVisibilityIfNeeded()
    }

    public func flyCursor(from start: CGPoint, to end: CGPoint, durationSeconds: Double = 0.45) {
        animationTask?.cancel()
        cursor = FlyingCursor(start: start, end: end, progress: 0)
        ripple = nil
        notifyVisibilityIfNeeded()

        animationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let frameIntervalNs: UInt64 = 16_666_667 // ~60fps only while actively animating
            let steps = max(1, Int((durationSeconds * 60.0).rounded()))
            for step in 1...steps {
                if Task.isCancelled { return }
                try? await Task.sleep(nanoseconds: frameIntervalNs)
                self.cursor?.progress = CGFloat(step) / CGFloat(steps)
            }
            if Task.isCancelled { return }
            await self.triggerArrivalRipple(at: end)
        }
    }

    public func playDemo(on display: DisplayBounds) {
        clearAll()

        let start = CoordinateMapper.normalizedToOverlayLocal(NormalizedPoint(x: 240, y: 660), on: display)
        let target = CoordinateMapper.normalizedToOverlayLocal(NormalizedPoint(x: 560, y: 420), on: display)
        let boxRect = CoordinateMapper.normalizedRectToOverlayLocal(
            NormalizedRect(x: 495, y: 380, width: 130, height: 80),
            on: display
        )
        let arrowStart = CoordinateMapper.normalizedToOverlayLocal(NormalizedPoint(x: 410, y: 330), on: display)
        let subtitleAnchor = CoordinateMapper.normalizedToOverlayLocal(NormalizedPoint(x: 500, y: 90), on: display)

        showBox(boxRect, label: "Target Control")
        showArrow(from: arrowStart, to: CGPoint(x: boxRect.minX - 6, y: boxRect.midY))
        showSubtitle("AeroClick · Click-through Overlay Ready", anchor: subtitleAnchor, display: display)

        animationTask?.cancel()
        cursor = FlyingCursor(start: start, end: target, progress: 0)

        animationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let frameIntervalNs: UInt64 = 16_666_667
            let flightSteps = 28
            for step in 1...flightSteps {
                if Task.isCancelled { return }
                try? await Task.sleep(nanoseconds: frameIntervalNs)
                self.cursor?.progress = CGFloat(step) / CGFloat(flightSteps)
            }
            if Task.isCancelled { return }
            await self.triggerArrivalRipple(at: target)
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            if !Task.isCancelled && self.interactionMode == .passthrough {
                self.clearAll()
            }
        }
    }

    private func triggerArrivalRipple(at center: CGPoint) async {
        ripple = ArrivalRipple(center: center, progress: 0)
        let frameIntervalNs: UInt64 = 16_666_667
        let rippleSteps = 22
        for step in 1...rippleSteps {
            if Task.isCancelled { return }
            try? await Task.sleep(nanoseconds: frameIntervalNs)
            ripple?.progress = CGFloat(step) / CGFloat(rippleSteps)
        }
        ripple = nil
        notifyVisibilityIfNeeded()
    }

    private func notifyVisibilityIfNeeded() {
        let visible = hasVisibleContent
        guard visible != lastReportedVisibility else { return }
        lastReportedVisibility = visible
        onVisibilityChanged?(visible)
    }
}
