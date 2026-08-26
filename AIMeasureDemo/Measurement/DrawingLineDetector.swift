import CoreGraphics
import CoreImage
import Foundation
import simd
import UIKit
import Vision

struct DetectedLineSegment: Identifiable, Equatable, Sendable {
    let id: Int
    let start: CGPoint
    let end: CGPoint
    let paperLengthMM: Double
    let confidence: Double
    let supportRatio: Double
    let fitRMSErrorMM: Double

    var midpoint: CGPoint {
        CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
    }
}

struct DetectedCircle: Identifiable, Equatable, Sendable {
    let id: Int
    let center: CGPoint
    let radiusX: CGFloat
    let radiusY: CGFloat
    let diameterMM: Double
    let confidence: Double
    let angularCoverage: Double
    let fitRMSErrorMM: Double
    let startAngleRadians: Double
    let endAngleRadians: Double
    let isCompleteCircle: Bool

    var circumferenceMM: Double { .pi * diameterMM }
}

struct DetectedPolygon: Identifiable, Equatable, Sendable {
    let id: Int
    let points: [CGPoint]
    let perimeterMM: Double
    let areaMM2: Double
    let confidence: Double
}

final class DrawingLineDetector {
    enum StraightLineBackend: String, Sendable {
        case hybrid
        case legacyRaster
        case mlsdTiny
    }

    struct Configuration: Sendable {
        var maximumImageDimension = 1_600
        var maximumRasterLineDimension = 1_000
        var maximumRasterPointCount = 60_000
        var houghAngleBinCount = 180
        var maximumHoughPeakCount = 90
        var simplificationEpsilon: Float = 0.002
        var maximumContourCount = 4_000
        var maximumCandidateCount = 3_000
        var maximumResultCount = 60
        var minimumLengthMM: Double = 8
        var maximumCollinearGapMM: Double = 22
        var maximumCollinearOffsetMM: Double = 1.8
        var maximumAngleDifferenceDegrees: Double = 4
        var pageFrameInsetMM: Double = 12
        var minimumCircleDiameterMM: Double = 12
        var textMaskPaddingMM: Double = 1.2
        var minimumTextHeight: Float = 0.008
        var rulerMinimumTickCount = 8
        var rulerSearchStartFraction: CGFloat = 0.68
        var straightLineBackend: StraightLineBackend = .hybrid

        static let `default` = Configuration()
    }

    struct DetectionResult: Sendable {
        let lines: [DetectedLineSegment]
        let circles: [DetectedCircle]
        let polygons: [DetectedPolygon]
        /// Geometry-only endpoint candidates. The semantic graph still exposes
        /// only arrows corroborated by a complete dimension association.
        let arrowCandidates: [EngineeringDrawingArrowAnnotation]
        let graph: EngineeringDrawingGraph
        let ignoredTextRegionCount: Int
        let excludedScaleRulerCount: Int
        let processingDuration: TimeInterval
    }

    enum DetectionError: LocalizedError {
        case imageCannotBeDecoded
        case contourDetectionFailed

        var errorDescription: String? {
            switch self {
            case .imageCannotBeDecoded: "无法读取矫正后的图纸图像。"
            case .contourDetectionFailed: "没有提取到可测量的直线，请提高拍摄清晰度或使用手动标点。"
            }
        }
    }

    private struct PhysicalSegment {
        var start: CGPoint
        var end: CGPoint

        var length: Double {
            hypot(Double(end.x - start.x), Double(end.y - start.y))
        }

        var canonicalized: Self {
            if start.x < end.x || (start.x == end.x && start.y <= end.y) {
                return self
            }
            return Self(start: end, end: start)
        }
    }

    private struct PhysicalCircle {
        var center: CGPoint
        var radius: Double
        var circularity: Double
        var angularCoverage: Double
        var fitRMSErrorMM: Double
        var confidence: Double
        var startAngleRadians: Double
        var endAngleRadians: Double
        var isCompleteCircle: Bool
    }

    private struct PhysicalPolygon {
        var points: [CGPoint]
        var perimeter: Double
        var area: Double
        var confidence: Double
    }

    private struct LineEvidence {
        var segment: PhysicalSegment
        var confidence: Double
        var supportRatio: Double
        var fitRMSErrorMM: Double
    }

    private struct PhysicalMaskRegion {
        let rect: CGRect
        let text: String
        let confidence: Double
        let semanticRect: CGRect?
        let masksGeometry: Bool

        init(
            rect: CGRect,
            text: String,
            confidence: Double = 0,
            semanticRect: CGRect? = nil,
            masksGeometry: Bool = true
        ) {
            self.rect = rect
            self.text = text
            self.confidence = confidence
            self.semanticRect = semanticRect
            self.masksGeometry = masksGeometry
        }
    }

    private struct DeclaredDimension {
        let valueMM: Double
        let labelRect: CGRect
    }

    private struct ProcessingTransfer: @unchecked Sendable {
        let image: UIImage
        let paperSizeMM: CGSize
        let configuration: Configuration
    }

    private let configuration: Configuration
    private let ciContext = CIContext(options: [.cacheIntermediates: false])

    init(configuration: Configuration = .default) {
        self.configuration = configuration
    }

