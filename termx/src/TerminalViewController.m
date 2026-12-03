// TerminalViewController implementation. See the header.
//
// The terminal screen follows NewTerm 3's model (hbang/NewTerm, Apache-2.0):
// a scrolling terminal, system monospace font, and the keyboard toolbar
// above the software keyboard: one horizontally scrolling chain of circular
// glass keys — Ctrl, Alt, Shift, Esc, Tab, Up, Down, Left, Right, Backspace,
// Return, Paste and Copy visible without scrolling, then Home, End, PgUp,
// PgDn, Del, Find, F1-F12 and hide-keyboard a swipe away. Alt prefixes ESC to the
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
#import "TXHaptics.h"
#import "TXLog.h"
#import "TXTerminalTheme.h"
#import "TXAboutViewController.h"
#import "TXLocalhostDetailViewController.h"
#import "TXLogViewController.h"
#import "TXOpenURLSheetViewController.h"
#import "TXSettingsViewController.h"
#import "TXShortcutsViewController.h"
#import "TXTerminalSessionManager.h"
#import "TXTerminalShortcut.h"
#import "TXTheme.h"
#import <CoreImage/CoreImage.h>
#import <GameController/GameController.h>

// The sidebar panel is 72% of the screen width, Swipterm's
// partial-width panel, so the terminal peeks on the right.
static const CGFloat kTXSidebarWidthFraction = 0.72;

// The gap between keys in the scrolling key chain. The chain's
// haptic detents tick once per key pitch (diameter + this gap).
static const CGFloat kTXKeyChainSpacing = 2;

@interface TerminalViewController () <KernEngineDelegate, UITextFieldDelegate, UIGestureRecognizerDelegate, TXTerminalSessionManagerDelegate, UIDocumentPickerDelegate, UIEditMenuInteractionDelegate>
// Chrome helpers (Sessions section): haptics.
- (void)chromeLightHaptic;
- (void)chromeMediumHaptic;
- (void)chromeSelectionHaptic;
// Sidebar helpers (Sessions section): a dark circular button,
// Swipterm's sidebar chrome.
- (UIButton *)tx_sidebarCircleButtonWithSymbol:(NSString *)symbol action:(SEL)action;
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
- (void)tx_logSidebarState:(NSString *)label;
- (void)tx_updateSidebarBackgroundMask;
- (UIImage *)tx_sidebarBlurredSnapshot;
- (UIImage *)tx_sidebarBlurredTerminalTextImage;
- (UIImage *)tx_blurredImageFromImage:(UIImage *)image;
- (BOOL)tx_hapticsEnabled;
- (void)tx_repositionBootPromptIfNeeded;
// Find in scrollback (Swipterm's TerminalSearch + FindDock):
// the bar above the key row, the search it drives, and the
// recent-query history behind its menu button.
- (void)tx_buildFindBar;
- (void)tx_openFind;
- (void)tx_openFindWithNeedle:(NSString *)needle;
- (void)tx_openFindWithSelection;
- (void)tx_closeFind;
- (void)tx_findSubmit;
- (void)tx_findNavigateNext;
- (void)tx_findNavigatePrevious;
- (void)tx_findNavigateInDirection:(NSInteger)direction;
- (void)tx_findUpdateCountLabel;
- (void)tx_findSearchEvent:(TXGhosttySearchEvent)event value:(ssize_t)value needle:(NSString *)needle;
- (void)tx_findFieldChanged:(UITextField *)field;
- (NSString *)tx_findNormalizedQuery:(NSString *)text;
- (NSArray<NSString *> *)tx_findHistory;
- (void)tx_findAddToHistory:(NSString *)query;
- (UIMenu *)tx_findHistoryMenu;
- (void)onFind;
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

// The find bar's field. Shift+Return is previous match and Esc
// dismisses the bar — the field owns these while it is first
// responder, so they never reach the terminal (Swipterm's
// FindDock Field does the same). Plain Return is next match, via
// the controller's textFieldShouldReturn:. The controller owns
// the blocks; the field only forwards.
@interface TXFindField : UITextField
@property (nonatomic, copy) void (^onFindPrevious)(void);
@property (nonatomic, copy) void (^onFindDismiss)(void);
@end

