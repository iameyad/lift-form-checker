import CoreGraphics
import Foundation
import Testing
@testable import FormChecker

struct FormAnalyzerTests {

    // Helper: constructs a PoseSnapshot from isotropic coordinates (origin bottom-left, +Y up)
    // so tests remain easy to read and verify across arbitrary image aspect ratios.
    private func makePose(
        isotropicJoints: [BodyJoint: CGPoint],
        imageSize: CGSize = CGSize(width: 1080, height: 1920),
        timestamp: TimeInterval = 1.0
    ) -> PoseSnapshot {
        let aspect = imageSize.width / imageSize.height
        var joints: [BodyJoint: JointSample] = [:]
        for (joint, isoPt) in isotropicJoints {
            let norm = PoseGeometry.fromIsotropic(isoPt, aspectRatio: aspect)
            joints[joint] = JointSample(location: norm, confidence: 0.95)
        }
        return PoseSnapshot(
            joints: joints,
            orientedImageSize: imageSize,
            captureRotationDegrees: 90,
            timestamp: timestamp
        )
    }

    // MARK: - Squat Tests

    @Test func standingUprightBeforeSquatIsGreen() {
        var analyzer = FormAnalyzer(issueSmoothingFrames: 1)
        let pose = makePose(isotropicJoints: [
            .leftAnkle: CGPoint(x: 0.28, y: 0.12),
            .leftKnee: CGPoint(x: 0.29, y: 0.32),
            .leftHip: CGPoint(x: 0.28, y: 0.54),
            .leftShoulder: CGPoint(x: 0.28, y: 0.78),
            .neck: CGPoint(x: 0.28, y: 0.82),
            .nose: CGPoint(x: 0.23, y: 0.84),
        ])

        let eval = analyzer.evaluate(pose: pose, exercise: .squat, enableJointSmoothing: false)
        #expect(!eval.segments.isEmpty)
        #expect(eval.activeIssues.isEmpty)
        #expect(eval.segments.allSatisfy { $0.quality == .good })
    }

    @Test func shallowSquatFlagsHipAboveTopOfKneeRed() {
        var analyzer = FormAnalyzer(issueSmoothingFrames: 1)
        // Lifter facing left: knee bent ~105°, hip clearly above top of knee
        let pose = makePose(isotropicJoints: [
            .leftAnkle: CGPoint(x: 0.30, y: 0.12),
            .leftKnee: CGPoint(x: 0.22, y: 0.31),
            .leftHip: CGPoint(x: 0.39, y: 0.44),       // well above topOfKnee (~0.31 + 0.026 = 0.336)
            .leftShoulder: CGPoint(x: 0.25, y: 0.65),  // stacked nicely over midfoot (~0.244)
            .neck: CGPoint(x: 0.23, y: 0.69),
            .nose: CGPoint(x: 0.19, y: 0.70),
        ])

        let eval = analyzer.evaluate(pose: pose, exercise: .squat, enableJointSmoothing: false)
        #expect(eval.activeIssues.contains(.squatTooShallow))
        let thigh = eval.segments.first { $0.id == "thigh" }
        #expect(thigh?.quality == .bad)
        // Ensure no redundant depth guide, raw knee dot, or neck/head segments are rendered
        #expect(eval.segments.first { $0.id == "squatDepthGuide" } == nil)
        #expect(eval.segments.first { $0.id == "neck" || $0.id == "head" } == nil)
        #expect(eval.nodes.contains { $0.id == "topOfKnee" })
        #expect(!eval.nodes.contains { $0.id == "knee" || $0.id == "neck" })
    }

    @Test func hipAlignedWithTopOfKneeIsGreenWithoutNeedingAssToGrassDepth() {
        var analyzer = FormAnalyzer(issueSmoothingFrames: 1)
        // Thigh ~0.20 long -> topOfKnee is at knee.y + 0.03 = 0.33.
        // Hip right around 0.335 (aligned with top of knee) should pass green!
        let pose = makePose(isotropicJoints: [
            .leftAnkle: CGPoint(x: 0.30, y: 0.12),
            .leftKnee: CGPoint(x: 0.22, y: 0.30),
            .leftHip: CGPoint(x: 0.42, y: 0.335),
            .leftShoulder: CGPoint(x: 0.25, y: 0.56),
            .neck: CGPoint(x: 0.23, y: 0.60),
            .nose: CGPoint(x: 0.19, y: 0.61),
        ])

        let eval = analyzer.evaluate(pose: pose, exercise: .squat, enableJointSmoothing: false)
        #expect(eval.activeIssues.isEmpty)
        let thigh = eval.segments.first { $0.id == "thigh" }
        let topKneeNode = eval.nodes.first { $0.id == "topOfKnee" }
        #expect(thigh?.quality == .good)
        #expect(thigh?.start == topKneeNode?.location)
    }

