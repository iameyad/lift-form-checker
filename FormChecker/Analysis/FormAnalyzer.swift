import CoreGraphics
import Foundation

/// Asymmetric hysteresis smoother for biomechanical form issues:
/// - Turning red requires `activationThreshold` consecutive bad frames so single-frame
///   Vision glitches don't flash red.
/// - Recovering to green decays twice as fast so hitting squat depth or deadlift lockout
///   gives immediate visual confirmation.
struct IssueSmoother: Sendable {
    private(set) var stableIssues: Set<FormIssue> = []
    private var scores: [FormIssue: Int] = [:]
    private let activationThreshold: Int

    init(activationThreshold: Int = 3) {
        self.activationThreshold = max(1, activationThreshold)
    }

    mutating func update(rawIssues: Set<FormIssue>) -> Set<FormIssue> {
        let tracked = Set(scores.keys).union(rawIssues)
        for issue in tracked {
            let delta = rawIssues.contains(issue) ? 1 : -2
            let next = max(0, min(activationThreshold, (scores[issue] ?? 0) + delta))
            scores[issue] = next
            if next >= activationThreshold {
                stableIssues.insert(issue)
            } else if next == 0 {
                stableIssues.remove(issue)
            }
        }
        // Prune fully decayed inactive issues
        scores = scores.filter { _, score in score > 0 }
        return stableIssues
    }

    mutating func reset() {
        scores.removeAll()
        stableIssues.removeAll()
    }
}

/// Stateful per-session analyzer that smooths Vision landmarks, selects the dominant
/// visible side with hysteresis, evaluates squat & deadlift biomechanics in isotropic
/// coordinates, and produces green/red skeleton segments for rendering.
struct FormAnalyzer: Sendable {
    private struct TrackedJoint: Sendable {
        var sample: JointSample
        var lastUpdated: TimeInterval
    }

    private var jointFilters: [BodyJoint: OneEuroFilter2D] = [:]
    private var trackedJoints: [BodyJoint: TrackedJoint] = [:]
    private var issueSmoother: IssueSmoother

    private var currentSide: BodySide?
    private var oppositeSideStreak: Int = 0
    private let sideSwitchFrames: Int = 8
    private let sideConfidenceMargin: Float = 0.30

    private var currentFacing: FacingDirection?
    private var oppositeFacingStreak: Int = 0
    private let facingSwitchFrames: Int = 8

    private var lastValidEvaluation: FormEvaluation?
    private var lastValidPoseTimestamp: TimeInterval?

    /// Short per-joint hold window prevents single-frame occlusion/confidence dips
    /// from blinking individual bones out of the overlay.
    private let jointHoldDuration: TimeInterval = 0.25
    /// Whole-body hold window prevents brief Vision dropouts from blanking the overlay.
    private let bodyHoldDuration: TimeInterval = 0.45
    /// Hysteresis confidence thresholds: higher to acquire a joint, lower to sustain it.
    private let acquireConfidence: Float = 0.30
    private let sustainConfidence: Float = 0.18

    init(issueSmoothingFrames: Int = 3) {
        self.issueSmoother = IssueSmoother(activationThreshold: issueSmoothingFrames)
    }

    mutating func reset() {
        jointFilters.removeAll()
        trackedJoints.removeAll()
        issueSmoother.reset()
        currentSide = nil
        oppositeSideStreak = 0
        currentFacing = nil
        oppositeFacingStreak = 0
        lastValidEvaluation = nil
        lastValidPoseTimestamp = nil
    }

    /// Called when Vision detects no body on the current frame.
    /// Holds the last valid evaluation briefly so transient dropouts do not flicker.
    mutating func handleMissingFrame(
        timestamp: TimeInterval,
        exercise: ExerciseType,
        captureRotationDegrees: Int
    ) -> FormEvaluation {
        if let lastEval = lastValidEvaluation,
            let lastTime = lastValidPoseTimestamp,
            (timestamp - lastTime) <= bodyHoldDuration
        {
            return lastEval
        }

        reset()
        return FormEvaluation(
            exercise: exercise,
            activeSide: .left,
            facing: .left,
            captureRotationDegrees: captureRotationDegrees,
            segments: [],
            nodes: [],
            activeIssues: [],
            status: .waiting
        )
    }