@implementation TXFindField
- (NSArray<UIKeyCommand *> *)keyCommands {
    if (self.markedTextRange) return @[];
    UIKeyCommand *shiftReturn = [UIKeyCommand keyCommandWithInput:@"\r"
                                                     modifierFlags:UIKeyModifierShift
                                                            action:@selector(tx_findShiftReturn:)];
    shiftReturn.wantsPriorityOverSystemBehavior = YES;
    UIKeyCommand *escape = [UIKeyCommand keyCommandWithInput:UIKeyInputEscape
                                                modifierFlags:0
                                                       action:@selector(tx_findEscape:)];
    escape.wantsPriorityOverSystemBehavior = YES;
    return @[shiftReturn, escape];
}
- (void)tx_findShiftReturn:(UIKeyCommand *)command {
    (void)command;
    if (self.onFindPrevious) self.onFindPrevious();
}
- (void)tx_findEscape:(UIKeyCommand *)command {
    (void)command;
    if (self.onFindDismiss) self.onFindDismiss();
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
// key row toolbar and the find bar. Apple's doc says standard
// bars and buttons pick up Liquid Glass automatically, and
// custom backgrounds only interfere — so the buttons inside a
// glass surface are plain icons, never glass buttons of their
// own, and a button standing alone over the terminal is a glass
// button itself: glass on glass is the double ring the user saw
// (a glass container's edge plus the button's own glass edge).
// The key chain sits on one glass surface (the toolbar, with
// its layer shadow zeroed so it casts no drop shadow); each key
// is also a glass button (see keyButton:). The sidebar is not
// glass any more: it is pure black, the Grok sidebar's shape.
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
    UIScrollView *_keyScrollView; // the one scrolling key chain
    UIStackView *_keyChainStack; // every key, in chain order
    NSInteger _keyChainTickIndex; // key under the finger at the last slide tick
    CGFloat _keyChainLastTouchX; // finger x in the chain, latest pan point
    UIButton *_keyChainHighlightedButton; // key highlighted under the finger while sliding
    NSTimer *_keyChainTimer; // drives edge auto-scroll and flick momentum
    CGFloat _keyChainAutoScrollRate; // pt/s while the finger holds an edge zone, 0 = off
    CGFloat _keyChainVelocity; // pt/s of flick momentum, 0 = none
    CFTimeInterval _keyChainLastFrameAt; // last chain timer frame, for dt
    BOOL _bootFailureHapticFired; // boot-failure haptic already fired for this Failed entry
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
    // Link auto-capture: URLs already surfaced (or seeded from
    // the screen at appear), so each printed URL pops the Open
    // URL sheet once; the scan generation debounces output
    // bursts; the sheet auto-capture presented, so a newer
    // pairing URL updates it in place instead of stacking.
    NSMutableSet<NSString *> *_autoCapturedLinkURLs;
    NSUInteger _linkScanGeneration;
    __weak TXOpenURLSheetViewController *_autoPresentedSheet;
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
    NSMutableArray<UIButton *> *_keyButtons; // every key-row button, re-tinted on theme change
    UIButton *_panelButton; // top Sessions button, re-tinted on theme change
    UIButton *_addButton; // top + button, re-tinted on theme change
    UIVisualEffectView *_toolbarGlass; // key-row glass, hidden under Reduce Transparency
    UILabel *_sidebarTitleLabel; // sidebar header title, first sidebar element for VoiceOver
    UIView *_sidebarDismissOverlay; // transparent strip over the peeking terminal, tap closes the sidebar
    UIView *_sidebarBackgroundView; // panel bg: solid black with a gradient mask fading its right edge into the blur
    CAGradientLayer *_sidebarBackgroundGradient; // faint top-to-bottom sheen on the panel bg, so the middle is never a flat void when the blur behind it has no content
    UIImageView *_sidebarBlurImageView; // blurred snapshot of the terminal, shown behind the panel while it is open
    UIView *_sidebarDimView; // black dim over the blur, so the terminal recedes behind the panel
    BOOL _sidebarHasOpenedOnce; // card stagger runs on the first open only
    BOOL _userHasTyped; // any key/typed input since boot, gates prompt-row repositioning
    CGSize _lastLayoutSize; // last laid-out size, for rotation detection
    BOOL _terminalAXUpdatePending; // coalesced VoiceOver value update scheduled
    UIButton *_copyButton; // chain Copy, kept so onCopyAll can show "Copied"
    // Find in scrollback: the bar above the key row, the field and
    // count label in it, the history button whose menu lists
    // recent queries, and the search state Ghostty reports back.
    // _findTotal / _findSelected are -1 until Ghostty reports
    // them (SEARCH_TOTAL / SEARCH_SELECTED); _findNeedle is the
    // last submitted query; _findPendingDirection is a next/prev
    // step fired before the total arrived (-1 previous, 0 none,
    // 1 next); the generations cancel a delayed search / a
    // delayed "No Results" when a newer edit supersedes it.
    UIView *_findBar;
    TXFindField *_findField;
    UILabel *_findCountLabel;
    UIButton *_findHistoryButton;
    BOOL _findVisible;
    NSString *_findNeedle;
    NSInteger _findTotal;
    NSInteger _findSelected;
    NSInteger _findPendingDirection;
    NSUInteger _findDelayedSearchGeneration;
    NSUInteger _findNoResultsGeneration;
    UILabel *_guestStatusLabel; // "Guest stopped/failed" notice over the terminal
    NSUInteger _copyFeedbackGeneration; // Copy taps, so a later tap's "Copied" is not cut short by an earlier tap's timer
    // Multiple windows: the floating top buttons and the sidebar.
    // The sidebar is Swipterm's shape with the Muse effect — a
    // partial-width panel, header on top, the window list, and
    // floating bottom controls (gear, Files),
    // over a blurred and dimmed terminal, the panel's edge
    // fading into the blur — not the old full-screen panel.
    TXTerminalSessionManager *_sessionManager;
    UIView *_sidebarView; // partial width, slides in from the left
    UIButton *_sidebarAddButton; // header +, owns the new-window menu
    UIStackView *_sidebarSessionStack; // window cards, rebuilt on change
    UIStackView *_sidebarContentStack; // the session stack: the scroll view's content
    NSLayoutConstraint *_sidebarLeadingConstraint; // -width when closed, 0 open
    NSLayoutConstraint *_sidebarBottomBarBottomConstraint; // -46 from the sidebar bottom (34 home indicator + 12)
    UIView *_sidebarBottomBar; // bottom controls (gear, Files): the swipe-to-close guard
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
    // A hardware keyboard hides the on-screen key row (Swipterm's
    // TerminalSurfaceView returns nil for inputAccessoryView when
    // a keyboard is coalesced): the physical keys replace it,
    // and the grid extends to the bottom. Connect/disconnect
    // reload it; viewDidAppear picks up a keyboard already
    // attached at launch.
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(tx_hardwareKeyboardDidChange:)
                                                 name:GCKeyboardDidConnectNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(tx_hardwareKeyboardDidChange:)
                                                 name:GCKeyboardDidDisconnectNotification
                                               object:nil];
    // Haptics are centralised in TXHaptics (generators created
    // and prepared there); warm the selection generator so the
    // first key-chain slide tick is not late.
    [TXHaptics prepareSelection];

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
        [TXHaptics impactMedium];
    };
    // Find in scrollback: Ghostty reports the search back here
    // (needle, match total, selected match, end) — see
    // tx_findSearchEvent:.
    _output.onSearchEvent = ^(TXGhosttySearchEvent event, ssize_t value, NSString *needle) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf tx_findSearchEvent:event value:value needle:needle];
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
        // The grid reflowed (pinch zoom, rotation, keyboard):
        // refresh the clear prompt row from the new row height,
        // so a `clear` after the resize pads to the live boot
        // row. The viewport ivars are already updated when this
        // fires, so tx_bootPromptRow reads the new grid.
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf) strongSelf->_output.clearPromptRow = [strongSelf tx_bootPromptRow];
    };
    // A guest program wants to read the host clipboard (OSC 52 /
    // Kitty read): confirm first, instead of silently handing it
    // the pasteboard (Swipterm asks the same way for a paste that
    // could run commands). The program name, when Ghostty knows
    // it, is in the message so the user can tell what is asking.
    // Allow completes the read with the pasteboard contents; Don't
    // Allow denies it and the guest gets nothing.
    TXGhosttyView *output = _output;
    _output.onClipboardReadRequest = ^(void *request, ghostty_clipboard_request_e kind, NSString *name) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            [output tx_denyClipboardRead:request];
            return;
        }
        NSString *what = (kind == GHOSTTY_CLIPBOARD_REQUEST_KITTY_READ) ? @"Kitty clipboard read" : @"OSC 52 clipboard read";
        NSString *message;
        if (name.length > 0) {
            message = [NSString stringWithFormat:@"%@ (%@) wants to read the clipboard. Allow it to see what is copied?", name, what];
        } else {
            message = [NSString stringWithFormat:@"A program in the terminal wants to read the clipboard (%@). Allow it to see what is copied?", what];
        }
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Allow clipboard read?"
                                                                       message:message
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"Don't Allow" style:UIAlertActionStyleCancel handler:^(__kindof UIAlertAction *action) {
            (void)action;
            [TXHaptics warning];
            [output tx_denyClipboardRead:request];
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Allow" style:UIAlertActionStyleDefault handler:^(__kindof UIAlertAction *action) {
            (void)action;
            [output tx_completeClipboardRead:request];
        }]];
        [strongSelf presentViewController:alert animated:YES completion:nil];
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

    // The keyboard toolbar: one horizontally scrolling chain of
    // circular glass keys riding above the software keyboard.
    // The bar's background is Liquid Glass (the toolbarGlass
    // below), so the bar reads as glass behind the keys; its
    // layer shadow is explicitly zeroed, so the glass casts no
    // drop shadow of its own. Each key also carries its own
    // glass (glassButtonConfiguration in keyButton:). The
    // Ghostty view is full-screen and the grid ends above the
    // bar (surfaceBottomInset, set from the toolbar's top in
    // viewDidLayoutSubviews), so the prompt, on the grid's last
    // row, stays readable above the keys. It is a container, not
    // an element: VoiceOver reads the key buttons inside it, not
    // the bar. Under Reduce Transparency the glass is hidden and
    // the bar gets an opaque fill instead (see
    // tx_applyAccessibilityDisplaySettings).
    UIView *toolbar = [[UIView alloc] init];
    _toolbar = toolbar;
    toolbar.backgroundColor = [UIColor clearColor];
    toolbar.translatesAutoresizingMaskIntoConstraints = NO;
    toolbar.layer.cornerRadius = 26;
    toolbar.clipsToBounds = YES;
    toolbar.layer.shadowColor = [UIColor clearColor].CGColor;
    toolbar.layer.shadowOpacity = 0;
    toolbar.layer.shadowRadius = 0;
    toolbar.layer.shadowOffset = CGSizeZero;
    toolbar.isAccessibilityElement = NO;
    [self.view addSubview:toolbar];

    // The bar's background is Liquid Glass, pinned to the bar's
    // edges behind the key chain, so the bar reads as glass
    // instead of a solid dark strip. It takes no touches (the
    // keys on top of it do). Its layer shadow is zeroed like
    // the toolbar's, so the glass material itself is the only
    // shading — no drop shadow behind the bar. Under Reduce
    // Transparency this glass is hidden and the bar gets an
    // opaque fill instead (see
    // tx_applyAccessibilityDisplaySettings).
    UIVisualEffectView *toolbarGlass = TXLiquidGlassEffectView();
    _toolbarGlass = toolbarGlass;
    toolbarGlass.userInteractionEnabled = NO;
    toolbarGlass.layer.shadowColor = [UIColor clearColor].CGColor;
    toolbarGlass.layer.shadowOpacity = 0;
    toolbarGlass.layer.shadowRadius = 0;
    toolbarGlass.layer.shadowOffset = CGSizeZero;
    [toolbar addSubview:toolbarGlass];
    [NSLayoutConstraint activateConstraints:@[
        [toolbarGlass.topAnchor constraintEqualToAnchor:toolbar.topAnchor],
        [toolbarGlass.leadingAnchor constraintEqualToAnchor:toolbar.leadingAnchor],
        [toolbarGlass.trailingAnchor constraintEqualToAnchor:toolbar.trailingAnchor],
        [toolbarGlass.bottomAnchor constraintEqualToAnchor:toolbar.bottomAnchor],
    ]];

    // The chain: every key in one horizontal stack inside a
    // scroll view, swipe left/right to reach them all — no More
    // button, no second row, no Fn row. The everyday keys come
    // first and fit the screen without scrolling (see
    // keyCircleDiameter); the rest follow in the chain.
    // The chain separates sliding from moving (see
    // tx_keyChainPan:): a slide across the visible keys ticks
    // and highlights each key under the finger without moving
    // the chain; pushing into an edge zone auto-scrolls it,
    // and a flick coasts it. The scroll view's own pan is off
    // so the two never fight; the chain pan below drives the
    // offset. A plain tap still presses: the pan only begins
    // once the finger moves, and beginning cancels the key's
    // touch, so lifting after a slide never presses the key
    // under the finger.
    _keyScrollView = [[UIScrollView alloc] init];
    _keyScrollView.translatesAutoresizingMaskIntoConstraints = NO;
    _keyScrollView.showsHorizontalScrollIndicator = NO;
    _keyScrollView.showsVerticalScrollIndicator = NO;
    _keyScrollView.panGestureRecognizer.enabled = NO;
    [toolbar addSubview:_keyScrollView];
    UIPanGestureRecognizer *chainPan = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(tx_keyChainPan:)];
    chainPan.maximumNumberOfTouches = 1;
    [_keyScrollView addGestureRecognizer:chainPan];
    _keyChainStack = [[UIStackView alloc] init];
    _keyChainStack.translatesAutoresizingMaskIntoConstraints = NO;
    _keyChainStack.axis = UILayoutConstraintAxisHorizontal;
    _keyChainStack.spacing = kTXKeyChainSpacing;
    _keyChainStack.alignment = UIStackViewAlignmentCenter;
    [_keyScrollView addSubview:_keyChainStack];
    // Pin to the content layout guide, not the frame: the chain
    // is wider than the screen, so pinning to the frame would
    // force the stack to the scroll view's width and squeeze
    // every key. Pinned to the content guide the stack sizes to
    // its buttons and the chain scrolls horizontally.
    [NSLayoutConstraint activateConstraints:@[
        [_keyChainStack.leadingAnchor constraintEqualToAnchor:_keyScrollView.contentLayoutGuide.leadingAnchor constant:2],
        [_keyChainStack.trailingAnchor constraintEqualToAnchor:_keyScrollView.contentLayoutGuide.trailingAnchor constant:-2],
        [_keyChainStack.topAnchor constraintEqualToAnchor:_keyScrollView.contentLayoutGuide.topAnchor],
        [_keyChainStack.bottomAnchor constraintEqualToAnchor:_keyScrollView.contentLayoutGuide.bottomAnchor],
        [_keyChainStack.heightAnchor constraintEqualToConstant:TXConfigKeyRowHeightPt],
    ]];

    // Chain order: Ctrl Alt Shift Esc Tab Up Down Left Right
    // Backspace Return Paste Copy — the everyday keys, visible
    // without scrolling — then Home End PgUp PgDn Del Find,
    // F1-F12, and hide-keyboard last.
    _ctrlButton = [self keyButton:@"ctrl"];
    [_ctrlButton addTarget:self action:@selector(onCtrl) forControlEvents:UIControlEventTouchUpInside];
    _ctrlButton.accessibilityHint = @"Toggles the Control modifier for the next key.";
    [_keyChainStack addArrangedSubview:_ctrlButton];
    _altButton = [self keyButton:@"alt"];
    [_altButton addTarget:self action:@selector(onAlt) forControlEvents:UIControlEventTouchUpInside];
    _altButton.accessibilityHint = @"Toggles the Alt modifier for the next key. Alt plus a key sends Escape followed by that key.";
    [_keyChainStack addArrangedSubview:_altButton];
    _shiftButton = [self keyButton:@"shift"];
    [_shiftButton addTarget:self action:@selector(onShift) forControlEvents:UIControlEventTouchUpInside];
    _shiftButton.accessibilityHint = @"Toggles the Shift modifier for the next key.";
    [_keyChainStack addArrangedSubview:_shiftButton];
    [self addGhosttyKey:_keyChainStack title:@"esc" key:GHOSTTY_KEY_ESCAPE];
    [self addGhosttyKey:_keyChainStack title:@"tab" key:GHOSTTY_KEY_TAB];
    // Arrows: four separate circular buttons, each with its own
    // touch target and hold-to-repeat. The tag is the direction
    // (0 left, 1 up, 2 down, 3 right), not the position, so the
    // order here is visual only: Up Down Left Right together.
    [self addArrowKey:_keyChainStack title:@"↑" tag:1];
    [self addArrowKey:_keyChainStack title:@"↓" tag:2];
    [self addArrowKey:_keyChainStack title:@"←" tag:0];
    [self addArrowKey:_keyChainStack title:@"→" tag:3];
    // Backspace and Return on the key row itself: the software
    // keyboard's keys are hidden behind the toolbar while typing,
    // and the row had neither.
    UIButton *backspaceButton = [self keyButton:@"⌫"];
    [backspaceButton addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
        (void)action;
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [[UIDevice currentDevice] playInputClick];
        [TXHaptics impactMedium];
        [strongSelf sendBackspace];
    }] forControlEvents:UIControlEventTouchUpInside];
    [_keyChainStack addArrangedSubview:backspaceButton];
    [self addGhosttyKey:_keyChainStack title:@"⏎" key:GHOSTTY_KEY_ENTER];
    // Paste: the clipboard icon (the icon itself is picked in
    // keyButton). Same action, same chunked paste, same haptics
    // as before — back on the main row, no More tap to reach it.
    UIButton *pasteButton = [self keyButton:@"paste"];
    pasteButton.accessibilityHint = @"Pastes the clipboard into the terminal.";
    [pasteButton addTarget:self action:@selector(onPaste) forControlEvents:UIControlEventTouchUpInside];
    [_keyChainStack addArrangedSubview:pasteButton];
    // Copy: the visible screen to the clipboard, so copying does not
    // depend only on a long-press menu. (The old whole-transcript
    // copy needs the scrollback, which Ghostty does not expose yet;
    // see onCopyAll.)
    _copyButton = [self keyButton:@"copy"];
    // Not "Sends this key to the terminal": Copy sends nothing, it
    // copies the visible screen to the clipboard.
    _copyButton.accessibilityHint = @"Copies the visible screen.";
    [_copyButton addTarget:self action:@selector(onCopyAll) forControlEvents:UIControlEventTouchUpInside];
    [_keyChainStack addArrangedSubview:_copyButton];
    // Home End PgUp PgDn Del, through Ghostty's key path, not
    // hard-coded legacy bytes: Ghostty's encoder adapts to
    // application cursor keys (DECCKM) and the kitty protocol,
    // which ESC[H / ESC[F / ESC O P…S sent as text never do.
    [self addGhosttyKey:_keyChainStack title:@"home" key:GHOSTTY_KEY_HOME];
    [self addGhosttyKey:_keyChainStack title:@"end" key:GHOSTTY_KEY_END];
    [self addGhosttyKey:_keyChainStack title:@"pgup" key:GHOSTTY_KEY_PAGE_UP];
    [self addGhosttyKey:_keyChainStack title:@"pgdn" key:GHOSTTY_KEY_PAGE_DOWN];
    [self addGhosttyKey:_keyChainStack title:@"del" key:GHOSTTY_KEY_DELETE];
    // Find: opens the find bar (Cmd+F on a hardware keyboard).
    // The touch entry point for find in scrollback.
    UIButton *findButton = [self keyButton:@"find"];
    findButton.accessibilityHint = @"Opens find in scrollback.";
    [findButton addTarget:self action:@selector(onFind) forControlEvents:UIControlEventTouchUpInside];
    [_keyChainStack addArrangedSubview:findButton];
    // F1-F12 at the end of the chain, through Ghostty's key path
    // with the latched modifiers, not legacy bytes: Ghostty's
    // encoder adapts to application cursor keys and the kitty
    // protocol, and a latched Ctrl/Alt actually applies instead
    // of being released before the bytes are sent.
    for (int i = 0; i < 12; i++) {
        NSString *title = [NSString stringWithFormat:@"f%d", i + 1];
        [self addGhosttyKey:_keyChainStack title:title key:(ghostty_input_key_e)(GHOSTTY_KEY_F1 + i)];
    }
    UIButton *kbd = [self keyButton:@"⌨"];
    kbd.accessibilityHint = @"Hides the keyboard. Tap the terminal to show it again.";
    [kbd addTarget:self action:@selector(onKeyboard) forControlEvents:UIControlEventTouchUpInside];
    [_keyChainStack addArrangedSubview:kbd];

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
        [_keyScrollView.leadingAnchor constraintEqualToAnchor:toolbar.leadingAnchor constant:4],
        [_keyScrollView.trailingAnchor constraintEqualToAnchor:toolbar.trailingAnchor constant:-4],
        [_keyScrollView.topAnchor constraintEqualToAnchor:toolbar.topAnchor constant:8],
        [_keyScrollView.bottomAnchor constraintEqualToAnchor:toolbar.bottomAnchor constant:-4],
        [_keyScrollView.heightAnchor constraintEqualToConstant:TXConfigKeyRowHeightPt],
    ]];
    // Landscape width cap: full width in portrait, at most 470 pt
    // wide in landscape, centred — so the chain sits as a group
    // instead of stretching across ~916 pt; it scrolls the same.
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

    // Find in scrollback: the bar above the key row, hidden
    // until Cmd+F or the Find key opens it.
    [self tx_buildFindBar];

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

    // The sidebar, Swipterm's shape with the Muse effect: a
    // partial-width panel (72% of the screen) with the terminal
    // peeking on the right, hidden off-screen left until opened.
    // The terminal behind is heavily blurred and dimmed while the
    // panel is open, and the panel's right edge fades into the
    // blur instead of ending in a hard line. The header (title,
    // >> to close) is fixed at the top, the window list scrolls,
    // and floating bottom controls (gear, Files) sit at the foot.
    // Nothing else: no banner, no nav rows, no section header —
    // the sidebar is the windows, Settings and Files.
    // Localhost and Startup live in Settings now
    // (Localhost was already there).
    _sidebarView = [[UIView alloc] init];
    _sidebarView.backgroundColor = [UIColor clearColor];
    _sidebarView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_sidebarView];
    // The blur and the dim sit behind the panel: the terminal,
    // blurred and dimmed, is what the panel melts into. The blur
    // is the terminal's own text, rendered and blurred — a live
    // blur does not capture the Ghostty Metal layer, and a view
    // snapshot of it is solid black, so neither ever showed. The
    // dim covers only the peeking strip (its leading edge follows
    // the panel's trailing edge), so the live terminal there
    // recedes while the blurred text behind the panel stays as
    // bright as possible. Both start hidden; setSidebarVisible
    // fills and fades them in when the sidebar opens.
    UIImageView *blurImageView = [[UIImageView alloc] init];
    blurImageView.contentMode = UIViewContentModeScaleToFill;
    blurImageView.translatesAutoresizingMaskIntoConstraints = NO;
    blurImageView.hidden = YES;
    [self.view insertSubview:blurImageView belowSubview:_sidebarView];
    _sidebarBlurImageView = blurImageView;
    UIView *dimView = [[UIView alloc] init];
    dimView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.30];
    dimView.translatesAutoresizingMaskIntoConstraints = NO;
    dimView.hidden = YES;
    [self.view insertSubview:dimView belowSubview:_sidebarView];
    _sidebarDimView = dimView;
    [NSLayoutConstraint activateConstraints:@[
        [blurImageView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [blurImageView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [blurImageView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [blurImageView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [dimView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [dimView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [dimView.leadingAnchor constraintEqualToAnchor:_sidebarView.trailingAnchor],
        [dimView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    ]];
    // The panel's own background: black at 0.60, not opaque, so
    // the blurred terminal text behind it shows through and the
    // panel reads as frosted glass over the terminal instead of
    // a flat black void. A gradient mask fades it out over the
    // last three tenths of its width, so the panel melts into
    // the blurred terminal instead of ending in a hard line. The
    // mask's frame is kept in sync with the panel in
    // viewDidLayoutSubviews. The content sits on top of this
    // view, so only the background fades — the title, the >>
    // and the cards stay fully legible.
    UIView *sidebarBackground = [[UIView alloc] init];
    sidebarBackground.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.60];
    sidebarBackground.translatesAutoresizingMaskIntoConstraints = NO;
    [_sidebarView addSubview:sidebarBackground];
    _sidebarBackgroundView = sidebarBackground;
    // A faint vertical sheen on the panel itself: white 0.07 at
    // the top fading to nothing at the bottom. The 0.60 panel
    // only reads as frosted glass where the blur behind it has
    // content, and the terminal's text is sparse (mostly top
    // and right), so the panel's middle was still a flat black
    // void on device (9d054fe). This sheen is the panel's own
    // depth — it is there even with no terminal content behind
    // it — and it is a sublayer of the background view, so the
    // right-edge mask fades it out with the rest of the bg.
    CAGradientLayer *sheen = [CAGradientLayer layer];
    sheen.startPoint = CGPointMake(0.5, 0.0);
    sheen.endPoint = CGPointMake(0.5, 1.0);
    sheen.colors = @[(id)[UIColor colorWithWhite:1.0 alpha:0.07].CGColor,
                     (id)[UIColor colorWithWhite:1.0 alpha:0.02].CGColor,
                     (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor];
    sheen.locations = @[@0.0, @0.5, @1.0];
    [sidebarBackground.layer addSublayer:sheen];
    _sidebarBackgroundGradient = sheen;
    [NSLayoutConstraint activateConstraints:@[
        [sidebarBackground.topAnchor constraintEqualToAnchor:_sidebarView.topAnchor],
        [sidebarBackground.bottomAnchor constraintEqualToAnchor:_sidebarView.bottomAnchor],
        [sidebarBackground.leadingAnchor constraintEqualToAnchor:_sidebarView.leadingAnchor],
        [sidebarBackground.trailingAnchor constraintEqualToAnchor:_sidebarView.trailingAnchor],
    ]];
    [self tx_updateSidebarBackgroundMask];
    CGFloat sidebarWidth = self.view.bounds.size.width * kTXSidebarWidthFraction;
    if (sidebarWidth <= 0) sidebarWidth = 310;
    _sidebarLeadingConstraint = [_sidebarView.leadingAnchor
        constraintEqualToAnchor:self.view.leadingAnchor constant:-sidebarWidth];
    _sidebarLeadingConstraint.active = YES;
    [NSLayoutConstraint activateConstraints:@[
        [_sidebarView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [_sidebarView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [_sidebarView.widthAnchor constraintEqualToAnchor:self.view.widthAnchor multiplier:kTXSidebarWidthFraction],
    ]];
    // A tap on the terminal peeking past the panel closes the
    // sidebar. The overlay is transparent, so the terminal shows
    // through it, and it only covers the strip the panel does
    // not — taps on the panel itself still reach the panel.
    UIView *dismissOverlay = [[UIView alloc] init];
    dismissOverlay.backgroundColor = [UIColor clearColor];
    dismissOverlay.translatesAutoresizingMaskIntoConstraints = NO;
    dismissOverlay.hidden = YES;
    [self.view addSubview:dismissOverlay];
    _sidebarDismissOverlay = dismissOverlay;
    UITapGestureRecognizer *dismissTap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(onSidebarCollapse)];
    [dismissOverlay addGestureRecognizer:dismissTap];
    [NSLayoutConstraint activateConstraints:@[
        [dismissOverlay.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [dismissOverlay.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [dismissOverlay.leadingAnchor constraintEqualToAnchor:_sidebarView.trailingAnchor],
        [dismissOverlay.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    ]];

    // Header: the app name on the left (tap opens About), a
    // circular + for a new window and a circular >> to close on
    // the right — Swipterm's header shape. The + lives here, in
    // the header, so there is exactly one new-window action.
    UILabel *sidebarTitle = [[UILabel alloc] init];
    sidebarTitle.font = [UIFont systemFontOfSize:[UIFont preferredFontForTextStyle:UIFontTextStyleTitle2].pointSize weight:UIFontWeightBold];
    sidebarTitle.adjustsFontForContentSizeCategory = YES;
    sidebarTitle.numberOfLines = 1;
    sidebarTitle.textColor = [UIColor whiteColor];
    sidebarTitle.text = @"TermX";
    sidebarTitle.translatesAutoresizingMaskIntoConstraints = NO;
    sidebarTitle.accessibilityTraits = UIAccessibilityTraitHeader;
    sidebarTitle.userInteractionEnabled = YES;
    sidebarTitle.accessibilityLabel = @"TermX, About";
    sidebarTitle.accessibilityHint = @"Opens the About screen.";
    [_sidebarView addSubview:sidebarTitle];
    _sidebarTitleLabel = sidebarTitle;
    UITapGestureRecognizer *sidebarTitleTap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(onSidebarTitle)];
    [sidebarTitle addGestureRecognizer:sidebarTitleTap];
    UIButton *headerAddButton = [self tx_sidebarCircleButtonWithSymbol:@"plus" action:@selector(onNewSession)];
    headerAddButton.accessibilityLabel = @"New window";
    headerAddButton.accessibilityHint = @"Shows new window options, including shortcuts.";
    // The + opens a menu, not a window directly: New Window, one
    // row per saved shortcut, and Manage Shortcuts. The target
    // action stays as the fallback, but showsMenuAsPrimaryAction
    // means a tap shows the menu instead of firing it. The menu
    // is rebuilt on every sidebar open (tx_rebuildNewWindowMenu),
    // so it always lists the current shortcuts. The floating top
    // + keeps the direct action: it is the fast path.
    headerAddButton.showsMenuAsPrimaryAction = YES;
    headerAddButton.menu = [self tx_newWindowMenu];
    [_sidebarView addSubview:headerAddButton];
    _sidebarAddButton = headerAddButton;
    UIButton *headerCloseButton = [self tx_sidebarCircleButtonWithSymbol:@"chevron.right.2" action:@selector(onSidebarCollapse)];
    headerCloseButton.accessibilityLabel = @"Hide sidebar";
    headerCloseButton.accessibilityHint = @"Closes the sidebar.";
    [_sidebarView addSubview:headerCloseButton];
    // The sidebar's content: no banner, no nav rows, no section
    // header — the window list is the whole sidebar. The scroll
    // view holds one stack, the session stack, and the bottom
    // controls float over the blur at the panel's foot.
    UIScrollView *sidebarScroll = [[UIScrollView alloc] init];
    sidebarScroll.translatesAutoresizingMaskIntoConstraints = NO;
    // No automatic inset adjustment: the scroll view's frame is
    // already pinned between the header and the bottom controls,
    // so the safe area must not also be added as a content inset
    // — when the sidebar opens as the keyboard dismisses, the
    // safe area is in flux, and an adjusted inset can park the
    // list on empty space instead of the top.
    sidebarScroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [_sidebarView addSubview:sidebarScroll];
    _sidebarScrollView = sidebarScroll;
    UIStackView *sidebarContentStack = [[UIStackView alloc] init];
    sidebarContentStack.axis = UILayoutConstraintAxisVertical;
    sidebarContentStack.spacing = 4;
    sidebarContentStack.translatesAutoresizingMaskIntoConstraints = NO;
    [sidebarScroll addSubview:sidebarContentStack];
    _sidebarContentStack = sidebarContentStack;
    _sidebarSessionStack = [[UIStackView alloc] init];
    _sidebarSessionStack.axis = UILayoutConstraintAxisVertical;
    _sidebarSessionStack.spacing = 4;
    _sidebarSessionStack.translatesAutoresizingMaskIntoConstraints = NO;
    [sidebarContentStack addArrangedSubview:_sidebarSessionStack];

    // Bottom controls, floating over the blur at the panel's foot:
    // a gear for Settings and a Files row (folder icon + "Files")
    // that opens the TermX folder. The + for a new window is in
    // the header, so there is exactly one new-window action.
    UIView *bottomControls = [[UIView alloc] init];
    bottomControls.translatesAutoresizingMaskIntoConstraints = NO;
    [_sidebarView addSubview:bottomControls];
    _sidebarBottomBar = bottomControls;
    UIButton *gearButton = [self tx_sidebarCircleButtonWithSymbol:@"gearshape" action:@selector(onOpenSettings)];
    gearButton.accessibilityLabel = @"Settings";
    gearButton.accessibilityHint = @"Opens Settings.";
    [bottomControls addSubview:gearButton];
    // Shut Down: a power button beside Settings (Swipterm's sidebar
    // footer). It stops the guest; the app stays on the startup
    // screen afterwards, it does not quit (unlike Swipterm, which
    // exits the process — TermX keeps the app alive so the guest
    // can be started again).
    UIButton *powerButton = [self tx_sidebarCircleButtonWithSymbol:@"power" action:@selector(onShutDownGuest)];
    powerButton.accessibilityLabel = @"Shut Down";
    powerButton.accessibilityHint = @"Stops the Linux guest.";
    [bottomControls addSubview:powerButton];
    // Files: a dark glass pill with a folder icon and a "Files"
    // label. It opens the TermX folder in Files.
    UIButton *filesButton = [UIButton buttonWithType:UIButtonTypeSystem];
    filesButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    filesButton.layer.cornerRadius = 26;
    filesButton.clipsToBounds = YES;
    filesButton.translatesAutoresizingMaskIntoConstraints = NO;
    UIImageView *filesIcon = [[UIImageView alloc] initWithImage:
        [UIImage systemImageNamed:@"folder" withConfiguration:
            [UIImageSymbolConfiguration configurationWithPointSize:17 weight:UIFontWeightMedium]]];
    filesIcon.tintColor = TXThemeSecondaryTextColor();
    filesIcon.translatesAutoresizingMaskIntoConstraints = NO;
    filesIcon.contentMode = UIViewContentModeScaleAspectFit;
    filesIcon.userInteractionEnabled = NO;
    [filesButton addSubview:filesIcon];
    UILabel *filesLabel = [[UILabel alloc] init];
    filesLabel.font = [UIFont systemFontOfSize:[UIFont preferredFontForTextStyle:UIFontTextStyleBody].pointSize];
    filesLabel.adjustsFontForContentSizeCategory = YES;
    filesLabel.textColor = [UIColor whiteColor];
    filesLabel.text = @"Files";
    filesLabel.translatesAutoresizingMaskIntoConstraints = NO;
    filesLabel.userInteractionEnabled = NO;
    [filesButton addSubview:filesLabel];
    [filesButton addTarget:self action:@selector(onOpenFiles) forControlEvents:UIControlEventTouchUpInside];
    filesButton.accessibilityLabel = @"Files";
    filesButton.accessibilityHint = @"Opens the TermX folder in Files.";
    [bottomControls addSubview:filesButton];
    [NSLayoutConstraint activateConstraints:@[
        [filesIcon.leadingAnchor constraintEqualToAnchor:filesButton.leadingAnchor constant:14],
        [filesIcon.centerYAnchor constraintEqualToAnchor:filesButton.centerYAnchor],
        [filesIcon.widthAnchor constraintEqualToConstant:18],
        [filesIcon.heightAnchor constraintEqualToConstant:18],
        [filesLabel.leadingAnchor constraintEqualToAnchor:filesIcon.trailingAnchor constant:8],
        [filesLabel.trailingAnchor constraintEqualToAnchor:filesButton.trailingAnchor constant:-12],
        [filesLabel.centerYAnchor constraintEqualToAnchor:filesButton.centerYAnchor],
    ]];

    // The bottom controls sit 12 pt above the home indicator,
    // anchored to the sidebar's own bottom edge — not to the safe
    // area. The safe area can still be raised by the keyboard
    // height when the sidebar opens (the keyboard is dismissing
    // under it), and a safe-area anchor then parks the controls
    // ~300 pt too high, in the middle of the panel. The home
    // indicator is 34 pt on this device class, so -46 lands the
    // controls in the same place as the safe-area anchor when
    // the safe area is correct.
    _sidebarBottomBarBottomConstraint = [bottomControls.bottomAnchor constraintEqualToAnchor:_sidebarView.bottomAnchor constant:-46];
    [NSLayoutConstraint activateConstraints:@[
        [sidebarTitle.leadingAnchor constraintEqualToAnchor:_sidebarView.safeAreaLayoutGuide.leadingAnchor constant:20],
        [sidebarTitle.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [sidebarTitle.heightAnchor constraintGreaterThanOrEqualToConstant:56],
        [sidebarTitle.trailingAnchor constraintLessThanOrEqualToAnchor:headerAddButton.leadingAnchor constant:-8],
        [headerAddButton.trailingAnchor constraintEqualToAnchor:headerCloseButton.leadingAnchor constant:-8],
        [headerAddButton.centerYAnchor constraintEqualToAnchor:sidebarTitle.centerYAnchor],
        [headerCloseButton.trailingAnchor constraintEqualToAnchor:_sidebarView.safeAreaLayoutGuide.trailingAnchor constant:-20],
        [headerCloseButton.centerYAnchor constraintEqualToAnchor:sidebarTitle.centerYAnchor],
        [sidebarScroll.topAnchor constraintEqualToAnchor:sidebarTitle.bottomAnchor constant:8],
        [sidebarScroll.leadingAnchor constraintEqualToAnchor:_sidebarView.leadingAnchor],
        [sidebarScroll.trailingAnchor constraintEqualToAnchor:_sidebarView.trailingAnchor],
        [sidebarScroll.bottomAnchor constraintEqualToAnchor:bottomControls.topAnchor constant:-8],
        [sidebarContentStack.leadingAnchor constraintEqualToAnchor:sidebarScroll.contentLayoutGuide.leadingAnchor constant:12],
        [sidebarContentStack.trailingAnchor constraintEqualToAnchor:sidebarScroll.contentLayoutGuide.trailingAnchor constant:-12],
        [sidebarContentStack.topAnchor constraintEqualToAnchor:sidebarScroll.contentLayoutGuide.topAnchor constant:8],
        [sidebarContentStack.bottomAnchor constraintEqualToAnchor:sidebarScroll.contentLayoutGuide.bottomAnchor constant:-8],
        [sidebarContentStack.widthAnchor constraintEqualToAnchor:sidebarScroll.frameLayoutGuide.widthAnchor constant:-24],
        [bottomControls.leadingAnchor constraintEqualToAnchor:_sidebarView.leadingAnchor constant:16],
        [bottomControls.trailingAnchor constraintEqualToAnchor:_sidebarView.trailingAnchor constant:-16],
        [bottomControls.heightAnchor constraintEqualToConstant:56],
        _sidebarBottomBarBottomConstraint,
        [gearButton.leadingAnchor constraintEqualToAnchor:bottomControls.leadingAnchor],
        [gearButton.centerYAnchor constraintEqualToAnchor:bottomControls.centerYAnchor],
        [gearButton.widthAnchor constraintEqualToConstant:44],
        [gearButton.heightAnchor constraintEqualToConstant:44],
        [powerButton.leadingAnchor constraintEqualToAnchor:gearButton.trailingAnchor constant:8],
        [powerButton.centerYAnchor constraintEqualToAnchor:bottomControls.centerYAnchor],
        [powerButton.widthAnchor constraintEqualToConstant:44],
        [powerButton.heightAnchor constraintEqualToConstant:44],
        [filesButton.leadingAnchor constraintEqualToAnchor:powerButton.trailingAnchor constant:8],
        [filesButton.trailingAnchor constraintEqualToAnchor:bottomControls.trailingAnchor],
        [filesButton.centerYAnchor constraintEqualToAnchor:bottomControls.centerYAnchor],
        [filesButton.heightAnchor constraintEqualToConstant:52],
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
    // The edge pan must win over the scroll pan: both see a swipe
    // starting at the left edge, and the scroll pan recognises on
    // the first movement while the edge pan needs the touch to
    // travel from the edge — without this the scroll pan claims
    // the touch first and the edge pan never fires, which is why
    // swiping in from the left edge did nothing. The scroll pan
    // waits for the edge pan to fail; a swipe not starting at the
    // edge fails it at once, so ordinary scrolling is unaffected.
    [_output.scrollPanGestureRecognizer requireGestureRecognizerToFail:edgePan];
    // Swipe left on the sidebar closes it, the way a sheet
    // dismisses. The delegate keeps it off the bottom bar, so a
    // swipe starting on the bottom bar never closes the sidebar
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
    [self tx_updateSidebarBackgroundMask];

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

// Sidebar geometry diagnostic: the middle of the sidebar
// rendered empty on device (profile row and bottom bar showed,
// banner, nav rows and window cards did not), while the
// construction and constraints read correct in source. Logs the
// view bounds and safe area (so a short view or a keyboard-raised
// safe area shows at once), the sidebar and scroll view frames,
// the scroll view's content size and offset, the content stack
// and session stack frames with their arranged counts, and the
// session count — the exact runtime state a static read cannot
// see. Called when the sidebar opens.
- (void)tx_logSidebarState:(NSString *)label {
    TXLogEngine(@"Sidebar: %@ view=%@ safeBottom=%.0f sidebar=%@ scroll=%@ contentSize=%@ offset=%@",
                label, NSStringFromCGRect(self.view.bounds), self.view.safeAreaInsets.bottom,
                NSStringFromCGRect(_sidebarView.frame), NSStringFromCGRect(_sidebarScrollView.frame),
                NSStringFromCGSize(_sidebarScrollView.contentSize), NSStringFromCGPoint(_sidebarScrollView.contentOffset));
    TXLogEngine(@"Sidebar: %@ contentStack=%@ arranged=%lu sessionStack=%@ cards=%lu sessions=%lu",
                label, NSStringFromCGRect(_sidebarContentStack.frame),
                (unsigned long)_sidebarContentStack.arrangedSubviews.count,
                NSStringFromCGRect(_sidebarSessionStack.frame),
                (unsigned long)_sidebarSessionStack.arrangedSubviews.count,
                (unsigned long)_sessionManager.sessions.count);
}

// The panel's edge fade: a horizontal gradient mask on the
// background view, opaque for the first nine tenths of the panel
// and transparent at the right edge, so the panel melts into the
// blurred terminal. The mask's frame tracks the background view's
// bounds; called on setup and on every layout (rotation changes
// the panel's width).
- (void)tx_updateSidebarBackgroundMask {
    UIView *bg = _sidebarBackgroundView;
    if (!bg) return;
    CAGradientLayer *mask = (CAGradientLayer *)bg.layer.mask;
    if (![mask isKindOfClass:[CAGradientLayer class]]) {
        mask = [CAGradientLayer layer];
        mask.startPoint = CGPointMake(0, 0.5);
        mask.endPoint = CGPointMake(1, 0.5);
        mask.colors = @[(id)[UIColor blackColor].CGColor,
                        (id)[UIColor blackColor].CGColor,
                        (id)[UIColor clearColor].CGColor];
        mask.locations = @[@0.0, @0.70, @1.0];
        bg.layer.mask = mask;
    }
    mask.frame = bg.bounds;
    // The panel sheen tracks the background's size with the mask.
    _sidebarBackgroundGradient.frame = bg.bounds;
}

// The blurred terminal behind the panel. The terminal's own
// text first: the Metal layer does not render into a view
// snapshot, so a snapshot is solid black and the blur never
// reads. The text render always has the terminal's content.
// Falls back to the view snapshot (captures UIKit chrome —
// status bar, key row — when the terminal is empty), and
// returns nil when neither has content, so the caller shows
// only the dim, not a black card.
- (UIImage *)tx_sidebarBlurredSnapshot {
    UIImage *textBlur = [self tx_sidebarBlurredTerminalTextImage];
    if (textBlur) { TXLogEngine(@"Sidebar blur: source=text"); return textBlur; }
    CGSize size = self.view.bounds.size;
    if (size.width <= 0 || size.height <= 0) return nil;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size];
    UIImage *snapshot = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [self.view drawViewHierarchyInRect:CGRectMake(0, 0, size.width, size.height) afterScreenUpdates:YES];
    }];
    CGImageRef cg = snapshot.CGImage;
    if (!cg) return nil;
    // If the Metal layer did not render, the snapshot is solid
    // black. Sample it at 64x64; any pixel brighter than 0.25
    // means the terminal text is in the image.
    size_t w = 64, h = 64;
    uint8_t *pixels = calloc(w * h * 4, 1);
    if (!pixels) return nil;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef sample = CGBitmapContextCreate(pixels, w, h, 8, w * 4, cs, kCGImageAlphaPremultipliedLast);
    BOOL hasContent = NO;
    if (sample) {
        CGContextDrawImage(sample, CGRectMake(0, 0, w, h), cg);
        for (size_t i = 0; i < w * h; i++) {
            if (pixels[i * 4] > 64 || pixels[i * 4 + 1] > 64 || pixels[i * 4 + 2] > 64) { hasContent = YES; break; }
        }
        CGContextRelease(sample);
    }
    CGColorSpaceRelease(cs);
    free(pixels);
    if (!hasContent) { TXLogEngine(@"Sidebar blur: source=nil (snapshot black)"); return nil; }
    TXLogEngine(@"Sidebar blur: source=snapshot");
    return [self tx_blurredImageFromImage:snapshot];
}

// The terminal's visible screen text, rendered and blurred.
// The text is laid out as the terminal lays it out (one line
// per viewport row, monospace at the terminal's font size, line
// height 1.2x), so the blur shows the terminal's actual
// content as soft light — the prompt and the typed lines read
// as glowing bands behind the panel. Returns nil when the
// screen has no text.
- (UIImage *)tx_sidebarBlurredTerminalTextImage {
    NSString *text = [_output visibleScreenText] ?: @"";
    NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\n"];
    NSUInteger nonEmpty = 0;
    for (NSString *line in lines) {
        if (line.length > 0) nonEmpty++;
    }
    if (nonEmpty == 0) return nil;
    TXLogEngine(@"Sidebar blur: text %lu non-empty lines of %lu", (unsigned long)nonEmpty, (unsigned long)lines.count);
    CGSize size = self.view.bounds.size;
    if (size.width <= 0 || size.height <= 0) return nil;
    CGFloat fontSize = TXTermFontSize();
    UIFont *font = [UIFont monospacedSystemFontOfSize:fontSize weight:UIFontWeightRegular];
    CGFloat lineHeight = fontSize * 1.2;
    NSDictionary *attrs = @{NSFontAttributeName: font,
                            NSForegroundColorAttributeName: [UIColor whiteColor]};
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [[UIColor blackColor] setFill];
        CGContextFillRect(ctx.CGContext, CGRectMake(0, 0, size.width, size.height));
        for (NSUInteger i = 0; i < lines.count; i++) {
            NSString *line = lines[i];
            if (line.length == 0) continue;
            [line drawAtPoint:CGPointMake(0, i * lineHeight) withAttributes:attrs];
        }
    }];
    return [self tx_blurredImageFromImage:image];
}

// Downscale to a quarter, desaturate, blur, and let the image
// view upscale it — faster, and the upscale adds softness. The
// blur is desaturated on purpose: it is a backdrop texture, not
// the terminal's colors, and a teal prompt or cyan output blurred
// at full saturation reads as a colored fog in the peek strip
// (9d054fe on device); gray, it reads as soft text. The radius
// is 8 at quarter scale (~32 full-res px, about one font
// height), so the glyphs stay readable as soft text; radius 20
// smeared them into fog.
- (UIImage *)tx_blurredImageFromImage:(UIImage *)image {
    CGImageRef cg = image.CGImage;
    if (!cg) return nil;
    CIImage *input = [CIImage imageWithCGImage:cg];
    CIImage *small = [input imageByApplyingTransform:CGAffineTransformMakeScale(0.25, 0.25)];
    CIFilter *gray = [CIFilter filterWithName:@"CIColorControls"];
    [gray setValue:small forKey:kCIInputImageKey];
    [gray setValue:@(0) forKey:kCIInputSaturationKey];
    CIImage *graySmall = gray.outputImage;
    CIFilter *blur = [CIFilter filterWithName:@"CIGaussianBlur"];
    [blur setValue:graySmall forKey:kCIInputImageKey];
    [blur setValue:@(8) forKey:kCIInputRadiusKey];
    CIImage *out = [blur.outputImage imageByCroppingToRect:small.extent];
    CIContext *ci = [CIContext contextWithOptions:nil];
    CGImageRef outCG = [ci createCGImage:out fromRect:out.extent];
    if (!outCG) return nil;
    UIImage *blurred = [UIImage imageWithCGImage:outCG];
    CGImageRelease(outCG);
    return blurred;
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
    // Link auto-capture: URLs already on screen when the
    // terminal appears are seeded as seen, so returning here
    // never pops a sheet for an old URL; only URLs printed
    // while the terminal is up auto-capture.
    [self tx_seedAutoCapturedLinks];
    // Pick up a hand-edited ghostty-config.conf (a background line
    // changed in Files while this screen was away): the fades and
    // root view re-derive from the file Ghostty loaded.
    [self tx_applyThemeToChrome];
    [self tx_updateTerminalAccessibilityValue];
    // A hardware keyboard already attached at launch: hide the
    // key row now (connect notifications only fire on change).
    [self tx_updateKeyRowForHardwareKeyboard];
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
            [strongSelf->_output feedHostOutput:[seq dataUsingEncoding:NSASCIIStringEncoding]];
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
    // Chain motion stops with the screen: no edge scroll or
    // momentum runs unseen, and no key stays highlighted.
    _keyChainAutoScrollRate = 0;
    _keyChainVelocity = 0;
    [self tx_keyChainStopTimer];
    [self tx_keyChainClearHighlight];
    // A pending link auto-capture scan must not pop a sheet
    // over whatever screen replaces this one.
    _linkScanGeneration++;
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
    if ([title isEqualToString:@"paste"]) return @"Paste";
    if ([title isEqualToString:@"copy"]) return @"Copy all";
    if ([title isEqualToString:@"find"]) return @"Find";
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
// display is what the user sees. Only F1-F12 have no
// icon — they keep their short label.
static UIImage *TXKeyIconForTitle(NSString *title) {
    UIImageSymbolConfiguration *sym = [UIImageSymbolConfiguration
        configurationWithPointSize:18 weight:UIImageSymbolWeightMedium];
    if ([title isEqualToString:@"copy"]) {
        return [UIImage systemImageNamed:@"doc.on.doc" withConfiguration:sym];
    }
    if ([title isEqualToString:@"find"]) {
        return [UIImage systemImageNamed:@"magnifyingglass" withConfiguration:sym];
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
    return title; // arrows, hide-keyboard glyph, "f1".."f12" show as-is
}

// The key circle diameter: the largest uniform circle that fits
// the chain's 13 everyday keys (Ctrl through Copy) on screen
// without scrolling. The toolbar is 8 pt in from each screen
// edge, the chain has 4 pt insets, the gaps are
// kTXKeyChainSpacing (2 pt): (portrait width - 16 - 8 - 24) / 13.
// On a 430 pt screen that is 29 pt, above the 28 pt iOS minimum.
// Computed from the screen, so it adapts to narrower phones —
// and floored at 28 pt: keys are never smaller than the minimum,
// under any circumstance (on a narrow phone the last everyday
// keys peek instead, one short swipe away).
- (CGFloat)keyCircleDiameter {
    CGFloat portraitWidth = MIN(UIScreen.mainScreen.bounds.size.width,
                                UIScreen.mainScreen.bounds.size.height);
    return MAX(28, floor((portraitWidth - 16 - 8 - 24) / 13.0));
}

- (UIButton *)keyButton:(NSString *)title {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    // A circular glass key, the send button's shape: one glass
    // circle, the same diameter for every key, with an icon or a
    // single glyph inside — never a word. Text labels have
    // different widths, which is why the keys came out different
    // sizes and wrapped, then truncated. The system draws
    // the icon over its own glass and gives the press response,
    // so a key never renders as an empty circle. The rounded glass
    // keys are the look the user asked for back (the bug-hunt pass
    // made them plain glyphs and he called that out), so each key
    // carries its own glass; the bar behind them is glass too,
    // with its layer shadow zeroed so it casts no drop shadow.
    // The foreground stays theme-aware (black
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
    // short labels ("f1".."f12") at 16 pt so they fit the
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

// A light tap for a key press, through TXHaptics (gated on
// the TXHapticsEnabled setting, default YES).
- (void)keyHaptic {
    [TXHaptics impactLight];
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
    _keyChainAutoScrollRate = 0;
    _keyChainVelocity = 0;
    [self tx_keyChainStopTimer];
    [self tx_keyChainClearHighlight];
    _linkScanGeneration++;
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
        // Enter reads firmer than the other keys.
        if (key == GHOSTTY_KEY_ENTER) [TXHaptics impactMedium];
        else [self keyHaptic];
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
// 18 pt (set in keyButton). All four sit in the chain together.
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

// The key chain separates sliding from moving, the iOS
// keyboard-slide feel with a way to travel:
//
// - Slide: finger down, moving across the visible keys. The
//   chain does not move; the key under the finger highlights
//   (pressed state + a slight scale) and one selection tick
//   fires each time the finger crosses into a new key, so the
//   keys are felt in place.
// - Move: pushing into the bar's edge zone (the outer 36 pt
//   on each side) auto-scrolls the chain that way at a rate
//   proportional to how deep in the zone the finger is,
//   ticking per key as they pass under the finger. A flick
//   coasts the chain with momentum on lift, ticking per key
//   until it settles.
//
// A plain tap still presses its key: the pan only begins once
// the finger moves, and beginning cancels the key's touch
// (cancelsTouchesInView), so lifting after a slide never
// presses the key under the finger. The tick is TXHaptics'
// selection tick, gated like every other haptic; the
// key-press haptics are unchanged. The scroll view's own pan
// is disabled — this pan drives the offset — so the two
// never fight, and the terminal's gestures are untouched
// (the chain sits above the keyboard, outside the surface).
static const CGFloat kTXKeyChainEdgeZonePt = 36;

- (CGFloat)tx_keyChainMaxOffset {
    return MAX(0, _keyScrollView.contentSize.width - _keyScrollView.bounds.size.width);
}

- (void)tx_keyChainSetOffset:(CGFloat)offset {
    CGFloat clamped = MAX(0, MIN(offset, [self tx_keyChainMaxOffset]));
    if (fabs(clamped - _keyScrollView.contentOffset.x) < 0.01) return;
    _keyScrollView.contentOffset = CGPointMake(clamped, 0);
}

// The key under a finger x in the chain, at a given offset:
// the content x at that point over the key pitch (diameter +
// spacing; 2 pt is the stack's leading pad inside the content).
- (NSInteger)tx_keyChainIndexForTouchX:(CGFloat)touchX offset:(CGFloat)offset {
    CGFloat pitch = [self keyCircleDiameter] + kTXKeyChainSpacing;
    if (pitch <= 0) return 0;
    NSInteger last = (NSInteger)_keyChainStack.arrangedSubviews.count - 1;
    NSInteger index = (NSInteger)floor((offset + touchX - 2) / pitch);
    return MAX(0, MIN(index, MAX(0, last)));
}

- (void)tx_keyChainTickIfIndexChanged:(NSInteger)index {
    if (index == _keyChainTickIndex) return;
    _keyChainTickIndex = index;
    [TXHaptics selection];
}

- (void)tx_keyChainHighlightIndex:(NSInteger)index {
    UIButton *button = nil;
    if (index >= 0 && index < (NSInteger)_keyChainStack.arrangedSubviews.count) {
        UIView *view = _keyChainStack.arrangedSubviews[index];
        if ([view isKindOfClass:[UIButton class]]) button = (UIButton *)view;
    }
    if (button == _keyChainHighlightedButton) return;
    _keyChainHighlightedButton.highlighted = NO;
    _keyChainHighlightedButton.transform = CGAffineTransformIdentity;
    _keyChainHighlightedButton = button;
    if (button) {
        button.highlighted = YES;
        button.transform = CGAffineTransformMakeScale(1.12, 1.12);
    }
}

- (void)tx_keyChainClearHighlight {
    _keyChainHighlightedButton.highlighted = NO;
    _keyChainHighlightedButton.transform = CGAffineTransformIdentity;
    _keyChainHighlightedButton = nil;
}

- (void)tx_keyChainStartTimer {
    if (_keyChainTimer) return;
    _keyChainLastFrameAt = CFAbsoluteTimeGetCurrent();
    __weak typeof(self) weakSelf = self;
    _keyChainTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 / 60.0 repeats:YES block:^(NSTimer *timer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) { [timer invalidate]; return; }
        [strongSelf tx_keyChainFrame];
    }];
    [[NSRunLoop mainRunLoop] addTimer:_keyChainTimer forMode:NSRunLoopCommonModes];
}

- (void)tx_keyChainStopTimer {
    [_keyChainTimer invalidate];
    _keyChainTimer = nil;
}

// One frame of chain motion: edge auto-scroll while the finger
// holds an edge zone, else flick momentum decaying to rest.
// Both tick per key as keys pass the finger's last x.
- (void)tx_keyChainFrame {
    CFTimeInterval now = CFAbsoluteTimeGetCurrent();
    CGFloat dt = (CGFloat)(now - _keyChainLastFrameAt);
    _keyChainLastFrameAt = now;
    if (dt <= 0 || dt > 0.1) dt = 1.0 / 60.0;
    CGFloat offset = _keyScrollView.contentOffset.x;
    if (_keyChainAutoScrollRate != 0) {
        [self tx_keyChainSetOffset:offset + _keyChainAutoScrollRate * dt];
        NSInteger index = [self tx_keyChainIndexForTouchX:_keyChainLastTouchX
                                                    offset:_keyScrollView.contentOffset.x];
        [self tx_keyChainHighlightIndex:index];
        [self tx_keyChainTickIfIndexChanged:index];
        return;
    }
    if (_keyChainVelocity != 0) {
        _keyChainVelocity *= (CGFloat)exp(-2.2 * dt);
        CGFloat maxOffset = [self tx_keyChainMaxOffset];
        CGFloat next = offset + _keyChainVelocity * dt;
        if (next <= 0 || next >= maxOffset) _keyChainVelocity = 0;
        [self tx_keyChainSetOffset:next];
        NSInteger index = [self tx_keyChainIndexForTouchX:_keyChainLastTouchX
                                                    offset:_keyScrollView.contentOffset.x];
        [self tx_keyChainTickIfIndexChanged:index];
        if (fabs(_keyChainVelocity) < 15) _keyChainVelocity = 0;
        if (_keyChainVelocity == 0) [self tx_keyChainStopTimer];
        return;
    }
    [self tx_keyChainStopTimer];
}

- (void)tx_keyChainPan:(UIPanGestureRecognizer *)pan {
    CGPoint point = [pan locationInView:_keyScrollView];
    CGFloat offset = _keyScrollView.contentOffset.x;
    switch (pan.state) {
        case UIGestureRecognizerStateBegan: {
            // A new touch stops any coast; the slide starts
            // from the key under the finger, ticking only when
            // the finger crosses into another key.
            _keyChainVelocity = 0;
            _keyChainAutoScrollRate = 0;
            [self tx_keyChainStopTimer];
            _keyChainLastTouchX = point.x;
            _keyChainTickIndex = [self tx_keyChainIndexForTouchX:point.x offset:offset];
            [self tx_keyChainHighlightIndex:_keyChainTickIndex];
            [TXHaptics prepareSelection];
            break;
        }
        case UIGestureRecognizerStateChanged: {
            _keyChainLastTouchX = point.x;
            CGFloat width = _keyScrollView.bounds.size.width;
            if (point.x < kTXKeyChainEdgeZonePt) {
                CGFloat depth = MIN(1, MAX(0, (kTXKeyChainEdgeZonePt - point.x) / kTXKeyChainEdgeZonePt));
                _keyChainAutoScrollRate = -(50 + 250 * depth);
                [self tx_keyChainStartTimer];
            } else if (point.x > width - kTXKeyChainEdgeZonePt) {
                CGFloat depth = MIN(1, MAX(0, (point.x - (width - kTXKeyChainEdgeZonePt)) / kTXKeyChainEdgeZonePt));
                _keyChainAutoScrollRate = 50 + 250 * depth;
                [self tx_keyChainStartTimer];
            } else {
                _keyChainAutoScrollRate = 0;
                [self tx_keyChainStopTimer];
            }
            NSInteger index = [self tx_keyChainIndexForTouchX:point.x offset:offset];
            [self tx_keyChainHighlightIndex:index];
            [self tx_keyChainTickIfIndexChanged:index];
            break;
        }
        case UIGestureRecognizerStateEnded: {
            _keyChainAutoScrollRate = 0;
            [self tx_keyChainClearHighlight];
            _keyChainLastTouchX = point.x;
            // A flick coasts: finger velocity becomes chain
            // velocity (finger left = chain moves right, offset
            // grows). A slow lift just stops — and never
            // presses: the pan already cancelled the key touch.
            CGFloat velocity = -[pan velocityInView:_keyScrollView].x;
            if (fabs(velocity) > 250) {
                _keyChainVelocity = velocity;
                [self tx_keyChainStartTimer];
            } else {
                _keyChainVelocity = 0;
                [self tx_keyChainStopTimer];
                _keyChainTickIndex = [self tx_keyChainIndexForTouchX:point.x offset:offset];
            }
            break;
        }
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            _keyChainAutoScrollRate = 0;
            _keyChainVelocity = 0;
            [self tx_keyChainStopTimer];
            [self tx_keyChainClearHighlight];
            _keyChainTickIndex = [self tx_keyChainIndexForTouchX:point.x offset:offset];
            break;
        }
        default:
            break;
    }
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
// Chrome haptics (top buttons, sidebar): one short tap per
// interaction, never a buzz, all through TXHaptics. Light for
// plain button taps and the sidebar settle, selection for a
// state change (session switch), medium for creating or
// closing a session. Each action fires exactly one of these;
// the more specific one wins, so a tap never double-fires.
- (void)chromeLightHaptic {
    [TXHaptics impactLight];
}

- (void)chromeMediumHaptic {
    [TXHaptics impactMedium];
}

- (void)chromeSelectionHaptic {
    [TXHaptics selection];
}

- (void)onToggleSidebar {
    [self setSidebarVisible:!_sidebarVisible animated:YES];
}

- (void)setSidebarVisible:(BOOL)visible animated:(BOOL)animated {
    if (visible == _sidebarVisible) return;
    _sidebarVisible = visible;
    // The panel covers the terminal: pause Ghostty's frame tick
    // while it is open, resume on close.
    [_output setCovered:visible];
    if (visible) {
        // The keyboard would cover the sidebar's bottom controls;
        // dismiss it while the sidebar is open.
        [self.view endEditing:YES];
        // The terminal behind the panel: blur it and dim it, the
        // Muse effect. The blur is the terminal's own text,
        // rendered and blurred — a view snapshot of the Metal
        // layer is solid black, so it never read. Taken now,
        // while the panel is still off-screen, so the blur is
        // the terminal alone. Under Reduce Transparency there
        // is no blur, only the dim. If there is no text and the
        // snapshot has no bright content, the blur image stays
        // hidden — a solid black card would hide the terminal
        // instead of blurring it.
        UIImage *blurred = nil;
        if (!UIAccessibilityIsReduceTransparencyEnabled()) {
            blurred = [self tx_sidebarBlurredSnapshot];
        }
        TXLogEngine(@"Sidebar blur: reduceTransparency=%d blurred=%@", UIAccessibilityIsReduceTransparencyEnabled(), blurred ? @"yes" : @"nil");
        _sidebarBlurImageView.image = blurred;
        _sidebarBlurImageView.hidden = (blurred == nil);
        _sidebarBlurImageView.alpha = 0;
        // No blur, the peek strip shows the live terminal sharp
        // and in full color — a teal t3 status reads as a teal
        // smudge there (9d054fe on device). Dim it harder so it
        // recedes instead. With a blur behind it 0.30 is enough,
        // and the blurred text stays bright.
        _sidebarDimView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:(blurred ? 0.30 : 0.55)];
        _sidebarDimView.hidden = NO;
        _sidebarDimView.alpha = 0;
        _sidebarDismissOverlay.hidden = NO;
        // Latched modifiers hide behind the sidebar:
        // release them now, or a Ctrl latched before opening
        // silently turns the next typed letter into a control byte.
        // The arrow repeat stops too — a held arrow under the
        // sidebar must not keep sending.
        [self stopKeyRepeat];
        [self releaseCtrl];
        [self releaseAlt];
        [self releaseShift];
        // The list opens at the top, freshly built: a scroll
        // position left over from a previous open (or an inset
        // applied while the keyboard was dismissing) can park
        // the list on empty space below the content, so the
        // window cards never show.
        // Rebuilding here also covers a list built before the
        // first session existed.
        [self rebuildSidebarSessions];
        [self tx_rebuildNewWindowMenu];
        _sidebarScrollView.contentOffset = CGPointZero;
        [self.view layoutIfNeeded];
        [self tx_logSidebarState:@"open"];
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
        // A closed sidebar rebuilds the list, so it is whole
        // again next time it opens.
        _sidebarBottomBarBottomConstraint.constant = -46;
        [self rebuildSidebarSessions];
    }
    // Partial width: the closed constant is the live panel width
    // (72% of the screen), not a fixed 300, so the panel is fully
    // off-screen at any size.
    CGFloat sidebarWidth = self.view.bounds.size.width * kTXSidebarWidthFraction;
    if (sidebarWidth <= 0) sidebarWidth = 310;
    _sidebarLeadingConstraint.constant = visible ? 0 : -sidebarWidth;
    void (^animations)(void) = ^{
        [self.view layoutIfNeeded];
        // The blur and the dim fade in with the slide; the top
        // floating buttons fade out — they would sit in the
        // peeking strip and duplicate the header + and >>.
        // On close it all reverses.
        _sidebarBlurImageView.alpha = visible ? 1 : 0;
        _sidebarDimView.alpha = visible ? 1 : 0;
        _panelButton.alpha = visible ? 0 : 1;
        _addButton.alpha = visible ? 0 : 1;
    };
    void (^completion)(BOOL) = ^(BOOL finished) {
        (void)finished;
        // The slide settling lands with a light impact, open
        // or close. Non-animated changes (presenting Settings
        // and the like) stay silent.
        if (animated) [TXHaptics impactLight];
        if (visible) {
            // The pre-animation log (in the open branch) is taken
            // while the panel is still off-screen; log again once
            // the slide settles, so a future log shows the
            // on-screen frames, not just the pre-animation ones.
            [self tx_logSidebarState:@"open-settled"];
        }
        if (!visible) {
            // The blur and the dim are hidden once faded out, so
            // they never sit over the terminal. Back to typing:
            // refocus the keyboard once the sidebar is gone.
            _sidebarBlurImageView.hidden = YES;
            _sidebarDimView.hidden = YES;
            _sidebarDismissOverlay.hidden = YES;
            [self->_input becomeFirstResponder];
        }
        // VoiceOver: announce the layout change, focused on the
        // first sidebar element when opening, the Sessions button
        // when closing.
        UIAccessibilityPostNotification(UIAccessibilityLayoutChangedNotification,
            visible ? (id)self->_sidebarTitleLabel : (id)self->_panelButton);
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

// The >> close button in the header: closes the sidebar.
- (void)onSidebarCollapse {
    [self setSidebarVisible:NO animated:YES];
}

// Swipe left on the sidebar closes it. The delegate keeps this
// off the bottom bar (see gestureRecognizer:shouldReceiveTouch:).
- (void)onSidebarSwipeLeft:(UISwipeGestureRecognizer *)swipe {
    (void)swipe;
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

- (void)onSidebarEdgePan:(UIScreenEdgePanGestureRecognizer *)pan {
    // Open as soon as the edge swipe is recognised (Began), not
    // when the finger lifts: the sidebar starts opening under the
    // swipe instead of waiting for it to end. Already open:
    // setSidebarVisible: would early-return, so nothing fires.
    if (pan.state == UIGestureRecognizerStateBegan) {
        if (_sidebarVisible) return;
        [self setSidebarVisible:YES animated:YES];
    }
}

// Rebuild the sidebar's window cards from the manager's list.
// Each card: the display name on top and the stable tmux name
// below it, the Grok conversation card's shape — a title and a
// dimmed subtitle, no icon. The selected card gets the dark gray
// rounded fill; unselected cards stay clear. An X closes the
// window (hidden when it is the only one). Tapping a card
// switches to that window; tapping its X closes it. The tag is the
// manager's index, so the list still switches and closes
// the right window.
- (void)rebuildSidebarSessions {
    for (UIView *view in _sidebarSessionStack.arrangedSubviews) {
        [_sidebarSessionStack removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    NSArray<TXTerminalSession *> *sessions = _sessionManager.sessions;
    for (NSUInteger i = 0; i < sessions.count; i++) {
        TXTerminalSession *session = sessions[i];
        BOOL selected = (i == _sessionManager.currentIndex);
        UIButton *card = [UIButton buttonWithType:UIButtonTypeSystem];
        card.translatesAutoresizingMaskIntoConstraints = NO;
        // Swipterm's row: one line — a terminal glyph, the display
        // name, an X. No subtitle, no indicator; the selected row
        // is a stronger fill (white 0.22, not 0.11) and a semibold
        // name. The 0.11 fill was 1.23:1 against the black panel,
        // and Semibold vs Regular was the only other cue.
        card.backgroundColor = selected
            ? [UIColor colorWithWhite:0.22 alpha:1.0]
            : [UIColor clearColor];
        card.layer.cornerRadius = 12;
        card.clipsToBounds = YES;
        card.tag = (NSInteger)i;
        [card addTarget:self action:@selector(onSelectSession:) forControlEvents:UIControlEventTouchUpInside];
        // VoiceOver reads the tmux name too: there is no sublabel
        // any more.
        card.accessibilityLabel = [NSString stringWithFormat:@"%@, %@", session.displayName, session.tmuxName];
        card.accessibilityHint = @"Switches to this terminal window.";
        UIImageView *glyph = [[UIImageView alloc] initWithImage:
            [UIImage systemImageNamed:@"terminal" withConfiguration:
                [UIImageSymbolConfiguration configurationWithPointSize:17 weight:UIFontWeightMedium]]];
        glyph.tintColor = selected ? [UIColor whiteColor] : TXThemeSecondaryTextColor();
        glyph.translatesAutoresizingMaskIntoConstraints = NO;
        glyph.contentMode = UIViewContentModeScaleAspectFit;
        [card addSubview:glyph];
        UILabel *name = [[UILabel alloc] init];
        name.font = [UIFont systemFontOfSize:[UIFont preferredFontForTextStyle:UIFontTextStyleHeadline].pointSize weight:selected ? UIFontWeightSemibold : UIFontWeightRegular];
        name.adjustsFontForContentSizeCategory = YES;
        name.numberOfLines = 1;
        name.textColor = [UIColor whiteColor];
        name.text = session.displayName;
        name.translatesAutoresizingMaskIntoConstraints = NO;
        [card addSubview:name];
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
            [card.heightAnchor constraintGreaterThanOrEqualToConstant:56],
            [glyph.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14],
            [glyph.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
            [glyph.widthAnchor constraintEqualToConstant:20],
            [glyph.heightAnchor constraintEqualToConstant:20],
            [name.leadingAnchor constraintEqualToAnchor:glyph.trailingAnchor constant:10],
            [name.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
            [name.trailingAnchor constraintEqualToAnchor:closeButton.leadingAnchor constant:-4],
            [closeButton.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-6],
            [closeButton.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
            // 44 pt hit target, the HIG minimum; the glyph stays 13 pt.
            [closeButton.widthAnchor constraintEqualToConstant:44],
            [closeButton.heightAnchor constraintEqualToConstant:44],
        ]];
        [_sidebarSessionStack addArrangedSubview:card];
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

// The sidebar header +'s menu: New Window, one row per saved
// shortcut, and Manage Shortcuts. Built fresh each time the
// sidebar opens, so it always lists the current shortcuts.
- (UIMenu *)tx_newWindowMenu {
    __weak typeof(self) weakSelf = self;
    UIAction *newWindow = [UIAction actionWithTitle:@"New Window"
                                              image:[UIImage systemImageNamed:@"plus"]
                                         identifier:nil
                                            handler:^(__kindof UIAction *action) {
        (void)action;
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf onNewSession];
    }];
    NSMutableArray<UIMenuElement *> *children = [NSMutableArray arrayWithObject:newWindow];
    NSArray<TXTerminalShortcut *> *shortcuts = [TXTerminalShortcut loadShortcuts];
    if (shortcuts.count) {
        NSMutableArray<UIAction *> *shortcutActions =
            [NSMutableArray arrayWithCapacity:shortcuts.count];
        for (TXTerminalShortcut *shortcut in shortcuts) {
            UIAction *run = [UIAction actionWithTitle:shortcut.name
                                                image:[UIImage systemImageNamed:[shortcut symbolName]]
                                           identifier:nil
                                              handler:^(__kindof UIAction *action) {
                (void)action;
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                [strongSelf tx_runShortcut:shortcut];
            }];
            [shortcutActions addObject:run];
        }
        [children addObject:[UIMenu menuWithTitle:@""
                                             image:nil
                                        identifier:nil
                                           options:UIMenuOptionsDisplayInline
                                          children:shortcutActions]];
    }
    UIAction *manage = [UIAction actionWithTitle:@"Manage Shortcuts"
                                           image:[UIImage systemImageNamed:@"list.bullet"]
                                      identifier:nil
                                         handler:^(__kindof UIAction *action) {
        (void)action;
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf onManageShortcuts];
    }];
    [children addObject:[UIMenu menuWithTitle:@""
                                         image:nil
                                    identifier:nil
                                       options:UIMenuOptionsDisplayInline
                                      children:@[manage]]];
    return [UIMenu menuWithTitle:@"" children:children];
}

- (void)tx_rebuildNewWindowMenu {
    if (!_sidebarAddButton) return;
    _sidebarAddButton.menu = [self tx_newWindowMenu];
}

// A shortcut row: open a new window and run the shortcut in it.
// The manager types the command only once the new window is
// observed at a prompt; createSessionWithShortcut returns NO
// when it no-ops, and the user stays in the sidebar then, the
// same as onNewSession.
- (void)tx_runShortcut:(TXTerminalShortcut *)shortcut {
    [self chromeMediumHaptic];
    [self tx_cancelPaste];
    BOOL started = [_sessionManager createSessionWithShortcut:shortcut];
    if (started && _sidebarVisible) [self setSidebarVisible:NO animated:YES];
}

// Manage Shortcuts from the + menu: the same list Settings
// shows, modally with its own Done button. The sidebar closes
// first, the way onOpenSettings closes it before presenting.
- (void)onManageShortcuts {
    [self chromeLightHaptic];
    TXShortcutsViewController *shortcuts = [[TXShortcutsViewController alloc] init];
    UINavigationController *nav = [[UINavigationController alloc]
        initWithRootViewController:shortcuts];
    nav.modalPresentationStyle = UIModalPresentationFullScreen;
    [self setSidebarVisible:NO animated:NO];
    [self presentViewController:nav animated:YES completion:nil];
}

// The header title opens About, the way the old profile row did:
// About as the root of a full-screen nav controller, with a Done
// button (the Startup screen's aboutTapped pattern — About has
// no Done of its own, it is always pushed).
- (void)onSidebarTitle {
    [self chromeLightHaptic];
    TXAboutViewController *about = [[TXAboutViewController alloc] init];
    about.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                             target:self action:@selector(onAboutDoneTapped)];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:about];
    nav.modalPresentationStyle = UIModalPresentationFullScreen;
    [self setSidebarVisible:NO animated:NO];
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)onAboutDoneTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

// Settings, Swipterm's style: a grouped table in a navigation
// controller, presented modally. The terminal's Ghostty view goes
// with it so the font-size stepper can set the live size.
- (void)onOpenSettings {
    [self chromeLightHaptic];
    TXSettingsViewController *settings = [[TXSettingsViewController alloc] init];
    settings.terminalOutput = _output;
    // The sidebar's Startup and Files rows live in Settings now:
    // Startup returns to the startup screen (the terminal is
    // dismissed), Files opens the TermX folder. Settings
    // dismisses its own navigation controller first, then calls
    // the handler, so the handler only does its own step.
    __weak typeof(self) weakSelf = self;
    settings.returnToStartupHandler = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf dismissViewControllerAnimated:YES completion:nil];
    };
    settings.openFilesHandler = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf onOpenFiles];
    };
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:settings];
    nav.modalPresentationStyle = UIModalPresentationFullScreen;
    [self setSidebarVisible:NO animated:NO];
    [self presentViewController:nav animated:YES completion:nil];
}

// Shut Down: stop the guest from the sidebar footer (Swipterm's
// sidebar footer has the same button). A confirmation first —
// this is destructive in the sense that the terminal goes away —
// then stopGuest; the app stays on the startup screen afterwards
// so the guest can be started again. It does NOT quit the app
// (Swipterm exits the process; TermX keeps the app alive, which
// also fits the LiveContainer/SideStore launch model). The
// Stopped-state handling already returns the user to the startup
// screen, so no new navigation work is needed here.
- (void)onShutDownGuest {
    [self chromeLightHaptic];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Shut Down TermX?"
                                                                   message:@"This stops the Linux guest. You can start it again from the startup screen."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Shut Down" style:UIAlertActionStyleDestructive handler:^(__kindof UIAlertAction *action) {
        (void)action;
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [TXHaptics warning];
        [strongSelf setSidebarVisible:NO animated:NO];
        [strongSelf->_engine stopGuest];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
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
    // Find bar: the field's text follows the chrome foreground
    // (the bar's buttons are in _keyButtons, so the loop above
    // re-tints them).
    if (_findField) _findField.textColor = fg;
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

// The haptics gate: TXHaptics checks the TXHapticsEnabled
// setting (default YES) at every entry point — when off, no
// haptic fires anywhere in the app.
- (BOOL)tx_hapticsEnabled {
    return [TXHaptics enabled];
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
    [_output feedHostOutput:[seq dataUsingEncoding:NSASCIIStringEncoding]];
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
    // A copied link often lands as a URL with no string: paste
    // the URL text instead of refusing. (The menu gates on the
    // same check, so the two agree.)
    if (text.length == 0) text = [UIPasteboard generalPasteboard].URL.absoluteString;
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
    [TXHaptics success];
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
// detected link opens Swipterm's "Open URL" bottom sheet instead:
// Ghostty auto-detects links in the output as they appear, so a
// pairing URL a tool prints is a link the moment it is printed,
// and the tap probes the point for one. A plain tap on non-link
// text never opens anything, and a tap never opens a URL the user
// did not choose — the sheet opens, the user picks. A long press
// still selects text (the tap recognizer requires the long press
// to fail), so the two gestures never fight.
- (void)onTapTerminal:(UITapGestureRecognizer *)tap {
    CGPoint point = [tap locationInView:_output];
    NSString *url = [_output linkURLAtPoint:point];
    if (url.length > 0) {
        [self tx_showOpenURLSheetForURL:url];
        return;
    }
    // No link: a plain tap. Clear the selection, dismiss the menu,
    // and focus the keyboard. When the mouse is captured (a TUI is
    // running and wants clicks), the tap also sends the terminal
    // click at the point first, so the app sees click-to-move
    // (Swipterm's tap rule: the click goes to the terminal before
    // the keyboard is toggled). In the shell the mouse is not
    // captured, so no click is sent and the tap just focuses.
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
// selection and Paste when the pasteboard holds pastable text.
// A copied link counts too: it often lands as a URL with no
// string, and onPaste falls back to the URL text. Nothing to
// offer means no menu at all.
- (void)tx_showSelectionMenuAtPoint:(CGPoint)point {
    BOOL hasSelection = [_output hasSelection];
    UIPasteboard *pasteboard = [UIPasteboard generalPasteboard];
    NSString *pasteboardString = pasteboard.string;
    BOOL hasPaste = (pasteboardString != nil && pasteboardString.length > 0) || (pasteboard.URL != nil);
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

// Show the "Open URL" bottom sheet for the URL the tap found,
// Swipterm's shape (TXOpenURLSheetViewController): a grabber, a bold
// centered "Open URL" title, the URL in a rounded dark pill, an
// "Actions" group with Open, Open in Safari and QR Code. The sheet
// is a page sheet, so the terminal behind is dimmed. No Copy row;
// long-press selection still provides Copy.
- (void)tx_showOpenURLSheetForURL:(NSString *)urlString {
    // A URL the user opened by tap counts as captured: the
    // auto-capture scan must not pop it again after dismissal.
    if (!_autoCapturedLinkURLs) _autoCapturedLinkURLs = [NSMutableSet set];
    [_autoCapturedLinkURLs addObject:urlString];
    [self tx_showOpenURLSheetForURL:urlString autoCaptured:NO];
}

- (void)tx_showOpenURLSheetForURL:(NSString *)urlString autoCaptured:(BOOL)autoCaptured {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) return;
    TXOpenURLSheetViewController *sheet = [[TXOpenURLSheetViewController alloc] initWithURL:url];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:sheet];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    // Dark Liquid Glass over the terminal: the whole sheet resolves
    // dark, the nav bar is transparent so the title sits on the
    // sheet's glass, and each screen provides its own glass
    // background (the sheet VC and the QR screen).
    nav.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    UINavigationBarAppearance *appearance = [[UINavigationBarAppearance alloc] init];
    [appearance configureWithTransparentBackground];
    appearance.shadowColor = [UIColor clearColor];
    nav.navigationBar.standardAppearance = appearance;
    nav.navigationBar.scrollEdgeAppearance = appearance;
    nav.navigationBar.compactAppearance = appearance;
    nav.view.backgroundColor = [UIColor clearColor];
    [sheet tx_updateSheetDetents];
    if (autoCaptured) _autoPresentedSheet = sheet;
    [self presentViewController:nav animated:YES completion:nil];
}

// --- Link auto-capture ---
//
// A tool printing a pairing URL surfaces the Open URL sheet
// without a tap: Swipterm's sheet pops when its guest opens a
// URL (the host `open` command), and TermX has no guest-to-host
// channel to hear that, so the printed URL itself is the
// signal. Output schedules a debounced scan of the visible
// screen; a URL not seen before pops the sheet once. A pairing
// URL (fragment or query) wins over a plain one in the same
// burst, so t3's "Listening on" line never pops ahead of its
// pairing URL, and a newer pairing URL updates a sheet
// auto-capture already presented instead of stacking a second.

- (void)tx_seedAutoCapturedLinks {
    if (!_autoCapturedLinkURLs) _autoCapturedLinkURLs = [NSMutableSet set];
    [_autoCapturedLinkURLs addObjectsFromArray:[_output visibleLinkURLs]];
}

- (void)tx_scheduleLinkAutoCaptureScan {
    NSUInteger generation = ++_linkScanGeneration;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_linkScanGeneration != generation) return;
        [strongSelf tx_runLinkAutoCaptureScan];
    });
}

- (void)tx_runLinkAutoCaptureScan {
    if (!self.view.window || _sidebarVisible) return;
    if (_engine.state != TermXStateRunning) return;
    if (!_autoCapturedLinkURLs) _autoCapturedLinkURLs = [NSMutableSet set];
    NSArray<NSString *> *urls = [_output visibleLinkURLs];
    NSMutableArray<NSString *> *unseen = [NSMutableArray array];
    for (NSString *url in urls) {
        if (![_autoCapturedLinkURLs containsObject:url]) [unseen addObject:url];
    }
    if (unseen.count == 0) return;
    // A pairing URL (fragment or query) wins; otherwise the
    // newest unseen URL.
    NSString *pick = unseen.lastObject;
    for (NSString *url in unseen) {
        if ([url containsString:@"#"] || [url containsString:@"?"]) pick = url;
    }
    // A sheet auto-capture presented is still up: follow the
    // newer URL in place.
    if (_autoPresentedSheet && _autoPresentedSheet.navigationController.presentingViewController == self) {
        [_autoCapturedLinkURLs addObjectsFromArray:urls];
        [_autoPresentedSheet tx_updateURL:[NSURL URLWithString:pick]];
        TXLogEngine(@"Link auto-capture: updated sheet to %@", pick);
        return;
    }
    // Something else is presented (Settings, a sheet from a
    // tap): do not stack; retry shortly without marking seen.
    if (self.presentedViewController) {
        [self tx_scheduleLinkAutoCaptureScan];
        return;
    }
    [_autoCapturedLinkURLs addObjectsFromArray:urls];
    [_selectionMenuInteraction dismissMenu];
    TXLogEngine(@"Link auto-capture: presenting %@", pick);
    [self tx_showOpenURLSheetForURL:pick autoCaptured:YES];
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
    if (pasteboardString.length == 0) pasteboardString = [UIPasteboard generalPasteboard].URL.absoluteString;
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
    [TXHaptics success];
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
// bar: a swipe starting on the gear or the files button would close
// the sidebar while the user is trying to use it. Touches anywhere
// else in the sidebar may close it.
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
        // With a hardware keyboard attached the key row is hidden
        // (tx_updateKeyRowForHardwareKeyboard), so the grid runs to
        // the safe-area bottom instead of stopping above a bar that
        // is not there — the prompt sits above the home indicator,
        // not under it, and not floating mid-screen above a gap.
        // With the find bar open the grid ends at the bar instead:
        // it sits above the key row, and the prompt stays readable
        // above it the same way.
        CGFloat inset;
        if (_toolbar.hidden && !_findVisible) {
            inset = self.view.safeAreaInsets.bottom;
        } else {
            CGFloat topEdge = _findVisible ? CGRectGetMinY(_findBar.frame) : CGRectGetMinY(_toolbar.frame);
            inset = MAX(0, self.view.bounds.size.height - topEdge);
        }
        _output.surfaceBottomInset = inset;
    }
    // Keep the clear prompt row current with the layout (safe
    // area, keyboard, rotation): a `clear` pads the fresh
    // prompt to this row, the same row the boot prompt opens
    // on. The grid-resize callback refreshes it too, for font
    // changes that reflow without a layout pass.
    _output.clearPromptRow = [self tx_bootPromptRow];
    if (!_sidebarVisible && _sidebarLeadingConstraint) {
        CGFloat sidebarWidth = self.view.bounds.size.width * kTXSidebarWidthFraction;
        if (sidebarWidth > 0) _sidebarLeadingConstraint.constant = -sidebarWidth;
    }
    // A size change is a rotation: re-home the boot prompt row if
    // no user input has happened yet (see
    // tx_repositionBootPromptIfNeeded).
    CGSize size = self.view.bounds.size;
    if (_lastLayoutSize.width > 0 && !CGSizeEqualToSize(size, _lastLayoutSize)) {
        [self tx_repositionBootPromptIfNeeded];
    }
    _lastLayoutSize = size;
    [self tx_updateSidebarBackgroundMask];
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
        // The boot-success haptic is the Startup screen's (it
        // owns the boot transition); firing here too would
        // double it as the terminal presents.
        _bootFailureHapticFired = NO;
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
        if (state == TermXStateFailed && !_bootFailureHapticFired) {
            _bootFailureHapticFired = YES;
            [TXHaptics error];
        }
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
        // Link auto-capture: output may have printed a URL (a
        // pairing link). The scan is debounced, so a burst of
        // output settles first and only the newest URL pops.
        [self tx_scheduleLinkAutoCaptureScan];
    });
}

#pragma mark - Typing

// The software keyboard's Return reaches the delegate here, not
// through shouldChangeCharactersInRange: (a UITextField never
// inserts a newline). Without this method Return does nothing and
// the command never runs. Send Ghostty's Enter and keep the
// keyboard up.
- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    if (textField == _findField) {
        // Return in the find bar is next match, not an Enter
        // to the guest.
        [self tx_findNavigateNext];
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
    if (textField == _findField) {
        // The find field holds real text: the query. The NO
        // below is for the hidden input field only, which must
        // stay empty so every keystroke routes to the guest.
        return YES;
    }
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

#pragma mark - Find in scrollback

// The find bar: a glass pill above the key row, Swipterm's
// FindDock shape in UIKit — history menu, field, match count,
// prev/next, close. It rides with the toolbar (anchored to its
// top), so it follows the keyboard, and the grid ends above it
// while it is open (see viewDidLayoutSubviews). Hidden until
// Cmd+F or the Find key opens it. The search itself is Ghostty's:
// "search:<needle>" starts it, "navigate_search:next/previous"
// step through matches, "end_search" clears it, and Ghostty
// reports the match total and the selected match back through
// onSearchEvent — the count is real, from Ghostty, not counted
// here. History is 10 recent queries (3+ chars) in
// NSUserDefaults, Swipterm's FindHistory shape.
static NSString * const kTXFindHistoryDefaultsKey = @"TXFindHistory";
static const NSInteger kTXFindHistoryCapacity = 10;
static const NSInteger kTXFindHistoryMinimumLength = 3;
static const NSInteger kTXFindMaximumQueryLength = 512;

- (void)tx_buildFindBar {
    _findTotal = -1;
    _findSelected = -1;
    _findNeedle = @"";
    UIView *bar = [[UIView alloc] init];
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    bar.layer.cornerRadius = 22;
    bar.clipsToBounds = YES;
    bar.hidden = YES;
    bar.isAccessibilityElement = NO;
    [self.view addSubview:bar];
    _findBar = bar;
    UIVisualEffectView *glass = TXLiquidGlassEffectView();
    glass.userInteractionEnabled = NO;
    [bar addSubview:glass];
    UIStackView *row = [[UIStackView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 4;
    row.alignment = UIStackViewAlignmentCenter;
    [bar addSubview:row];
    // Plain icons on the bar's glass: a glass button inside a
    // glass container doubles the ring. They join _keyButtons
    // so a theme change
    // re-tints them with the rest of the chrome.
    UIImageSymbolConfiguration *sym = [UIImageSymbolConfiguration
        configurationWithPointSize:17 weight:UIImageSymbolWeightMedium];
    UIButton *(^barButton)(NSString *, NSString *) = ^UIButton *(NSString *symbol, NSString *label) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.translatesAutoresizingMaskIntoConstraints = NO;
        UIButtonConfiguration *config = [UIButtonConfiguration plainButtonConfiguration];
        config.image = [UIImage systemImageNamed:symbol withConfiguration:sym];
        config.baseForegroundColor = [self tx_chromeForegroundColor];
        config.contentInsets = NSDirectionalEdgeInsetsZero;
        b.configuration = config;
        b.accessibilityLabel = label;
        [NSLayoutConstraint activateConstraints:@[
            [b.widthAnchor constraintEqualToConstant:36],
            [b.heightAnchor constraintEqualToConstant:36],
        ]];
        if (!self->_keyButtons) self->_keyButtons = [NSMutableArray array];
        [self->_keyButtons addObject:b];
        return b;
    };
    // Recent searches: a magnifier opening a menu of the last
    // queries (Swipterm's FindHistoryMenu).
    UIButton *history = barButton(@"magnifyingglass", @"Recent Searches");
    history.accessibilityHint = @"Shows recent find queries.";
    history.showsMenuAsPrimaryAction = YES;
    history.menu = [self tx_findHistoryMenu];
    [row addArrangedSubview:history];
    _findHistoryButton = history;
    __weak typeof(self) weakSelf = self;
    TXFindField *field = [[TXFindField alloc] init];
    field.translatesAutoresizingMaskIntoConstraints = NO;
    field.borderStyle = UITextBorderStyleNone;
    field.font = [UIFont systemFontOfSize:17];
    field.textColor = [self tx_chromeForegroundColor];
    field.placeholder = @"Find";
    field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    field.autocorrectionType = UITextAutocorrectionTypeNo;
    field.spellCheckingType = UITextSpellCheckingTypeNo;
    field.smartDashesType = UITextSmartDashesTypeNo;
    field.smartQuotesType = UITextSmartQuotesTypeNo;
    field.smartInsertDeleteType = UITextSmartInsertDeleteTypeNo;
    field.keyboardType = UIKeyboardTypeASCIICapable;
    field.returnKeyType = UIReturnKeySearch;
    field.enablesReturnKeyAutomatically = YES;
    field.clearButtonMode = UITextFieldViewModeWhileEditing;
    field.delegate = self;
    field.accessibilityLabel = @"Find";
    field.onFindPrevious = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf) [strongSelf tx_findNavigatePrevious];
    };
    field.onFindDismiss = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf) [strongSelf tx_closeFind];
    };
    [field setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [field setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [field addTarget:self action:@selector(tx_findFieldChanged:) forControlEvents:UIControlEventEditingChanged];
    [row addArrangedSubview:field];
    _findField = field;
    // Match count, "3/12" once Ghostty reports a selection,
    // "12" before that, "No Results" after a short delay when
    // there are none (Swipterm's FindStatus).
    UILabel *count = [[UILabel alloc] init];
    count.translatesAutoresizingMaskIntoConstraints = NO;
    count.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightRegular];
    count.textColor = [UIColor secondaryLabelColor];
    count.text = @"";
    [count setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [count setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [row addArrangedSubview:count];
    _findCountLabel = count;
    // Stepper: up is next (older, further back in the
    // scrollback), down is previous (newer) — Swipterm's
    // FindStepper, same chevrons, same directions.
    UIButton *next = barButton(@"chevron.up", @"Find Next");
    [next addTarget:self action:@selector(tx_findNavigateNext) forControlEvents:UIControlEventTouchUpInside];
    [row addArrangedSubview:next];
    UIButton *previous = barButton(@"chevron.down", @"Find Previous");
    [previous addTarget:self action:@selector(tx_findNavigatePrevious) forControlEvents:UIControlEventTouchUpInside];
    [row addArrangedSubview:previous];
    UIButton *close = barButton(@"xmark", @"Close Find");
    [close addTarget:self action:@selector(tx_closeFind) forControlEvents:UIControlEventTouchUpInside];
    [row addArrangedSubview:close];
    [NSLayoutConstraint activateConstraints:@[
        [glass.topAnchor constraintEqualToAnchor:bar.topAnchor],
        [glass.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor],
        [glass.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor],
        [glass.bottomAnchor constraintEqualToAnchor:bar.bottomAnchor],
        [row.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor constant:8],
        [row.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor constant:-8],
        [row.topAnchor constraintEqualToAnchor:bar.topAnchor constant:4],
        [row.bottomAnchor constraintEqualToAnchor:bar.bottomAnchor constant:-4],
        [bar.bottomAnchor constraintEqualToAnchor:_toolbar.topAnchor constant:-8],
        [bar.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [bar.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.leadingAnchor constant:8],
        [bar.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.trailingAnchor constant:-8],
        [bar.heightAnchor constraintEqualToConstant:44],
    ]];
    NSLayoutConstraint *barWidth = [bar.widthAnchor constraintEqualToAnchor:self.view.widthAnchor constant:-16];
    barWidth.priority = UILayoutPriorityDefaultHigh;
    barWidth.active = YES;
    NSLayoutConstraint *barMaxWidth = [bar.widthAnchor constraintLessThanOrEqualToConstant:470];
    barMaxWidth.active = YES;
}

// The Find key in the chain.
- (void)onFind {
    [self tx_openFind];
}

- (void)tx_openFind {
    [self tx_openFindWithNeedle:nil];
}

- (void)tx_openFindWithNeedle:(NSString *)needle {
    if (!_findBar) return;
    BOOL wasVisible = _findVisible;
    _findVisible = YES;
    _findBar.hidden = NO;
    if (needle.length > 0) {
        _findField.text = [self tx_findNormalizedQuery:needle];
    } else if (_findField.text.length == 0) {
        // Reopening with no query: prefill the most recent one,
        // Swipterm's present().
        NSArray<NSString *> *history = [self tx_findHistory];
        if (history.count > 0) _findField.text = history[0];
    }
    _findHistoryButton.menu = [self tx_findHistoryMenu];
    if (!wasVisible) {
        // The grid shortens to end above the bar (see
        // viewDidLayoutSubviews); lay out now so the prompt
        // moves at once instead of on the next frame.
        [self.view setNeedsLayout];
        [self.view layoutIfNeeded];
    }
    // A prefilled query that is not the live search yet starts
    // searching at once, so the bar never opens showing a stale
    // count for a different query.
    if (![_findField.text isEqualToString:_findNeedle]) [self tx_findSubmit];
    [_findField becomeFirstResponder];
    [_findField selectAll:nil];
}

// Cmd+E: open find with the current selection as the query.
- (void)tx_openFindWithSelection {
    NSString *selection = nil;
    if ([_output hasSelection]) selection = [_output selectedText];
    if (selection.length == 0) {
        [self tx_openFind];
        return;
    }
    [self tx_openFindWithNeedle:selection];
}

- (void)tx_closeFind {
    if (!_findVisible) return;
    _findVisible = NO;
    _findBar.hidden = YES;
    _findDelayedSearchGeneration++;
    _findNoResultsGeneration++;
    _findNeedle = @"";
    _findTotal = -1;
    _findSelected = -1;
    _findPendingDirection = 0;
    _findCountLabel.text = @"";
    // Set _findVisible NO before end_search, so the END_SEARCH
    // event Ghostty fires back is a no-op instead of a loop.
    [_output endSearch];
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
    [_input becomeFirstResponder];
}

// Ghostty's search report, on the main thread (see
// TXGhosttyAction). Total/selected are the real counts from the
// terminal's pages, including the scrollback.
- (void)tx_findSearchEvent:(TXGhosttySearchEvent)event value:(ssize_t)value needle:(NSString *)needle {
    switch (event) {
        case TXGhosttySearchEventStarted: {
            // A search Ghostty started on its own (a keybinding
            // in the guest config): show the bar with its needle.
            // Our own submits echo back here too, with the needle
            // already live — those are ignored, or every submit
            // would re-submit itself.
            if (needle.length == 0) break;
            NSString *live = [self tx_findNormalizedQuery:needle];
            if ([live caseInsensitiveCompare:_findNeedle] == NSOrderedSame) break;
            _findField.text = live;
            // tx_openFind submits the prefilled needle itself.
            [self tx_openFind];
            break;
        }
        case TXGhosttySearchEventEnded:
            if (_findVisible) [self tx_closeFind];
            break;
        case TXGhosttySearchEventTotal:
            _findTotal = (NSInteger)value;
            if (_findTotal > 0 && _findPendingDirection != 0) {
                NSInteger direction = _findPendingDirection;
                _findPendingDirection = 0;
                if (direction > 0) [_output navigateSearchNext];
                else [_output navigateSearchPrevious];
            }
            [self tx_findUpdateCountLabel];
            break;
        case TXGhosttySearchEventSelected:
            _findSelected = (NSInteger)value;
            _findPendingDirection = 0;
            [self tx_findUpdateCountLabel];
            break;
    }
}

// Submit the field's query to Ghostty. An empty query clears
// the search. The field's text is re-read here, not cached, so
// a delayed search (see tx_findFieldChanged:) always sends
// what is on screen now.
- (void)tx_findSubmit {
    NSString *query = [self tx_findNormalizedQuery:_findField.text];
    if (![query isEqualToString:_findField.text]) _findField.text = query;
    _findNeedle = query;
    _findDelayedSearchGeneration++;
    _findTotal = -1;
    _findSelected = -1;
    _findPendingDirection = 0;
    _findNoResultsGeneration++;
    _findCountLabel.text = @"";
    if (query.length >= kTXFindHistoryMinimumLength) [self tx_findAddToHistory:query];
    [_output startSearch:query];
}

// Typing in the field: Swipterm's pacer — a short query waits
// 0.5 s for more typing before searching (a 1-2 char search over
// the whole scrollback on every keystroke is the expensive
// case); 3+ chars search at once, and clearing the field clears
// the search at once.
- (void)tx_findFieldChanged:(UITextField *)field {
    NSString *query = [self tx_findNormalizedQuery:field.text];
    if ([query isEqualToString:_findNeedle]) return;
    _findDelayedSearchGeneration++;
    if (query.length == 0) {
        [self tx_findSubmit];
        return;
    }
    if (query.length < 3) {
        NSUInteger generation = _findDelayedSearchGeneration;
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || generation != strongSelf->_findDelayedSearchGeneration) return;
            if (!strongSelf->_findVisible) return;
            [strongSelf tx_findSubmit];
        });
        return;
    }
    [self tx_findSubmit];
}

- (void)tx_findNavigateNext {
    [self tx_findNavigateInDirection:1];
}

- (void)tx_findNavigatePrevious {
    [self tx_findNavigateInDirection:-1];
}

// Step through the matches. If the field changed since the last
// submit, search first and step once the total arrives; if the
// total has not arrived yet, the step waits the same way.
- (void)tx_findNavigateInDirection:(NSInteger)direction {
    if (!_findVisible) {
        [self tx_openFind];
        if (_findNeedle.length == 0) return;
    }
    NSString *query = [self tx_findNormalizedQuery:_findField.text];
    if (![query isEqualToString:_findNeedle]) {
        // Submit first (it clears any pending step), then queue
        // the step behind it: it fires once the total arrives.
        [self tx_findSubmit];
        _findPendingDirection = direction;
        return;
    }
    if (_findNeedle.length == 0) return;
    if (_findTotal > 0) {
        if (direction > 0) [_output navigateSearchNext];
        else [_output navigateSearchPrevious];
    } else if (_findTotal == -1) {
        _findPendingDirection = direction;
    }
    // Total 0: no matches, nothing to step to.
}

- (void)tx_findUpdateCountLabel {
    if (!_findVisible) return;
    if (_findTotal > 0) {
        if (_findSelected >= 0) {
            // Ghostty's selected index is 0-based; the bar
            // shows 1-based, Swipterm's FindStatus.
            _findCountLabel.text = [NSString stringWithFormat:@"%ld/%ld",
                (long)(_findSelected + 1), (long)_findTotal];
        } else {
            _findCountLabel.text = [NSString stringWithFormat:@"%ld", (long)_findTotal];
        }
        return;
    }
    if (_findTotal == 0) {
        // "No Results" after Swipterm's 0.4 s delay, so a slow
        // first count does not flash it while typing.
        _findNoResultsGeneration++;
        NSUInteger generation = _findNoResultsGeneration;
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || generation != strongSelf->_findNoResultsGeneration) return;
            if (!strongSelf->_findVisible || strongSelf->_findTotal != 0) return;
            strongSelf->_findCountLabel.text = @"No Results";
        });
        return;
    }
    _findCountLabel.text = @"";
}

