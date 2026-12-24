import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import Testing
@testable import FormChecker

@Suite(.serialized)
struct OverlayCompositorTests {

    private func makeBGRAPixelBuffer(width: Int, height: Int) -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        precondition(status == kCVReturnSuccess && pixelBuffer != nil)

        // Render pure black via CIContext (exact same memory layout as video frames)
        let ciContext = CIContext()
        let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1))
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        ciContext.render(black, to: pixelBuffer!)
        return pixelBuffer!
    }

    /// Reads (R, G, B) at top-left image pixel coordinates `(col, row)` where `row = 0` is the TOP row.
    private func rgb(atCol col: Int, row: Int, in pixelBuffer: CVPixelBuffer) -> (UInt8, UInt8, UInt8) {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let base = CVPixelBufferGetBaseAddress(pixelBuffer)!.assumingMemoryBound(to: UInt8.self)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let offset = row * bytesPerRow + col * 4
        // 32BGRA memory order: B, G, R, A
        let b = base[offset]
        let g = base[offset + 1]
        let r = base[offset + 2]
        return (r, g, b)
    }

    @Test func compositorDrawsVisionUpperLeftInTopLeftPixelRowAndMirrorsForFrontCamera() {
        let width = 400
        let height = 400
        let size = CGSize(width: width, height: height)
        let renderer = OverlayBitmapRenderer()
        let ciContext = CIContext()

        // Vision point (0.25, 0.80) = left quarter, top 20% of upright image.
        let eval = FormEvaluation(
            exercise: .squat,
            activeSide: .left,
            facing: .left,
            captureRotationDegrees: 90,
            segments: [],
            nodes: [
                SkeletonNode(id: "shoulder", location: CGPoint(x: 0.25, y: 0.80), quality: .good)
            ],
            activeIssues: [],
            status: .good("Good Squat Form")
        )

        let blackBackground = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1))
            .cropped(to: CGRect(origin: .zero, size: size))

        // 1. Unmirrored (back camera): GPU-composited dot must land at col = 100 (25%), top row = 80 (20% from top)
        let backBuffer = makeBGRAPixelBuffer(width: width, height: height)
        let backOverlay = renderer.makeOverlayCIImage(evaluation: eval, targetSize: size, mirrored: false)!
        ciContext.render(
            backOverlay.composited(over: blackBackground),
            to: backBuffer,
            bounds: CGRect(origin: .zero, size: size),
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )

        let topLeft = rgb(atCol: 100, row: 80, in: backBuffer)
        let bottomLeft = rgb(atCol: 100, row: 320, in: backBuffer)
        #expect(topLeft.1 > 180, "Expected bright green at top-left (100, 80), got \(topLeft)")
        #expect(bottomLeft.1 < 20, "Expected black at bottom-left (100, 320), got \(bottomLeft)")

        // 2. Mirrored (front camera): GPU-composited dot must land at col = 300 (75%), top row = 80 (20% from top)
        let frontBuffer = makeBGRAPixelBuffer(width: width, height: height)
        let frontOverlay = renderer.makeOverlayCIImage(evaluation: eval, targetSize: size, mirrored: true)!
        ciContext.render(
            frontOverlay.composited(over: blackBackground),
            to: frontBuffer,
            bounds: CGRect(origin: .zero, size: size),
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )

        let topRight = rgb(atCol: 300, row: 80, in: frontBuffer)
        let unmirroredSpot = rgb(atCol: 100, row: 80, in: frontBuffer)
        #expect(topRight.1 > 180, "Expected bright green at mirrored top-right (300, 80), got \(topRight)")
        #expect(unmirroredSpot.1 < 20, "Expected black at unmirrored top-left (100, 80), got \(unmirroredSpot)")
    }

    @Test func overlayVideoRecorderWritesPlayableMovWithExpectedDimensions() async throws {
        let recorder = OverlayVideoRecorder()
        let rawLandscape = makeBGRAPixelBuffer(width: 640, height: 360)
        let orientedPortraitSize = CGSize(width: 360, height: 640)

        let eval = FormEvaluation(
            exercise: .deadlift,
            activeSide: .right,
            facing: .right,
            captureRotationDegrees: 90,
            segments: [
                SkeletonSegment(
                    id: "torso",
                    start: CGPoint(x: 0.45, y: 0.45),
                    end: CGPoint(x: 0.50, y: 0.75),
                    quality: .good
                ),
                SkeletonSegment(
                    id: "barAlignment",
                    start: CGPoint(x: 0.50, y: 0.75),
                    end: CGPoint(x: 0.52, y: 0.35),
                    quality: .bad
                ),
            ],
            nodes: [
                SkeletonNode(id: "hip", location: CGPoint(x: 0.45, y: 0.45), quality: .good),
                SkeletonNode(id: "shoulder", location: CGPoint(x: 0.50, y: 0.75), quality: .bad),
                SkeletonNode(id: "wrist", location: CGPoint(x: 0.52, y: 0.35), quality: .bad),
            ],
            activeIssues: [.deadliftBarDriftForward],
            status: .bad("Bar too far forward")
        )

        recorder.start(orientedSize: orientedPortraitSize)
        // Allow async writer preparation to finish before pushing synthetic test frames
        try await Task.sleep(for: .milliseconds(60))

        for frame in 0..<5 {
            let pts = CMTime(value: Int64(frame), timescale: 30)
            recorder.append(
                pixelBuffer: rawLandscape,
                orientation: .right,
                mirrored: false,
                orientedSize: orientedPortraitSize,
                evaluation: eval,
                presentationTime: pts
            )
            // Small pause so the serial writer queue finishes each frame cleanly in the test
            try await Task.sleep(for: .milliseconds(40))
        }

        let url = await recorder.stop()
        let fileURL = try #require(url)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let asset = AVURLAsset(url: fileURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let track = try #require(videoTracks.first)
        let naturalSize = try await track.load(.naturalSize)
        #expect(abs(naturalSize.width - 360) < 1)
        #expect(abs(naturalSize.height - 640) < 1)
    }

    @Test func inMemoryWarmUpCreatesNoTempFilesAndOrphanCleanupRemovesStaleRecordings() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
        let staleURL = tmpDir.appendingPathComponent("FormCheck-stale-crash-test.mov")
        try Data("stale".utf8).write(to: staleURL)
        #expect(FileManager.default.fileExists(atPath: staleURL.path))

        let recorder = OverlayVideoRecorder()
        recorder.cleanupOrphanedTempFiles()

        let sample = makeBGRAPixelBuffer(width: 640, height: 360)
        recorder.warmUpIfNeeded(
            samplePixelBuffer: sample,
            orientation: .right,
            mirrored: false,
            orientedSize: CGSize(width: 360, height: 640)
        )

        // Allow async writer queue tasks to complete
        try await Task.sleep(for: .milliseconds(250))

        #expect(!FileManager.default.fileExists(atPath: staleURL.path))
        let remaining = (try? FileManager.default.contentsOfDirectory(
            at: tmpDir,
            includingPropertiesForKeys: nil
        )) ?? []
        #expect(!remaining.contains { $0.lastPathComponent.hasPrefix("FormCheck-") && $0.pathExtension == "mov" })
    }
}
