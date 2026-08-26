import CoreGraphics
import XCTest
@testable import AIMeasureDemo

final class EngineeringDrawingSnapEngineTests: XCTestCase {
    func testBuildsEndpointsFiniteIntersectionCircleCenterAndPolygonVertices() {
        let graph = EngineeringDrawingGraph(
            primitives: [
                primitive(id: "line:0", geometry: .line(.init(
                    start: CGPoint(x: 0.1, y: 0.5),
                    end: CGPoint(x: 0.9, y: 0.5)
                ))),
                primitive(id: "line:1", geometry: .line(.init(
                    start: CGPoint(x: 0.5, y: 0.1),
                    end: CGPoint(x: 0.5, y: 0.9)
                ))),
                primitive(id: "circle:0", geometry: .circle(.init(
                    center: CGPoint(x: 0.75, y: 0.25),
                    radiusX: 0.1,
                    radiusY: 0.1,
                    startAngleRadians: 0,
                    endAngleRadians: .pi * 2,
                    isCompleteCircle: true
                ))),
                primitive(id: "polygon:0", geometry: .polygon(.init(points: [
                    CGPoint(x: 0.1, y: 0.1),
                    CGPoint(x: 0.2, y: 0.1),
                    CGPoint(x: 0.15, y: 0.2)
                ])))
            ],
            textAnnotations: [],
            relations: [
                EngineeringDrawingRelation(
                    id: "intersection",
                    kind: .intersects,
                    first: .primitive("line:0"),
                    second: .primitive("line:1"),
                    confidence: 0.9,
                    source: .geometryTopology,
                    residual: 0
                )
            ]
        )

        let anchors = EngineeringDrawingSnapEngine.anchors(
            in: graph,
            paperSizeMM: CGSize(width: 210, height: 297)
        )

        XCTAssertEqual(anchors.filter { $0.kind == .lineEndpoint }.count, 4)
        XCTAssertEqual(anchors.filter { $0.kind == .lineIntersection }.count, 1)
        XCTAssertEqual(anchors.filter { $0.kind == .circleCenter }.count, 1)
        XCTAssertEqual(anchors.filter { $0.kind == .polygonVertex }.count, 3)
        let intersection = try? XCTUnwrap(anchors.first { $0.kind == .lineIntersection })
        XCTAssertEqual(intersection?.point.x ?? .nan, 0.5, accuracy: 0.000_001)
        XCTAssertEqual(intersection?.point.y ?? .nan, 0.5, accuracy: 0.000_001)
    }

    func testDoesNotCreateIntersectionForInfiniteExtensionsOnly() {
        let graph = EngineeringDrawingGraph(
            primitives: [
                primitive(id: "line:0", geometry: .line(.init(
                    start: CGPoint(x: 0.1, y: 0.2),
                    end: CGPoint(x: 0.2, y: 0.2)
                ))),
                primitive(id: "line:1", geometry: .line(.init(
                    start: CGPoint(x: 0.8, y: 0.1),
                    end: CGPoint(x: 0.8, y: 0.3)
                )))
            ],
            textAnnotations: [],
            relations: [
                .init(
                    id: "incorrect-upstream-relation",
                    kind: .intersects,
                    first: .primitive("line:0"),
                    second: .primitive("line:1"),
                    confidence: 1,
                    source: .geometryTopology,
                    residual: 0
                )
            ]
        )

        let anchors = EngineeringDrawingSnapEngine.anchors(
            in: graph,
            paperSizeMM: CGSize(width: 210, height: 297)
        )
        XCTAssertFalse(anchors.contains { $0.kind == .lineIntersection })
    }

    func testCanvasSelectionUsesDisplayPointThresholdAndEndpointTieBreak() {
        let imageRect = CGRect(x: 20, y: 40, width: 420, height: 594)
        let endpoint = EngineeringDrawingSnapAnchor(
            id: "endpoint",
            point: CGPoint(x: 0.5, y: 0.5),
            kind: .lineEndpoint,
            confidence: 0.8,
            primitiveIDs: ["line:0"]
        )
        let center = EngineeringDrawingSnapAnchor(
            id: "center",
            point: CGPoint(x: 0.505, y: 0.5),
            kind: .circleCenter,
            confidence: 1,
            primitiveIDs: ["circle:0"]
        )
        let touch = CGPoint(x: imageRect.midX + 2, y: imageRect.midY)

        XCTAssertEqual(
            MeasurementCanvas.closestSnapAnchor(
                to: touch,
                candidates: [center, endpoint],
                imageRect: imageRect
            )?.id,
            "endpoint"
        )
        XCTAssertNil(
            MeasurementCanvas.closestSnapAnchor(
                to: CGPoint(x: imageRect.midX + 30, y: imageRect.midY),
                candidates: [endpoint],
                imageRect: imageRect
            )
        )
    }

    func testCanvasSelectionIsIndependentOfCandidateOrder() {
        let imageRect = CGRect(x: 0, y: 0, width: 1_000, height: 1_000)
        let touch = CGPoint(x: 500, y: 500)
        let center = EngineeringDrawingSnapAnchor(
            id: "center",
            point: CGPoint(x: 0.5, y: 0.5),
            kind: .circleCenter,
            confidence: 0.95,
            primitiveIDs: ["circle:0"]
        )
        let intersection = EngineeringDrawingSnapAnchor(
            id: "intersection",
            point: CGPoint(x: 0.502, y: 0.5),
            kind: .lineIntersection,
            confidence: 0.8,
            primitiveIDs: ["line:0", "line:1"]
        )
        let endpoint = EngineeringDrawingSnapAnchor(
            id: "endpoint",
            point: CGPoint(x: 0.504, y: 0.5),
            kind: .lineEndpoint,
            confidence: 0.9,
            primitiveIDs: ["line:2"]
        )
        let orders = [
            [center, intersection, endpoint],
            [endpoint, center, intersection],
            [intersection, endpoint, center]
        ]

        for candidates in orders {
            XCTAssertEqual(
                MeasurementCanvas.closestSnapAnchor(
                    to: touch,
                    candidates: candidates,
                    imageRect: imageRect
                )?.id,
                "intersection"
            )
        }
    }

    private func primitive(
        id: String,
        geometry: EngineeringDrawingGeometry
    ) -> EngineeringDrawingPrimitive {
        EngineeringDrawingPrimitive(
            id: id,
            sourceID: 0,
            geometry: geometry,
            role: .objectContour,
            confidence: 0.9,
            source: .lineDetector,
            residual: 0,
            metricValue: nil
        )
    }
}
