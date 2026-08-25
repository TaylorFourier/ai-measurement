import CoreGraphics
import CoreImage
import CoreML
import Foundation
import UIKit

/// Local Core ML implementation of DocRes' prompt-guided restoration pipeline.
///
/// Channel order and prompt construction intentionally follow the official OpenCV
/// inference code: the restoration network receives BGR image channels followed by
/// three task-prompt channels. No photograph leaves the device.
final class DocResEngine: @unchecked Sendable {
    enum Task: String, CaseIterable, Hashable, Sendable {
        case dewarping
        case deshadowing
        case appearance
        case deblurring
        case binarization
        case endToEnd
    }

    enum EngineError: LocalizedError {
        case modelUnavailable(String)
        case imageCannotBeDecoded
        case allocationFailed
        case unexpectedModelOutput(String)

        var errorDescription: String? {
            switch self {
            case .modelUnavailable(let detail):
                return "DocRes 本地模型不可用：\(detail)"
            case .imageCannotBeDecoded:
                return "DocRes 无法读取照片像素。"
            case .allocationFailed:
                return "设备内存不足，无法建立 DocRes 输入。"
            case .unexpectedModelOutput(let detail):
                return "DocRes 模型输出异常：\(detail)"
            }
        }
    }

    private enum RestorationPrompt {
        case deshadowing
        case appearance
    }

    private final class ModelBundleToken: NSObject {}

    private final class ModelStore: @unchecked Sendable {
        let lock = NSLock()
        let docRes: Result<MLModel, Error>
        let mbd: Result<MLModel, Error>

        init() {
            docRes = Self.loadModel(named: "DocRes")
            mbd = Self.loadModel(named: "DocResMBD")
        }

        private static func loadModel(named name: String) -> Result<MLModel, Error> {
            Result {
                let bundles = [Bundle.main, Bundle(for: ModelBundleToken.self)] + Bundle.allBundles
                guard let url = bundles.lazy.compactMap({
                    $0.url(forResource: name, withExtension: "mlmodelc")
                }).first else {
                    throw EngineError.modelUnavailable("应用资源中没有 \(name).mlmodelc")
                }
                let configuration = MLModelConfiguration()
                configuration.computeUnits = .all
                return try MLModel(contentsOf: url, configuration: configuration)
            }
        }
    }

    private static let modelStore = ModelStore()
    private let maximumWorkingLongEdge = 1_600
    private let dewarpDimension = 256
    private let restorationDimension = 256
    private let maskDimension = 448

    func dewarp(_ image: UIImage) throws -> UIImage {
        let source = try Raster(image: image, maximumLongEdge: maximumWorkingLongEdge)
        let mask = try documentMask(for: source)
            .closed(iterations: 3)
            .thresholded(at: 100 / 255)
        let smallImage = source.resized(width: dewarpDimension, height: dewarpDimension)
        let smallMask = mask.resized(width: dewarpDimension, height: dewarpDimension)

        let input = try makeArray(channels: 6, dimension: dewarpDimension)
        let pointer = input.dataPointer.assumingMemoryBound(to: Float.self)
        let plane = dewarpDimension * dewarpDimension
        for y in 0..<dewarpDimension {
            for x in 0..<dewarpDimension {
                let index = y * dewarpDimension + x
                let pixel = smallImage.pixel(x: x, y: y)
                let isDocument = smallMask.values[index] > 0.5
                pointer[index] = isDocument ? Float(pixel.b) / 255 : 0
                pointer[plane + index] = isDocument ? Float(pixel.g) / 255 : 0
                pointer[2 * plane + index] = isDocument ? Float(pixel.r) / 255 : 0
                pointer[3 * plane + index] = Float(x) / Float(dewarpDimension)
                pointer[4 * plane + index] = Float(y) / Float(dewarpDimension)
                pointer[5 * plane + index] = isDocument ? 1 : 0
            }
        }

        let output = try predictDocRes(input)
        var flowX = try outputPlane(output, channel: 0, dimension: dewarpDimension)
        var flowY = try outputPlane(output, channel: 1, dimension: dewarpDimension)
        for y in 0..<dewarpDimension {
            for x in 0..<dewarpDimension {
                let index = y * dewarpDimension + x
                flowX[index] += Float(x) / Float(dewarpDimension)
                flowY[index] += Float(y) / Float(dewarpDimension)
            }
        }
        for _ in 0..<15 {
            flowX = Self.boxBlur3x3(flowX, width: dewarpDimension, height: dewarpDimension)
            flowY = Self.boxBlur3x3(flowY, width: dewarpDimension, height: dewarpDimension)
        }
        return try source.remapped(flowX: flowX, flowY: flowY, flowDimension: dewarpDimension).uiImage()
    }

