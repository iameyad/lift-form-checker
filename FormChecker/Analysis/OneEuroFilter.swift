import CoreGraphics
import Foundation

/// Adaptive low-pass filter (Casiez et al., CHI 2012) that suppresses Vision
/// landmark jitter when the lifter is still while keeping near-zero lag during
/// fast squat and deadlift movement.
struct OneEuroFilter1D: Sendable {
    private let minCutoff: Double
    private let beta: Double
    private let dCutoff: Double

    private var prevValue: Double?
    private var prevDerivative: Double = 0
    private var prevTimestamp: TimeInterval?

    init(minCutoff: Double = 1.6, beta: Double = 0.08, dCutoff: Double = 1.0) {
        self.minCutoff = minCutoff
        self.beta = beta
        self.dCutoff = dCutoff
    }

    mutating func filter(_ value: Double, timestamp: TimeInterval) -> Double {
        guard let lastValue = prevValue, let lastTime = prevTimestamp else {
            prevValue = value
            prevTimestamp = timestamp
            prevDerivative = 0
            return value
        }

        let dt = timestamp - lastTime
        guard dt > 1e-6 else { return lastValue }
        // Reset filter cleanly if frames were paused/dropped for > 0.5s
        if dt > 0.5 {
            prevValue = value
            prevTimestamp = timestamp
            prevDerivative = 0
            return value
        }

        let rawDerivative = (value - lastValue) / dt
        let alphaD = Self.alpha(cutoff: dCutoff, dt: dt)
        let smoothedDerivative = alphaD * rawDerivative + (1.0 - alphaD) * prevDerivative

        let cutoff = minCutoff + beta * abs(smoothedDerivative)
        let alphaValue = Self.alpha(cutoff: cutoff, dt: dt)
        let filtered = alphaValue * value + (1.0 - alphaValue) * lastValue

        prevValue = filtered
        prevDerivative = smoothedDerivative
        prevTimestamp = timestamp
        return filtered
    }

    mutating func reset() {
        prevValue = nil
        prevDerivative = 0
        prevTimestamp = nil
    }

    private static func alpha(cutoff: Double, dt: Double) -> Double {
        let tau = 1.0 / (2.0 * .pi * cutoff)
        return 1.0 / (1.0 + tau / dt)
    }
}

struct OneEuroFilter2D: Sendable {
    private var xFilter: OneEuroFilter1D
    private var yFilter: OneEuroFilter1D

    /// Tuned for Vision normalized `[0, 1]` coordinates (where movement velocity is ~0.2–0.8 units/sec,
    /// ~1000× smaller than pixel-space coordinates). `beta = 25.0` raises the cutoff rapidly during
    /// squats/deadlifts so the overlay tracks within < 1 frame while still smoothing stationary jitter.
    init(minCutoff: Double = 2.5, beta: Double = 25.0, dCutoff: Double = 1.0) {
        self.xFilter = OneEuroFilter1D(minCutoff: minCutoff, beta: beta, dCutoff: dCutoff)
        self.yFilter = OneEuroFilter1D(minCutoff: minCutoff, beta: beta, dCutoff: dCutoff)
    }

    mutating func filter(_ point: CGPoint, timestamp: TimeInterval) -> CGPoint {
        CGPoint(
            x: xFilter.filter(Double(point.x), timestamp: timestamp),
            y: yFilter.filter(Double(point.y), timestamp: timestamp)
        )
    }

    mutating func reset() {
        xFilter.reset()
        yFilter.reset()
    }
}
