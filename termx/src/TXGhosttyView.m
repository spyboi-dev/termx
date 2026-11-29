// TXGhosttyView implementation. See the header.
//
// The one Ghostty app per view: ghostty_init runs once per process
// (dispatch_once), the config is a default one, and the runtime
// callbacks bounce to the main queue. The surface is created on the
// first layout with real bounds, so Ghostty sizes its grid from the
// view; guest output before then is buffered and flushed once the
// surface is sized.
#import "TXGhosttyView.h"

#import <QuartzCore/QuartzCore.h>
#import <string.h>

#import "TXLog.h"
#import "TXTerminalTheme.h"
#import "TXTheme.h"

@interface TXGhosttyView () <UIGestureRecognizerDelegate>
- (void)tx_tick;
- (void)tx_requestFrame;
- (void)tx_updateSublayerFrames;
- (void)tx_setViewportColumns:(uint16_t)cols rows:(uint16_t)rows widthPx:(uint32_t)w heightPx:(uint32_t)h;
- (void)tx_completeClipboardRead:(void *)request;
- (void)tx_ringBell;
- (void)tx_themeDidChange:(NSNotification *)note;
- (void)tx_handlePinch:(UIPinchGestureRecognizer *)gesture;
- (void)tx_restorePinchScrollAnchor;
- (void)tx_handleScrollPan:(UIPanGestureRecognizer *)pan;
- (void)tx_startScrollMomentum:(CGFloat)velocityY;
- (void)tx_stopScrollMomentum;
- (void)tx_scrollMomentumTick:(CADisplayLink *)link;
- (void)tx_settleScrollToRow;
- (CGFloat)tx_cellHeightPx;
- (void)tx_sendMouseScrollRowsForDeltaPx:(CGFloat)dyPx atPoint:(CGPoint)point;
@end

// Weak proxy for the display link: a CADisplayLink retains its
// target, so targeting the view directly would be a retain cycle
// and dealloc (which frees the surface) would never run. The proxy
// holds the view weakly, so the link never keeps it alive.
@interface TXGhosttyTickProxy : NSObject
@property (nonatomic, weak) TXGhosttyView *view;
- (void)tick:(CADisplayLink *)link;
@end

@implementation TXGhosttyTickProxy
- (void)tick:(CADisplayLink *)link {
    (void)link;
    [self.view tx_tick];
}
@end

// Weak proxy for the scroll-momentum display link, same pattern
// as the tick proxy: the link must not keep the view alive.
@interface TXGhosttyMomentumProxy : NSObject
@property (nonatomic, weak) TXGhosttyView *view;
- (void)tick:(CADisplayLink *)link;
@end

@implementation TXGhosttyMomentumProxy
- (void)tick:(CADisplayLink *)link {
    [self.view tx_scrollMomentumTick:link];
}
@end

// --- Ghostty C callbacks (file-static). userdata is the view,
// unretained: the view outlives the surface, and every callback
// bounces to the main queue before touching it. ---

// Bytes the terminal wants to send to the guest (typed text, key
// sequences, paste). Ghostty calls this from its own threads.
static void TXGhosttyReceiveBuffer(void *userdata, const uint8_t *bytes, size_t len) {
    TXGhosttyView *view = (__bridge TXGhosttyView *)userdata;
    if (!view || !bytes || len == 0) return;
    NSData *data = [NSData dataWithBytes:bytes length:len];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (view.onOutput) view.onOutput(data);
    });
}

// The viewport Ghostty computed from the view size and font: the
// grid size the guest's programs lay out for.
static void TXGhosttyReceiveResize(void *userdata, uint16_t columns, uint16_t rows,
                                   uint32_t widthPx, uint32_t heightPx) {
    TXGhosttyView *view = (__bridge TXGhosttyView *)userdata;
    if (!view) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [view tx_setViewportColumns:columns rows:rows widthPx:widthPx heightPx:heightPx];
    });
}

// Ghostty has work (an event in its mailbox): tick the app on the
// main thread so it is drained. A wakeup can also mean a new frame
// is owed (output parsed, cursor blink), so the tick draws.
static void TXGhosttyWakeup(void *userdata) {
    TXGhosttyView *view = (__bridge TXGhosttyView *)userdata;
    if (!view) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [view tx_requestFrame];
        [view tx_tick];
    });
}

// Actions from the terminal (title, bell, ...). The callback gets
// no userdata, so the view is reached through the app's userdata,
// which is the runtime config's userdata (this view).
static bool TXGhosttyAction(ghostty_app_t app, ghostty_target_s target, ghostty_action_s action) {
    (void)target;
    if (action.tag != GHOSTTY_ACTION_RING_BELL) return false;
    TXGhosttyView *view = (__bridge TXGhosttyView *)ghostty_app_userdata(app);
    if (!view) return true;
    dispatch_async(dispatch_get_main_queue(), ^{
        [view tx_ringBell];
    });
    return true;
}

// Ghostty wants to read the clipboard (a paste keybinding, OSC 52
// read, ...). The read is async: return STARTED and complete it on
// the main thread from the pasteboard.
static ghostty_clipboard_read_result_e TXGhosttyReadClipboard(
    void *userdata, ghostty_clipboard_e clipboard, void *request,
    const char *const *mimeTypes, size_t mimeTypesLen, bool flag) {
    (void)clipboard; (void)mimeTypes; (void)mimeTypesLen; (void)flag;
    TXGhosttyView *view = (__bridge TXGhosttyView *)userdata;
    if (!view) return GHOSTTY_CLIPBOARD_READ_UNAVAILABLE;
    dispatch_async(dispatch_get_main_queue(), ^{
        [view tx_completeClipboardRead:request];
    });
    return GHOSTTY_CLIPBOARD_READ_STARTED;
}

// Ghostty wants confirmation before reading the clipboard (a
// permission prompt for OSC 52 / Kitty reads). A personal terminal
// does not prompt: auto-allow with the pasteboard contents, the
// same completion as a plain read.
static void TXGhosttyConfirmReadClipboard(
    void *userdata, const ghostty_clipboard_confirm_s *confirm,
    void *request, ghostty_clipboard_request_e kind) {
    (void)confirm; (void)kind;
    TXGhosttyView *view = (__bridge TXGhosttyView *)userdata;
    if (!view) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [view tx_completeClipboardRead:request];
    });
}

// Ghostty wants to write the clipboard (a copy). The contents
// buffer is only valid for this call, so the text is copied
// synchronously and the pasteboard is set on the main thread.
static void TXGhosttyWriteClipboard(
    void *userdata, ghostty_clipboard_e clipboard,
    const ghostty_clipboard_content_s *contents, size_t contentsLen, bool flag) {
    (void)userdata; (void)clipboard; (void)flag;
    if (!contents || contentsLen == 0) return;
    NSString *text = nil;
    for (size_t i = 0; i < contentsLen; i++) {
        const char *mime = contents[i].mime;
        if (mime && strcmp(mime, "text/plain") != 0) continue;
        if (!contents[i].data) continue;
        text = [[NSString alloc] initWithBytes:contents[i].data
                                         length:(NSUInteger)contents[i].len
                                       encoding:NSUTF8StringEncoding];
        if (text) break;
    }
    if (!text && contents[0].data) {
        text = [[NSString alloc] initWithBytes:contents[0].data
                                         length:(NSUInteger)contents[0].len
                                       encoding:NSUTF8StringEncoding];
    }
    if (!text) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [UIPasteboard generalPasteboard].string = text;
    });
}

