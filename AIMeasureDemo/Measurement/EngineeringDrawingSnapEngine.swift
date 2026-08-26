import CoreGraphics
import Foundation

enum EngineeringDrawingSnapKind: String, Equatable, Sendable {
    case lineEndpoint
    case lineIntersection
    case circleCenter
    case polygonVertex

    var displayName: String {
        switch self {
        case .lineEndpoint: "端点"
        case .lineIntersection: "交点"
        case .circleCenter: "圆心"
        case .polygonVertex: "顶点"
        }
    }

    var selectionPriority: Int {
        switch self {
        case .lineEndpoint: 0
        case .lineIntersection: 1
        case .circleCenter: 2
        case .polygonVertex: 3
        }
    }
}

struct EngineeringDrawingSnapAnchor: Identifiable, Equatable, Sendable {
    let id: String
    let point: CGPoint
    let kind: EngineeringDrawingSnapKind
    let confidence: Double
    let primitiveIDs: [String]
}

/// Builds stable snap targets once per detection result. Geometry tests happen in
/// paper millimetres so portrait, landscape and custom paper formats behave alike.
enum EngineeringDrawingSnapEngine {
    static func anchors(
        in graph: EngineeringDrawingGraph,
        paperSizeMM: CGSize,
        mergeToleranceMM: Double = 0.8
    ) -> [EngineeringDrawingSnapAnchor] {
        guard paperSizeMM.width.isFinite,
              paperSizeMM.height.isFinite,
              paperSizeMM.width > 0,
              paperSizeMM.height > 0 else { return [] }

        var candidates: [EngineeringDrawingSnapAnchor] = []
        var linesByID: [String: NormalizedLineGeometry] = [:]

        for primitive in graph.primitives {
            switch primitive.geometry {
            case let .line(line):
                linesByID[primitive.id] = line
                candidates.append(
                    EngineeringDrawingSnapAnchor(
                        id: "endpoint:\(primitive.id):start",
                        point: line.start,
                        kind: .lineEndpoint,
                        confidence: primitive.confidence,
                        primitiveIDs: [primitive.id]
                    )
                )
                candidates.append(
                    EngineeringDrawingSnapAnchor(
                        id: "endpoint:\(primitive.id):end",
                        point: line.end,
                        kind: .lineEndpoint,
                        confidence: primitive.confidence,
                        primitiveIDs: [primitive.id]
                    )
                )
            case let .circle(circle):
                candidates.append(
                    EngineeringDrawingSnapAnchor(
                        id: "center:\(primitive.id)",
                        point: circle.center,
                        kind: .circleCenter,
                        confidence: primitive.confidence,
                        primitiveIDs: [primitive.id]
                    )
                )
            case let .polygon(polygon):
                for (index, point) in polygon.points.enumerated() {
                    candidates.append(
                        EngineeringDrawingSnapAnchor(
                            id: "vertex:\(primitive.id):\(index)",
                            point: point,
                            kind: .polygonVertex,
                            confidence: primitive.confidence,
                            primitiveIDs: [primitive.id]
                        )
                    )
                }
            }
        }

        for relation in graph.relations where relation.kind == .intersects {
            guard case let .primitive(firstID) = relation.first,
                  case let .primitive(secondID) = relation.second,
                  let first = linesByID[firstID],
                  let second = linesByID[secondID],
                  let point = finiteSegmentIntersection(
                      first,
                      second,
                      paperSizeMM: paperSizeMM
                  ) else { continue }
            candidates.append(
                EngineeringDrawingSnapAnchor(
                    id: "intersection:\(firstID):\(secondID)",
                    point: point,
                    kind: .lineIntersection,
                    confidence: relation.confidence,
                    primitiveIDs: [firstID, secondID]
                )
            )
        }

        return merge(
            candidates,
            paperSizeMM: paperSizeMM,
            toleranceMM: max(0, mergeToleranceMM)
        )
    }
}

private extension EngineeringDrawingSnapEngine {
    static func finiteSegmentIntersection(
        _ first: NormalizedLineGeometry,
        _ second: NormalizedLineGeometry,
        paperSizeMM: CGSize
    ) -> CGPoint? {
        let p = physical(first.start, paperSizeMM: paperSizeMM)
        let p2 = physical(first.end, paperSizeMM: paperSizeMM)
        let q = physical(second.start, paperSizeMM: paperSizeMM)
        let q2 = physical(second.end, paperSizeMM: paperSizeMM)
        let r = CGPoint(x: p2.x - p.x, y: p2.y - p.y)
        let s = CGPoint(x: q2.x - q.x, y: q2.y - q.y)
        let denominator = cross(r, s)
        guard abs(denominator) > 0.000_001 else { return nil }
        let qMinusP = CGPoint(x: q.x - p.x, y: q.y - p.y)
        let t = cross(qMinusP, s) / denominator
        let u = cross(qMinusP, r) / denominator
        let epsilon: CGFloat = 0.000_1
        guard t >= -epsilon, t <= 1 + epsilon,
              u >= -epsilon, u <= 1 + epsilon else { return nil }
        let intersection = CGPoint(x: p.x + t * r.x, y: p.y + t * r.y)
        return CGPoint(
            x: min(max(intersection.x / paperSizeMM.width, 0), 1),
            y: min(max(intersection.y / paperSizeMM.height, 0), 1)
        )
    }

    static func merge(
        _ candidates: [EngineeringDrawingSnapAnchor],
        paperSizeMM: CGSize,
        toleranceMM: Double
    ) -> [EngineeringDrawingSnapAnchor] {
        let ordered = candidates.sorted { lhs, rhs in
            if lhs.kind.selectionPriority != rhs.kind.selectionPriority {
                return lhs.kind.selectionPriority < rhs.kind.selectionPriority
            }
            if lhs.confidence != rhs.confidence {
                return lhs.confidence > rhs.confidence
            }
            return lhs.id < rhs.id
        }
        var result: [EngineeringDrawingSnapAnchor] = []
        for candidate in ordered {
            let candidatePhysical = physical(candidate.point, paperSizeMM: paperSizeMM)
            if let index = result.firstIndex(where: { existing in
                let existingPhysical = physical(existing.point, paperSizeMM: paperSizeMM)
                return hypot(
                    Double(candidatePhysical.x - existingPhysical.x),
                    Double(candidatePhysical.y - existingPhysical.y)
                ) <= toleranceMM
            }) {
                let existing = result[index]
                let combinedIDs = Array(Set(existing.primitiveIDs + candidate.primitiveIDs)).sorted()
                result[index] = EngineeringDrawingSnapAnchor(
                    id: existing.id,
                    point: existing.point,
                    kind: existing.kind,
                    confidence: max(existing.confidence, candidate.confidence),
                    primitiveIDs: combinedIDs
                )
            } else {
                result.append(candidate)
            }
        }
        return result
    }

    static func physical(_ point: CGPoint, paperSizeMM: CGSize) -> CGPoint {
        CGPoint(x: point.x * paperSizeMM.width, y: point.y * paperSizeMM.height)
    }

    static func cross(_ lhs: CGPoint, _ rhs: CGPoint) -> CGFloat {
        lhs.x * rhs.y - lhs.y * rhs.x
    }
}
