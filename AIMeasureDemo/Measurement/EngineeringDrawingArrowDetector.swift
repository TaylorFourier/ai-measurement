import CoreGraphics
import Foundation

enum EngineeringDrawingArrowEndpoint: String, Equatable, Sendable {
    case start
    case end
}

enum EngineeringDrawingArrowKind: String, Equatable, Sendable {
    /// A closed triangular outline. Filled and hollow triangles cannot be
    /// distinguished reliably without contour hierarchy or pixel-fill evidence.
    case closedTriangle
    case openArrow
    case slash
}

struct EngineeringDrawingStrokeEvidence: Identifiable, Equatable, Sendable {
    let id: String
    let start: CGPoint
    let end: CGPoint
    let confidence: Double
}

struct EngineeringDrawingArrowAnnotation: Identifiable, Equatable, Sendable {
    let id: String
    let sourcePolygonID: Int
    let lineSourceID: Int
    let endpoint: EngineeringDrawingArrowEndpoint
    let kind: EngineeringDrawingArrowKind
    let supportingStrokeIDs: [String]
    let tip: CGPoint
    /// Unit vector in normalized display coordinates, from base toward the tip.
    let direction: CGPoint
    let confidence: Double
    let residual: Double

    init(
        id: String,
        sourcePolygonID: Int,
        lineSourceID: Int,
        endpoint: EngineeringDrawingArrowEndpoint,
        kind: EngineeringDrawingArrowKind = .closedTriangle,
        supportingStrokeIDs: [String] = [],
        tip: CGPoint,
        direction: CGPoint,
        confidence: Double,
        residual: Double
    ) {
        self.id = id
        self.sourcePolygonID = sourcePolygonID
        self.lineSourceID = lineSourceID
        self.endpoint = endpoint
        self.kind = kind
        self.supportingStrokeIDs = supportingStrokeIDs.sorted()
        self.tip = tip
        self.direction = direction
        self.confidence = confidence
        self.residual = residual
    }
}

/// Conservative triangle-arrow recognition inspired by Image2CAD, expressed in
/// corrected-page millimetres instead of fixed pixel areas and distances.
struct EngineeringDrawingArrowDetector: Sendable {
    struct Configuration: Equatable, Sendable {
        var minimumBaseMM = 0.35
        var maximumBaseMM = 6.0
        var minimumAltitudeMM = 0.8
        var maximumAltitudeMM = 10.0
        var minimumAspectRatio = 1.0
        var maximumAspectRatio = 6.0
        var maximumTipDistanceMM = 2.2
        var maximumBaseAttachmentDistanceMM = 1.4
        var maximumAngleDegrees = 24.0
        var minimumOpenArmMM = 0.8
        var maximumOpenArmMM = 10.0
        var maximumOpenTipGapMM = 1.1
        var minimumOpenAngleDegrees = 9.0
        var maximumOpenAngleDegrees = 58.0
        var maximumOpenAngleDifferenceDegrees = 16.0
        var minimumOpenArmLengthRatio = 0.52
        var maximumBaseCornerDistanceMM = 3.8
        var minimumSlashMM = 1.5
        var maximumSlashMM = 8.0
        var minimumSlashAngleDegrees = 26.0
        var maximumSlashAngleDegrees = 68.0
        var maximumSlashEndpointDistanceMM = 0.9
        var minimumConfidence = 0.58

        static let `default` = Configuration()
    }

    private let configuration: Configuration

    init(configuration: Configuration = .default) {
        self.configuration = configuration
    }

