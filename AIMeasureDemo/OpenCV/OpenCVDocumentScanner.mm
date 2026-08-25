#import "OpenCVDocumentScanner.h"

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wquoted-include-in-framework-header"
#pragma clang diagnostic ignored "-Wdocumentation"
#pragma clang diagnostic ignored "-Wdocumentation-deprecated-sync"
#import <opencv2/imgcodecs/ios.h>
#import <opencv2/imgproc.hpp>
#pragma clang diagnostic pop

#include <algorithm>
#include <array>
#include <cmath>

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

struct RefinedLine {
    cv::Point2f start;
    cv::Point2f end;
    double confidence;
    double supportRatio;
    double rmsError;
};

double pointLineDistance(const cv::Point2f& point, const cv::Point2f& origin, const cv::Point2f& direction) {
    return std::abs((point.x - origin.x) * direction.y - (point.y - origin.y) * direction.x);
}

bool refineLine(
    const cv::Vec4f& seed,
    const cv::Mat& edges,
    RefinedLine& output
) {
    cv::Point2f seedStart(seed[0], seed[1]);
    cv::Point2f seedEnd(seed[2], seed[3]);
    cv::Point2f seedVector = seedEnd - seedStart;
    const double seedLength = cv::norm(seedVector);
    if (seedLength < 10.0) { return false; }
    cv::Point2f seedDirection = seedVector * static_cast<float>(1.0 / seedLength);

    const double stripHalfWidth = std::clamp(seedLength * 0.012, 2.5, 6.0);
    const double endpointExtension = std::clamp(seedLength * 0.04, 4.0, 16.0);
    const int minimumX = std::max(0, static_cast<int>(std::floor(std::min(seedStart.x, seedEnd.x) - stripHalfWidth - endpointExtension)));
    const int maximumX = std::min(edges.cols - 1, static_cast<int>(std::ceil(std::max(seedStart.x, seedEnd.x) + stripHalfWidth + endpointExtension)));
    const int minimumY = std::max(0, static_cast<int>(std::floor(std::min(seedStart.y, seedEnd.y) - stripHalfWidth - endpointExtension)));
    const int maximumY = std::min(edges.rows - 1, static_cast<int>(std::ceil(std::max(seedStart.y, seedEnd.y) + stripHalfWidth + endpointExtension)));

    std::vector<cv::Point2f> supportPoints;
    supportPoints.reserve(static_cast<size_t>(seedLength * 4));
    for (int y = minimumY; y <= maximumY; ++y) {
        const uchar *row = edges.ptr<uchar>(y);
        for (int x = minimumX; x <= maximumX; ++x) {
            if (row[x] == 0) { continue; }
            cv::Point2f point(static_cast<float>(x), static_cast<float>(y));
            const cv::Point2f relative = point - seedStart;
            const double projection = relative.dot(seedDirection);
            if (projection < -endpointExtension || projection > seedLength + endpointExtension) { continue; }
            if (pointLineDistance(point, seedStart, seedDirection) <= stripHalfWidth) {
                supportPoints.push_back(point);
            }
        }
    }
    if (supportPoints.size() < 12) { return false; }

    cv::Vec4f fitted;
    cv::fitLine(supportPoints, fitted, cv::DIST_HUBER, 0, 0.01, 0.01);
    cv::Point2f direction(fitted[0], fitted[1]);
    cv::Point2f origin(fitted[2], fitted[3]);
    if (direction.dot(seedDirection) < 0) { direction *= -1; }

    std::vector<double> projections;
    projections.reserve(supportPoints.size());
    double squaredError = 0;
    for (const cv::Point2f& point : supportPoints) {
        projections.push_back((point - origin).dot(direction));
        const double distance = pointLineDistance(point, origin, direction);
        squaredError += distance * distance;
    }
    std::sort(projections.begin(), projections.end());
    const size_t lowIndex = static_cast<size_t>(std::floor((projections.size() - 1) * 0.02));
    const size_t highIndex = static_cast<size_t>(std::ceil((projections.size() - 1) * 0.98));
    const double lower = projections[lowIndex];
    const double upper = projections[highIndex];
    const double fittedLength = upper - lower;
    if (fittedLength < 9.0 || fittedLength > seedLength + endpointExtension * 2.2) { return false; }

    constexpr int binCount = 48;
    std::array<bool, binCount> occupied{};
    for (double projection : projections) {
        if (projection < lower || projection > upper) { continue; }
        const double normalized = (projection - lower) / std::max(1.0, fittedLength);
        const int bin = std::clamp(static_cast<int>(normalized * binCount), 0, binCount - 1);
        occupied[bin] = true;
    }
    const int occupiedCount = static_cast<int>(std::count(occupied.begin(), occupied.end(), true));
    const double supportRatio = static_cast<double>(occupiedCount) / binCount;
    const double rms = std::sqrt(squaredError / supportPoints.size());
    const double residualScore = std::exp(-rms / std::max(1.5, stripHalfWidth * 0.75));
    const double confidence = std::clamp(0.72 * supportRatio + 0.28 * residualScore, 0.0, 1.0);
    if (supportRatio < 0.20 || confidence < 0.28) { return false; }

    output = {
        origin + direction * static_cast<float>(lower),
        origin + direction * static_cast<float>(upper),
        confidence,
        supportRatio,
        rms
    };
    return true;
}

