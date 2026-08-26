import Foundation
import UIKit

/// Model-free local document scan: Vision page detection, Core Image perspective
/// correction, then an OpenCV appearance pass selected by the user.
final class VisionOpenCVScanProcessor: @unchecked Sendable {
    enum Mode: String, CaseIterable, Identifiable, Sendable {
        case rectification
        case color
        case grayscale
        case blackAndWhite

        var id: Self { self }

        var title: String {
            switch self {
            case .rectification: "仅透视校正"
            case .color: "彩色扫描"
            case .grayscale: "灰度扫描"
            case .blackAndWhite: "黑白扫描"
            }
        }

        var detail: String {
            switch self {
            case .rectification:
                "只裁出纸张并校正为标准 A4 比例，不调整画面。"
            case .color:
                "均衡纸面光照并保留彩色线条，适合后续图形识别。"
            case .grayscale:
                "去除颜色并均衡亮度，适合文字和黑色工程图。"
            case .blackAndWhite:
                "输出纯黑白页面，最大程度分离背景与线条。"
            }
        }

        var systemImage: String {
            switch self {
            case .rectification: "crop.rotate"
            case .color: "paintpalette"
            case .grayscale: "circle.lefthalf.filled"
            case .blackAndWhite: "circle.righthalf.filled"
            }
        }

        fileprivate var openCVStyle: OpenCVDocumentScanStyle? {
            switch self {
            case .rectification: nil
            case .color: .color
            case .grayscale: .grayscale
            case .blackAndWhite: .blackAndWhite
            }
        }
    }

    struct Result: @unchecked Sendable {
        let rectifiedImage: UIImage
        let scannedImage: UIImage
        let pageConfidence: Float
        let pageCandidateScore: Float
        let pageProcessingDuration: TimeInterval
        let openCVProcessingDuration: TimeInterval
        let totalProcessingDuration: TimeInterval
    }

    private struct Input: @unchecked Sendable {
        let image: UIImage
        let mode: Mode
    }

    func process(_ image: UIImage, mode: Mode) async throws -> Result {
        let input = Input(image: image, mode: mode)
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try Self.processSynchronously(input)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func processSynchronously(_ input: Input) throws -> Result {
        let totalStart = ProcessInfo.processInfo.systemUptime
        var configuration = A4PageDetector.Configuration.default
        configuration.maximumOutputLongEdge = 2_048
        configuration.maximumObservations = 24
        configuration.minimumConfidence = 0.35
        configuration.quadratureTolerance = 42

        let page = try A4PageDetector(configuration: configuration).process(input.image)
        try Task.checkCancellation()

        let openCVStart = ProcessInfo.processInfo.systemUptime
        let scannedImage: UIImage
        if let style = input.mode.openCVStyle {
            scannedImage = try OpenCVDocumentScanner.scanImage(page.correctedImage, style: style)
        } else {
            scannedImage = page.correctedImage
        }
        let openCVDuration = ProcessInfo.processInfo.systemUptime - openCVStart
        try Task.checkCancellation()

        return Result(
            rectifiedImage: page.correctedImage,
            scannedImage: scannedImage,
            pageConfidence: page.confidence,
            pageCandidateScore: page.candidateScore,
            pageProcessingDuration: page.processingDuration,
            openCVProcessingDuration: openCVDuration,
            totalProcessingDuration: ProcessInfo.processInfo.systemUptime - totalStart
        )
    }
}
