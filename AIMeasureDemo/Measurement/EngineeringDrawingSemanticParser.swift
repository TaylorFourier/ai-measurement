import CoreGraphics
import Foundation

struct EngineeringDrawingSemanticParser: Sendable {
    struct Configuration: Equatable, Sendable {
        var endpointTolerance: CGFloat = 0.012
        var intersectionEndpointExclusion: CGFloat = 0.004
        var collinearOffsetTolerance: CGFloat = 0.007
        var parallelAngleToleranceDegrees: Double = 4
        var perpendicularAngleToleranceDegrees: Double = 12
        var textProximity: CGFloat = 0.045
        var dimensionEndpointTolerance: CGFloat = 0.022
        var minimumDimensionLength: CGFloat = 0.06
        var minimumContourConfidence = 0.72
        var minimumTextConfidence = 0.55
        var minimumDimensionExtensionCount = 2

        static let `default` = Configuration()
    }

    struct LineRecord: Sendable {
        let id: String
        let source: DetectedLineSegment
        let geometry: NormalizedLineGeometry
    }

    struct RoleEvidence: Sendable {
        var role: EngineeringDrawingSemanticRole = .unknown
        var confidence: Double = 0.5
        var source: EngineeringDrawingEvidenceSource = .geometryTopology
        var residual: Double = 1
    }

    struct PendingRelation: Sendable {
        let kind: EngineeringDrawingRelationKind
        let first: EngineeringDrawingNodeReference
        let second: EngineeringDrawingNodeReference
        let confidence: Double
        let source: EngineeringDrawingEvidenceSource
        let residual: Double
    }

    private let configuration: Configuration

    init(configuration: Configuration = .default) {
        self.configuration = configuration
    }

    func parse(
        lines: [DetectedLineSegment],
        circles: [DetectedCircle],
        polygons: [DetectedPolygon],
        textAnnotations: [EngineeringDrawingTextAnnotation],
        arrowAnnotations: [EngineeringDrawingArrowAnnotation] = [],
        paperSizeMM: CGSize = CGSize(width: 1, height: 1)
    ) -> EngineeringDrawingGraph {
        let safePaperSize = CGSize(
            width: paperSizeMM.width.isFinite && paperSizeMM.width > 0 ? paperSizeMM.width : 1,
            height: paperSizeMM.height.isFinite && paperSizeMM.height > 0 ? paperSizeMM.height : 1
        )
        let normalizedTexts = normalize(textAnnotations)
        let normalizedArrows = arrowAnnotations.sorted { $0.id < $1.id }
        let lineRecords = normalize(lines)
        var roleEvidence = Dictionary(
            uniqueKeysWithValues: lineRecords.map { record in
                (
                    record.id,
                    RoleEvidence(
                        role: .unknown,
                        confidence: clamp(record.source.confidence),
                        source: .lineDetector,
                        residual: finiteOr(record.source.fitRMSErrorMM, fallback: 1)
                    )
                )
            }
        )
        var pendingRelations: [PendingRelation] = []

        let topology = inferLineTopology(
            lineRecords,
            paperSizeMM: safePaperSize,
            relations: &pendingRelations
        )
        inferDimensions(
            lineRecords,
            texts: normalizedTexts,
            arrows: normalizedArrows,
            paperSizeMM: safePaperSize,
            roles: &roleEvidence,
            relations: &pendingRelations
        )
        inferClosedContours(
            lineRecords,
            adjacency: topology.adjacency,
            endpointNeighbors: topology.endpointNeighbors,
            paperSizeMM: safePaperSize,
            roles: &roleEvidence
        )
        inferTextProximity(
            lineRecords,
            circles: circles,
            polygons: polygons,
            texts: normalizedTexts,
            paperSizeMM: safePaperSize,
            relations: &pendingRelations
        )

        let confirmedArrowIDs = Set(pendingRelations.compactMap { relation -> String? in
            guard relation.kind == .arrowAssociation else { return nil }
            if case let .arrow(id) = relation.first { return id }
            if case let .arrow(id) = relation.second { return id }
            return nil
        })
        let confirmedArrows = normalizedArrows.filter { confirmedArrowIDs.contains($0.id) }
        let arrowPolygonIDs = Set(confirmedArrows.map(\.sourcePolygonID).filter { $0 >= 0 })

        var primitives = lineRecords.map { record in
            let evidence = roleEvidence[record.id] ?? RoleEvidence()
            return EngineeringDrawingPrimitive(
                id: record.id,
                sourceID: record.source.id,
                geometry: .line(record.geometry),
                role: evidence.role,
                confidence: clamp(evidence.confidence),
                source: evidence.source,
                residual: max(0, finiteOr(evidence.residual, fallback: 1)),
                metricValue: finiteOptional(record.source.paperLengthMM)
            )
        }
        primitives.append(contentsOf: normalize(circles).map { id, circle, geometry in
            let isContour = circle.confidence >= configuration.minimumContourConfidence
                && circle.angularCoverage >= 0.55
            return EngineeringDrawingPrimitive(
                id: id,
                sourceID: circle.id,
                geometry: .circle(geometry),
                role: isContour ? .objectContour : .unknown,
                confidence: clamp(circle.confidence),
                source: isContour ? .geometryTopology : .contourDetector,
                residual: max(0, finiteOr(circle.fitRMSErrorMM, fallback: 1)),
                metricValue: finiteOptional(circle.diameterMM)
            )
        })
        primitives.append(contentsOf: normalize(polygons).map { id, polygon, geometry in
            let bounds = boundingBox(of: geometry.points)
            let isBorder = polygon.confidence >= configuration.minimumContourConfidence
                && bounds.minX <= 0.04 && bounds.minY <= 0.04
                && bounds.maxX >= 0.96 && bounds.maxY >= 0.96
            let isContour = polygon.confidence >= configuration.minimumContourConfidence
                && geometry.points.count >= 3
                && polygon.areaMM2 > 0
            let isArrow = arrowPolygonIDs.contains(polygon.id)
            return EngineeringDrawingPrimitive(
                id: id,
                sourceID: polygon.id,
                geometry: .polygon(geometry),
                role: isArrow ? .arrow : (isBorder ? .border : (isContour ? .objectContour : .unknown)),
                confidence: clamp(polygon.confidence),
                source: isArrow ? .arrowDetector : ((isBorder || isContour) ? .geometryTopology : .contourDetector),
                residual: 0,
                metricValue: finiteOptional(polygon.perimeterMM)
            )
        })
        primitives.sort { primitiveSortKey($0) < primitiveSortKey($1) }

        let relations = stableRelations(pendingRelations)
        return EngineeringDrawingGraph(
            primitives: primitives,
            textAnnotations: normalizedTexts,
            arrowAnnotations: confirmedArrows,
            relations: relations
        )
    }
}

