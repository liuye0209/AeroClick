import CoreGraphics
import Testing
@testable import AeroClick

@Suite("OverlayState")
struct OverlayStateTests {
    @Test("Quadratic Bezier curve hits endpoints and lifts midpoint along control point")
    func quadraticBezierInterpolation() {
        let start = CGPoint(x: 100, y: 500)
        let control = CGPoint(x: 300, y: 100)
        let end = CGPoint(x: 500, y: 500)

        let p0 = OverlayGeometry.quadraticBezier(start: start, control: control, end: end, t: 0)
        #expect(abs(p0.x - 100) < 0.001)
        #expect(abs(p0.y - 500) < 0.001)

        let pMid = OverlayGeometry.quadraticBezier(start: start, control: control, end: end, t: 0.5)
        #expect(abs(pMid.x - 300) < 0.001)
        #expect(abs(pMid.y - 300) < 0.001)

        let p1 = OverlayGeometry.quadraticBezier(start: start, control: control, end: end, t: 1)
        #expect(abs(p1.x - 500) < 0.001)
        #expect(abs(p1.y - 500) < 0.001)
    }

    @Test("Bezier arc control point lifts above straight line between two points")
    func arcControlPointCreatesSmoothArc() {
        let start = CGPoint(x: 100, y: 400)
        let end = CGPoint(x: 500, y: 400)
        let control = OverlayGeometry.arcControlPoint(from: start, to: end)
        #expect(abs(control.x - 300) < 0.001)
        #expect(control.y < 400)
    }

    @Test("OverlayState annotation strokes and clearAll release all transient overlays")
    @MainActor
    func overlayStateMutationAndClearAll() {
        let state = OverlayState()
        state.showBox(CGRect(x: 100, y: 100, width: 200, height: 80), label: "Send")
        state.showArrow(from: CGPoint(x: 50, y: 50), to: CGPoint(x: 150, y: 140))
        state.showSubtitle("Clicking Send button", anchor: CGPoint(x: 200, y: 60))
        state.beginAnnotationStroke(at: CGPoint(x: 10, y: 10))
        state.appendAnnotationPoint(CGPoint(x: 40, y: 45))

        #expect(state.boxes.count == 1)
        #expect(state.arrows.count == 1)
        #expect(state.subtitle != nil)
        #expect(state.annotationStrokes.count == 1)
        #expect(state.annotationStrokes[0].points.count == 2)

        state.clearAll()

        #expect(state.boxes.isEmpty)
        #expect(state.arrows.isEmpty)
        #expect(state.subtitle == nil)
        #expect(state.cursor == nil)
        #expect(state.ripple == nil)
        #expect(state.annotationStrokes.isEmpty)
    }

    @Test("Transient startup HUD clamps below notch and auto-dismisses after duration")
    @MainActor
    func transientHUDClampsAndAutoDismisses() async {
        let display = DisplayBounds(
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945),
            primaryScreenHeight: 982,
            safeTopInset: 37
        )
        let state = OverlayState()
        let hudText = "AeroClick 已就绪 (⌥⌘D演示 / ⌥⌘I检测)"

        let (dismissed, signal) = AsyncStream<Void>.makeStream()
        state.onVisibilityChanged = { if !$0 { signal.finish() } }
        state.showTransientHUD(hudText, on: display, durationSeconds: 0.05)

        #expect(state.subtitle?.text == hudText)
        #expect((state.subtitle?.anchor.y ?? 0) >= display.safeTopInset + 18)

        for await _ in dismissed {}
        #expect(state.subtitle == nil)
    }

    @Test("Transient HUD auto-dismiss does not clear a newer subtitle that replaced it")
    @MainActor
    func transientHUDDoesNotClearNewerSubtitle() async {
        let display = DisplayBounds(
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 863),
            primaryScreenHeight: 900,
            safeTopInset: 37
        )
        let state = OverlayState()
        state.showTransientHUD("Initial HUD", on: display, durationSeconds: 0.04)
        state.showSubtitle("Pinned message", anchor: CGPoint(x: 500, y: 120), display: display)

        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(state.subtitle?.text == "Pinned message")
    }

    @Test("OverlayState notifies visibility transitions and clearAllOnDismiss clears boxes too")
    @MainActor
    func overlayStateVisibilityTransitionsAndAutoClear() async {
        let display = DisplayBounds(
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 863),
            primaryScreenHeight: 900,
            safeTopInset: 37
        )
        let state = OverlayState()
        var events: [Bool] = []
        let (dismissed, signal) = AsyncStream<Void>.makeStream()
        state.onVisibilityChanged = { visible in
            events.append(visible)
            if !visible { signal.finish() }
        }

        state.showBox(CGRect(x: 10, y: 20, width: 100, height: 40), label: "[1] btn")
        state.showTransientHUD("SoM Ready", on: display, durationSeconds: 0.04, clearAllOnDismiss: true)
        #expect(events == [true])
        #expect(state.hasVisibleContent)

        for await _ in dismissed {}
        #expect(state.boxes.isEmpty)
        #expect(state.subtitle == nil)
        #expect(!state.hasVisibleContent)
        #expect(events == [true, false])
    }

    @Test("OverlayPanelController starts ordered out and calls orderOut when idle or cleared")
    @MainActor
    func overlayPanelControllerOrdersOutWhenIdle() async {
        let spyWindow = SpyOverlayWindow(frame: CGRect(x: 0, y: 0, width: 1440, height: 900))
        let state = OverlayState()
        let controller = OverlayPanelController(state: state, window: spyWindow)

        #expect(spyWindow.orderFrontCount == 0)
        #expect(spyWindow.orderOutCount == 1)
        #expect(!controller.isPanelVisible)

        controller.showTransientHUD("Ready", durationSeconds: 0.04)
        #expect(spyWindow.orderFrontCount == 1)
        #expect(controller.isPanelVisible)

        let deadline = ContinuousClock.now + .seconds(5)
        while controller.isPanelVisible, !Task.isCancelled, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(spyWindow.orderOutCount == 2)
        #expect(!controller.isPanelVisible)

        controller.setInteractionMode(.annotation)
        #expect(controller.isPanelVisible)
        #expect(spyWindow.ignoresMouseEvents == false)

        controller.setInteractionMode(.passthrough)
        #expect(!controller.isPanelVisible)
        #expect(spyWindow.ignoresMouseEvents == true)
        #expect(spyWindow.orderOutCount == 3)
    }
}

@MainActor
private final class SpyOverlayWindow: OverlayWindowControlling {
    var frame: CGRect
    var ignoresMouseEvents: Bool = true
    var windowNumber: Int = 42
    var orderFrontCount = 0
    var orderOutCount = 0

    init(frame: CGRect) {
        self.frame = frame
    }

    func setFrame(_ frameRect: CGRect, display flag: Bool) {
        self.frame = frameRect
    }

    func orderFrontRegardless() {
        orderFrontCount += 1
    }

    func orderOut(_ sender: Any?) {
        orderOutCount += 1
    }
}