@implementation TXGhosttyView {
    ghostty_app_t _app;
    ghostty_config_t _config;
    ghostty_surface_t _surface;
    CADisplayLink *_tickLink;
    TXGhosttyTickProxy *_tickProxy;
    NSMutableData *_pendingOutput;
    BOOL _surfaceReady;
    BOOL _focused;
    BOOL _needsFrame; // a frame is owed (wakeup, output, resize, focus)
    CGSize _lastSizePx;
    CGFloat _pinchLastScale; // pinch-zoom: scale at the last step taken
    CGFloat _pinchFontSize;  // pinch-zoom: font size tracked on this side
    // Scrollback scrolling: the pan's last translation (the delta
    // since is what moves the viewport), and the momentum link
    // with the flick velocity it decays, in pt/s.
    CGPoint _scrollLastTranslation;
    CADisplayLink *_scrollMomentumLink;
    TXGhosttyMomentumProxy *_scrollMomentumProxy;
    CGFloat _scrollMomentumVelocityY;
    UIPanGestureRecognizer *_scrollPan; // swipe to scroll the scrollback
    // Mouse-captured scrolling: the sub-row pixel remainder kept
    // between mouse_scroll calls (Ghostty drops the sub-row
    // leftover of each call), and the finger point the wheel
    // events report at.
    CGFloat _scrollMouseRemainderPx;
    CGPoint _scrollLastPoint;
    // The sidebar is open over the terminal: the tick link is
    // paused and the tick draws nothing until uncovered.
    BOOL _covered;
    // Pinch-zoom scroll anchor: the scrollback ratio
    // (row/max_row) at pinch start, restored after the font
    // change reflows the grid. _pinchActive is YES from Began
    // until Ended/Cancelled/Failed, so a resize that lands
    // mid-pinch does not restore early; _pinchRowsAtBegan /
    // _pinchColsAtBegan tell the restore whether the reflow has
    // landed yet, and _pinchEndedAt bounds a deferred restore to
    // the reflow that follows the pinch (2 s), so a later
    // unrelated resize never applies a stale anchor.
    double _pinchScrollAnchorRatio;
    BOOL _pinchScrollAnchorValid;
    BOOL _pinchActive;
    BOOL _pinchDidZoom;
    uint16_t _pinchRowsAtBegan;
    uint16_t _pinchColsAtBegan;
    CFAbsoluteTime _pinchEndedAt;
}

@synthesize viewportColumns = _viewportColumns;
@synthesize viewportRows = _viewportRows;

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    // The theme's background, not black: a Light theme would
    // otherwise flash black behind the Metal layer before the
    // first frame. Updated on theme change (tx_themeDidChange:).
    self.backgroundColor = TXTerminalThemeBackgroundColor();
    self.opaque = YES;
    // Focused while on screen: the controller clears it when the
    // terminal screen goes away.
    _focused = YES;
    _pendingOutput = [NSMutableData data];
    _lastSizePx = CGSizeZero;
    _pinchLastScale = 1.0;
    _pinchFontSize = TXTermFontSize();
    // A theme picked in Settings repaints this view's background
    // with it (reloadConfig posts the notification); removed in
    // dealloc.
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(tx_themeDidChange:)
                                                 name:TXTerminalThemeDidChangeNotification
                                               object:nil];
    [self tx_createApp];
    // Pinch to zoom the font, Termux's way: a plain two-finger
    // pinch, 2 pt per 0.9/1.1 threshold crossing. The exit pan is
    // one finger only, so it never sees the pinch.
    UIPinchGestureRecognizer *pinch = [[UIPinchGestureRecognizer alloc]
        initWithTarget:self action:@selector(tx_handlePinch:)];
    [self addGestureRecognizer:pinch];
    // Swipe to scroll the scrollback: a one-finger pan, the
    // reference's touch scrolling (libghostty-spm
    // UITerminalView+Scroll: a pan drives the engine viewport by
    // the pixel through the smooth-scroll API). One finger only,
    // so a two-finger pinch never also scrolls, and the tap to
    // focus the keyboard is untouched (a tap has no movement, so
    // the pan never begins for it). The exit drag recognises
    // simultaneously with this pan; the controller's onExitPan:
    // decides on velocity/direction at Ended.
    UIPanGestureRecognizer *scrollPan = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(tx_handleScrollPan:)];
    scrollPan.delegate = self;
    scrollPan.minimumNumberOfTouches = 1;
    scrollPan.maximumNumberOfTouches = 1;
    [self addGestureRecognizer:scrollPan];
    _scrollPan = scrollPan;
    return self;
}

- (void)tx_createApp {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        static char *argv[] = { "TermX", NULL };
        ghostty_init(1, argv);
    });
    _config = ghostty_config_new();
    if (!_config) {
        TXLogEngine(@"Ghostty: config creation failed");
        return;
    }
    // The color theme: the config file holds the selected theme's
    // color lines (background, foreground, cursor, selection),
    // written by TXTerminalThemeWriteConfig, which also keeps any
    // other lines the user added in Files and removes the stale
    // Caches copy so there is one live copy. The config lives in
    // Documents so it is visible in the Files app alongside the
    // guest data and logs. The C API has no config setter; the
    // reference wrapper writes a config file and loads it, so this
    // does the same, loaded before finalize. The default theme is
    // Black, pure black, not Ghostty's default One Dark (#282C34):
    // the view's own background (the theme color, set in init) is
    // hidden behind the Metal layer Ghostty renders into, so the
    // view colour alone never shows once the first frame lands.
    TXTerminalThemeWriteConfig();
    NSString *configPath = TXTerminalThemeConfigPath();
    ghostty_config_load_file(_config, [configPath UTF8String]);
    ghostty_config_finalize(_config);
    ghostty_runtime_config_s rt;
    memset(&rt, 0, sizeof(rt));
    rt.userdata = (__bridge void *)self;
    rt.supports_selection_clipboard = true;
    rt.wakeup_cb = TXGhosttyWakeup;
    rt.action_cb = TXGhosttyAction;
    rt.read_clipboard_cb = TXGhosttyReadClipboard;
    rt.confirm_read_clipboard_cb = TXGhosttyConfirmReadClipboard;
    rt.write_clipboard_cb = TXGhosttyWriteClipboard;
    rt.close_surface_cb = NULL;
    _app = ghostty_app_new(&rt, _config);
    if (!_app) {
        TXLogEngine(@"Ghostty: app creation failed");
        return;
    }
    // Tick the app on the display link while this view is in a
    // window (paused in didMoveToWindow when it leaves, so a
    // backgrounded terminal does not tick at 60 Hz).
    _tickProxy = [[TXGhosttyTickProxy alloc] init];
    _tickProxy.view = self;
    _tickLink = [CADisplayLink displayLinkWithTarget:_tickProxy selector:@selector(tick:)];
    [_tickLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    _tickLink.paused = YES;
}

- (void)tx_createSurface {
    if (!_app || _surface) return;
    ghostty_surface_config_s cfg = ghostty_surface_config_new();
    cfg.platform_tag = GHOSTTY_PLATFORM_IOS;
    cfg.platform.ios.uiview = (__bridge void *)self;
    cfg.userdata = (__bridge void *)self;
    cfg.backend = GHOSTTY_SURFACE_IO_BACKEND_HOST_MANAGED;
    cfg.receive_userdata = (__bridge void *)self;
    cfg.receive_buffer = TXGhosttyReceiveBuffer;
    cfg.receive_resize = TXGhosttyReceiveResize;
    cfg.scale_factor = (double)[UIScreen mainScreen].scale;
    cfg.font_size = (float)TXTermFontSize();
    cfg.context = GHOSTTY_SURFACE_CONTEXT_WINDOW;
    _surface = ghostty_surface_new(_app, &cfg);
    if (_surface) {
        ghostty_surface_set_focus(_surface, _focused);
        // Pixel-smooth scrolling (Patches/ghostty/0022): without
        // this opt-in a precision scroll moves the viewport a
        // whole row at a time, so content under the finger jumps.
        // With it the viewport moves by whole rows and the
        // remainder is a sub-row fraction the renderer draws, so
        // the pan below can move the viewport by the pixel.
        ghostty_surface_set_smooth_scroll(_surface, true);
        // A surface is born occluded and skips every draw until it
        // hears otherwise: stamp visibility now, so the first frame
        // draws. (didMoveToWindow re-stamps it on window changes.)
        ghostty_surface_set_occlusion(_surface, self.window != nil);
        _needsFrame = YES;
    } else {
        TXLogEngine(@"Ghostty: surface creation failed");
    }
}