private extension EngineeringDrawingSemanticParser {
    typealias EndpointNeighbors = [String: (start: Set<String>, end: Set<String>)]

    func normalize(_ lines: [DetectedLineSegment]) -> [LineRecord] {
        let sorted = lines.map { line -> (DetectedLineSegment, NormalizedLineGeometry) in
            let first = normalized(line.start)
            let second = normalized(line.end)
            let geometry = pointSortKey(first) <= pointSortKey(second)
                ? NormalizedLineGeometry(start: first, end: second)
                : NormalizedLineGeometry(start: second, end: first)
            return (line, geometry)
        }.sorted { lhs, rhs in
            let lhsKey = (
                lhs.0.id,
                Double(lhs.1.start.x),
                Double(lhs.1.start.y),
                Double(lhs.1.end.x),
                Double(lhs.1.end.y)
            )
            let rhsKey = (
                rhs.0.id,
                Double(rhs.1.start.x),
                Double(rhs.1.start.y),
                Double(rhs.1.end.x),
                Double(rhs.1.end.y)
            )
            return lhsKey < rhsKey
        }
        return uniquelyIdentified(sorted, prefix: "line") { item, id in
            LineRecord(id: id, source: item.0, geometry: item.1)
        }
    }

    func normalize(
        _ circles: [DetectedCircle]
    ) -> [(String, DetectedCircle, NormalizedCircleGeometry)] {
        let sorted = circles.map { circle -> (DetectedCircle, NormalizedCircleGeometry) in
            (
                circle,
                NormalizedCircleGeometry(
                    center: normalized(circle.center),
                    radiusX: normalizedMagnitude(circle.radiusX),
                    radiusY: normalizedMagnitude(circle.radiusY),
                    startAngleRadians: finiteOr(circle.startAngleRadians, fallback: 0),
                    endAngleRadians: finiteOr(circle.endAngleRadians, fallback: .pi * 2),
                    isCompleteCircle: circle.isCompleteCircle
                )
            )
        }.sorted { lhs, rhs in
            let lhsKey = (
                lhs.0.id,
                Double(lhs.1.center.x),
                Double(lhs.1.center.y),
                Double(lhs.1.radiusX)
            )
            let rhsKey = (
                rhs.0.id,
                Double(rhs.1.center.x),
                Double(rhs.1.center.y),
                Double(rhs.1.radiusX)
            )
            return lhsKey < rhsKey
        }
        return uniquelyIdentified(sorted, prefix: "circle") { item, id in
            (id, item.0, item.1)
        }
    }

