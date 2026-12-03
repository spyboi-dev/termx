// TXStartupViewController - see the header.
// SPDX-License-Identifier: GPL-2.0-or-later
#import "TXStartupViewController.h"
#import "TXHaptics.h"
#import "KernEngine.h"
#import "TXAboutViewController.h"
#import "TXLog.h"
#import "TXLogViewController.h"
#import "TXStikJITCoordinator.h"
#import "TXTheme.h"
#import "TerminalViewController.h"
#import <MetalKit/MetalKit.h>

// Andarium's teal, as in the screenshot: the dot, the "Starting"
// text, the in-progress detail, and the done check circles. It is
// the app accent (TXThemeAccentColor), shared with the terminal.
static UIColor *TXStartupTeal(void) {
    return TXThemeAccentColor();
}

typedef NS_ENUM(NSInteger, TXStartupRowState) {
    TXStartupRowPending, // not started yet: dim hollow circle
    TXStartupRowActive,  // running now: spinner, detail in teal
    TXStartupRowDone,    // really finished: teal check
    TXStartupRowFailed,  // failed: red outline, reason in red
    TXStartupRowUpdate   // done, but a newer image is available: teal check, detail in teal
};

@interface TXStartupViewController () <UIAdaptivePresentationControllerDelegate>
@property (nonatomic, strong) UIView *statusDot;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *timerLabel;
@property (nonatomic, strong) UIProgressView *progressView;
@property (nonatomic, strong) UILabel *reasonLabel;
// Crash notice: shown when the last guest session ended in a guest
// panic or kernel abort (see KernEngine.lastSessionCrashed). The
// auto-boot is held until the user chooses Start anyway or Start
// fresh, so a crash is never silently booted into again.
@property (nonatomic, strong) UILabel *crashLabel;
// Background note: the honest one-liner about the guest pausing
// when the app backgrounds (see KernEngine enterBackground).
@property (nonatomic, strong) UILabel *infoLabel;
@property (nonatomic, assign) BOOL crashChoiceShown; // refreshCrashNotice's verdict, read by refreshButtons in the same refresh pass. Derived scratch, not flow state: it is recomputed every refresh, so it stays here.
@property (nonatomic, strong) MTKView *guestView; // the guest framebuffer; never seen
@property (nonatomic, strong) UIButton *actionButton; // Install (or Start when the guest is powered off), by state
// Cancel, visible only while downloading: stops the download and
// returns to Idle ("Download cancelled — tap Install to resume").
@property (nonatomic, strong) UIButton *cancelButton;
// Secondary action, visible only when the guest is stopped and an
// update is available: boots the installed image as-is, so the user
// is never forced to update. The update stays available afterwards.
@property (nonatomic, strong) UIButton *startButton;
@property (nonatomic, strong) UIButton *eraseButton; // small destructive text button
@property (nonatomic, strong) NSMutableArray<UIView *> *rowIcons;
@property (nonatomic, strong) NSMutableArray<UIImageView *> *rowChecks;
@property (nonatomic, strong) NSMutableArray<UIActivityIndicatorView *> *rowSpinners;
@property (nonatomic, strong) NSMutableArray<UILabel *> *rowTitles;
@property (nonatomic, strong) NSMutableArray<UILabel *> *rowDetails;
// The row container views, in the same order: VoiceOver reads the
// row's state from the container's accessibilityLabel (see setRow:),
// so the containers must be kept, not just their subviews.
@property (nonatomic, strong) NSMutableArray<UIView *> *rowViews;
@property (nonatomic, strong, nullable) NSTimer *pollTimer;
@property (nonatomic, strong, nullable) id stateChangeObserver; // block-observer token: removeObserver:self does NOT remove a block observer, so the token itself must be kept and removed in dealloc
@property (nonatomic, strong) NSDate *startTime;
// The state seen on the previous refresh, so the elapsed timer
// resets only on the transition into a boot/install (see refresh),
// not on every refresh or foreground return.
@property (nonatomic, assign) TermXState previousState;
// Download rate: bytes and time of the last poll tick, so the
// "MB/s" figure is measured, not guessed.
@property (nonatomic, assign) int64_t lastReceived;
@property (nonatomic, strong, nullable) NSDate *lastRateTime;
@property (nonatomic, assign) double lastRate;
// Boot-failure sheet: shown once per entry into Failed (see
// maybePresentBootFailureSheet). Reset when the state leaves
// Failed, so a later failure shows it again. The weak sheet
// reference is nil once the sheet is dismissed, so it also tells
// whether the sheet is still up.
@property (nonatomic, assign) BOOL bootFailureSheetShown;
@property (nonatomic, weak, nullable) UIAlertController *bootFailureSheet;
@end

