// TXGhosttyView implementation. See the header.
//
// The one Ghostty app per view: ghostty_init runs once per process
// (dispatch_once), the config is a default one, and the runtime
// callbacks bounce to the main queue. The surface is created on the
// first layout with real bounds, so Ghostty sizes its grid from the
// view; guest output before then is buffered and flushed once the
// surface is sized.
#import "TXGhosttyView.h"
#import "TXHaptics.h"

#import <QuartzCore/QuartzCore.h>
#import <string.h>

#import "TXLog.h"
#import "TXTerminalTheme.h"
#import "TXTheme.h"

@interface TXGhosttyView () <UIGestureRecognizerDelegate>
- (void)tx_tick;
- (void)tx_requestFrame;
- (void)tx_setHoveredLinkURL:(NSString *)url;
- (void)tx_setCellSizeWidth:(uint32_t)width height:(uint32_t)height;
- (CGPoint)tx_surfacePoint:(CGPoint)point;
- (void)tx_updateSublayerFrames;
- (void)tx_setViewportColumns:(uint16_t)cols rows:(uint16_t)rows widthPx:(uint32_t)w heightPx:(uint32_t)h;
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
// which is the runtime config's userdata (this view). The bell
// bounces to the main queue (the callback can arrive off it); the
// link actions store directly, because the link probe calls
// mouse_pos from the main thread and Ghostty fires the action
// inline during that call, on the calling thread.
static bool TXGhosttyAction(ghostty_app_t app, ghostty_target_s target, ghostty_action_s action) {
    (void)target;
    if (action.tag == GHOSTTY_ACTION_CELL_SIZE) {
        // The grid's cell size in pixels. Stored for the link
        // probe's text fallback, which maps a tap point to a
        // cell: the C API has no cell-size getter, so this
        // action (fired on surface init, resize and font
        // change) is the only source. Stored directly, like
        // the link actions: plain integers, no view state
        // beyond them.
        TXGhosttyView *view = (__bridge TXGhosttyView *)ghostty_app_userdata(app);
        if (!view) return true;
        [view tx_setCellSizeWidth:action.action.cell_size.width
                           height:action.action.cell_size.height];
        return true;
    }
    if (action.tag == GHOSTTY_ACTION_MOUSE_OVER_LINK) {
        // The URL under the mouse (empty when the pointer left a
        // link). Ghostty auto-detects links in the output as it
        // appears, so a pairing URL a tool prints is a link the
        // moment it is printed. Stored for the link probe
        // (linkURLAtPoint:); the tap handler shows Open/Copy for
        // it. The action's url is a const char* owned by Ghostty,
        // so it is copied.
        TXGhosttyView *view = (__bridge TXGhosttyView *)ghostty_app_userdata(app);
        if (!view) return true;
        // The action is a struct: tag plus the union in `action`.
        const char *url = action.action.mouse_over_link.url;
        [view tx_setHoveredLinkURL:(url && url[0] != '\0')
            ? [NSString stringWithUTF8String:url] : nil];
        return true;
    }
    if (action.tag == GHOSTTY_ACTION_OPEN_URL) {
        // A Command-click on a link (a deliberate open gesture).
        // Claimed so Ghostty does not fall back to its own
        // cross-platform opener; the URL is stored for the probe
        // and the tap handler shows Open/Copy for it instead of
        // opening straight away, so a tap never opens a URL the
        // user did not choose.
        TXGhosttyView *view = (__bridge TXGhosttyView *)ghostty_app_userdata(app);
        if (!view) return true;
        const char *url = action.action.open_url.url;
        [view tx_setHoveredLinkURL:(url && url[0] != '\0')
            ? [NSString stringWithUTF8String:url] : nil];
        return true;
    }
    if (action.tag == GHOSTTY_ACTION_START_SEARCH ||
        action.tag == GHOSTTY_ACTION_END_SEARCH ||
        action.tag == GHOSTTY_ACTION_SEARCH_TOTAL ||
        action.tag == GHOSTTY_ACTION_SEARCH_SELECTED) {
        // Find in scrollback: Ghostty reports the search back
        // here — the needle it started with, the match total,
        // the selected match (0-based), and the end of the
        // search. Claimed, like the link actions: the host owns
        // the find UI. The needle is a const char* owned by
        // Ghostty, so it is copied before the hop to the main
        // queue (the callback can arrive off it, like the bell).
        TXGhosttyView *view = (__bridge TXGhosttyView *)ghostty_app_userdata(app);
        if (!view) return true;
        TXGhosttySearchEvent event;
        ssize_t value = 0;
        NSString *needle = nil;
        switch (action.tag) {
            case GHOSTTY_ACTION_START_SEARCH:
                event = TXGhosttySearchEventStarted;
                {
                    const char *n = action.action.start_search.needle;
                    if (n && n[0] != '\0') needle = [NSString stringWithUTF8String:n];
                }
                break;
            case GHOSTTY_ACTION_END_SEARCH:
                event = TXGhosttySearchEventEnded;
                break;
            case GHOSTTY_ACTION_SEARCH_TOTAL:
                event = TXGhosttySearchEventTotal;
                value = action.action.search_total.total;
                break;
            default:
                event = TXGhosttySearchEventSelected;
                value = action.action.search_selected.selected;
                break;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (view.onSearchEvent) view.onSearchEvent(event, value, needle);
        });
        return true;
    }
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
// permission prompt for OSC 52 / Kitty reads). A user-initiated
// paste (kind PASTE) is auto-allowed — the user pressed paste, so
// there is nothing to ask. A guest-initiated read (OSC 52 / Kitty)
// goes to the controller's onClipboardReadRequest block, which
// shows an alert; the controller completes or denies it. With no
// block set (the view used standalone) it auto-allows, the old
// behaviour. The confirm struct is only valid for this call, so
// the program name is copied to an NSString before the hop to the
// main queue.
static void TXGhosttyConfirmReadClipboard(
    void *userdata, const ghostty_clipboard_confirm_s *confirm,
    void *request, ghostty_clipboard_request_e kind) {
    TXGhosttyView *view = (__bridge TXGhosttyView *)userdata;
    if (!view) return;
    NSString *name = nil;
    if (confirm && confirm->name) name = [NSString stringWithUTF8String:confirm->name];
    void (^block)(void *, ghostty_clipboard_request_e, NSString *) = view.onClipboardReadRequest;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (kind == GHOSTTY_CLIPBOARD_REQUEST_PASTE || !block) {
            [view tx_completeClipboardRead:request];
            return;
        }
        block(request, kind, name);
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

// The guest-output parser states for the clear handling in
// tx_transformedOutput:. CSI and ESC-intermediate sequences are
// accumulated whole before they are classified, so the padding
// decision is made with the full sequence in hand; string
// sequences (OSC/DCS/APC/PM/SOS) stream through, since they are
// cursor-neutral and can be long (an OSC 52 clipboard payload).
typedef NS_ENUM(NSInteger, TXOutputParseState) {
    TXOutputParseGround = 0,
    TXOutputParseEsc,
    TXOutputParseEscIntermediate,
    TXOutputParseCsi,
    TXOutputParseCsiDiscard, // an overlong CSI: streamed, unclassified
    TXOutputParseString,
    TXOutputParseStringEsc,  // ESC seen inside a string sequence
};

@implementation TXGhosttyView {
    ghostty_app_t _app;
    ghostty_config_t _config;
    ghostty_surface_t _surface;
    CADisplayLink *_tickLink;
    TXGhosttyTickProxy *_tickProxy;
    NSMutableData *_pendingOutput;
    // Guest-output clear handling (tx_transformedOutput:): the
    // parser state across chunks, the sequence being accumulated,
    // whether the guest is on the alternate screen (vim/less —
    // never padded), and the clear cluster being tracked: a home
    // and an erase seen with no printable output since. When both
    // have been seen on the primary screen, the next byte that
    // draws (the shell's fresh prompt) is preceded by a
    // cursor-down to the boot prompt row, so the prompt lands
    // below the top buttons instead of behind the status bar.
    TXOutputParseState _parseState;
    NSMutableData *_sequenceBuffer;
    BOOL _stringIsOsc; // OSC also ends on BEL; the other strings do not
    BOOL _altScreenActive;
    BOOL _clearHomeSeen;
    BOOL _clearEdSeen;
    BOOL _surfaceReady;
    BOOL _focused;
    BOOL _needsFrame; // a frame is owed (wakeup, output, resize, focus)
    CGSize _lastSizePx;
    // The view size in points Ghostty last laid the grid out to
    // (from the resize callback, tx_setViewportColumns:). The
    // Metal sublayer is held at this size, not the live bounds,
    // while a resize is in flight: Ghostty rebuilds its IOSurface
    // asynchronously after set_size, so a layer stretched to the
    // new bounds shows the old pixels scaled and the engine
    // derives a wrong contentsScale from them — the visible
    // "jump" on every layout change (libghostty-spm's
    // syncedViewSize). Zero until the first resize callback, so
    // the first layout still sizes the layer to the bounds (the
    // blank-terminal fix).
    CGSize _syncedSizePt;
    // The URL Ghostty last reported under the mouse
    // (mouse_over_link action), for the link probe
    // (linkURLAtPoint:). Set by the action callback, read on the
    // main thread right after a mouse_pos.
    NSString *_hoveredLinkURL;
    // The grid's cell size in pixels, from the CELL_SIZE action
    // (0 until Ghostty first reports it). The link probe's text
    // fallback maps a tap point to a cell with it.
    uint32_t _cellWidthPx;
    uint32_t _cellHeightPx;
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
    // Pinch-zoom scroll anchor: the scrollback row under the
    // pinch centre at pinch start (_pinchAnchorRow, sub-row
    // precise) and the centre's y in view points
    // (_pinchAnchorCentreY). After every font step's re-layout
    // the viewport is scrolled so that same row sits under the
    // same centre again — the content under the fingers stays
    // put, the way a scroll view anchors a zoom to the pinch
    // point, instead of the viewport dropping to the bottom.
    // A ratio (row/max_row) anchored only the relative position
    // in the scrollback, so at the bottom it restored to the
    // bottom and the content under the fingers scrolled away.
    // The centre is updated on every Changed, so the anchor
    // follows the fingers as they move; the row is fixed at
    // Began, so a drift is never baked in. _pinchActive is YES
    // from Began until Ended/Cancelled/Failed; _pinchRowsAtBegan
    // / _pinchColsAtBegan tell the restore whether the reflow
    // has landed yet, and _pinchEndedAt bounds a deferred
    // restore to the reflow that follows the pinch (2 s), so a
    // later unrelated resize never applies a stale anchor. A
    // scroll pan clears the anchor, so an intentional scroll
    // after the pinch is never pulled back.
    double _pinchAnchorRow;
    CGFloat _pinchAnchorCentreY;
    BOOL _pinchScrollAnchorValid;
    BOOL _pinchActive;
    BOOL _pinchDidZoom;
    uint16_t _pinchRowsAtBegan;
    uint16_t _pinchColsAtBegan;
    CFAbsoluteTime _pinchEndedAt;
}

@synthesize viewportColumns = _viewportColumns;
@synthesize viewportRows = _viewportRows;
@synthesize surfaceBottomInset = _surfaceBottomInset;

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
    _sequenceBuffer = [NSMutableData data];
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
// Push the view size (in physical pixels) into the surface. The
// resize callback reports the grid Ghostty computed from it. The
// grid is shorter than the view by surfaceBottomInset: the view
// is full-screen, but the grid ends above the key row, so the
// prompt (the grid's last row) stays readable above it. The Metal
// sublayers are sized to the synced grid size
// (tx_updateSublayerFrames), so the strip below the grid is the
// view's theme background, not text.
- (void)tx_updateSize {
    if (!_surface) return;
    CGFloat scale = [UIScreen mainScreen].scale;
    CGSize size = self.bounds.size;
    uint32_t wPx = (uint32_t)lround(size.width * scale);
    CGFloat hPt = size.height - _surfaceBottomInset;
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

// The controller sets the bottom inset whenever the key row
// moves; a size update follows at once (layoutSubviews also
// calls tx_updateSize, which no-ops when the size is unchanged).
- (void)setSurfaceBottomInset:(CGFloat)surfaceBottomInset {
    if (surfaceBottomInset == _surfaceBottomInset) return;
    _surfaceBottomInset = MAX(0, surfaceBottomInset);
    [self tx_updateSize];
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
    // The sublayers are sized to the size Ghostty last laid the
    // grid out to (_syncedSizePt, from the resize callback), not
    // the live bounds: after set_size Ghostty rebuilds its
    // IOSurface asynchronously, and a layer stretched to the new
    // bounds in the meantime shows the old pixels scaled while
    // the engine derives a wrong contentsScale from them — the
    // visible "jump" on every layout change (libghostty-spm's
    // syncedViewSize). Zero until the first resize callback, so
    // the first layout still sizes the layer to the bounds (the
    // blank-terminal fix: the layer was 0x0 until now, so the
    // surface size Ghostty derived from it was 0x0). A frame is
    // owed only when a sublayer's frame actually changed, so the
    // post-render correction in tx_tick does not retrigger a draw
    // every frame.
    CGRect frame = (_syncedSizePt.width > 0 && _syncedSizePt.height > 0)
        ? (CGRect){CGPointZero, _syncedSizePt} : self.bounds;
    BOOL changed = NO;
    for (CALayer *sublayer in self.layer.sublayers) {
        if ([sublayer.delegate isKindOfClass:[UIView class]]) continue;
        if (!CGRectEqualToRect(sublayer.frame, frame)) changed = YES;
        sublayer.frame = frame;
        sublayer.contentsScale = scale;
    }
    if (changed) _needsFrame = YES;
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
        // Post-render correction (libghostty-spm's onPostRender):
        // Ghostty can drift a sublayer's frame/contentsScale while
        // drawing, so re-assert them within the same frame. This
        // only owes a frame when a frame actually changed, so it
        // never retriggers a draw by itself.
        [self tx_updateSublayerFrames];
    }
}

- (void)tx_setViewportColumns:(uint16_t)cols rows:(uint16_t)rows
                       widthPx:(uint32_t)w heightPx:(uint32_t)h {
    if (cols == _viewportColumns && rows == _viewportRows) return;
    _viewportColumns = cols;
    _viewportRows = rows;
    // The resize landed: this is the size Ghostty actually laid
    // the grid out to, so the Metal sublayer may grow to it now
    // (the synced size — see tx_updateSublayerFrames). The pixel
    // size converts back to points at the screen scale.
    CGFloat scale = [UIScreen mainScreen].scale;
    if (scale > 0 && w > 0 && h > 0) {
        _syncedSizePt = CGSizeMake((CGFloat)w / scale, (CGFloat)h / scale);
        [self tx_updateSublayerFrames];
    }
    TXLogEngine(@"Ghostty viewport: %u cols x %u rows (%u x %u px)",
                (unsigned)cols, (unsigned)rows, (unsigned)w, (unsigned)h);
    // The grid size changed: the guest must hear about it, or it
    // keeps laying out for the old width and cuts text off at the
    // right edge. Swipterm's resize callback reaches its guest
    // pty the same way; TermX's reaches the guest bridge over
    // vsock (onViewportSizeChange, set by the controller).
    if (self.onViewportSizeChange) self.onViewportSizeChange(cols, rows);
    // The grid reflowed: if a pinch is in flight or ended while
    // its font change was still in flight, this is the settle
    // signal — re-anchor the content under the pinch centre
    // (the helper no-ops while the grid still matches the pinch
    // start, and drops a stale anchor after the 2 s window).
    // It runs mid-pinch too, not only after it ends: each font
    // step re-lays out the grid, and without the re-anchor the
    // viewport drifts to the bottom step by step.
    if (_pinchScrollAnchorValid) [self tx_restorePinchScrollAnchor];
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

- (void)tx_denyClipboardRead:(void *)request {
    if (!_surface) return;
    ghostty_surface_deny_clipboard_request(_surface, request);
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

#pragma mark - Guest output clear handling

// After a primary-screen clear (the `clear` command, Ctrl+L),
// the shell draws its fresh prompt wherever the clear left the
// cursor: home, row 1 — behind the status bar and the floating
// top buttons, because the grid is edge-to-edge at the top. The
// prompt belongs where the boot prompt opens: the first row
// fully below the top chrome (clearPromptRow, the controller's
// tx_bootPromptRow). So guest output is scanned as it is fed:
// when a clear cluster completes on the primary screen (a home
// and an erase with no printable output since), a cursor-down
// to that row is inserted before the next byte that draws, and
// the prompt lands there, near the top. Typing then flows
// downward from the boot row and output scrolls once it reaches
// the bottom — no rendering offset, so mouse, selection and
// scroll mapping stay native.
//
// The scan is a small VT parser over the output stream, stateful
// across chunks (a sequence split across two console chunks is
// still classified whole). A cluster continues through the
// operations a clear is made of — ED, a home CUP, SGR, EL, mode
// sets, cursor-neutral strings — and ends at the first byte or
// sequence that draws or moves the cursor some other way; the
// padding is inserted at that point, so a home that follows the
// erase (ESC[2J ESC[H) is still honoured before the prompt is
// padded down. The alternate screen is tracked from DECSET /
// DECRST 47/1047/1049 and never padded: vim and less clear
// their own screen and draw with absolute positioning, and a
// pad there would move their cursor. A bare erase with no home
// is not padded either — the guest left the cursor where it
// was on purpose, and only the clear-and-home pattern (what
// `clear` and Ctrl+L emit) means "fresh prompt at the top".
// Ctrl+L needs no special case: readline's clear-and-redraw
// emits the same home+erase, then redraws the prompt and the
// current input from the cursor, so the redraw lands on the
// boot row with the input intact.
//
// The boot clear does not pass through here: it is host output
// (feedHostOutput:), written exactly as composed, so the boot
// prompt keeps opening below the top buttons. A resize or pinch
// after a clear needs no re-padding: Ghostty's reflow keeps the
// prompt line and the cursor together and visible, and output
// scrolls once it reaches the bottom again.

- (BOOL)tx_clearArmed {
    return !_altScreenActive && _clearHomeSeen && _clearEdSeen;
}

- (void)tx_resetClearCluster {
    _clearHomeSeen = NO;
    _clearEdSeen = NO;
}

// The row the clear padding moves the cursor to: the boot
// prompt row the controller set (clearPromptRow), clamped to
// the live grid. Unset (0), the view computes the same row
// itself — safe-area top + 60 over the live row height, the
// controller's tx_bootPromptRow formula — so the padding lands
// right even before the controller's first refresh.
- (NSUInteger)tx_clearPromptRow {
    NSUInteger row = _clearPromptRow;
    if (row == 0) {
        CGFloat targetY = self.safeAreaInsets.top + 60;
        CGFloat gridHeight = self.bounds.size.height - _surfaceBottomInset;
        CGFloat rowHeight = (_viewportRows > 0 && gridHeight > 0)
            ? gridHeight / _viewportRows
            : TXTermFontSize() * 1.2;
        if (rowHeight <= 0) rowHeight = TXTermFontSize() * 1.2;
        row = (NSUInteger)ceil(targetY / rowHeight);
    }
    if (_viewportRows > 0 && row >= _viewportRows) row = _viewportRows - 1;
    return row;
}

// A cluster-ending byte or sequence is about to be emitted: pad
// the cursor to the boot prompt row first if a clear is armed,
// then the cluster is over either way.
- (void)tx_endClearClusterInto:(NSMutableData *)out {
    NSUInteger promptRow = [self tx_clearPromptRow];
    if ([self tx_clearArmed] && _viewportRows > 1 && promptRow > 0) {
        char pad[16];
        int n = snprintf(pad, sizeof(pad), "\x1B[%luB", (unsigned long)promptRow);
        if (n > 0) [out appendBytes:pad length:(NSUInteger)n];
        TXLogEngine(@"Clear: prompt padded to boot row %lu (rows=%u)",
                    (unsigned long)promptRow, (unsigned)_viewportRows);
    }
    [self tx_resetClearCluster];
}

// One CSI sequence, classified. Continuing sequences (the clear
// cluster's own operations) are emitted as-is and keep the
// cluster; ending sequences are preceded by the padding when a
// clear is armed. Alternate-screen toggles switch the tracking
// and drop any cluster: the screen the clear belonged to is
// gone, or the restored primary screen already holds its prompt.
- (void)tx_handleCSISequence:(NSData *)seq final:(uint8_t)final into:(NSMutableData *)out {
    const uint8_t *b = (const uint8_t *)seq.bytes;
    NSUInteger len = seq.length;
    // Parameter bytes run from after "ESC [" to the first
    // intermediate or final byte.
    NSUInteger pStart = 2;
    NSUInteger pEnd = pStart;
    while (pEnd < len && b[pEnd] >= 0x30 && b[pEnd] <= 0x3F) pEnd++;
    BOOL priv = (pEnd > pStart && b[pStart] == '?');
    BOOL privOther = (pEnd > pStart && (b[pStart] == '<' || b[pStart] == '=' || b[pStart] == '>'));
    // Parameters: ';'-separated, empty means default (-1 here);
    // ':' sub-parameters keep only their leading value.
    NSInteger params[16];
    NSUInteger nParams = 0;
    NSUInteger i = pStart + ((priv || privOther) ? 1 : 0);
    NSInteger cur = -1;
    BOOL haveCur = NO;
    BOOL inSub = NO;
    BOOL anyParamBytes = (i < pEnd);
    for (; i < pEnd; i++) {
        uint8_t c = b[i];
        if (c == ';') {
            if (nParams < 16) params[nParams++] = haveCur ? cur : -1;
            cur = -1; haveCur = NO; inSub = NO;
        } else if (c == ':') {
            inSub = YES;
        } else if (c >= '0' && c <= '9' && !inSub) {
            cur = (haveCur ? cur : 0) * 10 + (c - '0');
            if (cur > 100000) cur = 100000;
            haveCur = YES;
        }
    }
    if (anyParamBytes && nParams < 16) params[nParams++] = haveCur ? cur : -1;
    NSInteger p0 = (nParams > 0 && params[0] >= 0) ? params[0] : -1;
    NSInteger p1 = (nParams > 1 && params[1] >= 0) ? params[1] : -1;

    // Alternate screen: DECSET/DECRST 47/1047/1049. 1048l is a
    // cursor restore, which moves the cursor — it ends a
    // cluster like any other restore.
    if (priv && (final == 'h' || final == 'l')) {
        BOOL altMode = NO;
        BOOL restoreCursor = NO;
        for (NSUInteger k = 0; k < nParams; k++) {
            if (params[k] == 47 || params[k] == 1047 || params[k] == 1049) altMode = YES;
            if (params[k] == 1048 && final == 'l') restoreCursor = YES;
        }
        if (altMode) {
            _altScreenActive = (final == 'h');
            [self tx_resetClearCluster];
            [out appendData:seq];
            return;
        }
        if (!restoreCursor) {
            [out appendData:seq]; // cursor-neutral mode set
            return;
        }
        [self tx_endClearClusterInto:out];
        [out appendData:seq];
        return;
    }
    if (_altScreenActive) {
        [out appendData:seq];
        return;
    }

    BOOL continuing = NO;
    switch (final) {
        case 'J': { // ED: erase in display
            NSInteger p = (p0 >= 0) ? p0 : 0;
            if (p == 2 || p == 3) {
                _clearEdSeen = YES;
                continuing = YES;
            } else if (p == 0) {
                // Erase below the cursor: a full clear only from
                // home (the screen/tmux clear form).
                if (_clearHomeSeen) _clearEdSeen = YES;
                continuing = YES;
            }
            break;
        }
        case 'H':
        case 'f': { // CUP: home is row 1, column 1 (0 means 1)
            NSInteger row = (p0 >= 0) ? p0 : 1;
            NSInteger col = (p1 >= 0) ? p1 : 1;
            if (row <= 1 && col <= 1) {
                _clearHomeSeen = YES;
                continuing = YES;
            }
            break;
        }
        case 'G': // CHA: column 1 keeps the cluster (row unchanged)
            if (p0 < 0 || p0 <= 1) continuing = YES;
            break;
        case 'd': // VPA: row 1 is the home row
            if (p0 < 0 || p0 <= 1) {
                _clearHomeSeen = YES;
                continuing = YES;
            }
            break;
        case 'r': // DECSTBM: setting the scroll region homes the cursor
            _clearHomeSeen = YES;
            continuing = YES;
            break;
        case 'm': // SGR: the prompt's colours precede its text
        case 'K': // EL: erase line, cursor unmoved
        case 's': // save cursor
        case 'h': // SM/RM (private handled above)
        case 'l':
            continuing = YES;
            break;
        default:
            break;
    }
    if (continuing) {
        [out appendData:seq];
    } else {
        [self tx_endClearClusterInto:out];
        [out appendData:seq];
    }
}

// One ESC sequence (single final byte, or intermediates plus a
// final — charset designates and the like). RIS is a clear and
// a home in one, and leaves the alternate screen.
- (void)tx_handleEscSequence:(NSData *)seq final:(uint8_t)final into:(NSMutableData *)out {
    if (seq.length == 2 && final == 'c') { // RIS
        _altScreenActive = NO;
        _clearHomeSeen = YES;
        _clearEdSeen = YES;
        [out appendData:seq];
        return;
    }
    if (_altScreenActive) {
        [out appendData:seq];
        return;
    }
    BOOL continuing = NO;
    if (seq.length == 2) {
        switch (final) {
            case '7': // save cursor
            case '=': // keypad modes
            case '>':
            case '\\': // ST outside a string: inert
            case 'H': // HTS: set tab stop
                continuing = YES;
                break;
            default:
                break;
        }
    } else {
        // Intermediates: charset designates and friends are
        // cursor-neutral, except DECALN (ESC # 8), which fills
        // the screen — that one ends the cluster.
        const uint8_t *b = (const uint8_t *)seq.bytes;
        if (!(seq.length == 3 && b[1] == '#' && final == '8')) continuing = YES;
    }
    if (continuing) {
        [out appendData:seq];
    } else {
        [self tx_endClearClusterInto:out];
        [out appendData:seq];
    }
}

// The guest byte stream with clear padding inserted. Bytes are
// emitted as they are classified; only CSI and ESC-intermediate
// sequences are held whole (they are short), so a sequence
// split across chunks is classified in the chunk that completes
// it and the padding lands in that same write, before whatever
// draws next. Printable runs copy in bulk once the cluster
// state is settled, so a large output costs one scan for ESC.
- (NSData *)tx_transformedOutput:(NSData *)data {
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSUInteger len = data.length;
    NSMutableData *out = [NSMutableData dataWithCapacity:len + 16];
    NSUInteger i = 0;
    while (i < len) {
        uint8_t c = bytes[i];
        switch (_parseState) {
            case TXOutputParseGround: {
                if (c == 0x1B) {
                    [_sequenceBuffer setLength:0];
                    [_sequenceBuffer appendBytes:&c length:1];
                    _parseState = TXOutputParseEsc;
                    i++;
                } else if (c < 0x20 || c == 0x7F) {
                    [self tx_endClearClusterInto:out];
                    [out appendBytes:&c length:1];
                    i++;
                } else {
                    if (_clearHomeSeen || _clearEdSeen) {
                        [self tx_endClearClusterInto:out];
                    }
                    NSUInteger start = i;
                    while (i < len) {
                        uint8_t d = bytes[i];
                        if (d == 0x1B || d < 0x20 || d == 0x7F) break;
                        i++;
                    }
                    [out appendBytes:bytes + start length:i - start];
                }
                break;
            }
            case TXOutputParseEsc: {
                if (c == '[') {
                    [_sequenceBuffer appendBytes:&c length:1];
                    _parseState = TXOutputParseCsi;
                    i++;
                } else if (c == ']' || c == 'P' || c == 'X' || c == '^' || c == '_') {
                    [out appendData:_sequenceBuffer];
                    [_sequenceBuffer setLength:0];
                    [out appendBytes:&c length:1];
                    _stringIsOsc = (c == ']');
                    _parseState = TXOutputParseString;
                    i++;
                } else if (c >= 0x20 && c <= 0x2F) {
                    [_sequenceBuffer appendBytes:&c length:1];
                    _parseState = TXOutputParseEscIntermediate;
                    i++;
                } else if (c >= 0x30 && c <= 0x7E) {
                    [_sequenceBuffer appendBytes:&c length:1];
                    [self tx_handleEscSequence:_sequenceBuffer final:c into:out];
                    [_sequenceBuffer setLength:0];
                    _parseState = TXOutputParseGround;
                    i++;
                } else if (c == 0x1B) {
                    [out appendData:_sequenceBuffer];
                    [_sequenceBuffer setLength:0];
                    [_sequenceBuffer appendBytes:&c length:1];
                    i++;
                } else {
                    // A control inside an escape: flush the ESC
                    // and let the ground state take the byte.
                    [out appendData:_sequenceBuffer];
                    [_sequenceBuffer setLength:0];
                    _parseState = TXOutputParseGround;
                }
                break;
            }
            case TXOutputParseEscIntermediate: {
                if (c >= 0x20 && c <= 0x2F) {
                    [_sequenceBuffer appendBytes:&c length:1];
                    i++;
                } else if (c >= 0x30 && c <= 0x7E) {
                    [_sequenceBuffer appendBytes:&c length:1];
                    [self tx_handleEscSequence:_sequenceBuffer final:c into:out];
                    [_sequenceBuffer setLength:0];
                    _parseState = TXOutputParseGround;
                    i++;
                } else if (c == 0x1B) {
                    [out appendData:_sequenceBuffer];
                    [_sequenceBuffer setLength:0];
                    [_sequenceBuffer appendBytes:&c length:1];
                    _parseState = TXOutputParseEsc;
                    i++;
                } else {
                    [out appendData:_sequenceBuffer];
                    [_sequenceBuffer setLength:0];
                    _parseState = TXOutputParseGround;
                }
                break;
            }
            case TXOutputParseCsi: {
                if (c >= 0x40 && c <= 0x7E) {
                    [_sequenceBuffer appendBytes:&c length:1];
                    [self tx_handleCSISequence:_sequenceBuffer final:c into:out];
                    [_sequenceBuffer setLength:0];
                    _parseState = TXOutputParseGround;
                    i++;
                } else if (c >= 0x20 && c <= 0x3F) {
                    if (_sequenceBuffer.length < 512) {
                        [_sequenceBuffer appendBytes:&c length:1];
                    } else {
                        // Pathologically long: flush what is held
                        // as an opaque ending sequence and stream
                        // the rest unclassified.
                        [self tx_endClearClusterInto:out];
                        [out appendData:_sequenceBuffer];
                        [_sequenceBuffer setLength:0];
                        [out appendBytes:&c length:1];
                        _parseState = TXOutputParseCsiDiscard;
                    }
                    i++;
                } else if (c == 0x1B) {
                    [out appendData:_sequenceBuffer];
                    [_sequenceBuffer setLength:0];
                    [_sequenceBuffer appendBytes:&c length:1];
                    _parseState = TXOutputParseEsc;
                    i++;
                } else {
                    [out appendData:_sequenceBuffer];
                    [_sequenceBuffer setLength:0];
                    _parseState = TXOutputParseGround;
                }
                break;
            }
            case TXOutputParseCsiDiscard: {
                if (c == 0x1B) {
                    [_sequenceBuffer setLength:0];
                    [_sequenceBuffer appendBytes:&c length:1];
                    _parseState = TXOutputParseEsc;
                    i++;
                } else {
                    [out appendBytes:&c length:1];
                    i++;
                    if (c >= 0x40 && c <= 0x7E) _parseState = TXOutputParseGround;
                }
                break;
            }
            case TXOutputParseString: {
                [out appendBytes:&c length:1];
                i++;
                if (c == 0x1B) _parseState = TXOutputParseStringEsc;
                else if (c == 0x07 && _stringIsOsc) _parseState = TXOutputParseGround;
                break;
            }
            case TXOutputParseStringEsc: {
                if (c == '\\') {
                    [out appendBytes:&c length:1];
                    i++;
                    _parseState = TXOutputParseGround;
                } else {
                    // The string was aborted by a new escape: the
                    // ESC is already emitted; classify what
                    // follows as a fresh sequence.
                    [_sequenceBuffer setLength:0];
                    uint8_t esc = 0x1B;
                    [_sequenceBuffer appendBytes:&esc length:1];
                    _parseState = TXOutputParseEsc;
                }
                break;
            }
        }
    }
    return out;
}

#pragma mark - Public API

// One feed path for guest and host bytes. Guest bytes pass the
// clear handling (tx_transformedOutput:) so a primary-screen
// clear leaves the prompt on the boot row; host bytes (the boot
// clear) are written exactly as composed. The transform runs
// before buffering, so the parser state advances in stream
// order even while the surface is unsized; live output reaches
// here only once the grid has reported its rows (the controller
// holds it until then), so the padding always uses the live
// row count.
- (void)tx_feedOutput:(NSData *)data replay:(BOOL)replay transform:(BOOL)transform {
    if (!data.length) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self tx_feedOutput:data replay:replay transform:transform];
        });
        return;
    }
    NSData *bytes = transform ? [self tx_transformedOutput:data] : data;
    if (!_surface || !_surfaceReady) {
        // Buffer until the surface is created and sized; cap it so
        // a long boot log fed before the first layout cannot grow
        // it without bound (keep the most recent 256 KiB).
        [_pendingOutput appendData:bytes];
        const NSUInteger cap = 256 * 1024;
        if (_pendingOutput.length > cap) {
            [_pendingOutput replaceBytesInRange:NSMakeRange(0, _pendingOutput.length - cap)
                                      withBytes:NULL length:0];
        }
        return;
    }
    if (replay) {
        ghostty_surface_write_buffer_replay(_surface, (const uint8_t *)bytes.bytes, (uintptr_t)bytes.length);
    } else {
        ghostty_surface_write_buffer(_surface, (const uint8_t *)bytes.bytes, (uintptr_t)bytes.length);
    }
    _needsFrame = YES;
}

