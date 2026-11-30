// The QR code screen, pushed from the "Open URL" sheet (Swipterm's URLQRCodeView):
// the URL as a QR code on a white rounded rectangle, centered. Title "QR Code".
// SPDX-License-Identifier: GPL-2.0-or-later
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface TXQRCodeViewController : UIViewController

- (instancetype)initWithURL:(NSURL *)url NS_DESIGNATED_INITIALIZER;
- (instancetype)initWithNibName:(nullable NSString *)nibNameOrNil bundle:(nullable NSBundle *)nibBundleOrNil NS_UNAVAILABLE;
- (instancetype)initWithCoder:(NSCoder *)coder NS_UNAVAILABLE;

@property (nonatomic, strong, readonly) NSURL *url;

@end

NS_ASSUME_NONNULL_END