    func detect(
        lines: [DetectedLineSegment],
        polygons: [DetectedPolygon],
        strokes: [EngineeringDrawingStrokeEvidence] = [],
        paperSizeMM: CGSize
    ) -> [EngineeringDrawingArrowAnnotation] {
        guard paperSizeMM.width.isFinite,
              paperSizeMM.height.isFinite,
              paperSizeMM.width > 0,
              paperSizeMM.height > 0 else { return [] }

        let validLines = lines.filter(valid)
        var annotations: [EngineeringDrawingArrowAnnotation] = []
        for polygon in polygons.sorted(by: polygonOrder) {
            let points = canonicalTrianglePoints(polygon.points)
            guard points.count == 3,
                  polygon.confidence >= 0.5,
                  let shape = arrowShape(points, paperSizeMM: paperSizeMM) else { continue }

            let matches = validLines.compactMap { line in
                match(
                    shape: shape,
                    polygon: polygon,
                    line: line,
                    paperSizeMM: paperSizeMM
                )
            }
            guard let best = matches.sorted(by: matchOrder).first,
                  best.confidence >= configuration.minimumConfidence else { continue }
            annotations.append(best)
        }
        for line in validLines {
            annotations.append(contentsOf: strokeTerminators(
                for: line,
                strokes: strokes,
                paperSizeMM: paperSizeMM
            ))
        }
        return deduplicated(annotations).sorted { $0.id < $1.id }
    }
}

private extension EngineeringDrawingArrowDetector {
    struct ArrowShape {
        let tipNormalized: CGPoint
        let baseFirstMM: CGPoint
        let baseSecondMM: CGPoint
        let baseMidpointMM: CGPoint
        let directionMM: CGPoint
        let baseMM: Double
        let altitudeMM: Double
        let shapeConfidence: Double
    }

    struct LocalStroke {
        let source: EngineeringDrawingStrokeEvidence
        let near: CGPoint
        let far: CGPoint
        let lengthMM: Double
        let nearDistanceMM: Double
    }

    struct OpenArm {
        let stroke: LocalStroke
        let along: Double
        let side: Double
        let angleDegrees: Double
    }

    func canonicalTrianglePoints(_ rawPoints: [CGPoint]) -> [CGPoint] {
        var points = rawPoints.map(normalized)
        if points.count == 4,
           distance(points[0], points[3]) < 0.000_1 {
            points.removeLast()
        }
        guard points.count == 3 else { return [] }
        return points.sorted { pointKey($0) < pointKey($1) }
    }

    func arrowShape(_ points: [CGPoint], paperSizeMM: CGSize) -> ArrowShape? {
        let physicalPoints = points.map { physical($0, paperSizeMM: paperSizeMM) }
        let edges = [
            (0, 1, distance(physicalPoints[0], physicalPoints[1])),
            (1, 2, distance(physicalPoints[1], physicalPoints[2])),
            (2, 0, distance(physicalPoints[2], physicalPoints[0]))
        ].sorted { $0.2 < $1.2 }
        guard let base = edges.first,
              base.2 >= configuration.minimumBaseMM,
              base.2 <= configuration.maximumBaseMM else { return nil }
        let tipIndex = [0, 1, 2].first { $0 != base.0 && $0 != base.1 } ?? 0
        let baseFirst = physicalPoints[base.0]
        let baseSecond = physicalPoints[base.1]
        let tip = physicalPoints[tipIndex]
        let baseMidpoint = CGPoint(
            x: (baseFirst.x + baseSecond.x) / 2,
            y: (baseFirst.y + baseSecond.y) / 2
        )
        let direction = CGPoint(x: tip.x - baseMidpoint.x, y: tip.y - baseMidpoint.y)
        let altitude = hypot(Double(direction.x), Double(direction.y))
        guard altitude >= configuration.minimumAltitudeMM,
              altitude <= configuration.maximumAltitudeMM else { return nil }
        let aspect = altitude / max(base.2, 0.000_1)
        guard aspect >= configuration.minimumAspectRatio,
              aspect <= configuration.maximumAspectRatio else { return nil }
        let area = abs(cross(
            CGPoint(x: baseSecond.x - baseFirst.x, y: baseSecond.y - baseFirst.y),
            CGPoint(x: tip.x - baseFirst.x, y: tip.y - baseFirst.y)
        )) / 2
        guard area >= 0.15, area <= 24 else { return nil }

        let idealAspect = 2.4
        let aspectScore = exp(-abs(aspect - idealAspect) / 2.2)
        let normalizedDirection = CGPoint(
            x: direction.x / CGFloat(altitude),
            y: direction.y / CGFloat(altitude)
        )
        return ArrowShape(
            tipNormalized: points[tipIndex],
            baseFirstMM: baseFirst,
            baseSecondMM: baseSecond,
            baseMidpointMM: baseMidpoint,
            directionMM: normalizedDirection,
            baseMM: base.2,
            altitudeMM: altitude,
            shapeConfidence: min(max(0.62 + aspectScore * 0.32, 0), 0.94)
        )
    }

