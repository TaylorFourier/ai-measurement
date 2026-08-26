import CoreGraphics
import XCTest
@testable import AIMeasureDemo

final class EngineeringDrawingSemanticParserTests: XCTestCase {
    private let paperSize = CGSize(width: 210, height: 297)

    func testDimensionTextAndTwoExtensionLinesProduceConservativeAssociation() {
        let dimension = line(id: 10, start: point(0.2, 0.5), end: point(0.8, 0.5))
        let leftExtension = line(id: 11, start: point(0.2, 0.43), end: point(0.2, 0.57))
        let rightExtension = line(id: 12, start: point(0.8, 0.43), end: point(0.8, 0.57))
        let label = EngineeringDrawingTextAnnotation(
            id: "dimension-100",
            text: "100 ±0.1",
            boundingBox: CGRect(x: 0.46, y: 0.455, width: 0.08, height: 0.03),
            confidence: 0.96
        )

        let graph = EngineeringDrawingSemanticParser().parse(
            lines: [dimension, leftExtension, rightExtension],
            circles: [],
            polygons: [],
            textAnnotations: [label],
            paperSizeMM: paperSize
        )

        XCTAssertEqual(graph.primitive(id: "line:10")?.role, .dimension)
        XCTAssertEqual(graph.primitive(id: "line:11")?.role, .extension)
        XCTAssertEqual(graph.primitive(id: "line:12")?.role, .extension)
        XCTAssertTrue(
            graph.relations.contains {
                $0.kind == .dimensionAssociation
                    && $0.first == .primitive("line:10")
                    && $0.second == .text("dimension-100")
            }
        )
        XCTAssertEqual(
            graph.relations.filter { $0.kind == .dimensionAssociation }.count,
            3
        )
    }

    func testDimensionTextAndTwoArrowheadsProduceDimensionWithoutExtensionLines() {
        let dimension = line(id: 10, start: point(0.2, 0.5), end: point(0.8, 0.5))
        let label = EngineeringDrawingTextAnnotation(
            id: "diameter-50",
            text: "Ø50 H7",
            boundingBox: CGRect(x: 0.46, y: 0.455, width: 0.08, height: 0.03),
            confidence: 0.96
        )
        let arrows = [
            EngineeringDrawingArrowAnnotation(
                id: "arrow:left",
                sourcePolygonID: 21,
                lineSourceID: 10,
                endpoint: .start,
                tip: point(0.2, 0.5),
                direction: point(-1, 0),
                confidence: 0.91,
                residual: 0.08
            ),
            EngineeringDrawingArrowAnnotation(
                id: "arrow:right",
                sourcePolygonID: 22,
                lineSourceID: 10,
                endpoint: .end,
                tip: point(0.8, 0.5),
                direction: point(1, 0),
                confidence: 0.9,
                residual: 0.1
            )
        ]

        let graph = EngineeringDrawingSemanticParser().parse(
            lines: [dimension],
            circles: [],
            polygons: [],
            textAnnotations: [label],
            arrowAnnotations: arrows,
            paperSizeMM: paperSize
        )

        XCTAssertEqual(graph.primitive(id: "line:10")?.role, .dimension)
        XCTAssertEqual(graph.arrowAnnotations, arrows)
        XCTAssertEqual(graph.relations.filter { $0.kind == .arrowAssociation }.count, 2)
        XCTAssertEqual(graph.relations.filter { $0.kind == .dimensionAssociation }.count, 1)
    }

    func testSingleArrowheadDoesNotClassifyAnOrdinaryNumberedLineAsDimension() {
        let candidate = line(id: 10, start: point(0.2, 0.5), end: point(0.8, 0.5))
        let label = EngineeringDrawingTextAnnotation(
            id: "number",
            text: "50",
            boundingBox: CGRect(x: 0.46, y: 0.455, width: 0.08, height: 0.03),
            confidence: 0.96
        )
        let arrow = EngineeringDrawingArrowAnnotation(
            id: "arrow:left",
            sourcePolygonID: 21,
            lineSourceID: 10,
            endpoint: .start,
            tip: point(0.2, 0.5),
            direction: point(-1, 0),
            confidence: 0.91,
            residual: 0.08
        )

        let graph = EngineeringDrawingSemanticParser().parse(
            lines: [candidate],
            circles: [],
            polygons: [],
            textAnnotations: [label],
            arrowAnnotations: [arrow],
            paperSizeMM: paperSize
        )

        XCTAssertEqual(graph.primitive(id: "line:10")?.role, .unknown)
        XCTAssertTrue(graph.arrowAnnotations.isEmpty)
        XCTAssertTrue(graph.relations.filter { $0.kind == .arrowAssociation }.isEmpty)
    }

