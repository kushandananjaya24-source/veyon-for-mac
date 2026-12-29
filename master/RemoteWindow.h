// SPDX-License-Identifier: GPL-2.0-or-later
#import "Remote.h"

/// Shows one computer in its own window, with or without control.
@interface VMRemoteWindow : NSWindowController <NSWindowDelegate>
- (instancetype)initWithRemote:(VMRemote *)remote title:(NSString *)title control:(BOOL)control;
@property (copy) void (^closed)(void);
@end
