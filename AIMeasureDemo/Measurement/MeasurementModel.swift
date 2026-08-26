import Combine
import CoreGraphics
import Foundation

/// Stores two manual points and automatic line measurements on a rectified page.
/// Normalized points use the UI convention: `(0, 0)` is the image's top-left and
/// `(1, 1)` is its bottom-right.
@MainActor
final class MeasurementModel: ObservableObject {
    static let paperSizeMM = CGSize(width: 210, height: 297)
    static let defaultPaperErrorMM: Double = 5

    @Published private(set) var pointA: CGPoint?
    @Published private(set) var pointB: CGPoint?
    @Published private(set) var automaticLines: [DetectedLineSegment] = []
    @Published private(set) var automaticCircles: [DetectedCircle] = []
    @Published private(set) var automaticPolygons: [DetectedPolygon] = []
    @Published private(set) var drawingGraph: EngineeringDrawingGraph?
    @Published private(set) var snapAnchors: [EngineeringDrawingSnapAnchor] = []
    @Published private(set) var currentPaperSizeMM: CGSize

    /// Denominator N in the drawing scale `1:N`.
    /// Non-finite and non-positive values are retained for UI validation but do not
    /// produce an engineering distance.
    @Published var scaleDenominator: Double

    let paperErrorMM: Double

    init(
        pointA: CGPoint? = nil,
        pointB: CGPoint? = nil,
        paperSizeMM: CGSize = CGSize(width: 210, height: 297),
        scaleDenominator: Double = 100,
        paperErrorMM: Double = 5
    ) {
        self.pointA = Self.validatedNormalized(pointA)
        self.pointB = Self.validatedNormalized(pointB)
        currentPaperSizeMM = Self.validatedPaperSize(paperSizeMM)
        self.scaleDenominator = scaleDenominator
        self.paperErrorMM = max(0, paperErrorMM.isFinite ? paperErrorMM : Self.defaultPaperErrorMM)
    }

    var hasMeasurement: Bool {
        pointA != nil && pointB != nil
    }

    var classifiedPrimitiveCount: Int {
        drawingGraph?.primitives.filter { $0.role != .unknown }.count ?? 0
    }

    var dimensionLineCount: Int {
        drawingGraph?.primitives.filter { $0.role == .dimension }.count ?? 0
    }

    var dimensionAssociationCount: Int {
        drawingGraph?.relations.filter { $0.kind == .dimensionAssociation }.count ?? 0
    }

    var arrowCount: Int {
        drawingGraph?.arrowAnnotations.count ?? 0
    }

    var canUndo: Bool {
        pointA != nil || pointB != nil
    }

    var hasValidScale: Bool {
        scaleDenominator.isFinite && scaleDenominator > 0
    }

    var paperPointA: CGPoint? {
        pointA.map(paperPoint(from:))
    }

    var paperPointB: CGPoint? {
        pointB.map(paperPoint(from:))
    }

    /// Euclidean distance on the selected sheet, in millimetres.
    var paperDistanceMM: Double? {
        guard let a = paperPointA, let b = paperPointB else { return nil }
        return hypot(Double(b.x - a.x), Double(b.y - a.y))
    }

    /// Drawing-derived real-world distance in millimetres.
    var engineeringDistanceMM: Double? {
        guard let paperDistanceMM, hasValidScale else { return nil }
        return paperDistanceMM * scaleDenominator
    }

    var engineeringDistanceMeters: Double? {
        engineeringDistanceMM.map { $0 / 1_000 }
    }

    /// The agreed ±5 mm paper error propagated through the user-entered scale.
    var engineeringErrorMM: Double? {
        guard hasValidScale else { return nil }
        return paperErrorMM * scaleDenominator
    }

    var engineeringErrorMeters: Double? {
        engineeringErrorMM.map { $0 / 1_000 }
    }

    var paperDistanceRangeMM: ClosedRange<Double>? {
        guard let paperDistanceMM else { return nil }
        return max(0, paperDistanceMM - paperErrorMM)...(paperDistanceMM + paperErrorMM)
    }

    var engineeringDistanceRangeMM: ClosedRange<Double>? {
        guard let range = paperDistanceRangeMM, hasValidScale else { return nil }
        return (range.lowerBound * scaleDenominator)...(range.upperBound * scaleDenominator)
    }

    /// Adds the next point. A third tap starts a fresh measurement at A.
    func addPoint(_ normalizedPoint: CGPoint) {
        guard let point = Self.validatedNormalized(normalizedPoint) else { return }
        if pointA == nil {
            pointA = point
        } else if pointB == nil {
            pointB = point
        } else {
            pointA = point
            pointB = nil
        }
    }

