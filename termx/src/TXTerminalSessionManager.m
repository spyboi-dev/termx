// TXTerminalSessionManager - see the header.
// SPDX-License-Identifier: GPL-2.0-or-later
#import "TXTerminalSessionManager.h"
#import "TXGhosttyView.h"
#import "TXTerminalShortcut.h"
#import "KernEngine.h"

@implementation TXTerminalSession

- (instancetype)initWithTmuxName:(NSString *)tmuxName displayName:(NSString *)displayName {
    self = [super init];
    if (self) {
        _tmuxName = [tmuxName copy];
        _displayName = [displayName copy];
    }
    return self;
}

@end

// NSUserDefaults key for the next tmux window number. Persisted so
// window names never collide across app relaunches over a persisted
// guest (a "termx" session from a previous launch may still exist).
static NSString * const kTXNextTmuxWindowKey = @"termx.nextTmuxWindow";
// First window number for a new window (termx-1 is the session's
// initial window).
static const NSInteger kTXFirstNewTmuxWindow = 2;
// Recent console text, kept across chunks so a phrase split by a
// chunk boundary is still matched. Capped: far larger than any
// marker plus the tmux redraw between the start command's echo and
// the prompt that follows it, so a long session cannot grow it
// without bound.
static const NSUInteger kTXConsoleTailCap = 8192;

@implementation TXTerminalSessionManager {
    NSMutableArray<TXTerminalSession *> *_sessions;
    NSUInteger _currentIndex;
    BOOL _tmuxStarted;
    BOOL _tmuxStartPending;
    NSMutableString *_tmuxOutputTail;
    // A shortcut waiting for its new window to settle at a prompt.
    // The command is typed only once the window is observed at a
    // prompt (flushPendingShortcutIfSettled); a window that never
    // settles never gets it. The window name is the flush's
    // identity: if the user switches away, the flush waits for the
    // switch back instead of typing into the wrong window, and if
    // the window closes, the pending shortcut is dropped.
    TXTerminalShortcut *_pendingShortcut;
    NSString *_pendingShortcutWindowName;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _sessions = [NSMutableArray arrayWithObject:
            [[TXTerminalSession alloc] initWithTmuxName:@"termx-1" displayName:@"iphone"]];
        _currentIndex = 0;
        _tmuxStarted = NO;
        _tmuxStartPending = NO;
        _tmuxOutputTail = [NSMutableString string];
    }
    return self;
}

- (NSArray<TXTerminalSession *> *)sessions {
    return [_sessions copy];
}

- (NSUInteger)currentIndex {
    return _currentIndex;
}

- (TXTerminalSession *)currentSession {
    if (_currentIndex < _sessions.count) return _sessions[_currentIndex];
    return _sessions.firstObject;
}

- (BOOL)tmuxStarted {
    return _tmuxStarted;
}

- (BOOL)tmuxStartPending {
    return _tmuxStartPending;
}

// Display names are positional: the first session is "iphone", the
// rest "iphone 2", "iphone 3", ... Rebuilt whenever the list
// changes, so closing a window renumbers the survivors.
- (void)rebuildDisplayNames {
    NSMutableArray<TXTerminalSession *> *rebuilt = [NSMutableArray arrayWithCapacity:_sessions.count];
    for (NSUInteger i = 0; i < _sessions.count; i++) {
        NSString *display = (i == 0) ? @"iphone"
            : [NSString stringWithFormat:@"iphone %lu", (unsigned long)(i + 1)];
        [rebuilt addObject:[[TXTerminalSession alloc]
            initWithTmuxName:_sessions[i].tmuxName displayName:display]];
    }
    _sessions = rebuilt;
}

- (void)notifyUpdate {
    if ([self.delegate respondsToSelector:@selector(sessionManagerDidUpdateSessions:)]) {
        [self.delegate sessionManagerDidUpdateSessions:self];
    }
}

- (void)showAlertWithTitle:(NSString *)title message:(NSString *)message {
    if ([self.delegate respondsToSelector:@selector(sessionManager:showAlertWithTitle:message:)]) {
        [self.delegate sessionManager:self showAlertWithTitle:title message:message];
    }
}