    /// Complete task surface provided by the upstream DocRes inference program.
    func process(_ image: UIImage, task: Task) throws -> UIImage {
        switch task {
        case .dewarping:
            return try dewarp(image)
        case .deshadowing:
            return try restore(image, prompt: .deshadowing)
        case .appearance:
            return try restore(image, prompt: .appearance)
        case .deblurring:
            return try directRestoration(image, prompt: { $0.edgePrompt() })
        case .binarization:
            return try binarize(image)
        case .endToEnd:
            let dewarped = try dewarp(image)
            return try restoreForScanning(dewarped)
        }
    }

    /// Official DocRes end-to-end path after geometric rectification:
    /// deshadowing followed by appearance restoration.
    func restoreForScanning(_ image: UIImage) throws -> UIImage {
        let deshadowed = try restore(image, prompt: .deshadowing)
        return try restore(deshadowed, prompt: .appearance)
    }

    private func documentMask(for source: Raster) throws -> FloatPlane {
        let resized = source
            .resized(width: maskDimension, height: maskDimension)
            .gaussianBlurred(radius: 7, sigma: 2.6)
        let input = try makeArray(channels: 3, dimension: maskDimension)
        let pointer = input.dataPointer.assumingMemoryBound(to: Float.self)
        let plane = maskDimension * maskDimension
        for y in 0..<maskDimension {
            for x in 0..<maskDimension {
                let index = y * maskDimension + x
                let pixel = resized.pixel(x: x, y: y)
                // MBD converts the OpenCV BGR source to RGB before inference.
                pointer[index] = Float(pixel.r) / 255
                pointer[plane + index] = Float(pixel.g) / 255
                pointer[2 * plane + index] = Float(pixel.b) / 255
            }
        }

        let model: MLModel
        switch Self.modelStore.mbd {
        case .success(let loaded): model = loaded
        case .failure(let error): throw EngineError.modelUnavailable(error.localizedDescription)
        }
        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "input": MLFeatureValue(multiArray: input)
        ])
        let prediction: MLFeatureProvider
        Self.modelStore.lock.lock()
        defer { Self.modelStore.lock.unlock() }
        prediction = try model.prediction(from: provider)
        guard let output = prediction.featureValue(for: "mask")?.multiArrayValue else {
            throw EngineError.unexpectedModelOutput("缺少 mask")
        }
        return FloatPlane(
            width: maskDimension,
            height: maskDimension,
            values: try outputPlane(output, channel: 0, dimension: maskDimension)
        )
    }

    private func restore(_ image: UIImage, prompt: RestorationPrompt) throws -> UIImage {
        let source = try Raster(image: image, maximumLongEdge: maximumWorkingLongEdge)
        let square = source.resized(width: restorationDimension, height: restorationDimension)
        let background = square.localBackground()
        let promptRaster: Raster
        switch prompt {
        case .deshadowing:
            promptRaster = background
        case .appearance:
            promptRaster = square.normalizedDifference(from: background)
        }

        let predicted = try runRestorationModel(image: square, prompt: promptRaster)
        // Mobile optimization of the official >1600 px path: transfer the network's
        // low-frequency correction back to the source pixels. Fine drawing strokes stay
        // at the page detector's 1600 px resolution instead of being upscaled from 256.
        return try source.applyingCorrection(predicted: predicted, reference: square).uiImage()
    }

    private func directRestoration(
        _ image: UIImage,
        prompt: (Raster) -> Raster
    ) throws -> UIImage {
        let source = try Raster(image: image, maximumLongEdge: maximumWorkingLongEdge)
        let square = source.resized(width: restorationDimension, height: restorationDimension)
        let predicted = try runRestorationModel(image: square, prompt: prompt(square))
        return try predicted.resized(width: source.width, height: source.height).uiImage()
    }

    private func binarize(_ image: UIImage) throws -> UIImage {
        let source = try Raster(image: image, maximumLongEdge: maximumWorkingLongEdge)
        let square = source.resized(width: restorationDimension, height: restorationDimension)
        let input = try restorationInput(image: square, prompt: square.binarizationPrompt())
        let output = try predictDocRes(input)
        let first = try outputPlane(output, channel: 0, dimension: restorationDimension)
        let second = try outputPlane(output, channel: 1, dimension: restorationDimension)
        var pixels = [UInt8](repeating: 255, count: restorationDimension * restorationDimension * 4)
        for index in 0..<(restorationDimension * restorationDimension) {
            let value: UInt8 = second[index] > first[index] ? 255 : 0
            pixels[index * 4] = value
            pixels[index * 4 + 1] = value
            pixels[index * 4 + 2] = value
        }
        let binary = Raster(width: restorationDimension, height: restorationDimension, pixels: pixels)
        return try binary.resized(width: source.width, height: source.height).uiImage()
    }

    private func runRestorationModel(image: Raster, prompt: Raster) throws -> Raster {
        let input = try restorationInput(image: image, prompt: prompt)
        let output = try predictDocRes(input)
        return try Raster(docResOutput: output, dimension: restorationDimension)
    }

    private func restorationInput(image: Raster, prompt: Raster) throws -> MLMultiArray {
        let input = try makeArray(channels: 6, dimension: restorationDimension)
        let pointer = input.dataPointer.assumingMemoryBound(to: Float.self)
        let plane = restorationDimension * restorationDimension
        for y in 0..<restorationDimension {
            for x in 0..<restorationDimension {
                let index = y * restorationDimension + x
                let pixel = image.pixel(x: x, y: y)
                let task = prompt.pixel(x: x, y: y)
                pointer[index] = Float(pixel.b) / 255
                pointer[plane + index] = Float(pixel.g) / 255
                pointer[2 * plane + index] = Float(pixel.r) / 255
                pointer[3 * plane + index] = Float(task.b) / 255
                pointer[4 * plane + index] = Float(task.g) / 255
                pointer[5 * plane + index] = Float(task.r) / 255
            }
        }
        return input
    }

    private func predictDocRes(_ input: MLMultiArray) throws -> MLMultiArray {
        let model: MLModel
        switch Self.modelStore.docRes {
        case .success(let loaded): model = loaded
        case .failure(let error): throw EngineError.modelUnavailable(error.localizedDescription)
        }
        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "input": MLFeatureValue(multiArray: input)
        ])
        let prediction: MLFeatureProvider
        Self.modelStore.lock.lock()
        defer { Self.modelStore.lock.unlock() }
        prediction = try model.prediction(from: provider)
        guard let output = prediction.featureValue(for: "output")?.multiArrayValue else {
            throw EngineError.unexpectedModelOutput("缺少 output")
        }
        return output
    }

    private func makeArray(channels: Int, dimension: Int) throws -> MLMultiArray {
        do {
            return try MLMultiArray(
                shape: [1, NSNumber(value: channels), NSNumber(value: dimension), NSNumber(value: dimension)],
                dataType: .float32
            )
        } catch {
            throw EngineError.allocationFailed
        }
    }

    private func outputPlane(_ output: MLMultiArray, channel: Int, dimension: Int) throws -> [Float] {
        let shape = output.shape.map(\.intValue)
        let strides = output.strides.map(\.intValue)
        guard shape.count == 4,
              shape[0] == 1,
              shape[1] > channel,
              shape[2] == dimension,
              shape[3] == dimension else {
            throw EngineError.unexpectedModelOutput("形状为 \(shape)")
        }
        var values = [Float](repeating: 0, count: dimension * dimension)
        for y in 0..<dimension {
            for x in 0..<dimension {
                let offset = channel * strides[1] + y * strides[2] + x * strides[3]
                values[y * dimension + x] = Self.floatValue(output, offset: offset)
            }
        }
        return values
    }

    private static func floatValue(_ array: MLMultiArray, offset: Int) -> Float {
        switch array.dataType {
        case .float16:
            let bits = array.dataPointer.assumingMemoryBound(to: UInt16.self)[offset]
            return Float(Float16(bitPattern: bits))
        case .float32:
            return array.dataPointer.assumingMemoryBound(to: Float.self)[offset]
        case .double:
            return Float(array.dataPointer.assumingMemoryBound(to: Double.self)[offset])
        default:
            return array[offset].floatValue
        }
    }

    private static func boxBlur3x3(_ values: [Float], width: Int, height: Int) -> [Float] {
        var output = [Float](repeating: 0, count: values.count)
        for y in 0..<height {
            for x in 0..<width {
                var sum: Float = 0
                for offsetY in -1...1 {
                    let sampleY = min(max(y + offsetY, 0), height - 1)
                    for offsetX in -1...1 {
                        let sampleX = min(max(x + offsetX, 0), width - 1)
                        sum += values[sampleY * width + sampleX]
                    }
                }
                output[y * width + x] = sum / 9
            }
        }
        return output
    }
}

