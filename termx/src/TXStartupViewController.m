// TXStartupViewController - see the header.
// SPDX-License-Identifier: GPL-2.0-or-later
#import "TXStartupViewController.h"
#import "TXHaptics.h"
#import "KernEngine.h"
#import "TXLog.h"
#import "TXLogViewController.h"
#import "TXStartupShaderView.h"
#import "TXStikJITCoordinator.h"
#import "TXTheme.h"
#import "TXUSBProbe.h"
#import "TerminalViewController.h"
#import <CoreText/CoreText.h>
#import <MetalKit/MetalKit.h>
#import <QuartzCore/QuartzCore.h>

// Andarium's teal, as in the screenshot: the dot, the "Starting"
// text, the in-progress detail, and the done check circles. It is
// the app accent (TXThemeAccentColor), shared with the terminal.
static UIColor *TXStartupTeal(void) {
    return TXThemeAccentColor();
}

// A Liquid Glass surface, the same regular glass the terminal's
// key row uses (TXLiquidGlassEffectView in TerminalViewController).
static UIVisualEffectView *TXLiquidGlassEffectView(void) {
    UIGlassEffect *effect = [UIGlassEffect effectWithStyle:UIGlassEffectStyleRegular];
    UIVisualEffectView *effectView = [[UIVisualEffectView alloc] initWithEffect:effect];
    effectView.translatesAutoresizingMaskIntoConstraints = NO;
    return effectView;
}

// A Dynamic Type font for a text style at a weight. The descriptor
// keeps its text style, so adjustsFontForContentSizeCategory on the
// label tracks the user's text size.
static UIFont *TXPreferredFont(UIFontTextStyle style, UIFontWeight weight) {
    UIFontDescriptor *descriptor = [UIFontDescriptor preferredFontDescriptorWithTextStyle:style];
    descriptor = [descriptor fontDescriptorByAddingAttributes:@{
        UIFontDescriptorTraitsAttribute: @{UIFontWeightTrait: @(weight)},
    }];
    return [UIFont fontWithDescriptor:descriptor size:0];
}

// The same, with monospaced digits, so the timer and the progress
// figures do not jitter as their digits change.
static UIFont *TXMonospacedDigitFont(UIFontTextStyle style, UIFontWeight weight) {
    UIFontDescriptor *descriptor = [UIFontDescriptor preferredFontDescriptorWithTextStyle:style];
    descriptor = [descriptor fontDescriptorByAddingAttributes:@{
        UIFontDescriptorTraitsAttribute: @{UIFontWeightTrait: @(weight)},
        UIFontDescriptorFeatureSettingsAttribute: @[@{
            UIFontFeatureTypeIdentifierKey: @(kNumberSpacingType),
            UIFontFeatureSelectorIdentifierKey: @(kMonospacedNumbersSelector),
        }],
    }];
    return [UIFont fontWithDescriptor:descriptor size:0];
}

// The capsule progress bar: a 4 pt track with a teal fill whose
// width is the real bootProgress fraction, sprung to each new
// value. While the image downloads, a light band sweeps the fill
// (ShipSwift's shimmer: a 50%-of-fill diagonal band, 0.4 s hold
// then a 1.6 s sweep, repeating). Under Reduce Motion the fill
// moves without the spring and the band never runs.
@interface TXStartupProgressView : UIView
@property (nonatomic, assign, readonly) double progress;
@property (nonatomic, assign) BOOL shimmering;
- (void)setProgress:(double)progress animated:(BOOL)animated;
@end

@implementation TXStartupProgressView {
    UIView *_trackView;
    UIView *_fillView;
    CAGradientLayer *_shimmerLayer;
    double _progress;
    BOOL _shimmering;
    NSInteger _shimmerCycle;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    _trackView = [[UIView alloc] init];
    _trackView.backgroundColor = TXThemeButtonBackground();
    _trackView.userInteractionEnabled = NO;
    [self addSubview:_trackView];
    _fillView = [[UIView alloc] init];
    _fillView.backgroundColor = TXStartupTeal();
    _fillView.clipsToBounds = YES;
    _fillView.userInteractionEnabled = NO;
    [self addSubview:_fillView];
    _shimmerLayer = [CAGradientLayer layer];
    _shimmerLayer.colors = @[(id)[UIColor clearColor].CGColor,
                             (id)[[UIColor whiteColor] colorWithAlphaComponent:0.35].CGColor,
                             (id)[UIColor clearColor].CGColor];
    _shimmerLayer.locations = @[@0, @0.5, @1];
    _shimmerLayer.startPoint = CGPointMake(0, 0);
    _shimmerLayer.endPoint = CGPointMake(1, 1);
    _shimmerLayer.anchorPoint = CGPointMake(0, 0.5);
    _shimmerLayer.hidden = YES;
    [_fillView.layer addSublayer:_shimmerLayer];
    self.isAccessibilityElement = YES;
    self.accessibilityLabel = @"Startup progress";
    self.accessibilityTraits = UIAccessibilityTraitUpdatesFrequently;
    return self;
}

- (CGSize)intrinsicContentSize {
    return CGSizeMake(UIViewNoIntrinsicMetric, 4);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _trackView.frame = self.bounds;
    _trackView.layer.cornerRadius = self.bounds.size.height / 2;
    _trackView.layer.cornerCurve = kCACornerCurveContinuous;
    [self tx_layoutFill];
    if (_shimmering) [self tx_startShimmerCycle];
}

- (void)tx_layoutFill {
    _fillView.frame = CGRectMake(0, 0, self.bounds.size.width * _progress, self.bounds.size.height);
    _fillView.layer.cornerRadius = self.bounds.size.height / 2;
    _fillView.layer.cornerCurve = kCACornerCurveContinuous;
}

- (double)progress {
    return _progress;
}

- (void)setProgress:(double)progress animated:(BOOL)animated {
    double clamped = MIN(MAX(progress, 0), 1);
    if (fabs(clamped - _progress) < 0.0005) {
        _progress = clamped;
        return;
    }
    _progress = clamped;
    if (animated && !UIAccessibilityIsReduceMotionEnabled() && self.bounds.size.width > 0) {
        [UIView animateWithDuration:0.45 delay:0 usingSpringWithDamping:0.9 initialSpringVelocity:0
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            [self tx_layoutFill];
        } completion:nil];
    } else {
        [self tx_layoutFill];
    }
}

- (void)setShimmering:(BOOL)shimmering {
    if (_shimmering == shimmering) {
        if (shimmering && ![_shimmerLayer animationForKey:@"txShimmer"]) {
            [self tx_startShimmerCycle];
        }
        return;
    }
    _shimmering = shimmering;
    if (shimmering) {
        [self tx_startShimmerCycle];
    } else {
        [_shimmerLayer removeAnimationForKey:@"txShimmer"];
        _shimmerLayer.hidden = YES;
    }
}

// One sweep cycle; the completion restarts it while shimmering, so
// the band's width and travel track the fill as it grows without a
// mid-sweep jump. The 2.0 s cycle is ShipSwift's 0.4 s delay plus
// 1.6 s sweep.
- (void)tx_startShimmerCycle {
    if (!_shimmering || UIAccessibilityIsReduceMotionEnabled()) {
        _shimmerLayer.hidden = YES;
        return;
    }
    CGFloat fillWidth = self.bounds.size.width * _progress;
    CGFloat bandWidth = MAX(fillWidth * 0.5, 16);
    _shimmerLayer.hidden = NO;
    _shimmerLayer.bounds = CGRectMake(0, 0, bandWidth, self.bounds.size.height);
    _shimmerLayer.position = CGPointMake(-bandWidth, self.bounds.size.height / 2);
    CAKeyframeAnimation *sweep = [CAKeyframeAnimation animationWithKeyPath:@"position.x"];
    sweep.values = @[@(-bandWidth), @(-bandWidth), @(fillWidth)];
    sweep.keyTimes = @[@0, @0.2, @1.0];
    sweep.duration = 2.0;
    sweep.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
    // The cycle counter keeps a replaced sweep's completion from
    // restarting the band a second time: only the current cycle's
    // completion starts the next one.
    NSInteger cycle = ++_shimmerCycle;
    __weak typeof(self) weakSelf = self;
    [CATransaction begin];
    [CATransaction setCompletionBlock:^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf && strongSelf->_shimmering && strongSelf->_shimmerCycle == cycle) {
            [strongSelf tx_startShimmerCycle];
        }
    }];
    [_shimmerLayer addAnimation:sweep forKey:@"txShimmer"];
    [CATransaction commit];
}

@end

typedef NS_ENUM(NSInteger, TXStartupRowState) {
    TXStartupRowPending, // not started yet: dim hollow circle
    TXStartupRowActive,  // running now: spinner, detail in teal
    TXStartupRowDone,    // really finished: teal check
    TXStartupRowFailed,  // failed: red outline, reason in red
    TXStartupRowUpdate   // done, but a newer image is available: teal check, detail in teal
};

@interface TXStartupViewController () <UIAdaptivePresentationControllerDelegate>
@property (nonatomic, strong) TXStartupShaderView *shaderView;
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) NSLayoutConstraint *topSpacerConstraint;
@property (nonatomic, strong) UIView *brandView;
@property (nonatomic, strong) UIView *tileView;
@property (nonatomic, strong) UIVisualEffectView *tileGlass;
@property (nonatomic, strong) UIView *tileSolid;
@property (nonatomic, strong) CAGradientLayer *tileHighlightLayer;
@property (nonatomic, strong) UIView *glowView;
@property (nonatomic, strong) CAGradientLayer *glowLayer;
@property (nonatomic, strong) UIView *statusBlockView;
@property (nonatomic, strong) UIView *statusRowView;
@property (nonatomic, strong) UIView *statusDot;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIView *progressBlockView;
@property (nonatomic, strong) TXStartupProgressView *progressView;
@property (nonatomic, strong) UILabel *progressDetailLabel;
@property (nonatomic, strong) UIView *cardView;
@property (nonatomic, strong) UIVisualEffectView *cardGlass;
@property (nonatomic, strong) UIView *cardSolid;
@property (nonatomic, assign) BOOL crashChoiceShown; // refreshCrashNotice's verdict, read by tx_refreshDecisionUI in the same refresh pass. Derived scratch, not flow state: it is recomputed every refresh, so it stays here.
@property (nonatomic, strong) MTKView *guestView; // the guest framebuffer; never seen
@property (nonatomic, strong) UIView *actionsContainer;
// The one standing button: a small centred Log pill. Every
// decision (install size, update, crash choice, cancel) arrives
// as a sheet when it is needed, OpenCode-style — the window
// itself is informational.
@property (nonatomic, strong) UIButton *logButton;
// The one exception: after an in-session Shut Down returns here
// with the guest powered off, a contextual Start pill appears
// above Log, or the app would dead-end. Cold launches auto-boot
// and never show it (see tx_refreshDecisionUI).
@property (nonatomic, strong) UIButton *startPill;
// Decision-sheet presentation flags: each sheet shows once per
// entry into its state (the poll runs every 0.5 s, so the flag —
// not the poll — decides), and resets when the state leaves.
@property (nonatomic, assign) BOOL crashSheetShown;
@property (nonatomic, assign) BOOL updateSheetShown;
// The storage picker auto-presents once per appearance; Cancel
// leaves the window not-installed until the next appearance or a
// tap on the System image row.
@property (nonatomic, assign) BOOL storagePickerShownThisAppearance;
@property (nonatomic, strong) NSMutableArray<UIView *> *rowIcons;
@property (nonatomic, strong) NSMutableArray<UIImageView *> *rowChecks;
@property (nonatomic, strong) NSMutableArray<UIActivityIndicatorView *> *rowSpinners;
@property (nonatomic, strong) NSMutableArray<UILabel *> *rowTitles;
@property (nonatomic, strong) NSMutableArray<UILabel *> *rowDetails;
// The row container views, in the same order: VoiceOver reads the
// row's state from the container's accessibilityLabel (see setRow:),
// so the containers must be kept, not just their subviews.
@property (nonatomic, strong) NSMutableArray<UIView *> *rowViews;
// The state each row last showed (-1 before the first refresh), so
// the Done ping and the failure shake fire on transitions only,
// never on the first paint.
@property (nonatomic, strong) NSMutableArray<NSNumber *> *rowStates;
@property (nonatomic, strong, nullable) NSTimer *pollTimer;
@property (nonatomic, strong, nullable) id stateChangeObserver; // block-observer token: removeObserver:self does NOT remove a block observer, so the token itself must be kept and removed in dealloc
@property (nonatomic, strong) NSDate *startTime;
// The state seen on the previous refresh, so the elapsed timer
// resets only on the transition into a boot/install (see refresh),
// not on every refresh or foreground return.
@property (nonatomic, assign) TermXState previousState;
// Download rate: bytes and time of the last poll tick, so the
// "MB/s" figure is measured, not guessed.
@property (nonatomic, assign) int64_t lastReceived;
@property (nonatomic, strong, nullable) NSDate *lastRateTime;
@property (nonatomic, assign) double lastRate;
// The header text last shown, so a phase change crossfades and
// announces once instead of on every 0.5 s poll.
@property (nonatomic, copy, nullable) NSString *lastHeaderText;
@property (nonatomic, assign) BOOL didEntrance;
@property (nonatomic, assign) BOOL startupVisible;
// Boot-failure sheet: shown once per entry into Failed (see
// maybePresentBootFailureSheet). Reset when the state leaves
// Failed, so a later failure shows it again. The weak sheet
// reference is nil once the sheet is dismissed, so it also tells
// whether the sheet is still up.
@property (nonatomic, assign) BOOL bootFailureSheetShown;
@property (nonatomic, weak, nullable) UIAlertController *bootFailureSheet;
@end

