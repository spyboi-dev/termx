// The QR code screen, pushed from the "Open URL" sheet (Swipterm's URLQRCodeView).
// The QR image is rendered at an integer scale so the modules stay sharp
// (no interpolation), on a white rounded rectangle with padding (the quiet
// zone). The white box is a square, min(sheetWidth, 420) less the outer
// padding, matching the sheet detent the sheet VC computes for this screen.
// SPDX-License-Identifier: GPL-2.0-or-later
#import "TXQRCodeViewController.h"

#import "TXOpenURLSheetViewController.h"
#import <CoreImage/CoreImage.h>

@implementation TXQRCodeViewController {
    UIView *_whiteBox;
    NSLayoutConstraint *_boxWidth;
    NSLayoutConstraint *_boxHeight;
}

- (instancetype)initWithURL:(NSURL *)url {
    self = [super initWithNibName:nil bundle:nil];
    if (!self) return nil;
    _url = url;
    self.navigationItem.title = @"QR Code";
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    // The same dark glass as the sheet it pushes from; the white
    // QR box stays white (the quiet zone scanners need).
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.view.backgroundColor = [UIColor clearColor];
    UIGlassEffect *effect = [UIGlassEffect effectWithStyle:UIGlassEffectStyleRegular];
    UIVisualEffectView *glass = [[UIVisualEffectView alloc] initWithEffect:effect];
    glass.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:glass];
    [NSLayoutConstraint activateConstraints:@[
        [glass.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [glass.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [glass.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [glass.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];

    _whiteBox = [[UIView alloc] init];
    _whiteBox.translatesAutoresizingMaskIntoConstraints = NO;
    _whiteBox.backgroundColor = [UIColor whiteColor];
    _whiteBox.layer.cornerRadius = 20.0;
    [self.view addSubview:_whiteBox];

    UIImageView *qrImageView = [[UIImageView alloc] init];
    qrImageView.translatesAutoresizingMaskIntoConstraints = NO;
    qrImageView.contentMode = UIViewContentModeScaleAspectFit;
    qrImageView.image = [self tx_qrImageForURL:self.url];
    [_whiteBox addSubview:qrImageView];

    _boxWidth = [_whiteBox.widthAnchor constraintEqualToConstant:0];
    _boxHeight = [_whiteBox.heightAnchor constraintEqualToConstant:0];
    [NSLayoutConstraint activateConstraints:@[
        [_whiteBox.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [_whiteBox.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:24.0],
        _boxWidth,
        _boxHeight,
        [qrImageView.leadingAnchor constraintEqualToAnchor:_whiteBox.leadingAnchor constant:16.0],
        [qrImageView.trailingAnchor constraintEqualToAnchor:_whiteBox.trailingAnchor constant:-16.0],
        [qrImageView.topAnchor constraintEqualToAnchor:_whiteBox.topAnchor constant:16.0],
        [qrImageView.bottomAnchor constraintEqualToAnchor:_whiteBox.bottomAnchor constant:-16.0],
    ]];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    // The box size depends on the final sheet width, known only after
    // layout (the view's bounds are not final in viewDidLoad).
    CGFloat boxSide = MIN(self.view.bounds.size.width, 420.0) - 48.0;
    if (boxSide < 0) boxSide = 0;
    if (_boxWidth.constant != boxSide) {
        _boxWidth.constant = boxSide;
        _boxHeight.constant = boxSide;
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // Grow the sheet detent to fit the QR square.
    UIViewController *root = self.navigationController.viewControllers.firstObject;
    if ([root isKindOfClass:[TXOpenURLSheetViewController class]]) {
        [(TXOpenURLSheetViewController *)root tx_updateSheetDetents];
    }
}

- (nullable UIImage *)tx_qrImageForURL:(NSURL *)url {
    CIFilter *filter = [CIFilter filterWithName:@"CIQRCodeGenerator"];
    if (!filter) return nil;
    [filter setValue:[url.absoluteString dataUsingEncoding:NSUTF8StringEncoding] forKey:@"inputMessage"];
    CIImage *output = filter.outputImage;
    if (!output) return nil;
    CGFloat moduleCount = output.extent.size.width;
    if (moduleCount <= 0) return nil;
    CGFloat scale = floor(800.0 / moduleCount);
    if (scale < 1) scale = 1;
    CIImage *scaled = [output imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
    CIContext *context = [CIContext context];
    CGImageRef cgImage = [context createCGImage:scaled fromRect:scaled.extent];
    if (!cgImage) return nil;
    UIImage *image = [UIImage imageWithCGImage:cgImage];
    CGImageRelease(cgImage);
    return image;
}

@end
