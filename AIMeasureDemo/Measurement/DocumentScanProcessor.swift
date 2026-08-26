import Foundation
import UIKit

/// Production document scan used before geometry recognition.
///
/// The pipeline is model-free: Vision detects the selected paper boundary, Core Image
/// performs perspective correction, and OpenCV normalizes broad illumination while
/// preserving colored engineering strokes.
final class DocumentScanProcessor: @unchecked Sendable {
    struct Result: @unchecked Sendable {
        let scannedImage: UIImage
        let pageConfidence: Float
        let pageProcessingDuration: TimeInterval
        let totalProcessingDuration: TimeInterval
        let openCVProcessingDuration: TimeInterval
        let usedOpenCVEnhancement: Bool
        let warnings: [String]
    }

    private struct Transfer: @unchecked Sendable {
        let image: UIImage
        let paperSizeMM: CGSize
    }

    func process(_ image: UIImage, paperSizeMM: CGSize) async throws -> Result {
        let transfer = Transfer(image: image, paperSizeMM: paperSizeMM)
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
        let start = ProcessInfo.processInfo.systemUptime
        let pageDetector = A4PageDetector(paperSizeMM: transfer.paperSizeMM)
        var warnings: [String] = []
        let page = try pageDetector.process(transfer.image)
        try Task.checkCancellation()

        let openCVStart = ProcessInfo.processInfo.systemUptime
        var scannedImage = page.correctedImage
        var usedOpenCVEnhancement = false
        do {
            scannedImage = try OpenCVDocumentScanner.scanImage(scannedImage, style: .color)
            usedOpenCVEnhancement = true
        } catch {
            warnings.append("OpenCV 画面增强已回退：\(error.localizedDescription)")
        }
        let openCVDuration = ProcessInfo.processInfo.systemUptime - openCVStart
        try Task.checkCancellation()

        return Result(
            scannedImage: scannedImage,
            pageConfidence: page.confidence,
            pageProcessingDuration: page.processingDuration,
            totalProcessingDuration: ProcessInfo.processInfo.systemUptime - start,
            openCVProcessingDuration: openCVDuration,
            usedOpenCVEnhancement: usedOpenCVEnhancement,
            warnings: warnings
        )
    }
}