@implementation TXStartupViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = TXThemeBackgroundColor();
    self.startTime = [NSDate date];
    self.rowIcons = [NSMutableArray array];
    self.rowChecks = [NSMutableArray array];
    self.rowSpinners = [NSMutableArray array];
    self.rowTitles = [NSMutableArray array];
    self.rowDetails = [NSMutableArray array];
    self.rowViews = [NSMutableArray array];
    self.rowStates = [NSMutableArray array];
    for (NSInteger i = 0; i < TXBootStepCount; i++) {
        [self.rowStates addObject:@(-1)];
    }
    self.previousState = [KernEngine shared].state;

    // The guest's Metal view sits behind everything, full screen. The
    // runtime refuses a null view, and the startup screen and the
    // terminal are both opaque, so the framebuffer is never seen: the
    // console is the interface. It lives here, on the root screen,
    // because the guest boots from this screen, before any terminal
    // exists.
    self.guestView = [[MTKView alloc] initWithFrame:self.view.bounds];
    self.guestView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.guestView];

    // The animated mesh-gradient background, opaque and full
    // screen above the guest view, so the framebuffer stays unseen
    // exactly as it did behind the old opaque scroll view. Under
    // Reduce Transparency it hides and the plain black background
    // shows (see applyAccessibilityDisplaySettings).
    self.shaderView = [[TXStartupShaderView alloc] initWithFrame:self.view.bounds];
    self.shaderView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.shaderView];

    // Brand: the app mark in a 72 pt glass tile (an app-icon tile,
    // 16 pt continuous corners), one soft teal glow sweep behind it
    // on first appear, and the wordmark under it. The tile is
    // decorative; the title carries the header trait.
    UIView *tileWrap = [[UIView alloc] init];
    tileWrap.translatesAutoresizingMaskIntoConstraints = NO;
    tileWrap.accessibilityElementsHidden = YES;
    [tileWrap.widthAnchor constraintEqualToConstant:72].active = YES;
    [tileWrap.heightAnchor constraintEqualToConstant:72].active = YES;

    self.glowView = [[UIView alloc] init];
    self.glowView.userInteractionEnabled = NO;
    self.glowView.alpha = 0;
    self.glowView.translatesAutoresizingMaskIntoConstraints = NO;
    self.glowLayer = [CAGradientLayer layer];
    self.glowLayer.type = kCAGradientLayerRadial;
    self.glowLayer.colors = @[(id)[TXStartupTeal() colorWithAlphaComponent:0.32].CGColor,
                              (id)[UIColor clearColor].CGColor];
    self.glowLayer.locations = @[@0, @1];
    self.glowLayer.startPoint = CGPointMake(0.5, 0.5);
    self.glowLayer.endPoint = CGPointMake(1.0, 0.5);
    [self.glowView.layer addSublayer:self.glowLayer];
    [tileWrap addSubview:self.glowView];
    [NSLayoutConstraint activateConstraints:@[
        [self.glowView.centerXAnchor constraintEqualToAnchor:tileWrap.centerXAnchor],
        [self.glowView.centerYAnchor constraintEqualToAnchor:tileWrap.centerYAnchor],
        [self.glowView.widthAnchor constraintEqualToConstant:144],
        [self.glowView.heightAnchor constraintEqualToConstant:144],
    ]];

    self.tileView = [[UIView alloc] init];
    self.tileView.layer.cornerRadius = 16;
    self.tileView.layer.cornerCurve = kCACornerCurveContinuous;
    self.tileView.layer.borderWidth = 0.5;
    self.tileView.layer.borderColor = [[UIColor colorWithWhite:1.0 alpha:0.12] CGColor];
    self.tileView.clipsToBounds = YES;
    self.tileView.userInteractionEnabled = NO;
    self.tileView.translatesAutoresizingMaskIntoConstraints = NO;
    [tileWrap addSubview:self.tileView];
    [NSLayoutConstraint activateConstraints:@[
        [self.tileView.leadingAnchor constraintEqualToAnchor:tileWrap.leadingAnchor],
        [self.tileView.trailingAnchor constraintEqualToAnchor:tileWrap.trailingAnchor],
        [self.tileView.topAnchor constraintEqualToAnchor:tileWrap.topAnchor],
        [self.tileView.bottomAnchor constraintEqualToAnchor:tileWrap.bottomAnchor],
    ]];

    self.tileGlass = TXLiquidGlassEffectView();
    self.tileGlass.userInteractionEnabled = NO;
    [self.tileView addSubview:self.tileGlass];
    self.tileSolid = [[UIView alloc] init];
    self.tileSolid.backgroundColor = TXThemeCardBackground();
    self.tileSolid.hidden = YES;
    self.tileSolid.translatesAutoresizingMaskIntoConstraints = NO;
    [self.tileView addSubview:self.tileSolid];
    [NSLayoutConstraint activateConstraints:@[
        [self.tileGlass.leadingAnchor constraintEqualToAnchor:self.tileView.leadingAnchor],
        [self.tileGlass.trailingAnchor constraintEqualToAnchor:self.tileView.trailingAnchor],
        [self.tileGlass.topAnchor constraintEqualToAnchor:self.tileView.topAnchor],
        [self.tileGlass.bottomAnchor constraintEqualToAnchor:self.tileView.bottomAnchor],
        [self.tileSolid.leadingAnchor constraintEqualToAnchor:self.tileView.leadingAnchor],
        [self.tileSolid.trailingAnchor constraintEqualToAnchor:self.tileView.trailingAnchor],
        [self.tileSolid.topAnchor constraintEqualToAnchor:self.tileView.topAnchor],
        [self.tileSolid.bottomAnchor constraintEqualToAnchor:self.tileView.bottomAnchor],
    ]];

    // The app icon zoomed to fill the tile. The 1024 pt artwork
    // carries its >_ glyph at ~49% of the canvas width, so a
    // 92 pt image puts the mark at ~45 pt across the 72 pt tile
    // with minimal margin, and the artwork's black backing runs
    // edge to edge under the tile's own rounded corners
    // (tileView clips), so no sharp-cornered square floats
    // inside the glass. The icons are copied to the bundle root
    // by build.sh; imageNamed: finds them there (the same
    // mechanism TerminalViewController uses for FAClipboard),
    // with a direct bundle-path load behind it.
    UIImage *iconImage = [UIImage imageNamed:@"AppIcon1024"];
    if (!iconImage) {
        NSString *iconPath = [[NSBundle mainBundle] pathForResource:@"AppIcon1024" ofType:@"png"];
        if (iconPath) iconImage = [UIImage imageWithContentsOfFile:iconPath];
    }
    UIImageView *iconView = [[UIImageView alloc] initWithImage:iconImage];
    iconView.contentMode = UIViewContentModeScaleAspectFill;
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.tileView addSubview:iconView];
    [NSLayoutConstraint activateConstraints:@[
        [iconView.centerXAnchor constraintEqualToAnchor:self.tileView.centerXAnchor],
        [iconView.centerYAnchor constraintEqualToAnchor:self.tileView.centerYAnchor],
        [iconView.widthAnchor constraintEqualToConstant:92],
        [iconView.heightAnchor constraintEqualToConstant:92],
    ]];

    // Inner highlight: a whisper of light from the top edge, the
    // way a real app icon catches it.
    self.tileHighlightLayer = [CAGradientLayer layer];
    self.tileHighlightLayer.colors = @[(id)[[UIColor whiteColor] colorWithAlphaComponent:0.10].CGColor,
                                       (id)[UIColor clearColor].CGColor];
    self.tileHighlightLayer.locations = @[@0, @1];
    self.tileHighlightLayer.startPoint = CGPointMake(0.5, 0);
    self.tileHighlightLayer.endPoint = CGPointMake(0.5, 0.5);
    [self.tileView.layer addSublayer:self.tileHighlightLayer];

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.font = TXPreferredFont(UIFontTextStyleLargeTitle, UIFontWeightBold);
    titleLabel.adjustsFontForContentSizeCategory = YES;
    titleLabel.textColor = [UIColor whiteColor];
    titleLabel.textAlignment = NSTextAlignmentCenter;
    titleLabel.text = @"TermX";
    titleLabel.accessibilityTraits |= UIAccessibilityTraitHeader;
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;

    UIStackView *brand = [[UIStackView alloc] initWithArrangedSubviews:@[tileWrap, titleLabel]];
    brand.axis = UILayoutConstraintAxisVertical;
    brand.alignment = UIStackViewAlignmentCenter;
    brand.spacing = 12;
    brand.translatesAutoresizingMaskIntoConstraints = NO;
    self.brandView = brand;

    // Status: the teal dot and the phase word, centred, on one
    // line. The elapsed timer rides in the progress detail line
    // below (see refresh), not on a line of its own. The dot is
    // 8 pt (half is its corner radius, a derived value, not a
    // theme token).
    self.statusDot = [[UIView alloc] init];
    self.statusDot.backgroundColor = TXStartupTeal();
    self.statusDot.layer.cornerRadius = 4;
    self.statusDot.translatesAutoresizingMaskIntoConstraints = NO;
    [self.statusDot.widthAnchor constraintEqualToConstant:8].active = YES;
    [self.statusDot.heightAnchor constraintEqualToConstant:8].active = YES;

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.font = TXPreferredFont(UIFontTextStyleBody, UIFontWeightRegular);
    self.statusLabel.adjustsFontForContentSizeCategory = YES;
    self.statusLabel.textColor = TXStartupTeal();
    self.statusLabel.textAlignment = NSTextAlignmentCenter;
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.text = @"Starting";
    self.statusLabel.accessibilityTraits |= UIAccessibilityTraitUpdatesFrequently;
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;

    UIStackView *statusRow = [[UIStackView alloc] initWithArrangedSubviews:@[self.statusDot, self.statusLabel]];
    statusRow.axis = UILayoutConstraintAxisHorizontal;
    statusRow.spacing = 8;
    statusRow.alignment = UIStackViewAlignmentCenter;
    statusRow.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusRowView = statusRow;

    UIStackView *statusBlock = [[UIStackView alloc] initWithArrangedSubviews:@[statusRow]];
    statusBlock.axis = UILayoutConstraintAxisVertical;
    statusBlock.alignment = UIStackViewAlignmentCenter;
    statusBlock.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusBlockView = statusBlock;

    // Real progress only — the install fraction while downloading,
    // the boot phase once the guest is booting (see
    // KernEngine.bootProgress) — with the real figures under it.
    self.progressView = [[TXStartupProgressView alloc] init];
    self.progressDetailLabel = [[UILabel alloc] init];
    self.progressDetailLabel.font = TXMonospacedDigitFont(UIFontTextStyleSubheadline, UIFontWeightRegular);
    self.progressDetailLabel.adjustsFontForContentSizeCategory = YES;
    self.progressDetailLabel.textColor = TXThemeSecondaryTextColor();
    self.progressDetailLabel.textAlignment = NSTextAlignmentCenter;
    self.progressDetailLabel.numberOfLines = 0;
    self.progressDetailLabel.hidden = YES;
    // VoiceOver reads the figures from the progress view's value;
    // the visible label would only repeat them.
    self.progressDetailLabel.isAccessibilityElement = NO;
    self.progressDetailLabel.translatesAutoresizingMaskIntoConstraints = NO;

    UIStackView *progressBlock = [[UIStackView alloc] initWithArrangedSubviews:@[self.progressView, self.progressDetailLabel]];
    progressBlock.axis = UILayoutConstraintAxisVertical;
    progressBlock.spacing = 6;
    progressBlock.translatesAutoresizingMaskIntoConstraints = NO;
    self.progressBlockView = progressBlock;

    // The checklist card: glass (the solid card colour under Reduce
    // Transparency) with 20 pt continuous corners, holding the
    // four rows. Rows are a fixed 48 pt: titles and details are
    // single-line captions (truncating at accessibility sizes
    // rather than wrapping), so the card is always four even
    // rows and no caption ever takes a second line.
    self.cardView = [[UIView alloc] init];
    self.cardView.layer.cornerRadius = 20;
    self.cardView.layer.cornerCurve = kCACornerCurveContinuous;
    self.cardView.layer.borderWidth = 0.5;
    self.cardView.layer.borderColor = [[UIColor colorWithWhite:1.0 alpha:0.12] CGColor];
    self.cardView.clipsToBounds = YES;
    self.cardView.translatesAutoresizingMaskIntoConstraints = NO;
    // The card hugs its rows: its height is the sum of the row
    // heights and nothing else. Required hugging/compression keep
    // the column stack from stretching the card (and a row inside
    // it) to fill the scroll viewport.
    [self.cardView setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    [self.cardView setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    self.cardGlass = TXLiquidGlassEffectView();
    self.cardGlass.userInteractionEnabled = NO;
    [self.cardView addSubview:self.cardGlass];
    self.cardSolid = [[UIView alloc] init];
    self.cardSolid.backgroundColor = TXThemeCardBackground();
    self.cardSolid.hidden = YES;
    self.cardSolid.translatesAutoresizingMaskIntoConstraints = NO;
    [self.cardView addSubview:self.cardSolid];
    [NSLayoutConstraint activateConstraints:@[
        [self.cardGlass.leadingAnchor constraintEqualToAnchor:self.cardView.leadingAnchor],
        [self.cardGlass.trailingAnchor constraintEqualToAnchor:self.cardView.trailingAnchor],
        [self.cardGlass.topAnchor constraintEqualToAnchor:self.cardView.topAnchor],
        [self.cardGlass.bottomAnchor constraintEqualToAnchor:self.cardView.bottomAnchor],
        [self.cardSolid.leadingAnchor constraintEqualToAnchor:self.cardView.leadingAnchor],
        [self.cardSolid.trailingAnchor constraintEqualToAnchor:self.cardView.trailingAnchor],
        [self.cardSolid.topAnchor constraintEqualToAnchor:self.cardView.topAnchor],
        [self.cardSolid.bottomAnchor constraintEqualToAnchor:self.cardView.bottomAnchor],
    ]];

    NSArray<NSString *> *titles = @[@"System image", @"Linux kernel", @"Storage", @"Startup"];
    UIView *previousRow = nil;
    for (NSInteger i = 0; i < TXBootStepCount; i++) {
        UIView *row = [self makeRowWithTitle:titles[(NSUInteger)i]];
        [self.cardView addSubview:row];
        [NSLayoutConstraint activateConstraints:@[
            [row.leadingAnchor constraintEqualToAnchor:self.cardView.leadingAnchor],
            [row.trailingAnchor constraintEqualToAnchor:self.cardView.trailingAnchor],
            [row.heightAnchor constraintEqualToConstant:48],
            previousRow ? [row.topAnchor constraintEqualToAnchor:previousRow.bottomAnchor] : [row.topAnchor constraintEqualToAnchor:self.cardView.topAnchor],
        ]];
        if (previousRow) {
            UIView *sep = [[UIView alloc] init];
            sep.backgroundColor = TXThemeSeparatorColor();
            sep.translatesAutoresizingMaskIntoConstraints = NO;
            [self.cardView addSubview:sep];
            [NSLayoutConstraint activateConstraints:@[
                [sep.leadingAnchor constraintEqualToAnchor:self.cardView.leadingAnchor constant:48],
                [sep.trailingAnchor constraintEqualToAnchor:self.cardView.trailingAnchor],
                [sep.heightAnchor constraintEqualToConstant:1.0 / [UIScreen mainScreen].scale],
                [sep.topAnchor constraintEqualToAnchor:previousRow.bottomAnchor],
            ]];
        }
        previousRow = row;
    }
    [self.cardView.bottomAnchor constraintEqualToAnchor:previousRow.bottomAnchor].active = YES;

    // The window's few tap targets beyond the Log pill: the card
    // returns to the terminal while the guest is up, the progress
    // area and the System image row offer Cancel while
    // downloading, and the System image row retries the install
    // when nothing is installed. Each handler checks the state
    // and stands down otherwise, so the gestures never fight.
    // VoiceOver gets the same actions as custom actions on the
    // rows (see setRow:).
    [self.cardView addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(tx_cardTapped)]];
    [progressBlock addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(tx_progressTapped)]];
    [self.rowViews[(NSUInteger)TXBootStepImage] addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(tx_systemImageRowTapped)]];

    // The setup column: brand, status, progress, the stage card,
    // centred at phone width on iPad — nothing else stands on
    // the window. The tile-to-card group sits vertically centred
    // in the space above the bottom-pinned actions (the top
    // spacer, set in viewDidLayoutSubviews). The column's height
    // is its natural content height: nothing ties it to the
    // scroll frame, so no arranged view is stretched to fill the
    // viewport. Clearance from the actions comes from the scroll
    // view's bottom content inset (viewDidLayoutSubviews), and
    // the top spacer gives up centring toward 48 pt when a taller
    // state (accessibility text) needs the room to fit at rest.
    UIView *bottomSpacer = [[UIView alloc] init];
    bottomSpacer.translatesAutoresizingMaskIntoConstraints = NO;
    [bottomSpacer.heightAnchor constraintGreaterThanOrEqualToConstant:24].active = YES;
    [bottomSpacer setContentHuggingPriority:1 forAxis:UILayoutConstraintAxisVertical];
    [bottomSpacer setContentCompressionResistancePriority:1 forAxis:UILayoutConstraintAxisVertical];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[brand, statusBlock, progressBlock, self.cardView, bottomSpacer]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 0;
    [stack setCustomSpacing:12 afterView:brand];
    [stack setCustomSpacing:12 afterView:statusBlock];
    [stack setCustomSpacing:16 afterView:progressBlock];
    [stack setCustomSpacing:12 afterView:self.cardView];
    stack.translatesAutoresizingMaskIntoConstraints = NO;

    self.scrollView = [[UIScrollView alloc] init];
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    self.scrollView.backgroundColor = [UIColor clearColor];
    self.scrollView.bounces = YES;
    self.scrollView.alwaysBounceVertical = NO;
    self.scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [self.view addSubview:self.scrollView];
    [self.scrollView addSubview:stack];

    // The window is informational, like the OpenCode startup
    // window: one small centred Log pill near the bottom, and
    // every decision arrives as a sheet when it is needed (see
    // tx_maybePresentDecisionSheet). About lives on the sidebar
    // title and in Settings; Erase lives in the boot-failure
    // sheet and Settings Reset. The one exception is the Start
    // pill: after an in-session Shut Down the guest is powered
    // off with no auto-boot left this launch, so a contextual
    // Start appears above Log instead of dead-ending. A hidden
    // arranged subview collapses in the stack, so it takes no
    // space when it is not needed. The actions sit in the bottom
    // safe area; the scroll content's bottom inset
    // (viewDidLayoutSubviews) keeps the column clear of them.
    self.logButton = [self buttonWithTitle:@"Log" action:@selector(logTapped)];
    [self.logButton.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    [self.logButton.widthAnchor constraintGreaterThanOrEqualToConstant:104].active = YES;
    self.startPill = [self primaryButtonWithTitle:@"Start" action:@selector(tx_startPillTapped)];
    self.startPill.hidden = YES;

    UIStackView *actions = [[UIStackView alloc] initWithArrangedSubviews:@[self.startPill, self.logButton]];
    actions.axis = UILayoutConstraintAxisVertical;
    // Centred pills at content width, not full-width bars.
    actions.alignment = UIStackViewAlignmentCenter;
    actions.spacing = 8;
    actions.translatesAutoresizingMaskIntoConstraints = NO;

    self.actionsContainer = [[UIView alloc] init];
    self.actionsContainer.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.actionsContainer];
    [self.actionsContainer addSubview:actions];

    self.topSpacerConstraint = [stack.topAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.topAnchor constant:48];
    NSLayoutConstraint *columnWidth = [stack.widthAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.widthAnchor constant:-48];
    columnWidth.priority = 750;
    NSLayoutConstraint *actionsWidth = [self.actionsContainer.widthAnchor constraintEqualToAnchor:self.view.widthAnchor constant:-48];
    actionsWidth.priority = 750;
    [NSLayoutConstraint activateConstraints:@[
        [self.guestView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.guestView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.guestView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.guestView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.shaderView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.shaderView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.shaderView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.shaderView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.scrollView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        self.topSpacerConstraint,
        [stack.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.scrollView.contentLayoutGuide.leadingAnchor constant:24],
        [stack.trailingAnchor constraintLessThanOrEqualToAnchor:self.scrollView.contentLayoutGuide.trailingAnchor constant:-24],
        [stack.centerXAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.centerXAnchor],
        [stack.widthAnchor constraintLessThanOrEqualToConstant:520],
        columnWidth,
        [stack.bottomAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.bottomAnchor constant:-24],
        [self.scrollView.contentLayoutGuide.widthAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.widthAnchor],
        // No content-height >= frame-height constraint: it forced
        // the column to fill the viewport and the stack's Fill
        // distribution pushed the spare height into the card.
        // Content height is the column's natural height; taller
        // content (accessibility text sizes) scrolls.
        [self.actionsContainer.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-16],
        [self.actionsContainer.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.leadingAnchor constant:24],
        [self.actionsContainer.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.trailingAnchor constant:-24],
        [self.actionsContainer.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.actionsContainer.widthAnchor constraintLessThanOrEqualToConstant:520],
        actionsWidth,
        [actions.topAnchor constraintEqualToAnchor:self.actionsContainer.topAnchor constant:8],
        [actions.leadingAnchor constraintEqualToAnchor:self.actionsContainer.leadingAnchor],
        [actions.trailingAnchor constraintEqualToAnchor:self.actionsContainer.trailingAnchor],
        [actions.bottomAnchor constraintEqualToAnchor:self.actionsContainer.bottomAnchor],
    ]];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(tx_reduceTransparencyChanged)
                                                 name:UIAccessibilityReduceTransparencyStatusDidChangeNotification
                                               object:nil];
    [self applyAccessibilityDisplaySettings];

    __weak typeof(self) weakSelf = self;
    self.stateChangeObserver =
        [[NSNotificationCenter defaultCenter] addObserverForName:kTermXStateChanged
                                                           object:nil
                                                            queue:[NSOperationQueue mainQueue]
                                                       usingBlock:^(NSNotification * _Nonnull note) {
        (void)note;
        [weakSelf refresh];
        [weakSelf maybePresentTerminal];
    }];
}

