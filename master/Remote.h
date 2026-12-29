// SPDX-License-Identifier: GPL-2.0-or-later
#import <Cocoa/Cocoa.h>
#import <Security/Security.h>

typedef NS_ENUM(int, VMState) {
    VMStateOffline,    // cannot be reached
    VMStateRefused,    // reached, but it does not let us in
    VMStateConnected,
};

/// One connection to a computer that runs Veyon. Connects again by itself.
@interface VMRemote : NSObject

/// The address may be a name, NAME.local, an IP address, and may end in :port.
- (instancetype)initWithAddress:(NSString *)address key:(SecKeyRef)key keyName:(NSString *)keyName;

@property (readonly) NSString *address;
/// Seconds between two pictures. 0 means as fast as possible.
@property double interval;
/// Called on the main thread after a new picture or another change.
@property (copy) void (^changed)(void);

@property (readonly) VMState state;
/// Why it does not work, in words for the user. Nil if it does.
@property (readonly, copy) NSString *problem;
@property (readonly, copy) NSString *user;
@property (readonly) BOOL locked;
@property (readonly) NSSize screenSize;
@property (readonly) int updates;

- (void)start;
- (void)stop;

/// The newest picture, or NULL.
- (CGImageRef)copyImage CF_RETURNS_RETAINED;
/// 4 bytes per pixel in the order B, G, R, 0.
- (NSData *)pixels;

- (void)sendKey:(uint32_t)keysym down:(BOOL)down;
- (void)sendPointer:(uint8_t)buttons x:(int)x y:(int)y;

- (void)lock:(BOOL)lock;
- (void)showMessage:(NSString *)text;
- (void)restart;
- (void)shutDown;

@end
