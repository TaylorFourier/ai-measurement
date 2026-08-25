#import "OpenCVDocumentScanner.h"

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wquoted-include-in-framework-header"
#pragma clang diagnostic ignored "-Wdocumentation"
#pragma clang diagnostic ignored "-Wdocumentation-deprecated-sync"
#import <opencv2/imgcodecs/ios.h>
#import <opencv2/imgproc.hpp>
#pragma clang diagnostic pop

namespace {

NSString * const OpenCVDocumentScannerErrorDomain = @"com.local.AIMeasureDemo.OpenCVDocumentScanner";

cv::Mat makeBackground(const cv::Mat& channel) {
    const int longestEdge = std::max(channel.cols, channel.rows);
    const double scale = std::min(1.0, 320.0 / static_cast<double>(longestEdge));
    cv::Mat small;
    cv::resize(
        channel,
        small,
        cv::Size(),
        scale,
        scale,
        scale < 1.0 ? cv::INTER_AREA : cv::INTER_LINEAR
    );

    const double sigma = std::max(3.0, std::min(small.cols, small.rows) / 13.0);
    cv::Mat blurredSmall;
    cv::GaussianBlur(small, blurredSmall, cv::Size(), sigma, sigma, cv::BORDER_REPLICATE);

    cv::Mat background;
    cv::resize(blurredSmall, background, channel.size(), 0, 0, cv::INTER_LINEAR);
    cv::max(background, cv::Scalar(1), background);
    return background;
}

cv::Mat makeColorScan(const cv::Mat& bgr) {
    cv::Mat lab;
    cv::cvtColor(bgr, lab, cv::COLOR_BGR2Lab);

    std::vector<cv::Mat> channels;
    cv::split(lab, channels);
    cv::Mat background = makeBackground(channels[0]);
    cv::Mat normalized;
    cv::divide(channels[0], background, normalized, 238.0);
    cv::addWeighted(normalized, 0.58, channels[0], 0.42, 5.0, normalized);
    cv::GaussianBlur(normalized, normalized, cv::Size(3, 3), 0.45);
    channels[0] = normalized;

    cv::merge(channels, lab);
    cv::Mat result;
    cv::cvtColor(lab, result, cv::COLOR_Lab2BGR);
    return result;
}

cv::Mat makeGrayscaleScan(const cv::Mat& bgr) {
    cv::Mat grayscale;
    cv::cvtColor(bgr, grayscale, cv::COLOR_BGR2GRAY);
    cv::Mat background = makeBackground(grayscale);
    cv::Mat normalized;
    cv::divide(grayscale, background, normalized, 240.0);
    cv::addWeighted(normalized, 0.62, grayscale, 0.38, 5.0, normalized);
    cv::GaussianBlur(normalized, normalized, cv::Size(3, 3), 0.55);
    return normalized;
}

UIImage *imageFromBGR(const cv::Mat& bgr) {
    cv::Mat rgb;
    cv::cvtColor(bgr, rgb, cv::COLOR_BGR2RGB);
    return MatToUIImage(rgb);
}

NSError *scannerError(NSString *message) {
    return [NSError errorWithDomain:OpenCVDocumentScannerErrorDomain
                               code:1
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

} // namespace

@implementation OpenCVDocumentScanner

+ (nullable UIImage *)scanImage:(UIImage *)image
                          style:(OpenCVDocumentScanStyle)style
                          error:(NSError * _Nullable * _Nullable)error {
    try {
        cv::Mat rgba;
        UIImageToMat(image, rgba, true);
        if (rgba.empty()) {
            if (error) {
                *error = scannerError(@"OpenCV 无法读取输入图片。");
            }
            return nil;
        }

        cv::Mat bgr;
        if (rgba.channels() == 4) {
            cv::cvtColor(rgba, bgr, cv::COLOR_RGBA2BGR);
        } else if (rgba.channels() == 3) {
            cv::cvtColor(rgba, bgr, cv::COLOR_RGB2BGR);
        } else {
            cv::cvtColor(rgba, bgr, cv::COLOR_GRAY2BGR);
        }

        switch (style) {
        case OpenCVDocumentScanStyleColor:
            return imageFromBGR(makeColorScan(bgr));

        case OpenCVDocumentScanStyleGrayscale:
            return MatToUIImage(makeGrayscaleScan(bgr));

        case OpenCVDocumentScanStyleBlackAndWhite: {
            cv::Mat grayscale = makeGrayscaleScan(bgr);
            cv::Mat denoised;
            cv::GaussianBlur(grayscale, denoised, cv::Size(5, 5), 0.9);
            cv::Mat binary;
            cv::threshold(denoised, binary, 0, 255, cv::THRESH_BINARY | cv::THRESH_OTSU);
            return MatToUIImage(binary);
        }
        }
    } catch (const cv::Exception& exception) {
        if (error) {
            *error = scannerError([NSString stringWithUTF8String:exception.what()]);
        }
    } catch (const std::exception& exception) {
        if (error) {
            *error = scannerError([NSString stringWithUTF8String:exception.what()]);
        }
    }
    return nil;
}

+ (NSString *)version {
    return [NSString stringWithUTF8String:CV_VERSION];
}

@end
