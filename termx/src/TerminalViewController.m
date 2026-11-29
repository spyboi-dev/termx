// TerminalViewController implementation. See the header.
//
// The terminal screen follows NewTerm 3's model (hbang/NewTerm, Apache-2.0):
// a scrolling terminal, system monospace font, and the keyboard toolbar
// above the software keyboard: Ctrl (toggle), Alt (toggle), Esc, Tab,
// More (toggle), Paste, and four separate arrow keys on the primary row;
// Home, End, PgUp, PgDn, Del, Copy and Fn (toggle) on the secondary row;
// F1-F12 on a horizontally scrolling Fn row. Alt prefixes ESC to the
// next input, the standard terminal behaviour (Emacs, tmux, readline).
// The terminal itself is Ghostty (libghostty) now, not the old hand-
// rolled vt.c + UITextView: TXGhosttyView owns the Ghostty surface and
// renders it with Metal, so rich TUIs (OpenCode, tmux, vim) render
// correctly. The shell itself lives in the guest, never on iOS: typed
// input goes through Ghostty to the guest console, guest output feeds
// the Ghostty surface.
// The engine buffers console output from boot and the terminal replays
// it on presentation, so the boot log and the login prompt are visible
// even though the terminal only exists 0.7 s after the shell is ready.
// There is no top bar on this screen: the two floating glass
// buttons (panel, +) are the only chrome, the startup screen is
// the control centre, and a swipe down from the top edge returns
// to it.
//
// The look is the shared TXTheme: a pure black background with
// soft-white text, and one 14 pt monospace font.
// SPDX-License-Identifier: GPL-2.0-or-later
#import "TerminalViewController.h"

#import "KernEngine.h"
#import "TXConfig.h"
#import "TXGhosttyView.h"
#import "TXLog.h"
#import "TXTerminalTheme.h"
#import "TXAboutViewController.h"
#import "TXLocalhostDetailViewController.h"
#import "TXLogViewController.h"
#import "TXSettingsViewController.h"
#import "TXTerminalSessionManager.h"
#import "TXTheme.h"

@interface TerminalViewController () <KernEngineDelegate, UITextFieldDelegate, UIGestureRecognizerDelegate, TXTerminalSessionManagerDelegate, UIDocumentPickerDelegate, UIEditMenuInteractionDelegate>
// Chrome helpers (Sessions section): haptics.
- (void)chromeLightHaptic;
- (void)chromeMediumHaptic;
- (void)chromeSelectionHaptic;
// Sidebar helpers (Sessions section): a dark circular button and
// a nav row, the Grok sidebar's shapes.
- (UIButton *)tx_sidebarCircleButtonWithSymbol:(NSString *)symbol action:(SEL)action;
- (UIButton *)tx_sidebarNavRowWithSymbol:(NSString *)symbol title:(NSString *)title action:(SEL)action;
// Edge fades (the scroll edge effect): build the top/bottom
// fade strips and recolor them when the theme changes. Each
// strip is a TXEdgeFadeView drawing a vertical gradient in
// drawRect; there is no blur, no gradient layer, no mask and
// no image, because none of those ever painted on device.
- (void)tx_buildEdgeFades;
- (void)tx_updateEdgeFadeColors;
- (void)tx_logEdgeFadeState:(NSString *)label;
@end

// The scroll edge fade, drawn directly in drawRect: with the
// exact theme background color and varying alpha. No UIImage:
// the d4d737e image clamped the gradient RGB to 4/255 so the
// image data was never all zeros, and on the iPhone OLED the
// strip's opaque part (RGB 4,4,4, pixels on) read lighter than
// the terminal background (pure black, pixels off), so the strip
// showed as a visible band even with no text behind it. Drawing
// in drawRect uses the exact background color, so the strip's
// opaque part is exactly the terminal background and the strip
// is invisible with no text behind it, like ChatGPT's fade.
// The alpha lives in the layer's own pixels and is applied by
// Core Animation at compositing time, so there is no image
// alpha to drop for black. `locations` and `alphas` have the
// same count; the gradient runs top to bottom.
@interface TXEdgeFadeView : UIView
@property (nonatomic, strong) UIColor *fadeColor;
@property (nonatomic, copy) NSArray<NSNumber *> *locations;
@property (nonatomic, copy) NSArray<NSNumber *> *alphas;
@end

@implementation TXEdgeFadeView

- (instancetype)init {
    self = [super init];
    if (self) {
        // Non-opaque with a clear background, so the alpha in
        // drawRect is preserved in the layer and the view blends
        // over the terminal instead of painting a solid rect.
        // Redraw on bounds change (rotation, keyboard) so the
        // gradient always spans the strip's current height.
        self.opaque = NO;
        self.backgroundColor = [UIColor clearColor];
        self.contentMode = UIViewContentModeRedraw;
        self.userInteractionEnabled = NO;
    }
    return self;
}

- (void)drawRect:(CGRect)rect {
    (void)rect;
    if (!self.fadeColor || self.locations.count < 2 || self.alphas.count != self.locations.count) return;
    CGFloat r = 0, g = 0, b = 0, a = 1;
    if (![self.fadeColor getRed:&r green:&g blue:&b alpha:&a]) {
        // getRed: fails for colors outside the RGB space (a
        // pattern or grayscale color); fall back to black, the
        // default theme background.
        r = g = b = 0;
    }
    CGContextRef cg = UIGraphicsGetCurrentContext();
    if (!cg) return;
    CGFloat w = CGRectGetWidth(self.bounds);
    CGFloat h = CGRectGetHeight(self.bounds);
    if (w <= 0 || h <= 0) return;
    // Row by row, 1 pt tall each, alpha interpolated between the
    // stops. The same row-by-row fill the old image used, but
    // drawn straight into the layer instead of baked into a
    // UIImage, so the exact color is kept with no clamp.
    for (CGFloat y = 0; y < h; y += 1) {
        CGFloat t = y / h;
        CGFloat alpha = [self.alphas.lastObject doubleValue];
        for (NSUInteger i = 1; i < self.locations.count; i++) {
            if (t <= [self.locations[i] doubleValue]) {
                CGFloat t0 = [self.locations[i - 1] doubleValue];
                CGFloat t1 = [self.locations[i] doubleValue];
                CGFloat a0 = [self.alphas[i - 1] doubleValue];
                CGFloat a1 = [self.alphas[i] doubleValue];
                alpha = (t1 > t0) ? a0 + (a1 - a0) * (t - t0) / (t1 - t0) : a1;
                break;
            }
        }
        CGContextSetRGBFillColor(cg, r, g, b, alpha);
        CGContextFillRect(cg, CGRectMake(0, y, w, 1));
    }
}

@end

// The sidebar's status banner: a blue gradient card, the Grok
// Premium Offer card's shape in TermX's terms — the guest's
// identity (Debian 13, Linux 6.18, tmux) instead of a promo, and
// its button opens the engine log instead of claiming an offer.
// The gradient is drawn in drawRect like the edge fades, not a
// CAGradientLayer, so it always spans the card with no frame
// syncing to keep up. The corner radius is on the layer; the
// view clips to it.
@interface TXSidebarBannerView : UIView
@end

@implementation TXSidebarBannerView

- (instancetype)init {
    self = [super init];
    if (self) {
        self.opaque = NO;
        self.backgroundColor = [UIColor clearColor];
        self.contentMode = UIViewContentModeRedraw;
        self.userInteractionEnabled = NO;
        self.layer.cornerRadius = 24;
        self.layer.masksToBounds = YES;
    }
    return self;
}

- (void)drawRect:(CGRect)rect {
    (void)rect;
    CGContextRef cg = UIGraphicsGetCurrentContext();
    if (!cg) return;
    CGFloat w = CGRectGetWidth(self.bounds);
    CGFloat h = CGRectGetHeight(self.bounds);
    if (w <= 0 || h <= 0) return;
    // Deep blue at the bottom, brighter blue at the top, the
    // Premium Offer card's gradient: #1D4ED8 to #3B82F6.
    CGFloat top[4] = {59.0 / 255, 130.0 / 255, 246.0 / 255, 1};
    CGFloat bottom[4] = {29.0 / 255, 78.0 / 255, 216.0 / 255, 1};
    for (CGFloat y = 0; y < h; y += 1) {
        CGFloat t = y / h;
        CGFloat r = bottom[0] + (top[0] - bottom[0]) * (1 - t);
        CGFloat g = bottom[1] + (top[1] - bottom[1]) * (1 - t);
        CGFloat b = bottom[2] + (top[2] - bottom[2]) * (1 - t);
        CGContextSetRGBFillColor(cg, r, g, b, 1);
        CGContextFillRect(cg, CGRectMake(0, y, w, 1));
    }
}

@end

static const uint8_t kFnBytes[12][6] = {
    {0x1B, 'O', 'P'}, {0x1B, 'O', 'Q'}, {0x1B, 'O', 'R'}, {0x1B, 'O', 'S'},
    {0x1B, '[', '1', '5', '~'}, {0x1B, '[', '1', '7', '~'},
    {0x1B, '[', '1', '8', '~'}, {0x1B, '[', '1', '9', '~'},
    {0x1B, '[', '2', '0', '~'}, {0x1B, '[', '2', '1', '~'},
    {0x1B, '[', '2', '3', '~'}, {0x1B, '[', '2', '4', '~'},
};
static const size_t kFnLens[12] = {3, 3, 3, 3, 5, 5, 5, 5, 5, 5, 5, 5};

// The hidden field that owns the software keyboard. A plain
// UITextField swallows the delete key when it is empty: UIKit calls
// deleteBackward on the field instead of consulting the delegate,
// and the default implementation has nothing to delete, so no byte
// ever reaches the guest. This app never stores text in the field
// (the delegate returns NO for every change), so the field is always
// empty and backspace silently did nothing. The subclass intercepts
// deleteBackward and reports it, so one keypress sends exactly one
// DEL (0x7F, the Linux console erase character).
@interface TXTerminalInputField : UITextField
@property (nonatomic, copy) void (^onDeleteBackward)(void);
@end

@implementation TXTerminalInputField
- (void)deleteBackward {
    // No [super deleteBackward]: the field is intentionally kept
    // empty, so there is nothing for super to delete, and calling it
    // would route through the delegate's backspace branch as well and
    // send a second DEL for the same keypress.
    if (self.onDeleteBackward) self.onDeleteBackward();
}
@end

// Label with text insets, for the guest-dead notice pill: the text
// sits 12 pt from the sides and 8 pt from the top and bottom instead
// of flush against the pill's edges.
@interface TXPaddedLabel : UILabel
@end

@implementation TXPaddedLabel
- (void)drawTextInRect:(CGRect)rect {
    [super drawTextInRect:UIEdgeInsetsInsetRect(rect, UIEdgeInsetsMake(8, 12, 8, 12))];
}
- (CGSize)intrinsicContentSize {
    CGSize size = [super intrinsicContentSize];
    return CGSizeMake(size.width + 24, size.height + 16);
}
@end

// Liquid Glass for the custom views that really need it: the
// key row toolbar. Apple's doc says standard bars and buttons pick
// up Liquid Glass automatically, and custom backgrounds only
// interfere — so the buttons inside a glass surface are plain
// icons, never glass buttons of their own, and a button standing
// alone over the terminal is a glass button itself:
// glass on glass is the double ring the user saw (a glass
// container's edge plus the button's own glass edge). The key row
// is one glass surface; the icons on top of it are plain. The
// glass is the toolbar's background; the keys on top of it are
// plain circles, no glass. The sidebar is not glass any more:
// it is pure black, the Grok sidebar's shape.
static UIVisualEffectView *TXLiquidGlassEffectView(void) {
    UIGlassEffect *effect = [UIGlassEffect effectWithStyle:UIGlassEffectStyleRegular];
    UIVisualEffectView *effectView = [[UIVisualEffectView alloc] initWithEffect:effect];
    effectView.translatesAutoresizingMaskIntoConstraints = NO;
    return effectView;
}

