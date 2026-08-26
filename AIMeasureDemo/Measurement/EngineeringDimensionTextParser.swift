import CoreGraphics
import Foundation

enum EngineeringDimensionKind: String, Equatable, Sendable {
    case linear
    case diameter
    case radius
    case thread
}

enum EngineeringTextOrientation: String, Equatable, Sendable {
    case horizontal
    case vertical
    case unknown
}

struct EngineeringDimensionTolerance: Equatable, Sendable {
    let upper: Double
    let lower: Double
}

struct ParsedEngineeringDimensionText: Equatable, Sendable {
    let kind: EngineeringDimensionKind
    let nominalValue: Double
    let quantity: Int?
    let tolerance: EngineeringDimensionTolerance?
    let threadPitch: Double?
    let fit: String?
    let unit: String?
    let normalizedText: String
    let confidence: Double

    var displayText: String {
        let prefix: String
        switch kind {
        case .linear: prefix = ""
        case .diameter: prefix = "Ø"
        case .radius: prefix = "R"
        case .thread: prefix = "M"
        }
        var result = quantity.map { "\($0)X " } ?? ""
        result += prefix + Self.number(nominalValue)
        if let threadPitch {
            result += "×" + Self.number(threadPitch)
        }
        if let fit { result += " \(fit)" }
        if let tolerance {
            if abs(tolerance.upper + tolerance.lower) < 0.000_001 {
                result += " ±" + Self.number(abs(tolerance.upper))
            } else {
                result += " +\(Self.number(tolerance.upper))/\(Self.number(tolerance.lower))"
            }
        }
        if let unit { result += " \(unit)" }
        return result
    }

