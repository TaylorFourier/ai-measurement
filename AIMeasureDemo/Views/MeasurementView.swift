import Combine
import SwiftUI
import UIKit

struct MeasurementView: View {
    @ObservedObject var camera: CameraController
    @Binding var isActive: Bool
    @StateObject private var model = MeasurementModel()

    @State private var selectedPaper = PaperFormat.a4
    @State private var paperOrientation: PaperOrientation = .portrait
    @State private var customWidthMM: Double = 600
    @State private var customHeightMM: Double = 400
    @State private var correctedImage: UIImage?
    @State private var isProcessing = false
    @State private var showsAutomaticMeasurements = true
    @State private var smartSnappingEnabled = true
    @State private var statusMessage = "选择图纸尺寸，将整张图纸的四角放入导框。"
    @State private var statusIsError = false
    @State private var pageConfidence: Float?
    @State private var pageProcessingDuration: TimeInterval?
    @State private var lineProcessingDuration: TimeInterval?
    @State private var processedImageToken: ObjectIdentifier?
    @State private var processingGeneration = UUID()
    @State private var processingTask: Task<Void, Never>?
#if DEBUG
    @State private var runsLegacyLineComparison = false
    @State private var legacyLineComparison: DrawingLineDetector.DetectionResult?
#endif

    private let lineDetector = DrawingLineDetector()
    private let scanProcessor = DocumentScanProcessor()

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                if correctedImage == nil {
#if DEBUG
                    Toggle("A/B 测试：同图运行旧直线算法", isOn: $runsLegacyLineComparison)
                        .font(.subheadline)
                        .disabled(isProcessing)
#endif
                }

                if let correctedImage {
                    measurementSection(image: correctedImage)
                } else {
                    captureSection
                }

