import Foundation

/// Stable DTO owned by this app. The proxy translates Werk24's evolving V2
/// responses into this compact contract so the iOS client is not coupled to the
/// vendor SDK's complete schema.
struct Werk24Analysis: Codable, Equatable, Sendable {
    let provider: String
    let requestID: String?
    let durationSeconds: Double
    let features: [Feature]
    let metadata: [MetadataEntry]
    let warnings: [String]

    enum CodingKeys: String, CodingKey {
        case provider
        case requestID = "request_id"
        case durationSeconds = "duration_seconds"
        case features
        case metadata
        case warnings
    }

    struct Feature: Codable, Equatable, Identifiable, Sendable {
        let category: Category
        let referenceID: String?
        let label: String
        let confidence: Double?

        var id: String {
            "\(category.rawValue):\(referenceID ?? label)"
        }

        enum CodingKeys: String, CodingKey {
            case category
            case referenceID = "reference_id"
            case label
            case confidence
        }
    }

    enum Category: String, Codable, CaseIterable, Sendable {
        case dimension
        case bore
        case chamfer
        case gdt
        case radius
        case roughness
        case thread
        case unknown

        var title: String {
            switch self {
            case .dimension: "尺寸"
            case .bore: "孔"
            case .chamfer: "倒角"
            case .gdt: "形位公差"
            case .radius: "半径"
            case .roughness: "粗糙度"
            case .thread: "螺纹"
            case .unknown: "其他"
            }
        }
    }

    struct MetadataEntry: Codable, Equatable, Identifiable, Sendable {
        let key: String
        let label: String
        let value: String

        var id: String { "\(key):\(label):\(value)" }
    }

    var featureSummary: String {
        let parts = Category.allCases.compactMap { category -> String? in
            let count = features.count { $0.category == category }
            return count > 0 ? "\(category.title) \(count)" : nil
        }
        return parts.isEmpty ? "未提取到结构化特征" : parts.joined(separator: " · ")
    }
}