    func setPointA(_ normalizedPoint: CGPoint?) {
        pointA = Self.validatedNormalized(normalizedPoint)
    }

    func setPointB(_ normalizedPoint: CGPoint?) {
        pointB = Self.validatedNormalized(normalizedPoint)
    }

    func undo() {
        if pointB != nil {
            pointB = nil
        } else {
            pointA = nil
        }
    }

    func clear() {
        pointA = nil
        pointB = nil
    }

    func setAutomaticMeasurements(
        lines: [DetectedLineSegment],
        circles: [DetectedCircle],
        polygons: [DetectedPolygon],
        graph: EngineeringDrawingGraph? = nil
    ) {
        automaticLines = lines
        automaticCircles = circles
        automaticPolygons = polygons
        drawingGraph = graph
        snapAnchors = graph.map {
            EngineeringDrawingSnapEngine.anchors(
                in: $0,
                paperSizeMM: currentPaperSizeMM
            )
        } ?? []
    }

    func clearAutomaticMeasurements() {
        automaticLines = []
        automaticCircles = []
        automaticPolygons = []
        drawingGraph = nil
        snapAnchors = []
    }

    func semanticRole(forLineID id: Int) -> EngineeringDrawingSemanticRole {
        guard let graph = drawingGraph else { return .unknown }
        return graph.primitives.first { primitive in
            guard primitive.sourceID == id else { return false }
            if case .line = primitive.geometry { return true }
            return false
        }?.role ?? .unknown
    }

    func declaredDimension(forLineID id: Int) -> ParsedEngineeringDimensionText? {
        guard let graph = drawingGraph,
              let relation = declaredDimensionRelation(forLineID: id, in: graph) else { return nil }
        let textID: String?
        if case let .text(id) = relation.first {
            textID = id
        } else if case let .text(id) = relation.second {
            textID = id
        } else {
            textID = nil
        }
        guard let textID, let annotation = graph.text(id: textID) else { return nil }
        return EngineeringDimensionTextParser().parse(annotation.text)
    }

    func declaredDimensionConfidence(forLineID id: Int) -> Double? {
        guard let graph = drawingGraph else { return nil }
        return declaredDimensionRelation(forLineID: id, in: graph)?.confidence
    }

    private func declaredDimensionRelation(
        forLineID id: Int,
        in graph: EngineeringDrawingGraph
    ) -> EngineeringDrawingRelation? {
        guard let primitive = graph.primitives.first(where: { primitive in
                  guard primitive.sourceID == id else { return false }
                  if case .line = primitive.geometry { return true }
                  return false
              }) else { return nil }
        let node = EngineeringDrawingNodeReference.primitive(primitive.id)
        return graph.relations.first { relation in
            guard relation.kind == .dimensionAssociation else { return false }
            if relation.first == node, case .text = relation.second { return true }
            if relation.second == node, case .text = relation.first { return true }
            return false
        }
    }

    func updatePaperSize(_ size: CGSize) {
        currentPaperSizeMM = Self.validatedPaperSize(size)
        clear()
        clearAutomaticMeasurements()
    }

    /// Updates N only when it is a finite positive number.
    @discardableResult
    func updateScaleDenominator(_ value: Double) -> Bool {
        guard value.isFinite, value > 0 else { return false }
        scaleDenominator = value
        return true
    }

    static func paperPoint(from normalizedPoint: CGPoint) -> CGPoint {
        CGPoint(
            x: normalizedPoint.x * paperSizeMM.width,
            y: normalizedPoint.y * paperSizeMM.height
        )
    }

    private func paperPoint(from normalizedPoint: CGPoint) -> CGPoint {
        CGPoint(
            x: normalizedPoint.x * currentPaperSizeMM.width,
            y: normalizedPoint.y * currentPaperSizeMM.height
        )
    }

    private static func validatedPaperSize(_ size: CGSize) -> CGSize {
        guard size.width.isFinite,
              size.height.isFinite,
              size.width > 0,
              size.height > 0 else { return paperSizeMM }
        return size
    }

    private static func validatedNormalized(_ point: CGPoint?) -> CGPoint? {
        guard let point, point.x.isFinite, point.y.isFinite else { return nil }
        return CGPoint(
            x: min(max(point.x, 0), 1),
            y: min(max(point.y, 0), 1)
        )
    }
}
