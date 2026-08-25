import AVFoundation
import SwiftUI
import UIKit

/// Camera preview with tap-to-focus and pinch-to-zoom.
struct CameraPreview: UIViewRepresentable {
    @ObservedObject var controller: CameraController
    var videoGravity: AVLayerVideoGravity = .resizeAspectFill

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeUIView(context: Context) -> CameraPreviewView {
        let view = CameraPreviewView()
        view.previewLayer.session = controller.session
        view.previewLayer.videoGravity = videoGravity

        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.didTap(_:))
        )
        let pinch = UIPinchGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.didPinch(_:))
        )
        view.addGestureRecognizer(tap)
        view.addGestureRecognizer(pinch)
        return view
    }

    func updateUIView(_ view: CameraPreviewView, context: Context) {
        if view.previewLayer.session !== controller.session {
            view.previewLayer.session = controller.session
        }
        view.previewLayer.videoGravity = videoGravity
        context.coordinator.controller = controller
        view.updateVideoRotation()
    }

    @MainActor
    final class Coordinator: NSObject {
        var controller: CameraController
        private var pinchStartZoom: CGFloat = 1

        init(controller: CameraController) {
            self.controller = controller
        }

        @objc func didTap(_ recognizer: UITapGestureRecognizer) {
            guard let view = recognizer.view as? CameraPreviewView else { return }
            let layerPoint = recognizer.location(in: view)
            let devicePoint = view.previewLayer.captureDevicePointConverted(fromLayerPoint: layerPoint)
            controller.focus(at: devicePoint)
            view.showFocusIndicator(at: layerPoint)
        }

        @objc func didPinch(_ recognizer: UIPinchGestureRecognizer) {
            switch recognizer.state {
            case .began:
                pinchStartZoom = controller.zoomFactor
            case .changed:
                controller.setZoomFactor(pinchStartZoom * recognizer.scale)
            default:
                break
            }
        }
    }
}

final class CameraPreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

    var previewLayer: AVCaptureVideoPreviewLayer {
        guard let previewLayer = layer as? AVCaptureVideoPreviewLayer else {
            preconditionFailure("CameraPreviewView must use AVCaptureVideoPreviewLayer")
        }
        return previewLayer
    }

    private let focusIndicator: UIView = {
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 72, height: 72))
        view.layer.borderWidth = 2
        view.layer.borderColor = UIColor.systemYellow.cgColor
        view.layer.cornerRadius = 8
        view.alpha = 0
        view.isUserInteractionEnabled = false
        return view
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        backgroundColor = .black
        accessibilityIdentifier = "camera-preview"
        isMultipleTouchEnabled = true
        addSubview(focusIndicator)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateVideoRotation()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateVideoRotation()
    }

    func showFocusIndicator(at point: CGPoint) {
        focusIndicator.layer.removeAllAnimations()
        focusIndicator.center = point
        focusIndicator.transform = CGAffineTransform(scaleX: 1.25, y: 1.25)
        focusIndicator.alpha = 1
        UIView.animate(
            withDuration: 0.2,
            animations: { self.focusIndicator.transform = .identity },
            completion: { _ in
                UIView.animate(
                    withDuration: 0.25,
                    delay: 0.65,
                    options: .curveEaseOut,
                    animations: { self.focusIndicator.alpha = 0 }
                )
            }
        )
    }

    func updateVideoRotation() {
        guard
            let connection = previewLayer.connection,
            let interfaceOrientation = window?.windowScene?.interfaceOrientation
        else { return }

        let angle: CGFloat = switch interfaceOrientation {
        case .portrait: 90
        case .portraitUpsideDown: 270
        case .landscapeLeft: 0
        case .landscapeRight: 180
        default: 90
        }

        if connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
    }
}
