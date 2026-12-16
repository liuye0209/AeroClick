import SwiftUI

struct OverlayCanvasView: View {
    let state: OverlayState

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear

            Canvas { context, _ in
                drawBoxes(in: &context)
                drawArrows(in: &context)
                drawAnnotationStrokes(in: &context)
                drawRipple(in: &context)
                drawCursor(in: &context)
            }
            .allowsHitTesting(false)

            ForEach(state.boxes) { box in
                if let label = box.label, !label.isEmpty {
                    Text(label)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule(style: .continuous)
                                .fill(Color(red: 0.06, green: 0.56, blue: 0.62).opacity(0.92))
                        )
                        .shadow(color: .black.opacity(0.28), radius: 4, y: 2)
                        .position(
                            x: box.rect.minX + min(box.rect.width * 0.5, 90),
                            y: max(18, box.rect.minY - 14)
                        )
                        .allowsHitTesting(false)
                }
            }

            if let subtitle = state.subtitle {
                HStack(spacing: 8) {
                    Circle()
                        .fill(Color(red: 0.14, green: 0.82, blue: 0.78))
                        .frame(width: 7, height: 7)
                    Text(subtitle.text)
                        .font(.system(size: 13, weight: .medium, design: .default))
                        .foregroundStyle(.white.opacity(0.95))
                        .lineLimit(2)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color(red: 0.08, green: 0.10, blue: 0.13).opacity(0.84))
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(.white.opacity(0.16), lineWidth: 1)
                        )
                )
                .shadow(color: .black.opacity(0.26), radius: 10, y: 4)
                .position(subtitle.anchor)
                .allowsHitTesting(false)
            }

            if state.interactionMode == .annotation {
                annotationCaptureLayer
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
    }

    private var annotationCaptureLayer: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.opacity(0.001)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if value.translation == .zero {
                                state.beginAnnotationStroke(at: value.location)
                            } else {
                                state.appendAnnotationPoint(value.location)
                            }
                        }
                )

            HStack(spacing: 8) {
                Circle()
                    .fill(Color(red: 0.96, green: 0.62, blue: 0.16))
                    .frame(width: 7, height: 7)
                Text("Annotation Mode · Draw to circle")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                Capsule(style: .continuous)
                    .fill(Color(red: 0.08, green: 0.10, blue: 0.13).opacity(0.86))
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(Color(red: 0.96, green: 0.62, blue: 0.16).opacity(0.6), lineWidth: 1)
                    )
            )
            .padding(.top, 48)
            .padding(.trailing, 20)
            .allowsHitTesting(false)
        }
    }

    private func drawBoxes(in context: inout GraphicsContext) {
        let accent = Color(red: 0.10, green: 0.78, blue: 0.80)
        for box in state.boxes {
            let rounded = Path(roundedRect: box.rect, cornerRadius: 8)
            context.fill(rounded, with: .color(accent.opacity(0.10)))
            context.stroke(
                rounded,
                with: .color(accent.opacity(0.92)),
                style: StrokeStyle(lineWidth: 2, lineJoin: .round)
            )
        }
    }

    private func drawArrows(in context: inout GraphicsContext) {
        let strokeColor = Color(red: 0.96, green: 0.62, blue: 0.16)
        for arrow in state.arrows {
            let control = OverlayGeometry.arcControlPoint(from: arrow.from, to: arrow.to)
            var shaft = Path()
            shaft.move(to: arrow.from)
            shaft.addQuadCurve(to: arrow.to, control: control)
            context.stroke(
                shaft,
                with: .color(strokeColor),
                style: StrokeStyle(lineWidth: 2.5, lineCap: .round)
            )

            let angle = atan2(arrow.to.y - control.y, arrow.to.x - control.x)
            let headLength: CGFloat = 11
            let spread: CGFloat = .pi / 6
            let leftWing = CGPoint(
                x: arrow.to.x - headLength * cos(angle - spread),
                y: arrow.to.y - headLength * sin(angle - spread)
            )
            let rightWing = CGPoint(
                x: arrow.to.x - headLength * cos(angle + spread),
                y: arrow.to.y - headLength * sin(angle + spread)
            )

            var head = Path()
            head.move(to: leftWing)
            head.addLine(to: arrow.to)
            head.addLine(to: rightWing)
            context.stroke(
                head,
                with: .color(strokeColor),
                style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round)
            )
        }
    }

    private func drawAnnotationStrokes(in context: inout GraphicsContext) {
        let ink = Color(red: 0.96, green: 0.42, blue: 0.24)
        for stroke in state.annotationStrokes where stroke.points.count >= 2 {
            var path = Path()
            path.move(to: stroke.points[0])
            for point in stroke.points.dropFirst() {
                path.addLine(to: point)
            }
            context.stroke(
                path,
                with: .color(ink.opacity(0.92)),
                style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round)
            )
        }
    }

    private func drawRipple(in context: inout GraphicsContext) {
        guard let ripple = state.ripple else { return }
        let radius = 8 + ripple.progress * 32
        let opacity = max(0, 1 - ripple.progress)
        let rect = CGRect(
            x: ripple.center.x - radius,
            y: ripple.center.y - radius,
            width: radius * 2,
            height: radius * 2
        )
        context.stroke(
            Path(ellipseIn: rect),
            with: .color(Color(red: 0.14, green: 0.84, blue: 0.80).opacity(opacity * 0.9)),
            style: StrokeStyle(lineWidth: 2.2)
        )
    }

    private func drawCursor(in context: inout GraphicsContext) {
        guard let cursor = state.cursor else { return }
        let position = cursor.currentPosition

        // Subtle curved trail behind the flying pointer
        var trail = Path()
        trail.move(to: cursor.start)
        trail.addQuadCurve(to: position, control: cursor.control)
        context.stroke(
            trail,
            with: .color(Color(red: 0.14, green: 0.84, blue: 0.80).opacity(0.28)),
            style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [4, 5])
        )

        // Crisp pointer glyph anchored at tip (position)
        var pointer = Path()
        pointer.move(to: position)
        pointer.addLine(to: CGPoint(x: position.x + 2, y: position.y + 18))
        pointer.addLine(to: CGPoint(x: position.x + 7, y: position.y + 13))
        pointer.addLine(to: CGPoint(x: position.x + 14, y: position.y + 13))
        pointer.closeSubpath()

        context.fill(pointer, with: .color(Color(red: 0.06, green: 0.10, blue: 0.14)))
        context.stroke(
            pointer,
            with: .color(Color(red: 0.16, green: 0.90, blue: 0.86)),
            style: StrokeStyle(lineWidth: 1.8, lineJoin: .round)
        )
    }
}
