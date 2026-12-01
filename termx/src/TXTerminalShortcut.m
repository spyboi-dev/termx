// TXTerminalShortcut - see the header.
// SPDX-License-Identifier: GPL-2.0-or-later
#import "TXTerminalShortcut.h"

NSString *const kTXShortcutsDefaultsKey = @"termx.shortcuts";

@implementation TXTerminalShortcut

- (instancetype)initWithIdentifier:(NSString *)identifier
                              name:(NSString *)name
                         directory:(NSString *)directory
                           command:(NSString *)command {
    self = [super init];
    if (self) {
        _identifier = [identifier copy] ?: [[NSUUID UUID] UUIDString];
        _name = [name copy] ?: @"";
        _directory = [directory copy] ?: @"";
        _command = [command copy] ?: @"";
    }
    return self;
}

- (instancetype)initWithName:(NSString *)name
                   directory:(NSString *)directory
                     command:(NSString *)command {
    return [self initWithIdentifier:[[NSUUID UUID] UUIDString]
                               name:name directory:directory command:command];
}

- (NSString *)symbolName {
    return @"terminal";
}

// Swipterm's quotedPath: a leading ~/ stays unquoted so the
// shell still expands it; the rest is single-quoted, with an
// embedded quote closed, escaped, and reopened.
+ (NSString *)quotedPath:(NSString *)path {
    NSString *prefix = @"";
    if ([path isEqualToString:@"~"]) {
        prefix = @"~";
    } else if ([path hasPrefix:@"~/"]) {
        prefix = @"~/";
    }
    NSString *rest = [path substringFromIndex:prefix.length];
    if (!rest.length) return prefix;
    return [prefix stringByAppendingFormat:@"'%@'",
        [rest stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"]];
}

- (NSArray<NSString *> *)startupLines {
    NSString *directory = [self.directory stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceCharacterSet]];
    NSString *command = [self.command stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    if (command.length) {
        // One line per Return. Leading/trailing space on a line
        // never changes what the shell does with it.
        for (NSString *line in [command componentsSeparatedByCharactersInSet:
                [NSCharacterSet newlineCharacterSet]]) {
            NSString *trimmed = [line stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceCharacterSet]];
            if (trimmed.length) [lines addObject:trimmed];
        }
    }
    if (directory.length) {
        NSString *cd = [@"cd " stringByAppendingString:
            [[self class] quotedPath:directory]];
        if (lines.count) {
            lines[0] = [[cd stringByAppendingString:@" && "]
                stringByAppendingString:lines[0]];
        } else {
            [lines addObject:cd];
        }
    }
    return [lines copy];
}

- (NSDictionary *)dictionaryRepresentation {
    return @{
        @"id": self.identifier,
        @"name": self.name ?: @"",
        @"directory": self.directory ?: @"",
        @"command": self.command ?: @"",
    };
}

+ (instancetype)shortcutWithDictionary:(NSDictionary *)dictionary {
    if (![dictionary isKindOfClass:[NSDictionary class]]) return nil;
    NSString *identifier = dictionary[@"id"];
    NSString *name = dictionary[@"name"];
    if (![identifier isKindOfClass:[NSString class]] || !identifier.length) return nil;
    if (![name isKindOfClass:[NSString class]]) return nil;
    NSString *directory = dictionary[@"directory"];
    NSString *command = dictionary[@"command"];
    if (directory && ![directory isKindOfClass:[NSString class]]) return nil;
    if (command && ![command isKindOfClass:[NSString class]]) return nil;
    return [[TXTerminalShortcut alloc] initWithIdentifier:identifier
                                                      name:name
                                                 directory:directory ?: @""
                                                   command:command ?: @""];
}

+ (NSArray<TXTerminalShortcut *> *)loadShortcuts {
    id stored = [[NSUserDefaults standardUserDefaults] objectForKey:kTXShortcutsDefaultsKey];
    if (![stored isKindOfClass:[NSArray class]]) return @[];
    NSMutableArray<TXTerminalShortcut *> *shortcuts = [NSMutableArray array];
    for (id item in (NSArray *)stored) {
        TXTerminalShortcut *shortcut = [self shortcutWithDictionary:item];
        if (shortcut) [shortcuts addObject:shortcut];
    }
    return [shortcuts copy];
}

+ (void)saveShortcuts:(NSArray<TXTerminalShortcut *> *)shortcuts {
    NSMutableArray<NSDictionary *> *stored = [NSMutableArray arrayWithCapacity:shortcuts.count];
    for (TXTerminalShortcut *shortcut in shortcuts) {
        [stored addObject:[shortcut dictionaryRepresentation]];
    }
    [[NSUserDefaults standardUserDefaults] setObject:[stored copy] forKey:kTXShortcutsDefaultsKey];
}

@end