    func normalize(
        _ polygons: [DetectedPolygon]
    ) -> [(String, DetectedPolygon, NormalizedPolygonGeometry)] {
        let sorted = polygons.map { polygon -> (DetectedPolygon, NormalizedPolygonGeometry) in
            let points = canonicalPolygon(polygon.points.map(normalized))
            return (polygon, NormalizedPolygonGeometry(points: points))
        }.sorted { lhs, rhs in
            let lhsFirst = lhs.1.points.first ?? .zero
            let rhsFirst = rhs.1.points.first ?? .zero
            return (lhs.0.id, Double(lhsFirst.x), Double(lhsFirst.y), lhs.1.points.count)
                < (rhs.0.id, Double(rhsFirst.x), Double(rhsFirst.y), rhs.1.points.count)
        }
        return uniquelyIdentified(sorted, prefix: "polygon") { item, id in
            (id, item.0, item.1)
        }
    }

    func normalize(
        _ texts: [EngineeringDrawingTextAnnotation]
    ) -> [EngineeringDrawingTextAnnotation] {
        let sorted = texts.map { annotation in
            let rect = normalized(annotation.boundingBox)
            return EngineeringDrawingTextAnnotation(
                id: annotation.id,
                text: annotation.text.trimmingCharacters(in: .whitespacesAndNewlines),
                boundingBox: rect,
                confidence: clamp(annotation.confidence),
                source: annotation.source,
                residual: max(0, finiteOr(annotation.residual, fallback: 1))
            )
        }.sorted { lhs, rhs in
            (lhs.id, lhs.text, rectSortKey(lhs.boundingBox))
                < (rhs.id, rhs.text, rectSortKey(rhs.boundingBox))
        }
        var occurrences: [String: Int] = [:]
        return sorted.map { annotation in
            let occurrence = occurrences[annotation.id, default: 0]
            occurrences[annotation.id] = occurrence + 1
            guard occurrence > 0 else { return annotation }
            return EngineeringDrawingTextAnnotation(
                id: "\(annotation.id):\(occurrence)",
                text: annotation.text,
                boundingBox: annotation.boundingBox,
                confidence: annotation.confidence,
                source: annotation.source,
                residual: annotation.residual
            )
        }
    }

    func uniquelyIdentified<Input, Output>(
        _ values: [Input],
        prefix: String,
        sourceID: (Input) -> Int,
        transform: (Input, String) -> Output
    ) -> [Output] {
        var occurrences: [Int: Int] = [:]
        return values.map { value in
            let originalID = sourceID(value)
            let occurrence = occurrences[originalID, default: 0]
            occurrences[originalID] = occurrence + 1
            let suffix = occurrence == 0 ? "" : ":\(occurrence)"
            return transform(value, "\(prefix):\(originalID)\(suffix)")
        }
    }

    func uniquelyIdentified<First, Second, Output>(
        _ values: [(First, Second)],
        prefix: String,
        transform: ((First, Second), String) -> Output
    ) -> [Output] where First: Identifiable, First.ID == Int {
        uniquelyIdentified(
            values,
            prefix: prefix,
            sourceID: { $0.0.id },
            transform: transform
        )
    }

