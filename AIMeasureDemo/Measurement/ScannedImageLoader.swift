import Foundation
import ImageIO
import UIKit

/// Decodes imported scans at a bounded resolution instead of expanding the original
/// (often 24–48 MP) photo into memory. ImageIO also applies EXIF orientation while
/// creating the thumbnail, so downstream geometry always receives an `.up` image.
enum ScannedImageLoader {
    enum LoadingError: LocalizedError {
        case imageCannotBeDecoded

        var errorDescription: String? {
            "无法读取所选扫描图，请换一张图片重试。"
        }
    }

    static func decode(
        _ data: Data,
        maximumPixelSize: CGFloat = 4_800
    ) throws -> UIImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw LoadingError.imageCannotBeDecoded
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(2, maximumPixelSize.rounded(.down)),
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            options as CFDictionary
        ) else {
            throw LoadingError.imageCannotBeDecoded
        }
        return UIImage(cgImage: cgImage, scale: 1, orientation: .up)
    }
}
