import CoreGraphics
import XCTest
@testable import AIMeasureDemo

@MainActor
final class MeasurementModelTests: XCTestCase {
    func testThreeFourFivePaperDistanceAndEngineeringScale() {
        let model = MeasurementModel(scaleDenominator: 100)
        model.addPoint(.zero)
        model.addPoint(
            CGPoint(
                x: CGFloat(3) / MeasurementModel.paperSizeMM.width,
                y: CGFloat(4) / MeasurementModel.paperSizeMM.height
            )
        )

        XCTAssertEqual(model.paperDistanceMM ?? .nan, 5, accuracy: 0.000_001)
        XCTAssertEqual(model.engineeringDistanceMM ?? .nan, 500, accuracy: 0.000_001)
        XCTAssertEqual(model.engineeringDistanceMeters ?? .nan, 0.5, accuracy: 0.000_001)
        XCTAssertEqual(model.engineeringErrorMM, 500)
    }

    func testPointsAreClampedToA4NormalizedBounds() {
        let model = MeasurementModel()

        model.setPointA(CGPoint(x: -0.25, y: 1.4))
        model.setPointB(CGPoint(x: 1.5, y: -2))

        XCTAssertEqual(model.pointA, CGPoint(x: 0, y: 1))
        XCTAssertEqual(model.pointB, CGPoint(x: 1, y: 0))
        XCTAssertEqual(
            model.paperDistanceMM ?? .nan,
            hypot(210.0, 297.0),
            accuracy: 0.000_001
        )
    }

    func testThirdTapStartsANewMeasurement() {
        let model = MeasurementModel()
        model.addPoint(CGPoint(x: 0.1, y: 0.2))
        model.addPoint(CGPoint(x: 0.3, y: 0.4))
        model.addPoint(CGPoint(x: 0.7, y: 0.8))

        XCTAssertEqual(model.pointA, CGPoint(x: 0.7, y: 0.8))
        XCTAssertNil(model.pointB)
        XCTAssertFalse(model.hasMeasurement)
    }

    func testUndoAndClearFollowPointOrder() {
        let model = MeasurementModel(
            pointA: CGPoint(x: 0.1, y: 0.2),
            pointB: CGPoint(x: 0.3, y: 0.4)
        )

        model.undo()
        XCTAssertNotNil(model.pointA)
        XCTAssertNil(model.pointB)

        model.clear()
        XCTAssertNil(model.pointA)
        XCTAssertNil(model.pointB)
        XCTAssertFalse(model.canUndo)
    }

    func testInvalidScaleDoesNotProduceEngineeringDistance() {
        let model = MeasurementModel(
            pointA: .zero,
            pointB: CGPoint(x: 1, y: 0),
            scaleDenominator: 0
        )

        XCTAssertFalse(model.hasValidScale)
        XCTAssertNil(model.engineeringDistanceMM)
        XCTAssertNil(model.engineeringErrorMM)
        XCTAssertFalse(model.updateScaleDenominator(.infinity))
        XCTAssertEqual(model.scaleDenominator, 0)

        XCTAssertTrue(model.updateScaleDenominator(50))
        XCTAssertEqual(model.engineeringDistanceMM, 10_500)
    }

    func testPaperAndEngineeringErrorRangesArePropagated() {
        let model = MeasurementModel(
            pointA: .zero,
            pointB: CGPoint(x: 0.5, y: 0),
            scaleDenominator: 20,
            paperErrorMM: 5
        )

        XCTAssertEqual(model.paperDistanceRangeMM?.lowerBound, 100)
        XCTAssertEqual(model.paperDistanceRangeMM?.upperBound, 110)
        XCTAssertEqual(model.engineeringDistanceRangeMM?.lowerBound, 2_000)
        XCTAssertEqual(model.engineeringDistanceRangeMM?.upperBound, 2_200)
    }

    func testSelectedPaperSizeChangesManualDistance() {
        let model = MeasurementModel(
            pointA: .zero,
            pointB: CGPoint(x: 1, y: 1),
            paperSizeMM: CGSize(width: 420, height: 297),
            scaleDenominator: 1
        )

        XCTAssertEqual(
            model.paperDistanceMM ?? .nan,
            hypot(420.0, 297.0),
            accuracy: 0.000_001
        )

        model.updatePaperSize(CGSize(width: 1_170, height: 476))
        XCTAssertNil(model.pointA)
        XCTAssertNil(model.pointB)
        XCTAssertEqual(model.currentPaperSizeMM, CGSize(width: 1_170, height: 476))
    }
}
