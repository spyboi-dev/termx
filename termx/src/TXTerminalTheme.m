// TXTerminalTheme - see the header.
// SPDX-License-Identifier: GPL-2.0-or-later
#import "TXTerminalTheme.h"

#import "TXLog.h"

static NSString *const kTXTerminalThemeDefaultsKey = @"termx.terminalTheme";

// Well-known terminal palettes. Black is first and the default:
// it is the look the app has shipped since the Ghostty switch
// (pure black background). The others are the standard upstream
// values for each theme, not tuned here.
const TXTerminalTheme TXTerminalThemes[] = {
    { "Black", "#000000", "#ffffff", "#ffffff", "#333333", "#ffffff",
      { "#000000", "#cc0000", "#4e9a06", "#c4a000", "#3465a4", "#75507b", "#06989a", "#d3d7cf",
        "#555753", "#ef2929", "#8ae234", "#fce94f", "#729fcf", "#ad7fa8", "#34e2e2", "#eeeeec" } },
    { "One Dark", "#282c34", "#abb2bf", "#528bff", "#3e4451", "#abb2bf",
      { "#282c34", "#e06c75", "#98c379", "#e5c07b", "#61afef", "#c678dd", "#56b6c2", "#abb2bf",
        "#5c6370", "#e06c75", "#98c379", "#e5c07b", "#61afef", "#c678dd", "#56b6c2", "#ffffff" } },
    { "Solarized Dark", "#002b36", "#839496", "#93a1a1", "#073642", "#93a1a1",
      { "#073642", "#dc322f", "#859900", "#b58900", "#268bd2", "#d33682", "#2aa198", "#eee8d5",
        "#002b36", "#cb4b16", "#586e75", "#657b83", "#839496", "#6c71c4", "#93a1a1", "#fdf6e3" } },
    { "Dracula", "#282a36", "#f8f8f2", "#f8f8f2", "#44475a", "#f8f8f2",
      { "#21222c", "#ff5555", "#50fa7b", "#f1fa8c", "#bd93f9", "#ff79c6", "#8be9fd", "#f8f8f2",
        "#6272a4", "#ff6e6e", "#69ff94", "#ffffa5", "#d6acff", "#ff92df", "#a4ffff", "#ffffff" } },
    { "Nord", "#2e3440", "#d8dee9", "#d8dee9", "#434c5e", "#d8dee9",
      { "#3b4252", "#bf616a", "#a3be8c", "#ebcb8b", "#81a1c1", "#b48ead", "#88c0d0", "#e5e9f0",
        "#4c566a", "#bf616a", "#a3be8c", "#ebcb8b", "#81a1c1", "#b48ead", "#8fbcbb", "#eceff4" } },
    { "Light", "#ffffff", "#000000", "#000000", "#cccccc", "#000000",
      { "#000000", "#cc0000", "#4e9a06", "#c4a000", "#3465a4", "#75507b", "#06989a", "#d3d7cf",
        "#555753", "#ef2929", "#8ae234", "#fce94f", "#729fcf", "#ad7fa8", "#34e2e2", "#eeeeec" } },
};
const NSInteger TXTerminalThemeCount = (NSInteger)(sizeof(TXTerminalThemes) / sizeof(TXTerminalThemes[0]));

NSInteger TXTerminalThemeSelectedIndex(void) {
    NSInteger index = [[NSUserDefaults standardUserDefaults] integerForKey:kTXTerminalThemeDefaultsKey];
    if (index < 0 || index >= TXTerminalThemeCount) return 0;
    return index;
}

void TXTerminalThemeSetSelectedIndex(NSInteger index) {
    if (index < 0 || index >= TXTerminalThemeCount) index = 0;
    [[NSUserDefaults standardUserDefaults] setInteger:index forKey:kTXTerminalThemeDefaultsKey];
}

NSString *const TXTerminalThemeDidChangeNotification = @"TXTerminalThemeDidChangeNotification";

NSString *TXTerminalThemeConfigPath(void) {
    NSString *configDir = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    return [configDir stringByAppendingPathComponent:@"ghostty-config.conf"];
}

// The selected theme's background hex ("#rrggbb") as a color.
// Malformed input falls back to black, the default theme.
UIColor *TXTerminalThemeBackgroundColor(void) {
    TXTerminalTheme theme = TXTerminalThemes[TXTerminalThemeSelectedIndex()];
    const char *hex = theme.background;
    if (!hex || hex[0] != '#' || strlen(hex) != 7) return [UIColor blackColor];
    unsigned int rgb = 0;
    if (sscanf(hex + 1, "%06x", &rgb) != 1) return [UIColor blackColor];
    return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                           green:((rgb >> 8) & 0xFF) / 255.0
                            blue:(rgb & 0xFF) / 255.0
                           alpha:1.0];
}

// The config keys this theme owns. A line is owned if it starts
// with one of these keys followed by "=". "background-opacity" is
// not owned: after "background" the next non-space character must
// be "=".
static BOOL TXTerminalThemeLineIsOwned(NSString *trimmed) {
    static const char *keys[] = {
        "background", "foreground", "cursor-color",
        "selection-background", "selection-foreground", "palette",
    };
    for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
        NSString *key = [NSString stringWithUTF8String:keys[i]];
        if ([trimmed hasPrefix:key]) {
            NSString *rest = [[trimmed substringFromIndex:key.length]
                stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if ([rest hasPrefix:@"="]) return YES;
        }
    }
    return NO;
}

BOOL TXTerminalThemeWriteConfig(void) {
    TXTerminalTheme theme = TXTerminalThemes[TXTerminalThemeSelectedIndex()];
    NSString *configPath = TXTerminalThemeConfigPath();
    // One live copy only: the config lives in Documents, and the
    // stale Caches copy from before is removed so there is one
    // source of truth.
    NSString *oldCachesPath = [[NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES) firstObject]
        stringByAppendingPathComponent:@"ghostty-config.conf"];
    [[NSFileManager defaultManager] removeItemAtPath:oldCachesPath error:nil];
    NSString *existing = [NSString stringWithContentsOfFile:configPath
                                                    encoding:NSUTF8StringEncoding error:nil];
    NSMutableArray<NSString *> *keptLines = [NSMutableArray array];
    for (NSString *line in [existing componentsSeparatedByString:@"\n"]) {
        NSString *trimmed = [line stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceCharacterSet]];
        if (!TXTerminalThemeLineIsOwned(trimmed) && trimmed.length) [keptLines addObject:line];
    }
    NSArray<NSString *> *themeLines = @[
        [NSString stringWithFormat:@"background = %s", theme.background],
        [NSString stringWithFormat:@"foreground = %s", theme.foreground],
        [NSString stringWithFormat:@"cursor-color = %s", theme.cursorColor],
        [NSString stringWithFormat:@"selection-background = %s", theme.selectionBackground],
        [NSString stringWithFormat:@"selection-foreground = %s", theme.selectionForeground],
    ];
    NSMutableArray<NSString *> *allLines = [themeLines mutableCopy];
    for (NSInteger i = 0; i < 16; i++) {
        [allLines addObject:[NSString stringWithFormat:@"palette = %ld=%s",
                             (long)i, theme.palette[i]]];
    }
    [allLines addObjectsFromArray:keptLines];
    NSString *configContent = [[allLines componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"];
    NSError *writeError = nil;
    if (![configContent writeToFile:configPath atomically:YES encoding:NSUTF8StringEncoding error:&writeError]) {
        TXLogEngine(@"Ghostty: theme config write failed: %@", writeError);
        return NO;
    }
    return YES;
}