@implementation TXStartupViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = TXThemeBackgroundColor();
    self.startTime = [NSDate date];
    self.rowIcons = [NSMutableArray array];
    self.rowChecks = [NSMutableArray array];
    self.rowSpinners = [NSMutableArray array];
    self.rowTitles = [NSMutableArray array];
    self.rowDetails = [NSMutableArray array];
    self.rowViews = [NSMutableArray array];
    self.previousState = [KernEngine shared].state;

    // The guest's Metal view sits behind everything, full screen. The
    // runtime refuses a null view, and the startup screen and the
    // terminal are both opaque, so the framebuffer is never seen: the
    // console is the interface. It lives here, on the root screen,
    // because the guest boots from this screen, before any terminal
    // exists.
    self.guestView = [[MTKView alloc] initWithFrame:self.view.bounds];
    self.guestView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.guestView];

    // Top row: teal dot + "Starting" left, elapsed timer right.
    self.statusDot = [[UIView alloc] init];
    self.statusDot.backgroundColor = TXStartupTeal();
    // Half of the 10 pt dot: a derived value, not a theme token.
    self.statusDot.layer.cornerRadius = 5;
    self.statusDot.translatesAutoresizingMaskIntoConstraints = NO;
    [self.statusDot.widthAnchor constraintEqualToConstant:10].active = YES;
    [self.statusDot.heightAnchor constraintEqualToConstant:10].active = YES;

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.font = [UIFont boldSystemFontOfSize:16];
    self.statusLabel.textColor = TXStartupTeal();
    self.statusLabel.text = @"Starting";
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;

    self.timerLabel = [[UILabel alloc] init];
    self.timerLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    self.timerLabel.textColor = TXThemeSecondaryTextColor();
    self.timerLabel.text = @"0:00";
    self.timerLabel.translatesAutoresizingMaskIntoConstraints = NO;

    UIStackView *statusRow = [[UIStackView alloc] initWithArrangedSubviews:@[self.statusDot, self.statusLabel]];
    statusRow.axis = UILayoutConstraintAxisHorizontal;
    statusRow.spacing = 8;
    statusRow.alignment = UIStackViewAlignmentCenter;
    statusRow.translatesAutoresizingMaskIntoConstraints = NO;

    UIStackView *topRow = [[UIStackView alloc] initWithArrangedSubviews:@[statusRow, self.timerLabel]];
    topRow.axis = UILayoutConstraintAxisHorizontal;
    topRow.alignment = UIStackViewAlignmentCenter;
    topRow.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.font = [UIFont boldSystemFontOfSize:36];
    titleLabel.textColor = [UIColor whiteColor];
    titleLabel.text = @"TermX";
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;

    // Thin progress bar under the title: real progress only — the
    // install fraction while downloading, the boot phase once the
    // guest is booting (see KernEngine.bootProgress).
    self.progressView = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    self.progressView.translatesAutoresizingMaskIntoConstraints = NO;
    self.progressView.trackTintColor = TXThemeButtonBackground();
    self.progressView.progressTintColor = TXStartupTeal();
    self.progressView.progress = 0;

    // The checklist card: one rounded dark card holding the rows.
    UIView *card = [[UIView alloc] init];
    card.backgroundColor = TXThemeCardBackground();
    card.layer.cornerRadius = TXThemeCornerRadiusCard;
    card.layer.masksToBounds = YES;
    card.translatesAutoresizingMaskIntoConstraints = NO;

    NSArray<NSString *> *titles = @[@"System image", @"Linux kernel", @"Storage", @"Startup"];
    UIView *previousRow = nil;
    for (NSInteger i = 0; i < TXBootStepCount; i++) {
        UIView *row = [self makeRowWithTitle:titles[(NSUInteger)i]];
        [card addSubview:row];
        [NSLayoutConstraint activateConstraints:@[
            [row.leadingAnchor constraintEqualToAnchor:card.leadingAnchor],
            [row.trailingAnchor constraintEqualToAnchor:card.trailingAnchor],
            [row.heightAnchor constraintEqualToConstant:TXThemeChecklistRowHeightPt],
            previousRow ? [row.topAnchor constraintEqualToAnchor:previousRow.bottomAnchor] : [row.topAnchor constraintEqualToAnchor:card.topAnchor],
        ]];
        if (previousRow) {
            UIView *sep = [[UIView alloc] init];
            sep.backgroundColor = TXThemeSeparatorColor();
            sep.translatesAutoresizingMaskIntoConstraints = NO;
            [card addSubview:sep];
            [NSLayoutConstraint activateConstraints:@[
                [sep.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:60],
                [sep.trailingAnchor constraintEqualToAnchor:card.trailingAnchor],
                [sep.heightAnchor constraintEqualToConstant:1],
                [sep.topAnchor constraintEqualToAnchor:previousRow.bottomAnchor],
            ]];
        }
        previousRow = row;
    }
    [card.bottomAnchor constraintEqualToAnchor:previousRow.bottomAnchor].active = YES;

    // Plain-words reason, shown only when a step failed.
    self.reasonLabel = [[UILabel alloc] init];
    self.reasonLabel.font = [UIFont systemFontOfSize:14];
    self.reasonLabel.textColor = TXThemeReasonTextColor();
    self.reasonLabel.numberOfLines = 0;
    self.reasonLabel.hidden = YES;
    self.reasonLabel.translatesAutoresizingMaskIntoConstraints = NO;

    // Crash notice: the last run ended in a guest panic or kernel
    // abort. Shown only when the engine says so (see
    // refreshCrashNotice); the auto-boot waits for the user's choice.
    self.crashLabel = [[UILabel alloc] init];
    self.crashLabel.font = [UIFont systemFontOfSize:14];
    self.crashLabel.textColor = [UIColor systemRedColor];
    self.crashLabel.numberOfLines = 0;
    self.crashLabel.hidden = YES;
    self.crashLabel.translatesAutoresizingMaskIntoConstraints = NO;

    // Background note, always visible: the guest pauses when the app
    // backgrounds (its disk is saved first) and resumes on return.
    // It does not run in the background — say so plainly.
    self.infoLabel = [[UILabel alloc] init];
    self.infoLabel.font = [UIFont systemFontOfSize:13];
    self.infoLabel.textColor = TXThemeSecondaryTextColor();
    self.infoLabel.textAlignment = NSTextAlignmentCenter;
    self.infoLabel.numberOfLines = 0;
    self.infoLabel.text = @"When you leave the app, the guest pauses and its disk is saved first. It doesn't run in the background.";
    self.infoLabel.translatesAutoresizingMaskIntoConstraints = NO;

    // All controls live here, on this screen, and nowhere else:
    // Install is the only action button — one tap installs, then
    // the engine boots itself and the terminal opens on its own.
    // Log opens the live log view. The terminal window has no
    // buttons at all. The Start button is the exception: it appears
    // only when the guest is stopped and an update is available, so
    // the user can boot the installed image as-is instead of
    // updating. A hidden arranged subview collapses in the stack,
    // so it takes no space when it is not needed.
    self.actionButton = [self primaryButtonWithTitle:@"Install" action:@selector(actionTapped)];
    self.cancelButton = [self buttonWithTitle:@"Cancel" action:@selector(cancelDownloadTapped)];
    self.cancelButton.hidden = YES;
    self.startButton = [self buttonWithTitle:@"Start" action:@selector(startTapped)];
    self.startButton.hidden = YES;
    UIButton *logButton = [self buttonWithTitle:@"Log" action:@selector(logTapped)];
    UIButton *aboutButton = [self buttonWithTitle:@"About" action:@selector(aboutTapped)];
    UIStackView *buttons = [[UIStackView alloc] initWithArrangedSubviews:@[self.actionButton, self.cancelButton, self.startButton, logButton, aboutButton]];
    buttons.axis = UILayoutConstraintAxisVertical;
    buttons.spacing = 12;
    buttons.translatesAutoresizingMaskIntoConstraints = NO;

    // Erase data disk: small, destructive, clearly separate. The
    // persistent data disk is the guest's saved state; when it is
    // broken, this is the only way back short of deleting the app.
    self.eraseButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.eraseButton setTitle:@"Erase data disk…" forState:UIControlStateNormal];
    self.eraseButton.titleLabel.font = [UIFont systemFontOfSize:14];
    [self.eraseButton setTitleColor:[UIColor systemRedColor] forState:UIControlStateNormal];
    [self.eraseButton setTitleColor:[[UIColor systemRedColor] colorWithAlphaComponent:0.4] forState:UIControlStateDisabled];
    self.eraseButton.translatesAutoresizingMaskIntoConstraints = NO;
    // 44 pt hit area: a bare text button is ~20 pt tall and easy
    // to miss. The height only pads the tap target; with no
    // background fill it still reads as a text button.
    [self.eraseButton.heightAnchor constraintEqualToConstant:44].active = YES;
    [self.eraseButton addTarget:self action:@selector(eraseTapped) forControlEvents:UIControlEventTouchUpInside];

    // A spacer holds the title and card low on the screen, the way
    // the Andarium screen does, instead of crowding the top row.
    UIView *spacer = [[UIView alloc] init];
    spacer.translatesAutoresizingMaskIntoConstraints = NO;
    [spacer.heightAnchor constraintEqualToConstant:48].active = YES;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[topRow, spacer, titleLabel, self.progressView, card, self.reasonLabel, self.crashLabel, buttons, self.eraseButton, self.infoLabel]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 28;
    // The progress bar sits tight under the title, not a full
    // 28-point gap away.
    [stack setCustomSpacing:12 afterView:titleLabel];
    [stack setCustomSpacing:28 afterView:self.progressView];
    [stack setCustomSpacing:16 afterView:buttons];
    [stack setCustomSpacing:20 afterView:self.eraseButton];
    stack.translatesAutoresizingMaskIntoConstraints = NO;

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    // Opaque: the guest framebuffer behind this screen is never seen.
    scroll.backgroundColor = TXThemeBackgroundColor();
    [self.view addSubview:scroll];
    [scroll addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [self.guestView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.guestView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.guestView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.guestView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [scroll.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:16],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:24],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-24],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-24],
        [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-48],
    ]];

    __weak typeof(self) weakSelf = self;
    self.stateChangeObserver =
        [[NSNotificationCenter defaultCenter] addObserverForName:kTermXStateChanged
                                                           object:nil
                                                            queue:[NSOperationQueue mainQueue]
                                                       usingBlock:^(NSNotification * _Nonnull note) {
        (void)note;
        [weakSelf refresh];
        [weakSelf maybePresentTerminal];
    }];
}

- (void)dealloc {
    [self.pollTimer invalidate];
    if (self.stateChangeObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:self.stateChangeObserver];
    }
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self startPollTimer];
    [self refresh];
    // A new Running state may auto-present the terminal once; coming
    // back from the terminal must not re-trigger it. A suspended
    // guest counts as up here: it resumes on its own, and resetting
    // would re-present the terminal the user just swiped away from.
    if ([KernEngine shared].state != TermXStateRunning &&
        [KernEngine shared].state != TermXStateSuspended) {
        [KernEngine shared].flow.terminalPresented = NO;
    }
    [self maybePresentTerminal];
    // The automatic boot lives in refresh() (see maybeAutoBoot),
    // which just ran above: on launch with the guest installed
    // there is nothing else to do first, and the progress is
    // visible here from the first byte.
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.pollTimer invalidate];
    self.pollTimer = nil;
}

