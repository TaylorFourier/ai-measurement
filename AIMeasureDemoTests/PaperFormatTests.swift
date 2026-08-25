import CoreGraphics
import XCTest
@testable import AIMeasureDemo

final class PaperFormatTests: XCTestCase {
    func testCatalogCoversCommonEngineeringAndPrintFamilies() {
        XCTAssertGreaterThanOrEqual(PaperFormat.all.count, 65)
        XCTAssertTrue(PaperFormat.all.contains { $0.name == "A0" })
        XCTAssertTrue(PaperFormat.all.contains { $0.name == "A4" })
        XCTAssertTrue(PaperFormat.all.contains { $0.name == "ANSI E" })
        XCTAssertTrue(PaperFormat.all.contains { $0.name == "Arch E1" })
        XCTAssertTrue(PaperFormat.all.contains { $0.name == "SRA3" })
        XCTAssertTrue(PaperFormat.all.contains(where: \.isCustom))
    }

    func testDefaultA4IsAnExactPickerOption() {
        XCTAssertTrue(PaperFormat.all.contains(PaperFormat.a4))
    }

    func testOrientationReturnsExpectedDimensions() {
        let a4 = CGSize(width: PaperFormat.a4.widthMM, height: PaperFormat.a4.heightMM)
        XCTAssertEqual(
            PaperOrientation.portrait.apply(to: a4),
            CGSize(width: 210, height: 297)
        )
        XCTAssertEqual(
            PaperOrientation.landscape.apply(to: a4),
            CGSize(width: 297, height: 210)
        )
    }
}
