@preconcurrency import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import Photos
import Synchronization

private struct SendableBox<Value>: @unchecked Sendable {
    let value: Value
}

/// Draws `FormEvaluation` skeleton lines and joint dots directly onto an upright
/// 32BGRA `CVPixelBuffer` so recorded videos have the exact live overlay baked in.
enum OverlayCompositor {
    static func draw(
        evaluation: FormEvaluation,
        into pixelBuffer: CVPixelBuffer,
        mirrored: Bool
    ) {
        guard !evaluation.segments.isEmpty || !evaluation.nodes.isEmpty else { return }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)

        let bitmapInfo =
            CGBitmapInfo.byteOrder32Little.rawValue
            | CGImageAlphaInfo.premultipliedFirst.rawValue

        guard let context = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo
        ) else {
            return
        }

        let w = CGFloat(width)
        let h = CGFloat(height)
        // Scale stroke thickness proportionally so 720p & 1080p look crisp and consistent
        let scale = max(1.0, min(w, h) / 400.0)

        func canvasPoint(_ visionPoint: CGPoint) -> CGPoint {
            let nx = mirrored ? (1.0 - visionPoint.x) : visionPoint.x
            // Both Vision normalized coordinates and CGBitmapContext use a bottom-left origin.
            return CGPoint(x: nx * w, y: visionPoint.y * h)
        }

        func cgColor(for quality: FormQuality, alpha: CGFloat) -> CGColor {
            switch quality {
            case .good:
                return CGColor(red: 0.20, green: 0.85, blue: 0.35, alpha: alpha)
            case .bad:
                return CGColor(red: 1.00, green: 0.24, blue: 0.20, alpha: alpha)
            }
        }

        context.setLineCap(.round)
        context.setLineJoin(.round)

        // 1. Dashed guide lines
        for segment in evaluation.segments where segment.isDashedGuide {
            let start = canvasPoint(segment.start)
            let end = canvasPoint(segment.end)
            let isBad = segment.quality == .bad

            context.saveGState()
            context.setStrokeColor(cgColor(for: segment.quality, alpha: isBad ? 0.92 : 0.72))
            context.setLineWidth((isBad ? 2.8 : 2.2) * scale)
            let dash: [CGFloat] = isBad ? [8 * scale, 5 * scale] : [5 * scale, 5 * scale]
            context.setLineDash(phase: 0, lengths: dash)
            context.move(to: start)
            context.addLine(to: end)
            context.strokePath()
            context.restoreGState()
        }

        // 2. Primary skeleton lines (with dark backing halo for gym contrast)
        for segment in evaluation.segments where !segment.isDashedGuide {
            let start = canvasPoint(segment.start)
            let end = canvasPoint(segment.end)
            let isBad = segment.quality == .bad
            let lineWidth = (isBad ? 5.0 : 4.0) * scale

            context.setStrokeColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.45))
            context.setLineWidth(lineWidth + 3.0 * scale)
            context.move(to: start)
            context.addLine(to: end)
            context.strokePath()

            context.setStrokeColor(cgColor(for: segment.quality, alpha: 0.96))
            context.setLineWidth(lineWidth)
            context.move(to: start)
            context.addLine(to: end)
            context.strokePath()
        }

        // 3. Joint circles & reference anchors
        let whiteStroke = CGColor(red: 1, green: 1, blue: 1, alpha: 0.92)
        for node in evaluation.nodes {
            let pt = canvasPoint(node.location)
            let isBad = node.quality == .bad

            if node.isReferenceMarker {
                let radius = (isBad ? 6.5 : 5.0) * scale
                let rect = CGRect(x: pt.x - radius, y: pt.y - radius, width: radius * 2, height: radius * 2)
                context.setFillColor(cgColor(for: node.quality, alpha: 0.92))
                context.fillEllipse(in: rect)
                context.setStrokeColor(whiteStroke)
                context.setLineWidth(1.5 * scale)
                context.strokeEllipse(in: rect)
                continue
            }

            let radius = (isBad ? 9.5 : 7.0) * scale
            let rect = CGRect(x: pt.x - radius, y: pt.y - radius, width: radius * 2, height: radius * 2)
            context.setFillColor(cgColor(for: node.quality, alpha: 1.0))
            context.fillEllipse(in: rect)
            context.setStrokeColor(whiteStroke)
            context.setLineWidth((isBad ? 2.5 : 1.75) * scale)
            context.strokeEllipse(in: rect)

            if isBad {
                let haloRadius = radius + 6.0 * scale
                let haloRect = CGRect(
                    x: pt.x - haloRadius,
                    y: pt.y - haloRadius,
                    width: haloRadius * 2,
                    height: haloRadius * 2
                )
                context.setStrokeColor(cgColor(for: .bad, alpha: 0.55))
                context.setLineWidth(1.6 * scale)
                context.strokeEllipse(in: haloRect)
            }
        }
    }
}