    /// Processes a single frame's `PoseSnapshot` and returns a complete green/red
    /// `FormEvaluation` ready for drawing.
    mutating func evaluate(
        pose: PoseSnapshot,
        exercise: ExerciseType,
        enableJointSmoothing: Bool = true
    ) -> FormEvaluation {
        let stabilizedPose = stabilize(pose: pose, enableSmoothing: enableJointSmoothing)
        let side = resolveDominantSide(in: stabilizedPose)
        let facing = resolveFacingDirection(in: stabilizedPose, activeSide: side)

        let rawIssues: Set<FormIssue>
        let hasMinimumBody: Bool

        switch exercise {
        case .squat:
            (rawIssues, hasMinimumBody) = analyzeSquat(
                pose: stabilizedPose,
                side: side,
                facing: facing
            )
        case .deadlift:
            (rawIssues, hasMinimumBody) = analyzeDeadlift(
                pose: stabilizedPose,
                side: side,
                facing: facing
            )
        }

        guard hasMinimumBody else {
            return handleMissingFrame(
                timestamp: pose.timestamp,
                exercise: exercise,
                captureRotationDegrees: pose.captureRotationDegrees
            )
        }

        let stableIssues = issueSmoother.update(rawIssues: rawIssues)
        let (segments, nodes) = buildSkeleton(
            pose: stabilizedPose,
            exercise: exercise,
            side: side,
            facing: facing,
            issues: stableIssues
        )

        let status = resolveStatus(exercise: exercise, issues: stableIssues)

        let evaluation = FormEvaluation(
            exercise: exercise,
            activeSide: side,
            facing: facing,
            captureRotationDegrees: pose.captureRotationDegrees,
            segments: segments,
            nodes: nodes,
            activeIssues: stableIssues,
            status: status
        )

        lastValidEvaluation = evaluation
        lastValidPoseTimestamp = pose.timestamp
        return evaluation
    }

    // MARK: - Joint Stabilization (Hysteresis + Persistence + One-Euro Smoothing)

    private mutating func stabilize(
        pose: PoseSnapshot,
        enableSmoothing: Bool
    ) -> PoseSnapshot {
        var resolvedJoints: [BodyJoint: JointSample] = [:]
        resolvedJoints.reserveCapacity(BodyJoint.allCases.count)

        for joint in BodyJoint.allCases {
            let existing = trackedJoints[joint]
            let requiredConfidence = (existing != nil) ? sustainConfidence : acquireConfidence

            if let incoming = pose.joints[joint], incoming.confidence >= requiredConfidence {
                let location: CGPoint
                if enableSmoothing {
                    var filter = jointFilters[joint] ?? OneEuroFilter2D()
                    location = filter.filter(incoming.location, timestamp: pose.timestamp)
                    jointFilters[joint] = filter
                } else {
                    location = incoming.location
                }

                // Promote sustained joints above the downstream 0.30 gate so they don't flicker
                let effectiveConfidence = max(incoming.confidence, acquireConfidence)
                let sample = JointSample(location: location, confidence: effectiveConfidence)
                trackedJoints[joint] = TrackedJoint(sample: sample, lastUpdated: pose.timestamp)
                resolvedJoints[joint] = sample
            } else if let existing, (pose.timestamp - existing.lastUpdated) <= jointHoldDuration {
                // Hold last known good position across brief occlusion/blur frames
                resolvedJoints[joint] = existing.sample
            } else {
                trackedJoints.removeValue(forKey: joint)
                jointFilters.removeValue(forKey: joint)
            }
        }

        return PoseSnapshot(
            joints: resolvedJoints,
            orientedImageSize: pose.orientedImageSize,
            captureRotationDegrees: pose.captureRotationDegrees,
            timestamp: pose.timestamp
        )
    }

