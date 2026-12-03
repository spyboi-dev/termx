// Central haptics: one place for every generator, so intensities
// stay consistent across the app. Light impact for ordinary
// presses and settles, medium for firmer actions (Enter,
// Backspace, new window), a selection tick for pickers, toggles
// and the key-chain slide, and notification haptics for
// outcomes (success, warning, error). Every entry point checks
// the TXHapticsEnabled setting (default on) and re-prepares its
// generator after firing, so the next haptic is ready.
// SPDX-License-Identifier: GPL-2.0-or-later
#import <UIKit/UIKit.h>

@interface TXHaptics : NSObject

+ (BOOL)enabled;
+ (void)prepareSelection;
+ (void)impactLight;
+ (void)impactMedium;
+ (void)selection;
+ (void)success;
+ (void)warning;
+ (void)error;

@end