    @Test func parallelAndBelowSquatIsGreenAcrossBodyScalesAndOrientations() {
        // Test both a small/far lifter and a large/close lifter, in portrait & landscape
        let scales: [CGFloat] = [0.65, 1.0, 1.35]
        let sizes: [CGSize] = [
            CGSize(width: 1080, height: 1920),
            CGSize(width: 1920, height: 1080),
        ]

        for size in sizes {
            for scale in scales {
                var analyzer = FormAnalyzer(issueSmoothingFrames: 1)
                let origin = CGPoint(x: 0.35, y: 0.15)
                func pt(_ dx: CGFloat, _ dy: CGFloat) -> CGPoint {
                    CGPoint(x: origin.x + dx * scale, y: origin.y + dy * scale)
                }

                // Facing left, hip slightly below top of knee, shoulder stacked over midfoot
                let pose = makePose(
                    isotropicJoints: [
                        .leftAnkle: pt(0.00, 0.00),
                        .leftKnee: pt(-0.08, 0.18),
                        .leftHip: pt(0.12, 0.19),        // topOfKnee is at y = 0.18 + 0.12*0.20 = 0.204 -> hip is below topOfKnee!
                        .leftShoulder: pt(-0.04, 0.40),  // right over midfoot (-0.055)
                        .neck: pt(-0.06, 0.43),
                        .nose: pt(-0.10, 0.44),
                    ],
                    imageSize: size
                )

                let eval = analyzer.evaluate(pose: pose, exercise: .squat, enableJointSmoothing: false)
                #expect(!eval.segments.isEmpty)
                #expect(eval.activeIssues.isEmpty, "Expected green squat for size \(size), scale \(scale), got \(eval.activeIssues)")
            }
        }
    }

    // MARK: - Deadlift Tests

    @Test func deadliftSetupWithShouldersOverWristsIsGreen() {
        var analyzer = FormAnalyzer(issueSmoothingFrames: 1)
        // Lifter facing right, hinged over bar, wrist directly underneath shoulder
        let pose = makePose(isotropicJoints: [
            .rightAnkle: CGPoint(x: 0.28, y: 0.12),
            .rightKnee: CGPoint(x: 0.32, y: 0.30),
            .rightHip: CGPoint(x: 0.20, y: 0.46),
            .rightShoulder: CGPoint(x: 0.35, y: 0.58),
            .rightElbow: CGPoint(x: 0.35, y: 0.40),
            .rightWrist: CGPoint(x: 0.35, y: 0.22),    // straight under shoulder
            .neck: CGPoint(x: 0.38, y: 0.60),
            .nose: CGPoint(x: 0.43, y: 0.61),
        ])

        let eval = analyzer.evaluate(pose: pose, exercise: .deadlift, enableJointSmoothing: false)
        #expect(!eval.segments.isEmpty)
        #expect(eval.activeIssues.isEmpty)
        #expect(eval.segments.allSatisfy { $0.quality == .good })
    }

    @Test func deadliftBarDriftingFarForwardFlagsRed() {
        var analyzer = FormAnalyzer(issueSmoothingFrames: 1)
        // Lifter facing right, wrist/bar far ahead of shoulder (~27° forward)
        let pose = makePose(isotropicJoints: [
            .rightAnkle: CGPoint(x: 0.28, y: 0.12),
            .rightKnee: CGPoint(x: 0.32, y: 0.30),
            .rightHip: CGPoint(x: 0.20, y: 0.46),
            .rightShoulder: CGPoint(x: 0.32, y: 0.58),
            .rightElbow: CGPoint(x: 0.40, y: 0.40),
            .rightWrist: CGPoint(x: 0.48, y: 0.26),    // far in front of shoulder
            .neck: CGPoint(x: 0.35, y: 0.60),
            .nose: CGPoint(x: 0.40, y: 0.61),
        ])

        let eval = analyzer.evaluate(pose: pose, exercise: .deadlift, enableJointSmoothing: false)
        #expect(eval.activeIssues.contains(.deadliftBarDriftForward))
        let barLine = eval.segments.first { $0.id == "barAlignment" }
        #expect(barLine?.quality == .bad)
        // Deadlift overlay focuses on hip, shoulder, and wrist only (no neck/head clutter)
        #expect(Set(eval.nodes.map(\.id)) == Set(["hip", "shoulder", "wrist"]))
        #expect(Set(eval.segments.map(\.id)) == Set(["torso", "barAlignment"]))
    }

