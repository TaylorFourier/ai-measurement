import UIKit
import XCTest
@testable import AIMeasureDemo

final class DocumentScanProcessorTests: XCTestCase {
    func testRectifiedScanPreservesSourceResolutionAndExactPaperAspect() async throws {
        let page = Self.makeDocumentPage(size: CGSize(width: 1_400, height: 1_980))

        let result = try await DocumentScanProcessor().process(
            page,
            paperSizeMM: CGSize(width: 210, height: 297),
            source: .systemDocumentCamera
        )
        let aspect = result.scannedImage.size.width / result.scannedImage.size.height

        XCTAssertEqual(aspect, 210.0 / 297.0, accuracy: 0.001)
        XCTAssertEqual(result.scannedImage.size.height, 1_980)
        XCTAssertEqual(result.source, .systemDocumentCamera)
        XCTAssertFalse(result.rotatedToMatchPaper)
        XCTAssertLessThan(result.relativeAspectAdjustment, 0.01)
        XCTAssertTrue(result.warnings.isEmpty)
    }

    func testPortraitScanRotatesOnceForLandscapePaper() async throws {
        let page = Self.makeDocumentPage(size: CGSize(width: 900, height: 1_270))

        let result = try await DocumentScanProcessor().process(
            page,
            paperSizeMM: CGSize(width: 297, height: 210),
            source: .importedScan
        )
        let aspect = result.scannedImage.size.width / result.scannedImage.size.height

        XCTAssertEqual(aspect, 297.0 / 210.0, accuracy: 0.001)
        XCTAssertEqual(result.scannedImage.size.width, 1_270)
        XCTAssertTrue(result.rotatedToMatchPaper)
        XCTAssertTrue(result.warnings.contains { $0.contains("旋转") })
    }

    func testLargeAspectMismatchProducesPaperFormatWarning() async throws {
        let squareScan = Self.makeDocumentPage(size: CGSize(width: 1_000, height: 1_000))

        let result = try await DocumentScanProcessor().process(
            squareScan,
            paperSizeMM: CGSize(width: 210, height: 297),
            source: .systemDocumentCamera
        )

        XCTAssertTrue(result.warnings.contains { $0.contains("比例") })
        XCTAssertGreaterThan(result.relativeAspectAdjustment, 0.1)
    }

    func testImportedScanWithLargePaperMismatchIsRejected() async {
        let squareScan = Self.makeDocumentPage(size: CGSize(width: 800, height: 800))

        do {
            _ = try await DocumentScanProcessor().process(
                squareScan,
                paperSizeMM: CGSize(width: 210, height: 297),
                source: .importedScan
            )
            XCTFail("Expected mismatched imported scan to fail")
        } catch let error as DocumentScanProcessor.ProcessingError {
            guard case .importedScanPaperMismatch = error else {
                return XCTFail("Unexpected processing error: \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testMaximumLongEdgeIsACap() async throws {
        var configuration = DocumentScanProcessor.Configuration.default
        configuration.maximumOutputLongEdge = 1_024
        let page = Self.makeDocumentPage(size: CGSize(width: 1_200, height: 1_697))

        let result = try await DocumentScanProcessor(configuration: configuration).process(
            page,
            paperSizeMM: CGSize(width: 210, height: 297),
            source: .systemDocumentCamera
        )

        XCTAssertEqual(result.scannedImage.size.height, 1_024)
    }

    func testEXIFRightOrientationIsBakedBeforePaperDirectionCheck() async throws {
        let portrait = Self.makeDocumentPage(size: CGSize(width: 600, height: 900))
        let cgImage = try XCTUnwrap(portrait.cgImage)
        let exifRotated = UIImage(cgImage: cgImage, scale: 1, orientation: .right)

        let result = try await DocumentScanProcessor().process(
            exifRotated,
            paperSizeMM: CGSize(width: 297, height: 210),
            source: .systemDocumentCamera
        )

        XCTAssertGreaterThan(result.scannedImage.size.width, result.scannedImage.size.height)
        XCTAssertEqual(result.scannedImage.imageOrientation, .up)
        XCTAssertFalse(result.rotatedToMatchPaper)
    }

    func testInvalidPaperSizeFailsBeforeRendering() async {
        let page = Self.makeDocumentPage(size: CGSize(width: 400, height: 600))

        do {
            _ = try await DocumentScanProcessor().process(
                page,
                paperSizeMM: CGSize(width: 0, height: 297)
            )
            XCTFail("Expected invalid paper size to fail")
        } catch let error as DocumentScanProcessor.ProcessingError {
            guard case .invalidPaperSize = error else {
                return XCTFail("Unexpected processing error: \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    private static func makeDocumentPage(size: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))

            let graphics = context.cgContext
            graphics.setStrokeColor(UIColor.black.cgColor)
            graphics.setLineWidth(2)
            graphics.stroke(CGRect(x: 10, y: 10, width: size.width - 20, height: size.height - 20))
            graphics.move(to: CGPoint(x: size.width * 0.15, y: size.height * 0.5))
            graphics.addLine(to: CGPoint(x: size.width * 0.85, y: size.height * 0.5))
            graphics.strokePath()
        }
    }
}
