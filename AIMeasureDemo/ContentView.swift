import SwiftUI

private enum AppTab: Hashable {
    case paper
    case spatial
    case visionScan
    case docRes
}

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var camera = CameraController()
    @StateObject private var spatialController = SpatialMeasurementController()

    @State private var selectedTab: AppTab = .paper
    @State private var activeCameraTab: AppTab?
    @State private var transitionGeneration: UInt64 = 0
    @State private var transitionTask: Task<Void, Never>?

    private let automaticCameraActivation: Bool

    init(automaticCameraActivation: Bool = true) {
        self.automaticCameraActivation = automaticCameraActivation
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            NavigationStack {
                MeasurementView(
                    camera: camera,
                    isActive: activationBinding(for: .paper)
                )
            }
            .tabItem {
                Label("图纸", systemImage: "doc.text.viewfinder")
            }
            .tag(AppTab.paper)

            NavigationStack {
                SpatialMeasurementView(
                    controller: spatialController,
                    isActive: activeCameraTab == .spatial
                )
            }
            .tabItem {
                Label("空间", systemImage: "move.3d")
            }
            .tag(AppTab.spatial)

            NavigationStack {
                VisionOpenCVScanTestView()
            }
            .tabItem {
                Label("扫描", systemImage: "doc.viewfinder")
            }
            .tag(AppTab.visionScan)

            NavigationStack {
                DocResTestView()
            }
            .tabItem {
                Label("DocRes", systemImage: "wand.and.rays")
            }
            .tag(AppTab.docRes)
        }
        .tint(.blue)
        .onAppear {
            guard automaticCameraActivation else {
                requestActivation(for: nil)
                return
            }
            requestActivation(
                for: scenePhase == .active ? cameraTab(for: selectedTab) : nil
            )
        }
        .onChange(of: selectedTab) { _, newTab in
            guard automaticCameraActivation else { return }
            requestActivation(
                for: scenePhase == .active ? cameraTab(for: newTab) : nil
            )
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard automaticCameraActivation else { return }
            requestActivation(
                for: newPhase == .active ? cameraTab(for: selectedTab) : nil
            )
        }
        .onDisappear {
            requestActivation(for: nil)
        }
    }

    private func activationBinding(for tab: AppTab) -> Binding<Bool> {
        Binding(
            get: { activeCameraTab == tab },
            set: { _ in }
        )
    }

    private func cameraTab(for tab: AppTab) -> AppTab? {
        switch tab {
        case .docRes, .visionScan:
            nil
        case .paper, .spatial:
            tab
        }
    }

    /// Revokes every old start immediately, waits for AVFoundation to complete
    /// `stopRunning()`, then grants exactly one mode permission to start.
    /// A generation check prevents a slower, older tab transition from winning.
    private func requestActivation(for requestedTab: AppTab?) {
        transitionGeneration &+= 1
        let generation = transitionGeneration

        activeCameraTab = nil
        transitionTask?.cancel()

        // These synchronous calls invalidate in-flight permission/configuration work
        // before the awaitable physical stop barriers run below.
        camera.stop()
        spatialController.setActive(false)

        transitionTask = Task { @MainActor in
            async let paperStopped: Void = camera.stopAndWait()
            _ = await paperStopped

            guard !Task.isCancelled,
                  transitionGeneration == generation,
                  let requestedTab else { return }

            activeCameraTab = requestedTab
        }
    }
}