/// Thread-safe `AVAssetWriter` + `AVAssetWriterInputPixelBufferAdaptor` recorder
/// that bakes the live green/red skeleton overlay directly into each recorded video frame.
final class OverlayVideoRecorder: @unchecked Sendable {
    /// Utility QoS ensures video encoding never preempts `.userInteractive` live Vision tracking.
    private let writerQueue = DispatchQueue(
        label: "dev.iameyad.formchecker.writer",
        qos: .utility
    )
    /// Disabling intermediate caching prevents Metal texture-pool spikes when recording starts.
    private let ciContext = CIContext(options: [
        .useSoftwareRenderer: false,
        .cacheIntermediates: false,
    ])

    private struct GateState: Sendable {
        var isAcceptingFrames = false
        var isFrameInFlight = false
    }

    private let gate = Mutex(GateState())

    // Accessed exclusively on `writerQueue`
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var outputURL: URL?
    private var targetSize: CGSize = .zero
    private var hasStartedSession = false
    private var lastAppendedPTS: CMTime = .invalid
    private var hasWarmedUp = false

    /// Pre-compiles CoreImage's Metal YUV->BGRA shaders off the main thread during camera
    /// startup so tapping Record never triggers a shader-compilation stall.
    func warmUp() {
        writerQueue.async { [weak self] in
            guard let self, !self.hasWarmedUp else { return }
            self.hasWarmedUp = true

            var srcBuffer: CVPixelBuffer?
            var dstBuffer: CVPixelBuffer?
            CVPixelBufferCreate(
                kCFAllocatorDefault, 16, 16,
                kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, nil, &srcBuffer
            )
            CVPixelBufferCreate(
                kCFAllocatorDefault, 16, 16,
                kCVPixelFormatType_32BGRA, nil, &dstBuffer
            )
            guard let srcBuffer, let dstBuffer else { return }
            let image = CIImage(cvPixelBuffer: srcBuffer).oriented(.right)
            self.ciContext.render(
                image,
                to: dstBuffer,
                bounds: CGRect(x: 0, y: 0, width: 16, height: 16),
                colorSpace: CGColorSpaceCreateDeviceRGB()
            )
        }
    }

    /// Asynchronously prepares `AVAssetWriter` and its hardware H.264 `VTCompressionSession`
    /// before accepting frames, preventing camera buffer stalls when Record is pressed.
    func start(orientedSize: CGSize) {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("FormCheck-\(UUID().uuidString).mov")

        gate.withLock { state in
            state.isAcceptingFrames = false
            state.isFrameInFlight = false
        }

        writerQueue.async { [weak self] in
            guard let self else { return }
            self.cleanupWriterState()
            self.outputURL = tempURL

            let prepared: Bool
            if orientedSize.width >= 2, orientedSize.height >= 2 {
                prepared = self.configureWriter(orientedSize: orientedSize)
            } else {
                prepared = true
            }

            if prepared {
                self.gate.withLock { state in
                    state.isAcceptingFrames = true
                    state.isFrameInFlight = false
                }
            }
        }
    }

    /// Appends a live camera frame + its exact `FormEvaluation` overlay if recording is active.
    /// Drops the frame cleanly if the previous frame is still encoding so capture buffers never stall.
    func append(
        pixelBuffer: CVPixelBuffer,
        orientation: CGImagePropertyOrientation,
        mirrored: Bool,
        orientedSize: CGSize,
        evaluation: FormEvaluation,
        presentationTime: CMTime
    ) {
        guard presentationTime.isValid else { return }

        let shouldDispatch = gate.withLock { state -> Bool in
            guard state.isAcceptingFrames, !state.isFrameInFlight else { return false }
            state.isFrameInFlight = true
            return true
        }
        guard shouldDispatch else { return }

        let pixelBufferBox = SendableBox(value: pixelBuffer)
        writerQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.gate.withLock { $0.isFrameInFlight = false }
            }

            let stillAccepting = self.gate.withLock { $0.isAcceptingFrames }
            guard stillAccepting else { return }