- (UIView *)makeRowWithTitle:(NSString *)title {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;

    UIView *icon = [[UIView alloc] init];
    // Half of the 28 pt icon: a derived value, not a theme token.
    icon.layer.cornerRadius = 14;
    icon.layer.borderWidth = 2;
    icon.layer.borderColor = [TXThemeDimmedColor() CGColor];
    icon.translatesAutoresizingMaskIntoConstraints = NO;
    [icon.widthAnchor constraintEqualToConstant:28].active = YES;
    [icon.heightAnchor constraintEqualToConstant:28].active = YES;

    UIImageView *check = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"checkmark"]];
    check.tintColor = [UIColor whiteColor];
    check.contentMode = UIViewContentModeScaleAspectFit;
    check.hidden = YES;
    check.translatesAutoresizingMaskIntoConstraints = NO;
    [icon addSubview:check];
    [NSLayoutConstraint activateConstraints:@[
        [check.centerXAnchor constraintEqualToAnchor:icon.centerXAnchor],
        [check.centerYAnchor constraintEqualToAnchor:icon.centerYAnchor],
        [check.widthAnchor constraintEqualToConstant:16],
        [check.heightAnchor constraintEqualToConstant:16],
    ]];

    UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    spinner.color = TXStartupTeal();
    spinner.hidden = YES;
    spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [icon addSubview:spinner];
    [NSLayoutConstraint activateConstraints:@[
        [spinner.centerXAnchor constraintEqualToAnchor:icon.centerXAnchor],
        [spinner.centerYAnchor constraintEqualToAnchor:icon.centerYAnchor],
    ]];

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.font = [UIFont boldSystemFontOfSize:16];
    titleLabel.textColor = [UIColor whiteColor];
    titleLabel.text = title;
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *detailLabel = [[UILabel alloc] init];
    detailLabel.font = [UIFont systemFontOfSize:14];
    detailLabel.textColor = TXThemeSecondaryTextColor();
    // Two lines, truncated: a download detail such as "Downloading…
    // 42% · 56 MiB of 116 MiB · 2.1 MiB/s" is ~49 chars (~360 pt)
    // in a ~298 pt area, so one line truncates it on iPhone 15
    // Plus — and an uncapped detail (the corrupt-disk message,
    // ~152 chars) wraps to four lines and crowds into the
    // neighbouring rows. setRow: caps the text as well; the full
    // text stays in the log. The 68 pt row still fits: title
    // (16 pt) + spacing + two detail lines (14 pt each) is ~55 pt.
    detailLabel.numberOfLines = 2;
    detailLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    detailLabel.translatesAutoresizingMaskIntoConstraints = NO;

    UIStackView *labels = [[UIStackView alloc] initWithArrangedSubviews:@[titleLabel, detailLabel]];
    labels.axis = UILayoutConstraintAxisVertical;
    labels.spacing = 2;
    labels.translatesAutoresizingMaskIntoConstraints = NO;

    [row addSubview:icon];
    [row addSubview:labels];
    [NSLayoutConstraint activateConstraints:@[
        [icon.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:20],
        [icon.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [labels.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:16],
        [labels.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-20],
        [labels.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
    ]];

    [self.rowIcons addObject:icon];
    [self.rowChecks addObject:check];
    [self.rowSpinners addObject:spinner];
    [self.rowTitles addObject:titleLabel];
    [self.rowDetails addObject:detailLabel];
    // The container is the accessibility element: its label (set in
    // setRow:) names the row and its state, so VoiceOver does not
    // have to infer done/active/failed from colour or icon alone.
    row.isAccessibilityElement = YES;
    [self.rowViews addObject:row];
    return row;
}

- (UIButton *)buttonWithTitle:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont boldSystemFontOfSize:16];
    [button setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [button setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.5] forState:UIControlStateDisabled];
    button.backgroundColor = TXThemeButtonBackground();
    button.layer.cornerRadius = TXThemeCornerRadiusButton;
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button.heightAnchor constraintEqualToConstant:TXThemePrimaryButtonHeightPt].active = YES;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

// The primary action (Install / Start / Update / Terminal): teal
// fill, so it reads as primary at a glance. Log, About and the
// second Start button stay quiet (see buttonWithTitle). The title
// is black, not white: white on this teal is 2.6:1, black is 8.08:1.
- (UIButton *)primaryButtonWithTitle:(NSString *)title action:(SEL)action {
    UIButton *button = [self buttonWithTitle:title action:action];
    button.backgroundColor = TXStartupTeal();
    [button setTitleColor:[UIColor blackColor] forState:UIControlStateNormal];
    return button;
}

- (void)startPollTimer {
    [self.pollTimer invalidate];
    __weak typeof(self) weakSelf = self;
    // Half a second: the download watcher reports every 0.25 s,
    // and the elapsed timer wants a fresh second anyway.
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer * _Nonnull timer) {
        (void)timer;
        [weakSelf refresh];
    }];
}

- (void)refresh {
    // Elapsed timer: reset when a boot or install starts, so
    // returning from a long terminal session does not leave a large
    // meaningless time on screen. Only on the transition into
    // Downloading/Booting — never on every refresh — so a
    // background/foreground return does not reset it spuriously.
    TermXState currentState = [KernEngine shared].state;
    if ((currentState == TermXStateDownloading || currentState == TermXStateBooting) &&
        self.previousState != TermXStateDownloading && self.previousState != TermXStateBooting) {
        self.startTime = [NSDate date];
        if (currentState == TermXStateDownloading) {
            // Fresh rate baseline for this download: the rate is
            // measured from lastReceived, which otherwise still
            // holds the previous install's ~121 MB, so the strict
            // > in downloadDetail never fires again and the rate
            // stays 0 for the whole download.
            self.lastReceived = 0;
            self.lastRateTime = nil;
            self.lastRate = 0;
        }
    }
    // The guest reached the prompt: one success haptic on the
    // boot transition (the terminal presents right after; it
    // does not fire its own, or the two would double).
    if (currentState == TermXStateRunning &&
        (self.previousState == TermXStateBooting || self.previousState == TermXStateDownloading)) {
        [TXHaptics success];
    }
    self.previousState = currentState;
    NSTimeInterval elapsed = [[NSDate date] timeIntervalSinceDate:self.startTime];
    self.timerLabel.text = [NSString stringWithFormat:@"%lu:%02lu",
                            (unsigned long)(elapsed / 60), (unsigned long)((NSInteger)elapsed % 60)];
    [self refreshHeader];
    [self refreshRows];
    [self refreshCrashNotice];
    [self refreshButtons];
    self.progressView.progress = (float)[KernEngine shared].bootProgress;
    // The automatic flow lives here, so every path that updates the
    // screen also considers it: install completing, a cold launch,
    // and the poll tick after returning to the foreground when the
    // install finished while backgrounded.
    [self maybeAutoBoot];
    [self maybeScheduleBootRetry];
    [self maybeStartPendingUpdate];
    [self maybePresentBootFailureSheet];
}

