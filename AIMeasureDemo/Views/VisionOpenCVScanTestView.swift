import PhotosUI
import SwiftUI
import UIKit

struct VisionOpenCVScanTestView: View {
    private enum PreviewStage: String, CaseIterable, Identifiable {
        case original = "原图"
        case rectified = "裁纸"
        case result = "扫描"

        var id: Self { self }
    }

    @State private var selectedPhoto: PhotosPickerItem?
    @State private var sourceImage: UIImage?
    @State private var result: VisionOpenCVScanProcessor.Result?
    @State private var selectedMode = VisionOpenCVScanProcessor.Mode.color
    @State private var previewStage = PreviewStage.original
    @State private var isProcessing = false
    @State private var showsCamera = false
    @State private var statusMessage = "从相册选择或拍摄一张文档照片。"
    @State private var statusIsError = false
    @State private var processingTask: Task<Void, Never>?

    private let processor = VisionOpenCVScanProcessor()

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                introductionCard
                imageSourceCard

                if sourceImage != nil {
                    modeCard
                    previewCard
                    actionCard
                }

                statusCard
            }
            .padding()
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("传统文档扫描")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: selectedPhoto) { _, item in
            guard let item else { return }
            loadPhoto(item)
        }
        .onChange(of: selectedMode) { _, newMode in
            result = nil
            previewStage = .original
            statusIsError = false
            statusMessage = "已选择“\(newMode.title)”，点按开始处理。"
        }
        .sheet(isPresented: $showsCamera) {
            VisionScanCameraPicker { image in
                acceptSourceImage(image)
            }
            .ignoresSafeArea()
        }
        .onDisappear {
            processingTask?.cancel()
        }
    }

    private var introductionCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Apple Vision + Core Image + OpenCV", systemImage: "doc.viewfinder")
                .font(.headline)
            Text("先检测纸张并纠正透视，再进行光照均衡、灰度或黑白扫描。全程本机运行，不使用神经网络模型，适合与 DocRes 效果和速度直接比较。")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            LabeledContent("OpenCV", value: OpenCVDocumentScanner.version())
                .font(.caption)
        }
        .visionScanCardStyle()
    }

    private var imageSourceCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("测试图片", systemImage: "photo.on.rectangle")
                .font(.headline)

            HStack(spacing: 12) {
                PhotosPicker(selection: $selectedPhoto, matching: .images) {
                    Label("从相册选择", systemImage: "photo")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isProcessing)

                Button {
                    showsCamera = true
                } label: {
                    Label("直接拍摄", systemImage: "camera")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(isProcessing || !UIImagePickerController.isSourceTypeAvailable(.camera))
            }

            if let sourceImage {
                LabeledContent("原图尺寸", value: sourceImage.visionScanPixelSizeText)
                    .font(.caption)
            }
        }
        .visionScanCardStyle()
    }

    private var modeCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("输出模式", systemImage: "slider.horizontal.3")
                .font(.headline)

            Picker("输出模式", selection: $selectedMode) {
                ForEach(VisionOpenCVScanProcessor.Mode.allCases) { mode in
                    Label(mode.title, systemImage: mode.systemImage)
                        .tag(mode)
                }
            }
            .pickerStyle(.menu)
            .disabled(isProcessing)

            HStack(alignment: .top, spacing: 10) {
                Image(systemName: selectedMode.systemImage)
                    .foregroundStyle(.blue)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 3) {
                    Text(selectedMode.title)
                        .font(.subheadline.weight(.semibold))
                    Text(selectedMode.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .visionScanCardStyle()
    }

    private var previewCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("处理阶段", systemImage: "rectangle.split.3x1")
                    .font(.headline)
                Spacer()
            }

            if result != nil {
                Picker("处理阶段", selection: $previewStage) {
                    ForEach(PreviewStage.allCases) { stage in
                        Text(stage.rawValue).tag(stage)
                    }
                }
                .pickerStyle(.segmented)
            }

            ZStack {
                Color.black.opacity(0.92)
                if let image = displayedImage {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                if isProcessing {
                    Color.black.opacity(0.42)
                    VStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.large)
                            .tint(.white)
                        Text("正在检测纸张并生成扫描图…")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                }
            }
            .frame(height: 440)
            .clipShape(RoundedRectangle(cornerRadius: 14))

            if let displayedImage {
                HStack {
                    Text("当前显示：\(previewStage.rawValue)")
                    Spacer()
                    Text(displayedImage.visionScanPixelSizeText)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .visionScanCardStyle()
    }

    private var actionCard: some View {
        VStack(spacing: 10) {
            Button {
                runScan()
            } label: {
                Label(result == nil ? "开始处理" : "重新处理", systemImage: "play.fill")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(sourceImage == nil || isProcessing)

            if let result {
                Button {
                    acceptSourceImage(result.scannedImage)
                } label: {
                    Label("将扫描结果作为下一次输入", systemImage: "arrow.triangle.2.circlepath")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(isProcessing)
            }
        }
        .visionScanCardStyle()
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(
                statusIsError ? "处理失败" : "当前状态",
                systemImage: statusIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
            )
            .font(.headline)
            .foregroundStyle(statusIsError ? .orange : .blue)

            Text(statusMessage)
                .font(.subheadline)

            if let result {
                LabeledContent("纸张检测", value: String(format: "置信度 %.0f%%", result.pageConfidence * 100))
                LabeledContent("裁纸与透视", value: String(format: "%.2f 秒", result.pageProcessingDuration))
                LabeledContent("OpenCV 处理", value: String(format: "%.2f 秒", result.openCVProcessingDuration))
                LabeledContent("总耗时", value: String(format: "%.2f 秒", result.totalProcessingDuration))
            }
        }
        .font(.caption)
        .visionScanCardStyle()
    }

    private var displayedImage: UIImage? {
        switch previewStage {
        case .original:
            sourceImage
        case .rectified:
            result?.rectifiedImage ?? sourceImage
        case .result:
            result?.scannedImage ?? sourceImage
        }
    }

    private func loadPhoto(_ item: PhotosPickerItem) {
        statusIsError = false
        statusMessage = "正在读取照片…"
        Task {
            do {
                guard let data = try await item.loadTransferable(type: Data.self),
                      let image = UIImage(data: data) else {
                    throw VisionOpenCVScanError.photoCannotBeDecoded
                }
                acceptSourceImage(image)
            } catch {
                statusIsError = true
                statusMessage = error.localizedDescription
            }
        }
    }

    private func acceptSourceImage(_ image: UIImage) {
        processingTask?.cancel()
        sourceImage = image
        result = nil
        previewStage = .original
        isProcessing = false
        statusIsError = false
        statusMessage = "图片已载入，点按开始处理。"
    }

    private func runScan() {
        guard let sourceImage else { return }
        processingTask?.cancel()
        isProcessing = true
        result = nil
        previewStage = .original
        statusIsError = false
        statusMessage = "正在执行\(selectedMode.title)…"

        processingTask = Task {
            do {
                let output = try await processor.process(sourceImage, mode: selectedMode)
                try Task.checkCancellation()
                result = output
                previewStage = selectedMode == .rectification ? .rectified : .result
                statusMessage = "\(selectedMode.title)完成，可切换三个阶段检查效果。"
            } catch is CancellationError {
                return
            } catch {
                statusIsError = true
                statusMessage = error.localizedDescription
            }
            isProcessing = false
        }
    }
}

private enum VisionOpenCVScanError: LocalizedError {
    case photoCannotBeDecoded

    var errorDescription: String? {
        "无法读取所选照片，请换一张图片重试。"
    }
}

private struct VisionScanCameraPicker: UIViewControllerRepresentable {
    let onImage: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let controller = UIImagePickerController()
        controller.sourceType = .camera
        controller.cameraCaptureMode = .photo
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        private let parent: VisionScanCameraPicker

        init(parent: VisionScanCameraPicker) {
            self.parent = parent
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            if let image = info[.originalImage] as? UIImage {
                parent.onImage(image)
            }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.dismiss()
        }
    }
}

private extension UIImage {
    var visionScanPixelSizeText: String {
        guard let cgImage else { return "未知" }
        return "\(cgImage.width) × \(cgImage.height) px"
    }
}

private extension View {
    func visionScanCardStyle() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .background(.background, in: RoundedRectangle(cornerRadius: 16))
    }
}
