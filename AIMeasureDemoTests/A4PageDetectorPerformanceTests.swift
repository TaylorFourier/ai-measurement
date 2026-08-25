import UIKit
import XCTest
@testable import AIMeasureDemo

final class A4PageDetectorPerformanceTests: XCTestCase {
    func testLargeCameraImageUsesBoundedVisionAndOutputSizes() async throws {
        let image = Self.makeSyntheticA4Scene(size: CGSize(width: 3_000, height: 4_000))
        let detector = A4PageDetector()

        let result = try await detector.detectAndCorrect(image)

        XCTAssertLessThanOrEqual(
            max(result.detectionPixelSize.width, result.detectionPixelSize.height),
            1_600
        )
        let output = try XCTUnwrap(result.correctedImage.cgImage)
        XCTAssertLessThanOrEqual(max(output.width, output.height), 2_049)
        XCTAssertEqual(
            CGFloat(min(output.width, output.height)) / CGFloat(max(output.width, output.height)),
            210.0 / 297.0,
            accuracy: 0.002
        )
        XCTAssertGreaterThan(result.processingDuration, 0)
    }

    func testSmallInternalA4LikeRectangleIsRejectedAsPage() throws {
        let size = CGSize(width: 1_000, height: 1_400)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor(white: 0.12, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))

            let internalRectangle = CGRect(x: 360, y: 500, width: 280, height: 396)
            UIColor.white.setFill()
            context.fill(internalRectangle)
            UIColor.black.setStroke()
            let path = UIBezierPath(rect: internalRectangle)
            path.lineWidth = 5
            path.stroke()
        }

        XCTAssertThrowsError(try A4PageDetector().process(image)) { error in
            guard case A4PageDetector.DetectionError.unreliablePageBoundary = error else {
                return XCTFail("内部小矩形应被判定为不可靠页面，实际：\(error)")
            }
        }
    }

    private static func makeSyntheticA4Scene(size: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor(white: 0.12, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))

            let page = UIBezierPath()
            page.move(to: CGPoint(x: size.width * 0.20, y: size.height * 0.08))
            page.addLine(to: CGPoint(x: size.width * 0.81, y: size.height * 0.11))
            page.addLine(to: CGPoint(x: size.width * 0.87, y: size.height * 0.91))
            page.addLine(to: CGPoint(x: size.width * 0.14, y: size.height * 0.87))
            page.close()
            UIColor.white.setFill()
            page.fill()

            UIColor.black.setStroke()
            page.lineWidth = 8
            page.stroke()
        }
    }
}