    func detect(in image: UIImage, paperSizeMM: CGSize) async throws -> DetectionResult {
        let transfer = ProcessingTransfer(
            image: image,
            paperSizeMM: paperSizeMM,
            configuration: configuration
        )
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let detector = DrawingLineDetector(configuration: transfer.configuration)
            let result = try detector.process(transfer.image, paperSizeMM: transfer.paperSizeMM)
            try Task.checkCancellation()
            return result
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func process(_ image: UIImage, paperSizeMM: CGSize) throws -> DetectionResult {
        let startTime = ProcessInfo.processInfo.systemUptime
        guard paperSizeMM.width > 0,
              paperSizeMM.height > 0,
              let cgImage = image.cgImage else {
            throw DetectionError.imageCannotBeDecoded
        }

        // Text is a semantic exclusion mask, not geometry. Running OCR before contour
        // extraction prevents letter stems (for example the title's A, I and E) from
        // becoming short measurement segments.
        let textRegions = recognizeTextRegions(in: cgImage, paperSizeMM: paperSizeMM)

        // A photographed monitor produces coloured sub-pixel stripes and glare edges.
        // Removing chroma and applying a sub-pixel denoise pass keeps the dark drawing
        // strokes while suppressing most of that screen-only texture.
        let contourCGImage = makeContourInput(from: cgImage) ?? cgImage
        let request = VNDetectContoursRequest()
        request.maximumImageDimension = max(256, configuration.maximumImageDimension)
        request.contrastAdjustment = 1.05
        request.detectsDarkOnLight = true

        let handler = VNImageRequestHandler(cgImage: contourCGImage, orientation: .up)
        try handler.perform([request])
        guard let observation = request.results?.first else {
            throw DetectionError.contourDetectionFailed
        }

        let adaptiveMinimum = max(
            configuration.minimumLengthMM,
            Double(min(paperSizeMM.width, paperSizeMM.height)) * 0.025
        )
        let fragmentMinimum = max(1.25, adaptiveMinimum * 0.18)
        var candidates: [PhysicalSegment] = []
        candidates.reserveCapacity(1_200)
        var unmaskedRulerCandidates: [PhysicalSegment] = []
        unmaskedRulerCandidates.reserveCapacity(500)
        var circleCandidates: [PhysicalCircle] = []
        circleCandidates.reserveCapacity(12)
        var polygonCandidates: [PhysicalPolygon] = []
        polygonCandidates.reserveCapacity(24)
        // Small endpoint symbols have very different dimensions from displayable
        // object polygons. Keep them on an independent path so ordinary polygon
        // thresholds and the UI's largest-24 cap cannot discard arrowheads.
        var endpointMarkPolygonCandidates: [PhysicalPolygon] = []
        endpointMarkPolygonCandidates.reserveCapacity(160)
        var sampledContours: [[CGPoint]] = []
        sampledContours.reserveCapacity(80)

        let contourLimit = min(observation.contourCount, configuration.maximumContourCount)
        for index in 0..<contourLimit {
            guard let contour = try? observation.contour(at: index) else { continue }

            let rawPoints = contour.normalizedPoints
            let sampleStep = max(1, rawPoints.count / 180)
            var physicalSamples: [CGPoint] = []
            physicalSamples.reserveCapacity(min(rawPoints.count, 180))
            for pointIndex in stride(from: 0, to: rawPoints.count, by: sampleStep) {
                let point = rawPoints[pointIndex]
                physicalSamples.append(
                    CGPoint(
                        x: CGFloat(point.x) * paperSizeMM.width,
                        y: (1 - CGFloat(point.y)) * paperSizeMM.height
                    )
                )
            }

            var polygonSegments: [PhysicalSegment] = []
            var orderedPolygonPoints: [CGPoint] = []
            if let polygon = try? contour.polygonApproximation(
                epsilon: configuration.simplificationEpsilon
            ) {
                let points = polygon.normalizedPoints
                if points.count >= 2 {
                    polygonSegments.reserveCapacity(points.count)
                    orderedPolygonPoints.reserveCapacity(points.count)
                    for pointIndex in 0..<points.count {
                        let nextIndex = pointIndex + 1 == points.count ? 0 : pointIndex + 1
                        let first = points[pointIndex]
                        let second = points[nextIndex]
                        orderedPolygonPoints.append(
                            CGPoint(
                                x: CGFloat(first.x) * paperSizeMM.width,
                                y: (1 - CGFloat(first.y)) * paperSizeMM.height
                            )
                        )
                        let physical = PhysicalSegment(
                            start: CGPoint(
                                x: CGFloat(first.x) * paperSizeMM.width,
                                y: (1 - CGFloat(first.y)) * paperSizeMM.height
                            ),
                            end: CGPoint(
                                x: CGFloat(second.x) * paperSizeMM.width,
                                y: (1 - CGFloat(second.y)) * paperSizeMM.height
                            )
                        )
                        if physical.length >= fragmentMinimum, physical.length.isFinite {
                            polygonSegments.append(physical.canonicalized)
                        }
                    }
                }
            }
            unmaskedRulerCandidates.append(contentsOf: polygonSegments)

            if isTextContour(physicalSamples, textRegions: textRegions) {
                continue
            }
            if physicalSamples.count >= 24, sampledContours.count < 160 {
                sampledContours.append(physicalSamples)
            }

            if let endpointMark = fittedEndpointMark(from: orderedPolygonPoints) {
                endpointMarkPolygonCandidates.append(endpointMark)
            }

            if let circle = fittedCircle(
                from: rawPoints,
                paperSizeMM: paperSizeMM
            ) {
                circleCandidates.append(circle)
                continue
            }

            if let polygon = fittedPolygon(
                from: orderedPolygonPoints,
                paperSizeMM: paperSizeMM
            ) {
                polygonCandidates.append(polygon)
            }

            for canonical in polygonSegments {
                if !isTextSegment(canonical, textRegions: textRegions) {
                    candidates.append(canonical)
                }
            }
        }

        let contourCandidates = candidates
        var lineEvidence: [LineEvidence] = []
        var usesChromaticGeometry = false
        switch configuration.straightLineBackend {
        case .hybrid:
            let neuralCandidates = (try? MLSDLineDetector().detect(in: cgImage)) ?? []
            let neuralPhysical = neuralCandidates.compactMap { candidate -> PhysicalSegment? in
                let segment = PhysicalSegment(
                    start: CGPoint(
                        x: candidate.start.x * paperSizeMM.width,
                        y: candidate.start.y * paperSizeMM.height
                    ),
                    end: CGPoint(
                        x: candidate.end.x * paperSizeMM.width,
                        y: candidate.end.y * paperSizeMM.height
                    )
                ).canonicalized
                guard segment.length >= fragmentMinimum,
                      !isTextSegment(segment, textRegions: textRegions) else { return nil }
                return segment
            }
            let seeds: [[NSNumber]] = neuralCandidates.map { candidate in
                [
                    NSNumber(value: Double(candidate.start.x)),
                    NSNumber(value: Double(candidate.start.y)),
                    NSNumber(value: Double(candidate.end.x)),
                    NSNumber(value: Double(candidate.end.y))
                ]
            }
            let refined = OpenCVDocumentScanner.detectLineSegments(
                in: image,
                seedSegments: seeds
            )
            let averagePixelsPerMM = (
                Double(cgImage.width) / Double(paperSizeMM.width)
                    + Double(cgImage.height) / Double(paperSizeMM.height)
            ) / 2
            lineEvidence = refined.compactMap { result in
                let segment = PhysicalSegment(
                    start: CGPoint(
                        x: result.startX * paperSizeMM.width,
                        y: result.startY * paperSizeMM.height
                    ),
                    end: CGPoint(
                        x: result.endX * paperSizeMM.width,
                        y: result.endY * paperSizeMM.height
                    )
                ).canonicalized
                guard segment.length >= fragmentMinimum,
                      !isTextSegment(segment, textRegions: textRegions) else { return nil }
                return LineEvidence(
                    segment: segment,
                    confidence: Double(result.confidence),
                    supportRatio: Double(result.supportRatio),
                    fitRMSErrorMM: Double(result.rmsErrorPixels) / max(averagePixelsPerMM, 0.001)
                )
            }
            // Preserve M-LSD topology through grouping. Even a sub-millimetre endpoint
            // shift can change which nearby stroke edges merge. OpenCV snapping is
            // therefore applied only after grouping, immediately before measurement.
            candidates = neuralPhysical
            if candidates.isEmpty {
                candidates = lineEvidence
                    .filter { $0.confidence >= 0.62 && $0.supportRatio >= 0.58 }
                    .map(\.segment)
            }
            if candidates.isEmpty {
                candidates = contourCandidates
            }

        case .mlsdTiny:
            // M-LSD produces whole endpoint pairs directly instead of turning each
            // contour edge or Hough peak into a measurement. This removes the least
            // stable part of the old pipeline while retaining every semantic and
            // physical filter below.
            let neuralCandidates = (try? MLSDLineDetector().detect(in: cgImage)) ?? []
            candidates = neuralCandidates.compactMap { candidate in
                let segment = PhysicalSegment(
                    start: CGPoint(
                        x: candidate.start.x * paperSizeMM.width,
                        y: candidate.start.y * paperSizeMM.height
                    ),
                    end: CGPoint(
                        x: candidate.end.x * paperSizeMM.width,
                        y: candidate.end.y * paperSizeMM.height
                    )
                ).canonicalized
                guard segment.length >= fragmentMinimum,
                      !isTextSegment(segment, textRegions: textRegions) else { return nil }
                return segment
            }
            // A missing/corrupt model must not break manual measurement or circle
            // recognition. The contour fallback is intentionally lightweight and is
            // not the legacy multi-resolution Hough path being replaced.
            if candidates.isEmpty {
                candidates = contourCandidates
            }

        case .legacyRaster:
            let rasterCandidates = detectRasterLines(
                in: contourCGImage,
                paperSizeMM: paperSizeMM,
                textRegions: textRegions,
                minimumLengthMM: max(3, fragmentMinimum * 1.4),
                maximumDimension: configuration.maximumRasterLineDimension
            )
            let coarseRasterCandidates = detectRasterLines(
                in: contourCGImage,
                paperSizeMM: paperSizeMM,
                textRegions: textRegions,
                minimumLengthMM: max(3, fragmentMinimum * 1.4),
                maximumDimension: min(640, configuration.maximumRasterLineDimension)
            )
            let blueInkImage = makeBlueInkMask(from: cgImage)
            let blueRasterCandidates = blueInkImage.map {
                detectRasterLines(
                    in: $0,
                    paperSizeMM: paperSizeMM,
                    textRegions: textRegions,
                    minimumLengthMM: max(3, fragmentMinimum * 1.4),
                    maximumDimension: configuration.maximumRasterLineDimension
                )
            } ?? []
            let coarseBlueRasterCandidates = blueInkImage.map {
                detectRasterLines(
                    in: $0,
                    paperSizeMM: paperSizeMM,
                    textRegions: textRegions,
                    minimumLengthMM: max(3, fragmentMinimum * 1.4),
                    maximumDimension: min(640, configuration.maximumRasterLineDimension)
                )
            } ?? []
            // Hough voting is deliberately a recall tool, not an authority. Screen
            // moire can create a convincing peak at one resolution, but it normally
            // shifts or disappears after a second downsample.
            let confirmedRasterCandidates = rasterCandidates.filter { raster in
                let coarseSupport = contourSupportLength(
                    for: raster,
                    contourSegments: coarseRasterCandidates
                )
                return coarseSupport >= min(24, max(10, raster.length * 0.32))
            }
            let confirmedBlueRasterCandidates = blueRasterCandidates.filter { raster in
                let coarseSupport = contourSupportLength(
                    for: raster,
                    contourSegments: coarseBlueRasterCandidates
                )
                return coarseSupport >= min(18, max(8, raster.length * 0.26))
            }
            let confirmedCoarseBlueCandidates = coarseBlueRasterCandidates.filter { raster in
                let fineSupport = contourSupportLength(
                    for: raster,
                    contourSegments: blueRasterCandidates
                )
                return fineSupport >= min(18, max(8, raster.length * 0.26))
            }
            let confirmedBlueGeometry = confirmedBlueRasterCandidates
                + confirmedCoarseBlueCandidates
            let chromaticGeometry = mergeChromaticSegments(confirmedBlueGeometry)
                .filter { $0.length >= max(adaptiveMinimum, Double(paperSizeMM.width) * 0.18) }
                .filter { !isLikelyPageFrame($0, paperSizeMM: paperSizeMM) }
            let structuralChromaticGeometry = suppressRepeatedVerticalScreenTexture(
                chromaticGeometry,
                evidence: confirmedBlueGeometry,
                paperSizeMM: paperSizeMM
            )
            usesChromaticGeometry = structuralChromaticGeometry.count >= 2
            if usesChromaticGeometry {
                candidates = structuralChromaticGeometry
            } else {
                let confirmedRasterGeometry = deduplicatedParallelSegments(
                    confirmedBlueRasterCandidates + confirmedRasterCandidates
                )
                candidates = confirmedRasterGeometry.isEmpty
                    ? contourCandidates
                    : confirmedRasterGeometry
            }
        }

        // The robust fit exists only to recover a circle split into arcs by crossing
        // construction lines. Once Vision supplies a closed-circle fit, running the
        // recovery pass as well can hallucinate several smaller circles from those same
        // arcs and crossings.
        if circleCandidates.isEmpty {
            circleCandidates.append(
                contentsOf: robustCircleFits(
                    from: sampledContours,
                    paperSizeMM: paperSizeMM,
                    maximumCount: 2
                )
            )
        }
        let physicalCircles = deduplicatedCircles(circleCandidates)
        let physicalPolygons = deduplicatedPolygons(polygonCandidates)
        // Dense drawings can contain thousands of tiny closed contours. Prefer
        // the smallest endpoint-sized marks and bound the quadratic polygon
        // deduplication work before the UI-independent arrow pass.
        let boundedEndpointMarkCandidates = endpointMarkPolygonCandidates
            .sorted { lhs, rhs in
                if lhs.area != rhs.area { return lhs.area < rhs.area }
                return lhs.perimeter < rhs.perimeter
            }
            .prefix(640)
        let physicalEndpointMarkPolygons = deduplicatedPolygons(
            Array(boundedEndpointMarkCandidates)
        )
        candidates.removeAll { segment in
            isLikelyArcFragment(segment, circles: physicalCircles)
        }

        // A printed verification ruler is a calibration object: its baseline and dense,
        // regular ticks must be handled as one region instead of dozens of measurements.
        let scaleRulerRegions = detectScaleRulerRegions(
            in: candidates + contourCandidates + unmaskedRulerCandidates,
            paperSizeMM: paperSizeMM
        )
        candidates.removeAll { segment in
            scaleRulerRegions.contains { region in
                segmentMostlyInside(segment, rect: region.rect)
            }
        }

        guard !candidates.isEmpty || !physicalCircles.isEmpty || !physicalPolygons.isEmpty else {
            throw DetectionError.contourDetectionFailed
        }

        // Dense artwork can generate tens of thousands of contour edges. Keeping only
        // the longest candidates makes collinear merging bounded and prevents another
        // post-capture stall while preserving the structural drawing lines users need.
        let prioritizedCandidates = candidates
            .sorted { $0.length > $1.length }
            .prefix(max(1, configuration.maximumCandidateCount))
        let declaredDimensions = declaredLinearDimensions(in: textRegions)
        let primaryLines = Array(deduplicatedParallelSegments(
            mergeCollinearSegments(Array(prioritizedCandidates))
        )
            .filter { $0.length >= adaptiveMinimum }
            .filter { !isLikelyPageFrame($0, paperSizeMM: paperSizeMM) }
            .sorted { $0.length > $1.length }
            .prefix(max(1, configuration.maximumResultCount)))
        var merged = primaryLines
        if configuration.straightLineBackend == .hybrid {
            let supplements = conservativeSupplementalLines(
                from: lineEvidence,
                primaryLines: primaryLines,
                contourSegments: contourCandidates,
                circles: physicalCircles,
                rulerRegions: scaleRulerRegions,
                declaredDimensions: declaredDimensions,
                paperSizeMM: paperSizeMM,
                minimumLengthMM: adaptiveMinimum,
                maximumCount: min(
                    4,
                    max(0, min(configuration.maximumResultCount, 12) - primaryLines.count)
                )
            )
            merged.append(contentsOf: supplements)
            merged.sort { $0.length > $1.length }
        }

        let metricScale = usesChromaticGeometry
            ? drawingMetricScale(
                declaredDimensions: declaredDimensions,
                segments: Array(merged)
            )
            : 1

        let lines = merged.enumerated().map { index, line in
            let evidenceRefined = finalRefinement(for: line, evidence: lineEvidence)
            // Neural/raster detectors often stop a few pixels inside a stroke. Refit
            // the accepted span against the original contour evidence so manual snap
            // anchors land on the visible engineering endpoint, while keeping the
            // existing bounded-extension and collinearity guards.
            let measuredLine = contourExtendedSegment(
                evidenceRefined,
                contourSegments: contourCandidates
            )
            let calibratedLength = measuredLine.length * metricScale
            let declaredLength = matchingDeclaredDimension(
                for: measuredLine,
                calibratedLength: calibratedLength,
                declaredDimensions: declaredDimensions
            )
            let quality = lineQuality(
                for: measuredLine,
                evidence: lineEvidence,
                contourSegments: contourCandidates
            )
            return DetectedLineSegment(
                id: index,
                start: CGPoint(
                    x: min(max(measuredLine.start.x / paperSizeMM.width, 0), 1),
                    y: min(max(measuredLine.start.y / paperSizeMM.height, 0), 1)
                ),
                end: CGPoint(
                    x: min(max(measuredLine.end.x / paperSizeMM.width, 0), 1),
                    y: min(max(measuredLine.end.y / paperSizeMM.height, 0), 1)
                ),
                paperLengthMM: declaredLength ?? calibratedLength,
                confidence: quality.confidence,
                supportRatio: quality.supportRatio,
                fitRMSErrorMM: quality.fitRMSErrorMM
            )
        }

        let circles = physicalCircles
            .sorted { $0.radius > $1.radius }
            .enumerated()
            .map { index, circle in
                DetectedCircle(
                    id: index,
                    center: CGPoint(
                        x: min(max(circle.center.x / paperSizeMM.width, 0), 1),
                        y: min(max(circle.center.y / paperSizeMM.height, 0), 1)
                    ),
                    radiusX: CGFloat(circle.radius) / paperSizeMM.width,
                    radiusY: CGFloat(circle.radius) / paperSizeMM.height,
                    diameterMM: circle.radius * 2 * metricScale,
                    confidence: circle.confidence,
                    angularCoverage: circle.angularCoverage,
                    fitRMSErrorMM: circle.fitRMSErrorMM * metricScale,
                    startAngleRadians: circle.startAngleRadians,
                    endAngleRadians: circle.endAngleRadians,
                    isCompleteCircle: circle.isCompleteCircle
                )
            }

        let polygons = physicalPolygons
            .sorted { $0.area > $1.area }
            .prefix(24)
            .enumerated()
            .map { index, polygon in
                DetectedPolygon(
                    id: index,
                    points: polygon.points.map { point in
                        CGPoint(
                            x: min(max(point.x / paperSizeMM.width, 0), 1),
                            y: min(max(point.y / paperSizeMM.height, 0), 1)
                        )
                    },
                    perimeterMM: polygon.perimeter * metricScale,
                    areaMM2: polygon.area * metricScale * metricScale,
                    confidence: polygon.confidence
                )
            }

        let textAnnotations: [EngineeringDrawingTextAnnotation] = textRegions.enumerated().compactMap { index, region in
            guard !region.text.isEmpty,
                  let physicalRect = region.semanticRect else { return nil }
            let normalizedRect = CGRect(
                x: min(max(physicalRect.minX / paperSizeMM.width, 0), 1),
                y: min(max(physicalRect.minY / paperSizeMM.height, 0), 1),
                width: min(max(physicalRect.width / paperSizeMM.width, 0), 1),
                height: min(max(physicalRect.height / paperSizeMM.height, 0), 1)
            ).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !normalizedRect.isNull,
                  normalizedRect.width > 0,
                  normalizedRect.height > 0 else { return nil }
            return EngineeringDrawingTextAnnotation(
                id: "text:\(index)",
                text: region.text,
                boundingBox: normalizedRect,
                confidence: region.confidence
            )
        }
        let endpointPoints = lines.flatMap { line -> [CGPoint] in
            [
                CGPoint(x: line.start.x * paperSizeMM.width, y: line.start.y * paperSizeMM.height),
                CGPoint(x: line.end.x * paperSizeMM.width, y: line.end.y * paperSizeMM.height)
            ]
        }
        let localMarkerSegments = deduplicatedParallelSegments(
            contourCandidates.filter { segment in
                guard segment.length >= 0.75, segment.length <= 12 else { return false }
                return endpointPoints.contains { endpoint in
                    let dx = Double(segment.end.x - segment.start.x)
                    let dy = Double(segment.end.y - segment.start.y)
                    let denominator = max(dx * dx + dy * dy, 0.000_001)
                    let projection = min(1, max(0, (
                        Double(endpoint.x - segment.start.x) * dx
                            + Double(endpoint.y - segment.start.y) * dy
                    ) / denominator))
                    let closest = CGPoint(
                        x: segment.start.x + CGFloat(projection) * (segment.end.x - segment.start.x),
                        y: segment.start.y + CGFloat(projection) * (segment.end.y - segment.start.y)
                    )
                    return hypot(Double(endpoint.x - closest.x), Double(endpoint.y - closest.y)) <= 3.0
                }
            }
        ).prefix(480)
        let markerStrokes = localMarkerSegments.enumerated().map { index, segment in
            EngineeringDrawingStrokeEvidence(
                id: "contour-stroke:\(index)",
                start: CGPoint(
                    x: min(max(segment.start.x / paperSizeMM.width, 0), 1),
                    y: min(max(segment.start.y / paperSizeMM.height, 0), 1)
                ),
                end: CGPoint(
                    x: min(max(segment.end.x / paperSizeMM.width, 0), 1),
                    y: min(max(segment.end.y / paperSizeMM.height, 0), 1)
                ),
                confidence: 0.82
            )
        }
        let markerPolygons = physicalEndpointMarkPolygons
            .sorted { lhs, rhs in
                if lhs.area != rhs.area { return lhs.area < rhs.area }
                return lhs.perimeter < rhs.perimeter
            }
            .prefix(320)
            .enumerated()
            .map { index, polygon in
                DetectedPolygon(
                    id: -(index + 1),
                    points: polygon.points.map { point in
                        CGPoint(
                            x: min(max(point.x / paperSizeMM.width, 0), 1),
                            y: min(max(point.y / paperSizeMM.height, 0), 1)
                        )
                    },
                    perimeterMM: polygon.perimeter,
                    areaMM2: polygon.area,
                    confidence: polygon.confidence
                )
            }
        let arrowAnnotations = EngineeringDrawingArrowDetector().detect(
            lines: lines,
            polygons: markerPolygons,
            strokes: markerStrokes,
            paperSizeMM: paperSizeMM
        )
        let graph = EngineeringDrawingSemanticParser().parse(
            lines: lines,
            circles: circles,
            polygons: Array(polygons),
            textAnnotations: textAnnotations,
            arrowAnnotations: arrowAnnotations,
            paperSizeMM: paperSizeMM
        )

        return DetectionResult(
            lines: lines,
            circles: circles,
            polygons: Array(polygons),
            arrowCandidates: arrowAnnotations,
            graph: graph,
            ignoredTextRegionCount: textRegions.count,
            excludedScaleRulerCount: scaleRulerRegions.count,
            processingDuration: ProcessInfo.processInfo.systemUptime - startTime
        )
    }

    private func recognizeTextRegions(
        in image: CGImage,
        paperSizeMM: CGSize
    ) -> [PhysicalMaskRegion] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.minimumTextHeight = configuration.minimumTextHeight

        let handler = VNImageRequestHandler(cgImage: image, orientation: .up)
        guard (try? handler.perform([request])) != nil else { return [] }

        let padding = CGFloat(max(0, configuration.textMaskPaddingMM))
        return (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first,
                  candidate.confidence >= 0.32 else { return nil }
            let alphanumericCount = candidate.string.unicodeScalars.reduce(into: 0) {
                if CharacterSet.alphanumerics.contains($1) { $0 += 1 }
            }
            let containsDigit = candidate.string.unicodeScalars.contains {
                CharacterSet.decimalDigits.contains($0)
            }
            // A lone low-contrast stroke is sometimes OCR'd as “I” or “1”. Requiring
            // two characters for geometry masking prevents OCR itself from erasing a
            // real line. A high-confidence single digit is still retained for the
            // semantic graph, where topology must corroborate it as a dimension.
            let isSingleDigitSemanticCandidate = alphanumericCount == 1
                && containsDigit
                && candidate.confidence >= 0.72
            guard alphanumericCount >= 2 || isSingleDigitSemanticCandidate else { return nil }
            let box = observation.boundingBox
            let semanticRect = CGRect(
                x: box.minX * paperSizeMM.width,
                y: (1 - box.maxY) * paperSizeMM.height,
                width: box.width * paperSizeMM.width,
                height: box.height * paperSizeMM.height
            )
            let rect = semanticRect.insetBy(dx: -padding, dy: -padding)
            guard rect.width > 0,
                  rect.height > 0,
                  rect.height < paperSizeMM.height * 0.14 else { return nil }
            return PhysicalMaskRegion(
                rect: rect,
                text: candidate.string,
                confidence: Double(candidate.confidence),
                semanticRect: semanticRect,
                masksGeometry: alphanumericCount >= 2
            )
        }
    }

