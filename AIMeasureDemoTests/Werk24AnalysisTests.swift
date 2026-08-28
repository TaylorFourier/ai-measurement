import XCTest
@testable import AIMeasureDemo

final class Werk24AnalysisTests: XCTestCase {
    func testFeatureSummaryGroupsVendorResultsWithoutMixingLocalGeometry() throws {
        let json = Data(
            """
            {
              "provider": "werk24-v2",
              "request_id": "abc",
              "duration_seconds": 2.5,
              "features": [
                {"category":"dimension","reference_id":"1","label":"Ø30 H7","confidence":0.94},
                {"category":"thread","reference_id":"2","label":"M5×0.8—6H","confidence":null}
              ],
              "metadata": [{"key":"material","label":"材料","value":"20MnCr5"}],
              "warnings": []
            }
            """.utf8
        )

        let result = try JSONDecoder().decode(Werk24Analysis.self, from: json)

        XCTAssertEqual(result.features.count, 2)
        XCTAssertEqual(result.metadata.first?.value, "20MnCr5")
        XCTAssertTrue(result.featureSummary.contains("尺寸 1"))
        XCTAssertTrue(result.featureSummary.contains("螺纹 1"))
    }

    func testUnknownFeatureCategoryRemainsForwardCompatible() throws {
        let json = Data(
            """
            {
              "provider": "werk24-v2",
              "request_id": null,
              "duration_seconds": 0,
              "features": [
                {"category":"unknown","reference_id":null,"label":"future feature","confidence":null}
              ],
              "metadata": [],
              "warnings": []
            }
            """.utf8
        )

        let result = try JSONDecoder().decode(Werk24Analysis.self, from: json)

        XCTAssertEqual(result.features.first?.category, .unknown)
    }
}
