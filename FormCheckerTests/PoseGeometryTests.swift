import CoreGraphics
import Testing
@testable import FormChecker

struct PoseGeometryTests {

    @Test func rightAngleIsExactAcrossPortraitAndLandscapeAspectRatios() {
        // Construct a true 90-degree bend in pixel space on both 9:16 portrait and 16:9 landscape
        let sizes: [CGSize] = [
            CGSize(width: 1080, height: 1920), // Portrait 9:16
            CGSize(width: 1920, height: 1080), // Landscape 16:9
            CGSize(width: 1200, height: 1600), // iPad 3:4
        ]

        for size in sizes {
            let aspect = size.width / size.height
            let vertexPx = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
            let legPx: CGFloat = 300
            let hipPx = CGPoint(x: vertexPx.x - legPx, y: vertexPx.y)       // horizontal femur
            let anklePx = CGPoint(x: vertexPx.x, y: vertexPx.y - legPx)     // vertical shin

            let hipNorm = CGPoint(x: hipPx.x / size.width, y: hipPx.y / size.height)
            let kneeNorm = CGPoint(x: vertexPx.x / size.width, y: vertexPx.y / size.height)
            let ankleNorm = CGPoint(x: anklePx.x / size.width, y: anklePx.y / size.height)

            let angle = PoseGeometry.angleDegrees(
                a: PoseGeometry.toIsotropic(hipNorm, aspectRatio: aspect),
                vertex: PoseGeometry.toIsotropic(kneeNorm, aspectRatio: aspect),
                b: PoseGeometry.toIsotropic(ankleNorm, aspectRatio: aspect)
            )
            #expect(abs(angle - 90.0) < 0.01)
        }
    }

    @Test func topOfKneeOffsetsUpwardEvenWhenThighIsHorizontal() {
        // At bottom of squat, hip and knee have identical Y (horizontal femur)
        let hip = CGPoint(x: 0.20, y: 0.40)
        let knee = CGPoint(x: 0.45, y: 0.40)

        let topKnee = PoseGeometry.topOfKneeIsotropic(knee: knee, hip: hip)
        #expect(topKnee.x == knee.x)
        #expect(topKnee.y > knee.y)
        #expect(abs((topKnee.y - knee.y) - 0.25 * 0.15) < 1e-6)
    }

    @Test func signedTorsoAngleMatchesForwardVerticalAndLockoutLean() {
        let hip = CGPoint(x: 0.5, y: 0.5)

        // Vertical stack
        let verticalShoulder = CGPoint(x: 0.5, y: 0.8)
        #expect(abs(PoseGeometry.signedTorsoAngleFromVertical(hip: hip, shoulder: verticalShoulder, facing: .right)) < 0.01)

        // Leaning forward facing right -> positive angle
        let forwardShoulder = CGPoint(x: 0.65, y: 0.76)
        #expect(PoseGeometry.signedTorsoAngleFromVertical(hip: hip, shoulder: forwardShoulder, facing: .right) > 20)

        // Shoulders slightly behind hips facing right -> negative angle
        let lockoutShoulder = CGPoint(x: 0.47, y: 0.8)
        let lockoutAngle = PoseGeometry.signedTorsoAngleFromVertical(hip: hip, shoulder: lockoutShoulder, facing: .right)
        #expect(lockoutAngle < 0 && lockoutAngle > -10)

        // Mirror facing left: shoulder at +X is behind hip -> negative angle
        let leftLockoutShoulder = CGPoint(x: 0.53, y: 0.8)
        let leftAngle = PoseGeometry.signedTorsoAngleFromVertical(hip: hip, shoulder: leftLockoutShoulder, facing: .left)
        #expect(leftAngle < 0 && leftAngle > -10)
    }

    @Test func inferFacingDirectionUsesNoseRelativeToNeck() {
        let pose = PoseSnapshot(
            joints: [
                .neck: JointSample(location: CGPoint(x: 0.50, y: 0.78), confidence: 0.9),
                .nose: JointSample(location: CGPoint(x: 0.58, y: 0.82), confidence: 0.9),
            ],
            orientedImageSize: CGSize(width: 1080, height: 1920),
            captureRotationDegrees: 90,
            timestamp: 1.0
        )

        #expect(PoseGeometry.inferFacingDirection(in: pose, activeSide: .left) == .right)
    }
}
