import CoreGraphics
import XCTest
@testable import AIMeasureDemo

final class EngineeringDimensionTextParserTests: XCTestCase {
    private let parser = EngineeringDimensionTextParser()

    func testParsesDiameterRadiusToleranceFitAndUnits() throws {
        let diameter = try XCTUnwrap(parser.parse("⌀ 50 mm"))
        XCTAssertEqual(diameter.kind, .diameter)
        XCTAssertEqual(diameter.nominalValue, 50)
        XCTAssertEqual(diameter.unit, "mm")

        let radius = try XCTUnwrap(parser.parse("R12,5 ±0,1"))
        XCTAssertEqual(radius.kind, .radius)
        XCTAssertEqual(radius.nominalValue, 12.5)
        XCTAssertEqual(radius.tolerance, .init(upper: 0.1, lower: -0.1))

        let fit = try XCTUnwrap(parser.parse("20 H7"))
        XCTAssertEqual(fit.kind, .linear)
        XCTAssertEqual(fit.fit, "H7")
    }

    func testParsesAsymmetricToleranceAndThread() throws {
        let linear = try XCTUnwrap(parser.parse("25 +0.2/-0.1"))
        XCTAssertEqual(linear.tolerance, .init(upper: 0.2, lower: -0.1))

        let thread = try XCTUnwrap(parser.parse("M10×1.5-6H"))
        XCTAssertEqual(thread.kind, .thread)
        XCTAssertEqual(thread.nominalValue, 10)
        XCTAssertEqual(thread.threadPitch, 1.5)
        XCTAssertEqual(thread.fit, "6H")
    }

    func testCommonDiameterOCRCorrectionIsLowerConfidence() throws {
        let parsed = try XCTUnwrap(parser.parse("O50"))
        XCTAssertEqual(parsed.kind, .diameter)
        XCTAssertEqual(parsed.nominalValue, 50)
        XCTAssertLessThan(parsed.confidence, 0.8)
    }

    func testParsesQuantityLeadingDecimalAndInchTolerance() throws {
        let parsed = try XCTUnwrap(parser.parse("4X Ø.250 +.003/-.000"))
        XCTAssertEqual(parsed.kind, .diameter)
        XCTAssertEqual(parsed.quantity, 4)
        XCTAssertEqual(parsed.nominalValue, 0.25, accuracy: 0.000_001)
        XCTAssertEqual(
            parsed.tolerance,
            EngineeringDimensionTolerance(upper: 0.003, lower: 0)
        )
    }

    func testParsesInchFractionsRadiusPunctuationAndTypicalSuffix() throws {
        let linear = try XCTUnwrap(parser.parse("2 3/8\" (TYP.)"))
        XCTAssertEqual(linear.nominalValue, 2.375, accuracy: 0.000_001)
        XCTAssertEqual(linear.unit, "in")
        XCTAssertLessThan(linear.confidence, 1)

        let radius = try XCTUnwrap(parser.parse("R. 1 1/4\""))
        XCTAssertEqual(radius.kind, .radius)
        XCTAssertEqual(radius.nominalValue, 1.25, accuracy: 0.000_001)
        XCTAssertEqual(radius.unit, "in")

        let postfixRadius = try XCTUnwrap(parser.parse("10\" R (TYP.)"))
        XCTAssertEqual(postfixRadius.kind, .radius)
        XCTAssertEqual(postfixRadius.nominalValue, 10)
        XCTAssertEqual(postfixRadius.unit, "in")
    }

    func testRejectsTitlesScalesAndAmbiguousNoise() {
        XCTAssertNil(parser.parse("A4"))
        XCTAssertNil(parser.parse("NOTE"))
        XCTAssertNil(parser.parse("1:100"))
        XCTAssertNil(parser.parse("50 = 50 mm"))
        XCTAssertNil(parser.parse("12' - 6\""))
        XCTAssertNil(parser.parse("0"))
    }

    func testOrientationUsesConservativeAspectRatio() {
        XCTAssertEqual(parser.orientation(for: CGRect(x: 0, y: 0, width: 0.2, height: 0.03)), .horizontal)
        XCTAssertEqual(parser.orientation(for: CGRect(x: 0, y: 0, width: 0.03, height: 0.2)), .vertical)
        XCTAssertEqual(parser.orientation(for: CGRect(x: 0, y: 0, width: 0.05, height: 0.05)), .unknown)
    }
}