bool duplicateLine(const RefinedLine& first, const RefinedLine& second) {
    const cv::Point2f firstVector = first.end - first.start;
    const cv::Point2f secondVector = second.end - second.start;
    const double firstLength = cv::norm(firstVector);
    const double secondLength = cv::norm(secondVector);
    if (firstLength <= 0 || secondLength <= 0) { return false; }
    const cv::Point2f firstDirection = firstVector * static_cast<float>(1.0 / firstLength);
    const cv::Point2f secondDirection = secondVector * static_cast<float>(1.0 / secondLength);
    if (std::abs(firstDirection.dot(secondDirection)) < std::cos(3.0 * CV_PI / 180.0)) { return false; }
    const cv::Point2f secondMiddle = (second.start + second.end) * 0.5f;
    if (pointLineDistance(secondMiddle, first.start, firstDirection) > 3.0) { return false; }
    const double firstProjection = (second.start - first.start).dot(firstDirection);
    const double secondProjection = (second.end - first.start).dot(firstDirection);
    const double lower = std::min(firstProjection, secondProjection);
    const double upper = std::max(firstProjection, secondProjection);
    const double overlap = std::max(0.0, std::min(firstLength, upper) - std::max(0.0, lower));
    return overlap / std::max(1.0, std::min(firstLength, secondLength)) >= 0.72;
}

} // namespace

@implementation OpenCVLineSegmentResult

- (instancetype)initWithStartX:(CGFloat)startX
                        startY:(CGFloat)startY
                          endX:(CGFloat)endX
                          endY:(CGFloat)endY
                    confidence:(CGFloat)confidence
                  supportRatio:(CGFloat)supportRatio
                rmsErrorPixels:(CGFloat)rmsErrorPixels {
    self = [super init];
    if (self) {
        _startX = startX;
        _startY = startY;
        _endX = endX;
        _endY = endY;
        _confidence = confidence;
        _supportRatio = supportRatio;
        _rmsErrorPixels = rmsErrorPixels;
    }
    return self;
}

@end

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

+ (NSArray<OpenCVLineSegmentResult *> *)detectLineSegmentsInImage:(UIImage *)image
                                                     seedSegments:(NSArray<NSArray<NSNumber *> *> *)seedSegments {
    try {
        cv::Mat rgba;
        UIImageToMat(image, rgba, true);
        if (rgba.empty()) { return @[]; }

        cv::Mat grayscale;
        if (rgba.channels() == 4) {
            cv::cvtColor(rgba, grayscale, cv::COLOR_RGBA2GRAY);
        } else if (rgba.channels() == 3) {
            cv::cvtColor(rgba, grayscale, cv::COLOR_RGB2GRAY);
        } else {
            grayscale = rgba;
        }

        const int longestEdge = std::max(grayscale.cols, grayscale.rows);
        const double scale = std::min(1.0, 1600.0 / static_cast<double>(longestEdge));
        cv::Mat working;
        cv::resize(grayscale, working, cv::Size(), scale, scale, scale < 1.0 ? cv::INTER_AREA : cv::INTER_LINEAR);
        cv::GaussianBlur(working, working, cv::Size(3, 3), 0.65);

        cv::Mat edges;
        const double median = cv::mean(working)[0];
        const double lowerThreshold = std::clamp(median * 0.42, 28.0, 90.0);
        const double upperThreshold = std::clamp(median * 0.92, 75.0, 185.0);
        cv::Canny(working, edges, lowerThreshold, upperThreshold, 3, true);

        std::vector<cv::Vec4f> proposals;
        cv::Ptr<cv::LineSegmentDetector> detector = cv::createLineSegmentDetector(cv::LSD_REFINE_STD, 0.8, 0.6, 2.0, 22.5, 0, 0.7, 1024);
        detector->detect(working, proposals);

        for (NSArray<NSNumber *> *seed in seedSegments) {
            if (seed.count != 4) { continue; }
            proposals.emplace_back(
                seed[0].floatValue * working.cols,
                seed[1].floatValue * working.rows,
                seed[2].floatValue * working.cols,
                seed[3].floatValue * working.rows
            );
        }

        std::vector<RefinedLine> refined;
        refined.reserve(proposals.size());
        for (const cv::Vec4f& proposal : proposals) {
            RefinedLine candidate;
            if (!refineLine(proposal, edges, candidate)) { continue; }
            auto duplicate = std::find_if(refined.begin(), refined.end(), [&](const RefinedLine& existing) {
                return duplicateLine(existing, candidate);
            });
            if (duplicate == refined.end()) {
                refined.push_back(candidate);
            } else if (candidate.confidence > duplicate->confidence) {
                *duplicate = candidate;
            }
        }
        std::sort(refined.begin(), refined.end(), [](const RefinedLine& lhs, const RefinedLine& rhs) {
            const double lhsScore = cv::norm(lhs.end - lhs.start) * lhs.confidence;
            const double rhsScore = cv::norm(rhs.end - rhs.start) * rhs.confidence;
            return lhsScore > rhsScore;
        });

        NSMutableArray<OpenCVLineSegmentResult *> *results = [NSMutableArray arrayWithCapacity:refined.size()];
        for (const RefinedLine& line : refined) {
            [results addObject:[[OpenCVLineSegmentResult alloc]
                initWithStartX:std::clamp(line.start.x / working.cols, 0.0f, 1.0f)
                startY:std::clamp(line.start.y / working.rows, 0.0f, 1.0f)
                endX:std::clamp(line.end.x / working.cols, 0.0f, 1.0f)
                endY:std::clamp(line.end.y / working.rows, 0.0f, 1.0f)
                confidence:line.confidence
                supportRatio:line.supportRatio
                rmsErrorPixels:line.rmsError]];
        }
        return results;
    } catch (...) {
        return @[];
    }
}

+ (NSString *)version {
    return [NSString stringWithUTF8String:CV_VERSION];
}

@end
