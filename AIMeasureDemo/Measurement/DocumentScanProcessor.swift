import Foundation
import UIKit

/// Normalizes a page that has already been rectified by VisionKit or a scanner app.
///
/// Page-boundary detection intentionally does not happen here. The production camera
/// flow uses `VNDocumentCameraViewController`, which tracks the page over multiple
/// frames and lets the user correct its corners. Existing scans are already rectified
/// and should not be cropped a second time by a generic rectangle detector.
final class DocumentScanProcessor: @unchecked Sendable {
    enum Source: String, Equatable, Sendable {
        case systemDocumentCamera
        case importedScan

        var title: String {
            switch self {
            case .systemDocumentCamera:
                "Apple 系统文档扫描"
            case .importedScan:
                "已有扫描图"
            }
        }
    }

    struct Configuration: Sendable {
        /// Keep enough pixels for small dimensions and tolerance symbols. Geometry
        /// detectors can derive their own lower-resolution working image later.
        var maximumOutputLongEdge: CGFloat = 4_800
        /// Above this relative ratio difference, warn that the selected paper format
        /// may not match the scanned page. The image is still normalized because the
        /// user explicitly selected its physical paper size.
        var aspectMismatchWarningThreshold: CGFloat = 0.06
        /// Imported images are expected to have already been cropped and rectified.
        /// A much larger mismatch usually means the wrong paper format was selected
        /// and silently stretching it would invalidate all measurements.
        var maximumImportedAspectMismatch: CGFloat = 0.12

        static let `default` = Configuration()
    }

    struct Result: @unchecked Sendable {
        let scannedImage: UIImage
        let source: Source
        let totalProcessingDuration: TimeInterval
        let outputPixelSize: CGSize
        let relativeAspectAdjustment: CGFloat
        let rotatedToMatchPaper: Bool
        let warnings: [String]
    }

    enum ProcessingError: LocalizedError {
        case imageCannotBeDecoded
        case invalidPaperSize
        case importedScanPaperMismatch
        case renderingFailed

        var errorDescription: String? {
            switch self {
            case .imageCannotBeDecoded:
                "无法读取扫描图像。"
            case .invalidPaperSize:
                "图纸宽高无效，请重新选择纸张规格。"
            case .importedScanPaperMismatch:
                "导入扫描图的页面比例与所选图纸差异过大，请确认纸张规格、方向，或重新裁正图片。"
            case .renderingFailed:
                "扫描图高分辨率归一化失败，请重新扫描。"
            }
        }
    }

    private struct Transfer: @unchecked Sendable {
        let image: UIImage
        let paperSizeMM: CGSize
        let source: Source
        let configuration: Configuration
    }

    private let configuration: Configuration

    init(configuration: Configuration = .default) {
        self.configuration = configuration
    }