// The one button follows the engine state, and only the state:
// Install when nothing is installed (or the last step failed —
// except a failed Storage step with a disk present, where the
// button offers erasing the corrupt disk instead, since
// reinstalling the image would fail on the same disk again),
// Update when a newer image is available and the guest is stopped
// (or running — tapping it stops the guest first, then installs),
// except when the crash choice is showing, where the button is
// Start anyway instead and Update waits until after the start.
// Start when the guest is installed but powered off, Terminal when
// the guest is running and no update is available (the way back
// after swiping down from the terminal), disabled with the live
// phase while something is in flight. The boot itself is
// automatic (see maybeAutoBoot) — there is no Boot button to tap.
// Erase is live only when nothing is running. The Start button is
// the second choice when an update is available and the guest is
// stopped: it boots the installed image as-is, and the update stays
// available for next time.
- (void)refreshButtons {
    KernEngine *engine = [KernEngine shared];
    // The Start button lives in two places: the stopped-with-update
    // state (boot the installed image as-is), and the crash choice
    // (Start fresh — erase the data disk and boot). In the crash
    // choice it is the second option next to Start anyway.
    BOOL crashChoice = self.crashChoiceShown;
    self.startButton.hidden = !((engine.state == TermXStateStopped && engine.updateAvailable) || crashChoice);
    if (crashChoice) {
        [self.startButton setTitle:@"Start fresh" forState:UIControlStateNormal];
    } else if (engine.state == TermXStateStopped && engine.updateAvailable) {
        [self.startButton setTitle:@"Start" forState:UIControlStateNormal];
    }
    switch (engine.state) {
        case TermXStateIdle:
        case TermXStateFailed:
            if (engine.state == TermXStateFailed && engine.failedStep == TXBootStepStorage && engine.dataDiskExists) {
                // A damaged data disk: reinstalling the image would
                // boot into the same broken disk and fail again.
                // The button offers the real remedy instead — the
                // erase confirmation flow (see actionTapped). Once
                // the disk is gone there is nothing to erase, so the
                // button goes back to Install.
                [self.actionButton setTitle:@"Erase data disk and start fresh" forState:UIControlStateNormal];
            } else {
                [self.actionButton setTitle:@"Install" forState:UIControlStateNormal];
            }
            self.actionButton.enabled = YES;
            break;
        case TermXStateStopped:
            if (crashChoice) {
                // The crash choice outranks the update prompt:
                // the crash label promises "Start anyway, or Start
                // fresh", and there is no way to boot the old image
                // as-is if this button says Update. Update stays
                // available after starting.
                [self.actionButton setTitle:@"Start anyway" forState:UIControlStateNormal];
            } else if (engine.updateAvailable) {
                [self.actionButton setTitle:@"Update" forState:UIControlStateNormal];
            } else {
                [self.actionButton setTitle:@"Start" forState:UIControlStateNormal];
            }
            self.actionButton.enabled = YES;
            break;
        case TermXStateReady:
            if (crashChoice) {
                // The auto-boot is held for the crash choice (see
                // maybeAutoBoot): this button is Start anyway.
                [self.actionButton setTitle:@"Start anyway" forState:UIControlStateNormal];
                self.actionButton.enabled = YES;
            } else {
                [self.actionButton setTitle:@"Starting…" forState:UIControlStateNormal];
                self.actionButton.enabled = NO;
            }
            break;
        case TermXStateDownloading:
            [self.actionButton setTitle:@"Downloading…" forState:UIControlStateNormal];
            self.actionButton.enabled = NO;
            break;
        case TermXStateBooting:
            [self.actionButton setTitle:@"Starting…" forState:UIControlStateNormal];
            self.actionButton.enabled = NO;
            break;
        case TermXStateStopping:
            [self.actionButton setTitle:@"Stopping…" forState:UIControlStateNormal];
            self.actionButton.enabled = NO;
            break;
        case TermXStateRunning:
        case TermXStateSuspended:
            // Suspended behaves like Running here: the guest is up
            // (frozen, not off), and the button is the way back to
            // the terminal — the foreground resume runs on its own.
            if (engine.updateAvailable) {
                [self.actionButton setTitle:@"Update" forState:UIControlStateNormal];
                self.actionButton.enabled = YES;
            } else {
                // The guest is running and no update is available:
                // the button is the way back to the terminal after
                // swiping down to this screen. (An update while
                // running keeps the Update button above.)
                [self.actionButton setTitle:@"Terminal" forState:UIControlStateNormal];
                self.actionButton.enabled = YES;
            }
            break;
    }
    // Cancel is only offered while downloading: stopGuest cancels
    // the download (resume data is saved) and returns to Idle.
    self.cancelButton.hidden = (engine.state != TermXStateDownloading);
    // Erase is live only when nothing is running and a data disk
    // actually exists: with no disk there is nothing to erase, and
    // a tap would only ever report failure.
    self.eraseButton.enabled = (engine.state != TermXStateDownloading &&
                                engine.state != TermXStateBooting &&
                                engine.state != TermXStateRunning &&
                                engine.state != TermXStateStopping &&
                                engine.state != TermXStateSuspended &&
                                engine.dataDiskExists);
    // The primary button stays teal when disabled, only dimmer —
    // never grey — so it still reads as the same button while
    // "Starting…" or "Downloading…". (The erase button dims via
    // its Disabled title color instead; it has no fill.)
    if (self.actionButton.enabled) {
        self.actionButton.backgroundColor = TXStartupTeal();
    } else {
        self.actionButton.backgroundColor = [TXStartupTeal() colorWithAlphaComponent:0.35];
    }
}

- (void)refreshHeader {
    KernEngine *engine = [KernEngine shared];
    NSString *text = @"Ready";
    UIColor *dot = TXThemeDimmedColor();
    UIColor *labelColor = TXThemeSecondaryTextColor();
    switch (engine.state) {
        case TermXStateDownloading:
            text = @"Downloading"; dot = TXStartupTeal(); labelColor = TXStartupTeal();
            break;
        case TermXStateBooting:
            text = @"Starting"; dot = TXStartupTeal(); labelColor = TXStartupTeal();
            break;
        case TermXStateStopping:
            text = @"Stopping"; dot = TXStartupTeal(); labelColor = TXStartupTeal();
            break;
        case TermXStateSuspended:
            text = @"Suspended"; dot = [UIColor systemOrangeColor]; labelColor = [UIColor systemOrangeColor];
            break;
        case TermXStateRunning:
            text = @"Running"; dot = [UIColor systemGreenColor]; labelColor = [UIColor systemGreenColor];
            break;
        case TermXStateFailed:
            text = @"Failed"; dot = [UIColor systemRedColor]; labelColor = [UIColor systemRedColor];
            break;
        case TermXStateReady:
        case TermXStateStopped:
            text = @"Ready"; dot = TXThemeDimmedColor(); labelColor = TXThemeSecondaryTextColor();
            break;
        case TermXStateIdle:
            // Nothing installed yet: "Ready" would claim a guest
            // that does not exist. The engine's own initial status
            // text says "Not installed yet — tap Install".
            text = @"Not installed"; dot = TXThemeDimmedColor(); labelColor = TXThemeSecondaryTextColor();
            break;
    }
    self.statusLabel.text = text;
    self.statusLabel.textColor = labelColor;
    self.statusDot.backgroundColor = dot;

    // The honest reason, only when a step failed. While it is
    // downloading, booting or running there is nothing to say.
    NSString *reason = nil;
    if (engine.state == TermXStateFailed) {
        reason = engine.statusText ?: @"Something failed — check the log for the exact reason.";
        // Cap the raw status text: it can include raw console lines,
        // and this label is a one-line reason, not a log view.
        if (reason.length > 200) {
            reason = [[reason substringToIndex:200] stringByAppendingString:@"…"];
        }
    }
    self.reasonLabel.hidden = (reason == nil);
    self.reasonLabel.text = reason ?: @"";
}

// Crash notice (Phase 3): when the last guest session ended in a
// guest panic or kernel abort, say so on screen with the reason, and
// hold the auto-boot until the user chooses. The choice is shown
// only before a boot (Ready/Stopped): once the guest is up, failed,
// or downloading, the notice has nothing to gate. crashChoiceShown
// is the verdict refreshButtons reads in the same refresh pass.
- (void)refreshCrashNotice {
    KernEngine *engine = [KernEngine shared];
    BOOL show = engine.lastSessionCrashed && !engine.flow.crashAcknowledged &&
                (engine.state == TermXStateReady || engine.state == TermXStateStopped);
    self.crashChoiceShown = show;
    self.crashLabel.hidden = !show;
    if (show) {
        // Plain words only: the session message can be a raw kernel
        // panic line ("Attempted to kill init!"), which means
        // nothing to the user on this screen. The raw line stays in
        // the log; here the user only needs to know what happened
        // and what the two buttons do.
        NSString *what = ([engine.lastSessionEnd isEqualToString:@"kernel-abort"] ? @"kernel abort" : @"guest panic");
        self.crashLabel.text = [NSString stringWithFormat:@"The last run crashed (%@). Start anyway, or Start fresh to erase the data disk and begin again.", what];
    }
}

