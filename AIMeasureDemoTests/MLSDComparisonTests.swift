import UIKit
import XCTest
@testable import AIMeasureDemo

/// Fixed-image A/B regression for the straight-line proposal backend.
///
/// Run with `AIM_IMAGE_2814`, `AIM_IMAGE_2807` and `AIM_COMPARISON_OUTPUT`
/// environment variables. The test deliberately exercises the complete production
/// post-processing path; only the straight-line candidate backend changes.
final class MLSDComparisonTests: XCTestCase {
    private struct TargetLine {
        let name: String
        let startMM: CGPoint
        let endMM: CGPoint

        var lengthMM: Double {
            hypot(Double(endMM.x - startMM.x), Double(endMM.y - startMM.y))
        }
    }

    private struct TargetMetric {
        let name: String
        let expectedLengthMM: Double
        let detectedLengthMM: Double?
        let coverage: Double
        let supportingSegmentCount: Int
    }

    private struct BackendReport {
        let name: String
        let result: DrawingLineDetector.DetectionResult
        let targets: [TargetMetric]

        var longLineCompleteness: Double {
            guard !targets.isEmpty else { return 0 }
            return targets.map(\.coverage).reduce(0, +) / Double(targets.count)
        }

        var completeTargetCount: Int {
            targets.filter { $0.coverage >= 0.88 }.count
        }
    }

    private let paperSizeMM = CGSize(width: 210, height: 297)
    // Target geometry is drawn inside the PDF's printed 8 mm frame. The captured
    // regression images retain a small margin around that frame, recorded per sample.
    private let printedFrameInsetMM: CGFloat = 8
    private let targetLines = [
        TargetLine(name: "AB", startMM: CGPoint(x: 30, y: 62), endMM: CGPoint(x: 180, y: 62)),
        TargetLine(name: "CD", startMM: CGPoint(x: 45, y: 112), endMM: CGPoint(x: 145, y: 112)),
        TargetLine(name: "EF", startMM: CGPoint(x: 50, y: 166), endMM: CGPoint(x: 170, y: 256))
    ]