    func match(
        shape: ArrowShape,
        polygon: DetectedPolygon,
        line: DetectedLineSegment,
        paperSizeMM: CGSize
    ) -> EngineeringDrawingArrowAnnotation? {
        let canonical = canonicalLine(line)
        let lineStart = physical(canonical.start, paperSizeMM: paperSizeMM)
        let lineEnd = physical(canonical.end, paperSizeMM: paperSizeMM)
        let tip = physical(shape.tipNormalized, paperSizeMM: paperSizeMM)
        // Raster line detectors commonly stop at the base of a filled arrowhead
        // because the shaft disappears into the solid triangle. Accept either the
        // actual tip or the base midpoint as the host-line attachment, while the
        // signed direction and symmetry gates below still reject ordinary triangles.
        let startTipDistance = distance(tip, lineStart)
        let endTipDistance = distance(tip, lineEnd)
        let startBaseDistance = distance(shape.baseMidpointMM, lineStart)
        let endBaseDistance = distance(shape.baseMidpointMM, lineEnd)
        let startDistance = min(startTipDistance, startBaseDistance)
        let endDistance = min(endTipDistance, endBaseDistance)
        let endpoint: EngineeringDrawingArrowEndpoint = startDistance <= endDistance ? .start : .end
        let attachmentDistance = min(startDistance, endDistance)
        let allowedTipDistance = min(
            configuration.maximumTipDistanceMM,
            max(0.6, shape.altitudeMM * 0.35)
        )
        let matchedTipDistance = endpoint == .start ? startTipDistance : endTipDistance
        let matchedBaseDistance = endpoint == .start ? startBaseDistance : endBaseDistance
        let allowedAttachmentDistance = matchedBaseDistance < matchedTipDistance
            ? configuration.maximumBaseAttachmentDistanceMM
            : allowedTipDistance
        guard attachmentDistance <= allowedAttachmentDistance else { return nil }
        let matched = endpoint == .start ? lineStart : lineEnd
        let opposite = endpoint == .start ? lineEnd : lineStart
        let lineVector = CGPoint(x: opposite.x - matched.x, y: opposite.y - matched.y)
        let lineLength = hypot(Double(lineVector.x), Double(lineVector.y))
        guard lineLength >= max(8, shape.altitudeMM * 2) else { return nil }
        let lineUnit = CGPoint(
            x: lineVector.x / CGFloat(lineLength),
            y: lineVector.y / CGFloat(lineLength)
        )
        // `shape.directionMM` points from the base to the tip, while `lineUnit`
        // points from the matched tip into the host line. They must oppose.
        let alignment = -Double(
            lineUnit.x * shape.directionMM.x + lineUnit.y * shape.directionMM.y
        )
        let minimumAlignment = cos(configuration.maximumAngleDegrees * .pi / 180)
        guard alignment >= minimumAlignment else { return nil }

        let baseCenterOffset = abs(Double(cross(
            lineUnit,
            CGPoint(
                x: shape.baseMidpointMM.x - matched.x,
                y: shape.baseMidpointMM.y - matched.y
            )
        )))
        guard baseCenterOffset <= max(1.4, shape.baseMM * 0.8) else { return nil }
        let firstSide = cross(
            lineUnit,
            CGPoint(x: shape.baseFirstMM.x - matched.x, y: shape.baseFirstMM.y - matched.y)
        )
        let secondSide = cross(
            lineUnit,
            CGPoint(x: shape.baseSecondMM.x - matched.x, y: shape.baseSecondMM.y - matched.y)
        )
        guard firstSide * secondSide <= 0 else { return nil }

        let distanceResidual = attachmentDistance / max(allowedAttachmentDistance, 0.000_1)
        let angleResidual = 1 - alignment
        let residual = min(1, distanceResidual * 0.65 + angleResidual * 0.35)
        let confidence = min(polygon.confidence, line.confidence)
            * shape.shapeConfidence
            * (1 - residual * 0.35)
        let directionNormalized = normalizedDirection(
            CGPoint(x: -lineUnit.x, y: -lineUnit.y),
            paperSizeMM: paperSizeMM
        )
        return EngineeringDrawingArrowAnnotation(
            id: annotationID(lineID: line.id, endpoint: endpoint, kind: .closedTriangle),
            sourcePolygonID: polygon.id,
            lineSourceID: line.id,
            endpoint: endpoint,
            kind: .closedTriangle,
            tip: shape.tipNormalized,
            direction: directionNormalized,
            confidence: min(max(confidence, 0), 1),
            residual: residual
        )
    }