    private mutating func resolveFacingDirection(
        in pose: PoseSnapshot,
        activeSide: BodySide
    ) -> FacingDirection {
        let inferred = PoseGeometry.inferFacingDirection(in: pose, activeSide: activeSide)
        let fallback: FacingDirection = (activeSide == .left) ? .left : .right

        guard let locked = currentFacing else {
            let initial = inferred ?? fallback
            currentFacing = initial
            oppositeFacingStreak = 0
            return initial
        }

        guard let candidate = inferred else {
            oppositeFacingStreak = 0
            return locked
        }

        if candidate == locked {
            oppositeFacingStreak = 0
            return locked
        }

        oppositeFacingStreak += 1
        if oppositeFacingStreak >= facingSwitchFrames {
            currentFacing = candidate
            oppositeFacingStreak = 0
            return candidate
        }

        return locked
    }

    // MARK: - Side Selection with Hysteresis

    private mutating func resolveDominantSide(in pose: PoseSnapshot) -> BodySide {
        func sideScore(_ side: BodySide) -> Float {
            let weights: [(BodyJoint, Float)] = [
                (side.hip, 1.2),
                (side.knee, 1.2),
                (side.shoulder, 1.0),
                (side.ankle, 0.8),
            ]
            return weights.reduce(0) { sum, item in
                sum + (pose.joints[item.0]?.confidence ?? 0) * item.1
            }
        }

        let leftScore = sideScore(.left)
        let rightScore = sideScore(.right)
        let candidate: BodySide = rightScore > leftScore ? .right : .left

        guard let lockedSide = currentSide else {
            currentSide = candidate
            oppositeSideStreak = 0
            return candidate
        }

        if candidate == lockedSide {
            oppositeSideStreak = 0
            return lockedSide
        }

        // If the previously locked side is no longer visible at all, switch immediately.
        let lockedScore = (lockedSide == .left) ? leftScore : rightScore
        if lockedScore < 0.3 {
            currentSide = candidate
            oppositeSideStreak = 0
            return candidate
        }

        let margin = abs(rightScore - leftScore)
        if margin >= sideConfidenceMargin {
            oppositeSideStreak += 1
            if oppositeSideStreak >= sideSwitchFrames {
                currentSide = candidate
                oppositeSideStreak = 0
                return candidate
            }
        } else {
            oppositeSideStreak = 0
        }

        return lockedSide
    }

    // MARK: - Squat Biomechanics

