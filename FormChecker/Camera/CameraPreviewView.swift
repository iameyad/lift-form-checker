import AVFoundation
import SwiftUI

struct CameraPreviewView: UIViewRepresentable {
    let sessionManager: CaptureSessionManager

    func makeUIView(context: Context) -> PreviewContainerView {
        let view = PreviewContainerView()
        view.previewLayer.session = sessionManager.session
        view.previewLayer.videoGravity = .resizeAspectFill
        view.onLayout = { [weak sessionManager] in
            sessionManager?.refreshOverlayTransform()
        }
        sessionManager.attachPreviewLayer(view.previewLayer)
        return view
    }

    func updateUIView(_ uiView: PreviewContainerView, context: Context) {
        if uiView.previewLayer.session !== sessionManager.session {
            uiView.previewLayer.session = sessionManager.session
            sessionManager.attachPreviewLayer(uiView.previewLayer)
        }
        uiView.onLayout = { [weak sessionManager] in
            sessionManager?.refreshOverlayTransform()
        }
    }

    final class PreviewContainerView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

        var previewLayer: AVCaptureVideoPreviewLayer {
            // swiftlint:disable:next force_cast
            layer as! AVCaptureVideoPreviewLayer
        }

        var onLayout: (() -> Void)?

        override func layoutSubviews() {
            super.layoutSubviews()
            onLayout?()
        }
    }
}