    func inferLineTopology(
        _ lines: [LineRecord],
        paperSizeMM: CGSize,
        relations: inout [PendingRelation]
    ) -> (adjacency: [String: Set<String>], endpointNeighbors: EndpointNeighbors) {
        var adjacency = Dictionary(uniqueKeysWithValues: lines.map { ($0.id, Set<String>()) })
        var endpointNeighbors = Dictionary(
            uniqueKeysWithValues: lines.map { ($0.id, (start: Set<String>(), end: Set<String>())) }
        )

        for firstIndex in lines.indices {
            for secondIndex in lines.indices where secondIndex > firstIndex {
                let first = lines[firstIndex]
                let second = lines[secondIndex]
                let firstPhysical = physical(first.geometry, paperSizeMM: paperSizeMM)
                let secondPhysical = physical(second.geometry, paperSizeMM: paperSizeMM)
                let scale = max(paperSizeMM.width, paperSizeMM.height)
                let endpointTolerance = Double(configuration.endpointTolerance * scale)
                let collinearTolerance = Double(configuration.collinearOffsetTolerance * scale)
                let endpointMatch = closestEndpoints(firstPhysical, secondPhysical)

                if endpointMatch.distance <= endpointTolerance {
                    let residual = endpointMatch.distance / max(endpointTolerance, .leastNonzeroMagnitude)
                    relations.append(
                        relation(
                            .connected,
                            primitive: first.id,
                            primitive: second.id,
                            confidence: min(first.source.confidence, second.source.confidence)
                                * (1 - 0.35 * residual),
                            source: .geometryTopology,
                            residual: residual
                        )
                    )
                    adjacency[first.id, default: []].insert(second.id)
                    adjacency[second.id, default: []].insert(first.id)
                    if endpointMatch.firstIsStart {
                        endpointNeighbors[first.id]?.start.insert(second.id)
                    } else {
                        endpointNeighbors[first.id]?.end.insert(second.id)
                    }
                    if endpointMatch.secondIsStart {
                        endpointNeighbors[second.id]?.start.insert(first.id)
                    } else {
                        endpointNeighbors[second.id]?.end.insert(first.id)
                    }
                } else if properIntersection(firstPhysical, secondPhysical) {
                    relations.append(
                        relation(
                            .intersects,
                            primitive: first.id,
                            primitive: second.id,
                            confidence: min(first.source.confidence, second.source.confidence),
                            source: .geometryTopology,
                            residual: 0
                        )
                    )
                    adjacency[first.id, default: []].insert(second.id)
                    adjacency[second.id, default: []].insert(first.id)
                }

                let angleResidual = parallelAngleDifference(firstPhysical, secondPhysical)
                let parallelTolerance = configuration.parallelAngleToleranceDegrees * .pi / 180
                if angleResidual <= parallelTolerance {
                    let normalizedAngleResidual = angleResidual / max(parallelTolerance, .leastNonzeroMagnitude)
                    relations.append(
                        relation(
                            .parallel,
                            primitive: first.id,
                            primitive: second.id,
                            confidence: min(first.source.confidence, second.source.confidence)
                                * (1 - 0.25 * normalizedAngleResidual),
                            source: .geometryTopology,
                            residual: normalizedAngleResidual
                        )
                    )
                    let offset = symmetricLineOffset(firstPhysical, secondPhysical)
                    if offset <= collinearTolerance {
                        let residual = offset / max(collinearTolerance, .leastNonzeroMagnitude)
                        relations.append(
                            relation(
                                .collinear,
                                primitive: first.id,
                                primitive: second.id,
                                confidence: min(first.source.confidence, second.source.confidence)
                                    * (1 - 0.3 * residual),
                                source: .geometryTopology,
                                residual: residual
                            )
                        )
                    }
                }
            }
        }
        return (adjacency, endpointNeighbors)
    }

