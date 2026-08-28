import Combine
import PhotosUI
import SwiftUI
import UIKit

struct MeasurementView: View {
    @ObservedObject var camera: CameraController
    @Binding var isActive: Bool
    @StateObject private var model = MeasurementModel()
    @StateObject private var werk24Configuration = Werk24ConfigurationStore()

    @State private var selectedPaper = PaperFormat.a4
    @State private var paperOrientation: PaperOrientation = .portrait
    @State private var customWidthMM: Double = 600
    @State private var customHeightMM: Double = 400
    @State private var correctedImage: UIImage?
    @State private var isProcessing = false
    @State private var showsAutomaticMeasurements = true
    @State private var smartSnappingEnabled = true
    @State private var statusMessage = "选择图纸尺寸后，扫描图纸或导入已裁正扫描图。"
    @State private var statusIsError = false
    @State private var scanSource: DocumentScanProcessor.Source?
    @State private var scannedPageCount = 1
    @State private var pageProcessingDuration: TimeInterval?
    @State private var lineProcessingDuration: TimeInterval?
    @State private var showsSystemScanner = false
    @State private var selectedScanItem: PhotosPickerItem?
    @State private var processingGeneration = UUID()
    @State private var processingTask: Task<Void, Never>?
    @State private var werk24Analysis: Werk24Analysis?
    @State private var werk24ErrorMessage: String?
    @State private var isWerk24Processing = false
    @State private var showsWerk24Settings = false
    @State private var werk24Generation = UUID()
    @State private var werk24Task: Task<Void, Never>?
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
            if !isActive {
                cancelProcessing()
            }
        }
        .onChange(of: selectedPaper) { _, _ in
            refreshReadyMessage()
        }
        .onChange(of: paperOrientation) { _, _ in
            refreshReadyMessage()
        }
        .onChange(of: selectedScanItem) { _, item in
            guard let item else { return }
            importExistingScan(item)
        }
        .fullScreenCover(isPresented: $showsSystemScanner) {
            SystemDocumentScanner(
                isPresented: $showsSystemScanner,
                onCompletion: acceptSystemScan,
                onFailure: { error in
                    statusMessage = "系统文档扫描失败：\(error.localizedDescription)"
                    statusIsError = true
                },
                onCancel: {
                    refreshReadyMessage()
                }
            )
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showsWerk24Settings) {
            Werk24SettingsView(store: werk24Configuration)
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
            paperSizeCard

            VStack(spacing: 16) {
                Image(systemName: "doc.viewfinder")
                    .font(.system(size: 54, weight: .light))
                    .foregroundStyle(.blue)

                VStack(spacing: 6) {
                    Text("系统文档扫描")
                        .font(.headline)
                    Text("自动跟踪纸张边缘、判断拍摄稳定性并校正透视；保存前可以手动调整四角。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                Button {
                    camera.stop()
                    showsSystemScanner = true
                } label: {
                    Label("扫描图纸", systemImage: "camera.viewfinder")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(
                    !SystemDocumentScanner.isSupported
                        || isProcessing
                        || !hasValidPaperSize
                )

                PhotosPicker(selection: $selectedScanItem, matching: .images) {
                    Label("选择已裁正扫描图", systemImage: "photo.on.rectangle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(isProcessing || !hasValidPaperSize)

                Text("相册导入仅适用于已完成裁边和透视校正、页面比例接近原图纸的扫描图。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                if !SystemDocumentScanner.isSupported {
                    Text("当前设备不支持系统文档相机，请选择已裁正扫描图。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity)
            .background(.background, in: RoundedRectangle(cornerRadius: 18))

            if isProcessing {
                ProgressView("正在准备高清扫描页并识别图元…")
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

            Werk24ResultCard(
                analysis: werk24Analysis,
                isProcessing: isWerk24Processing,
                errorMessage: werk24ErrorMessage,
                isConfigured: werk24Configuration.configuration != nil,
                onAnalyze: { startWerk24Analysis(image) },
                onCancel: cancelWerk24Analysis,
                onOpenSettings: { showsWerk24Settings = true }
            )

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

            Text(statusMessage)
                .font(.subheadline)

            if let scanSource {
                LabeledContent("扫描方式", value: scanSource.title)
                    .font(.caption)
            }

            if let duration = pageProcessingDuration {
                LabeledContent("高清页面归一化", value: String(format: "%.2f 秒", duration))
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
    private func acceptSystemScan(_ result: SystemDocumentScanner.Result) {
        scannedPageCount = result.pageCount
        startProcessing(result.firstPage, source: .systemDocumentCamera)
    }

    @MainActor
    private func importExistingScan(_ item: PhotosPickerItem) {
        cancelProcessing()
        isProcessing = true
        statusIsError = false
        statusMessage = "正在读取已裁正扫描图…"
        let generation = UUID()
        processingGeneration = generation
        processingTask = Task {
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else {
                    throw ScanInputError.imageCannotBeDecoded
                }
                let image = try ScannedImageLoader.decode(data)
                guard processingGeneration == generation, !Task.isCancelled else { return }
                scannedPageCount = 1
                await processCapturedImage(
                    image,
                    source: .importedScan,
                    generation: generation
                )
            } catch {
                guard processingGeneration == generation, !Task.isCancelled else { return }
                isProcessing = false
                processingTask = nil
                statusMessage = error.localizedDescription
                statusIsError = true
            }
            selectedScanItem = nil
        }
    }

    @MainActor
    private func startProcessing(_ image: UIImage, source: DocumentScanProcessor.Source) {
        processingTask?.cancel()
        let generation = UUID()
        processingGeneration = generation
        processingTask = Task {
            await processCapturedImage(image, source: source, generation: generation)
        }
    }

    @MainActor
    private func processCapturedImage(
        _ image: UIImage,
        source: DocumentScanProcessor.Source,
        generation: UUID
    ) async {
        guard processingGeneration == generation, !Task.isCancelled else { return }
        guard hasValidPaperSize else {
            statusMessage = "请先输入有效的图纸宽高。"
            statusIsError = true
            isProcessing = false
            return
        }

        isProcessing = true
        statusIsError = false
        statusMessage = source == .systemDocumentCamera
            ? "正在准备系统校正后的高清扫描页…"
            : "正在准备已裁正扫描图…"
        scanSource = nil
        pageProcessingDuration = nil
        lineProcessingDuration = nil
        let paperSizeMM = selectedPaperSizeMM
        model.updatePaperSize(paperSizeMM)

        do {
            let scan = try await scanProcessor.process(
                image,
                paperSizeMM: paperSizeMM,
                source: source
            )
            guard processingGeneration == generation, !Task.isCancelled else { return }
            let rectifiedImage = scan.scannedImage
            scanSource = scan.source
            pageProcessingDuration = scan.totalProcessingDuration

            correctedImage = rectifiedImage
            cancelWerk24Analysis()
            werk24Analysis = nil
            werk24ErrorMessage = nil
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
                    + (scannedPageCount > 1 ? "；本次共扫描 \(scannedPageCount) 页，当前使用第 1 页" : "")
                    + "；保留高清线条，未应用全图模糊增强"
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
        statusMessage = "已选择 \(selectedPaper.name)（\(effectivePaperDescription)），可以系统扫描或导入已裁正扫描图。"
    }

    private func resetForRetake() {
        cancelProcessing()
        correctedImage = nil
        scanSource = nil
        scannedPageCount = 1
        pageProcessingDuration = nil
        lineProcessingDuration = nil
        werk24Analysis = nil
        werk24ErrorMessage = nil
        model.clear()
        model.clearAutomaticMeasurements()
#if DEBUG
        legacyLineComparison = nil
#endif
        statusIsError = false
        refreshReadyMessage()
        selectedScanItem = nil
    }

    private func cancelProcessing() {
        let hadUnfinishedProcessing = isProcessing
        processingTask?.cancel()
        processingTask = nil
        processingGeneration = UUID()
        isProcessing = false
        showsSystemScanner = false
        selectedScanItem = nil
        cancelWerk24Analysis()
        if hadUnfinishedProcessing {
            correctedImage = nil
            scanSource = nil
            scannedPageCount = 1
            pageProcessingDuration = nil
            lineProcessingDuration = nil
            model.clearAutomaticMeasurements()
#if DEBUG
            legacyLineComparison = nil
#endif
            statusMessage = "处理已取消，可以重新扫描或导入已裁正扫描图。"
            statusIsError = false
        }
    }

    @MainActor
    private func startWerk24Analysis(_ image: UIImage) {
        guard let configuration = werk24Configuration.configuration else {
            showsWerk24Settings = true
            return
        }
        cancelWerk24Analysis()
        let generation = UUID()
        werk24Generation = generation
        isWerk24Processing = true
        werk24ErrorMessage = nil
        werk24Task = Task {
            do {
                let result = try await Werk24ProxyClient(configuration: configuration).analyze(
                    image,
                    paperSizeMM: selectedPaperSizeMM
                )
                guard werk24Generation == generation, !Task.isCancelled else { return }
                werk24Analysis = result
            } catch is CancellationError {
                return
            } catch {
                guard werk24Generation == generation, !Task.isCancelled else { return }
                werk24ErrorMessage = error.localizedDescription
            }
            guard werk24Generation == generation else { return }
            isWerk24Processing = false
            werk24Task = nil
        }
    }

    @MainActor
    private func cancelWerk24Analysis() {
        werk24Task?.cancel()
        werk24Task = nil
        werk24Generation = UUID()
        isWerk24Processing = false
    }

    private var automaticMeasurementSummary: String {
        "\(model.automaticLines.count) 条直线 · \(model.automaticCircles.count) 个圆弧 · \(model.automaticPolygons.count) 个多边形"
    }
}

private enum ScanInputError: LocalizedError {
    case imageCannotBeDecoded

    var errorDescription: String? {
        "无法读取所选扫描图，请换一张图片重试。"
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