@implementation TerminalViewController {
    KernEngine *_engine;
    TXGhosttyView *_output;
    TXTerminalInputField *_input;
    UIButton *_ctrlButton;
    UIButton *_altButton;
    UIButton *_moreButton;
    UIButton *_fnButton;
    BOOL _ctrlLatched;
    BOOL _altLatched;
    UIStackView *_secondaryRow;
    UIScrollView *_fnRow;
    NSLayoutConstraint *_toolbarBottom;
    UIView *_toolbar; // the key-row bar; the grid runs behind it
    BOOL _didClearScreenOnBoot; // clear-on-boot already done for this terminal instance
    CGPoint _exitPanStart; // where the top-edge exit drag began
    BOOL _exitPanBeganAtBottom; // the terminal was at the bottom when the exit drag began
    // Long-press text selection: the gesture, the edit menu it
    // opens, the point the menu anchors to, and whether a
    // selection drag (hold, then drag to extend) is in progress.
    UILongPressGestureRecognizer *_selectionLongPress;
    UIEditMenuInteraction *_selectionMenuInteraction;
    CGPoint _selectionMenuPoint;
    BOOL _selectionDragActive;
    // Edge fades (the scroll edge effect): the fade strips at
    // the top and bottom of the terminal, where scrolling text
    // disappears into the fade instead of being cut sharply.
    // Each is a TXEdgeFadeView drawing a vertical gradient in
    // drawRect (theme background, opaque at the outer edge,
    // fading to transparent). No blur: the UIVisualEffectView
    // blur never painted on device — its maskView kept a zero
    // frame (a mask view lives outside the view hierarchy and
    // is not auto-sized by Auto Layout), so the blur was fully
    // masked out, and a blur cannot reliably sample the Ghostty
    // Metal layer's backdrop anyway. No gradient image either:
    // the image clamped the RGB to 4/255, and on the OLED that
    // read lighter than the pure-black terminal background, so
    // the strip showed as a visible band with no text behind it.
    UIView *_topEdgeFade; // the top strip's container
    UIView *_bottomEdgeFade; // the bottom strip's container
    TXEdgeFadeView *_topEdgeFadeView; // the fade gradient view
    TXEdgeFadeView *_bottomEdgeFadeView;
    NSTimer *_repeatTimer; // arrow key repeat (NewTerm 2.4: hold to repeat)
    ghostty_input_key_e _repeatKey; // the arrow key being repeated
    UIImpactFeedbackGenerator *_keyHaptic;  // light tap on key presses
    UIImpactFeedbackGenerator *_bellHaptic; // medium tap when the guest rings BEL
    UIImpactFeedbackGenerator *_chromeLightHaptic; // light tap on chrome buttons
    UIImpactFeedbackGenerator *_chromeMediumHaptic; // medium tap on session create/close
    UISelectionFeedbackGenerator *_chromeSelectionHaptic; // selection: session switch, sidebar toggle
    UIButton *_copyButton; // secondary-row Copy, kept so onCopyAll can show "Copied"
    UILabel *_guestStatusLabel; // "Guest stopped/failed" notice over the terminal
    NSUInteger _copyFeedbackGeneration; // Copy taps, so a later tap's "Copied" is not cut short by an earlier tap's timer
    // Multiple windows: the floating top buttons and the sidebar.
    // The sidebar is the Grok sidebar's shape — full-screen, pure
    // black, profile row on top, guest status banner, nav rows,
    // the window list, and a bottom bar with Settings, search and
    // a new-window button — not the old 300 pt glass panel.
    TXTerminalSessionManager *_sessionManager;
    UIView *_sidebarView; // full width, slides in from the left
    UIStackView *_sidebarSessionStack; // window cards, rebuilt on change
    NSLayoutConstraint *_sidebarLeadingConstraint; // -width when closed, 0 open
    NSLayoutConstraint *_sidebarBottomBarBottomConstraint; // lifts over the keyboard while searching
    UITextField *_sidebarSearchField; // filters the window list
    NSString *_sidebarSearchText; // current filter, nil/empty means all windows
    UIView *_sidebarBottomBar; // gear, search, new-window: the swipe-to-close guard
    BOOL _sidebarVisible;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    // The root view is the theme's background color, not black:
    // it shows through behind the key row and the strip behind
    // the floating top buttons, so those areas follow the terminal
    // color instead of staying black when the theme changes.
    self.view.backgroundColor = TXTerminalThemeBackgroundColor();
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(terminalThemeDidChange:)
                                                 name:TXTerminalThemeDidChangeNotification
                                               object:nil];
    // The sidebar's search keyboard lifts the bottom bar above it
    // (tx_sidebarKeyboardWillShow/Hide); removed with everything
    // else in dealloc, which removes all observers for self.
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(tx_sidebarKeyboardWillShow:)
                                                 name:UIKeyboardWillShowNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(tx_sidebarKeyboardWillHide:)
                                                 name:UIKeyboardWillHideNotification
                                               object:nil];
    _keyHaptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [_keyHaptic prepare];
    _bellHaptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [_bellHaptic prepare];
    // Chrome haptics (top buttons, sidebar, Settings): created once and
    // prepared after each use, so the tap lands with no delay.
    _chromeLightHaptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [_chromeLightHaptic prepare];
    _chromeMediumHaptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [_chromeMediumHaptic prepare];
    _chromeSelectionHaptic = [[UISelectionFeedbackGenerator alloc] init];
    [_chromeSelectionHaptic prepare];

    _engine = [KernEngine shared];

    // The terminal itself: a Ghostty surface. Ghostty renders with
    // Metal into this view, so there is no text view, no flush timer
    // and no VT grid here any more — the old vt.c rendering is gone.
    // It starts at the top of the screen: there is no bar above it
    // any more.
    _output = [[TXGhosttyView alloc] init];
    _output.translatesAutoresizingMaskIntoConstraints = NO;
    // VoiceOver: the output is the terminal itself, not a text field.
    _output.accessibilityLabel = @"Terminal output";
    _output.accessibilityHint = @"Shows the terminal output. Tap to focus the keyboard.";
    // Bytes the terminal wants to send to the guest go to the
    // engine. The engine is a singleton, so capturing it (not self)
    // cannot make a retain cycle.
    KernEngine *engine = _engine;
    _output.onOutput = ^(NSData *data) {
        [engine sendConsoleInput:data];
    };
    __weak typeof(self) weakSelf = self;
    _output.onBell = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf->_bellHaptic impactOccurred];
        [strongSelf->_bellHaptic prepare];
    };
    [self.view addSubview:_output];

    // The edge fades (the scroll edge effect) go over the
    // terminal and under the floating buttons and the key row,
    // so they are added here, right after the terminal and
    // before any other chrome. Their outer constraints are set
    // with the rest of the layout below (the bottom one anchors
    // to the toolbar, which does not exist yet).
    [self tx_buildEdgeFades];

    // Top buttons: two standalone circular glass buttons floating
    // over the terminal, the ChatGPT app's top UI — no pill, no
    // bar, nothing connecting them. ChatGPT has a circular menu
    // button on the left and a separate pill on the right; TermX
    // has the panel button on the left and the + on the right,
    // each its own glass circle, 44 pt, 16 pt in from the screen
    // edge, 8 pt below the status bar. Each button IS its own
    // glass (glassButtonConfiguration): there is no glass
    // container behind them, so a plain icon would be invisible
    // over the terminal, and a glass button inside a glass
    // container would double the ring. The Ghostty view starts
    // below them, so the prompt is never covered; the root view
    // behind is the theme color, so the top reads as the
    // terminal extending to the top. No title up here: the
    // session name shows in the sidebar cards.
    UIButton *panelButton = [self glassCircleButtonWithSymbol:@"sidebar.left" action:@selector(onToggleSidebar)];
    panelButton.accessibilityLabel = @"Sessions";
    panelButton.accessibilityHint = @"Shows the session list.";
    [self.view addSubview:panelButton];
    UIButton *addButton = [self glassCircleButtonWithSymbol:@"plus" action:@selector(onNewSession)];
    addButton.accessibilityLabel = @"New session";
    addButton.accessibilityHint = @"Opens a new terminal window.";
    [self.view addSubview:addButton];
    UILayoutGuide *topSafe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [panelButton.topAnchor constraintEqualToAnchor:topSafe.topAnchor constant:8],
        [panelButton.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [addButton.topAnchor constraintEqualToAnchor:topSafe.topAnchor constant:8],
        [addButton.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],
    ]];

    // Replay the console output from before this screen existed, and
    // take over live delivery, in one atomic step: the engine sets
    // the delegate and returns the buffered output under the same
    // lock, so a chunk arriving in this window is fed exactly once.
    // The old order (set the delegate, then read the snapshot) fed
    // such a chunk twice — once live, once in the snapshot.
    NSData *backlog = [_engine beginConsoleDeliveryWithDelegate:self];
    // Replay the console output from before this screen existed: the
    // engine's delegate is nil until here, so the boot log and the
    // login prompt printed during boot would otherwise never reach
    // the view and the terminal would start black. Ghostty takes the
    // whole buffer in one feed; output fed before the surface is
    // sized is buffered by the view and flushed on first layout.
    // Replay, not live: the boot log holds DSR/DA queries the guest
    // sent while booting, and answering them live sends a second set
    // of CPR/DA replies that land in the shell as typed input.
    if (backlog.length) {
        [_output feedGuestOutputReplay:backlog];
    }

    // Hidden field that owns the software keyboard.
    _input = [[TXTerminalInputField alloc] init];
    _input.onDeleteBackward = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf) [strongSelf sendBackspace];
    };
    _input.delegate = self;
    _input.autocorrectionType = UITextAutocorrectionTypeNo;
    _input.autocapitalizationType = UITextAutocapitalizationTypeNone;
    _input.returnKeyType = UIReturnKeyDefault;
    [self.view addSubview:_input];

    // The keyboard toolbar, NewTerm's model: the key rows riding
    // above the software keyboard. A floating bar, 8 pt in from
    // the screen edges, so it floats over the terminal instead of
    // being a solid black bar attached to the bottom. The bar's
    // background is the same Liquid Glass as the sidebar, so the
    // terminal text shows through it (dimmed by the glass) and the
    // bottom fade eases the text into it; the keys on it are the
    // circular glass buttons. The Ghostty view is full-screen and
    // the grid fills it to the bottom edge, so the text scrolls
    // behind the bar — the scrollback goes behind the keys, and
    // the prompt, on the grid's last row, sits behind the bar at
    // rest, visible through the glass (dimmed). The viewport
    // cannot hold it above the bar (clamped at the bottom, see
    // TXGhosttyView.h); that would need a viewport bottom inset
    // in Ghostty itself. It is a container, not an element:
    // VoiceOver reads the key buttons inside it, not the bar.
    UIView *toolbar = [[UIView alloc] init];
    _toolbar = toolbar;
    toolbar.backgroundColor = [UIColor clearColor];
    toolbar.translatesAutoresizingMaskIntoConstraints = NO;
    toolbar.layer.cornerRadius = 26;
    toolbar.clipsToBounds = YES;
    toolbar.isAccessibilityElement = NO;
    [self.view addSubview:toolbar];

    // The bar's background is Liquid Glass (the same helper as
    // the sidebar), so the terminal text shows through the key
    // row instead of the bar reading as a solid dark strip: the
    // grid fills the view to the bottom edge and the text scrolls
    // behind the bar, dimmed by the glass and eased by the bottom
    // fade. It takes no touches (the keys on top of it do), and
    // it is pinned to the bar's edges, so it grows with the bar
    // when the Fn or secondary row opens. The bar stays a row of
    // separate circular glass keys over this surface — not a solid
    // bar and not a pill — and the keys keep their own glass.
    UIVisualEffectView *toolbarGlass = TXLiquidGlassEffectView();
    toolbarGlass.userInteractionEnabled = NO;
    [toolbar addSubview:toolbarGlass];
    [NSLayoutConstraint activateConstraints:@[
        [toolbarGlass.topAnchor constraintEqualToAnchor:toolbar.topAnchor],
        [toolbarGlass.leadingAnchor constraintEqualToAnchor:toolbar.leadingAnchor],
        [toolbarGlass.trailingAnchor constraintEqualToAnchor:toolbar.trailingAnchor],
        [toolbarGlass.bottomAnchor constraintEqualToAnchor:toolbar.bottomAnchor],
    ]];

    UIStackView *rows = [[UIStackView alloc] init];
    rows.translatesAutoresizingMaskIntoConstraints = NO;
    rows.axis = UILayoutConstraintAxisVertical;
    rows.spacing = 6;
    [toolbar addSubview:rows];

    // Fn row (hidden until Fn is toggled): F1-F12, horizontally scrolling.
    _fnRow = [[UIScrollView alloc] init];
    _fnRow.translatesAutoresizingMaskIntoConstraints = NO;
    _fnRow.showsHorizontalScrollIndicator = NO;
    UIStackView *fnStack = [[UIStackView alloc] init];
    fnStack.translatesAutoresizingMaskIntoConstraints = NO;
    fnStack.axis = UILayoutConstraintAxisHorizontal;
    fnStack.spacing = 4;
    fnStack.distribution = UIStackViewDistributionEqualSpacing;
    fnStack.alignment = UIStackViewAlignmentCenter;
    [_fnRow addSubview:fnStack];
    for (int i = 0; i < 12; i++) {
        NSString *title = [NSString stringWithFormat:@"f%d", i + 1];
        UIButton *b = [self keyButton:title];
        NSData *data = [NSData dataWithBytes:kFnBytes[i] length:kFnLens[i]];
        [b addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
            (void)action;
            // Weak capture: the button retains the action, the action
            // retains this block, and a strong self here would retain
            // the VC — a cycle dealloc never breaks. Same pattern as
            // the arrow-repeat timer.
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf sendTextData:data];
        }] forControlEvents:UIControlEventTouchUpInside];
        [fnStack addArrangedSubview:b];
    }
    // Pin to the content layout guide, not the frame: the twelve
    // F-keys are wider than the screen (~452 pt), so pinning to the
    // frame forced the stack to the scroll view's width and squeezed
    // every key. Pinned to the content guide the stack sizes to its
    // buttons and the row scrolls horizontally, which is what the
    // scroll view is for.
    [NSLayoutConstraint activateConstraints:@[
        [fnStack.leadingAnchor constraintEqualToAnchor:_fnRow.contentLayoutGuide.leadingAnchor constant:6],
        [fnStack.trailingAnchor constraintEqualToAnchor:_fnRow.contentLayoutGuide.trailingAnchor constant:-6],
        [fnStack.topAnchor constraintEqualToAnchor:_fnRow.contentLayoutGuide.topAnchor],
        [fnStack.bottomAnchor constraintEqualToAnchor:_fnRow.contentLayoutGuide.bottomAnchor],
        [fnStack.heightAnchor constraintEqualToConstant:TXConfigKeyRowHeightPt],
    ]];
    _fnRow.hidden = YES;
    [rows addArrangedSubview:_fnRow];

    // Secondary row (hidden until More is toggled): Home End PgUp PgDn Del Copy Fn.
    // Same circles as the primary row, spaced evenly across the
    // row — seven keys in the same width, so the gaps are wider.
    _secondaryRow = [[UIStackView alloc] init];
    _secondaryRow.translatesAutoresizingMaskIntoConstraints = NO;
    _secondaryRow.axis = UILayoutConstraintAxisHorizontal;
    _secondaryRow.spacing = 4;
    _secondaryRow.distribution = UIStackViewDistributionEqualSpacing;
    _secondaryRow.alignment = UIStackViewAlignmentCenter;
    [self addKey:_secondaryRow title:@"home" bytes:"\x1B[H" length:3];
    [self addKey:_secondaryRow title:@"end" bytes:"\x1B[F" length:3];
    [self addKey:_secondaryRow title:@"pgup" bytes:"\x1B[5~" length:4];
    [self addKey:_secondaryRow title:@"pgdn" bytes:"\x1B[6~" length:4];
    [self addKey:_secondaryRow title:@"del" bytes:"\x1B[3~" length:4];
    // Copy: the visible screen to the clipboard, so copying does not
    // depend only on a long-press menu. (The old whole-transcript
    // copy needs the scrollback, which Ghostty does not expose yet;
    // see onCopyAll.)
    _copyButton = [self keyButton:@"copy"];
    // Not "Sends this key to the terminal": Copy sends nothing, it
    // copies the visible screen to the clipboard.
    _copyButton.accessibilityHint = @"Copies the visible screen.";
    [_copyButton addTarget:self action:@selector(onCopyAll) forControlEvents:UIControlEventTouchUpInside];
    [_secondaryRow addArrangedSubview:_copyButton];
    _fnButton = [self keyButton:@"fn"];
    [_fnButton addTarget:self action:@selector(onFn) forControlEvents:UIControlEventTouchUpInside];
    _fnButton.accessibilityHint = @"Shows or hides the function key row.";
    [_secondaryRow addArrangedSubview:_fnButton];
    _secondaryRow.hidden = YES;
    [rows addArrangedSubview:_secondaryRow];

    // Primary row: Ctrl Alt Esc Tab More Paste ... four arrows ...
    // hide-keyboard. Eleven circles, all the same size, all icons
    // — no words (see keyButton). The diameter is the largest that
    // fits all 11 in one row (see keyCircleDiameter); the stack
    // spaces them evenly at 4 pt gaps. Paste is a clipboard icon,
    // not the word: the word took the most width in the row, and
    // the icon reads just as clearly.
    UIStackView *primary = [[UIStackView alloc] init];
    primary.translatesAutoresizingMaskIntoConstraints = NO;
    primary.axis = UILayoutConstraintAxisHorizontal;
    primary.spacing = 4;
    primary.distribution = UIStackViewDistributionEqualSpacing;
    primary.alignment = UIStackViewAlignmentCenter;
    _ctrlButton = [self keyButton:@"ctrl"];
    [_ctrlButton addTarget:self action:@selector(onCtrl) forControlEvents:UIControlEventTouchUpInside];
    _ctrlButton.accessibilityHint = @"Toggles the Control modifier for the next key.";
    [primary addArrangedSubview:_ctrlButton];
    _altButton = [self keyButton:@"alt"];
    [_altButton addTarget:self action:@selector(onAlt) forControlEvents:UIControlEventTouchUpInside];
    _altButton.accessibilityHint = @"Toggles the Alt modifier for the next key. Alt plus a key sends Escape followed by that key.";
    [primary addArrangedSubview:_altButton];
    [self addGhosttyKey:primary title:@"esc" key:GHOSTTY_KEY_ESCAPE];
    [self addGhosttyKey:primary title:@"tab" key:GHOSTTY_KEY_TAB];
    _moreButton = [self keyButton:@"more"];
    [_moreButton addTarget:self action:@selector(onMore) forControlEvents:UIControlEventTouchUpInside];
    _moreButton.accessibilityHint = @"Shows or hides the second key row.";
    [primary addArrangedSubview:_moreButton];
    // Paste: the clipboard icon (the icon itself is picked in
    // keyButton). Same action, same chunked paste, same haptics
    // as before.
    UIButton *pasteButton = [self keyButton:@"paste"];
    pasteButton.accessibilityHint = @"Pastes the clipboard into the terminal.";
    [pasteButton addTarget:self action:@selector(onPaste) forControlEvents:UIControlEventTouchUpInside];
    [primary addArrangedSubview:pasteButton];
    // Arrows: four separate circular buttons, left right up down,
    // each with its own touch target and hold-to-repeat — they used
    // to share one nested stack squeezed into the leftover width,
    // which made them the smallest keys in the row.
    // All four repeat while held. The tag is the direction (0 left,
    // 1 up, 2 down, 3 right), not the position, so the order here
    // is visual only: left/right next to each other, then up/down.
    [self addArrowKey:primary title:@"←" tag:0];
    [self addArrowKey:primary title:@"→" tag:3];
    [self addArrowKey:primary title:@"↑" tag:1];
    [self addArrowKey:primary title:@"↓" tag:2];
    UIButton *kbd = [self keyButton:@"⌨"];
    kbd.accessibilityHint = @"Hides the keyboard. Tap the terminal to show it again.";
    [kbd addTarget:self action:@selector(onKeyboard) forControlEvents:UIControlEventTouchUpInside];
    [primary addArrangedSubview:kbd];
    [rows addArrangedSubview:primary];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        // Edge to edge, like the ChatGPT app: the terminal goes
        // from the very top (y=0, under the status bar and behind
        // the floating top buttons) to the very bottom (behind
        // the key row and the keyboard), so the text can scroll
        // up behind the top buttons to the top edge and down
        // behind the key row. The top buttons and the key row
        // float over it; they do not shrink it. The grid fills
        // the view to the bottom edge, so the scrollback goes
        // behind the key row and shows through its glass; the
        // prompt, on the grid's last row, sits behind the key
        // row at rest, visible through the glass (dimmed).
        [_output.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [_output.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_output.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_output.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        // The edge fades: the top strip runs from the screen top
        // to just below the floating top buttons; the bottom
        // strip is one fade height tall above the key row. Both
        // sit over the terminal and under the buttons and the
        // key row (they were added before them), and neither
        // takes touches.
        [_topEdgeFade.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [_topEdgeFade.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_topEdgeFade.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_topEdgeFade.bottomAnchor constraintEqualToAnchor:safe.topAnchor constant:TXConfigEdgeFadeHeightPt],
        [_bottomEdgeFade.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_bottomEdgeFade.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_bottomEdgeFade.bottomAnchor constraintEqualToAnchor:toolbar.topAnchor],
        [_bottomEdgeFade.heightAnchor constraintEqualToConstant:TXConfigEdgeFadeHeightPt],
        [toolbar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:8],
        [toolbar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-8],
        [rows.leadingAnchor constraintEqualToAnchor:toolbar.leadingAnchor constant:4],
        [rows.trailingAnchor constraintEqualToAnchor:toolbar.trailingAnchor constant:-4],
        [rows.topAnchor constraintEqualToAnchor:toolbar.topAnchor constant:8],
        [rows.bottomAnchor constraintEqualToAnchor:toolbar.bottomAnchor constant:-4],
        [_fnRow.heightAnchor constraintEqualToConstant:TXConfigKeyRowHeightPt],
        [_secondaryRow.heightAnchor constraintEqualToConstant:TXConfigKeyRowHeightPt],
        [primary.heightAnchor constraintEqualToConstant:TXConfigKeyRowHeightPt],
    ]];
    // The toolbar rides above the software keyboard when it appears.
    _toolbarBottom = [toolbar.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-4];
    _toolbarBottom.active = YES;

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(keyboardWillChange:)
                                                 name:UIKeyboardWillChangeFrameNotification object:nil];
    // Tap the terminal to focus the keyboard. (Tap-a-URL is gone
    // with the text view: Ghostty does not expose the text under a
    // tap yet; see the follow-ups.)
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(onTapTerminal:)];
    [_output addGestureRecognizer:tap];

    // Long press to select text: press and hold, and the word
    // under the finger is selected and the edit menu opens with
    // Copy and Paste; dragging after the hold extends the
    // selection. The pan (swipe scroll), the tap (focus) and the
    // exit pan all require this to fail first, so a quick drag
    // still scrolls, a quick tap still focuses, and only a real
    // hold starts a selection. The pinch is two fingers and never
    // competes with this one-finger hold.
    _selectionLongPress = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(onLongPressTerminal:)];
    _selectionLongPress.minimumPressDuration = 0.5;
    _selectionLongPress.allowableMovement = 10;
    _selectionLongPress.cancelsTouchesInView = NO;
    [_output addGestureRecognizer:_selectionLongPress];
    [_output.scrollPanGestureRecognizer requireGestureRecognizerToFail:_selectionLongPress];
    [tap requireGestureRecognizerToFail:_selectionLongPress];
    _selectionMenuInteraction = [[UIEditMenuInteraction alloc] initWithDelegate:self];
    [_output addInteraction:_selectionMenuInteraction];

    // The way back to the startup screen: a downward drag that
    // starts in the top strip of the terminal. A scroll through the
    // scrollback starts anywhere and goes either way; this one only
    // fires for a drag that begins at the very top and moves
    // decisively down, so ordinary scrolling never triggers it.
    // The scroll pan on the terminal yields a downward drag from
    // the top strip at the bottom (see TXGhosttyView), and this
    // one only fires when the drag began at the bottom (see
    // onExitPan:), so a scroll that lands at the bottom never
    // dismisses.
    UIPanGestureRecognizer *exitPan = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(onExitPan:)];
    exitPan.delegate = self;
    // One finger only: without this the recognizer can see a
    // two-finger pinch as well (it recognises simultaneously with
    // the terminal's gestures), so a pinch starting in the top
    // strip and travelling down could dismiss the terminal.
    exitPan.maximumNumberOfTouches = 1;
    [_output addGestureRecognizer:exitPan];
    // A hold is a selection, not an exit drag: the exit pan waits
    // for the long press to fail, like the scroll pan and the tap.
    [exitPan requireGestureRecognizerToFail:_selectionLongPress];

    // Guest-dead notice: if the guest fails or stops while the
    // terminal is open, the screen would otherwise just go dead
    // with no explanation. A small label at the top says what
    // happened and how to get back (see termXEngineDidChangeState:);
    // it never dismisses the terminal and sends nothing to the
    // guest. Taps pass through it to the terminal below. Hidden
    // while the guest runs.
    _guestStatusLabel = [[TXPaddedLabel alloc] init];
    _guestStatusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _guestStatusLabel.backgroundColor = TXThemePillBackground();
    _guestStatusLabel.textColor = TXThemeForegroundColor();
    _guestStatusLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    _guestStatusLabel.textAlignment = NSTextAlignmentCenter;
    _guestStatusLabel.numberOfLines = 3;
    _guestStatusLabel.layer.cornerRadius = TXThemeCornerRadiusPill;
    _guestStatusLabel.clipsToBounds = YES;
    _guestStatusLabel.userInteractionEnabled = NO;
    _guestStatusLabel.hidden = YES;
    [self.view addSubview:_guestStatusLabel];
    [NSLayoutConstraint activateConstraints:@[
        // Below the floating top buttons, not at the screen top:
        // the terminal now starts at y=0, so anchoring to it
        // would put the notice under the status bar.
        [_guestStatusLabel.topAnchor constraintEqualToAnchor:safe.topAnchor constant:60],
        [_guestStatusLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [_guestStatusLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],
    ]];

    // Multiple windows: the session manager (tmux in the guest)
    // and the sidebar (the Grok sidebar's shape, full-screen and
    // pure black). The manager owns the session list; this
    // controller owns the UI and feeds it the Ghostty surface for
    // the tmux keystrokes.
    _sessionManager = [[TXTerminalSessionManager alloc] init];
    _sessionManager.output = _output;
    _sessionManager.delegate = self;

    // The sidebar, the Grok sidebar's shape: full-screen and pure
    // black, hidden off-screen left until opened. No dim view and
    // no glass — the panel covers the whole screen, so there is
    // nothing behind it to dim or show through. The profile row,
    // the banner and the nav rows are fixed at the top; the window
    // list scrolls; the bottom bar is fixed at the bottom.
    _sidebarView = [[UIView alloc] init];
    _sidebarView.backgroundColor = [UIColor blackColor];
    _sidebarView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_sidebarView];
    CGFloat sidebarWidth = self.view.bounds.size.width;
    if (sidebarWidth <= 0) sidebarWidth = 430;
    _sidebarLeadingConstraint = [_sidebarView.leadingAnchor
        constraintEqualToAnchor:self.view.leadingAnchor constant:-sidebarWidth];
    _sidebarLeadingConstraint.active = YES;
    [NSLayoutConstraint activateConstraints:@[
        [_sidebarView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [_sidebarView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [_sidebarView.widthAnchor constraintEqualToAnchor:self.view.widthAnchor],
    ]];

    // Profile row: the guest's identity (termx@iphone, the shell
    // prompt's user@host) in a dark circle with a terminal glyph,
    // a chevron, and the >> collapse button on the right — the
    // Grok profile row's shape. Tapping the profile opens About;
    // >> closes the sidebar.
    UIButton *profileButton = [UIButton buttonWithType:UIButtonTypeSystem];
    profileButton.translatesAutoresizingMaskIntoConstraints = NO;
    [profileButton addTarget:self action:@selector(onSidebarProfile) forControlEvents:UIControlEventTouchUpInside];
    profileButton.accessibilityLabel = @"About";
    profileButton.accessibilityHint = @"Opens the About screen.";
    [_sidebarView addSubview:profileButton];
    UIView *avatarCircle = [[UIView alloc] init];
    avatarCircle.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    avatarCircle.layer.cornerRadius = 22;
    avatarCircle.translatesAutoresizingMaskIntoConstraints = NO;
    avatarCircle.userInteractionEnabled = NO;
    [profileButton addSubview:avatarCircle];
    UIImageView *avatarIcon = [[UIImageView alloc] initWithImage:
        [UIImage systemImageNamed:@"terminal" withConfiguration:
            [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightMedium]]];
    avatarIcon.tintColor = [UIColor whiteColor];
    avatarIcon.translatesAutoresizingMaskIntoConstraints = NO;
    avatarIcon.contentMode = UIViewContentModeScaleAspectFit;
    [avatarCircle addSubview:avatarIcon];
    UILabel *profileName = [[UILabel alloc] init];
    profileName.font = [UIFont systemFontOfSize:20 weight:UIFontWeightSemibold];
    profileName.textColor = [UIColor whiteColor];
    profileName.text = @"termx@iphone";
    profileName.translatesAutoresizingMaskIntoConstraints = NO;
    [profileButton addSubview:profileName];
    UIImageView *profileChevron = [[UIImageView alloc] initWithImage:
        [UIImage systemImageNamed:@"chevron.down" withConfiguration:
            [UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIFontWeightSemibold]]];
    profileChevron.tintColor = TXThemeSecondaryTextColor();
    profileChevron.translatesAutoresizingMaskIntoConstraints = NO;
    profileChevron.contentMode = UIViewContentModeScaleAspectFit;
    [profileButton addSubview:profileChevron];
    UIButton *collapseButton = [self tx_sidebarCircleButtonWithSymbol:@"chevron.right.2" action:@selector(onSidebarCollapse)];
    collapseButton.accessibilityLabel = @"Hide sidebar";
    collapseButton.accessibilityHint = @"Closes the sidebar.";
    [_sidebarView addSubview:collapseButton];

    // Guest status banner: the Premium Offer card's shape — a
    // full-width rounded gradient card with a glyph, a bold title,
    // a subtitle, and a pill button on the right — with the guest's
    // identity instead of a promo. The button opens the engine log.
    UIView *banner = [[UIView alloc] init];
    banner.translatesAutoresizingMaskIntoConstraints = NO;
    [_sidebarView addSubview:banner];
    TXSidebarBannerView *bannerGradient = [[TXSidebarBannerView alloc] init];
    bannerGradient.translatesAutoresizingMaskIntoConstraints = NO;
    [banner addSubview:bannerGradient];
    UIImageView *bannerIcon = [[UIImageView alloc] initWithImage:
        [UIImage systemImageNamed:@"terminal" withConfiguration:
            [UIImageSymbolConfiguration configurationWithPointSize:28 weight:UIFontWeightMedium]]];
    bannerIcon.tintColor = [UIColor whiteColor];
    bannerIcon.translatesAutoresizingMaskIntoConstraints = NO;
    bannerIcon.contentMode = UIViewContentModeScaleAspectFit;
    [banner addSubview:bannerIcon];
    UILabel *bannerTitle = [[UILabel alloc] init];
    bannerTitle.font = [UIFont boldSystemFontOfSize:22];
    bannerTitle.textColor = [UIColor whiteColor];
    bannerTitle.text = @"Debian 13";
    bannerTitle.translatesAutoresizingMaskIntoConstraints = NO;
    [banner addSubview:bannerTitle];
    UILabel *bannerSubtitle = [[UILabel alloc] init];
    bannerSubtitle.font = [UIFont systemFontOfSize:16];
    bannerSubtitle.textColor = [UIColor colorWithWhite:1.0 alpha:0.70];
    bannerSubtitle.text = @"Linux 6.18 · tmux";
    bannerSubtitle.translatesAutoresizingMaskIntoConstraints = NO;
    [banner addSubview:bannerSubtitle];
    UIButton *bannerButton = [UIButton buttonWithType:UIButtonTypeSystem];
    bannerButton.backgroundColor = [UIColor colorWithRed:30.0 / 255 green:64.0 / 255 blue:175.0 / 255 alpha:1.0];
    bannerButton.layer.cornerRadius = 22;
    bannerButton.clipsToBounds = YES;
    bannerButton.translatesAutoresizingMaskIntoConstraints = NO;
    [bannerButton setTitle:@"Log" forState:UIControlStateNormal];
    bannerButton.titleLabel.font = [UIFont systemFontOfSize:18 weight:UIFontWeightSemibold];
    [bannerButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [bannerButton addTarget:self action:@selector(onOpenEngineLog) forControlEvents:UIControlEventTouchUpInside];
    bannerButton.accessibilityLabel = @"Engine log";
    bannerButton.accessibilityHint = @"Opens the engine log.";
    [banner addSubview:bannerButton];

    // Nav rows: New Window, Files, Localhost — the Grok
    // Automations/Projects/Grok Bot rows' shape, a big icon and a
    // big label per row. New Window is also the compose button,
    // the same way Grok has both a New conversation item and a
    // compose button.
    UIButton *newWindowRow = [self tx_sidebarNavRowWithSymbol:@"plus" title:@"New Window" action:@selector(onNewSession)];
    [_sidebarView addSubview:newWindowRow];
    UIButton *filesRow = [self tx_sidebarNavRowWithSymbol:@"folder" title:@"Files" action:@selector(onOpenFiles)];
    [_sidebarView addSubview:filesRow];
    UIButton *localhostRow = [self tx_sidebarNavRowWithSymbol:@"globe" title:@"Localhost" action:@selector(onOpenLocalhost)];
    [_sidebarView addSubview:localhostRow];

    // "Windows": the section header over the window list, the
    // Grok "Conversations" header's shape.
    UILabel *windowsHeader = [[UILabel alloc] init];
    windowsHeader.font = [UIFont systemFontOfSize:20 weight:UIFontWeightSemibold];
    windowsHeader.textColor = TXThemeSecondaryTextColor();
    windowsHeader.text = @"Windows";
    windowsHeader.translatesAutoresizingMaskIntoConstraints = NO;
    [_sidebarView addSubview:windowsHeader];

    // Window cards: a scrollable vertical stack, rebuilt whenever
    // the session list changes or the search filter changes.
    UIScrollView *sidebarScroll = [[UIScrollView alloc] init];
    sidebarScroll.translatesAutoresizingMaskIntoConstraints = NO;
    [_sidebarView addSubview:sidebarScroll];
    _sidebarSessionStack = [[UIStackView alloc] init];
    _sidebarSessionStack.axis = UILayoutConstraintAxisVertical;
    _sidebarSessionStack.spacing = 6;
    _sidebarSessionStack.translatesAutoresizingMaskIntoConstraints = NO;
    [sidebarScroll addSubview:_sidebarSessionStack];

    // Bottom bar: the gear (Settings), a search pill that filters
    // the window list, and a light compose circle that opens a new
    // window — the Grok bottom bar's shape.
    UIView *bottomBar = [[UIView alloc] init];
    bottomBar.translatesAutoresizingMaskIntoConstraints = NO;
    [_sidebarView addSubview:bottomBar];
    _sidebarBottomBar = bottomBar;
    UIButton *gearButton = [self tx_sidebarCircleButtonWithSymbol:@"gearshape" action:@selector(onOpenSettings)];
    gearButton.accessibilityLabel = @"Settings";
    gearButton.accessibilityHint = @"Opens Settings.";
    [bottomBar addSubview:gearButton];
    UIView *searchPill = [[UIView alloc] init];
    searchPill.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    searchPill.layer.cornerRadius = 26;
    searchPill.clipsToBounds = YES;
    searchPill.translatesAutoresizingMaskIntoConstraints = NO;
    [bottomBar addSubview:searchPill];
    UIImageView *searchIcon = [[UIImageView alloc] initWithImage:
        [UIImage systemImageNamed:@"magnifyingglass" withConfiguration:
            [UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIFontWeightMedium]]];
    searchIcon.tintColor = TXThemeSecondaryTextColor();
    searchIcon.translatesAutoresizingMaskIntoConstraints = NO;
    searchIcon.contentMode = UIViewContentModeScaleAspectFit;
    [searchPill addSubview:searchIcon];
    UITextField *searchField = [[UITextField alloc] init];
    searchField.translatesAutoresizingMaskIntoConstraints = NO;
    searchField.font = [UIFont systemFontOfSize:17];
    searchField.textColor = [UIColor whiteColor];
    searchField.tintColor = [UIColor whiteColor];
    searchField.attributedPlaceholder = [[NSAttributedString alloc] initWithString:@"Search"
        attributes:@{NSForegroundColorAttributeName: TXThemeSecondaryTextColor()}];
    searchField.clearButtonMode = UITextFieldViewModeWhileEditing;
    searchField.returnKeyType = UIReturnKeySearch;
    searchField.delegate = self;
    searchField.accessibilityLabel = @"Search windows";
    searchField.accessibilityHint = @"Filters the window list.";
    [searchField addTarget:self action:@selector(onSidebarSearchChanged:) forControlEvents:UIControlEventEditingChanged];
    [searchPill addSubview:searchField];
    _sidebarSearchField = searchField;
    UIButton *composeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    composeButton.translatesAutoresizingMaskIntoConstraints = NO;
    composeButton.backgroundColor = [UIColor colorWithWhite:0.92 alpha:1.0];
    composeButton.layer.cornerRadius = 26;
    composeButton.clipsToBounds = YES;
    [composeButton setImage:[UIImage systemImageNamed:@"square.and.pencil" withConfiguration:
        [UIImageSymbolConfiguration configurationWithPointSize:22 weight:UIFontWeightMedium]]
                   forState:UIControlStateNormal];
    composeButton.tintColor = [UIColor blackColor];
    [composeButton addTarget:self action:@selector(onNewSession) forControlEvents:UIControlEventTouchUpInside];
    composeButton.accessibilityLabel = @"New window";
    composeButton.accessibilityHint = @"Opens a new terminal window.";
    [bottomBar addSubview:composeButton];

    _sidebarBottomBarBottomConstraint = [bottomBar.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-12];
    [NSLayoutConstraint activateConstraints:@[
        [profileButton.leadingAnchor constraintEqualToAnchor:_sidebarView.leadingAnchor constant:20],
        [profileButton.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [profileButton.heightAnchor constraintEqualToConstant:56],
        [profileButton.trailingAnchor constraintEqualToAnchor:profileChevron.trailingAnchor],
        [avatarCircle.leadingAnchor constraintEqualToAnchor:profileButton.leadingAnchor],
        [avatarCircle.centerYAnchor constraintEqualToAnchor:profileButton.centerYAnchor],
        [avatarCircle.widthAnchor constraintEqualToConstant:44],
        [avatarCircle.heightAnchor constraintEqualToConstant:44],
        [avatarIcon.centerXAnchor constraintEqualToAnchor:avatarCircle.centerXAnchor],
        [avatarIcon.centerYAnchor constraintEqualToAnchor:avatarCircle.centerYAnchor],
        [avatarIcon.widthAnchor constraintEqualToConstant:24],
        [avatarIcon.heightAnchor constraintEqualToConstant:24],
        [profileName.leadingAnchor constraintEqualToAnchor:avatarCircle.trailingAnchor constant:12],
        [profileName.centerYAnchor constraintEqualToAnchor:profileButton.centerYAnchor],
        [profileChevron.leadingAnchor constraintEqualToAnchor:profileName.trailingAnchor constant:6],
        [profileChevron.centerYAnchor constraintEqualToAnchor:profileButton.centerYAnchor],
        [profileChevron.widthAnchor constraintEqualToConstant:16],
        [profileChevron.heightAnchor constraintEqualToConstant:16],
        [profileButton.trailingAnchor constraintLessThanOrEqualToAnchor:collapseButton.leadingAnchor constant:-8],
        [collapseButton.trailingAnchor constraintEqualToAnchor:_sidebarView.trailingAnchor constant:-20],
        [collapseButton.centerYAnchor constraintEqualToAnchor:profileButton.centerYAnchor],
        [banner.leadingAnchor constraintEqualToAnchor:_sidebarView.leadingAnchor constant:16],
        [banner.trailingAnchor constraintEqualToAnchor:_sidebarView.trailingAnchor constant:-16],
        [banner.topAnchor constraintEqualToAnchor:profileButton.bottomAnchor constant:16],
        [banner.heightAnchor constraintEqualToConstant:92],
        [bannerGradient.topAnchor constraintEqualToAnchor:banner.topAnchor],
        [bannerGradient.leadingAnchor constraintEqualToAnchor:banner.leadingAnchor],
        [bannerGradient.trailingAnchor constraintEqualToAnchor:banner.trailingAnchor],
        [bannerGradient.bottomAnchor constraintEqualToAnchor:banner.bottomAnchor],
        [bannerIcon.leadingAnchor constraintEqualToAnchor:banner.leadingAnchor constant:20],
        [bannerIcon.centerYAnchor constraintEqualToAnchor:banner.centerYAnchor],
        [bannerIcon.widthAnchor constraintEqualToConstant:30],
        [bannerIcon.heightAnchor constraintEqualToConstant:30],
        [bannerTitle.leadingAnchor constraintEqualToAnchor:bannerIcon.trailingAnchor constant:12],
        [bannerTitle.topAnchor constraintEqualToAnchor:banner.topAnchor constant:20],
        [bannerTitle.trailingAnchor constraintLessThanOrEqualToAnchor:bannerButton.leadingAnchor constant:-8],
        [bannerSubtitle.leadingAnchor constraintEqualToAnchor:bannerTitle.leadingAnchor],
        [bannerSubtitle.topAnchor constraintEqualToAnchor:bannerTitle.bottomAnchor constant:4],
        [bannerSubtitle.trailingAnchor constraintLessThanOrEqualToAnchor:bannerButton.leadingAnchor constant:-8],
        [bannerButton.trailingAnchor constraintEqualToAnchor:banner.trailingAnchor constant:-16],
        [bannerButton.centerYAnchor constraintEqualToAnchor:banner.centerYAnchor],
        [bannerButton.heightAnchor constraintEqualToConstant:44],
        [bannerButton.widthAnchor constraintEqualToConstant:72],
        [newWindowRow.leadingAnchor constraintEqualToAnchor:_sidebarView.leadingAnchor],
        [newWindowRow.trailingAnchor constraintEqualToAnchor:_sidebarView.trailingAnchor],
        [newWindowRow.topAnchor constraintEqualToAnchor:banner.bottomAnchor constant:20],
        [filesRow.leadingAnchor constraintEqualToAnchor:_sidebarView.leadingAnchor],
        [filesRow.trailingAnchor constraintEqualToAnchor:_sidebarView.trailingAnchor],
        [filesRow.topAnchor constraintEqualToAnchor:newWindowRow.bottomAnchor constant:8],
        [localhostRow.leadingAnchor constraintEqualToAnchor:_sidebarView.leadingAnchor],
        [localhostRow.trailingAnchor constraintEqualToAnchor:_sidebarView.trailingAnchor],
        [localhostRow.topAnchor constraintEqualToAnchor:filesRow.bottomAnchor constant:8],
        [windowsHeader.leadingAnchor constraintEqualToAnchor:_sidebarView.leadingAnchor constant:20],
        [windowsHeader.topAnchor constraintEqualToAnchor:localhostRow.bottomAnchor constant:24],
        [sidebarScroll.topAnchor constraintEqualToAnchor:windowsHeader.bottomAnchor constant:8],
        [sidebarScroll.leadingAnchor constraintEqualToAnchor:_sidebarView.leadingAnchor],
        [sidebarScroll.trailingAnchor constraintEqualToAnchor:_sidebarView.trailingAnchor],
        [sidebarScroll.bottomAnchor constraintEqualToAnchor:bottomBar.topAnchor constant:-8],
        [_sidebarSessionStack.leadingAnchor constraintEqualToAnchor:sidebarScroll.contentLayoutGuide.leadingAnchor constant:16],
        [_sidebarSessionStack.trailingAnchor constraintEqualToAnchor:sidebarScroll.contentLayoutGuide.trailingAnchor constant:-16],
        [_sidebarSessionStack.topAnchor constraintEqualToAnchor:sidebarScroll.contentLayoutGuide.topAnchor constant:8],
        [_sidebarSessionStack.bottomAnchor constraintEqualToAnchor:sidebarScroll.contentLayoutGuide.bottomAnchor constant:-8],
        [_sidebarSessionStack.widthAnchor constraintEqualToAnchor:sidebarScroll.frameLayoutGuide.widthAnchor constant:-32],
        [bottomBar.leadingAnchor constraintEqualToAnchor:_sidebarView.leadingAnchor constant:16],
        [bottomBar.trailingAnchor constraintEqualToAnchor:_sidebarView.trailingAnchor constant:-16],
        [bottomBar.heightAnchor constraintEqualToConstant:64],
        _sidebarBottomBarBottomConstraint,
        [gearButton.leadingAnchor constraintEqualToAnchor:bottomBar.leadingAnchor],
        [gearButton.centerYAnchor constraintEqualToAnchor:bottomBar.centerYAnchor],
        [composeButton.trailingAnchor constraintEqualToAnchor:bottomBar.trailingAnchor],
        [composeButton.centerYAnchor constraintEqualToAnchor:bottomBar.centerYAnchor],
        [composeButton.widthAnchor constraintEqualToConstant:52],
        [composeButton.heightAnchor constraintEqualToConstant:52],
        [searchPill.leadingAnchor constraintEqualToAnchor:gearButton.trailingAnchor constant:12],
        [searchPill.trailingAnchor constraintEqualToAnchor:composeButton.leadingAnchor constant:-12],
        [searchPill.centerYAnchor constraintEqualToAnchor:bottomBar.centerYAnchor],
        [searchPill.heightAnchor constraintEqualToConstant:52],
        [searchIcon.leadingAnchor constraintEqualToAnchor:searchPill.leadingAnchor constant:16],
        [searchIcon.centerYAnchor constraintEqualToAnchor:searchPill.centerYAnchor],
        [searchIcon.widthAnchor constraintEqualToConstant:20],
        [searchIcon.heightAnchor constraintEqualToConstant:20],
        [searchField.leadingAnchor constraintEqualToAnchor:searchIcon.trailingAnchor constant:8],
        [searchField.trailingAnchor constraintEqualToAnchor:searchPill.trailingAnchor constant:-12],
        [searchField.centerYAnchor constraintEqualToAnchor:searchPill.centerYAnchor],
        [searchField.heightAnchor constraintEqualToConstant:44],
    ]];

    // Swipe in from the left edge to open the sidebar, the way the
    // split-view sidebar opens. The exit pan (swipe down from the
    // top) is untouched.
    UIScreenEdgePanGestureRecognizer *edgePan = [[UIScreenEdgePanGestureRecognizer alloc]
        initWithTarget:self action:@selector(onSidebarEdgePan:)];
    edgePan.edges = UIRectEdgeLeft;
    [self.view addGestureRecognizer:edgePan];
    // Swipe left on the sidebar closes it, the way a sheet
    // dismisses. The delegate keeps it off the bottom bar, so a
    // swipe starting on the search field never closes the sidebar
    // under the user's finger.
    UISwipeGestureRecognizer *closeSwipe = [[UISwipeGestureRecognizer alloc]
        initWithTarget:self action:@selector(onSidebarSwipeLeft:)];
    closeSwipe.direction = UISwipeGestureRecognizerDirectionLeft;
    closeSwipe.delegate = self;
    [_sidebarView addGestureRecognizer:closeSwipe];

    [self rebuildSidebarSessions];

    [self termXEngineDidChangeState:_engine.state status:_engine.statusText];
}

// The edge fades (the scroll edge effect): one fade strip at
// the top and one at the bottom of the terminal, so scrolling
// text disappears into the fade instead of being cut sharply
// at the floating buttons and the key row. Each strip is a
// container over the terminal and under the chrome (added
// before the buttons and the key row, so they stay sharp and
// legible), and takes no touches. Inside it is a single
// TXEdgeFadeView drawing a vertical gradient in drawRect
// (theme background, opaque at the outer edge, fading to
// transparent). No solid bar, no pill: the fade lives at the
// edges themselves. No blur: the UIVisualEffectView blur never
// painted on device, and a blur cannot reliably sample the
// Ghostty Metal layer's backdrop. No gradient layer either:
// both CAGradientLayer attempts (sublayer with manual frame
// syncing, then a backing layer via layerClass) never painted
// on device. No gradient image either: the image clamped the
// gradient RGB to 4/255 so the data was never all zeros, and
// on the iPhone OLED that read lighter than the pure-black
// terminal background, so the strip showed as a visible band
// even with no text behind it. The drawRect view uses the
// exact theme color, so the strip is invisible with no text
// behind it, like ChatGPT's fade.
- (void)tx_buildEdgeFades {
    // Top strip: opaque at the very top, fading to transparent
    // at its bottom (just below the floating top buttons).
    _topEdgeFade = [[UIView alloc] init];
    _topEdgeFade.translatesAutoresizingMaskIntoConstraints = NO;
    _topEdgeFade.userInteractionEnabled = NO;
    _topEdgeFadeView = [[TXEdgeFadeView alloc] init];
    _topEdgeFadeView.translatesAutoresizingMaskIntoConstraints = NO;
    // The stops never change; only the color follows the theme.
    _topEdgeFadeView.locations = @[@0, @1];
    _topEdgeFadeView.alphas = @[@1, @0];
    [_topEdgeFade addSubview:_topEdgeFadeView];
    [NSLayoutConstraint activateConstraints:@[
        [_topEdgeFadeView.topAnchor constraintEqualToAnchor:_topEdgeFade.topAnchor],
        [_topEdgeFadeView.leadingAnchor constraintEqualToAnchor:_topEdgeFade.leadingAnchor],
        [_topEdgeFadeView.trailingAnchor constraintEqualToAnchor:_topEdgeFade.trailingAnchor],
        [_topEdgeFadeView.bottomAnchor constraintEqualToAnchor:_topEdgeFade.bottomAnchor],
    ]];
    [self.view addSubview:_topEdgeFade];
    // Bottom strip: transparent at its top, fading to opaque at
    // the very bottom (the key row). The fade starts late (the
    // top three quarters stay clear) so scrolling text stays
    // readable as it approaches the key row and fades out as it
    // reaches it; the text behind the key row itself shows
    // through the bar's glass, dimmed, below the fade.
    _bottomEdgeFade = [[UIView alloc] init];
    _bottomEdgeFade.translatesAutoresizingMaskIntoConstraints = NO;
    _bottomEdgeFade.userInteractionEnabled = NO;
    _bottomEdgeFadeView = [[TXEdgeFadeView alloc] init];
    _bottomEdgeFadeView.translatesAutoresizingMaskIntoConstraints = NO;
    // The fade starts late (the top three quarters stay clear).
    _bottomEdgeFadeView.locations = @[@0, @0.75, @1];
    _bottomEdgeFadeView.alphas = @[@0, @0, @1];
    [_bottomEdgeFade addSubview:_bottomEdgeFadeView];
    [NSLayoutConstraint activateConstraints:@[
        [_bottomEdgeFadeView.topAnchor constraintEqualToAnchor:_bottomEdgeFade.topAnchor],
        [_bottomEdgeFadeView.leadingAnchor constraintEqualToAnchor:_bottomEdgeFade.leadingAnchor],
        [_bottomEdgeFadeView.trailingAnchor constraintEqualToAnchor:_bottomEdgeFade.trailingAnchor],
        [_bottomEdgeFadeView.bottomAnchor constraintEqualToAnchor:_bottomEdgeFade.bottomAnchor],
    ]];
    [self.view addSubview:_bottomEdgeFade];
    [self tx_updateEdgeFadeColors];
}

// Recolor the edge fades from the theme background: the top
// view is opaque at the screen top and transparent at its
// bottom; the bottom view is transparent until three quarters
// down, then opaque at the key row. The color is set here (and
// at build time) and the views redraw, so the fades follow the
// picked theme live. The color is the only state the fades
// have — there is no layer, no blur, no mask and no image to
// keep in sync.
- (void)tx_updateEdgeFadeColors {
    UIColor *bg = TXTerminalThemeBackgroundColor();
    if (_topEdgeFadeView) {
        _topEdgeFadeView.fadeColor = bg;
        [_topEdgeFadeView setNeedsDisplay];
    }
    if (_bottomEdgeFadeView) {
        _bottomEdgeFadeView.fadeColor = bg;
        [_bottomEdgeFadeView setNeedsDisplay];
    }
}

// The row the prompt opens on after a boot clear: the first row
// fully below the top chrome (the floating buttons and the top
// edge fade), so the prompt reads at the top instead of hiding
// behind the buttons or opening at the bottom. The target is the
// guest-dead notice's anchor (safe.top + 60): the buttons end at
// safe.top + 52 and the fade at safe.top + 56, so a row starting
// at or below safe.top + 60 is sharp and fully visible. Computed
// from the live row height — the surface height over the viewport
// rows — so it stays right at any font size, not just 14 pt.
- (NSUInteger)tx_bootPromptRow {
    CGFloat safeTop = self.view.safeAreaInsets.top;
    CGFloat targetY = safeTop + 60;
    CGFloat gridHeight = _output.bounds.size.height;
    uint16_t rows = _output.viewportRows;
    CGFloat rowHeight;
    if (rows > 0 && gridHeight > 0) {
        rowHeight = gridHeight / rows;
    } else {
        // The grid has not reported yet (the resize callback is
        // async). Fall back to the font size, which underestimates
        // the real row height, so the prompt lands a row or two
        // low — still visible below the buttons, never hidden
        // behind them.
        rowHeight = TXTermFontSize();
    }
    if (rowHeight <= 0) rowHeight = TXTermFontSize();
    NSUInteger n = (NSUInteger)ceil(targetY / rowHeight);
    if (rows > 0 && n >= rows) n = rows - 1;
    return n;
}

// Edge fade hierarchy/visibility diagnostic: the strips are
// present, visible and above the Ghostty view at runtime.
// Logs, for each strip, its superview, its index in the root view's
// subviews (and the Ghostty view's index, so the z-order is
// explicit), whether it has a window, hidden/alpha, whether the
// fade view's layer has contents (drawn or not), and the frame in window
// coordinates; and the root view's subview order as class names.
// Called at viewDidAppear and again a second later, so a layout
// pass or surface creation that removes or reorders a strip after
// appear is caught too.
- (void)tx_logEdgeFadeState:(NSString *)label {
    NSArray<UIView *> *subs = self.view.subviews;
    NSUInteger outputIdx = [subs indexOfObject:_output];
    NSUInteger topIdx = [subs indexOfObject:_topEdgeFade];
    NSUInteger bottomIdx = [subs indexOfObject:_bottomEdgeFade];
    NSMutableArray<NSString *> *order = [NSMutableArray array];
    for (UIView *v in subs) [order addObject:NSStringFromClass([v class])];
    TXLogEngine(@"EdgeFades: %@ order=%@ outputIdx=%lu topIdx=%lu bottomIdx=%lu", label, [order componentsJoinedByString:@","], (unsigned long)outputIdx, (unsigned long)topIdx, (unsigned long)bottomIdx);
    CGRect topWin = [_topEdgeFade convertRect:_topEdgeFade.bounds toView:nil];
    CGRect bottomWin = [_bottomEdgeFade convertRect:_bottomEdgeFade.bounds toView:nil];
    TXLogEngine(@"EdgeFades: %@ top superview=%@ window=%@ hidden=%d alpha=%.2f fadeHidden=%d fadeAlpha=%.2f contents=%@ opacity=%.2f frameWin=%@", label, _topEdgeFade.superview == self.view ? @"self.view" : NSStringFromClass([_topEdgeFade.superview class]), _topEdgeFade.window ? @"yes" : @"nil", _topEdgeFade.hidden, _topEdgeFade.alpha, _topEdgeFadeView.hidden, _topEdgeFadeView.alpha, _topEdgeFadeView.layer.contents ? @"set" : @"nil", _topEdgeFadeView.layer.opacity, NSStringFromCGRect(topWin));
    TXLogEngine(@"EdgeFades: %@ bottom superview=%@ window=%@ hidden=%d alpha=%.2f fadeHidden=%d fadeAlpha=%.2f contents=%@ opacity=%.2f frameWin=%@", label, _bottomEdgeFade.superview == self.view ? @"self.view" : NSStringFromClass([_bottomEdgeFade.superview class]), _bottomEdgeFade.window ? @"yes" : @"nil", _bottomEdgeFade.hidden, _bottomEdgeFade.alpha, _bottomEdgeFadeView.hidden, _bottomEdgeFadeView.alpha, _bottomEdgeFadeView.layer.contents ? @"set" : @"nil", _bottomEdgeFadeView.layer.opacity, NSStringFromCGRect(bottomWin));
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [_output setFocused:YES];
    // Edge fade frames, for diagnosis: the fades are drawn in
    // drawRect now (the image versions failed four times in
    // different ways), so if they still do not show, the log
    // says at once whether the strips have a real frame, or
    // whether the problem is rendering, not layout. The
    // hierarchy log below settles whether the strips are
    // present, visible and above the Ghostty view at runtime.
    TXLogEngine(@"EdgeFades: top container %@ fade %@", NSStringFromCGRect(_topEdgeFade.frame), NSStringFromCGRect(_topEdgeFadeView.frame));
    TXLogEngine(@"EdgeFades: bottom container %@ fade %@", NSStringFromCGRect(_bottomEdgeFade.frame), NSStringFromCGRect(_bottomEdgeFadeView.frame));
    [self tx_logEdgeFadeState:@"appear"];
    // Re-log a second later: a layout pass, surface creation or
    // theme change that removes or reorders a strip after appear
    // is caught here, not just at appear time.
    __weak typeof(self) edgeFadeWeakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(edgeFadeWeakSelf) edgeFadeStrongSelf = edgeFadeWeakSelf;
        if (edgeFadeStrongSelf) [edgeFadeStrongSelf tx_logEdgeFadeState:@"appear+1s"];
    });
    // Clear on boot, once: if the startup screen asked for it, wipe
    // the boot log from the display and ask the guest for a fresh
    // prompt, so the user opens on a clean prompt instead of the
    // systemd boot log. Only once per terminal instance, and only
    // when clearScreenOnBoot is YES — returning to the terminal
    // later never wipes scrollback. The log itself is not lost: it
    // stays in guest.log and engine.log.
    if (self.clearScreenOnBoot && !_didClearScreenOnBoot) {
        _didClearScreenOnBoot = YES;
        // No command is typed into the terminal at boot: auto-running
        // commands after boot is not wanted, so the width is not
        // injected here. It is still covered by the image itself
        // (the shell startup sets stty cols 48 + COLUMNS=48 at
        // login).
        //
        // The clear and the fresh prompt run async on the main queue,
        // not synchronously here. Console output arrives on the
        // runtime thread and is fed to Ghostty via dispatch_async to
        // the main queue, so a prompt that was already queued lands
        // AFTER a synchronous clear — the clear wipes the replayed
        // prompt, the queued prompt reappears, and the newline below
        // prints a second one, which is the double prompt the user
        // saw. Queuing the clear after the pending output means the
        // clear wipes everything.
        //
        // Whether the newline is sent is decided from what the guest
        // has already printed, not from a timer. A quiet period
        // cannot tell a finished login from a slow one: bash can sit
        // silent for longer than 300 ms while it starts, so the
        // gated check fired the newline and the late prompt arrived
        // after it — two prompts, every cold boot. Instead, the
        // console buffer is checked at the clear: if it holds the
        // shell prompt (termx@iphone:), the guest is already at its
        // shell and idle, so one newline elicits exactly one fresh
        // prompt and no other prompt is coming. If it does not, the
        // guest is still logging in, so no newline is sent and its
        // prompt arrives live and prints once. Either way, one
        // prompt. A bare newline is not a command, it only requests
        // the prompt, and the byte must be exactly LF.
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            // Erase + erase scrollback, then home the cursor to
            // the first visible row below the top buttons, so the
            // prompt opens at the top. ESC[2J erases the visible
            // screen, and ESC[3J erases the scrollback too, so
            // the boot log is truly gone and a pinch zoom (a
            // font-size change) cannot reflow it back into view.
            // The terminal is full-screen, so row 0 sits behind
            // the status bar and the floating top buttons — a
            // prompt homed there would be hidden behind them.
            // So after the erase, ESC[H homes the cursor and
            // ESC[<N>B moves it down to the first row fully
            // below the top chrome (tx_bootPromptRow, computed
            // from the live row height). The surface stays
            // full-screen, so the scrollback still scrolls behind
            // the top buttons and behind the key row; only the
            // cursor's starting row moves. The log itself is not
            // lost: it stays in guest.log and engine.log.
            NSUInteger promptRow = [strongSelf tx_bootPromptRow];
            NSString *seq = promptRow > 0
                ? [NSString stringWithFormat:@"\x1B[2J\x1B[3J\x1B[H\x1B[%luB", (unsigned long)promptRow]
                : @"\x1B[2J\x1B[3J\x1B[H";
            [strongSelf->_output feedGuestOutput:[seq dataUsingEncoding:NSASCIIStringEncoding]];
            // The shell prompt is only ever printed by the shell
            // itself, never by the boot log, so "@iphone:" in the
            // buffer means the guest reached the shell and is idle
            // at the prompt.
            NSData *buffer = [strongSelf->_engine bufferedConsoleOutput];
            NSData *marker = [NSData dataWithBytes:"@iphone:" length:8];
            BOOL hasPrompt = buffer.length >= marker.length &&
                [buffer rangeOfData:marker options:0
                              range:NSMakeRange(0, buffer.length)].location != NSNotFound;
            if (hasPrompt) {
                uint8_t nl = '\n';
                [strongSelf->_engine sendConsoleInput:[NSData dataWithBytes:&nl length:1]];
            }
        });
    }
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [_output setFocused:NO];
}