    private func analyzeSquat(
        pose: PoseSnapshot,
        side: BodySide,
        facing: FacingDirection
    ) -> (issues: Set<FormIssue>, hasMinimumBody: Bool) {
        guard let hipSample = pose.joint(side.hip, minConfidence: 0.30),
            let kneeSample = pose.joint(side.knee, minConfidence: 0.30)
        else {
            return ([], false)
        }

        let aspect = pose.aspectRatio
        let hip = PoseGeometry.toIsotropic(hipSample.location, aspectRatio: aspect)
        let knee = PoseGeometry.toIsotropic(kneeSample.location, aspectRatio: aspect)
        let thigh = PoseGeometry.distance(hip, knee)
        guard thigh > 0.02 else { return ([], false) }

        var issues: Set<FormIssue> = []

        // Determine if lifter has descended past standing into the active squat zone.
        let kneeFlexDeg: CGFloat?
        if let ankleSample = pose.joint(side.ankle, minConfidence: 0.30) {
            let ankle = PoseGeometry.toIsotropic(ankleSample.location, aspectRatio: aspect)
            kneeFlexDeg = PoseGeometry.angleDegrees(a: hip, vertex: knee, b: ankle)
        } else {
            kneeFlexDeg = nil
        }

        let inSquatDepthZone: Bool
        if let kneeFlexDeg {
            inSquatDepthZone = kneeFlexDeg < 135.0
        } else {
            inSquatDepthZone = (hip.y - knee.y) < thigh * 0.60
        }

        // 1. Squat Depth: at the bottom of a squat, hips should align with (or drop below)
        // the top of the knee without requiring excessive ass-to-grass depth.
        if inSquatDepthZone {
            let topKnee = PoseGeometry.topOfKneeIsotropic(knee: knee, hip: hip)
            let alignmentSlack = thigh * 0.08
            if hip.y > topKnee.y + alignmentSlack {
                issues.insert(.squatTooShallow)
            }
        }

        // 2. Squat Balance & Torso Integrity (body-type invariant):
        // Long-femur lifters naturally lean further forward than short-femur lifters,
        // so we check midfoot stacking rather than a rigid torso angle, plus an
        // extreme-collapse guard (> 62° forward lean).
        if let shoulderSample = pose.joint(side.shoulder, minConfidence: 0.30) {
            let shoulder = PoseGeometry.toIsotropic(shoulderSample.location, aspectRatio: aspect)
            let torsoAngle = PoseGeometry.signedTorsoAngleFromVertical(
                hip: hip,
                shoulder: shoulder,
                facing: facing
            )

            if torsoAngle > 62.0 {
                issues.insert(.squatExcessiveForwardLean)
            }

            let inBalanceZone = (kneeFlexDeg ?? 120.0) < 145.0
            if inBalanceZone, let ankleSample = pose.joint(side.ankle, minConfidence: 0.30) {
                let ankle = PoseGeometry.toIsotropic(ankleSample.location, aspectRatio: aspect)
                let shin = PoseGeometry.distance(knee, ankle)
                if shin > 0.02 {
                    let midFoot = PoseGeometry.midFootIsotropic(
                        knee: knee,
                        ankle: ankle,
                        facing: facing
                    )
                    let horizontalDrift = abs(shoulder.x - midFoot.x)
                    if horizontalDrift > shin * 0.42 {
                        issues.insert(.squatBalanceDrift)
                    }
                }
            }
        }

        return (issues, true)
    }

    // MARK: - Deadlift Biomechanics

    private func analyzeDeadlift(
        pose: PoseSnapshot,
        side: BodySide,
        facing: FacingDirection
    ) -> (issues: Set<FormIssue>, hasMinimumBody: Bool) {
        guard let shoulderSample = pose.joint(side.shoulder, minConfidence: 0.30),
            let hipSample = pose.joint(side.hip, minConfidence: 0.30)
        else {
            return ([], false)
        }

        let aspect = pose.aspectRatio
        let shoulder = PoseGeometry.toIsotropic(shoulderSample.location, aspectRatio: aspect)
        let hip = PoseGeometry.toIsotropic(hipSample.location, aspectRatio: aspect)
        let torsoLen = PoseGeometry.distance(shoulder, hip)
        guard torsoLen > 0.02 else { return ([], false) }

        var issues: Set<FormIssue> = []

        // Signed torso angle from vertical:
        // > 0 = hinged forward, 0 = vertical, < 0 = shoulders behind hips.
        let torsoLeanDeg = PoseGeometry.signedTorsoAngleFromVertical(
            hip: hip,
            shoulder: shoulder,
            facing: facing
        )

        // 1. Over-extension check (active in every phase):
        // At lockout, shoulders should be slightly behind hips (~0° to -10°),
        // NOT leaning way back past -10° (lumbar hyperextension).
        if torsoLeanDeg < -10.0 {
            issues.insert(.deadliftOverextension)
        }

        let kneeAngleDeg: CGFloat?
        if let kneeSample = pose.joint(side.knee, minConfidence: 0.30),
            let ankleSample = pose.joint(side.ankle, minConfidence: 0.30)
        {
            let knee = PoseGeometry.toIsotropic(kneeSample.location, aspectRatio: aspect)
            let ankle = PoseGeometry.toIsotropic(ankleSample.location, aspectRatio: aspect)
            kneeAngleDeg = PoseGeometry.angleDegrees(a: hip, vertex: knee, b: ankle)
        } else {
            kneeAngleDeg = nil
        }

        if let wristSample = pose.joint(side.wrist, minConfidence: 0.30) {
            let wrist = PoseGeometry.toIsotropic(wristSample.location, aspectRatio: aspect)
            let isHingedOrPulling =
                torsoLeanDeg > 15.0 || (hip.y - wrist.y) > torsoLen * 0.22

            // 2. Bar / Shoulder Alignment during setup & pull:
            // Keep shoulders stacked straight over the bar (wrist).
            if isHingedOrPulling && (shoulder.y - wrist.y) > torsoLen * 0.20 {
                let armAngleDeg = PoseGeometry.signedArmAngleFromVertical(
                    shoulder: shoulder,
                    wrist: wrist,
                    facing: facing
                )
                // armAngleDeg > 0: wrist/bar is forward of shoulder (bar too far forward / shoulders behind bar)
                // armAngleDeg < 0: shoulder is forward of wrist (natural slight scapula-over-bar up to ~15°)
                if armAngleDeg > 12.0 {
                    issues.insert(.deadliftBarDriftForward)
                } else if armAngleDeg < -15.0 {
                    issues.insert(.deadliftBarDriftBack)
                }
            }

            // 3. Lockout posture check:
            // When standing with knees locked and bar near hip level, shoulders should be
            // stacked upright or slightly behind hips (not stuck forward in a soft lockout).
            let kneesExtended = (kneeAngleDeg ?? 170.0) >= 158.0
            let barAtHipHeight = abs(wrist.y - hip.y) <= torsoLen * 0.28
            if kneesExtended && barAtHipHeight && torsoLeanDeg > 8.0 && torsoLeanDeg <= 15.0 {
                issues.insert(.deadliftIncompleteLockout)
            }
        }

        return (issues, true)
    }