// Push the view size (in physical pixels) into the surface. The
// resize callback reports the grid Ghostty computed from it. The
// grid fills the view to the bottom edge, so text can scroll
// behind the key row and show through its glass; the Metal layer
// is sized to the full view bounds (tx_updateSublayerFrames), so
// the grid and the layer agree and there is no theme-background
// strip below the grid.
- (void)tx_updateSize {
    if (!_surface) return;
    CGFloat scale = [UIScreen mainScreen].scale;
    CGSize size = self.bounds.size;
    uint32_t wPx = (uint32_t)lround(size.width * scale);
    CGFloat hPt = size.height;
    if (hPt < 20) hPt = 20; // never a zero or negative grid
    uint32_t hPx = (uint32_t)lround(hPt * scale);
    if (wPx == 0 || hPx == 0) return;
    if (_surfaceReady && _lastSizePx.width == wPx && _lastSizePx.height == hPx) return;
    _lastSizePx = CGSizeMake(wPx, hPx);
    ghostty_surface_set_content_scale(_surface, (double)scale, (double)scale);
    ghostty_surface_set_size(_surface, wPx, hPx);
    _needsFrame = YES;
    if (!_surfaceReady) {
        _surfaceReady = YES;
        [self tx_flushPendingOutput];
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGSize size = self.bounds.size;
    if (size.width <= 0 || size.height <= 0) return;
    if (!_surface) [self tx_createSurface];
    [self tx_updateSize];
    [self tx_updateSublayerFrames];
}

// Ghostty renders into a Metal layer it adds as a sublayer of this
// view, but it never sizes that layer: it is born 0x0, so the render
// size (read from the layer's bounds) is 0x0 and every draw renders
// into nothing — the blank terminal, even with refresh/draw called.
// The host must size the engine layer to the view's bounds, like
// libghostty-spm's updateSublayerFrames does. Sublayers owned by
// UIKit (a subview's layer, whose delegate is the UIView) are left
// alone.
- (void)tx_updateSublayerFrames {
    CGFloat scale = [UIScreen mainScreen].scale;
    self.layer.contentsScale = scale;
    self.layer.masksToBounds = YES;
    CGRect frame = self.bounds;
    for (CALayer *sublayer in self.layer.sublayers) {
        if ([sublayer.delegate isKindOfClass:[UIView class]]) continue;
        sublayer.frame = frame;
        sublayer.contentsScale = scale;
    }
    // The layer was 0x0 until now, so the surface size Ghostty
    // derived from it was 0x0: a frame is owed.
    _needsFrame = YES;
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    BOOL inWindow = (self.window != nil);
    _tickLink.paused = !inWindow || _covered;
    if (_surface) {
        ghostty_surface_set_focus(_surface, inWindow && _focused);
        ghostty_surface_set_occlusion(_surface, inWindow);
    }
    if (inWindow) {
        [self tx_updateSublayerFrames];
        _needsFrame = YES;
        [self tx_tick];
    }
}

- (void)tx_requestFrame {
    _needsFrame = YES;
}

- (void)tx_tick {
    if (!_app) return;
    ghostty_app_tick(_app);
    // Covered (sidebar open): the app still ticks so its mailbox
    // drains, but no frame is drawn — the Metal layer sits behind
    // the sidebar, so drawing it is wasted GPU. The owed frame
    // stays owed (_needsFrame is left set) and draws on uncover.
    if (_covered) return;
    // The app tick only drains the mailbox: it never presents a
    // frame. The host must ask the surface to render, or the grid
    // updates in memory and the view stays black — the blank
    // terminal bug. Draw only when a frame is owed (wakeup, output,
    // resize, focus), so an idle terminal costs no draws.
    if (_surface && _needsFrame) {
        _needsFrame = NO;
        ghostty_surface_refresh(_surface);
        ghostty_surface_draw(_surface);
    }
}

- (void)tx_setViewportColumns:(uint16_t)cols rows:(uint16_t)rows
                       widthPx:(uint32_t)w heightPx:(uint32_t)h {
    if (cols == _viewportColumns && rows == _viewportRows) return;
    _viewportColumns = cols;
    _viewportRows = rows;
    TXLogEngine(@"Ghostty viewport: %u cols x %u rows (%u x %u px)",
                (unsigned)cols, (unsigned)rows, (unsigned)w, (unsigned)h);
    // The grid reflowed: if a pinch ended while its font change
    // was still in flight, this is the settle signal — restore
    // the scroll anchor the pinch recorded (the helper no-ops
    // while a pinch is still active).
    if (_pinchScrollAnchorValid && !_pinchActive) [self tx_restorePinchScrollAnchor];
}

- (void)tx_flushPendingOutput {
    if (!_surface || !_pendingOutput.length) return;
    NSData *data = [_pendingOutput copy];
    [_pendingOutput setLength:0];
    // Replay, not live: everything buffered here arrived before
    // the surface was sized, so it is history. Answering its
    // queries live would send a second set of CPR/DA replies to
    // a guest whose programs have moved on, and they land in the
    // shell as typed input.
    ghostty_surface_write_buffer_replay(_surface, (const uint8_t *)data.bytes, (uintptr_t)data.length);
    _needsFrame = YES;
}

- (void)tx_completeClipboardRead:(void *)request {
    if (!_surface) return;
    NSString *text = [UIPasteboard generalPasteboard].string ?: @"";
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    ghostty_clipboard_content_s content;
    memset(&content, 0, sizeof(content));
    content.mime = "text/plain";
    content.data = (const char *)data.bytes;
    content.len = (size_t)data.length;
    ghostty_clipboard_complete_s complete;
    memset(&complete, 0, sizeof(complete));
    complete.contents = &content;
    complete.contents_len = 1;
    complete.available = NULL;
    complete.available_len = 0;
    complete.confirmed = true;
    complete.remember = false;
    ghostty_surface_complete_clipboard_request(_surface, &complete, request);
}

- (void)tx_ringBell {
    if (self.onBell) self.onBell();
}

// A theme was picked in Settings: repaint this view's
// background with it, so the next first-frame gap (or a resize
// before Ghostty redraws) shows the theme, not black.
- (void)tx_themeDidChange:(NSNotification *)note {
    (void)note;
    self.backgroundColor = TXTerminalThemeBackgroundColor();
}

#pragma mark - Public API

- (void)feedGuestOutput:(NSData *)data {
    if (!data.length) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self feedGuestOutput:data]; });
        return;
    }
    if (!_surface || !_surfaceReady) {
        // Buffer until the surface is created and sized; cap it so
        // a long boot log fed before the first layout cannot grow
        // it without bound (keep the most recent 256 KiB).
        [_pendingOutput appendData:data];
        const NSUInteger cap = 256 * 1024;
        if (_pendingOutput.length > cap) {
            [_pendingOutput replaceBytesInRange:NSMakeRange(0, _pendingOutput.length - cap)
                                      withBytes:NULL length:0];
        }
        return;
    }
    ghostty_surface_write_buffer(_surface, (const uint8_t *)data.bytes, (uintptr_t)data.length);
    _needsFrame = YES;
}

