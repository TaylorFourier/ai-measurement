@preconcurrency import ARKit
import Combine
import CoreVideo
import Foundation
import SceneKit
import UIKit
import simd

enum SpatialMeasurementError: LocalizedError, Equatable {
    case worldTrackingUnavailable
    case noSurfaceAtTap
    case sessionFailed(String)

    var errorDescription: String? {
        switch self {
        case .worldTrackingUnavailable:
            "当前设备不支持 ARKit 世界跟踪，无法进行三维测量。"
        case .noSurfaceAtTap:
            "该位置没有可靠的深度、平面或特征点。请缓慢移动手机扫描表面后重试。"
        case let .sessionFailed(message):
            "AR 会话失败：\(message)"
        }
    }
}

/// Owns one ARKit world-tracking session and the A/B measurement state.
///
/// Endpoint resolution is intentionally ordered by signal quality:
/// LiDAR scene depth -> tracked plane -> estimated plane -> feature point.
@MainActor
final class SpatialMeasurementController: NSObject, ObservableObject {
    @Published private(set) var pointA: SpatialMeasurementPoint?
    @Published private(set) var pointB: SpatialMeasurementPoint?
    @Published private(set) var isRunning = false
    @Published private(set) var isTrackingReady = false
    @Published private(set) var isLiDARDepthEnabled = false
    @Published private(set) var trackingMessage = "正在初始化空间跟踪…"
    @Published private(set) var statusMessage = "缓慢移动手机扫描环境，然后点击画面设置 A 点。"
    @Published private(set) var error: SpatialMeasurementError?

    private weak var sceneView: ARSCNView?
    private var configuration: ARWorldTrackingConfiguration?
    private var desiredActive = false
    private let measurementNodeName = "spatial-measurement-overlay"

    var distanceMeters: Double? {
        SpatialMeasurementGeometry.distanceMeters(from: pointA, to: pointB)
    }

    var distanceMillimeters: Double? {
        SpatialMeasurementGeometry.distanceMillimeters(from: pointA, to: pointB)
    }

    var measurementQuality: SpatialPointQuality {
        SpatialMeasurementGeometry.combinedQuality(pointA, pointB)
    }

    var nextEndpointName: String {
        pointA == nil || pointB != nil ? "A" : "B"
    }

    func attach(to view: ARSCNView) {
        if sceneView === view { return }
        sceneView = view
        view.session.delegate = self
        view.automaticallyUpdatesLighting = true
        view.scene = SCNScene()
        if desiredActive {
            runSession(resetTracking: true)
        }
    }

    func detach(from view: ARSCNView) {
        guard sceneView === view else { return }
        view.session.pause()
        view.session.delegate = nil
        sceneView = nil
        isRunning = false
        isTrackingReady = false
    }

    func start(resetTracking: Bool = false) {
        desiredActive = true
        runSession(resetTracking: resetTracking)
    }

    func setActive(_ active: Bool) {
        if active {
            start(resetTracking: !isRunning)
        } else {
            pause()
        }
    }

    private func runSession(resetTracking: Bool) {
        guard let sceneView else { return }
        if isRunning, !resetTracking { return }
        guard ARWorldTrackingConfiguration.isSupported else {
            isRunning = false
            error = .worldTrackingUnavailable
            statusMessage = error?.localizedDescription ?? "无法启动空间测量。"
            return
        }

        let configuration = makeConfiguration()
        self.configuration = configuration
        error = nil
        isRunning = true
        isTrackingReady = false
        trackingMessage = "正在识别空间，请缓慢移动手机。"

        var options: ARSession.RunOptions = []
        if resetTracking {
            options.formUnion([.resetTracking, .removeExistingAnchors])
        }
        sceneView.session.run(configuration, options: options)
    }

    func pause() {
        desiredActive = false
        sceneView?.session.pause()
        isRunning = false
        isTrackingReady = false
    }

    func resetSession() {
        clearMeasurement()
        isTrackingReady = false
        statusMessage = "已重置空间坐标。请缓慢移动手机重新扫描。"
        start(resetTracking: true)
    }