    // MARK: - Skeleton Construction (Green = Good, Red = Bad)

    private func buildSkeleton(
        pose: PoseSnapshot,
        exercise: ExerciseType,
        side: BodySide,
        facing: FacingDirection,
        issues: Set<FormIssue>
    ) -> ([SkeletonSegment], [SkeletonNode]) {
        let aspect = pose.aspectRatio
        var segments: [SkeletonSegment] = []
        var nodes: [SkeletonNode] = []

        let ankle = pose.joint(side.ankle, minConfidence: 0.3)?.location
        let knee = pose.joint(side.knee, minConfidence: 0.3)?.location
        let hip = pose.joint(side.hip, minConfidence: 0.3)?.location
        let shoulder = pose.joint(side.shoulder, minConfidence: 0.3)?.location
        let wrist = pose.joint(side.wrist, minConfidence: 0.3)?.location

        // Determine per-region green/red quality
        let depthBad = issues.contains(.squatTooShallow)
        let torsoBad: Bool = {
            switch exercise {
            case .squat:
                return issues.contains(.squatBalanceDrift)
                    || issues.contains(.squatExcessiveForwardLean)
            case .deadlift:
                return issues.contains(.deadliftOverextension)
                    || issues.contains(.deadliftIncompleteLockout)
            }
        }()
        let barBad =
            issues.contains(.deadliftBarDriftForward)
            || issues.contains(.deadliftBarDriftBack)

        let depthQuality: FormQuality = depthBad ? .bad : .good
        let torsoQuality: FormQuality = torsoBad ? .bad : .good
        let barQuality: FormQuality = barBad ? .bad : .good

        // Keep the overlay focused from the shoulders down on the key form landmarks:
        // Squat: shoulder, hip, top of knee (+ subtle shoulder -> mid-foot guide)
        // Deadlift: shoulder, hip, wrist (bar)
        switch exercise {
        case .squat:
            var topKneeNorm: CGPoint?
            if let knee, let hip {
                let kneeIso = PoseGeometry.toIsotropic(knee, aspectRatio: aspect)
                let hipIso = PoseGeometry.toIsotropic(hip, aspectRatio: aspect)
                let topKneeIso = PoseGeometry.topOfKneeIsotropic(knee: kneeIso, hip: hipIso)
                let resolvedTopKnee = PoseGeometry.fromIsotropic(topKneeIso, aspectRatio: aspect)
                topKneeNorm = resolvedTopKnee

                segments.append(
                    SkeletonSegment(
                        id: "thigh",
                        start: resolvedTopKnee,
                        end: hip,
                        quality: depthQuality
                    )
                )
            }

            if let hip, let shoulder {
                segments.append(
                    SkeletonSegment(
                        id: "torso",
                        start: hip,
                        end: shoulder,
                        quality: torsoQuality
                    )
                )
            }

            if let shoulder, let knee, let ankle {
                let kneeIso = PoseGeometry.toIsotropic(knee, aspectRatio: aspect)
                let ankleIso = PoseGeometry.toIsotropic(ankle, aspectRatio: aspect)
                let midFootIso = PoseGeometry.midFootIsotropic(
                    knee: kneeIso,
                    ankle: ankleIso,
                    facing: facing
                )
                let midFootNorm = PoseGeometry.fromIsotropic(midFootIso, aspectRatio: aspect)
                let balanceQuality: FormQuality =
                    issues.contains(.squatBalanceDrift) ? .bad : .good

                segments.append(
                    SkeletonSegment(
                        id: "squatMidFootGuide",
                        start: midFootNorm,
                        end: shoulder,
                        quality: balanceQuality,
                        isDashedGuide: true
                    )
                )
                nodes.append(
                    SkeletonNode(
                        id: "midFoot",
                        location: midFootNorm,
                        quality: balanceQuality,
                        isReferenceMarker: true
                    )
                )
            }

            if let topKneeNorm {
                nodes.append(
                    SkeletonNode(id: "topOfKnee", location: topKneeNorm, quality: depthQuality)
                )
            }
            if let hip {
                let hipQuality: FormQuality = (depthBad || torsoBad) ? .bad : .good
                nodes.append(SkeletonNode(id: "hip", location: hip, quality: hipQuality))
            }
            if let shoulder {
                nodes.append(SkeletonNode(id: "shoulder", location: shoulder, quality: torsoQuality))
            }

        case .deadlift:
            if let hip, let shoulder {
                segments.append(
                    SkeletonSegment(
                        id: "torso",
                        start: hip,
                        end: shoulder,
                        quality: torsoQuality
                    )
                )
            }

            if let shoulder, let wrist {
                segments.append(
                    SkeletonSegment(
                        id: "barAlignment",
                        start: shoulder,
                        end: wrist,
                        quality: barQuality
                    )
                )
            }

            if let hip {
                nodes.append(SkeletonNode(id: "hip", location: hip, quality: torsoQuality))
            }
            if let shoulder {
                let shoulderQuality: FormQuality = (torsoBad || barBad) ? .bad : .good
                nodes.append(
                    SkeletonNode(id: "shoulder", location: shoulder, quality: shoulderQuality)
                )
            }
            if let wrist {
                nodes.append(SkeletonNode(id: "wrist", location: wrist, quality: barQuality))
            }
        }

        return (segments, nodes)
    }

    private func resolveStatus(
        exercise: ExerciseType,
        issues: Set<FormIssue>
    ) -> OverallFormStatus {
        guard !issues.isEmpty else {
            return .good("Good \(exercise.rawValue) Form")
        }

        // Prioritize the most actionable issue first
        let priority: [FormIssue] = [
            .deadliftOverextension,
            .deadliftBarDriftForward,
            .deadliftBarDriftBack,
            .deadliftIncompleteLockout,
            .squatTooShallow,
            .squatExcessiveForwardLean,
            .squatBalanceDrift,
        ]

        if let primary = priority.first(where: { issues.contains($0) }) {
            return .bad(primary.cueText)
        }
        return .bad("Adjust Posture")
    }
}
