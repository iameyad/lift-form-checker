import SwiftUI

/// Renders the live side-view skeleton frame and form guide lines over the camera preview.
/// Green indicates good posture; red indicates an area that needs adjustment.
struct SkeletonOverlayView: View {
    let evaluation: FormEvaluation
    let transform: VisionToOverlayTransform?
    let orientedImageSize: CGSize
    let isPreviewMirrored: Bool

    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    var body: some View {
        Canvas { context, canvasSize in
            guard !evaluation.segments.isEmpty || !evaluation.nodes.isEmpty else { return }

            let activeTransform =
                transform
                ?? VisionToOverlayTransform.aspectFillFallback(
                    overlaySize: canvasSize,
                    orientedImageSize: orientedImageSize,
                    mirrored: isPreviewMirrored
                )

            // 1. Draw guide lines first (subtle dashed green/red biomechanical references)
            for segment in evaluation.segments where segment.isDashedGuide {
                let start = activeTransform.overlayPoint(forVisionPoint: segment.start)
                let end = activeTransform.overlayPoint(forVisionPoint: segment.end)
                var path = Path()
                path.move(to: start)
                path.addLine(to: end)

                let color = color(for: segment.quality)
                let width: CGFloat = segment.quality == .bad ? (differentiateWithoutColor ? 3.5 : 2.5) : 2.0
                context.stroke(
                    path,
                    with: .color(color.opacity(segment.quality == .bad ? 0.92 : 0.7)),
                    style: StrokeStyle(
                        lineWidth: width,
                        lineCap: .round,
                        dash: segment.quality == .bad ? [8, 5] : [5, 5]
                    )
                )
            }

            // 2. Draw primary skeleton bones (solid green when good, bold red when bad)
            for segment in evaluation.segments where !segment.isDashedGuide {
                let start = activeTransform.overlayPoint(forVisionPoint: segment.start)
                let end = activeTransform.overlayPoint(forVisionPoint: segment.end)
                var path = Path()
                path.move(to: start)
                path.addLine(to: end)

                let isBad = segment.quality == .bad
                let color = color(for: segment.quality)
                let lineWidth: CGFloat = isBad ? (differentiateWithoutColor ? 6.5 : 5.0) : 4.0

                // Subtle dark halo behind bone so lines remain legible against bright gym walls/windows
                context.stroke(
                    path,
                    with: .color(.black.opacity(0.45)),
                    style: StrokeStyle(lineWidth: lineWidth + 3.0, lineCap: .round)
                )

                context.stroke(
                    path,
                    with: .color(color.opacity(0.95)),
                    style: StrokeStyle(
                        lineWidth: lineWidth,
                        lineCap: .round,
                        dash: (isBad && differentiateWithoutColor) ? [10, 6] : []
                    )
                )
            }

            // 3. Draw joint circles & reference markers (top-of-knee, mid-foot)
            for node in evaluation.nodes {
                let pt = activeTransform.overlayPoint(forVisionPoint: node.location)
                let isBad = node.quality == .bad
                let fill = color(for: node.quality)

                if node.isReferenceMarker {
                    let radius: CGFloat = isBad ? 6.5 : 5.0
                    let rect = CGRect(
                        x: pt.x - radius,
                        y: pt.y - radius,
                        width: radius * 2,
                        height: radius * 2
                    )
                    context.fill(Path(ellipseIn: rect), with: .color(fill.opacity(0.9)))
                    context.stroke(
                        Path(ellipseIn: rect),
                        with: .color(.white.opacity(0.9)),
                        lineWidth: 1.5
                    )
                    continue
                }

                let radius: CGFloat = isBad ? (differentiateWithoutColor ? 11.5 : 9.5) : 7.0
                let rect = CGRect(
                    x: pt.x - radius,
                    y: pt.y - radius,
                    width: radius * 2,
                    height: radius * 2
                )

                context.fill(Path(ellipseIn: rect), with: .color(fill))
                context.stroke(
                    Path(ellipseIn: rect),
                    with: .color(.white.opacity(0.9)),
                    lineWidth: isBad ? 2.5 : 1.75
                )

                if isBad {
                    let haloRadius = radius + 6.0
                    let haloRect = CGRect(
                        x: pt.x - haloRadius,
                        y: pt.y - haloRadius,
                        width: haloRadius * 2,
                        height: haloRadius * 2
                    )
                    context.stroke(
                        Path(ellipseIn: haloRect),
                        with: .color(fill.opacity(0.55)),
                        lineWidth: differentiateWithoutColor ? 2.5 : 1.5
                    )

                    if differentiateWithoutColor {
                        context.draw(
                            Text("!")
                                .font(.system(size: 12, weight: .bold, design: .rounded))
                                .foregroundStyle(.white),
                            at: pt
                        )
                    }
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
    }

    private func color(for quality: FormQuality) -> Color {
        switch quality {
        case .good: return .green
        case .bad: return .red
        }
    }

    private var accessibilitySummary: String {
        switch evaluation.status {
        case .waiting:
            return "Waiting for side-view body pose"
        case .good(let text):
            return text
        case .bad(let text):
            return "Form issue: \(text)"
        }
    }
}