private struct FloatPlane {
    let width: Int
    let height: Int
    var values: [Float]

    func resized(width targetWidth: Int, height targetHeight: Int) -> Self {
        var output = [Float](repeating: 0, count: targetWidth * targetHeight)
        for y in 0..<targetHeight {
            let sourceY = (Float(y) + 0.5) * Float(height) / Float(targetHeight) - 0.5
            for x in 0..<targetWidth {
                let sourceX = (Float(x) + 0.5) * Float(width) / Float(targetWidth) - 0.5
                output[y * targetWidth + x] = sample(x: sourceX, y: sourceY)
            }
        }
        return Self(width: targetWidth, height: targetHeight, values: output)
    }

    func thresholded(at threshold: Float) -> Self {
        Self(width: width, height: height, values: values.map { $0 > threshold ? 1 : 0 })
    }

    func closed(iterations: Int) -> Self {
        var result = self
        for _ in 0..<iterations { result = result.morphology(takesMaximum: true) }
        for _ in 0..<iterations { result = result.morphology(takesMaximum: false) }
        return result
    }

    private func morphology(takesMaximum: Bool) -> Self {
        var output = [Float](repeating: 0, count: values.count)
        for y in 0..<height {
            for x in 0..<width {
                var selected = takesMaximum ? -Float.infinity : Float.infinity
                for offsetY in -1...1 {
                    let sampleY = min(max(y + offsetY, 0), height - 1)
                    for offsetX in -1...1 {
                        let sampleX = min(max(x + offsetX, 0), width - 1)
                        let value = values[sampleY * width + sampleX]
                        selected = takesMaximum ? max(selected, value) : min(selected, value)
                    }
                }
                output[y * width + x] = selected
            }
        }
        return Self(width: width, height: height, values: output)
    }