            self.writeFrame(
                pixelBuffer: pixelBufferBox.value,
                orientation: orientation,
                mirrored: mirrored,
                orientedSize: orientedSize,
                evaluation: evaluation,
                presentationTime: presentationTime
            )
        }
    }

    /// Stops recording and returns the completed `.mov` file URL (or `nil` if no frames were written).
    func stop() async -> URL? {
        gate.withLock { $0.isAcceptingFrames = false }

        return await withCheckedContinuation { continuation in
            writerQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }

                guard let writer = self.assetWriter,
                    let input = self.videoInput,
                    let url = self.outputURL,
                    self.hasStartedSession,
                    writer.status == .writing
                else {
                    if let url = self.outputURL {
                        try? FileManager.default.removeItem(at: url)
                    }
                    self.cleanupWriterState()
                    continuation.resume(returning: nil)
                    return
                }

                input.markAsFinished()
                let writerBox = SendableBox(value: writer)
                let recorder = self
                writer.finishWriting {
                    let succeeded = writerBox.value.status == .completed
                    if !succeeded {
                        try? FileManager.default.removeItem(at: url)
                    }
                    recorder.writerQueue.async {
                        recorder.cleanupWriterState()
                        continuation.resume(returning: succeeded ? url : nil)
                    }
                }
            }
        }
    }

    // MARK: - Writer Queue Internals

    private func writeFrame(
        pixelBuffer: CVPixelBuffer,
        orientation: CGImagePropertyOrientation,
        mirrored: Bool,
        orientedSize: CGSize,
        evaluation: FormEvaluation,
        presentationTime: CMTime
    ) {
        if assetWriter == nil {
            guard configureWriter(orientedSize: orientedSize) else { return }
        }

        guard let writer = assetWriter,
            let input = videoInput,
            let adaptor = pixelBufferAdaptor,
            writer.status == .writing
        else {
            return
        }

        if lastAppendedPTS.isValid && presentationTime <= lastAppendedPTS {
            return
        }

        if !hasStartedSession {
            writer.startSession(atSourceTime: presentationTime)
            hasStartedSession = true
        }

        guard input.isReadyForMoreMediaData,
            let pool = adaptor.pixelBufferPool
        else {
            return
        }

        var outputBufferRef: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &outputBufferRef)
        guard status == kCVReturnSuccess, let outputBuffer = outputBufferRef else {
            return
        }

        // Orient and optionally mirror camera image into target output buffer dimensions
        var image = CIImage(cvPixelBuffer: pixelBuffer).oriented(orientation)
        if mirrored {
            image = image.transformed(
                by: CGAffineTransform(scaleX: -1, y: 1)
                    .translatedBy(x: -image.extent.width, y: 0)
            )
        }
        // Normalize origin to (0, 0)
        if image.extent.origin != .zero {
            image = image.transformed(
                by: CGAffineTransform(
                    translationX: -image.extent.origin.x,
                    y: -image.extent.origin.y
                )
            )
        }

        // Match locked video dimensions cleanly (handles odd rounding or mid-clip rotation)
        if abs(image.extent.width - targetSize.width) > 0.5
            || abs(image.extent.height - targetSize.height) > 0.5
        {
            let scaleX = targetSize.width / max(image.extent.width, 1)
            let scaleY = targetSize.height / max(image.extent.height, 1)
            image = image.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
        }

        let bounds = CGRect(origin: .zero, size: targetSize)
        ciContext.render(image, to: outputBuffer, bounds: bounds, colorSpace: CGColorSpaceCreateDeviceRGB())

        // Composite the exact green/red skeleton lines & joint dots directly onto the video frame
        OverlayCompositor.draw(
            evaluation: evaluation,
            into: outputBuffer,
            mirrored: mirrored
        )

        if adaptor.append(outputBuffer, withPresentationTime: presentationTime) {
            lastAppendedPTS = presentationTime
        }
    }

    private func configureWriter(orientedSize: CGSize) -> Bool {
        guard let url = outputURL else { return false }

        // H.264 requires even pixel dimensions
        let evenWidth = max(2, Int(orientedSize.width.rounded()) & ~1)
        let evenHeight = max(2, Int(orientedSize.height.rounded()) & ~1)
        targetSize = CGSize(width: evenWidth, height: evenHeight)

        try? FileManager.default.removeItem(at: url)

        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else {
            return false
        }

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: evenWidth,
            AVVideoHeightKey: evenHeight,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 5_000_000,
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoMaxKeyFrameIntervalKey: 30,
                // Disable B-frame reordering so real-time hardware encoding emits frames
                // immediately without multi-frame startup buffering stalls.
                AVVideoAllowFrameReorderingKey: false,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264MainAutoLevel,
            ],
        ]

        let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        input.expectsMediaDataInRealTime = true

        guard writer.canAdd(input) else { return false }
        writer.add(input)

        let sourceAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: evenWidth,
            kCVPixelBufferHeightKey as String: evenHeight,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: sourceAttributes
        )

        guard writer.startWriting() else { return false }

        self.assetWriter = writer
        self.videoInput = input
        self.pixelBufferAdaptor = adaptor
        self.hasStartedSession = false
        self.lastAppendedPTS = .invalid
        return true
    }

    private func cleanupWriterState() {
        assetWriter = nil
        videoInput = nil
        pixelBufferAdaptor = nil
        outputURL = nil
        targetSize = .zero
        hasStartedSession = false
        lastAppendedPTS = .invalid
    }
}

enum PhotoLibrarySaveResult: Sendable, Equatable {
    case saved
    case permissionDenied
    case failed(String)
}

enum PhotosVideoSaver {
    static func saveVideoToPhotos(at url: URL) async -> PhotoLibrarySaveResult {
        defer { try? FileManager.default.removeItem(at: url) }

        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            return .permissionDenied
        }

        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }
            return .saved
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