    func strokeTerminators(
        for line: DetectedLineSegment,
        strokes: [EngineeringDrawingStrokeEvidence],
        paperSizeMM: CGSize
    ) -> [EngineeringDrawingArrowAnnotation] {
        let canonical = canonicalLine(line)
        let start = physical(canonical.start, paperSizeMM: paperSizeMM)
        let end = physical(canonical.end, paperSizeMM: paperSizeMM)
        let hostLength = distance(start, end)
        guard hostLength >= 8 else { return [] }
        return [
            strokeTerminator(
                at: start,
                opposite: end,
                endpoint: .start,
                line: line,
                strokes: strokes,
                paperSizeMM: paperSizeMM
            ),
            strokeTerminator(
                at: end,
                opposite: start,
                endpoint: .end,
                line: line,
                strokes: strokes,
                paperSizeMM: paperSizeMM
            )
        ].compactMap { $0 }
    }

    func strokeTerminator(
        at host: CGPoint,
        opposite: CGPoint,
        endpoint: EngineeringDrawingArrowEndpoint,
        line: DetectedLineSegment,
        strokes: [EngineeringDrawingStrokeEvidence],
        paperSizeMM: CGSize
    ) -> EngineeringDrawingArrowAnnotation? {
        let hostLength = distance(host, opposite)
        let inward = CGPoint(
            x: (opposite.x - host.x) / CGFloat(hostLength),
            y: (opposite.y - host.y) / CGFloat(hostLength)
        )
        let localStrokes = strokes.compactMap { stroke -> LocalStroke? in
            guard valid(stroke) else { return nil }
            let first = physical(normalized(stroke.start), paperSizeMM: paperSizeMM)
            let second = physical(normalized(stroke.end), paperSizeMM: paperSizeMM)
            let length = distance(first, second)
            guard length >= min(configuration.minimumOpenArmMM, configuration.minimumSlashMM),
                  length <= max(configuration.maximumOpenArmMM, configuration.maximumSlashMM) else {
                return nil
            }
            let firstDistance = distance(first, host)
            let secondDistance = distance(second, host)
            let near = firstDistance <= secondDistance ? first : second
            let far = firstDistance <= secondDistance ? second : first
            return LocalStroke(
                source: stroke,
                near: near,
                far: far,
                lengthMM: length,
                nearDistanceMM: min(firstDistance, secondDistance)
            )
        }

        if let closed = bestBaseAttachedClosedTriangle(
            host: host,
            inward: inward,
            endpoint: endpoint,
            line: line,
            strokes: localStrokes,
            paperSizeMM: paperSizeMM
        ) {
            return closed
        }
        if let open = bestOpenArrow(
            host: host,
            inward: inward,
            endpoint: endpoint,
            line: line,
            strokes: localStrokes,
            paperSizeMM: paperSizeMM
        ) {
            return open
        }
        return bestSlash(
            host: host,
            inward: inward,
            endpoint: endpoint,
            line: line,
            strokes: localStrokes,
            paperSizeMM: paperSizeMM
        )
    }

