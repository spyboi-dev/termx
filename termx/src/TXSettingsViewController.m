// TXSettingsViewController - see the header.
// SPDX-License-Identifier: GPL-2.0-or-later
#import "TXSettingsViewController.h"

#import "KernEngine.h"
#import "TXAboutViewController.h"
#import "TXBackgroundKeepAlive.h"
#import "TXGhosttyConfigViewController.h"
#import "TXGhosttyView.h"
#import "TXJITDetailViewController.h"
#import "TXLocalhostDetailViewController.h"
#import "TXLocalhostProxy.h"
#import "TXLog.h"
#import "TXShortcutsViewController.h"
#import "TXStikJITCoordinator.h"
#import "TXTerminalShortcut.h"
#import "TXTheme.h"
#import "TXHaptics.h"
#import "TXUSBProbe.h"
#import <CoreLocation/CoreLocation.h>

// NSUserDefaults key for the Haptics toggle. Default YES (see
// viewDidLoad's registerDefaults); the haptic generators read
// this key.
NSString *const kTXHapticsEnabledDefaultsKey = @"TXHapticsEnabled";

// The proxy cannot tell "never set" from "explicitly emptied":
// a saved empty array reads back as the 7 defaults. The cleared
// flag (set by About / the Localhost detail when the list is
// emptied) makes this reader show 0 ports instead.
static NSString *const kTXLocalhostPortsClearedDefaultsKey = @"termx.localhostPortsCleared";

static NSArray<NSNumber *> *TXEffectiveConfiguredPorts(void) {
    if ([[NSUserDefaults standardUserDefaults] boolForKey:kTXLocalhostPortsClearedDefaultsKey]) {
        return @[];
    }
    return [TXLocalhostProxy configuredPorts];
}

// Statistics formatting, Swipterm's PowerUsageView rules: energy in
// mWh (nJ / 3.6e9), Wh above 1000 mWh; CPU time in ms under a
// second, h/min/s above it.
static NSString *TXFormatEnergyMilliWattHours(unsigned long long nanojoules) {
    double mWh = (double)nanojoules / 3600000000.0;
    if (mWh >= 1000) return [NSString stringWithFormat:@"%.2f Wh", mWh / 1000.0];
    if (mWh >= 10) return [NSString stringWithFormat:@"%.1f mWh", mWh];
    if (mWh >= 0.01) return [NSString stringWithFormat:@"%.2f mWh", mWh];
    if (nanojoules > 0) return @"< 0.01 mWh";
    return @"0 mWh";
}

static NSString *TXFormatCPUDuration(unsigned long long nanoseconds) {
    unsigned long long microseconds = nanoseconds / 1000;
    if (microseconds < 1000000) {
        return [NSString stringWithFormat:@"%.0f ms", (double)microseconds / 1000.0];
    }
    NSDateComponentsFormatter *formatter = [[NSDateComponentsFormatter alloc] init];
    formatter.allowedUnits = NSCalendarUnitHour | NSCalendarUnitMinute | NSCalendarUnitSecond;
    formatter.unitsStyle = NSDateComponentsFormatterUnitsStyleShort;
    formatter.maximumUnitCount = 2;
    return [formatter stringFromTimeInterval:(NSTimeInterval)microseconds / 1000000.0] ?: @"—";
}

// Sections. Container first, then Statistics (Swipterm's placement:
// Statistics sits between the containers and Terminal), then
// Terminal, then About.
typedef NS_ENUM(NSInteger, TXSettingsSection) {
    TXSettingsSectionContainer = 0,
    TXSettingsSectionStatistics,
    TXSettingsSectionTerminal,
    TXSettingsSectionAbout,
    TXSettingsSectionCount,
};

// Container rows, in the screenshot's order (JIT, Data Size,
// Reset), with the keep-alive toggle, the Localhost row, the
// Files row, the Haptics toggle and the USB probe inserted
// before Reset, so Reset stays last (destructive).
typedef NS_ENUM(NSInteger, TXSettingsContainerRow) {
    TXSettingsContainerRowJIT = 0,
    TXSettingsContainerRowDataSize,
    TXSettingsContainerRowBackground,
    TXSettingsContainerRowLocalhost,
    TXSettingsContainerRowFiles,
    TXSettingsContainerRowHaptics,
    TXSettingsContainerRowUSBProbe,
    TXSettingsContainerRowReset,
    TXSettingsContainerRowCount,
};

