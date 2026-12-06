// TXGhosttyView - the terminal surface, now Ghostty (libghostty) instead
// of the hand-rolled vt.c + UITextView.
//
// Ghostty owns the whole terminal: the VT parser, the grid, the
// colours, the cursor blink, the scrollback, and the Metal rendering.
// This view only provides the UIView Ghostty renders into, feeds it
// the guest's console bytes, and forwards input (typed text, key-row
// keys, paste) into it. The guest I/O stays host-managed: bytes the
// terminal wants to send to the guest arrive on onOutput, and the
// controller sends them with KernEngine sendConsoleInput:.
//
// All Ghostty calls run on the main thread. Ghostty invokes the
// receive_buffer / receive_resize / wakeup / clipboard callbacks from
// its own threads; those callbacks bounce to the main queue before
// touching this view or the output block.
//
// Lifecycle: the app is created in init (it needs no view). The
// surface is created lazily on the first layout with non-zero bounds
// (Ghostty sizes the grid from the view, so a zero-size surface
// would start 0x0). Guest output fed before the surface is sized is
// buffered and flushed once it is. The display link ticks the app
// while the view is in a window; the surface is freed in dealloc.
// SPDX-License-Identifier: GPL-2.0-or-later
#import <UIKit/UIKit.h>

// Static library: GHOSTTY_API must be a no-op (see ghostty.h).
#define GHOSTTY_STATIC
#import <libghostty/ghostty.h>

@interface TXGhosttyView : UIView

// Bytes the terminal wants to send to the guest (typed text, key
// sequences, paste). Called on the main thread. The controller sets
// this to forward to KernEngine sendConsoleInput:.
@property (nonatomic, copy) void (^onOutput)(NSData *data);

// Fired on the main thread when the terminal rings the bell (BEL).
// The controller sets this to the haptic.
@property (nonatomic, copy) void (^onBell)(void);

// Find in scrollback: Ghostty reports search state back through
// the runtime action callback — START_SEARCH (the needle),
// SEARCH_TOTAL (match count) and SEARCH_SELECTED (the selected
// match, 0-based), END_SEARCH when the search ends — and the
// search itself runs through binding actions (see startSearch:).
// The block fires on the main thread. The count is real, from
// Ghostty: no fallback counting is needed.
typedef NS_ENUM(NSInteger, TXGhosttySearchEvent) {
    TXGhosttySearchEventStarted,
    TXGhosttySearchEventEnded,
    TXGhosttySearchEventTotal,
    TXGhosttySearchEventSelected,
};
@property (nonatomic, copy, nullable) void (^onSearchEvent)(TXGhosttySearchEvent event, ssize_t value, NSString * _Nullable needle);

// Fired on the main thread when Ghostty asks for confirmation
// before a guest-initiated clipboard read (OSC 52 / Kitty read):
// the guest program wants to see the host pasteboard. The
// controller shows an alert; on Allow it calls
// tx_completeClipboardRead:, on Deny tx_denyClipboardRead:.
// User-initiated paste (kind PASTE) never reaches this block —
// the user pressed paste, so it is auto-allowed. The request
// pointer is valid until it is completed or denied.
@property (nonatomic, copy) void (^onClipboardReadRequest)(void *request, ghostty_clipboard_request_e kind, NSString * _Nullable name);

// Fired on the main thread when Ghostty reports a new grid size
// (the receive_resize callback, via tx_setViewportColumns:). The
// controller forwards it to the guest as a live winsize push, the
// way Swipterm's resize callback reaches its guest pty: every
// grid resize — a pinch zoom changing the font size, a rotation,
// the keyboard showing — sends the new rows/cols to the guest
// bridge, so bash/vim/t3 reflow instead of laying out for the old
// width and cutting text off at the right edge.
@property (nonatomic, copy) void (^onViewportSizeChange)(uint16_t cols, uint16_t rows);

// The viewport Ghostty last reported via receive_resize: the grid
// size the guest's programs should lay out for. 0 until the first
// resize (the surface has not been sized yet).
@property (nonatomic, readonly) uint16_t viewportColumns;
@property (nonatomic, readonly) uint16_t viewportRows;

// The row a fresh prompt opens on after a clear: the boot
// prompt row, the first row fully below the top chrome (the
// floating panel/+ buttons), so `clear` puts the prompt where
// the boot prompt opens — near the top, clear of the status
// bar — not at the bottom above the key row. The controller
// sets it from its tx_bootPromptRow and refreshes it on layout
// and on every grid resize. 0 means unset: the view then
// computes the same row itself (safe-area top + 60 over the
// live row height), so the padding is never wrong.
@property (nonatomic) NSUInteger clearPromptRow;

// Guest console bytes into the terminal. Safe before the surface
// exists: they are buffered and flushed once it is sized. A
// primary-screen clear in the stream (the `clear` command,
// Ctrl+L) is padded with a cursor-down to clearPromptRow, so
// the shell's fresh prompt lands on the boot row below the top
// buttons instead of behind the status bar; the alternate
// screen is never padded (see tx_transformedOutput: in the
// implementation).
- (void)feedGuestOutput:(NSData *)data;