// First line only, control characters stripped, 512 chars max —
// Swipterm's normalized().
- (NSString *)tx_findNormalizedQuery:(NSString *)text {
    if (!text) return @"";
    NSString *line = [[text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]] firstObject] ?: @"";
    NSCharacterSet *control = [NSCharacterSet controlCharacterSet];
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < line.length; i++) {
        unichar c = [line characterAtIndex:i];
        if (![control characterIsMember:c]) [out appendFormat:@"%C", c];
    }
    if (out.length > kTXFindMaximumQueryLength) return [out substringToIndex:kTXFindMaximumQueryLength];
    return [out copy];
}

- (NSArray<NSString *> *)tx_findHistory {
    NSArray *stored = [[NSUserDefaults standardUserDefaults] arrayForKey:kTXFindHistoryDefaultsKey];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (id item in stored) {
        if ([item isKindOfClass:[NSString class]] && ((NSString *)item).length > 0) [out addObject:item];
    }
    return [out copy];
}

- (void)tx_findAddToHistory:(NSString *)query {
    if (query.length < kTXFindHistoryMinimumLength) return;
    NSMutableArray<NSString *> *history = [[self tx_findHistory] mutableCopy];
    [history removeObject:query];
    [history insertObject:query atIndex:0];
    while (history.count > kTXFindHistoryCapacity) [history removeLastObject];
    [[NSUserDefaults standardUserDefaults] setObject:history forKey:kTXFindHistoryDefaultsKey];
}