// VoiceOver label for a key title: the glyphs and abbreviations
// ("←", "⌨", "ctrl", "pgup") read as nothing useful on their own.
static NSString *TXKeyAccessibilityLabel(NSString *title) {
    if ([title isEqualToString:@"←"]) return @"Left arrow";
    if ([title isEqualToString:@"→"]) return @"Right arrow";
    if ([title isEqualToString:@"↑"]) return @"Up arrow";
    if ([title isEqualToString:@"↓"]) return @"Down arrow";
    if ([title isEqualToString:@"⌨"]) return @"Hide keyboard";
    if ([title isEqualToString:@"ctrl"]) return @"Control";
    if ([title isEqualToString:@"alt"]) return @"Alt";
    if ([title isEqualToString:@"esc"]) return @"Escape";
    if ([title isEqualToString:@"tab"]) return @"Tab";
    if ([title isEqualToString:@"more"]) return @"More keys";
    if ([title isEqualToString:@"paste"]) return @"Paste";
    if ([title isEqualToString:@"copy"]) return @"Copy all";
    if ([title isEqualToString:@"fn"]) return @"Function keys";
    if ([title isEqualToString:@"home"]) return @"Home";
    if ([title isEqualToString:@"end"]) return @"End";
    if ([title isEqualToString:@"pgup"]) return @"Page up";
    if ([title isEqualToString:@"pgdn"]) return @"Page down";
    if ([title isEqualToString:@"del"]) return @"Delete";
    if (title.length == 2 && [title hasPrefix:@"f"]) return [title uppercaseString]; // f1..f12
    return title;
}

