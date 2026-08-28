import SwiftUI

struct Werk24ResultCard: View {
    let analysis: Werk24Analysis?
    let isProcessing: Bool
    let errorMessage: String?
    let isConfigured: Bool
    let onAnalyze: () -> Void
    let onCancel: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Werk24 云端精读", systemImage: "cloud.fill")
                    .font(.headline)
                Spacer()
                Button(action: onOpenSettings) {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("Werk24 设置")
            }

            if let analysis {
                Text(analysis.featureSummary)
                    .font(.subheadline.weight(.semibold))

                if !analysis.metadata.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(analysis.metadata.prefix(8)) { entry in
                            LabeledContent(entry.label, value: entry.value)
                                .font(.caption)
                        }
                    }
                }

                if !analysis.features.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(analysis.features.prefix(12)) { feature in
                            HStack(alignment: .firstTextBaseline) {
                                Text(feature.category.title)
                                    .foregroundStyle(.secondary)
                                Text(feature.label)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                if let confidence = feature.confidence {
                                    Text(confidence, format: .percent.precision(.fractionLength(0)))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .font(.caption)
                        }
                        if analysis.features.count > 12 {
                            Text("另有 \(analysis.features.count - 12) 项，完整数据由代理服务保留。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if !analysis.warnings.isEmpty {
                    ForEach(analysis.warnings, id: \.self) { warning in
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            } else if isProcessing {
                ProgressView("Werk24 正在提取尺寸、公差与标题栏，复杂图纸可能需要约一分钟…")
                    .font(.caption)
            } else if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else {
                Text(
                    isConfigured
                        ? "可将当前校正后的图纸发送到 Werk24，提取标称尺寸、公差、孔、螺纹和标题栏信息。"
                        : "先配置你的 HTTPS 代理服务，再使用 Werk24 商业解析能力。供应商密钥不会保存在 iPhone。"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            HStack {
                if isProcessing {
                    Button("取消云端等待", action: onCancel)
                        .buttonStyle(.bordered)
                } else {
                    Button(action: isConfigured ? onAnalyze : onOpenSettings) {
                        Label(
                            isConfigured
                                ? (analysis == nil ? "使用 Werk24 精读" : "重新精读")
                                : "配置 Werk24 代理",
                            systemImage: isConfigured ? "sparkles" : "gearshape"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

            Text("开始精读即表示你同意将当前图纸上传到所配置的代理及 Werk24 云端；本地识别结果不会被覆盖。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 16))
    }
}
