// SPDX-License-Identifier: GPL-2.0-or-later
#import <Cocoa/Cocoa.h>

/// Shows a test picture and only logs input; used by the automated tests.
extern BOOL VMTestMode;
/// While this file exists, the test picture has another size.
extern NSString *VMTestSmallMarker;

/// Marks events sent by Veyon Master, so that a locked Mac still accepts them.
extern const int64_t VMEventMark;

/// One picture of the main screen: 4 bytes per pixel in the order B, G, R, 0.
@interface VMFrame : NSObject
@property (readonly) int width, height;
@property (readonly) const uint32_t *pixels;
@end

/// Must be called once on the main thread before anything else here.
void VMDesktopSetUp(void);

VMFrame *VMCaptureScreen(BOOL withPointer);

void VMSendPointer(uint8_t buttons, int x, int y);
void VMSendKey(uint32_t keysym, BOOL down);
/// Releases everything that is still pressed.
void VMReleaseInput(void);
extern BOOL VMControlIsCommand;

/// Enough for VMMayRecordScreen() alone.
void VMDesktopFindFunctions(void);
BOOL VMMayRecordScreen(void);
void VMAskToRecordScreen(void);
BOOL VMMayControl(void);
void VMAskToControl(void);
