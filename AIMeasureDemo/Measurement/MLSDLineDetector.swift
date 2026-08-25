import CoreImage
import CoreML
import Foundation

/// A normalized straight-line proposal emitted by M-LSD Tiny.
///
/// M-LSD is deliberately used only as a candidate generator. OCR masking,
/// physical-page conversion, ruler exclusion and geometric consolidation remain in
/// ``DrawingLineDetector`` so changing the neural model cannot change measurement
/// calibration or the manual point workflow.
struct MLSDLineCandidate: Equatable, Sendable {
    let start: CGPoint
    let end: CGPoint
    let confidence: Float
}

final class MLSDLineDetector: @unchecked Sendable {
    struct Configuration: Sendable {
        var inputDimension = 512
        var mapDimension = 256
        var maximumCandidateCount = 200
        var scoreThreshold: Float = 0.10
        var minimumMapLength: Float = 8

        static let `default` = Configuration()
    }

    enum DetectionError: LocalizedError {
        case modelUnavailable(String)
        case inputRenderingFailed
        case unexpectedOutput

        var errorDescription: String? {
            switch self {
            case .modelUnavailable(let detail):
                return "M-LSD Tiny 模型不可用：\(detail)"
            case .inputRenderingFailed:
                return "无法生成 M-LSD 输入图像。"
            case .unexpectedOutput:
                return "M-LSD 返回了无法解析的输出。"
            }
        }
    }

    private struct ScoredCenter {
        let x: Int
        let y: Int
        let score: Float
    }

    /// Core ML documents require serial predictions per model instance. Sharing a
    /// warmed model saves the model compilation/loading cost on every capture, while
    /// the lock also protects against a second capture finishing concurrently.
    private final class ModelStore: @unchecked Sendable {
        let lock = NSLock()
        let result: Result<MLModel, Error>

        init() {
            do {
                let bundles = [Bundle.main, Bundle(for: ModelBundleToken.self)]
                    + Bundle.allBundles
                guard let url = bundles.lazy.compactMap({
                    $0.url(forResource: "MLSDTiny512", withExtension: "mlmodelc")
                }).first else {
                    throw DetectionError.modelUnavailable("应用资源中没有 MLSDTiny512.mlmodelc")
                }
                let configuration = MLModelConfiguration()
                configuration.computeUnits = .all
                result = .success(try MLModel(contentsOf: url, configuration: configuration))
            } catch {
                result = .failure(error)
            }
        }
    }

    private final class ModelBundleToken: NSObject {}
    private static let modelStore = ModelStore()
    private static let ciContext = CIContext(options: [.cacheIntermediates: false])

    private let configuration: Configuration

    init(configuration: Configuration = .default) {
        self.configuration = configuration
    }

