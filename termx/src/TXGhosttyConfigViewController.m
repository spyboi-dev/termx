// TXGhosttyConfigViewController - see the header.
// SPDX-License-Identifier: GPL-2.0-or-later
#import "TXGhosttyConfigViewController.h"
#import "TXHaptics.h"

#import "TXConfig.h"
#import "TXGhosttyView.h"
#import "TXTerminalTheme.h"
#import "TXTheme.h"

typedef NS_ENUM(NSInteger, TXGhosttyConfigSection) {
    TXGhosttyConfigSectionFont = 0,
    TXGhosttyConfigSectionAppearance,
    TXGhosttyConfigSectionTheme,
    TXGhosttyConfigSectionCount,
};

// "#rrggbb" to color; malformed input falls back to black.
static UIColor *TXColorFromHex(const char *hex) {
    if (!hex || hex[0] != '#' || strlen(hex) != 7) return [UIColor blackColor];
    unsigned int rgb = 0;
    if (sscanf(hex + 1, "%06x", &rgb) != 1) return [UIColor blackColor];
    return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                           green:((rgb >> 8) & 0xFF) / 255.0
                            blue:(rgb & 0xFF) / 255.0
                           alpha:1.0];
}

// A theme row's preview: a background dot and a foreground dot,
// plus the checkmark when this theme is selected. The checkmark
// lives in the accessory view because a set accessoryView hides
// the table's own checkmark.
static UIView *TXThemeSwatchView(TXTerminalTheme theme, BOOL selected) {
    UIView *swatch = [[UIView alloc] initWithFrame:CGRectMake(0, 0, selected ? 64 : 40, 24)];
    UIView *bgDot = [[UIView alloc] initWithFrame:CGRectMake(0, 5, 14, 14)];
    bgDot.backgroundColor = TXColorFromHex(theme.background);
    bgDot.layer.cornerRadius = 7;
    bgDot.layer.borderWidth = 1;
    bgDot.layer.borderColor = [[UIColor systemGrayColor] CGColor];
    [swatch addSubview:bgDot];
    UIView *fgDot = [[UIView alloc] initWithFrame:CGRectMake(20, 5, 14, 14)];
    fgDot.backgroundColor = TXColorFromHex(theme.foreground);
    fgDot.layer.cornerRadius = 7;
    fgDot.layer.borderWidth = 1;
    fgDot.layer.borderColor = [[UIColor systemGrayColor] CGColor];
    [swatch addSubview:fgDot];
    if (selected) {
        UILabel *check = [[UILabel alloc] initWithFrame:CGRectMake(40, 0, 24, 24)];
        check.font = [UIFont systemFontOfSize:17];
        check.textColor = TXThemeAccentColor();
        check.text = @"✓";
        check.textAlignment = NSTextAlignmentRight;
        [swatch addSubview:check];
    }
    return swatch;
}

@implementation TXGhosttyConfigViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        self.title = @"Ghostty Configuration";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.backgroundColor = TXThemeBackgroundColor();
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    (void)tableView;
    return TXGhosttyConfigSectionCount;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    switch (section) {
        case TXGhosttyConfigSectionFont: return 2;
        case TXGhosttyConfigSectionAppearance: return 1;
        case TXGhosttyConfigSectionTheme: return TXTerminalThemeCount;
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    (void)tableView;
    switch (section) {
        case TXGhosttyConfigSectionFont: return @"Font";
        case TXGhosttyConfigSectionAppearance: return @"Appearance";
        case TXGhosttyConfigSectionTheme: return @"Color Theme";
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    (void)tableView;
    if (section == TXGhosttyConfigSectionFont) {
        return @"The same size pinch zoom changes in the terminal.";
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *const kCellID = @"TXGhosttyConfigCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kCellID];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:kCellID];
        cell.backgroundColor = TXThemeCardBackground();
        cell.textLabel.textColor = [UIColor whiteColor];
        cell.textLabel.font = [UIFont systemFontOfSize:17];
        cell.detailTextLabel.textColor = TXThemeSecondaryTextColor();
        cell.detailTextLabel.font = [UIFont systemFontOfSize:17];
    }
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.accessoryView = nil;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.text = nil;
    cell.detailTextLabel.text = nil;

    if (indexPath.section == TXGhosttyConfigSectionFont) {
        if (indexPath.row == 0) {
            cell.textLabel.text = @"Font Size";
            cell.detailTextLabel.text = [NSString stringWithFormat:@"%.0f pt", TXTermFontSize()];
            UIStepper *stepper = [[UIStepper alloc] init];
            stepper.minimumValue = TXConfigTermFontSizeMin;
            stepper.maximumValue = TXConfigTermFontSizeMax;
            stepper.stepValue = 1;
            stepper.value = TXTermFontSize();
            [stepper addTarget:self action:@selector(fontSizeStepperChanged:)
              forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = stepper;
        } else {
            cell.textLabel.text = @"Reset Font Size";
            cell.textLabel.textColor = TXThemeAccentColor();
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        }
    } else if (indexPath.section == TXGhosttyConfigSectionAppearance) {
        // The background of the selected theme, so this row stays
        // true when another theme is picked.
        TXTerminalTheme theme = TXTerminalThemes[TXTerminalThemeSelectedIndex()];
        cell.textLabel.text = @"Background";
        cell.detailTextLabel.text = [NSString stringWithUTF8String:theme.background];
    } else if (indexPath.section == TXGhosttyConfigSectionTheme) {
        // Preset themes only, no color picker and no hex field:
        // a tap picks the theme, the checkmark shows the selected
        // one, and the config is rewritten and reloaded on the
        // live surface at once. The swatch previews the theme's
        // background and foreground dots.
        TXTerminalTheme theme = TXTerminalThemes[indexPath.row];
        cell.textLabel.text = [NSString stringWithUTF8String:theme.name];
        cell.accessoryView = TXThemeSwatchView(theme, indexPath.row == TXTerminalThemeSelectedIndex());
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == TXGhosttyConfigSectionFont && indexPath.row == 1) {
        [TXHaptics selection];
        [self.terminalOutput setFontSize:TXConfigTermFontSizeDefault];
        [self.tableView reloadData];
    } else if (indexPath.section == TXGhosttyConfigSectionTheme) {
        NSInteger previousIndex = TXTerminalThemeSelectedIndex();
        TXTerminalThemeSetSelectedIndex(indexPath.row);
        // A failed write must not move the checkmark: revert the
        // selection and say so, instead of showing a theme that
        // never reached the config file.
        if (!TXTerminalThemeWriteConfig()) {
            TXTerminalThemeSetSelectedIndex(previousIndex);
            [self.tableView reloadData];
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:@"Could not save the theme"
                                 message:@"The theme could not be written to the Ghostty config file. The previous theme is still active."
                          preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"OK"
                                                      style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
            return;
        }
        [TXHaptics selection];
        [self.terminalOutput reloadConfig];
        [self.tableView reloadData];
    }
}

- (void)fontSizeStepperChanged:(UIStepper *)sender {
    [TXHaptics selection];
    [self.terminalOutput setFontSize:sender.value];
    [self.tableView reloadData];
    UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification,
        [NSString stringWithFormat:@"Font size %.0f point", sender.value]);
}

@end
