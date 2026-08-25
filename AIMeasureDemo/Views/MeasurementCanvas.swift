import SwiftUI
import UIKit

/// Zoomable image viewer with automatic line annotations and retained manual A/B points.
struct MeasurementCanvas: View {
    let image: UIImage
    @ObservedObject var model: MeasurementModel
    var showsAutomaticMeasurements = true
    var showsControls = true

    @State private var zoomScale: CGFloat = 1
    @State private var settledZoomScale: CGFloat = 1
    @State private var panOffset: CGSize = .zero
    @State private var dragOrigin: CGSize = .zero

    var body: some View {
        VStack(spacing: 10) {
            GeometryReader { proxy in
                let baseRect = Self.aspectFitRect(
                    imageSize: image.size,
                    containerSize: proxy.size
                )
                let imageRect = Self.zoomedRect(
                    baseRect: baseRect,
                    containerSize: proxy.size,
                    zoomScale: zoomScale,
                    offset: panOffset
                )

                ZStack(alignment: .topLeading) {
                    Color.black.opacity(0.06)

                    Image(uiImage: image)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: imageRect.width, height: imageRect.height)
                        .position(x: imageRect.midX, y: imageRect.midY)

                    Rectangle()
                        .fill(Color.clear)
                        .contentShape(Rectangle())
                        .gesture(
                            SpatialTapGesture()
                                .onEnded { event in
                                    guard let normalized = Self.normalizedImagePoint(
                                        from: event.location,
                                        imageRect: imageRect
                                    ) else { return }
                                    model.addPoint(normalized)
                                }
                        )
                        .simultaneousGesture(
                            MagnificationGesture()
                                .onChanged { value in
                                    zoomScale = min(max(settledZoomScale * value, 1), 8)
                                    if zoomScale == 1 {
                                        panOffset = .zero
                                        dragOrigin = .zero
                                    }
                                }
                                .onEnded { _ in
                                    settledZoomScale = zoomScale
                                    panOffset = Self.clampedOffset(
                                        panOffset,
                                        baseRect: baseRect,
                                        containerSize: proxy.size,
                                        zoomScale: zoomScale
                                    )
                                    dragOrigin = panOffset
                                }
                        )
                        .simultaneousGesture(
                            DragGesture(minimumDistance: 8)
                                .onChanged { value in
                                    guard zoomScale > 1 else { return }
                                    panOffset = Self.clampedOffset(
                                        CGSize(
                                            width: dragOrigin.width + value.translation.width,
                                            height: dragOrigin.height + value.translation.height
                                        ),
                                        baseRect: baseRect,
                                        containerSize: proxy.size,
                                        zoomScale: zoomScale
                                    )
                                }
                                .onEnded { _ in
                                    dragOrigin = panOffset
                                }
                        )
                        .accessibilityLabel("图纸测量图")
                        .accessibilityHint("双指缩放，放大后拖动查看；轻点选择手动测量点 A 和 B")

                    if showsAutomaticMeasurements {
                        automaticOverlay(in: imageRect)
                    }
                    manualMeasurementOverlay(in: imageRect)
                }
                .clipped()
                .coordinateSpace(name: "measurement-canvas")
            }

            if showsControls {
                controls
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Button {
                model.undo()
            } label: {
                Label("撤销标点", systemImage: "arrow.uturn.backward")
            }
            .disabled(!model.canUndo)

            Button(role: .destructive) {
                model.clear()
            } label: {
                Image(systemName: "trash")
            }
            .disabled(!model.canUndo)

            Spacer()

            Text(String(format: "%.1f×", zoomScale))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)

            Button {
                resetZoom()
            } label: {
                Label("还原", systemImage: "arrow.down.right.and.arrow.up.left")
            }
            .disabled(zoomScale == 1 && panOffset == .zero)
        }
        .buttonStyle(.bordered)
    }

    @ViewBuilder
    private func automaticOverlay(in imageRect: CGRect) -> some View {
        Canvas(rendersAsynchronously: true) { context, _ in
            for polygon in model.automaticPolygons {
                guard let first = polygon.points.first else { continue }
                var path = Path()
                path.move(to: Self.displayPoint(for: first, in: imageRect))
                for point in polygon.points.dropFirst() {
                    path.addLine(to: Self.displayPoint(for: point, in: imageRect))
                }
                path.closeSubpath()
                context.stroke(
                    path,
                    with: .color(.green.opacity(0.45 + polygon.confidence * 0.5)),
                    style: StrokeStyle(lineWidth: 2, lineJoin: .round)
                )

                let centroid = CGPoint(
                    x: polygon.points.map(\.x).reduce(0, +) / CGFloat(polygon.points.count),
                    y: polygon.points.map(\.y).reduce(0, +) / CGFloat(polygon.points.count)
                )
                let labelPoint = Self.displayPoint(for: centroid, in: imageRect)
                let resolvedText = context.resolve(
                    Text(Self.polygonText(polygon))
                        .font(.system(size: 9, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                )
                let textSize = resolvedText.measure(in: CGSize(width: 180, height: 20))
                let labelRect = CGRect(
                    x: labelPoint.x - textSize.width / 2 - 4,
                    y: labelPoint.y - textSize.height / 2 - 2,
                    width: textSize.width + 8,
                    height: textSize.height + 4
                )
                context.fill(
                    Path(roundedRect: labelRect, cornerRadius: labelRect.height / 2),
                    with: .color(.green.opacity(0.82))
                )
                context.draw(resolvedText, at: labelPoint, anchor: .center)
            }

            // Results are ordered by physical length. Preserve the most important
            // labels and hide later labels that would collide, while still drawing
            // every accepted geometry segment.
            var occupiedLineLabels: [CGRect] = []
            for line in model.automaticLines {
                let start = Self.displayPoint(for: line.start, in: imageRect)
                let end = Self.displayPoint(for: line.end, in: imageRect)
                let midpoint = CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
                let dx = end.x - start.x
                let dy = end.y - start.y
                let displayLength = max(hypot(dx, dy), 1)
                let labelPoint = CGPoint(
                    x: midpoint.x - dy / displayLength * 12,
                    y: midpoint.y + dx / displayLength * 12
                )

                var path = Path()
                path.move(to: start)
                path.addLine(to: end)
                context.stroke(
                    path,
                    with: .color(.cyan.opacity(0.35 + line.confidence * 0.62)),
                    style: StrokeStyle(
                        lineWidth: 2,
                        lineCap: .round,
                        dash: line.confidence < 0.55 ? [5, 4] : []
                    )
                )

                let resolvedText = context.resolve(
                    Text(Self.lineText(line))
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                )
                let textSize = resolvedText.measure(in: CGSize(width: 110, height: 20))
                let labelRect = CGRect(
                    x: labelPoint.x - textSize.width / 2 - 4,
                    y: labelPoint.y - textSize.height / 2 - 2,
                    width: textSize.width + 8,
                    height: textSize.height + 4
                )
                if !occupiedLineLabels.contains(where: { $0.intersects(labelRect.insetBy(dx: -3, dy: -2)) }) {
                    occupiedLineLabels.append(labelRect)
                    context.fill(
                        Path(roundedRect: labelRect, cornerRadius: labelRect.height / 2),
                        with: .color(.blue.opacity(0.82))
                    )
                    context.draw(resolvedText, at: labelPoint, anchor: .center)
                }
            }

            for circle in model.automaticCircles {
                let center = Self.displayPoint(for: circle.center, in: imageRect)
                let radiusX = circle.radiusX * imageRect.width
                let radiusY = circle.radiusY * imageRect.height
                let ellipseRect = CGRect(
                    x: center.x - radiusX,
                    y: center.y - radiusY,
                    width: radiusX * 2,
                    height: radiusY * 2
                )
                let circlePath: Path
                if circle.isCompleteCircle {
                    circlePath = Path(ellipseIn: ellipseRect)
                } else {
                    circlePath = Path { path in
                        path.addArc(
                            center: center,
                            radius: (radiusX + radiusY) / 2,
                            startAngle: .radians(circle.startAngleRadians),
                            endAngle: .radians(circle.endAngleRadians),
                            clockwise: false
                        )
                    }
                }
                context.stroke(
                    circlePath,
                    with: .color(.purple.opacity(0.92)),
                    style: StrokeStyle(
                        lineWidth: 2.5,
                        lineCap: .round,
                        dash: circle.confidence < 0.55 ? [5, 4] : []
                    )
                )

                let labelPoint = CGPoint(x: center.x, y: ellipseRect.minY - 13)
                let resolvedText = context.resolve(
                    Text(Self.circleText(circle))
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                )
                let textSize = resolvedText.measure(in: CGSize(width: 180, height: 20))
                let labelRect = CGRect(
                    x: labelPoint.x - textSize.width / 2 - 4,
                    y: labelPoint.y - textSize.height / 2 - 2,
                    width: textSize.width + 8,
                    height: textSize.height + 4
                )
                context.fill(
                    Path(roundedRect: labelRect, cornerRadius: labelRect.height / 2),
                    with: .color(.purple.opacity(0.84))
                )
                context.draw(resolvedText, at: labelPoint, anchor: .center)
            }
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func manualMeasurementOverlay(in imageRect: CGRect) -> some View {
        if let pointA = model.pointA {
            let displayA = Self.displayPoint(for: pointA, in: imageRect)

            if let pointB = model.pointB {
                let displayB = Self.displayPoint(for: pointB, in: imageRect)
                Path { path in
                    path.move(to: displayA)
                    path.addLine(to: displayB)
                }
                .stroke(.yellow, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .allowsHitTesting(false)

                marker(label: "B", color: .orange)
                    .position(displayB)
                    .gesture(pointDragGesture(for: .pointB, in: imageRect))
            }

            marker(label: "A", color: .blue)
                .position(displayA)
                .gesture(pointDragGesture(for: .pointA, in: imageRect))
        }
    }

    private func marker(label: String, color: Color) -> some View {
        ZStack {
            Circle()
                .fill(color)
                .frame(width: 28, height: 28)
                .overlay(Circle().stroke(.white, lineWidth: 2))
                .shadow(radius: 2)
            Text(label)
                .font(.caption.bold())
                .foregroundStyle(.white)
        }
        .padding(8)
        .contentShape(Circle())
        .accessibilityLabel("测量点 \(label)")
        .accessibilityHint("可拖动微调位置")
    }

    private enum EditablePoint {
        case pointA
        case pointB
    }

    private func pointDragGesture(
        for editablePoint: EditablePoint,
        in imageRect: CGRect
    ) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("measurement-canvas"))
            .onChanged { value in
                guard let normalized = Self.normalizedImagePoint(
                    from: value.location,
                    imageRect: imageRect
                ) else { return }
                switch editablePoint {
                case .pointA:
                    model.setPointA(normalized)
                case .pointB:
                    model.setPointB(normalized)
                }
            }
    }

    private func resetZoom() {
        withAnimation(.easeOut(duration: 0.2)) {
            zoomScale = 1
            settledZoomScale = 1
            panOffset = .zero
            dragOrigin = .zero
        }
    }

    private static func lengthText(_ millimetres: Double) -> String {
        if millimetres >= 1_000 {
            return String(format: "%.3f m", millimetres / 1_000)
        }
        return String(format: "%.1f mm", millimetres)
    }

    private static func lineText(_ line: DetectedLineSegment) -> String {
        "\(lengthText(line.paperLengthMM)) · \(Int((line.confidence * 100).rounded()))%"
    }

    private static func circleText(_ circle: DetectedCircle) -> String {
        let kind = circle.isCompleteCircle ? "圆" : "圆弧"
        return String(
            format: "%@ Ø %.1f mm · %.0f%%",
            kind,
            circle.diameterMM,
            circle.confidence * 100
        )
    }

    private static func polygonText(_ polygon: DetectedPolygon) -> String {
        String(
            format: "%ld边 · 周长 %.1f mm · %.0f%%",
            polygon.points.count,
            polygon.perimeterMM,
            polygon.confidence * 100
        )
    }

    /// The exact rectangle occupied by an aspect-fit image inside a container.
    static func aspectFitRect(imageSize: CGSize, containerSize: CGSize) -> CGRect {
        guard imageSize.width > 0,
              imageSize.height > 0,
              containerSize.width > 0,
              containerSize.height > 0 else {
            return .zero
        }
        let scale = min(
            containerSize.width / imageSize.width,
            containerSize.height / imageSize.height
        )
        let fittedSize = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(
            x: (containerSize.width - fittedSize.width) / 2,
            y: (containerSize.height - fittedSize.height) / 2,
            width: fittedSize.width,
            height: fittedSize.height
        )
    }

    static func normalizedImagePoint(from location: CGPoint, imageRect: CGRect) -> CGPoint? {
        guard imageRect.width > 0,
              imageRect.height > 0,
              imageRect.contains(location) else {
            return nil
        }
        return CGPoint(
            x: min(max((location.x - imageRect.minX) / imageRect.width, 0), 1),
            y: min(max((location.y - imageRect.minY) / imageRect.height, 0), 1)
        )
    }

    static func displayPoint(for normalizedPoint: CGPoint, in imageRect: CGRect) -> CGPoint {
        CGPoint(
            x: imageRect.minX + normalizedPoint.x * imageRect.width,
            y: imageRect.minY + normalizedPoint.y * imageRect.height
        )
    }

    static func zoomedRect(
        baseRect: CGRect,
        containerSize: CGSize,
        zoomScale: CGFloat,
        offset: CGSize
    ) -> CGRect {
        let size = CGSize(
            width: baseRect.width * zoomScale,
            height: baseRect.height * zoomScale
        )
        return CGRect(
            x: (containerSize.width - size.width) / 2 + offset.width,
            y: (containerSize.height - size.height) / 2 + offset.height,
            width: size.width,
            height: size.height
        )
    }

    static func clampedOffset(
        _ offset: CGSize,
        baseRect: CGRect,
        containerSize: CGSize,
        zoomScale: CGFloat
    ) -> CGSize {
        let maxX = max(0, (baseRect.width * zoomScale - containerSize.width) / 2)
        let maxY = max(0, (baseRect.height * zoomScale - containerSize.height) / 2)
        return CGSize(
            width: min(max(offset.width, -maxX), maxX),
            height: min(max(offset.height, -maxY), maxY)
        )
    }
}
