@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Observation
import Synchronization
import Vision

enum CameraAuthorizationState: Sendable, Equatable {
    case unknown
    case authorized
    case denied
}

enum RecordingFeedback: Sendable, Equatable {
    case saved
    case photosPermissionDenied
    case failed(String)
}

/// Manages `AVCaptureSession`, front/back camera switching, horizon-level rotation
/// coordination, real-time Vision body-pose analysis, and composited overlay video recording.
@MainActor
@Observable
final class CaptureSessionManager: NSObject {
    // MARK: - Published UI State

    var authorizationState: CameraAuthorizationState = .unknown
    var isSessionRunning = false
    var isRecording = false
    var isSavingRecording = false
    var recordingStartDate: Date?
    var recordingFeedback: RecordingFeedback?
    var cameraPosition: AVCaptureDevice.Position = .back
    var selectedExercise: ExerciseType = .squat {
        didSet {
            guard selectedExercise != oldValue else { return }
            let next = selectedExercise
            pipelineState.withLock { state in
                state.exercise = next
                state.analyzer.reset()
            }
            evaluation = FormEvaluation(
                exercise: next,
                activeSide: evaluation.activeSide,
                facing: evaluation.facing,
                captureRotationDegrees: captureRotationDegrees,
                segments: [],
                nodes: [],
                activeIssues: [],
                status: .waiting
            )
        }
    }

    var evaluation: FormEvaluation = .empty
    var overlayTransform: VisionToOverlayTransform?
    var orientedImageSize: CGSize = CGSize(width: 1080, height: 1920)
    var isPreviewMirrored: Bool = false
    var errorMessage: String?

    // MARK: - Capture Objects

    nonisolated let session = AVCaptureSession()
    private nonisolated let dataOutput = AVCaptureVideoDataOutput()
    private nonisolated let sessionQueue = DispatchQueue(
        label: "dev.iameyad.formchecker.session",
        qos: .userInitiated
    )
    private nonisolated let visionQueue = DispatchQueue(
        label: "dev.iameyad.formchecker.vision",
        qos: .userInteractive
    )
    private nonisolated let throttle = FrameThrottle(minIntervalSeconds: 0.025)
    private nonisolated let videoRecorder = OverlayVideoRecorder()

    private struct PipelineState: Sendable {
        var exercise: ExerciseType = .squat
        var captureRotationDegrees: Int = 90
        var isMirrored: Bool = false
        var analyzer = FormAnalyzer(issueSmoothingFrames: 3)
    }

    private nonisolated let pipelineState = Mutex(PipelineState())

    @ObservationIgnored private var activeDevice: AVCaptureDevice?
    @ObservationIgnored private weak var previewLayer: AVCaptureVideoPreviewLayer?
    @ObservationIgnored private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    @ObservationIgnored private var previewAngleObservation: NSKeyValueObservation?
    @ObservationIgnored private var captureAngleObservation: NSKeyValueObservation?
    @ObservationIgnored private var captureRotationDegrees: Int = 90
    @ObservationIgnored private var feedbackDismissTask: Task<Void, Never>?

    // MARK: - Lifecycle