- (void)dealloc {
    [self.pollTimer invalidate];
    if (self.stateChangeObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:self.stateChangeObserver];
    }
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.startupVisible = YES;
    // A fresh appearance may auto-present the storage picker
    // again if the install is still waiting on a size.
    self.storagePickerShownThisAppearance = NO;
    if (!self.didEntrance) [self tx_prepareEntrance];
    [self applyAccessibilityDisplaySettings];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    // One-shot IOKit USB host diagnostic (results in engine.log).
    [TXUSBProbe runProbeOnceAtStartup];
    [self startPollTimer];
    [self refresh];
    [self tx_runEntranceIfNeeded];
    // A new Running state may auto-present the terminal once; coming
    // back from the terminal must not re-trigger it. A suspended
    // guest counts as up here: it resumes on its own, and resetting
    // would re-present the terminal the user just swiped away from.
    if ([KernEngine shared].state != TermXStateRunning &&
        [KernEngine shared].state != TermXStateSuspended) {
        [KernEngine shared].flow.terminalPresented = NO;
    }
    [self maybePresentTerminal];
    // The automatic boot lives in refresh() (see maybeAutoBoot),
    // which just ran above: on launch with the guest installed
    // there is nothing else to do first, and the progress is
    // visible here from the first byte.
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    self.startupVisible = NO;
    [self.shaderView stop];
    [self tx_finishEntrance];
    [self.pollTimer invalidate];
    self.pollTimer = nil;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    // The tile-to-card group sits vertically centred in the
    // space above the bottom-pinned actions, so the space above
    // the tile matches the space below the card (footnotes plus
    // the gap to the actions). When a taller state would push
    // the column's foot behind the actions, centring gives up
    // room first (down to the 48 pt floor) so the column still
    // fits at rest; anything taller than that scrolls, cleared
    // by the bottom inset below. The column height is recovered
    // from the content size (top spacer + column + 24 pt foot),
    // and the group height is the card's bottom edge in stack
    // coordinates.
    CGFloat topSpacer = MAX(48, self.view.bounds.size.height * 0.10);
    CGFloat actionsTop = CGRectGetMinY(self.actionsContainer.frame);
    CGFloat columnHeight = self.scrollView.contentSize.height - self.topSpacerConstraint.constant - 24;
    if (columnHeight > 0 && actionsTop > 0) {
        CGFloat groupHeight = CGRectGetMaxY(self.cardView.frame);
        if (groupHeight <= 0 || groupHeight > columnHeight) groupHeight = columnHeight;
        topSpacer = (actionsTop - groupHeight) / 2;
        CGFloat fittingTop = actionsTop - 8 - columnHeight;
        topSpacer = MIN(topSpacer, fittingTop);
        topSpacer = MAX(48, topSpacer);
    }
    if (fabs(self.topSpacerConstraint.constant - topSpacer) > 0.5) {
        self.topSpacerConstraint.constant = topSpacer;
    }
    // Row details are single-line captions bounded by their
    // constraints (title + 8 pt gap on the left, 16 pt trailing
    // inset on the right), so no wrap width needs setting here:
    // every caption refreshRows passes fits that width at the
    // default text size, and at accessibility sizes the label
    // truncates instead of wrapping.
    // Nothing scrolls under the actions unseen: the bottom
    // inset is the actions container's height plus the safe
    // area and spacing below it, so the column's foot can
    // always scroll fully clear of the pinned actions. The
    // container height already reflects hidden Cancel/Start
    // buttons and accessibility-size stacking, and this runs
    // on every layout pass, so the inset tracks it.
    CGFloat bottomInset = CGRectGetHeight(self.actionsContainer.frame) + self.view.safeAreaInsets.bottom + 16 + 8;
    if (fabs(self.scrollView.contentInset.bottom - bottomInset) > 0.5) {
        UIEdgeInsets insets = self.scrollView.contentInset;
        insets.bottom = bottomInset;
        self.scrollView.contentInset = insets;
        self.scrollView.scrollIndicatorInsets = insets;
    }
    self.tileHighlightLayer.frame = self.tileView.bounds;
    self.glowLayer.frame = self.glowView.bounds;
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    // The button configurations re-run so their fonts follow the
    // new text size.
    [self.logButton setNeedsUpdateConfiguration];
    [self.startPill setNeedsUpdateConfiguration];
}

// Reduce Transparency: the shader drops to plain black and the
// glass surfaces become the solid card colour, as in the OpenCode
// startup window. Reduce Motion is read where the motion happens
// (the shader, the progress band, the entrance).
- (void)tx_reduceTransparencyChanged {
    [self applyAccessibilityDisplaySettings];
}