// What a key shows: an SF Symbol or bundled image where one
// exists, otherwise the standard Mac keyboard glyph. The title
// is the key's identity (actions and VoiceOver use it); the
// display is what the user sees. Only fn and F1-F12 have no
// icon — they keep their short label.
static UIImage *TXKeyIconForTitle(NSString *title) {
    UIImageSymbolConfiguration *sym = [UIImageSymbolConfiguration
        configurationWithPointSize:18 weight:UIImageSymbolWeightMedium];
    if ([title isEqualToString:@"more"]) {
        return [UIImage systemImageNamed:@"ellipsis" withConfiguration:sym];
    }
    if ([title isEqualToString:@"copy"]) {
        return [UIImage systemImageNamed:@"doc.on.doc" withConfiguration:sym];
    }
    if ([title isEqualToString:@"paste"]) {
        // The Font Awesome solid clipboard icon, at the user's
        // direction — not the SF Symbol doc.on.clipboard, which is
        // a document with a badge. Bundled PNG (FAClipboard,
        // rendered from the Font Awesome Free 6.7.2 clipboard SVG,
        // CC BY 4.0), white on transparent, so it renders as a
        // template in the button's white tint.
        return [[UIImage imageNamed:@"FAClipboard"]
            imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    }
    return nil;
}

static NSString *TXKeyGlyphForTitle(NSString *title) {
    if ([title isEqualToString:@"ctrl"]) return @"⌃";
    if ([title isEqualToString:@"alt"]) return @"⌥";
    if ([title isEqualToString:@"esc"]) return @"⎋";
    if ([title isEqualToString:@"tab"]) return @"⇥";
    if ([title isEqualToString:@"home"]) return @"↖";
    if ([title isEqualToString:@"end"]) return @"↘";
    if ([title isEqualToString:@"pgup"]) return @"⇞";
    if ([title isEqualToString:@"pgdn"]) return @"⇟";
    if ([title isEqualToString:@"del"]) return @"⌦";
    return title; // arrows, hide-keyboard glyph, "fn", "f1".."f12" show as-is
}

// The key circle diameter: the largest uniform circle that fits
// all 11 primary keys in one row. The toolbar is 8 pt in from
// each screen edge, the rows have 4 pt insets, the gaps are 4 pt:
// (portrait width - 16 - 8 - 40) / 11. On a 430 pt screen that
// is 33 pt, close to the send button's ~36 pt. Computed from the
// screen, so it adapts to narrower phones instead of overflowing.
- (CGFloat)keyCircleDiameter {
    CGFloat portraitWidth = MIN(UIScreen.mainScreen.bounds.size.width,
                                UIScreen.mainScreen.bounds.size.height);
    return floor((portraitWidth - 16 - 8 - 40) / 11.0);
}

- (UIButton *)keyButton:(NSString *)title {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    // A circular glass key, the send button's shape: one glass
    // circle, the same diameter for every key, with an icon or a
    // single glyph inside — never a word. Text labels have
    // different widths, which is why the keys came out different
    // sizes and "more" wrapped, then truncated. The system draws
    // the icon over its own glass and gives the press response,
    // so a key never renders as an empty circle. The Ctrl/Alt
    // latch still reads: setToggle tints the glass teal through
    // the configuration's baseBackgroundColor.
    UIButtonConfiguration *config = [UIButtonConfiguration glassButtonConfiguration];
    UIImage *icon = TXKeyIconForTitle(title);
    NSString *glyph = nil;
    if (icon) {
        config.image = icon;
    } else {
        glyph = TXKeyGlyphForTitle(title);
        config.title = glyph;
    }
    config.baseForegroundColor = [UIColor whiteColor];
    config.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    config.contentInsets = NSDirectionalEdgeInsetsMake(0, 0, 0, 0);
    // Single glyphs at 18 pt like the keyboard's own symbols;
    // short labels ("fn", "f1".."f12") at 16 pt so they fit the
    // circle. The title is rendered by the configuration, not
    // titleLabel, so the font is set here through the transformer.
    CGFloat fontSize = (glyph.length == 1) ? 18 : 16;
    UIFont *font = [UIFont systemFontOfSize:fontSize weight:UIFontWeightMedium];
    config.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *incoming) {
        NSMutableDictionary<NSAttributedStringKey, id> *attrs = [incoming mutableCopy];
        attrs[NSFontAttributeName] = font;
        return attrs;
    };
    b.configuration = config;
    CGFloat diameter = [self keyCircleDiameter];
    [NSLayoutConstraint activateConstraints:@[
        [b.widthAnchor constraintEqualToConstant:diameter],
        [b.heightAnchor constraintEqualToConstant:diameter],
    ]];
    // VoiceOver: a glyph or abbreviation alone reads as nothing.
    b.accessibilityLabel = TXKeyAccessibilityLabel(title);
    b.accessibilityHint = @"Sends this key to the terminal.";
    b.accessibilityTraits = UIAccessibilityTraitButton;
    return b;
}