    func clearMeasurement() {
        pointA = nil
        pointB = nil
        error = nil
        removeMeasurementNodes()
        statusMessage = "测量点已清除，点击画面设置 A 点。"
    }

    /// Resolves a screen tap to a world-space point and stores it as A or B.
    func setEndpoint(at screenPoint: CGPoint, in view: ARSCNView) {
        guard isRunning else {
            statusMessage = "空间跟踪尚未运行。"
            return
        }
        guard isTrackingReady,
              let frame = view.session.currentFrame,
              case .normal = frame.camera.trackingState else {
            statusMessage = "空间跟踪尚未稳定，请缓慢移动手机扫描后再取点。"
            return
        }

        guard let resolved = resolveWorldPoint(at: screenPoint, in: view) else {
            error = .noSurfaceAtTap
            statusMessage = error?.localizedDescription ?? "未找到可测量表面。"
            return
        }

        error = nil
        if pointA == nil || pointB != nil {
            pointA = resolved
            pointB = nil
            statusMessage = "A 点已记录（\(resolved.source.displayName)），请点击画面设置 B 点。"
        } else {
            pointB = resolved
            if let distanceMillimeters {
                statusMessage = String(
                    format: "B 点已记录，本次三维距离 %.1f mm。再次点击可开始新测量。",
                    distanceMillimeters
                )
            }
        }
        rebuildMeasurementNodes()
    }