- (void)applyAccessibilityDisplaySettings {
    BOOL reduceTransparency = UIAccessibilityIsReduceTransparencyEnabled();
    self.shaderView.hidden = reduceTransparency;
    if (!reduceTransparency && self.startupVisible) {
        [self.shaderView start];
    } else {
        [self.shaderView stop];
    }
    self.tileGlass.hidden = reduceTransparency;
    self.tileSolid.hidden = !reduceTransparency;
    self.cardGlass.hidden = reduceTransparency;
    self.cardSolid.hidden = !reduceTransparency;
}

#pragma mark - Entrance

- (NSArray<UIView *> *)tx_entranceViews {
    return @[self.brandView, self.statusBlockView, self.progressBlockView, self.cardView,
             self.actionsContainer];
}

// First appearance only: the brand arrives at the swap pose (scale
// 0.96, faded) and settles; the blocks below fade up 6 pt on a
// 0.02-per-index stagger capped at 0.10. Under Reduce Motion the
// whole column simply crossfades in.
- (void)tx_prepareEntrance {
    BOOL reduceMotion = UIAccessibilityIsReduceMotionEnabled();
    for (UIView *view in [self tx_entranceViews]) {
        view.alpha = 0;
        if (!reduceMotion) {
            view.transform = (view == self.brandView)
                ? CGAffineTransformMakeScale(0.96, 0.96)
                : CGAffineTransformMakeTranslation(0, 6);
        }
    }
    self.glowView.alpha = 0;
    if (!reduceMotion) {
        self.glowView.transform = CGAffineTransformMakeScale(0.8, 0.8);
    }
}

- (void)tx_runEntranceIfNeeded {
    if (self.didEntrance) return;
    self.didEntrance = YES;
    if (UIAccessibilityIsReduceMotionEnabled()) {
        [UIView animateWithDuration:0.20 animations:^{
            for (UIView *view in [self tx_entranceViews]) {
                view.alpha = 1;
            }
        }];
        return;
    }
    [UIView animateWithDuration:0.22 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        self.brandView.alpha = 1;
        self.brandView.transform = CGAffineTransformIdentity;
    } completion:nil];
    NSArray<NSArray *> *groups = @[
        @[self.statusBlockView, @0.02],
        @[self.progressBlockView, @0.04],
        @[self.cardView, @0.06],
        @[self.actionsContainer, @0.10],
    ];
    for (NSArray *group in groups) {
        UIView *view = group[0];
        NSTimeInterval delay = [group[1] doubleValue];
        [UIView animateWithDuration:0.26 delay:delay usingSpringWithDamping:0.85 initialSpringVelocity:0
                            options:UIViewAnimationOptionAllowUserInteraction animations:^{
            view.alpha = 1;
            view.transform = CGAffineTransformIdentity;
        } completion:nil];
    }
    // One soft teal glow sweep behind the tile, then rest: scale
    // 0.8 to 1.15 over 1.1 s, opacity up in 0.35 s and gone by
    // 1.1 s.
    [UIView animateKeyframesWithDuration:1.1 delay:0
                                 options:UIViewKeyframeAnimationOptionCalculationModeCubic
                              animations:^{
        [UIView addKeyframeWithRelativeStartTime:0 relativeDuration:0.35 / 1.1 animations:^{
            self.glowView.alpha = 1;
        }];
        [UIView addKeyframeWithRelativeStartTime:0.35 / 1.1 relativeDuration:0.75 / 1.1 animations:^{
            self.glowView.alpha = 0;
        }];
        [UIView addKeyframeWithRelativeStartTime:0 relativeDuration:1 animations:^{
            self.glowView.transform = CGAffineTransformMakeScale(1.15, 1.15);
        }];
    } completion:nil];
}

// Leaving mid-entrance (the terminal presenting over it) must not
// strand a faded or offset column: restore identity at once.
- (void)tx_finishEntrance {
    for (UIView *view in [self tx_entranceViews]) {
        [view.layer removeAllAnimations];
        view.alpha = 1;
        view.transform = CGAffineTransformIdentity;
    }
    [self.glowView.layer removeAllAnimations];
    self.glowView.alpha = 0;
    self.glowView.transform = CGAffineTransformIdentity;
    // A press interrupted by leaving (the terminal presenting
    // mid-tap) must not strand a button scaled or dimmed.
    for (UIButton *button in @[self.logButton, self.startPill]) {
        [button.layer removeAllAnimations];
        button.alpha = 1;
        button.transform = CGAffineTransformIdentity;
    }
}

- (UIView *)makeRowWithTitle:(NSString *)title {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;

    UIView *icon = [[UIView alloc] init];
    // Half of the 20 pt icon: a derived value, not a theme token.
    icon.layer.cornerRadius = 10;
    icon.layer.borderWidth = 1.5;
    icon.layer.borderColor = [TXThemeDimmedColor() CGColor];
    icon.translatesAutoresizingMaskIntoConstraints = NO;
    [icon.widthAnchor constraintEqualToConstant:20].active = YES;
    [icon.heightAnchor constraintEqualToConstant:20].active = YES;

    UIImageView *check = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"checkmark"]];
    check.tintColor = [UIColor whiteColor];
    check.contentMode = UIViewContentModeScaleAspectFit;
    check.hidden = YES;
    check.translatesAutoresizingMaskIntoConstraints = NO;
    [icon addSubview:check];
    [NSLayoutConstraint activateConstraints:@[
        [check.centerXAnchor constraintEqualToAnchor:icon.centerXAnchor],
        [check.centerYAnchor constraintEqualToAnchor:icon.centerYAnchor],
        [check.widthAnchor constraintEqualToConstant:11],
        [check.heightAnchor constraintEqualToConstant:11],
    ]];

    UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    spinner.color = TXStartupTeal();
    spinner.hidden = YES;
    spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [icon addSubview:spinner];
    [NSLayoutConstraint activateConstraints:@[
        [spinner.centerXAnchor constraintEqualToAnchor:icon.centerXAnchor],
        [spinner.centerYAnchor constraintEqualToAnchor:icon.centerYAnchor],
    ]];

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.font = TXPreferredFont(UIFontTextStyleBody, UIFontWeightSemibold);
    titleLabel.adjustsFontForContentSizeCategory = YES;
    titleLabel.textColor = [UIColor whiteColor];
    // One line in the fixed 48 pt row: at accessibility sizes
    // the detail truncates first (its compression resistance is
    // lower), and the title truncates rather than wrapping, so
    // no row ever grows or clips.
    titleLabel.numberOfLines = 1;
    titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    titleLabel.text = title;
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *detailLabel = [[UILabel alloc] init];
    detailLabel.font = TXPreferredFont(UIFontTextStyleFootnote, UIFontWeightRegular);
    detailLabel.adjustsFontForContentSizeCategory = YES;
    detailLabel.textColor = TXThemeSecondaryTextColor();
    // Right-aligned on the title's line, like the OpenCode stage
    // rows: a single-line caption. Every string refreshRows
    // passes fits the width beside the title at the default
    // text size; truncation is only the accessibility-size
    // backstop. The full facts stay in the log, About, and (on
    // failure) the boot-failure sheet.
    detailLabel.textAlignment = NSTextAlignmentRight;
    detailLabel.numberOfLines = 1;
    detailLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [detailLabel setContentHuggingPriority:250 forAxis:UILayoutConstraintAxisHorizontal];
    [detailLabel setContentCompressionResistancePriority:250 forAxis:UILayoutConstraintAxisHorizontal];
    detailLabel.translatesAutoresizingMaskIntoConstraints = NO;

    [row addSubview:icon];
    [row addSubview:titleLabel];
    [row addSubview:detailLabel];
    [NSLayoutConstraint activateConstraints:@[
        [icon.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16],
        [icon.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [titleLabel.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:12],
        [titleLabel.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [detailLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:titleLabel.trailingAnchor constant:8],
        [detailLabel.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16],
        [detailLabel.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
    ]];
    // The row's height is fixed at 48 pt in the card loop; the
    // labels centre in it. Required vertical hugging keeps the
    // solver from stretching a row to absorb spare column
    // height, which is what blew the card up on device before
    // the column's height was freed.
    [row setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    [row setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    [titleLabel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    [detailLabel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];

    [self.rowIcons addObject:icon];
    [self.rowChecks addObject:check];
    [self.rowSpinners addObject:spinner];
    [self.rowTitles addObject:titleLabel];
    [self.rowDetails addObject:detailLabel];
    // The container is the accessibility element: its label (set in
    // setRow:) names the row and its state, so VoiceOver does not
    // have to infer done/active/failed from colour or icon alone.
    row.isAccessibilityElement = YES;
    [self.rowViews addObject:row];
    return row;
}

// Press feedback: a small scale dip under the finger and a spring
// back on release, over the glass button's own response. Under
// Reduce Motion the press dims instead of scaling.
- (void)tx_addPressFeedbackToButton:(UIButton *)button {
    [button addTarget:self action:@selector(tx_buttonTouchDown:) forControlEvents:UIControlEventTouchDown];
    [button addTarget:self action:@selector(tx_buttonTouchUp:)
     forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
}

- (void)tx_buttonTouchDown:(UIButton *)sender {
    if (UIAccessibilityIsReduceMotionEnabled()) {
        [UIView animateWithDuration:0.20 animations:^{
            sender.alpha = 0.72;
        }];
    } else {
        [UIView animateWithDuration:0.32 delay:0 usingSpringWithDamping:0.7 initialSpringVelocity:0
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            sender.transform = CGAffineTransformMakeScale(0.97, 0.97);
        } completion:nil];
    }
}

- (void)tx_buttonTouchUp:(UIButton *)sender {
    if (UIAccessibilityIsReduceMotionEnabled()) {
        [UIView animateWithDuration:0.20 animations:^{
            sender.alpha = 1;
        }];
    } else {
        [UIView animateWithDuration:0.32 delay:0 usingSpringWithDamping:0.7 initialSpringVelocity:0
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            sender.transform = CGAffineTransformIdentity;
        } completion:nil];
    }
}

// A quiet glass capsule (Cancel, Start, Log, About): subheadline
// semibold, white on glass, content width, 40 pt minimum height
// so accessibility text grows it instead of clipping.
- (UIButton *)buttonWithTitle:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *config = [UIButtonConfiguration glassButtonConfiguration];
    config.title = title;
    config.baseForegroundColor = [UIColor whiteColor];
    config.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    config.contentInsets = NSDirectionalEdgeInsetsMake(8, 20, 8, 20);
    config.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *incoming) {
        NSMutableDictionary<NSAttributedStringKey, id> *attrs = [incoming mutableCopy];
        attrs[NSFontAttributeName] = TXPreferredFont(UIFontTextStyleSubheadline, UIFontWeightSemibold);
        return attrs;
    };
    button.configuration = config;
    button.configurationUpdateHandler = ^(UIButton *b) {
        UIButtonConfiguration *c = b.configuration ? [b.configuration copy] : [UIButtonConfiguration glassButtonConfiguration];
        c.baseForegroundColor = [UIColor whiteColor];
        c.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
        c.contentInsets = NSDirectionalEdgeInsetsMake(8, 20, 8, 20);
        c.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *incoming) {
            NSMutableDictionary<NSAttributedStringKey, id> *attrs = [incoming mutableCopy];
            attrs[NSFontAttributeName] = TXPreferredFont(UIFontTextStyleSubheadline, UIFontWeightSemibold);
            return attrs;
        };
        b.configuration = c;
    };
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button.heightAnchor constraintGreaterThanOrEqualToConstant:40].active = YES;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [self tx_addPressFeedbackToButton:button];
    return button;
}

// The primary action (Install / Start / Update / Terminal): a
// prominent glass capsule tinted teal, so it reads as primary at
// a glance. Log, About and the second Start button stay quiet (see
// buttonWithTitle). The title is black, not white: white on this
// teal is 2.6:1, black is 8.08:1. Content width with generous
// padding, 48 pt tall, centred — and shown only when actionable
// (see tx_refreshDecisionUI). Disabled it stays teal at 0.35 alpha,
// never grey (the update handler owns that).
- (UIButton *)primaryButtonWithTitle:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *config = [UIButtonConfiguration prominentGlassButtonConfiguration];
    config.title = title;
    config.baseBackgroundColor = TXStartupTeal();
    config.baseForegroundColor = [UIColor blackColor];
    config.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    config.contentInsets = NSDirectionalEdgeInsetsMake(10, 32, 10, 32);
    config.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *incoming) {
        NSMutableDictionary<NSAttributedStringKey, id> *attrs = [incoming mutableCopy];
        attrs[NSFontAttributeName] = TXPreferredFont(UIFontTextStyleHeadline, UIFontWeightSemibold);
        return attrs;
    };
    button.configuration = config;
    button.configurationUpdateHandler = ^(UIButton *b) {
        UIButtonConfiguration *c = b.configuration ? [b.configuration copy] : [UIButtonConfiguration prominentGlassButtonConfiguration];
        c.baseBackgroundColor = b.enabled ? TXStartupTeal() : [TXStartupTeal() colorWithAlphaComponent:0.35];
        c.baseForegroundColor = [UIColor blackColor];
        c.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
        c.contentInsets = NSDirectionalEdgeInsetsMake(10, 32, 10, 32);
        c.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *incoming) {
            NSMutableDictionary<NSAttributedStringKey, id> *attrs = [incoming mutableCopy];
            attrs[NSFontAttributeName] = TXPreferredFont(UIFontTextStyleHeadline, UIFontWeightSemibold);
            return attrs;
        };
        b.configuration = c;
    };
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button.heightAnchor constraintGreaterThanOrEqualToConstant:48].active = YES;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [self tx_addPressFeedbackToButton:button];
    return button;
}

