import UIKit
import XCTest
@testable import AIMeasureDemo

final class DrawingLineDetectorTests: XCTestCase {
    func testRealIMG2814MatchesA4PDFGroundTruth() throws {
        let documents = try XCTUnwrap(
            FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        )
        let sourceURL = documents.appendingPathComponent("IMG_2814.HEIC")
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw XCTSkip("真机沙盒中没有 IMG_2814.HEIC 实拍回归样本。")
        }
        let sourceData = try Data(contentsOf: sourceURL)
        let sourceImage = try XCTUnwrap(UIImage(data: sourceData))
        let paperSize = CGSize(width: 210, height: 297)

        let page = try A4PageDetector(paperSizeMM: paperSize).process(sourceImage)
        if let correctedData = page.correctedImage.jpegData(compressionQuality: 0.96) {
            try? correctedData.write(
                to: documents.appendingPathComponent("IMG_2814_corrected.jpg"),
                options: .atomic
            )
        }
        let result = try DrawingLineDetector().process(
            page.correctedImage,
            paperSizeMM: paperSize
        )
        let lengths = result.lines.map(\.paperLengthMM)
        print(
            "IMG_2814 page score=\(page.candidateScore) corners=\(page.corners) lines=\(result.lines.map { ($0.paperLengthMM, $0.start, $0.end) }) circles=\(result.circles.map { ($0.diameterMM, $0.center) })"
        )

