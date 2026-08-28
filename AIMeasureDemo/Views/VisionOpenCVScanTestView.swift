import PhotosUI
import SwiftUI
import UIKit

/// Standalone scan preview. The historical type name is retained so existing tab and
/// preview references do not need migration, but production scanning now uses VisionKit.
struct VisionOpenCVScanTestView: View {
    @State private var showsSystemScanner = false
    @State private var selectedItem: PhotosPickerItem?
    @State private var scannedImage: UIImage?
    @State private var scanSource: DocumentScanProcessor.Source?
    @State private var isProcessing = false
    @State private var statusMessage = "使用系统文档相机扫描，或选择已经裁正好的扫描图。"
    @State private var statusIsError = false
    @State private var processingGeneration = UUID()
    @State private var processingTask: Task<Void, Never>?

    private let processor = DocumentScanProcessor()

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                scanActions

                if let scannedImage {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("高清扫描结果", systemImage: "doc.richtext")
                            .font(.headline)
                        Image(uiImage: scannedImage)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                            .frame(maxWidth: .infinity)
                            .background(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                        Text("图像最长保留至 4800 像素，小图不会强制放大；不再执行全图高斯模糊或全局二值化。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .standaloneScanCardStyle()
                }

                VStack(alignment: .leading, spacing: 8) {
                    Label(
                        statusIsError ? "需要处理" : "当前状态",
                        systemImage: statusIsError
                            ? "exclamationmark.triangle.fill"
                            : "checkmark.circle.fill"
                    )
                    .font(.headline)
                    .foregroundStyle(statusIsError ? .orange : .blue)
                    Text(statusMessage)
                        .font(.subheadline)
                    if let scanSource {
                        LabeledContent("扫描方式", value: scanSource.title)
                            .font(.caption)
                    }
                }
                .standaloneScanCardStyle()
            }
            .padding()
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("系统文档扫描")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: selectedItem) { _, item in
            guard let item else { return }
            importExistingScan(item)
        }
        .fullScreenCover(isPresented: $showsSystemScanner) {
            SystemDocumentScanner(
                isPresented: $showsSystemScanner,
                onCompletion: { result in
                    process(
                        result.firstPage,
                        source: .systemDocumentCamera,
                        pageCount: result.pageCount
                    )
                },
                onFailure: { error in
                    statusMessage = "系统文档扫描失败：\(error.localizedDescription)"
                    statusIsError = true
                },
                onCancel: {}
            )
            .ignoresSafeArea()
        }
        .onDisappear {
            cancelProcessing()
        }
    }

    private var scanActions: some View {
        VStack(spacing: 14) {
            Image(systemName: "doc.viewfinder")
                .font(.system(size: 52, weight: .light))
                .foregroundStyle(.blue)

            Text("系统会跨多帧跟踪纸张边缘，并在保存前提供四角复核。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Button {
                showsSystemScanner = true
            } label: {
                Label("扫描文档", systemImage: "camera.viewfinder")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!SystemDocumentScanner.isSupported || isProcessing)

            PhotosPicker(selection: $selectedItem, matching: .images) {
                Label("选择已裁正扫描图", systemImage: "photo.on.rectangle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(isProcessing)

            if isProcessing {
                ProgressView("正在准备高清扫描页…")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .standaloneScanCardStyle()
    }

    @MainActor
    private func importExistingScan(_ item: PhotosPickerItem) {
        processingTask?.cancel()
        let generation = UUID()
        processingGeneration = generation
        isProcessing = true
        statusIsError = false
        statusMessage = "正在读取已裁正扫描图…"
        processingTask = Task {
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else {
                    throw StandaloneScanError.imageCannotBeDecoded
                }
                let image = try ScannedImageLoader.decode(data)
                guard processingGeneration == generation, !Task.isCancelled else { return }
                processingTask = nil
                process(image, source: .importedScan, pageCount: 1)
            } catch {
                guard processingGeneration == generation, !Task.isCancelled else { return }
                isProcessing = false
                processingTask = nil
                statusMessage = error.localizedDescription
                statusIsError = true
            }
            selectedItem = nil
        }
    }

    @MainActor
    private func process(
        _ image: UIImage,
        source: DocumentScanProcessor.Source,
        pageCount: Int
    ) {
        processingTask?.cancel()
        let generation = UUID()
        processingGeneration = generation
        isProcessing = true
        statusIsError = false
        statusMessage = "正在保留高清线条并统一页面方向…"
        processingTask = Task {
            do {
                let result = try await processor.process(
                    image,
                    paperSizeMM: image.size,
                    source: source
                )
                guard processingGeneration == generation, !Task.isCancelled else { return }
                scannedImage = result.scannedImage
                scanSource = result.source
                statusMessage = "扫描完成"
                    + (pageCount > 1 ? "；共扫描 \(pageCount) 页，当前显示第 1 页" : "")
                    + (result.warnings.isEmpty ? "" : "；\(result.warnings.joined(separator: "；"))")
            } catch {
                guard processingGeneration == generation, !Task.isCancelled else { return }
                statusMessage = error.localizedDescription
                statusIsError = true
            }
            guard processingGeneration == generation else { return }
            isProcessing = false
            processingTask = nil
        }
    }

    @MainActor
    private func cancelProcessing() {
        processingTask?.cancel()
        processingTask = nil
        processingGeneration = UUID()
        selectedItem = nil
        isProcessing = false
    }
}

private enum StandaloneScanError: LocalizedError {
    case imageCannotBeDecoded

    var errorDescription: String? {
        "无法读取所选扫描图，请换一张图片重试。"
    }
}

private extension View {
    func standaloneScanCardStyle() -> some View {
        padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background, in: RoundedRectangle(cornerRadius: 16))
    }
}
