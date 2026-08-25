import CoreML
import UIKit
import XCTest
@testable import AIMeasureDemo

final class DocResModelTests: XCTestCase {
    func testDocResModelInterfacesAreBundled() throws {
        let docRes = try loadModel(named: "DocRes")
        let docResInput = try XCTUnwrap(
            docRes.modelDescription.inputDescriptionsByName["input"]?.multiArrayConstraint
        )
        XCTAssertEqual(docResInput.shape.map(\.intValue), [1, 6, 256, 256])
        XCTAssertNotNil(docRes.modelDescription.outputDescriptionsByName["output"])

        let mbd = try loadModel(named: "DocResMBD")
        let mbdInput = try XCTUnwrap(
            mbd.modelDescription.inputDescriptionsByName["input"]?.multiArrayConstraint
        )
        XCTAssertEqual(mbdInput.shape.map(\.intValue), [1, 3, 448, 448])
        let mask = try XCTUnwrap(
            mbd.modelDescription.outputDescriptionsByName["mask"]?.multiArrayConstraint
        )
        XCTAssertEqual(mask.shape.map(\.intValue), [1, 1, 448, 448])
    }

    func testDocumentScanPipelineProducesSelectedPaperAspect() async throws {
        let fixtureURL = try XCTUnwrap(
            Bundle(for: Self.self).url(
                forResource: "IMG_2814_corrected",
                withExtension: "jpg"
            )
        )
        let page = try XCTUnwrap(UIImage(contentsOfFile: fixtureURL.path))
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 700, height: 950))
        let photograph = renderer.image { context in
            UIColor(white: 0.18, alpha: 1).setFill()
            context.cgContext.fill(CGRect(x: 0, y: 0, width: 700, height: 950))
            page.draw(in: CGRect(x: 75, y: 75, width: 550, height: 778))
        }

        let result = try await DocumentScanProcessor().process(
            photograph,
            paperSizeMM: CGSize(width: 210, height: 297)
        )
        let aspect = result.scannedImage.size.width / result.scannedImage.size.height
        XCTAssertEqual(aspect, 210 / 297, accuracy: 0.01)
        XCTAssertTrue(result.usedRestoration)
    }

    private func loadModel(named name: String) throws -> MLModel {
        let bundles = [Bundle.main, Bundle(for: DocResEngine.self)] + Bundle.allBundles
        let url = try XCTUnwrap(
            bundles.lazy.compactMap {
                $0.url(forResource: name, withExtension: "mlmodelc")
            }.first,
            "Missing compiled \(name) model"
        )
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        return try MLModel(contentsOf: url, configuration: configuration)
    }
}
