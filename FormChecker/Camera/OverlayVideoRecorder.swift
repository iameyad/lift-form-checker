@preconcurrency import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import Photos
import Synchronization
import VideoToolbox

private struct SendableBox<Value>: @unchecked Sendable {
    let value: Value
}

/// Renders `FormEvaluation` skeleton lines and joint dots onto a lightweight, reusable
/// transparent offscreen bitmap (`CGContext`) so the result can be composited onto the
/// camera `CIImage` entirely on the GPU — eliminating per-frame CPU locks and cache
/// flushes on the full-resolution `AVAssetWriter` `IOSurface`.
final class OverlayBitmapRenderer {
    private var context: CGContext?
    private var pixelWidth: Int = 0
    private var pixelHeight: Int = 0

    /// Renders `evaluation` into a transparent `CIImage` scaled to `targetSize` (in pixels).
    /// Returns `nil` when there are no segments or nodes to draw.
    func makeOverlayCIImage(
        evaluation: FormEvaluation,
        targetSize: CGSize,
        mirrored: Bool
    ) -> CIImage? {
        guard !evaluation.segments.isEmpty || !evaluation.nodes.isEmpty else { return nil }
        guard targetSize.width >= 2, targetSize.height >= 2 else { return nil }

        // Render overlay at half resolution (e.g. 360x640 for 720x1280) — 4× less memory
        // and clear/rasterization time, then scale smoothly on the GPU during compositing.
        let renderScale: CGFloat = 0.5
        let w = max(2, Int((targetSize.width * renderScale).rounded()))
        let h = max(2, Int((targetSize.height * renderScale).rounded()))

        guard let ctx = ensureContext(width: w, height: h) else { return nil }

        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        OverlayCompositor.draw(
            evaluation: evaluation,
            into: ctx,
            width: CGFloat(w),
            height: CGFloat(h),
            mirrored: mirrored
        )

        guard let cgImage = ctx.makeImage() else { return nil }
        let scaleX = targetSize.width / CGFloat(w)
        let scaleY = targetSize.height / CGFloat(h)
        return CIImage(cgImage: cgImage)
            .transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
    }

    private func ensureContext(width: Int, height: Int) -> CGContext? {
        if let context, pixelWidth == width, pixelHeight == height {
            return context
        }

        let bitmapInfo =
            CGBitmapInfo.byteOrder32Little.rawValue
            | CGImageAlphaInfo.premultipliedFirst.rawValue

        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        self.context = ctx
        self.pixelWidth = width
        self.pixelHeight = height
        return ctx
    }
}