- (void)feedGuestOutput:(NSData *)data {
    [self tx_feedOutput:data replay:NO transform:YES];
}

// History into the terminal: same buffering as feedGuestOutput,
// but parsed with write_buffer_replay, so the replies the bytes
// would trigger (CPR/DA/OSC queries, title reports) are dropped
// instead of reaching the guest as a second answer. The clear
// handling still runs: the parser's alternate-screen state must
// match the surface's after the replay, and a history that ends
// on a cleared prompt lands it on the boot row like live output.
- (void)feedGuestOutputReplay:(NSData *)data {
    [self tx_feedOutput:data replay:YES transform:YES];
}

// Host-generated control bytes (the boot clear and its prompt
// repositioning): no clear handling, so the boot prompt keeps
// opening below the top buttons exactly as composed.
- (void)feedHostOutput:(NSData *)data {
    [self tx_feedOutput:data replay:NO transform:NO];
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

// Pinch to zoom the font size, Swipterm's way (libghostty-spm
// TerminalPinchFontZoom): the pinch is read as font-size steps,
// one step per 0.1 of scale, and the leftover part of a step stays
// for the next call, so the zoom tracks the fingers smoothly — a
// slow pinch moves a point at a time, a fast one steps more than
// once. Each step goes through Ghostty's increase/decrease_font_size
// binding action; Ghostty re-lays out the grid and the new size
// reaches the guest through the winsize push (onViewportSizeChange),
// so the guest reflows to the new width instead of cutting text
// off at the right edge. The size is tracked on this side (the C
// API cannot report it) and persisted, so a new surface starts at
// the zoomed size. Clamped to Termux's range. A pinch stops any
// flick momentum and records the scroll anchor at Began, so a
// zoom does not fight a fling and the content under the fingers
// stays put (restored on every re-layout in
// tx_restorePinchScrollAnchor, and at Ended).
- (void)tx_handlePinch:(UIPinchGestureRecognizer *)gesture {
    if (!_surface) return;
    switch (gesture.state) {
        case UIGestureRecognizerStateBegan:
            // A flick must not keep scrolling under the pinch.
            [self tx_stopScrollMomentum];
            // Settle to a row first, the way libghostty-spm
            // settles before a hit-test: the anchor starts from
            // a clean row-aligned viewport, so the fraction is
            // zero and the anchor row below needs no fraction
            // term (a font change clears the fraction anyway).
            // Then record the anchor: the scrollback row under
            // the pinch centre (the midpoint of the two
            // touches), sub-row precise. The centre is the
            // anchor point; the row is the content pinned to it.
            [self tx_settleScrollToRow];
            _pinchActive = YES;
            _pinchDidZoom = NO;
            _pinchRowsAtBegan = _viewportRows;
            _pinchColsAtBegan = _viewportColumns;
            _pinchEndedAt = 0;
            _pinchScrollAnchorValid = NO;
            {
                CGPoint centre = [gesture locationInView:self];
                ghostty_surface_smooth_scroll_s state;
                memset(&state, 0, sizeof(state));
                ghostty_surface_smooth_scroll(_surface, &state);
                if (state.available && state.cell_height > 0) {
                    CGFloat scale = [UIScreen mainScreen].scale;
                    _pinchAnchorCentreY = centre.y;
                    _pinchAnchorRow = (double)state.row +
                        ((double)(centre.y * scale) / (double)state.cell_height);
                    _pinchScrollAnchorValid = YES;
                }
            }
            _pinchLastScale = gesture.scale;
            _pinchFontSize = TXTermFontSize();
            break;
        case UIGestureRecognizerStateChanged: {
            // The anchor follows the fingers: the centre is the
            // pinch midpoint now, while the row stays the
            // content pinned at Began — so the viewport scrolls
            // to keep that content under the moving centre.
            // The row is never re-derived mid-pinch, or a drift
            // would be baked into the anchor.
            _pinchAnchorCentreY = [gesture locationInView:self].y;
            // Whole steps since the last call: positive to grow,
            // negative to shrink. The part of a step left over
            // stays in _pinchLastScale for the next call, so a
            // slow pinch still moves and the zoom never jumps.
            NSInteger steps = (NSInteger)((gesture.scale - _pinchLastScale) / TXConfigPinchZoomScaleStep);
            if (steps == 0) break;
            _pinchLastScale += (CGFloat)steps * TXConfigPinchZoomScaleStep;
            BOOL growing = steps > 0;
            NSInteger count = growing ? steps : -steps;
            for (NSInteger i = 0; i < count; i++) {
                CGFloat next = _pinchFontSize + (growing ? TXConfigPinchZoomStepPt : -TXConfigPinchZoomStepPt);
                if (next < TXConfigTermFontSizeMin || next > TXConfigTermFontSizeMax) break;
                const char *action = growing ? "increase_font_size:1" : "decrease_font_size:1";
                if (!ghostty_surface_binding_action(_surface, action, strlen(action))) break;
                _pinchFontSize = next;
                TXSetTermFontSize(_pinchFontSize);
                _pinchDidZoom = YES;
                // One selection tick per zoom step taken.
                [TXHaptics selection];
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
// the font change has reflowed the grid: scroll so the anchored
// content row sits under the pinch centre again. The centre is
// in view points and the cell height in physical pixels, so the
// centre's offset into the viewport is centreY * scale /
// cellHeight rows below the viewport's first row; the target
// first row is the anchor row minus that offset, clamped to
// [0, max_row]. row grows toward the bottom (isScrolledToBottom:
// row >= max_row at the prompt), and positive smooth_scroll_by
// moves toward the scrollback, so the pixel delta is
// (currentRow - targetRow) * cellHeight. A no-op (and the
// anchor is dropped) when there is no scrollback to restore.
// Defers — leaving the anchor pending for the next resize
// callback — while the grid still matches the pinch start,
// i.e. the reflow has not landed yet. A pending anchor older
// than the reflow window (2 s after the pinch ended) is dropped
// instead of applied to an unrelated resize. Runs on every
// resize, mid-pinch included, so the content under the fingers
// is re-anchored after each font step's re-layout instead of
// only at the end — that is what kept the viewport dropping to
// the bottom mid-pinch.
- (void)tx_restorePinchScrollAnchor {
    if (!_pinchScrollAnchorValid || !_surface) return;
    if (_pinchEndedAt != 0 && CFAbsoluteTimeGetCurrent() - _pinchEndedAt > 2.0) {
        _pinchScrollAnchorValid = NO;
        return;
    }
    ghostty_surface_smooth_scroll_s state;
    memset(&state, 0, sizeof(state));
    ghostty_surface_smooth_scroll(_surface, &state);
    if (!state.available || state.cell_height == 0) {
        _pinchScrollAnchorValid = NO;
        return;
    }
    if (state.max_row == 0) {
        // No scrollback yet: there is nothing to scroll, but keep
        // the anchor pending instead of dropping it. A font
        // increase shrinks the grid and pushes lines into
        // scrollback, so the next re-layout can have scrollback
        // to anchor to — dropping it here meant a pinch that
        // started with no scrollback (a fresh shell, just prompts)
        // never anchored at all, and the viewport dropped to the
        // bottom on every font step.
        return;
    }
    if (_viewportRows == _pinchRowsAtBegan && _viewportColumns == _pinchColsAtBegan) {
        // The reflow has not landed yet: keep the anchor pending
        // for the next resize callback.
        return;
    }
    CGFloat scale = [UIScreen mainScreen].scale;
    double centreRows = (double)(_pinchAnchorCentreY * scale) / (double)state.cell_height;
    double targetRowD = _pinchAnchorRow - centreRows;
    if (targetRowD < 0) targetRowD = 0;
    if (targetRowD > (double)state.max_row) targetRowD = (double)state.max_row;
    uint64_t targetRow = (uint64_t)(targetRowD + 0.5);
    if (targetRow > state.max_row) targetRow = state.max_row;
    int64_t deltaRows = (int64_t)state.row - (int64_t)targetRow;
    // Mid-pinch the anchor stays live for the next re-layout;
    // once the pinch is over, one restore consumes it.
    if (!_pinchActive) _pinchScrollAnchorValid = NO;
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
            // An intentional scroll after a pinch is the user's
            // own: drop any pending pinch anchor, or the next
            // resize would pull the viewport back to it.
            _pinchScrollAnchorValid = NO;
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
        // has no smooth-scroll fraction to settle. The flick
        // coming to rest on a row lands with one light impact
        // (momentum only — a slow drag's settle stays silent,
        // or every scroll would tap).
        if (![self isMouseCaptured]) {
            [self tx_settleScrollToRow];
            [TXHaptics impactLight];
        }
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
    // The fraction is how far the grid is drawn higher (toward
    // the scrollback) past a row boundary, in [0, cell height)
    // (libghostty-spm 0022: smooth_scroll_by is positive toward
    // the scrollback, and the fraction is the remainder of a
    // precision scroll). To land on the nearest row boundary:
    // a small fraction snaps back down to the row below
    // (-fraction, toward the bottom), a large one snaps up to
    // the next row (cell_height - fraction, toward the
    // scrollback). The old signs were inverted — they snapped
    // to the farther row — which is why a settle after a scroll
    // could push the viewport a row toward the bottom.
    double settlePx = (state.fraction * 2 <= (double)state.cell_height)
        ? -state.fraction
        : ((double)state.cell_height - state.fraction);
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

// Find in scrollback: the search binding actions, the same ones
// Swipterm's TerminalSearch sends. Ghostty reports the result
// back through the action callback (START_SEARCH / SEARCH_TOTAL /
// SEARCH_SELECTED / END_SEARCH, see TXGhosttyAction).
- (void)startSearch:(NSString *)needle {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self startSearch:needle]; });
        return;
    }
    if (!_surface) return;
    NSString *n = needle ?: @"";
    if (n.length > 512) n = [n substringToIndex:512];
    NSString *action = [@"search:" stringByAppendingString:n];
    const char *cAction = [action UTF8String];
    ghostty_surface_binding_action(_surface, cAction, strlen(cAction));
}

- (void)endSearch {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self endSearch]; });
        return;
    }
    if (!_surface) return;
    const char *action = "end_search";
    ghostty_surface_binding_action(_surface, action, strlen(action));
}

