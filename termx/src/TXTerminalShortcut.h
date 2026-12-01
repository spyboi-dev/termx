// TXTerminalShortcut - a saved named shell command (a Shortcut),
// run in a fresh tmux window from the sidebar + menu.
//
// v1 is user-created only: id, name, an optional directory, and
// the command. No icon picker: every shortcut uses the same
// "terminal" symbol. No Suggested section: there is no guest
// filesystem channel, so ~/.ssh/config parsing and the bin-dir
// scan Swipterm builds its suggestions from are impossible here,
// and probing for them through the shell is not worth the
// fragility. Those stay deferred.
//
// Storage: a JSON array of dictionaries in NSUserDefaults under
// the TXShortcuts key below. The guest starts in $HOME, so a
// directory is applied as a `cd <dir> && <command>` prefix on the
// first line, not a separate shell state.
//
// How a shortcut runs (see TXTerminalSessionManager): the manager
// opens a new window and types the startup lines only once the
// new window is observed at a prompt. startupLines is one line
// per Return: sendTypedText diverts multi-line text to the paste
// path, so lines are typed one at a time with a real Enter each.
// SPDX-License-Identifier: GPL-2.0-or-later
#import <Foundation/Foundation.h>

// NSUserDefaults key for the saved shortcuts (an array of
// dictionaries: id, name, directory, command).
extern NSString *const kTXShortcutsDefaultsKey;

@interface TXTerminalShortcut : NSObject

// Stable identity, a UUID string. Never reused, so an edit keeps
// its row and a delete cannot resurrect it.
@property (nonatomic, copy, readonly) NSString *identifier;
@property (nonatomic, copy) NSString *name;
// Optional working directory. Empty means the guest's $HOME.
@property (nonatomic, copy) NSString *directory;
@property (nonatomic, copy) NSString *command;

- (instancetype)initWithIdentifier:(NSString *)identifier
                              name:(NSString *)name
                         directory:(NSString *)directory
                           command:(NSString *)command;
// A new shortcut with a fresh UUID.
- (instancetype)initWithName:(NSString *)name
                   directory:(NSString *)directory
                     command:(NSString *)command;

// Lines to type into the shell, each followed by Return. The
// directory, when set, is a `cd <dir> &&` prefix on the first
// line, so a bad directory fails the whole line instead of
// running the command in $HOME. Empty when there is nothing to
// run (no directory, no command).
- (NSArray<NSString *> *)startupLines;

// The menu row's symbol. Fixed in v1: no picker.
- (NSString *)symbolName;

- (NSDictionary *)dictionaryRepresentation;
+ (instancetype)shortcutWithDictionary:(NSDictionary *)dictionary;

// The saved shortcuts, in order. Tolerant: a missing or corrupt
// value reads back as an empty list, never a crash.
+ (NSArray<TXTerminalShortcut *> *)loadShortcuts;
+ (void)saveShortcuts:(NSArray<TXTerminalShortcut *> *)shortcuts;

@end