- (void)startPollTimer {
    [self.pollTimer invalidate];
    __weak typeof(self) weakSelf = self;
    // Half a second: the download watcher reports every 0.25 s,
    // and the elapsed timer wants a fresh second anyway.
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer * _Nonnull timer) {
        (void)timer;
        [weakSelf refresh];
    }];
}

- (void)refresh {
    // Elapsed timer: reset when a boot or install starts, so
    // returning from a long terminal session does not leave a large
    // meaningless time on screen. Only on the transition into
    // Downloading/Booting — never on every refresh — so a
    // background/foreground return does not reset it spuriously.
    TermXState currentState = [KernEngine shared].state;
    if ((currentState == TermXStateDownloading || currentState == TermXStateBooting) &&
        self.previousState != TermXStateDownloading && self.previousState != TermXStateBooting) {
        self.startTime = [NSDate date];
        if (currentState == TermXStateDownloading) {
            // Fresh rate baseline for this download: the rate is
            // measured from lastReceived, which otherwise still
            // holds the previous install's ~121 MB, so the strict
            // > in downloadDetail never fires again and the rate
            // stays 0 for the whole download.
            self.lastReceived = 0;
            self.lastRateTime = nil;
            self.lastRate = 0;
        }
    }
    // The guest reached the prompt: one success haptic on the
    // boot transition (the terminal presents right after; it
    // does not fire its own, or the two would double).
    if (currentState == TermXStateRunning &&
        (self.previousState == TermXStateBooting || self.previousState == TermXStateDownloading)) {
        [TXHaptics success];
    }
    self.previousState = currentState;
    NSTimeInterval elapsed = [[NSDate date] timeIntervalSinceDate:self.startTime];
    // The elapsed time rides at the end of the progress detail
    // line below, not on a line of its own.
    NSString *elapsedText = [NSString stringWithFormat:@"%lu:%02lu",
                             (unsigned long)(elapsed / 60), (unsigned long)((NSInteger)elapsed % 60)];
    [self refreshHeader];
    [self refreshRows];
    [self refreshCrashNotice];
    [self tx_refreshDecisionUI];
    // The capsule and its one detail line, from the same real
    // values the rows show: the download's own detail string
    // while downloading, the boot fraction's percent while
    // booting, the elapsed time at the end of either, nothing
    // otherwise. downloadDetail was already measured for the
    // System image row in this pass when that row is active;
    // asking again here returns the same string (the rate only
    // moves when new bytes arrive).
    double bootProgress = [KernEngine shared].bootProgress;
    [self.progressView setProgress:bootProgress animated:YES];
    double clampedProgress = MIN(MAX(bootProgress, 0), 1);
    NSString *progressDetail = nil;
    if (currentState == TermXStateDownloading) {
        progressDetail = [NSString stringWithFormat:@"%@ · %@", [self downloadDetail], elapsedText];
        self.progressView.shimmering = YES;
    } else if (currentState == TermXStateBooting) {
        progressDetail = [NSString stringWithFormat:@"%lld%% · %@",
                          (long long)llround(clampedProgress * 100.0), elapsedText];
        self.progressView.shimmering = NO;
    } else {
        self.progressView.shimmering = NO;
    }
    self.progressDetailLabel.hidden = (progressDetail == nil);
    self.progressDetailLabel.text = progressDetail ?: @"";
    self.progressView.accessibilityValue = progressDetail
        ?: [NSString stringWithFormat:@"%lld%%", (long long)llround(clampedProgress * 100.0)];
    // The automatic flow lives here, so every path that updates the
    // screen also considers it: install completing, a cold launch,
    // and the poll tick after returning to the foreground when the
    // install finished while backgrounded.
    [self maybeAutoBoot];
    [self maybeScheduleBootRetry];
    [self maybeStartPendingUpdate];
    [self maybePresentBootFailureSheet];
}

// The window carries no decision buttons: decisions arrive as
// sheets when the state needs one, and the one standing
// exception — the Start pill after an in-session Shut Down —
// is shown here. The boot itself is automatic on cold launch
// (see maybeAutoBoot): Ready auto-boots, so a powered-off guest
// on cold launch starts on its own and never rests in Stopped
// without an update holding it there. Stopped with no update
// and no crash choice is therefore the post-shutdown return,
// and the pill is its way back in.
- (void)tx_refreshDecisionUI {
    KernEngine *engine = [KernEngine shared];
    self.startPill.hidden = !(engine.state == TermXStateStopped &&
                              !engine.updateAvailable &&
                              !self.crashChoiceShown);
    [self tx_maybePresentDecisionSheet];
}

// One decision sheet at a time, in priority order: the crash
// choice outranks the update prompt (Update stays available
// after starting), and Failed belongs to the boot-failure sheet
// (see maybePresentBootFailureSheet). Each sheet shows once per
// entry into its state; the flags reset when the state leaves,
// so a later entry presents again. Nothing presents over
// another screen (Log, the terminal, an earlier sheet): the
// guard returns and the next poll tick tries again.
- (void)tx_maybePresentDecisionSheet {
    KernEngine *engine = [KernEngine shared];
    if (!self.crashChoiceShown) self.crashSheetShown = NO;
    if (!(engine.state == TermXStateStopped && engine.updateAvailable)) self.updateSheetShown = NO;
    if (!self.startupVisible || !self.view.window || self.presentedViewController) return;
    if (engine.state == TermXStateFailed) return;
    if (self.crashChoiceShown) {
        if (!self.crashSheetShown) {
            self.crashSheetShown = YES;
            [self tx_presentCrashSheet];
        }
        return;
    }
    if (engine.state == TermXStateStopped && engine.updateAvailable) {
        if (!self.updateSheetShown) {
            self.updateSheetShown = YES;
            [self tx_presentUpdateSheet];
        }
        return;
    }
    // First install: nothing installed and no data disk yet, so
    // the size choice gates the install. Present the picker on
    // appearance; Cancel leaves the window not-installed until
    // the next appearance or a tap on the System image row.
    if (engine.state == TermXStateIdle && ![engine guestInstalled] &&
        ![[NSFileManager defaultManager] fileExistsAtPath:engine.dataDiskPath] &&
        !self.storagePickerShownThisAppearance) {
        [self askDataDiskSizeThenInstall];
    }
}

// The crash choice as a sheet: the same plain-words copy the
// old footnote carried, with the two starts as its actions.
// No Cancel: the auto-boot is held until the user chooses, so
// a crash is never silently booted into again.
- (void)tx_presentCrashSheet {
    KernEngine *engine = [KernEngine shared];
    // Plain words only: the session message can be a raw kernel
    // panic line ("Attempted to kill init!"), which means
    // nothing to the user here. The raw line stays in the log;
    // the user only needs to know what happened and what the two
    // choices do.
    NSString *what = ([engine.lastSessionEnd isEqualToString:@"kernel-abort"] ? @"kernel abort" : @"guest panic");
    NSString *message = [NSString stringWithFormat:@"The last run crashed (%@). Start anyway, or Start fresh to erase the data disk and begin again.", what];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:nil
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"Start anyway" style:UIAlertActionStyleDefault handler:^(__kindof UIAlertAction *action) {
        (void)action;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf tx_startAnyway];
        });
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Start fresh" style:UIAlertActionStyleDestructive handler:^(__kindof UIAlertAction *action) {
        (void)action;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf tx_startFresh];
        });
    }]];
    [TXHaptics warning];
    [self presentViewController:sheet animated:YES completion:nil];
}

// A newer system image is available and the guest is stopped
// (the launch check holds it there). Update installs the new
// image; Start boots the installed one as-is — the update is
// never forced, and stays available next launch.
- (void)tx_presentUpdateSheet {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"System image update available"
                                                                   message:@"A newer system image is available. Update now, or start with the installed image — the update stays available."
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"Update" style:UIAlertActionStyleDefault handler:^(__kindof UIAlertAction *action) {
        (void)action;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf tx_startUpdate];
        });
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Start" style:UIAlertActionStyleDefault handler:^(__kindof UIAlertAction *action) {
        (void)action;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf tx_startGuest];
        });
    }]];
    sheet.popoverPresentationController.sourceView = self.cardView;
    sheet.popoverPresentationController.sourceRect = self.cardView.bounds;
    [TXHaptics impactLight];
    [self presentViewController:sheet animated:YES completion:nil];
}

// Cancel while downloading, reachable without a standing
// button: a tap on the progress area or the System image row
// (or their VoiceOver custom actions) presents this sheet.
- (void)tx_presentCancelDownloadSheet {
    if ([KernEngine shared].state != TermXStateDownloading) return;
    if (self.presentedViewController) return;
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Cancel download?"
                                                                   message:@"The download stops and can resume later."
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel download" style:UIAlertActionStyleDestructive handler:^(__kindof UIAlertAction *action) {
        (void)action;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf cancelDownloadTapped];
        });
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Keep downloading" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.progressBlockView;
    sheet.popoverPresentationController.sourceRect = self.progressBlockView.bounds;
    [TXHaptics impactLight];
    [self presentViewController:sheet animated:YES completion:nil];
}

// The window's tap targets. Each checks the state and stands
// down otherwise.
- (void)tx_cardTapped {
    TermXState state = [KernEngine shared].state;
    if (state == TermXStateRunning || state == TermXStateSuspended) {
        [self tx_openTerminal];
    } else if (state == TermXStateFailed) {
        // The boot-failure sheet was dismissed: a tap on the card
        // brings its remedies back.
        self.bootFailureSheetShown = NO;
        [self maybePresentBootFailureSheet];
    }
}

- (void)tx_progressTapped {
    [self tx_presentCancelDownloadSheet];
}

- (void)tx_systemImageRowTapped {
    KernEngine *engine = [KernEngine shared];
    if (engine.state == TermXStateDownloading) {
        [self tx_presentCancelDownloadSheet];
    } else if (engine.state == TermXStateIdle && ![engine guestInstalled]) {
        [self tx_beginInstall];
    }
}

- (void)tx_startPillTapped {
    [self tx_startGuest];
}

- (void)refreshHeader {
    KernEngine *engine = [KernEngine shared];
    NSString *text = @"Ready";
    UIColor *dot = TXThemeDimmedColor();
    UIColor *labelColor = TXThemeSecondaryTextColor();
    switch (engine.state) {
        case TermXStateDownloading:
            text = @"Downloading"; dot = TXStartupTeal(); labelColor = TXStartupTeal();
            break;
        case TermXStateBooting:
            text = @"Starting"; dot = TXStartupTeal(); labelColor = TXStartupTeal();
            break;
        case TermXStateStopping:
            text = @"Stopping"; dot = TXStartupTeal(); labelColor = TXStartupTeal();
            break;
        case TermXStateSuspended:
            text = @"Suspended"; dot = [UIColor systemOrangeColor]; labelColor = [UIColor systemOrangeColor];
            break;
        case TermXStateRunning:
            text = @"Running"; dot = [UIColor systemGreenColor]; labelColor = [UIColor systemGreenColor];
            break;
        case TermXStateFailed:
            text = @"Failed"; dot = [UIColor systemRedColor]; labelColor = [UIColor systemRedColor];
            break;
        case TermXStateReady:
        case TermXStateStopped:
            text = @"Ready"; dot = TXThemeDimmedColor(); labelColor = TXThemeSecondaryTextColor();
            break;
        case TermXStateIdle:
            // Nothing installed yet: "Ready" would claim a guest
            // that does not exist. The engine's own initial status
            // text says "Not installed yet — tap Install".
            text = @"Not installed"; dot = TXThemeDimmedColor(); labelColor = TXThemeSecondaryTextColor();
            break;
    }
    // A phase change swaps the status in place: a short crossfade
    // with a slight settle, and one VoiceOver announcement — not
    // on every poll, only when the words actually change.
    self.statusLabel.font = TXPreferredFont(UIFontTextStyleBody,
                                            engine.state == TermXStateFailed ? UIFontWeightSemibold : UIFontWeightRegular);
    BOOL headerChanged = self.lastHeaderText && ![self.lastHeaderText isEqualToString:text];
    if (headerChanged) {
        BOOL reduceMotion = UIAccessibilityIsReduceMotionEnabled();
        if (!reduceMotion) {
            self.statusLabel.transform = CGAffineTransformMakeScale(0.98, 0.98);
        }
        [UIView transitionWithView:self.statusRowView duration:0.20
                           options:UIViewAnimationOptionTransitionCrossDissolve animations:^{
            self.statusLabel.text = text;
            self.statusLabel.textColor = labelColor;
            self.statusDot.backgroundColor = dot;
        } completion:nil];
        if (!reduceMotion) {
            [UIView animateWithDuration:0.20 animations:^{
                self.statusLabel.transform = CGAffineTransformIdentity;
            }];
        }
        UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, text);
    } else {
        self.statusLabel.text = text;
        self.statusLabel.textColor = labelColor;
        self.statusDot.backgroundColor = dot;
    }
    self.lastHeaderText = text;
    // No reason line stands on the window: a failure's reason
    // rides in the boot-failure sheet and in the failed row's
    // detail, both from the same status text.
}

