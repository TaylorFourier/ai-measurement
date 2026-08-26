import CoreGraphics
import XCTest
@testable import AIMeasureDemo

final class EngineeringDrawingArrowDetectorTests: XCTestCase {
    private let paper = CGSize(width: 210, height: 297)

    func testDetectsElongatedTriangleTouchingDimensionLineEndpoint() throws {
        let arrows = EngineeringDrawingArrowDetector().detect(
            lines: [line(id: 4)],
            polygons: [arrowPolygon(id: 9)],
            paperSizeMM: paper
        )

        let arrow = try XCTUnwrap(arrows.first)
        XCTAssertEqual(arrow.lineSourceID, 4)
        XCTAssertEqual(arrow.sourcePolygonID, 9)
        XCTAssertEqual(arrow.endpoint, .start)
        XCTAssertEqual(arrow.tip.x, 0.2, accuracy: 0.000_001)
        XCTAssertGreaterThanOrEqual(arrow.confidence, 0.58)
    }

    func testDetectsArrowheadsAtBothDimensionLineEndpoints() {
        let right = DetectedPolygon(
            id: 10,
            points: [
                CGPoint(x: 0.8, y: 0.5),
                CGPoint(x: 0.785, y: 0.498),
                CGPoint(x: 0.785, y: 0.502)
            ],
            perimeterMM: 7.6,
            areaMM2: 1.9,
            confidence: 0.95
        )
        let arrows = EngineeringDrawingArrowDetector().detect(
            lines: [line(id: 4)],
            polygons: [arrowPolygon(id: 9), right],
            paperSizeMM: paper
        )

        XCTAssertEqual(Set(arrows.map(\.endpoint)), Set([.start, .end]))
    }

    func testRejectsTriangleAwayFromLineEndpoint() {
        let polygon = DetectedPolygon(
            id: 1,
            points: [
                CGPoint(x: 0.4, y: 0.5),
                CGPoint(x: 0.415, y: 0.498),
                CGPoint(x: 0.415, y: 0.502)
            ],
            perimeterMM: 8,
            areaMM2: 2,
            confidence: 0.95
        )
        XCTAssertTrue(
            EngineeringDrawingArrowDetector().detect(
                lines: [line(id: 2)],
                polygons: [polygon],
                paperSizeMM: paper
            ).isEmpty
        )
    }

    func testRejectsBroadOrdinaryTriangleEvenAtEndpoint() {
        let polygon = DetectedPolygon(
            id: 2,
            points: [
                CGPoint(x: 0.2, y: 0.5),
                CGPoint(x: 0.23, y: 0.48),
                CGPoint(x: 0.23, y: 0.52)
            ],
            perimeterMM: 25,
            areaMM2: 20,
            confidence: 0.95
        )
        XCTAssertTrue(
            EngineeringDrawingArrowDetector().detect(
                lines: [line(id: 2)],
                polygons: [polygon],
                paperSizeMM: paper
            ).isEmpty
        )
    }

    func testOutputIsStableAcrossInputOrder() {
        let firstLine = line(id: 4)
        let secondLine = DetectedLineSegment(
            id: 8,
            start: CGPoint(x: 0.8, y: 0.5),
            end: CGPoint(x: 0.2, y: 0.5),
            paperLengthMM: 126,
            confidence: 0.6,
            supportRatio: 0.8,
            fitRMSErrorMM: 0.2
        )
        let detector = EngineeringDrawingArrowDetector()
        XCTAssertEqual(
            detector.detect(lines: [firstLine, secondLine], polygons: [arrowPolygon(id: 9)], paperSizeMM: paper),
            detector.detect(lines: [secondLine, firstLine], polygons: [arrowPolygon(id: 9)], paperSizeMM: paper)
        )
    }

    func testDetectsOpenArrowheadsFromShortContourStrokes() {
        let strokes = [
            stroke("ls-top", 0.2, 0.5, 0.22, 0.49),
            stroke("ls-bottom", 0.2, 0.5, 0.22, 0.51),
            stroke("rs-top", 0.8, 0.5, 0.78, 0.49),
            stroke("rs-bottom", 0.8, 0.5, 0.78, 0.51)
        ]
        let arrows = EngineeringDrawingArrowDetector().detect(
            lines: [line(id: 4)],
            polygons: [],
            strokes: strokes,
            paperSizeMM: paper
        )

        XCTAssertEqual(arrows.count, 2)
        XCTAssertEqual(Set(arrows.map(\.endpoint)), Set([.start, .end]))
        XCTAssertTrue(arrows.allSatisfy { $0.kind == .openArrow })
        XCTAssertTrue(arrows.allSatisfy { $0.supportingStrokeIDs.count == 2 })
    }