// Host-generated terminal control bytes (the boot clear and its
// prompt-row repositioning): written exactly as given, without
// the guest clear handling, so the boot prompt keeps opening
// below the top buttons.
- (void)feedHostOutput:(NSData *)data;

// Guest console bytes that are history, not live output (the boot
// log replayed when the terminal first appears). Parsed the same
// way, but the replies the bytes would trigger — device attributes,
// status and cursor reports, OSC colour queries, title reports —
// are dropped: those queries were answered when the bytes were
// live, and a second answer reaches the shell as typed input.
// Same buffering as feedGuestOutput before the surface is sized.
- (void)feedGuestOutputReplay:(NSData *)data;

// Typed text (from the hidden input field) into the terminal, on
// the key path like libghostty-spm's sendTypedText: a key event
// with keycode 0xFFFF (unidentified) and the text, so Ghostty
// encodes it as keystrokes. NOT the text path (sendText:), which
// Ghostty treats as a paste and wraps in bracketed paste.
- (void)sendTypedText:(NSString *)text mods:(ghostty_input_mods_e)mods;

// Raw text into the terminal on the text path: Ghostty treats it
// as a paste. Only for key-row byte sequences and control bytes,
// never for typed letters (see sendTypedText:).
- (void)sendText:(NSString *)text;

// A special key (arrows, Esc, Tab, Backspace, Enter) with the
// Ghostty modifier mask (GHOSTTY_MODS_CTRL / GHOSTTY_MODS_ALT for
// the latched key-row modifiers).
- (void)sendKey:(ghostty_input_key_e)key mods:(ghostty_input_mods_e)mods;

// A paste (clipboard text) into the terminal. Ghostty wraps it in
// bracketed paste when the terminal has that mode on.
- (void)pasteText:(NSString *)text;

// Complete a clipboard read request with the host pasteboard's
// contents (the user allowed it). Deny it instead with
// tx_denyClipboardRead:. Both are called by the controller from
// the clipboard-read confirmation alert.
- (void)tx_completeClipboardRead:(void *)request;
- (void)tx_denyClipboardRead:(void *)request;

// Set the font size absolutely (Settings stepper), via Ghostty's
// set_font_size binding action. Clamped to Termux's 4-256 pt and
// persisted, like the pinch zoom.
- (void)setFontSize:(CGFloat)size;

// Find in scrollback, through Ghostty's search binding actions
// (Swipterm's TerminalSearch does the same): startSearch: sends
// "search:<needle>" (an empty needle clears the search),
// endSearch sends "end_search", and the navigate methods send
// "navigate_search:next/previous". No-ops before the surface
// exists. Needles over 512 chars are truncated, Swipterm's cap.
- (void)startSearch:(NSString *)needle;
- (void)endSearch;
- (void)navigateSearchNext;
- (void)navigateSearchPrevious;

// The grid ends above the key row by this many points, so the
// prompt (the grid's last row) stays readable above it instead of
// sitting behind the key row. This was removed in 8d9ebc3 so text
// could scroll behind the key row and show through its glass, but
// the prompt at rest then sits on the grid's last row behind the
// key row — cut off, not just dimmed — and a pinch zoom that
// reflows the grid lands the prompt there with no way back, because
// Ghostty's viewport cannot show empty space below the last row
// (the smooth-scroll position is clamped to the grid and the
// fraction is forced to zero at the bottom, Patches/ghostty/0022).
// Holding the prompt above the key row while text goes behind it
// would need a viewport bottom inset in Ghostty itself (a
// libghostty change, which the user declined); with stock Ghostty
// the app-side inset is the only way the prompt is visible at
// rest. The trade-off is stated plainly: with the inset, no text
// goes behind the key row at all — the scrollback ends above it,
// and the bottom fade is a scroll edge effect there, not a
// see-through strip. The controller sets it from the toolbar's
// top in viewDidLayoutSubviews, so the grid tracks the key row
// while the keyboard animates.
@property (nonatomic) CGFloat surfaceBottomInset;

// Whether the viewport is at the bottom of the scrollback (the
// prompt is on screen). YES when there is no scrollback to
// scroll (the surface is not ready or nothing is above the
// viewport). The controller's exit drag only fires here.
- (BOOL)isScrolledToBottom;

// Jump the viewport to the bottom of the scrollback, so a paste
// (or new output) lands where it is visible instead of off-screen
// while the user is scrolled back into history.
- (void)scrollToBottom;

// Reload the Ghostty config on the live surface, so a color theme
// picked in Settings applies at once, without relaunching: a fresh
// config is built from the live config file and pushed with
// ghostty_app_update_config. If there is no surface yet, the config
// file is already rewritten and the next launch picks the theme up.
- (void)reloadConfig;

// Whether the surface is focused (cursor shown). Set NO when the
// terminal screen goes away; YES while it is on screen.
- (void)setFocused:(BOOL)focused;

