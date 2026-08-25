#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, OpenCVDocumentScanStyle) {
    OpenCVDocumentScanStyleColor = 0,
    OpenCVDocumentScanStyleGrayscale = 1,
    OpenCVDocumentScanStyleBlackAndWhite = 2,
};

/// One normalized, edge-refined line segment returned by OpenCV.
@interface OpenCVLineSegmentResult : NSObject

@property (nonatomic, readonly) CGFloat startX;
@property (nonatomic, readonly) CGFloat startY;
@property (nonatomic, readonly) CGFloat endX;
@property (nonatomic, readonly) CGFloat endY;
@property (nonatomic, readonly) CGFloat confidence;
@property (nonatomic, readonly) CGFloat supportRatio;
@property (nonatomic, readonly) CGFloat rmsErrorPixels;

- (instancetype)initWithStartX:(CGFloat)startX
                        startY:(CGFloat)startY
                          endX:(CGFloat)endX
                          endY:(CGFloat)endY
                    confidence:(CGFloat)confidence
                  supportRatio:(CGFloat)supportRatio
                rmsErrorPixels:(CGFloat)rmsErrorPixels;

@end

/// Small Objective-C++ boundary that keeps OpenCV's C++ API out of SwiftUI.
@interface OpenCVDocumentScanner : NSObject

+ (nullable UIImage *)scanImage:(UIImage *)image
                          style:(OpenCVDocumentScanStyle)style
                          error:(NSError * _Nullable * _Nullable)error;

/// Runs OpenCV LSD together with optional normalized seed segments (for example
/// M-LSD output), then snaps every proposal to the actual Canny edge pixels using
/// a robust Huber line fit. Each seed is `[startX, startY, endX, endY]` in 0...1.
+ (NSArray<OpenCVLineSegmentResult *> *)detectLineSegmentsInImage:(UIImage *)image
                                                     seedSegments:(NSArray<NSArray<NSNumber *> *> *)seedSegments
    NS_SWIFT_NAME(detectLineSegments(in:seedSegments:));

+ (NSString *)version;

@end

NS_ASSUME_NONNULL_END