// A light tap for a key press. The generator is prepared again
// after each impact, so the next press is ready.
- (void)keyHaptic {
    [_keyHaptic impactOccurred];
    [_keyHaptic prepare];
}

// The latched modifiers as a Ghostty modifier mask, for the key
// calls below. A latched Ctrl or Alt applies to the next key press
// and releases — the release paths in sendGhosttyKey/sendTextData/
// sendBackspace and the typing delegate use releaseCtrl/releaseAlt
// below, not the button actions.
- (ghostty_input_mods_e)latchedMods {
    ghostty_input_mods_e mods = GHOSTTY_MODS_NONE;
    if (_ctrlLatched) mods |= GHOSTTY_MODS_CTRL;
    if (_altLatched) mods |= GHOSTTY_MODS_ALT;
    return mods;
}

// A special key (arrows, Esc, Tab, Backspace, Enter) through
// Ghostty, with the latched modifiers as Ghostty mods, then the
// latches release. Ghostty produces the right sequence for the
// key + modifiers (Ctrl+Up is CSI 1;5A, Alt+Up is ESC + Up), so
// the sequences are correct for the modifiers instead of the old
// plain sequence with the latch silently dropped. The feedback
// (click + haptic) is only for a real press: the arrow repeat timer
// sends with feedback NO, or holding an arrow would buzz the haptic
// at 12 Hz.
- (void)sendGhosttyKey:(ghostty_input_key_e)key {
    [self sendGhosttyKey:key withFeedback:YES];
}