    func bestBaseAttachedClosedTriangle(
        host: CGPoint,
        inward: CGPoint,
        endpoint: EngineeringDrawingArrowEndpoint,
        line: DetectedLineSegment,
        strokes: [LocalStroke],
        paperSizeMM: CGSize
    ) -> EngineeringDrawingArrowAnnotation? {
        let outward = CGPoint(x: -inward.x, y: -inward.y)
        var candidates: [(LocalStroke, LocalStroke, CGPoint, Double)] = []
        for firstIndex in strokes.indices {
            for secondIndex in strokes.indices where secondIndex > firstIndex {
                let first = strokes[firstIndex]
                let second = strokes[secondIndex]
                guard first.source.id != second.source.id,
                      first.lengthMM >= configuration.minimumOpenArmMM,
                      second.lengthMM >= configuration.minimumOpenArmMM,
                      first.lengthMM <= configuration.maximumOpenArmMM,
                      second.lengthMM <= configuration.maximumOpenArmMM,
                      first.nearDistanceMM <= configuration.maximumBaseCornerDistanceMM,
                      second.nearDistanceMM <= configuration.maximumBaseCornerDistanceMM,
                      distance(first.far, second.far) <= configuration.maximumOpenTipGapMM else {
                    continue
                }

                let firstBase = CGPoint(x: first.near.x - host.x, y: first.near.y - host.y)
                let secondBase = CGPoint(x: second.near.x - host.x, y: second.near.y - host.y)
                let firstAlong = Double(firstBase.x * inward.x + firstBase.y * inward.y)
                let secondAlong = Double(secondBase.x * inward.x + secondBase.y * inward.y)
                let firstSide = Double(cross(inward, firstBase))
                let secondSide = Double(cross(inward, secondBase))
                guard abs(firstAlong) <= configuration.maximumBaseAttachmentDistanceMM,
                      abs(secondAlong) <= configuration.maximumBaseAttachmentDistanceMM,
                      firstSide * secondSide < 0 else { continue }

                let baseWidth = abs(firstSide - secondSide)
                guard baseWidth >= configuration.minimumBaseMM,
                      baseWidth <= configuration.maximumBaseMM else { continue }
                let tip = CGPoint(
                    x: (first.far.x + second.far.x) / 2,
                    y: (first.far.y + second.far.y) / 2
                )
                let tipVector = CGPoint(x: tip.x - host.x, y: tip.y - host.y)
                let altitude = Double(tipVector.x * outward.x + tipVector.y * outward.y)
                let lateral = abs(Double(cross(outward, tipVector)))
                guard altitude >= configuration.minimumAltitudeMM,
                      altitude <= configuration.maximumAltitudeMM,
                      lateral <= max(1.0, baseWidth * 0.35) else { continue }
                let aspect = altitude / max(baseWidth, 0.000_1)
                guard aspect >= configuration.minimumAspectRatio,
                      aspect <= configuration.maximumAspectRatio else { continue }

                let lengthRatio = min(first.lengthMM, second.lengthMM)
                    / max(first.lengthMM, second.lengthMM)
                let sideRatio = min(abs(firstSide), abs(secondSide))
                    / max(abs(firstSide), abs(secondSide))
                guard lengthRatio >= configuration.minimumOpenArmLengthRatio,
                      sideRatio >= 0.45 else { continue }
                let tipResidual = distance(first.far, second.far)
                    / max(configuration.maximumOpenTipGapMM, 0.001)
                let baseResidual = (
                    abs(firstAlong) + abs(secondAlong)
                ) / max(2 * configuration.maximumBaseAttachmentDistanceMM, 0.001)
                let symmetryResidual = (1 - lengthRatio) * 0.45 + (1 - sideRatio) * 0.55
                let residual = min(
                    1,
                    tipResidual * 0.35 + baseResidual * 0.25 + symmetryResidual * 0.40
                )
                candidates.append((first, second, tip, residual))
            }
        }
        guard let best = candidates.min(by: { lhs, rhs in
            if lhs.3 != rhs.3 { return lhs.3 < rhs.3 }
            return [lhs.0.source.id, lhs.1.source.id].sorted().joined(separator: "|")
                < [rhs.0.source.id, rhs.1.source.id].sorted().joined(separator: "|")
        }) else { return nil }
        let strokeConfidence = min(best.0.source.confidence, best.1.source.confidence)
        let confidence = min(line.confidence, strokeConfidence) * (0.84 - best.3 * 0.18)
        guard confidence >= configuration.minimumConfidence else { return nil }
        return EngineeringDrawingArrowAnnotation(
            id: annotationID(lineID: line.id, endpoint: endpoint, kind: .closedTriangle),
            sourcePolygonID: -1,
            lineSourceID: line.id,
            endpoint: endpoint,
            kind: .closedTriangle,
            supportingStrokeIDs: [best.0.source.id, best.1.source.id],
            tip: normalizedPhysical(best.2, paperSizeMM: paperSizeMM),
            direction: normalizedDirection(outward, paperSizeMM: paperSizeMM),
            confidence: confidence,
            residual: best.3
        )
    }