    func inferDimensions(
        _ lines: [LineRecord],
        texts: [EngineeringDrawingTextAnnotation],
        arrows: [EngineeringDrawingArrowAnnotation],
        paperSizeMM: CGSize,
        roles: inout [String: RoleEvidence],
        relations: inout [PendingRelation]
    ) {
        let textParser = EngineeringDimensionTextParser()
        let parsedDimensions = Dictionary(uniqueKeysWithValues: texts.compactMap { text in
            textParser.parse(text.text).map { (text.id, $0) }
        })
        let dimensionTexts = texts.filter {
            guard let parsed = parsedDimensions[$0.id] else { return false }
            return $0.confidence * parsed.confidence >= configuration.minimumTextConfidence
        }
        let scale = max(paperSizeMM.width, paperSizeMM.height)
        let textLimit = Double(configuration.textProximity * scale)
        let endpointLimit = Double(configuration.dimensionEndpointTolerance * scale)

        for line in lines {
            let segment = physical(line.geometry, paperSizeMM: paperSizeMM)
            guard length(segment) >= Double(configuration.minimumDimensionLength * scale) else {
                continue
            }
            let nearbyTexts = dimensionTexts.compactMap { text -> (EngineeringDrawingTextAnnotation, Double)? in
                let center = physical(center(of: text.boundingBox), paperSizeMM: paperSizeMM)
                let distance = distanceToSegment(center, segment)
                let projection = projectionParameter(center, onto: segment)
                guard distance <= textLimit, projection >= 0.08, projection <= 0.92 else {
                    return nil
                }
                return (text, distance)
            }.sorted { lhs, rhs in
                (lhs.1, lhs.0.id) < (rhs.1, rhs.0.id)
            }
            guard let (text, textDistance) = nearbyTexts.first else { continue }

            var startExtensions: [(LineRecord, Double)] = []
            var endExtensions: [(LineRecord, Double)] = []
            for candidate in lines where candidate.id != line.id {
                let candidateSegment = physical(candidate.geometry, paperSizeMM: paperSizeMM)
                let angleError = perpendicularAngleDifference(segment, candidateSegment)
                let angleLimit = configuration.perpendicularAngleToleranceDegrees * .pi / 180
                guard angleError <= angleLimit else { continue }
                let startDistance = distanceToSegment(segment.start, candidateSegment)
                let endDistance = distanceToSegment(segment.end, candidateSegment)
                if startDistance <= endpointLimit {
                    startExtensions.append((candidate, startDistance))
                }
                if endDistance <= endpointLimit {
                    endExtensions.append((candidate, endDistance))
                }
            }
            startExtensions.sort { ($0.1, $0.0.id) < ($1.1, $1.0.id) }
            endExtensions.sort { ($0.1, $0.0.id) < ($1.1, $1.0.id) }

            let startExtension = startExtensions.first
            let endExtension = startExtension.flatMap { first in
                endExtensions.first(where: { $0.0.id != first.0.id })
            }
            let hasExtensionPair = startExtension != nil
                && endExtension != nil
                && configuration.minimumDimensionExtensionCount <= 2
            let lineArrows = arrows.filter {
                $0.lineSourceID == line.source.id && $0.confidence >= 0.58
            }
            let startArrow = lineArrows.first { $0.endpoint == .start }
            let endArrow = lineArrows.first { $0.endpoint == .end }
            let hasArrowPair = startArrow != nil
                && endArrow != nil
                && startArrow?.id != endArrow?.id
            guard hasExtensionPair || hasArrowPair else { continue }

            let textResidual = textDistance / max(textLimit, .leastNonzeroMagnitude)
            let extensionResidual: Double? = if let startExtension, let endExtension {
                (startExtension.1 + endExtension.1)
                    / max(2 * endpointLimit, .leastNonzeroMagnitude)
            } else {
                nil
            }
            let arrowResidual: Double? = if let startArrow, let endArrow {
                (startArrow.residual + endArrow.residual) / 2
            } else {
                nil
            }
            let endpointResidual = min(extensionResidual ?? 1, arrowResidual ?? 1)
            let residual = min(1, (textResidual + endpointResidual) / 2)
            let parsingConfidence = parsedDimensions[text.id]?.confidence ?? 0
            let confidence = min(line.source.confidence, text.confidence * parsingConfidence)
                * (1 - 0.3 * residual)
            roles[line.id] = RoleEvidence(
                role: .dimension,
                confidence: confidence,
                source: .combinedInference,
                residual: residual
            )
            for item in [startExtension, endExtension].compactMap({ $0 }) {
                let extensionConfidence = min(item.0.source.confidence, confidence)
                let extensionResidual = min(1, item.1 / max(endpointLimit, .leastNonzeroMagnitude))
                if roles[item.0.id]?.role != .dimension {
                    roles[item.0.id] = RoleEvidence(
                        role: .extension,
                        confidence: extensionConfidence * (1 - 0.25 * extensionResidual),
                        source: .combinedInference,
                        residual: extensionResidual
                    )
                }
                relations.append(
                    relation(
                        .dimensionAssociation,
                        primitive: line.id,
                        primitive: item.0.id,
                        confidence: extensionConfidence,
                        source: .combinedInference,
                        residual: extensionResidual
                    )
                )
            }
            for arrow in [startArrow, endArrow].compactMap({ $0 }) {
                relations.append(
                    PendingRelation(
                        kind: .arrowAssociation,
                        first: .primitive(line.id),
                        second: .arrow(arrow.id),
                        confidence: min(confidence, arrow.confidence),
                        source: .combinedInference,
                        residual: arrow.residual
                    )
                )
            }
            relations.append(
                PendingRelation(
                    kind: .dimensionAssociation,
                    first: .primitive(line.id),
                    second: .text(text.id),
                    confidence: confidence,
                    source: .dimensionText,
                    residual: residual
                )
            )
        }
    }

    func inferClosedContours(
        _ lines: [LineRecord],
        adjacency: [String: Set<String>],
        endpointNeighbors: EndpointNeighbors,
        paperSizeMM: CGSize,
        roles: inout [String: RoleEvidence]
    ) {
        let records = Dictionary(uniqueKeysWithValues: lines.map { ($0.id, $0) })
        for line in lines where roles[line.id]?.role == .unknown {
            guard line.source.confidence >= configuration.minimumContourConfidence,
                  let endpoints = endpointNeighbors[line.id],
                  !endpoints.start.isEmpty,
                  !endpoints.end.isEmpty else { continue }

            let angledStart = endpoints.start.filter {
                guard let neighbor = records[$0] else { return false }
                return parallelAngleDifference(
                    physical(line.geometry, paperSizeMM: paperSizeMM),
                    physical(neighbor.geometry, paperSizeMM: paperSizeMM)
                ) > configuration.parallelAngleToleranceDegrees * .pi / 180
            }
            let angledEnd = endpoints.end.filter {
                guard let neighbor = records[$0] else { return false }
                return parallelAngleDifference(
                    physical(line.geometry, paperSizeMM: paperSizeMM),
                    physical(neighbor.geometry, paperSizeMM: paperSizeMM)
                ) > configuration.parallelAngleToleranceDegrees * .pi / 180
            }
            guard !angledStart.isEmpty, !angledEnd.isEmpty,
                  angledStart.contains(where: { start in
                      angledEnd.contains { end in
                          hasPath(from: start, to: end, excluding: line.id, adjacency: adjacency)
                      }
                  }) else { continue }
            roles[line.id] = RoleEvidence(
                role: .objectContour,
                confidence: line.source.confidence * 0.9,
                source: .geometryTopology,
                residual: 0
            )
        }
    }