// The next unique tmux window name, from the persisted counter.
// A candidate already held by the manager is skipped: the counter
// resets when NSUserDefaults is wiped (reinstall), and the stored
// value advances past every skipped name so the same candidate is
// not offered again. Names live in a persisted tmux session but
// unknown to a fresh manager still cannot be seen — there is no
// guest query channel — so this only covers what the manager holds.
- (NSString *)nextTmuxWindowName {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSInteger next = [defaults integerForKey:kTXNextTmuxWindowKey];
    if (next < kTXFirstNewTmuxWindow) next = kTXFirstNewTmuxWindow;
    NSString *candidate = nil;
    while (YES) {
        candidate = [NSString stringWithFormat:@"termx-%ld", (long)next];
        next++;
        BOOL taken = NO;
        for (TXTerminalSession *session in _sessions) {
            if ([session.tmuxName isEqualToString:candidate]) { taken = YES; break; }
        }
        if (!taken) break;
    }
    [defaults setInteger:next forKey:kTXNextTmuxWindowKey];
    return candidate;
}

// A tmux command through the command prompt: prefix (Ctrl-B), then
// ":" + the command as typed text, then Enter. The prompt is tmux
// UI, so it reaches tmux even inside a full-screen app, and never
// lands in the shell. Typed text (not the paste path): the paste
// path would wrap the command in bracketed paste.
- (void)sendTmuxCommandPrompt:(NSString *)command {
    if (!self.output) return;
    [self.output sendKey:GHOSTTY_KEY_B mods:GHOSTTY_MODS_CTRL];
    [self.output sendTypedText:[@":" stringByAppendingString:command] mods:GHOSTTY_MODS_NONE];
    [self.output sendKey:GHOSTTY_KEY_ENTER mods:GHOSTTY_MODS_NONE];
}

