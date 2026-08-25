import Foundation
import simd

/// The AR signal used to place one endpoint in world space.
enum SpatialPointSource: String, CaseIterable, Equatable, Sendable {
    case lidarSceneDepth
    case existingPlane
    case estimatedPlane
    case featurePoint

    var displayName: String {
        switch self {
        case .lidarSceneDepth:
            "LiDAR 场景深度"
        case .existingPlane:
            "ARKit 已识别平面"
        case .estimatedPlane:
            "ARKit 估计平面"
        case .featurePoint:
            "ARKit 特征点"
        }
    }

    /// A compact explanation suitable for the measurement result card.
    var detail: String {
        switch self {
        case .lidarSceneDepth:
            "直接采样触点附近的深度图，并反投影到三维世界坐标。"
        case .existingPlane:
            "触点落在 ARKit 已稳定跟踪的水平或垂直平面上。"
        case .estimatedPlane:
            "未找到稳定平面，使用 ARKit 的临时平面估计。"
        case .featurePoint:
            "未找到平面，使用相机画面中的稀疏三维特征点。"
        }
    }
}

enum SpatialPointQuality: Int, CaseIterable, Comparable, Equatable, Sendable {
    case unavailable = 0
    case low = 1
    case medium = 2
    case high = 3

    static func < (lhs: SpatialPointQuality, rhs: SpatialPointQuality) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var displayName: String {
        switch self {
        case .unavailable: "不可用"
        case .low: "较低"
        case .medium: "一般"
        case .high: "较好"
        }
    }
}

struct SpatialMeasurementPoint: Equatable, Sendable {
    let position: SIMD3<Float>
    let source: SpatialPointSource
    let quality: SpatialPointQuality

    var isFinite: Bool {
        position.x.isFinite && position.y.isFinite && position.z.isFinite
    }
}

/// Pure math used by both the AR controller and unit tests.
enum SpatialMeasurementGeometry {
    static func distanceMeters(
        from first: SIMD3<Float>,
        to second: SIMD3<Float>
    ) -> Double? {
        guard isFinite(first), isFinite(second) else { return nil }
        return Double(simd_distance(first, second))
    }

    static func distanceMeters(
        from first: SpatialMeasurementPoint?,
        to second: SpatialMeasurementPoint?
    ) -> Double? {
        guard let first, let second, first.isFinite, second.isFinite else { return nil }
        return distanceMeters(from: first.position, to: second.position)
    }

    static func distanceMillimeters(
        from first: SpatialMeasurementPoint?,
        to second: SpatialMeasurementPoint?
    ) -> Double? {
        distanceMeters(from: first, to: second).map { $0 * 1_000 }
    }

    /// A two-point result cannot be better than its weaker endpoint.
    static func combinedQuality(
        _ first: SpatialMeasurementPoint?,
        _ second: SpatialMeasurementPoint?
    ) -> SpatialPointQuality {
        guard let first, let second else { return .unavailable }
        return min(first.quality, second.quality)
    }

    static func midpoint(
        between first: SIMD3<Float>,
        and second: SIMD3<Float>
    ) -> SIMD3<Float>? {
        guard isFinite(first), isFinite(second) else { return nil }
        return (first + second) / 2
    }

    private static func isFinite(_ value: SIMD3<Float>) -> Bool {
        value.x.isFinite && value.y.isFinite && value.z.isFinite
    }
}
