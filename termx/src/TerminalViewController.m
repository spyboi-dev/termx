// TerminalViewController implementation. See the header.
//
// The terminal screen follows NewTerm 3's model (hbang/NewTerm, Apache-2.0):
// a scrolling terminal, system monospace font, and the keyboard toolbar
// above the software keyboard: Ctrl, Alt, Shift, Esc, Tab, More, Backspace,
// Return, Left, Right and hide-keyboard on the primary row (11 keys, 33 pt);
// Home, End, PgUp, PgDn, Del, Copy, Paste, Fn, Up and Down on the secondary
// row; F1-F12 on a horizontally scrolling Fn row. Alt prefixes ESC to the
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
- (UIColor *)tx_effectiveTerminalBackgroundColor;
- (UIColor *)tx_chromeForegroundColor;
- (UIColor *)tx_latchColor;
- (BOOL)tx_isLightTheme;
- (void)tx_applyThemeToChrome;
- (void)tx_applyAccessibilityDisplaySettings;
- (void)tx_updateTerminalAccessibilityValue;
- (void)tx_updateSidebarCompactLayout;
- (BOOL)tx_hapticsEnabled;
- (void)tx_repositionBootPromptIfNeeded;
- (void)onOpenStartup;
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
    // Premium Offer card's gradient: #1D4ED8 to #2563EB. The top
    // stop is #2563EB, not #3B82F6: white 22 pt bold on #3B82F6
    // is only 3.68:1, and the 16 pt subtitle needs 4.5:1.
    CGFloat top[4] = {37.0 / 255, 99.0 / 255, 235.0 / 255, 1};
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