// Crash choice (Phase 3): when the last guest session ended in
// a guest panic or kernel abort, hold the auto-boot until the
// user chooses Start anyway or Start fresh in the crash sheet
// (see tx_presentCrashSheet). The choice gates only before a
// boot (Ready/Stopped): once the guest is up, failed, or
// downloading, it has nothing to gate. crashChoiceShown is the
// verdict tx_refreshDecisionUI reads in the same refresh pass.
- (void)refreshCrashNotice {
    KernEngine *engine = [KernEngine shared];
    self.crashChoiceShown = engine.lastSessionCrashed && !engine.flow.crashAcknowledged &&
                            (engine.state == TermXStateReady || engine.state == TermXStateStopped);
}

// Each row is driven only by what the engine really reports.
// System image is Done when the image exists on disk with the
// right hash (KernEngine.guestInstalled); Linux kernel is Done
// when init is running (the UML_BOOT_SWITCH_ROOT marker, i.e.
// bootPhase Services or Ready); Storage is Done when the persistent
// data disk was created or reused for this boot; Startup is Done
// when the login prompt was seen (state Running). A row is Done only
// when its step really finished, never on a guess.
- (void)refreshRows {
    KernEngine *engine = [KernEngine shared];
    BOOL failed = engine.state == TermXStateFailed;
    NSInteger failedStep = engine.failedStep;
    NSString *status = engine.statusText ?: @"";

    // Every detail below is a short one-line caption sized for
    // the width beside its title (card 382 pt at 430 pt screen
    // width: 48 pt icon zone, 8 pt gap, 16 pt trailing inset).
    // The full facts — release tag, vCPUs/RAM, download figures,
    // failure reasons — stay in the progress line, the log,
    // About, and the boot-failure sheet.

    // System image. A version difference is an update, never a
    // failure: the row stays done (the installed image is valid and
    // booting) and says an update is available in teal. Only a
    // genuinely damaged image fails this row.
    if (failed && failedStep == TXBootStepImage) {
        [self setRow:TXBootStepImage state:TXStartupRowFailed
              detail:[self tx_failedRowDetailForStep:TXBootStepImage status:status]];
    } else if ([engine guestInstalled]) {
        if (engine.updateAvailable) {
            // The installed image's short name alongside the
            // update, so the user can see what is actually
            // running. The name is only known when the installed
            // image IS this build's release
            // (installedImageRelease); an older image's tag is not
            // pinned anywhere, so the caption just says an update
            // is available rather than guessing a tag.
            NSString *installed = engine.installedImageRelease;
            NSString *detail = installed
                ? [NSString stringWithFormat:@"%@ · update", engine.imageDetail]
                : @"Update available";
            [self setRow:TXBootStepImage state:TXStartupRowUpdate detail:detail];
        } else {
            [self setRow:TXBootStepImage state:TXStartupRowDone detail:engine.imageDetail];
        }
    } else if (engine.state == TermXStateDownloading) {
        [self setRow:TXBootStepImage state:TXStartupRowActive detail:[self tx_rowDownloadDetail]];
    } else {
        // 116 MiB, not MB: the .gz is 121,424,080 bytes = 115.8 MiB.
        [self setRow:TXBootStepImage state:TXStartupRowPending
              detail:[NSString stringWithFormat:@"%@ · 116 MiB", engine.imageDetail]];
    }

    // Linux kernel.
    if (failed && failedStep == TXBootStepKernel) {
        [self setRow:TXBootStepKernel state:TXStartupRowFailed
              detail:[self tx_failedRowDetailForStep:TXBootStepKernel status:status]];
    } else if (engine.bootPhase == TXBootPhaseServices || engine.bootPhase == TXBootPhaseReady ||
               engine.state == TermXStateRunning || engine.state == TermXStateSuspended) {
        [self setRow:TXBootStepKernel state:TXStartupRowDone detail:engine.kernelDetail];
    } else if (engine.state == TermXStateBooting) {
        [self setRow:TXBootStepKernel state:TXStartupRowActive detail:@"Booting kernel…"];
    } else {
        [self setRow:TXBootStepKernel state:TXStartupRowPending detail:engine.kernelDetail];
    }

    // Storage.
    if (failed && failedStep == TXBootStepStorage) {
        [self setRow:TXBootStepStorage state:TXStartupRowFailed
              detail:[self tx_failedRowDetailForStep:TXBootStepStorage status:status]];
    } else if (engine.dataDiskReady) {
        [self setRow:TXBootStepStorage state:TXStartupRowDone detail:[self tx_storageDetail]];
    } else if (engine.state == TermXStateBooting) {
        [self setRow:TXBootStepStorage state:TXStartupRowActive detail:@"Opening data disk…"];
    } else if (engine.dataDiskExists) {
        // The disk exists from an earlier boot, so its usage is
        // already known from the file itself — show it here even
        // though this boot has not opened it yet. The row stays
        // Pending: opening the disk for this boot is still to come.
        [self setRow:TXBootStepStorage state:TXStartupRowPending detail:[self tx_storageDetail]];
    } else {
        [self setRow:TXBootStepStorage state:TXStartupRowPending detail:@"Persists across boots"];
    }

    // Startup.
    if (failed && failedStep == TXBootStepStartup) {
        [self setRow:TXBootStepStartup state:TXStartupRowFailed
              detail:[self tx_failedRowDetailForStep:TXBootStepStartup status:status]];
    } else if (engine.state == TermXStateRunning || engine.state == TermXStateSuspended) {
        [self setRow:TXBootStepStartup state:TXStartupRowDone detail:@"Shell ready"];
    } else if (engine.state == TermXStateBooting) {
        // The live phase, in teal: "Starts services" once init is
        // running; before that the caption stays short ("Booting…",
        // or the low-memory warning in two words) instead of
        // carrying the engine's full status sentence.
        NSString *detail = @"Booting…";
        if (engine.bootPhase == TXBootPhaseServices) {
            detail = @"Starts services";
        } else if ([status containsString:@"low memory"]) {
            detail = @"Low memory";
        }
        [self setRow:TXBootStepStartup state:TXStartupRowActive detail:detail];
    } else {
        [self setRow:TXBootStepStartup state:TXStartupRowPending detail:@"Starts services"];
    }
}

// The System image row's caption while the install pipeline
// runs: the phase in a word or two, with the download percent
// while bytes are moving. The progress line under the capsule
// carries the full figures (bytes, rate, elapsed).
- (NSString *)tx_rowDownloadDetail {
    KernEngine *engine = [KernEngine shared];
    NSString *status = engine.statusText ?: @"";
    if ([status containsString:@"Extracting"]) return @"Extracting…";
    if ([status containsString:@"Verifying"]) return @"Verifying…";
    int64_t received = engine.downloadReceived;
    int64_t expected = engine.downloadExpected;
    if (expected <= 0) return @"Downloading…";
    double pct = (double)received / (double)expected * 100.0;
    if (pct > 100) pct = 100;
    return [NSString stringWithFormat:@"Downloading… %.0f%%", pct];
}

// The Storage row's caption: used / total in one short form,
// "7.2 / 8.0 GiB". Disk sizes are whole GiB (2/4/8/16/32), so
// the GiB form always applies in practice; the byte formatter
// covers anything smaller.
- (NSString *)tx_storageDetail {
    KernEngine *engine = [KernEngine shared];
    unsigned long long total = engine.storageTotalBytes;
    if (total >= (1ULL << 30)) {
        return [NSString stringWithFormat:@"%.1f / %.1f GiB",
                (double)engine.storageUsedBytes / (double)(1ULL << 30),
                (double)total / (double)(1ULL << 30)];
    }
    return [NSString stringWithFormat:@"%@ / %@",
            TXFormatBytes(engine.storageUsedBytes), TXFormatBytes(total)];
}

// A failed row's caption: the failure kind in a word or two.
// The full reason (the engine's status text, which can carry a
// raw console line) rides in the boot-failure sheet and the
// log, not in a one-line row caption.
- (NSString *)tx_failedRowDetailForStep:(NSInteger)step status:(NSString *)status {
    if ([status containsString:@"timed out"]) return @"Timed out";
    if ([status containsString:@"kept restarting"]) return @"Restart loop";
    if ([status containsString:@"interrupted"]) return @"Interrupted";
    switch (step) {
        case TXBootStepImage: return @"Image error";
        case TXBootStepStorage: return @"Disk error";
        default: return @"Boot failed";
    }
}

// "Downloading… 42% · 56 MiB of 116 MiB · 2.1 MiB/s", from the real
// byte counts the download watcher reports. The rate is measured
// between poll ticks; it is omitted until two ticks exist. The rate
// timestamp only moves when bytes actually arrive, so a stalled
// download (no new bytes for over a second — two poll ticks) drops
// the rate to 0 instead of showing a stale MiB/s forever.
- (NSString *)downloadDetail {
    KernEngine *engine = [KernEngine shared];
    int64_t received = engine.downloadReceived;
    int64_t expected = engine.downloadExpected;
    if (expected <= 0) return engine.statusText ?: @"Downloading…";
    double pct = (double)received / (double)expected * 100.0;
    NSDate *now = [NSDate date];
    if (received > self.lastReceived) {
        if (self.lastRateTime) {
            NSTimeInterval dt = [now timeIntervalSinceDate:self.lastRateTime];
            if (dt > 0) self.lastRate = (double)(received - self.lastReceived) / dt;
        }
        self.lastReceived = received;
        self.lastRateTime = now;
    } else if (self.lastRateTime && [now timeIntervalSinceDate:self.lastRateTime] > 1.0) {
        self.lastRate = 0;
    }
    NSString *base = [NSString stringWithFormat:@"Downloading… %.0f%% · %@ of %@",
                      pct, TXFormatBytes((unsigned long long)received),
                      TXFormatBytes((unsigned long long)expected)];
    if (self.lastRate > 0) {
        return [base stringByAppendingFormat:@" · %@/s", TXFormatBytes((unsigned long long)self.lastRate)];
    }
    return base;
}

- (void)setRow:(NSInteger)row state:(TXStartupRowState)state detail:(NSString *)detail {
    UIView *icon = self.rowIcons[(NSUInteger)row];
    UIImageView *check = self.rowChecks[(NSUInteger)row];
    UIActivityIndicatorView *spinner = self.rowSpinners[(NSUInteger)row];
    UILabel *title = self.rowTitles[(NSUInteger)row];
    UILabel *detailLabel = self.rowDetails[(NSUInteger)row];
    // Cap the detail at 100 characters as a backstop: every
    // caller passes a short one-line caption (see refreshRows),
    // and a long status (the corrupt-disk message, ~152 chars)
    // is still a log line, not a row detail. The full text
    // stays in the log (and, on failure, in the boot-failure
    // sheet).
    if (detail.length > 100) {
        detail = [[detail substringToIndex:100] stringByAppendingString:@"…"];
    }
    detailLabel.text = detail;
    // The state is otherwise colour, icon and spinner only, which
    // VoiceOver cannot see: name it on the row container (see
    // makeRowWithTitle), e.g. "System image, done".
    NSString *stateWord = nil;
    switch (state) {
        case TXStartupRowDone: stateWord = @"done"; break;
        case TXStartupRowUpdate: stateWord = @"done, update available"; break;
        case TXStartupRowActive: stateWord = @"in progress"; break;
        case TXStartupRowFailed: stateWord = @"failed"; break;
        case TXStartupRowPending: stateWord = @"not started"; break;
    }
    self.rowViews[(NSUInteger)row].accessibilityLabel =
        [NSString stringWithFormat:@"%@, %@", title.text, stateWord];
    // The rows' tap actions, as VoiceOver custom actions: the
    // System image row offers Cancel download while it runs and
    // Install while nothing is installed; the Startup row offers
    // Open terminal once the shell is ready; a failed row offers
    // Boot options, which re-presents the boot-failure sheet.
    if (state == TXStartupRowFailed) {
        self.rowViews[(NSUInteger)row].accessibilityCustomActions =
            @[[[UIAccessibilityCustomAction alloc] initWithName:@"Boot options" target:self selector:@selector(tx_customBootOptions)]];
    } else if (row == TXBootStepImage && state == TXStartupRowActive) {
        self.rowViews[(NSUInteger)row].accessibilityCustomActions =
            @[[[UIAccessibilityCustomAction alloc] initWithName:@"Cancel download" target:self selector:@selector(tx_customCancelDownload)]];
    } else if (row == TXBootStepImage && state == TXStartupRowPending) {
        self.rowViews[(NSUInteger)row].accessibilityCustomActions =
            @[[[UIAccessibilityCustomAction alloc] initWithName:@"Install" target:self selector:@selector(tx_customInstall)]];
    } else if (row == TXBootStepStartup && state == TXStartupRowDone) {
        self.rowViews[(NSUInteger)row].accessibilityCustomActions =
            @[[[UIAccessibilityCustomAction alloc] initWithName:@"Open terminal" target:self selector:@selector(tx_customOpenTerminal)]];
    } else {
        self.rowViews[(NSUInteger)row].accessibilityCustomActions = nil;
    }
    switch (state) {
        case TXStartupRowDone:
            icon.backgroundColor = TXStartupTeal();
            icon.layer.borderWidth = 0;
            check.hidden = NO;
            [spinner stopAnimating];
            spinner.hidden = YES;
            title.textColor = [UIColor whiteColor];
            detailLabel.textColor = TXThemeSecondaryTextColor();
            break;
        case TXStartupRowUpdate:
            // The image is fine (teal check, like Done) — but a
            // newer one exists, so the detail says so in teal.
            // Never red, never a failure: this is a normal state.
            icon.backgroundColor = TXStartupTeal();
            icon.layer.borderWidth = 0;
            check.hidden = NO;
            [spinner stopAnimating];
            spinner.hidden = YES;
            title.textColor = [UIColor whiteColor];
            detailLabel.textColor = TXStartupTeal();
            break;
        case TXStartupRowActive:
            icon.backgroundColor = [UIColor clearColor];
            icon.layer.borderWidth = 0;
            check.hidden = YES;
            spinner.hidden = NO;
            [spinner startAnimating];
            title.textColor = [UIColor whiteColor];
            detailLabel.textColor = TXStartupTeal();
            break;
        case TXStartupRowFailed:
            icon.backgroundColor = [UIColor clearColor];
            icon.layer.borderWidth = 1.5;
            icon.layer.borderColor = [[UIColor systemRedColor] CGColor];
            check.hidden = YES;
            [spinner stopAnimating];
            spinner.hidden = YES;
            title.textColor = [UIColor whiteColor];
            detailLabel.textColor = [UIColor systemRedColor];
            break;
        case TXStartupRowPending:
            icon.backgroundColor = [UIColor clearColor];
            icon.layer.borderWidth = 1.5;
            icon.layer.borderColor = [TXThemeDimmedColor() CGColor];
            check.hidden = YES;
            [spinner stopAnimating];
            spinner.hidden = YES;
            title.textColor = TXThemeDimmedColor();
            detailLabel.textColor = TXThemeSecondaryTextColor();
            break;
    }
    // Change effects, on transitions only (ShipSwift's ping and
    // shake): a teal ring radiates from a row landing on Done, and
    // the card shakes once when a row lands on Failed. The first
    // paint (previous -1) plays neither.
    NSInteger previous = [self.rowStates[(NSUInteger)row] integerValue];
    self.rowStates[(NSUInteger)row] = @(state);
    if (previous != -1 && !UIAccessibilityIsReduceMotionEnabled()) {
        if (state == TXStartupRowDone && previous != TXStartupRowDone) {
            [self tx_pingRowIconAtIndex:row];
        }
        if (state == TXStartupRowFailed && previous != TXStartupRowFailed) {
            [self tx_shakeCard];
        }
    }
}

