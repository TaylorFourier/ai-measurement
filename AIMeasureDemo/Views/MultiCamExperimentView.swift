import SwiftUI

private enum StereoCameraSide: String {
    case primary
    case secondary
}

private enum StereoSelectionSlot: String, CaseIterable, Identifiable {
    case primaryA
    case secondaryA
    case primaryB
    case secondaryB

    var id: String { rawValue }

    var side: StereoCameraSide {
        switch self {
        case .primaryA, .primaryB: .primary
        case .secondaryA, .secondaryB: .secondary
        }
    }

    var pointName: String {
        switch self {
        case .primaryA, .secondaryA: "A"
        case .primaryB, .secondaryB: "B"
        }
    }

    var shortLabel: String {
        switch self {
        case .primaryA: "A · 主"
        case .secondaryA: "A · 副"
        case .primaryB: "B · 主"
        case .secondaryB: "B · 副"
        }
    }

    var next: StereoSelectionSlot? {
        switch self {
        case .primaryA: .secondaryA
        case .secondaryA: .primaryB
        case .primaryB: .secondaryB
        case .secondaryB: nil
        }
    }
}

private struct StereoCorrespondenceSelection {
    var primaryA: CGPoint?
    var secondaryA: CGPoint?
    var primaryB: CGPoint?
    var secondaryB: CGPoint?

    var isComplete: Bool {
        primaryA != nil && secondaryA != nil && primaryB != nil && secondaryB != nil
    }

    subscript(slot: StereoSelectionSlot) -> CGPoint? {
        get {
            switch slot {
            case .primaryA: primaryA
            case .secondaryA: secondaryA
            case .primaryB: primaryB
            case .secondaryB: secondaryB
            }
        }
        set {
            switch slot {
            case .primaryA: primaryA = newValue
            case .secondaryA: secondaryA = newValue
            case .primaryB: primaryB = newValue
            case .secondaryB: secondaryB = newValue
            }
        }
    }

    func points(for side: StereoCameraSide) -> [(name: String, point: CGPoint)] {
        let candidates: [(String, CGPoint?)] = switch side {
        case .primary: [("A", primaryA), ("B", primaryB)]
        case .secondary: [("A", secondaryA), ("B", secondaryB)]
        }
        return candidates.compactMap { name, point in
            point.map { (name, $0) }
        }
    }
}

/// Diagnostic and manual-correspondence stereo mode. It intentionally keeps the
/// two camera images in their native sensor orientation so AVFoundation's per-frame
/// intrinsic matrices remain in the same pixel coordinate system.
@MainActor
struct MultiCamExperimentView: View {
    @ObservedObject var controller: MultiCamExperimentController
    let isActive: Bool
    @State private var selection = StereoCorrespondenceSelection()
    @State private var activeSlot: StereoSelectionSlot = .primaryA
    @State private var measurement: StereoSegmentMeasurement?
    @State private var measurementError: String?

