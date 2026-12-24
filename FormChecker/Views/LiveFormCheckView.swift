import AVFoundation
import SwiftUI
import UIKit

struct LiveFormCheckView: View {
    @State private var sessionManager = CaptureSessionManager()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            switch sessionManager.authorizationState {
            case .authorized:
                cameraStage
            case .denied:
                CameraPermissionView()
            case .unknown:
                ProgressView("Starting Camera…")
                    .tint(.white)
                    .foregroundStyle(.white)
            }
        }
        .preferredColorScheme(.dark)
        .task {
            UIApplication.shared.isIdleTimerDisabled = true
            await sessionManager.startIfAuthorized()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            sessionManager.stop()
        }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .active:
                UIApplication.shared.isIdleTimerDisabled = true
                if sessionManager.authorizationState == .authorized && !sessionManager.isSessionRunning {
                    Task { await sessionManager.startIfAuthorized() }
                }
            case .background, .inactive:
                UIApplication.shared.isIdleTimerDisabled = false
                sessionManager.stop()
            @unknown default:
                break
            }
        }
    }

    private var cameraStage: some View {
        ZStack {
            CameraPreviewView(sessionManager: sessionManager)
                .ignoresSafeArea()

            SkeletonOverlayView(
                evaluation: sessionManager.evaluation,
                transform: sessionManager.overlayTransform,
                orientedImageSize: sessionManager.orientedImageSize,
                isPreviewMirrored: sessionManager.isPreviewMirrored
            )
            .ignoresSafeArea()

            if !sessionManager.isSessionRunning {
                Color.black.opacity(0.6)
                    .ignoresSafeArea()
                    .overlay {
                        if let error = sessionManager.errorMessage {
                            ContentUnavailableView(
                                "Camera Unavailable",
                                systemImage: "video.slash",
                                description: Text(error)
                            )
                        } else {
                            ProgressView()
                                .tint(.white)
                        }
                    }
            }

            VStack(spacing: 10) {
                topBar
                if let feedback = sessionManager.recordingFeedback {
                    recordingFeedbackToast(feedback)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                Spacer()
                bottomBar
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .animation(.easeInOut(duration: 0.2), value: sessionManager.recordingFeedback)
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            statusPill
            Spacer(minLength: 8)

            if let startDate = sessionManager.recordingStartDate {
                recordingTimerBadge(since: startDate)
            }

            Button {
                sessionManager.flipCamera()
            } label: {
                Image(systemName: "arrow.trianglehead.2.clockwise.rotate.90.camera")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().stroke(.white.opacity(0.2), lineWidth: 1))
            }
            .disabled(sessionManager.isRecording)
            .opacity(sessionManager.isRecording ? 0.4 : 1.0)
            .accessibilityLabel("Switch camera")
            .accessibilityHint("Switches between front and back camera")
        }
    }

    private func recordingTimerBadge(since startDate: Date) -> some View {
        TimelineView(.periodic(from: startDate, by: 1.0)) { context in
            let elapsed = max(0, Int(context.date.timeIntervalSince(startDate)))
            let minutes = elapsed / 60
            let seconds = elapsed % 60
            HStack(spacing: 6) {
                Circle()
                    .fill(.red)
                    .frame(width: 8, height: 8)
                Text(String(format: "%d:%02d", minutes, seconds))
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.black.opacity(0.65), in: Capsule())
            .overlay(Capsule().stroke(.red.opacity(0.65), lineWidth: 1))
        }
    }

    @ViewBuilder
    private func recordingFeedbackToast(_ feedback: RecordingFeedback) -> some View {
        switch feedback {
        case .saved:
            Label("Saved to Photos", systemImage: "checkmark.circle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.green.opacity(0.85), in: Capsule())
        case .photosPermissionDenied:
            HStack(spacing: 10) {
                Label("Photos access needed", systemImage: "photo.badge.exclamationmark")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Button("Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        openURL(url)
                    }
                }
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.yellow)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.black.opacity(0.8), in: Capsule())
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.red.opacity(0.85), in: Capsule())
        }
    }

    private var statusPill: some View {
        let (dotColor, title): (Color, String) = {
            switch sessionManager.evaluation.status {
            case .waiting:
                return (.secondary, "Step into side view")
            case .good(let text):
                return (.green, text)
            case .bad(let text):
                return (.red, text)
            }
        }()

        return HStack(spacing: 10) {
            Circle()
                .fill(dotColor)
                .frame(width: 10, height: 10)
                .shadow(color: dotColor.opacity(0.75), radius: 4)

            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(2)
                .minimumScaleFactor(0.85)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .stroke(dotColor.opacity(0.45), lineWidth: 1.2)
        )
        .animation(.easeInOut(duration: 0.18), value: sessionManager.evaluation.status)
    }

    private var bottomBar: some View {
        VStack(spacing: 14) {
            Text(sessionManager.selectedExercise.setupTip)
                .font(.caption.weight(.medium))
                .foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.black.opacity(0.45), in: Capsule())

            recordButton

            HStack(spacing: 8) {
                ForEach(ExerciseType.allCases) { exercise in
                    let isSelected = sessionManager.selectedExercise == exercise
                    Button {
                        sessionManager.selectedExercise = exercise
                    } label: {
                        Label(exercise.rawValue, systemImage: exercise.symbolName)
                            .font(.headline)
                            .foregroundStyle(isSelected ? .black : .white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(
                                isSelected ? Color.white : Color.clear,
                                in: Capsule()
                            )
                    }
                    .sensoryFeedback(.selection, trigger: sessionManager.selectedExercise)
                }
            }
            .padding(5)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.2), lineWidth: 1))
        }
    }

    private var recordButton: some View {
        let isDisabled = !sessionManager.isSessionRunning || sessionManager.isSavingRecording
        return Button {
            sessionManager.toggleRecording()
        } label: {
            ZStack {
                Circle()
                    .strokeBorder(.white, lineWidth: 3.5)
                    .frame(width: 74, height: 74)

                if sessionManager.isSavingRecording {
                    ProgressView()
                        .tint(.white)
                } else if sessionManager.isRecording {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(.red)
                        .frame(width: 28, height: 28)
                } else {
                    Circle()
                        .fill(.red)
                        .frame(width: 60, height: 60)
                }
            }
            .animation(.easeInOut(duration: 0.18), value: sessionManager.isRecording)
            .sensoryFeedback(.impact(weight: .medium), trigger: sessionManager.isRecording)
        }
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.5 : 1.0)
        .accessibilityLabel(sessionManager.isRecording ? "Stop recording" : "Start recording")
        .accessibilityHint("Records your lift with the posture overlay and saves it to Photos")
    }
}