- (void)sendGhosttyKey:(ghostty_input_key_e)key withFeedback:(BOOL)feedback {
    if (feedback) {
        [[UIDevice currentDevice] playInputClick];
        [self keyHaptic];
    }
    [_output sendKey:key mods:[self latchedMods]];
    [self releaseAlt];
    [self releaseCtrl];
}

// A key button's bytes as text through Ghostty (Home, End, PgUp,
// PgDn, Del, F1-F12): the legacy byte sequences are preserved
// exactly, and Ghostty forwards them to the guest. Alt prefixes
// ESC to the next input (the standard terminal Alt behaviour), and
// a latched Ctrl releases here, or it would leak into the next
// typed letter and turn it into a control byte the user never
// asked for. (Typing a letter goes through the text-field delegate,
// not here, so the Ctrl+letter path is untouched.)
- (void)sendTextData:(NSData *)data {
    [self sendTextData:data withFeedback:YES];
}

- (void)sendTextData:(NSData *)data withFeedback:(BOOL)feedback {
    if (feedback) {
        [[UIDevice currentDevice] playInputClick];
        [self keyHaptic];
    }
    if (_altLatched) {
        [_output sendText:@"\x1B"];
        [self releaseAlt];
    }
    [self releaseCtrl];
    if (!data.length) return;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (text.length) [_output sendText:text];
}

// Backspace: the Backspace key through Ghostty, with a latched Alt
// as the Alt modifier (readline deletes the previous word). A
// latched Ctrl releases here, or it would stay latched and turn
// the next typed letter into a control byte.
- (void)sendBackspace {
    [_output sendKey:GHOSTTY_KEY_BACKSPACE mods:[self latchedMods]];
    [self releaseAlt];
    [self releaseCtrl];
}

// A key button that sends its bytes as text (Home, End, PgUp,
// PgDn, Del). Esc and Tab are not here: they go through
// addGhosttyKey, so Ghostty produces their sequences.
- (void)addKey:(UIStackView *)row title:(NSString *)title bytes:(const char *)bytes length:(size_t)length {
    UIButton *b = [self keyButton:title];
    NSData *data = [NSData dataWithBytes:bytes length:length];
    // Weak capture: the button retains the action, the action retains
    // this block, and a strong self here would retain the VC — a cycle
    // dealloc never breaks. Same pattern as the arrow-repeat timer.
    __weak typeof(self) weakSelf = self;
    [b addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
        (void)action;
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf sendTextData:data];
    }] forControlEvents:UIControlEventTouchUpInside];
    [row addArrangedSubview:b];
}

// A key button that sends a Ghostty key (Esc, Tab).
- (void)addGhosttyKey:(UIStackView *)row title:(NSString *)title key:(ghostty_input_key_e)key {
    UIButton *b = [self keyButton:title];
    __weak typeof(self) weakSelf = self;
    [b addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
        (void)action;
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf sendGhosttyKey:key];
    }] forControlEvents:UIControlEventTouchUpInside];
    [row addArrangedSubview:b];
}

// Arrow keys by tag: 0 left, 1 up, 2 down, 3 right.
- (ghostty_input_key_e)arrowKeyForTag:(NSInteger)tag {
    switch (tag) {
        case 0: return GHOSTTY_KEY_ARROW_LEFT;
        case 1: return GHOSTTY_KEY_ARROW_UP;
        case 2: return GHOSTTY_KEY_ARROW_DOWN;
        case 3: return GHOSTTY_KEY_ARROW_RIGHT;
        default: return GHOSTTY_KEY_UNIDENTIFIED;
    }
}

// An arrow key: a circular keyButton like every other key, with
// its own touch target and hold-to-repeat. The single glyph is
// 18 pt (set in keyButton). They sit directly in the primary row
// now — the nested stack that used to squeeze them into the
// leftover width is gone.
- (void)addArrowKey:(UIStackView *)row title:(NSString *)title tag:(NSInteger)tag {
    UIButton *b = [self keyButton:title];
    b.tag = tag;
    [b addTarget:self action:@selector(arrowTouchDown:) forControlEvents:UIControlEventTouchDown];
    [b addTarget:self action:@selector(arrowTouchUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [row addArrangedSubview:b];
}

// Arrow key repeat (NewTerm 2.4): a tap sends once, holding repeats
// after 0.4 s at 12 Hz, so scrolling through shell history does not
// need a tap per line.
- (void)arrowTouchDown:(UIButton *)sender {
    [self startKeyRepeat:[self arrowKeyForTag:sender.tag]];
}

- (void)arrowTouchUp:(UIButton *)sender {
    (void)sender;
    [self stopKeyRepeat];
}

- (void)startKeyRepeat:(ghostty_input_key_e)key {
    [self stopKeyRepeat];
    _repeatKey = key;
    [self sendGhosttyKey:key];
    __weak typeof(self) weakSelf = self;
    _repeatTimer = [NSTimer scheduledTimerWithTimeInterval:TXConfigArrowRepeatIntervalSec repeats:YES block:^(NSTimer *t) {
        (void)t;
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) { [t invalidate]; return; }
        // No feedback on repeats: a press clicks and taps once, and
        // the hold repeats silently (see sendGhosttyKey:withFeedback:).
        [strongSelf sendGhosttyKey:strongSelf->_repeatKey withFeedback:NO];
    }];
    // The timer must fire while the button is held: a hold puts the
    // run loop in tracking mode, and a timer in the default mode
    // never fires there, so hold-to-repeat silently sent once.
    [[NSRunLoop mainRunLoop] addTimer:_repeatTimer forMode:NSRunLoopCommonModes];
    [_repeatTimer setFireDate:[NSDate dateWithTimeIntervalSinceNow:TXConfigArrowRepeatInitialDelaySec]];
}

- (void)stopKeyRepeat {
    [_repeatTimer invalidate];
    _repeatTimer = nil;
}

- (void)setToggle:(UIButton *)button on:(BOOL)on {
    // The toggle state lives on `selected`. The visual is a tint
    // on the glass configuration: teal when latched, no tint when
    // not, so the key stays glass in both states. The press
    // response is the glass button's own. VoiceOver reads the
    // value as On/Off.
    button.selected = on;
    UIButtonConfiguration *config = [button.configuration copy];
    config.baseBackgroundColor = on ? TXThemeAccentColor() : nil;
    button.configuration = config;
    button.accessibilityValue = on ? @"On" : @"Off";
}

#pragma mark - Sessions (top buttons / sidebar)

// A standalone circular glass button: the button itself is the
// glass (glassButtonConfiguration, capsule corner style at 44 pt
// renders as a circle), so it floats over the terminal with
// exactly one glass layer. Used only where there is no glass
// container behind the button — the top panel and + buttons.
// Inside a glass surface (the sidebar panel) use
// plainIconButtonWithSymbol instead, or the ring doubles.
- (UIButton *)glassCircleButtonWithSymbol:(NSString *)symbol action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    UIButtonConfiguration *config = [UIButtonConfiguration glassButtonConfiguration];
    config.image = [UIImage systemImageNamed:symbol withConfiguration:
        [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightMedium]];
    config.baseForegroundColor = [UIColor whiteColor];
    config.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    config.contentInsets = NSDirectionalEdgeInsetsMake(0, 0, 0, 0);
    b.configuration = config;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [NSLayoutConstraint activateConstraints:@[
        [b.widthAnchor constraintEqualToConstant:44],
        [b.heightAnchor constraintEqualToConstant:44],
    ]];
    return b;
}

- (UIButton *)plainIconButtonWithSymbol:(NSString *)symbol action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    // A plain icon on the glass surface behind it — never a glass
    // button of its own. The sidebar panel is one glass surface;
    // a glass button inside it adds a second glass edge, the
    // double ring the user saw on the + and panel buttons. A system button dims its image on highlight, so
    // the press still reads, and the haptic is in the action.
    // 44 pt, the same size as the old circle buttons.
    [b setImage:[UIImage systemImageNamed:symbol withConfiguration:
        [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightMedium]]
       forState:UIControlStateNormal];
    b.tintColor = [UIColor whiteColor];
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [NSLayoutConstraint activateConstraints:@[
        [b.widthAnchor constraintEqualToConstant:44],
        [b.heightAnchor constraintEqualToConstant:44],
    ]];
    return b;
}

// A dark circular button for the sidebar: white at 10% fill with
// a white icon, the Grok collapse and gear buttons' shape. The
// sidebar is pure black, not glass, so a plain icon would float
// without an edge; the dark fill gives it one.
- (UIButton *)tx_sidebarCircleButtonWithSymbol:(NSString *)symbol action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    b.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    b.layer.cornerRadius = 22;
    b.clipsToBounds = YES;
    [b setImage:[UIImage systemImageNamed:symbol withConfiguration:
        [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightMedium]]
       forState:UIControlStateNormal];
    b.tintColor = [UIColor whiteColor];
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [NSLayoutConstraint activateConstraints:@[
        [b.widthAnchor constraintEqualToConstant:44],
        [b.heightAnchor constraintEqualToConstant:44],
    ]];
    return b;
}

// A sidebar nav row: a big gray icon and a big white label, the
// Grok Automations/Projects rows' shape. The whole row is the
// button, so the tap target is the full width.
- (UIButton *)tx_sidebarNavRowWithSymbol:(NSString *)symbol title:(NSString *)title action:(SEL)action {
    UIButton *row = [UIButton buttonWithType:UIButtonTypeSystem];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [row addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    row.accessibilityLabel = title;
    UIImageView *icon = [[UIImageView alloc] initWithImage:
        [UIImage systemImageNamed:symbol withConfiguration:
            [UIImageSymbolConfiguration configurationWithPointSize:26 weight:UIImageSymbolWeightRegular]]];
    icon.tintColor = [UIColor colorWithWhite:0.6 alpha:1.0];
    icon.translatesAutoresizingMaskIntoConstraints = NO;
    icon.contentMode = UIViewContentModeScaleAspectFit;
    [row addSubview:icon];
    UILabel *label = [[UILabel alloc] init];
    label.font = [UIFont systemFontOfSize:26 weight:UIFontWeightRegular];
    label.textColor = [UIColor whiteColor];
    label.text = title;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:label];
    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintEqualToConstant:56],
        [icon.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:20],
        [icon.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [icon.widthAnchor constraintEqualToConstant:28],
        [icon.heightAnchor constraintEqualToConstant:28],
        [label.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:16],
        [label.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [label.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16],
    ]];
    return row;
}

// Haptics for the chrome only (top buttons, sidebar, Settings): one
// short tap per interaction, never a buzz. Typing and the key row
// are untouched. Light for plain button taps, selection for a state
// change (session switch, sidebar open/close), medium for creating
// or closing a session. Each action fires exactly one of these;
// the more specific one wins, so a tap never double-fires.
- (void)chromeLightHaptic {
    [_chromeLightHaptic impactOccurred];
    [_chromeLightHaptic prepare];
}

- (void)chromeMediumHaptic {
    [_chromeMediumHaptic impactOccurred];
    [_chromeMediumHaptic prepare];
}

- (void)chromeSelectionHaptic {
    [_chromeSelectionHaptic selectionChanged];
    [_chromeSelectionHaptic prepare];
}

- (void)onToggleSidebar {
    [self chromeSelectionHaptic];
    [self setSidebarVisible:!_sidebarVisible animated:YES];
}

- (void)setSidebarVisible:(BOOL)visible animated:(BOOL)animated {
    if (visible == _sidebarVisible) return;
    _sidebarVisible = visible;
    if (visible) {
        // The keyboard would cover the sidebar's bottom bar; dismiss
        // it while the sidebar is open. Tapping the search pill
        // brings it back for filtering.
        [self.view endEditing:YES];
        if (animated) {
            // Cards stagger in: each starts slightly left and
            // transparent, then springs to place one after another,
            // so the list reads as arriving with the panel.
            NSArray *cards = _sidebarSessionStack.arrangedSubviews;
            for (NSUInteger i = 0; i < cards.count; i++) {
                UIView *card = cards[i];
                card.alpha = 0;
                card.transform = CGAffineTransformMakeTranslation(-16, 0);
                [UIView animateWithDuration:0.4 delay:0.05 + i * 0.05 usingSpringWithDamping:0.85 initialSpringVelocity:0 options:0 animations:^{
                    card.alpha = 1;
                    card.transform = CGAffineTransformIdentity;
                } completion:nil];
            }
        } else {
            // Non-animated open: cards plain, in case a previous
            // animated open left one mid-flight.
            for (UIView *card in _sidebarSessionStack.arrangedSubviews) {
                card.alpha = 1;
                card.transform = CGAffineTransformIdentity;
            }
        }
    } else {
        // A closed sidebar forgets the search filter, so the list
        // is whole again next time it opens.
        _sidebarSearchText = nil;
        _sidebarSearchField.text = nil;
        [self rebuildSidebarSessions];
    }
    // Full width: the closed constant is the live width, not a
    // fixed 300, so the panel is fully off-screen at any size.
    CGFloat sidebarWidth = self.view.bounds.size.width;
    if (sidebarWidth <= 0) sidebarWidth = 430;
    _sidebarLeadingConstraint.constant = visible ? 0 : -sidebarWidth;
    void (^animations)(void) = ^{
        [self.view layoutIfNeeded];
    };
    void (^completion)(BOOL) = ^(BOOL finished) {
        (void)finished;
        if (!visible) {
            // Back to typing: refocus the keyboard once the
            // sidebar is gone.
            [self->_input becomeFirstResponder];
        }
    };
    if (animated) {
        // Spring, not a hard cut: the panel slides with a soft
        // spring, the way a split-view sidebar moves.
        [UIView animateWithDuration:0.5 delay:0 usingSpringWithDamping:0.8 initialSpringVelocity:0 options:UIViewAnimationOptionCurveEaseOut animations:animations completion:completion];
    } else {
        animations();
        completion(YES);
    }
}

// The >> collapse button in the profile row: closes the sidebar.
- (void)onSidebarCollapse {
    [self chromeSelectionHaptic];
    [self setSidebarVisible:NO animated:YES];
}

// Swipe left on the sidebar closes it. The delegate keeps this
// off the bottom bar (see gestureRecognizer:shouldReceiveTouch:).
- (void)onSidebarSwipeLeft:(UISwipeGestureRecognizer *)swipe {
    (void)swipe;
    [self chromeSelectionHaptic];
    [self setSidebarVisible:NO animated:YES];
}

// The profile row: opens About, the guest's identity screen.
- (void)onSidebarProfile {
    [self chromeLightHaptic];
    [self tx_presentSidebarDetail:[[TXAboutViewController alloc] init]];
}

// Present a sidebar destination (About, engine log, Localhost)
// full-screen in a navigation controller with a Done button, the
// startup screen's pattern. The sidebar closes underneath it.
- (void)tx_presentSidebarDetail:(UIViewController *)vc {
    vc.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                                                        target:self
                                                                                        action:@selector(tx_dismissSidebarDetail)];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    nav.modalPresentationStyle = UIModalPresentationFullScreen;
    [self setSidebarVisible:NO animated:NO];
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)tx_dismissSidebarDetail {
    [self dismissViewControllerAnimated:YES completion:nil];
}