// Each row is driven only by what the engine really reports.
// System image is Done when the image exists on disk with the
// right hash (KernEngine.guestInstalled); Linux kernel is Done
// when init is running (the UML_BOOT_SWITCH_ROOT marker, i.e.
// bootPhase Services or Ready); Storage is Done when the persistent
// data disk was created or reused for this boot; Startup is Done
// when the login prompt was seen (state Running). A row is Done only
// when its step really finished, never on a guess.
- (void)refreshRows {
    KernEngine *engine = [KernEngine shared];
    BOOL failed = engine.state == TermXStateFailed;
    NSInteger failedStep = engine.failedStep;
    NSString *status = engine.statusText ?: @"";

    // System image. A version difference is an update, never a
    // failure: the row stays done (the installed image is valid and
    // booting) and says an update is available in teal. Only a
    // genuinely damaged image fails this row.
    if (failed && failedStep == TXBootStepImage) {
        [self setRow:TXBootStepImage state:TXStartupRowFailed detail:status];
    } else if ([engine guestInstalled]) {
        if (engine.updateAvailable) {
            // Name the installed release alongside the update, so
            // the user can see what is actually running. The tag is
            // only known when the installed image IS this build's
            // release (installedImageRelease); an older image's tag
            // is not pinned anywhere, so it reads "older release"
            // rather than guessing a tag.
            NSString *installed = engine.installedImageRelease;
            NSString *detail = installed
                ? [NSString stringWithFormat:@"Update available · installed %@", installed]
                : @"Update available · installed older release";
            [self setRow:TXBootStepImage state:TXStartupRowUpdate detail:detail];
        } else {
            [self setRow:TXBootStepImage state:TXStartupRowDone detail:engine.imageDetail];
        }
    } else if (engine.state == TermXStateDownloading) {
        [self setRow:TXBootStepImage state:TXStartupRowActive detail:[self downloadDetail]];
    } else {
        // 116 MiB, not MB: the .gz is 121,424,080 bytes = 115.8 MiB.
        [self setRow:TXBootStepImage state:TXStartupRowPending detail:@"Debian trixie slim · 116 MiB"];
    }

    // Linux kernel.
    if (failed && failedStep == TXBootStepKernel) {
        [self setRow:TXBootStepKernel state:TXStartupRowFailed detail:status];
    } else if (engine.bootPhase == TXBootPhaseServices || engine.bootPhase == TXBootPhaseReady ||
               engine.state == TermXStateRunning || engine.state == TermXStateSuspended) {
        [self setRow:TXBootStepKernel state:TXStartupRowDone detail:engine.kernelDetail];
    } else if (engine.state == TermXStateBooting) {
        [self setRow:TXBootStepKernel state:TXStartupRowActive detail:@"Booting kernel…"];
    } else {
        [self setRow:TXBootStepKernel state:TXStartupRowPending detail:engine.kernelDetail];
    }

    // Storage.
    if (failed && failedStep == TXBootStepStorage) {
        [self setRow:TXBootStepStorage state:TXStartupRowFailed detail:status];
    } else if (engine.dataDiskReady) {
        NSString *detail = [NSString stringWithFormat:@"%@ used of %@",
                            TXFormatBytes(engine.storageUsedBytes),
                            TXFormatBytes(engine.storageTotalBytes)];
        [self setRow:TXBootStepStorage state:TXStartupRowDone detail:detail];
    } else if (engine.state == TermXStateBooting) {
        [self setRow:TXBootStepStorage state:TXStartupRowActive detail:@"Opening data disk…"];
    } else if (engine.dataDiskExists) {
        // The disk exists from an earlier boot, so its usage is
        // already known from the file itself — show it here even
        // though this boot has not opened it yet. The row stays
        // Pending: opening the disk for this boot is still to come.
        NSString *detail = [NSString stringWithFormat:@"%@ used of %@",
                            TXFormatBytes(engine.storageUsedBytes),
                            TXFormatBytes(engine.storageTotalBytes)];
        [self setRow:TXBootStepStorage state:TXStartupRowPending detail:detail];
    } else {
        [self setRow:TXBootStepStorage state:TXStartupRowPending detail:@"Data disk · persists across boots"];
    }

    // Startup.
    if (failed && failedStep == TXBootStepStartup) {
        [self setRow:TXBootStepStartup state:TXStartupRowFailed detail:status];
    } else if (engine.state == TermXStateRunning || engine.state == TermXStateSuspended) {
        [self setRow:TXBootStepStartup state:TXStartupRowDone detail:@"Shell ready · logged in as termx"];
    } else if (engine.state == TermXStateBooting) {
        // The live phase, in teal: "Starts services" once init is
        // running, the engine status before that.
        NSString *detail = engine.bootPhase == TXBootPhaseServices ? @"Starts services" : status;
        [self setRow:TXBootStepStartup state:TXStartupRowActive detail:detail];
    } else {
        [self setRow:TXBootStepStartup state:TXStartupRowPending detail:@"Starts services"];
    }
}

// "Downloading… 42% · 56 MiB of 116 MiB · 2.1 MiB/s", from the real
// byte counts the download watcher reports. The rate is measured
// between poll ticks; it is omitted until two ticks exist. The rate
// timestamp only moves when bytes actually arrive, so a stalled
// download (no new bytes for over a second — two poll ticks) drops
// the rate to 0 instead of showing a stale MiB/s forever.
- (NSString *)downloadDetail {
    KernEngine *engine = [KernEngine shared];
    int64_t received = engine.downloadReceived;
    int64_t expected = engine.downloadExpected;
    if (expected <= 0) return engine.statusText ?: @"Downloading…";
    double pct = (double)received / (double)expected * 100.0;
    NSDate *now = [NSDate date];
    if (received > self.lastReceived) {
        if (self.lastRateTime) {
            NSTimeInterval dt = [now timeIntervalSinceDate:self.lastRateTime];
            if (dt > 0) self.lastRate = (double)(received - self.lastReceived) / dt;
        }
        self.lastReceived = received;
        self.lastRateTime = now;
    } else if (self.lastRateTime && [now timeIntervalSinceDate:self.lastRateTime] > 1.0) {
        self.lastRate = 0;
    }
    NSString *base = [NSString stringWithFormat:@"Downloading… %.0f%% · %@ of %@",
                      pct, TXFormatBytes((unsigned long long)received),
                      TXFormatBytes((unsigned long long)expected)];
    if (self.lastRate > 0) {
        return [base stringByAppendingFormat:@" · %@/s", TXFormatBytes((unsigned long long)self.lastRate)];
    }
    return base;
}

- (void)setRow:(NSInteger)row state:(TXStartupRowState)state detail:(NSString *)detail {
    UIView *icon = self.rowIcons[(NSUInteger)row];
    UIImageView *check = self.rowChecks[(NSUInteger)row];
    UIActivityIndicatorView *spinner = self.rowSpinners[(NSUInteger)row];
    UILabel *title = self.rowTitles[(NSUInteger)row];
    UILabel *detailLabel = self.rowDetails[(NSUInteger)row];
    // Cap the detail: the fixed 68 pt row fits two detail lines,
    // and a long status (the corrupt-disk message, ~152 chars)
    // would wrap to four and crowd into the neighbouring rows.
    // The full text stays in the log.
    if (detail.length > 100) {
        detail = [[detail substringToIndex:100] stringByAppendingString:@"…"];
    }
    detailLabel.text = detail;
    // The state is otherwise colour, icon and spinner only, which
    // VoiceOver cannot see: name it on the row container (see
    // makeRowWithTitle), e.g. "System image, done".
    NSString *stateWord = nil;
    switch (state) {
        case TXStartupRowDone: stateWord = @"done"; break;
        case TXStartupRowUpdate: stateWord = @"done, update available"; break;
        case TXStartupRowActive: stateWord = @"in progress"; break;
        case TXStartupRowFailed: stateWord = @"failed"; break;
        case TXStartupRowPending: stateWord = @"not started"; break;
    }
    self.rowViews[(NSUInteger)row].accessibilityLabel =
        [NSString stringWithFormat:@"%@, %@", title.text, stateWord];
    switch (state) {
        case TXStartupRowDone:
            icon.backgroundColor = TXStartupTeal();
            icon.layer.borderWidth = 0;
            check.hidden = NO;
            [spinner stopAnimating];
            spinner.hidden = YES;
            title.textColor = [UIColor whiteColor];
            detailLabel.textColor = TXThemeSecondaryTextColor();
            break;
        case TXStartupRowUpdate:
            // The image is fine (teal check, like Done) — but a
            // newer one exists, so the detail says so in teal.
            // Never red, never a failure: this is a normal state.
            icon.backgroundColor = TXStartupTeal();
            icon.layer.borderWidth = 0;
            check.hidden = NO;
            [spinner stopAnimating];
            spinner.hidden = YES;
            title.textColor = [UIColor whiteColor];
            detailLabel.textColor = TXStartupTeal();
            break;
        case TXStartupRowActive:
            icon.backgroundColor = [UIColor clearColor];
            icon.layer.borderWidth = 0;
            check.hidden = YES;
            spinner.hidden = NO;
            [spinner startAnimating];
            title.textColor = [UIColor whiteColor];
            detailLabel.textColor = TXStartupTeal();
            break;
        case TXStartupRowFailed:
            icon.backgroundColor = [UIColor clearColor];
            icon.layer.borderWidth = 2;
            icon.layer.borderColor = [[UIColor systemRedColor] CGColor];
            check.hidden = YES;
            [spinner stopAnimating];
            spinner.hidden = YES;
            title.textColor = [UIColor whiteColor];
            detailLabel.textColor = [UIColor systemRedColor];
            break;
        case TXStartupRowPending:
            icon.backgroundColor = [UIColor clearColor];
            icon.layer.borderWidth = 2;
            icon.layer.borderColor = [TXThemeDimmedColor() CGColor];
            check.hidden = YES;
            [spinner stopAnimating];
            spinner.hidden = YES;
            title.textColor = TXThemeDimmedColor();
            detailLabel.textColor = TXThemeSecondaryTextColor();
            break;
    }
}

