import CoreGraphics
import Foundation
import simd

/// Decodes AVFoundation's SIMD-aligned matrix Data into compact column-major
/// values. SIMD3<Float> has a 16-byte stride, so 3×3/4×3 matrices are not safely
/// readable as 9/12 contiguous Float values.
enum StereoCalibrationMatrixDecoder {
    static func intrinsicValues(from data: Data) -> [Float]? {
        guard data.count == MemoryLayout<matrix_float3x3>.size else { return nil }
        var matrix = matrix_identity_float3x3
        _ = withUnsafeMutableBytes(of: &matrix) { destination in
            data.copyBytes(to: destination)
        }
        let values = [
            matrix.columns.0.x, matrix.columns.0.y, matrix.columns.0.z,
            matrix.columns.1.x, matrix.columns.1.y, matrix.columns.1.z,
            matrix.columns.2.x, matrix.columns.2.y, matrix.columns.2.z
        ]
        return values.allSatisfy(\.isFinite) ? values : nil
    }

    static func extrinsicValues(from data: Data) -> [Float]? {
        guard data.count == MemoryLayout<matrix_float4x3>.size else { return nil }
        var matrix = matrix_float4x3(columns: (
            SIMD3<Float>(repeating: 0),
            SIMD3<Float>(repeating: 0),
            SIMD3<Float>(repeating: 0),
            SIMD3<Float>(repeating: 0)
        ))
        _ = withUnsafeMutableBytes(of: &matrix) { destination in
            data.copyBytes(to: destination)
        }
        let values = [
            matrix.columns.0.x, matrix.columns.0.y, matrix.columns.0.z,
            matrix.columns.1.x, matrix.columns.1.y, matrix.columns.1.z,
            matrix.columns.2.x, matrix.columns.2.y, matrix.columns.2.z,
            matrix.columns.3.x, matrix.columns.3.y, matrix.columns.3.z
        ]
        return values.allSatisfy(\.isFinite) ? values : nil
    }
}

/// Per-frame calibration captured alongside a synchronized physical-camera pair.
/// Matrices use the column-major layout exposed by AVFoundation.
struct StereoCalibrationSnapshot: Equatable, Sendable {
    let primaryIntrinsicMatrix: [Float]?
    let secondaryIntrinsicMatrix: [Float]?
    let primaryToSecondaryExtrinsicMatrix: [Float]?

    var hasBothIntrinsics: Bool {
        primaryIntrinsicMatrix?.count == 9 && secondaryIntrinsicMatrix?.count == 9
    }

    var hasFactoryExtrinsics: Bool {
        primaryToSecondaryExtrinsicMatrix?.count == 12
    }

    var isReadyForTriangulation: Bool {
        hasBothIntrinsics && hasFactoryExtrinsics
    }

    var baselineMillimeters: Double? {
        guard
            let values = primaryToSecondaryExtrinsicMatrix,
            values.count == 12
        else { return nil }

        let translation = SIMD3<Double>(
            Double(values[9]),
            Double(values[10]),
            Double(values[11])
        )
        let baseline = simd_length(translation)
        return baseline.isFinite ? baseline : nil
    }
}

enum StereoTriangulationError: LocalizedError, Equatable, Sendable {
    case missingCalibration
    case invalidIntrinsicMatrix
    case invalidExtrinsicMatrix
    case raysNearlyParallel
    case pointBehindCamera

    var errorDescription: String? {
        switch self {
        case .missingCalibration:
            "同步帧缺少内参或物理镜头外参。"
        case .invalidIntrinsicMatrix:
            "相机内参矩阵无效。"
        case .invalidExtrinsicMatrix:
            "相机外参矩阵无效。"
        case .raysNearlyParallel:
            "两条视线几乎平行，当前点无法稳定三角化。"
        case .pointBehindCamera:
            "对应点得到的交会位置落在相机后方，请重新选点。"
        }
    }
}

struct StereoTriangulatedPoint: Equatable, Sendable {
    /// Point in the primary camera coordinate system, in millimetres.
    let positionMillimeters: SIMD3<Double>
    /// Shortest separation between the two viewing rays, in millimetres.
    let rayGapMillimeters: Double
    let primaryRayDistanceMillimeters: Double
    let secondaryRayDistanceMillimeters: Double
    let intersectionAngleDegrees: Double