    private let allowedRayGapMillimeters = 10.0
    private let minimumIntersectionAngleDegrees = 0.5

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                if let pair = controller.capturedPair {
                    frozenPairContent(pair)
                } else {
                    liveCaptureContent
                }
                diagnosticsCard
                limitationCard
            }
            .padding()
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("双摄实验")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: isActive) {
            if isActive, controller.capturedPair == nil {
                controller.start()
            }
        }
        .alert(item: Binding(
            get: { controller.error },
            set: { _ in controller.clearError() }
        )) { error in
            Alert(
                title: Text("双摄不可用"),
                message: Text(error.localizedDescription),
                dismissButton: .default(Text("知道了"))
            )
        }
    }

    private var liveCaptureContent: some View {
        VStack(spacing: 12) {
            statusBanner

            cameraImageCard(
                title: controller.diagnostics.primaryCameraName ?? "主相机",
                image: controller.primaryPreview
            )
            cameraImageCard(
                title: controller.diagnostics.secondaryCameraName ?? "副相机",
                image: controller.secondaryPreview
            )

            Button {
                controller.captureSynchronizedPair()
            } label: {
                Label(
                    controller.isCapturingPair ? "正在冻结同步帧…" : "冻结同步双摄帧",
                    systemImage: "camera.shutter.button"
                )
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!controller.isRunning || controller.isCapturingPair)

            Text("建议横持手机、保持静止，并让 A、B 两点在两路画面中都清晰可见。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var statusBanner: some View {
        HStack(spacing: 10) {
            if controller.isPreparing {
                ProgressView()
            } else {
                Image(systemName: controller.isRunning ? "checkmark.circle.fill" : "pause.circle")
                    .foregroundStyle(controller.isRunning ? .green : .secondary)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(controller.isRunning ? "两路相机正在同步采集" : "正在准备双摄会话")
                    .font(.subheadline.weight(.semibold))
                Text("预览限速约 8 fps，原始同步回调保持 30 fps")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding()
        .background(.background, in: RoundedRectangle(cornerRadius: 14))
    }

    @ViewBuilder
    private func frozenPairContent(_ pair: MultiCamCapturedPair) -> some View {
        VStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text("依次标记同一个 A 点和 B 点")
                    .font(.headline)
                Text(instructionText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                ForEach(StereoSelectionSlot.allCases) { slot in
                    Group {
                        if activeSlot == slot {
                            Button {
                                activeSlot = slot
                            } label: {
                                selectionSlotLabel(slot)
                            }
                            .buttonStyle(.borderedProminent)
                        } else {
                            Button {
                                activeSlot = slot
                            } label: {
                                selectionSlotLabel(slot)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
            }

            StereoPointSelectionCanvas(
                title: pair.primaryCameraName,
                frame: pair.primaryFrame,
                side: .primary,
                activeSlot: activeSlot,
                points: selection.points(for: .primary),
                onChange: updateActivePoint,
                onCommit: commitActivePoint
            )
            StereoPointSelectionCanvas(
                title: pair.secondaryCameraName,
                frame: pair.secondaryFrame,
                side: .secondary,
                activeSlot: activeSlot,
                points: selection.points(for: .secondary),
                onChange: updateActivePoint,
                onCommit: commitActivePoint
            )

            if let measurement {
                measurementCard(measurement)
            } else if let measurementError {
                Label(measurementError, systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 14))
            }

            HStack {
                Button("清除选点") {
                    selection = StereoCorrespondenceSelection()
                    activeSlot = .primaryA
                    measurement = nil
                    measurementError = nil
                }
                .buttonStyle(.bordered)

                Button("重新拍摄") {
                    selection = StereoCorrespondenceSelection()
                    activeSlot = .primaryA
                    measurement = nil
                    measurementError = nil
                    controller.retake()
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private var instructionText: String {
        let camera = activeSlot.side == .primary ? "主相机图" : "副相机图"
        return "在\(camera)按住并拖到 \(activeSlot.pointName) 点，松手确认。可点上方步骤重新微调。"
    }

    private func selectionSlotLabel(_ slot: StereoSelectionSlot) -> some View {
        HStack(spacing: 4) {
            if selection[slot] != nil {
                Image(systemName: "checkmark")
            }
            Text(slot.shortLabel)
        }
        .font(.caption.weight(.semibold))
    }

    private func updateActivePoint(_ point: CGPoint) {
        selection[activeSlot] = point
        measurement = nil
        measurementError = nil
    }

    private func commitActivePoint() {
        if let next = activeSlot.next {
            activeSlot = next
        }
        calculateMeasurementIfPossible()
    }

    private func calculateMeasurementIfPossible() {
        guard
            selection.isComplete,
            let pair = controller.capturedPair,
            let primaryA = selection.primaryA,
            let secondaryA = selection.secondaryA,
            let primaryB = selection.primaryB,
            let secondaryB = selection.secondaryB
        else { return }

        do {
            measurement = try StereoTriangulator.measureSegment(
                primaryPointA: primaryA,
                secondaryPointA: secondaryA,
                primaryPointB: primaryB,
                secondaryPointB: secondaryB,
                calibration: pair.calibration
            )
            measurementError = nil
        } catch {
            measurement = nil
            measurementError = error.localizedDescription
        }
    }

    private func measurementCard(_ result: StereoSegmentMeasurement) -> some View {
        let reliable = result.isReliable(
            allowedRayGapMillimeters: allowedRayGapMillimeters,
            minimumIntersectionAngleDegrees: minimumIntersectionAngleDegrees
        )
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(
                    reliable ? "三角化有效" : "对应点质量不足",
                    systemImage: reliable ? "checkmark.seal.fill" : "exclamationmark.triangle.fill"
                )
                .foregroundStyle(reliable ? .green : .orange)
                Spacer()
                Text(String(format: "%.1f mm", result.distanceMillimeters))
                    .font(.title2.monospacedDigit().weight(.bold))
            }
            LabeledContent("A 点视线间隙", value: String(format: "%.2f mm", result.pointA.rayGapMillimeters))
            LabeledContent("B 点视线间隙", value: String(format: "%.2f mm", result.pointB.rayGapMillimeters))
            LabeledContent("A / B 交会角", value: String(
                format: "%.2f° / %.2f°",
                result.pointA.intersectionAngleDegrees,
                result.pointB.intersectionAngleDegrees
            ))
            Text("实验阈值：视线间隙 ≤ \(Int(allowedRayGapMillimeters)) mm，且交会角 ≥ \(String(format: "%.1f", minimumIntersectionAngleDegrees))°。通过阈值只表示几何自洽，并不等于已达到某个绝对精度。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .background(.background, in: RoundedRectangle(cornerRadius: 14))
    }

    private var diagnosticsCard: some View {
        let diagnostics = controller.diagnostics
        return VStack(alignment: .leading, spacing: 8) {
            Label("同步与标定诊断", systemImage: "waveform.path.ecg.rectangle")
                .font(.headline)
            Divider()
            diagnosticRow(
                "同步输入",
                diagnostics.usesSynchronizedVirtualDevice
                    ? "\(diagnostics.virtualCameraName ?? "虚拟后摄") · 硬件同步"
                    : "不可确认"
            )
            diagnosticRow("同步帧对", "\(diagnostics.synchronizedPairCount)")
            diagnosticRow(
                "双路集合 / 全部回调",
                "\(diagnostics.collectionsWithBothOutputs) / \(diagnostics.synchronizerCallbackCount)"
            )
            diagnosticRow(
                "最近时间戳差",
                diagnostics.lastTimestampSkewMilliseconds.map { String(format: "%.3f ms", $0) } ?? "等待帧"
            )
            diagnosticRow(
                "出厂物理外参",
                diagnostics.factoryExtrinsicsAvailable ? "可用" : "不可用"
            )
            diagnosticRow(
                "两路逐帧内参",
                diagnostics.primaryIntrinsicsObserved && diagnostics.secondaryIntrinsicsObserved
                    ? "已收到" : "未完整收到"
            )
            diagnosticRow(
                "物理基线",
                diagnostics.baselineMillimeters.map { String(format: "%.2f mm", $0) } ?? "未知"
            )
            diagnosticRow("硬件成本", String(format: "%.2f", diagnostics.hardwareCost))
            diagnosticRow(
                "丢帧（主 / 副）",
                "\(diagnostics.droppedPrimaryFrameCount) / \(diagnostics.droppedSecondaryFrameCount)"
            )
        }
        .padding()
        .background(.background, in: RoundedRectangle(cornerRadius: 14))
    }

    private var limitationCard: some View {
        Label {
            Text("这是手动对应点的几何三角化，不是自动稠密深度。虚拟后摄会让两枚传感器进行硬件同步读出，但滚动快门、对应点偏差、遮挡和快速运动仍会明显降低可靠性。")
                .font(.caption)
                .foregroundStyle(.secondary)
        } icon: {
            Image(systemName: "info.circle")
                .foregroundStyle(.blue)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(.blue.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
    }

    private func cameraImageCard(title: String, image: CGImage?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
            Group {
                if let image {
                    Image(decorative: image, scale: 1, orientation: .up)
                        .resizable()
                        .scaledToFit()
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity)
            .aspectRatio(16 / 9, contentMode: .fit)
            .background(.black)
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }

    private func diagnosticRow(_ title: String, _ value: String) -> some View {
        LabeledContent(title, value: value)
            .font(.subheadline)
    }
}

private struct StereoPointSelectionCanvas: View {
    let title: String
    let frame: StereoFrameSnapshot
    let side: StereoCameraSide
    let activeSlot: StereoSelectionSlot
    let points: [(name: String, point: CGPoint)]
    let onChange: (CGPoint) -> Void
    let onCommit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.caption.weight(.semibold))
                Spacer()
                if activeSlot.side == side {
                    Label("正在选 \(activeSlot.pointName)", systemImage: "scope")
                        .font(.caption)
                        .foregroundStyle(.blue)
                }
            }

            GeometryReader { proxy in
                let imageRect = aspectFitRect(imageSize: frame.pixelSize, in: proxy.size)
                Image(decorative: frame.image, scale: 1, orientation: .up)
                    .resizable()
                    .aspectRatio(frame.pixelSize, contentMode: .fit)
                    .frame(width: proxy.size.width, height: proxy.size.height)

                ForEach(points, id: \.name) { marker in
                    let location = viewPoint(for: marker.point, imageRect: imageRect)
                    ZStack {
                        Circle()
                            .stroke(marker.name == "A" ? .red : .cyan, lineWidth: 2)
                            .frame(width: 24, height: 24)
                        Text(marker.name)
                            .font(.caption2.bold())
                            .foregroundStyle(.white)
                            .padding(3)
                            .background(marker.name == "A" ? .red : .cyan, in: Circle())
                            .offset(x: 15, y: -15)
                    }
                    .position(location)
                    .allowsHitTesting(false)
                }

                Rectangle()
                    .fill(.clear)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                guard activeSlot.side == side else { return }
                                guard let pixel = pixelPoint(for: value.location, imageRect: imageRect) else {
                                    return
                                }
                                onChange(pixel)
                            }
                            .onEnded { value in
                                guard activeSlot.side == side else { return }
                                guard pixelPoint(for: value.location, imageRect: imageRect) != nil else {
                                    return
                                }
                                onCommit()
                            }
                    )
            }
            .frame(height: 220)
            .background(.black)
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }

    private func aspectFitRect(imageSize: CGSize, in container: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return .zero }
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(
            x: (container.width - size.width) / 2,
            y: (container.height - size.height) / 2,
            width: size.width,
            height: size.height
        )
    }

    private func pixelPoint(for location: CGPoint, imageRect: CGRect) -> CGPoint? {
        guard imageRect.contains(location), imageRect.width > 0, imageRect.height > 0 else {
            return nil
        }
        return CGPoint(
            x: (location.x - imageRect.minX) / imageRect.width * frame.pixelSize.width,
            y: (location.y - imageRect.minY) / imageRect.height * frame.pixelSize.height
        )
    }

    private func viewPoint(for pixel: CGPoint, imageRect: CGRect) -> CGPoint {
        CGPoint(
            x: imageRect.minX + pixel.x / frame.pixelSize.width * imageRect.width,
            y: imageRect.minY + pixel.y / frame.pixelSize.height * imageRect.height
        )
    }
}
