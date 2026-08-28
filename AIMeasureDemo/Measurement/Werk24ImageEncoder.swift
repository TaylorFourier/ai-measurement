import Foundation
import UIKit

enum Werk24ImageEncoder {
    struct EncodedImage: Sendable {
        let data: Data
        let filename: String
        let contentType: String
    }

    static func encode(_ image: UIImage, maximumBytes: Int = 9_500_000) async throws -> EncodedImage {
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            if let png = image.pngData(), png.count <= maximumBytes {
                return EncodedImage(data: png, filename: "scan.png", contentType: "image/png")
            }
            for quality in [0.96, 0.9, 0.82, 0.72] {
                try Task.checkCancellation()
                if let jpeg = image.jpegData(compressionQuality: quality),
                   jpeg.count <= maximumBytes {
                    return EncodedImage(
                        data: jpeg,
                        filename: "scan.jpg",
                        contentType: "image/jpeg"
                    )
                }
            }
            throw Werk24ProxyClient.ClientError.imageEncodingFailed
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}