    func inferTextProximity(
        _ lines: [LineRecord],
        circles: [DetectedCircle],
        polygons: [DetectedPolygon],
        texts: [EngineeringDrawingTextAnnotation],
        paperSizeMM: CGSize,
        relations: inout [PendingRelation]
    ) {
        let scale = max(paperSizeMM.width, paperSizeMM.height)
        let limit = Double(configuration.textProximity * scale)
        for text in texts where text.confidence >= configuration.minimumTextConfidence {
            let textCenter = physical(center(of: text.boundingBox), paperSizeMM: paperSizeMM)
            for line in lines {
                let distance = distanceToSegment(
                    textCenter,
                    physical(line.geometry, paperSizeMM: paperSizeMM)
                )
                appendNearText(
                    primitiveID: line.id,
                    primitiveConfidence: line.source.confidence,
                    text: text,
                    distance: distance,
                    limit: limit,
                    relations: &relations
                )
            }
            for (id, circle, geometry) in normalize(circles) {
                let centerPoint = physical(geometry.center, paperSizeMM: paperSizeMM)
                let radius = (Double(geometry.radiusX * paperSizeMM.width)
                    + Double(geometry.radiusY * paperSizeMM.height)) / 2
                let distance = abs(distanceBetween(textCenter, centerPoint) - radius)
                appendNearText(
                    primitiveID: id,
                    primitiveConfidence: circle.confidence,
                    text: text,
                    distance: distance,
                    limit: limit,
                    relations: &relations
                )
            }
            for (id, polygon, geometry) in normalize(polygons) {
                let edges = polygonEdges(geometry.points).map {
                    physical($0, paperSizeMM: paperSizeMM)
                }
                let distance = edges.map { distanceToSegment(textCenter, $0) }.min() ?? .infinity
                appendNearText(
                    primitiveID: id,
                    primitiveConfidence: polygon.confidence,
                    text: text,
                    distance: distance,
                    limit: limit,
                    relations: &relations
                )
            }
        }
    }

    func appendNearText(
        primitiveID: String,
        primitiveConfidence: Double,
        text: EngineeringDrawingTextAnnotation,
        distance: Double,
        limit: Double,
        relations: inout [PendingRelation]
    ) {
        guard distance <= limit else { return }
        let residual = distance / max(limit, .leastNonzeroMagnitude)
        relations.append(
            PendingRelation(
                kind: .nearText,
                first: .primitive(primitiveID),
                second: .text(text.id),
                confidence: min(primitiveConfidence, text.confidence) * (1 - 0.35 * residual),
                source: .dimensionText,
                residual: residual
            )
        )
    }

    func stableRelations(_ pending: [PendingRelation]) -> [EngineeringDrawingRelation] {
        let sorted = pending.sorted { relationSortKey($0) < relationSortKey($1) }
        var seen: Set<String> = []
        var result: [EngineeringDrawingRelation] = []
        for relation in sorted {
            let key = logicalRelationKey(relation)
            guard seen.insert(key).inserted else { continue }
            result.append(
                EngineeringDrawingRelation(
                    id: "relation:\(result.count)",
                    kind: relation.kind,
                    first: relation.first,
                    second: relation.second,
                    confidence: clamp(relation.confidence),
                    source: relation.source,
                    residual: max(0, finiteOr(relation.residual, fallback: 1))
                )
            )
        }
        return result
    }

    func relation(
        _ kind: EngineeringDrawingRelationKind,
        primitive first: String,
        primitive second: String,
        confidence: Double,
        source: EngineeringDrawingEvidenceSource,
        residual: Double
    ) -> PendingRelation {
        let ordered = first <= second ? (first, second) : (second, first)
        return PendingRelation(
            kind: kind,
            first: .primitive(ordered.0),
            second: .primitive(ordered.1),
            confidence: confidence,
            source: source,
            residual: residual
        )
    }

    func relationSortKey(_ relation: PendingRelation) -> String {
        "\(logicalRelationKey(relation))|\(relation.source.rawValue)|\(relation.residual)|\(relation.confidence)"
    }

    func logicalRelationKey(_ relation: PendingRelation) -> String {
        "\(relation.kind.rawValue)|\(nodeSortKey(relation.first))|\(nodeSortKey(relation.second))"
    }

