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
}