- (void)navigateSearchNext {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self navigateSearchNext]; });
        return;
    }
    if (!_surface) return;
    const char *action = "navigate_search:next";
    ghostty_surface_binding_action(_surface, action, strlen(action));
}

- (void)navigateSearchPrevious {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self navigateSearchPrevious]; });
        return;
    }
    if (!_surface) return;
    const char *action = "navigate_search:previous";
    ghostty_surface_binding_action(_surface, action, strlen(action));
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

// Clean text for the pasteboard (Swipterm's TerminalCopyText clean):
// trailing blanks off every line, so a copy does not carry the
// padding a TUI draws to fill a row (a table's gutter, a status
// line's trailing spaces). The line structure is kept — only the
// trailing spaces and tabs go. Applied to both Copy paths (the
// selection and the visible screen).
static NSString *TXCleanCopiedText(NSString *text) {
    if (text.length == 0) return text;
    NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\n"];
    NSMutableArray<NSString *> *cleaned = [NSMutableArray arrayWithCapacity:lines.count];
    NSCharacterSet *trailingBlanks = [NSCharacterSet characterSetWithCharactersInString:@" \t"];
    for (NSString *line in lines) {
        NSUInteger end = line.length;
        while (end > 0 && [trailingBlanks characterIsMember:[line characterAtIndex:end - 1]]) end--;
        [cleaned addObject:end == line.length ? line : [line substringToIndex:end]];
    }
    return [cleaned componentsJoinedByString:@"\n"];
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
    return TXCleanCopiedText(result);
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
    return result ? TXCleanCopiedText(result) : nil;
}

