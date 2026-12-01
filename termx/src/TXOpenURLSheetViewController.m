// The "Open URL" bottom sheet, Swipterm's shape (Swipterm/Shared/OpenURLPrompt.swift).
// The content is a scroll view holding a vertical stack: the URL pill, the
// "Actions" header, and the Actions group. The sheet is a systemGroupedBackground
// sheet; the pill and the group are secondarySystemGroupedBackground, the
// Form's grouped look. The height is a custom detent fitted to the content
// (Swipterm's .height(formHeight)); when the QR code screen is on top the
// detent grows to fit the QR square.
// SPDX-License-Identifier: GPL-2.0-or-later
#import "TXOpenURLSheetViewController.h"

#import "TXQRCodeViewController.h"
#import <SafariServices/SafariServices.h>

// The Form's section insets, the row height, and the section corner radius.
static const CGFloat kTXOpenURLSideMargin = 20.0;
static const CGFloat kTXOpenURLRowHeight = 52.0;
static const CGFloat kTXOpenURLCornerRadius = 20.0;
// The grabber area at the top of the sheet, part of the detent height.
static const CGFloat kTXOpenURLGrabberAllowance = 24.0;

// A tappable action row: icon + label, optional chevron, highlight
// background on touch. A UIControl so the highlight is explicit.
@interface TXOpenURLActionRow : UIControl

- (instancetype)initWithTitle:(NSString *)title
              systemImageName:(NSString *)systemImageName
                   titleColor:(UIColor *)titleColor
                showsChevron:(BOOL)showsChevron;

@end

@implementation TXOpenURLActionRow {
    UIImageView *_iconView;
    UIImageView *_chevronView;
}