    @Test func deadliftLockoutSlightlyBehindHipsIsGreen() {
        var analyzer = FormAnalyzer(issueSmoothingFrames: 1)
        // Facing right: shoulders ~5° behind hips at lockout -> ideal lockout!
        let pose = makePose(isotropicJoints: [
            .rightAnkle: CGPoint(x: 0.28, y: 0.10),
            .rightKnee: CGPoint(x: 0.28, y: 0.30),
            .rightHip: CGPoint(x: 0.28, y: 0.50),
            .rightShoulder: CGPoint(x: 0.26, y: 0.74), // ~4.8° behind hip
            .rightElbow: CGPoint(x: 0.27, y: 0.60),
            .rightWrist: CGPoint(x: 0.28, y: 0.48),
            .neck: CGPoint(x: 0.26, y: 0.78),
            .nose: CGPoint(x: 0.31, y: 0.80),
        ])

        let eval = analyzer.evaluate(pose: pose, exercise: .deadlift, enableJointSmoothing: false)
        #expect(!eval.segments.isEmpty)
        #expect(eval.activeIssues.isEmpty)
        #expect(eval.segments.allSatisfy { $0.quality == .good })
    }

    @Test func deadliftIncompleteSoftLockoutFlagsRed() {
        var analyzer = FormAnalyzer(issueSmoothingFrames: 1)
        // Facing right: standing with straight knees, bar at hip height, but shoulders still ~12° forward
        let pose = makePose(isotropicJoints: [
            .rightAnkle: CGPoint(x: 0.28, y: 0.10),
            .rightKnee: CGPoint(x: 0.28, y: 0.30),
            .rightHip: CGPoint(x: 0.28, y: 0.50),
            .rightShoulder: CGPoint(x: 0.33, y: 0.74), // ~11.8° forward
            .rightElbow: CGPoint(x: 0.31, y: 0.60),
            .rightWrist: CGPoint(x: 0.30, y: 0.49),
            .neck: CGPoint(x: 0.34, y: 0.78),
            .nose: CGPoint(x: 0.39, y: 0.80),
        ])

        let eval = analyzer.evaluate(pose: pose, exercise: .deadlift, enableJointSmoothing: false)
        #expect(eval.activeIssues.contains(.deadliftIncompleteLockout))
        let torso = eval.segments.first { $0.id == "torso" }
        #expect(torso?.quality == .bad)
    }

    @Test func squatBalanceDriftFlagsTorsoAndMidFootRed() {
        var analyzer = FormAnalyzer(issueSmoothingFrames: 1)
        // Facing left, deep squat at parallel, but shoulders pitched way forward past toes
        let pose = makePose(isotropicJoints: [
            .leftAnkle: CGPoint(x: 0.40, y: 0.12),
            .leftKnee: CGPoint(x: 0.32, y: 0.30),
            .leftHip: CGPoint(x: 0.52, y: 0.31),
            .leftShoulder: CGPoint(x: 0.20, y: 0.46), // far past midfoot (~0.345)
            .neck: CGPoint(x: 0.17, y: 0.48),
            .nose: CGPoint(x: 0.13, y: 0.48),
        ])

        let eval = analyzer.evaluate(pose: pose, exercise: .squat, enableJointSmoothing: false)
        #expect(eval.activeIssues.contains(.squatBalanceDrift))
        let guide = eval.segments.first { $0.id == "squatMidFootGuide" }
        #expect(guide?.quality == .bad)
    }

    @Test func deadliftLockoutOverExtensionFlagsRed() {
        var analyzer = FormAnalyzer(issueSmoothingFrames: 1)
        // Facing right: shoulders ~18° behind hips -> hyperextension!
        let pose = makePose(isotropicJoints: [
            .rightAnkle: CGPoint(x: 0.28, y: 0.10),
            .rightKnee: CGPoint(x: 0.28, y: 0.30),
            .rightHip: CGPoint(x: 0.30, y: 0.50),
            .rightShoulder: CGPoint(x: 0.22, y: 0.74), // ~18.4° behind hip
            .rightElbow: CGPoint(x: 0.25, y: 0.60),
            .rightWrist: CGPoint(x: 0.29, y: 0.48),
            .neck: CGPoint(x: 0.21, y: 0.78),
            .nose: CGPoint(x: 0.26, y: 0.80),
        ])

        let eval = analyzer.evaluate(pose: pose, exercise: .deadlift, enableJointSmoothing: false)
        #expect(eval.activeIssues.contains(.deadliftOverextension))
        let torso = eval.segments.first { $0.id == "torso" }
        #expect(torso?.quality == .bad)
    }

