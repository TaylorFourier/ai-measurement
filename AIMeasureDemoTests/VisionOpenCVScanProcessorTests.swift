import UIKit
import XCTest
@testable import AIMeasureDemo

final class VisionOpenCVScanProcessorTests: XCTestCase {
    func testOpenCVBridgeProducesAllThreeScanStyles() throws {
        let image = Self.makeRectifiedDocument(size: CGSize(width: 420, height: 594))

        for style in [
            OpenCVDocumentScanStyle.color,
            .grayscale,
            .blackAndWhite
        ] {
            let output = try OpenCVDocumentScanner.scanImage(image, style: style)
            let cgImage = try XCTUnwrap(output.cgImage)
            XCTAssertEqual(cgImage.width, 420)
            XCTAssertEqual(cgImage.height, 594)
        }

        XCTAssertEqual(OpenCVDocumentScanner.version(), "4.10.0")
    }

    func testFullPipelineReturnsExactA4AspectAndSeparateStages() async throws {
        let scene = Self.makePhotographedDocument()
        let result = try await VisionOpenCVScanProcessor().process(scene, mode: .blackAndWhite)
        let rectified = try XCTUnwrap(result.rectifiedImage.cgImage)
        let scanned = try XCTUnwrap(result.scannedImage.cgImage)

        XCTAssertEqual(
            CGFloat(rectified.width) / CGFloat(rectified.height),
            210.0 / 297.0,
            accuracy: 0.003
        )
        XCTAssertEqual(rectified.width, scanned.width)
        XCTAssertEqual(rectified.height, scanned.height)
        XCTAssertGreaterThan(result.pageConfidence, 0.3)
        XCTAssertGreaterThan(result.totalProcessingDuration, 0)
    }

    private static func makeRectifiedDocument(size: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor(white: 0.88, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))

            let graphics = context.cgContext
            graphics.setStrokeColor(UIColor.black.cgColor)
            graphics.setLineWidth(3)
            graphics.stroke(CGRect(x: 18, y: 18, width: size.width - 36, height: size.height - 36))
            graphics.move(to: CGPoint(x: 70, y: 210))
            graphics.addLine(to: CGPoint(x: size.width - 70, y: 210))
            graphics.strokePath()
        }
    }

    private static func makePhotographedDocument() -> UIImage {
        let size = CGSize(width: 700, height: 950)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor(white: 0.12, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))

            let page = UIBezierPath()
            page.move(to: CGPoint(x: 125, y: 80))
            page.addLine(to: CGPoint(x: 590, y: 105))
            page.addLine(to: CGPoint(x: 615, y: 850))
            page.addLine(to: CGPoint(x: 95, y: 825))
            page.close()
            UIColor(white: 0.92, alpha: 1).setFill()
            page.fill()
            UIColor.black.setStroke()
            page.lineWidth = 6
            page.stroke()

            let graphics = context.cgContext
            graphics.setStrokeColor(UIColor.black.cgColor)
            graphics.setLineWidth(4)
            graphics.move(to: CGPoint(x: 190, y: 420))
            graphics.addLine(to: CGPoint(x: 535, y: 430))
            graphics.strokePath()
        }
    }
}
