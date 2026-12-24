import AVFoundation
import CoreGraphics
import ImageIO

/// Affine projection from Vision's normalized upright image coordinates
/// (bottom-left origin, `[0, 1] × [0, 1]`) directly into the SwiftUI overlay /
/// `AVCaptureVideoPreviewLayer` coordinate space.
///
/// By inverting the exact rotation passed to `VNImageRequestHandler` back into native
/// capture-device coordinates `(0,0 top-left .. 1,1 bottom-right)` and sampling
/// `AVCaptureVideoPreviewLayer.layerPointConverted(fromCaptureDevicePoint:)`, this
/// transform automatically accounts for:
/// - Every iPhone & iPad screen size and aspect ratio
/// - `.resizeAspectFill` or `.resizeAspect` cropping
/// - Portrait, Landscape Left, Landscape Right, and Upside-Down orientations
/// - Front camera horizontal mirroring vs Back camera unmirrored preview
struct VisionToOverlayTransform: Sendable, Equatable {
    let origin: CGPoint
    let xAxis: CGVector
    let yAxis: CGVector

    static let identity = VisionToOverlayTransform(
        origin: .zero,
        xAxis: CGVector(dx: 1, dy: 0),
        yAxis: CGVector(dx: 0, dy: 1)
    )

    /// Projects a Vision normalized upright point `(vx, vy)` into overlay screen points.
    func overlayPoint(forVisionPoint p: CGPoint) -> CGPoint {
        CGPoint(
            x: origin.x + p.x * xAxis.dx + p.y * yAxis.dx,
            y: origin.y + p.x * xAxis.dy + p.y * yAxis.dy
        )
    }

    /// Converts a Vision normalized upright point (origin bottom-left) back to raw
    /// unrotated camera sensor coordinates (origin top-left) by inverting the clockwise
    /// rotation applied when running Vision.
    static func captureDevicePoint(
        fromVisionPoint p: CGPoint,
        captureRotationDegrees: Int
    ) -> CGPoint {
        let normalized = ((captureRotationDegrees % 360) + 360) % 360
        switch normalized {
        case 0:
            // .up: ux = vx, uy = 1 - vy
            return CGPoint(x: p.x, y: 1.0 - p.y)
        case 90:
            // .right (90° CW): forward (cx, cy) -> (1 - cy, cx); inverse: cx = 1 - vy, cy = 1 - vx
            return CGPoint(x: 1.0 - p.y, y: 1.0 - p.x)
        case 180:
            // .down (180°): inverse: cx = 1 - vx, cy = vy
            return CGPoint(x: 1.0 - p.x, y: p.y)
        case 270:
            // .left (270° CW / 90° CCW): forward (cx, cy) -> (cy, 1 - cx); inverse: cx = vy, cy = vx
            return CGPoint(x: p.y, y: p.x)
        default:
            return CGPoint(x: p.x, y: 1.0 - p.y)
        }
    }

    /// Converts clockwise rotation degrees (0, 90, 180, 270) into the exact
    /// unmirrored `CGImagePropertyOrientation` for `VNImageRequestHandler`.
    static func visionOrientation(forClockwiseRotationDegrees degrees: Int) -> CGImagePropertyOrientation {
        let normalized = ((degrees % 360) + 360) % 360
        switch normalized {
        case 0: return .up
        case 90: return .right
        case 180: return .down
        case 270: return .left
        default: return .right
        }
    }

    /// Rounds an arbitrary `AVCaptureDevice.RotationCoordinator` angle to the nearest 90° bucket.
    static func quantizedDegrees(_ angle: CGFloat) -> Int {
        let rounded = Int((angle / 90.0).rounded()) * 90
        return ((rounded % 360) + 360) % 360
    }

    /// Builds an affine transform by sampling 3 basis points via any capture-to-layer converter.
    static func make(
        captureRotationDegrees: Int,
        converter: (CGPoint) -> CGPoint
    ) -> VisionToOverlayTransform {
        let p00 = converter(captureDevicePoint(fromVisionPoint: CGPoint(x: 0, y: 0), captureRotationDegrees: captureRotationDegrees))
        let p10 = converter(captureDevicePoint(fromVisionPoint: CGPoint(x: 1, y: 0), captureRotationDegrees: captureRotationDegrees))
        let p01 = converter(captureDevicePoint(fromVisionPoint: CGPoint(x: 0, y: 1), captureRotationDegrees: captureRotationDegrees))

        return VisionToOverlayTransform(
            origin: p00,
            xAxis: CGVector(dx: p10.x - p00.x, dy: p10.y - p00.y),
            yAxis: CGVector(dx: p01.x - p00.x, dy: p01.y - p00.y)
        )
    }

    /// Fallback aspect-fill transform for previews or tests without a live `AVCaptureVideoPreviewLayer`.
    static func aspectFillFallback(
        overlaySize: CGSize,
        orientedImageSize: CGSize,
        mirrored: Bool = false
    ) -> VisionToOverlayTransform {
        guard overlaySize.width > 0, overlaySize.height > 0,
            orientedImageSize.width > 0, orientedImageSize.height > 0
        else {
            return .identity
        }

        let scale = max(
            overlaySize.width / orientedImageSize.width,
            overlaySize.height / orientedImageSize.height
        )
        let scaledW = orientedImageSize.width * scale
        let scaledH = orientedImageSize.height * scale
        let minX = (overlaySize.width - scaledW) * 0.5
        let minY = (overlaySize.height - scaledH) * 0.5

        if mirrored {
            return VisionToOverlayTransform(
                origin: CGPoint(x: minX + scaledW, y: minY + scaledH),
                xAxis: CGVector(dx: -scaledW, dy: 0),
                yAxis: CGVector(dx: 0, dy: -scaledH)
            )
        } else {
            return VisionToOverlayTransform(
                origin: CGPoint(x: minX, y: minY + scaledH),
                xAxis: CGVector(dx: scaledW, dy: 0),
                yAxis: CGVector(dx: 0, dy: -scaledH)
            )
        }
    }

    @MainActor
    static func from(
        previewLayer: AVCaptureVideoPreviewLayer,
        captureRotationDegrees: Int
    ) -> VisionToOverlayTransform? {
        guard previewLayer.bounds.width > 0, previewLayer.bounds.height > 0 else {
            return nil
        }

        let transform = make(captureRotationDegrees: captureRotationDegrees) { devicePoint in
            previewLayer.layerPointConverted(fromCaptureDevicePoint: devicePoint)
        }

        // Before the capture session delivers its first frame, layerPointConverted can
        // return degenerate zero-length axes. Reject degenerate transforms so callers
        // wait or use the fallback until valid.
        let xLen = hypot(transform.xAxis.dx, transform.xAxis.dy)
        let yLen = hypot(transform.yAxis.dx, transform.yAxis.dy)
        guard xLen > 1, yLen > 1 else { return nil }
        return transform
    }
}
