import Foundation
import UIKit

/// Coordinates DocRes with the deterministic selected-paper perspective correction.
final class DocumentScanProcessor: @unchecked Sendable {
    struct Result: @unchecked Sendable {
        let scannedImage: UIImage
        let pageConfidence: Float
        let pageProcessingDuration: TimeInterval
        let totalProcessingDuration: TimeInterval
        let usedDewarping: Bool
        let usedRestoration: Bool
        let warnings: [String]
    }

    private struct Transfer: @unchecked Sendable {
        let image: UIImage
        let paperSizeMM: CGSize
    }

    func process(_ image: UIImage, paperSizeMM: CGSize) async throws -> Result {
        let transfer = Transfer(image: image, paperSizeMM: paperSizeMM)
        return try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let result = try Self.processSynchronously(transfer)
            try Task.checkCancellation()
            return result
        }.value
    }

    private static func processSynchronously(_ transfer: Transfer) throws -> Result {
        let start = ProcessInfo.processInfo.systemUptime
        let engine = DocResEngine()
        let pageDetector = A4PageDetector(paperSizeMM: transfer.paperSizeMM)
        let normalized = try pageDetector.normalizeOrientation(transfer.image)
        var warnings: [String] = []
        var usedDewarping = false
        let geometryInput: UIImage
        do {
            geometryInput = try engine.dewarp(normalized)
            usedDewarping = true
        } catch {
            geometryInput = normalized
            warnings.append("弯曲校正已回退：\(error.localizedDescription)")
        }

        let page: A4PageDetector.DetectionResult
        do {
            page = try pageDetector.process(geometryInput)
        } catch where usedDewarping {
            // A bad displacement field must never make the legacy page detector unusable.
            warnings.append("弯曲校正结果未找到可靠纸边，已使用原照片的纸边。")
            page = try pageDetector.process(normalized)
            usedDewarping = false
        }

        var scannedImage = page.correctedImage
        var usedRestoration = false
        do {
            scannedImage = try engine.restoreForScanning(scannedImage)
            usedRestoration = true
        } catch {
            warnings.append("文档画面增强已回退：\(error.localizedDescription)")
        }

        return Result(
            scannedImage: scannedImage,
            pageConfidence: page.confidence,
            pageProcessingDuration: page.processingDuration,
            totalProcessingDuration: ProcessInfo.processInfo.systemUptime - start,
            usedDewarping: usedDewarping,
            usedRestoration: usedRestoration,
            warnings: warnings
        )
    }
}