    func testGenerateFixedImageSideBySideComparison() throws {
        let environment = ProcessInfo.processInfo.environment
        let image2814URL = try inputURL(
            environmentKey: "AIM_IMAGE_2814",
            resource: "IMG_2814_corrected",
            extension: "jpg"
        )
        let image2807URL = try inputURL(
            environmentKey: "AIM_IMAGE_2807",
            resource: "IMG_2807",
            extension: "PNG"
        )
        let outputPath = environment["AIM_COMPARISON_OUTPUT"]
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.path
            ?? NSTemporaryDirectory()
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: outputPath),
            withIntermediateDirectories: true
        )

        let image2814 = try loadImage(at: image2814URL)
        let screenshot2807 = try loadImage(at: image2807URL)
        let image2807 = try cropIMG2807Paper(from: screenshot2807)

        let samples: [(name: String, image: UIImage, note: String, frame: CGRect)] = [
            (
                "IMG_2814",
                image2814,
                "矫正后的干净实拍图",
                CGRect(x: 0.018, y: 0.017, width: 0.958, height: 0.967)
            ),
            (
                "IMG_2807",
                image2807,
                "旧版截图裁纸区域；包含蓝色旧标注，属于污染样本",
                CGRect(x: 0.041, y: 0.018, width: 0.919, height: 0.932)
            )
        ]

        var markdown = "# M-LSD Tiny 直线候选 A/B 对比\n\n"
        markdown += "完整率按 PDF 中 AB=150 mm、CD=100 mm、EF=150 mm 的纸面位置和方向计算。\n\n"

        for sample in samples {
            let legacy = try runBackend(
                .legacyRaster,
                on: sample.image,
                name: "旧算法",
                truthFrame: sample.frame
            )
            let mlsd = try runBackend(
                .mlsdTiny,
                on: sample.image,
                name: "M-LSD Tiny",
                truthFrame: sample.frame
            )
            let legacyPanel = renderOverlay(
                image: sample.image,
                report: legacy,
                color: .systemOrange,
                truthFrame: sample.frame
            )
            let mlsdPanel = renderOverlay(
                image: sample.image,
                report: mlsd,
                color: .systemCyan,
                truthFrame: sample.frame
            )
            let comparison = renderSideBySide(left: legacyPanel, right: mlsdPanel)
            let fileName = "\(sample.name)_legacy_vs_mlsd.png"
            let outputURL = URL(fileURLWithPath: outputPath).appendingPathComponent(fileName)
            try XCTUnwrap(comparison.pngData()).write(to: outputURL, options: .atomic)

            let attachment = XCTAttachment(image: comparison)
            attachment.name = "\(sample.name)：旧算法 vs M-LSD Tiny"
            attachment.lifetime = .keepAlways
            add(attachment)

            markdown += markdownSection(sample: sample, legacy: legacy, mlsd: mlsd, fileName: fileName)
            printReport(sample: sample.name, legacy: legacy, mlsd: mlsd, outputURL: outputURL)
        }

        let reportURL = URL(fileURLWithPath: outputPath).appendingPathComponent("comparison.md")
        try markdown.write(to: reportURL, atomically: true, encoding: .utf8)
        print("A/B comparison report: \(reportURL.path)")
    }

    private func runBackend(
        _ backend: DrawingLineDetector.StraightLineBackend,
        on image: UIImage,
        name: String,
        truthFrame: CGRect
    ) throws -> BackendReport {
        var configuration = DrawingLineDetector.Configuration.default
        configuration.straightLineBackend = backend
        let result = try DrawingLineDetector(configuration: configuration).process(
            image,
            paperSizeMM: paperSizeMM
        )
        return BackendReport(
            name: name,
            result: result,
            targets: targetLines.map { metric(for: $0, in: result.lines, truthFrame: truthFrame) }
        )
    }

    private func metric(
        for target: TargetLine,
        in detected: [DetectedLineSegment],
        truthFrame: CGRect
    ) -> TargetMetric {
        let transformedStart = detectorPoint(fromPDFPoint: target.startMM, truthFrame: truthFrame)
        let transformedEnd = detectorPoint(fromPDFPoint: target.endMM, truthFrame: truthFrame)
        let targetDX = Double(transformedEnd.x - transformedStart.x)
        let targetDY = Double(transformedEnd.y - transformedStart.y)
        let targetLength = hypot(targetDX, targetDY)
        let unitX = targetDX / targetLength
        let unitY = targetDY / targetLength
        let normalX = -unitY
        let normalY = unitX

        struct Match {
            let line: DetectedLineSegment
            let lower: Double
            let upper: Double
            let coverage: Double
        }

        let matches: [Match] = detected.compactMap { line in
            let start = CGPoint(
                x: line.start.x * paperSizeMM.width,
                y: line.start.y * paperSizeMM.height
            )
            let end = CGPoint(
                x: line.end.x * paperSizeMM.width,
                y: line.end.y * paperSizeMM.height
            )
            let lineDX = Double(end.x - start.x)
            let lineDY = Double(end.y - start.y)
            let lineLength = hypot(lineDX, lineDY)
            guard lineLength > 0 else { return nil }
            let parallel = abs((lineDX / lineLength) * unitX + (lineDY / lineLength) * unitY)
            guard parallel >= cos(8 * .pi / 180) else { return nil }

            func perpendicularDistance(_ point: CGPoint) -> Double {
                abs(
                    Double(point.x - transformedStart.x) * normalX
                        + Double(point.y - transformedStart.y) * normalY
                )
            }
            guard min(perpendicularDistance(start), perpendicularDistance(end)) <= 5.5,
                  max(perpendicularDistance(start), perpendicularDistance(end)) <= 8 else {
                return nil
            }

            func projection(_ point: CGPoint) -> Double {
                Double(point.x - transformedStart.x) * unitX
                    + Double(point.y - transformedStart.y) * unitY
            }
            let projected = [projection(start), projection(end)].sorted()
            let lower = max(0, projected[0])
            let upper = min(targetLength, projected[1])
            guard upper > lower else { return nil }
            return Match(
                line: line,
                lower: lower,
                upper: upper,
                coverage: (upper - lower) / targetLength
            )
        }

        let best = matches.max { $0.coverage < $1.coverage }
        return TargetMetric(
            name: target.name,
            expectedLengthMM: target.lengthMM,
            detectedLengthMM: best?.line.paperLengthMM,
            coverage: best?.coverage ?? 0,
            supportingSegmentCount: matches.count
        )
    }

    private func inputURL(
        environmentKey: String,
        resource: String,
        extension fileExtension: String
    ) throws -> URL {
        if let path = ProcessInfo.processInfo.environment[environmentKey] {
            return URL(fileURLWithPath: path)
        }
        let bundle = Bundle(for: Self.self)
        return try XCTUnwrap(
            bundle.url(forResource: resource, withExtension: fileExtension, subdirectory: "Fixtures")
                ?? bundle.url(forResource: resource, withExtension: fileExtension),
            "测试包中缺少 \(resource).\(fileExtension)。"
        )
    }

    private func loadImage(at url: URL) throws -> UIImage {
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(UIImage(data: data), "无法读取图像：\(url.path)")
    }

    /// IMG_2807 is an app screenshot. This fixed crop isolates the displayed A4 page
    /// while retaining the old cyan annotations so the report clearly labels it as a
    /// contaminated, visual-only comparison sample.
    private func cropIMG2807Paper(from screenshot: UIImage) throws -> UIImage {
        guard let cgImage = screenshot.cgImage else {
            throw DrawingLineDetector.DetectionError.imageCannotBeDecoded
        }
        let width = CGFloat(cgImage.width)
        let height = CGFloat(cgImage.height)
        let crop = CGRect(
            x: width * 0.046,
            y: height * 0.143,
            width: width * 0.907,
            height: height * 0.602
        ).integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        let cropped = try XCTUnwrap(cgImage.cropping(to: crop), "IMG_2807 页面裁剪失败。")
        return UIImage(cgImage: cropped, scale: 1, orientation: .up)
    }

    private func renderOverlay(
        image: UIImage,
        report: BackendReport,
        color: UIColor,
        truthFrame: CGRect
    ) -> UIImage {
        let headerHeight: CGFloat = 92
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(
            size: CGSize(width: image.size.width, height: image.size.height + headerHeight),
            format: format
        ).image { renderer in
            UIColor.black.setFill()
            renderer.fill(CGRect(x: 0, y: 0, width: image.size.width, height: headerHeight))
            image.draw(at: CGPoint(x: 0, y: headerHeight))

            let title = String(
                format: "%@  完整率 %.0f%%（%d/3）  %d 条  %.2f 秒",
                report.name,
                report.longLineCompleteness * 100,
                report.completeTargetCount,
                report.result.lines.count,
                report.result.processingDuration
            )
            title.draw(
                at: CGPoint(x: 20, y: 25),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: 30, weight: .bold),
                    .foregroundColor: UIColor.white
                ]
            )

            let context = renderer.cgContext
            context.saveGState()
            context.translateBy(x: 0, y: headerHeight)
            context.setLineCap(.round)

            context.setStrokeColor(UIColor.systemGreen.cgColor)
            context.setLineWidth(3)
            context.setLineDash(phase: 0, lengths: [12, 8])
            for target in targetLines {
                context.move(
                    to: imagePoint(
                        fromPDFPoint: target.startMM,
                        imageSize: image.size,
                        truthFrame: truthFrame
                    )
                )
                context.addLine(
                    to: imagePoint(
                        fromPDFPoint: target.endMM,
                        imageSize: image.size,
                        truthFrame: truthFrame
                    )
                )
                context.strokePath()
            }
            context.setLineDash(phase: 0, lengths: [])

            context.setStrokeColor(color.withAlphaComponent(0.9).cgColor)
            context.setLineWidth(4)
            for line in report.result.lines {
                let start = CGPoint(x: line.start.x * image.size.width, y: line.start.y * image.size.height)
                let end = CGPoint(x: line.end.x * image.size.width, y: line.end.y * image.size.height)
                context.move(to: start)
                context.addLine(to: end)
                context.strokePath()
            }
            context.restoreGState()
        }
    }

    private func detectorPoint(fromPDFPoint point: CGPoint, truthFrame: CGRect) -> CGPoint {
        let frameWidth = paperSizeMM.width - printedFrameInsetMM * 2
        let frameHeight = paperSizeMM.height - printedFrameInsetMM * 2
        return CGPoint(
            x: (
                truthFrame.minX
                    + (point.x - printedFrameInsetMM) / frameWidth * truthFrame.width
            ) * paperSizeMM.width,
            y: (
                truthFrame.minY
                    + (point.y - printedFrameInsetMM) / frameHeight * truthFrame.height
            ) * paperSizeMM.height
        )
    }

    private func imagePoint(
        fromPDFPoint point: CGPoint,
        imageSize: CGSize,
        truthFrame: CGRect
    ) -> CGPoint {
        let detectorPoint = detectorPoint(fromPDFPoint: point, truthFrame: truthFrame)
        return CGPoint(
            x: detectorPoint.x / paperSizeMM.width * imageSize.width,
            y: detectorPoint.y / paperSizeMM.height * imageSize.height
        )
    }

    private func renderSideBySide(left: UIImage, right: UIImage) -> UIImage {
        let height = max(left.size.height, right.size.height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(
            size: CGSize(width: left.size.width + right.size.width, height: height),
            format: format
        ).image { _ in
            UIColor.black.setFill()
            UIRectFill(CGRect(x: 0, y: 0, width: left.size.width + right.size.width, height: height))
            left.draw(at: .zero)
            right.draw(at: CGPoint(x: left.size.width, y: 0))
        }
    }

    private func markdownSection(
        sample: (name: String, image: UIImage, note: String, frame: CGRect),
        legacy: BackendReport,
        mlsd: BackendReport,
        fileName: String
    ) -> String {
        var text = "## \(sample.name)\n\n\(sample.note)\n\n"
        text += "| 后端 | 主线平均完整率 | 完整主线 | 输出直线 | 耗时 |\n"
        text += "|---|---:|---:|---:|---:|\n"
        for report in [legacy, mlsd] {
            text += String(
                format: "| %@ | %.1f%% | %d/3 | %d | %.2f s |\n",
                report.name,
                report.longLineCompleteness * 100,
                report.completeTargetCount,
                report.result.lines.count,
                report.result.processingDuration
            )
        }
        text += "\n| 主线 | 旧算法完整率 / 长度 | M-LSD 完整率 / 长度 |\n"
        text += "|---|---:|---:|\n"
        for index in targetLines.indices {
            let oldMetric = legacy.targets[index]
            let newMetric = mlsd.targets[index]
            let oldLength = oldMetric.detectedLengthMM.map { String(format: "%.1f mm", $0) } ?? "未检出"
            let newLength = newMetric.detectedLengthMM.map { String(format: "%.1f mm", $0) } ?? "未检出"
            text += String(
                format: "| %@ | %.0f%% / %@ | %.0f%% / %@ |\n",
                oldMetric.name,
                oldMetric.coverage * 100,
                oldLength,
                newMetric.coverage * 100,
                newLength
            )
        }
        text += "\n并排覆盖图：`\(fileName)`（绿色虚线为 PDF 标准主线）\n\n"
        return text
    }

    private func printReport(
        sample: String,
        legacy: BackendReport,
        mlsd: BackendReport,
        outputURL: URL
    ) {
        func detail(_ report: BackendReport) -> String {
            report.targets.map { metric in
                let length = metric.detectedLengthMM.map { String(format: "%.1f", $0) } ?? "nil"
                return String(format: "%@ %.0f%%/%@mm", metric.name, metric.coverage * 100, length)
            }.joined(separator: ", ")
        }
        print(
            String(
                format: "A/B %@ | legacy %.1f%% (%@), %d lines, %.2fs | M-LSD %.1f%% (%@), %d lines, %.2fs | %@",
                sample,
                legacy.longLineCompleteness * 100,
                detail(legacy),
                legacy.result.lines.count,
                legacy.result.processingDuration,
                mlsd.longLineCompleteness * 100,
                detail(mlsd),
                mlsd.result.lines.count,
                mlsd.result.processingDuration,
                outputURL.path
            )
        )
    }
}