    private func makeConfiguration() -> ARWorldTrackingConfiguration {
        let configuration = ARWorldTrackingConfiguration()
        configuration.planeDetection = [.horizontal, .vertical]
        configuration.environmentTexturing = .automatic

        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            configuration.frameSemantics.insert(.sceneDepth)
            isLiDARDepthEnabled = true
        }
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
            configuration.frameSemantics.insert(.smoothedSceneDepth)
            isLiDARDepthEnabled = true
        }
        if !ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth),
           !ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
            isLiDARDepthEnabled = false
        }

        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
            configuration.sceneReconstruction = .meshWithClassification
        } else if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            configuration.sceneReconstruction = .mesh
        }

        return configuration
    }

    private func resolveWorldPoint(
        at screenPoint: CGPoint,
        in view: ARSCNView
    ) -> SpatialMeasurementPoint? {
        if let frame = view.session.currentFrame,
           let depthPoint = depthPoint(at: screenPoint, viewportSize: view.bounds.size, frame: frame) {
            return depthPoint
        }

        if let result = firstRaycast(
            at: screenPoint,
            in: view,
            target: .existingPlaneGeometry
        ) {
            return point(from: result.worldTransform, source: .existingPlane, quality: .high)
        }

        if let result = firstRaycast(
            at: screenPoint,
            in: view,
            target: .existingPlaneInfinite
        ) {
            return point(from: result.worldTransform, source: .existingPlane, quality: .medium)
        }

        if let result = firstRaycast(
            at: screenPoint,
            in: view,
            target: .estimatedPlane
        ) {
            return point(from: result.worldTransform, source: .estimatedPlane, quality: .medium)
        }

        if let position = nearestFeaturePoint(at: screenPoint, in: view) {
            return SpatialMeasurementPoint(
                position: position,
                source: .featurePoint,
                quality: .low
            )
        }

        return nil
    }

    private func firstRaycast(
        at screenPoint: CGPoint,
        in view: ARSCNView,
        target: ARRaycastQuery.Target
    ) -> ARRaycastResult? {
        guard let query = view.raycastQuery(
            from: screenPoint,
            allowing: target,
            alignment: .any
        ) else { return nil }
        return view.session.raycast(query).first
    }

    /// Replaces ARSCNView's deprecated feature-point hit test. World points are
    /// projected into the current viewport and the closest on-screen sample is
    /// accepted only inside a conservative touch radius.
    private func nearestFeaturePoint(
        at screenPoint: CGPoint,
        in view: ARSCNView
    ) -> SIMD3<Float>? {
        guard let points = view.session.currentFrame?.rawFeaturePoints?.points else {
            return nil
        }

        let maximumScreenDistanceSquared: Float = 42 * 42
        var best: (position: SIMD3<Float>, score: Float)?
        for position in points {
            let projected = view.projectPoint(SCNVector3(position))
            guard projected.z >= 0, projected.z <= 1 else { continue }
            let dx = projected.x - Float(screenPoint.x)
            let dy = projected.y - Float(screenPoint.y)
            let screenDistanceSquared = dx * dx + dy * dy
            guard screenDistanceSquared <= maximumScreenDistanceSquared else { continue }

            // Prefer the feature closest to the tap. Projected depth is a small
            // tie-breaker so an occluded far point does not win unnecessarily.
            let score = screenDistanceSquared + projected.z * 0.01
            if best == nil || score < best!.score {
                best = (position, score)
            }
        }
        return best?.position
    }

    private func point(
        from transform: simd_float4x4,
        source: SpatialPointSource,
        quality: SpatialPointQuality
    ) -> SpatialMeasurementPoint {
        SpatialMeasurementPoint(
            position: SIMD3<Float>(
                transform.columns.3.x,
                transform.columns.3.y,
                transform.columns.3.z
            ),
            source: source,
            quality: quality
        )
    }

    private func depthPoint(
        at screenPoint: CGPoint,
        viewportSize: CGSize,
        frame: ARFrame
    ) -> SpatialMeasurementPoint? {
        guard viewportSize.width > 0, viewportSize.height > 0 else { return nil }
        guard let depthData = frame.smoothedSceneDepth ?? frame.sceneDepth else { return nil }

        let viewPoint = CGPoint(
            x: screenPoint.x / viewportSize.width,
            y: screenPoint.y / viewportSize.height
        )
        let displayTransform = frame.displayTransform(
            for: interfaceOrientation,
            viewportSize: viewportSize
        )
        let imagePoint = viewPoint.applying(displayTransform.inverted())
        guard (0...1).contains(imagePoint.x), (0...1).contains(imagePoint.y) else { return nil }

        let depthMap = depthData.depthMap
        let depthWidth = CVPixelBufferGetWidth(depthMap)
        let depthHeight = CVPixelBufferGetHeight(depthMap)
        guard depthWidth > 0, depthHeight > 0 else { return nil }

        let depthX = min(depthWidth - 1, max(0, Int(imagePoint.x * CGFloat(depthWidth))))
        let depthY = min(depthHeight - 1, max(0, Int(imagePoint.y * CGFloat(depthHeight))))
        guard let sample = sampleDepth(
            depthMap,
            confidenceMap: depthData.confidenceMap,
            x: depthX,
            y: depthY
        ) else { return nil }

        let capturedImage = frame.capturedImage
        let imageWidth = Float(CVPixelBufferGetWidth(capturedImage))
        let imageHeight = Float(CVPixelBufferGetHeight(capturedImage))
        let u = Float(imagePoint.x) * imageWidth
        let v = Float(imagePoint.y) * imageHeight
        let intrinsics = frame.camera.intrinsics
        let fx = intrinsics.columns.0.x
        let fy = intrinsics.columns.1.y
        let cx = intrinsics.columns.2.x
        let cy = intrinsics.columns.2.y
        guard fx > 0, fy > 0 else { return nil }

        let cameraPoint = SIMD4<Float>(
            (u - cx) * sample.depthMeters / fx,
            -(v - cy) * sample.depthMeters / fy,
            -sample.depthMeters,
            1
        )
        let worldPoint = frame.camera.transform * cameraPoint
        let position = SIMD3<Float>(worldPoint.x, worldPoint.y, worldPoint.z)
        guard position.x.isFinite, position.y.isFinite, position.z.isFinite else { return nil }

        return SpatialMeasurementPoint(
            position: position,
            source: .lidarSceneDepth,
            quality: sample.quality
        )
    }

    private struct DepthSample {
        let depthMeters: Float
        let quality: SpatialPointQuality
    }

    /// Uses a small median filter to avoid a single bad depth pixel at an edge.
    private func sampleDepth(
        _ depthMap: CVPixelBuffer,
        confidenceMap: CVPixelBuffer?,
        x: Int,
        y: Int
    ) -> DepthSample? {
        guard CVPixelBufferGetPixelFormatType(depthMap) == kCVPixelFormatType_DepthFloat32 else {
            return nil
        }

        guard CVPixelBufferLockBaseAddress(depthMap, .readOnly) == kCVReturnSuccess else {
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(depthMap) else { return nil }

        let width = CVPixelBufferGetWidth(depthMap)
        let height = CVPixelBufferGetHeight(depthMap)
        let rowStride = CVPixelBufferGetBytesPerRow(depthMap) / MemoryLayout<Float>.stride
        let values = baseAddress.assumingMemoryBound(to: Float.self)
        var samples: [Float] = []
        samples.reserveCapacity(9)

        for sampleY in max(0, y - 1)...min(height - 1, y + 1) {
            for sampleX in max(0, x - 1)...min(width - 1, x + 1) {
                let value = values[sampleY * rowStride + sampleX]
                if value.isFinite, value >= 0.05, value <= 10 {
                    samples.append(value)
                }
            }
        }
        guard samples.count >= 3 else { return nil }
        samples.sort()

        let median = samples[samples.count / 2]
        let spread = samples.last! - samples.first!
        guard let confidence = confidenceValue(
            confidenceMap,
            x: x,
            y: y,
            depthWidth: width,
            depthHeight: height
        ) else { return nil }
        let tightSpread = spread <= max(0.012, median * 0.02)
        let usableSpread = spread <= max(0.035, median * 0.05)

        // A low-confidence or internally inconsistent depth patch must not win over
        // a tracked plane. Returning nil here lets the resolver continue down its
        // ordered ARKit fallback chain instead of creating a plausible-looking bad point.
        guard confidence >= 1, usableSpread else { return nil }

        let quality: SpatialPointQuality
        if confidence >= 2, tightSpread {
            quality = .high
        } else {
            quality = .medium
        }
        return DepthSample(depthMeters: median, quality: quality)
    }

    private func confidenceValue(
        _ map: CVPixelBuffer?,
        x: Int,
        y: Int,
        depthWidth: Int,
        depthHeight: Int
    ) -> UInt8? {
        guard let map,
              CVPixelBufferGetPixelFormatType(map) == kCVPixelFormatType_OneComponent8,
              !CVPixelBufferIsPlanar(map) else { return nil }
        guard CVPixelBufferLockBaseAddress(map, .readOnly) == kCVReturnSuccess else {
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(map) else { return nil }

        let width = CVPixelBufferGetWidth(map)
        let height = CVPixelBufferGetHeight(map)
        guard width > 0, height > 0 else { return nil }
        let sampleX = min(width - 1, max(0, x * width / max(1, depthWidth)))
        let sampleY = min(height - 1, max(0, y * height / max(1, depthHeight)))
        let row = baseAddress.advanced(by: sampleY * CVPixelBufferGetBytesPerRow(map))
        return row.assumingMemoryBound(to: UInt8.self)[sampleX]
    }

    private var interfaceOrientation: UIInterfaceOrientation {
        sceneView?.window?.windowScene?.interfaceOrientation ?? .portrait
    }

    private func rebuildMeasurementNodes() {
        guard let sceneView else { return }
        removeMeasurementNodes()

        let container = SCNNode()
        container.name = measurementNodeName
        if let pointA {
            container.addChildNode(markerNode(
                at: pointA.position,
                label: "A",
                color: .systemBlue
            ))
        }
        if let pointB {
            container.addChildNode(markerNode(
                at: pointB.position,
                label: "B",
                color: .systemOrange
            ))
        }
        if let pointA, let pointB,
           let line = lineNode(from: pointA.position, to: pointB.position) {
            container.addChildNode(line)
        }
        sceneView.scene.rootNode.addChildNode(container)
    }

    private func removeMeasurementNodes() {
        sceneView?.scene.rootNode.childNodes
            .filter { $0.name == measurementNodeName }
            .forEach { $0.removeFromParentNode() }
    }

    private func markerNode(
        at position: SIMD3<Float>,
        label: String,
        color: UIColor
    ) -> SCNNode {
        let container = SCNNode()
        container.simdPosition = position

        let sphere = SCNSphere(radius: 0.007)
        sphere.firstMaterial?.diffuse.contents = color
        sphere.firstMaterial?.lightingModel = .physicallyBased
        container.addChildNode(SCNNode(geometry: sphere))

        let text = SCNText(string: label, extrusionDepth: 0.1)
        text.font = .boldSystemFont(ofSize: 10)
        text.flatness = 0.2
        text.firstMaterial?.diffuse.contents = color
        let textNode = SCNNode(geometry: text)
        textNode.scale = SCNVector3(0.0015, 0.0015, 0.0015)
        textNode.position = SCNVector3(-0.005, 0.012, 0)
        textNode.constraints = [SCNBillboardConstraint()]
        container.addChildNode(textNode)
        return container
    }

    private func lineNode(
        from first: SIMD3<Float>,
        to second: SIMD3<Float>
    ) -> SCNNode? {
        let vector = second - first
        let length = simd_length(vector)
        guard length.isFinite, length > 0.000_1 else { return nil }

        let cylinder = SCNCylinder(radius: 0.0022, height: CGFloat(length))
        cylinder.firstMaterial?.diffuse.contents = UIColor.systemGreen
        cylinder.firstMaterial?.lightingModel = .constant
        let node = SCNNode(geometry: cylinder)
        node.simdPosition = (first + second) / 2
        node.simdOrientation = simd_quatf(
            from: SIMD3<Float>(0, 1, 0),
            to: simd_normalize(vector)
        )
        return node
    }

    nonisolated private static func trackingDescription(
        for state: ARCamera.TrackingState
    ) -> (message: String, ready: Bool) {
        switch state {
        case .normal:
            ("空间跟踪稳定", true)
        case .notAvailable:
            ("空间跟踪暂不可用", false)
        case let .limited(reason):
            switch reason {
            case .initializing:
                ("正在初始化空间跟踪", false)
            case .excessiveMotion:
                ("手机移动过快，请放慢", false)
            case .insufficientFeatures:
                ("画面纹理不足，请对准有细节的表面", false)
            case .relocalizing:
                ("正在恢复空间坐标", false)
            @unknown default:
                ("空间跟踪受限", false)
            }
        }
    }
}

extension SpatialMeasurementController: ARSessionDelegate {
    nonisolated func session(
        _ session: ARSession,
        cameraDidChangeTrackingState camera: ARCamera
    ) {
        let state = Self.trackingDescription(for: camera.trackingState)
        Task { @MainActor [weak self] in
            guard let self, self.sceneView?.session === session else { return }
            self.trackingMessage = state.message
            self.isTrackingReady = state.ready
        }
    }

    nonisolated func session(_ session: ARSession, didFailWithError error: Error) {
        let message = error.localizedDescription
        Task { @MainActor [weak self] in
            guard let self, self.sceneView?.session === session else { return }
            self.isRunning = false
            self.isTrackingReady = false
            self.error = .sessionFailed(message)
            self.statusMessage = self.error?.localizedDescription ?? "AR 会话失败。"
        }
    }

    nonisolated func sessionWasInterrupted(_ session: ARSession) {
        Task { @MainActor [weak self] in
            guard let self, self.sceneView?.session === session else { return }
            self.isRunning = false
            self.isTrackingReady = false
            self.trackingMessage = "空间跟踪已中断"
        }
    }

    nonisolated func sessionInterruptionEnded(_ session: ARSession) {
        Task { @MainActor [weak self] in
            guard let self,
                  self.sceneView?.session === session,
                  self.desiredActive else { return }
            self.resetSession()
        }
    }
}
