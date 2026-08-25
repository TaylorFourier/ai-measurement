#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, OpenCVDocumentScanStyle) {
    OpenCVDocumentScanStyleColor = 0,
    OpenCVDocumentScanStyleGrayscale = 1,
    OpenCVDocumentScanStyleBlackAndWhite = 2,
};

/// Small Objective-C++ boundary that keeps OpenCV's C++ API out of SwiftUI.
@interface OpenCVDocumentScanner : NSObject

+ (nullable UIImage *)scanImage:(UIImage *)image
                          style:(OpenCVDocumentScanStyle)style
                          error:(NSError * _Nullable * _Nullable)error;

+ (NSString *)version;

@end

NS_ASSUME_NONNULL_END