// History into the terminal: same buffering as feedGuestOutput,
// but parsed with write_buffer_replay, so the replies the bytes
// would trigger (CPR/DA/OSC queries, title reports) are dropped
// instead of reaching the guest as a second answer.
- (void)feedGuestOutputReplay:(NSData *)data {
    if (!data.length) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self feedGuestOutputReplay:data]; });
        return;
    }
    if (!_surface || !_surfaceReady) {
        [_pendingOutput appendData:data];
        const NSUInteger cap = 256 * 1024;
        if (_pendingOutput.length > cap) {
            [_pendingOutput replaceBytesInRange:NSMakeRange(0, _pendingOutput.length - cap)
                                      withBytes:NULL length:0];
        }
        return;
    }
    ghostty_surface_write_buffer_replay(_surface, (const uint8_t *)data.bytes, (uintptr_t)data.length);
    _needsFrame = YES;
}

- (void)sendText:(NSString *)text {
    if (!text.length) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self sendText:text]; });
        return;
    }
    if (!_surface) return;
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (!data.length) return;
    ghostty_surface_text(_surface, (const char *)data.bytes, (uintptr_t)data.length);
}

// Typed text on the key path, like libghostty-spm's sendTypedText:
// a key event with keycode 0xFFFF (outside the keycode table, so
// Ghostty resolves it to unidentified) and the text, so the
// encoder writes the characters as keystrokes. Text with newlines
// goes to the text path instead: a shell must not read those lines
// as Return presses.
- (void)sendTypedText:(NSString *)text mods:(ghostty_input_mods_e)mods {
    if (!text.length) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self sendTypedText:text mods:mods]; });
        return;
    }
    if (!_surface) return;
    if ([text rangeOfCharacterFromSet:[NSCharacterSet newlineCharacterSet]].location != NSNotFound) {
        [self sendText:text];
        return;
    }
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (!data.length) return;
    // First Unicode scalar, for the kitty encoder (which keys its
    // event off unshifted_codepoint). Surrogate pairs combine.
    uint32_t codepoint = 0;
    unichar c0 = [text characterAtIndex:0];
    if (c0 >= 0xD800 && c0 <= 0xDBFF && text.length > 1) {
        unichar c1 = [text characterAtIndex:1];
        if (c1 >= 0xDC00 && c1 <= 0xDFFF) {
            codepoint = 0x10000 + ((uint32_t)(c0 - 0xD800) << 10) + (uint32_t)(c1 - 0xDC00);
        } else {
            codepoint = c0;
        }
    } else {
        codepoint = c0;
    }
    ghostty_input_key_s k;
    memset(&k, 0, sizeof(k));
    k.action = GHOSTTY_ACTION_PRESS;
    k.mods = mods;
    k.consumed_mods = 0;
    k.keycode = 0xFFFF;
    k.text = (const char *)data.bytes;
    k.unshifted_codepoint = codepoint;
    k.composing = false;
    ghostty_surface_key(_surface, k);
}

// Ghostty's key event takes the platform-native keycode, and
// libghostty's lookup uses macOS AppKit keycodes on iOS too, so a
// Ghostty key enum must be translated to the AppKit keycode for
// the same physical key — the way the reference wrapper does it
// (TerminalHardwareKeyRouter.appKitKeyCode). Sending the enum
// value itself as the keycode is wrong: BACKSPACE (53) lands on
// AppKit Escape (0x35), ENTER (58) on AppKit Alt, and both
// silently do nothing. This is the reference's appKitMap
// (the mac column of libghostty's src/input/keycodes.zig),
// inverted. Keys with no AppKit equivalent (Help, Fn,
// NumpadClear, IntlBackslash, IntlYen, IntlRo, media and
// clipboard keys) get the sentinel 0x10000 — outside the 8-bit
// AppKit range, where plain 0 would collide with AppKit A — and
// are not sent at all.
static uint32_t TXAppKitKeyCodeForGhosttyKey(ghostty_input_key_e key) {
    switch (key) {
        case GHOSTTY_KEY_A: return 0x00;
        case GHOSTTY_KEY_S: return 0x01;
        case GHOSTTY_KEY_D: return 0x02;
        case GHOSTTY_KEY_F: return 0x03;
        case GHOSTTY_KEY_H: return 0x04;
        case GHOSTTY_KEY_G: return 0x05;
        case GHOSTTY_KEY_Z: return 0x06;
        case GHOSTTY_KEY_X: return 0x07;
        case GHOSTTY_KEY_C: return 0x08;
        case GHOSTTY_KEY_V: return 0x09;
        case GHOSTTY_KEY_B: return 0x0B;
        case GHOSTTY_KEY_Q: return 0x0C;
        case GHOSTTY_KEY_W: return 0x0D;
        case GHOSTTY_KEY_E: return 0x0E;
        case GHOSTTY_KEY_R: return 0x0F;
        case GHOSTTY_KEY_Y: return 0x10;
        case GHOSTTY_KEY_T: return 0x11;
        case GHOSTTY_KEY_DIGIT_1: return 0x12;
        case GHOSTTY_KEY_DIGIT_2: return 0x13;
        case GHOSTTY_KEY_DIGIT_3: return 0x14;
        case GHOSTTY_KEY_DIGIT_4: return 0x15;
        case GHOSTTY_KEY_DIGIT_6: return 0x16;
        case GHOSTTY_KEY_DIGIT_5: return 0x17;
        case GHOSTTY_KEY_EQUAL: return 0x18;
        case GHOSTTY_KEY_DIGIT_9: return 0x19;
        case GHOSTTY_KEY_DIGIT_7: return 0x1A;
        case GHOSTTY_KEY_MINUS: return 0x1B;
        case GHOSTTY_KEY_DIGIT_8: return 0x1C;
        case GHOSTTY_KEY_DIGIT_0: return 0x1D;
        case GHOSTTY_KEY_BRACKET_RIGHT: return 0x1E;
        case GHOSTTY_KEY_O: return 0x1F;
        case GHOSTTY_KEY_U: return 0x20;
        case GHOSTTY_KEY_BRACKET_LEFT: return 0x21;
        case GHOSTTY_KEY_I: return 0x22;
        case GHOSTTY_KEY_P: return 0x23;
        case GHOSTTY_KEY_ENTER: return 0x24;
        case GHOSTTY_KEY_L: return 0x25;
        case GHOSTTY_KEY_J: return 0x26;
        case GHOSTTY_KEY_QUOTE: return 0x27;
        case GHOSTTY_KEY_K: return 0x28;
        case GHOSTTY_KEY_SEMICOLON: return 0x29;
        case GHOSTTY_KEY_BACKSLASH: return 0x2A;
        case GHOSTTY_KEY_COMMA: return 0x2B;
        case GHOSTTY_KEY_SLASH: return 0x2C;
        case GHOSTTY_KEY_N: return 0x2D;
        case GHOSTTY_KEY_M: return 0x2E;
        case GHOSTTY_KEY_PERIOD: return 0x2F;
        case GHOSTTY_KEY_TAB: return 0x30;
        case GHOSTTY_KEY_SPACE: return 0x31;
        case GHOSTTY_KEY_BACKQUOTE: return 0x32;
        case GHOSTTY_KEY_BACKSPACE: return 0x33;
        case GHOSTTY_KEY_ESCAPE: return 0x35;
        case GHOSTTY_KEY_META_RIGHT: return 0x36;
        case GHOSTTY_KEY_META_LEFT: return 0x37;
        case GHOSTTY_KEY_SHIFT_LEFT: return 0x38;
        case GHOSTTY_KEY_CAPS_LOCK: return 0x39;
        case GHOSTTY_KEY_ALT_LEFT: return 0x3A;
        case GHOSTTY_KEY_CONTROL_LEFT: return 0x3B;
        case GHOSTTY_KEY_SHIFT_RIGHT: return 0x3C;
        case GHOSTTY_KEY_ALT_RIGHT: return 0x3D;
        case GHOSTTY_KEY_CONTROL_RIGHT: return 0x3E;
        case GHOSTTY_KEY_F17: return 0x40;
        case GHOSTTY_KEY_NUMPAD_DECIMAL: return 0x41;
        case GHOSTTY_KEY_NUMPAD_MULTIPLY: return 0x43;
        case GHOSTTY_KEY_NUMPAD_ADD: return 0x45;
        case GHOSTTY_KEY_NUM_LOCK: return 0x47;
        case GHOSTTY_KEY_AUDIO_VOLUME_UP: return 0x48;
        case GHOSTTY_KEY_AUDIO_VOLUME_DOWN: return 0x49;
        case GHOSTTY_KEY_AUDIO_VOLUME_MUTE: return 0x4A;
        case GHOSTTY_KEY_NUMPAD_DIVIDE: return 0x4B;
        case GHOSTTY_KEY_NUMPAD_ENTER: return 0x4C;
        case GHOSTTY_KEY_NUMPAD_SUBTRACT: return 0x4E;
        case GHOSTTY_KEY_F18: return 0x4F;
        case GHOSTTY_KEY_F19: return 0x50;
        case GHOSTTY_KEY_NUMPAD_EQUAL: return 0x51;
        case GHOSTTY_KEY_NUMPAD_0: return 0x52;
        case GHOSTTY_KEY_NUMPAD_1: return 0x53;
        case GHOSTTY_KEY_NUMPAD_2: return 0x54;
        case GHOSTTY_KEY_NUMPAD_3: return 0x55;
        case GHOSTTY_KEY_NUMPAD_4: return 0x56;
        case GHOSTTY_KEY_NUMPAD_5: return 0x57;
        case GHOSTTY_KEY_NUMPAD_6: return 0x58;
        case GHOSTTY_KEY_NUMPAD_7: return 0x59;
        case GHOSTTY_KEY_F20: return 0x5A;
        case GHOSTTY_KEY_NUMPAD_8: return 0x5B;
        case GHOSTTY_KEY_NUMPAD_9: return 0x5C;
        case GHOSTTY_KEY_F5: return 0x60;
        case GHOSTTY_KEY_F6: return 0x61;
        case GHOSTTY_KEY_F7: return 0x62;
        case GHOSTTY_KEY_F3: return 0x63;
        case GHOSTTY_KEY_F8: return 0x64;
        case GHOSTTY_KEY_F9: return 0x65;
        case GHOSTTY_KEY_F11: return 0x67;
        case GHOSTTY_KEY_F13: return 0x69;
        case GHOSTTY_KEY_F16: return 0x6A;
        case GHOSTTY_KEY_F14: return 0x6B;
        case GHOSTTY_KEY_F10: return 0x6D;
        case GHOSTTY_KEY_CONTEXT_MENU: return 0x6E;
        case GHOSTTY_KEY_F12: return 0x6F;
        case GHOSTTY_KEY_F15: return 0x71;
        case GHOSTTY_KEY_INSERT: return 0x72;
        case GHOSTTY_KEY_HOME: return 0x73;
        case GHOSTTY_KEY_PAGE_UP: return 0x74;
        case GHOSTTY_KEY_DELETE: return 0x75;
        case GHOSTTY_KEY_F4: return 0x76;
        case GHOSTTY_KEY_END: return 0x77;
        case GHOSTTY_KEY_F2: return 0x78;
        case GHOSTTY_KEY_PAGE_DOWN: return 0x79;
        case GHOSTTY_KEY_F1: return 0x7A;
        case GHOSTTY_KEY_ARROW_LEFT: return 0x7B;
        case GHOSTTY_KEY_ARROW_RIGHT: return 0x7C;
        case GHOSTTY_KEY_ARROW_DOWN: return 0x7D;
        case GHOSTTY_KEY_ARROW_UP: return 0x7E;
        default: return 0x10000;
    }
}

