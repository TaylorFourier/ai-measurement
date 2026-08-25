import SwiftUI

struct SpatialMeasurementView: View {
    @ObservedObject var controller: SpatialMeasurementController
    let isActive: Bool

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                arCamera
                sensorCard
                resultCard
                statusCard
            }
            .padding()
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("三维空间测量")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: isActive) {
            controller.setActive(isActive)
        }
    }

    private var arCamera: some View {
        VStack(spacing: 10) {
            ZStack(alignment: .top) {
                SpatialARView(controller: controller)
                    .frame(height: 500)
                    .clipShape(RoundedRectangle(cornerRadius: 18))

                HStack(spacing: 8) {
                    statusPill(
                        controller.isTrackingReady ? "跟踪稳定" : "正在扫描",
                        systemImage: controller.isTrackingReady
                            ? "checkmark.circle.fill"
                            : "viewfinder.circle",
                        color: controller.isTrackingReady ? .green : .orange
                    )
                    statusPill(
                        controller.isLiDARDepthEnabled ? "LiDAR 深度" : "ARKit 降级",
                        systemImage: controller.isLiDARDepthEnabled
                            ? "sensor.tag.radiowaves.forward.fill"
                            : "square.3.layers.3d",
                        color: controller.isLiDARDepthEnabled ? .blue : .secondary
                    )
                }
                .padding(12)

                VStack {
                    Spacer()
                    Text(controller.pointA != nil && controller.pointB != nil
                         ? "点击任意表面开始新测量"
                         : "点击表面设置 \(controller.nextEndpointName) 点")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.black.opacity(0.62), in: Capsule())
                        .padding(.bottom, 14)
                }
                .allowsHitTesting(false)
            }

            HStack(spacing: 12) {
                Button {
                    controller.clearMeasurement()
                } label: {
                    Label("清除点位", systemImage: "trash")
                }
                .buttonStyle(.bordered)
                .disabled(controller.pointA == nil && controller.pointB == nil)

                Button {
                    controller.resetSession()
                } label: {
                    Label("重置空间", systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var sensorCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label("测点来源", systemImage: "point.3.connected.trianglepath.dotted")
                .font(.headline)

            endpointRow(name: "A", point: controller.pointA)
            endpointRow(name: "B", point: controller.pointB)

            Divider()
            Text(controller.isLiDARDepthEnabled
                 ? "当前优先使用 LiDAR 场景深度；深度无效时自动回退到 ARKit 平面或特征点。"
                 : "当前设备没有可用场景深度，使用 ARKit 世界跟踪、平面和特征点估算。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .spatialCardStyle()
    }

    private var resultCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("三维直线距离", systemImage: "ruler.fill")
                .font(.headline)

            if let meters = controller.distanceMeters {
                HStack(alignment: .firstTextBaseline) {
                    Text("A ↔ B")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(formattedDistance(meters))
                        .font(.title2.bold().monospacedDigit())
                }
                LabeledContent("综合质量", value: controller.measurementQuality.displayName)
                    .font(.subheadline)
                    .foregroundStyle(qualityColor(controller.measurementQuality))
            } else {
                Text(controller.pointA == nil
                     ? "点击画面中的第一个表面，设置 A 点。"
                     : "A 点已设置，再点击另一个表面设置 B 点。")
                    .foregroundStyle(.secondary)
            }

            Text("结果是两个三维世界坐标的欧氏距离，不要求目标位于 A4 纸或同一平面。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .spatialCardStyle()
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(
                controller.error == nil ? "当前状态" : "需要处理",
                systemImage: controller.error == nil
                    ? "wave.3.right.circle.fill"
                    : "exclamationmark.triangle.fill"
            )
            .font(.headline)
            .foregroundStyle(controller.error == nil ? .blue : .orange)

            Text(controller.trackingMessage)
                .font(.subheadline.weight(.semibold))
            Text(controller.statusMessage)
                .font(.subheadline)
                .foregroundStyle(controller.error == nil ? Color.primary : Color.orange)

            Text("提示：避开镜面、透明物体和纹理极少的墙面；缓慢移动手机后再点选，通常更稳定。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .spatialCardStyle()
    }

    private func endpointRow(name: String, point: SpatialMeasurementPoint?) -> some View {
        HStack(spacing: 10) {
            Text(name)
                .font(.headline.monospaced())
                .foregroundStyle(name == "A" ? .blue : .orange)
                .frame(width: 22, height: 22)
                .background(
                    (name == "A" ? Color.blue : Color.orange).opacity(0.12),
                    in: Circle()
                )

            if let point {
                VStack(alignment: .leading, spacing: 2) {
                    Text(point.source.displayName)
                        .font(.subheadline.weight(.semibold))
                    Text(point.source.detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(point.quality.displayName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(qualityColor(point.quality))
            } else {
                Text("尚未设置")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
    }

    private func statusPill(
        _ text: String,
        systemImage: String,
        color: Color
    ) -> some View {
        Label(text, systemImage: systemImage)
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(.regularMaterial, in: Capsule())
    }

    private func formattedDistance(_ meters: Double) -> String {
        if meters < 1 {
            return String(format: "%.1f mm", meters * 1_000)
        }
        return String(format: "%.3f m", meters)
    }

    private func qualityColor(_ quality: SpatialPointQuality) -> Color {
        switch quality {
        case .high: .green
        case .medium: .blue
        case .low: .orange
        case .unavailable: .secondary
        }
    }
}

private extension View {
    func spatialCardStyle() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .background(.background, in: RoundedRectangle(cornerRadius: 16))
    }
}