    // MARK: - Smoother Hysteresis

    @Test func issueSmootherIgnoresSingleFrameGlitches() {
        var smoother = IssueSmoother(activationThreshold: 4)

        // 1 bad frame should not trigger
        #expect(smoother.update(rawIssues: [.squatTooShallow]).isEmpty)
        // Back to good -> stays clean
        #expect(smoother.update(rawIssues: []).isEmpty)

        // 4 consecutive bad frames -> triggers reliably
        _ = smoother.update(rawIssues: [.squatTooShallow])
        _ = smoother.update(rawIssues: [.squatTooShallow])
        _ = smoother.update(rawIssues: [.squatTooShallow])
        let active = smoother.update(rawIssues: [.squatTooShallow])
        #expect(active.contains(.squatTooShallow))

        // Recovering back to good clears quickly (asymmetric decay -2 per good frame)
        _ = smoother.update(rawIssues: [])
        _ = smoother.update(rawIssues: [])
        #expect(smoother.stableIssues.isEmpty)
    }

    @Test func oneEuroFilterTracksFastSquatMovementWithoutSluggishLag() {
        var filter = OneEuroFilter2D()
        // Simulate standing still for 5 frames at y = 0.60, then descending briskly at 0.45 units/sec
        for i in 0..<5 {
            _ = filter.filter(CGPoint(x: 0.5, y: 0.60), timestamp: Double(i) / 30.0)
        }
        var lastRawY = 0.60
        var lastFilteredY = 0.60
        for step in 1...10 {
            let t = Double(4 + step) / 30.0
            lastRawY = 0.60 - 0.015 * Double(step) // 0.45 normalized units/sec
            lastFilteredY = Double(filter.filter(CGPoint(x: 0.5, y: lastRawY), timestamp: t).y)
        }
        // Lag should stay well under 0.025 (~1.5 frames), not the old ~0.075 sluggish trail
        #expect(abs(lastFilteredY - lastRawY) < 0.025)
    }

    // MARK: - Anti-Flicker Persistence

    @Test func briefVisionDropoutHoldsSkeletonWithoutFlickering() {
        var analyzer = FormAnalyzer(issueSmoothingFrames: 1)
        let pose = makePose(
            isotropicJoints: [
                .leftAnkle: CGPoint(x: 0.28, y: 0.12),
                .leftKnee: CGPoint(x: 0.29, y: 0.32),
                .leftHip: CGPoint(x: 0.28, y: 0.54),
                .leftShoulder: CGPoint(x: 0.28, y: 0.78),
            ],
            timestamp: 1.0
        )

        let first = analyzer.evaluate(pose: pose, exercise: .squat)
        #expect(!first.segments.isEmpty)

        // Single missed Vision frame 33ms later should hold the skeleton (no blink to blank)
        let held = analyzer.handleMissingFrame(
            timestamp: 1.033,
            exercise: .squat,
            captureRotationDegrees: 90
        )
        #expect(held == first)

        // Missing for > 0.45s clears cleanly to waiting
        let cleared = analyzer.handleMissingFrame(
            timestamp: 1.60,
            exercise: .squat,
            captureRotationDegrees: 90
        )
        #expect(cleared.status == .waiting)
        #expect(cleared.segments.isEmpty)
    }

    @Test func briefJointOcclusionHoldsIndividualBoneWithoutBlinking() {
        var analyzer = FormAnalyzer(issueSmoothingFrames: 1)
        let fullDeadlift = makePose(
            isotropicJoints: [
                .rightHip: CGPoint(x: 0.20, y: 0.46),
                .rightShoulder: CGPoint(x: 0.35, y: 0.58),
                .rightWrist: CGPoint(x: 0.35, y: 0.22),
            ],
            timestamp: 2.0
        )
        let first = analyzer.evaluate(pose: fullDeadlift, exercise: .deadlift)
        #expect(first.segments.contains { $0.id == "barAlignment" })

        // 50ms later, wrist is briefly occluded behind a plate
        let occludedWrist = makePose(
            isotropicJoints: [
                .rightHip: CGPoint(x: 0.20, y: 0.46),
                .rightShoulder: CGPoint(x: 0.35, y: 0.58),
            ],
            timestamp: 2.05
        )
        let second = analyzer.evaluate(pose: occludedWrist, exercise: .deadlift)
        #expect(second.segments.contains { $0.id == "barAlignment" })
    }
}