    func startIfAuthorized() async {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            authorizationState = .authorized
            configureAndStart(position: cameraPosition)
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard !Task.isCancelled else { return }
            authorizationState = granted ? .authorized : .denied
            if granted {
                configureAndStart(position: cameraPosition)
            }
        default:
            authorizationState = .denied
        }
    }

    func stop() {
        if isRecording {
            stopRecording()
        }
        clearRotationObservers()
        isSessionRunning = false
        evaluation = .empty
        throttle.reset()
        pipelineState.withLock { $0.analyzer.reset() }

        let session = self.session
        sessionQueue.async {
            if session.isRunning {
                session.stopRunning()
            }
        }
    }

    func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    func startRecording() {
        guard isSessionRunning, !isRecording, !isSavingRecording else { return }
        feedbackDismissTask?.cancel()
        recordingFeedback = nil
        videoRecorder.start(orientedSize: orientedImageSize)
        isRecording = true
        recordingStartDate = Date()
    }

    func stopRecording() {
        guard isRecording else { return }
        isRecording = false
        recordingStartDate = nil
        isSavingRecording = true

        let recorder = self.videoRecorder
        Task { [weak self] in
            let fileURL = await recorder.stop()
            guard let self else {
                if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
                return
            }

            guard let fileURL else {
                self.isSavingRecording = false
                self.presentRecordingFeedback(.failed("No frames were captured."))
                return
            }

            let saveResult = await PhotosVideoSaver.saveVideoToPhotos(at: fileURL)
            self.isSavingRecording = false
            switch saveResult {
            case .saved:
                self.presentRecordingFeedback(.saved)
            case .permissionDenied:
                self.presentRecordingFeedback(.photosPermissionDenied)
            case .failed(let message):
                self.presentRecordingFeedback(.failed(message))
            }
        }
    }

    private func presentRecordingFeedback(_ feedback: RecordingFeedback) {
        feedbackDismissTask?.cancel()
        recordingFeedback = feedback
        feedbackDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.recordingFeedback = nil
        }
    }

    func flipCamera() {
        guard !isRecording else { return }
        let nextPosition: AVCaptureDevice.Position = (cameraPosition == .back) ? .front : .back
        cameraPosition = nextPosition
        let mirrored = (nextPosition == .front)
        isPreviewMirrored = mirrored
        pipelineState.withLock { state in
            state.isMirrored = mirrored
            state.analyzer.reset()
        }
        evaluation = .empty
        configureAndStart(position: nextPosition)
    }

    func attachPreviewLayer(_ layer: AVCaptureVideoPreviewLayer) {
        previewLayer = layer
        if let activeDevice {
            installRotationCoordinator(for: activeDevice, previewLayer: layer)
        }
        refreshOverlayTransform()
    }

    func refreshOverlayTransform() {
        guard let previewLayer else { return }
        if let connection = previewLayer.connection {
            isPreviewMirrored = connection.isVideoMirrored
            let mirrored = connection.isVideoMirrored
            pipelineState.withLock { $0.isMirrored = mirrored }
        }
        if let transform = VisionToOverlayTransform.from(
            previewLayer: previewLayer,
            captureRotationDegrees: captureRotationDegrees
        ) {
            overlayTransform = transform
        }
    }

    // MARK: - Capture Configuration

    private func configureAndStart(position: AVCaptureDevice.Position) {
        let session = self.session
        let dataOutput = self.dataOutput
        let visionQueue = self.visionQueue

        sessionQueue.async { [weak self] in
            guard let self else { return }

            session.beginConfiguration()
            session.sessionPreset = .hd1280x720

            // Remove any existing video inputs
            for input in session.inputs {
                session.removeInput(input)
            }

            guard let device = Self.bestCamera(for: position),
                let videoInput = try? AVCaptureDeviceInput(device: device),
                session.canAddInput(videoInput)
            else {
                session.commitConfiguration()
                Task { @MainActor [weak self] in
                    self?.errorMessage = "Unable to access the \(position == .front ? "front" : "back") camera."
                    self?.isSessionRunning = false
                }
                return
            }

            session.addInput(videoInput)

            if !session.outputs.contains(dataOutput) {
                dataOutput.alwaysDiscardsLateVideoFrames = true
                dataOutput.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                ]
                dataOutput.setSampleBufferDelegate(self, queue: visionQueue)
                if session.canAddOutput(dataOutput) {
                    session.addOutput(dataOutput)
                }
            }

            // Keep raw video buffers unrotated & unmirrored so Vision orientation and
            // capture-device coordinate inversion stay exact across all iPhones & iPads.
            if let connection = dataOutput.connection(with: .video) {
                if connection.isVideoRotationAngleSupported(0) {
                    connection.videoRotationAngle = 0
                }
                if connection.isVideoMirroringSupported {
                    connection.automaticallyAdjustsVideoMirroring = false
                    connection.isVideoMirrored = false
                }
            }

            session.commitConfiguration()

            if !session.isRunning {
                session.startRunning()
            }
            self.videoRecorder.cleanupOrphanedTempFiles()

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.activeDevice = device
                self.isSessionRunning = true
                self.errorMessage = nil
                if let previewLayer = self.previewLayer {
                    self.installRotationCoordinator(for: device, previewLayer: previewLayer)
                    self.refreshOverlayTransform()
                }
            }
        }
    }

    private nonisolated static func bestCamera(
        for position: AVCaptureDevice.Position
    ) -> AVCaptureDevice? {
        if let wide = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position) {
            return wide
        }
        return AVCaptureDevice.default(for: .video)
    }

    // MARK: - Rotation Coordination

    private func installRotationCoordinator(
        for device: AVCaptureDevice,
        previewLayer: AVCaptureVideoPreviewLayer
    ) {
        clearRotationObservers()

        let coordinator = AVCaptureDevice.RotationCoordinator(
            device: device,
            previewLayer: previewLayer
        )
        rotationCoordinator = coordinator

        applyPreviewRotation(coordinator.videoRotationAngleForHorizonLevelPreview)
        applyCaptureRotation(coordinator.videoRotationAngleForHorizonLevelCapture)

        previewAngleObservation = coordinator.observe(
            \.videoRotationAngleForHorizonLevelPreview,
            options: [.new]
        ) { [weak self] coordinator, _ in
            let angle = coordinator.videoRotationAngleForHorizonLevelPreview
            Task { @MainActor [weak self] in
                self?.applyPreviewRotation(angle)
            }
        }

        captureAngleObservation = coordinator.observe(
            \.videoRotationAngleForHorizonLevelCapture,
            options: [.new]
        ) { [weak self] coordinator, _ in
            let angle = coordinator.videoRotationAngleForHorizonLevelCapture
            Task { @MainActor [weak self] in
                self?.applyCaptureRotation(angle)
            }
        }
    }

    private func applyPreviewRotation(_ angle: CGFloat) {
        guard let connection = previewLayer?.connection else { return }
        if connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
        isPreviewMirrored = connection.isVideoMirrored
        refreshOverlayTransform()
    }

    private func applyCaptureRotation(_ angle: CGFloat) {
        let degrees = VisionToOverlayTransform.quantizedDegrees(angle)
        captureRotationDegrees = degrees
        pipelineState.withLock { $0.captureRotationDegrees = degrees }
        refreshOverlayTransform()
    }

    private func clearRotationObservers() {
        previewAngleObservation?.invalidate()
        previewAngleObservation = nil
        captureAngleObservation?.invalidate()
        captureAngleObservation = nil
        rotationCoordinator = nil
    }
}

// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

extension CaptureSessionManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard throttle.shouldProcess(pts) else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let (captureDegrees, isMirrored) = pipelineState.withLock {
            ($0.captureRotationDegrees, $0.isMirrored)
        }
        let orientation = VisionToOverlayTransform.visionOrientation(
            forClockwiseRotationDegrees: captureDegrees
        )

        let rawW = CGFloat(CVPixelBufferGetWidth(pixelBuffer))
        let rawH = CGFloat(CVPixelBufferGetHeight(pixelBuffer))
        let orientedSize: CGSize =
            (captureDegrees == 90 || captureDegrees == 270)
            ? CGSize(width: rawH, height: rawW)
            : CGSize(width: rawW, height: rawH)

        // One-time in-memory warm-up using the first real camera IOSurface (zero temp files)
        videoRecorder.warmUpIfNeeded(
            samplePixelBuffer: pixelBuffer,
            orientation: orientation,
            mirrored: isMirrored,
            orientedSize: orientedSize
        )

        let request = VNDetectHumanBodyPoseRequest()
        let handler = VNImageRequestHandler(
            cvPixelBuffer: pixelBuffer,
            orientation: orientation,
            options: [:]
        )

        do {
            try handler.perform([request])
        } catch {
            return
        }

        let timestamp = pts.isValid ? CMTimeGetSeconds(pts) : CFAbsoluteTimeGetCurrent()
        let eval: FormEvaluation

        if let observations = request.results,
            let primary = Self.selectPrimaryObservation(from: observations)
        {
            let snapshot = PoseSnapshot.from(
                observation: primary,
                orientedImageSize: orientedSize,
                captureRotationDegrees: captureDegrees,
                timestamp: timestamp
            )
            eval = pipelineState.withLock { state in
                state.analyzer.evaluate(pose: snapshot, exercise: state.exercise)
            }
        } else {
            eval = pipelineState.withLock { state in
                state.analyzer.handleMissingFrame(
                    timestamp: timestamp,
                    exercise: state.exercise,
                    captureRotationDegrees: captureDegrees
                )
            }
        }

        // Bake the exact frame-synced skeleton overlay into the recording when active
        videoRecorder.append(
            pixelBuffer: pixelBuffer,
            orientation: orientation,
            mirrored: isMirrored,
            orientedSize: orientedSize,
            evaluation: eval,
            presentationTime: pts
        )

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.orientedImageSize = orientedSize
            self.evaluation = eval
            if self.overlayTransform == nil {
                self.refreshOverlayTransform()
            }
        }
    }

    /// Selects the most prominent lifter when multiple people appear in a gym background,
    /// preferring the largest vertical body span weighted by core joint confidence.
    private nonisolated static func selectPrimaryObservation(
        from observations: [VNHumanBodyPoseObservation]
    ) -> VNHumanBodyPoseObservation? {
        guard observations.count > 1 else { return observations.first }

        return observations.max { lhs, rhs in
            prominenceScore(lhs) < prominenceScore(rhs)
        }
    }

    private nonisolated static func prominenceScore(
        _ observation: VNHumanBodyPoseObservation
    ) -> CGFloat {
        let coreJoints: [VNHumanBodyPoseObservation.JointName] = [
            .leftShoulder, .rightShoulder,
            .leftHip, .rightHip,
            .leftKnee, .rightKnee,
            .leftAnkle, .rightAnkle,
        ]
        var minY: CGFloat = 1
        var maxY: CGFloat = 0
        var totalConf: CGFloat = 0
        var count: CGFloat = 0

        for joint in coreJoints {
            if let pt = try? observation.recognizedPoint(joint), pt.confidence > 0.25 {
                minY = min(minY, pt.location.y)
                maxY = max(maxY, pt.location.y)
                totalConf += CGFloat(pt.confidence)
                count += 1
            }
        }

        guard count > 0 else { return 0 }
        let span = max(0.05, maxY - minY)
        return span * (totalConf / count)
    }
}