    private static func number(_ value: Double) -> String {
        if value.rounded() == value { return String(Int(value)) }
        return String(format: "%.4f", value)
            .replacingOccurrences(of: #"0+$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\.$"#, with: "", options: .regularExpression)
    }
}

struct EngineeringDimensionTextParser: Sendable {
    func parse(_ rawText: String) -> ParsedEngineeringDimensionText? {
        let normalized = normalize(rawText)
        guard !normalized.isEmpty,
              !normalized.contains(":"),
              !normalized.contains("=") else { return nil }

        var text = normalized
        var kind: EngineeringDimensionKind = .linear
        var confidence = 1.0
        var quantity: Int?
        if let prefix = capture(#"^(\d{1,3})\s*[X×]\s*"#, in: text),
           let value = Int(prefix.value), value > 0 {
            quantity = value
            text.removeSubrange(prefix.range)
            text = text.trimmingCharacters(in: .whitespaces)
        }
        if let first = text.first {
            switch first {
            case "Ø", "⌀", "Φ":
                kind = .diameter
                text.removeFirst()
            case "O":
                guard text.dropFirst().first.map({ $0.isNumber || $0 == "." }) == true else {
                    return nil
                }
                kind = .diameter
                confidence = 0.76
                text.removeFirst()
            case "R":
                kind = .radius
                text.removeFirst()
            case "M":
                kind = .thread
                text.removeFirst()
            default:
                break
            }
        }
        text = text.trimmingCharacters(in: .whitespaces)
        if kind == .radius, text.hasPrefix(". ") {
            text.removeFirst()
            text = text.trimmingCharacters(in: .whitespaces)
        }

        guard let parsedNominal = leadingNumber(in: text),
              parsedNominal.value > 0,
              parsedNominal.value < 1_000_000 else { return nil }
        let nominal = parsedNominal.value
        text.removeSubrange(parsedNominal.range)
        text = text.trimmingCharacters(in: .whitespaces)

        var pitch: Double?
        if kind == .thread,
           let pitchRange = text.range(
               of: #"^[×Xx]\s*((?:\d+(?:\.\d*)?)|(?:\.\d+))"#,
               options: .regularExpression
           ) {
            let pitchToken = text[pitchRange]
                .replacingOccurrences(of: "×", with: "")
                .replacingOccurrences(of: "X", with: "", options: .caseInsensitive)
                .trimmingCharacters(in: .whitespaces)
            pitch = Double(pitchToken)
            guard let pitch, pitch > 0 else { return nil }
            text.removeSubrange(pitchRange)
            text = text.trimmingCharacters(in: .whitespaces)
        }

        var tolerance: EngineeringDimensionTolerance?
        if let symmetric = capture(
            #"^±\s*((?:\d+(?:\.\d*)?)|(?:\.\d+))"#,
            in: text
        ) {
            guard let value = Double(symmetric.value) else { return nil }
            tolerance = EngineeringDimensionTolerance(upper: value, lower: -value)
            text.removeSubrange(symmetric.range)
            text = text.trimmingCharacters(in: .whitespaces)
        } else if let asymmetric = capturePair(
            #"^\+\s*((?:\d+(?:\.\d*)?)|(?:\.\d+))\s*/\s*-\s*((?:\d+(?:\.\d*)?)|(?:\.\d+))"#,
            in: text
        ) {
            guard let upper = Double(asymmetric.first),
                  let lowerMagnitude = Double(asymmetric.second) else { return nil }
            tolerance = EngineeringDimensionTolerance(upper: upper, lower: -lowerMagnitude)
            text.removeSubrange(asymmetric.range)
            text = text.trimmingCharacters(in: .whitespaces)
        }

        if let typicalRange = text.range(
            of: #"\s*(?:\(\s*TYP\.?\s*\)|TYP\.?)$"#,
            options: .regularExpression
        ) {
            text.removeSubrange(typicalRange)
            text = text.trimmingCharacters(in: .whitespaces)
            confidence *= 0.96
        }
        if kind == .linear,
           let radiusRange = text.range(
               of: #"\s+R\.?$"#,
               options: .regularExpression
           ) {
            kind = .radius
            text.removeSubrange(radiusRange)
            text = text.trimmingCharacters(in: .whitespaces)
        }

        var unit: String?
        if text.hasSuffix("MM") {
            unit = "mm"
            text.removeLast(2)
            text = text.trimmingCharacters(in: .whitespaces)
        } else if text.hasSuffix("IN") {
            unit = "in"
            text.removeLast(2)
            text = text.trimmingCharacters(in: .whitespaces)
        } else if text.hasSuffix("\"") || text.hasSuffix("″") {
            unit = "in"
            text.removeLast()
            text = text.trimmingCharacters(in: .whitespaces)
        }

        var fit: String?
        if !text.isEmpty {
            let candidate = text.hasPrefix("-") ? String(text.dropFirst()) : text
            let pattern = kind == .thread
                ? #"^\d{1,2}[A-Za-z]$|^[A-Za-z]\d{1,2}$"#
                : #"^[A-Za-z]{1,2}\d{1,2}$"#
            guard candidate.range(of: pattern, options: .regularExpression) != nil else {
                return nil
            }
            fit = candidate.uppercased()
            text = ""
        }

        guard text.isEmpty else { return nil }
        return ParsedEngineeringDimensionText(
            kind: kind,
            nominalValue: nominal,
            quantity: quantity,
            tolerance: tolerance,
            threadPitch: pitch,
            fit: fit,
            unit: unit,
            normalizedText: normalized,
            confidence: confidence
        )
    }

    func orientation(for boundingBox: CGRect) -> EngineeringTextOrientation {
        guard boundingBox.width.isFinite,
              boundingBox.height.isFinite,
              boundingBox.width > 0,
              boundingBox.height > 0 else { return .unknown }
        if boundingBox.width >= boundingBox.height * 1.7 { return .horizontal }
        if boundingBox.height >= boundingBox.width * 1.7 { return .vertical }
        return .unknown
    }
}

private extension EngineeringDimensionTextParser {
    func leadingNumber(
        in text: String
    ) -> (value: Double, range: Range<String.Index>)? {
        if let range = text.range(
            of: #"^\d+\s+\d+\s*/\s*\d+"#,
            options: .regularExpression
        ) {
            let parts = text[range].split(whereSeparator: { $0.isWhitespace })
            guard parts.count == 2,
                  let whole = Double(parts[0]),
                  let fraction = fractionValue(String(parts[1])) else { return nil }
            return (whole + fraction, range)
        }
        if let range = text.range(
            of: #"^\d+\s*/\s*\d+"#,
            options: .regularExpression
        ), let value = fractionValue(String(text[range])) {
            return (value, range)
        }
        guard let range = text.range(
            of: #"^(?:\d+(?:\.\d*)?|\.\d+)"#,
            options: .regularExpression
        ), let value = Double(text[range]) else { return nil }
        return (value, range)
    }

    func fractionValue(_ token: String) -> Double? {
        let parts = token
            .replacingOccurrences(of: " ", with: "")
            .split(separator: "/")
        guard parts.count == 2,
              let numerator = Double(parts[0]),
              let denominator = Double(parts[1]),
              numerator >= 0,
              denominator > 0 else { return nil }
        return numerator / denominator
    }

    func normalize(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
            .replacingOccurrences(of: "＋", with: "+")
            .replacingOccurrences(of: "－", with: "-")
            .replacingOccurrences(of: "／", with: "/")
            .replacingOccurrences(of: "+/-", with: "±")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .uppercased()
    }

    func capture(
        _ pattern: String,
        in text: String
    ) -> (value: String, range: Range<String.Index>)? {
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(
                  in: text,
                  range: NSRange(text.startIndex..., in: text)
              ),
              let range = Range(match.range, in: text),
              let valueRange = Range(match.range(at: 1), in: text) else { return nil }
        return (String(text[valueRange]), range)
    }

    func capturePair(
        _ pattern: String,
        in text: String
    ) -> (first: String, second: String, range: Range<String.Index>)? {
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(
                  in: text,
                  range: NSRange(text.startIndex..., in: text)
              ),
              let range = Range(match.range, in: text),
              let first = Range(match.range(at: 1), in: text),
              let second = Range(match.range(at: 2), in: text) else { return nil }
        return (String(text[first]), String(text[second]), range)
    }
}
