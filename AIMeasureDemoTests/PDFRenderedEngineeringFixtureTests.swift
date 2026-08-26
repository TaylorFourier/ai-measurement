import CoreGraphics
import CryptoKit
import UIKit
import XCTest
@testable import AIMeasureDemo

final class PDFRenderedEngineeringFixtureTests: XCTestCase {
    func testWSDOTEndADimensionProducesTwoConfirmedArrowsAndInchValue() throws {
        let fixture = try loadFixture(named: "wsdot-c-60-10-04-end-a")
        try verifySourceImage(fixture)

        let lines = fixture.lines.map(\.detected)
        let polygons = fixture.markerPolygons.map(\.detected)
        let strokes = fixture.strokes.map(\.evidence)
        let texts = fixture.texts.map(\.annotation)
        let paperSize = fixture.paperSizeMM.cgSize
        let arrows = EngineeringDrawingArrowDetector().detect(
            lines: lines,
            polygons: polygons,
            strokes: strokes,
            paperSizeMM: paperSize
        )
        let graph = EngineeringDrawingSemanticParser().parse(
            lines: lines,
            circles: [],
            polygons: polygons,
            textAnnotations: texts,
            arrowAnnotations: arrows,
            paperSizeMM: paperSize
        )

        XCTAssertEqual(arrows.count, 2)
        XCTAssertEqual(Set(arrows.map(\.endpoint)), Set([.start, .end]))
        XCTAssertEqual(
            arrows.map(\.kind.rawValue).sorted(),
            fixture.expected.arrowKinds.sorted()
        )
        XCTAssertEqual(graph.arrowAnnotations.count, 2)
        XCTAssertEqual(
            graph.primitives.filter {
                $0.sourceID == fixture.expected.dimensionLineSourceID
                    && $0.role == .dimension
            }.count,
            1
        )
        XCTAssertEqual(
            graph.relations.filter { $0.kind == .arrowAssociation }.count,
            2
        )
        XCTAssertEqual(
            graph.relations.filter {
                guard $0.kind == .dimensionAssociation else { return false }
                if case .text(fixture.expected.textID) = $0.first { return true }
                if case .text(fixture.expected.textID) = $0.second { return true }
                return false
            }.count,
            1
        )
        XCTAssertEqual(
            Set(graph.primitives.compactMap { primitive -> Int? in
                primitive.role == .extension ? primitive.sourceID : nil
            }),
            Set(fixture.expected.extensionLineSourceIDs)
        )
        XCTAssertTrue(
            arrows.allSatisfy { $0.lineSourceID == fixture.expected.dimensionLineSourceID },
            "尺寸界线不得被误识别为箭头宿主。"
        )

        let parsed = try XCTUnwrap(
            EngineeringDimensionTextParser().parse(
                try XCTUnwrap(texts.first { $0.id == fixture.expected.textID }).text
            )
        )
        XCTAssertEqual(parsed.nominalValue, fixture.expected.nominalValue, accuracy: 0.000_001)
        XCTAssertEqual(parsed.unit, fixture.expected.unit)
    }
}

private extension PDFRenderedEngineeringFixtureTests {
    struct Fixture: Decodable {
        let fixtureVersion: Int
        let source: Source
        let paperSizeMM: SizeValue
        let lines: [LineValue]
        let markerPolygons: [PolygonValue]
        let strokes: [StrokeValue]
        let texts: [TextValue]
        let expected: Expected
    }

    struct Source: Decodable {
        let pdf: String
        let page: Int
        let renderDPI: Int
        let cropPixels: RectValue
        let image: String
        let sha256: String
        let pixelSHA256: String
        let pixelWidth: Int
        let pixelHeight: Int
    }

    struct Expected: Decodable {
        let dimensionLineSourceID: Int
        let extensionLineSourceIDs: [Int]
        let textID: String
        let nominalValue: Double
        let unit: String
        let arrowKinds: [String]
    }

    struct PointValue: Decodable {
        let x: Double
        let y: Double

        var cgPoint: CGPoint { CGPoint(x: x, y: y) }
    }

    struct SizeValue: Decodable {
        let width: Double
        let height: Double

        var cgSize: CGSize { CGSize(width: width, height: height) }
    }