// The codepoint the key types with no modifier at all, on a US
// layout — what the kitty encoder reports, and what the legacy
// encoder derives Ctrl bytes from (the reference's
// TerminalKeyPress.unshiftedCodepoint). Zero for a key that types
// nothing. A..Z and the digits are consecutive in the Ghostty
// enum, like the Ctrl+letter code in the controller already
// assumes; punctuation is by name.
static uint32_t TXUnshiftedCodepointForGhosttyKey(ghostty_input_key_e key) {
    if (key >= GHOSTTY_KEY_A && key <= GHOSTTY_KEY_Z)
        return (uint32_t)('a' + (key - GHOSTTY_KEY_A));
    if (key >= GHOSTTY_KEY_DIGIT_0 && key <= GHOSTTY_KEY_DIGIT_9)
        return (uint32_t)('0' + (key - GHOSTTY_KEY_DIGIT_0));
    switch (key) {
        case GHOSTTY_KEY_MINUS: return '-';
        case GHOSTTY_KEY_EQUAL: return '=';
        case GHOSTTY_KEY_BRACKET_LEFT: return '[';
        case GHOSTTY_KEY_BRACKET_RIGHT: return ']';
        case GHOSTTY_KEY_BACKSLASH: return '\\';
        case GHOSTTY_KEY_SEMICOLON: return ';';
        case GHOSTTY_KEY_QUOTE: return '\'';
        case GHOSTTY_KEY_COMMA: return ',';
        case GHOSTTY_KEY_PERIOD: return '.';
        case GHOSTTY_KEY_SLASH: return '/';
        case GHOSTTY_KEY_BACKQUOTE: return '`';
        case GHOSTTY_KEY_SPACE: return ' ';
        default: return 0;
    }
}

- (void)sendKey:(ghostty_input_key_e)key mods:(ghostty_input_mods_e)mods {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self sendKey:key mods:mods]; });
        return;
    }
    if (!_surface) return;
    // No AppKit keycode for this key: libghostty would resolve it
    // to unidentified, so do not send it at all (the reference's
    // hasPlatformKeycode guard).
    uint32_t keycode = TXAppKitKeyCodeForGhosttyKey(key);
    if (keycode == 0x10000) return;
    ghostty_input_key_s k;
    memset(&k, 0, sizeof(k));
    k.mods = mods;
    k.consumed_mods = 0;
    k.keycode = keycode;
    k.text = NULL;
    k.unshifted_codepoint = TXUnshiftedCodepointForGhosttyKey(key);
    k.composing = false;
    // Press then release, like the reference: the release follows
    // so a program on the kitty keyboard protocol never sees a key
    // held down; in the legacy encoding a release encodes nothing.
    k.action = GHOSTTY_ACTION_PRESS;
    ghostty_surface_key(_surface, k);
    k.action = GHOSTTY_ACTION_RELEASE;
    ghostty_surface_key(_surface, k);
}