    func bestOpenArrow(
        host: CGPoint,
        inward: CGPoint,
        endpoint: EngineeringDrawingArrowEndpoint,
        line: DetectedLineSegment,
        strokes: [LocalStroke],
        paperSizeMM: CGSize
    ) -> EngineeringDrawingArrowAnnotation? {
        let arms = strokes.compactMap { stroke -> OpenArm? in
            guard stroke.lengthMM >= configuration.minimumOpenArmMM,
                  stroke.lengthMM <= configuration.maximumOpenArmMM,
                  stroke.nearDistanceMM <= configuration.maximumOpenTipGapMM else { return nil }
            let vector = CGPoint(x: stroke.far.x - host.x, y: stroke.far.y - host.y)
            let along = Double(vector.x * inward.x + vector.y * inward.y)
            let side = Double(cross(inward, vector))
            guard along >= 0.45, abs(side) >= 0.22 else { return nil }
            let angle = atan2(abs(side), along) * 180 / .pi
            guard angle >= configuration.minimumOpenAngleDegrees,
                  angle <= configuration.maximumOpenAngleDegrees else { return nil }
            return OpenArm(stroke: stroke, along: along, side: side, angleDegrees: angle)
        }
        var candidates: [(OpenArm, OpenArm, Double)] = []
        for firstIndex in arms.indices {
            for secondIndex in arms.indices where secondIndex > firstIndex {
                let first = arms[firstIndex]
                let second = arms[secondIndex]
                guard first.side * second.side < 0,
                      first.stroke.source.id != second.stroke.source.id,
                      distance(first.stroke.near, second.stroke.near)
                        <= configuration.maximumOpenTipGapMM * 1.35 else { continue }
                let lengthRatio = min(first.stroke.lengthMM, second.stroke.lengthMM)
                    / max(first.stroke.lengthMM, second.stroke.lengthMM)
                let projectionRatio = min(first.along, second.along) / max(first.along, second.along)
                let angleDifference = abs(first.angleDegrees - second.angleDegrees)
                guard lengthRatio >= configuration.minimumOpenArmLengthRatio,
                      projectionRatio >= 0.48,
                      angleDifference <= configuration.maximumOpenAngleDifferenceDegrees else {
                    continue
                }
                let tipResidual = (
                    first.stroke.nearDistanceMM + second.stroke.nearDistanceMM
                ) / max(2 * configuration.maximumOpenTipGapMM, 0.001)
                let symmetryResidual = (1 - lengthRatio) * 0.45
                    + (1 - projectionRatio) * 0.30
                    + angleDifference / max(configuration.maximumOpenAngleDifferenceDegrees, 0.001) * 0.25
                candidates.append((first, second, min(1, tipResidual * 0.45 + symmetryResidual * 0.55)))
            }
        }
        guard let best = candidates.min(by: { lhs, rhs in
            if lhs.2 != rhs.2 { return lhs.2 < rhs.2 }
            return [lhs.0.stroke.source.id, lhs.1.stroke.source.id].sorted()
                .joined(separator: "|")
                < [rhs.0.stroke.source.id, rhs.1.stroke.source.id].sorted()
                    .joined(separator: "|")
        }) else { return nil }
        let strokeConfidence = min(best.0.stroke.source.confidence, best.1.stroke.source.confidence)
        let confidence = min(line.confidence, strokeConfidence) * (0.86 - best.2 * 0.20)
        guard confidence >= configuration.minimumConfidence else { return nil }
        return EngineeringDrawingArrowAnnotation(
            id: annotationID(lineID: line.id, endpoint: endpoint, kind: .openArrow),
            sourcePolygonID: -1,
            lineSourceID: line.id,
            endpoint: endpoint,
            kind: .openArrow,
            supportingStrokeIDs: [best.0.stroke.source.id, best.1.stroke.source.id],
            tip: normalizedPhysical(host, paperSizeMM: paperSizeMM),
            direction: normalizedDirection(
                CGPoint(x: -inward.x, y: -inward.y),
                paperSizeMM: paperSizeMM
            ),
            confidence: confidence,
            residual: best.2
        )
    }