    func process(
        _ image: UIImage,
        paperSizeMM: CGSize,
        source: Source = .importedScan
    ) async throws -> Result {
        let transfer = Transfer(
            image: image,
            paperSizeMM: paperSizeMM,
            source: source,
            configuration: configuration
        )
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let result = try Self.processSynchronously(transfer)
            try Task.checkCancellation()
            return result
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func processSynchronously(_ transfer: Transfer) throws -> Result {
        try Task.checkCancellation()
        let start = ProcessInfo.processInfo.systemUptime
        let paperSize = transfer.paperSizeMM
        guard paperSize.width.isFinite,
              paperSize.height.isFinite,
              paperSize.width > 0,
              paperSize.height > 0 else {
            throw ProcessingError.invalidPaperSize
        }
        let normalizedImage = try normalizeOrientation(transfer.image)
        guard normalizedImage.size.width.isFinite,
              normalizedImage.size.height.isFinite,
              normalizedImage.size.width >= 2,
              normalizedImage.size.height >= 2 else {
            throw ProcessingError.imageCannotBeDecoded
        }

        let targetIsLandscape = paperSize.width > paperSize.height
        let sourceIsLandscape = normalizedImage.size.width > normalizedImage.size.height
        let shouldRotate = targetIsLandscape != sourceIsLandscape
        let orientedSourceSize = shouldRotate
            ? CGSize(width: normalizedImage.size.height, height: normalizedImage.size.width)
            : normalizedImage.size

        let targetAspect = paperSize.width / paperSize.height
        let sourceAspect = orientedSourceSize.width / orientedSourceSize.height
        let relativeAdjustment = abs(sourceAspect - targetAspect) / targetAspect
        if transfer.source == .importedScan,
           relativeAdjustment > transfer.configuration.maximumImportedAspectMismatch {
            throw ProcessingError.importedScanPaperMismatch
        }
        let sourcePixelLongEdge = max(
            orientedSourceSize.width * normalizedImage.scale,
            orientedSourceSize.height * normalizedImage.scale
        )
        let outputSize = outputPixelSize(
            paperSizeMM: paperSize,
            outputLongEdge: min(
                sourcePixelLongEdge,
                transfer.configuration.maximumOutputLongEdge
            )
        )
        try Task.checkCancellation()
        let output = try render(
            normalizedImage,
            outputSize: outputSize,
            rotatingQuarterTurn: shouldRotate
        )
        try Task.checkCancellation()

        var warnings: [String] = []
        if relativeAdjustment > transfer.configuration.aspectMismatchWarningThreshold {
            warnings.append("扫描页比例与所选纸张差异较大，请确认纸张规格和方向")
        }
        if shouldRotate {
            warnings.append("已按所选纸张方向旋转扫描页")
        }

        return Result(
            scannedImage: output,
            source: transfer.source,
            totalProcessingDuration: ProcessInfo.processInfo.systemUptime - start,
            outputPixelSize: outputSize,
            relativeAspectAdjustment: relativeAdjustment,
            rotatedToMatchPaper: shouldRotate,
            warnings: warnings
        )
    }

    private static func outputPixelSize(
        paperSizeMM: CGSize,
        outputLongEdge: CGFloat
    ) -> CGSize {
        let limit = max(2, outputLongEdge.rounded(.down))
        let aspect = paperSizeMM.width / paperSizeMM.height
        if aspect >= 1 {
            return CGSize(width: limit, height: max(2, (limit / aspect).rounded()))
        }
        return CGSize(width: max(2, (limit * aspect).rounded()), height: limit)
    }

    private static func normalizeOrientation(_ image: UIImage) throws -> UIImage {
        guard image.cgImage != nil || image.ciImage != nil else {
            throw ProcessingError.imageCannotBeDecoded
        }
        guard image.imageOrientation != .up else { return image }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let pixelSize = CGSize(
            width: image.size.width * image.scale,
            height: image.size.height * image.scale
        )
        let output = UIGraphicsImageRenderer(size: pixelSize, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: pixelSize))
            image.draw(in: CGRect(origin: .zero, size: pixelSize))
        }
        guard output.cgImage != nil else { throw ProcessingError.renderingFailed }
        return output
    }

    private static func render(
        _ image: UIImage,
        outputSize: CGSize,
        rotatingQuarterTurn: Bool
    ) throws -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard

        let renderer = UIGraphicsImageRenderer(size: outputSize, format: format)
        let output = renderer.image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: outputSize))

            if rotatingQuarterTurn {
                let graphics = context.cgContext
                graphics.translateBy(x: outputSize.width / 2, y: outputSize.height / 2)
                graphics.rotate(by: .pi / 2)
                image.draw(
                    in: CGRect(
                        x: -outputSize.height / 2,
                        y: -outputSize.width / 2,
                        width: outputSize.height,
                        height: outputSize.width
                    )
                )
            } else {
                image.draw(in: CGRect(origin: .zero, size: outputSize))
            }
        }

        guard output.size.width >= 2,
              output.size.height >= 2,
              output.cgImage != nil else {
            throw ProcessingError.renderingFailed
        }
        return output
    }
}