// Pinch to zoom the font size, Termux's way (TerminalView.onScale):
// the recognizer's scale is accumulated, and past a 0.9/1.1
// threshold the font steps 2 pt, so a slow pinch still moves and a
// fast one steps more than once. Each step goes through Ghostty's
// increase/decrease_font_size binding action; Ghostty re-lays out
// the grid and reflows the displayed content to the new width, so
// it stays inside the edges instead of running past them. The size
// is tracked on this side (the C API cannot report it) and
// persisted, so a new surface starts at the zoomed size. Clamped
// to Termux's range. A pinch stops any flick momentum and records
// the scrollback anchor at Began, so a zoom does not fight a
// fling and the scroll position survives the reflow (restored in
// Ended and on the resize that follows).
- (void)tx_handlePinch:(UIPinchGestureRecognizer *)gesture {
    if (!_surface) return;
    switch (gesture.state) {
        case UIGestureRecognizerStateBegan:
            // A flick must not keep scrolling under the pinch.
            [self tx_stopScrollMomentum];
            // Record the scroll anchor before the font moves: the
            // scrollback ratio, which survives the row count
            // changing with the font (a row number would not).
            // Restored in Ended and on the reflow that follows
            // (tx_setViewportColumns), via
            // tx_restorePinchScrollAnchor.
            _pinchActive = YES;
            _pinchDidZoom = NO;
            _pinchRowsAtBegan = _viewportRows;
            _pinchColsAtBegan = _viewportColumns;
            _pinchEndedAt = 0;
            _pinchScrollAnchorValid = NO;
            {
                ghostty_surface_smooth_scroll_s state;
                memset(&state, 0, sizeof(state));
                ghostty_surface_smooth_scroll(_surface, &state);
                if (state.available && state.max_row > 0) {
                    _pinchScrollAnchorRatio = (double)state.row / (double)state.max_row;
                    _pinchScrollAnchorValid = YES;
                }
            }
            _pinchLastScale = gesture.scale;
            _pinchFontSize = TXTermFontSize();
            break;
        case UIGestureRecognizerStateChanged: {
            // One threshold crossing per step; a fast pinch can
            // cross several in one move, so loop until the ratio
            // is back inside the band.
            while (YES) {
                CGFloat ratio = gesture.scale / _pinchLastScale;
                BOOL growing = ratio >= TXConfigPinchZoomInThreshold;
                BOOL shrinking = ratio <= TXConfigPinchZoomOutThreshold;
                if (!growing && !shrinking) break;
                CGFloat next = _pinchFontSize + (growing ? TXConfigPinchZoomStepPt : -TXConfigPinchZoomStepPt);
                if (next < TXConfigTermFontSizeMin || next > TXConfigTermFontSizeMax) break;
                const char *action = growing ? "increase_font_size:2" : "decrease_font_size:2";
                if (!ghostty_surface_binding_action(_surface, action, strlen(action))) break;
                _pinchFontSize = next;
                TXSetTermFontSize(_pinchFontSize);
                _pinchDidZoom = YES;
                _pinchLastScale *= growing ? TXConfigPinchZoomInThreshold : TXConfigPinchZoomOutThreshold;
            }
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed:
            _pinchLastScale = 1.0;
            _pinchActive = NO;
            _pinchEndedAt = CFAbsoluteTimeGetCurrent();
            // The font change settles on the reflow: restore the
            // anchor now if the grid already moved, or leave it
            // pending for the resize callback (the helper defers
            // while the grid still matches the pinch start).
            if (_pinchDidZoom && _pinchScrollAnchorValid) [self tx_restorePinchScrollAnchor];
            break;
        default:
            break;
    }
}

// Restore the scroll anchor recorded at pinch start, now that
// the font change has reflowed the grid. row grows toward the
// bottom (isScrolledToBottom: row >= max_row at the prompt), and
// positive smooth_scroll_by moves toward the scrollback, so the
// pixel delta is (currentRow - targetRow) * cellHeight. A
// no-op (and the anchor is dropped) when there is no scrollback
// to restore. Defers — leaving the anchor pending for the next
// resize callback — while the grid still matches the pinch
// start, i.e. the reflow has not landed yet. A pending anchor
// older than the reflow window (2 s after the pinch ended) is
// dropped instead of applied to an unrelated resize.
- (void)tx_restorePinchScrollAnchor {
    if (!_pinchScrollAnchorValid || !_surface) return;
    if (_pinchEndedAt != 0 && CFAbsoluteTimeGetCurrent() - _pinchEndedAt > 2.0) {
        _pinchScrollAnchorValid = NO;
        return;
    }
    ghostty_surface_smooth_scroll_s state;
    memset(&state, 0, sizeof(state));
    ghostty_surface_smooth_scroll(_surface, &state);
    if (!state.available || state.cell_height == 0 || state.max_row == 0) {
        _pinchScrollAnchorValid = NO;
        return;
    }
    if (_viewportRows == _pinchRowsAtBegan && _viewportColumns == _pinchColsAtBegan) {
        // The reflow has not landed yet: keep the anchor pending
        // for the next resize callback.
        return;
    }
    uint64_t targetRow = (uint64_t)(_pinchScrollAnchorRatio * (double)state.max_row + 0.5);
    if (targetRow > state.max_row) targetRow = state.max_row;
    int64_t deltaRows = (int64_t)state.row - (int64_t)targetRow;
    _pinchScrollAnchorValid = NO;
    if (deltaRows != 0) {
        ghostty_surface_smooth_scroll_by(_surface, (double)deltaRows * (double)state.cell_height);
        _needsFrame = YES;
    }
    [self tx_settleScrollToRow];
}

// Swipe to scroll the scrollback, the reference's touch
// scrolling (libghostty-spm UITerminalView+Scroll, adapted to
// this view's own display link): the pan's translation drives
// the engine viewport by the pixel through
// ghostty_surface_smooth_scroll_by_tracked, so the content
// follows the finger 1:1 instead of jumping a row at a time.
// Drag down pulls the content down (older output comes in from
// the top): toward the scrollback, which is positive for the
// smooth-scroll API. Drag up is the reverse, back toward the
// prompt. A flick keeps going on momentum after the finger
// lifts; a slow drag settles to the nearest row when it ends.
// Typing is untouched: this is a pan on the terminal view, the
// keyboard is owned by the hidden input field, and the pinch
// (two fingers) never also scrolls.
// While a guest app captures the mouse (a full-screen app with
// mouse reporting on), the scrollback is the app's, not the
// terminal's: the same pan and flick go to the guest as wheel
// rows through ghostty_surface_mouse_scroll instead (see
// tx_sendMouseScrollRowsForDeltaPx), and nothing smooth-scrolls
// or settles — the smooth-scroll viewport does not move.
- (void)tx_handleScrollPan:(UIPanGestureRecognizer *)pan {
    if (!_surface) return;
    switch (pan.state) {
        case UIGestureRecognizerStateBegan:
            [self tx_stopScrollMomentum];
            _scrollLastTranslation = CGPointZero;
            _scrollMouseRemainderPx = 0;
            _scrollLastPoint = [pan locationInView:self];
            break;
        case UIGestureRecognizerStateChanged: {
            CGPoint translation = [pan translationInView:self];
            CGFloat dy = translation.y - _scrollLastTranslation.y;
            _scrollLastTranslation = translation;
            _scrollLastPoint = [pan locationInView:self];
            if (dy != 0) {
                CGFloat scale = [UIScreen mainScreen].scale;
                if ([self isMouseCaptured]) {
                    [self tx_sendMouseScrollRowsForDeltaPx:dy * scale atPoint:_scrollLastPoint];
                } else {
                    ghostty_surface_smooth_scroll_by_tracked(_surface, (double)(dy * scale));
                    _needsFrame = YES;
                }
            }
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled: {
            CGPoint velocity = [pan velocityInView:self];
            _scrollLastPoint = [pan locationInView:self];
            // A flick keeps scrolling with momentum (the
            // reference's TerminalMomentumScroll: 0.92 decay per
            // 1/60 s, stop below 50 pt/s). A slow drag just
            // settles to the nearest row — unless the mouse is
            // captured, where there is no smooth-scroll fraction
            // to settle and the rows already went to the guest.
            if (fabs(velocity.y) >= 100) {
                [self tx_startScrollMomentum:velocity.y];
            } else if (![self isMouseCaptured]) {
                [self tx_settleScrollToRow];
            }
            break;
        }
        default:
            break;
    }
}

// The cell height in physical pixels: the smooth-scroll state's,
// or, when that state is unavailable (a full-screen app with
// mouse reporting lives on the alternate screen), the viewport
// height over its row count. 0 when there is no grid yet.
- (CGFloat)tx_cellHeightPx {
    if (!_surface) return 0;
    ghostty_surface_smooth_scroll_s state;
    memset(&state, 0, sizeof(state));
    ghostty_surface_smooth_scroll(_surface, &state);
    if (state.available && state.cell_height > 0) return (CGFloat)state.cell_height;
    CGFloat scale = [UIScreen mainScreen].scale;
    if (_viewportRows > 0) {
        return (CGFloat)((self.bounds.size.height * scale) / (CGFloat)_viewportRows);
    }
    return 0;
}

// Send a pan or momentum delta to a mouse-capturing guest as
// wheel rows through ghostty_surface_mouse_scroll
// (ghostty.h: the (x, y) deltas with a scroll-mods value; 0 is a
// discrete, non-precision scroll). The pixel delta is accumulated
// until it makes whole rows — Ghostty drops the sub-row leftover
// of every mouse_scroll call, so fractional rows would scroll
// nothing — and the remainder is kept for the next call, so slow
// drags still move a row at a time. Positive rows are a finger
// drag down (older content in from the top), the same direction
// as the smooth-scroll path's positive delta: Ghostty encodes it
// as scroll-up wheel events to the guest (or cursor keys on the
// alternate-scroll path when the app does not capture the mouse).
// The mouse position is the finger's current point, so the guest
// knows where the wheel is.
- (void)tx_sendMouseScrollRowsForDeltaPx:(CGFloat)dyPx atPoint:(CGPoint)point {
    if (!_surface) return;
    _scrollMouseRemainderPx += dyPx;
    CGFloat cellHeight = [self tx_cellHeightPx];
    if (cellHeight <= 0) {
        _scrollMouseRemainderPx = 0;
        return;
    }
    double rows = (double)(_scrollMouseRemainderPx / cellHeight);
    long wholeRows = (long)rows; // truncates toward zero; sign kept
    if (wholeRows == 0) return;
    _scrollMouseRemainderPx -= (CGFloat)wholeRows * cellHeight;
    ghostty_surface_mouse_pos(_surface, (double)point.x, (double)point.y, (ghostty_input_mods_e)0);
    ghostty_surface_mouse_scroll(_surface, 0, (double)wholeRows, (ghostty_input_scroll_mods_t)0);
}

- (void)tx_startScrollMomentum:(CGFloat)velocityY {
    [self tx_stopScrollMomentum];
    _scrollMomentumVelocityY = velocityY;
    _scrollMomentumProxy = [[TXGhosttyMomentumProxy alloc] init];
    _scrollMomentumProxy.view = self;
    _scrollMomentumLink = [CADisplayLink displayLinkWithTarget:_scrollMomentumProxy
                                                        selector:@selector(tick:)];
    [_scrollMomentumLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

- (void)tx_stopScrollMomentum {
    [_scrollMomentumLink invalidate];
    _scrollMomentumLink = nil;
    _scrollMomentumProxy = nil;
}

// Stop a flick's scroll momentum. The controller calls this from
// onLongPressTerminal: so a fling does not keep scrolling under
// a long press (the pinch and the scroll pan stop it themselves).
- (void)stopScrollMomentum {
    [self tx_stopScrollMomentum];
}

// One momentum frame: decay the velocity, move the viewport by
// what is left. The decay is per 1/60 s of wall time (0.92),
// scaled by the frame duration so a 120 Hz display does not
// decay twice as fast as a 60 Hz one.
- (void)tx_scrollMomentumTick:(CADisplayLink *)link {
    if (!_surface) {
        [self tx_stopScrollMomentum];
        return;
    }
    CGFloat dt = (CGFloat)link.duration;
    if (dt <= 0) dt = 1.0 / 60.0;
    _scrollMomentumVelocityY *= pow(0.92, dt * 60.0);
    if (fabs(_scrollMomentumVelocityY) < 50) {
        [self tx_stopScrollMomentum];
        // Settle only the smooth-scroll path: a captured mouse
        // has no smooth-scroll fraction to settle.
        if (![self isMouseCaptured]) [self tx_settleScrollToRow];
        return;
    }
    CGFloat scale = [UIScreen mainScreen].scale;
    CGFloat dyPt = _scrollMomentumVelocityY * dt;
    if ([self isMouseCaptured]) {
        [self tx_sendMouseScrollRowsForDeltaPx:dyPt * scale atPoint:_scrollLastPoint];
    } else {
        ghostty_surface_smooth_scroll_by_tracked(_surface, (double)(dyPt * scale));
        _needsFrame = YES;
    }
}

// Bring the viewport back to a whole row once a scroll stops:
// the smooth-scroll fraction is a sub-row offset, and leaving
// it means the text rests half a row off. The reference's
// TerminalSmoothScrollPosition.pixelsToNearestRow: within half
// a row, snap back to the current row; past half, snap forward
// to the next. Positive is toward the scrollback.
- (void)tx_settleScrollToRow {
    if (!_surface) return;
    ghostty_surface_smooth_scroll_s state;
    memset(&state, 0, sizeof(state));
    ghostty_surface_smooth_scroll(_surface, &state);
    if (!state.available || state.cell_height == 0 || state.fraction == 0) return;
    double settlePx = (state.fraction * 2 <= (double)state.cell_height)
        ? state.fraction
        : (state.fraction - (double)state.cell_height);
    if (settlePx != 0) {
        ghostty_surface_smooth_scroll_by(_surface, settlePx);
        _needsFrame = YES;
    }
}

- (BOOL)isScrolledToBottom {
    if (!_surface) return YES; // no surface yet: the exit drag works
    ghostty_surface_smooth_scroll_s state;
    memset(&state, 0, sizeof(state));
    ghostty_surface_smooth_scroll(_surface, &state);
    // No scrollback (or a full-screen app with mouse reporting,
    // where the scroll belongs to the app): at the bottom.
    if (!state.available) return YES;
    // At the bottom the engine forces the fraction to zero, so
    // the row alone is the check.
    return state.row >= state.max_row;
}

- (void)scrollToBottom {
    if (!_surface) return;
    [self tx_stopScrollMomentum];
    ghostty_surface_smooth_scroll_s state;
    memset(&state, 0, sizeof(state));
    ghostty_surface_smooth_scroll(_surface, &state);
    if (!state.available || state.cell_height == 0 || state.max_row == 0) return;
    // Same sign as the pinch-anchor restore: delta is row minus
    // target, and a negative scroll moves toward the bottom.
    int64_t deltaRows = (int64_t)state.row - (int64_t)state.max_row;
    if (deltaRows != 0) {
        ghostty_surface_smooth_scroll_by(_surface, (double)deltaRows * (double)state.cell_height);
        _needsFrame = YES;
    }
    [self tx_settleScrollToRow];
}

#pragma mark - UIGestureRecognizerDelegate

// No gate here: the translation check that used to yield a
// downward drag in the top strip was dead code — at shouldBegin
// time the recognizer has barely moved, so the translation is
// ~0 and the return NO was unreachable. The real mechanism is
// simultaneous recognition (below) plus the at-bottom clamp: the
// controller's onExitPan: decides on velocity and direction at
// Ended, and a scroll that lands at the bottom does not dismiss.
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    (void)gestureRecognizer;
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    // The pinch (two fingers) and the tap never conflict with a
    // one-finger pan; the exit pan decides on velocity/direction
    // at Ended, so simultaneous recognition is safe.
    (void)gestureRecognizer; (void)otherGestureRecognizer;
    return YES;
}

// Set the font size absolutely (Settings stepper): one
// set_font_size binding action with the target size, clamped to
// Termux's range and persisted, like the pinch zoom. Ghostty
// re-lays out the grid and reflows the content to the new width.
- (void)setFontSize:(CGFloat)size {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self setFontSize:size]; });
        return;
    }
    if (!_surface) return;
    if (size < TXConfigTermFontSizeMin) size = TXConfigTermFontSizeMin;
    if (size > TXConfigTermFontSizeMax) size = TXConfigTermFontSizeMax;
    char action[64];
    snprintf(action, sizeof(action), "set_font_size:%.0f", (double)size);
    if (ghostty_surface_binding_action(_surface, action, strlen(action))) {
        TXSetTermFontSize(size);
    }
}