    func bestSlash(
        host: CGPoint,
        inward: CGPoint,
        endpoint: EngineeringDrawingArrowEndpoint,
        line: DetectedLineSegment,
        strokes: [LocalStroke],
        paperSizeMM: CGSize
    ) -> EngineeringDrawingArrowAnnotation? {
        let candidates = strokes.compactMap { stroke -> (LocalStroke, Double)? in
            guard stroke.lengthMM >= configuration.minimumSlashMM,
                  stroke.lengthMM <= configuration.maximumSlashMM else { return nil }
            let distanceToHost = distanceToSegment(host, stroke.near, stroke.far)
            let projection = projectionParameter(host, stroke.near, stroke.far)
            guard distanceToHost <= configuration.maximumSlashEndpointDistanceMM,
                  projection >= 0.16,
                  projection <= 0.84 else { return nil }
            let vector = CGPoint(
                x: (stroke.far.x - stroke.near.x) / CGFloat(stroke.lengthMM),
                y: (stroke.far.y - stroke.near.y) / CGFloat(stroke.lengthMM)
            )
            let cosine = min(1, max(0, abs(Double(vector.x * inward.x + vector.y * inward.y))))
            let angle = acos(cosine) * 180 / .pi
            guard angle >= configuration.minimumSlashAngleDegrees,
                  angle <= configuration.maximumSlashAngleDegrees else { return nil }
            let centerResidual = abs(projection - 0.5) / 0.34
            let distanceResidual = distanceToHost
                / max(configuration.maximumSlashEndpointDistanceMM, 0.001)
            return (stroke, min(1, distanceResidual * 0.65 + centerResidual * 0.35))
        }
        guard let best = candidates.min(by: { lhs, rhs in
            lhs.1 == rhs.1 ? lhs.0.source.id < rhs.0.source.id : lhs.1 < rhs.1
        }) else { return nil }
        let confidence = min(line.confidence, best.0.source.confidence) * (0.84 - best.1 * 0.18)
        guard confidence >= configuration.minimumConfidence else { return nil }
        return EngineeringDrawingArrowAnnotation(
            id: annotationID(lineID: line.id, endpoint: endpoint, kind: .slash),
            sourcePolygonID: -1,
            lineSourceID: line.id,
            endpoint: endpoint,
            kind: .slash,
            supportingStrokeIDs: [best.0.source.id],
            tip: normalizedPhysical(host, paperSizeMM: paperSizeMM),
            direction: normalizedDirection(
                CGPoint(x: -inward.x, y: -inward.y),
                paperSizeMM: paperSizeMM
            ),
            confidence: confidence,
            residual: best.1
        )
    }

    func canonicalLine(_ line: DetectedLineSegment) -> (start: CGPoint, end: CGPoint) {
        let first = normalized(line.start)
        let second = normalized(line.end)
        if first.x < second.x || (first.x == second.x && first.y <= second.y) {
            return (first, second)
        }
        return (second, first)
    }

    func annotationID(
        lineID: Int,
        endpoint: EngineeringDrawingArrowEndpoint,
        kind: EngineeringDrawingArrowKind
    ) -> String {
        "terminator:line:\(lineID):\(endpoint.rawValue):\(kind.rawValue)"
    }

