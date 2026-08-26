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

    func testGraphCreatesSnapAnchorsAndIsClearedWithAutomaticMeasurements() {
        let model = MeasurementModel(paperSizeMM: CGSize(width: 210, height: 297))
        let line = DetectedLineSegment(
            id: 7,
            start: CGPoint(x: 0.1, y: 0.2),
            end: CGPoint(x: 0.8, y: 0.2),
            paperLengthMM: 147,
            confidence: 0.9,
            supportRatio: 0.9,
            fitRMSErrorMM: 0.2
        )
        let graph = EngineeringDrawingSemanticParser().parse(
            lines: [line],
            circles: [],
            polygons: [],
            textAnnotations: [],
            paperSizeMM: model.currentPaperSizeMM
        )

        model.setAutomaticMeasurements(
            lines: [line],
            circles: [],
            polygons: [],
            graph: graph
        )

        XCTAssertEqual(model.automaticLines, [line])
        XCTAssertEqual(model.snapAnchors.count, 2)
        XCTAssertNotNil(model.drawingGraph)

        model.clearAutomaticMeasurements()
        XCTAssertTrue(model.snapAnchors.isEmpty)
        XCTAssertNil(model.drawingGraph)
    }

    func testModelExposesDeclaredDimensionFromGraphAssociation() throws {
        let model = MeasurementModel()
        let line = DetectedLineSegment(
            id: 10,
            start: CGPoint(x: 0.2, y: 0.5),
            end: CGPoint(x: 0.8, y: 0.5),
            paperLengthMM: 126,
            confidence: 0.94,
            supportRatio: 0.9,
            fitRMSErrorMM: 0.15
        )
        let text = EngineeringDrawingTextAnnotation(
            id: "diameter",
            text: "Ø50 H7",
            boundingBox: CGRect(x: 0.46, y: 0.455, width: 0.08, height: 0.03),
            confidence: 0.96
        )
        let arrows = [
            EngineeringDrawingArrowAnnotation(
                id: "left",
                sourcePolygonID: 1,
                lineSourceID: 10,
                endpoint: .start,
                tip: CGPoint(x: 0.2, y: 0.5),
                direction: CGPoint(x: -1, y: 0),
                confidence: 0.9,
                residual: 0.1
            ),
            EngineeringDrawingArrowAnnotation(
                id: "right",
                sourcePolygonID: 2,
                lineSourceID: 10,
                endpoint: .end,
                tip: CGPoint(x: 0.8, y: 0.5),
                direction: CGPoint(x: 1, y: 0),
                confidence: 0.9,
                residual: 0.1
            )
        ]
        let graph = EngineeringDrawingSemanticParser().parse(
            lines: [line],
            circles: [],
            polygons: [],
            textAnnotations: [text],
            arrowAnnotations: arrows,
            paperSizeMM: model.currentPaperSizeMM
        )

        model.setAutomaticMeasurements(lines: [line], circles: [], polygons: [], graph: graph)

        let declared = try XCTUnwrap(model.declaredDimension(forLineID: 10))
        XCTAssertEqual(declared.kind, .diameter)
        XCTAssertEqual(declared.nominalValue, 50)
        XCTAssertEqual(declared.fit, "H7")
        XCTAssertEqual(model.arrowCount, 2)
        XCTAssertEqual(model.dimensionLineCount, 1)
        XCTAssertGreaterThan(model.declaredDimensionConfidence(forLineID: 10) ?? 0, 0.75)
    }
}