    func isReliable(
        maximumRayGapMillimeters: Double,
        minimumIntersectionAngleDegrees: Double = 0.5
    ) -> Bool {
        rayGapMillimeters.isFinite
            && rayGapMillimeters <= maximumRayGapMillimeters
            && intersectionAngleDegrees.isFinite
            && intersectionAngleDegrees >= minimumIntersectionAngleDegrees
    }
}

struct StereoSegmentMeasurement: Equatable, Sendable {
    let pointA: StereoTriangulatedPoint
    let pointB: StereoTriangulatedPoint
    let distanceMillimeters: Double
    let maximumRayGapMillimeters: Double

    func isReliable(
        allowedRayGapMillimeters: Double,
        minimumIntersectionAngleDegrees: Double = 0.5
    ) -> Bool {
        distanceMillimeters.isFinite
            && pointA.isReliable(
                maximumRayGapMillimeters: allowedRayGapMillimeters,
                minimumIntersectionAngleDegrees: minimumIntersectionAngleDegrees
            )
            && pointB.isReliable(
                maximumRayGapMillimeters: allowedRayGapMillimeters,
                minimumIntersectionAngleDegrees: minimumIntersectionAngleDegrees
            )
    }
}

/// Triangulates manually selected corresponding pixels from a calibrated,
/// synchronized pair. No disparity or distance is invented when calibration is
/// missing or the viewing geometry is degenerate.
enum StereoTriangulator {
    static func triangulate(
        primaryPixel: CGPoint,
        secondaryPixel: CGPoint,
        calibration: StereoCalibrationSnapshot
    ) throws -> StereoTriangulatedPoint {
        guard
            let primaryValues = calibration.primaryIntrinsicMatrix,
            let secondaryValues = calibration.secondaryIntrinsicMatrix,
            let extrinsicValues = calibration.primaryToSecondaryExtrinsicMatrix
        else {
            throw StereoTriangulationError.missingCalibration
        }

        let primaryIntrinsic = try intrinsicMatrix(from: primaryValues)
        let secondaryIntrinsic = try intrinsicMatrix(from: secondaryValues)
        let extrinsic = try extrinsicMatrix(from: extrinsicValues)

        let primaryRay = try normalizedRay(
            pixel: primaryPixel,
            inverseIntrinsic: primaryIntrinsic.inverse
        )
        let secondaryRayInSecondary = try normalizedRay(
            pixel: secondaryPixel,
            inverseIntrinsic: secondaryIntrinsic.inverse
        )

        // AVFoundation defines X_secondary = R * X_primary + t.
        let rotation = simd_double3x3(columns: (
            extrinsic.columns.0,
            extrinsic.columns.1,
            extrinsic.columns.2
        ))
        let translation = extrinsic.columns.3
        let secondaryCenterInPrimary = -(rotation.transpose * translation)
        let secondaryRayInPrimary = simd_normalize(rotation.transpose * secondaryRayInSecondary)

        let primaryCenter = SIMD3<Double>(repeating: 0)
        let offset = primaryCenter - secondaryCenterInPrimary
        let a = simd_dot(primaryRay, primaryRay)
        let b = simd_dot(primaryRay, secondaryRayInPrimary)
        let c = simd_dot(secondaryRayInPrimary, secondaryRayInPrimary)
        let d = simd_dot(primaryRay, offset)
        let e = simd_dot(secondaryRayInPrimary, offset)
        let denominator = a * c - b * b

        guard denominator.isFinite, abs(denominator) > 1e-10 else {
            throw StereoTriangulationError.raysNearlyParallel
        }

        let primaryDistance = (b * e - c * d) / denominator
        let secondaryDistance = (a * e - b * d) / denominator
        guard primaryDistance > 0, secondaryDistance > 0 else {
            throw StereoTriangulationError.pointBehindCamera
        }

        let pointOnPrimaryRay = primaryCenter + primaryDistance * primaryRay
        let pointOnSecondaryRay = secondaryCenterInPrimary + secondaryDistance * secondaryRayInPrimary
        let midpoint = (pointOnPrimaryRay + pointOnSecondaryRay) / 2
        let gap = simd_distance(pointOnPrimaryRay, pointOnSecondaryRay)
        let rayDotProduct = min(1.0, max(-1.0, simd_dot(primaryRay, secondaryRayInPrimary)))
        let intersectionAngleDegrees = acos(rayDotProduct) * 180 / .pi

        guard midpoint.x.isFinite, midpoint.y.isFinite, midpoint.z.isFinite, gap.isFinite else {
            throw StereoTriangulationError.invalidExtrinsicMatrix
        }

        return StereoTriangulatedPoint(
            positionMillimeters: midpoint,
            rayGapMillimeters: gap,
            primaryRayDistanceMillimeters: primaryDistance,
            secondaryRayDistanceMillimeters: secondaryDistance,
            intersectionAngleDegrees: intersectionAngleDegrees
        )
    }