                statusCard
            }
            .padding()
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("智能图纸测量")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: isActive) {
            if isActive, correctedImage == nil {
                camera.start()
            } else if !isActive {
                cancelProcessing()
            }
        }
        .onChange(of: selectedPaper) { _, _ in
            refreshReadyMessage()
        }
        .onChange(of: paperOrientation) { _, _ in
            refreshReadyMessage()
        }
        .onReceive(camera.$capturedImage.compactMap { $0 }) { image in
            let token = ObjectIdentifier(image)
            guard processedImageToken != token else { return }
            processedImageToken = token
            camera.stop()
            processingTask?.cancel()
            let generation = UUID()
            processingGeneration = generation
            processingTask = Task {
                await processCapturedImage(image, generation: generation)
            }
        }
        .onDisappear {
            cancelProcessing()
        }
    }

    private var paperSizeCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("图纸尺寸", systemImage: "doc.badge.gearshape")
                .font(.headline)

            Picker("规格", selection: $selectedPaper) {
                ForEach(PaperFormat.groups) { group in
                    Section(group.name) {
                        ForEach(group.formats) { format in
                            Text("\(format.name) · \(format.dimensionsText)")
                                .tag(format)
                        }
                    }
                }
            }
            .pickerStyle(.menu)
            .disabled(isProcessing)

            Picker("方向", selection: $paperOrientation) {
                ForEach(PaperOrientation.allCases) { orientation in
                    Text(orientation.title).tag(orientation)
                }
            }
            .pickerStyle(.segmented)
            .disabled(isProcessing)

            if selectedPaper.isCustom {
                HStack(spacing: 12) {
                    dimensionField("宽", value: $customWidthMM)
                    dimensionField("高", value: $customHeightMM)
                }
                if !hasValidPaperSize {
                    Label("宽高必须是大于 0 的毫米数值", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            LabeledContent("当前有效尺寸", value: effectivePaperDescription)
                .font(.subheadline)
        }
        .cardStyle()
    }

    private func dimensionField(_ title: String, value: Binding<Double>) -> some View {
        HStack {
            Text(title)
            TextField("mm", value: value, format: .number)
                .keyboardType(.decimalPad)
                .textFieldStyle(.roundedBorder)
            Text("mm")
                .foregroundStyle(.secondary)
        }
    }

    private var captureSection: some View {
        VStack(spacing: 12) {
            ZStack {
                CameraPreview(controller: camera)
                    .frame(height: 440)
                    .clipShape(RoundedRectangle(cornerRadius: 18))

                PaperGuideOverlay(
                    paperSizeMM: selectedPaperSizeMM,
                    label: selectedPaper.isCustom ? "自定义" : selectedPaper.name
                )
                .padding(8)

                VStack {
                    HStack {
                        Label("点按对焦 · 双指缩放", systemImage: "viewfinder")
                            .font(.caption.bold())
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(.black.opacity(0.55), in: Capsule())
                            .foregroundStyle(.white)
                        Spacer()
                        Text(String(format: "%.1f×", camera.zoomFactor))
                            .font(.caption.bold().monospacedDigit())
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(.black.opacity(0.55), in: Capsule())
                            .foregroundStyle(.white)
                    }
                    Spacer()
                }
                .padding(12)
                .allowsHitTesting(false)

                if !camera.isRunning {
                    ZStack {
                        Color.black.opacity(0.36)
                        if camera.isPreparing {
                            ProgressView("正在准备相机…")
                                .tint(.white)
                                .foregroundStyle(.white)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 18))
                    .allowsHitTesting(false)
                }
            }

            VStack(spacing: 8) {
                Text(camera.activeCameraName ?? "后置广角主摄")
                    .font(.subheadline.weight(.semibold))
                Text("请保持纸面平整、四角完整、文字与线条清晰")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Button {
                    camera.capturePhoto()
                } label: {
                    Label("拍摄", systemImage: "camera.circle.fill")
                        .font(.headline)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!camera.isRunning || isProcessing || !hasValidPaperSize)
            }
            .frame(maxWidth: .infinity)

            paperSizeCard

            if isProcessing {
                ProgressView("正在扫描页面、校正透视并识别图元…")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func measurementSection(image: UIImage) -> some View {
        VStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(
                        "自动测量 \(automaticMeasurementSummary)",
                        systemImage: "ruler.fill"
                    )
                    .font(.headline)
                    Spacer()
                    Button("重拍") {
                        resetForRetake()
                    }
                    .buttonStyle(.bordered)
                    .disabled(isProcessing)
                }

                if isProcessing {
                    ProgressView("正在精修直线并拟合圆弧与多边形…")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Toggle("显示自动尺寸标注", isOn: $showsAutomaticMeasurements)
                    .font(.subheadline)
                    .disabled(
                        model.automaticLines.isEmpty
                            && model.automaticCircles.isEmpty
                            && model.automaticPolygons.isEmpty
                    )

                Toggle("手动标点智能吸附", isOn: $smartSnappingEnabled)
                    .font(.subheadline)
                    .disabled(model.snapAnchors.isEmpty)

                if smartSnappingEnabled, !model.snapAnchors.isEmpty {
                    Text("已生成 \(model.snapAnchors.count) 个可靠端点、交点、圆心或顶点；点击附近时会自动对齐。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if model.classifiedPrimitiveCount > 0 {
                    Text("语义图：已分类 \(model.classifiedPrimitiveCount) 个图元，其中 \(model.dimensionLineCount) 条尺寸线、\(model.arrowCount) 个箭头、\(model.dimensionAssociationCount) 个尺寸关联。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Text("双指缩放，放大后拖动查看。轻点图纸仍可设置手动 A/B 点并拖动微调。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            MeasurementCanvas(
                image: image,
                model: model,
                showsAutomaticMeasurements: showsAutomaticMeasurements,
                smartSnappingEnabled: smartSnappingEnabled
            )
            .frame(height: 560)
            .background(.background, in: RoundedRectangle(cornerRadius: 16))
            .clipShape(RoundedRectangle(cornerRadius: 16))

#if DEBUG
            if let legacyLineComparison {
                StraightLineComparisonCard(
                    image: image,
                    legacy: legacyLineComparison,
                    mlsdLines: model.automaticLines,
                    mlsdDuration: lineProcessingDuration
                )
            }
#endif

            scaleCard
            resultCard
        }
    }

    private var scaleCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("工程比例", systemImage: "arrow.left.and.right.square")
                .font(.headline)
            HStack {
                Text("1 :")
                    .font(.title3.weight(.semibold))
                TextField("例如 100", value: $model.scaleDenominator, format: .number)
                    .keyboardType(.decimalPad)
                    .textFieldStyle(.roundedBorder)
            }
            if !model.hasValidScale {
                Label("比例分母必须大于 0", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Text("图上的自动标签显示纸面长度；手动 A/B 结果会同时换算工程距离。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .cardStyle()
    }

    private var resultCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("测量结果", systemImage: "ruler.fill")
                .font(.headline)

            resultRow(
                title: "自动识别",
                value: automaticMeasurementSummary,
                detail: model.automaticLines.isEmpty && model.automaticCircles.isEmpty
                    && model.automaticPolygons.isEmpty
                    ? "未找到满足规则的直线、圆弧或多边形，可继续使用手动标点。"
                    : "尺寸与置信度已标在图元旁，可缩放查看。"
            )

            Divider()

            if let paperDistance = model.paperDistanceMM {
                resultRow(
                    title: "手动纸面距离",
                    value: String(format: "%.1f mm", paperDistance),
                    detail: String(format: "验证目标误差 ±%.1f mm", model.paperErrorMM)
                )

                if let engineeringMM = model.engineeringDistanceMM,
                   let engineeringErrorMM = model.engineeringErrorMM {
                    let useMeters = engineeringMM >= 1_000
                    resultRow(
                        title: "手动工程距离",
                        value: useMeters
                            ? String(format: "%.3f m", engineeringMM / 1_000)
                            : String(format: "%.1f mm", engineeringMM),
                        detail: useMeters
                            ? String(format: "传播误差 ±%.3f m（按 1:%.0f）", engineeringErrorMM / 1_000, model.scaleDenominator)
                            : String(format: "传播误差 ±%.1f mm（按 1:%.0f）", engineeringErrorMM, model.scaleDenominator)
                    )
                }
            } else {
                Text("如需补测，请在图上选择手动 A、B 两点。")
                    .foregroundStyle(.secondary)
            }

            Divider()
            Text("自动识别会过滤文字小笔画与页面外框、精修真实边缘、合并共线断点，并测量圆弧和多边形。低置信度、严重遮挡和低清晰度结果仍应手动复核。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .cardStyle()
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(
                statusIsError ? "需要处理" : "当前状态",
                systemImage: statusIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
            )
            .font(.headline)
            .foregroundStyle(statusIsError ? .orange : .blue)

            Text(camera.error?.localizedDescription ?? statusMessage)
                .font(.subheadline)

            if let confidence = pageConfidence {
                LabeledContent("页面检测置信度", value: String(format: "%.0f%%", confidence * 100))
                    .font(.caption)
            }

            if let duration = pageProcessingDuration {
                LabeledContent("页面检测与矫正", value: String(format: "%.2f 秒", duration))
                    .font(.caption)
            }

            if let duration = lineProcessingDuration {
                LabeledContent("自动图元识别", value: String(format: "%.2f 秒", duration))
                    .font(.caption)
            }

        }
        .cardStyle()
    }

    @MainActor
    private func processCapturedImage(_ image: UIImage, generation: UUID) async {
        guard processingGeneration == generation, !Task.isCancelled else { return }
        guard hasValidPaperSize else {
            statusMessage = "请先输入有效的图纸宽高。"
            statusIsError = true
            isProcessing = false
            return
        }

        isProcessing = true
        statusIsError = false
        statusMessage = "正在分析照片…"
        pageConfidence = nil
        pageProcessingDuration = nil
        lineProcessingDuration = nil
        let paperSizeMM = selectedPaperSizeMM
        model.updatePaperSize(paperSizeMM)

        do {
            statusMessage = "正在检测纸张、校正透视并均衡文档画面…"
            let scan = try await scanProcessor.process(image, paperSizeMM: paperSizeMM)
            guard processingGeneration == generation, !Task.isCancelled else { return }
            let rectifiedImage = scan.scannedImage
            pageConfidence = scan.pageConfidence
            pageProcessingDuration = scan.totalProcessingDuration

            correctedImage = rectifiedImage
            camera.clearCapturedImage()
            statusMessage = "文档扫描完成，正在识别直线与圆…"

            do {
                let lineResult = try await lineDetector.detect(
                    in: rectifiedImage,
                    paperSizeMM: paperSizeMM
                )
                guard processingGeneration == generation, !Task.isCancelled else { return }
                model.setAutomaticMeasurements(
                    lines: lineResult.lines,
                    circles: lineResult.circles,
                    polygons: lineResult.polygons,
                    graph: lineResult.graph
                )
                lineProcessingDuration = lineResult.processingDuration
                let filteringSummary = [
                    lineResult.ignoredTextRegionCount > 0
                        ? "已屏蔽 \(lineResult.ignoredTextRegionCount) 处文字"
                        : nil,
                    lineResult.excludedScaleRulerCount > 0
                        ? "已单独排除 \(lineResult.excludedScaleRulerCount) 个刻度尺区域"
                        : nil
                ].compactMap { $0 }.joined(separator: "，")
                let completionMessage = "完成：已自动识别 \(lineResult.lines.count) 条直线、\(lineResult.circles.count) 个圆/圆弧、\(lineResult.polygons.count) 个多边形"
                    + (filteringSummary.isEmpty ? "" : "；\(filteringSummary)")
                    + (scan.usedOpenCVEnhancement ? "；已用 OpenCV 均衡光照与对比度" : "")
                    + (scan.warnings.isEmpty ? "" : "；\(scan.warnings.joined(separator: "；"))")
                    + "，可缩放查看或继续手动标点。"
#if DEBUG
                if runsLegacyLineComparison {
                    statusMessage = "M-LSD 已完成，正在用同一张图运行旧算法作 A/B 对比…"
                    var legacyConfiguration = DrawingLineDetector.Configuration.default
                    legacyConfiguration.straightLineBackend = .legacyRaster
                    legacyLineComparison = try? await DrawingLineDetector(
                        configuration: legacyConfiguration
                    ).detect(in: rectifiedImage, paperSizeMM: paperSizeMM)
                    guard processingGeneration == generation, !Task.isCancelled else { return }
                } else {
                    legacyLineComparison = nil
                }
#endif
                statusMessage = completionMessage
            } catch {
                guard processingGeneration == generation, !Task.isCancelled else { return }
                model.clearAutomaticMeasurements()
#if DEBUG
                legacyLineComparison = nil
#endif
                statusMessage = "文档扫描已完成，但\(error.localizedDescription)"
                statusIsError = true
            }
        } catch {
            guard processingGeneration == generation, !Task.isCancelled else { return }
            correctedImage = nil
            statusMessage = error.localizedDescription
            statusIsError = true
            camera.clearCapturedImage()
            processedImageToken = nil
            if isActive {
                camera.start()
            }
        }

        guard processingGeneration == generation else { return }
        isProcessing = false
        processingTask = nil
    }

    @ViewBuilder
    private func resultRow(title: String, value: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(value)
                    .font(.title3.bold().monospacedDigit())
            }
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var hasValidPaperSize: Bool {
        selectedPaperSizeMM.width.isFinite
            && selectedPaperSizeMM.height.isFinite
            && selectedPaperSizeMM.width > 0
            && selectedPaperSizeMM.height > 0
    }

    private var selectedPaperSizeMM: CGSize {
        let baseSize: CGSize
        if selectedPaper.isCustom {
            baseSize = CGSize(width: CGFloat(customWidthMM), height: CGFloat(customHeightMM))
        } else {
            baseSize = CGSize(width: selectedPaper.widthMM, height: selectedPaper.heightMM)
        }
        return paperOrientation.apply(to: baseSize)
    }

    private var effectivePaperDescription: String {
        let size = selectedPaperSizeMM
        return String(format: "%.1f × %.1f mm（%@）", size.width, size.height, paperOrientation.title)
    }

    private func refreshReadyMessage() {
        guard correctedImage == nil, !isProcessing else { return }
        statusIsError = false
        statusMessage = "已选择 \(selectedPaper.name)（\(effectivePaperDescription)），请让四角完整入镜。"
    }

    private func resetForRetake() {
        cancelProcessing()
        correctedImage = nil
        pageConfidence = nil
        pageProcessingDuration = nil
        lineProcessingDuration = nil
        model.clear()
        model.clearAutomaticMeasurements()
#if DEBUG
        legacyLineComparison = nil
#endif
        statusIsError = false
        refreshReadyMessage()
        camera.clearCapturedImage()
        processedImageToken = nil
        if isActive {
            camera.start()
        }
    }

    private func cancelProcessing() {
        processingTask?.cancel()
        processingTask = nil
        processingGeneration = UUID()
        isProcessing = false
    }

    private var automaticMeasurementSummary: String {
        "\(model.automaticLines.count) 条直线 · \(model.automaticCircles.count) 个圆弧 · \(model.automaticPolygons.count) 个多边形"
    }
}

#if DEBUG
private struct StraightLineComparisonCard: View {
    let image: UIImage
    let legacy: DrawingLineDetector.DetectionResult
    let mlsdLines: [DetectedLineSegment]
    let mlsdDuration: TimeInterval?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("同图直线算法 A/B", systemImage: "rectangle.split.2x1")
                .font(.headline)
            Text("左侧橙色为旧算法，右侧青色为 M-LSD Tiny。此卡片只出现在开发测试版本。")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(alignment: .top, spacing: 8) {
                panel(
                    title: "旧算法",
                    lines: legacy.lines,
                    color: .orange,
                    duration: legacy.processingDuration
                )
                panel(
                    title: "M-LSD Tiny",
                    lines: mlsdLines,
                    color: .cyan,
                    duration: mlsdDuration
                )
            }
        }
        .cardStyle()
    }

    private func panel(
        title: String,
        lines: [DetectedLineSegment],
        color: Color,
        duration: TimeInterval?
    ) -> some View {
        VStack(spacing: 5) {
            Text(title)
                .font(.caption.bold())
            ZStack {
                GeometryReader { proxy in
                    let rect = aspectFitRect(imageSize: image.size, containerSize: proxy.size)
                    Image(uiImage: image)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                    Canvas(rendersAsynchronously: true) { context, _ in
                        for line in lines {
                            var path = Path()
                            path.move(
                                to: CGPoint(
                                    x: rect.minX + line.start.x * rect.width,
                                    y: rect.minY + line.start.y * rect.height
                                )
                            )
                            path.addLine(
                                to: CGPoint(
                                    x: rect.minX + line.end.x * rect.width,
                                    y: rect.minY + line.end.y * rect.height
                                )
                            )
                            context.stroke(
                                path,
                                with: .color(color.opacity(0.95)),
                                style: StrokeStyle(lineWidth: 1.8, lineCap: .round)
                            )
                        }
                    }
                }
            }
            .frame(height: 250)
            .background(.black.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))

            Text(
                duration.map { String(format: "%d 条 · %.2f 秒", lines.count, $0) }
                    ?? "\(lines.count) 条"
            )
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private func aspectFitRect(imageSize: CGSize, containerSize: CGSize) -> CGRect {
        guard imageSize.width > 0,
              imageSize.height > 0,
              containerSize.width > 0,
              containerSize.height > 0 else { return .zero }
        let scale = min(
            containerSize.width / imageSize.width,
            containerSize.height / imageSize.height
        )
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(
            x: (containerSize.width - size.width) / 2,
            y: (containerSize.height - size.height) / 2,
            width: size.width,
            height: size.height
        )
    }
}
#endif

private struct PaperGuideOverlay: View {
    let paperSizeMM: CGSize
    let label: String

    var body: some View {
        GeometryReader { proxy in
            let safeWidth = max(paperSizeMM.width, 1)
            let safeHeight = max(paperSizeMM.height, 1)
            let availableWidth = proxy.size.width * 0.96
            let availableHeight = proxy.size.height * 0.96
            let scale = min(availableWidth / safeWidth, availableHeight / safeHeight)
            let width = safeWidth * scale
            let height = safeHeight * scale

            ZStack {
                RoundedRectangle(cornerRadius: 7)
                    .stroke(.white, style: StrokeStyle(lineWidth: 2, dash: [9, 6]))
                    .frame(width: width, height: height)
                VStack {
                    Text(label)
                        .font(.caption.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.black.opacity(0.55), in: Capsule())
                        .foregroundStyle(.white)
                    Spacer()
                }
                .frame(height: max(height - 14, 0))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .allowsHitTesting(false)
    }
}

private extension View {
    func cardStyle() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .background(.background, in: RoundedRectangle(cornerRadius: 16))
    }
}
