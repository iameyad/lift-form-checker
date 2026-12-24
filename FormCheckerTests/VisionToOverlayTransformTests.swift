import CoreGraphics
import Testing
@testable import FormChecker

struct VisionToOverlayTransformTests {

    @Test func captureDeviceInverseMatchesForwardRotationForAllAngles() {
        // Test Vision top-left (0, 1), top-right (1, 1), bottom-left (0, 0)
        // for 90° CW (.right — standard iPhone portrait back camera)
        let topLeft90 = VisionToOverlayTransform.captureDevicePoint(
            fromVisionPoint: CGPoint(x: 0, y: 1),
            captureRotationDegrees: 90
        )
        #expect(abs(topLeft90.x - 0.0) < 1e-6 && abs(topLeft90.y - 1.0) < 1e-6)

        let topRight90 = VisionToOverlayTransform.captureDevicePoint(
            fromVisionPoint: CGPoint(x: 1, y: 1),
            captureRotationDegrees: 90
        )
        #expect(abs(topRight90.x - 0.0) < 1e-6 && abs(topRight90.y - 0.0) < 1e-6)

        let bottomLeft90 = VisionToOverlayTransform.captureDevicePoint(
            fromVisionPoint: CGPoint(x: 0, y: 0),
            captureRotationDegrees: 90
        )
        #expect(abs(bottomLeft90.x - 1.0) < 1e-6 && abs(bottomLeft90.y - 1.0) < 1e-6)

        // 0° (.up — landscape left)
        let topLeft0 = VisionToOverlayTransform.captureDevicePoint(
            fromVisionPoint: CGPoint(x: 0, y: 1),
            captureRotationDegrees: 0
        )
        #expect(abs(topLeft0.x - 0.0) < 1e-6 && abs(topLeft0.y - 0.0) < 1e-6)
    }

    @Test func aspectFillFallbackCentersAndCropsCorrectlyAcrossScreenSizes() {
        // Modern iPhone portrait (393x852, narrower than 9:16 = 0.5625)
        let phoneSize = CGSize(width: 393, height: 852)
        let videoSize = CGSize(width: 1080, height: 1920)
        let transform = VisionToOverlayTransform.aspectFillFallback(
            overlaySize: phoneSize,
            orientedImageSize: videoSize,
            mirrored: false
        )

        // Center of Vision image (0.5, 0.5) must land at exact center of screen
        let center = transform.overlayPoint(forVisionPoint: CGPoint(x: 0.5, y: 0.5))
        #expect(abs(center.x - phoneSize.width / 2) < 0.01)
        #expect(abs(center.y - phoneSize.height / 2) < 0.01)

        // Top of Vision image (y = 1) must land at screen top (y = 0)
        let top = transform.overlayPoint(forVisionPoint: CGPoint(x: 0.5, y: 1.0))
        #expect(abs(top.y - 0.0) < 0.01)

        // Mirrored front camera flips horizontal axis symmetrically around center
        let mirrored = VisionToOverlayTransform.aspectFillFallback(
            overlaySize: phoneSize,
            orientedImageSize: videoSize,
            mirrored: true
        )
        let leftUnmirrored = transform.overlayPoint(forVisionPoint: CGPoint(x: 0.25, y: 0.5))
        let leftMirrored = mirrored.overlayPoint(forVisionPoint: CGPoint(x: 0.25, y: 0.5))
        #expect(abs((leftUnmirrored.x + leftMirrored.x) - phoneSize.width) < 0.01)
    }
}