// Terminal rows: the Ghostty configuration, then Shortcuts
// (saved named commands, run in a new window from the sidebar +
// menu).
typedef NS_ENUM(NSInteger, TXSettingsTerminalRow) {
    TXSettingsTerminalRowGhostty = 0,
    TXSettingsTerminalRowShortcuts,
    TXSettingsTerminalRowCount,
};

// About rows: the About page, then Startup (the way back to the
// startup screen, which used to be a sidebar nav row).
typedef NS_ENUM(NSInteger, TXSettingsAboutRow) {
    TXSettingsAboutRowAbout = 0,
    TXSettingsAboutRowStartup,
    TXSettingsAboutRowCount,
};

// Statistics rows: host-only v1 totals from KernEngine (whole app
// process, all launches), plus the live memory footprint. Read-only:
// no detail page, no Reset in v1.
typedef NS_ENUM(NSInteger, TXSettingsStatisticsRow) {
    TXSettingsStatisticsRowEnergy = 0,
    TXSettingsStatisticsRowCPUTime,
    TXSettingsStatisticsRowMemory,
    TXSettingsStatisticsRowCount,
};

@interface TXSettingsViewController ()
@property (nonatomic, strong) UISwitch *backgroundSwitch;
@property (nonatomic, strong) UISwitch *hapticsSwitch;
// Light tap for row taps and the background switch; created once
// and prepared after each use.
@end

@implementation TXSettingsViewController

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        self.title = @"Settings";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.backgroundColor = TXThemeBackgroundColor();
    // Haptics default on; registerDefaults leaves the key
    // unwritten until the user toggles it.
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{kTXHapticsEnabledDefaultsKey: @YES}];
    // Both switches are created once and reused as the rows'
    // accessoryView: recreating them in cellForRowAtIndexPath
    // dropped the toggle state on every table reload.
    UISwitch *backgroundSwitch = [[UISwitch alloc] init];
    backgroundSwitch.onTintColor = TXThemeAccentColor();
    backgroundSwitch.accessibilityLabel = @"Keep running in background";
    [backgroundSwitch addTarget:self action:@selector(backgroundSwitchChanged:)
               forControlEvents:UIControlEventValueChanged];
    self.backgroundSwitch = backgroundSwitch;
    UISwitch *hapticsSwitch = [[UISwitch alloc] init];
    hapticsSwitch.onTintColor = TXThemeAccentColor();
    hapticsSwitch.accessibilityLabel = @"Haptics";
    [hapticsSwitch addTarget:self action:@selector(hapticsSwitchChanged:)
            forControlEvents:UIControlEventValueChanged];
    self.hapticsSwitch = hapticsSwitch;
    // A modal Settings needs a way back: Done, top right.
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                             target:self action:@selector(onDone)];
}

- (void)rowHapticTap {
    [TXHaptics impactLight];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // Values change in the details (JIT method, ports, font size),
    // so refresh on every appearance.
    [self.tableView reloadData];
    self.backgroundSwitch.on = [[TXBackgroundKeepAlive shared] isEnabled];
    self.hapticsSwitch.on = [[NSUserDefaults standardUserDefaults] boolForKey:kTXHapticsEnabledDefaultsKey];
}

