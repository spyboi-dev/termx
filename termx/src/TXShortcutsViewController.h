// TXShortcutsViewController - manage the saved Shortcuts: a
// plain table (tap to edit, swipe to delete, + to add). Reached
// from the Terminal section of Settings and from "Manage
// Shortcuts" in the sidebar + menu. No Suggested section in v1:
// there is no guest filesystem channel, so ~/.ssh/config parsing
// and the coding-agent bin scan Swipterm builds suggestions from
// are impossible here (see TXTerminalShortcut).
// SPDX-License-Identifier: GPL-2.0-or-later
#import <UIKit/UIKit.h>

@interface TXShortcutsViewController : UITableViewController
@end