    struct RectValue: Decodable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double

        var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    }

    struct LineValue: Decodable {
        let id: Int
        let start: PointValue
        let end: PointValue
        let paperLengthMM: Double
        let confidence: Double
        let supportRatio: Double
        let fitRMSErrorMM: Double

        var detected: DetectedLineSegment {
            DetectedLineSegment(
                id: id,
                start: start.cgPoint,
                end: end.cgPoint,
                paperLengthMM: paperLengthMM,
                confidence: confidence,
                supportRatio: supportRatio,
                fitRMSErrorMM: fitRMSErrorMM
            )
        }
    }

    struct PolygonValue: Decodable {
        let id: Int
        let points: [PointValue]
        let perimeterMM: Double
        let areaMM2: Double
        let confidence: Double

        var detected: DetectedPolygon {
            DetectedPolygon(
                id: id,
                points: points.map(\.cgPoint),
                perimeterMM: perimeterMM,
                areaMM2: areaMM2,
                confidence: confidence
            )
        }
    }

    struct StrokeValue: Decodable {
        let id: String
        let start: PointValue
        let end: PointValue
        let confidence: Double

        var evidence: EngineeringDrawingStrokeEvidence {
            EngineeringDrawingStrokeEvidence(
                id: id,
                start: start.cgPoint,
                end: end.cgPoint,
                confidence: confidence
            )
        }
    }

    struct TextValue: Decodable {
        let id: String
        let text: String
        let boundingBox: RectValue
        let confidence: Double

        var annotation: EngineeringDrawingTextAnnotation {
            EngineeringDrawingTextAnnotation(
                id: id,
                text: text,
                boundingBox: boundingBox.cgRect,
                confidence: confidence
            )
        }
    }

    func loadFixture(named name: String) throws -> Fixture {
        let bundle = Bundle(for: Self.self)
        let url = try XCTUnwrap(
            bundle.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/PDFRendered")
                ?? bundle.url(forResource: name, withExtension: "json")
        )
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        XCTAssertEqual(fixture.fixtureVersion, 1)
        XCTAssertEqual(fixture.source.page, 1)
        XCTAssertEqual(fixture.source.renderDPI, 180)
        XCTAssertEqual(fixture.source.cropPixels.cgRect, CGRect(x: 0, y: 300, width: 820, height: 860))
        XCTAssertEqual(fixture.source.pdf, "WSDOT-C-60.10-04.pdf")
        return fixture
    }

    func verifySourceImage(_ fixture: Fixture) throws {
        let bundle = Bundle(for: Self.self)
        let components = fixture.source.image.split(separator: ".", maxSplits: 1).map(String.init)
        let url = try XCTUnwrap(
            bundle.url(
                forResource: components.first,
                withExtension: components.count == 2 ? components[1] : nil,
                subdirectory: "Fixtures/PDFRendered"
            ) ?? bundle.url(
                forResource: components.first,
                withExtension: components.count == 2 ? components[1] : nil
            )
        )
        let data = try Data(contentsOf: url)
        XCTAssertEqual(fixture.source.sha256.count, 64, "来源文件哈希必须保留以便追溯。")
        let image = try XCTUnwrap(UIImage(data: data))
        XCTAssertEqual(image.cgImage?.width, fixture.source.pixelWidth)
        XCTAssertEqual(image.cgImage?.height, fixture.source.pixelHeight)
        let cgImage = try XCTUnwrap(image.cgImage)
        var pixels = [UInt8](
            repeating: 0,
            count: fixture.source.pixelWidth * fixture.source.pixelHeight * 4
        )
        let context = try XCTUnwrap(
            CGContext(
                data: &pixels,
                width: fixture.source.pixelWidth,
                height: fixture.source.pixelHeight,
                bitsPerComponent: 8,
                bytesPerRow: fixture.source.pixelWidth * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        context.draw(
            cgImage,
            in: CGRect(
                x: 0,
                y: 0,
                width: fixture.source.pixelWidth,
                height: fixture.source.pixelHeight
            )
        )
        let digest = SHA256.hash(data: Data(pixels))
            .map { String(format: "%02x", $0) }
            .joined()
        XCTAssertEqual(digest, fixture.source.pixelSHA256)
    }
}