        XCTAssertTrue(lengths.contains { abs($0 - 150) <= 4 }, "实拍图缺少 150 mm 主线：\(lengths)")
        XCTAssertTrue(lengths.contains { abs($0 - 100) <= 4 }, "实拍图缺少 100 mm 主线：\(lengths)")
        XCTAssertTrue(
            result.circles.contains { abs($0.diameterMM - 50) <= 3 },
            "实拍图缺少直径 50 mm 圆：\(result.circles.map(\.diameterMM))"
        )
        XCTAssertLessThanOrEqual(result.circles.count, 1, "实拍图不应生成多个内部假圆。")
        XCTAssertLessThanOrEqual(result.lines.count, 12, "实拍图不应被屏幕纹理产生的线段淹没。")
    }

    func testSyntheticEngineeringDrawingFindsKnownLongLineOnDeviceVision() throws {
        let imageSize = CGSize(width: 1_000, height: 1_400)
        let paperSize = CGSize(width: 210, height: 297)
        let image = UIGraphicsImageRenderer(size: imageSize).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: imageSize))

            let graphics = context.cgContext
            graphics.setStrokeColor(UIColor.black.cgColor)
            graphics.setLineWidth(4)
            graphics.stroke(CGRect(x: 160, y: 260, width: 680, height: 760))
            graphics.move(to: CGPoint(x: 200, y: 700))
            graphics.addLine(to: CGPoint(x: 800, y: 700))
            graphics.strokePath()
        }

        let result = try DrawingLineDetector().process(image, paperSizeMM: paperSize)

        XCTAssertFalse(result.lines.isEmpty)
        XCTAssertLessThan(result.processingDuration, 3)
        XCTAssertTrue(
            result.lines.contains { abs($0.paperLengthMM - 126) < 5 },
            "600/1000 × 210 mm 的水平测试线应被识别为约 126 mm。实际：\(result.lines.map(\.paperLengthMM))"
        )
    }

    func testInterruptedLineIsMergedAndPageFrameIsSuppressed() throws {
        let imageSize = CGSize(width: 1_000, height: 1_400)
        let paperSize = CGSize(width: 210, height: 297)
        let image = UIGraphicsImageRenderer(size: imageSize).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: imageSize))

            let graphics = context.cgContext
            graphics.setStrokeColor(UIColor.black.cgColor)
            graphics.setLineWidth(4)
            graphics.stroke(CGRect(x: 20, y: 20, width: 960, height: 1_360))
            graphics.move(to: CGPoint(x: 150, y: 500))
            graphics.addLine(to: CGPoint(x: 450, y: 500))
            graphics.move(to: CGPoint(x: 530, y: 500))
            graphics.addLine(to: CGPoint(x: 850, y: 500))
            graphics.strokePath()
        }

        let result = try DrawingLineDetector().process(image, paperSizeMM: paperSize)

        XCTAssertTrue(
            result.lines.contains { abs($0.paperLengthMM - 147) < 5 },
            "被文字遮断的 147 mm 共线线段应恢复为一条。实际：\(result.lines.map(\.paperLengthMM))"
        )
        XCTAssertFalse(
            result.lines.contains { $0.paperLengthMM > 190 },
            "靠近纸边的页面外框不应被当作尺寸线。实际：\(result.lines.map(\.paperLengthMM))"
        )
    }

    func testCircleIsReportedOnceInsteadOfAsManyShortChords() throws {
        let imageSize = CGSize(width: 1_000, height: 1_400)
        let paperSize = CGSize(width: 210, height: 297)
        let image = UIGraphicsImageRenderer(size: imageSize).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: imageSize))

            let graphics = context.cgContext
            graphics.setStrokeColor(UIColor.black.cgColor)
            graphics.setLineWidth(5)
            graphics.strokeEllipse(in: CGRect(x: 380, y: 580, width: 240, height: 240))
        }

        let result = try DrawingLineDetector().process(image, paperSizeMM: paperSize)

        XCTAssertEqual(result.circles.count, 1)
        XCTAssertEqual(result.circles[0].diameterMM, 50.5, accuracy: 3)
        XCTAssertLessThanOrEqual(result.lines.count, 1)
    }

    func testA4TargetLikeDrawingRecoversKnownPrimitivesWithoutLabelExplosion() throws {
        let paperSize = CGSize(width: 210, height: 297)
        let imageSize = CGSize(width: 1_000, height: 1_414)
        let pixelsPerMM = imageSize.width / paperSize.width
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: x * pixelsPerMM, y: y * pixelsPerMM)
        }

        let image = UIGraphicsImageRenderer(size: imageSize).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: imageSize))
            let graphics = context.cgContext
            graphics.setStrokeColor(UIColor.black.cgColor)
            graphics.setLineWidth(3)

            // A page frame, two intentionally interrupted horizontal dimensions,
            // a 150 mm diagonal, and a 50 mm circle mirror the supplied A4 target.
            graphics.stroke(
                CGRect(
                    x: 4 * pixelsPerMM,
                    y: 4 * pixelsPerMM,
                    width: 202 * pixelsPerMM,
                    height: 289 * pixelsPerMM
                )
            )
            graphics.move(to: point(30, 62))
            graphics.addLine(to: point(96, 62))
            graphics.move(to: point(112, 62))
            graphics.addLine(to: point(180, 62))
            graphics.move(to: point(55, 112))
            graphics.addLine(to: point(98, 112))
            graphics.move(to: point(110, 112))
            graphics.addLine(to: point(155, 112))
            graphics.move(to: point(40, 175))
            graphics.addLine(to: point(160, 265))
            graphics.strokePath()

            graphics.strokeEllipse(
                in: CGRect(
                    x: 80 * pixelsPerMM,
                    y: 185 * pixelsPerMM,
                    width: 50 * pixelsPerMM,
                    height: 50 * pixelsPerMM
                )
            )
        }

        let result = try DrawingLineDetector().process(image, paperSizeMM: paperSize)
        let lengths = result.lines.map(\.paperLengthMM)

        XCTAssertTrue(lengths.contains { abs($0 - 150) < 5 }, "缺少 150 mm 水平线：\(lengths)")
        XCTAssertTrue(lengths.contains { abs($0 - 100) < 5 }, "缺少 100 mm 水平线：\(lengths)")
        XCTAssertTrue(lengths.contains { abs($0 - 150) < 7 }, "缺少 150 mm 斜线：\(lengths)")
        XCTAssertTrue(result.circles.contains { abs($0.diameterMM - 50) < 3 })
        XCTAssertEqual(result.circles.count, 1, "一个完整圆不应再派生出多个内部假圆：\(result.circles)")
        XCTAssertLessThan(result.lines.count, 15, "不应再次产生大量短弦/边框标签：\(lengths)")
    }

    func testOCRTextIsMaskedWithoutRemovingRealDimensionLine() throws {
        let imageSize = CGSize(width: 1_000, height: 1_400)
        let paperSize = CGSize(width: 210, height: 297)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: imageSize, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: imageSize))
            let title = "AI MEASURE DEMO"
            title.draw(
                at: CGPoint(x: 80, y: 70),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: 42, weight: .bold),
                    .foregroundColor: UIColor.black
                ]
            )

            let graphics = context.cgContext
            graphics.setStrokeColor(UIColor.black.cgColor)
            graphics.setLineWidth(4)
            graphics.move(to: CGPoint(x: 170, y: 520))
            graphics.addLine(to: CGPoint(x: 830, y: 520))
            graphics.strokePath()
        }

        let result = try DrawingLineDetector().process(image, paperSizeMM: paperSize)

        XCTAssertGreaterThan(result.ignoredTextRegionCount, 0)
        XCTAssertTrue(
            result.lines.contains { abs($0.paperLengthMM - 138.6) < 5 },
            "缺少应保留的 138.6 mm 尺寸线：\(result.lines)"
        )
        XCTAssertFalse(
            result.lines.contains { line in
                line.start.y < 0.12 && line.end.y < 0.12
            },
            "标题中的字母笔画不应作为测量线：\(result.lines)"
        )
    }

    func testSmallArrowheadsReachSemanticGraphThroughProductionPipeline() throws {
        let imageSize = CGSize(width: 1_000, height: 1_400)
        let paperSize = CGSize(width: 210, height: 297)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: imageSize, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: imageSize))
            let graphics = context.cgContext
            graphics.setStrokeColor(UIColor.black.cgColor)
            graphics.setFillColor(UIColor.black.cgColor)
            graphics.setLineWidth(3)
            graphics.move(to: CGPoint(x: 200, y: 700))
            graphics.addLine(to: CGPoint(x: 800, y: 700))
            graphics.strokePath()

            graphics.move(to: CGPoint(x: 200, y: 700))
            graphics.addLine(to: CGPoint(x: 225, y: 688))
            graphics.addLine(to: CGPoint(x: 225, y: 712))
            graphics.closePath()
            graphics.fillPath()
            graphics.move(to: CGPoint(x: 800, y: 700))
            graphics.addLine(to: CGPoint(x: 775, y: 688))
            graphics.addLine(to: CGPoint(x: 775, y: 712))
            graphics.closePath()
            graphics.fillPath()

            "50".draw(
                at: CGPoint(x: 475, y: 635),
                withAttributes: [
                    .font: UIFont.monospacedDigitSystemFont(ofSize: 40, weight: .medium),
                    .foregroundColor: UIColor.black
                ]
            )
        }

        let result = try DrawingLineDetector().process(image, paperSizeMM: paperSize)

        XCTAssertEqual(
            result.graph.arrowAnnotations.count,
            2,
            "小箭头必须绕过普通多边形尺寸阈值并进入语义图。"
                + " lines=\(result.lines) candidates=\(result.arrowCandidates)"
                + " text=\(result.graph.textAnnotations) polygons=\(result.polygons)"
        )
        XCTAssertEqual(
            result.graph.primitives.filter { $0.role == .dimension }.count,
            1
        )
        XCTAssertTrue(result.graph.relations.contains { $0.kind == .dimensionAssociation })
        XCTAssertTrue(result.graph.relations.filter { $0.kind == .arrowAssociation }.count == 2)
    }

    func testCorrectedCameraFixtureTargetsAreNotPromotedToDimensions() throws {
        let bundle = Bundle(for: Self.self)
        let url = try XCTUnwrap(
            bundle.url(
                forResource: "IMG_2814_corrected",
                withExtension: "jpg",
                subdirectory: "Fixtures"
            ) ?? bundle.url(forResource: "IMG_2814_corrected", withExtension: "jpg")
        )
        let image = try XCTUnwrap(UIImage(contentsOfFile: url.path))

        let result = try DrawingLineDetector().process(
            image,
            paperSizeMM: CGSize(width: 210, height: 297)
        )

        XCTAssertTrue(
            result.graph.arrowAnnotations.isEmpty,
            "实拍样张的十字/圆靶端点不得成为已确认箭头：\(result.graph.arrowAnnotations)"
        )
        XCTAssertTrue(
            result.graph.primitives.allSatisfy { $0.role != .dimension },
            "AB/CD/EF 标定文字与十字端点不得形成工程尺寸关系。"
        )
        XCTAssertFalse(
            result.graph.relations.contains { $0.kind == .dimensionAssociation }
        )
    }

    func testPrintedRulerIsExcludedAsOneCalibrationRegion() throws {
        let imageSize = CGSize(width: 1_000, height: 1_400)
        let paperSize = CGSize(width: 210, height: 297)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: imageSize, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: imageSize))
            let graphics = context.cgContext
            graphics.setStrokeColor(UIColor.black.cgColor)
            graphics.setLineWidth(4)

            graphics.move(to: CGPoint(x: 180, y: 500))
            graphics.addLine(to: CGPoint(x: 820, y: 500))

            graphics.move(to: CGPoint(x: 120, y: 1_200))
            graphics.addLine(to: CGPoint(x: 880, y: 1_200))
            for index in 0...20 {
                let x = CGFloat(120 + index * 38)
                graphics.move(to: CGPoint(x: x, y: 1_200))
                graphics.addLine(
                    to: CGPoint(x: x, y: index.isMultiple(of: 5) ? 1_145 : 1_170)
                )
            }
            graphics.strokePath()
        }

        let result = try DrawingLineDetector().process(image, paperSizeMM: paperSize)

        XCTAssertEqual(result.excludedScaleRulerCount, 1)
        XCTAssertTrue(result.lines.contains { abs($0.paperLengthMM - 134.4) < 5 })
        XCTAssertFalse(
            result.lines.contains { $0.start.y > 0.78 && $0.end.y > 0.78 },
            "刻度基线与短刻线不应进入普通测量结果：\(result.lines)"
        )
    }

    func testScreenMoiréDoesNotCreateMeasurementExplosion() throws {
        let imageSize = CGSize(width: 1_000, height: 1_400)
        let paperSize = CGSize(width: 210, height: 297)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: imageSize, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: imageSize))
            let graphics = context.cgContext
            graphics.setLineWidth(2)
            let stripeColors: [UIColor] = [
                UIColor(red: 0.75, green: 0.92, blue: 0.98, alpha: 0.16),
                UIColor(red: 0.96, green: 0.76, blue: 0.88, alpha: 0.14),
                UIColor(red: 0.88, green: 0.94, blue: 0.63, alpha: 0.15)
            ]
            for (stripeIndex, x) in stride(from: -1_300, through: 1_000, by: 18).enumerated() {
                graphics.setStrokeColor(stripeColors[stripeIndex % stripeColors.count].cgColor)
                graphics.move(to: CGPoint(x: x, y: 0))
                graphics.addLine(to: CGPoint(x: x + 1_300, y: 1_400))
                graphics.strokePath()
            }

            graphics.setStrokeColor(UIColor.black.cgColor)
            graphics.setLineWidth(4)
            graphics.move(to: CGPoint(x: 190, y: 700))
            graphics.addLine(to: CGPoint(x: 810, y: 700))
            graphics.strokePath()
        }

        let result = try DrawingLineDetector().process(image, paperSizeMM: paperSize)

        XCTAssertTrue(result.lines.contains { abs($0.paperLengthMM - 130.2) < 5 })
        XCTAssertLessThanOrEqual(
            result.lines.count,
            4,
            "低对比度彩色屏幕条纹不应形成大量测量目标：\(result.lines)"
        )
    }
}
