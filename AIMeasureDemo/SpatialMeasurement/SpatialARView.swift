import ARKit
import SwiftUI

/// Public SwiftUI bridge for the spatial measurement camera.
struct SpatialARView: UIViewRepresentable {
    @ObservedObject var controller: SpatialMeasurementController

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView(frame: .zero)
        view.preferredFramesPerSecond = 60
        view.antialiasingMode = .multisampling4X

        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.didTap(_:))
        )
        view.addGestureRecognizer(tap)
        controller.attach(to: view)
        return view
    }

    func updateUIView(_ view: ARSCNView, context: Context) {}

    static func dismantleUIView(_ view: ARSCNView, coordinator: Coordinator) {
        coordinator.controller.detach(from: view)
    }

    @MainActor
    final class Coordinator: NSObject {
        let controller: SpatialMeasurementController

        init(controller: SpatialMeasurementController) {
            self.controller = controller
        }

        @objc func didTap(_ recognizer: UITapGestureRecognizer) {
            guard let view = recognizer.view as? ARSCNView else { return }
            controller.setEndpoint(at: recognizer.location(in: view), in: view)
        }
    }
}