    func nodeSortKey(_ node: EngineeringDrawingNodeReference) -> String {
        switch node {
        case let .primitive(id): "p:\(id)"
        case let .text(id): "t:\(id)"
        case let .arrow(id): "a:\(id)"
        }
    }

    func primitiveSortKey(_ primitive: EngineeringDrawingPrimitive) -> String {
        switch primitive.geometry {
        case .line: "0|\(primitive.id)"
        case .circle: "1|\(primitive.id)"
        case .polygon: "2|\(primitive.id)"
        }
    }

    func dimensionValue(in text: String) -> Double? {
        EngineeringDimensionTextParser().parse(text)?.nominalValue
    }

    func hasPath(
        from start: String,
        to target: String,
        excluding excluded: String,
        adjacency: [String: Set<String>]
    ) -> Bool {
        if start == target { return true }
        var visited: Set<String> = [excluded, start]
        var queue = [start]
        while !queue.isEmpty {
            let node = queue.removeFirst()
            for next in (adjacency[node] ?? []).sorted() where !visited.contains(next) {
                if next == target { return true }
                visited.insert(next)
                queue.append(next)
            }
        }
        return false
    }
}

private extension EngineeringDrawingSemanticParser {
    struct PhysicalSegment: Sendable {
        let start: CGPoint
        let end: CGPoint
    }

    struct EndpointMatch: Sendable {
        let distance: Double
        let firstIsStart: Bool
        let secondIsStart: Bool
    }

    func physical(_ geometry: NormalizedLineGeometry, paperSizeMM: CGSize) -> PhysicalSegment {
        PhysicalSegment(
            start: physical(geometry.start, paperSizeMM: paperSizeMM),
            end: physical(geometry.end, paperSizeMM: paperSizeMM)
        )
    }

    func physical(_ point: CGPoint, paperSizeMM: CGSize) -> CGPoint {
        CGPoint(x: point.x * paperSizeMM.width, y: point.y * paperSizeMM.height)
    }

    func length(_ segment: PhysicalSegment) -> Double {
        distanceBetween(segment.start, segment.end)
    }

    func closestEndpoints(_ first: PhysicalSegment, _ second: PhysicalSegment) -> EndpointMatch {
        let candidates = [
            EndpointMatch(
                distance: distanceBetween(first.start, second.start),
                firstIsStart: true,
                secondIsStart: true
            ),
            EndpointMatch(
                distance: distanceBetween(first.start, second.end),
                firstIsStart: true,
                secondIsStart: false
            ),
            EndpointMatch(
                distance: distanceBetween(first.end, second.start),
                firstIsStart: false,
                secondIsStart: true
            ),
            EndpointMatch(
                distance: distanceBetween(first.end, second.end),
                firstIsStart: false,
                secondIsStart: false
            )
        ]
        return candidates.min {
            ($0.distance, $0.firstIsStart ? 0 : 1, $0.secondIsStart ? 0 : 1)
                < ($1.distance, $1.firstIsStart ? 0 : 1, $1.secondIsStart ? 0 : 1)
        } ?? EndpointMatch(distance: .infinity, firstIsStart: true, secondIsStart: true)
    }

    func properIntersection(_ first: PhysicalSegment, _ second: PhysicalSegment) -> Bool {
        let r = CGPoint(x: first.end.x - first.start.x, y: first.end.y - first.start.y)
        let s = CGPoint(x: second.end.x - second.start.x, y: second.end.y - second.start.y)
        let denominator = cross(r, s)
        guard abs(denominator) > 1e-9 else { return false }
        let delta = CGPoint(x: second.start.x - first.start.x, y: second.start.y - first.start.y)
        let t = cross(delta, s) / denominator
        let u = cross(delta, r) / denominator
        let exclusion = Double(configuration.intersectionEndpointExclusion)
        return t > exclusion && t < 1 - exclusion && u > exclusion && u < 1 - exclusion
    }

    func parallelAngleDifference(_ first: PhysicalSegment, _ second: PhysicalSegment) -> Double {
        let firstAngle = atan2(
            Double(first.end.y - first.start.y),
            Double(first.end.x - first.start.x)
        )
        let secondAngle = atan2(
            Double(second.end.y - second.start.y),
            Double(second.end.x - second.start.x)
        )
        var difference = abs(firstAngle - secondAngle).truncatingRemainder(dividingBy: .pi)
        if difference > .pi / 2 { difference = .pi - difference }
        return difference
    }

    func perpendicularAngleDifference(_ first: PhysicalSegment, _ second: PhysicalSegment) -> Double {
        abs(.pi / 2 - parallelAngleDifference(first, second))
    }

