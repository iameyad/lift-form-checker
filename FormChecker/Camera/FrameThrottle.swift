import CoreMedia
import Synchronization

/// Thread-safe frame rate limiter for Vision inference on `AVCaptureVideoDataOutput`.
final class FrameThrottle: Sendable {
    private let lastTimestamp = Mutex(CMTime.invalid)
    private let minInterval: CMTime

    /// Uses a slight headroom margin (e.g. 25 ms for a 30 fps camera whose nominal PTS
    /// spacing is 33.3 ms) so minor hardware clock jitter (33.1 ms) never accidentally drops
    /// every other frame and halves the tracking rate to 15 fps.
    init(minIntervalSeconds: Double = 0.025) {
        self.minInterval = CMTime(seconds: max(0.005, minIntervalSeconds), preferredTimescale: 1000)
    }

    func shouldProcess(_ timestamp: CMTime) -> Bool {
        lastTimestamp.withLock { last in
            guard timestamp.isValid else { return true }
            guard last.isValid else {
                last = timestamp
                return true
            }
            guard (timestamp - last) >= minInterval else { return false }
            last = timestamp
            return true
        }
    }

    func reset() {
        lastTimestamp.withLock { $0 = .invalid }
    }
}