// The banner's Log button: the engine log (engine.log, then the
// guest console), live.
- (void)onOpenEngineLog {
    [self chromeLightHaptic];
    [self tx_presentSidebarDetail:[[TXLogViewController alloc] init]];
}

// The Localhost nav row: the guest's 127.0.0.1 services, in table
// form (the same source as the About Localhost card).
- (void)onOpenLocalhost {
    [self chromeLightHaptic];
    [self tx_presentSidebarDetail:[[TXLocalhostDetailViewController alloc] init]];
}

// The search pill: typing filters the window list live.
- (void)onSidebarSearchChanged:(UITextField *)field {
    _sidebarSearchText = field.text;
    [self rebuildSidebarSessions];
}

// While the search keyboard is up, the bottom bar lifts above it
// so the search pill stays visible and usable. The bar is anchored
// to the safe bottom with constant -12, so the keyboard constant is
// the keyboard height minus the safe inset, plus the same 12.
- (void)tx_sidebarKeyboardWillShow:(NSNotification *)note {
    if (!_sidebarVisible) return;
    CGRect endFrame = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    CGFloat kbHeight = CGRectGetHeight(endFrame);
    NSTimeInterval duration = [note.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    UIViewAnimationOptions curve = (UIViewAnimationOptions)([note.userInfo[UIKeyboardAnimationCurveUserInfoKey] integerValue] << 16);
    _sidebarBottomBarBottomConstraint.constant = -(kbHeight - self.view.safeAreaInsets.bottom + 12);
    [UIView animateWithDuration:duration delay:0 options:curve animations:^{
        [self.view layoutIfNeeded];
    } completion:nil];
}

- (void)tx_sidebarKeyboardWillHide:(NSNotification *)note {
    if (!_sidebarVisible) return;
    NSTimeInterval duration = [note.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    UIViewAnimationOptions curve = (UIViewAnimationOptions)([note.userInfo[UIKeyboardAnimationCurveUserInfoKey] integerValue] << 16);
    _sidebarBottomBarBottomConstraint.constant = -12;
    [UIView animateWithDuration:duration delay:0 options:curve animations:^{
        [self.view layoutIfNeeded];
    } completion:nil];
}

- (void)onSidebarEdgePan:(UIScreenEdgePanGestureRecognizer *)pan {
    if (pan.state == UIGestureRecognizerStateRecognized) {
        [self chromeSelectionHaptic];
        [self setSidebarVisible:YES animated:YES];
    }
}

// Rebuild the sidebar's window cards from the manager's list.
// Each card: the display name on top and the stable tmux name
// below it, the Grok conversation card's shape — a title and a
// dimmed subtitle, no icon. The selected card gets the dark gray
// rounded fill; unselected cards stay clear. An X closes the
// window (hidden when it is the only one). Tapping a card
// switches to that window; tapping its X closes it. The search
// pill filters by display name or tmux name; the tag is the
// manager's index, so a filtered list still switches and closes
// the right window.
- (void)rebuildSidebarSessions {
    for (UIView *view in _sidebarSessionStack.arrangedSubviews) {
        [_sidebarSessionStack removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    NSArray<TXTerminalSession *> *sessions = _sessionManager.sessions;
    NSString *filter = _sidebarSearchText;
    BOOL filtering = (filter.length > 0);
    NSUInteger shown = 0;
    for (NSUInteger i = 0; i < sessions.count; i++) {
        TXTerminalSession *session = sessions[i];
        if (filtering &&
            [session.displayName rangeOfString:filter options:NSCaseInsensitiveSearch].location == NSNotFound &&
            [session.tmuxName rangeOfString:filter options:NSCaseInsensitiveSearch].location == NSNotFound) {
            continue;
        }
        shown++;
        BOOL selected = (i == _sessionManager.currentIndex);
        UIButton *card = [UIButton buttonWithType:UIButtonTypeSystem];
        card.translatesAutoresizingMaskIntoConstraints = NO;
        card.backgroundColor = selected
            ? [UIColor colorWithWhite:0.11 alpha:1.0]
            : [UIColor clearColor];
        card.layer.cornerRadius = 16;
        card.clipsToBounds = YES;
        card.tag = (NSInteger)i;
        [card addTarget:self action:@selector(onSelectSession:) forControlEvents:UIControlEventTouchUpInside];
        card.accessibilityLabel = session.displayName;
        card.accessibilityHint = @"Switches to this terminal window.";
        UILabel *name = [[UILabel alloc] init];
        name.font = [UIFont systemFontOfSize:20 weight:selected ? UIFontWeightSemibold : UIFontWeightRegular];
        name.textColor = [UIColor whiteColor];
        name.text = session.displayName;
        name.translatesAutoresizingMaskIntoConstraints = NO;
        [card addSubview:name];
        UILabel *detail = [[UILabel alloc] init];
        detail.font = [UIFont systemFontOfSize:15];
        detail.textColor = TXThemeSecondaryTextColor();
        detail.text = session.tmuxName;
        detail.translatesAutoresizingMaskIntoConstraints = NO;
        [card addSubview:detail];
        UIButton *closeButton = [UIButton buttonWithType:UIButtonTypeSystem];
        closeButton.translatesAutoresizingMaskIntoConstraints = NO;
        [closeButton setImage:[UIImage systemImageNamed:@"xmark" withConfiguration:
            [UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIFontWeightSemibold]]
                     forState:UIControlStateNormal];
        closeButton.tintColor = TXThemeSecondaryTextColor();
        closeButton.tag = (NSInteger)i;
        [closeButton addTarget:self action:@selector(onCloseSession:) forControlEvents:UIControlEventTouchUpInside];
        closeButton.accessibilityLabel = @"Close session";
        closeButton.accessibilityHint = @"Closes this terminal window.";
        // The last session never closes.
        closeButton.hidden = (sessions.count <= 1);
        [card addSubview:closeButton];
        [NSLayoutConstraint activateConstraints:@[
            [card.heightAnchor constraintEqualToConstant:68],
            [name.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
            [name.topAnchor constraintEqualToAnchor:card.topAnchor constant:12],
            [name.trailingAnchor constraintEqualToAnchor:closeButton.leadingAnchor constant:-4],
            [detail.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
            [detail.topAnchor constraintEqualToAnchor:name.bottomAnchor constant:2],
            [detail.trailingAnchor constraintEqualToAnchor:closeButton.leadingAnchor constant:-4],
            [closeButton.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-8],
            [closeButton.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
            [closeButton.widthAnchor constraintEqualToConstant:32],
            [closeButton.heightAnchor constraintEqualToConstant:32],
        ]];
        [_sidebarSessionStack addArrangedSubview:card];
    }
    if (filtering && shown == 0) {
        UILabel *empty = [[UILabel alloc] init];
        empty.font = [UIFont systemFontOfSize:17];
        empty.textColor = TXThemeSecondaryTextColor();
        empty.text = [NSString stringWithFormat:@"No windows match \"%@\"", filter];
        empty.numberOfLines = 0;
        empty.translatesAutoresizingMaskIntoConstraints = NO;
        [_sidebarSessionStack addArrangedSubview:empty];
        [NSLayoutConstraint activateConstraints:@[
            [empty.leadingAnchor constraintEqualToAnchor:_sidebarSessionStack.leadingAnchor constant:4],
            [empty.trailingAnchor constraintEqualToAnchor:_sidebarSessionStack.trailingAnchor constant:-4],
        ]];
    }
}

- (void)onSelectSession:(UIButton *)sender {
    [self chromeSelectionHaptic];
    [_sessionManager switchToSessionAtIndex:(NSUInteger)sender.tag];
    [self setSidebarVisible:NO animated:YES];
}

- (void)onCloseSession:(UIButton *)sender {
    [self chromeMediumHaptic];
    [_sessionManager closeSessionAtIndex:(NSUInteger)sender.tag];
}

- (void)onNewSession {
    [self chromeMediumHaptic];
    [_sessionManager createSession];
    // A new session is the current one: close the sidebar so the
    // user lands in it. (If the sidebar was closed, this is a
    // no-op.)
    if (_sidebarVisible) [self setSidebarVisible:NO animated:YES];
}

// Settings, Swipterm's style: a grouped table in a navigation
// controller, presented modally. The terminal's Ghostty view goes
// with it so the font-size stepper can set the live size.
- (void)onOpenSettings {
    [self chromeLightHaptic];
    TXSettingsViewController *settings = [[TXSettingsViewController alloc] init];
    settings.terminalOutput = _output;
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:settings];
    nav.modalPresentationStyle = UIModalPresentationFullScreen;
    [self setSidebarVisible:NO animated:NO];
    [self presentViewController:nav animated:YES completion:nil];
}

// Files: open the Files app at this app's Documents folder, which
// is the TermX folder (file sharing is on). That folder IS the
// live data: the data disk, the image, the logs and the Ghostty
// config all live there, so what Files shows is what the app
// reads and writes — one copy, not a display copy. If the Files
// app cannot be opened, fall back to an in-app document picker
// at the same folder.
- (void)onOpenFiles {
    [self chromeLightHaptic];
    NSURL *filesURL = [NSURL URLWithString:@"shareddocuments://"];
    __weak typeof(self) weakSelf = self;
    [[UIApplication sharedApplication] openURL:filesURL options:@{} completionHandler:^(BOOL success) {
        if (success) return;
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        // The string-based picker API (already used for the JIT
        // pairing-file import): no extra framework, and the
        // deprecated warning is silenced by the build flags.
        UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
            initWithDocumentTypes:@[@"public.folder"] inMode:UIDocumentPickerModeOpen];
        picker.delegate = strongSelf;
        [strongSelf setSidebarVisible:NO animated:NO];
        [strongSelf presentViewController:picker animated:YES completion:nil];
    }];
    [self setSidebarVisible:NO animated:NO];
}

// The Files fallback picker is for browsing the TermX folder only;
// picking a folder is a no-op (the live data is already there).
- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)controller; (void)urls;
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    (void)controller;
}

// Session manager delegate: the list or the current session
// changed — rebuild the sidebar. There is no top bar title any
// more; the session name shows in the sidebar cards.
- (void)sessionManagerDidUpdateSessions:(id)manager {
    (void)manager;
    [self rebuildSidebarSessions];
}

- (void)sessionManager:(id)manager showAlertWithTitle:(NSString *)title message:(NSString *)message {
    (void)manager;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

// The terminal theme changed live (TXGhosttyView reloadConfig
// posts this after pushing the new config): repaint the root
// view in the new theme's background color, so the key row and
// the strip behind the top buttons follow the terminal color at
// once instead of staying black until a restart.
- (void)terminalThemeDidChange:(NSNotification *)note {
    (void)note;
    self.view.backgroundColor = TXTerminalThemeBackgroundColor();
    [self tx_updateEdgeFadeColors];
}

#pragma mark - Actions

// The toggles: tap to latch, tap again (or use it) to release. The
// release paths in sendGhosttyKey/sendTextData/sendBackspace/onPaste
// and the typing delegate use releaseCtrl/releaseAlt below, not
// these — these are the button actions, and they also give the haptic.
- (void)onCtrl {
    _ctrlLatched = !_ctrlLatched;
    [self setToggle:_ctrlButton on:_ctrlLatched];
    [self keyHaptic];
}

- (void)releaseCtrl {
    if (!_ctrlLatched) return;
    _ctrlLatched = NO;
    [self setToggle:_ctrlButton on:NO];
}

- (void)onAlt {
    _altLatched = !_altLatched;
    [self setToggle:_altButton on:_altLatched];
    [self keyHaptic];
}

- (void)releaseAlt {
    if (!_altLatched) return;
    _altLatched = NO;
    [self setToggle:_altButton on:NO];
}

- (void)onMore {
    _secondaryRow.hidden = !_secondaryRow.hidden;
    [self setToggle:_moreButton on:!_secondaryRow.hidden];
    [self keyHaptic];
    if (_secondaryRow.hidden && !_fnRow.hidden) {
        _fnRow.hidden = YES;
        [self setToggle:_fnButton on:NO];
    }
}

- (void)onFn {
    _fnRow.hidden = !_fnRow.hidden;
    [self setToggle:_fnButton on:!_fnRow.hidden];
    [self keyHaptic];
}

// Paste: the clipboard text goes to the guest exactly as if typed,
// newlines included. An empty clipboard is a no-op (nil.length is 0).
// Ghostty's paste wraps the text in bracketed paste when the
// terminal has that mode on, so a paste into a shell does not run
// until the user confirms, and a paste into a TUI is one operation.
// The guest tty input buffer is 4096 bytes, so a paste larger than
// that loses its tail if it goes in one write: split it into 512
// character chunks, one per run-loop turn, so the line discipline
// drains between writes. The chunk boundary never splits a UTF-16
// surrogate pair. The Ctrl latch releases once, on the first chunk,
// the way sendGhosttyKey does for a key button — not once per chunk.
- (void)onPaste {
    NSString *text = [UIPasteboard generalPasteboard].string;
    if (text.length == 0) return;
    // A paste is not a key: a latched modifier releases once, on
    // the first chunk, the way sendGhosttyKey does for a key button —
    // not once per chunk.
    [self releaseCtrl];
    [self releaseAlt];
    [[UIDevice currentDevice] playInputClick];
    [self keyHaptic];
    [self sendPasteChunk:text offset:0];
}

// Copy: the visible screen to the clipboard. Ghostty does not
// expose the scrollback through this API yet, so the old whole-
// transcript copy is not possible here; the visible screen is what
// Copy can reach today. (Full-transcript copy is a follow-up.)
- (void)onCopyAll {
    NSString *transcript = [_output visibleScreenText] ?: @"";
    // Ghostty's screen text ends in a run of newlines for the blank
    // rows at the bottom. Trim the trailing newlines here, in the
    // transcript only.
    while ([transcript hasSuffix:@"\n"]) {
        transcript = [transcript substringToIndex:transcript.length - 1];
    }
    [UIPasteboard generalPasteboard].string = transcript;
    [[UIDevice currentDevice] playInputClick];
    [self keyHaptic];
    // Brief confirmation, the Log screen's pattern (TXLogViewController
    // copyTapped): the button reads "Copied" for 1.5 s, then goes
    // back to "copy". The button itself is the feedback — a toast
    // would need a new view for one word.
    [_copyButton setTitle:@"Copied" forState:UIControlStateNormal];
    UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, @"Copied");
    // Generation token: a second tap must not have its "Copied"
    // cut short by the first tap's timer. Only the latest tap's
    // timer restores the title, so it runs its full 1.5 s.
    NSUInteger generation = ++_copyFeedbackGeneration;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        if (generation != strongSelf->_copyFeedbackGeneration) return;
        [strongSelf->_copyButton setTitle:@"copy" forState:UIControlStateNormal];
    });
}

// One chunk of a paste, then the next chunk on the next run-loop
// turn (dispatch_async on the main queue). Sending the whole paste
// in one write overflows the guest tty's 4096-byte input buffer.
- (void)sendPasteChunk:(NSString *)text offset:(NSUInteger)offset {
    if (offset >= text.length) return;
    NSUInteger len = MIN(512, text.length - offset);
    if (offset + len < text.length) {
        // Do not split a UTF-16 surrogate pair across chunks.
        unichar last = [text characterAtIndex:offset + len - 1];
        if (last >= 0xD800 && last <= 0xDBFF) len -= 1;
    }
    [_output pasteText:[text substringWithRange:NSMakeRange(offset, len)]];
    if (offset + len < text.length) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf) [strongSelf sendPasteChunk:text offset:offset + len];
        });
    }
}

- (void)onKeyboard {
    // Dismiss only, never toggle back on: endEditing resigns
    // whichever field actually owns the keyboard (the hidden _input).
    // Tapping the terminal brings the keyboard back.
    [self.view endEditing:YES];
}

// Tap the terminal to focus the keyboard. A tap anywhere also
// clears a selection (and dismisses its menu), so tapping away
// from selected text is how the selection goes away.
- (void)onTapTerminal:(UITapGestureRecognizer *)tap {
    (void)tap;
    if ([_output hasSelection]) [_output clearSelection];
    [_selectionMenuInteraction dismissMenu];
    [_input becomeFirstResponder];
}