    func symmetricLineOffset(_ first: PhysicalSegment, _ second: PhysicalSegment) -> Double {
        min(
            max(distanceToInfiniteLine(second.start, first), distanceToInfiniteLine(second.end, first)),
            max(distanceToInfiniteLine(first.start, second), distanceToInfiniteLine(first.end, second))
        )
    }

    func distanceToInfiniteLine(_ point: CGPoint, _ line: PhysicalSegment) -> Double {
        let denominator = length(line)
        guard denominator > .leastNonzeroMagnitude else {
            return distanceBetween(point, line.start)
        }
        let delta = CGPoint(x: point.x - line.start.x, y: point.y - line.start.y)
        let direction = CGPoint(x: line.end.x - line.start.x, y: line.end.y - line.start.y)
        return abs(cross(delta, direction)) / denominator
    }

    func distanceToSegment(_ point: CGPoint, _ line: PhysicalSegment) -> Double {
        let parameter = min(1, max(0, projectionParameter(point, onto: line)))
        let projection = CGPoint(
            x: line.start.x + CGFloat(parameter) * (line.end.x - line.start.x),
            y: line.start.y + CGFloat(parameter) * (line.end.y - line.start.y)
        )
        return distanceBetween(point, projection)
    }

    func projectionParameter(_ point: CGPoint, onto line: PhysicalSegment) -> Double {
        let dx = Double(line.end.x - line.start.x)
        let dy = Double(line.end.y - line.start.y)
        let denominator = dx * dx + dy * dy
        guard denominator > .leastNonzeroMagnitude else { return 0 }
        return (Double(point.x - line.start.x) * dx + Double(point.y - line.start.y) * dy)
            / denominator
    }

    func distanceBetween(_ first: CGPoint, _ second: CGPoint) -> Double {
        hypot(Double(first.x - second.x), Double(first.y - second.y))
    }

    func cross(_ first: CGPoint, _ second: CGPoint) -> Double {
        Double(first.x * second.y - first.y * second.x)
    }
}

private extension EngineeringDrawingSemanticParser {
    func normalized(_ point: CGPoint) -> CGPoint {
        CGPoint(x: normalizedCoordinate(point.x), y: normalizedCoordinate(point.y))
    }

    func normalized(_ rect: CGRect) -> CGRect {
        let standardized = rect.standardized
        let minX = normalizedCoordinate(standardized.minX)
        let minY = normalizedCoordinate(standardized.minY)
        let maxX = normalizedCoordinate(standardized.maxX)
        let maxY = normalizedCoordinate(standardized.maxY)
        return CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }

    func normalizedCoordinate(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else { return 0 }
        return min(1, max(0, value))
    }

    func normalizedMagnitude(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else { return 0 }
        return min(1, abs(value))
    }

    func canonicalPolygon(_ rawPoints: [CGPoint]) -> [CGPoint] {
        var points = rawPoints
        if points.count > 1, points.first == points.last { points.removeLast() }
        guard points.count > 1 else { return points }
        let forward = rotateToSmallest(points)
        let reversed = rotateToSmallest(Array(points.reversed()))
        return polygonSortKey(forward) <= polygonSortKey(reversed) ? forward : reversed
    }

    func rotateToSmallest(_ points: [CGPoint]) -> [CGPoint] {
        guard let index = points.indices.min(by: {
            pointSortKey(points[$0]) < pointSortKey(points[$1])
        }) else { return points }
        return Array(points[index...]) + Array(points[..<index])
    }

    func polygonSortKey(_ points: [CGPoint]) -> String {
        points.map { "\(pointSortKey($0).0),\(pointSortKey($0).1)" }.joined(separator: ";")
    }

    func polygonEdges(_ points: [CGPoint]) -> [NormalizedLineGeometry] {
        guard points.count >= 2 else { return [] }
        return points.indices.map { index in
            NormalizedLineGeometry(start: points[index], end: points[(index + 1) % points.count])
        }
    }

    func boundingBox(of points: [CGPoint]) -> CGRect {
        guard let first = points.first else { return .zero }
        return points.dropFirst().reduce(CGRect(origin: first, size: .zero)) { bounds, point in
            bounds.union(CGRect(origin: point, size: .zero))
        }
    }

    func center(of rect: CGRect) -> CGPoint {
        CGPoint(x: rect.midX, y: rect.midY)
    }

    func pointSortKey(_ point: CGPoint) -> (Double, Double) {
        (Double(point.x), Double(point.y))
    }

    func rectSortKey(_ rect: CGRect) -> String {
        "\(rect.minX)|\(rect.minY)|\(rect.width)|\(rect.height)"
    }

    func clamp(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(1, max(0, value))
    }

    func finiteOr(_ value: Double, fallback: Double) -> Double {
        value.isFinite ? value : fallback
    }

    func finiteOptional(_ value: Double) -> Double? {
        value.isFinite ? value : nil
    }
}
