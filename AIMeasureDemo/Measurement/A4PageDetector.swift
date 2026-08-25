import CoreImage
import CoreGraphics
import ImageIO
import UIKit
import Vision

/// Detects a selected paper sheet and returns a front-facing image at its exact ratio.
///
/// Vision coordinates use a lower-left origin. The corrected image itself is a normal
/// `UIImage` (`.up`) and is therefore ready for the top-left-origin UI coordinates used
/// by ``MeasurementModel`` and ``MeasurementCanvas``.
final class A4PageDetector {
    static let a4WidthMM: CGFloat = 210
    static let a4HeightMM: CGFloat = 297

    struct Configuration: Sendable {
        /// Rectangle detection does not need the camera's full still-photo resolution.
        /// Vision receives a smaller image while its normalized corner coordinates remain
        /// valid for correcting the higher-resolution source image.
        var maximumDetectionLongEdge: CGFloat = 1_280
        /// The longest edge of the corrected image is capped to keep a 48 MP photo
        /// from creating an unnecessarily large working bitmap. At 2,048 pixels, an
        /// A4 long edge still has about 6.9 pixels per millimetre.
        var maximumOutputLongEdge: CGFloat = 1_600
        /// A4 is approximately 0.707. The tolerance allows moderate perspective while
        /// rejecting square panels and very elongated drawing borders.
        var minimumA4AspectRatio: Float = 0.10
        var maximumA4AspectRatio: Float = 1.0
        var minimumRectangleSize: Float = 0.24
        var minimumConfidence: VNConfidence = 0.50
        var maximumObservations = 12
        var quadratureTolerance: Float = 35
        /// A valid page must occupy a meaningful part of the photo. This rejects title
        /// blocks and other A-series-shaped rectangles printed inside the drawing.
        var minimumPageCoverage: CGFloat = 0.20
        /// All four page corners must be visible. Rectangles touching the source edge
        /// usually mean that only a cropped portion of the sheet was photographed.
        var minimumSourceEdgeMargin: CGFloat = 0.012
        var minimumCandidateScore: Float = 0.58

        static let `default` = Configuration()
    }

    struct PageCorners: Equatable, Sendable {
        /// Normalized Vision coordinates (lower-left origin).
        let topLeft: CGPoint
        let topRight: CGPoint
        let bottomLeft: CGPoint
        let bottomRight: CGPoint

        var all: [CGPoint] {
            [topLeft, topRight, bottomRight, bottomLeft]
        }
    }

    struct DetectionResult: @unchecked Sendable {
        /// Source image with its `UIImage.Orientation` baked into its pixels.
        let normalizedSourceImage: UIImage
        /// Perspective-corrected image at the exact selected-paper ratio.
        let correctedImage: UIImage
        /// Detected corners in normalized Vision coordinates (lower-left origin).
        let corners: PageCorners
        let confidence: VNConfidence
        /// Composite score used to choose this rectangle from Vision's candidates.
        let candidateScore: Float
        /// End-to-end detector time, excluding camera capture and SwiftUI rendering.
        let processingDuration: TimeInterval
        /// Pixel dimensions actually submitted to Vision. Useful for performance checks.
        let detectionPixelSize: CGSize
    }

    enum DetectionError: LocalizedError {
        case imageCannotBeDecoded
        case noA4RectangleFound
        case unreliablePageBoundary
        case perspectiveCorrectionFailed

        var errorDescription: String? {
            switch self {
            case .imageCannotBeDecoded:
                return "无法读取照片像素。"
            case .noA4RectangleFound:
                return "没有检测到完整图纸，请让四角全部入镜并提高纸张与背景的对比度。"
            case .unreliablePageBoundary:
                return "检测到的可能是图纸内部区域。请后退一点，让整张图纸四角与照片边缘留出空隙后重拍。"
            case .perspectiveCorrectionFailed:
                return "图纸透视校正失败，请重新拍摄。"
            }
        }
    }

    private struct Candidate {
        let observation: VNRectangleObservation
        let score: Float
    }

    private struct ProcessingTransfer: @unchecked Sendable {
        let image: UIImage
        let configuration: Configuration
        let paperSizeMM: CGSize
        /// `CIContext` is designed to be reused and is safe for concurrent rendering.
        /// Wrapping it avoids constructing and warming a new GPU context per photo.
        let ciContext: CIContext
    }

    private static let sharedCIContext = CIContext(options: [.cacheIntermediates: false])

    private let configuration: Configuration
    private let ciContext: CIContext
    private let paperSizeMM: CGSize