// F1-F12 go through Ghostty's key path (addGhosttyKey), not legacy
// byte tables: Ghostty's encoder adapts to application cursor keys
// and the kitty protocol, which hard-coded ESC O P…S never does.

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
// is one glass surface (the toolbar); the keys on it are plain
// tinted icons with no glass of their own (see keyButton:).
// The sidebar is not glass any more: it is pure black, the Grok
// sidebar's shape.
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
    UIButton *_shiftButton;
    UIButton *_moreButton;
    UIButton *_fnButton;
    BOOL _ctrlLatched;
    BOOL _altLatched;
    BOOL _shiftLatched;
    // A double-tap on a latched modifier locks it (Swipterm's
    // sticky keys: a locked modifier stays latched until toggled
    // off, so it is not released by using a key). One BOOL and one
    // last-tap time per modifier.
    BOOL _ctrlLocked;
    BOOL _altLocked;
    BOOL _shiftLocked;
    CFAbsoluteTime _ctrlLastTapAt;
    CFAbsoluteTime _altLastTapAt;
    CFAbsoluteTime _shiftLastTapAt;
    UIStackView *_secondaryRow;
    UIScrollView *_fnRow;
    NSLayoutConstraint *_toolbarBottom;
    UIView *_toolbar; // the key-row bar; the grid runs behind it
    BOOL _didClearScreenOnBoot; // clear-on-boot already done for this terminal instance
    BOOL _exitPanBeganAtBottom; // the terminal was at the bottom when the exit drag began
    // Long-press text selection: the gesture, the edit menu it
    // opens, the point the menu anchors to, and whether a
    // selection drag (hold, then drag to extend) is in progress.
    UILongPressGestureRecognizer *_selectionLongPress;
    UIEditMenuInteraction *_selectionMenuInteraction;
    CGPoint _selectionMenuPoint;
    BOOL _selectionDragActive;
    // Tap-a-link: the URL the tap found under the finger, for the
    // link menu (Open/Copy). Set by tx_showLinkMenuForURL: just
    // before the menu is presented, read by the edit-menu delegate
    // when the configuration's identifier is @"termx-link".
    NSString *_linkMenuURL;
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
    NSMutableArray<UIButton *> *_keyButtons; // every key-row button, re-tinted on theme change
    UIButton *_panelButton; // top Sessions button, re-tinted on theme change
    UIButton *_addButton; // top + button, re-tinted on theme change
    UIVisualEffectView *_toolbarGlass; // key-row glass, hidden under Reduce Transparency
    UIButton *_sidebarProfileButton; // first sidebar element, for VoiceOver layout change
    NSLayoutConstraint *_bannerHeightConstraint; // >=92, or 0 in compact height
    NSLayoutConstraint *_bannerZeroHeightConstraint; // 0 in compact height only
    BOOL _sidebarHasOpenedOnce; // card stagger runs on the first open only
    BOOL _userHasTyped; // any key/typed input since boot, gates prompt-row repositioning
    CGSize _lastLayoutSize; // last laid-out size, for rotation detection
    BOOL _terminalAXUpdatePending; // coalesced VoiceOver value update scheduled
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
    // Paste serialisation: a generation counter (a new paste, a
    // dismiss, a window switch or a guest death invalidates the
    // in-flight one) and an in-flight flag (a second paste while
    // one runs is ignored, not interleaved with it).
    NSUInteger _pasteGeneration;
    BOOL _pasteInFlight;
    // Input gating: a generation for the transient "input ignored"
    // notice, so a later notice is not hidden by an earlier one's
    // timer.
    NSUInteger _inputDroppedFeedbackGeneration;
    // Enter dedupe: the last time an Enter was sent, so the two
    // Return paths (textFieldShouldReturn: and the "\n" branch)
    // cannot send two Enters for one press.
    NSTimeInterval _lastEnterSentAt;
    // Live output held until the surface is sized: output fed
    // before then would land in TXGhosttyView's shared pending
    // buffer and be replayed (its DSR/DA/CPR replies dropped),
    // so the controller holds live bytes itself and feeds them
    // live once the viewport reports rows.
    NSMutableData *_pendingLiveOutput;
    // Arrow repeat: the button currently repeating, so a lift on
    // one arrow never stops another arrow's repeat.
    __weak UIButton *_repeatButton;
    // Gestures the controller must tell apart in its delegate:
    // the sidebar edge pan, the close swipe and its pan twin,
    // the sidebar list scroll, and the exit pan.
    UIScreenEdgePanGestureRecognizer *_sidebarEdgePan;
    UISwipeGestureRecognizer *_sidebarCloseSwipe;
    UIPanGestureRecognizer *_sidebarClosePan;
    UIScrollView *_sidebarScrollView;
    UIPanGestureRecognizer *_exitPan;
    // Exit pan: the true touch start, captured in
    // shouldReceiveTouch: before the recognizer has moved ~10 pt.
    CGPoint _exitPanTouchStart;
    BOOL _exitPanTouchStartValid;
    // Selection autoscroll: while a selection drag is near the
    // top/bottom edge, a timer re-extends the selection at the
    // edge. TXGhosttyView exposes no scroll API, so this drives
    // the drag point itself; the last drag point is kept here.
    NSTimer *_selectionAutoscrollTimer;
    CGFloat _selectionAutoscrollDirection;
    CGPoint _selectionDragPoint;
    // Reboot detection: the tail of recent console output, kept
    // across chunks so a login banner split across two chunks
    // still matches.
    NSMutableData *_rebootBannerTail;
    // Hardware keyboard: the UIKeyCommands, built once.
    NSArray<UIKeyCommand *> *_hardwareKeyCommands;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    // The root view is the terminal background color, not black:
    // it shows through behind the key row and the strip behind
    // the floating top buttons, so those areas follow the terminal
    // color instead of staying black when the theme changes. The
    // color comes from the config file Ghostty actually loaded
    // (see tx_effectiveTerminalBackgroundColor), not just the
    // selected theme, so a hand-edited background line cannot
    // leave the chrome on a different color from the grid.
    self.view.backgroundColor = [self tx_effectiveTerminalBackgroundColor];
    // Haptics default: ON unless Settings turned it off. The
    // Settings screen registers the same default, but this screen
    // must not read the key before Settings has ever opened, or
    // boolForKey would read NO and silence every haptic.
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{@"TXHapticsEnabled": @YES}];
    // Display-accessibility changes apply live: Reduce
    // Transparency / Increase Contrast re-skin the chrome, and a
    // Dynamic Type change rebuilds the sidebar cards in the new
    // sizes (the chrome labels scale themselves).
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(tx_accessibilityDisplaySettingsDidChange:)
                                                 name:UIAccessibilityReduceTransparencyStatusDidChangeNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(tx_accessibilityDisplaySettingsDidChange:)
                                                 name:UIAccessibilityDarkerSystemColorsStatusDidChangeNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(tx_contentSizeCategoryDidChange:)
                                                 name:UIContentSizeCategoryDidChangeNotification
                                               object:nil];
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
    // It is an accessibility element (static text) whose value is
    // the visible screen's last lines, updated on output (see
    // tx_updateTerminalAccessibilityValue) — without this the
    // terminal was invisible to VoiceOver entirely.
    _output.isAccessibilityElement = YES;
    _output.accessibilityTraits = UIAccessibilityTraitStaticText;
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
        if (![strongSelf tx_hapticsEnabled]) return;
        [strongSelf->_bellHaptic impactOccurred];
        [strongSelf->_bellHaptic prepare];
    };
    // The grid size changed — a pinch zoom, a rotation, the
    // keyboard showing: push it to the guest, so bash/vim/t3 reflow
    // to the new width instead of laying out for the old one and
    // cutting text off at the right edge. Swipterm's resize callback
    // reaches its guest pty the same way; TermX's goes over vsock
    // to the guest bridge (KernEngine pushWinsizeRows:cols:, fix10
    // applies it to ttyS0 with TIOCSWINSZ and SIGWINCH). The proxy
    // coalesces rapid resizes to the latest size and no-ops while
    // the guest is down. The callback fires on the main thread; the
    // push is safe from any thread. Note the order: the callback
    // gives (cols, rows), the push takes (rows, cols).
    _output.onViewportSizeChange = ^(uint16_t cols, uint16_t rows) {
        [engine pushWinsizeRows:rows cols:cols];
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
    _panelButton = panelButton;
    UIButton *addButton = [self glassCircleButtonWithSymbol:@"plus" action:@selector(onNewSession)];
    addButton.accessibilityLabel = @"New session";
    addButton.accessibilityHint = @"Opens a new terminal window.";
    [self.view addSubview:addButton];
    _addButton = addButton;
    UILayoutGuide *topSafe = self.view.safeAreaLayoutGuide;
    // Leading/trailing anchor to the safe area, not the view edges:
    // in landscape the leading safe inset clears the Dynamic
    // Island / sensor housing.
    [NSLayoutConstraint activateConstraints:@[
        [panelButton.topAnchor constraintEqualToAnchor:topSafe.topAnchor constant:8],
        [panelButton.leadingAnchor constraintEqualToAnchor:topSafe.leadingAnchor constant:16],
        [addButton.topAnchor constraintEqualToAnchor:topSafe.topAnchor constant:8],
        [addButton.trailingAnchor constraintEqualToAnchor:topSafe.trailingAnchor constant:-16],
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
    // A terminal is not prose: no smart quotes/dashes, no smart
    // insert/delete, no spell checking, and an ASCII keyboard so
    // the software keyboard never offers emoji or accented keys.
    _input.smartQuotesType = UITextSmartQuotesTypeNo;
    _input.smartDashesType = UITextSmartDashesTypeNo;
    _input.smartInsertDeleteType = UITextSmartInsertDeleteTypeNo;
    _input.spellCheckingType = UITextSpellCheckingTypeNo;
    _input.keyboardType = UIKeyboardTypeASCIICapable;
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

    // The bar's background is Liquid Glass, so the terminal text
    // shows through the key row instead of the bar reading as a
    // solid dark strip: the grid fills the view to the bottom edge
    // and the text scrolls behind the bar, dimmed by the glass and
    // eased by the bottom fade. It takes no touches (the keys on
    // top of it do), and it is pinned to the bar's edges, so it
    // grows with the bar when the Fn or secondary row opens. The
    // keys on it are plain tinted icons, not glass buttons of
    // their own — one glass surface only (see keyButton:).
    // Under Reduce Transparency this glass is hidden and the bar
    // gets an opaque fill instead (see
    // tx_applyAccessibilityDisplaySettings).
    UIVisualEffectView *toolbarGlass = TXLiquidGlassEffectView();
    _toolbarGlass = toolbarGlass;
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
        // Through Ghostty's key path with the latched modifiers,
        // not legacy bytes: Ghostty's encoder adapts to
        // application cursor keys and the kitty protocol, and a
        // latched Ctrl/Alt actually applies instead of being
        // released before the bytes are sent.
        [self addGhosttyKey:fnStack title:title key:(ghostty_input_key_e)(GHOSTTY_KEY_F1 + i)];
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

    // Secondary row (hidden until More is toggled): Home End PgUp
    // PgDn Del Copy Paste Fn Up Down — ten keys. Paste and the
    // Up/Down arrows moved here from the primary row so the primary
    // row is back to 11 keys at 33 pt (see keyCircleDiameter):
    // Paste and Up/Down are used less often than Left/Right, and
    // every key stays reachable, one tap away on More.
    _secondaryRow = [[UIStackView alloc] init];
    _secondaryRow.translatesAutoresizingMaskIntoConstraints = NO;
    _secondaryRow.axis = UILayoutConstraintAxisHorizontal;
    _secondaryRow.spacing = 4;
    _secondaryRow.distribution = UIStackViewDistributionEqualSpacing;
    _secondaryRow.alignment = UIStackViewAlignmentCenter;
    // Through Ghostty's key path, not hard-coded legacy bytes:
    // Ghostty's encoder adapts to application cursor keys
    // (DECCKM) and the kitty protocol, which ESC[H / ESC[F /
    // ESC O P…S sent as text never do.
    [self addGhosttyKey:_secondaryRow title:@"home" key:GHOSTTY_KEY_HOME];
    [self addGhosttyKey:_secondaryRow title:@"end" key:GHOSTTY_KEY_END];
    [self addGhosttyKey:_secondaryRow title:@"pgup" key:GHOSTTY_KEY_PAGE_UP];
    [self addGhosttyKey:_secondaryRow title:@"pgdn" key:GHOSTTY_KEY_PAGE_DOWN];
    [self addGhosttyKey:_secondaryRow title:@"del" key:GHOSTTY_KEY_DELETE];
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
    // Paste: the clipboard icon (the icon itself is picked in
    // keyButton). Same action, same chunked paste, same haptics
    // as before — it just lives on the secondary row now.
    UIButton *pasteButton = [self keyButton:@"paste"];
    pasteButton.accessibilityHint = @"Pastes the clipboard into the terminal.";
    [pasteButton addTarget:self action:@selector(onPaste) forControlEvents:UIControlEventTouchUpInside];
    [_secondaryRow addArrangedSubview:pasteButton];
    _fnButton = [self keyButton:@"fn"];
    [_fnButton addTarget:self action:@selector(onFn) forControlEvents:UIControlEventTouchUpInside];
    _fnButton.accessibilityHint = @"Shows or hides the function key row.";
    [_secondaryRow addArrangedSubview:_fnButton];
    // Up/Down live here with the other navigation keys; Left/Right
    // stay on the primary row, next to the keys they are used with.
    [self addArrowKey:_secondaryRow title:@"↑" tag:1];
    [self addArrowKey:_secondaryRow title:@"↓" tag:2];
    _secondaryRow.hidden = YES;
    [rows addArrangedSubview:_secondaryRow];

    // Primary row: Ctrl Alt Shift Esc Tab More Backspace Return
    // Left Right hide-keyboard — eleven keys at 33 pt (see
    // keyCircleDiameter). Paste moved to the secondary row and
    // Up/Down with it, so the row is back above the 28 pt iOS
    // minimum without dropping Backspace or Return.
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
    _shiftButton = [self keyButton:@"shift"];
    [_shiftButton addTarget:self action:@selector(onShift) forControlEvents:UIControlEventTouchUpInside];
    _shiftButton.accessibilityHint = @"Toggles the Shift modifier for the next key.";
    [primary addArrangedSubview:_shiftButton];
    [self addGhosttyKey:primary title:@"esc" key:GHOSTTY_KEY_ESCAPE];
    [self addGhosttyKey:primary title:@"tab" key:GHOSTTY_KEY_TAB];
    _moreButton = [self keyButton:@"more"];
    [_moreButton addTarget:self action:@selector(onMore) forControlEvents:UIControlEventTouchUpInside];
    _moreButton.accessibilityHint = @"Shows or hides the second key row.";
    [primary addArrangedSubview:_moreButton];
    // Backspace and Return on the key row itself: the software
    // keyboard's keys are hidden behind the toolbar while typing,
    // and the row had neither.
    UIButton *backspaceButton = [self keyButton:@"⌫"];
    [backspaceButton addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
        (void)action;
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [[UIDevice currentDevice] playInputClick];
        [strongSelf keyHaptic];
        [strongSelf sendBackspace];
    }] forControlEvents:UIControlEventTouchUpInside];
    [primary addArrangedSubview:backspaceButton];
    [self addGhosttyKey:primary title:@"⏎" key:GHOSTTY_KEY_ENTER];
    // Arrows: two separate circular buttons, left and right, each
    // with its own touch target and hold-to-repeat. Up/Down live
    // on the secondary row (see above).
    // All four repeat while held. The tag is the direction (0 left,
    // 1 up, 2 down, 3 right), not the position, so the order here
    // is visual only: left/right next to each other.
    [self addArrowKey:primary title:@"←" tag:0];
    [self addArrowKey:primary title:@"→" tag:3];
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
        // up behind the top buttons to the top edge. The top
        // buttons and the key row float over it. The view is
        // full-screen, but the grid ends above the key row
        // (surfaceBottomInset, set from the toolbar's top in
        // viewDidLayoutSubviews), so the prompt, on the grid's
        // last row, stays readable above it instead of sitting
        // behind the key row.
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
        // The fade overlaps 10 pt INTO the toolbar and reaches
        // full opacity before the toolbar's top edge (see
        // tx_buildEdgeFades), so text fades out before it can pop
        // back in through the key-row glass.
        [_bottomEdgeFade.bottomAnchor constraintEqualToAnchor:toolbar.topAnchor constant:10],
        [_bottomEdgeFade.heightAnchor constraintEqualToConstant:TXConfigEdgeFadeHeightPt + 10],
        // Centred as a group: the leading/trailing are lower
        // bounds only, so in landscape the bar does not stretch
        // full-width (see the width cap below).
        [toolbar.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [toolbar.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.leadingAnchor constant:8],
        [toolbar.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.trailingAnchor constant:-8],
        [rows.leadingAnchor constraintEqualToAnchor:toolbar.leadingAnchor constant:4],
        [rows.trailingAnchor constraintEqualToAnchor:toolbar.trailingAnchor constant:-4],
        [rows.topAnchor constraintEqualToAnchor:toolbar.topAnchor constant:8],
        [rows.bottomAnchor constraintEqualToAnchor:toolbar.bottomAnchor constant:-4],
        [_fnRow.heightAnchor constraintEqualToConstant:TXConfigKeyRowHeightPt],
        [_secondaryRow.heightAnchor constraintEqualToConstant:TXConfigKeyRowHeightPt],
        [primary.heightAnchor constraintEqualToConstant:TXConfigKeyRowHeightPt],
    ]];
    // Landscape width cap: full width in portrait, at most 470 pt
    // wide in landscape, centred — so the 33 pt keys sit as a group
    // instead of stretching across ~916 pt with ~54 pt gaps.
    NSLayoutConstraint *toolbarWidth = [toolbar.widthAnchor constraintEqualToAnchor:self.view.widthAnchor constant:-16];
    toolbarWidth.priority = UILayoutPriorityDefaultHigh;
    toolbarWidth.active = YES;
    NSLayoutConstraint *toolbarMaxWidth = [toolbar.widthAnchor constraintLessThanOrEqualToConstant:470];
    toolbarMaxWidth.active = YES;
    // The toolbar rides above the software keyboard when it appears.
    _toolbarBottom = [toolbar.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-4];
    _toolbarBottom.active = YES;

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(keyboardWillChange:)
                                                 name:UIKeyboardWillChangeFrameNotification object:nil];
    // Backgrounding clears the same transient input state as
    // leaving the screen: latched modifiers, the arrow repeat,
    // and any in-flight paste.
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(tx_appWillResignActive:)
                                                 name:UIApplicationWillResignActiveNotification object:nil];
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
    // One finger only, and this controller as delegate: a
    // two-finger hold is a pinch, not a selection — the delegate
    // refuses it in gestureRecognizerShouldBegin:.
    _selectionLongPress.numberOfTouchesRequired = 1;
    _selectionLongPress.delegate = self;
    [_output addGestureRecognizer:_selectionLongPress];
    // The pinch lives inside TXGhosttyView, but its recognizer is
    // on the same view: find it and take its delegate, so a pinch
    // never recognises simultaneously with the long-press
    // selection (see shouldRecognizeSimultaneously…).
    for (UIGestureRecognizer *recognizer in _output.gestureRecognizers) {
        if ([recognizer isKindOfClass:[UIPinchGestureRecognizer class]]) {
            recognizer.delegate = self;
        }
    }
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
    _exitPan = exitPan;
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
    // Opaque dark fill, not a translucent pill: on a Light terminal
    // theme the root view behind it is white, and a translucent
    // fill over white washes the notice out. #E6EDF3 on this fill
    // passes 4.5:1 on either theme.
    _guestStatusLabel.backgroundColor = [UIColor colorWithWhite:0.08 alpha:1.0];
    _guestStatusLabel.textColor = TXThemeForegroundColor();
    _guestStatusLabel.font = [UIFont systemFontOfSize:[UIFont preferredFontForTextStyle:UIFontTextStyleFootnote].pointSize weight:UIFontWeightMedium];
    _guestStatusLabel.adjustsFontForContentSizeCategory = YES;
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
        [_guestStatusLabel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [_guestStatusLabel.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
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
    // VoiceOver reads the identity too, not just the destination:
    // "About, termx@iphone".
    profileButton.accessibilityLabel = @"About, termx@iphone";
    profileButton.accessibilityHint = @"Opens the About screen.";
    [_sidebarView addSubview:profileButton];
    _sidebarProfileButton = profileButton;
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
    profileName.font = [UIFont systemFontOfSize:[UIFont preferredFontForTextStyle:UIFontTextStyleHeadline].pointSize weight:UIFontWeightSemibold];
    profileName.adjustsFontForContentSizeCategory = YES;
    profileName.numberOfLines = 0;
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
    bannerTitle.font = [UIFont systemFontOfSize:[UIFont preferredFontForTextStyle:UIFontTextStyleTitle2].pointSize weight:UIFontWeightBold];
    bannerTitle.adjustsFontForContentSizeCategory = YES;
    bannerTitle.numberOfLines = 0;
    bannerTitle.textColor = [UIColor whiteColor];
    bannerTitle.text = @"Debian 13";
    bannerTitle.translatesAutoresizingMaskIntoConstraints = NO;
    [banner addSubview:bannerTitle];
    UILabel *bannerSubtitle = [[UILabel alloc] init];
    bannerSubtitle.font = [UIFont systemFontOfSize:[UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline].pointSize];
    bannerSubtitle.adjustsFontForContentSizeCategory = YES;
    bannerSubtitle.numberOfLines = 0;
    // Full-opacity white: 70% white on the blue gradient was
    // 2.59:1 at the top — below 4.5:1 for 16 pt regular text.
    // Full white on the gradient's mid #2C68E7 is 4.95:1.
    bannerSubtitle.textColor = [UIColor whiteColor];
    bannerSubtitle.text = @"Linux 6.18 · tmux";
    bannerSubtitle.translatesAutoresizingMaskIntoConstraints = NO;
    [banner addSubview:bannerSubtitle];
    UIButton *bannerButton = [UIButton buttonWithType:UIButtonTypeSystem];
    bannerButton.backgroundColor = [UIColor colorWithRed:30.0 / 255 green:64.0 / 255 blue:175.0 / 255 alpha:1.0];
    bannerButton.layer.cornerRadius = 22;
    bannerButton.clipsToBounds = YES;
    bannerButton.translatesAutoresizingMaskIntoConstraints = NO;
    [bannerButton setTitle:@"Log" forState:UIControlStateNormal];
    bannerButton.titleLabel.font = [UIFont systemFontOfSize:[UIFont preferredFontForTextStyle:UIFontTextStyleHeadline].pointSize weight:UIFontWeightSemibold];
    bannerButton.titleLabel.adjustsFontForContentSizeCategory = YES;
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
    newWindowRow.accessibilityHint = @"Opens a new terminal window.";
    [_sidebarView addSubview:newWindowRow];
    UIButton *filesRow = [self tx_sidebarNavRowWithSymbol:@"folder" title:@"Files" action:@selector(onOpenFiles)];
    filesRow.accessibilityHint = @"Opens the TermX folder in Files.";
    [_sidebarView addSubview:filesRow];
    UIButton *localhostRow = [self tx_sidebarNavRowWithSymbol:@"globe" title:@"Localhost" action:@selector(onOpenLocalhost)];
    localhostRow.accessibilityHint = @"Shows the guest's local services.";
    [_sidebarView addSubview:localhostRow];
    // Startup: the visible way back to the startup screen. The
    // downward swipe from the top strip still works as the
    // shortcut, but the only way back must not be an invisible
    // gesture.
    UIButton *startupRow = [self tx_sidebarNavRowWithSymbol:@"house" title:@"Startup" action:@selector(onOpenStartup)];
    startupRow.accessibilityHint = @"Returns to the startup screen.";
    [_sidebarView addSubview:startupRow];

    // "Windows": the section header over the window list, the
    // Grok "Conversations" header's shape.
    UILabel *windowsHeader = [[UILabel alloc] init];
    windowsHeader.font = [UIFont systemFontOfSize:[UIFont preferredFontForTextStyle:UIFontTextStyleHeadline].pointSize weight:UIFontWeightSemibold];
    windowsHeader.adjustsFontForContentSizeCategory = YES;
    windowsHeader.accessibilityTraits = UIAccessibilityTraitHeader;
    windowsHeader.textColor = TXThemeSecondaryTextColor();
    windowsHeader.text = @"Windows";
    windowsHeader.translatesAutoresizingMaskIntoConstraints = NO;
    [_sidebarView addSubview:windowsHeader];

    // Window cards: a scrollable vertical stack, rebuilt whenever
    // the session list changes or the search filter changes.
    UIScrollView *sidebarScroll = [[UIScrollView alloc] init];
    sidebarScroll.translatesAutoresizingMaskIntoConstraints = NO;
    [_sidebarView addSubview:sidebarScroll];
    _sidebarScrollView = sidebarScroll;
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
    // Opaque dark fill: the translucent fill washed out on a Light
    // terminal theme, and the #999 placeholder on it was 2.85:1.
    searchPill.backgroundColor = [UIColor colorWithWhite:0.12 alpha:1.0];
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
    searchField.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    searchField.adjustsFontForContentSizeCategory = YES;
    searchField.textColor = [UIColor whiteColor];
    searchField.tintColor = [UIColor whiteColor];
    // The placeholder states the scope ("Search windows"), not
    // just "Search" — the VoiceOver label already said it.
    searchField.attributedPlaceholder = [[NSAttributedString alloc] initWithString:@"Search windows"
        attributes:@{NSForegroundColorAttributeName: TXThemeSecondaryTextColor()}];
    searchField.clearButtonMode = UITextFieldViewModeWhileEditing;
    searchField.returnKeyType = UIReturnKeySearch;
    // A filter, not prose: no autocorrection, no capitalisation,
    // no smart quotes/dashes, or the filter text itself changes
    // under the user.
    searchField.autocorrectionType = UITextAutocorrectionTypeNo;
    searchField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    searchField.smartQuotesType = UITextSmartQuotesTypeNo;
    searchField.smartDashesType = UITextSmartDashesTypeNo;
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
    // The sidebar content scrolls as one list: the profile row is
    // fixed at the top and the bottom bar fixed at the bottom, but
    // the banner, the nav rows, the Windows header and the window
    // cards all live inside the scroll view's content stack. In
    // compact height (landscape, ~430 pt tall) the fixed stack
    // used to be ~428 pt plus the 64 pt bottom bar, squeezing the
    // window list to zero height; now the banner and nav rows
    // scroll with the list instead of fighting it for space.
    UIStackView *sidebarContentStack = [[UIStackView alloc] init];
    sidebarContentStack.axis = UILayoutConstraintAxisVertical;
    sidebarContentStack.spacing = 8;
    sidebarContentStack.translatesAutoresizingMaskIntoConstraints = NO;
    [sidebarScroll addSubview:sidebarContentStack];
    // Re-parenting: these were added to _sidebarView above;
    // adding them as arranged subviews moves them into the stack.
    [sidebarContentStack addArrangedSubview:banner];
    [sidebarContentStack addArrangedSubview:newWindowRow];
    [sidebarContentStack addArrangedSubview:filesRow];
    [sidebarContentStack addArrangedSubview:localhostRow];
    [sidebarContentStack addArrangedSubview:startupRow];
    [sidebarContentStack addArrangedSubview:windowsHeader];
    [sidebarContentStack addArrangedSubview:_sidebarSessionStack];
    [sidebarContentStack setCustomSpacing:20 afterView:banner];
    [sidebarContentStack setCustomSpacing:24 afterView:startupRow];
    [sidebarContentStack setCustomSpacing:8 afterView:windowsHeader];
    _bannerHeightConstraint = [banner.heightAnchor constraintGreaterThanOrEqualToConstant:92];
    _bannerHeightConstraint.active = YES;
    _bannerZeroHeightConstraint = [banner.heightAnchor constraintEqualToConstant:0];
    [NSLayoutConstraint activateConstraints:@[
        [profileButton.leadingAnchor constraintEqualToAnchor:_sidebarView.safeAreaLayoutGuide.leadingAnchor constant:20],
        [profileButton.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [profileButton.heightAnchor constraintGreaterThanOrEqualToConstant:56],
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
        [collapseButton.trailingAnchor constraintEqualToAnchor:_sidebarView.safeAreaLayoutGuide.trailingAnchor constant:-20],
        [collapseButton.centerYAnchor constraintEqualToAnchor:profileButton.centerYAnchor],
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
        [bannerSubtitle.bottomAnchor constraintLessThanOrEqualToAnchor:banner.bottomAnchor constant:-16],
        [bannerButton.trailingAnchor constraintEqualToAnchor:banner.trailingAnchor constant:-16],
        [bannerButton.centerYAnchor constraintEqualToAnchor:banner.centerYAnchor],
        [bannerButton.heightAnchor constraintEqualToConstant:44],
        [bannerButton.widthAnchor constraintEqualToConstant:72],
        [sidebarScroll.topAnchor constraintEqualToAnchor:profileButton.bottomAnchor constant:8],
        [sidebarScroll.leadingAnchor constraintEqualToAnchor:_sidebarView.leadingAnchor],
        [sidebarScroll.trailingAnchor constraintEqualToAnchor:_sidebarView.trailingAnchor],
        [sidebarScroll.bottomAnchor constraintEqualToAnchor:bottomBar.topAnchor constant:-8],
        [sidebarContentStack.leadingAnchor constraintEqualToAnchor:sidebarScroll.contentLayoutGuide.leadingAnchor constant:16],
        [sidebarContentStack.trailingAnchor constraintEqualToAnchor:sidebarScroll.contentLayoutGuide.trailingAnchor constant:-16],
        [sidebarContentStack.topAnchor constraintEqualToAnchor:sidebarScroll.contentLayoutGuide.topAnchor constant:8],
        [sidebarContentStack.bottomAnchor constraintEqualToAnchor:sidebarScroll.contentLayoutGuide.bottomAnchor constant:-8],
        [sidebarContentStack.widthAnchor constraintEqualToAnchor:sidebarScroll.frameLayoutGuide.widthAnchor constant:-32],
        [bottomBar.leadingAnchor constraintEqualToAnchor:_sidebarView.leadingAnchor constant:16],
        [bottomBar.trailingAnchor constraintEqualToAnchor:_sidebarView.trailingAnchor constant:-16],
        [bottomBar.heightAnchor constraintGreaterThanOrEqualToConstant:64],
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
    edgePan.delegate = self;
    [self.view addGestureRecognizer:edgePan];
    _sidebarEdgePan = edgePan;
    // Swipe left on the sidebar closes it, the way a sheet
    // dismisses. The delegate keeps it off the bottom bar, so a
    // swipe starting on the search field never closes the sidebar
    // under the user's finger.
    UISwipeGestureRecognizer *closeSwipe = [[UISwipeGestureRecognizer alloc]
        initWithTarget:self action:@selector(onSidebarSwipeLeft:)];
    closeSwipe.direction = UISwipeGestureRecognizerDirectionLeft;
    closeSwipe.delegate = self;
    [_sidebarView addGestureRecognizer:closeSwipe];
    _sidebarCloseSwipe = closeSwipe;
    // A drag, not just a flick: a slow leftward drag tracks the
    // panel and dismisses past a distance/velocity threshold
    // (onSidebarClosePan:). The swipe stays as the flick fallback.
    UIPanGestureRecognizer *closePan = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(onSidebarClosePan:)];
    closePan.delegate = self;
    [_sidebarView addGestureRecognizer:closePan];
    _sidebarClosePan = closePan;

    [self rebuildSidebarSessions];

    // First paint of the theme-aware chrome (key/top-button
    // foregrounds, fades) and the Reduce Transparency / Increase
    // Contrast treatment, from the live settings.
    [self tx_applyThemeToChrome];
    [self tx_applyAccessibilityDisplaySettings];
    [self tx_updateSidebarCompactLayout];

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
    // Bottom strip: transparent at its top, fading to opaque
    // before the toolbar's top edge — the strip overlaps 10 pt
    // into the toolbar (see viewDidLoad), and the opaque stop sits
    // at 80% of the strip, so text is fully faded out by the time
    // it reaches the glass instead of popping back in through it
    // dimmed. Lengthening the strip upward instead would only move
    // the pop point.
    // The fade starts late (the top half stays clear) so scrolling
    // text stays readable as it approaches the key row.
    _bottomEdgeFade = [[UIView alloc] init];
    _bottomEdgeFade.translatesAutoresizingMaskIntoConstraints = NO;
    _bottomEdgeFade.userInteractionEnabled = NO;
    _bottomEdgeFadeView = [[TXEdgeFadeView alloc] init];
    _bottomEdgeFadeView.translatesAutoresizingMaskIntoConstraints = NO;
    // The fade starts late (the top half stays clear) and reaches
    // full opacity at 80% of the strip — above the toolbar's top
    // edge, since the strip overlaps 10 pt into the toolbar.
    _bottomEdgeFadeView.locations = @[@0, @0.55, @0.80];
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
    // The color is the background Ghostty actually loaded, from
    // the config file — not the selected theme (see
    // tx_effectiveTerminalBackgroundColor).
    UIColor *bg = [self tx_effectiveTerminalBackgroundColor];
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
    CGFloat gridHeight = _output.bounds.size.height - _output.surfaceBottomInset;
    uint16_t rows = _output.viewportRows;
    CGFloat rowHeight;
    if (rows > 0 && gridHeight > 0) {
        rowHeight = gridHeight / rows;
    } else {
        // The grid has not reported yet (the resize callback is
        // async). Fall back to the font size times the line
        // height (1.2): the bare font size underestimates the real
        // cell height, so the prompt landed a row or two low.
        rowHeight = TXTermFontSize() * 1.2;
    }
    if (rowHeight <= 0) rowHeight = TXTermFontSize() * 1.2;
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
    // Pick up a hand-edited ghostty-config.conf (a background line
    // changed in Files while this screen was away): the fades and
    // root view re-derive from the file Ghostty loaded.
    [self tx_applyThemeToChrome];
    [self tx_updateTerminalAccessibilityValue];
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
            // the top buttons; the grid ends above the key row,
            // so only the cursor's starting row moves. The log
            // itself is not lost: it stays in guest.log and
            // engine.log.
            NSUInteger promptRow = [strongSelf tx_bootPromptRow];
            NSString *seq = promptRow > 0
                ? [NSString stringWithFormat:@"\x1B[2J\x1B[3J\x1B[H\x1B[%luB", (unsigned long)promptRow]
                : @"\x1B[2J\x1B[3J\x1B[H";
            [strongSelf->_output feedGuestOutput:[seq dataUsingEncoding:NSASCIIStringEncoding]];
            // The shell prompt is only ever printed by the shell
            // itself, never by the boot log — but only when it is
            // the prompt: a substring search for "@iphone:" anywhere
            // would fire on any boot-log line containing it. The
            // check is anchored to the last non-empty line starting
            // with "termx@iphone:", the prompt's own shape.
            NSData *buffer = [strongSelf->_engine bufferedConsoleOutput];
            NSString *bufferText = [[NSString alloc] initWithData:buffer encoding:NSUTF8StringEncoding];
            BOOL hasPrompt = NO;
            if (bufferText) {
                NSArray<NSString *> *bufferLines = [bufferText componentsSeparatedByString:@"\n"];
                for (NSInteger li = (NSInteger)bufferLines.count - 1; li >= 0; li--) {
                    NSString *line = [bufferLines[li] stringByTrimmingCharactersInSet:
                        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
                    if (!line.length) continue;
                    hasPrompt = [line hasPrefix:@"termx@iphone:"];
                    break;
                }
            }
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
    // Leaving the screen clears transient input state: latched
    // modifiers (their teal tint would otherwise survive unseen),
    // including a lock (a locked modifier is a deliberate hold, but
    // it is invisible once the screen is gone, so it goes too),
    // the arrow repeat, an in-flight paste, and a selection
    // autoscroll.
    [self stopKeyRepeat];
    _ctrlLocked = NO;
    _altLocked = NO;
    _shiftLocked = NO;
    [self releaseCtrl];
    [self releaseAlt];
    [self releaseShift];
    [self tx_cancelPaste];
    [self tx_stopSelectionAutoscroll];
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
    if ([title isEqualToString:@"shift"]) return @"Shift";
    if ([title isEqualToString:@"⌫"]) return @"Backspace";
    if ([title isEqualToString:@"⏎"]) return @"Return";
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
    if ([title isEqualToString:@"shift"]) return @"⇧";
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
// the widest row — 11 keys on the primary row (the secondary has
// 10, the Fn row scrolls). The toolbar is 8 pt in from each screen
// edge, the rows have 4 pt insets, the gaps are 4 pt:
// (portrait width - 16 - 8 - 40) / 11. On a 430 pt screen that is
// 33 pt, back above the 28 pt iOS minimum. Computed from the
// screen, so it adapts to narrower phones — and floored at 28 pt:
// keys are never smaller than the minimum, under any circumstance.
- (CGFloat)keyCircleDiameter {
    CGFloat portraitWidth = MIN(UIScreen.mainScreen.bounds.size.width,
                                UIScreen.mainScreen.bounds.size.height);
    return MAX(28, floor((portraitWidth - 16 - 8 - 40) / 11.0));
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
    // so a key never renders as an empty circle. The rounded glass
    // keys are the look the user asked for back (the bug-hunt pass
    // made them plain glyphs on the toolbar's glass and he called
    // that out), so the glass stays even though the toolbar behind
    // them is glass too. The foreground stays theme-aware (black
    // glyphs on a Light theme, white on dark — see
    // tx_chromeForegroundColor), so the keys read on every theme.
    // The Ctrl/Alt latch still reads: setToggle tints the glass
    // teal through the configuration's baseBackgroundColor, with
    // a border as the second cue.
    UIButtonConfiguration *config = [UIButtonConfiguration glassButtonConfiguration];
    UIImage *icon = TXKeyIconForTitle(title);
    NSString *glyph = nil;
    if (icon) {
        config.image = icon;
    } else {
        glyph = TXKeyGlyphForTitle(title);
        config.title = glyph;
    }
    config.baseForegroundColor = [self tx_chromeForegroundColor];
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
    if (!_keyButtons) _keyButtons = [NSMutableArray array];
    [_keyButtons addObject:b];
    return b;
}

// A light tap for a key press. The generator is prepared again
// after each impact, so the next press is ready. Gated on the
// TXHapticsEnabled setting (default YES): when off, no haptic
// fires from any of the five generators.
- (void)keyHaptic {
    if (![self tx_hapticsEnabled]) return;
    [_keyHaptic impactOccurred];
    [_keyHaptic prepare];
}

// The latched modifiers as a Ghostty modifier mask, for the key
// calls below. A latched Ctrl, Alt or Shift applies to the next key
// press and releases — the release paths in sendGhosttyKey/
// sendBackspace and the typing delegate use releaseCtrl/releaseAlt/
// releaseShift below, not the button actions.
- (ghostty_input_mods_e)latchedMods {
    ghostty_input_mods_e mods = GHOSTTY_MODS_NONE;
    if (_ctrlLatched) mods |= GHOSTTY_MODS_CTRL;
    if (_altLatched) mods |= GHOSTTY_MODS_ALT;
    if (_shiftLatched) mods |= GHOSTTY_MODS_SHIFT;
    return mods;
}

// Whether the guest can take input at all: only while it is
// Running. During boot the guest is not at a prompt yet, and
// after it stops or fails KernEngine drops input silently — so
// every send path checks this first and shows feedback instead
// of dropping a keystroke with no trace.
- (BOOL)tx_engineAcceptsInput {
    return _engine.state == TermXStateRunning;
}

// The feedback for a dropped keystroke/paste: a transient notice
// over the terminal ("Guest is still booting" / "Guest is not
// running"), shown only when the guest-dead notice is not already
// up, and hidden again after 1.5 s unless a newer notice or the
// dead notice has replaced it.
- (void)tx_showInputDroppedFeedback {
    if (_guestStatusLabel && !_guestStatusLabel.hidden) return;
    NSString *message = (_engine.state == TermXStateBooting)
        ? @"Guest is still booting — input ignored"
        : @"Guest is not running — input ignored";
    _guestStatusLabel.text = message;
    _guestStatusLabel.hidden = NO;
    NSUInteger generation = ++_inputDroppedFeedbackGeneration;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        if (generation != strongSelf->_inputDroppedFeedbackGeneration) return;
        if (![strongSelf->_guestStatusLabel.text isEqualToString:message]) return;
        strongSelf->_guestStatusLabel.hidden = YES;
    });
}

// Backgrounding: same transient-input cleanup as leaving the
// screen (see viewWillDisappear:).
- (void)tx_appWillResignActive:(NSNotification *)note {
    (void)note;
    [self stopKeyRepeat];
    [self releaseCtrl];
    [self releaseAlt];
    [self releaseShift];
    [self tx_cancelPaste];
    [self tx_stopSelectionAutoscroll];
}

// Invalidate the in-flight paste, if any: its next chunk sees a
// stale generation and stops. Called on dismiss, window switch,
// guest death and resign-active.
- (void)tx_cancelPaste {
    _pasteGeneration++;
    _pasteInFlight = NO;
}

// Feed live output the controller held while the surface was
// unsized (see kernEngineDidReceiveConsoleOutput:). Live bytes,
// fed live — never through the replay path.
- (void)tx_flushHeldLiveOutput {
    if (!_pendingLiveOutput.length) return;
    if (_output.viewportRows == 0) return;
    NSData *data = [_pendingLiveOutput copy];
    [_pendingLiveOutput setLength:0];
    [_output feedGuestOutput:data];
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
    [self tx_sendGhosttyKey:key mods:[self latchedMods] withFeedback:feedback];
}

// A special key with an explicit modifier mask: the latched
// modifiers for key-row keys, or latched + hardware modifiers
// for a hardware-keyboard command. Gated on the guest Running;
// the latches release on use either way.
- (void)tx_sendGhosttyKey:(ghostty_input_key_e)key mods:(ghostty_input_mods_e)mods withFeedback:(BOOL)feedback {
    _userHasTyped = YES;
    if (![self tx_engineAcceptsInput]) {
        [self tx_showInputDroppedFeedback];
        [self releaseAlt];
        [self releaseCtrl];
        [self releaseShift];
        return;
    }
    if (feedback) {
        [[UIDevice currentDevice] playInputClick];
        [self keyHaptic];
    }
    [_output sendKey:key mods:mods];
    [self releaseAlt];
    [self releaseCtrl];
    [self releaseShift];
}

// Backspace: the Backspace key through Ghostty, with the latched
// modifiers (a latched Alt reads as delete-word in readline). The
// latches release here, or they would stay latched and turn the
// next typed letter into a control byte. Gated on the guest
// Running, like every other send path.
- (void)sendBackspace {
    if (![self tx_engineAcceptsInput]) {
        [self tx_showInputDroppedFeedback];
        [self releaseAlt];
        [self releaseCtrl];
        [self releaseShift];
        return;
    }
    [_output sendKey:GHOSTTY_KEY_BACKSPACE mods:[self latchedMods]];
    [self releaseAlt];
    [self releaseCtrl];
    [self releaseShift];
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
// need a tap per line. The repeat belongs to the button being held:
// a lift on one arrow never stops another arrow's repeat.
- (void)arrowTouchDown:(UIButton *)sender {
    _repeatButton = sender;
    [self startKeyRepeat:[self arrowKeyForTag:sender.tag]];
}

- (void)arrowTouchUp:(UIButton *)sender {
    if (_repeatButton && _repeatButton != sender) return;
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
    _repeatButton = nil;
}

- (void)setToggle:(UIButton *)button on:(BOOL)on locked:(BOOL)locked {
    // The toggle state lives on `selected`. The visual is a tint
    // on the plain configuration: teal when latched, no tint when
    // not. Tint alone is not the whole cue: a latched key also
    // gets a 1.5 pt border, so the state does not depend on color
    // alone. A locked key (double-tap, see onCtrl) gets a thicker
    // 2.5 pt border, so latched and locked read differently. On a
    // Light theme the latch is a darker teal (#0F766E): the
    // standard teal is 2.6:1 on white. VoiceOver reads the value
    // as On, Locked, or Off.
    button.selected = on;
    UIButtonConfiguration *config = [button.configuration copy];
    config.baseBackgroundColor = on ? [self tx_latchColor] : nil;
    button.configuration = config;
    button.layer.cornerRadius = [self keyCircleDiameter] / 2;
    button.layer.borderWidth = on ? (locked ? 2.5 : 1.5) : 0;
    button.layer.borderColor = [[self tx_chromeForegroundColor] colorWithAlphaComponent:0.6].CGColor;
    button.clipsToBounds = YES;
    button.accessibilityValue = locked ? @"Locked" : (on ? @"On" : @"Off");
}

#pragma mark - Sessions (top buttons / sidebar)

// A standalone circular glass button: the button itself is the
// glass (glassButtonConfiguration, capsule corner style at 44 pt
// renders as a circle), so it floats over the terminal with
// exactly one glass layer. Used only where there is no glass
// container behind the button — the top panel and + buttons.
// Inside a glass surface use a plain configuration (see
// keyButton:) instead, or the ring doubles.
- (UIButton *)glassCircleButtonWithSymbol:(NSString *)symbol action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    UIButtonConfiguration *config = [UIButtonConfiguration glassButtonConfiguration];
    config.image = [UIImage systemImageNamed:symbol withConfiguration:
        [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightMedium]];
    // Theme-aware: black on a Light terminal theme, white on dark.
    config.baseForegroundColor = [self tx_chromeForegroundColor];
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
    label.font = [UIFont systemFontOfSize:[UIFont preferredFontForTextStyle:UIFontTextStyleTitle2].pointSize weight:UIFontWeightRegular];
    label.adjustsFontForContentSizeCategory = YES;
    label.numberOfLines = 0;
    label.textColor = [UIColor whiteColor];
    label.text = title;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:label];
    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintGreaterThanOrEqualToConstant:56],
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
    if (![self tx_hapticsEnabled]) return;
    [_chromeLightHaptic impactOccurred];
    [_chromeLightHaptic prepare];
}

- (void)chromeMediumHaptic {
    if (![self tx_hapticsEnabled]) return;
    [_chromeMediumHaptic impactOccurred];
    [_chromeMediumHaptic prepare];
}

- (void)chromeSelectionHaptic {
    if (![self tx_hapticsEnabled]) return;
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
    // The sidebar is a full-screen opaque panel: pause Ghostty's
    // frame tick while it covers the terminal, resume on close.
    [_output setCovered:visible];
    if (visible) {
        // The keyboard would cover the sidebar's bottom bar; dismiss
        // it while the sidebar is open. Tapping the search pill
        // brings it back for filtering.
        [self.view endEditing:YES];
        // Latched modifiers hide behind the full-screen sidebar:
        // release them now, or a Ctrl latched before opening
        // silently turns the next typed letter into a control byte.
        // The arrow repeat stops too — a held arrow under the
        // sidebar must not keep sending.
        [self stopKeyRepeat];
        [self releaseCtrl];
        [self releaseAlt];
        [self releaseShift];
        // Cards stagger in on the first open only, and never under
        // Reduce Motion (cards arrive already in place). The
        // stagger used to replay on every open for a list the user
        // had already seen — with 10 windows the last card was
        // still animating ~1 s after opening.
        if (animated && !UIAccessibilityIsReduceMotionEnabled() && !_sidebarHasOpenedOnce) {
            _sidebarHasOpenedOnce = YES;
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
        // is whole again next time it opens. The bottom bar's
        // keyboard lift goes back to its resting constant too, and
        // the search field resigns — otherwise a lift from the last
        // search stays stale under the next open.
        _sidebarSearchText = nil;
        _sidebarSearchField.text = nil;
        [_sidebarSearchField resignFirstResponder];
        _sidebarBottomBarBottomConstraint.constant = -12;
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
        // VoiceOver: announce the layout change, focused on the
        // first sidebar element when opening, the Sessions button
        // when closing.
        UIAccessibilityPostNotification(UIAccessibilityLayoutChangedNotification,
            visible ? (id)self->_sidebarProfileButton : (id)self->_panelButton);
    };
    // Reduce Motion: open instantly, no 0.5 s spring. Damping 1.0,
    // not 0.8: a sidebar slide is not momentum-driven, so a
    // critically damped spring settles cleaner.
    if (animated && !UIAccessibilityIsReduceMotionEnabled()) {
        // Spring, not a hard cut: the panel slides with a soft
        // spring, the way a split-view sidebar moves.
        [UIView animateWithDuration:0.5 delay:0 usingSpringWithDamping:1.0 initialSpringVelocity:0 options:UIViewAnimationOptionCurveEaseOut animations:animations completion:completion];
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

// A leftward drag on the sidebar closes it, tracking the panel:
// the panel follows the finger, and past 80 pt (or a fast flick
// past 30 pt) it dismisses; otherwise it springs back. The swipe
// stays as the flick fallback.
- (void)onSidebarClosePan:(UIPanGestureRecognizer *)pan {
    switch (pan.state) {
        case UIGestureRecognizerStateChanged: {
            CGFloat tx = [pan translationInView:_sidebarView].x;
            if (tx < 0) {
                _sidebarLeadingConstraint.constant = tx;
                [self.view layoutIfNeeded];
            }
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled: {
            CGFloat tx = [pan translationInView:_sidebarView].x;
            CGFloat vx = [pan velocityInView:_sidebarView].x;
            if ((tx < -80 || (vx < -500 && tx < -30)) && _sidebarVisible) {
                [self setSidebarVisible:NO animated:YES];
            } else {
                _sidebarLeadingConstraint.constant = 0;
                if (UIAccessibilityIsReduceMotionEnabled()) {
                    [self.view layoutIfNeeded];
                } else {
                    [UIView animateWithDuration:0.25 animations:^{
                        [self.view layoutIfNeeded];
                    }];
                }
            }
            break;
        }
        default:
            break;
    }
}

// The profile row: opens About, the guest's identity screen.
- (void)onSidebarProfile {
    [self chromeLightHaptic];
    [self tx_presentSidebarDetail:[[TXAboutViewController alloc] init]];
}

// The Startup nav row: the visible way back to the startup
// screen. The downward swipe from the top strip stays as the
// shortcut.
- (void)onOpenStartup {
    [self chromeLightHaptic];
    [self dismissViewControllerAnimated:YES completion:nil];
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
    // The keyboard frame is in screen coordinates and can be
    // empty or off-screen (an undocked/split keyboard, or a
    // hardware keyboard with no software keyboard at all): use
    // only the part that actually overlaps this view, and do
    // nothing when there is none.
    CGRect inView = [self.view convertRect:endFrame fromView:nil];
    CGFloat kbHeight = CGRectGetHeight(CGRectIntersection(inView, self.view.bounds));
    if (kbHeight <= 0) return;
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
        // Already open: setSidebarVisible: would early-return, but
        // the haptic must not fire for a no-op.
        if (_sidebarVisible) return;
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
        // Selected card: a stronger fill (white 0.22, not 0.11)
        // plus a teal leading indicator. The 0.11 fill was 1.23:1
        // against the black sidebar, and Semibold vs Regular was
        // the only other cue.
        card.backgroundColor = selected
            ? [UIColor colorWithWhite:0.22 alpha:1.0]
            : [UIColor clearColor];
        card.layer.cornerRadius = 16;
        card.clipsToBounds = YES;
        card.tag = (NSInteger)i;
        [card addTarget:self action:@selector(onSelectSession:) forControlEvents:UIControlEventTouchUpInside];
        // VoiceOver reads the tmux name too: the sublabel below
        // was never read.
        card.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", session.displayName, session.tmuxName];
        card.accessibilityHint = @"Switches to this terminal window.";
        UIView *selectedIndicator = [[UIView alloc] init];
        selectedIndicator.backgroundColor = TXThemeAccentColor();
        selectedIndicator.translatesAutoresizingMaskIntoConstraints = NO;
        selectedIndicator.hidden = !selected;
        [card addSubview:selectedIndicator];
        UILabel *name = [[UILabel alloc] init];
        name.font = [UIFont systemFontOfSize:[UIFont preferredFontForTextStyle:UIFontTextStyleHeadline].pointSize weight:selected ? UIFontWeightSemibold : UIFontWeightRegular];
        name.adjustsFontForContentSizeCategory = YES;
        name.numberOfLines = 2;
        name.textColor = [UIColor whiteColor];
        name.text = session.displayName;
        name.translatesAutoresizingMaskIntoConstraints = NO;
        [card addSubview:name];
        UILabel *detail = [[UILabel alloc] init];
        detail.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
        detail.adjustsFontForContentSizeCategory = YES;
        detail.numberOfLines = 2;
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
            [card.heightAnchor constraintGreaterThanOrEqualToConstant:68],
            [selectedIndicator.leadingAnchor constraintEqualToAnchor:card.leadingAnchor],
            [selectedIndicator.widthAnchor constraintEqualToConstant:4],
            [selectedIndicator.topAnchor constraintEqualToAnchor:card.topAnchor],
            [selectedIndicator.bottomAnchor constraintEqualToAnchor:card.bottomAnchor],
            [name.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
            [name.topAnchor constraintEqualToAnchor:card.topAnchor constant:12],
            [name.trailingAnchor constraintEqualToAnchor:closeButton.leadingAnchor constant:-4],
            [detail.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
            [detail.topAnchor constraintEqualToAnchor:name.bottomAnchor constant:2],
            [detail.trailingAnchor constraintEqualToAnchor:closeButton.leadingAnchor constant:-4],
            [detail.bottomAnchor constraintLessThanOrEqualToAnchor:card.bottomAnchor constant:-12],
            [closeButton.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-8],
            [closeButton.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
            // 44 pt hit target, the HIG minimum; the glyph stays 13 pt.
            [closeButton.widthAnchor constraintEqualToConstant:44],
            [closeButton.heightAnchor constraintEqualToConstant:44],
        ]];
        [_sidebarSessionStack addArrangedSubview:card];
    }
    if (filtering && shown == 0) {
        UILabel *empty = [[UILabel alloc] init];
        empty.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
        empty.adjustsFontForContentSizeCategory = YES;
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
    [self tx_cancelPaste];
    [_sessionManager switchToSessionAtIndex:(NSUInteger)sender.tag];
    [self setSidebarVisible:NO animated:YES];
}

- (void)onCloseSession:(UIButton *)sender {
    [self chromeMediumHaptic];
    [self tx_cancelPaste];
    [_sessionManager closeSessionAtIndex:(NSUInteger)sender.tag];
}

- (void)onNewSession {
    [self chromeMediumHaptic];
    [self tx_cancelPaste];
    // Only close the sidebar when creation actually started:
    // createSession returns NO when it no-ops (a start already in
    // flight, or the shell not at a prompt — the manager alerts),
    // and the user stays in the sidebar then.
    BOOL started = [_sessionManager createSession];
    if (started && _sidebarVisible) [self setSidebarVisible:NO animated:YES];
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
// view, the key/top-button foregrounds and the fades in the new
// theme's colors, so the chrome follows the terminal at once
// instead of staying black until a restart.
- (void)terminalThemeDidChange:(NSNotification *)note {
    (void)note;
    [self tx_applyThemeToChrome];
    [self tx_applyAccessibilityDisplaySettings];
}

// The background color Ghostty actually loaded: the `background =`
// line in Documents/ghostty-config.conf, last one wins (the same
// file ghostty_config_load_file reads in reloadConfig). The
// selected theme alone is not enough: if the user hand-edits
// `background =` in Files, Ghostty renders the hand-edited color
// while the theme default would keep the fades and root view on
// the old one, and the opaque end of each fade would mismatch the
// terminal background. Falls back to the selected theme when the
// file has no background line (or cannot be read).
- (UIColor *)tx_effectiveTerminalBackgroundColor {
    NSString *content = [NSString stringWithContentsOfFile:TXTerminalThemeConfigPath()
                                                    encoding:NSUTF8StringEncoding error:nil];
    UIColor *found = nil;
    for (NSString *line in [content componentsSeparatedByString:@"\n"]) {
        NSString *trimmed = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (![trimmed hasPrefix:@"background"]) continue;
        NSString *rest = [[trimmed substringFromIndex:@"background".length]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (![rest hasPrefix:@"="]) continue; // "background-opacity" is not the background
        NSString *value = [[rest substringFromIndex:1]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (value.length != 7 || ![value hasPrefix:@"#"]) continue;
        unsigned int rgb = 0;
        if (sscanf([value UTF8String] + 1, "%06x", &rgb) != 1) continue;
        found = [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                                green:((rgb >> 8) & 0xFF) / 255.0
                                 blue:(rgb & 0xFF) / 255.0
                                alpha:1.0];
    }
    return found ?: TXTerminalThemeBackgroundColor();
}

// Whether the effective terminal background is light, by relative
// luminance (Rec. 709). The chrome foreground, latch color and
// status bar style all key off this one test.
- (BOOL)tx_isLightTheme {
    UIColor *bg = [self tx_effectiveTerminalBackgroundColor];
    CGFloat r = 0, g = 0, b = 0, a = 1;
    if (![bg getRed:&r green:&g blue:&b alpha:&a]) return NO;
    return (0.2126 * r + 0.7152 * g + 0.0722 * b) > 0.5;
}

// The chrome foreground for the terminal background's luminance:
// black glyphs on light themes, white on dark. White key glyphs
// on glass over a white terminal were ~1.1:1.
- (UIColor *)tx_chromeForegroundColor {
    return [self tx_isLightTheme] ? [UIColor blackColor] : [UIColor whiteColor];
}

// The latched-modifier tint: Andarium teal on dark themes, a
// darker teal (#0F766E) on light ones — the standard teal is
// 2.6:1 on white.
- (UIColor *)tx_latchColor {
    if ([self tx_isLightTheme]) {
        return [UIColor colorWithRed:0x0F / 255.0 green:0x76 / 255.0 blue:0x6E / 255.0 alpha:1.0];
    }
    return TXThemeAccentColor();
}

// Repaint every piece of chrome from the effective terminal
// background: the root view, the key and top-button foregrounds,
// and the edge fades. Called on theme change, on appear (a
// hand-edited config file), and once at the end of viewDidLoad.
- (void)tx_applyThemeToChrome {
    UIColor *bg = [self tx_effectiveTerminalBackgroundColor];
    self.view.backgroundColor = bg;
    UIColor *fg = [self tx_chromeForegroundColor];
    for (UIButton *key in _keyButtons) {
        UIButtonConfiguration *config = [key.configuration copy];
        config.baseForegroundColor = fg;
        key.configuration = config;
    }
    if (_panelButton) {
        UIButtonConfiguration *config = [_panelButton.configuration copy];
        config.baseForegroundColor = fg;
        _panelButton.configuration = config;
    }
    if (_addButton) {
        UIButtonConfiguration *config = [_addButton.configuration copy];
        config.baseForegroundColor = fg;
        _addButton.configuration = config;
    }
    [self tx_updateEdgeFadeColors];
    [self setNeedsStatusBarAppearanceUpdate];
}

// Reduce Transparency / Increase Contrast treatment for the
// chrome. Under Reduce Transparency the toolbar glass is hidden
// for an opaque fill (theme background), the keys get an opaque
// fill, and the top buttons get an opaque circular backing —
// translucent glass stays translucent otherwise. Under Increase
// Contrast the toolbar and the keys gain a 1 pt border.
- (void)tx_applyAccessibilityDisplaySettings {
    BOOL reduceTransparency = UIAccessibilityIsReduceTransparencyEnabled();
    BOOL increaseContrast = UIAccessibilityDarkerSystemColorsEnabled();
    UIColor *bg = [self tx_effectiveTerminalBackgroundColor];
    UIColor *fg = [self tx_chromeForegroundColor];
    if (_toolbarGlass) _toolbarGlass.hidden = reduceTransparency;
    if (_toolbar) {
        _toolbar.backgroundColor = reduceTransparency ? bg : [UIColor clearColor];
        _toolbar.layer.borderWidth = increaseContrast ? 1 : 0;
        _toolbar.layer.borderColor = [[fg colorWithAlphaComponent:0.4] CGColor];
    }
    UIColor *keyFill = [self tx_isLightTheme]
        ? [UIColor colorWithWhite:0.92 alpha:1.0]
        : [UIColor colorWithWhite:0.15 alpha:1.0];
    for (UIButton *key in _keyButtons) {
        UIButtonConfiguration *config = [key.configuration copy];
        if (reduceTransparency) {
            config.baseBackgroundColor = key.selected ? [self tx_latchColor] : keyFill;
        } else {
            config.baseBackgroundColor = key.selected ? [self tx_latchColor] : nil;
        }
        key.configuration = config;
        key.layer.cornerRadius = [self keyCircleDiameter] / 2;
        key.layer.borderWidth = increaseContrast ? 1 : (key.selected ? 1.5 : 0);
        key.layer.borderColor = [[fg colorWithAlphaComponent:0.6] CGColor];
        key.clipsToBounds = YES;
    }
    if (_panelButton) {
        _panelButton.backgroundColor = reduceTransparency ? keyFill : [UIColor clearColor];
        _panelButton.layer.cornerRadius = 22;
        _panelButton.clipsToBounds = YES;
    }
    if (_addButton) {
        _addButton.backgroundColor = reduceTransparency ? keyFill : [UIColor clearColor];
        _addButton.layer.cornerRadius = 22;
        _addButton.clipsToBounds = YES;
    }
}

- (void)tx_accessibilityDisplaySettingsDidChange:(NSNotification *)note {
    (void)note;
    [self tx_applyAccessibilityDisplaySettings];
}

- (void)tx_contentSizeCategoryDidChange:(NSNotification *)note {
    (void)note;
    // The chrome labels scale themselves (adjustsFontForContentSize
    // Category); the window cards are rebuilt, so their labels pick
    // up the new text style sizes too.
    [self rebuildSidebarSessions];
}

// In compact height (landscape) the banner collapses to nothing,
// leaving more of the window list visible. The banner and nav rows
// already scroll with the list (see viewDidLoad), so this is extra
// room, not the fix itself.
- (void)tx_updateSidebarCompactLayout {
    if (!_bannerHeightConstraint || !_bannerZeroHeightConstraint) return;
    BOOL compact = self.traitCollection.verticalSizeClass == UIUserInterfaceSizeClassCompact;
    _bannerHeightConstraint.active = !compact;
    _bannerZeroHeightConstraint.active = compact;
    UIView *banner = (UIView *)_bannerHeightConstraint.firstItem;
    banner.hidden = compact;
}

// The terminal's VoiceOver value: the visible screen's last eight
// non-empty lines (the prompt line and the most recent output).
// Coalesced to at most one update per 0.3 s — output arrives in
// bursts, and visibleScreenText reads the Ghostty surface each time.
- (void)tx_updateTerminalAccessibilityValue {
    if (_terminalAXUpdatePending) return;
    _terminalAXUpdatePending = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_terminalAXUpdatePending = NO;
        NSString *text = [strongSelf->_output visibleScreenText] ?: @"";
        NSMutableArray<NSString *> *kept = [NSMutableArray array];
        for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
            NSString *trimmed = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if (trimmed.length) [kept addObject:trimmed];
        }
        while (kept.count > 8) [kept removeObjectAtIndex:0];
        strongSelf->_output.accessibilityValue = [kept componentsJoinedByString:@"\n"];
    });
}

// The haptics gate: the TXHapticsEnabled setting (default YES,
// registered in viewDidLoad). Every haptic call site goes through
// keyHaptic / the chrome haptics / the bell block, and each checks
// this — when off, no haptic fires.
- (BOOL)tx_hapticsEnabled {
    return [[NSUserDefaults standardUserDefaults] boolForKey:@"TXHapticsEnabled"];
}

// After a rotation the grid reflows and the prompt is no longer
// guaranteed to sit below the top chrome. Re-home the cursor to
// the recomputed prompt row — only if no user input has happened
// yet, so a typed command is never disturbed. Best effort and
// cosmetic by design.
- (void)tx_repositionBootPromptIfNeeded {
    if (!_didClearScreenOnBoot || _userHasTyped) return;
    NSUInteger promptRow = [self tx_bootPromptRow];
    NSString *seq = promptRow > 0
        ? [NSString stringWithFormat:@"\x1B[H\x1B[%luB", (unsigned long)promptRow]
        : @"\x1B[H";
    [_output feedGuestOutput:[seq dataUsingEncoding:NSASCIIStringEncoding]];
}

// The status bar follows the terminal theme: Info.plist forces
// LightContent, which is white-on-white on a Light theme. Dark
// content on light themes, light content on dark ones.
- (UIStatusBarStyle)preferredStatusBarStyle {
    return [self tx_isLightTheme] ? UIStatusBarStyleDarkContent : UIStatusBarStyleLightContent;
}

#pragma mark - Actions

// The toggles: tap to latch, tap again (or use it) to release. A
// double-tap on a latched key locks it (Swipterm's sticky keys:
// the lock survives using a key and only a tap releases it), so a
// modifier can be held across many keys. The release paths in
// sendGhosttyKey/sendBackspace/onPaste and the typing delegate use
// releaseCtrl/releaseAlt/releaseShift below, not these — these are
// the button actions, and they also give the haptic.
- (void)onCtrl {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (_ctrlLocked) {
        _ctrlLocked = NO;
        _ctrlLatched = NO;
        [self setToggle:_ctrlButton on:NO locked:NO];
    } else if (_ctrlLatched && now - _ctrlLastTapAt < 0.35) {
        _ctrlLocked = YES;
        [self setToggle:_ctrlButton on:YES locked:YES];
    } else {
        _ctrlLatched = !_ctrlLatched;
        [self setToggle:_ctrlButton on:_ctrlLatched locked:NO];
    }
    _ctrlLastTapAt = now;
    [self keyHaptic];
}

- (void)releaseCtrl {
    if (!_ctrlLatched || _ctrlLocked) return;
    _ctrlLatched = NO;
    [self setToggle:_ctrlButton on:NO locked:NO];
}

- (void)onShift {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (_shiftLocked) {
        _shiftLocked = NO;
        _shiftLatched = NO;
        [self setToggle:_shiftButton on:NO locked:NO];
    } else if (_shiftLatched && now - _shiftLastTapAt < 0.35) {
        _shiftLocked = YES;
        [self setToggle:_shiftButton on:YES locked:YES];
    } else {
        _shiftLatched = !_shiftLatched;
        [self setToggle:_shiftButton on:_shiftLatched locked:NO];
    }
    _shiftLastTapAt = now;
    [self keyHaptic];
}

- (void)releaseShift {
    if (!_shiftLatched || _shiftLocked) return;
    _shiftLatched = NO;
    [self setToggle:_shiftButton on:NO locked:NO];
}

- (void)onAlt {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (_altLocked) {
        _altLocked = NO;
        _altLatched = NO;
        [self setToggle:_altButton on:NO locked:NO];
    } else if (_altLatched && now - _altLastTapAt < 0.35) {
        _altLocked = YES;
        [self setToggle:_altButton on:YES locked:YES];
    } else {
        _altLatched = !_altLatched;
        [self setToggle:_altButton on:_altLatched locked:NO];
    }
    _altLastTapAt = now;
    [self keyHaptic];
}

- (void)releaseAlt {
    if (!_altLatched || _altLocked) return;
    _altLatched = NO;
    [self setToggle:_altButton on:NO locked:NO];
}

- (void)onMore {
    // Opening a row grows the toolbar upward over grid rows that
    // were visible, so the prompt can end up behind the glass.
    // There is no scroll compensation: TXGhosttyView exposes no
    // scroll API, and the viewport cannot hold the prompt above
    // the toolbar (see TXGhosttyView.h) — accepted as designed.
    _secondaryRow.hidden = !_secondaryRow.hidden;
    [self setToggle:_moreButton on:!_secondaryRow.hidden locked:NO];
    [self keyHaptic];
    if (_secondaryRow.hidden && !_fnRow.hidden) {
        _fnRow.hidden = YES;
        [self setToggle:_fnButton on:NO locked:NO];
    }
}

- (void)onFn {
    _fnRow.hidden = !_fnRow.hidden;
    [self setToggle:_fnButton on:!_fnRow.hidden locked:NO];
    [self keyHaptic];
}

// Paste: the clipboard text goes to the guest exactly as if typed,
// newlines included. An empty clipboard is a no-op (nil.length is 0).
// Ghostty's paste wraps the text in bracketed paste when the
// terminal has that mode on, so a paste into a shell does not run
// until the user confirms, and a paste into a TUI is one operation.
// The guest tty input buffer is 4096 bytes, so a paste larger than
// that loses its tail if it goes in one write: split it into
// TXConfigPasteChunkBytes-byte chunks, one per run-loop turn, so the
// line discipline drains between writes. The chunk boundary never
// splits a UTF-8 sequence or a UTF-16 surrogate pair. One paste at
// a time: a second paste while one is in flight is ignored, and a
// generation token stops a paste cancelled by a dismiss, a window
// switch, a guest death or a resign-active. The latches release
// once, at the start — not once per chunk.
- (void)onPaste {
    if (_pasteInFlight) return; // a paste is already running
    NSString *text = [UIPasteboard generalPasteboard].string;
    if (text.length == 0) return;
    if (![self tx_engineAcceptsInput]) {
        [self tx_showInputDroppedFeedback];
        return;
    }
    // A full-screen app with mouse reporting on reads the keyboard
    // itself: the paste may land as keystrokes instead of pasted
    // text. Confirm first. (Whether bracketed paste is on is not
    // visible from the controller, so any mouse-captured paste asks.)
    if ([_output isMouseCaptured]) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Paste into this app?"
                                                                       message:@"This app is reading the keyboard directly, so the paste may arrive as keystrokes instead of pasted text."
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        __weak typeof(self) weakSelf = self;
        [alert addAction:[UIAlertAction actionWithTitle:@"Paste" style:UIAlertActionStyleDefault handler:^(__kindof UIAlertAction *action) {
            (void)action;
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf) [strongSelf tx_beginPaste:text];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    [self tx_beginPaste:text];
}

// Start a paste: take the generation, release the latched modifiers
// once, and send the first chunk. No scroll-to-bottom happens here:
// TXGhosttyView exposes no scroll API, so a paste while scrolled
// back echoes out of view until the user scrolls down — that needs
// a scrollToBottom on the view.
- (void)tx_beginPaste:(NSString *)text {
    if (_pasteInFlight) return;
    _pasteInFlight = YES;
    _pasteGeneration++;
    [self releaseCtrl];
    [self releaseAlt];
    [self releaseShift];
    // A paste made while scrolled back into history lands unseen;
    // jump to the bottom first so the pasted text is on screen.
    [_output scrollToBottom];
    [[UIDevice currentDevice] playInputClick];
    [self keyHaptic];
    [self sendPasteChunk:text offset:0 generation:_pasteGeneration];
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
    // back to its icon. The title is swapped through the button
    // configuration, not setTitle: — on a configuration button
    // setTitle: writes into the configuration, so restoring with
    // setTitle:@"copy" left a permanent "copy" text label next to
    // the icon after the first Copy. Restoring the saved
    // configuration removes the label entirely.
    UIButtonConfiguration *savedConfig = [_copyButton.configuration copy];
    UIButtonConfiguration *copiedConfig = [savedConfig copy];
    copiedConfig.title = @"Copied";
    _copyButton.configuration = copiedConfig;
    UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, @"Copied");
    // Generation token: a second tap must not have its "Copied"
    // cut short by the first tap's timer. Only the latest tap's
    // timer restores the configuration, so it runs its full 1.5 s.
    NSUInteger generation = ++_copyFeedbackGeneration;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        if (generation != strongSelf->_copyFeedbackGeneration) return;
        strongSelf->_copyButton.configuration = savedConfig;
    });
}

// One chunk of a paste, then the next chunk on the next run-loop
// turn (dispatch_async on the main queue). Sending the whole paste
// in one write overflows the guest tty's 4096-byte input buffer.
// A stale generation means the paste was cancelled: stop.
- (void)sendPasteChunk:(NSString *)text offset:(NSUInteger)offset generation:(NSUInteger)generation {
    if (generation != _pasteGeneration) return;
    if (offset >= text.length) {
        _pasteInFlight = NO;
        return;
    }
    // Chunk by TXConfigPasteChunkBytes of UTF-8, never splitting a
    // UTF-8 sequence or a UTF-16 surrogate pair.
    NSUInteger len = 0;
    NSUInteger bytes = 0;
    while (offset + len < text.length && bytes < TXConfigPasteChunkBytes) {
        unichar c = [text characterAtIndex:offset + len];
        NSUInteger charBytes = 0;
        NSUInteger units = 1;
        if (c >= 0xD800 && c <= 0xDBFF && offset + len + 1 < text.length) {
            unichar c2 = [text characterAtIndex:offset + len + 1];
            if (c2 >= 0xDC00 && c2 <= 0xDFFF) { charBytes = 4; units = 2; }
            else charBytes = 3;
        } else if (c < 0x80) {
            charBytes = 1;
        } else if (c < 0x800) {
            charBytes = 2;
        } else {
            charBytes = 3;
        }
        if (bytes + charBytes > TXConfigPasteChunkBytes) break;
        bytes += charBytes;
        len += units;
    }
    if (len == 0) { _pasteInFlight = NO; return; } // unreachable: one char is at most 4 bytes
    [_output pasteText:[text substringWithRange:NSMakeRange(offset, len)]];
    if (offset + len < text.length) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf) [strongSelf sendPasteChunk:text offset:offset + len generation:generation];
        });
    } else {
        _pasteInFlight = NO;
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
// from selected text is how the selection goes away. A tap on a
// detected link offers Open/Copy instead: Ghostty auto-detects
// links in the output as they appear, so a pairing URL a tool
// prints is a link the moment it is printed, and the tap probes
// the point for one. A plain tap on non-link text never opens
// anything, and a tap never opens a URL the user did not choose —
// the menu opens, the user picks. A long press still selects text
// (the tap recognizer requires the long press to fail), so the
// two gestures never fight.
- (void)onTapTerminal:(UITapGestureRecognizer *)tap {
    CGPoint point = [tap locationInView:_output];
    NSString *url = [_output linkURLAtPoint:point];
    if (url.length > 0) {
        [self tx_showLinkMenuForURL:url atPoint:point];
        return;
    }
    // No link: a plain tap. Clear the selection, dismiss the menu,
    // and focus the keyboard. When the mouse is captured (a TUI is
    // running and wants clicks), the tap also sends the terminal
    // click at the point first, so the app sees click-to-move
    // (Swipterm's tap rule: the click goes to the terminal before
    // the keyboard is toggled). In the shell the mouse is not
    // captured, so no click is sent and the tap just focuses.
    _linkMenuURL = nil;
    if ([_output isMouseCaptured]) [_output clickAtPoint:point];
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
    // Clamp the anchor: a menu at the lift point can sit under the
    // key row or the keyboard, or off the top under the status bar.
    // Keep it on screen and above the toolbar's top edge.
    CGFloat minY = self.view.safeAreaInsets.top + 8;
    CGFloat maxY = self.view.bounds.size.height - self.view.safeAreaInsets.bottom - 8;
    if (_toolbar) maxY = MIN(maxY, CGRectGetMinY(_toolbar.frame) - 8);
    point.y = MAX(minY, MIN(point.y, maxY));
    point.x = MAX(8, MIN(point.x, self.view.bounds.size.width - 8));
    _selectionMenuPoint = point;
    UIEditMenuConfiguration *config = [UIEditMenuConfiguration
        configurationWithIdentifier:@"termx-selection"
                        sourcePoint:point];
    [_selectionMenuInteraction presentEditMenuWithConfiguration:config];
}

// Show the link menu at the point, with Open and Copy for the URL
// the tap found. The anchor is clamped the same way as the
// selection menu, so it never sits under the key row, the keyboard,
// or the status bar. The URL is kept in _linkMenuURL for the
// edit-menu delegate, which builds the menu when the
// configuration's identifier is @"termx-link".
- (void)tx_showLinkMenuForURL:(NSString *)url atPoint:(CGPoint)point {
    _linkMenuURL = [url copy];
    CGFloat minY = self.view.safeAreaInsets.top + 8;
    CGFloat maxY = self.view.bounds.size.height - self.view.safeAreaInsets.bottom - 8;
    if (_toolbar) maxY = MIN(maxY, CGRectGetMinY(_toolbar.frame) - 8);
    point.y = MAX(minY, MIN(point.y, maxY));
    point.x = MAX(8, MIN(point.x, self.view.bounds.size.width - 8));
    _selectionMenuPoint = point;
    UIEditMenuConfiguration *config = [UIEditMenuConfiguration
        configurationWithIdentifier:@"termx-link"
                        sourcePoint:point];
    [_selectionMenuInteraction presentEditMenuWithConfiguration:config];
}

// The link menu: Open and Copy. Open only for http/https — a file
// path is also a link to Ghostty's regex, and opening one in a
// browser is meaningless, so it gets Copy only (Swipterm's
// plain-tap carve-out). Copy is offered for any URL.
- (UIMenu *)tx_linkMenu {
    NSMutableArray<UIMenuElement *> *actions = [NSMutableArray array];
    NSString *urlString = _linkMenuURL ?: @"";
    NSURL *url = [NSURL URLWithString:urlString];
    NSString *scheme = url.scheme.lowercaseString;
    if (url && ([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"])) {
        UIAction *open = [UIAction actionWithTitle:@"Open"
                                             image:[UIImage systemImageNamed:@"safari"]
                                        identifier:nil
                                           handler:^(__kindof UIAction *action) {
            (void)action;
            [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
        }];
        [actions addObject:open];
    }
    UIAction *copy = [UIAction actionWithTitle:@"Copy"
                                         image:[UIImage systemImageNamed:@"doc.on.doc"]
                                    identifier:nil
                                       handler:^(__kindof UIAction *action) {
        (void)action;
        [UIPasteboard generalPasteboard].string = urlString;
        [self keyHaptic];
    }];
    [actions addObject:copy];
    return [UIMenu menuWithChildren:actions];
}

- (void)onLongPressTerminal:(UILongPressGestureRecognizer *)press {
    CGPoint point = [press locationInView:_output];
    switch (press.state) {
        case UIGestureRecognizerStateBegan: {
            // Stop any flick momentum first: a scroll still gliding
            // under the finger would fight the selection.
            [_output stopScrollMomentum];
            // A two-finger hold is a pinch, not a selection (the
            // delegate refuses it in gestureRecognizerShouldBegin:,
            // but a second finger can land after Began).
            if (press.numberOfTouches > 1) {
                _selectionDragActive = NO;
                return;
            }
            // A full-screen app with mouse reporting on tracks the
            // mouse itself and Ghostty does no selection: offer
            // Paste only, with no selection.
            if ([_output isMouseCaptured]) {
                _selectionDragActive = NO;
                [self keyHaptic];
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
            _selectionDragPoint = point;
            [_output extendSelectionToPoint:point];
            // Near the top/bottom edge, keep extending at the edge
            // while the finger holds there, so the selection
            // autoscrolls instead of stopping at the viewport.
            // The bottom edge is the grid's bottom (the view
            // height minus the bottom inset), not the view's
            // bottom: the grid ends above the key row.
            CGFloat height = _output.bounds.size.height - _output.surfaceBottomInset;
            if (point.y < 60) {
                [self tx_startSelectionAutoscroll:-1];
            } else if (point.y > height - 60) {
                [self tx_startSelectionAutoscroll:1];
            } else {
                [self tx_stopSelectionAutoscroll];
            }
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            [self tx_stopSelectionAutoscroll];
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

// Drag-to-edge autoscroll while extending a selection: a timer
// re-extends the selection at the edge point (20 pt inside the
// edge) until the finger moves away or lifts. TXGhosttyView
// exposes no scroll API, so the autoscroll drives the drag point
// itself; whether the viewport follows depends on Ghostty's
// mouse-drag handling at the edge.
- (void)tx_startSelectionAutoscroll:(CGFloat)direction {
    if (_selectionAutoscrollTimer && _selectionAutoscrollDirection == direction) return;
    [self tx_stopSelectionAutoscroll];
    _selectionAutoscrollDirection = direction;
    __weak typeof(self) weakSelf = self;
    _selectionAutoscrollTimer = [NSTimer scheduledTimerWithTimeInterval:0.08 repeats:YES block:^(NSTimer *t) {
        (void)t;
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf tx_selectionAutoscrollTick];
    }];
    [[NSRunLoop mainRunLoop] addTimer:_selectionAutoscrollTimer forMode:NSRunLoopCommonModes];
}

- (void)tx_selectionAutoscrollTick {
    if (!_selectionDragActive) {
        [self tx_stopSelectionAutoscroll];
        return;
    }
    CGFloat height = _output.bounds.size.height - _output.surfaceBottomInset;
    CGPoint point = _selectionDragPoint;
    point.y = (_selectionAutoscrollDirection < 0) ? 20 : height - 20;
    [_output extendSelectionToPoint:point];
}

- (void)tx_stopSelectionAutoscroll {
    [_selectionAutoscrollTimer invalidate];
    _selectionAutoscrollTimer = nil;
    _selectionAutoscrollDirection = 0;
}

// The menu's contents: Copy when there is a selection, Paste when
// the pasteboard holds a string. Built fresh each time it opens,
// so a Copy after the selection was cleared, or a Paste with an
// empty pasteboard, never appears.
- (UIMenu *)editMenuInteraction:(UIEditMenuInteraction *)interaction
           menuForConfiguration:(UIEditMenuConfiguration *)configuration {
    (void)interaction;
    // A link menu (Open/Copy for the URL the tap found), not the
    // selection menu. The URL was kept in _linkMenuURL by
    // tx_showLinkMenuForURL: just before presenting. The
    // identifier is id<NSObject>, so cast it to NSString first.
    NSString *identifier = (NSString *)configuration.identifier;
    if ([identifier isEqualToString:@"termx-link"] && _linkMenuURL.length > 0) {
        return [self tx_linkMenu];
    }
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
// and Boot live. The strip sits below the safe area —
// [safeAreaInsets.top, safeAreaInsets.top + 44] — not at y < 44:
// the output starts at the screen top, so y < 44 is inside the
// status-bar / Notification Center zone and nearly unreachable.
// The start is the true touch start (captured in
// shouldReceiveTouch: before the recognizer moves ~10 pt), or the
// Ended location minus the translation when that capture missed.
// While the guest-dead notice is visible the top requirement is
// relaxed: the user is almost always pinned at the bottom when the
// guest dies, and the notice tells them to swipe down to return,
// so the drag must work from any scroll position then. The drag
// only fires when it BEGAN at the bottom of the scrollback: a
// scroll through the history that lands at the bottom is a scroll,
// not an exit, so the at-bottom state is captured at Began, not
// read at Ended. (The scroll pan on the terminal yields a downward
// drag from the top strip at the bottom, so the two never fight
// over the same drag.)
- (void)onExitPan:(UIPanGestureRecognizer *)pan {
    switch (pan.state) {
        case UIGestureRecognizerStateBegan:
            // Do not clear _exitPanTouchStartValid here:
            // shouldReceiveTouch: ran before Began and already
            // captured the true start for this drag.
            _exitPanBeganAtBottom = [_output isScrolledToBottom];
            break;
        case UIGestureRecognizerStateEnded: {
            CGPoint translation = [pan translationInView:_output];
            CGPoint endPoint = [pan locationInView:_output];
            CGPoint startPoint = _exitPanTouchStartValid
                ? _exitPanTouchStart
                : CGPointMake(endPoint.x - translation.x, endPoint.y - translation.y);
            _exitPanTouchStartValid = NO;
            CGFloat safeTop = self.view.safeAreaInsets.top;
            BOOL startedInStrip = (startPoint.y >= safeTop &&
                startPoint.y < safeTop + TXConfigExitPanTopStripPt);
            BOOL guestDead = _guestStatusLabel && !_guestStatusLabel.hidden;
            if ((startedInStrip || guestDead) && translation.y > TXConfigExitPanTranslationThresholdPt &&
                fabs(translation.y) > fabs(translation.x) && (_exitPanBeganAtBottom || guestDead)) {
                [self dismissViewControllerAnimated:YES completion:nil];
            }
            break;
        }
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed:
            _exitPanTouchStartValid = NO;
            break;
        default:
            break;
    }
}

// Let the exit pan watch touches alongside the terminal's own
// gestures, so a drag can be both a scroll and a candidate exit.
// Two pairs never run together: a close swipe/pan must not also
// scroll the sidebar list, a scroll pan must not also open the
// sidebar from the left edge, and a pinch must not also select
// a word. (Either delegate returning NO blocks simultaneity, so
// the controller's NO is enough even where the other
// recognizer's delegate is TXGhosttyView.)
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    BOOL gestureIsClose = (gestureRecognizer == _sidebarCloseSwipe || gestureRecognizer == _sidebarClosePan);
    BOOL otherIsClose = (otherGestureRecognizer == _sidebarCloseSwipe || otherGestureRecognizer == _sidebarClosePan);
    if ((gestureIsClose && otherGestureRecognizer == _sidebarScrollView.panGestureRecognizer) ||
        (otherIsClose && gestureRecognizer == _sidebarScrollView.panGestureRecognizer)) {
        return NO;
    }
    if ((gestureRecognizer == _output.scrollPanGestureRecognizer && otherGestureRecognizer == _sidebarEdgePan) ||
        (otherGestureRecognizer == _output.scrollPanGestureRecognizer && gestureRecognizer == _sidebarEdgePan)) {
        return NO;
    }
    if ((gestureRecognizer == _selectionLongPress && [otherGestureRecognizer isKindOfClass:[UIPinchGestureRecognizer class]]) ||
        (otherGestureRecognizer == _selectionLongPress && [gestureRecognizer isKindOfClass:[UIPinchGestureRecognizer class]])) {
        return NO;
    }
    return YES;
}

// A two-finger hold is a pinch, not a selection: the long press
// refuses to begin once a second finger is down. (The pinch
// recognizer itself has this controller as its delegate, so the
// pinch-vs-long-press simultaneity above applies to it too.)
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer == _selectionLongPress) {
        return ((UILongPressGestureRecognizer *)gestureRecognizer).numberOfTouches <= 1;
    }
    return YES;
}

// The sidebar's swipe/pan-to-close must not fire from the bottom
// bar: a swipe starting on the search field, the gear or the
// compose button would close the sidebar while the user is trying
// to use it. Touches anywhere else in the sidebar may close it.
// The exit pan's true touch start is captured here, before the
// recognizer has moved ~10 pt.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    if (gestureRecognizer == _sidebarCloseSwipe || gestureRecognizer == _sidebarClosePan) {
        if (touch.view && _sidebarBottomBar && [touch.view isDescendantOfView:_sidebarBottomBar]) return NO;
    }
    if (gestureRecognizer == _exitPan) {
        _exitPanTouchStart = [touch locationInView:_output];
        _exitPanTouchStartValid = YES;
    }
    return YES;
}

// Rotation while the sidebar is closed: the closed leading
// constant is the width at toggle time, so a rotation would leave
// the panel peeking in. Keep it fully off-screen at the live
// width. While open the constant stays 0.
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    // The grid ends at the key row: the surface's bottom inset is
    // the distance from the view's bottom to the toolbar's top.
    // The view itself is full-screen (its layer covers the whole
    // screen), so only the grid is shortened, and the prompt (the
    // grid's last row) stays readable above the key row instead of
    // sitting behind it. Updated on every layout, so the grid
    // tracks the toolbar while the keyboard animates (the toolbar
    // moves, the inset follows, the surface resizes with it). The
    // setter no-ops when the size is unchanged.
    if (_toolbar) {
        CGFloat toolbarTop = CGRectGetMinY(_toolbar.frame);
        CGFloat inset = MAX(0, self.view.bounds.size.height - toolbarTop);
        _output.surfaceBottomInset = inset;
    }
    if (!_sidebarVisible && _sidebarLeadingConstraint) {
        CGFloat sidebarWidth = self.view.bounds.size.width;
        if (sidebarWidth > 0) _sidebarLeadingConstraint.constant = -sidebarWidth;
    }
    // A size change is a rotation: re-home the boot prompt row if
    // no user input has happened yet (see
    // tx_repositionBootPromptIfNeeded), and collapse the sidebar
    // banner in compact height.
    CGSize size = self.view.bounds.size;
    if (_lastLayoutSize.width > 0 && !CGSizeEqualToSize(size, _lastLayoutSize)) {
        [self tx_repositionBootPromptIfNeeded];
    }
    _lastLayoutSize = size;
    [self tx_updateSidebarCompactLayout];
    // The surface is sized on layout: feed any live output the
    // controller held while it was unsized (see
    // kernEngineDidReceiveConsoleOutput:).
    [self tx_flushHeldLiveOutput];
}

#pragma mark - Engine delegate

- (void)termXEngineDidChangeState:(TermXState)state status:(NSString *)status {
    // The only thing the terminal itself does with state: focus the
    // keyboard once the shell is up, so the user can type at once.
    if (state == TermXStateRunning) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_guestStatusLabel.hidden = YES;
            [self->_input becomeFirstResponder];
            // The guest is up and the proxy is running (KernEngine
            // starts it before calling the delegate), so push the
            // current grid size: a resize that fired while the guest
            // was still booting was dropped, and the guest would
            // otherwise lay out for its boot default until the next
            // resize.
            if (self->_output.viewportColumns > 0 && self->_output.viewportRows > 0) {
                [self->_engine pushWinsizeRows:self->_output.viewportRows
                                          cols:self->_output.viewportColumns];
            }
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
        // The guest is dead: an in-flight paste has nowhere to go.
        [self tx_cancelPaste];
        NSString *headline = state == TermXStateFailed
            ? @"Guest failed — swipe down to return"
            : @"Guest stopped — swipe down to return";
        NSString *detail = (status.length > 0 && status.length <= 100)
            ? [NSString stringWithFormat:@"\n%@", status] : @"";
        NSString *text = [headline stringByAppendingString:detail];
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_guestStatusLabel.text = text;
            self->_guestStatusLabel.hidden = NO;
            // VoiceOver: the notice appears with no announcement
            // otherwise — the screen just goes dead silently.
            UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, text);
        });
    }
}