- (BOOL)isMouseCaptured {
    if (!_surface) return NO;
    return ghostty_surface_mouse_captured(_surface);
}

- (void)selectWordAtPoint:(CGPoint)point {
    if (!_surface) return;
    ghostty_input_mods_e mods = (ghostty_input_mods_e)0;
    // View points: the surface converts them with the content
    // scale (the same as the reference's sendPointerPosition),
    // with the smooth-scroll fraction added (tx_surfacePoint:).
    point = [self tx_surfacePoint:point];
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
    point = [self tx_surfacePoint:point];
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

- (void)clickAtPoint:(CGPoint)point {
    if (!_surface) return;
    ghostty_input_mods_e mods = (ghostty_input_mods_e)0;
    // View points: the surface converts them with the content
    // scale (the same as the reference's sendPointerPosition),
    // with the smooth-scroll fraction added (tx_surfacePoint:).
    point = [self tx_surfacePoint:point];
    ghostty_surface_mouse_pos(_surface, (double)point.x, (double)point.y, mods);
    ghostty_surface_mouse_button(_surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, mods);
    ghostty_surface_mouse_button(_surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, mods);
    _needsFrame = YES;
}

// --- Link probe (tap a URL) ---
//
// Ghostty auto-detects links in the output as it appears: a tool
// printing a pairing URL (http://127.0.0.1:3773/pair#token=...) is
// a link the moment it is printed, matched by Ghostty's link
// regex over the line, and rendered as one. This probes the link
// under the point the way libghostty-spm's hoveringLink does: the
// pointer comes in from off the view (-1,-1) and leaves again,
// because Ghostty only looks for a link when the pointer reaches
// another cell and its apprt drops a move of under a pixel. The
// mouse_over_link action fires inline during the mouse_pos call
// and stores the URL in _hoveredLinkURL; it is read back right
// after. The hover itself must carry Command (GHOSTTY_MODS_SUPER):
// Ghostty matches a link only under Command alone (its default
// link highlight is hover_mods with ctrlOrSuper), so with no mods
// the regex never matches and no mouse_over_link action fires —
// that is why tapping a pairing URL found nothing. Nil when there
// is no link, when the mouse is captured (the guest app owns it
// then), or when there is no surface yet.
//
// The probe's chain can still fail silently on device (the
// link-refresh gate, the preview gate, the mouse state), and it
// did: the fw46-fix build still showed no sheet on a pairing-URL
// tap. So when the probe finds nothing, a text fallback runs: the
// tap is mapped to a grid cell from the cell size Ghostty
// reports (CELL_SIZE), the cell is located in the logical lines
// Ghostty formats (soft wraps already joined by its formatter),
// and the URL whose span holds the tapped cell wins. It reads
// the same text the user sees, fragment included, so a wrapped
// pairing URL resolves whole from either row, and the match is
// bounded to the link itself so following text never joins it.
// Both paths log, so the next engine log says which one answered.
// The caller (the tap handler) shows the Open URL sheet for a
// URL and does the normal tap-to-focus otherwise, so a plain tap
// on non-link text never opens anything.
- (NSString *)linkURLAtPoint:(CGPoint)point {
    if (!_surface) return nil;
    if ([self isMouseCaptured]) {
        TXLogEngine(@"Link probe: point=%@ captured=1 url=nil", NSStringFromCGPoint(point));
        return nil;
    }
    // The in/out moves use NONE, the hover over the point uses
    // SUPER, exactly like libghostty-spm's hoveringLink (its
    // touchLinkExists/openWebLink pass .super_); the final move
    // back to NONE leaves the pointer's mods clean.
    CGPoint sent = [self tx_surfacePoint:point];
    _hoveredLinkURL = nil;
    ghostty_surface_mouse_pos(_surface, -1, -1, GHOSTTY_MODS_NONE);
    ghostty_surface_mouse_pos(_surface, (double)sent.x, (double)sent.y, GHOSTTY_MODS_SUPER);
    NSString *url = _hoveredLinkURL;
    ghostty_surface_mouse_pos(_surface, -1, -1, GHOSTTY_MODS_NONE);
    if (url.length > 0) {
        TXLogEngine(@"Link probe: point=%@ captured=0 ghostty=%@", NSStringFromCGPoint(point), url);
        return url;
    }
    NSString *fallback = [self tx_linkURLFromScreenTextAtPoint:point];
    TXLogEngine(@"Link probe: point=%@ captured=0 ghostty=nil fallback=%@",
                NSStringFromCGPoint(point), fallback ?: @"nil");
    return fallback;
}

// The visible screen as logical lines, as Ghostty formats them.
// ghostty_surface_read_text unwraps: its formatter joins
// soft-wrapped rows using the real per-row wrap flag and emits a
// newline only at a hard line break, so splitting on "\n" yields
// whole logical lines — a wrapped pairing URL arrives joined, and
// the next log line (t3's "[09:39:32.450] ...") stays its own
// line. Nothing here re-joins lines: an earlier version treated
// each piece as a viewport row and glued a "full" piece to the
// next, which attached the next line's timestamp to a pairing
// token. The row span of each line is derived below from its
// cell count instead.
- (NSArray<NSString *> *)tx_visibleLogicalLineTexts {
    if (!_surface || _viewportColumns == 0 || _viewportRows == 0) return @[];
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
    if (!ghostty_surface_read_text(_surface, sel, &text)) return @[];
    NSString *result = @"";
    if (text.text && text.text_len > 0) {
        result = [[NSString alloc] initWithBytes:text.text
                                          length:(NSUInteger)text.text_len
                                        encoding:NSUTF8StringEncoding] ?: @"";
    }
    ghostty_surface_free_text(_surface, &text);
    return [result componentsSeparatedByString:@"\n"];
}

// A string's width in terminal cells: one per composed
// character, two for East Asian wide scalars. URLs are ASCII,
// so this is exact where it matters; wide text only has to not
// break the row-span computation below.
static NSUInteger TXCellCountOfString(NSString *string) {
    __block NSUInteger cells = 0;
    [string enumerateSubstringsInRange:NSMakeRange(0, string.length)
                               options:NSStringEnumerationByComposedCharacterSequences
                            usingBlock:^(NSString *substring, NSRange range, NSRange enclosing, BOOL *stop) {
        (void)range; (void)enclosing; (void)stop;
        uint32_t scalar = 0;
        if (substring.length > 0) {
            unichar c0 = [substring characterAtIndex:0];
            if (c0 >= 0xD800 && c0 <= 0xDBFF && substring.length > 1) {
                unichar c1 = [substring characterAtIndex:1];
                scalar = 0x10000 + ((uint32_t)(c0 - 0xD800) << 10) + (uint32_t)(c1 - 0xDC00);
            } else {
                scalar = c0;
            }
        }
        BOOL wide = (scalar >= 0x1100 && scalar <= 0x115F) ||
                    (scalar >= 0x2E80 && scalar <= 0x9FFF) ||
                    (scalar >= 0xA000 && scalar <= 0xA4CF) ||
                    (scalar >= 0xAC00 && scalar <= 0xD7A3) ||
                    (scalar >= 0xF900 && scalar <= 0xFAFF) ||
                    (scalar >= 0xFE30 && scalar <= 0xFE6F) ||
                    (scalar >= 0xFF00 && scalar <= 0xFF60) ||
                    (scalar >= 0x1F300 && scalar <= 0x1F9FF) ||
                    (scalar >= 0x20000 && scalar <= 0x3FFFD);
        cells += wide ? 2 : 1;
    }];
    return cells;
}

// The character offset in a row of the composed character
// holding cell column `col` (the row's length past its end).
static NSUInteger TXCharOffsetForCellColumn(NSString *row, NSUInteger col) {
    __block NSUInteger cells = 0;
    __block NSUInteger offset = row.length;
    [row enumerateSubstringsInRange:NSMakeRange(0, row.length)
                            options:NSStringEnumerationByComposedCharacterSequences
                         usingBlock:^(NSString *substring, NSRange range, NSRange enclosing, BOOL *stop) {
        (void)enclosing;
        if (cells >= col) {
            offset = range.location;
            *stop = YES;
            return;
        }
        cells += TXCellCountOfString(substring);
        if (cells > col) {
            offset = range.location;
            *stop = YES;
        }
    }];
    return offset;
}

// The visible screen as logical lines with their viewport-row
// spans. Ghostty already joined the soft wraps (see
// tx_visibleLogicalLineTexts), so each line's text is final; what
// the tap mapping still needs is which viewport rows a line
// covers. A wrapped row holds exactly _viewportColumns cells and
// the final row holds the remainder, so a line of C cells spans
// ceil(C / columns) rows (one row minimum, for a blank line).
// Each line carries one segment per spanned row — the row index
// and the cell offset where that row starts in the line — so a
// (row, column) tap maps to a cell offset, then to a character
// offset in the line text.
- (NSArray<NSDictionary *> *)tx_logicalLines {
    if (_viewportColumns == 0) return @[];
    NSArray<NSString *> *texts = [self tx_visibleLogicalLineTexts];
    NSMutableArray<NSDictionary *> *lines = [NSMutableArray array];
    NSUInteger startRow = 0;
    for (NSString *text in texts) {
        NSUInteger cells = TXCellCountOfString(text);
        NSUInteger span = (cells + _viewportColumns - 1) / _viewportColumns;
        if (span == 0) span = 1;
        NSMutableArray<NSDictionary *> *segments = [NSMutableArray array];
        for (NSUInteger k = 0; k < span; k++) {
            [segments addObject:@{ @"row": @(startRow + k),
                                   @"cellStart": @(k * _viewportColumns) }];
        }
        [lines addObject:@{ @"text": text, @"segments": [segments copy] }];
        startRow += span;
    }
    return lines;
}

// The visible screen split into viewport rows: each logical
// line's segments become the row strings they occupy, so index
// r is exactly what viewport row r shows. The sidebar backdrop
// renders these at the grid's own cell geometry, which keeps
// the blurred text aligned with the terminal behind the panel.
- (NSArray<NSString *> *)visibleScreenRowTexts {
    if (!_surface || _viewportColumns == 0 || _viewportRows == 0) return @[];
    NSMutableArray<NSString *> *rows = [NSMutableArray arrayWithCapacity:_viewportRows];
    for (NSUInteger i = 0; i < _viewportRows; i++) [rows addObject:@""];
    for (NSDictionary *line in [self tx_logicalLines]) {
        NSString *text = line[@"text"];
        for (NSDictionary *segment in line[@"segments"]) {
            NSUInteger row = [segment[@"row"] unsignedIntegerValue];
            if (row >= _viewportRows) continue;
            NSUInteger cellStart = [segment[@"cellStart"] unsignedIntegerValue];
            NSUInteger start = TXCharOffsetForCellColumn(text, cellStart);
            NSUInteger end = TXCharOffsetForCellColumn(text, cellStart + _viewportColumns);
            rows[row] = [text substringWithRange:NSMakeRange(start, end - start)];
        }
    }
    return rows;
}

// The longest prefix of a detector match that is a valid link
// (RFC 3986 character rules). NSDataDetector over-matches when
// text follows a URL with no space: it swallowed a following
// "[09:39:32.450]" log timestamp into a pairing URL's fragment,
// and the pairing page rejected the token. So the match is
// bounded here: it ends at the first character outside the URL
// set — unreserved, sub-delims, and ": @ / ? # %" — with "["
// and "]" allowed only inside the authority (an IPv6 literal),
// never in a path, query, or fragment. Trailing prose
// punctuation and unbalanced closers are trimmed, as is a
// dangling "%" or half a percent-encoding. The captured link is
// exactly the link, nothing after it.
static NSString *TXBoundedLinkString(NSString *candidate) {
    NSUInteger length = candidate.length;
    if (length == 0) return candidate;
    // The authority region: after "://" up to the first "/", "?",
    // or "#". No "://" (an email), no authority, no brackets.
    NSRange scheme = [candidate rangeOfString:@"://"];
    NSUInteger authorityStart = NSNotFound;
    NSUInteger authorityEnd = NSNotFound;
    if (scheme.location != NSNotFound) {
        authorityStart = scheme.location + scheme.length;
        authorityEnd = length;
        for (NSUInteger i = authorityStart; i < length; i++) {
            unichar c = [candidate characterAtIndex:i];
            if (c == '/' || c == '?' || c == '#') {
                authorityEnd = i;
                break;
            }
        }
    }
    static NSCharacterSet *allowedSet = nil;
    static NSCharacterSet *alphanumericSet = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        allowedSet = [NSCharacterSet characterSetWithCharactersInString:
            @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~!$&'()*+,;=:@/?#%"];
        alphanumericSet = [NSCharacterSet alphanumericCharacterSet];
    });
    NSUInteger end = 0;
    NSUInteger i = 0;
    while (i < length) {
        NSRange composed = [candidate rangeOfComposedCharacterSequenceAtIndex:i];
        unichar c = [candidate characterAtIndex:i];
        BOOL ok;
        if (c < 0x80) {
            ok = [allowedSet characterIsMember:c];
            if (!ok && (c == '[' || c == ']') &&
                authorityStart != NSNotFound &&
                i >= authorityStart && i < authorityEnd) {
                ok = YES;
            }
        } else {
            ok = [alphanumericSet characterIsMember:c];
        }
        if (!ok) break;
        i = composed.location + composed.length;
        end = i;
    }
    NSString *bounded = [candidate substringToIndex:end];
    // Trim trailing prose punctuation and unbalanced closers.
    static NSCharacterSet *trimSet = nil;
    static dispatch_once_t trimOnceToken;
    dispatch_once(&trimOnceToken, ^{
        trimSet = [NSCharacterSet characterSetWithCharactersInString:@".,;:!?'\""];
    });
    while (bounded.length > 0) {
        unichar last = [bounded characterAtIndex:bounded.length - 1];
        if ([trimSet characterIsMember:last]) {
            bounded = [bounded substringToIndex:bounded.length - 1];
            continue;
        }
        unichar opener = 0;
        if (last == ')') opener = '(';
        else if (last == ']') opener = '[';
        else if (last == '}') opener = '{';
        if (opener == 0) break;
        NSUInteger opens = 0, closes = 0;
        for (NSUInteger j = 0; j < bounded.length; j++) {
            unichar c = [bounded characterAtIndex:j];
            if (c == opener) opens++;
            else if (c == last) closes++;
        }
        if (closes <= opens) break;
        bounded = [bounded substringToIndex:bounded.length - 1];
    }
    // A dangling "%" or half a percent-encoding at the end.
    if ([bounded hasSuffix:@"%"]) {
        bounded = [bounded substringToIndex:bounded.length - 1];
    } else if (bounded.length >= 2 &&
               [bounded characterAtIndex:bounded.length - 2] == '%') {
        unichar last = [bounded characterAtIndex:bounded.length - 1];
        BOOL hex = (last >= '0' && last <= '9') ||
                   (last >= 'a' && last <= 'f') ||
                   (last >= 'A' && last <= 'F');
        if (hex) bounded = [bounded substringToIndex:bounded.length - 2];
    }
    return bounded;
}

