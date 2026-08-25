import UIKit
import XCTest
@testable import AIMeasureDemo

final class DocumentScanProcessorTests: XCTestCase {
    func testProductionPipelineProducesSelectedPaperAspectWithOpenCV() async throws {
        let page = Self.makeDocumentPage()
        let photograph = UIGraphicsImageRenderer(size: CGSize(width: 700, height: 950)).image { context in
            UIColor(white: 0.18, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 700, height: 950))
            page.draw(in: CGRect(x: 75, y: 75, width: 550, height: 778))
        }

        let result = try await DocumentScanProcessor().process(
            photograph,
            paperSizeMM: CGSize(width: 210, height: 297)
        )
        let aspect = result.scannedImage.size.width / result.scannedImage.size.height

        XCTAssertEqual(aspect, 210.0 / 297.0, accuracy: 0.01)
        XCTAssertTrue(result.usedOpenCVEnhancement)
        XCTAssertGreaterThan(result.pageConfidence, 0.3)
        XCTAssertGreaterThanOrEqual(result.openCVProcessingDuration, 0)
    }

    private static func makeDocumentPage() -> UIImage {
        let size = CGSize(width: 550, height: 778)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor(white: 0.92, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor.black.setStroke()
            let frame = UIBezierPath(rect: CGRect(x: 8, y: 8, width: size.width - 16, height: size.height - 16))
            frame.lineWidth = 5
            frame.stroke()

            let graphics = context.cgContext
            graphics.setStrokeColor(UIColor.black.cgColor)
            graphics.setLineWidth(4)
            graphics.move(to: CGPoint(x: 90, y: 300))
            graphics.addLine(to: CGPoint(x: 460, y: 300))
            graphics.strokePath()
        }
    }
}
