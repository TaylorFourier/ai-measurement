import CoreGraphics
import Foundation

/// A deliberately small semantic vocabulary. A primitive stays `unknown` until
/// the parser has positive evidence for a more specific engineering role.
enum EngineeringDrawingSemanticRole: String, CaseIterable, Equatable, Sendable {
    case objectContour
    case dimension
    case `extension`
    case center
    case hidden
    case hatch
    case border
    case table
    case arrow
    case unknown
}

enum EngineeringDrawingEvidenceSource: String, Equatable, Sendable {
    case lineDetector
    case contourDetector
    case textRecognizer
    case geometryTopology
    case dimensionText
    case arrowDetector
    case combinedInference
}

enum EngineeringDrawingRelationKind: String, CaseIterable, Equatable, Sendable {
    case connected
    case intersects
    case parallel
    case collinear
    case nearText
    case dimensionAssociation
    case arrowAssociation
}

struct NormalizedLineGeometry: Equatable, Sendable {
    let start: CGPoint
    let end: CGPoint

    var midpoint: CGPoint {
        CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
    }
}

struct NormalizedCircleGeometry: Equatable, Sendable {
    let center: CGPoint
    let radiusX: CGFloat
    let radiusY: CGFloat
    let startAngleRadians: Double
    let endAngleRadians: Double
    let isCompleteCircle: Bool
}

struct NormalizedPolygonGeometry: Equatable, Sendable {
    let points: [CGPoint]
}

enum EngineeringDrawingGeometry: Equatable, Sendable {
    case line(NormalizedLineGeometry)
    case circle(NormalizedCircleGeometry)
    case polygon(NormalizedPolygonGeometry)
}

/// A graph primitive keeps the detector's metric measurement while all geometry
/// remains in corrected-page coordinates (`0 ... 1`). `residual` is expressed in
/// millimetres for detector fits and as a normalized mismatch for inferred roles.
struct EngineeringDrawingPrimitive: Identifiable, Equatable, Sendable {
    let id: String
    let sourceID: Int
    let geometry: EngineeringDrawingGeometry
    let role: EngineeringDrawingSemanticRole
    let confidence: Double
    let source: EngineeringDrawingEvidenceSource
    let residual: Double
    let metricValue: Double?
}

/// OCR output mapped into the same corrected-page coordinate system as geometry.
struct EngineeringDrawingTextAnnotation: Identifiable, Equatable, Sendable {
    let id: String
    let text: String
    let boundingBox: CGRect
    let confidence: Double
    let source: EngineeringDrawingEvidenceSource
    let residual: Double

    init(
        id: String,
        text: String,
        boundingBox: CGRect,
        confidence: Double,
        source: EngineeringDrawingEvidenceSource = .textRecognizer,
        residual: Double = 0
    ) {
        self.id = id
        self.text = text
        self.boundingBox = boundingBox
        self.confidence = confidence
        self.source = source
        self.residual = residual
    }
}

enum EngineeringDrawingNodeReference: Equatable, Hashable, Sendable {
    case primitive(String)
    case text(String)
    case arrow(String)
}

struct EngineeringDrawingRelation: Identifiable, Equatable, Sendable {
    let id: String
    let kind: EngineeringDrawingRelationKind
    let first: EngineeringDrawingNodeReference
    let second: EngineeringDrawingNodeReference
    let confidence: Double
    let source: EngineeringDrawingEvidenceSource
    /// Zero is an exact geometric/textual match; one is the configured limit.
    let residual: Double
}

struct EngineeringDrawingGraph: Equatable, Sendable {
    let primitives: [EngineeringDrawingPrimitive]
    let textAnnotations: [EngineeringDrawingTextAnnotation]
    let arrowAnnotations: [EngineeringDrawingArrowAnnotation]
    let relations: [EngineeringDrawingRelation]

    init(
        primitives: [EngineeringDrawingPrimitive],
        textAnnotations: [EngineeringDrawingTextAnnotation],
        arrowAnnotations: [EngineeringDrawingArrowAnnotation] = [],
        relations: [EngineeringDrawingRelation]
    ) {
        self.primitives = primitives
        self.textAnnotations = textAnnotations
        self.arrowAnnotations = arrowAnnotations
        self.relations = relations
    }

    func primitive(id: String) -> EngineeringDrawingPrimitive? {
        primitives.first { $0.id == id }
    }

    func text(id: String) -> EngineeringDrawingTextAnnotation? {
        textAnnotations.first { $0.id == id }
    }

    func arrow(id: String) -> EngineeringDrawingArrowAnnotation? {
        arrowAnnotations.first { $0.id == id }
    }

    func relations(
        of kind: EngineeringDrawingRelationKind,
        involving node: EngineeringDrawingNodeReference? = nil
    ) -> [EngineeringDrawingRelation] {
        relations.filter { relation in
            guard relation.kind == kind else { return false }
            guard let node else { return true }
            return relation.first == node || relation.second == node
        }
    }
}