    func testLowConfidenceDiameterOCRCorrectionWeakensDimensionRelation() throws {
        let dimension = line(id: 10, start: point(0.2, 0.5), end: point(0.8, 0.5))
        let label = EngineeringDrawingTextAnnotation(
            id: "ocr-diameter",
            text: "O50",
            boundingBox: CGRect(x: 0.46, y: 0.455, width: 0.08, height: 0.03),
            confidence: 0.96
        )
        let arrows = [
            EngineeringDrawingArrowAnnotation(
                id: "left", sourcePolygonID: 1, lineSourceID: 10, endpoint: .start,
                tip: point(0.2, 0.5), direction: point(-1, 0), confidence: 0.9, residual: 0.1
            ),
            EngineeringDrawingArrowAnnotation(
                id: "right", sourcePolygonID: 2, lineSourceID: 10, endpoint: .end,
                tip: point(0.8, 0.5), direction: point(1, 0), confidence: 0.9, residual: 0.1
            )
        ]
        let graph = EngineeringDrawingSemanticParser().parse(
            lines: [dimension], circles: [], polygons: [], textAnnotations: [label],
            arrowAnnotations: arrows, paperSizeMM: paperSize
        )

        let relation = try XCTUnwrap(graph.relations.first {
            $0.kind == .dimensionAssociation && ($0.first == .text("ocr-diameter") || $0.second == .text("ocr-diameter"))
        })
        XCTAssertLessThan(relation.confidence, 0.75)
        XCTAssertEqual(graph.arrowAnnotations.count, 2)
    }

    func testSharedEndpointAndProperCrossingHaveDistinctTopologyRelations() {
        let horizontal = line(id: 1, start: point(0.1, 0.5), end: point(0.9, 0.5))
        let sharedEndpoint = line(id: 2, start: point(0.9, 0.5), end: point(0.9, 0.8))
        let crossing = line(id: 3, start: point(0.5, 0.2), end: point(0.5, 0.8))

        let graph = EngineeringDrawingSemanticParser().parse(
            lines: [horizontal, sharedEndpoint, crossing],
            circles: [],
            polygons: [],
            textAnnotations: [],
            paperSizeMM: paperSize
        )

        XCTAssertTrue(
            graph.relations.contains {
                $0.kind == .connected
                    && Set([$0.first, $0.second])
                        == Set([.primitive("line:1"), .primitive("line:2")])
            }
        )
        XCTAssertTrue(
            graph.relations.contains {
                $0.kind == .intersects
                    && Set([$0.first, $0.second])
                        == Set([.primitive("line:1"), .primitive("line:3")])
            }
        )
        XCTAssertFalse(
            graph.relations.contains {
                $0.kind == .intersects
                    && Set([$0.first, $0.second])
                        == Set([.primitive("line:1"), .primitive("line:2")])
            },
            "共端点应记录为 connected，而不是内部相交。"
        )
    }

    func testIsolatedLineAndNonDimensionTextRemainUnknown() {
        let isolated = line(id: 7, start: point(0.12, 0.32), end: point(0.88, 0.32))
        let title = EngineeringDrawingTextAnnotation(
            id: "sheet-size",
            text: "A4",
            boundingBox: CGRect(x: 0.45, y: 0.29, width: 0.1, height: 0.03),
            confidence: 0.99
        )

        let graph = EngineeringDrawingSemanticParser().parse(
            lines: [isolated],
            circles: [],
            polygons: [],
            textAnnotations: [title],
            paperSizeMM: paperSize
        )

        XCTAssertEqual(graph.primitive(id: "line:7")?.role, .unknown)
        XCTAssertFalse(graph.relations.contains { $0.kind == .dimensionAssociation })
    }

    func testParsingIsDeterministicAcrossInputOrderingAndPolygonDirection() {
        let lines = [
            line(id: 30, start: point(0.2, 0.2), end: point(0.8, 0.2)),
            line(id: 20, start: point(0.2, 0.2), end: point(0.2, 0.7)),
            line(id: 10, start: point(0.2, 0.7), end: point(0.8, 0.7))
        ]
        let polygonPoints = [
            point(0.3, 0.3), point(0.7, 0.3), point(0.7, 0.6), point(0.3, 0.6)
        ]
        let firstPolygon = polygon(id: 4, points: polygonPoints)
        let reversedPolygon = polygon(id: 4, points: Array(polygonPoints.reversed()))
        let texts = [
            EngineeringDrawingTextAnnotation(
                id: "note-b",
                text: "NOTE",
                boundingBox: CGRect(x: 0.75, y: 0.8, width: 0.1, height: 0.03),
                confidence: 0.8
            ),
            EngineeringDrawingTextAnnotation(
                id: "note-a",
                text: "VIEW",
                boundingBox: CGRect(x: 0.1, y: 0.8, width: 0.1, height: 0.03),
                confidence: 0.8
            )
        ]
        let parser = EngineeringDrawingSemanticParser()

        let first = parser.parse(
            lines: lines,
            circles: [],
            polygons: [firstPolygon],
            textAnnotations: texts,
            paperSizeMM: paperSize
        )
        let second = parser.parse(
            lines: Array(lines.reversed()),
            circles: [],
            polygons: [reversedPolygon],
            textAnnotations: Array(texts.reversed()),
            paperSizeMM: paperSize
        )

        XCTAssertEqual(first, second)
    }

    private func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        CGPoint(x: x, y: y)
    }

    private func line(id: Int, start: CGPoint, end: CGPoint) -> DetectedLineSegment {
        DetectedLineSegment(
            id: id,
            start: start,
            end: end,
            paperLengthMM: hypot(
                Double((end.x - start.x) * paperSize.width),
                Double((end.y - start.y) * paperSize.height)
            ),
            confidence: 0.94,
            supportRatio: 0.9,
            fitRMSErrorMM: 0.15
        )
    }

    private func polygon(id: Int, points: [CGPoint]) -> DetectedPolygon {
        DetectedPolygon(
            id: id,
            points: points,
            perimeterMM: 300,
            areaMM2: 4_000,
            confidence: 0.92
        )
    }
}