    init(
        configuration: Configuration = .default,
        ciContext: CIContext? = nil,
        paperSizeMM: CGSize = CGSize(width: A4PageDetector.a4WidthMM, height: A4PageDetector.a4HeightMM)
    ) {
        self.configuration = configuration
        self.ciContext = ciContext ?? Self.sharedCIContext
        self.paperSizeMM = paperSizeMM.width > 0 && paperSizeMM.height > 0
            ? paperSizeMM
            : CGSize(width: Self.a4WidthMM, height: Self.a4HeightMM)
    }

    /// Async entry point intended for camera/photo-library flows.
    ///
    /// This method is not actor-isolated, so callers can await it without retaining any
    /// detector state on the main actor. Vision and Core Image perform the heavy work.
    func detectAndCorrect(_ image: UIImage) async throws -> DetectionResult {
        let input = ProcessingTransfer(
            image: image,
            configuration: configuration,
            paperSizeMM: paperSizeMM,
            ciContext: ciContext
        )
        return try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let detector = A4PageDetector(
                configuration: input.configuration,
                ciContext: input.ciContext,
                paperSizeMM: input.paperSizeMM
            )
            let result = try detector.process(input.image)
            try Task.checkCancellation()
            return result
        }.value
    }

    /// Synchronous entry point useful for tests and callers already on a worker queue.
    func process(_ image: UIImage) throws -> DetectionResult {
        let processStart = ProcessInfo.processInfo.systemUptime
        let normalizedCGImage = try makeOrientationNormalizedCGImage(from: image)
        let normalizedSourceImage = UIImage(cgImage: normalizedCGImage, scale: 1, orientation: .up)
        let detectionCGImage = try makeDetectionCGImage(from: normalizedCGImage)
        let detectionPixelSize = CGSize(
            width: detectionCGImage.width,
            height: detectionCGImage.height
        )

        let request = VNDetectRectanglesRequest()
        // Keep a tolerance around 210:297 because perspective changes the apparent ratio;
        // the A4-specific score below then ranks the surviving candidates using all edges.
        let targetAspect = Float(min(paperSizeMM.width, paperSizeMM.height) / max(paperSizeMM.width, paperSizeMM.height))
        let adaptiveMinimum = max(0.1, targetAspect * 0.55)
        let adaptiveMaximum = min(1, targetAspect * 1.65)
        let minimumAspect = min(max(max(configuration.minimumA4AspectRatio, adaptiveMinimum), 0), 1)
        request.minimumAspectRatio = minimumAspect
        request.maximumAspectRatio = min(
            max(min(configuration.maximumA4AspectRatio, adaptiveMaximum), minimumAspect),
            1
        )
        request.minimumSize = min(max(configuration.minimumRectangleSize, 0), 1)
        request.minimumConfidence = min(max(configuration.minimumConfidence, 0), 1)
        request.maximumObservations = max(configuration.maximumObservations, 0)
        request.quadratureTolerance = min(max(configuration.quadratureTolerance, 0), 45)

        let handler = VNImageRequestHandler(cgImage: detectionCGImage, orientation: .up)
        try handler.perform([request])

        let observations = request.results ?? []
        guard !observations.isEmpty else {
            throw DetectionError.noA4RectangleFound
        }
        guard let best = observations
            .map({ Candidate(observation: $0, score: score($0, pixelSize: detectionPixelSize)) })
            .filter(isPlausiblePageCandidate)
            .max(by: { $0.score < $1.score }) else {
            throw DetectionError.unreliablePageBoundary
        }

        let detectedCorners = PageCorners(
            topLeft: best.observation.topLeft,
            topRight: best.observation.topRight,
            bottomLeft: best.observation.bottomLeft,
            bottomRight: best.observation.bottomRight
        )
        let corners = detectedCorners
        let correctedImage = try perspectiveCorrect(normalizedCGImage, corners: corners)

        return DetectionResult(
            normalizedSourceImage: normalizedSourceImage,
            correctedImage: correctedImage,
            corners: corners,
            confidence: best.observation.confidence,
            candidateScore: best.score,
            processingDuration: ProcessInfo.processInfo.systemUptime - processStart,
            detectionPixelSize: detectionPixelSize
        )
    }

    /// Returns a copy whose orientation is baked into the pixels and whose orientation is `.up`.
    func normalizeOrientation(_ image: UIImage) throws -> UIImage {
        let cgImage = try makeOrientationNormalizedCGImage(from: image)
        return UIImage(cgImage: cgImage, scale: 1, orientation: .up)
    }

    private func makeOrientationNormalizedCGImage(from image: UIImage) throws -> CGImage {
        if image.imageOrientation == .up, let cgImage = image.cgImage {
            return cgImage
        }

        let input: CIImage
        if let cgImage = image.cgImage {
            input = CIImage(cgImage: cgImage)
        } else if let ciImage = image.ciImage {
            input = ciImage
        } else if let ciImage = CIImage(image: image) {
            input = ciImage
        } else {
            throw DetectionError.imageCannotBeDecoded
        }

        let oriented = input.oriented(image.imageOrientation.cgImagePropertyOrientation)
        let normalizedExtentImage = oriented.translatedToOrigin()
        let extent = normalizedExtentImage.extent.integral
        guard extent.width >= 2,
              extent.height >= 2,
              let cgImage = ciContext.createCGImage(normalizedExtentImage, from: extent) else {
            throw DetectionError.imageCannotBeDecoded
        }
        return cgImage
    }

    private func makeDetectionCGImage(from source: CGImage) throws -> CGImage {
        let sourceLongEdge = CGFloat(max(source.width, source.height))
        let limit = configuration.maximumDetectionLongEdge
        guard limit > 0, sourceLongEdge > limit else {
            return source
        }

        let scale = limit / sourceLongEdge
        let scaledImage = CIImage(cgImage: source)
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .translatedToOrigin()
        let extent = scaledImage.extent.integral
        guard extent.isFiniteAndUsable,
              let output = ciContext.createCGImage(scaledImage, from: extent) else {
            throw DetectionError.imageCannotBeDecoded
        }
        return output
    }

    private func perspectiveCorrect(_ source: CGImage, corners: PageCorners) throws -> UIImage {
        let input = CIImage(cgImage: source)
        let width = input.extent.width
        let height = input.extent.height

        func pixelPoint(_ point: CGPoint) -> CGPoint {
            CGPoint(x: point.x * width, y: point.y * height)
        }

        guard let filter = CIFilter(name: "CIPerspectiveCorrection") else {
            throw DetectionError.perspectiveCorrectionFailed
        }
        filter.setValue(input, forKey: kCIInputImageKey)
        filter.setValue(CIVector(cgPoint: pixelPoint(corners.topLeft)), forKey: "inputTopLeft")
        filter.setValue(CIVector(cgPoint: pixelPoint(corners.topRight)), forKey: "inputTopRight")
        filter.setValue(CIVector(cgPoint: pixelPoint(corners.bottomLeft)), forKey: "inputBottomLeft")
        filter.setValue(CIVector(cgPoint: pixelPoint(corners.bottomRight)), forKey: "inputBottomRight")

        guard var corrected = filter.outputImage,
              corrected.extent.isFiniteAndUsable else {
            throw DetectionError.perspectiveCorrectionFailed
        }
        corrected = corrected.translatedToOrigin()

        let targetIsLandscape = paperSizeMM.width > paperSizeMM.height
        let correctedIsLandscape = corrected.extent.width > corrected.extent.height
        if targetIsLandscape != correctedIsLandscape {
            corrected = corrected
                .transformed(by: CGAffineTransform(rotationAngle: .pi / 2))
                .translatedToOrigin()
        }

        // Enforcing the selected ratio removes the
        // small residual aspect error left by noisy corner positions and makes normalized
        // coordinates map exactly to millimetres.
        let selectedAspect = paperSizeMM.width / paperSizeMM.height
        let desiredWidth = corrected.extent.height * selectedAspect
        let horizontalScale = desiredWidth / corrected.extent.width
        corrected = corrected
            .transformed(by: CGAffineTransform(scaleX: horizontalScale, y: 1))
            .translatedToOrigin()

        let longEdge = max(corrected.extent.width, corrected.extent.height)
        if configuration.maximumOutputLongEdge > 0,
           longEdge > configuration.maximumOutputLongEdge {
            let scale = configuration.maximumOutputLongEdge / longEdge
            corrected = corrected
                .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                .translatedToOrigin()
        }

        let outputExtent = corrected.extent.integral
        guard outputExtent.isFiniteAndUsable,
              let output = ciContext.createCGImage(corrected, from: outputExtent) else {
            throw DetectionError.perspectiveCorrectionFailed
        }
        return UIImage(cgImage: output, scale: 1, orientation: .up)
    }

    private func score(_ observation: VNRectangleObservation, pixelSize: CGSize) -> Float {
        let topLeft = observation.topLeft.scaled(to: pixelSize)
        let topRight = observation.topRight.scaled(to: pixelSize)
        let bottomLeft = observation.bottomLeft.scaled(to: pixelSize)
        let bottomRight = observation.bottomRight.scaled(to: pixelSize)

        let meanWidth = (
            topLeft.distance(to: topRight) + bottomLeft.distance(to: bottomRight)
        ) / 2
        let meanHeight = (
            topLeft.distance(to: bottomLeft) + topRight.distance(to: bottomRight)
        ) / 2
        let longSide = max(meanWidth, meanHeight)
        let shortSide = min(meanWidth, meanHeight)
        let apparentAspect = longSide > 0 ? shortSide / longSide : 0
        let selectedAspect = min(paperSizeMM.width, paperSizeMM.height) / max(paperSizeMM.width, paperSizeMM.height)
        let aspectError = abs(apparentAspect - selectedAspect) / selectedAspect
        let aspectScore = max(0, 1 - min(aspectError, 1))

        let normalizedPolygon = [
            observation.topLeft,
            observation.topRight,
            observation.bottomRight,
            observation.bottomLeft
        ]
        let polygonArea = normalizedPolygon.polygonArea
        // Do not saturate coverage: a printed inner border can have the same A4-like
        // ratio as the sheet. Preferring the largest plausible quadrilateral keeps
        // that border from silently becoming the physical page boundary.
        let coverageScore = min(max(polygonArea, 0), 1)

        let boundingBoxArea = observation.boundingBox.width * observation.boundingBox.height
        let fillScore = boundingBoxArea > 0
            ? min(max(polygonArea / boundingBoxArea, 0), 1)
            : 0

        return Float(aspectScore * 0.35 + coverageScore * 0.45 + fillScore * 0.15)
            + observation.confidence * 0.05
    }

    private func isPlausiblePageCandidate(_ candidate: Candidate) -> Bool {
        let observation = candidate.observation
        let polygon = [
            observation.topLeft,
            observation.topRight,
            observation.bottomRight,
            observation.bottomLeft
        ]
        let coverage = polygon.polygonArea
        guard coverage >= configuration.minimumPageCoverage,
              candidate.score >= configuration.minimumCandidateScore else { return false }

        let margin = configuration.minimumSourceEdgeMargin
        guard polygon.allSatisfy({ point in
            point.x >= margin
                && point.x <= 1 - margin
                && point.y >= margin
                && point.y <= 1 - margin
        }) else { return false }

        // Reject extremely unstable trapezoids that Vision can form from unrelated
        // internal strokes. Moderate camera perspective remains well inside this ratio.
        let top = observation.topLeft.distance(to: observation.topRight)
        let bottom = observation.bottomLeft.distance(to: observation.bottomRight)
        let left = observation.topLeft.distance(to: observation.bottomLeft)
        let right = observation.topRight.distance(to: observation.bottomRight)
        guard min(top, bottom, left, right) > 0 else { return false }
        let widthImbalance = max(top, bottom) / min(top, bottom)
        let heightImbalance = max(left, right) / min(left, right)
        return widthImbalance <= 2.4 && heightImbalance <= 2.4
    }
}