// Automatic boot: one tap on Install is the whole flow. When the
// engine reaches Ready — the install just finished, or a cold launch
// with the guest already installed — boot at once, once per launch.
// Only while the app is in the foreground: booting while
// backgrounded would fight iOS for CPU it will not give. If the
// install finished while backgrounded, the flag stays clear and the
// poll tick after the return to the foreground boots instead.
// Best-effort JIT for the boot: when Built-in StikJIT is selected
// and JIT is not on yet, the coordinator enables it in the
// background. It never blocks or delays the boot: the guest runs
// natively without JIT, so a JIT failure only lands in the log and
// in About.
- (void)autoEnableJITForBoot {
    [[TXStikJITCoordinator shared] autoEnableJITBestEffort];
}

- (void)maybeAutoBoot {
    KernEngine *engine = [KernEngine shared];
    if (engine.state != TermXStateReady) return;
    if (engine.flow.autoBootDone) return;
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;
    // Wait for the launch update check to settle before auto-booting:
    // if a newer image is available the engine holds the guest
    // stopped (see KernEngine checkForImageUpdateForLaunch) and the
    // Update button is the choice, not a race with the auto-boot.
    // The 0.5 s poll tick re-enters here once the check has settled,
    // so nothing is lost by waiting.
    if (engine.launchUpdateCheckInFlight) return;
    // Never silently auto-boot into a crash (Phase 3): when the last
    // session ended in a guest panic or kernel abort, the auto-boot
    // waits until the user chooses Start anyway or Start fresh on
    // this screen. The choice is recorded in crashAcknowledged.
    if (engine.lastSessionCrashed && !engine.flow.crashAcknowledged) return;
    // Never hand run() a zero-sized view: the runtime refuses a
    // zero display geometry with -1, and a boot on the first tick
    // before layout would burn the one automatic boot on exactly
    // that. Wait for the next poll tick instead; if the view still
    // has no size after 10 s, boot anyway so the pre-flight names
    // the failure on screen instead of waiting forever.
    if (self.guestView.bounds.size.width <= 0 || self.guestView.bounds.size.height <= 0) {
        if (!engine.flow.autoBootDeferredSince) {
            engine.flow.autoBootDeferredSince = [NSDate date];
            TXLogEngine(@"Auto-boot deferred: guest view has no size yet — waiting for layout");
        } else if ([[NSDate date] timeIntervalSinceDate:engine.flow.autoBootDeferredSince] > 10.0) {
            TXLogEngine(@"Auto-boot: guest view still has no size after 10 s — booting anyway so the failure is named");
            engine.flow.autoBootDeferredSince = nil;
            engine.flow.autoBootDone = YES;
            TXLogEngine(@"Auto-boot: guest is ready, starting the engine");
            [self autoEnableJITForBoot];
            [engine bootOnView:self.guestView];
        }
        return;
    }
    engine.flow.autoBootDeferredSince = nil;
    engine.flow.autoBootDone = YES;
    TXLogEngine(@"Auto-boot: guest is ready, starting the engine");
    [self autoEnableJITForBoot];
    [engine bootOnView:self.guestView];
}

// One automatic retry if a boot fails: a failed kernel or storage
// step is often transient (a bad first dlopen, a disk still
// settling). An install failure (failedStep Image) is not retried
// here — the image itself is the problem, and Install is the tap
// for that. If the retry also fails, the Install button is the
// fallback: it re-checks the image (cheap when it is already
// verified) and boots again.
- (void)maybeScheduleBootRetry {
    KernEngine *engine = [KernEngine shared];
    if (engine.state != TermXStateFailed) {
        engine.flow.bootRetryScheduled = NO;
        return;
    }
    if (engine.failedStep == TXBootStepImage) return;
    // A corrupt data disk is not retried: the retry would fail
    // identically, and the remedy is Erase, not another boot.
    if (!engine.lastFailureRetryable) return;
    if (engine.flow.bootRetryScheduled || engine.flow.bootRetryUsed) return;
    engine.flow.bootRetryScheduled = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(self) strongSelf = weakSelf;
        if (!strongSelf) return;
        KernEngine *engine2 = [KernEngine shared];
        engine2.flow.bootRetryScheduled = NO;
        if (engine2.state != TermXStateFailed) return;
        if (engine2.failedStep == TXBootStepImage) return;
        if (engine2.flow.bootRetryUsed) return;
        engine2.flow.bootRetryUsed = YES;
        // Retry on the existing disk: a kernel or storage failure
        // does not prove the disk is at fault, and erasing it would
        // delete the user's installed packages and files. Erase
        // stays a manual tap only (the Erase data disk button).
        TXLogEngine(@"Boot failed — retrying automatically");
        [engine2 bootOnView:strongSelf.guestView];
    });
}

