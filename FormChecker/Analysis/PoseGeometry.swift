import CoreGraphics
import Foundation

/// Pure, aspect-corrected (isotropic) geometric helpers for Vision pose analysis.
///
/// Vision normalized coordinates span `[0, 1] × [0, 1]` over non-square camera frames
/// (e.g., `1080 × 1920` in portrait = 9:16). Computing distances or angles directly on
/// raw normalized points skews X relative to Y by up to 1.78×. Converting into isotropic
/// space `(x * aspectRatio, y)` guarantees rotation-invariant limb lengths and true
/// geometric angles across all devices, orientations, and body types.
enum PoseGeometry {

    /// Converts a Vision normalized point (bottom-left origin) into isotropic space
    /// where 1 unit in X equals 1 unit in Y in real image pixels.
    static func toIsotropic(_ point: CGPoint, aspectRatio: CGFloat) -> CGPoint {
        CGPoint(x: point.x * aspectRatio, y: point.y)
    }

    /// Converts an isotropic point back into Vision normalized upright space.
    static func fromIsotropic(_ point: CGPoint, aspectRatio: CGFloat) -> CGPoint {
        guard aspectRatio > 0 else { return point }
        return CGPoint(x: point.x / aspectRatio, y: point.y)
    }

    /// Euclidean distance between two isotropic points.
    static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        hypot(a.x - b.x, a.y - b.y)
    }

    /// Interior angle in degrees at `vertex` formed by rays `vertex -> a` and `vertex -> b`.
    /// Expects isotropic coordinates.
    static func angleDegrees(a: CGPoint, vertex: CGPoint, b: CGPoint) -> CGFloat {
        let v1 = CGPoint(x: a.x - vertex.x, y: a.y - vertex.y)
        let v2 = CGPoint(x: b.x - vertex.x, y: b.y - vertex.y)
        let dot = v1.x * v2.x + v1.y * v2.y
        let cross = v1.x * v2.y - v1.y * v2.x
        return atan2(abs(cross), dot) * (180.0 / .pi)
    }

    /// Signed torso lean from true vertical in degrees (isotropic space, +Y is up).
    ///
    /// - Positive: leaning forward (shoulder ahead of hip in the facing direction).
    /// - Zero: vertical stack (shoulder directly above hip).
    /// - Negative: leaning backward (shoulder behind hip — lockout / hyperextension).
    static func signedTorsoAngleFromVertical(
        hip: CGPoint,
        shoulder: CGPoint,
        facing: FacingDirection
    ) -> CGFloat {
        let forwardDx = (shoulder.x - hip.x) * facing.rawValue
        let dy = shoulder.y - hip.y
        return atan2(forwardDx, max(dy, 1e-4)) * (180.0 / .pi)
    }

    /// Signed arm/bar angle from true vertical in degrees (isotropic space, +Y is up).
    ///
    /// - Positive: wrist (bar) is forward of the shoulder (bar drifted away from body,
    ///   or shoulders sat behind the bar).
    /// - Zero: wrist directly below shoulder (ideal vertical bar stack).
    /// - Negative: shoulder is forward of the wrist.
    static func signedArmAngleFromVertical(
        shoulder: CGPoint,
        wrist: CGPoint,
        facing: FacingDirection
    ) -> CGFloat {
        let barForwardDx = (wrist.x - shoulder.x) * facing.rawValue
        let dy = shoulder.y - wrist.y
        return atan2(barForwardDx, max(dy, 1e-4)) * (180.0 / .pi)
    }

    /// Estimates the anatomical top surface of the knee in isotropic space.
    ///
    /// Vision's knee landmark tracks the joint center (tibiofemoral center). The top
    /// surface of the knee (superior patella / distal quad) sits vertically above the
    /// joint center by ~15% of the lifter's thigh length, scaled proportionally to the
    /// lifter so it adapts automatically to height and camera distance.
    static func topOfKneeIsotropic(knee: CGPoint, hip: CGPoint) -> CGPoint {
        let thigh = distance(hip, knee)
        guard thigh > 0 else { return knee }
        let kneeTopOffset = thigh * 0.15
        return CGPoint(x: knee.x, y: knee.y + kneeTopOffset)
    }

    /// Estimates the lifter's mid-foot anchor on the floor plane in isotropic space.
    ///
    /// Mid-foot sits forward of the ankle joint by ~28% of shin length along the
    /// lifter's facing direction (body-proportional across all heights).
    static func midFootIsotropic(
        knee: CGPoint,
        ankle: CGPoint,
        facing: FacingDirection
    ) -> CGPoint {
        let shin = distance(knee, ankle)
        guard shin > 0 else { return ankle }
        return CGPoint(
            x: ankle.x + facing.rawValue * (shin * 0.28),
            y: ankle.y
        )
    }

    /// Infers which way the lifter is facing in Vision's upright image space.
    ///
    /// Returns `nil` when cues are ambiguous (for example, when the lifter turns their
    /// head toward the camera to watch the live overlay) so callers can preserve their
    /// previously locked facing direction instead of flickering.
    static func inferFacingDirection(
        in pose: PoseSnapshot,
        activeSide: BodySide
    ) -> FacingDirection? {
        let aspect = pose.aspectRatio

        // 1. Bent knee is the strongest biomechanical cue (knees always travel forward).
        if let hip = pose.joint(activeSide.hip, minConfidence: 0.3),
            let knee = pose.joint(activeSide.knee, minConfidence: 0.3),
            let ankle = pose.joint(activeSide.ankle, minConfidence: 0.3)
        {
            let hipIso = toIsotropic(hip.location, aspectRatio: aspect)
            let kneeIso = toIsotropic(knee.location, aspectRatio: aspect)
            let ankleIso = toIsotropic(ankle.location, aspectRatio: aspect)
            let kneeAngle = angleDegrees(a: hipIso, vertex: kneeIso, b: ankleIso)
            if kneeAngle < 150 {
                let midHipAnkleX = (hipIso.x + ankleIso.x) * 0.5
                let kneeForward = kneeIso.x - midHipAnkleX
                if abs(kneeForward) > 0.02 {
                    return kneeForward > 0 ? .right : .left
                }
            }
        }

        // 2. Clear side-profile head cue (require a firm offset so looking at the
        // camera doesn't jitter across zero).
        if let nose = pose.joint(.nose, minConfidence: 0.4) {
            let reference = pose.joint(.neck, minConfidence: 0.35)
                ?? pose.joint(activeSide.shoulder, minConfidence: 0.35)
            if let reference {
                let dx = (nose.location.x - reference.location.x) * aspect
                if abs(dx) > 0.03 {
                    return dx > 0 ? .right : .left
                }
            }
        }

        return nil
    }
}