    /// Isolates saturated blue/cyan drawing ink before line voting. A photographed
    /// monitor can make a thin blue stroke only a few luminance levels darker than its
    /// background, while its blue-channel excess remains stable. The two-resolution
    /// confirmation later rejects the much finer RGB sub-pixel stripes from the screen.
    private func makeBlueInkMask(from image: CGImage) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 1, height > 1 else { return nil }
        var rgba = Array(repeating: UInt8(255), count: width * height * 4)
        let rendered = rgba.withUnsafeMutableBytes { bytes -> Bool in
            guard let baseAddress = bytes.baseAddress,
                  let context = CGContext(
                    data: baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue
                        | CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return false }
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return nil }

        var mask = Array(repeating: UInt8(255), count: width * height)
        for index in 0..<(width * height) {
            let red = Int(rgba[index * 4])
            let green = Int(rgba[index * 4 + 1])
            let blue = Int(rgba[index * 4 + 2])
            let blueExcess = blue - max(red, green)
            if blueExcess >= 8, blue <= 238, min(red, green) <= 225 {
                mask[index] = 0
            }
        }
        guard let provider = CGDataProvider(data: Data(mask) as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    private func makeContourInput(from image: CGImage) -> CGImage? {
        let source = CIImage(cgImage: image)
        let grayscale = source.applyingFilter(
            "CIColorControls",
            parameters: [
                kCIInputSaturationKey: 0,
                kCIInputContrastKey: 1.04
            ]
        )
        let denoised = grayscale.applyingFilter(
            "CINoiseReduction",
            parameters: [
                "inputNoiseLevel": 0.025,
                "inputSharpness": 0.25
            ]
        )
        return ciContext.createCGImage(denoised, from: source.extent)
    }

    /// Pixel-domain line detection for weak, glare-interrupted drawing strokes.
    ///
    /// A local background estimate makes the threshold insensitive to broad highlights.
    /// Hough voting then recovers the shared direction of a line even when part of it is
    /// washed out, while the final support/coverage check rejects accidental alignments.
    private func detectRasterLines(
        in image: CGImage,
        paperSizeMM: CGSize,
        textRegions: [PhysicalMaskRegion],
        minimumLengthMM: Double,
        maximumDimension: Int
    ) -> [PhysicalSegment] {
        struct RasterPoint {
            let x: Int
            let y: Int
            let normalAngle: Double
        }
        struct HoughPeak {
            let theta: Int
            let rho: Int
            let votes: Int
        }
        struct ProjectionRun {
            let start: Double
            let end: Double
            let support: Int
        }

        let sourceLongEdge = max(image.width, image.height)
        guard sourceLongEdge > 0 else { return [] }
        let targetLongEdge = min(
            max(320, maximumDimension),
            sourceLongEdge
        )
        let scale = Double(targetLongEdge) / Double(sourceLongEdge)
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        var pixels = Array(repeating: UInt8(255), count: width * height)
        let drewImage = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let baseAddress = bytes.baseAddress,
                  let context = CGContext(
                    data: baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width,
                    space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return false }
            context.interpolationQuality = .medium
            // Store row zero as the visual top of the UIImage so OCR masks and paper
            // coordinates share the same convention.
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drewImage else { return [] }

        var textMask = Array(repeating: false, count: width * height)
        for region in textRegions where region.masksGeometry {
            let minimumX = max(0, Int((region.rect.minX / paperSizeMM.width * CGFloat(width)).rounded(.down)))
            let maximumX = min(width - 1, Int((region.rect.maxX / paperSizeMM.width * CGFloat(width)).rounded(.up)))
            let minimumY = max(0, Int((region.rect.minY / paperSizeMM.height * CGFloat(height)).rounded(.down)))
            let maximumY = min(height - 1, Int((region.rect.maxY / paperSizeMM.height * CGFloat(height)).rounded(.up)))
            guard minimumX <= maximumX, minimumY <= maximumY else { continue }
            for y in minimumY...maximumY {
                let row = y * width
                for x in minimumX...maximumX {
                    textMask[row + x] = true
                }
            }
        }

        let integralWidth = width + 1
        var integral = Array(repeating: 0, count: integralWidth * (height + 1))
        for y in 0..<height {
            var rowSum = 0
            let sourceRow = y * width
            let integralRow = (y + 1) * integralWidth
            let previousRow = y * integralWidth
            for x in 0..<width {
                rowSum += Int(pixels[sourceRow + x])
                integral[integralRow + x + 1] = integral[previousRow + x + 1] + rowSum
            }
        }

        let localRadius = max(6, Int((Double(max(width, height)) / 1_000 * 9).rounded()))
        let angleCount = max(90, configuration.houghAngleBinCount)
        var darkPoints: [RasterPoint] = []
        darkPoints.reserveCapacity(min(configuration.maximumRasterPointCount * 2, width * height / 8))
        for y in 1..<(height - 1) {
            let minimumY = max(0, y - localRadius)
            let maximumY = min(height - 1, y + localRadius)
            for x in 1..<(width - 1) {
                let index = y * width + x
                guard !textMask[index] else { continue }
                let minimumX = max(0, x - localRadius)
                let maximumX = min(width - 1, x + localRadius)
                let x0 = minimumX
                let x1 = maximumX + 1
                let y0 = minimumY
                let y1 = maximumY + 1
                let sum = integral[y1 * integralWidth + x1]
                    - integral[y0 * integralWidth + x1]
                    - integral[y1 * integralWidth + x0]
                    + integral[y0 * integralWidth + x0]
                let count = max(1, (x1 - x0) * (y1 - y0))
                let localMean = sum / count
                let value = Int(pixels[index])
                if value <= 218, localMean - value >= 18 {
                    let gradientX = Double(Int(pixels[index + 1]) - Int(pixels[index - 1]))
                    let gradientY = Double(
                        Int(pixels[index + width]) - Int(pixels[index - width])
                    )
                    guard hypot(gradientX, gradientY) >= 14 else { continue }
                    var angle = atan2(gradientY, gradientX)
                    if angle < 0 { angle += .pi }
                    if angle >= .pi { angle -= .pi }
                    darkPoints.append(RasterPoint(x: x, y: y, normalAngle: angle))
                }
            }
        }
        guard !darkPoints.isEmpty else { return [] }

        let samplingStep = max(
            1,
            Int(ceil(Double(darkPoints.count) / Double(max(1, configuration.maximumRasterPointCount))))
        )
        let points = stride(from: 0, to: darkPoints.count, by: samplingStep).map { darkPoints[$0] }
        var cosine = Array(repeating: 0.0, count: angleCount)
        var sine = Array(repeating: 0.0, count: angleCount)
        for theta in 0..<angleCount {
            let radians = Double(theta) / Double(angleCount) * .pi
            cosine[theta] = cos(radians)
            sine[theta] = sin(radians)
        }

        let diagonal = Int(ceil(hypot(Double(width), Double(height))))
        let rhoCount = diagonal * 2 + 1
        var accumulator = Array(repeating: UInt16(0), count: angleCount * rhoCount)
        for point in points {
            let x = Double(point.x)
            let y = Double(point.y)
            let preferredTheta = Int(
                (point.normalAngle / .pi * Double(angleCount)).rounded()
            ) % angleCount
            for thetaOffset in -2...2 {
                let theta = (preferredTheta + thetaOffset + angleCount) % angleCount
                let rho = Int((x * cosine[theta] + y * sine[theta]).rounded()) + diagonal
                guard rho >= 0, rho < rhoCount else { continue }
                let index = theta * rhoCount + rho
                if accumulator[index] < .max {
                    accumulator[index] += 1
                }
            }
        }

        let pixelsPerMM = (
            Double(width) / Double(paperSizeMM.width)
                + Double(height) / Double(paperSizeMM.height)
        ) / 2
        let minimumPixels = max(10, minimumLengthMM * pixelsPerMM)
        let minimumVotes = max(8, Int(minimumPixels * 0.25 / Double(samplingStep)))
        var peaks: [HoughPeak] = []
        peaks.reserveCapacity(240)
        for theta in 0..<angleCount {
            for rhoIndex in 2..<(rhoCount - 2) {
                let votes = Int(accumulator[theta * rhoCount + rhoIndex])
                guard votes >= minimumVotes else { continue }
                var isMaximum = true
                for thetaOffset in -1...1 where isMaximum {
                    let neighbourTheta = (theta + thetaOffset + angleCount) % angleCount
                    for rhoOffset in -2...2 {
                        if thetaOffset == 0, rhoOffset == 0 { continue }
                        if accumulator[neighbourTheta * rhoCount + rhoIndex + rhoOffset]
                            > accumulator[theta * rhoCount + rhoIndex] {
                            isMaximum = false
                            break
                        }
                    }
                }
                if isMaximum {
                    peaks.append(HoughPeak(theta: theta, rho: rhoIndex - diagonal, votes: votes))
                }
            }
        }

        let sortedPeaks = peaks.sorted { $0.votes > $1.votes }
        var acceptedPeaks: [HoughPeak] = []
        acceptedPeaks.reserveCapacity(configuration.maximumHoughPeakCount)
        for peak in sortedPeaks {
            let duplicatesExisting = acceptedPeaks.contains { existing in
                let rawDifference = abs(existing.theta - peak.theta)
                let angleDifference = min(rawDifference, angleCount - rawDifference)
                return angleDifference <= 2 && abs(existing.rho - peak.rho) <= 4
            }
            guard !duplicatesExisting else { continue }
            acceptedPeaks.append(peak)
            if acceptedPeaks.count >= configuration.maximumHoughPeakCount { break }
        }

        let maximumGapPixels = max(10, configuration.maximumCollinearGapMM * pixelsPerMM)
        var segments: [PhysicalSegment] = []
        segments.reserveCapacity(acceptedPeaks.count * 2)
        for peak in acceptedPeaks {
            let normalX = cosine[peak.theta]
            let normalY = sine[peak.theta]
            let directionX = -normalY
            let directionY = normalX
            let projections = points.compactMap { point -> Double? in
                let distance = abs(Double(point.x) * normalX + Double(point.y) * normalY - Double(peak.rho))
                guard distance <= 2.4 else { return nil }
                return Double(point.x) * directionX + Double(point.y) * directionY
            }.sorted()
            guard !projections.isEmpty else { continue }

            let continuousGapPixels = 3.5
            let minimumRunPixels = max(5, pixelsPerMM * 1.4)
            var runs: [ProjectionRun] = []
            var runStart = projections[0]
            var previous = projections[0]
            var runSupport = 1
            func finishRun() {
                if previous - runStart >= minimumRunPixels, runSupport >= 4 {
                    runs.append(
                        ProjectionRun(start: runStart, end: previous, support: runSupport)
                    )
                }
            }
            for projection in projections.dropFirst() {
                if projection - previous > continuousGapPixels {
                    finishRun()
                    runStart = projection
                    runSupport = 1
                } else if projection - previous >= 0.75 {
                    runSupport += 1
                }
                previous = projection
            }
            finishRun()
            guard let firstRun = runs.first else { continue }

            var groupStart = firstRun.start
            var groupEnd = firstRun.end
            var groupSupport = firstRun.support
            func appendGroup() {
                let lengthPixels = groupEnd - groupStart
                guard lengthPixels >= minimumPixels,
                      Double(groupSupport) / max(lengthPixels, 1) >= 0.34 else { return }
                let startPixel = CGPoint(
                    x: Double(peak.rho) * normalX + groupStart * directionX,
                    y: Double(peak.rho) * normalY + groupStart * directionY
                )
                let endPixel = CGPoint(
                    x: Double(peak.rho) * normalX + groupEnd * directionX,
                    y: Double(peak.rho) * normalY + groupEnd * directionY
                )
                let segment = PhysicalSegment(
                    start: CGPoint(
                        x: startPixel.x / CGFloat(width) * paperSizeMM.width,
                        y: startPixel.y / CGFloat(height) * paperSizeMM.height
                    ),
                    end: CGPoint(
                        x: endPixel.x / CGFloat(width) * paperSizeMM.width,
                        y: endPixel.y / CGFloat(height) * paperSizeMM.height
                    )
                ).canonicalized
                guard segment.start.x >= -1,
                      segment.end.x <= paperSizeMM.width + 1,
                      segment.start.y >= -1,
                      segment.end.y <= paperSizeMM.height + 1 else { return }
                segments.append(segment)
            }

            for run in runs.dropFirst() {
                if run.start - groupEnd <= maximumGapPixels {
                    groupEnd = run.end
                    groupSupport += run.support
                } else {
                    appendGroup()
                    groupStart = run.start
                    groupEnd = run.end
                    groupSupport = run.support
                }
            }
            appendGroup()
        }
        return deduplicatedParallelSegments(segments)
    }

    private func isTextContour(
        _ points: [CGPoint],
        textRegions: [PhysicalMaskRegion]
    ) -> Bool {
        let masks = textRegions.filter(\.masksGeometry)
        guard !masks.isEmpty, !points.isEmpty else { return false }
        let insideCount = points.reduce(into: 0) { count, point in
            if masks.contains(where: { $0.rect.contains(point) }) {
                count += 1
            }
        }
        return Double(insideCount) / Double(points.count) >= 0.55
    }

    /// Amount of independently observed contour ink supporting a proposed raster line.
    /// Overlapping projected intervals are unioned so the two edges of one printed
    /// stroke do not artificially double its support.
    private func contourSupportLength(
        for line: PhysicalSegment,
        contourSegments: [PhysicalSegment]
    ) -> Double {
        guard line.length > 0 else { return 0 }
        let directionX = Double(line.end.x - line.start.x) / line.length
        let directionY = Double(line.end.y - line.start.y) / line.length
        let maximumAngle = max(3, configuration.maximumAngleDifferenceDegrees) * .pi / 180
        let maximumOffset = max(1.2, configuration.maximumCollinearOffsetMM)
        var intervals: [(start: Double, end: Double)] = []
        intervals.reserveCapacity(24)

        for contour in contourSegments where contour.length >= 1.5 {
            let contourDirectionX = Double(contour.end.x - contour.start.x) / contour.length
            let contourDirectionY = Double(contour.end.y - contour.start.y) / contour.length
            guard abs(
                directionX * contourDirectionX + directionY * contourDirectionY
            ) >= cos(maximumAngle) else { continue }

            func offset(_ point: CGPoint) -> Double {
                abs(
                    Double(point.x - line.start.x) * directionY
                        - Double(point.y - line.start.y) * directionX
                )
            }
            guard min(offset(contour.start), offset(contour.end)) <= maximumOffset,
                  max(offset(contour.start), offset(contour.end)) <= maximumOffset * 1.6 else {
                continue
            }

            func projection(_ point: CGPoint) -> Double {
                Double(point.x - line.start.x) * directionX
                    + Double(point.y - line.start.y) * directionY
            }
            let projected = [projection(contour.start), projection(contour.end)].sorted()
            let lower = max(0, projected[0])
            let upper = min(line.length, projected[1])
            if upper > lower {
                intervals.append((lower, upper))
            }
        }

        guard !intervals.isEmpty else { return 0 }
        intervals.sort { $0.start < $1.start }
        var total = 0.0
        var lower = intervals[0].start
        var upper = intervals[0].end
        for interval in intervals.dropFirst() {
            if interval.start <= upper + 0.8 {
                upper = max(upper, interval.end)
            } else {
                total += upper - lower
                lower = interval.start
                upper = interval.end
            }
        }
        return total + upper - lower
    }

    private func isTextSegment(
        _ segment: PhysicalSegment,
        textRegions: [PhysicalMaskRegion]
    ) -> Bool {
        textRegions.contains { region in
            guard region.masksGeometry else { return false }
            if region.rect.contains(segment.start), region.rect.contains(segment.end) {
                return true
            }
            let localLimit = Double(max(region.rect.width, region.rect.height)) * 1.6
            return segment.length <= localLimit
                && segmentMostlyInside(segment, rect: region.rect)
        }
    }

    private func segmentMostlyInside(_ segment: PhysicalSegment, rect: CGRect) -> Bool {
        let samples = 9
        var inside = 0
        for index in 0..<samples {
            let progress = CGFloat(index) / CGFloat(samples - 1)
            let point = CGPoint(
                x: segment.start.x + (segment.end.x - segment.start.x) * progress,
                y: segment.start.y + (segment.end.y - segment.start.y) * progress
            )
            if rect.contains(point) { inside += 1 }
        }
        return inside >= 5
    }

    private func declaredLinearDimensions(
        in textRegions: [PhysicalMaskRegion]
    ) -> [DeclaredDimension] {
        guard let expression = try? NSRegularExpression(
            pattern: #"([0-9]+(?:[\.,][0-9]+)?)\s*mm"#,
            options: [.caseInsensitive]
        ) else { return [] }

        return textRegions.compactMap { region in
            let lowercased = region.text.lowercased()
            guard lowercased.contains("="),
                  !lowercased.contains("diameter"),
                  !lowercased.contains("diameler"),
                  !lowercased.contains("rectangle"),
                  !lowercased.contains("ruler"),
                  !lowercased.contains("physical size") else { return nil }
            let searchRange = NSRange(region.text.startIndex..., in: region.text)
            guard let match = expression.firstMatch(
                in: region.text,
                options: [],
                range: searchRange
            ),
            let valueRange = Range(match.range(at: 1), in: region.text),
            let value = Double(
                region.text[valueRange].replacingOccurrences(of: ",", with: ".")
            ),
            value >= configuration.minimumLengthMM else { return nil }
            return DeclaredDimension(valueMM: value, labelRect: region.rect)
        }
    }

    private func drawingMetricScale(
        declaredDimensions: [DeclaredDimension],
        segments: [PhysicalSegment]
    ) -> Double {
        var ratios: [Double] = []
        for dimension in declaredDimensions {
            let labelCenter = CGPoint(
                x: dimension.labelRect.midX,
                y: dimension.labelRect.midY
            )
            let match = segments
                .filter {
                    $0.length >= dimension.valueMM * 0.65
                        && $0.length <= dimension.valueMM * 1.22
                        && distance(labelCenter, toInfiniteLine: $0) <= 11
                }
                .min { first, second in
                    let firstScore = distance(labelCenter, toInfiniteLine: first)
                        + abs(first.length - dimension.valueMM) * 0.06
                    let secondScore = distance(labelCenter, toInfiniteLine: second)
                        + abs(second.length - dimension.valueMM) * 0.06
                    return firstScore < secondScore
                }
            if let match {
                ratios.append(dimension.valueMM / match.length)
            }
        }
        guard !ratios.isEmpty else { return 1 }
        let sorted = ratios.sorted()
        let middle = sorted.count / 2
        let median = sorted.count.isMultiple(of: 2)
            ? (sorted[middle - 1] + sorted[middle]) / 2
            : sorted[middle]
        return min(max(median, 0.86), 1.14)
    }

    private func matchingDeclaredDimension(
        for segment: PhysicalSegment,
        calibratedLength: Double,
        declaredDimensions: [DeclaredDimension]
    ) -> Double? {
        declaredDimensions
            .filter { dimension in
                let labelCenter = CGPoint(
                    x: dimension.labelRect.midX,
                    y: dimension.labelRect.midY
                )
                return abs(calibratedLength - dimension.valueMM)
                    <= max(4, dimension.valueMM * 0.08)
                    && distance(labelCenter, toInfiniteLine: segment) <= 11
            }
            .min { first, second in
                abs(calibratedLength - first.valueMM)
                    < abs(calibratedLength - second.valueMM)
            }?.valueMM
    }

    private func distance(_ point: CGPoint, toInfiniteLine segment: PhysicalSegment) -> Double {
        guard segment.length > 0 else { return .infinity }
        let dx = Double(segment.end.x - segment.start.x) / segment.length
        let dy = Double(segment.end.y - segment.start.y) / segment.length
        return abs(
            Double(point.x - segment.start.x) * dy
                - Double(point.y - segment.start.y) * dx
        )
    }

    /// Joins colour-mask fragments with a slightly wider angular tolerance than the
    /// ordinary dark-ink path. Glare and LCD sub-pixels can pull the two visible halves
    /// of one blue line by several degrees even though their page-space centerlines agree.
    private func mergeChromaticSegments(_ input: [PhysicalSegment]) -> [PhysicalSegment] {
        var pending = deduplicatedParallelSegments(input)
            .sorted { $0.length > $1.length }
        for _ in 0..<4 {
            var output: [PhysicalSegment] = []
            for candidate in pending {
                var combined = candidate
                var index = output.count
                while index > 0 {
                    index -= 1
                    if canMergeChromatic(output[index], combined) {
                        combined = merge(output.remove(at: index), combined)
                    }
                }
                output.append(combined)
            }
            if output.count == pending.count { return output }
            pending = output.sorted { $0.length > $1.length }
        }
        return pending
    }

    private func canMergeChromatic(_ first: PhysicalSegment, _ second: PhysicalSegment) -> Bool {
        guard first.length > 0, second.length > 0 else { return false }
        let firstDX = Double(first.end.x - first.start.x) / first.length
        let firstDY = Double(first.end.y - first.start.y) / first.length
        let secondDX = Double(second.end.x - second.start.x) / second.length
        let secondDY = Double(second.end.y - second.start.y) / second.length
        guard abs(firstDX * secondDX + firstDY * secondDY) >= cos(7 * .pi / 180) else {
            return false
        }

        let secondMidpoint = CGPoint(
            x: (second.start.x + second.end.x) / 2,
            y: (second.start.y + second.end.y) / 2
        )
        guard distance(secondMidpoint, toInfiniteLine: first) <= 3.8 else { return false }
        func projection(_ point: CGPoint) -> Double {
            Double(point.x - first.start.x) * firstDX
                + Double(point.y - first.start.y) * firstDY
        }
        let range = [projection(second.start), projection(second.end)].sorted()
        let gap = max(0, max(-range[1], range[0] - first.length))
        return gap <= max(24, configuration.maximumCollinearGapMM)
    }

    private func suppressRepeatedVerticalScreenTexture(
        _ segments: [PhysicalSegment],
        evidence: [PhysicalSegment],
        paperSizeMM: CGSize
    ) -> [PhysicalSegment] {
        let verticalEvidenceXs = evidence.compactMap { segment -> CGFloat? in
            abs(segment.end.x - segment.start.x)
                <= abs(segment.end.y - segment.start.y) * 0.16
                ? (segment.start.x + segment.end.x) / 2
                : nil
        }
            .sorted()
            .reduce(into: [CGFloat]()) { clusters, value in
                if let last = clusters.last, value - last <= 2.2 {
                    clusters[clusters.count - 1] = (last + value) / 2
                } else {
                    clusters.append(value)
                }
            }
        guard verticalEvidenceXs.count >= 3 else { return segments }
        return segments.filter { segment in
            let isVertical = abs(segment.end.x - segment.start.x)
                <= abs(segment.end.y - segment.start.y) * 0.16
            return !isVertical || segment.length >= Double(paperSizeMM.height) * 0.32
        }
    }

    /// Finds a long bottom baseline accompanied by many short perpendicular ticks.
    /// The returned region is intentionally excluded from ordinary line measurement;
    /// the page dimensions already provide the metric calibration.
    private func detectScaleRulerRegions(
        in segments: [PhysicalSegment],
        paperSizeMM: CGSize
    ) -> [PhysicalMaskRegion] {
        let baselines = segments.filter { segment in
            guard segment.length >= Double(paperSizeMM.width) * 0.30 else { return false }
            let verticalChange = abs(Double(segment.end.y - segment.start.y))
            let midpointY = (segment.start.y + segment.end.y) / 2
            return verticalChange / max(segment.length, 0.001) <= 0.10
                && midpointY >= paperSizeMM.height * configuration.rulerSearchStartFraction
        }.sorted { $0.length > $1.length }

        var regions: [CGRect] = []
        for baseline in baselines.prefix(12) {
            let lowerX = min(baseline.start.x, baseline.end.x) - 2
            let upperX = max(baseline.start.x, baseline.end.x) + 2
            let baselineY = (baseline.start.y + baseline.end.y) / 2
            let ticks = segments.filter { candidate in
                guard candidate.length >= 0.8, candidate.length <= 18 else { return false }
                let horizontalChange = abs(Double(candidate.end.x - candidate.start.x))
                guard horizontalChange / max(candidate.length, 0.001) <= 0.32 else { return false }
                let x = (candidate.start.x + candidate.end.x) / 2
                let endpointDistance = min(
                    abs(candidate.start.y - baselineY),
                    abs(candidate.end.y - baselineY)
                )
                return x >= lowerX && x <= upperX && endpointDistance <= 3.5
            }

            let clusteredTickXs = ticks
                .map { ($0.start.x + $0.end.x) / 2 }
                .sorted()
                .reduce(into: [CGFloat]()) { result, value in
                    if let last = result.last, value - last < 0.7 {
                        result[result.count - 1] = (last + value) / 2
                    } else {
                        result.append(value)
                    }
                }
            guard clusteredTickXs.count >= configuration.rulerMinimumTickCount,
                  let firstX = clusteredTickXs.first,
                  let lastX = clusteredTickXs.last,
                  lastX - firstX >= paperSizeMM.width * 0.20 else { continue }

            let tickMinY = ticks.flatMap { [$0.start.y, $0.end.y] }.min() ?? baselineY
            let tickMaxY = ticks.flatMap { [$0.start.y, $0.end.y] }.max() ?? baselineY
            var rect = CGRect(
                x: min(baseline.start.x, baseline.end.x) - 3,
                y: min(tickMinY, baselineY) - 4,
                width: abs(baseline.end.x - baseline.start.x) + 6,
                height: max(tickMaxY, baselineY) - min(tickMinY, baselineY) + 8
            )
            rect = rect.intersection(CGRect(origin: .zero, size: paperSizeMM))
            guard !rect.isNull else { continue }

            if let index = regions.firstIndex(where: { $0.intersects(rect) }) {
                regions[index] = regions[index].union(rect)
            } else {
                regions.append(rect)
            }
        }

        // Contour tracing can split the ruler baseline at every T-junction. Recover
        // that case from the repeated tick endpoints even when no single long baseline
        // survives polygon simplification.
        let bottomTicks = segments.filter { candidate in
            guard candidate.length >= 0.8, candidate.length <= 18 else { return false }
            let horizontalChange = abs(Double(candidate.end.x - candidate.start.x))
            return horizontalChange / max(candidate.length, 0.001) <= 0.32
                && max(candidate.start.y, candidate.end.y)
                    >= paperSizeMM.height * configuration.rulerSearchStartFraction
        }
        var endpointGroups: [Int: [PhysicalSegment]] = [:]
        for tick in bottomTicks {
            endpointGroups[Int((tick.start.y / 2).rounded()), default: []].append(tick)
            endpointGroups[Int((tick.end.y / 2).rounded()), default: []].append(tick)
        }
        for group in endpointGroups.values {
            let clusteredXs = group
                .map { ($0.start.x + $0.end.x) / 2 }
                .sorted()
                .reduce(into: [CGFloat]()) { result, value in
                    if let last = result.last, value - last < 0.7 {
                        result[result.count - 1] = (last + value) / 2
                    } else {
                        result.append(value)
                    }
                }
            guard clusteredXs.count >= configuration.rulerMinimumTickCount,
                  let firstX = clusteredXs.first,
                  let lastX = clusteredXs.last,
                  lastX - firstX >= paperSizeMM.width * 0.20 else { continue }
            let minimumY = group.flatMap { [$0.start.y, $0.end.y] }.min() ?? 0
            let maximumY = group.flatMap { [$0.start.y, $0.end.y] }.max() ?? 0
            var rect = CGRect(
                x: firstX - 4,
                y: minimumY - 4,
                width: lastX - firstX + 8,
                height: maximumY - minimumY + 8
            )
            rect = rect.intersection(CGRect(origin: .zero, size: paperSizeMM))
            guard !rect.isNull else { continue }
            if let index = regions.firstIndex(where: { $0.intersects(rect) }) {
                regions[index] = regions[index].union(rect)
            } else {
                regions.append(rect)
            }
        }
        return regions.map { PhysicalMaskRegion(rect: $0, text: "") }
    }

    private func deduplicatedParallelSegments(
        _ input: [PhysicalSegment]
    ) -> [PhysicalSegment] {
        var output: [PhysicalSegment] = []
        for candidate in input.sorted(by: { $0.length > $1.length }) {
            if let index = output.firstIndex(where: { existing in
                areDuplicateStrokeEdges(existing, candidate)
            }) {
                output[index] = merge(output[index], candidate)
            } else {
                output.append(candidate)
            }
        }
        return output
    }

    private func areDuplicateStrokeEdges(
        _ first: PhysicalSegment,
        _ second: PhysicalSegment
    ) -> Bool {
        guard first.length > 0, second.length > 0 else { return false }
        let dx = Double(first.end.x - first.start.x) / first.length
        let dy = Double(first.end.y - first.start.y) / first.length
        let secondDX = Double(second.end.x - second.start.x) / second.length
        let secondDY = Double(second.end.y - second.start.y) / second.length
        guard abs(dx * secondDX + dy * secondDY) >= cos(3 * .pi / 180) else {
            return false
        }

        func offset(_ point: CGPoint) -> Double {
            abs(Double(point.x - first.start.x) * dy - Double(point.y - first.start.y) * dx)
        }
        guard min(offset(second.start), offset(second.end)) <= 0.9 else { return false }

        func projection(_ point: CGPoint) -> Double {
            Double(point.x - first.start.x) * dx + Double(point.y - first.start.y) * dy
        }
        let range = [projection(second.start), projection(second.end)].sorted()
        let overlap = max(0, min(first.length, range[1]) - max(0, range[0]))
        return overlap / max(0.001, min(first.length, second.length)) >= 0.72
    }

    private func mergeCollinearSegments(_ input: [PhysicalSegment]) -> [PhysicalSegment] {
        var pending = input.sorted(by: { $0.length > $1.length })

        // A candidate can bridge two groups that were created earlier. Absorb every
        // compatible group, then repeat a few times so merging is transitive rather
        // than depending on Vision's contour order.
        for _ in 0..<4 {
            var merged: [PhysicalSegment] = []
            merged.reserveCapacity(pending.count)

            for candidate in pending {
                var combined = candidate
                var index = merged.count
                while index > 0 {
                    index -= 1
                    if canMerge(merged[index], combined) {
                        combined = merge(merged.remove(at: index), combined)
                    }
                }
                merged.append(combined)
            }

            if merged.count == pending.count { return merged }
            pending = merged.sorted(by: { $0.length > $1.length })
        }

        return pending
    }

    private func canMerge(_ lhs: PhysicalSegment, _ rhs: PhysicalSegment) -> Bool {
        guard lhs.length > 0, rhs.length > 0 else { return false }
        let ldx = Double(lhs.end.x - lhs.start.x) / lhs.length
        let ldy = Double(lhs.end.y - lhs.start.y) / lhs.length
        let rdx = Double(rhs.end.x - rhs.start.x) / rhs.length
        let rdy = Double(rhs.end.y - rhs.start.y) / rhs.length
        let maximumAngle = configuration.maximumAngleDifferenceDegrees * .pi / 180
        guard abs(ldx * rdx + ldy * rdy) >= cos(maximumAngle) else { return false }

        func perpendicularDistance(_ point: CGPoint) -> Double {
            abs(
                Double(point.x - lhs.start.x) * ldy
                    - Double(point.y - lhs.start.y) * ldx
            )
        }
        guard max(perpendicularDistance(rhs.start), perpendicularDistance(rhs.end))
            <= configuration.maximumCollinearOffsetMM else {
            return false
        }

        func projection(_ point: CGPoint) -> Double {
            Double(point.x - lhs.start.x) * ldx + Double(point.y - lhs.start.y) * ldy
        }
        let rhsRange = [projection(rhs.start), projection(rhs.end)].sorted()
        let gap = max(0, max(-rhsRange[1], rhsRange[0] - lhs.length))
        return gap <= configuration.maximumCollinearGapMM
    }

    private func merge(_ lhs: PhysicalSegment, _ rhs: PhysicalSegment) -> PhysicalSegment {
        let length = lhs.length
        guard length > 0 else { return rhs }
        let dx = Double(lhs.end.x - lhs.start.x) / length
        let dy = Double(lhs.end.y - lhs.start.y) / length
        let normalX = -dy
        let normalY = dx
        let points = [lhs.start, lhs.end, rhs.start, rhs.end]

        func projection(_ point: CGPoint) -> Double {
            Double(point.x) * dx + Double(point.y) * dy
        }
        func offset(_ point: CGPoint) -> Double {
            Double(point.x) * normalX + Double(point.y) * normalY
        }

        let projections = points.map(projection)
        let averageOffset = points.map(offset).reduce(0, +) / Double(points.count)
        let lower = projections.min() ?? 0
        let upper = projections.max() ?? 0
        return PhysicalSegment(
            start: CGPoint(
                x: lower * dx + averageOffset * normalX,
                y: lower * dy + averageOffset * normalY
            ),
            end: CGPoint(
                x: upper * dx + averageOffset * normalX,
                y: upper * dy + averageOffset * normalY
            )
        ).canonicalized
    }

    private func lineQuality(
        for line: PhysicalSegment,
        evidence: [LineEvidence],
        contourSegments: [PhysicalSegment]
    ) -> (confidence: Double, supportRatio: Double, fitRMSErrorMM: Double) {
        guard line.length > 0 else { return (0, 0, .infinity) }
        let directionX = Double(line.end.x - line.start.x) / line.length
        let directionY = Double(line.end.y - line.start.y) / line.length
        let compatible = evidence.filter { item in
            let candidate = item.segment
            guard candidate.length > 0 else { return false }
            let candidateX = Double(candidate.end.x - candidate.start.x) / candidate.length
            let candidateY = Double(candidate.end.y - candidate.start.y) / candidate.length
            guard abs(directionX * candidateX + directionY * candidateY)
                >= cos(5 * .pi / 180) else { return false }
            let midpoint = CGPoint(
                x: (candidate.start.x + candidate.end.x) / 2,
                y: (candidate.start.y + candidate.end.y) / 2
            )
            guard distance(midpoint, toInfiniteLine: line)
                <= max(2.2, configuration.maximumCollinearOffsetMM * 1.4) else { return false }
            func projection(_ point: CGPoint) -> Double {
                Double(point.x - line.start.x) * directionX
                    + Double(point.y - line.start.y) * directionY
            }
            let range = [projection(candidate.start), projection(candidate.end)].sorted()
            let overlap = max(0, min(line.length, range[1]) - max(0, range[0]))
            return overlap >= min(6, candidate.length * 0.28)
        }
        let contourRatio = min(
            1,
            contourSupportLength(for: line, contourSegments: contourSegments)
                / max(line.length, 0.001)
        )
        let nativeSupport = compatible.map(\.supportRatio).max() ?? 0
        let support = max(contourRatio, nativeSupport)
        let nativeConfidence = compatible.map(\.confidence).max() ?? 0
        let fitError = compatible.map(\.fitRMSErrorMM).min() ?? 1.8
        let errorScore = exp(-fitError / 1.4)
        let confidence: Double
        if compatible.isEmpty {
            confidence = 0.30 + support * 0.52 + errorScore * 0.08
        } else {
            confidence = nativeConfidence * 0.58 + support * 0.30 + errorScore * 0.12
        }
        return (
            min(max(confidence, 0.05), 0.99),
            min(max(support, 0), 1),
            fitError
        )
    }

    private func conservativeSupplementalLines(
        from evidence: [LineEvidence],
        primaryLines: [PhysicalSegment],
        contourSegments: [PhysicalSegment],
        circles: [PhysicalCircle],
        rulerRegions: [PhysicalMaskRegion],
        declaredDimensions: [DeclaredDimension],
        paperSizeMM: CGSize,
        minimumLengthMM: Double,
        maximumCount: Int
    ) -> [PhysicalSegment] {
        guard maximumCount > 0 else { return [] }
        let expandedEvidence = evidence.map { item in
            var expanded = item
            expanded.segment = contourExtendedSegment(
                item.segment,
                contourSegments: contourSegments
            )
            return expanded
        }
        let ranked = expandedEvidence
            .filter { item in
                let segment = item.segment
                guard segment.length >= minimumLengthMM,
                      item.confidence >= 0.78,
                      item.supportRatio >= 0.72,
                      item.fitRMSErrorMM <= 1.4,
                      !isLikelyPageFrame(segment, paperSizeMM: paperSizeMM),
                      !isLikelyArcFragment(segment, circles: circles),
                      !rulerRegions.contains(where: {
                          segmentMostlyInside(segment, rect: $0.rect)
                      }),
                      !primaryLines.contains(where: {
                          isEquivalentMeasuredSpan(segment, $0)
                      }) else {
                    return false
                }
                let contourRatio = contourSupportLength(
                    for: segment,
                    contourSegments: contourSegments
                ) / max(segment.length, 0.001)
                return max(item.supportRatio, contourRatio) >= 0.72
            }
            .sorted { first, second in
                let firstScore = first.confidence * 0.55
                    + first.supportRatio * 0.35
                    + min(1, first.segment.length / 100) * 0.10
                    + declaredDimensionPriority(
                        for: first.segment.length,
                        declaredDimensions: declaredDimensions
                    )
                let secondScore = second.confidence * 0.55
                    + second.supportRatio * 0.35
                    + min(1, second.segment.length / 100) * 0.10
                    + declaredDimensionPriority(
                        for: second.segment.length,
                        declaredDimensions: declaredDimensions
                    )
                return firstScore > secondScore
            }

        var selected: [PhysicalSegment] = []
        selected.reserveCapacity(maximumCount)
        for item in ranked {
            if selected.contains(where: { isEquivalentMeasuredSpan(item.segment, $0) }) {
                continue
            }
            selected.append(item.segment)
            if selected.count == maximumCount { break }
        }
        return selected
    }

    private func declaredDimensionPriority(
        for length: Double,
        declaredDimensions: [DeclaredDimension]
    ) -> Double {
        let closestRelativeError = declaredDimensions
            .map { abs(length - $0.valueMM) / max($0.valueMM, 0.001) }
            .min() ?? .infinity
        guard closestRelativeError <= 0.12 else { return 0 }
        return 0.32 * (1 - closestRelativeError / 0.12)
    }

    private func contourExtendedSegment(
        _ segment: PhysicalSegment,
        contourSegments: [PhysicalSegment]
    ) -> PhysicalSegment {
        guard segment.length > 0 else { return segment }
        let directionX = Double(segment.end.x - segment.start.x) / segment.length
        let directionY = Double(segment.end.y - segment.start.y) / segment.length
        var lower = 0.0
        var upper = segment.length
        let maximumExtension = min(18, max(4, segment.length * 0.14))

        func projection(_ point: CGPoint) -> Double {
            Double(point.x - segment.start.x) * directionX
                + Double(point.y - segment.start.y) * directionY
        }

        for contour in contourSegments where contour.length >= 3 {
            let contourX = Double(contour.end.x - contour.start.x) / contour.length
            let contourY = Double(contour.end.y - contour.start.y) / contour.length
            guard abs(directionX * contourX + directionY * contourY)
                    >= cos(4 * .pi / 180) else { continue }
            let midpoint = CGPoint(
                x: (contour.start.x + contour.end.x) / 2,
                y: (contour.start.y + contour.end.y) / 2
            )
            guard distance(midpoint, toInfiniteLine: segment) <= 2.6 else { continue }
            let projections = [projection(contour.start), projection(contour.end)].sorted()
            let overlaps = min(segment.length, projections[1]) - max(0, projections[0])
            guard overlaps >= min(3, contour.length * 0.20) else { continue }
            lower = min(lower, max(-maximumExtension, projections[0]))
            upper = max(upper, min(segment.length + maximumExtension, projections[1]))
        }
        guard upper - lower <= segment.length + maximumExtension * 1.65 else {
            return segment
        }
        return PhysicalSegment(
            start: CGPoint(
                x: segment.start.x + CGFloat(lower * directionX),
                y: segment.start.y + CGFloat(lower * directionY)
            ),
            end: CGPoint(
                x: segment.start.x + CGFloat(upper * directionX),
                y: segment.start.y + CGFloat(upper * directionY)
            )
        ).canonicalized
    }

    private func isEquivalentMeasuredSpan(
        _ first: PhysicalSegment,
        _ second: PhysicalSegment
    ) -> Bool {
        guard hasStrongOverlap(first, second) else { return false }
        return min(first.length, second.length) / max(first.length, second.length) >= 0.96
    }

    private func hasStrongOverlap(_ first: PhysicalSegment, _ second: PhysicalSegment) -> Bool {
        guard first.length > 0, second.length > 0 else { return false }
        let firstX = Double(first.end.x - first.start.x) / first.length
        let firstY = Double(first.end.y - first.start.y) / first.length
        let secondX = Double(second.end.x - second.start.x) / second.length
        let secondY = Double(second.end.y - second.start.y) / second.length
        guard abs(firstX * secondX + firstY * secondY) >= cos(3 * .pi / 180) else {
            return false
        }
        let secondMidpoint = CGPoint(
            x: (second.start.x + second.end.x) / 2,
            y: (second.start.y + second.end.y) / 2
        )
        guard distance(secondMidpoint, toInfiniteLine: first) <= 2.2 else { return false }
        func projection(_ point: CGPoint) -> Double {
            Double(point.x - first.start.x) * firstX
                + Double(point.y - first.start.y) * firstY
        }
        let range = [projection(second.start), projection(second.end)].sorted()
        let overlap = max(0, min(first.length, range[1]) - max(0, range[0]))
        return overlap / max(0.001, min(first.length, second.length)) >= 0.82
    }

    private func isConservativeRefinement(
        of seed: PhysicalSegment,
        with candidate: PhysicalSegment
    ) -> Bool {
        guard hasStrongOverlap(seed, candidate) else { return false }
        func pointDistance(_ first: CGPoint, _ second: CGPoint) -> Double {
            hypot(Double(first.x - second.x), Double(first.y - second.y))
        }
        let direct = max(
            pointDistance(seed.start, candidate.start),
            pointDistance(seed.end, candidate.end)
        )
        let swapped = max(
            pointDistance(seed.start, candidate.end),
            pointDistance(seed.end, candidate.start)
        )
        let endpointTolerance = min(4, max(1.8, seed.length * 0.025))
        return min(direct, swapped) <= endpointTolerance
    }

    private func finalRefinement(
        for segment: PhysicalSegment,
        evidence: [LineEvidence]
    ) -> PhysicalSegment {
        let refined = evidence
            .filter { isConservativeRefinement(of: segment, with: $0.segment) }
            .max(by: { first, second in
                let firstScore = first.confidence * 0.65 + first.supportRatio * 0.35
                let secondScore = second.confidence * 0.65 + second.supportRatio * 0.35
                return firstScore < secondScore
            })?.segment
        guard let refined else { return segment }
        // Reject any fit that changes physical length appreciably. Endpoint fitting is
        // a sub-pixel correction, never a replacement for the neural segment span.
        guard abs(refined.length - segment.length) <= 1.2 else { return segment }
        return refined
    }

    private func fittedPolygon(
        from rawPoints: [CGPoint],
        paperSizeMM: CGSize
    ) -> PhysicalPolygon? {
        var points: [CGPoint] = []
        for point in rawPoints {
            if let last = points.last,
               hypot(Double(point.x - last.x), Double(point.y - last.y)) < 0.8 {
                continue
            }
            points.append(point)
        }
        if points.count > 2,
           let first = points.first,
           let last = points.last,
           hypot(Double(first.x - last.x), Double(first.y - last.y)) < 0.8 {
            points.removeLast()
        }
        guard (3...12).contains(points.count),
              let minimumX = points.map(\.x).min(),
              let maximumX = points.map(\.x).max(),
              let minimumY = points.map(\.y).min(),
              let maximumY = points.map(\.y).max() else { return nil }

        let width = Double(maximumX - minimumX)
        let height = Double(maximumY - minimumY)
        guard min(width, height) >= 2.5,
              max(width, height) >= configuration.minimumLengthMM else { return nil }
        let pageInset = max(2, configuration.pageFrameInsetMM * 0.45)
        if width >= Double(paperSizeMM.width) - pageInset * 2,
           height >= Double(paperSizeMM.height) - pageInset * 2 {
            return nil
        }

        var twiceArea = 0.0
        var perimeter = 0.0
        for index in points.indices {
            let next = points[(index + 1) % points.count]
            let point = points[index]
            twiceArea += Double(point.x * next.y - next.x * point.y)
            perimeter += hypot(Double(next.x - point.x), Double(next.y - point.y))
        }
        let area = abs(twiceArea) / 2
        let boundingArea = width * height
        guard area >= 20,
              perimeter >= configuration.minimumLengthMM * 2,
              boundingArea > 0 else { return nil }
        let fillRatio = area / boundingArea
        guard fillRatio >= 0.28 else { return nil }
        let compactness = min(1, 4 * .pi * area / max(perimeter * perimeter, 0.001))
        let confidence = min(
            0.96,
            max(0.35, 0.48 + fillRatio * 0.30 + compactness * 0.18)
        )
        return PhysicalPolygon(
            points: points,
            perimeter: perimeter,
            area: area,
            confidence: confidence
        )
    }

    private func fittedEndpointMark(from rawPoints: [CGPoint]) -> PhysicalPolygon? {
        var points: [CGPoint] = []
        for point in rawPoints where point.x.isFinite && point.y.isFinite {
            if let last = points.last,
               hypot(Double(point.x - last.x), Double(point.y - last.y)) < 0.12 {
                continue
            }
            points.append(point)
        }
        if points.count > 2,
           let first = points.first,
           let last = points.last,
           hypot(Double(first.x - last.x), Double(first.y - last.y)) < 0.12 {
            points.removeLast()
        }
        guard (3...20).contains(points.count),
              let minimumX = points.map(\.x).min(),
              let maximumX = points.map(\.x).max(),
              let minimumY = points.map(\.y).min(),
              let maximumY = points.map(\.y).max() else { return nil }
        let width = Double(maximumX - minimumX)
        let height = Double(maximumY - minimumY)
        guard min(width, height) >= 0.18,
              max(width, height) >= 0.75,
              max(width, height) <= 12 else { return nil }

        var twiceArea = 0.0
        var perimeter = 0.0
        for index in points.indices {
            let next = points[(index + 1) % points.count]
            let point = points[index]
            twiceArea += Double(point.x * next.y - next.x * point.y)
            perimeter += hypot(Double(next.x - point.x), Double(next.y - point.y))
        }
        let area = abs(twiceArea) / 2
        guard perimeter >= 1.5,
              perimeter <= 40,
              area >= 0.025,
              area <= 48 else { return nil }
        let confidence = points.count <= 4 ? 0.86 : 0.78
        return PhysicalPolygon(
            points: points,
            perimeter: perimeter,
            area: area,
            confidence: confidence
        )
    }

    private func deduplicatedPolygons(_ input: [PhysicalPolygon]) -> [PhysicalPolygon] {
        var output: [PhysicalPolygon] = []
        for candidate in input.sorted(by: { $0.area > $1.area }) {
            let candidateBox = boundingBox(of: candidate.points)
            let duplicate = output.contains { existing in
                let existingBox = boundingBox(of: existing.points)
                let intersection = candidateBox.intersection(existingBox)
                guard !intersection.isNull else { return false }
                let intersectionArea = Double(intersection.width * intersection.height)
                let smallerArea = max(
                    0.001,
                    min(
                        Double(candidateBox.width * candidateBox.height),
                        Double(existingBox.width * existingBox.height)
                    )
                )
                return intersectionArea / smallerArea >= 0.82
                    && abs(candidate.perimeter - existing.perimeter)
                        <= max(5, existing.perimeter * 0.10)
            }
            if !duplicate { output.append(candidate) }
        }
        return output
    }

    private func boundingBox(of points: [CGPoint]) -> CGRect {
        guard let first = points.first else { return .null }
        return points.dropFirst().reduce(CGRect(origin: first, size: .zero)) { box, point in
            box.union(CGRect(origin: point, size: .zero))
        }
    }

    private func fittedCircle(
        from normalizedPoints: [simd_float2],
        paperSizeMM: CGSize
    ) -> PhysicalCircle? {
        guard normalizedPoints.count >= 24 else { return nil }

        let points = normalizedPoints.map {
            CGPoint(
                x: CGFloat($0.x) * paperSizeMM.width,
                y: (1 - CGFloat($0.y)) * paperSizeMM.height
            )
        }
        guard let minimumX = points.map(\.x).min(),
              let maximumX = points.map(\.x).max(),
              let minimumY = points.map(\.y).min(),
              let maximumY = points.map(\.y).max() else { return nil }

        let width = Double(maximumX - minimumX)
        let height = Double(maximumY - minimumY)
        let diameter = (width + height) / 2
        guard diameter >= configuration.minimumCircleDiameterMM,
              width > 0,
              height > 0,
              min(width, height) / max(width, height) >= 0.82 else { return nil }

        var perimeter = 0.0
        var twiceArea = 0.0
        for index in points.indices {
            let next = points[(index + 1) % points.count]
            let point = points[index]
            perimeter += hypot(Double(next.x - point.x), Double(next.y - point.y))
            twiceArea += Double(point.x * next.y - next.x * point.y)
        }
        let area = abs(twiceArea) / 2
        guard perimeter > 0 else { return nil }
        let circularity = 4 * Double.pi * area / (perimeter * perimeter)
        guard circularity >= 0.84 else { return nil }

        let center = CGPoint(x: (minimumX + maximumX) / 2, y: (minimumY + maximumY) / 2)
        let radii = points.map { hypot(Double($0.x - center.x), Double($0.y - center.y)) }
        let radius = radii.reduce(0, +) / Double(radii.count)
        guard radius > 0 else { return nil }
        let radialRMS = sqrt(
            radii.reduce(0) { partial, value in
                partial + (value - radius) * (value - radius)
            } / Double(radii.count)
        )
        guard radialRMS / radius <= 0.09 else { return nil }

        let residualScore = exp(-radialRMS / max(0.8, radius * 0.05))
        return PhysicalCircle(
            center: center,
            radius: radius,
            circularity: circularity,
            angularCoverage: 1,
            fitRMSErrorMM: radialRMS,
            confidence: min(max(circularity * 0.62 + residualScore * 0.38, 0), 0.99),
            startAngleRadians: 0,
            endAngleRadians: 2 * .pi,
            isCompleteCircle: true
        )
    }

    private func robustCircleFits(
        from contours: [[CGPoint]],
        paperSizeMM: CGSize,
        maximumCount: Int
    ) -> [PhysicalCircle] {
        struct ScoredCircle {
            let circle: PhysicalCircle
            let score: Double
        }

        var fits: [ScoredCircle] = []
        let allPoints = contours.flatMap { $0 }
        let maximumRadius = Double(min(paperSizeMM.width, paperSizeMM.height)) * 0.46
        let minimumRadius = configuration.minimumCircleDiameterMM / 2

        for (contourIndex, points) in contours.enumerated() {
            guard points.count >= 24,
                  let minimumX = points.map(\.x).min(),
                  let maximumX = points.map(\.x).max(),
                  let minimumY = points.map(\.y).min(),
                  let maximumY = points.map(\.y).max(),
                  Double(min(maximumX - minimumX, maximumY - minimumY))
                    >= configuration.minimumCircleDiameterMM * 0.65 else { continue }

            var state = UInt64(contourIndex + 1) &* 0x9E37_79B9_7F4A_7C15
            func nextIndex() -> Int {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return Int(state % UInt64(points.count))
            }

            var best: ScoredCircle?
            let trialCount = min(220, max(100, points.count * 2))
            for _ in 0..<trialCount {
                let firstIndex = nextIndex()
                let secondIndex = nextIndex()
                let thirdIndex = nextIndex()
                guard firstIndex != secondIndex,
                      firstIndex != thirdIndex,
                      secondIndex != thirdIndex,
                      let circle = circumcircle(
                        points[firstIndex],
                        points[secondIndex],
                        points[thirdIndex]
                      ),
                      circle.radius >= minimumRadius,
                      circle.radius <= maximumRadius,
                      circle.center.x >= 0,
                      circle.center.x <= paperSizeMM.width,
                      circle.center.y >= 0,
                      circle.center.y <= paperSizeMM.height else { continue }

                let tolerance = max(0.75, min(1.8, circle.radius * 0.045))
                var occupiedBins = Array(repeating: false, count: 72)
                var inlierCount = 0
                var squaredError = 0.0
                for point in points {
                    let distance = hypot(
                        Double(point.x - circle.center.x),
                        Double(point.y - circle.center.y)
                    )
                    let error = abs(distance - circle.radius)
                    guard error <= tolerance else { continue }
                    inlierCount += 1
                    squaredError += error * error
                    let angle = atan2(
                        Double(point.y - circle.center.y),
                        Double(point.x - circle.center.x)
                    )
                    let normalizedAngle = angle >= 0 ? angle : angle + 2 * .pi
                    let bin = min(71, Int(normalizedAngle / (2 * .pi) * 72))
                    occupiedBins[bin] = true
                }

                let coveredBins = occupiedBins.filter { $0 }.count
                // A crossing line can split one printed circle into several short arcs.
                // Keep locally convincing arc hypotheses here, then validate them using
                // the combined evidence from every non-text contour below.
                guard coveredBins >= 10, inlierCount >= 14 else { continue }
                let rms = sqrt(squaredError / Double(inlierCount))
                let coverage = Double(coveredBins) / 72
                let score = Double(coveredBins) * 3 + Double(inlierCount) * 0.35 - rms * 8
                if best == nil || score > best!.score {
                    let interval = angularInterval(for: occupiedBins)
                    let residualScore = exp(-rms / max(0.7, tolerance * 0.65))
                    best = ScoredCircle(
                        circle: PhysicalCircle(
                            center: circle.center,
                            radius: circle.radius,
                            circularity: coverage,
                            angularCoverage: coverage,
                            fitRMSErrorMM: rms,
                            confidence: min(max(coverage * 0.62 + residualScore * 0.38, 0), 0.98),
                            startAngleRadians: interval.start,
                            endAngleRadians: interval.end,
                            isCompleteCircle: coverage >= 0.82
                        ),
                        score: score
                    )
                }
            }

            if let best { fits.append(best) }
        }

        return fits
            .compactMap { hypothesis -> ScoredCircle? in
                let circle = hypothesis.circle
                let tolerance = max(0.75, min(1.8, circle.radius * 0.045))
                var occupiedBins = Array(repeating: false, count: 72)
                var inlierCount = 0
                var squaredError = 0.0
                for point in allPoints {
                    let distance = hypot(
                        Double(point.x - circle.center.x),
                        Double(point.y - circle.center.y)
                    )
                    let error = abs(distance - circle.radius)
                    guard error <= tolerance else { continue }
                    inlierCount += 1
                    squaredError += error * error
                    let angle = atan2(
                        Double(point.y - circle.center.y),
                        Double(point.x - circle.center.x)
                    )
                    let normalizedAngle = angle >= 0 ? angle : angle + 2 * .pi
                    occupiedBins[min(71, Int(normalizedAngle / (2 * .pi) * 72))] = true
                }
                let coveredBins = occupiedBins.filter { $0 }.count
                // Partial circular primitives still need broad angular evidence.
                // Lower coverage confuses the corners of rectangles with large arcs.
                guard coveredBins >= 40, inlierCount >= 44 else { return nil }
                let rms = sqrt(squaredError / Double(inlierCount))
                guard rms <= tolerance * 0.78 else { return nil }
                let coverage = Double(coveredBins) / 72
                let interval = angularInterval(for: occupiedBins)
                let complete = coverage >= 0.82
                let residualScore = exp(-rms / max(0.7, tolerance * 0.65))
                return ScoredCircle(
                    circle: PhysicalCircle(
                        center: circle.center,
                        radius: circle.radius,
                        circularity: coverage,
                        angularCoverage: coverage,
                        fitRMSErrorMM: rms,
                        confidence: min(max(coverage * 0.62 + residualScore * 0.38, 0), 0.98),
                        startAngleRadians: complete ? 0 : interval.start,
                        endAngleRadians: complete ? 2 * .pi : interval.end,
                        isCompleteCircle: complete
                    ),
                    score: Double(coveredBins) * 4 + Double(inlierCount) * 0.25 - rms * 10
                )
            }
            .sorted { $0.score > $1.score }
            .prefix(max(0, maximumCount))
            .map(\.circle)
    }

    private func angularInterval(for occupiedBins: [Bool]) -> (start: Double, end: Double) {
        let occupied = occupiedBins.indices.filter { occupiedBins[$0] }
        guard let first = occupied.first else { return (0, 0) }
        guard occupied.count < occupiedBins.count else { return (0, 2 * .pi) }
        var largestGap = -1
        var intervalStart = first
        for position in occupied.indices {
            let current = occupied[position]
            let next = occupied[(position + 1) % occupied.count]
            let cyclicNext = position + 1 == occupied.count ? next + occupiedBins.count : next
            let gap = cyclicNext - current - 1
            if gap > largestGap {
                largestGap = gap
                intervalStart = next
            }
        }
        let binWidth = 2 * Double.pi / Double(occupiedBins.count)
        let spanBins = max(1, occupiedBins.count - max(0, largestGap))
        let start = Double(intervalStart) * binWidth
        return (start, start + Double(spanBins) * binWidth)
    }

    private func circumcircle(
        _ first: CGPoint,
        _ second: CGPoint,
        _ third: CGPoint
    ) -> (center: CGPoint, radius: Double)? {
        let ax = Double(first.x)
        let ay = Double(first.y)
        let bx = Double(second.x)
        let by = Double(second.y)
        let cx = Double(third.x)
        let cy = Double(third.y)
        let determinant = 2 * (ax * (by - cy) + bx * (cy - ay) + cx * (ay - by))
        guard abs(determinant) > 0.000_1 else { return nil }

        let aSquared = ax * ax + ay * ay
        let bSquared = bx * bx + by * by
        let cSquared = cx * cx + cy * cy
        let centerX = (
            aSquared * (by - cy)
                + bSquared * (cy - ay)
                + cSquared * (ay - by)
        ) / determinant
        let centerY = (
            aSquared * (cx - bx)
                + bSquared * (ax - cx)
                + cSquared * (bx - ax)
        ) / determinant
        let radius = hypot(centerX - ax, centerY - ay)
        guard centerX.isFinite, centerY.isFinite, radius.isFinite else { return nil }
        return (CGPoint(x: centerX, y: centerY), radius)
    }

    private func deduplicatedCircles(_ input: [PhysicalCircle]) -> [PhysicalCircle] {
        var circles: [PhysicalCircle] = []
        for candidate in input.sorted(by: { $0.circularity > $1.circularity }) {
            if let index = circles.firstIndex(where: { existing in
                let centerDistance = hypot(
                    Double(existing.center.x - candidate.center.x),
                    Double(existing.center.y - candidate.center.y)
                )
                let tolerance = max(1.5, max(existing.radius, candidate.radius) * 0.10)
                return centerDistance <= tolerance
                    && abs(existing.radius - candidate.radius) <= tolerance
            }) {
                let existing = circles[index]
                let stronger = existing.confidence >= candidate.confidence ? existing : candidate
                circles[index] = PhysicalCircle(
                    center: CGPoint(
                        x: (existing.center.x + candidate.center.x) / 2,
                        y: (existing.center.y + candidate.center.y) / 2
                    ),
                    radius: (existing.radius + candidate.radius) / 2,
                    circularity: max(existing.circularity, candidate.circularity),
                    angularCoverage: max(existing.angularCoverage, candidate.angularCoverage),
                    fitRMSErrorMM: min(existing.fitRMSErrorMM, candidate.fitRMSErrorMM),
                    confidence: max(existing.confidence, candidate.confidence),
                    startAngleRadians: stronger.startAngleRadians,
                    endAngleRadians: stronger.endAngleRadians,
                    isCompleteCircle: existing.isCompleteCircle || candidate.isCompleteCircle
                )
            } else {
                circles.append(candidate)
            }
        }
        // Arc recovery around a real circle can also fit a smaller internally tangent
        // circle from the same arc plus a crossing construction line. Suppress only
        // that tangent geometry; genuinely concentric rings remain distinct.
        return circles.filter { candidate in
            !circles.contains { larger in
                guard larger.radius > candidate.radius * 1.35 else { return false }
                let centerDistance = hypot(
                    Double(larger.center.x - candidate.center.x),
                    Double(larger.center.y - candidate.center.y)
                )
                let tangentError = abs(centerDistance + candidate.radius - larger.radius)
                return centerDistance >= larger.radius * 0.20
                    && tangentError <= max(2.2, larger.radius * 0.12)
            }
        }
    }

    private func isLikelyArcFragment(
        _ segment: PhysicalSegment,
        circles: [PhysicalCircle]
    ) -> Bool {
        circles.contains { circle in
            let startRadius = hypot(
                Double(segment.start.x - circle.center.x),
                Double(segment.start.y - circle.center.y)
            )
            let endRadius = hypot(
                Double(segment.end.x - circle.center.x),
                Double(segment.end.y - circle.center.y)
            )
            let tolerance = max(1.2, circle.radius * 0.08)
            return abs(startRadius - circle.radius) <= tolerance
                && abs(endRadius - circle.radius) <= tolerance
                && segment.length < circle.radius * 1.25
        }
    }

    private func isLikelyPageFrame(
        _ segment: PhysicalSegment,
        paperSizeMM: CGSize
    ) -> Bool {
        let inset = configuration.pageFrameInsetMM
        let dx = abs(segment.end.x - segment.start.x)
        let dy = abs(segment.end.y - segment.start.y)

        // Every candidate reaching this stage already passed the adaptive minimum
        // measurement length. A neural detector often returns a page edge as several
        // shorter but still confident fragments, so requiring 12% of page height here
        // lets those fragments leak into the final annotations.
        if dy > dx {
            let nearLeft = max(segment.start.x, segment.end.x) <= inset
            let nearRight = min(segment.start.x, segment.end.x) >= paperSizeMM.width - inset
            return nearLeft || nearRight
        }
        if dx > dy {
            let nearTop = max(segment.start.y, segment.end.y) <= inset
            let nearBottom = min(segment.start.y, segment.end.y) >= paperSizeMM.height - inset
            return nearTop || nearBottom
        }
        return false
    }
}