    func testReconstructsFilledTrianglesWhenRasterLineStopsAtTheirBases() {
        let baseToBaseLine = DetectedLineSegment(
            id: 14,
            start: CGPoint(x: 0.225, y: 0.5),
            end: CGPoint(x: 0.775, y: 0.5),
            paperLengthMM: 115.5,
            confidence: 0.92,
            supportRatio: 0.9,
            fitRMSErrorMM: 0.2
        )
        let strokes = [
            stroke("left-upper", 0.225, 0.496, 0.2, 0.5),
            stroke("left-lower", 0.225, 0.504, 0.2, 0.5),
            stroke("right-upper", 0.775, 0.496, 0.8, 0.5),
            stroke("right-lower", 0.775, 0.504, 0.8, 0.5)
        ]

        let arrows = EngineeringDrawingArrowDetector().detect(
            lines: [baseToBaseLine],
            polygons: [],
            strokes: strokes,
            paperSizeMM: paper
        )

        XCTAssertEqual(arrows.count, 2)
        XCTAssertEqual(Set(arrows.map(\.endpoint)), Set([.start, .end]))
        XCTAssertTrue(arrows.allSatisfy { $0.kind == .closedTriangle })
    }

    func testDetectsPairedSlashTerminatorsAndRejectsPerpendicularExtension() {
        func normalized(_ xMM: CGFloat, _ yMM: CGFloat) -> CGPoint {
            CGPoint(x: xMM / paper.width, y: yMM / paper.height)
        }
        let left = CGPoint(x: paper.width * 0.2, y: paper.height * 0.5)
        let right = CGPoint(x: paper.width * 0.8, y: paper.height * 0.5)
        let strokes = [
            EngineeringDrawingStrokeEvidence(
                id: "left-slash",
                start: normalized(left.x - 2, left.y - 2),
                end: normalized(left.x + 2, left.y + 2),
                confidence: 0.9
            ),
            EngineeringDrawingStrokeEvidence(
                id: "right-slash",
                start: normalized(right.x - 2, right.y - 2),
                end: normalized(right.x + 2, right.y + 2),
                confidence: 0.9
            ),
            EngineeringDrawingStrokeEvidence(
                id: "perpendicular-extension",
                start: normalized(left.x, left.y - 4),
                end: normalized(left.x, left.y + 4),
                confidence: 0.95
            )
        ]

        let arrows = EngineeringDrawingArrowDetector().detect(
            lines: [line(id: 4)],
            polygons: [],
            strokes: strokes,
            paperSizeMM: paper
        )

        XCTAssertEqual(arrows.count, 2)
        XCTAssertTrue(arrows.allSatisfy { $0.kind == .slash })
        XCTAssertFalse(arrows.flatMap(\.supportingStrokeIDs).contains("perpendicular-extension"))
    }

    func testCanonicalEndpointIdentityIsStableWhenHostLineIsReversed() {
        let forward = line(id: 4)
        let reversed = DetectedLineSegment(
            id: 4,
            start: forward.end,
            end: forward.start,
            paperLengthMM: forward.paperLengthMM,
            confidence: forward.confidence,
            supportRatio: forward.supportRatio,
            fitRMSErrorMM: forward.fitRMSErrorMM
        )
        let detector = EngineeringDrawingArrowDetector()
        XCTAssertEqual(
            detector.detect(lines: [forward], polygons: [arrowPolygon(id: 9)], paperSizeMM: paper),
            detector.detect(lines: [reversed], polygons: [arrowPolygon(id: 9)], paperSizeMM: paper)
        )
    }

    func testRejectsTriangleWhoseTipPointsIntoTheWrongDirection() {
        let inverted = DetectedPolygon(
            id: 12,
            points: [
                CGPoint(x: 0.215, y: 0.5),
                CGPoint(x: 0.2, y: 0.498),
                CGPoint(x: 0.2, y: 0.502)
            ],
            perimeterMM: 7.6,
            areaMM2: 1.9,
            confidence: 0.95
        )
        XCTAssertTrue(
            EngineeringDrawingArrowDetector().detect(
                lines: [line(id: 4)],
                polygons: [inverted],
                paperSizeMM: paper
            ).isEmpty
        )
    }

    private func line(id: Int) -> DetectedLineSegment {
        DetectedLineSegment(
            id: id,
            start: CGPoint(x: 0.2, y: 0.5),
            end: CGPoint(x: 0.8, y: 0.5),
            paperLengthMM: 126,
            confidence: 0.94,
            supportRatio: 0.9,
            fitRMSErrorMM: 0.15
        )
    }

    private func arrowPolygon(id: Int) -> DetectedPolygon {
        DetectedPolygon(
            id: id,
            points: [
                CGPoint(x: 0.2, y: 0.5),
                CGPoint(x: 0.215, y: 0.498),
                CGPoint(x: 0.215, y: 0.502)
            ],
            perimeterMM: 7.6,
            areaMM2: 1.9,
            confidence: 0.95
        )
    }

    private func stroke(
        _ id: String,
        _ startX: CGFloat,
        _ startY: CGFloat,
        _ endX: CGFloat,
        _ endY: CGFloat
    ) -> EngineeringDrawingStrokeEvidence {
        EngineeringDrawingStrokeEvidence(
            id: id,
            start: CGPoint(x: startX, y: startY),
            end: CGPoint(x: endX, y: endY),
            confidence: 0.9
        )
    }
}
