import PhotosUI
import SwiftUI
import UIKit

struct DocResTestView: View {
    private enum PreviewMode: String, CaseIterable, Identifiable {
        case original = "原图"
        case result = "处理后"

        var id: Self { self }
    }

    @State private var selectedPhoto: PhotosPickerItem?
    @State private var sourceImage: UIImage?
    @State private var resultImage: UIImage?
    @State private var selectedTask = DocResEngine.Task.endToEnd
    @State private var previewMode = PreviewMode.original
    @State private var isProcessing = false
    @State private var showsCamera = false
    @State private var statusMessage = "从相册选择或拍摄一张文档照片。"
    @State private var statusIsError = false
    @State private var processingDuration: TimeInterval?
    @State private var processingTask: Task<Void, Never>?

    private let processor = DocResTestProcessor()

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                introductionCard
                imageSourceCard

                if sourceImage != nil {
                    taskCard
                    previewCard
                    actionCard
                }

                statusCard
            }
            .padding()
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("DocRes 功能测试")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: selectedPhoto) { _, item in
            guard let item else { return }
            loadPhoto(item)
        }
        .onChange(of: selectedTask) { _, _ in
            resultImage = nil
            previewMode = .original
            processingDuration = nil
            statusIsError = false
            statusMessage = "已选择“\(selectedTask.title)”，点按开始处理。"
        }
        .sheet(isPresented: $showsCamera) {
            DocResCameraPicker { image in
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
            Label("独立效果验证", systemImage: "doc.text.magnifyingglass")
                .font(.headline)
            Text("只运行所选的 DocRes 功能，不执行线条、圆形识别，也不会修改量尺页面中的照片。所有图像均在本机处理。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .docResCardStyle()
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
                LabeledContent("原图尺寸", value: sourceImage.pixelSizeText)
                    .font(.caption)
            }
        }
        .docResCardStyle()
    }

    private var taskCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("处理功能", systemImage: "slider.horizontal.3")
                .font(.headline)

            Picker("处理功能", selection: $selectedTask) {
                ForEach(DocResEngine.Task.allCases, id: \.self) { task in
                    Label(task.title, systemImage: task.systemImage)
                        .tag(task)
                }
            }
            .pickerStyle(.menu)
            .disabled(isProcessing)

            HStack(alignment: .top, spacing: 10) {
                Image(systemName: selectedTask.systemImage)
                    .foregroundStyle(.blue)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 3) {
                    Text(selectedTask.title)
                        .font(.subheadline.weight(.semibold))
                    Text(selectedTask.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .docResCardStyle()
    }

    private var previewCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("效果预览", systemImage: "rectangle.split.2x1")
                    .font(.headline)
                Spacer()
                if resultImage != nil {
                    Picker("预览", selection: $previewMode) {
                        ForEach(PreviewMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 190)
                }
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
                        Text("正在执行\(selectedTask.title)…")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                }
            }
            .frame(height: 440)
            .clipShape(RoundedRectangle(cornerRadius: 14))

            if let resultImage {
                HStack {
                    Text(previewMode == .original ? "当前显示原图" : "当前显示处理结果")
                    Spacer()
                    Text(resultImage.pixelSizeText)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .docResCardStyle()
    }

    private var actionCard: some View {
        VStack(spacing: 10) {
            Button {
                runSelectedTask()
            } label: {
                Label(
                    resultImage == nil ? "开始处理" : "重新处理",
                    systemImage: "play.fill"
                )
                .font(.headline)
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(sourceImage == nil || isProcessing)

            if let resultImage {
                Button {
                    acceptSourceImage(resultImage)
                } label: {
                    Label("将处理结果作为下一次输入", systemImage: "arrow.triangle.2.circlepath")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(isProcessing)
            }
        }
        .docResCardStyle()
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

            if let processingDuration {
                LabeledContent(
                    "本次处理耗时",
                    value: String(format: "%.2f 秒", processingDuration)
                )
                .font(.caption)
            }
        }
        .docResCardStyle()
    }

    private var displayedImage: UIImage? {
        if previewMode == .result, let resultImage {
            return resultImage
        }
        return sourceImage
    }

    private func loadPhoto(_ item: PhotosPickerItem) {
        statusIsError = false
        statusMessage = "正在读取照片…"
        Task {
            do {
                guard let data = try await item.loadTransferable(type: Data.self),
                      let image = UIImage(data: data) else {
                    throw DocResTestError.photoCannotBeDecoded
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
        resultImage = nil
        previewMode = .original
        processingDuration = nil
        isProcessing = false
        statusIsError = false
        statusMessage = "图片已载入。选择功能后点按开始处理。"
    }

    private func runSelectedTask() {
        guard let sourceImage else { return }
        processingTask?.cancel()
        isProcessing = true
        resultImage = nil
        previewMode = .original
        processingDuration = nil
        statusIsError = false
        statusMessage = "正在执行\(selectedTask.title)…"

        processingTask = Task {
            do {
                let result = try await processor.process(sourceImage, task: selectedTask)
                try Task.checkCancellation()
                resultImage = result.image
                processingDuration = result.duration
                previewMode = .result
                statusMessage = "\(selectedTask.title)完成，可切换原图与处理后进行比较。"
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

private enum DocResTestError: LocalizedError {
    case photoCannotBeDecoded

    var errorDescription: String? {
        "无法读取所选照片，请换一张图片重试。"
    }
}

private final class DocResTestProcessor: @unchecked Sendable {
    struct Result: @unchecked Sendable {
        let image: UIImage
        let duration: TimeInterval
    }

    private struct Input: @unchecked Sendable {
        let image: UIImage
        let task: DocResEngine.Task
    }

    func process(_ image: UIImage, task: DocResEngine.Task) async throws -> Result {
        let input = Input(image: image, task: task)
        return try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let start = ProcessInfo.processInfo.systemUptime
            let normalized = Self.normalizedOrientation(input.image)
            let result = try DocResEngine().process(normalized, task: input.task)
            try Task.checkCancellation()
            return Result(
                image: result,
                duration: ProcessInfo.processInfo.systemUptime - start
            )
        }.value
    }

    private static func normalizedOrientation(_ image: UIImage) -> UIImage {
        guard image.imageOrientation != .up else { return image }
        let pixelSize = CGSize(
            width: image.size.width * image.scale,
            height: image.size.height * image.scale
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: pixelSize, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: pixelSize))
        }
    }
}

private struct DocResCameraPicker: UIViewControllerRepresentable {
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
        private let parent: DocResCameraPicker

        init(parent: DocResCameraPicker) {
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

private extension DocResEngine.Task {
    var title: String {
        switch self {
        case .dewarping: "弯曲校正"
        case .deshadowing: "去阴影"
        case .appearance: "画面增强"
        case .deblurring: "去模糊"
        case .binarization: "黑白二值化"
        case .endToEnd: "完整 DocRes 流程"
        }
    }

    var detail: String {
        switch self {
        case .dewarping:
            "只校正弯曲、卷边或折皱造成的页面几何变形。"
        case .deshadowing:
            "减弱手部、灯光和纸面起伏形成的阴影。"
        case .appearance:
            "改善纸张底色、曝光和对比度，使画面接近电子文档。"
        case .deblurring:
            "尝试恢复轻微失焦或运动模糊的文字与线条。"
        case .binarization:
            "输出纯黑白页面，适合检查文字和线条分离效果。"
        case .endToEnd:
            "依次执行弯曲校正、去阴影和画面增强，是量尺扫描采用的核心组合。"
        }
    }

    var systemImage: String {
        switch self {
        case .dewarping: "rectangle.on.rectangle.angled"
        case .deshadowing: "shadow"
        case .appearance: "sun.max"
        case .deblurring: "camera.filters"
        case .binarization: "circle.lefthalf.filled"
        case .endToEnd: "wand.and.stars"
        }
    }
}

private extension UIImage {
    var pixelSizeText: String {
        guard let cgImage else { return "未知" }
        return "\(cgImage.width) × \(cgImage.height) px"
    }
}

private extension View {
    func docResCardStyle() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .background(.background, in: RoundedRectangle(cornerRadius: 16))
    }
}