    func detect(in image: CGImage) throws -> [MLSDLineCandidate] {
        let pixelBuffer = try makeInputPixelBuffer(from: image)
        let model: MLModel
        switch Self.modelStore.result {
        case .success(let loaded):
            model = loaded
        case .failure(let error):
            throw DetectionError.modelUnavailable(error.localizedDescription)
        }

        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "image": MLFeatureValue(pixelBuffer: pixelBuffer)
        ])
        let output: MLFeatureProvider
        Self.modelStore.lock.lock()
        defer { Self.modelStore.lock.unlock() }
        output = try model.prediction(from: provider)
        guard let tensor = output.featureValue(for: "tp_map")?.multiArrayValue else {
            throw DetectionError.unexpectedOutput
        }
        return try decode(tensor)
    }

    private func makeInputPixelBuffer(from image: CGImage) throws -> CVPixelBuffer {
        let size = configuration.inputDimension
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        var optionalBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            size,
            size,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary,
            &optionalBuffer
        )
        guard status == kCVReturnSuccess, let pixelBuffer = optionalBuffer else {
            throw DetectionError.inputRenderingFailed
        }

        let source = CIImage(cgImage: image)
        let sourceExtent = source.extent
        guard sourceExtent.width > 0, sourceExtent.height > 0 else {
            throw DetectionError.inputRenderingFailed
        }
        // Match the official implementation: resize each axis to the square model
        // input, then map decoded endpoints back using independent x/y ratios.
        let transform = CGAffineTransform(
            scaleX: CGFloat(size) / sourceExtent.width,
            y: CGFloat(size) / sourceExtent.height
        )
        let resized = source.transformed(by: transform)
        Self.ciContext.render(
            resized,
            to: pixelBuffer,
            bounds: CGRect(x: 0, y: 0, width: size, height: size),
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        return pixelBuffer
    }

    private func decode(_ tensor: MLMultiArray) throws -> [MLSDLineCandidate] {
        let shape = tensor.shape.map(\.intValue)
        let strides = tensor.strides.map(\.intValue)
        guard shape.count == 4,
              strides.count == 4,
              shape[0] == 1,
              shape[1] >= 5,
              shape[2] == configuration.mapDimension,
              shape[3] == configuration.mapDimension else {
            throw DetectionError.unexpectedOutput
        }

        @inline(__always)
        func value(channel: Int, y: Int, x: Int) -> Float {
            let offset = channel * strides[1] + y * strides[2] + x * strides[3]
            switch tensor.dataType {
            case .float16:
                let bits = tensor.dataPointer.assumingMemoryBound(to: UInt16.self)[offset]
                return Float(Float16(bitPattern: bits))
            case .float32:
                return tensor.dataPointer.assumingMemoryBound(to: Float.self)[offset]
            case .double:
                return Float(tensor.dataPointer.assumingMemoryBound(to: Double.self)[offset])
            default:
                return tensor[offset].floatValue
            }
        }

        @inline(__always)
        func sigmoid(_ input: Float) -> Float {
            1 / (1 + exp(-input))
        }

        let height = shape[2]
        let width = shape[3]
        let threshold = configuration.scoreThreshold
        var centers: [ScoredCenter] = []
        centers.reserveCapacity(configuration.maximumCandidateCount * 2)

        // Official 3 x 3 local-maximum suppression on the center heatmap. Applying
        // the score threshold before sorting avoids allocating all 65,536 pixels.
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let score = sigmoid(value(channel: 0, y: y, x: x))
                guard score >= threshold else { continue }
                var isMaximum = true
                for neighborY in (y - 1)...(y + 1) where isMaximum {
                    for neighborX in (x - 1)...(x + 1) {
                        guard neighborX != x || neighborY != y else { continue }
                        if value(channel: 0, y: neighborY, x: neighborX)
                            > value(channel: 0, y: y, x: x) {
                            isMaximum = false
                            break
                        }
                    }
                }
                if isMaximum {
                    centers.append(ScoredCenter(x: x, y: y, score: score))
                }
            }
        }

        let selected = centers
            .sorted { $0.score > $1.score }
            .prefix(max(1, configuration.maximumCandidateCount))
        let mapScale = Float(configuration.mapDimension)
        var candidates: [MLSDLineCandidate] = []
        candidates.reserveCapacity(selected.count)

        for center in selected {
            let startX = Float(center.x) + value(channel: 1, y: center.y, x: center.x)
            let startY = Float(center.y) + value(channel: 2, y: center.y, x: center.x)
            let endX = Float(center.x) + value(channel: 3, y: center.y, x: center.x)
            let endY = Float(center.y) + value(channel: 4, y: center.y, x: center.x)
            let length = hypot(endX - startX, endY - startY)
            guard length >= configuration.minimumMapLength,
                  startX.isFinite,
                  startY.isFinite,
                  endX.isFinite,
                  endY.isFinite else { continue }

            candidates.append(
                MLSDLineCandidate(
                    start: CGPoint(
                        x: CGFloat(min(max(startX / mapScale, 0), 1)),
                        y: CGFloat(min(max(startY / mapScale, 0), 1))
                    ),
                    end: CGPoint(
                        x: CGFloat(min(max(endX / mapScale, 0), 1)),
                        y: CGFloat(min(max(endY / mapScale, 0), 1))
                    ),
                    confidence: center.score
                )
            )
        }
        return candidates
    }
}
