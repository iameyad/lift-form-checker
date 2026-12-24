import CoreGraphics
import Foundation

enum FormQuality: Sendable, Equatable {
    case good
    case bad
}

enum OverallFormStatus: Sendable, Equatable {
    case waiting
    case good(String)
    case bad(String)
}

/// A skeleton bone segment in Vision normalized upright coordinates.
struct SkeletonSegment: Sendable, Equatable, Identifiable {
    let id: String
    let start: CGPoint
    let end: CGPoint
    let quality: FormQuality
    let isDashedGuide: Bool

    init(
        id: String,
        start: CGPoint,
        end: CGPoint,
        quality: FormQuality,
        isDashedGuide: Bool = false
    ) {
        self.id = id
        self.start = start
        self.end = end
        self.quality = quality
        self.isDashedGuide = isDashedGuide
    }
}

/// A skeleton joint dot in Vision normalized upright coordinates.
struct SkeletonNode: Sendable, Equatable, Identifiable {
    let id: String
    let location: CGPoint
    let quality: FormQuality
    let isReferenceMarker: Bool

    init(
        id: String,
        location: CGPoint,
        quality: FormQuality,
        isReferenceMarker: Bool = false
    ) {
        self.id = id
        self.location = location
        self.quality = quality
        self.isReferenceMarker = isReferenceMarker
    }
}

/// Specific biomechanical issues detected on a frame.
enum FormIssue: String, Hashable, Sendable {
    case squatTooShallow
    case squatBalanceDrift
    case squatExcessiveForwardLean
    case deadliftBarDriftForward
    case deadliftBarDriftBack
    case deadliftOverextension
    case deadliftIncompleteLockout

    var cueText: String {
        switch self {
        case .squatTooShallow:
            return "Go deeper — align hips with top of knee"
        case .squatBalanceDrift:
            return "Keep shoulders stacked over mid-foot"
        case .squatExcessiveForwardLean:
            return "Keep chest up — excessive forward lean"
        case .deadliftBarDriftForward:
            return "Bar too far forward — pull close to shins"
        case .deadliftBarDriftBack:
            return "Shoulders behind bar — stack over wrists"
        case .deadliftOverextension:
            return "Don't over-extend — stop leaning back at lockout"
        case .deadliftIncompleteLockout:
            return "Finish lockout — bring shoulders slightly behind hips"
        }
    }
}

/// Complete frame evaluation ready for rendering on `SkeletonOverlayView`.
struct FormEvaluation: Sendable, Equatable {
    let exercise: ExerciseType
    let activeSide: BodySide
    let facing: FacingDirection
    let captureRotationDegrees: Int
    let segments: [SkeletonSegment]
    let nodes: [SkeletonNode]
    let activeIssues: Set<FormIssue>
    let status: OverallFormStatus

    static let empty = FormEvaluation(
        exercise: .squat,
        activeSide: .left,
        facing: .left,
        captureRotationDegrees: 90,
        segments: [],
        nodes: [],
        activeIssues: [],
        status: .waiting
    )
}