- (BOOL)isShellAtPrompt {
    NSString *screen = [self.output visibleScreenText] ?: @"";
    // The visible screen ends at the prompt when the shell is idle:
    // the last line is "termx@iphone:<dir>$ " (or "# " as root).
    // Trim the trailing whitespace first: the prompt's trailing
    // space is part of it.
    NSString *trimmed = [screen stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSArray<NSString *> *lines = [trimmed componentsSeparatedByString:@"\n"];
    NSString *last = lines.lastObject ?: @"";
    return [last containsString:@"termx@iphone:"] &&
        ([last hasSuffix:@"$"] || [last hasSuffix:@"#"]);
}

// The guest is up as far as the engine knows (KernEngine state,
// the same state the startup screen reads). Suspended counts: the
// guest resumes on foreground.
- (BOOL)isGuestAlive {
    TermXState state = [KernEngine shared].state;
    return state == TermXStateRunning || state == TermXStateSuspended;
}

// tmux is still there as far as the manager knows: it was started
// and never reset, and the guest is up. This cannot see a user
// typing `exit` inside tmux — there is no guest query channel —
// so a fully dead tmux still passes; the dead-window prune in
// checkConsoleOutputForTmuxFailure: is the only way back to truth
// there.
- (BOOL)isTmuxAlive {
    return _tmuxStarted && [self isGuestAlive];
}

- (BOOL)createSession {
    return [self createSessionWithPendingShortcut:nil];
}

- (BOOL)createSessionWithShortcut:(TXTerminalShortcut *)shortcut {
    if (!shortcut) return NO;
    return [self createSessionWithPendingShortcut:shortcut];
}

// The shared creation body. A nil shortcut is the plain +
// path; a shortcut arms the pending-shortcut flush for the new
// window (its command types only once the window is observed at
// a prompt — see flushPendingShortcutIfSettled).
- (BOOL)createSessionWithPendingShortcut:(TXTerminalShortcut *)shortcut {
    if (!self.output) return NO;
    if (_tmuxStartPending) {
        // A start is still in flight: a second + would race the
        // first command and create a phantom window. Ignore the
        // tap until the pending start resolves. Unless the guest
        // has since died, in which case the start can never
        // resolve: drop the flag so the liveness guard below can
        // report it instead of leaving + dead until a reboot.
        if (![self isGuestAlive]) {
            _tmuxStartPending = NO;
            // The start can never resolve, so a shortcut waiting
            // on it is dropped with it: it must not flush into a
            // later, unrelated window.
            _pendingShortcut = nil;
            _pendingShortcutWindowName = nil;
        } else {
            return NO;
        }
    }
    if (!_tmuxStarted) {
        // First window: start tmux. This types a command into the
        // shell, so only do it at a prompt, or the text lands in
        // whatever app is running (vim would read it as commands).
        if (![self isShellAtPrompt]) {
            [self showAlertWithTitle:@"Not at the shell prompt"
                             message:@"Go to the shell prompt first, then tap + to open a second window."];
            return NO;
        }
        NSString *name = [self nextTmuxWindowName];
        // -A attaches to an existing "termx" session (a persisted
        // guest from a previous launch) instead of failing; the
        // new-window then opens on it. The new window is created
        // in the same command, so the attach lands on it.
        NSString *command = [NSString stringWithFormat:
            @"tmux new-session -A -s termx -n termx-1 \\; new-window -n %@", name];
        [self.output sendTypedText:command mods:GHOSTTY_MODS_NONE];
        [self.output sendKey:GHOSTTY_KEY_ENTER mods:GHOSTTY_MODS_NONE];
        // Fresh tail for this start: only output from this command
        // may settle or fail it. A stale "command not found" from
        // an earlier typo, or a stale prompt, must not revert the
        // new start or clear the flag before it resolves.
        [_tmuxOutputTail setString:@""];
        _tmuxStarted = YES;
        _tmuxStartPending = YES;
        // A shortcut waits on this window: its command types only
        // once the start is observed to settle (the flush gate in
        // checkConsoleOutputForTmuxFailure:).
        if (shortcut) {
            _pendingShortcut = shortcut;
            _pendingShortcutWindowName = name;
        }
        // The pending flag clears when the start is observed to
        // settle (see checkConsoleOutputForTmuxFailure:), not on
        // a timer: a slow guest must not lose the missing-tmux
        // detection to a fixed deadline.
        // Optimistic: the session is added now; the missing-tmux
        // detection below reverts it if tmux is not installed.
        [_sessions addObject:[[TXTerminalSession alloc] initWithTmuxName:name displayName:@""]];
        [self rebuildDisplayNames];
        _currentIndex = _sessions.count - 1;
        [self notifyUpdate];
        return YES;
    }
    // tmux is running: only add a window when the guest is up and
    // tmux is still there as far as the manager knows. A dead or
    // stopped guest would otherwise gain an optimistic phantom,
    // mirroring the first start's not-at-prompt guard.
    if (![self isTmuxAlive]) {
        [self showAlertWithTitle:@"Guest not running"
                         message:@"The guest isn't running, so a new window can't be opened right now."];
        return NO;
    }
    NSString *name = [self nextTmuxWindowName];
    [self sendTmuxCommandPrompt:[NSString stringWithFormat:@"new-window -n %@", name]];
    // Fresh tail for this window: only output from after the
    // new-window command may settle the pending shortcut. A stale
    // prompt line from the old window must not flush the command
    // into it before tmux has switched.
    [_tmuxOutputTail setString:@""];
    if (shortcut) {
        _pendingShortcut = shortcut;
        _pendingShortcutWindowName = name;
    }
    [_sessions addObject:[[TXTerminalSession alloc] initWithTmuxName:name displayName:@""]];
    [self rebuildDisplayNames];
    _currentIndex = _sessions.count - 1;
    [self notifyUpdate];
    return YES;
}

- (void)switchToSessionAtIndex:(NSUInteger)index {
    if (index >= _sessions.count) return;
    if (index == _currentIndex) return;
    _currentIndex = index;
    if (_tmuxStarted) {
        [self sendTmuxCommandPrompt:[NSString stringWithFormat:@"select-window -t %@",
            _sessions[index].tmuxName]];
    }
    [self notifyUpdate];
}

- (void)selectAdjacentSessionWithOffset:(NSInteger)offset {
    if (_sessions.count <= 1) return;
    NSInteger count = (NSInteger)_sessions.count;
    NSInteger next = ((NSInteger)_currentIndex + offset) % count;
    if (next < 0) next += count;
    [self switchToSessionAtIndex:(NSUInteger)next];
}

- (void)closeSessionAtIndex:(NSUInteger)index {
    if (_sessions.count <= 1) return; // the last session never closes
    if (index >= _sessions.count) return;
    NSString *name = _sessions[index].tmuxName;
    [self dropPendingShortcutForWindowNamed:name];
    [_sessions removeObjectAtIndex:index];
    [self rebuildDisplayNames];
    // tmux picks a window itself after a kill; select one
    // explicitly so host and tmux agree on the current window.
    // Prefer the session that was after the closed one, else the
    // last one.
    if (_currentIndex == index) {
        _currentIndex = MIN(index, _sessions.count - 1);
    } else if (_currentIndex > index) {
        _currentIndex -= 1;
    }
    if (_tmuxStarted) {
        [self sendTmuxCommandPrompt:[NSString stringWithFormat:@"kill-window -t %@", name]];
        [self sendTmuxCommandPrompt:[NSString stringWithFormat:@"select-window -t %@",
            _sessions[_currentIndex].tmuxName]];
    }
    [self notifyUpdate];
}

- (void)resetToSingleSession {
    // The guest rebooted (or tmux ended): the console is a plain
    // shell again, so the session list goes back to one.
    _sessions = [NSMutableArray arrayWithObject:
        [[TXTerminalSession alloc] initWithTmuxName:@"termx-1" displayName:@"iphone"]];
    _currentIndex = 0;
    _tmuxStarted = NO;
    _tmuxStartPending = NO;
    _pendingShortcut = nil;
    _pendingShortcutWindowName = nil;
    [_tmuxOutputTail setString:@""];
    [self notifyUpdate];
}

// Keep the recent console bytes as text, across chunks, so a
// phrase split by a chunk boundary is still matched. A chunk can
// split a multi-byte character; Latin-1 never fails and preserves
// the ASCII markers byte for byte.
- (void)appendToConsoleTail:(NSData *)data {
    if (!data.length) return;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text) {
        text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding] ?: @"";
    }
    [_tmuxOutputTail appendString:text];
    if (_tmuxOutputTail.length > kTXConsoleTailCap) {
        [_tmuxOutputTail deleteCharactersInRange:
            NSMakeRange(0, _tmuxOutputTail.length - kTXConsoleTailCap)];
    }
}