// Link matches in a logical line (NSDataDetector: URLs and
// emails, fragments included), each bounded to the link itself
// (TXBoundedLinkString), as {range, text} pairs in order. The
// range covers the bounded text, so a tap past the link's real
// end never counts as a tap on the link.
static NSArray<NSDictionary *> *TXLinkMatchesInLine(NSString *line) {
    if (line.length == 0) return @[];
    static NSDataDetector *detector = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        detector = [NSDataDetector dataDetectorWithTypes:NSTextCheckingTypeLink error:nil];
    });
    if (!detector) return @[];
    NSMutableArray<NSDictionary *> *matches = [NSMutableArray array];
    for (NSTextCheckingResult *match in [detector matchesInString:line options:0 range:NSMakeRange(0, line.length)]) {
        if (match.resultType != NSTextCheckingTypeLink) continue;
        NSString *text = TXBoundedLinkString([line substringWithRange:match.range]);
        if (text.length == 0) continue;
        NSRange range = NSMakeRange(match.range.location, text.length);
        [matches addObject:@{ @"range": [NSValue valueWithRange:range], @"text": text }];
    }
    return matches;
}

// The text fallback for the link probe: map the tap to a cell,
// locate it in its logical line, and return the link whose span
// holds the tapped cell. Nil when the geometry is unknown (no
// cell size reported yet) or no link holds the cell.
- (NSString *)tx_linkURLFromScreenTextAtPoint:(CGPoint)point {
    if (_viewportColumns == 0 || _viewportRows == 0) return nil;
    CGFloat scale = [UIScreen mainScreen].scale;
    if (scale <= 0) return nil;
    CGFloat wPx = _syncedSizePt.width * scale;
    CGFloat hPx = _syncedSizePt.height * scale;
    if (wPx <= 0 || hPx <= 0) {
        wPx = _lastSizePx.width;
        hPx = _lastSizePx.height;
    }
    if (wPx <= 0 || hPx <= 0) return nil;
    CGFloat cellW = _cellWidthPx > 0 ? (CGFloat)_cellWidthPx : wPx / (CGFloat)_viewportColumns;
    CGFloat cellH = _cellHeightPx > 0 ? (CGFloat)_cellHeightPx : 0;
    CGFloat fractionPx = 0;
    ghostty_surface_smooth_scroll_s state;
    memset(&state, 0, sizeof(state));
    ghostty_surface_smooth_scroll(_surface, &state);
    if (state.available) {
        if (cellH <= 0 && state.cell_height > 0) cellH = (CGFloat)state.cell_height;
        fractionPx = (CGFloat)state.fraction;
    }
    if (cellH <= 0) cellH = hPx / (CGFloat)_viewportRows;
    if (cellW <= 0 || cellH <= 0) return nil;
    // Ghostty balances its window padding, so the leftover
    // pixels split evenly on both sides; half the leftover is
    // the padding estimate. It is a few pixels either way, well
    // under a cell.
    CGFloat padL = MAX(0, (wPx - cellW * (CGFloat)_viewportColumns) / 2);
    CGFloat padT = MAX(0, (hPx - cellH * (CGFloat)_viewportRows) / 2);
    CGFloat xPx = point.x * scale;
    CGFloat yPx = point.y * scale + fractionPx;
    NSInteger col = (NSInteger)floor((xPx - padL) / cellW);
    NSInteger row = (NSInteger)floor((yPx - padT) / cellH);
    col = MAX(0, MIN(col, (NSInteger)_viewportColumns - 1));
    row = MAX(0, MIN(row, (NSInteger)_viewportRows - 1));
    for (NSDictionary *line in [self tx_logicalLines]) {
        for (NSDictionary *segment in line[@"segments"]) {
            if ([segment[@"row"] integerValue] != row) continue;
            NSUInteger cellOffset = [segment[@"cellStart"] unsignedIntegerValue] + (NSUInteger)col;
            NSUInteger offsetInLine = TXCharOffsetForCellColumn(line[@"text"], cellOffset);
            for (NSDictionary *match in TXLinkMatchesInLine(line[@"text"])) {
                NSRange range = [match[@"range"] rangeValue];
                if (offsetInLine >= range.location && offsetInLine < range.location + range.length) {
                    return match[@"text"];
                }
            }
            return nil;
        }
    }
    return nil;
}