    private func sample(x: Float, y: Float) -> Float {
        let x0 = min(max(Int(floor(x)), 0), width - 1)
        let y0 = min(max(Int(floor(y)), 0), height - 1)
        let x1 = min(x0 + 1, width - 1)
        let y1 = min(y0 + 1, height - 1)
        let tx = min(max(x - Float(x0), 0), 1)
        let ty = min(max(y - Float(y0), 0), 1)
        let top = values[y0 * width + x0] * (1 - tx) + values[y0 * width + x1] * tx
        let bottom = values[y1 * width + x0] * (1 - tx) + values[y1 * width + x1] * tx
        return top * (1 - ty) + bottom * ty
    }
}

private struct Raster {
    struct Pixel {
        let r: UInt8
        let g: UInt8
        let b: UInt8
    }

    let width: Int
    let height: Int
    var pixels: [UInt8] // RGBA, top-left origin
    private static let promptCIContext = CIContext(options: [.cacheIntermediates: false])

    init(image: UIImage, maximumLongEdge: Int) throws {
        guard let cgImage = image.cgImage else { throw DocResEngine.EngineError.imageCannotBeDecoded }
        let longEdge = max(cgImage.width, cgImage.height)
        let scale = longEdge > maximumLongEdge
            ? CGFloat(maximumLongEdge) / CGFloat(longEdge)
            : 1
        let targetWidth = max(2, Int((CGFloat(cgImage.width) * scale).rounded()))
        let targetHeight = max(2, Int((CGFloat(cgImage.height) * scale).rounded()))
        self = try Self(cgImage: cgImage, width: targetWidth, height: targetHeight)
    }