    func deduplicated(
        _ annotations: [EngineeringDrawingArrowAnnotation]
    ) -> [EngineeringDrawingArrowAnnotation] {
        var result: [EngineeringDrawingArrowAnnotation] = []
        let grouped = Dictionary(grouping: annotations) {
            "\($0.lineSourceID)|\($0.endpoint.rawValue)"
        }
        for key in grouped.keys.sorted() {
            guard let best = grouped[key]?.max(by: { lhs, rhs in
                let lhsRank = kindRank(lhs.kind)
                let rhsRank = kindRank(rhs.kind)
                if lhsRank != rhsRank { return lhsRank < rhsRank }
                if lhs.confidence != rhs.confidence { return lhs.confidence < rhs.confidence }
                return lhs.id > rhs.id
            }) else { continue }
            result.append(best)
        }
        return result
    }

    func kindRank(_ kind: EngineeringDrawingArrowKind) -> Int {
        switch kind {
        case .closedTriangle: 3
        case .openArrow: 2
        case .slash: 1
        }
    }

    func valid(_ line: DetectedLineSegment) -> Bool {
        valid(line.start) && valid(line.end)
            && line.confidence.isFinite && line.confidence >= 0
    }

    func valid(_ stroke: EngineeringDrawingStrokeEvidence) -> Bool {
        valid(stroke.start) && valid(stroke.end)
            && stroke.confidence.isFinite && stroke.confidence >= 0
    }

    func valid(_ point: CGPoint) -> Bool {
        point.x.isFinite && point.y.isFinite
            && (0...1).contains(point.x) && (0...1).contains(point.y)
    }

    func normalizedPhysical(_ point: CGPoint, paperSizeMM: CGSize) -> CGPoint {
        CGPoint(x: point.x / paperSizeMM.width, y: point.y / paperSizeMM.height)
    }

    func distanceToSegment(_ point: CGPoint, _ start: CGPoint, _ end: CGPoint) -> Double {
        let parameter = min(1, max(0, projectionParameter(point, start, end)))
        let closest = CGPoint(
            x: start.x + (end.x - start.x) * CGFloat(parameter),
            y: start.y + (end.y - start.y) * CGFloat(parameter)
        )
        return distance(point, closest)
    }

    func projectionParameter(_ point: CGPoint, _ start: CGPoint, _ end: CGPoint) -> Double {
        let dx = Double(end.x - start.x)
        let dy = Double(end.y - start.y)
        let denominator = dx * dx + dy * dy
        guard denominator > 0.000_001 else { return 0 }
        return (Double(point.x - start.x) * dx + Double(point.y - start.y) * dy) / denominator
    }

    func normalizedDirection(_ physicalDirection: CGPoint, paperSizeMM: CGSize) -> CGPoint {
        let direction = CGPoint(
            x: physicalDirection.x / paperSizeMM.width,
            y: physicalDirection.y / paperSizeMM.height
        )
        let magnitude = max(hypot(Double(direction.x), Double(direction.y)), 0.000_001)
        return CGPoint(x: direction.x / CGFloat(magnitude), y: direction.y / CGFloat(magnitude))
    }

    func normalized(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(max(point.x, 0), 1), y: min(max(point.y, 0), 1))
    }

    func physical(_ point: CGPoint, paperSizeMM: CGSize) -> CGPoint {
        CGPoint(x: point.x * paperSizeMM.width, y: point.y * paperSizeMM.height)
    }

    func distance(_ first: CGPoint, _ second: CGPoint) -> Double {
        hypot(Double(first.x - second.x), Double(first.y - second.y))
    }

    func cross(_ first: CGPoint, _ second: CGPoint) -> CGFloat {
        first.x * second.y - first.y * second.x
    }

    func pointKey(_ point: CGPoint) -> String {
        String(format: "%020.12f|%020.12f", Double(point.x), Double(point.y))
    }

    func polygonOrder(_ lhs: DetectedPolygon, _ rhs: DetectedPolygon) -> Bool {
        if lhs.id != rhs.id { return lhs.id < rhs.id }
        return lhs.points.count < rhs.points.count
    }

    func matchOrder(
        _ lhs: EngineeringDrawingArrowAnnotation,
        _ rhs: EngineeringDrawingArrowAnnotation
    ) -> Bool {
        if lhs.confidence != rhs.confidence { return lhs.confidence > rhs.confidence }
        return lhs.id < rhs.id
    }
}