// One expanding teal ring from the row's icon: stroke 2, scale 1
// to 2.4 over 0.9 s, opacity 0 to 0.7 in 0.05 s then out over
// 0.85 s (ShipSwift's swPing, one ring).
- (void)tx_pingRowIconAtIndex:(NSInteger)row {
    UIView *icon = self.rowIcons[(NSUInteger)row];
    CAShapeLayer *ring = [CAShapeLayer layer];
    ring.frame = icon.bounds;
    ring.path = [UIBezierPath bezierPathWithOvalInRect:CGRectInset(icon.bounds, 1, 1)].CGPath;
    ring.strokeColor = [TXStartupTeal() CGColor];
    ring.fillColor = [UIColor clearColor].CGColor;
    ring.lineWidth = 2;
    ring.opacity = 0;
    [icon.layer addSublayer:ring];
    CABasicAnimation *scale = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
    scale.fromValue = @1;
    scale.toValue = @2.4;
    scale.duration = 0.9;
    scale.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    CAKeyframeAnimation *fade = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
    fade.values = @[@0, @0.7, @0];
    fade.keyTimes = @[@0, @0.056, @1.0];
    fade.duration = 0.9;
    CAAnimationGroup *group = [CAAnimationGroup animation];
    group.animations = @[scale, fade];
    group.duration = 0.9;
    [CATransaction begin];
    [CATransaction setCompletionBlock:^{
        [ring removeFromSuperlayer];
    }];
    [ring addAnimation:group forKey:@"txPing"];
    [CATransaction commit];
}

// One decaying shake of the card (ShipSwift's swShake at amplitude
// 6: -6, 5.4, -4.2, 3, -1.8, 0 over 0.42 s).
- (void)tx_shakeCard {
    CAKeyframeAnimation *shake = [CAKeyframeAnimation animationWithKeyPath:@"transform.translation.x"];
    shake.values = @[@0, @-6, @5.4, @-4.2, @3, @-1.8, @0];
    shake.keyTimes = @[@0, @0.143, @0.310, @0.476, @0.643, @0.810, @1.0];
    shake.duration = 0.42;
    [self.cardView.layer addAnimation:shake forKey:@"txShake"];
}

// Automatic boot: one tap on Install is the whole flow. When the
// engine reaches Ready — the install just finished, or a cold launch
// with the guest already installed — boot at once, once per launch.
// Only while the app is in the foreground: booting while
// backgrounded would fight iOS for CPU it will not give. If the
// install finished while backgrounded, the flag stays clear and the
// poll tick after the return to the foreground boots instead.
// Best-effort JIT for the boot: when Built-in StikJIT is selected
// and JIT is not on yet, the coordinator enables it in the
// background. It never blocks or delays the boot: the guest runs
// natively without JIT, so a JIT failure only lands in the log and
// in About.
- (void)autoEnableJITForBoot {
    [[TXStikJITCoordinator shared] autoEnableJITBestEffort];
}

- (void)maybeAutoBoot {
    KernEngine *engine = [KernEngine shared];
    if (engine.state != TermXStateReady) return;
    if (engine.flow.autoBootDone) return;
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;
    // Wait for the launch update check to settle before auto-booting:
    // if a newer image is available the engine holds the guest
    // stopped (see KernEngine checkForImageUpdateForLaunch) and the
    // Update button is the choice, not a race with the auto-boot.
    // The 0.5 s poll tick re-enters here once the check has settled,
    // so nothing is lost by waiting.
    if (engine.launchUpdateCheckInFlight) return;
    // Never silently auto-boot into a crash (Phase 3): when the last
    // session ended in a guest panic or kernel abort, the auto-boot
    // waits until the user chooses Start anyway or Start fresh on
    // this screen. The choice is recorded in crashAcknowledged.
    if (engine.lastSessionCrashed && !engine.flow.crashAcknowledged) return;
    // Never hand run() a zero-sized view: the runtime refuses a
    // zero display geometry with -1, and a boot on the first tick
    // before layout would burn the one automatic boot on exactly
    // that. Wait for the next poll tick instead; if the view still
    // has no size after 10 s, boot anyway so the pre-flight names
    // the failure on screen instead of waiting forever.
    if (self.guestView.bounds.size.width <= 0 || self.guestView.bounds.size.height <= 0) {
        if (!engine.flow.autoBootDeferredSince) {
            engine.flow.autoBootDeferredSince = [NSDate date];
            TXLogEngine(@"Auto-boot deferred: guest view has no size yet — waiting for layout");
        } else if ([[NSDate date] timeIntervalSinceDate:engine.flow.autoBootDeferredSince] > 10.0) {
            TXLogEngine(@"Auto-boot: guest view still has no size after 10 s — booting anyway so the failure is named");
            engine.flow.autoBootDeferredSince = nil;
            engine.flow.autoBootDone = YES;
            TXLogEngine(@"Auto-boot: guest is ready, starting the engine");
            [self autoEnableJITForBoot];
            [engine bootOnView:self.guestView];
        }
        return;
    }
    engine.flow.autoBootDeferredSince = nil;
    engine.flow.autoBootDone = YES;
    TXLogEngine(@"Auto-boot: guest is ready, starting the engine");
    [self autoEnableJITForBoot];
    [engine bootOnView:self.guestView];
}

// One automatic retry if a boot fails: a failed kernel or storage
// step is often transient (a bad first dlopen, a disk still
// settling). An install failure (failedStep Image) is not retried
// here — the image itself is the problem, and Install is the tap
// for that. If the retry also fails, the Install button is the
// fallback: it re-checks the image (cheap when it is already
// verified) and boots again.
- (void)maybeScheduleBootRetry {
    KernEngine *engine = [KernEngine shared];
    if (engine.state != TermXStateFailed) {
        engine.flow.bootRetryScheduled = NO;
        return;
    }
    if (engine.failedStep == TXBootStepImage) return;
    // A corrupt data disk is not retried: the retry would fail
    // identically, and the remedy is Erase, not another boot.
    if (!engine.lastFailureRetryable) return;
    if (engine.flow.bootRetryScheduled || engine.flow.bootRetryUsed) return;
    engine.flow.bootRetryScheduled = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        KernEngine *engine2 = [KernEngine shared];
        engine2.flow.bootRetryScheduled = NO;
        if (engine2.state != TermXStateFailed) return;
        if (engine2.failedStep == TXBootStepImage) return;
        if (engine2.flow.bootRetryUsed) return;
        engine2.flow.bootRetryUsed = YES;
        // Retry on the existing disk: a kernel or storage failure
        // does not prove the disk is at fault, and erasing it would
        // delete the user's installed packages and files. Erase
        // stays a manual tap only (the Erase data disk button).
        TXLogEngine(@"Boot failed — retrying automatically");
        [engine2 bootOnView:strongSelf.guestView];
    });
}

// Boot-failure sheet (Swipterm's BootFailurePrompt pattern: the
// failure message and its named actions in one place, instead of
// the remedy hiding in button labels). Shown once per entry into
// Failed: refresh() polls every 0.5 s, so the flag — not the poll —
// decides. A sheet already up is never re-presented, and a sheet
// dismissed for this failure stays dismissed until the state
// leaves Failed and fails again. When the failure ends (a retry
// is booting, or the user reinstalled) the sheet comes down on its
// own, so it never sits over a booting guest or blocks the
// terminal auto-presentation. No kernel picker: TermX has one
// kernel, so there is nothing to pick.
- (void)maybePresentBootFailureSheet {
    KernEngine *engine = [KernEngine shared];
    if (engine.state != TermXStateFailed) {
        self.bootFailureSheetShown = NO;
        // Take the sheet down if it is still up and not already
        // dismissing (the user tapped an action and its dismissal
        // is in flight — a second dismiss would warn).
        if (self.bootFailureSheet && self.presentedViewController == self.bootFailureSheet &&
            !self.bootFailureSheet.beingDismissed) {
            [self dismissViewControllerAnimated:YES completion:nil];
        }
        return;
    }
    if (self.bootFailureSheetShown) return;
    if (!self.view.window) return;
    // Something else is already up (Log, About, the size sheet,
    // the erase confirmation): wait for it to close. The flag
    // stays clear, so the next poll tick shows the sheet then.
    if (self.presentedViewController) return;
    self.bootFailureSheetShown = YES;
    [TXHaptics error];
    // The existing status text, capped: it can carry a raw
    // console line, and this sheet is a reason, not a log view.
    NSString *reason = engine.statusText ?: @"Something failed — check the log for the exact reason.";
    if (reason.length > 200) {
        reason = [[reason substringToIndex:200] stringByAppendingString:@"…"];
    }
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Boot failed"
                                                                   message:reason
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    // Every action runs after the sheet finishes dismissing: the
    // sheet dismisses itself on tap, and presenting another sheet
    // (Log, the erase confirmation, the size picker) while that
    // dismissal is in flight warns. Retry and Reinstall need no
    // presentation, but the same deferral keeps them out of the
    // dismissal too.
    [sheet addAction:[UIAlertAction actionWithTitle:@"Retry now" style:UIAlertActionStyleDefault handler:^(__kindof UIAlertAction *action) {
        (void)action;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf retryBootNow];
        });
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"View logs" style:UIAlertActionStyleDefault handler:^(__kindof UIAlertAction *action) {
        (void)action;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf logTapped];
        });
    }]];
    // The remedy follows the failure's own condition, not just
    // the step: a storage failure with a disk present is fixed by
    // erasing it (reinstalling would boot into the same broken disk
    // again); with no disk there is nothing to erase, so the
    // install flow — which creates the disk — is the remedy.
    if (engine.failedStep == TXBootStepStorage && engine.dataDiskExists) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"Erase data disk and start fresh" style:UIAlertActionStyleDestructive handler:^(__kindof UIAlertAction *action) {
            (void)action;
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                [strongSelf eraseTapped];
            });
        }]];
    } else {
        [sheet addAction:[UIAlertAction actionWithTitle:@"Reinstall image" style:UIAlertActionStyleDefault handler:^(__kindof UIAlertAction *action) {
            (void)action;
            [TXHaptics warning];
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                [strongSelf tx_beginInstall];
            });
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.logButton;
    sheet.popoverPresentationController.sourceRect = self.logButton.bounds;
    self.bootFailureSheet = sheet;
    [self presentViewController:sheet animated:YES completion:nil];
}

// Manual boot retry: the same three calls as a manual Start
// (see tx_startGuest) — a fresh automatic retry if this boot
// fails, JIT best-effort, then boot on the guest view. Booting
// from Failed is the path the automatic retry already uses (see
// maybeScheduleBootRetry).
- (void)retryBootNow {
    KernEngine *engine = [KernEngine shared];
    if (engine.state != TermXStateFailed) return;
    [engine.flow resetRetry];
    [self autoEnableJITForBoot];
    [engine bootOnView:self.guestView];
}

// The pending Update: Update was chosen while the guest was
// running, and the guest has now actually stopped. Install the new
// image now — the pipeline replaces the image file, which is only
// safe once the guest is off. If the stop itself failed instead,
// drop the pending update: the update sheet offers it again at
// the next stop.
- (void)maybeStartPendingUpdate {
    KernEngine *engine = [KernEngine shared];
    if (!engine.flow.updateAfterStop) return;
    if (engine.state == TermXStateStopped) {
        engine.flow.updateAfterStop = NO;
        [engine.flow resetForInstall];
        TXLogEngine(@"Update: guest stopped, installing the new image");
        [engine installGuestWithCompletion:nil];
    } else if (engine.state == TermXStateFailed) {
        engine.flow.updateAfterStop = NO;
        TXLogEngine(@"Update: the guest failed to stop — update cancelled, it will be offered again");
    }
}

// Present the terminal once the shell is really ready. A short
// beat at full green first, so the user sees every check done. If
// the log screen is open on top, wait until it closes instead of
// yanking it away. If another screen is open, re-arm instead:
// closing it presents the terminal. Coming back from the
// terminal (swipe down from the top edge) does not re-trigger
// this: the user chose to return, and a tap on the card is the
// way back (see tx_openTerminal).
- (void)maybePresentTerminal {
    if ([KernEngine shared].state != TermXStateRunning) return;
    if ([KernEngine shared].flow.terminalPresented) return;
    [KernEngine shared].flow.terminalPresented = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.7 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        KernEngine *engine = [KernEngine shared];
        // Re-check the engine: the guest may have stopped inside
        // the 0.7 s window, and presenting a terminal (cleared) on
        // a stopped guest is wrong. Re-arm terminalPresented so a
        // later Running state can still present once.
        if (engine.state != TermXStateRunning && engine.state != TermXStateSuspended) {
            engine.flow.terminalPresented = NO;
            return;
        }
        if (strongSelf.presentedViewController) {
            UIViewController *presented = strongSelf.presentedViewController;
            // The user tapped Terminal manually inside the 0.7 s
            // window: the terminal is already up, so this
            // presentation is consumed. Re-arming here would
            // re-present (cleared) when the user swipes back down,
            // wiping scrollback.
            if ([presented isKindOfClass:[TerminalViewController class]]) {
                return;
            }
            // Only the Log screen defers the presentation: the
            // shell came up while the user was reading the log, so
            // wait for it to close.
            BOOL isLog = NO;
            if ([presented isKindOfClass:[UINavigationController class]]) {
                isLog = [[(UINavigationController *)presented topViewController] isKindOfClass:[TXLogViewController class]];
            } else {
                isLog = [presented isKindOfClass:[TXLogViewController class]];
            }
            if (isLog) {
                engine.flow.presentAfterLogCloses = YES;
                return;
            }
            // Any other screen: the shell came up while the user
            // was reading it. Re-arm, so closing it presents the
            // terminal — viewDidAppear re-enters here once the
            // flag is clear. The check above guards the manual
            // card-tap race: if the user taps the card before the
            // re-armed run fires, that run sees the terminal
            // already presented and stands down instead of
            // double-presenting.
            engine.flow.terminalPresented = NO;
            return;
        }
        [strongSelf presentTerminalWithClearScreen:YES];
    });
}

