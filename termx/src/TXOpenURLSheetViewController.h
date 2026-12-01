// The "Open URL" bottom sheet, Swipterm's shape (Swipterm/Shared/OpenURLPrompt.swift).
// A grabber, a bold centered "Open URL" title, the URL in a rounded dark pill
// (wrapped, selectable), an "Actions" section header, and a grouped list:
// Open (globe, blue), Open in Safari (compass, blue, web URLs only) and
// QR Code (qrcode, white, chevron, pushes a QR code screen). The terminal
// behind is dimmed by the sheet presentation. No Copy row.
// SPDX-License-Identifier: GPL-2.0-or-later
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface TXOpenURLSheetViewController : UIViewController

- (instancetype)initWithURL:(NSURL *)url NS_DESIGNATED_INITIALIZER;
- (instancetype)initWithNibName:(nullable NSString *)nibNameOrNil bundle:(nullable NSBundle *)nibBundleOrNil NS_UNAVAILABLE;
- (instancetype)initWithCoder:(NSCoder *)coder NS_UNAVAILABLE;

@property (nonatomic, strong, readonly) NSURL *url;

// Point the sheet at a different URL in place (auto-capture: a
// tool printed a newer pairing URL while the sheet was up, so
// the sheet follows it instead of stacking a second sheet).
- (void)tx_updateURL:(NSURL *)url;

// Total sheet height (grabber + nav bar + content + safe area) for the
// custom detent. When the QR code screen is on top, the height grows to
// fit the QR square (Swipterm's navBarHeight + min(sheetWidth, 420)).
- (CGFloat)tx_preferredSheetHeight;

// Re-set the sheet detents from tx_preferredSheetHeight. Call when the
// top view controller changes (QR push/pop) so the sheet grows and
// shrinks with the content.
- (void)tx_updateSheetDetents;

@end

NS_ASSUME_NONNULL_END
