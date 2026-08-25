import SwiftUI

struct CapabilityView: View {
    @ObservedObject var probe: CapabilityProbe

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                summaryCard
                lidarCard

                ForEach(probe.report.cameras) { camera in
                    cameraCard(camera)
                }

                if probe.report.cameras.isEmpty && !probe.isProbing {
                    ContentUnavailableView(
                        "未发现后置相机",
                        systemImage: "camera.fill",
                        description: Text("请确认正在真机上运行，并已授权相机。")
                    )
                    .padding(.vertical, 24)
                }
            }
            .padding()
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("硬件能力")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    probe.probe()
                } label: {
                    if probe.isProbing {
                        ProgressView()
                    } else {
                        Label("重新检测", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(probe.isProbing)
            }
        }
    }

    private var summaryCard: some View {
        capabilityCard(title: "设备概况", icon: "iphone") {
            CapabilityStatusRow(
                title: "相机权限",
                value: probe.report.cameraAuthorization.displayName,
                isAvailable: probe.report.cameraAuthorization == .authorized
            )
            CapabilityStatusRow(
                title: "物理后摄",
                value: "\(probe.report.physicalCameras.count) 枚",
                isAvailable: !probe.report.physicalCameras.isEmpty
            )
            if let date = probe.report.generatedAt {
                Text("检测时间 \(date.formatted(date: .omitted, time: .standard))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var lidarCard: some View {
        capabilityCard(title: "LiDAR / ARKit", icon: "sensor.tag.radiowaves.forward") {
            CapabilityStatusRow(
                title: "AVFoundation LiDAR 设备",
                value: probe.report.hasAVFoundationLiDARDevice ? "已发现" : "未发现",
                isAvailable: probe.report.hasAVFoundationLiDARDevice
            )
            CapabilityStatusRow(
                title: "Scene Depth",
                value: availabilityText(probe.report.arKit.isSceneDepthSupported),
                isAvailable: probe.report.arKit.isSceneDepthSupported
            )
            CapabilityStatusRow(
                title: "Smoothed Depth",
                value: availabilityText(probe.report.arKit.isSmoothedSceneDepthSupported),
                isAvailable: probe.report.arKit.isSmoothedSceneDepthSupported
            )
            CapabilityStatusRow(
                title: "Mesh",
                value: availabilityText(probe.report.arKit.isMeshSupported),
                isAvailable: probe.report.arKit.isMeshSupported
            )

            Text("LiDAR 已用于“空间”页的深度取点；深度无效时会回退到 ARKit 平面或特征点，并标明来源。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func cameraCard(_ camera: CapabilityProbe.CameraCapability) -> some View {
        capabilityCard(title: camera.name, icon: "camera.fill") {
            LabeledContent("类型", value: "\(camera.kind.displayName) · \(camera.deviceTypeDisplayName)")
            LabeledContent("变焦范围", value: String(format: "%.1f×–%.1f×", camera.minimumZoomFactor, camera.maximumZoomFactor))
            LabeledContent("视频格式", value: "\(camera.formatCount)")
            LabeledContent("深度格式", value: "\(camera.depthFormatCount)")

            if !camera.constituentDeviceNames.isEmpty {
                LabeledContent("组成镜头") {
                    Text(camera.constituentDeviceNames.joined(separator: " + "))
                        .multilineTextAlignment(.trailing)
                }
            }

            let resolutions = Array(Set(camera.formats.map(\.resolutionText))).sorted()
            if !resolutions.isEmpty {
                Text("分辨率示例：\(resolutions.prefix(5).joined(separator: "、"))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func capabilityCard<Content: View>(
        title: String,
        icon: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: icon)
                .font(.headline)
            Divider()
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(.background, in: RoundedRectangle(cornerRadius: 16))
    }

    private func availabilityText(_ value: Bool) -> String {
        value ? "支持" : "不支持"
    }
}

private struct CapabilityStatusRow: View {
    let title: String
    let value: String
    let isAvailable: Bool

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Image(systemName: isAvailable ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(isAvailable ? .green : .secondary)
            Text(value)
                .foregroundStyle(.secondary)
        }
        .font(.subheadline)
    }
}