// Boot-failure sheet (Swipterm's BootFailurePrompt pattern: the
// failure message and its named actions in one place, instead of
// the remedy hiding in button labels). Shown once per entry into
// Failed: refresh() polls every 0.5 s, so the flag — not the poll —
// decides. A sheet already up is never re-presented, and a sheet
// dismissed for this failure stays dismissed until the state
// leaves Failed and fails again. When the failure ends (a retry
// is booting, or the user reinstalled) the sheet comes down on its
// own, so it never sits over a booting guest or blocks the
// terminal auto-presentation. No kernel picker: TermX has one
// kernel, so there is nothing to pick.
- (void)maybePresentBootFailureSheet {
    KernEngine *engine = [KernEngine shared];
    if (engine.state != TermXStateFailed) {
        self.bootFailureSheetShown = NO;
        // Take the sheet down if it is still up and not already
        // dismissing (the user tapped an action and its dismissal
        // is in flight — a second dismiss would warn).
        if (self.bootFailureSheet && self.presentedViewController == self.bootFailureSheet &&
            !self.bootFailureSheet.beingDismissed) {
            [self dismissViewControllerAnimated:YES completion:nil];
        }
        return;
    }
    if (self.bootFailureSheetShown) return;
    if (!self.view.window) return;
    // Something else is already up (Log, About, the size sheet,
    // the erase confirmation): wait for it to close. The flag
    // stays clear, so the next poll tick shows the sheet then.
    if (self.presentedViewController) return;
    self.bootFailureSheetShown = YES;
    [TXHaptics error];
    // The existing status text, capped the same way as the reason
    // label in refreshHeader: it can carry a raw console line.
    NSString *reason = engine.statusText ?: @"Something failed — check the log for the exact reason.";
    if (reason.length > 200) {
        reason = [[reason substringToIndex:200] stringByAppendingString:@"…"];
    }
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Boot failed"
                                                                   message:reason
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    // Every action runs after the sheet finishes dismissing: the
    // sheet dismisses itself on tap, and presenting another sheet
    // (Log, the erase confirmation, the size picker) while that
    // dismissal is in flight warns. Retry and Reinstall need no
    // presentation, but the same deferral keeps them out of the
    // dismissal too.
    [sheet addAction:[UIAlertAction actionWithTitle:@"Retry now" style:UIAlertActionStyleDefault handler:^(__kindof UIAlertAction *action) {
        (void)action;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf retryBootNow];
        });
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"View logs" style:UIAlertActionStyleDefault handler:^(__kindof UIAlertAction *action) {
        (void)action;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf logTapped];
        });
    }]];
    // The remedy follows the actionButton's own condition, not just
    // the step: a storage failure with a disk present is fixed by
    // erasing it (reinstalling would boot into the same broken disk
    // again); with no disk there is nothing to erase, so the
    // install flow — which creates the disk — is the remedy.
    if (engine.failedStep == TXBootStepStorage && engine.dataDiskExists) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"Erase data disk and start fresh" style:UIAlertActionStyleDestructive handler:^(__kindof UIAlertAction *action) {
            (void)action;
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                [strongSelf eraseTapped];
            });
        }]];
    } else {
        [sheet addAction:[UIAlertAction actionWithTitle:@"Reinstall image" style:UIAlertActionStyleDefault handler:^(__kindof UIAlertAction *action) {
            (void)action;
            [TXHaptics warning];
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                [strongSelf actionTapped];
            });
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.actionButton;
    sheet.popoverPresentationController.sourceRect = self.actionButton.bounds;
    self.bootFailureSheet = sheet;
    [self presentViewController:sheet animated:YES completion:nil];
}

// Manual boot retry: the same three calls as a manual Start (see
// startTapped and the Stopped branch of actionTapped) — a fresh
// automatic retry if this boot fails, JIT best-effort, then boot
// on the guest view. Booting from Failed is the path the automatic
// retry already uses (see maybeScheduleBootRetry).
- (void)retryBootNow {
    KernEngine *engine = [KernEngine shared];
    if (engine.state != TermXStateFailed) return;
    [engine.flow resetRetry];
    [self autoEnableJITForBoot];
    [engine bootOnView:self.guestView];
}

// The pending Update: the user tapped Update while the guest was
// running, and the guest has now actually stopped. Install the new
// image now — the pipeline replaces the image file, which is only
// safe once the guest is off. If the stop itself failed instead,
// drop the pending update: the user can tap Update again.
- (void)maybeStartPendingUpdate {
    KernEngine *engine = [KernEngine shared];
    if (!engine.flow.updateAfterStop) return;
    if (engine.state == TermXStateStopped) {
        engine.flow.updateAfterStop = NO;
        [engine.flow resetForInstall];
        TXLogEngine(@"Update: guest stopped, installing the new image");
        [engine installGuestWithCompletion:nil];
    } else if (engine.state == TermXStateFailed) {
        engine.flow.updateAfterStop = NO;
        TXLogEngine(@"Update: the guest failed to stop — update cancelled, tap Update to try again");
    }
}

// Present the terminal once the shell is really ready. A short
// beat at full green first, so the user sees every check done. If
// the log screen is open on top, wait until it closes instead of
// yanking it away. If About (or another non-Log screen) is open,
// re-arm instead: closing it presents the terminal. Coming back
// from the terminal (swipe down from the top edge) does not
// re-trigger this: the user chose to return.
- (void)maybePresentTerminal {
    if ([KernEngine shared].state != TermXStateRunning) return;
    if ([KernEngine shared].flow.terminalPresented) return;
    [KernEngine shared].flow.terminalPresented = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.7 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        KernEngine *engine = [KernEngine shared];
        // Re-check the engine: the guest may have stopped inside
        // the 0.7 s window, and presenting a terminal (cleared) on
        // a stopped guest is wrong. Re-arm terminalPresented so a
        // later Running state can still present once.
        if (engine.state != TermXStateRunning && engine.state != TermXStateSuspended) {
            engine.flow.terminalPresented = NO;
            return;
        }
        if (strongSelf.presentedViewController) {
            UIViewController *presented = strongSelf.presentedViewController;
            // The user tapped Terminal manually inside the 0.7 s
            // window: the terminal is already up, so this
            // presentation is consumed. Re-arming here would
            // re-present (cleared) when the user swipes back down,
            // wiping scrollback.
            if ([presented isKindOfClass:[TerminalViewController class]]) {
                return;
            }
            // Only the Log screen defers the presentation: the
            // shell came up while the user was reading the log, so
            // wait for it to close.
            BOOL isLog = NO;
            if ([presented isKindOfClass:[UINavigationController class]]) {
                isLog = [[(UINavigationController *)presented topViewController] isKindOfClass:[TXLogViewController class]];
            } else {
                isLog = [presented isKindOfClass:[TXLogViewController class]];
            }
            if (isLog) {
                engine.flow.presentAfterLogCloses = YES;
                return;
            }
            // Any other screen (About, the size sheet): the shell
            // came up while the user was reading it. Re-arm, so
            // closing it presents the terminal — viewDidAppear
            // re-enters here once the flag is clear. The check
            // above guards the manual-Terminal race: if the user
            // taps Terminal before the re-armed run fires, that
            // run sees the terminal already presented and stands
            // down instead of double-presenting.
            engine.flow.terminalPresented = NO;
            return;
        }
        [strongSelf presentTerminalWithClearScreen:YES];
    });
}

// First presentation after a boot clears the boot log from the
// terminal display (clearScreen YES): the user sees a clean screen
// with just the prompt. Returning to the terminal via the Terminal
// button passes NO, so the scrollback is never wiped. The boot log
// itself is not lost: it stays in guest.log and engine.log.
- (void)presentTerminalWithClearScreen:(BOOL)clearScreen {
    // Any terminal presentation consumes the deferred flag: a
    // manual Terminal tap must not leave it set for a later Log
    // close to fire on.
    [KernEngine shared].flow.presentAfterLogCloses = NO;
    TerminalViewController *terminal = [[TerminalViewController alloc] init];
    terminal.clearScreenOnBoot = clearScreen;
    terminal.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:terminal animated:YES completion:nil];
}

// Cancel the in-progress download: stopGuest cancels it (the
// background session saves resume data) and the engine returns to
// Idle with "Download cancelled — tap Install to resume".
- (void)cancelDownloadTapped {
    if ([KernEngine shared].state != TermXStateDownloading) return;
    [[KernEngine shared] stopGuest];
}

// Boot the installed image as-is, update or no update. A manual
// start earns a fresh automatic retry if this boot fails. The update
// stays available: updateAvailable is untouched, so the next launch
// (and the startup screen after this guest stops) still offers it.
// When the crash choice is showing, this button is Start fresh:
// erase the data disk, then boot. Erase is the clean path after a
// crash the saved state may have caused — and it stays a manual tap
// only, never automatic.
- (void)startTapped {
    KernEngine *engine = [KernEngine shared];
    if (engine.lastSessionCrashed && !engine.flow.crashAcknowledged &&
        (engine.state == TermXStateReady || engine.state == TermXStateStopped)) {
        NSString *error = nil;
        if (![engine eraseDataDiskWithError:&error]) {
            // Do not boot into the same broken disk, and do not hide
            // the choice: the user can still tap Start anyway. The
            // failure is shown, not just logged, so the user knows
            // the disk is still there.
            TXLogEngine(@"Start fresh: erase failed: %@", error ?: @"?");
            [self showEraseFailedAlertWithError:error];
            [self refresh];
            return;
        }
        TXLogEngine(@"Start fresh: data disk erased after the last run crashed — booting clean");
        [engine.flow acknowledgeCrash];
        [engine.flow resetRetry];
        [self autoEnableJITForBoot];
        [engine bootOnView:self.guestView];
        return;
    }
    if (engine.state != TermXStateStopped) return;
    [engine.flow resetRetry];
    [self autoEnableJITForBoot];
    [engine bootOnView:self.guestView];
}

