import CoreGraphics
import Foundation
import Vision

/// Body joints tracked for side-view squat and deadlift skeleton overlays.
enum BodyJoint: String, CaseIterable, Hashable, Sendable {
    case nose
    case neck
    case leftShoulder
    case rightShoulder
    case leftElbow
    case rightElbow
    case leftWrist
    case rightWrist
    case root
    case leftHip
    case rightHip
    case leftKnee
    case rightKnee
    case leftAnkle
    case rightAnkle

    var visionJointName: VNHumanBodyPoseObservation.JointName {
        switch self {
        case .nose: return .nose
        case .neck: return .neck
        case .leftShoulder: return .leftShoulder
        case .rightShoulder: return .rightShoulder
        case .leftElbow: return .leftElbow
        case .rightElbow: return .rightElbow
        case .leftWrist: return .leftWrist
        case .rightWrist: return .rightWrist
        case .root: return .root
        case .leftHip: return .leftHip
        case .rightHip: return .rightHip
        case .leftKnee: return .leftKnee
        case .rightKnee: return .rightKnee
        case .leftAnkle: return .leftAnkle
        case .rightAnkle: return .rightAnkle
        }
    }
}

enum BodySide: String, Sendable, Equatable {
    case left
    case right

    var shoulder: BodyJoint { self == .left ? .leftShoulder : .rightShoulder }
    var elbow: BodyJoint { self == .left ? .leftElbow : .rightElbow }
    var wrist: BodyJoint { self == .left ? .leftWrist : .rightWrist }
    var hip: BodyJoint { self == .left ? .leftHip : .rightHip }
    var knee: BodyJoint { self == .left ? .leftKnee : .rightKnee }
    var ankle: BodyJoint { self == .left ? .leftAnkle : .rightAnkle }
}

/// Direction the lifter is facing in Vision's upright image space (+X = right, -X = left).
enum FacingDirection: CGFloat, Sendable, Equatable {
    case left = -1
    case right = 1
}

/// A single recognized joint in Vision's normalized upright space
/// (origin at bottom-left, x ∈ [0, 1], y ∈ [0, 1]).
struct JointSample: Sendable, Equatable {
    let location: CGPoint
    let confidence: Float
}

/// Immutable, `Sendable` snapshot extracted from `VNHumanBodyPoseObservation`.
///
/// Carries the oriented buffer dimensions so all downstream geometry runs in
/// aspect-corrected (isotropic) coordinates rather than skewed `[0, 1] × [0, 1]` space.
struct PoseSnapshot: Sendable, Equatable {
    let joints: [BodyJoint: JointSample]
    /// Dimensions of the upright image after applying `captureRotationDegrees`.
    let orientedImageSize: CGSize
    /// Clockwise rotation (0, 90, 180, 270) applied to the raw sensor buffer for Vision.
    let captureRotationDegrees: Int
    /// Presentation timestamp in seconds (monotonic).
    let timestamp: TimeInterval

    /// Aspect ratio (`width / height`) of the oriented image frame.
    /// Multiplying Vision `x` by `aspectRatio` makes X and Y isotropic (equal physical scale).
    var aspectRatio: CGFloat {
        guard orientedImageSize.width > 0, orientedImageSize.height > 0 else {
            return 9.0 / 16.0
        }
        return orientedImageSize.width / orientedImageSize.height
    }

    func joint(_ joint: BodyJoint, minConfidence: Float = 0.3) -> JointSample? {
        guard let sample = joints[joint], sample.confidence >= minConfidence else {
            return nil
        }
        return sample
    }

    static func from(
        observation: VNHumanBodyPoseObservation,
        orientedImageSize: CGSize,
        captureRotationDegrees: Int,
        timestamp: TimeInterval
    ) -> PoseSnapshot {
        var map: [BodyJoint: JointSample] = [:]
        map.reserveCapacity(BodyJoint.allCases.count)

        for bodyJoint in BodyJoint.allCases {
            if let point = try? observation.recognizedPoint(bodyJoint.visionJointName),
                point.confidence > 0.05
            {
                map[bodyJoint] = JointSample(
                    location: point.location,
                    confidence: point.confidence
                )
            }
        }

        return PoseSnapshot(
            joints: map,
            orientedImageSize: orientedImageSize,
            captureRotationDegrees: captureRotationDegrees,
            timestamp: timestamp
        )
    }
}