// The sidebar is open over the terminal: pause the tick link so
// Ghostty stops rendering full frames underneath it, and resume
// when the sidebar closes. The controller calls this from
// setSidebarVisible:. This pauses the display link (and skips the
// draw in the tick) only; it does not use
// ghostty_surface_set_occlusion, whose semantics are unverified.
- (void)setCovered:(BOOL)covered;

// The visible screen's plain text (viewport only, not the
// scrollback), for the Copy button. Empty when the surface is not
// ready yet.
- (NSString *)visibleScreenText;

// The visible screen as one string per viewport row (exactly
// viewportRows entries, index = viewport row; wrapped logical
// lines split at the column boundary), for rendering a backdrop
// aligned with the terminal grid. Empty when the surface is not
// ready yet.
- (NSArray<NSString *> *)visibleScreenRowTexts;

// The swipe-to-scroll pan (one finger, scrolls the scrollback),
// exposed so the controller can gate it on the long-press
// selection gesture: a hold-and-drag must extend the selection,
// not scroll.
@property (nonatomic, readonly) UIPanGestureRecognizer *scrollPanGestureRecognizer;

// Stop a flick's scroll momentum, e.g. when a pinch or a long
// press begins: a fling must not keep scrolling underneath the
// new gesture. The controller calls this from
// onLongPressTerminal:.
- (void)stopScrollMomentum;

// The URL of the link under the point, or nil when there is none.
// Ghostty auto-detects links in the output as it appears — a tool
// printing a pairing URL (http://127.0.0.1:3773/pair#token=...)
// becomes a link the moment it is printed, no tap needed first —
// and reports the link under the mouse through the mouse_over_link
// action. This probes it the way libghostty-spm's hoveringLink
// does: the pointer comes in from off the view (-1,-1) and leaves
// again, because Ghostty only looks for a link when the pointer
// reaches another cell and its apprt drops a move of under a
// pixel. A no-op (nil) while the mouse is captured: the guest app
// owns the mouse then, and a probe would move its pointer. View
// points, like selectWordAtPoint: (the surface converts them with
// the content scale).
//
// When the Ghostty probe finds nothing, a text fallback runs: the
// point is mapped to a grid cell from the cell size Ghostty
// reports, the cell is located in its logical line (Ghostty's
// formatter joins soft wraps), and the URL whose span holds the
// tapped cell wins. The probe's chain
// (mods, the link-refresh gate, the preview gate, the action) can
// fail silently; the fallback cannot — it reads the same text the
// user sees, fragment included.
- (NSString *)linkURLAtPoint:(CGPoint)point;

// The http/https URLs on the visible screen, in reading order,
// duplicates removed. Ghostty's formatter joins soft-wrapped rows,
// so a pairing URL split across two rows reads whole, fragment
// included, and each match is bounded to the link itself. The
// controller's auto-capture scans this after output settles: a
// tool printing a pairing URL surfaces the Open URL sheet without
// a tap, the way Swipterm's sheet pops when its guest opens a URL.
- (NSArray<NSString *> *)visibleLinkURLs;

// Text selection, Ghostty's native mouse selection. The highlight
// is rendered by Ghostty itself in the Metal layer, so it matches
// the terminal and follows the scrollback; there is no UIKit
// overlay to drift. Long press selects the word under the finger;
// dragging after it extends the selection.
- (BOOL)hasSelection;
// The selected text, or nil when there is no selection. Covers
// the scrollback the user scrolled to, not just the visible
// screen: the selection lives in the terminal's pages.
- (NSString *)selectedText;
// The guest app is tracking the mouse (a full-screen app with
// mouse reporting on). Ghostty forwards mouse events to the guest
// then and does no selection of its own.
- (BOOL)isMouseCaptured;
// Double-click at the point: two press/release pairs in one turn,
// inside Ghostty's 500 ms click interval, so the second press
// counts as click 2 and selects the word (or the URL) under the
// finger. The second press is left HELD (no release) so a drag
// after the long press extends the selection instead of starting
// a new one.
- (void)selectWordAtPoint:(CGPoint)point;
// Move the mouse while the button is held, extending the
// selection to the point.
- (void)extendSelectionToPoint:(CGPoint)point;
// Release the button, finalizing the selection. The selection
// stays highlighted after the release.
- (void)endSelectionDrag;
// Clear the selection with a click, which is how Ghostty clears
// it (a click ends any selection). A no-op when there is no
// selection, and a no-op while the mouse is captured: the click
// would reach the guest app, and there is no non-mouse clear in
// the C API, so the selection simply stays until the guest
// releases the mouse.
- (void)clearSelection;
// A single click at the point (Swipterm's tap rule: the tap sends
// the terminal click before the keyboard is toggled, so a TUI
// sees click-to-move). The caller gates it on the mouse being
// captured, so a tap in the shell does not send a stray click;
// while the mouse is captured the click reaches the guest app.
- (void)clickAtPoint:(CGPoint)point;

@end