    static func measureSegment(
        primaryPointA: CGPoint,
        secondaryPointA: CGPoint,
        primaryPointB: CGPoint,
        secondaryPointB: CGPoint,
        calibration: StereoCalibrationSnapshot
    ) throws -> StereoSegmentMeasurement {
        let pointA = try triangulate(
            primaryPixel: primaryPointA,
            secondaryPixel: secondaryPointA,
            calibration: calibration
        )
        let pointB = try triangulate(
            primaryPixel: primaryPointB,
            secondaryPixel: secondaryPointB,
            calibration: calibration
        )
        let distance = simd_distance(pointA.positionMillimeters, pointB.positionMillimeters)
        return StereoSegmentMeasurement(
            pointA: pointA,
            pointB: pointB,
            distanceMillimeters: distance,
            maximumRayGapMillimeters: max(pointA.rayGapMillimeters, pointB.rayGapMillimeters)
        )
    }

    private static func intrinsicMatrix(from values: [Float]) throws -> simd_double3x3 {
        guard values.count == 9, values.allSatisfy(\.isFinite) else {
            throw StereoTriangulationError.invalidIntrinsicMatrix
        }
        let matrix = simd_double3x3(columns: (
            SIMD3(Double(values[0]), Double(values[1]), Double(values[2])),
            SIMD3(Double(values[3]), Double(values[4]), Double(values[5])),
            SIMD3(Double(values[6]), Double(values[7]), Double(values[8]))
        ))
        let determinant = simd_determinant(matrix)
        guard determinant.isFinite, abs(determinant) > 1e-12 else {
            throw StereoTriangulationError.invalidIntrinsicMatrix
        }
        return matrix
    }

    private static func extrinsicMatrix(from values: [Float]) throws -> simd_double4x3 {
        guard values.count == 12, values.allSatisfy(\.isFinite) else {
            throw StereoTriangulationError.invalidExtrinsicMatrix
        }
        let matrix = simd_double4x3(columns: (
            SIMD3(Double(values[0]), Double(values[1]), Double(values[2])),
            SIMD3(Double(values[3]), Double(values[4]), Double(values[5])),
            SIMD3(Double(values[6]), Double(values[7]), Double(values[8])),
            SIMD3(Double(values[9]), Double(values[10]), Double(values[11]))
        ))
        let rotation = simd_double3x3(columns: (
            matrix.columns.0,
            matrix.columns.1,
            matrix.columns.2
        ))
        let determinant = simd_determinant(rotation)
        guard determinant.isFinite, abs(determinant) > 1e-8 else {
            throw StereoTriangulationError.invalidExtrinsicMatrix
        }
        return matrix
    }

    private static func normalizedRay(
        pixel: CGPoint,
        inverseIntrinsic: simd_double3x3
    ) throws -> SIMD3<Double> {
        guard pixel.x.isFinite, pixel.y.isFinite else {
            throw StereoTriangulationError.invalidIntrinsicMatrix
        }
        let homogeneousPixel = SIMD3(Double(pixel.x), Double(pixel.y), 1)
        let ray = inverseIntrinsic * homogeneousPixel
        let length = simd_length(ray)
        guard length.isFinite, length > 1e-12 else {
            throw StereoTriangulationError.invalidIntrinsicMatrix
        }
        return ray / length
    }
}