- (UIMenu *)tx_findHistoryMenu {
    NSArray<NSString *> *history = [self tx_findHistory];
    NSMutableArray<UIMenuElement *> *elements = [NSMutableArray array];
    if (history.count == 0) {
        UIAction *none = [UIAction actionWithTitle:@"No Recent Searches" image:nil identifier:nil handler:^(__kindof UIAction *action) {
            (void)action;
        }];
        none.attributes = UIMenuElementAttributesDisabled;
        [elements addObject:none];
    } else {
        for (NSString *query in history) {
            __weak typeof(self) weakSelf = self;
            UIAction *action = [UIAction actionWithTitle:query image:nil identifier:nil handler:^(__kindof UIAction *action) {
                (void)action;
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                strongSelf->_findField.text = query;
                [strongSelf tx_findSubmit];
                strongSelf->_findHistoryButton.menu = [strongSelf tx_findHistoryMenu];
                [strongSelf->_findField becomeFirstResponder];
            }];
            [elements addObject:action];
        }
        __weak typeof(self) weakSelf = self;
        UIAction *clear = [UIAction actionWithTitle:@"Clear Recent Searches" image:[UIImage systemImageNamed:@"trash"] identifier:nil handler:^(__kindof UIAction *action) {
            (void)action;
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [[NSUserDefaults standardUserDefaults] removeObjectForKey:kTXFindHistoryDefaultsKey];
            strongSelf->_findHistoryButton.menu = [strongSelf tx_findHistoryMenu];
        }];
        clear.attributes = UIMenuElementAttributesDestructive;
        [elements addObject:clear];
    }
    return [UIMenu menuWithTitle:@"Recent Searches" children:elements];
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
    // Command-key app shortcuts (Swipterm's TerminalKeyboardShortcuts):
    // Cmd-T new window, Cmd-W close, Cmd-Shift-[ / ] prev/next, Cmd-1..9
    // select by index, Cmd-, settings, Cmd-F/E/G find in scrollback.
    // These run on a separate action from tx_hardwareKeyCommand:
    // so they never reach the guest — a Cmd key is not consumed by
    // the Ghostty surface, and sending one there would leak an app
    // command into the shell. Cmd-C/V/A are deliberately NOT here:
    // the hidden input field owns them (copy / paste / select all)
    // and the responder chain reaches it first.
    [commands addObject:[UIKeyCommand keyCommandWithInput:@"t"
                                             modifierFlags:UIKeyModifierCommand
                                                    action:@selector(tx_commandKeyCommand:)]];
    [commands addObject:[UIKeyCommand keyCommandWithInput:@"w"
                                             modifierFlags:UIKeyModifierCommand
                                                    action:@selector(tx_commandKeyCommand:)]];
    [commands addObject:[UIKeyCommand keyCommandWithInput:@"["
                                             modifierFlags:(UIKeyModifierCommand | UIKeyModifierShift)
                                                    action:@selector(tx_commandKeyCommand:)]];
    [commands addObject:[UIKeyCommand keyCommandWithInput:@"]"
                                             modifierFlags:(UIKeyModifierCommand | UIKeyModifierShift)
                                                    action:@selector(tx_commandKeyCommand:)]];
    [commands addObject:[UIKeyCommand keyCommandWithInput:@","
                                             modifierFlags:UIKeyModifierCommand
                                                    action:@selector(tx_commandKeyCommand:)]];
    // Find in scrollback: Cmd-F opens the bar, Cmd-E opens it
    // with the selection, Cmd-G next match, Cmd-Shift-G previous.
    // The "G" input is the shifted key, the way the Ctrl loop
    // above pairs uppercase letters with Shift.
    [commands addObject:[UIKeyCommand keyCommandWithInput:@"f"
                                             modifierFlags:UIKeyModifierCommand
                                                    action:@selector(tx_commandKeyCommand:)]];
    [commands addObject:[UIKeyCommand keyCommandWithInput:@"e"
                                             modifierFlags:UIKeyModifierCommand
                                                    action:@selector(tx_commandKeyCommand:)]];
    [commands addObject:[UIKeyCommand keyCommandWithInput:@"g"
                                             modifierFlags:UIKeyModifierCommand
                                                    action:@selector(tx_commandKeyCommand:)]];
    [commands addObject:[UIKeyCommand keyCommandWithInput:@"G"
                                             modifierFlags:(UIKeyModifierCommand | UIKeyModifierShift)
                                                    action:@selector(tx_commandKeyCommand:)]];
    for (unichar c = '1'; c <= '9'; c++) {
        NSString *digit = [NSString stringWithFormat:@"%C", c];
        [commands addObject:[UIKeyCommand keyCommandWithInput:digit
                                                 modifierFlags:UIKeyModifierCommand
                                                        action:@selector(tx_commandKeyCommand:)]];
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
    if ([input isEqualToString:UIKeyInputEscape] && _findVisible) {
        // Esc with the find bar open dismisses the bar; it never
        // reaches the guest. The field's own Esc does the same
        // while it is first responder; this is the path when it
        // is not.
        [self tx_closeFind];
        return;
    }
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

// Command-key app shortcuts (Swipterm's TerminalKeyboardShortcuts).
// These are app commands, not guest input: they never reach the
// terminal. Cmd-T opens a new window, Cmd-W closes the current one
// (the manager no-ops on the last), Cmd-Shift-[ / ] move to the
// previous / next window with wrap-around, Cmd-1..9 select a
// window by index, Cmd-, opens Settings, Cmd-F opens find,
// Cmd-E opens find with the selection, Cmd-G / Cmd-Shift-G step
// through the matches.
- (void)tx_commandKeyCommand:(UIKeyCommand *)command {
    NSString *input = command.input;
    UIKeyModifierFlags flags = command.modifierFlags;
    if ((flags & UIKeyModifierCommand) == 0) return;
    if ([input isEqualToString:@"f"]) {
        [self tx_openFind];
        return;
    }
    if ([input isEqualToString:@"e"]) {
        [self tx_openFindWithSelection];
        return;
    }
    if ([input isEqualToString:@"g"]) {
        [self tx_findNavigateNext];
        return;
    }
    if ([input isEqualToString:@"G"]) {
        [self tx_findNavigatePrevious];
        return;
    }
    if ([input isEqualToString:@"t"]) {
        [self onNewSession];
        return;
    }
    if ([input isEqualToString:@"w"]) {
        [_sessionManager closeSessionAtIndex:_sessionManager.currentIndex];
        return;
    }
    if ([input isEqualToString:@"["] && (flags & UIKeyModifierShift)) {
        [_sessionManager selectAdjacentSessionWithOffset:-1];
        return;
    }
    if ([input isEqualToString:@"]"] && (flags & UIKeyModifierShift)) {
        [_sessionManager selectAdjacentSessionWithOffset:1];
        return;
    }
    if ([input isEqualToString:@","]) {
        [self onOpenSettings];
        return;
    }
    if (input.length == 1) {
        unichar c = [input characterAtIndex:0];
        if (c >= '1' && c <= '9') {
            NSUInteger index = (NSUInteger)(c - '1');
            if (index < _sessionManager.sessions.count) {
                [_sessionManager switchToSessionAtIndex:index];
            }
        }
    }
}

// Esc on a hardware keyboard also arrives as a press: catch it
// here (UIKeyCommand covers it too, but a press that the command
// system does not deliver still has to reach the guest). Any other
// press goes to super, so the field and the system keep theirs.
- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    for (UIPress *press in presses) {
        if (press.key && press.key.keyCode == UIKeyboardHIDUsageKeyboardEscape) {
            if (_findVisible) {
                [self tx_closeFind];
                return;
            }
            [self sendGhosttyKey:GHOSTTY_KEY_ESCAPE];
            return;
        }
    }
    [super pressesBegan:presses withEvent:event];
}

// A hardware keyboard connected or disconnected: hide or show
// the on-screen key row. Swipterm hides its input accessory view
// the same way (GCKeyboard.coalesced != nil). The physical keys
// replace the row — Ctrl/Alt/Shift are real keys there, and the
// Cmd shortcuts in keyCommands cover new/close/switch — so the
// row is redundant while one is attached, and the grid extends to
// the bottom (the inset follows in viewDidLayoutSubviews). The
// toolbar's hidden state is the single source: viewDidLayoutSubviews
// reads it, so no separate inset bookkeeping is needed. Called on
// connect/disconnect and from viewDidAppear for a keyboard already
// attached at launch.
- (void)tx_hardwareKeyboardDidChange:(NSNotification *)note {
    (void)note;
    [self tx_updateKeyRowForHardwareKeyboard];
}

- (void)tx_updateKeyRowForHardwareKeyboard {
    if (!_toolbar) return;
    BOOL hardwareAttached = ([GCKeyboard coalescedKeyboard] != nil);
    if (_toolbar.hidden == hardwareAttached) return;
    _toolbar.hidden = hardwareAttached;
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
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