- (instancetype)initWithTitle:(NSString *)title
              systemImageName:(NSString *)systemImageName
                   titleColor:(UIColor *)titleColor
                showsChevron:(BOOL)showsChevron {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.backgroundColor = [UIColor clearColor];

    UIImage *icon = [UIImage systemImageNamed:systemImageName];
    _iconView = [[UIImageView alloc] initWithImage:icon];
    _iconView.translatesAutoresizingMaskIntoConstraints = NO;
    _iconView.tintColor = [UIColor systemBlueColor];
    _iconView.contentMode = UIViewContentModeScaleAspectFit;
    [self addSubview:_iconView];

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.text = title;
    titleLabel.textColor = titleColor;
    titleLabel.font = [UIFont systemFontOfSize:17.0];
    [self addSubview:titleLabel];

    if (showsChevron) {
        UIImage *chevron = [UIImage systemImageNamed:@"chevron.right"];
        _chevronView = [[UIImageView alloc] initWithImage:chevron];
        _chevronView.translatesAutoresizingMaskIntoConstraints = NO;
        _chevronView.tintColor = [UIColor systemGrayColor];
        _chevronView.contentMode = UIViewContentModeScaleAspectFit;
        [self addSubview:_chevronView];
    }

    NSMutableArray<NSLayoutConstraint *> *constraints = [NSMutableArray array];
    [constraints addObjectsFromArray:@[
        [_iconView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:16.0],
        [_iconView.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_iconView.widthAnchor constraintEqualToConstant:24.0],
        [_iconView.heightAnchor constraintEqualToConstant:24.0],
        [titleLabel.leadingAnchor constraintEqualToAnchor:_iconView.trailingAnchor constant:12.0],
        [titleLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
    ]];
    if (_chevronView) {
        [constraints addObjectsFromArray:@[
            [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_chevronView.leadingAnchor constant:-12.0],
            [_chevronView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-16.0],
            [_chevronView.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [_chevronView.widthAnchor constraintEqualToConstant:12.0],
            [_chevronView.heightAnchor constraintEqualToConstant:16.0],
        ]];
    } else {
        [constraints addObject:[titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor constant:-16.0]];
    }
    [NSLayoutConstraint activateConstraints:constraints];
    [self.heightAnchor constraintEqualToConstant:kTXOpenURLRowHeight].active = YES;
    return self;
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.backgroundColor = highlighted ? [UIColor colorWithWhite:1.0 alpha:0.06] : [UIColor clearColor];
}

@end

@implementation TXOpenURLSheetViewController {
    UIScrollView *_scrollView;
    UIStackView *_stackView;
}

- (instancetype)initWithURL:(NSURL *)url {
    self = [super initWithNibName:nil bundle:nil];
    if (!self) return nil;
    _url = url;
    self.navigationItem.title = @"Open URL";
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    [self tx_buildContent];
}

// Swap the URL in place: rebuild the content for the new URL
// and refit the detent. No-op when the URL is unchanged.
- (void)tx_updateURL:(NSURL *)url {
    if ([url isEqual:self.url]) return;
    _url = url;
    if (!self.isViewLoaded) return;
    [self tx_buildContent];
    [self tx_updateSheetDetents];
}

- (void)tx_buildContent {
    [_scrollView removeFromSuperview];
    _scrollView = [[UIScrollView alloc] init];
    _scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    _scrollView.backgroundColor = [UIColor clearColor];
    _scrollView.showsVerticalScrollIndicator = NO;
    [self.view addSubview:_scrollView];

    _stackView = [[UIStackView alloc] init];
    _stackView.translatesAutoresizingMaskIntoConstraints = NO;
    _stackView.axis = UILayoutConstraintAxisVertical;
    _stackView.spacing = 0;
    _stackView.layoutMargins = UIEdgeInsetsMake(12, kTXOpenURLSideMargin, 20, kTXOpenURLSideMargin);
    _stackView.layoutMarginsRelativeArrangement = YES;
    [_scrollView addSubview:_stackView];

    [NSLayoutConstraint activateConstraints:@[
        [_scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_scrollView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [_scrollView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [_stackView.leadingAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.leadingAnchor],
        [_stackView.trailingAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.trailingAnchor],
        [_stackView.topAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.topAnchor],
        [_stackView.bottomAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.bottomAnchor],
        [_stackView.widthAnchor constraintEqualToAnchor:_scrollView.frameLayoutGuide.widthAnchor],
    ]];

    // The URL pill: the URL, wrapped, in secondary gray, selectable
    // (Swipterm's .textSelection(.enabled)).
    UIView *urlPill = [[UIView alloc] init];
    urlPill.translatesAutoresizingMaskIntoConstraints = NO;
    urlPill.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    urlPill.layer.cornerRadius = kTXOpenURLCornerRadius;
    urlPill.clipsToBounds = YES;
    UITextView *urlView = [[UITextView alloc] init];
    urlView.translatesAutoresizingMaskIntoConstraints = NO;
    urlView.editable = NO;
    urlView.selectable = YES;
    urlView.scrollEnabled = NO;
    urlView.backgroundColor = [UIColor clearColor];
    urlView.text = self.url.absoluteString;
    urlView.textColor = [UIColor secondaryLabelColor];
    urlView.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    urlView.textContainerInset = UIEdgeInsetsMake(16, 16, 16, 16);
    urlView.textContainer.lineFragmentPadding = 0;
    [urlPill addSubview:urlView];
    [NSLayoutConstraint activateConstraints:@[
        [urlView.leadingAnchor constraintEqualToAnchor:urlPill.leadingAnchor],
        [urlView.trailingAnchor constraintEqualToAnchor:urlPill.trailingAnchor],
        [urlView.topAnchor constraintEqualToAnchor:urlPill.topAnchor],
        [urlView.bottomAnchor constraintEqualToAnchor:urlPill.bottomAnchor],
    ]];
    [_stackView addArrangedSubview:urlPill];

    // The "Actions" section header, inset from the pill's left edge.
    UILabel *actionsLabel = [[UILabel alloc] init];
    actionsLabel.translatesAutoresizingMaskIntoConstraints = NO;
    actionsLabel.text = @"Actions";
    actionsLabel.font = [UIFont boldSystemFontOfSize:17.0];
    actionsLabel.textColor = [UIColor labelColor];
    UIView *actionsWrap = [self tx_wrapView:actionsLabel withInsets:UIEdgeInsetsMake(0, 16, 0, 0)];
    [_stackView addArrangedSubview:actionsWrap];
    [_stackView setCustomSpacing:20.0 afterView:urlPill];

    // The Actions group: the rows, separated by hairlines inset to the
    // label's leading edge. The group clips to its rounded corners, so a
    // highlighted row never sticks out past them.
    UIView *actionsGroup = [[UIView alloc] init];
    actionsGroup.translatesAutoresizingMaskIntoConstraints = NO;
    actionsGroup.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    actionsGroup.layer.cornerRadius = kTXOpenURLCornerRadius;
    actionsGroup.clipsToBounds = YES;
    UIStackView *groupStack = [[UIStackView alloc] init];
    groupStack.translatesAutoresizingMaskIntoConstraints = NO;
    groupStack.axis = UILayoutConstraintAxisVertical;
    groupStack.spacing = 0;
    [actionsGroup addSubview:groupStack];
    [NSLayoutConstraint activateConstraints:@[
        [groupStack.leadingAnchor constraintEqualToAnchor:actionsGroup.leadingAnchor],
        [groupStack.trailingAnchor constraintEqualToAnchor:actionsGroup.trailingAnchor],
        [groupStack.topAnchor constraintEqualToAnchor:actionsGroup.topAnchor],
        [groupStack.bottomAnchor constraintEqualToAnchor:actionsGroup.bottomAnchor],
    ]];
    BOOL isWeb = [self tx_isWebURL];
    TXOpenURLActionRow *openRow = [[TXOpenURLActionRow alloc] initWithTitle:@"Open"
                                                             systemImageName:@"globe"
                                                                  titleColor:[UIColor systemBlueColor]
                                                               showsChevron:NO];
    [openRow addTarget:self action:@selector(tx_openInApp) forControlEvents:UIControlEventTouchUpInside];
    [groupStack addArrangedSubview:openRow];
    if (isWeb) {
        [groupStack addArrangedSubview:[self tx_separatorWithLeadingInset:52.0]];
        TXOpenURLActionRow *safariRow = [[TXOpenURLActionRow alloc] initWithTitle:@"Open in Safari"
                                                                   systemImageName:@"safari"
                                                                        titleColor:[UIColor systemBlueColor]
                                                                     showsChevron:NO];
        [safariRow addTarget:self action:@selector(tx_openInSafari) forControlEvents:UIControlEventTouchUpInside];
        [groupStack addArrangedSubview:safariRow];
    }
    [groupStack addArrangedSubview:[self tx_separatorWithLeadingInset:52.0]];
    TXOpenURLActionRow *qrRow = [[TXOpenURLActionRow alloc] initWithTitle:@"QR Code"
                                                           systemImageName:@"qrcode"
                                                                titleColor:[UIColor labelColor]
                                                             showsChevron:YES];
    [qrRow addTarget:self action:@selector(tx_showQRCode) forControlEvents:UIControlEventTouchUpInside];
    [groupStack addArrangedSubview:qrRow];
    [_stackView addArrangedSubview:actionsGroup];
    [_stackView setCustomSpacing:8.0 afterView:actionsWrap];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // Returning from the QR code screen: shrink the detent back to
    // the fitted height.
    [self tx_updateSheetDetents];
}

- (BOOL)tx_isWebURL {
    NSString *scheme = self.url.scheme.lowercaseString;
    return [scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"];
}

// Open: a web URL opens in an in-app Safari view on top of the sheet
// (Swipterm's SafariView); any other URL is handed to the system.
- (void)tx_openInApp {
    if ([self tx_isWebURL]) {
        SFSafariViewController *safari = [[SFSafariViewController alloc] initWithURL:self.url];
        [self presentViewController:safari animated:YES completion:nil];
    } else {
        [self tx_dismissAndOpenURL:self.url];
    }
}

// Open in Safari: dismiss the sheet, then hand the URL to the system.
- (void)tx_openInSafari {
    [self tx_dismissAndOpenURL:self.url];
}

- (void)tx_showQRCode {
    TXQRCodeViewController *qr = [[TXQRCodeViewController alloc] initWithURL:self.url];
    [self.navigationController pushViewController:qr animated:YES];
}

- (void)tx_dismissAndOpenURL:(NSURL *)url {
    [self.navigationController dismissViewControllerAnimated:YES completion:^{
        [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
    }];
}

- (CGFloat)tx_preferredSheetHeight {
    // The QR code screen is on top: the height grows to fit the QR
    // square (Swipterm's navBarHeight + min(sheetWidth, 420)).
    UIViewController *top = self.navigationController.topViewController;
    if ([top isKindOfClass:[TXQRCodeViewController class]]) {
        CGFloat sheetWidth = self.view.bounds.size.width;
        if (sheetWidth <= 0) sheetWidth = [UIScreen mainScreen].bounds.size.width;
        CGFloat navBarHeight = self.navigationController.navigationBar.frame.size.height;
        if (navBarHeight <= 0) navBarHeight = 56.0;
        CGFloat bottom = self.view.safeAreaInsets.bottom;
        if (bottom <= 0) bottom = 34.0;
        return kTXOpenURLGrabberAllowance + navBarHeight + MIN(sheetWidth, 420.0) + bottom;
    }
    CGFloat sheetWidth = self.view.bounds.size.width;
    if (sheetWidth <= 0) sheetWidth = [UIScreen mainScreen].bounds.size.width;
    [self.view layoutIfNeeded];
    CGFloat contentHeight = _scrollView.contentSize.height;
    CGFloat navBarHeight = self.navigationController.navigationBar.frame.size.height;
    if (navBarHeight <= 0) navBarHeight = 44.0;
    CGFloat bottom = self.view.safeAreaInsets.bottom;
    if (bottom <= 0) bottom = 34.0;
    return kTXOpenURLGrabberAllowance + navBarHeight + contentHeight + bottom;
}

- (void)tx_updateSheetDetents {
    UISheetPresentationController *sheet = self.navigationController.sheetPresentationController;
    if (!sheet) return;
    __weak typeof(self) weakSelf = self;
    UISheetPresentationControllerDetent *detent = [UISheetPresentationControllerDetent customDetentWithIdentifier:@"tx-open-url" resolver:^CGFloat(id<UISheetPresentationControllerDetentResolutionContext> context) {
        (void)context;
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return 400.0;
        return [strongSelf tx_preferredSheetHeight];
    }];
    sheet.detents = @[detent];
    sheet.prefersGrabberVisible = YES;
}

// A hairline separator inset to the row label's leading edge, in a
// wrapper so it can be an arranged subview of the group's stack.
- (UIView *)tx_separatorWithLeadingInset:(CGFloat)leading {
    UIView *wrap = [[UIView alloc] init];
    wrap.translatesAutoresizingMaskIntoConstraints = NO;
    UIView *line = [[UIView alloc] init];
    line.translatesAutoresizingMaskIntoConstraints = NO;
    line.backgroundColor = [UIColor separatorColor];
    [wrap addSubview:line];
    CGFloat height = 1.0 / [UIScreen mainScreen].scale;
    [NSLayoutConstraint activateConstraints:@[
        [line.leadingAnchor constraintEqualToAnchor:wrap.leadingAnchor constant:leading],
        [line.trailingAnchor constraintEqualToAnchor:wrap.trailingAnchor],
        [line.topAnchor constraintEqualToAnchor:wrap.topAnchor],
        [line.bottomAnchor constraintEqualToAnchor:wrap.bottomAnchor],
        [wrap.heightAnchor constraintEqualToConstant:height],
    ]];
    return wrap;
}

- (UIView *)tx_wrapView:(UIView *)view withInsets:(UIEdgeInsets)insets {
    UIView *wrap = [[UIView alloc] init];
    wrap.translatesAutoresizingMaskIntoConstraints = NO;
    view.translatesAutoresizingMaskIntoConstraints = NO;
    [wrap addSubview:view];
    [NSLayoutConstraint activateConstraints:@[
        [view.leadingAnchor constraintEqualToAnchor:wrap.leadingAnchor constant:insets.left],
        [view.trailingAnchor constraintEqualToAnchor:wrap.trailingAnchor constant:-insets.right],
        [view.topAnchor constraintEqualToAnchor:wrap.topAnchor constant:insets.top],
        [view.bottomAnchor constraintEqualToAnchor:wrap.bottomAnchor constant:-insets.bottom],
    ]];
    return wrap;
}

@end