// The http/https URLs on the visible screen, in reading order,
// duplicates removed (see the header).
- (NSArray<NSString *> *)visibleLinkURLs {
    NSMutableArray<NSString *> *urls = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSDictionary *line in [self tx_logicalLines]) {
        for (NSDictionary *match in TXLinkMatchesInLine(line[@"text"])) {
            NSString *text = match[@"text"];
            NSString *lower = text.lowercaseString;
            if (![lower hasPrefix:@"http://"] && ![lower hasPrefix:@"https://"]) continue;
            if ([seen containsObject:text]) continue;
            [seen addObject:text];
            [urls addObject:text];
        }
    }
    return urls;
}

// The action callback is a C function, so it cannot touch the
// ivar directly (it is @protected); it stores through here.
- (void)tx_setHoveredLinkURL:(NSString *)url {
    _hoveredLinkURL = url;
}

- (void)tx_setCellSizeWidth:(uint32_t)width height:(uint32_t)height {
    _cellWidthPx = width;
    _cellHeightPx = height;
}

// The point as the engine sees it: with the part of a row a
// viewport resting between rows is drawn above the engine's rows
// (the smooth-scroll fraction, in pixels) added to y, the way
// libghostty-spm's surfacePoint does. Ghostty's posToViewport
// does not account for the fraction, so without this a tap or
// selection while scrolled mid-row lands a fraction of a row
// off. At the bottom the fraction is zero, so this is the
// identity there.
- (CGPoint)tx_surfacePoint:(CGPoint)point {
    if (!_surface) return point;
    ghostty_surface_smooth_scroll_s state;
    memset(&state, 0, sizeof(state));
    ghostty_surface_smooth_scroll(_surface, &state);
    if (!state.available || state.fraction == 0) return point;
    CGFloat scale = [UIScreen mainScreen].scale;
    if (scale <= 0) return point;
    point.y += (CGFloat)state.fraction / scale;
    return point;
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
