import XCTest
@testable import AIMeasureDemo

final class SpatialMeasurementGeometryTests: XCTestCase {
    func testThreeFourFiveDistanceInWorldSpace() {
        let first = SIMD3<Float>(0, 0, 0)
        let second = SIMD3<Float>(0.3, 0.4, 0)

        XCTAssertEqual(
            SpatialMeasurementGeometry.distanceMeters(from: first, to: second) ?? .nan,
            0.5,
            accuracy: 0.000_001
        )
    }

    func testDistanceUsesAllThreeAxes() {
        let first = SpatialMeasurementPoint(
            position: SIMD3<Float>(1, 2, 3),
            source: .lidarSceneDepth,
            quality: .high
        )
        let second = SpatialMeasurementPoint(
            position: SIMD3<Float>(3, 5, 9),
            source: .existingPlane,
            quality: .medium
        )

        XCTAssertEqual(
            SpatialMeasurementGeometry.distanceMeters(from: first, to: second) ?? .nan,
            7,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            SpatialMeasurementGeometry.distanceMillimeters(from: first, to: second) ?? .nan,
            7_000,
            accuracy: 0.001
        )
    }

    func testCombinedQualityUsesWeakerEndpoint() {
        let high = SpatialMeasurementPoint(
            position: .zero,
            source: .lidarSceneDepth,
            quality: .high
        )
        let low = SpatialMeasurementPoint(
            position: SIMD3<Float>(1, 0, 0),
            source: .featurePoint,
            quality: .low
        )

        XCTAssertEqual(SpatialMeasurementGeometry.combinedQuality(high, low), .low)
        XCTAssertEqual(SpatialMeasurementGeometry.combinedQuality(high, nil), .unavailable)
    }

    func testNonFiniteCoordinatesAreRejected() {
        XCTAssertNil(
            SpatialMeasurementGeometry.distanceMeters(
                from: SIMD3<Float>(.infinity, 0, 0),
                to: .zero
            )
        )
        XCTAssertNil(
            SpatialMeasurementGeometry.midpoint(
                between: SIMD3<Float>(.nan, 0, 0),
                and: .zero
            )
        )
    }

    func testMidpoint() {
        let midpoint = SpatialMeasurementGeometry.midpoint(
            between: SIMD3<Float>(-2, 4, 6),
            and: SIMD3<Float>(4, 2, 8)
        )

        XCTAssertEqual(midpoint, SIMD3<Float>(1, 3, 7))
    }
}
