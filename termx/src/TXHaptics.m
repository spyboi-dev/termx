// See TXHaptics.h.
// SPDX-License-Identifier: GPL-2.0-or-later
#import "TXHaptics.h"

static UIImpactFeedbackGenerator *TXHapticsLight;
static UIImpactFeedbackGenerator *TXHapticsMedium;
static UISelectionFeedbackGenerator *TXHapticsSelection;
static UINotificationFeedbackGenerator *TXHapticsNotification;

static void TXHapticsCreateGenerators(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        TXHapticsLight = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        TXHapticsMedium = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
        TXHapticsSelection = [[UISelectionFeedbackGenerator alloc] init];
        TXHapticsNotification = [[UINotificationFeedbackGenerator alloc] init];
        [TXHapticsLight prepare];
        [TXHapticsMedium prepare];
        [TXHapticsSelection prepare];
        [TXHapticsNotification prepare];
    });
}

@implementation TXHaptics

+ (BOOL)enabled {
    // Default on: the setting registers YES, and a missing value
    // (before any registration ran) reads as on, never off.
    NSNumber *value = [[NSUserDefaults standardUserDefaults] objectForKey:@"TXHapticsEnabled"];
    return value ? value.boolValue : YES;
}

+ (void)prepareSelection {
    if (![self enabled]) return;
    TXHapticsCreateGenerators();
    [TXHapticsSelection prepare];
}

+ (void)impactLight {
    if (![self enabled]) return;
    TXHapticsCreateGenerators();
    [TXHapticsLight impactOccurred];
    [TXHapticsLight prepare];
}

+ (void)impactMedium {
    if (![self enabled]) return;
    TXHapticsCreateGenerators();
    [TXHapticsMedium impactOccurred];
    [TXHapticsMedium prepare];
}

+ (void)selection {
    if (![self enabled]) return;
    TXHapticsCreateGenerators();
    [TXHapticsSelection selectionChanged];
    [TXHapticsSelection prepare];
}

+ (void)success {
    if (![self enabled]) return;
    TXHapticsCreateGenerators();
    [TXHapticsNotification notificationOccurred:UINotificationFeedbackTypeSuccess];
    [TXHapticsNotification prepare];
}

+ (void)warning {
    if (![self enabled]) return;
    TXHapticsCreateGenerators();
    [TXHapticsNotification notificationOccurred:UINotificationFeedbackTypeWarning];
    [TXHapticsNotification prepare];
}

+ (void)error {
    if (![self enabled]) return;
    TXHapticsCreateGenerators();
    [TXHapticsNotification notificationOccurred:UINotificationFeedbackTypeError];
    [TXHapticsNotification prepare];
}

@end
