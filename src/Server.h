// SPDX-License-Identifier: GPL-2.0-or-later
#import <Foundation/Foundation.h>

typedef NS_ENUM(int, VMLock) { VMLockNone, VMLockScreen, VMLockInput };

/// What the server asks the app to do. All calls arrive on the main thread.
@protocol VMServerDelegate
- (void)lock:(VMLock)kind;
- (void)showMessage:(NSString *)text title:(NSString *)title;
- (void)restartMac;
- (void)shutDownMac;
- (void)shutDownMacIfUserAgrees;
- (void)shutDownMacAfter:(int)seconds;
- (void)mastersChanged;
@end

@interface VMServer : NSObject
- (instancetype)initWithPort:(uint16_t)port delegate:(id<VMServerDelegate>)delegate;
/// publicKey (PEM), masters (allowed names or addresses; empty = any)
@property (atomic, copy) NSDictionary *settings;
/// The lock that is in effect, reported to Veyon Master.
@property (nonatomic) VMLock activeLock;
@property (readonly) BOOL isListening;
@property (readonly) NSArray<NSString *> *connectedMasters;
@property (readonly, copy) NSString *lastProblem;
- (BOOL)start;
- (void)stop;
/// Closes all connections, so that new settings count at once.
- (void)disconnectMasters;
@end