- (void)onDone {
    [self rowHapticTap];
    [self dismissViewControllerAnimated:YES completion:nil];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    (void)tableView;
    return TXSettingsSectionCount;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    switch (section) {
        case TXSettingsSectionContainer: return TXSettingsContainerRowCount;
        case TXSettingsSectionStatistics: return TXSettingsStatisticsRowCount;
        case TXSettingsSectionTerminal: return TXSettingsTerminalRowCount;
        case TXSettingsSectionAbout: return TXSettingsAboutRowCount;
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    (void)tableView;
    switch (section) {
        case TXSettingsSectionContainer: return @"Container";
        case TXSettingsSectionStatistics: return @"Statistics";
        case TXSettingsSectionTerminal: return @"Terminal";
        case TXSettingsSectionAbout: return @"About";
        default: return nil;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *const kCellID = @"TXSettingsCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kCellID];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:kCellID];
        // Plain rows, no glass: the doc says to apply Liquid Glass
        // sparingly, only to the most important functional
        // elements. A settings row is not one; it uses the
        // standard grouped cell background.
        cell.textLabel.textColor = [UIColor whiteColor];
        cell.textLabel.font = [UIFont systemFontOfSize:17];
        cell.detailTextLabel.textColor = TXThemeSecondaryTextColor();
        cell.detailTextLabel.font = [UIFont systemFontOfSize:17];
    }
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.accessoryView = nil;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.textLabel.text = nil;
    cell.detailTextLabel.text = nil;

    if (indexPath.section == TXSettingsSectionContainer) {
        switch (indexPath.row) {
            case TXSettingsContainerRowJIT: {
                cell.textLabel.text = @"JIT";
                // Swipterm's value: whether JIT is on.
                cell.detailTextLabel.text = [TXStikJITCoordinator shared].jitEnabledThisLaunch
                    ? @"On" : @"Off";
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                break;
            }
            case TXSettingsContainerRowDataSize: {
                cell.textLabel.text = @"Data Size";
                cell.detailTextLabel.text = [self dataSizeText];
                cell.selectionStyle = UITableViewCellSelectionStyleNone;
                break;
            }
            case TXSettingsContainerRowBackground: {
                cell.textLabel.text = @"Keep running in background";
                cell.textLabel.font = [UIFont systemFontOfSize:17];
                // The switch is the saved preference; the detail
                // says when that preference cannot actually run
                // (Location is not Always, so no session keeps the
                // app alive). When the guest is simply not running
                // no session is expected, so nothing is shown.
                TXBackgroundKeepAlive *keepAlive = [TXBackgroundKeepAlive shared];
                if ([keepAlive isEnabled] && ![keepAlive isKeepingAlive]
                    && [CLLocationManager authorizationStatus] != kCLAuthorizationStatusAuthorizedAlways) {
                    cell.detailTextLabel.text = @"Needs Location Always";
                }
                // Created once in viewDidLoad and reused here: a
                // fresh switch per reload dropped the toggle state.
                self.backgroundSwitch.on = [keepAlive isEnabled];
                cell.accessoryView = self.backgroundSwitch;
                cell.selectionStyle = UITableViewCellSelectionStyleNone;
                break;
            }
            case TXSettingsContainerRowLocalhost: {
                cell.textLabel.text = @"Localhost";
                NSUInteger count = TXEffectiveConfiguredPorts().count;
                cell.detailTextLabel.text = [NSString stringWithFormat:@"%lu %@",
                    (unsigned long)count, count == 1 ? @"port" : @"ports"];
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                break;
            }
            case TXSettingsContainerRowFiles: {
                cell.textLabel.text = @"Files";
                cell.detailTextLabel.text = @"TermX folder";
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                break;
            }
            case TXSettingsContainerRowHaptics: {
                cell.textLabel.text = @"Haptics";
                self.hapticsSwitch.on = [[NSUserDefaults standardUserDefaults]
                    boolForKey:kTXHapticsEnabledDefaultsKey];
                cell.accessoryView = self.hapticsSwitch;
                cell.selectionStyle = UITableViewCellSelectionStyleNone;
                break;
            }
            case TXSettingsContainerRowUSBProbe: {
                cell.textLabel.text = @"USB probe";
                cell.detailTextLabel.text = @"Logs to engine.log";
                break;
            }
            case TXSettingsContainerRowReset: {
                cell.textLabel.text = @"Reset";
                cell.textLabel.textColor = [UIColor systemRedColor];
                break;
            }
            default: break;
        }
    } else if (indexPath.section == TXSettingsSectionStatistics) {
        // Host-only v1 totals, all launches. Read-only rows: no
        // tap action (didSelectRowAtIndexPath has no case for this
        // section) and no Reset in v1.
        KernEngine *engine = [KernEngine shared];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        switch (indexPath.row) {
            case TXSettingsStatisticsRowEnergy: {
                cell.textLabel.text = @"Energy";
                cell.detailTextLabel.text = TXFormatEnergyMilliWattHours(engine.totalEnergyNanojoules);
                break;
            }
            case TXSettingsStatisticsRowCPUTime: {
                cell.textLabel.text = @"CPU Time";
                cell.detailTextLabel.text = TXFormatCPUDuration(engine.totalCpuNanoseconds);
                break;
            }
            case TXSettingsStatisticsRowMemory: {
                cell.textLabel.text = @"Memory";
                cell.detailTextLabel.text = TXFormatBytes(TXCurrentFootprintBytes());
                break;
            }
            default: break;
        }
    } else if (indexPath.section == TXSettingsSectionTerminal) {
        switch (indexPath.row) {
            case TXSettingsTerminalRowGhostty: {
                cell.textLabel.text = @"Ghostty Configuration";
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                break;
            }
            case TXSettingsTerminalRowShortcuts: {
                cell.textLabel.text = @"Shortcuts";
                NSUInteger count = [TXTerminalShortcut loadShortcuts].count;
                cell.detailTextLabel.text = count == 0 ? @"None" :
                    [NSString stringWithFormat:@"%lu %@",
                        (unsigned long)count, count == 1 ? @"shortcut" : @"shortcuts"];
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                break;
            }
            default: break;
        }
    } else if (indexPath.section == TXSettingsSectionAbout) {
        switch (indexPath.row) {
            case TXSettingsAboutRowAbout: {
                cell.textLabel.text = @"About";
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                break;
            }
            case TXSettingsAboutRowStartup: {
                cell.textLabel.text = @"Startup";
                cell.detailTextLabel.text = @"Return to the startup screen";
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                break;
            }
            default: break;
        }
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == TXSettingsSectionContainer) {
        switch (indexPath.row) {
            case TXSettingsContainerRowJIT: {
                [self rowHapticTap];
                TXJITDetailViewController *detail = [[TXJITDetailViewController alloc] init];
                [self.navigationController pushViewController:detail animated:YES];
                break;
            }
            case TXSettingsContainerRowLocalhost: {
                [self rowHapticTap];
                TXLocalhostDetailViewController *detail = [[TXLocalhostDetailViewController alloc] init];
                [self.navigationController pushViewController:detail animated:YES];
                break;
            }
            case TXSettingsContainerRowFiles: {
                [self rowHapticTap];
                [self.navigationController dismissViewControllerAnimated:NO completion:^{
                    if (self.openFilesHandler) self.openFilesHandler();
                }];
                break;
            }
            case TXSettingsContainerRowUSBProbe:
                [self rowHapticTap];
                [TXUSBProbe runProbe];
                break;
            case TXSettingsContainerRowReset:
                [self rowHapticTap];
                [self onResetGuestData];
                break;
            default:
                break;
        }
    } else if (indexPath.section == TXSettingsSectionTerminal) {
        [self rowHapticTap];
        switch (indexPath.row) {
            case TXSettingsTerminalRowGhostty: {
                TXGhosttyConfigViewController *detail = [[TXGhosttyConfigViewController alloc] init];
                detail.terminalOutput = self.terminalOutput;
                [self.navigationController pushViewController:detail animated:YES];
                break;
            }
            case TXSettingsTerminalRowShortcuts: {
                TXShortcutsViewController *shortcuts = [[TXShortcutsViewController alloc] init];
                [self.navigationController pushViewController:shortcuts animated:YES];
                break;
            }
            default: break;
        }
    } else if (indexPath.section == TXSettingsSectionAbout) {
        switch (indexPath.row) {
            case TXSettingsAboutRowAbout: {
                [self rowHapticTap];
                TXAboutViewController *about = [[TXAboutViewController alloc] init];
                [self.navigationController pushViewController:about animated:YES];
                break;
            }
            case TXSettingsAboutRowStartup: {
                [self rowHapticTap];
                [self.navigationController dismissViewControllerAnimated:NO completion:^{
                    if (self.returnToStartupHandler) self.returnToStartupHandler();
                }];
                break;
            }
            default: break;
        }
    }
}

#pragma mark - Values

- (NSString *)dataSizeText {
    KernEngine *engine = [KernEngine shared];
    if (!engine.dataDiskExists) return @"Not installed";
    // The guest data's actual disk use (the sparse file's allocated
    // blocks), not the disk's nominal size.
    unsigned long long used = [engine storageUsedBytes];
    NSByteCountFormatter *formatter = [[NSByteCountFormatter alloc] init];
    formatter.countStyle = NSByteCountFormatterCountStyleFile;
    return [formatter stringFromByteCount:(long long)used];
}

- (void)backgroundSwitchChanged:(UISwitch *)sender {
    [TXHaptics selection];
    [[TXBackgroundKeepAlive shared] setEnabled:sender.isOn];
    // Refresh the "Needs Location Always" detail for the new state.
    [self.tableView reloadData];
}

- (void)hapticsSwitchChanged:(UISwitch *)sender {
    // Tick on both edges: before applying off (after, the gate
    // would silence it), after applying on.
    if (!sender.isOn) [TXHaptics selection];
    [[NSUserDefaults standardUserDefaults] setBool:sender.isOn forKey:kTXHapticsEnabledDefaultsKey];
    if (sender.isOn) [TXHaptics selection];
}

#pragma mark - Reset guest data

- (void)onResetGuestData {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"Reset Guest Data"
                         message:@"Deletes the guest's saved data — installed packages, files, everything. The system image is untouched. The guest stops first, and the next boot creates a fresh data disk."
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                              style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Reset"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
        (void)action;
        [TXHaptics warning];
        [weakSelf resetGuestData];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)resetGuestData {
    KernEngine *engine = [KernEngine shared];
    // Stop the guest first: erasing the data disk under a running
    // guest would corrupt it. The erase waits until the engine
    // actually reports Stopped (kTermXStateChanged), with a 15 s
    // timeout — a fixed delay either erases too early or reports
    // a failure for a stop that was still in flight.
    TermXState state = engine.state;
    if (state == TermXStateRunning || state == TermXStateBooting
        || state == TermXStateSuspended || state == TermXStateStopping
        || state == TermXStateDownloading) {
        [engine stopGuest];
        __weak typeof(self) weakSelf = self;
        __block BOOL finished = NO;
        __block id observer = nil;
        void (^finish)(BOOL) = ^(BOOL stopped) {
            if (finished) return;
            finished = YES;
            if (observer) {
                [[NSNotificationCenter defaultCenter] removeObserver:observer];
                observer = nil;
            }
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            if (stopped) {
                [strongSelf eraseDataDiskAndReport];
            } else {
                UIAlertController *done = [UIAlertController
                    alertControllerWithTitle:@"Reset Failed"
                                     message:@"The guest did not stop in time — the data was not erased. Try again."
                              preferredStyle:UIAlertControllerStyleAlert];
                [done addAction:[UIAlertAction actionWithTitle:@"OK"
                                                         style:UIAlertActionStyleDefault handler:nil]];
                [strongSelf presentViewController:done animated:YES completion:nil];
            }
        };
        observer = [[NSNotificationCenter defaultCenter]
            addObserverForName:kTermXStateChanged object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
            (void)note;
            // Stopped after a running guest; Idle after cancelling
            // a download (stopGuest returns a download to Idle,
            // not Stopped). Either way the guest is off.
            TermXState state = [KernEngine shared].state;
            if (state == TermXStateStopped || state == TermXStateIdle) finish(YES);
        }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ finish(NO); });
        return;
    }
    [self eraseDataDiskAndReport];
}

- (void)eraseDataDiskAndReport {
    NSString *error = nil;
    BOOL ok = [[KernEngine shared] eraseDataDiskWithError:&error];
    NSString *message = ok
        ? @"Guest data erased. Return to the startup screen to boot a fresh guest."
        : [NSString stringWithFormat:@"Could not erase the guest data: %@",
           error ?: @"unknown error"];
    UIAlertController *done = [UIAlertController alertControllerWithTitle:
        ok ? @"Guest Data Erased" : @"Reset Failed"
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [done addAction:[UIAlertAction actionWithTitle:@"OK"
                                             style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:done animated:YES completion:nil];
    [self.tableView reloadData];
}

@end