- (void)actionTapped {
    KernEngine *engine = [KernEngine shared];
    if (engine.lastSessionCrashed && !engine.flow.crashAcknowledged &&
        (engine.state == TermXStateReady || engine.state == TermXStateStopped)) {
        // Start anyway: the user chose to boot into whatever crashed
        // last time. A manual start earns a fresh automatic retry
        // if this boot fails. The crash choice outranks the update
        // prompt, so this branch runs before the Update branch
        // below even when an update is available.
        [engine.flow acknowledgeCrash];
        [engine.flow resetRetry];
        [self autoEnableJITForBoot];
        [engine bootOnView:self.guestView];
        return;
    }
    if (engine.updateAvailable &&
        (engine.state == TermXStateRunning || engine.state == TermXStateSuspended ||
         engine.state == TermXStateStopped)) {
        // Update: fetch this build's image and swap it in for the
        // next boot. The data disk is untouched — only the live
        // shell session ends — and a failed update leaves the
        // installed image in place (the pipeline swaps only after
        // the new image verifies). When the guest is running (or
        // suspended — request_stop ends a suspended run the same
        // way) it must stop first; the install starts from the poll
        // tick once the state actually reaches Stopped.
        if (engine.state == TermXStateRunning || engine.state == TermXStateSuspended) {
            engine.flow.updateAfterStop = YES;
            TXLogEngine(@"Update: stopping the guest first");
            [engine stopGuest];
            return;
        }
        [engine.flow resetForInstall];
        [engine installGuestWithCompletion:nil];
        return;
    }
    if (engine.state == TermXStateRunning || engine.state == TermXStateSuspended) {
        // The guest is running (or suspended) and no update is
        // available (an update while running goes through the branch
        // above): the button is the way back to the terminal after
        // swiping down. maybePresentTerminal does not re-present here —
        // terminalPresented is already YES from the first
        // auto-presentation — so this tap is the only way back.
        // No clear: returning must not wipe the scrollback.
        [self presentTerminalWithClearScreen:NO];
        return;
    }
    if (engine.state == TermXStateStopped) {
        // The guest is installed but powered off: start it. A manual
        // start earns a fresh automatic retry if this boot fails.
        // Tapping Start here is also choosing Start anyway when the
        // crash choice is showing.
        [engine.flow acknowledgeCrash];
        [engine.flow resetRetry];
        [self autoEnableJITForBoot];
        [engine bootOnView:self.guestView];
        return;
    }
    if (engine.state == TermXStateFailed && engine.failedStep == TXBootStepStorage && engine.dataDiskExists) {
        // Corrupt data disk: reinstalling the image would boot into
        // the same broken disk and fail again, so the button runs
        // the erase confirmation flow (the same as Erase data disk)
        // instead of the install flow. After a successful erase
        // there is no disk left, so refreshButtons shows Install
        // again.
        [self eraseTapped];
        return;
    }
    if (engine.state == TermXStateIdle || engine.state == TermXStateFailed) {
        // A manual Install resets the automatic flow, so the Ready
        // state it ends in boots by itself (see maybeAutoBoot), and
        // a boot failure after it gets its one automatic retry.
        // Storage is asked here, at install time, not on the startup
        // screen: a new data disk is created by this install, so
        // this is the moment the size matters. When a disk already
        // exists it is reused at its own size, so there is nothing
        // to ask and the install starts at once.
        if ([[NSFileManager defaultManager] fileExistsAtPath:engine.dataDiskPath]) {
            [engine.flow resetForInstall];
            [engine installGuestWithCompletion:nil];
            return;
        }
        [self askDataDiskSizeThenInstall];
        return;
    }
}

// Ask how much storage the new data disk gets, then install. The
// guest RAM is automatic (the full RAM iOS gives the app), so only
// storage is asked. Default 2 GiB. The choice is stored and the
// install creates the disk at that size; Cancel installs nothing.
- (void)askDataDiskSizeThenInstall {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Data disk size"
                                                                   message:@"How much storage should the guest keep for your files and installs? A bigger disk holds more, a smaller one leaves more free on your phone."
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    NSArray<NSNumber *> *sizes = @[@2, @4, @8, @16, @32];
    __weak typeof(self) weakSelf = self;
    for (NSNumber *size in sizes) {
        NSString *title = [NSString stringWithFormat:@"%@ GB", size];
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(__kindof UIAlertAction *action) {
            (void)action;
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [TXHaptics selection];
            [KernEngine setDataDiskGiB:[size integerValue]];
            TXLogEngine(@"Data disk size set to %@ GiB for this install", size);
            [[KernEngine shared].flow resetForInstall];
            [[KernEngine shared] installGuestWithCompletion:nil];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.actionButton;
    sheet.popoverPresentationController.sourceRect = self.actionButton.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)showEraseFailedAlertWithError:(NSString *)error {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Couldn't erase the data disk"
                                                                   message:error ?: @"The data disk could not be erased."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)eraseTapped {
    // The user has chosen a different remedy: cancel the pending
    // automatic boot retry, so it cannot fire while the erase
    // confirmation is open and turn the confirmed erase into a
    // "stop the guest before erasing" refusal. Marking the retry
    // used stops the pending block (see maybeScheduleBootRetry)
    // and blocks a new schedule; a manual Start or Install
    // re-arms it (see resetRetry).
    [KernEngine shared].flow.bootRetryUsed = YES;
    [KernEngine shared].flow.bootRetryScheduled = NO;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Erase data disk?"
                                                                   message:@"This deletes everything saved in the guest — installed packages, files, all of it. The Debian system image is untouched, and the next boot starts with a fresh, empty data disk."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Erase" style:UIAlertActionStyleDestructive handler:^(__kindof UIAlertAction *action) {
        (void)action;
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [TXHaptics warning];
        NSString *error = nil;
        if (![[KernEngine shared] eraseDataDiskWithError:&error]) {
            // A silent log line is not enough: the user tapped
            // Erase expecting the disk gone, so say so on screen.
            // Async: this handler runs while the confirmation alert
            // itself is dismissing, so present after it is gone.
            TXLogEngine(@"Erase data disk failed: %@", error ?: @"?");
            NSString *errorCopy = error;
            dispatch_async(dispatch_get_main_queue(), ^{
                [strongSelf showEraseFailedAlertWithError:errorCopy];
            });
        }
        [strongSelf refresh];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)logTapped {
    TXLogViewController *logVC = [[TXLogViewController alloc] init];
    logVC.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(logDoneTapped)];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:logVC];
    // On iPad the sheet can be swipe-dismissed instead of Done:
    // the delegate below handles that path the same way.
    nav.presentationController.delegate = self;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)logDoneTapped {
    __weak typeof(self) weakSelf = self;
    [self dismissViewControllerAnimated:YES completion:^{
        // The shell came up while the log was open: go to the
        // terminal now — but only if the guest is still up. If it
        // stopped while the log was open, there is no terminal to
        // go to.
        if ([KernEngine shared].flow.presentAfterLogCloses) {
            [KernEngine shared].flow.presentAfterLogCloses = NO;
            TermXState state = [KernEngine shared].state;
            if (state == TermXStateRunning || state == TermXStateSuspended) {
                [weakSelf presentTerminalWithClearScreen:YES];
            }
        }
    }];
}

// Swipe-dismissed Log sheet (iPad page sheet has no Done tap):
// the same deferred presentation as logDoneTapped, and the same
// state re-check. Other sheets (About, the size picker) never set
// the flag, so nothing fires for them.
- (void)presentationControllerDidDismiss:(UIPresentationController *)presentationController {
    UIViewController *presented = presentationController.presentedViewController;
    UIViewController *top = presented;
    if ([presented isKindOfClass:[UINavigationController class]]) {
        top = [(UINavigationController *)presented topViewController];
    }
    // A swipe-dismissed About sheet never runs aboutDoneTapped, so
    // clear the deferred flag here too (same reason as there).
    if ([top isKindOfClass:[TXAboutViewController class]]) {
        [KernEngine shared].flow.presentAfterLogCloses = NO;
        return;
    }
    BOOL isLog = [top isKindOfClass:[TXLogViewController class]];
    if (!isLog) return;
    if ([KernEngine shared].flow.presentAfterLogCloses) {
        [KernEngine shared].flow.presentAfterLogCloses = NO;
        TermXState state = [KernEngine shared].state;
        if (state == TermXStateRunning || state == TermXStateSuspended) {
            [self presentTerminalWithClearScreen:YES];
        }
    }
}

- (void)aboutTapped {
    TXAboutViewController *aboutVC = [[TXAboutViewController alloc] init];
    aboutVC.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(aboutDoneTapped)];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:aboutVC];
    // On iPad the sheet can be swipe-dismissed instead of Done:
    // the delegate clears the deferred flag on that path too.
    nav.presentationController.delegate = self;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)aboutDoneTapped {
    // About never consumes the deferred flag, so a flag set while
    // About was open must not survive: the next Log close would
    // otherwise present a cleared terminal for a shell that came up
    // while the user was reading About.
    [KernEngine shared].flow.presentAfterLogCloses = NO;
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end
