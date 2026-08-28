import Foundation
import UIKit

struct Werk24ProxyClient: Sendable {
    struct Configuration: Equatable, Sendable {
        let baseURL: URL
        let accessToken: String?
    }

    enum ClientError: LocalizedError, Equatable {
        case invalidConfiguration
        case imageEncodingFailed
        case invalidResponse
        case processingFailed(String)
        case processingTimedOut
        case unsupportedPaperSize
        case resolutionTooLow(actualDPI: Int)
        case server(statusCode: Int, message: String)

        var errorDescription: String? {
            switch self {
            case .invalidConfiguration:
                "Werk24 代理地址无效，请在云端精读设置中填写 HTTPS 地址。"
            case .imageEncodingFailed:
                "无法生成用于 Werk24 分析的扫描图。"
            case .invalidResponse:
                "Werk24 代理返回了无法识别的数据。"
            case let .processingFailed(message):
                message
            case .processingTimedOut:
                "Werk24 云端分析等待超时，请稍后重试。"
            case .unsupportedPaperSize:
                "Werk24 当前只支持不大于 A2（420 × 594 mm）的单页图纸。"
            case let .resolutionTooLow(actualDPI):
                "当前扫描约为 \(actualDPI) DPI，低于 Werk24 要求的 200 DPI，请重新进行高清扫描。"
            case let .server(_, message):
                message
            }
        }
    }

    private struct ErrorEnvelope: Decodable {
        let detail: String?
        let message: String?
    }

    private struct AcceptedJob: Decodable {
        let jobID: String

        enum CodingKeys: String, CodingKey {
            case jobID = "job_id"
        }
    }

    private struct JobEnvelope: Decodable {
        let status: String
        let result: Werk24Analysis?
        let error: String?
    }

    private let configuration: Configuration
    private let session: URLSession

    init(configuration: Configuration, session: URLSession = .shared) {
        self.configuration = configuration
        self.session = session
    }

    func analyze(_ image: UIImage, paperSizeMM: CGSize) async throws -> Werk24Analysis {
        guard configuration.baseURL.scheme?.lowercased() == "https" else {
            throw ClientError.invalidConfiguration
        }
        let paperSides = [paperSizeMM.width, paperSizeMM.height].sorted()
        guard paperSides.count == 2,
              paperSides[0].isFinite,
              paperSides[1].isFinite,
              paperSides[0] > 0,
              paperSides[1] > 0,
              paperSides[0] <= 420,
              paperSides[1] <= 594 else {
            throw ClientError.unsupportedPaperSize
        }
        let imageLongEdgePixels = max(
            image.size.width * image.scale,
            image.size.height * image.scale
        )
        let effectiveDPI = imageLongEdgePixels / (paperSides[1] / 25.4)
        guard effectiveDPI >= 200 else {
            throw ClientError.resolutionTooLow(actualDPI: Int(effectiveDPI.rounded()))
        }
        try Task.checkCancellation()
        let encodedImage = try await Werk24ImageEncoder.encode(image)

        let boundary = "Werk24Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: analysisURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue(
            "multipart/form-data; boundary=\(boundary)",
            forHTTPHeaderField: "Content-Type"
        )
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token = configuration.accessToken?.trimmingCharacters(in: .whitespacesAndNewlines),
           !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let body = Self.multipartBody(image: encodedImage, boundary: boundary)
        let (data, response) = try await session.upload(for: request, from: body)
        try Task.checkCancellation()
        guard let httpResponse = response as? HTTPURLResponse else {
            throw ClientError.invalidResponse
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            let envelope = try? JSONDecoder().decode(ErrorEnvelope.self, from: data)
            let message = envelope?.detail
                ?? envelope?.message
                ?? "Werk24 云端分析失败（HTTP \(httpResponse.statusCode)）。"
            throw ClientError.server(statusCode: httpResponse.statusCode, message: message)
        }
        let accepted: AcceptedJob
        do {
            accepted = try JSONDecoder().decode(AcceptedJob.self, from: data)
        } catch {
            throw ClientError.invalidResponse
        }
        return try await poll(jobID: accepted.jobID)
    }

    private var analysisURL: URL {
        configuration.baseURL
            .appendingPathComponent("v1", isDirectory: true)
            .appendingPathComponent("drawing-analyses", isDirectory: false)
    }

    private func poll(jobID: String) async throws -> Werk24Analysis {
        let deadline = Date().addingTimeInterval(170)
        while Date() < deadline {
            try Task.checkCancellation()
            var request = URLRequest(
                url: analysisURL.appendingPathComponent(jobID, isDirectory: false)
            )
            request.timeoutInterval = 30
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if let token = configuration.accessToken?.trimmingCharacters(in: .whitespacesAndNewlines),
               !token.isEmpty {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw ClientError.invalidResponse
            }
            guard (200..<300).contains(httpResponse.statusCode) else {
                let envelope = try? JSONDecoder().decode(ErrorEnvelope.self, from: data)
                throw ClientError.server(
                    statusCode: httpResponse.statusCode,
                    message: envelope?.detail
                        ?? envelope?.message
                        ?? "Werk24 任务查询失败（HTTP \(httpResponse.statusCode)）。"
                )
            }
            let job = try JSONDecoder().decode(JobEnvelope.self, from: data)
            switch job.status {
            case "succeeded":
                guard let result = job.result else { throw ClientError.invalidResponse }
                return result
            case "failed":
                throw ClientError.processingFailed(job.error ?? "Werk24 无法解析这张图纸。")
            case "queued", "processing":
                try await Task.sleep(for: .seconds(1.5))
            default:
                throw ClientError.invalidResponse
            }
        }
        throw ClientError.processingTimedOut
    }

    private static func multipartBody(
        image: Werk24ImageEncoder.EncodedImage,
        boundary: String
    ) -> Data {
        var body = Data()
        body.append("--\(boundary)\r\n")
        body.append("Content-Disposition: form-data; name=\"drawing\"; filename=\"\(image.filename)\"\r\n")
        body.append("Content-Type: \(image.contentType)\r\n\r\n")
        body.append(image.data)
        body.append("\r\n--\(boundary)--\r\n")
        return body
    }
}

private extension Data {
    mutating func append(_ string: String) {
        append(Data(string.utf8))
    }
}
