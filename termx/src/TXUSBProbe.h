// TXUSBProbe - one-shot diagnostic for IOKit USB host access.
//
// Settles empirically whether this sandboxed, sideloaded app can
// open IOKit USB host user clients on stock iOS: it matches
// IOUSBHostDevice services, opens each device, enumerates the
// IOUSBHostInterface services under them, and opens each
// interface (AppleUSBHostInterfaceUserClient - the connection
// bulk transfers ride on). Every kern_return code is logged to
// engine.log with a "USB probe:" prefix. It opens and closes
// connections only; it never claims interfaces or moves data.
// SPDX-License-Identifier: GPL-2.0-or-later
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface TXUSBProbe : NSObject

// Run the probe on a background queue and log the results.
+ (void)runProbe;

// Run the probe once per process (startup trigger).
+ (void)runProbeOnceAtStartup;

@end

NS_ASSUME_NONNULL_END