    init(cgImage: CGImage, width: Int, height: Int) throws {
        self.width = width
        self.height = height
        pixels = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.union(
            CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        )
        let rendered = pixels.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress,
                  let context = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo.rawValue
                  ) else { return false }
            context.interpolationQuality = .high
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { throw DocResEngine.EngineError.imageCannotBeDecoded }
    }

    init(width: Int, height: Int, pixels: [UInt8]) {
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    init(docResOutput output: MLMultiArray, dimension: Int) throws {
        let shape = output.shape.map(\.intValue)
        let strides = output.strides.map(\.intValue)
        guard shape.count == 4, shape[0] == 1, shape[1] >= 3,
              shape[2] == dimension, shape[3] == dimension else {
            throw DocResEngine.EngineError.unexpectedModelOutput("形状为 \(shape)")
        }
        width = dimension
        height = dimension
        pixels = [UInt8](repeating: 255, count: dimension * dimension * 4)
        func value(channel: Int, y: Int, x: Int) -> UInt8 {
            let offset = channel * strides[1] + y * strides[2] + x * strides[3]
            let raw: Float
            switch output.dataType {
            case .float16:
                let bits = output.dataPointer.assumingMemoryBound(to: UInt16.self)[offset]
                raw = Float(Float16(bitPattern: bits))
            case .float32:
                raw = output.dataPointer.assumingMemoryBound(to: Float.self)[offset]
            case .double:
                raw = Float(output.dataPointer.assumingMemoryBound(to: Double.self)[offset])
            default:
                raw = output[offset].floatValue
            }
            return UInt8((min(max(raw, 0), 1) * 255).rounded())
        }
        for y in 0..<dimension {
            for x in 0..<dimension {
                let destination = (y * dimension + x) * 4
                // Model output follows the input's BGR ordering.
                pixels[destination] = value(channel: 2, y: y, x: x)
                pixels[destination + 1] = value(channel: 1, y: y, x: x)
                pixels[destination + 2] = value(channel: 0, y: y, x: x)
            }
        }
    }

    func pixel(x: Int, y: Int) -> Pixel {
        let offset = (y * width + x) * 4
        return Pixel(r: pixels[offset], g: pixels[offset + 1], b: pixels[offset + 2])
    }

    func resized(width targetWidth: Int, height targetHeight: Int) -> Self {
        guard targetWidth != width || targetHeight != height else { return self }
        guard let source = try? cgImage(),
              let result = try? Self(cgImage: source, width: targetWidth, height: targetHeight) else {
            return self
        }
        return result
    }

    func gaussianBlurred(radius: Int, sigma: Float) -> Self {
        guard radius > 0 else { return self }
        let kernel = (-radius...radius).map { offset -> Float in
            exp(-Float(offset * offset) / (2 * sigma * sigma))
        }
        let sum = kernel.reduce(0, +)
        let normalized = kernel.map { $0 / sum }
        var horizontal = [UInt8](repeating: 0, count: pixels.count)
        var output = [UInt8](repeating: 0, count: pixels.count)
        for y in 0..<height {
            for x in 0..<width {
                for channel in 0..<3 {
                    var value: Float = 0
                    for offset in -radius...radius {
                        let sampleX = min(max(x + offset, 0), width - 1)
                        value += Float(pixels[(y * width + sampleX) * 4 + channel]) * normalized[offset + radius]
                    }
                    horizontal[(y * width + x) * 4 + channel] = UInt8(min(max(value.rounded(), 0), 255))
                }
                horizontal[(y * width + x) * 4 + 3] = 255
            }
        }
        for y in 0..<height {
            for x in 0..<width {
                for channel in 0..<3 {
                    var value: Float = 0
                    for offset in -radius...radius {
                        let sampleY = min(max(y + offset, 0), height - 1)
                        value += Float(horizontal[(sampleY * width + x) * 4 + channel]) * normalized[offset + radius]
                    }
                    output[(y * width + x) * 4 + channel] = UInt8(min(max(value.rounded(), 0), 255))
                }
                output[(y * width + x) * 4 + 3] = 255
            }
        }
        return Self(width: width, height: height, pixels: output)
    }

    /// OpenCV equivalent used by both DocRes deshadowing and appearance prompts:
    /// 7x7 dilation followed by a 21x21 median background estimate.
    func localBackground() -> Self {
        guard let source = try? cgImage(),
              let maximum = CIFilter(name: "CIMorphologyMaximum") else { return self }
        let extent = CGRect(x: 0, y: 0, width: width, height: height)
        maximum.setValue(CIImage(cgImage: source), forKey: kCIInputImageKey)
        maximum.setValue(3, forKey: kCIInputRadiusKey)
        guard var background = maximum.outputImage?.cropped(to: extent) else { return self }

        // Core Image's median filter is 3x3. Ten passes provide the same 21-pixel
        // receptive-field radius as DocRes' 21x21 OpenCV median while staying on GPU.
        for _ in 0..<10 {
            guard let median = CIFilter(name: "CIMedianFilter") else { break }
            median.setValue(background, forKey: kCIInputImageKey)
            guard let output = median.outputImage else { break }
            background = output.cropped(to: extent)
        }
        guard let cgImage = Self.promptCIContext.createCGImage(background, from: extent),
              let raster = try? Self(cgImage: cgImage, width: width, height: height) else {
            return self
        }
        return raster
    }

    func normalizedDifference(from background: Self) -> Self {
        var values = [Int](repeating: 0, count: width * height * 3)
        var minima = [Int](repeating: 255, count: 3)
        var maxima = [Int](repeating: 0, count: 3)
        for index in 0..<(width * height) {
            for channel in 0..<3 {
                let value = 255 - abs(Int(pixels[index * 4 + channel]) - Int(background.pixels[index * 4 + channel]))
                values[index * 3 + channel] = value
                minima[channel] = min(minima[channel], value)
                maxima[channel] = max(maxima[channel], value)
            }
        }
        var output = [UInt8](repeating: 255, count: width * height * 4)
        for index in 0..<(width * height) {
            for channel in 0..<3 {
                let range = max(maxima[channel] - minima[channel], 1)
                let normalized = (values[index * 3 + channel] - minima[channel]) * 255 / range
                output[index * 4 + channel] = UInt8(normalized)
            }
        }
        return Self(width: width, height: height, pixels: output)
    }

    func edgePrompt() -> Self {
        let gray = grayscaleValues()
        let edges = sobelMagnitude(gray)
        var output = [UInt8](repeating: 255, count: width * height * 4)
        for index in 0..<(width * height) {
            let value = UInt8(min(max(edges[index].rounded(), 0), 255))
            output[index * 4] = value
            output[index * 4 + 1] = value
            output[index * 4 + 2] = value
        }
        return Self(width: width, height: height, pixels: output)
    }

    func binarizationPrompt() -> Self {
        let gray = grayscaleValues()
        let firstWindow = Self.oddWindow(around: Int(Double(min(width, height)) * 0.05))
        let secondWindow = Self.oddWindow(around: Int(Double(min(width, height)) * 0.10))
        let firstThreshold = Self.sauvolaThreshold(gray, width: width, height: height, window: firstWindow)
        let maximum = gray.max() ?? 255
        var contrast = [Float](repeating: 0, count: gray.count)
        for index in gray.indices where gray[index] > firstThreshold[index] {
            let denominator = max(maximum - firstThreshold[index], 0.0001)
            contrast[index] = min(max((gray[index] - firstThreshold[index]) / denominator * 255, 0), 255)
        }
        let secondThreshold = Self.sauvolaThreshold(
            contrast,
            width: width,
            height: height,
            window: secondWindow
        )
        let edges = sobelMagnitude(gray)
        var output = [UInt8](repeating: 255, count: width * height * 4)
        for index in gray.indices {
            // Raster is RGBA while restorationInput reads prompt as BGR. Store the
            // official prompt order (threshold, high frequency, binary) accordingly.
            output[index * 4] = contrast[index] > secondThreshold[index] ? 255 : 0 // R: binary
            output[index * 4 + 1] = UInt8(min(max(edges[index].rounded(), 0), 255)) // G: edges
            output[index * 4 + 2] = UInt8(min(max(secondThreshold[index].rounded(), 0), 255)) // B: threshold
        }
        return Self(width: width, height: height, pixels: output)
    }

    private func grayscaleValues() -> [Float] {
        var gray = [Float](repeating: 0, count: width * height)
        for index in 0..<(width * height) {
            let red = Float(pixels[index * 4])
            let green = Float(pixels[index * 4 + 1])
            let blue = Float(pixels[index * 4 + 2])
            gray[index] = red * 0.299 + green * 0.587 + blue * 0.114
        }
        return gray
    }

    private func sobelMagnitude(_ gray: [Float]) -> [Float] {
        var output = [Float](repeating: 0, count: gray.count)
        let horizontal = [-1, 0, 1, -2, 0, 2, -1, 0, 1]
        let vertical = [-1, -2, -1, 0, 0, 0, 1, 2, 1]
        for y in 0..<height {
            for x in 0..<width {
                var gradientX: Float = 0
                var gradientY: Float = 0
                for kernelY in 0..<3 {
                    let sampleY = min(max(y + kernelY - 1, 0), height - 1)
                    for kernelX in 0..<3 {
                        let sampleX = min(max(x + kernelX - 1, 0), width - 1)
                        let value = gray[sampleY * width + sampleX]
                        let kernelIndex = kernelY * 3 + kernelX
                        gradientX += value * Float(horizontal[kernelIndex])
                        gradientY += value * Float(vertical[kernelIndex])
                    }
                }
                // Matches convertScaleAbs + addWeighted(absX, .5, absY, .5).
                output[y * width + x] = min((abs(gradientX) + abs(gradientY)) * 0.5, 255)
            }
        }
        return output
    }

    private static func oddWindow(around value: Int) -> Int {
        let safe = max(value, 3)
        return safe.isMultiple(of: 2) ? safe + 1 : safe
    }

    private static func sauvolaThreshold(
        _ values: [Float],
        width: Int,
        height: Int,
        window: Int,
        k: Double = 0.5
    ) -> [Float] {
        let integralWidth = width + 1
        var integral = [Double](repeating: 0, count: (width + 1) * (height + 1))
        var squared = [Double](repeating: 0, count: integral.count)
        for y in 0..<height {
            var rowSum: Double = 0
            var rowSquared: Double = 0
            for x in 0..<width {
                let value = Double(values[y * width + x])
                rowSum += value
                rowSquared += value * value
                let destination = (y + 1) * integralWidth + x + 1
                integral[destination] = integral[y * integralWidth + x + 1] + rowSum
                squared[destination] = squared[y * integralWidth + x + 1] + rowSquared
            }
        }

        let radius = window / 2
        var output = [Float](repeating: 0, count: values.count)
        for y in 0..<height {
            let minimumY = max(y - radius, 0)
            let maximumY = min(y + radius + 1, height)
            for x in 0..<width {
                let minimumX = max(x - radius, 0)
                let maximumX = min(x + radius + 1, width)
                let count = Double((maximumX - minimumX) * (maximumY - minimumY))
                func rectangleSum(_ table: [Double]) -> Double {
                    table[maximumY * integralWidth + maximumX]
                        - table[minimumY * integralWidth + maximumX]
                        - table[maximumY * integralWidth + minimumX]
                        + table[minimumY * integralWidth + minimumX]
                }
                let mean = rectangleSum(integral) / count
                let variance = max(rectangleSum(squared) / count - mean * mean, 0)
                let deviation = sqrt(variance)
                output[y * width + x] = Float(mean * (1 + k * (deviation / 127.5 - 1)))
            }
        }
        return output
    }

    func applyingCorrection(predicted: Self, reference: Self) -> Self {
        var ratios = (0..<3).map { _ in
            [Float](repeating: 1, count: reference.width * reference.height)
        }
        for y in 0..<reference.height {
            for x in 0..<reference.width {
                let index = y * reference.width + x
                for channel in 0..<3 {
                    let prediction = Float(predicted.pixels[index * 4 + channel])
                    let original = max(Float(reference.pixels[index * 4 + channel]), 1)
                    ratios[channel][index] = prediction / original
                }
            }
        }
        var output = pixels
        for y in 0..<height {
            let sampleY = (Float(y) + 0.5) * Float(reference.height) / Float(height) - 0.5
            for x in 0..<width {
                let sampleX = (Float(x) + 0.5) * Float(reference.width) / Float(width) - 0.5
                for channel in 0..<3 {
                    let source = Float(pixels[(y * width + x) * 4 + channel])
                    let correction = samplePlane(
                        ratios[channel],
                        dimension: reference.width,
                        x: sampleX,
                        y: sampleY
                    )
                    let corrected = source * correction
                    output[(y * width + x) * 4 + channel] = UInt8(min(max(corrected.rounded(), 0), 255))
                }
                output[(y * width + x) * 4 + 3] = 255
            }
        }
        return Self(width: width, height: height, pixels: output)
    }

    func remapped(flowX: [Float], flowY: [Float], flowDimension: Int) -> Self {
        var output = [UInt8](repeating: 0, count: pixels.count)
        for y in 0..<height {
            let flowYCoordinate = (Float(y) + 0.5) * Float(flowDimension) / Float(height) - 0.5
            for x in 0..<width {
                let flowXCoordinate = (Float(x) + 0.5) * Float(flowDimension) / Float(width) - 0.5
                let sourceX = samplePlane(flowX, dimension: flowDimension, x: flowXCoordinate, y: flowYCoordinate) * Float(width)
                let sourceY = samplePlane(flowY, dimension: flowDimension, x: flowXCoordinate, y: flowYCoordinate) * Float(height)
                let destination = (y * width + x) * 4
                guard sourceX >= 0, sourceX <= Float(width - 1),
                      sourceY >= 0, sourceY <= Float(height - 1) else {
                    output[destination + 3] = 255
                    continue
                }
                for channel in 0..<3 {
                    output[destination + channel] = UInt8(
                        min(max(sample(channel: channel, x: sourceX, y: sourceY).rounded(), 0), 255)
                    )
                }
                output[destination + 3] = 255
            }
        }
        return Self(width: width, height: height, pixels: output)
    }

    func uiImage() throws -> UIImage {
        UIImage(cgImage: try cgImage(), scale: 1, orientation: .up)
    }

    func cgImage() throws -> CGImage {
        let data = Data(pixels) as CFData
        guard let provider = CGDataProvider(data: data) else {
            throw DocResEngine.EngineError.imageCannotBeDecoded
        }
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.union(
            CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        )
        guard let image = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else { throw DocResEngine.EngineError.imageCannotBeDecoded }
        return image
    }

    private func sample(channel: Int, x: Float, y: Float) -> Float {
        let x0 = min(max(Int(floor(x)), 0), width - 1)
        let y0 = min(max(Int(floor(y)), 0), height - 1)
        let x1 = min(x0 + 1, width - 1)
        let y1 = min(y0 + 1, height - 1)
        let tx = min(max(x - Float(x0), 0), 1)
        let ty = min(max(y - Float(y0), 0), 1)
        let top = Float(pixels[(y0 * width + x0) * 4 + channel]) * (1 - tx)
            + Float(pixels[(y0 * width + x1) * 4 + channel]) * tx
        let bottom = Float(pixels[(y1 * width + x0) * 4 + channel]) * (1 - tx)
            + Float(pixels[(y1 * width + x1) * 4 + channel]) * tx
        return top * (1 - ty) + bottom * ty
    }

    private func samplePlane(_ plane: [Float], dimension: Int, x: Float, y: Float) -> Float {
        let x0 = min(max(Int(floor(x)), 0), dimension - 1)
        let y0 = min(max(Int(floor(y)), 0), dimension - 1)
        let x1 = min(x0 + 1, dimension - 1)
        let y1 = min(y0 + 1, dimension - 1)
        let tx = min(max(x - Float(x0), 0), 1)
        let ty = min(max(y - Float(y0), 0), 1)
        let top = plane[y0 * dimension + x0] * (1 - tx) + plane[y0 * dimension + x1] * tx
        let bottom = plane[y1 * dimension + x0] * (1 - tx) + plane[y1 * dimension + x1] * tx
        return top * (1 - ty) + bottom * ty
    }
}