// First presentation after a boot clears the boot log from the
// terminal display (clearScreen YES): the user sees a clean screen
// with just the prompt. Returning to the terminal via a card tap
// passes NO, so the scrollback is never wiped. The boot log
// itself is not lost: it stays in guest.log and engine.log.
- (void)presentTerminalWithClearScreen:(BOOL)clearScreen {
    // Any terminal presentation consumes the deferred flag: a
    // manual card tap must not leave it set for a later Log
    // close to fire on.
    [KernEngine shared].flow.presentAfterLogCloses = NO;
    TerminalViewController *terminal = [[TerminalViewController alloc] init];
    terminal.clearScreenOnBoot = clearScreen;
    terminal.modalPresentationStyle = UIModalPresentationFullScreen;
    terminal.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    [self presentViewController:terminal animated:YES completion:nil];
}

// Cancel the in-progress download: stopGuest cancels it (the
// background session saves resume data) and the engine returns to
// Idle; tapping the System image row resumes the install.
- (void)cancelDownloadTapped {
    if ([KernEngine shared].state != TermXStateDownloading) return;
    [[KernEngine shared] stopGuest];
}

// Start anyway (crash sheet): the user chose to boot into
// whatever crashed last time. A manual start earns a fresh
// automatic retry if this boot fails. The crash choice outranks
// the update prompt, so Update waits until after the start.
- (void)tx_startAnyway {
    KernEngine *engine = [KernEngine shared];
    if (!engine.lastSessionCrashed || engine.flow.crashAcknowledged) return;
    if (engine.state != TermXStateReady && engine.state != TermXStateStopped) return;
    [engine.flow acknowledgeCrash];
    [engine.flow resetRetry];
    [self autoEnableJITForBoot];
    [engine bootOnView:self.guestView];
}

// Start fresh (crash sheet): erase the data disk, then boot.
// Erase is the clean path after a crash the saved state may
// have caused — and it stays a manual choice only, never
// automatic.
- (void)tx_startFresh {
    KernEngine *engine = [KernEngine shared];
    if (!engine.lastSessionCrashed || engine.flow.crashAcknowledged) return;
    if (engine.state != TermXStateReady && engine.state != TermXStateStopped) return;
    NSString *error = nil;
    if (![engine eraseDataDiskWithError:&error]) {
        // Do not boot into the same broken disk, and do not hide
        // the choice: the crash sheet presents again once the
        // failure alert is dismissed, so Start anyway is still
        // there. The failure is shown, not just logged, so the
        // user knows the disk is still there.
        TXLogEngine(@"Start fresh: erase failed: %@", error ?: @"?");
        self.crashSheetShown = NO;
        NSString *errorCopy = error;
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf showEraseFailedAlertWithError:errorCopy];
            [strongSelf refresh];
        });
        return;
    }
    TXLogEngine(@"Start fresh: data disk erased after the last run crashed — booting clean");
    [engine.flow acknowledgeCrash];
    [engine.flow resetRetry];
    [self autoEnableJITForBoot];
    [engine bootOnView:self.guestView];
}

// Boot the installed image as-is (the Start pill after a Shut
// Down, and Start in the update sheet). A manual start earns a
// fresh automatic retry if this boot fails. The update stays
// available: updateAvailable is untouched, so the next launch
// (and the next stop) still offers it.
- (void)tx_startGuest {
    KernEngine *engine = [KernEngine shared];
    if (engine.state != TermXStateStopped) return;
    [engine.flow resetRetry];
    [self autoEnableJITForBoot];
    [engine bootOnView:self.guestView];
}

// Update (update sheet): fetch this build's image and swap it
// in for the next boot. The data disk is untouched, and a
// failed update leaves the installed image in place (the
// pipeline swaps only after the new image verifies). The sheet
// presents while stopped, so the install starts at once; the
// running branch stays for completeness — a running guest must
// stop first, and the install starts from the poll tick once
// the state actually reaches Stopped (see
// maybeStartPendingUpdate).
- (void)tx_startUpdate {
    KernEngine *engine = [KernEngine shared];
    if (!engine.updateAvailable) return;
    if (engine.state == TermXStateRunning || engine.state == TermXStateSuspended) {
        engine.flow.updateAfterStop = YES;
        TXLogEngine(@"Update: stopping the guest first");
        [engine stopGuest];
        return;
    }
    if (engine.state != TermXStateStopped) return;
    [engine.flow resetForInstall];
    [engine installGuestWithCompletion:nil];
}

// Begin (or resume) the install: from the storage picker's
// auto-presentation, a tap on the System image row, and the
// boot-failure sheet's Reinstall. The install resets the
// automatic flow, so the Ready state it ends in boots by itself
// (see maybeAutoBoot), and a boot failure after it gets its one
// automatic retry. Storage is asked at install time: a new data
// disk is created by this install, so this is the moment the
// size matters. When a disk already exists it is reused at its
// own size, so there is nothing to ask and the install starts
// at once.
- (void)tx_beginInstall {
    KernEngine *engine = [KernEngine shared];
    if (engine.state != TermXStateIdle && engine.state != TermXStateFailed) return;
    if ([[NSFileManager defaultManager] fileExistsAtPath:engine.dataDiskPath]) {
        [engine.flow resetForInstall];
        [engine installGuestWithCompletion:nil];
        return;
    }
    [self askDataDiskSizeThenInstall];
}

// Back to the terminal after swiping down from it (a tap on
// the card, or the Startup row's Open terminal action).
// maybePresentTerminal does not re-present here —
// terminalPresented is already YES from the first
// auto-presentation — so this is the way back. No clear:
// returning must not wipe the scrollback.
- (void)tx_openTerminal {
    TermXState state = [KernEngine shared].state;
    if (state != TermXStateRunning && state != TermXStateSuspended) return;
    [self presentTerminalWithClearScreen:NO];
}

// VoiceOver custom actions on the rows (see setRow:).
- (BOOL)tx_customCancelDownload {
    [self tx_presentCancelDownloadSheet];
    return YES;
}

- (BOOL)tx_customInstall {
    [self tx_beginInstall];
    return YES;
}

- (BOOL)tx_customOpenTerminal {
    [self tx_openTerminal];
    return YES;
}

- (BOOL)tx_customBootOptions {
    self.bootFailureSheetShown = NO;
    [self maybePresentBootFailureSheet];
    return YES;
}

// Ask how much storage the new data disk gets, then install. The
// guest RAM is automatic (the full RAM iOS gives the app), so only
// storage is asked. Default 2 GiB. The choice is stored and the
// install creates the disk at that size; Cancel installs nothing.
- (void)askDataDiskSizeThenInstall {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Data disk size"
                                                                   message:@"How much storage should the guest keep for your files and installs? A bigger disk holds more, a smaller one leaves more free on your phone."
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    NSArray<NSNumber *> *sizes = @[@2, @4, @8, @16, @32];
    __weak typeof(self) weakSelf = self;
    for (NSNumber *size in sizes) {
        NSString *title = [NSString stringWithFormat:@"%@ GB", size];
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(__kindof UIAlertAction *action) {
            (void)action;
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [TXHaptics selection];
            [KernEngine setDataDiskGiB:[size integerValue]];
            TXLogEngine(@"Data disk size set to %@ GiB for this install", size);
            [[KernEngine shared].flow resetForInstall];
            [[KernEngine shared] installGuestWithCompletion:nil];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.cardView;
    sheet.popoverPresentationController.sourceRect = self.cardView.bounds;
    self.storagePickerShownThisAppearance = YES;
    [TXHaptics impactLight];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)showEraseFailedAlertWithError:(NSString *)error {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Couldn't erase the data disk"
                                                                   message:error ?: @"The data disk could not be erased."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)eraseTapped {
    // The user has chosen a different remedy: cancel the pending
    // automatic boot retry, so it cannot fire while the erase
    // confirmation is open and turn the confirmed erase into a
    // "stop the guest before erasing" refusal. Marking the retry
    // used stops the pending block (see maybeScheduleBootRetry)
    // and blocks a new schedule; a manual Start or Install
    // re-arms it (see resetRetry).
    [KernEngine shared].flow.bootRetryUsed = YES;
    [KernEngine shared].flow.bootRetryScheduled = NO;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Erase data disk?"
                                                                   message:@"This deletes everything saved in the guest — installed packages, files, all of it. The Debian system image is untouched, and the next boot starts with a fresh, empty data disk."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Erase" style:UIAlertActionStyleDestructive handler:^(__kindof UIAlertAction *action) {
        (void)action;
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [TXHaptics warning];
        NSString *error = nil;
        if (![[KernEngine shared] eraseDataDiskWithError:&error]) {
            // A silent log line is not enough: the user tapped
            // Erase expecting the disk gone, so say so on screen.
            // Async: this handler runs while the confirmation alert
            // itself is dismissing, so present after it is gone.
            TXLogEngine(@"Erase data disk failed: %@", error ?: @"?");
            NSString *errorCopy = error;
            dispatch_async(dispatch_get_main_queue(), ^{
                [strongSelf showEraseFailedAlertWithError:errorCopy];
            });
        } else {
            // The erase leaves the state Failed with no disk, so
            // the remedy changed: let the boot-failure sheet
            // present again (now offering Reinstall) instead of
            // leaving a Failed window with no way forward.
            strongSelf.bootFailureSheetShown = NO;
        }
        [strongSelf refresh];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)logTapped {
    TXLogViewController *logVC = [[TXLogViewController alloc] init];
    logVC.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(logDoneTapped)];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:logVC];
    // On iPad the sheet can be swipe-dismissed instead of Done:
    // the delegate below handles that path the same way.
    nav.presentationController.delegate = self;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)logDoneTapped {
    __weak typeof(self) weakSelf = self;
    [self dismissViewControllerAnimated:YES completion:^{
        // The shell came up while the log was open: go to the
        // terminal now — but only if the guest is still up. If it
        // stopped while the log was open, there is no terminal to
        // go to.
        if ([KernEngine shared].flow.presentAfterLogCloses) {
            [KernEngine shared].flow.presentAfterLogCloses = NO;
            TermXState state = [KernEngine shared].state;
            if (state == TermXStateRunning || state == TermXStateSuspended) {
                [weakSelf presentTerminalWithClearScreen:YES];
            }
        }
    }];
}

// Swipe-dismissed Log sheet (iPad page sheet has no Done tap):
// the same deferred presentation as logDoneTapped, and the same
// state re-check. The decision sheets never set the flag, so
// nothing fires for them.
- (void)presentationControllerDidDismiss:(UIPresentationController *)presentationController {
    UIViewController *presented = presentationController.presentedViewController;
    UIViewController *top = presented;
    if ([presented isKindOfClass:[UINavigationController class]]) {
        top = [(UINavigationController *)presented topViewController];
    }
    BOOL isLog = [top isKindOfClass:[TXLogViewController class]];
    if (!isLog) return;
    if ([KernEngine shared].flow.presentAfterLogCloses) {
        [KernEngine shared].flow.presentAfterLogCloses = NO;
        TermXState state = [KernEngine shared].state;
        if (state == TermXStateRunning || state == TermXStateSuspended) {
            [self presentTerminalWithClearScreen:YES];
        }
    }
}

@end