private extension UIImage.Orientation {
    var cgImagePropertyOrientation: CGImagePropertyOrientation {
        switch self {
        case .up: return .up
        case .upMirrored: return .upMirrored
        case .down: return .down
        case .downMirrored: return .downMirrored
        case .left: return .left
        case .leftMirrored: return .leftMirrored
        case .right: return .right
        case .rightMirrored: return .rightMirrored
        @unknown default: return .up
        }
    }
}

private extension CIImage {
    func translatedToOrigin() -> CIImage {
        transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
    }
}

private extension CGRect {
    var isFiniteAndUsable: Bool {
        origin.x.isFinite && origin.y.isFinite &&
            width.isFinite && height.isFinite &&
            width >= 2 && height >= 2 &&
            !isInfinite && !isNull
    }
}

private extension CGPoint {
    func scaled(to size: CGSize) -> CGPoint {
        CGPoint(x: x * size.width, y: y * size.height)
    }

    func distance(to other: CGPoint) -> CGFloat {
        hypot(other.x - x, other.y - y)
    }
}

private extension Array where Element == CGPoint {
    var polygonArea: CGFloat {
        guard count > 2 else { return 0 }
        var signedArea: CGFloat = 0
        for index in indices {
            let nextIndex = self.index(after: index) == endIndex ? startIndex : self.index(after: index)
            signedArea += self[index].x * self[nextIndex].y
            signedArea -= self[nextIndex].x * self[index].y
        }
        return abs(signedArea) / 2
    }
}