// --- Long-press text selection ---
//
// A hold selects the word under the finger (Ghostty's own mouse
// selection, highlighted in the Metal layer), then the edit menu
// opens with Copy and Paste. Dragging after the hold extends the
// selection; lifting the finger ends the drag and the menu opens
// again at the finger. Copy keeps the selection highlighted; Paste
// clears it and sends the clipboard text to the guest through the
// same path the key row Paste button uses.
//
// The menu is UIEditMenuInteraction (the modern edit-menu API),
// not UIMenuController: the keyboard is owned by a zero-frame
// hidden input field, so making the terminal the first responder
// for UIMenuController would be fragile, while the interaction
// presents the menu wherever it is told to.

// Show the edit menu at the point, with Copy when there is a
// selection and Paste when the pasteboard holds a string. Nothing
// to offer means no menu at all.
- (void)tx_showSelectionMenuAtPoint:(CGPoint)point {
    BOOL hasSelection = [_output hasSelection];
    NSString *pasteboardString = [UIPasteboard generalPasteboard].string;
    BOOL hasPaste = pasteboardString != nil && pasteboardString.length > 0;
    if (!hasSelection && !hasPaste) return;
    _selectionMenuPoint = point;
    UIEditMenuConfiguration *config = [UIEditMenuConfiguration
        configurationWithIdentifier:@"termx-selection"
                        sourcePoint:point];
    [_selectionMenuInteraction presentEditMenuWithConfiguration:config];
}

- (void)onLongPressTerminal:(UILongPressGestureRecognizer *)press {
    CGPoint point = [press locationInView:_output];
    switch (press.state) {
        case UIGestureRecognizerStateBegan: {
            // A full-screen app with mouse reporting on tracks the
            // mouse itself and Ghostty does no selection: offer
            // Paste only, with no selection.
            if ([_output isMouseCaptured]) {
                _selectionDragActive = NO;
                [self tx_showSelectionMenuAtPoint:point];
                return;
            }
            [_output selectWordAtPoint:point];
            _selectionDragActive = YES;
            [self keyHaptic];
            [self tx_showSelectionMenuAtPoint:point];
            break;
        }
        case UIGestureRecognizerStateChanged: {
            if (!_selectionDragActive) break;
            // The menu would sit over the text being selected, so
            // hide it while the drag extends the selection; it
            // comes back when the finger lifts.
            [_selectionMenuInteraction dismissMenu];
            [_output extendSelectionToPoint:point];
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            if (!_selectionDragActive) break;
            _selectionDragActive = NO;
            [_output endSelectionDrag];
            [self tx_showSelectionMenuAtPoint:point];
            break;
        }
        default:
            break;
    }
}

// The menu's contents: Copy when there is a selection, Paste when
// the pasteboard holds a string. Built fresh each time it opens,
// so a Copy after the selection was cleared, or a Paste with an
// empty pasteboard, never appears.
- (UIMenu *)editMenuInteraction:(UIEditMenuInteraction *)interaction
           menuForConfiguration:(UIEditMenuConfiguration *)configuration {
    (void)interaction;
    (void)configuration;
    NSMutableArray<UIMenuElement *> *actions = [NSMutableArray array];
    if ([_output hasSelection]) {
        UIAction *copy = [UIAction actionWithTitle:@"Copy"
                                             image:[UIImage systemImageNamed:@"doc.on.doc"]
                                        identifier:nil
                                           handler:^(__kindof UIAction *action) {
            (void)action;
            [self tx_copySelection];
        }];
        [actions addObject:copy];
    }
    NSString *pasteboardString = [UIPasteboard generalPasteboard].string;
    if (pasteboardString != nil && pasteboardString.length > 0) {
        UIAction *paste = [UIAction actionWithTitle:@"Paste"
                                              image:[UIImage systemImageNamed:@"doc.on.clipboard"]
                                         identifier:nil
                                            handler:^(__kindof UIAction *action) {
            (void)action;
            // Paste clears the selection first (the pasted text
            // replaces it, the way typing over a selection does),
            // then sends the clipboard through the same path the
            // key row Paste button uses.
            if ([_output hasSelection]) [_output clearSelection];
            [self onPaste];
        }];
        [actions addObject:paste];
    }
    return [UIMenu menuWithChildren:actions];
}

// The menu anchors to the point the long press was at (kept in
// _selectionMenuPoint by tx_showSelectionMenuAtPoint:).
- (CGRect)editMenuInteraction:(UIEditMenuInteraction *)interaction
    targetRectForConfiguration:(UIEditMenuConfiguration *)configuration {
    (void)interaction;
    (void)configuration;
    return CGRectMake(_selectionMenuPoint.x - 8, _selectionMenuPoint.y - 8, 16, 16);
}

// Copy the selection to the general pasteboard. The selection
// stays highlighted after the copy, so the user can see what was
// copied (and copy again, or extend it, without re-selecting).
- (void)tx_copySelection {
    NSString *text = [_output selectedText];
    if (text == nil || text.length == 0) return;
    [UIPasteboard generalPasteboard].string = text;
    [self keyHaptic];
}

// The exit drag: a downward pan that begins in the top strip of the
// terminal returns to the startup screen, where Stop, Logs, Install
// and Boot live. While the guest-dead notice is visible the top
// requirement is relaxed: the user is almost always pinned at the
// bottom when the guest dies, and the notice tells them to swipe
// down to return, so the drag must work from any scroll position
// then. The drag only fires when it BEGAN at the bottom of the
// scrollback: a scroll through the history that lands at the
// bottom is a scroll, not an exit, so the at-bottom state is
// captured at Began, not read at Ended. (The scroll pan on the
// terminal yields a downward drag from the top strip at the
// bottom, so the two never fight over the same drag.)
- (void)onExitPan:(UIPanGestureRecognizer *)pan {
    switch (pan.state) {
        case UIGestureRecognizerStateBegan:
            _exitPanStart = [pan locationInView:_output];
            _exitPanBeganAtBottom = [_output isScrolledToBottom];
            break;
        case UIGestureRecognizerStateEnded: {
            CGPoint translation = [pan translationInView:_output];
            BOOL guestDead = _guestStatusLabel && !_guestStatusLabel.hidden;
            if ((_exitPanStart.y < TXConfigExitPanTopStripPt || guestDead) && translation.y > TXConfigExitPanTranslationThresholdPt &&
                fabs(translation.y) > fabs(translation.x) && (_exitPanBeganAtBottom || guestDead)) {
                [self dismissViewControllerAnimated:YES completion:nil];
            }
            break;
        }
        default:
            break;
    }
}

// Let the exit pan watch touches alongside the terminal's own
// gestures, so a drag can be both a scroll and a candidate exit.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    (void)gestureRecognizer; (void)otherGestureRecognizer;
    return YES;
}

// The sidebar's swipe-to-close must not fire from the bottom bar:
// a swipe starting on the search field, the gear or the compose
// button would close the sidebar while the user is trying to use
// it. Touches anywhere else in the sidebar may close it.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    (void)gestureRecognizer;
    if (touch.view && _sidebarBottomBar && [touch.view isDescendantOfView:_sidebarBottomBar]) return NO;
    return YES;
}

// Rotation while the sidebar is closed: the closed leading
// constant is the width at toggle time, so a rotation would leave
// the panel peeking in. Keep it fully off-screen at the live
// width. While open the constant stays 0.
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (!_sidebarVisible && _sidebarLeadingConstraint) {
        CGFloat sidebarWidth = self.view.bounds.size.width;
        if (sidebarWidth > 0) _sidebarLeadingConstraint.constant = -sidebarWidth;
    }
}

#pragma mark - Engine delegate

- (void)termXEngineDidChangeState:(TermXState)state status:(NSString *)status {
    // The only thing the terminal itself does with state: focus the
    // keyboard once the shell is up, so the user can type at once.
    if (state == TermXStateRunning) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_guestStatusLabel.hidden = YES;
            [self->_input becomeFirstResponder];
        });
        return;
    }
    // Failed or Stopped while the terminal is open: without this the
    // screen just goes dead and the user has no idea why. Show a
    // label over the terminal with what happened and how to get back — never auto-dismiss (the user may want the scrollback)
    // and never send anything to the guest. The engine's statusText
    // is appended when it is short enough to read; a long one stays
    // in engine.log. (State changes can arrive off the main thread,
    // hence the dispatch.)
    if (state == TermXStateFailed || state == TermXStateStopped) {
        NSString *headline = state == TermXStateFailed
            ? @"Guest failed — swipe down to return"
            : @"Guest stopped — swipe down to return";
        NSString *detail = (status.length > 0 && status.length <= 100)
            ? [NSString stringWithFormat:@"\n%@", status] : @"";
        NSString *text = [headline stringByAppendingString:detail];
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_guestStatusLabel.text = text;
            self->_guestStatusLabel.hidden = NO;
        });
    }
}

- (void)kernEngineDidReceiveConsoleOutput:(NSData *)data {
    // The runtime calls this on its own thread; Ghostty is only ever
    // fed on the main thread, so keep the whole block there.
    dispatch_async(dispatch_get_main_queue(), ^{
        [self->_output feedGuestOutput:data];
        // Sessions: while a tmux start is pending, "command not
        // found" means tmux is not installed (see the manager).
        // And a fresh "Debian GNU/Linux" login banner while tmux
        // was running means the guest rebooted, so tmux is gone
        // and the session list goes back to one plain shell.
        [self->_sessionManager checkConsoleOutputForTmuxFailure:data];
        if (self->_sessionManager.tmuxStarted) {
            NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
            if (text && [text rangeOfString:@"Debian GNU/Linux"].location != NSNotFound) {
                [self->_sessionManager resetToSingleSession];
            }
        }
    });
}

#pragma mark - Typing

// The software keyboard's Return reaches the delegate here, not
// through shouldChangeCharactersInRange: (a UITextField never
// inserts a newline). Without this method Return does nothing and
// the command never runs. Send Ghostty's Enter and keep the
// keyboard up. Return in the sidebar's search field is the one
// exception: it dismisses the keyboard instead of typing Enter
// into the terminal.
- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    if (textField == _sidebarSearchField) {
        [textField resignFirstResponder];
        return NO;
    }
    [_output sendKey:GHOSTTY_KEY_ENTER mods:[self latchedMods]];
    [self releaseAlt];
    [self releaseCtrl];
    return NO;
}

- (BOOL)textField:(UITextField *)textField shouldChangeCharactersInRange:(NSRange)range
    replacementString:(NSString *)string {
    (void)textField;
    if (string.length == 0 && range.length == 1) {
        // Delete with text in the field (only reachable if the field
        // ever holds text; it is normally empty, so the deleteBackward
        // override on TXTerminalInputField is the live path).
        [self sendBackspace];
        return NO;
    }
    if (string.length == 0) return NO;
    // Work out the key first, then apply the latched modifiers. A
    // lone newline is the software keyboard's Return: it must travel
    // the key path (Ghostty's Enter), not the text path — a text-path
    // newline inside bracketed paste becomes a literal insertion
    // instead of accepting the line. Both latches release on use.
    if ([string isEqualToString:@"\n"]) {
        [_output sendKey:GHOSTTY_KEY_ENTER mods:[self latchedMods]];
        [self releaseAlt];
        [self releaseCtrl];
        return NO;
    }
    if (_ctrlLatched) {
        // Ctrl plus a letter: send the key with the Ctrl modifier,
        // so Ghostty produces the control byte (Ctrl+A is 0x01).
        // The characters [ \ ] map to their keys directly; ^ and _
        // need Shift on their keys, so they fall through to the byte
        // path below (0x1E / 0x1F are not newlines, so the text path
        // forwards them exactly).
        unichar c = [string characterAtIndex:0];
        ghostty_input_key_e key = GHOSTTY_KEY_UNIDENTIFIED;
        if (c >= 'a' && c <= 'z') key = (ghostty_input_key_e)(GHOSTTY_KEY_A + (c - 'a'));
        else if (c >= 'A' && c <= 'Z') key = (ghostty_input_key_e)(GHOSTTY_KEY_A + (c - 'A'));
        else if (c == '[') key = GHOSTTY_KEY_BRACKET_LEFT;
        else if (c == '\\') key = GHOSTTY_KEY_BACKSLASH;
        else if (c == ']') key = GHOSTTY_KEY_BRACKET_RIGHT;
        if (key != GHOSTTY_KEY_UNIDENTIFIED) {
            [_output sendKey:key mods:GHOSTTY_MODS_CTRL | (_altLatched ? GHOSTTY_MODS_ALT : 0)];
            [self releaseAlt];
            [self releaseCtrl];
            return NO;
        }
        // No key mapping (a digit, a space, ^, _): Alt prefixes ESC
        // first, then the control byte — or the character as-is when
        // it has no control byte.
        if (_altLatched) [_output sendText:@"\x1B"];
        uint8_t control = [self controlByteForCharacter:c];
        if (control) {
            NSString *byte = [[NSString alloc] initWithBytes:&control length:1 encoding:NSUTF8StringEncoding];
            if (byte) [_output sendText:byte];
        } else {
            [_output sendText:string];
        }
        [self releaseAlt];
        [self releaseCtrl];
        return NO;
    }
    // No Ctrl: typed text on the key path (sendTypedText:), not
    // the text path. The text path is a paste: Ghostty wraps it in
    // bracketed paste, so each letter lands as pasted text instead
    // of a keystroke. Alt rides as a modifier on the key event —
    // Ghostty's encoder emits ESC plus the character — instead of
    // a separate ESC sent as text.
    [_output sendTypedText:string
                      mods:(_altLatched ? GHOSTTY_MODS_ALT : GHOSTTY_MODS_NONE)];
    [self releaseAlt];
    return NO;
}

// The control byte for a character with Ctrl held: a-z and A-Z map
// to 1-26, [ \ ] ^ _ to ESC FS GS RS US. Anything else has no
// control byte (0), and the character sends as-is.
- (uint8_t)controlByteForCharacter:(unichar)c {
    if (c >= 'a' && c <= 'z') return (uint8_t)(c - 'a' + 1);
    if (c >= 'A' && c <= 'Z') return (uint8_t)(c - 'A' + 1);
    if (c == '[') return 0x1B;
    if (c == '\\') return 0x1C;
    if (c == ']') return 0x1D;
    if (c == '^') return 0x1E;
    if (c == '_') return 0x1F;
    return 0;
}

#pragma mark - Keyboard

- (void)keyboardWillChange:(NSNotification *)note {
    // The keyboard showing or hiding moves the toolbar; the
    // terminal's grid does not resize with it (the surface is
    // the full view height now, so the grid is stable and the
    // prompt stays where it is, behind the key row, visible
    // through its glass). The view itself is full-screen and
    // never moves — only the toolbar rides up and down.
    CGRect end = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    CGRect inView = [self.view convertRect:end fromView:nil];
    // The toolbar is anchored to the safe-area bottom, but the
    // keyboard frame runs to the screen bottom (it covers the home
    // indicator). Counting the full keyboard height against the safe
    // area leaves a ~34 pt gap between the toolbar and the keyboard.
    // Count only the part of the keyboard above the safe-area bottom.
    CGFloat safeBottom = self.view.bounds.size.height - self.view.safeAreaInsets.bottom;
    CGFloat height = MAX(0, safeBottom - inView.origin.y);
    _toolbarBottom.constant = -4 - height;
    NSTimeInterval duration = [note.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    // The keyboard's own animation curve: without it the toolbar
    // moves on the default ease-in-out while the keyboard moves on
    // its curve, and the two visibly separate. The curve value maps
    // to animation options by shifting it into the options field.
    NSInteger curveValue = [note.userInfo[UIKeyboardAnimationCurveUserInfoKey] integerValue];
    UIViewAnimationOptions options = (UIViewAnimationOptions)(curveValue << 16);
    [UIView animateWithDuration:duration delay:0 options:options animations:^{
        [self.view layoutIfNeeded];
    } completion:nil];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    // Observable in engine.log: with the timer cycles fixed, this
    // line proves the VC is actually freed when the terminal is
    // dismissed. Its absence after a dismiss means a retain cycle
    // is still holding it.
    TXLogEngine(@"TerminalViewController dealloc");
    [_repeatTimer invalidate];
}

@end
