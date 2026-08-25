import CoreGraphics
import XCTest
@testable import AIMeasureDemo

final class MeasurementCanvasTests: XCTestCase {
    func testAspectFitKeepsA4RatioAndCentersImage() {
        let rect = MeasurementCanvas.aspectFitRect(
            imageSize: CGSize(width: 210, height: 297),
            containerSize: CGSize(width: 300, height: 300)
        )

        XCTAssertEqual(rect.height, 300, accuracy: 0.000_001)
        XCTAssertEqual(rect.width, 300 * 210 / 297, accuracy: 0.000_001)
        XCTAssertEqual(rect.midX, 150, accuracy: 0.000_001)
        XCTAssertEqual(rect.midY, 150, accuracy: 0.000_001)
    }

    func testTapMappingRejectsLetterboxAndMapsImageCenter() {
        let imageRect = CGRect(x: 50, y: 20, width: 200, height: 280)

        XCTAssertNil(
            MeasurementCanvas.normalizedImagePoint(
                from: CGPoint(x: 20, y: 100),
                imageRect: imageRect
            )
        )
        XCTAssertEqual(
            MeasurementCanvas.normalizedImagePoint(
                from: CGPoint(x: 150, y: 160),
                imageRect: imageRect
            ),
            CGPoint(x: 0.5, y: 0.5)
        )
    }

    func testDisplayPointIsInverseOfNormalizedMapping() {
        let imageRect = CGRect(x: 20, y: 40, width: 250, height: 500)
        let normalized = CGPoint(x: 0.2, y: 0.75)
        let displayed = MeasurementCanvas.displayPoint(for: normalized, in: imageRect)

        XCTAssertEqual(
            MeasurementCanvas.normalizedImagePoint(from: displayed, imageRect: imageRect),
            normalized
        )
    }

    func testZoomedRectAndPanClamping() {
        let base = CGRect(x: 50, y: 0, width: 200, height: 300)
        let zoomed = MeasurementCanvas.zoomedRect(
            baseRect: base,
            containerSize: CGSize(width: 300, height: 300),
            zoomScale: 2,
            offset: CGSize(width: 300, height: -500)
        )
        XCTAssertEqual(zoomed.size, CGSize(width: 400, height: 600))

        let clamped = MeasurementCanvas.clampedOffset(
            CGSize(width: 300, height: -500),
            baseRect: base,
            containerSize: CGSize(width: 300, height: 300),
            zoomScale: 2
        )
        XCTAssertEqual(clamped, CGSize(width: 50, height: -150))
    }
}
