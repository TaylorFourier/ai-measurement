import AVFoundation
import simd
import XCTest
@testable import AIMeasureDemo

final class StereoTriangulatorTests: XCTestCase {
    private let calibration = StereoCalibrationSnapshot(
        primaryIntrinsicMatrix: [
            1_000, 0, 0,
            0, 1_000, 0,
            640, 360, 1
        ],
        secondaryIntrinsicMatrix: [
            1_000, 0, 0,
            0, 1_000, 0,
            640, 360, 1
        ],
        primaryToSecondaryExtrinsicMatrix: [
            1, 0, 0,
            0, 1, 0,
            0, 0, 1,
            -100, 0, 0
        ]
    )

    func testTriangulatesKnownPointAndBaseline() throws {
        let point = try StereoTriangulator.triangulate(
            primaryPixel: CGPoint(x: 640, y: 360),
            secondaryPixel: CGPoint(x: 540, y: 360),
            calibration: calibration
        )

        XCTAssertEqual(try XCTUnwrap(calibration.baselineMillimeters), 100, accuracy: 1e-9)
        XCTAssertEqual(point.positionMillimeters.x, 0, accuracy: 1e-6)
        XCTAssertEqual(point.positionMillimeters.y, 0, accuracy: 1e-6)
        XCTAssertEqual(point.positionMillimeters.z, 1_000, accuracy: 1e-6)
        XCTAssertEqual(point.rayGapMillimeters, 0, accuracy: 1e-6)
    }

    func testMeasuresKnownThreeDimensionalSegment() throws {
        let segment = try StereoTriangulator.measureSegment(
            primaryPointA: CGPoint(x: 640, y: 360),
            secondaryPointA: CGPoint(x: 540, y: 360),
            primaryPointB: CGPoint(x: 740, y: 360),
            secondaryPointB: CGPoint(x: 640, y: 360),
            calibration: calibration
        )

        XCTAssertEqual(segment.distanceMillimeters, 100, accuracy: 1e-6)
        XCTAssertTrue(segment.isReliable(allowedRayGapMillimeters: 0.01))
    }

    func testRejectsParallelViewingRays() {
        XCTAssertThrowsError(
            try StereoTriangulator.triangulate(
                primaryPixel: CGPoint(x: 640, y: 360),
                secondaryPixel: CGPoint(x: 640, y: 360),
                calibration: calibration
            )
        ) { error in
            XCTAssertEqual(error as? StereoTriangulationError, .raysNearlyParallel)
        }
    }

    func testMarksTinyParallaxAsUnreliableEvenWhenRayGapIsZero() throws {
        let point = try StereoTriangulator.triangulate(
            primaryPixel: CGPoint(x: 640, y: 360),
            secondaryPixel: CGPoint(x: 638, y: 360),
            calibration: calibration
        )

        XCTAssertEqual(point.rayGapMillimeters, 0, accuracy: 1e-5)
        XCTAssertLessThan(point.intersectionAngleDegrees, 0.5)
        XCTAssertFalse(point.isReliable(maximumRayGapMillimeters: 1))
    }

    func testPairPolicyPrefersWideAndUltraWide() {
        let wide = descriptor(.builtInWideAngleCamera, id: "wide")
        let ultra = descriptor(.builtInUltraWideCamera, id: "ultra")
        let tele = descriptor(.builtInTelephotoCamera, id: "tele")

        let selected = MultiCamPairPolicy.preferredPair(
            from: [[wide, tele], [ultra, tele], [wide, ultra]]
        )

        XCTAssertEqual(selected?.map(\.id), ["wide", "ultra"])
    }

    func testPairPolicyFallsBackToWideAndTelephoto() {
        let wide = descriptor(.builtInWideAngleCamera, id: "wide")
        let tele = descriptor(.builtInTelephotoCamera, id: "tele")

        let selected = MultiCamPairPolicy.preferredPair(from: [[wide], [tele, wide]])

        XCTAssertEqual(selected?.map(\.id), ["wide", "tele"])
    }

    func testDecodesSIMDAlignedAVFoundationMatrices() throws {
        var intrinsic = matrix_float3x3(columns: (
            SIMD3(1, 2, 3),
            SIMD3(4, 5, 6),
            SIMD3(7, 8, 9)
        ))
        var extrinsic = matrix_float4x3(columns: (
            SIMD3(1, 2, 3),
            SIMD3(4, 5, 6),
            SIMD3(7, 8, 9),
            SIMD3(10, 11, 12)
        ))
        let intrinsicData = withUnsafeBytes(of: &intrinsic) { Data($0) }
        let extrinsicData = withUnsafeBytes(of: &extrinsic) { Data($0) }

        XCTAssertEqual(MemoryLayout<matrix_float3x3>.size, 48)
        XCTAssertEqual(MemoryLayout<matrix_float4x3>.size, 64)
        XCTAssertEqual(
            try XCTUnwrap(StereoCalibrationMatrixDecoder.intrinsicValues(from: intrinsicData)),
            [1, 2, 3, 4, 5, 6, 7, 8, 9]
        )
        XCTAssertEqual(
            try XCTUnwrap(StereoCalibrationMatrixDecoder.extrinsicValues(from: extrinsicData)),
            [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]
        )
    }

    private func descriptor(
        _ type: AVCaptureDevice.DeviceType,
        id: String
    ) -> MultiCamCameraDescriptor {
        MultiCamCameraDescriptor(id: id, name: id, deviceType: type.rawValue)
    }
}
