import CoreGraphics
import Foundation

struct PaperFormat: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let category: String
    let widthMM: CGFloat
    let heightMM: CGFloat

    var dimensionsText: String {
        guard widthMM > 0, heightMM > 0 else { return "自行输入宽高" }
        return "\(Int(widthMM.rounded())) × \(Int(heightMM.rounded())) mm"
    }

    var isCustom: Bool { id == Self.custom.id }

    static let a4 = PaperFormat(
        id: "a-4",
        name: "A4",
        category: "ISO A 系列",
        widthMM: 210,
        heightMM: 297
    )

    static let custom = PaperFormat(
        id: "custom",
        name: "自定义",
        category: "自定义",
        widthMM: 0,
        heightMM: 0
    )

    static let groups: [PaperFormatGroup] = {
        let isoAValues: [(Int, Int)] = [
            (841, 1189), (594, 841), (420, 594), (297, 420), (210, 297),
            (148, 210), (105, 148), (74, 105), (52, 74), (37, 52), (26, 37)
        ]
        let isoBValues: [(Int, Int)] = [
            (1000, 1414), (707, 1000), (500, 707), (353, 500), (250, 353),
            (176, 250), (125, 176), (88, 125), (62, 88), (44, 62), (31, 44)
        ]
        let isoCValues: [(Int, Int)] = [
            (917, 1297), (648, 917), (458, 648), (324, 458), (229, 324),
            (162, 229), (114, 162), (81, 114), (57, 81), (40, 57), (28, 40)
        ]
        let jisBValues: [(Int, Int)] = [
            (1030, 1456), (728, 1030), (515, 728), (364, 515), (257, 364),
            (182, 257), (128, 182), (91, 128), (64, 91), (45, 64), (32, 45)
        ]

        func numberedSeries(
            prefix: String,
            category: String,
            values: [(Int, Int)]
        ) -> PaperFormatGroup {
            PaperFormatGroup(
                name: category,
                formats: values.enumerated().map { index, value in
                    PaperFormat(
                        id: "\(prefix.lowercased())-\(index)",
                        name: "\(prefix)\(index)",
                        category: category,
                        widthMM: CGFloat(value.0),
                        heightMM: CGFloat(value.1)
                    )
                }
            )
        }

        return [
            numberedSeries(prefix: "A", category: "ISO A 系列", values: isoAValues),
            numberedSeries(prefix: "B", category: "ISO B 系列", values: isoBValues),
            numberedSeries(prefix: "C", category: "ISO C 信封", values: isoCValues),
            numberedSeries(prefix: "JIS B", category: "日本 JIS B 系列", values: jisBValues),
            PaperFormatGroup(name: "北美常用", formats: [
                PaperFormat(id: "na-letter", name: "Letter", category: "北美常用", widthMM: 215.9, heightMM: 279.4),
                PaperFormat(id: "na-legal", name: "Legal", category: "北美常用", widthMM: 215.9, heightMM: 355.6),
                PaperFormat(id: "na-junior-legal", name: "Junior Legal", category: "北美常用", widthMM: 127, heightMM: 203.2),
                PaperFormat(id: "na-executive", name: "Executive", category: "北美常用", widthMM: 184.2, heightMM: 266.7),
                PaperFormat(id: "na-tabloid", name: "Tabloid / Ledger", category: "北美常用", widthMM: 279.4, heightMM: 431.8)
            ]),
            PaperFormatGroup(name: "ANSI 工程图", formats: [
                PaperFormat(id: "ansi-a", name: "ANSI A", category: "ANSI 工程图", widthMM: 215.9, heightMM: 279.4),
                PaperFormat(id: "ansi-b", name: "ANSI B", category: "ANSI 工程图", widthMM: 279.4, heightMM: 431.8),
                PaperFormat(id: "ansi-c", name: "ANSI C", category: "ANSI 工程图", widthMM: 431.8, heightMM: 558.8),
                PaperFormat(id: "ansi-d", name: "ANSI D", category: "ANSI 工程图", widthMM: 558.8, heightMM: 863.6),
                PaperFormat(id: "ansi-e", name: "ANSI E", category: "ANSI 工程图", widthMM: 863.6, heightMM: 1117.6)
            ]),
            PaperFormatGroup(name: "建筑 Arch", formats: [
                PaperFormat(id: "arch-a", name: "Arch A", category: "建筑 Arch", widthMM: 228.6, heightMM: 304.8),
                PaperFormat(id: "arch-b", name: "Arch B", category: "建筑 Arch", widthMM: 304.8, heightMM: 457.2),
                PaperFormat(id: "arch-c", name: "Arch C", category: "建筑 Arch", widthMM: 457.2, heightMM: 609.6),
                PaperFormat(id: "arch-d", name: "Arch D", category: "建筑 Arch", widthMM: 609.6, heightMM: 914.4),
                PaperFormat(id: "arch-e", name: "Arch E", category: "建筑 Arch", widthMM: 914.4, heightMM: 1219.2),
                PaperFormat(id: "arch-e1", name: "Arch E1", category: "建筑 Arch", widthMM: 762, heightMM: 1066.8)
            ]),
            PaperFormatGroup(name: "印刷原纸", formats: [
                PaperFormat(id: "ra0", name: "RA0", category: "印刷原纸", widthMM: 860, heightMM: 1220),
                PaperFormat(id: "ra1", name: "RA1", category: "印刷原纸", widthMM: 610, heightMM: 860),
                PaperFormat(id: "ra2", name: "RA2", category: "印刷原纸", widthMM: 430, heightMM: 610),
                PaperFormat(id: "ra3", name: "RA3", category: "印刷原纸", widthMM: 305, heightMM: 430),
                PaperFormat(id: "ra4", name: "RA4", category: "印刷原纸", widthMM: 215, heightMM: 305),
                PaperFormat(id: "sra0", name: "SRA0", category: "印刷原纸", widthMM: 900, heightMM: 1280),
                PaperFormat(id: "sra1", name: "SRA1", category: "印刷原纸", widthMM: 640, heightMM: 900),
                PaperFormat(id: "sra2", name: "SRA2", category: "印刷原纸", widthMM: 450, heightMM: 640),
                PaperFormat(id: "sra3", name: "SRA3", category: "印刷原纸", widthMM: 320, heightMM: 450),
                PaperFormat(id: "sra4", name: "SRA4", category: "印刷原纸", widthMM: 225, heightMM: 320)
            ]),
            PaperFormatGroup(name: "自定义", formats: [.custom])
        ]
    }()

    static let all: [PaperFormat] = groups.flatMap(\.formats)
}

struct PaperFormatGroup: Identifiable, Hashable, Sendable {
    let name: String
    let formats: [PaperFormat]

    var id: String { name }
}

enum PaperOrientation: String, CaseIterable, Identifiable, Sendable {
    case portrait
    case landscape

    var id: Self { self }

    var title: String {
        switch self {
        case .portrait: "竖向"
        case .landscape: "横向"
        }
    }

    func apply(to size: CGSize) -> CGSize {
        let short = min(size.width, size.height)
        let long = max(size.width, size.height)
        return switch self {
        case .portrait: CGSize(width: short, height: long)
        case .landscape: CGSize(width: long, height: short)
        }
    }
}