// Reload the Ghostty config on the live surface, so a color theme
// picked in Settings applies at once, without relaunching. Build a
// fresh config from the live config file and push it into the
// running app with ghostty_app_update_config: the app hands it to
// every surface, which rebuilds its derived config and sends the
// color change to the renderer and termio. This is the reference
// wrapper's mechanism (libghostty-spm TerminalController+Config:
// prepareConfig, then ghostty_app_update_config, then free the old
// config). The reload_config binding action cannot do this: it
// re-reads Ghostty's default config paths, not this app's
// Documents file, so it reapplies the default theme (One Dark —
// the slate the user saw after picking a theme) and the picked
// theme only appears after a restart, when the app is created
// from the file. If there is no surface yet, the config file is
// already rewritten, so the next surface creation picks the theme
// up anyway.
- (void)reloadConfig {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self reloadConfig]; });
        return;
    }
    if (!_surface || !_app) return;
    NSString *configPath = TXTerminalThemeConfigPath();
    ghostty_config_t newConfig = ghostty_config_new();
    if (!newConfig) return;
    ghostty_config_load_file(newConfig, [configPath UTF8String]);
    ghostty_config_finalize(newConfig);
    ghostty_config_t oldConfig = _config;
    _config = newConfig;
    ghostty_app_update_config(_app, newConfig);
    if (oldConfig) ghostty_config_free(oldConfig);
    // A config reload resets the font size to the config file's
    // font-size unless it was manually adjusted (pinch/stepper);
    // the file has no font-size line, so re-apply the persisted
    // size or the first theme pick shrinks the text.
    [self setFontSize:TXTermFontSize()];
    _needsFrame = YES;
    // The key row and the strip behind the top pill are the
    // theme's background color, not black: tell the controller to
    // repaint them with the new theme.
    [[NSNotificationCenter defaultCenter]
        postNotificationName:TXTerminalThemeDidChangeNotification object:nil];
}