- (void)kernEngineDidReceiveConsoleOutput:(NSData *)data {
    // The runtime calls this on its own thread; Ghostty is only ever
    // fed on the main thread, so keep the whole block there.
    dispatch_async(dispatch_get_main_queue(), ^{
        // Live output before the surface is sized must NOT go
        // through feedGuestOutput: TXGhosttyView buffers it in the
        // same _pendingOutput as the boot-log replay, and the flush
        // always uses write_buffer_replay — so live DSR/DA/CPR
        // replies would be dropped. Hold live bytes here and feed
        // them live once the viewport reports rows (flushed from
        // viewDidLayoutSubviews and here). The boot-log replay in
        // viewDidLoad still goes through feedGuestOutputReplay:.
        if (self->_output.viewportRows == 0) {
            if (!self->_pendingLiveOutput) self->_pendingLiveOutput = [NSMutableData data];
            [self->_pendingLiveOutput appendData:data];
        } else {
            [self tx_flushHeldLiveOutput];
            [self->_output feedGuestOutput:data];
        }
        // VoiceOver: publish the new visible screen (coalesced).
        [self tx_updateTerminalAccessibilityValue];
        // Sessions: while a tmux start is pending, "command not
        // found" means tmux is not installed (see the manager).
        [self->_sessionManager checkConsoleOutputForTmuxFailure:data];
        // A reboot means tmux is gone and the session list goes
        // back to one plain shell — but only on a real login
        // banner, not on any chunk that happens to contain the
        // string (cat /etc/os-release prints it too). The banner
        // is "Debian GNU/Linux" followed by a login prompt, and it
        // may be split across chunks, so the tail is buffered and
        // the match runs over tail + chunk.
        if (self->_sessionManager.tmuxStarted) {
            if (!self->_rebootBannerTail) self->_rebootBannerTail = [NSMutableData data];
            [self->_rebootBannerTail appendData:data];
            const NSUInteger tailCap = 4096;
            if (self->_rebootBannerTail.length > tailCap) {
                [self->_rebootBannerTail replaceBytesInRange:NSMakeRange(0, self->_rebootBannerTail.length - tailCap)
                                                   withBytes:NULL length:0];
            }
            NSString *tailText = [[NSString alloc] initWithData:self->_rebootBannerTail encoding:NSUTF8StringEncoding];
            if (tailText) {
                NSRange banner = [tailText rangeOfString:@"Debian GNU/Linux"];
                if (banner.location != NSNotFound) {
                    NSString *afterBanner = [tailText substringFromIndex:banner.location];
                    if ([afterBanner rangeOfString:@"login:"].location != NSNotFound) {
                        [self->_sessionManager resetToSingleSession];
                        [self->_rebootBannerTail setLength:0];
                    }
                }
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
    [self tx_sendEnter];
    return NO;
}

// One Enter, with the dedupe: textFieldShouldReturn: and the "\n"
// branch below can both fire for a single Return press, so a
// second Enter within 250 ms of the first is dropped. (Rapid
// deliberate double-Returns are slower than that.)
- (void)tx_sendEnter {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (now - _lastEnterSentAt < 0.25) return;
    _lastEnterSentAt = now;
    [self tx_sendEnterNow];
}

// An Enter with no dedupe: the newline segments of typed
// multi-line text (see tx_sendTypedText:).
- (void)tx_sendEnterNow {
    [self sendGhosttyKey:GHOSTTY_KEY_ENTER];
}

// Typed text on the key path, split on newlines: TXGhosttyView's
// sendTypedText: diverts any string containing a newline to the
// text path (a paste), and keys its encoder off the first scalar
// only. Each segment goes per character on the key path, with an
// Enter between segments. A latched Shift uppercases typed
// letters (the software keyboard does not know about the key-row
// latch); the latches release after the text.
- (void)tx_sendTypedText:(NSString *)text {
    _userHasTyped = YES;
    ghostty_input_mods_e mods = (_altLatched ? GHOSTTY_MODS_ALT : GHOSTTY_MODS_NONE);
    NSString *normalized = [text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    normalized = [normalized stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    if (_shiftLatched) {
        NSMutableString *shifted = [normalized mutableCopy];
        for (NSUInteger i = 0; i < shifted.length; i++) {
            unichar c = [shifted characterAtIndex:i];
            if (c >= 'a' && c <= 'z') {
                [shifted replaceCharactersInRange:NSMakeRange(i, 1)
                                       withString:[NSString stringWithFormat:@"%C", (unichar)(c - 'a' + 'A')]];
            }
        }
        normalized = shifted;
    }
    NSArray<NSString *> *lines = [normalized componentsSeparatedByString:@"\n"];
    for (NSUInteger li = 0; li < lines.count; li++) {
        if (li > 0) [self tx_sendEnterNow];
        NSString *line = lines[li];
        [line enumerateSubstringsInRange:NSMakeRange(0, line.length)
                                 options:NSStringEnumerationByComposedCharacterSequences
                              usingBlock:^(NSString *substring, NSRange substringRange, NSRange enclosingRange, BOOL *stop) {
            (void)substringRange; (void)enclosingRange; (void)stop;
            [self->_output sendTypedText:substring mods:mods];
        }];
    }
    [self releaseAlt];
    [self releaseShift];
}

- (BOOL)textField:(UITextField *)textField shouldChangeCharactersInRange:(NSRange)range
    replacementString:(NSString *)string {
    // The sidebar search field is a real text field: its keystrokes
    // filter the window list (onSidebarSearchChanged:), they must
    // never reach Ghostty — and this delegate returning NO for
    // every change is what broke typing in it entirely.
    if (textField == _sidebarSearchField) return YES;
    if (![self tx_engineAcceptsInput]) {
        [self tx_showInputDroppedFeedback];
        return NO;
    }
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
    // instead of accepting the line. The latches release on use.
    if ([string isEqualToString:@"\n"]) {
        [self tx_sendEnter];
        return NO;
    }
    if (_ctrlLatched) {
        // Ctrl plus a key: send the key with the Ctrl modifier, so
        // Ghostty produces the control byte (Ctrl+A is 0x01).
        // Letters, [ \ ], digits, space and @ all map to keys
        // directly (Ctrl+Space and Ctrl+@ are both NUL, 0x00).
        unichar c = [string characterAtIndex:0];
        ghostty_input_key_e key = GHOSTTY_KEY_UNIDENTIFIED;
        if (c >= 'a' && c <= 'z') key = (ghostty_input_key_e)(GHOSTTY_KEY_A + (c - 'a'));
        else if (c >= 'A' && c <= 'Z') key = (ghostty_input_key_e)(GHOSTTY_KEY_A + (c - 'A'));
        else if (c == '[') key = GHOSTTY_KEY_BRACKET_LEFT;
        else if (c == '\\') key = GHOSTTY_KEY_BACKSLASH;
        else if (c == ']') key = GHOSTTY_KEY_BRACKET_RIGHT;
        else if (c >= '0' && c <= '9') key = (ghostty_input_key_e)(GHOSTTY_KEY_DIGIT_0 + (c - '0'));
        else if (c == ' ') key = GHOSTTY_KEY_SPACE;
        else if (c == '@') key = GHOSTTY_KEY_SPACE;
        if (key != GHOSTTY_KEY_UNIDENTIFIED) {
            ghostty_input_mods_e mods = GHOSTTY_MODS_CTRL;
            if (_altLatched) mods |= GHOSTTY_MODS_ALT;
            if (_shiftLatched) mods |= GHOSTTY_MODS_SHIFT;
            [_output sendKey:key mods:mods];
            [self releaseAlt];
            [self releaseCtrl];
            [self releaseShift];
            return NO;
        }
        // No key mapping (^ and _): send the control byte as raw
        // bytes straight to the engine — one write, with the Alt
        // ESC prefix in the same write when Alt is latched. Never
        // through Ghostty's text path: with bracketed paste on,
        // the ESC and the byte would each be wrapped separately.
        uint8_t control = [self controlByteForCharacter:c];
        if (control) {
            NSMutableData *bytes = [NSMutableData data];
            if (_altLatched) {
                uint8_t esc = 0x1B;
                [bytes appendBytes:&esc length:1];
            }
            [bytes appendBytes:&control length:1];
            [_engine sendConsoleInput:bytes];
        }
        // Anything else has no control byte: drop it (the user
        // held Ctrl, so the literal character was never asked for)
        // instead of typing it as-is.
        [self releaseAlt];
        [self releaseCtrl];
        [self releaseShift];
        return NO;
    }
    // No Ctrl: typed text on the key path (tx_sendTypedText: splits
    // newlines and sends per character), not the text path. The text
    // path is a paste: Ghostty wraps it in bracketed paste, so each
    // letter lands as pasted text instead of a keystroke. Alt rides
    // as a modifier on the key event — Ghostty's encoder emits ESC
    // plus the character — instead of a separate ESC sent as text.
    [self tx_sendTypedText:string];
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

#pragma mark - Hardware keyboard

// Hardware-keyboard commands (arrows, Esc, Tab, F1-F12,
// Ctrl+letters), built once. They are consulted from the responder
// chain above the hidden input field, so a hardware key reaches the
// guest instead of the field. Plain letters are deliberately not
// commands: they type through the field's delegate as usual.
- (NSArray<UIKeyCommand *> *)keyCommands {
    if (_hardwareKeyCommands) return _hardwareKeyCommands;
    NSMutableArray<UIKeyCommand *> *commands = [NSMutableArray array];
    NSArray<NSNumber *> *arrowFlags = @[@0, @(UIKeyModifierControl), @(UIKeyModifierAlternate),
        @(UIKeyModifierShift), @(UIKeyModifierControl | UIKeyModifierShift),
        @(UIKeyModifierControl | UIKeyModifierAlternate)];
    for (NSString *input in @[UIKeyInputUpArrow, UIKeyInputDownArrow, UIKeyInputLeftArrow, UIKeyInputRightArrow]) {
        for (NSNumber *flags in arrowFlags) {
            [commands addObject:[UIKeyCommand keyCommandWithInput:input
                                                    modifierFlags:[flags integerValue]
                                                           action:@selector(tx_hardwareKeyCommand:)]];
        }
    }
    [commands addObject:[UIKeyCommand keyCommandWithInput:UIKeyInputEscape
                                             modifierFlags:0
                                                    action:@selector(tx_hardwareKeyCommand:)]];
    // There is no UIKeyInputTab constant: Tab is the "\t" character.
    [commands addObject:[UIKeyCommand keyCommandWithInput:@"\t"
                                             modifierFlags:0
                                                    action:@selector(tx_hardwareKeyCommand:)]];
    for (NSString *input in @[UIKeyInputF1, UIKeyInputF2, UIKeyInputF3, UIKeyInputF4, UIKeyInputF5, UIKeyInputF6,
                              UIKeyInputF7, UIKeyInputF8, UIKeyInputF9, UIKeyInputF10, UIKeyInputF11, UIKeyInputF12]) {
        [commands addObject:[UIKeyCommand keyCommandWithInput:input
                                                 modifierFlags:0
                                                        action:@selector(tx_hardwareKeyCommand:)]];
    }
    for (unichar c = 'a'; c <= 'z'; c++) {
        NSString *lower = [NSString stringWithFormat:@"%C", c];
        NSString *upper = [NSString stringWithFormat:@"%C", (unichar)(c - 'a' + 'A')];
        [commands addObject:[UIKeyCommand keyCommandWithInput:lower
                                                 modifierFlags:UIKeyModifierControl
                                                        action:@selector(tx_hardwareKeyCommand:)]];
        [commands addObject:[UIKeyCommand keyCommandWithInput:upper
                                                 modifierFlags:(UIKeyModifierControl | UIKeyModifierShift)
                                                        action:@selector(tx_hardwareKeyCommand:)]];
    }
    _hardwareKeyCommands = [commands copy];
    return _hardwareKeyCommands;
}

// One handler for every hardware-key command: the input string
// names the key, the command's modifier flags are the hardware
// modifiers, and the latched key-row modifiers ride along. Plain
// Return is not a command: the hidden field's textFieldShouldReturn:
// already sends it (deduped with the "\n" branch).
- (void)tx_hardwareKeyCommand:(UIKeyCommand *)command {
    NSString *input = command.input;
    ghostty_input_key_e key = GHOSTTY_KEY_UNIDENTIFIED;
    if ([input isEqualToString:UIKeyInputUpArrow]) key = GHOSTTY_KEY_ARROW_UP;
    else if ([input isEqualToString:UIKeyInputDownArrow]) key = GHOSTTY_KEY_ARROW_DOWN;
    else if ([input isEqualToString:UIKeyInputLeftArrow]) key = GHOSTTY_KEY_ARROW_LEFT;
    else if ([input isEqualToString:UIKeyInputRightArrow]) key = GHOSTTY_KEY_ARROW_RIGHT;
    else if ([input isEqualToString:UIKeyInputEscape]) key = GHOSTTY_KEY_ESCAPE;
    else if ([input isEqualToString:@"\t"]) key = GHOSTTY_KEY_TAB;
    else if (input.length == 1) {
        unichar c = [input characterAtIndex:0];
        if (c >= 'a' && c <= 'z') key = (ghostty_input_key_e)(GHOSTTY_KEY_A + (c - 'a'));
        else if (c >= 'A' && c <= 'Z') key = (ghostty_input_key_e)(GHOSTTY_KEY_A + (c - 'A'));
    } else if ([input hasPrefix:@"F"]) {
        NSInteger n = [[input substringFromIndex:1] integerValue];
        if (n >= 1 && n <= 12) key = (ghostty_input_key_e)(GHOSTTY_KEY_F1 + (n - 1));
    }
    if (key == GHOSTTY_KEY_UNIDENTIFIED) return;
    ghostty_input_mods_e mods = [self latchedMods];
    UIKeyModifierFlags flags = command.modifierFlags;
    if (flags & UIKeyModifierControl) mods |= GHOSTTY_MODS_CTRL;
    if (flags & UIKeyModifierAlternate) mods |= GHOSTTY_MODS_ALT;
    if (flags & UIKeyModifierShift) mods |= GHOSTTY_MODS_SHIFT;
    [self tx_sendGhosttyKey:key mods:mods withFeedback:YES];
}

// Esc on a hardware keyboard also arrives as a press: catch it
// here (UIKeyCommand covers it too, but a press that the command
// system does not deliver still has to reach the guest). Any other
// press goes to super, so the field and the system keep theirs.
- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    for (UIPress *press in presses) {
        if (press.key && press.key.keyCode == UIKeyboardHIDUsageKeyboardEscape) {
            [self sendGhosttyKey:GHOSTTY_KEY_ESCAPE];
            return;
        }
    }
    [super pressesBegan:presses withEvent:event];
}

#pragma mark - Keyboard

- (void)keyboardWillChange:(NSNotification *)note {
    // The keyboard showing or hiding moves the toolbar, and the
    // grid resizes with it: the bottom inset is the distance from
    // the view's bottom to the toolbar's top (set in
    // viewDidLayoutSubviews), so the toolbar rides up, the inset
    // grows, and the surface reflows to the shorter grid — the
    // prompt stays above the key row throughout. The view itself
    // is full-screen and never moves — only the toolbar rides up
    // and down.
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
    [_selectionAutoscrollTimer invalidate];
    _selectionAutoscrollTimer = nil;
}

@end