// A shell prompt line ("termx@iphone:<dir>$ " / "# ") in the tail
// from searchStart on. The line must end at the prompt: a line
// ending in command text is the typed command echoing, not a
// prompt, and a prompt split across chunks only matches once the
// tail holds the whole line. Factored out of
// tailShowsTmuxStartSettled so the shortcut flush can reuse the
// same line test on the whole tail.
- (BOOL)tailShowsShellPromptFromIndex:(NSUInteger)searchStart {
    if (searchStart >= _tmuxOutputTail.length) return NO;
    NSRange rest = NSMakeRange(searchStart, _tmuxOutputTail.length - searchStart);
    NSRange prompt = [_tmuxOutputTail rangeOfString:@"termx@iphone:" options:0 range:rest];
    if (prompt.location == NSNotFound) return NO;
    NSUInteger lineStart = NSMaxRange(prompt);
    NSRange lineRange = NSMakeRange(lineStart, _tmuxOutputTail.length - lineStart);
    NSRange newline = [_tmuxOutputTail rangeOfString:@"\n" options:0 range:lineRange];
    NSUInteger lineEnd = (newline.location == NSNotFound) ? _tmuxOutputTail.length : newline.location;
    NSString *lineRest = [_tmuxOutputTail substringWithRange:NSMakeRange(lineStart, lineEnd - lineStart)];
    NSString *trimmed = [lineRest stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return [trimmed hasSuffix:@"$"] || [trimmed hasSuffix:@"#"];
}

// The shell prompt, seen in the console bytes after the tmux
// start command's echo: the start has settled (tmux attached and
// the inner shell printed its prompt). The echo gates it: a prompt
// from before the tap (a late chunk) must not clear the flag, or
// a later "command not found" would be missed. A line ending in
// command text is not a prompt — the typed command echoes on the
// same line as the prompt — and a prompt split across chunks is
// only recognised once the tail holds the whole line.
- (BOOL)tailShowsTmuxStartSettled {
    NSRange echo = [_tmuxOutputTail rangeOfString:@"tmux new-session"];
    if (echo.location == NSNotFound) return NO;
    return [self tailShowsShellPromptFromIndex:NSMaxRange(echo)];
}

// The pending shortcut's window is observed at a prompt: the
// window is the one on screen, and the new window has printed a
// prompt since it was created. While a tmux start is still
// pending the gate is the start's own settle (echo + prompt),
// the same observation the missing-tmux detection uses — the
// screen check is not added there, because the settle branch
// below clears the tail in the same chunk and a screen that lags
// one chunk would lose the command with no later chunk to retry
// on. Once tmux is up the gate is a prompt in the fresh tail
// plus the visible screen at a prompt: the tail alone could hold
// a prompt redrawn from another window, and the screen alone
// could still show the old window's prompt before tmux switched.
// The current-window check is what keeps the command out of a
// window the user switched to while the new one was settling.
- (BOOL)pendingShortcutWindowIsAtPrompt {
    if (!_pendingShortcut || !_pendingShortcutWindowName) return NO;
    if (![_pendingShortcutWindowName isEqualToString:self.currentSession.tmuxName]) return NO;
    if (_tmuxStartPending) return [self tailShowsTmuxStartSettled];
    return [self tailShowsShellPromptFromIndex:0] && [self isShellAtPrompt];
}

// Type the pending shortcut's command into its window, once,
// and only once the window is observed at a prompt (above). A
// window that never settles never gets the command: no blind
// send, no retry loop. One line at a time, each with its own
// Return: sendTypedText diverts multi-line text to the paste
// path, and a shell must not read the lines as Return presses.
- (void)flushPendingShortcutIfSettled {
    if (![self pendingShortcutWindowIsAtPrompt]) return;
    TXTerminalShortcut *shortcut = _pendingShortcut;
    _pendingShortcut = nil;
    _pendingShortcutWindowName = nil;
    if (!self.output) return;
    for (NSString *line in [shortcut startupLines]) {
        [self.output sendTypedText:line mods:GHOSTTY_MODS_NONE];
        [self.output sendKey:GHOSTTY_KEY_ENTER mods:GHOSTTY_MODS_NONE];
    }
}

// The pending shortcut's window went away before it settled:
// drop the shortcut with it, so the command never types into a
// window that is not its own.
- (void)dropPendingShortcutForWindowNamed:(NSString *)tmuxName {
    if (_pendingShortcutWindowName &&
        [_pendingShortcutWindowName isEqualToString:tmuxName]) {
        _pendingShortcut = nil;
        _pendingShortcutWindowName = nil;
    }
}

// A tmux "can't find window" / "no such window" error naming a
// window the manager holds: that window is dead (the user typed
// `exit`, or killed it by hand). Returns the held tmux name, or
// nil when the tail holds no such error for a held window. The
// name is read as one token after the marker, so escape sequences
// around the message line do not matter; a name split across
// chunks matches once the tail holds it whole.
- (NSString *)deadWindowNameInTail {
    NSArray<NSString *> *markers = @[@"can't find window", @"no such window"];
    for (NSString *marker in markers) {
        NSRange search = NSMakeRange(0, _tmuxOutputTail.length);
        while (search.location < _tmuxOutputTail.length) {
            NSRange found = [_tmuxOutputTail rangeOfString:marker
                                                    options:NSCaseInsensitiveSearch range:search];
            if (found.location == NSNotFound) break;
            NSUInteger i = NSMaxRange(found);
            // Skip the separator after the marker (": ", quotes).
            while (i < _tmuxOutputTail.length) {
                unichar c = [_tmuxOutputTail characterAtIndex:i];
                if (c == ':' || c == ' ' || c == '\'' || c == '"' ||
                    c == '\r' || c == '\n' || c == '\t') i++;
                else break;
            }
            NSUInteger nameStart = i;
            while (i < _tmuxOutputTail.length) {
                unichar c = [_tmuxOutputTail characterAtIndex:i];
                BOOL ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                          (c >= '0' && c <= '9') || c == '-' || c == '_';
                if (!ok) break;
                i++;
            }
            if (i > nameStart) {
                NSString *named = [_tmuxOutputTail substringWithRange:
                    NSMakeRange(nameStart, i - nameStart)];
                for (TXTerminalSession *session in _sessions) {
                    if ([session.tmuxName isEqualToString:named]) return session.tmuxName;
                }
            }
            // No held window under this occurrence (or no name yet):
            // keep looking for a later one.
            search = NSMakeRange(NSMaxRange(found), _tmuxOutputTail.length - NSMaxRange(found));
        }
    }
    return nil;
}

// Drop a dead window from the list, renumber the survivors, and
// tell the sidebar to rebuild. When the dead window was current,
// tmux stayed on its previous window when the select failed, so
// land on the neighbour explicitly — the same as
// closeSessionAtIndex: — so host and tmux agree again. The last
// session is never pruned. The tail is left alone: the pruned name
// is never reused, so the same error text can never match again,
// and clearing it could drop the start command's echo while a
// start is still pending.
- (void)pruneDeadSessionNamed:(NSString *)tmuxName {
    NSUInteger index = NSNotFound;
    for (NSUInteger i = 0; i < _sessions.count; i++) {
        if ([_sessions[i].tmuxName isEqualToString:tmuxName]) { index = i; break; }
    }
    if (index == NSNotFound || _sessions.count <= 1) return;
    [self dropPendingShortcutForWindowNamed:tmuxName];
    BOOL wasCurrent = (index == _currentIndex);
    [_sessions removeObjectAtIndex:index];
    [self rebuildDisplayNames];
    if (wasCurrent) {
        _currentIndex = MIN(index, _sessions.count - 1);
        if (_tmuxStarted) {
            [self sendTmuxCommandPrompt:[NSString stringWithFormat:@"select-window -t %@",
                _sessions[_currentIndex].tmuxName]];
        }
    } else if (_currentIndex > index) {
        _currentIndex -= 1;
    }
    [self notifyUpdate];
}

- (void)checkConsoleOutputForTmuxFailure:(NSData *)data {
    if (!_tmuxStarted && !_tmuxStartPending) return;
    [self appendToConsoleTail:data];
    if (_tmuxStartPending) {
        // tmux is not installed: the shell prints "tmux: command not
        // found" (bash) or "command not found: tmux" (zsh). The tail
        // spans chunk boundaries, so the phrase is found even when
        // it arrives split across two chunks. Revert the optimistic
        // second session and tell the user why.
        if ([_tmuxOutputTail rangeOfString:@"command not found"
                                    options:NSCaseInsensitiveSearch].location != NSNotFound) {
            _tmuxStartPending = NO;
            _tmuxStarted = NO;
            [_tmuxOutputTail setString:@""];
            if (_sessions.count > 1) {
                [self dropPendingShortcutForWindowNamed:_sessions.lastObject.tmuxName];
                [_sessions removeLastObject];
            }
            [self rebuildDisplayNames];
            _currentIndex = 0;
            [self notifyUpdate];
            [self showAlertWithTitle:@"Multiple windows need tmux"
                             message:@"tmux is not installed in this system image yet. Rebuild the image with tmux to enable multiple windows."];
            return;
        }
    }
    // A tmux "can't find window" error naming a window the manager
    // holds means that window is dead (the user typed `exit`, or
    // killed it by hand): prune it so the sidebar matches tmux.
    // This runs on every chunk while tmux is up, not only while a
    // start is pending — a dead window is found when the user taps
    // its card, long after startup.
    NSString *dead = [self deadWindowNameInTail];
    if (dead) [self pruneDeadSessionNamed:dead];
    // A shortcut waiting on its window: flush it the moment the
    // window is observed at a prompt. This runs before the settle
    // branch below clears the tail: the first-start settle is the
    // flush gate there, and the tail must still hold the prompt
    // when the gate is read.
    [self flushPendingShortcutIfSettled];
    if (_tmuxStartPending && [self tailShowsTmuxStartSettled]) {
        // The start settled: the command echoed and a shell prompt
        // came back inside tmux. Clear the flag on this observation,
        // not on a timer, so a slow guest cannot lose the
        // missing-tmux detection to a fixed deadline.
        _tmuxStartPending = NO;
        [_tmuxOutputTail setString:@""];
    }
}

@end