- (void)pasteText:(NSString *)text {
    if (!text.length) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self pasteText:text]; });
        return;
    }
    if (!_surface) return;
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (!data.length) return;
    ghostty_surface_paste_text(_surface, (const char *)data.bytes, (uintptr_t)data.length);
}

- (void)setFocused:(BOOL)focused {
    _focused = focused;
    if (_surface) ghostty_surface_set_focus(_surface, focused);
    _needsFrame = YES;
}

// The sidebar is open over the terminal: pause the tick link so
// Ghostty stops rendering full frames underneath it, and resume
// when the sidebar closes. Deliberately not
// ghostty_surface_set_occlusion: its semantics are unverified.
// The owed frame is left owed, so it draws on uncover.
- (void)setCovered:(BOOL)covered {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self setCovered:covered]; });
        return;
    }
    _covered = covered;
    _tickLink.paused = covered || self.window == nil;
    if (!covered) _needsFrame = YES;
}

- (NSString *)visibleScreenText {
    if (!_surface || _viewportColumns == 0 || _viewportRows == 0) return @"";
    ghostty_selection_s sel;
    memset(&sel, 0, sizeof(sel));
    sel.top_left.tag = GHOSTTY_POINT_VIEWPORT;
    sel.top_left.coord = GHOSTTY_POINT_COORD_TOP_LEFT;
    sel.top_left.x = 0;
    sel.top_left.y = 0;
    sel.bottom_right.tag = GHOSTTY_POINT_VIEWPORT;
    sel.bottom_right.coord = GHOSTTY_POINT_COORD_BOTTOM_RIGHT;
    sel.bottom_right.x = (uint32_t)(_viewportColumns - 1);
    sel.bottom_right.y = (uint32_t)(_viewportRows - 1);
    sel.rectangle = false;
    ghostty_text_s text;
    memset(&text, 0, sizeof(text));
    if (!ghostty_surface_read_text(_surface, sel, &text)) return @"";
    NSString *result = @"";
    if (text.text && text.text_len > 0) {
        result = [[NSString alloc] initWithBytes:text.text
                                          length:(NSUInteger)text.text_len
                                        encoding:NSUTF8StringEncoding] ?: @"";
    }
    ghostty_surface_free_text(_surface, &text);
    return result;
}

- (UIPanGestureRecognizer *)scrollPanGestureRecognizer {
    return _scrollPan;
}

// --- Text selection (long press) ---
//
// Ghostty's native mouse selection: the press/release pairs below
// are the same events a real double-click sends, so Ghostty runs
// its own selection gesture (click count 1 = cell, 2 = word,
// 3 = line; a double-click on a URL selects the whole URL) and
// renders the highlight in the Metal layer. The selected text is
// read back through ghostty_surface_read_selection, which reads
// the terminal's pages, so a selection made in scrolled-back
// output is read too, not just the visible screen.

- (BOOL)hasSelection {
    if (!_surface) return NO;
    return ghostty_surface_has_selection(_surface);
}

- (NSString *)selectedText {
    if (!_surface) return nil;
    ghostty_text_s text;
    memset(&text, 0, sizeof(text));
    if (!ghostty_surface_read_selection(_surface, &text)) return nil;
    NSString *result = nil;
    if (text.text && text.text_len > 0) {
        result = [[NSString alloc] initWithBytes:text.text
                                          length:(NSUInteger)text.text_len
                                        encoding:NSUTF8StringEncoding];
    }
    ghostty_surface_free_text(_surface, &text);
    return result;
}

- (BOOL)isMouseCaptured {
    if (!_surface) return NO;
    return ghostty_surface_mouse_captured(_surface);
}

- (void)selectWordAtPoint:(CGPoint)point {
    if (!_surface) return;
    ghostty_input_mods_e mods = (ghostty_input_mods_e)0;
    // View points: the surface converts them with the content
    // scale (the same as the reference's sendPointerPosition).
    ghostty_surface_mouse_pos(_surface, (double)point.x, (double)point.y, mods);
    // Double-click: two press/release pairs sent in one turn,
    // inside Ghostty's 500 ms click interval (click-repeat-interval
    // x 1,000,000 ns), so the second press counts as click 2 and
    // selects the word under the finger. The second press is left
    // HELD (no release): while it is held, mouse_pos drags extend
    // the selection, and the release that ends it is sent by
    // endSelectionDrag when the finger lifts.
    ghostty_surface_mouse_button(_surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, mods);
    ghostty_surface_mouse_button(_surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, mods);
    ghostty_surface_mouse_button(_surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, mods);
}

- (void)extendSelectionToPoint:(CGPoint)point {
    if (!_surface) return;
    ghostty_surface_mouse_pos(_surface, (double)point.x, (double)point.y, (ghostty_input_mods_e)0);
}

- (void)endSelectionDrag {
    if (!_surface) return;
    ghostty_surface_mouse_button(_surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, (ghostty_input_mods_e)0);
}

- (void)clearSelection {
    if (!_surface) return;
    if (!ghostty_surface_has_selection(_surface)) return;
    // A click clears Ghostty's selection (the reference's
    // sendTapClick notes the same: a click ends any selection).
    // But when the mouse is captured the click would reach the
    // guest app as a press/release at (0,0), so skip it: there
    // is no non-mouse clear in the C API, and the selection
    // simply stays until the guest releases the mouse.
    if ([self isMouseCaptured]) return;
    ghostty_input_mods_e mods = (ghostty_input_mods_e)0;
    ghostty_surface_mouse_pos(_surface, 0, 0, mods);
    ghostty_surface_mouse_button(_surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, mods);
    ghostty_surface_mouse_button(_surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, mods);
}


- (void)dealloc {
    TXLogEngine(@"TXGhosttyView dealloc");
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [_tickLink invalidate];
    _tickLink = nil;
    [self tx_stopScrollMomentum];
    if (_surface) { ghostty_surface_free(_surface); _surface = NULL; }
    if (_app) { ghostty_app_free(_app); _app = NULL; }
    if (_config) { ghostty_config_free(_config); _config = NULL; }
}

@end