/// CoreGraphics drawing primitives shared for GPU overlay compositing and direct pixel-buffer tests.
enum OverlayCompositor {
    static func draw(
        evaluation: FormEvaluation,
        into context: CGContext,
        width w: CGFloat,
        height h: CGFloat,
        mirrored: Bool
    ) {
        guard !evaluation.segments.isEmpty || !evaluation.nodes.isEmpty else { return }

        // Scale stroke thickness proportionally so 720p, 1080p, and half-res overlays match cleanly
        let scale = max(0.5, min(w, h) / 400.0)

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
/// that composites the live green/red skeleton overlay on the GPU and writes hardware H.264.
final class OverlayVideoRecorder: @unchecked Sendable {
    private static let tempFilePrefix = "FormCheck-"

    /// `.userInitiated` keeps encoder spin-up on performance cores instead of stalling on E-cores.
    private let writerQueue = DispatchQueue(
        label: "dev.iameyad.formchecker.writer",
        qos: .userInitiated
    )
    /// Disabling intermediate caching prevents Metal texture-pool spikes when recording starts.
    private let ciContext = CIContext(options: [
        .useSoftwareRenderer: false,
        .cacheIntermediates: false,
    ])
    private let overlayRenderer = OverlayBitmapRenderer()

    private struct GateState: Sendable {
        var isAcceptingFrames = false
        var isFrameInFlight = false
        var hasScheduledWarmUp = false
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

    /// Sweeps any orphaned temporary recording files left behind if the app was previously
    /// terminated or crashed mid-recording.
    func cleanupOrphanedTempFiles() {
        writerQueue.async {
            let tmpDir = FileManager.default.temporaryDirectory
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: tmpDir,
                includingPropertiesForKeys: nil,
                options: .skipsHiddenFiles
            ) else {
                return
            }
            for url in files where url.lastPathComponent.hasPrefix(Self.tempFilePrefix)
                && url.pathExtension == "mov"
            {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// Runs a one-time, **zero-disk-file** warm-up using the first real camera `CVPixelBuffer`
    /// so the exact IOSurface/BT.709 Metal shaders, overlay compositing kernel, and VideoToolbox
    /// hardware H.264 encoder are already warm before the user ever taps Record.
    func warmUpIfNeeded(
        samplePixelBuffer: CVPixelBuffer,
        orientation: CGImagePropertyOrientation,
        mirrored: Bool,
        orientedSize: CGSize
    ) {
        let shouldWarm = gate.withLock { state -> Bool in
            guard !state.hasScheduledWarmUp else { return false }
            state.hasScheduledWarmUp = true
            return true
        }
        guard shouldWarm else { return }

        let bufferBox = SendableBox(value: samplePixelBuffer)
        writerQueue.async { [weak self] in
            self?.performInMemoryWarmUp(
                samplePixelBuffer: bufferBox.value,
                orientation: orientation,
                mirrored: mirrored,
                orientedSize: orientedSize
            )
        }
    }

    /// Asynchronously prepares `AVAssetWriter` before accepting frames, preventing
    /// main-thread or camera-pool stalls when Record is pressed.
    func start(orientedSize: CGSize) {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(Self.tempFilePrefix)\(UUID().uuidString).mov")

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

    private func performInMemoryWarmUp(
        samplePixelBuffer: CVPixelBuffer,
        orientation: CGImagePropertyOrientation,
        mirrored: Bool,
        orientedSize: CGSize
    ) {
        let evenWidth = max(2, Int(orientedSize.width.rounded()) & ~1)
        let evenHeight = max(2, Int(orientedSize.height.rounded()) & ~1)
        let size = CGSize(width: evenWidth, height: evenHeight)

        // 1. Allocate an IOSurface-backed 32BGRA buffer matching AVAssetWriter's real pool format
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: evenWidth,
            kCVPixelBufferHeightKey as String: evenHeight,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        var dstBufferRef: CVPixelBuffer?
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            evenWidth,
            evenHeight,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &dstBufferRef
        ) == kCVReturnSuccess,
            let dstBuffer = dstBufferRef
        else {
            return
        }

        // 2. Render the real camera IOSurface + a dummy overlay through CoreImage (compiles exact Metal shaders)
        let dummyEval = FormEvaluation(
            exercise: .squat,
            activeSide: .left,
            facing: .left,
            captureRotationDegrees: 90,
            segments: [
                SkeletonSegment(
                    id: "warmup",
                    start: CGPoint(x: 0.4, y: 0.4),
                    end: CGPoint(x: 0.6, y: 0.6),
                    quality: .good
                )
            ],
            nodes: [
                SkeletonNode(id: "warmup", location: CGPoint(x: 0.5, y: 0.5), quality: .good)
            ],
            activeIssues: [],
            status: .waiting
        )

        renderCompositedFrame(
            cameraBuffer: samplePixelBuffer,
            orientation: orientation,
            mirrored: mirrored,
            evaluation: dummyEval,
            targetSize: size,
            into: dstBuffer
        )

        // 3. Spin up an in-memory hardware H.264 VTCompressionSession and encode 1 frame (zero temp files)
        var sessionRef: VTCompressionSession?
        let createStatus = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(evenWidth),
            height: Int32(evenHeight),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &sessionRef
        )
        guard createStatus == noErr, let vtSession = sessionRef else { return }
        defer { VTCompressionSessionInvalidate(vtSession) }

        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(
            vtSession,
            key: kVTCompressionPropertyKey_ProfileLevel,
            value: kVTProfileLevel_H264_Main_AutoLevel
        )
        VTCompressionSessionPrepareToEncodeFrames(vtSession)

        let pts = CMTime(value: 0, timescale: 30)
        VTCompressionSessionEncodeFrame(
            vtSession,
            imageBuffer: dstBuffer,
            presentationTimeStamp: pts,
            duration: CMTime(value: 1, timescale: 30),
            frameProperties: nil,
            infoFlagsOut: nil
        ) { _, _, _ in
            // In-memory warm-up frame discarded immediately without touching disk.
        }
        VTCompressionSessionCompleteFrames(vtSession, untilPresentationTimeStamp: .invalid)
    }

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

        // Composite camera + skeleton overlay completely on the GPU into `outputBuffer`
        // (never locks the full-resolution IOSurface on the CPU).
        renderCompositedFrame(
            cameraBuffer: pixelBuffer,
            orientation: orientation,
            mirrored: mirrored,
            evaluation: evaluation,
            targetSize: targetSize,
            into: outputBuffer
        )

        if adaptor.append(outputBuffer, withPresentationTime: presentationTime) {
            lastAppendedPTS = presentationTime
        }
    }

    private func renderCompositedFrame(
        cameraBuffer: CVPixelBuffer,
        orientation: CGImagePropertyOrientation,
        mirrored: Bool,
        evaluation: FormEvaluation,
        targetSize: CGSize,
        into outputBuffer: CVPixelBuffer
    ) {
        var image = CIImage(cvPixelBuffer: cameraBuffer).oriented(orientation)
        if mirrored {
            image = image.transformed(
                by: CGAffineTransform(scaleX: -1, y: 1)
                    .translatedBy(x: -image.extent.width, y: 0)
            )
        }
        if image.extent.origin != .zero {
            image = image.transformed(
                by: CGAffineTransform(
                    translationX: -image.extent.origin.x,
                    y: -image.extent.origin.y
                )
            )
        }

        if abs(image.extent.width - targetSize.width) > 0.5
            || abs(image.extent.height - targetSize.height) > 0.5
        {
            let scaleX = targetSize.width / max(image.extent.width, 1)
            let scaleY = targetSize.height / max(image.extent.height, 1)
            image = image.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
        }

        if let overlay = overlayRenderer.makeOverlayCIImage(
            evaluation: evaluation,
            targetSize: targetSize,
            mirrored: mirrored
        ) {
            image = overlay.composited(over: image)
        }

        let bounds = CGRect(origin: .zero, size: targetSize)
        ciContext.render(
            image,
            to: outputBuffer,
            bounds: bounds,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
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
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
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
