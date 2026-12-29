// SPDX-License-Identifier: GPL-2.0-or-later
#import "Desktop.h"
#import <Carbon/Carbon.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <dlfcn.h>

BOOL VMTestMode = NO;
NSString *VMTestSmallMarker;
BOOL VMControlIsCommand = YES;
const int64_t VMEventMark = 0x5645594f4e;

// Looked up at run time: Apple removed these from newer SDKs, or they are
// missing from older systems.
static CGImageRef (*DisplayCreateImage)(CGDirectDisplayID);
static bool (*PreflightScreenCapture)(void);
static bool (*RequestScreenCapture)(void);

// ---- Screen ----------------------------------------------------------------

@interface VMFrame ()
@property NSMutableData *data;
@property int width, height;
@end

@implementation VMFrame
- (const uint32_t *)pixels { return self.data.bytes; }
@end

static CGImageRef PointerImage;
static NSPoint PointerHotSpot;
static NSSize PointerSize;

static VMFrame *NewFrame(int width, int height)
{
    VMFrame *frame = [VMFrame new];
    frame.width = width;
    frame.height = height;
    frame.data = [NSMutableData dataWithLength:(NSUInteger)width * height * 4];
    return frame.data ? frame : nil;
}

static VMFrame *TestFrame(void)
{
    // Changes once per second: a gradient with one moving square.
    BOOL small = VMTestSmallMarker && access(VMTestSmallMarker.fileSystemRepresentation, F_OK) == 0;
    const int width = small ? 220 : 330, height = small ? 120 : 200;
    VMFrame *frame = NewFrame(width, height);
    uint32_t *p = frame.data.mutableBytes;
    int step = (int)([NSDate date].timeIntervalSince1970) % 4;
    for (int y = 0; y < height; y++)
        for (int x = 0; x < width; x++)
            p[y * width + x] = x < 128 ? 0x336699 : (uint32_t)((x * 3 & 255) << 16 | y << 8 | (x ^ y));
    for (int y = 70; y < 90; y++)
        for (int x = 0; x < 20; x++) p[y * width + step * 64 + x] = 0xff0000;
    return frame;
}

/// What Veyon Master shows while macOS does not allow recording the screen.
static VMFrame *MissingPermissionFrame(int width, int height)
{
    VMFrame *frame = NewFrame(width, height);
    CGColorSpaceRef colors = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = frame ? CGBitmapContextCreate(
        frame.data.mutableBytes, width, height, 8, (size_t)width * 4, colors,
        kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little) : NULL;
    CGColorSpaceRelease(colors);
    if (!context) return nil;
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:context flipped:NO];
    NSDictionary *style = @{ NSFontAttributeName: [NSFont boldSystemFontOfSize:width / 32.0],
                             NSForegroundColorAttributeName: NSColor.whiteColor };
    [@"This Mac is connected, but it does not show its screen yet.\n\n"
     @"On the Mac, click V in the menu bar > Settings, and do step 2."
        drawInRect:NSMakeRect(width * 0.1, 0, width * 0.8, height * 0.7) withAttributes:style];
    [NSGraphicsContext restoreGraphicsState];
    CGContextRelease(context);
    uint32_t *p = frame.data.mutableBytes;
    for (size_t i = 0, n = (size_t)width * height; i < n; i++) p[i] &= 0xffffff;
    return frame;
}

static VMFrame *Capture(BOOL withPointer)
{
    if (VMTestMode) return TestFrame();

    CGDirectDisplayID display = CGMainDisplayID();
    CGRect bounds = CGDisplayBounds(display);
    // Do not even ask without permission: newer systems then show a question each time.
    BOOL forbidden = PreflightScreenCapture && !PreflightScreenCapture();
    CGImageRef image = DisplayCreateImage && !forbidden ? DisplayCreateImage(display) : NULL;
    if (!image) {
        return forbidden || !VMMayRecordScreen() ?
            MissingPermissionFrame((int)bounds.size.width, (int)bounds.size.height) : nil;
    }

    // One pixel per point: a Retina screen would only slow the network down,
    // and mouse positions can be used as they are.
    VMFrame *frame = NewFrame((int)bounds.size.width, (int)bounds.size.height);
    CGColorSpaceRef colors = CGDisplayCopyColorSpace(display);
    CGContextRef context = frame ? CGBitmapContextCreate(
        frame.data.mutableBytes, frame.width, frame.height, 8, (size_t)frame.width * 4, colors,
        kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little) : NULL;
    CGColorSpaceRelease(colors);
    if (context) {
        CGContextSetInterpolationQuality(context, kCGInterpolationLow);
        CGContextDrawImage(context, CGRectMake(0, 0, frame.width, frame.height), image);
        if (withPointer && PointerImage) {
            CGEventRef event = CGEventCreate(NULL);
            CGPoint at = CGEventGetLocation(event);
            CFRelease(event);
            CGContextDrawImage(context, CGRectMake(
                at.x - PointerHotSpot.x,
                frame.height - (at.y - PointerHotSpot.y) - PointerSize.height,
                PointerSize.width, PointerSize.height), PointerImage);
        }
        CGContextRelease(context);
        uint32_t *p = frame.data.mutableBytes;
        for (size_t i = 0, n = (size_t)frame.width * frame.height; i < n; i++) p[i] &= 0xffffff;
    } else {
        frame = nil;
    }
    CGImageRelease(image);
    return frame;
}

VMFrame *VMCaptureScreen(BOOL withPointer)
{
    // Several masters share one picture if they ask at about the same time.
    static VMFrame *frames[2];
    static double times[2];
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });

    [lock lock];
    int i = withPointer ? 1 : 0;
    double now = NSProcessInfo.processInfo.systemUptime;
    if (!frames[i] || now - times[i] > 0.05) {
        VMFrame *frame = Capture(withPointer);
        if (frame) frames[i] = frame;
        times[i] = now;
    }
    VMFrame *result = frames[i];
    [lock unlock];
    return result;
}

// ---- Keyboard --------------------------------------------------------------

// character -> key code | shift << 8 | option << 9
static NSDictionary<NSNumber *, NSNumber *> *CharacterKeys;
static CGEventFlags Modifiers;
static NSMutableSet<NSNumber *> *PressedModifiers;

static void BuildKeyMap(void)
{
    NSMutableDictionary *map = [NSMutableDictionary dictionary];
    TISInputSourceRef source = TISCopyCurrentKeyboardLayoutInputSource();
    CFDataRef data = source ? TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) : NULL;
    if (data) {
        const UCKeyboardLayout *layout = (const UCKeyboardLayout *)CFDataGetBytePtr(data);
        for (int state = 0; state < 4; state++) {
            UInt32 modifiers = (state & 1 ? shiftKey >> 8 : 0) | (state & 2 ? optionKey >> 8 : 0);
            for (UInt16 code = 0; code < 51; code++) {
                if (code == 36 || code == 48) continue;  // Return and Tab
                UInt32 dead = 0;
                UniCharCount length = 0;
                UniChar text[4];
                if (UCKeyTranslate(layout, code, kUCKeyActionDown, modifiers, LMGetKbdType(),
                                   kUCKeyTranslateNoDeadKeysMask, &dead, 4, &length, text) == noErr &&
                    length == 1 && text[0] >= 32 && !map[@(text[0])]) {
                    map[@(text[0])] = @(code | state << 8);
                }
            }
        }
    }
    if (source) CFRelease(source);
    @synchronized (VMFrame.class) { CharacterKeys = map; }
}

static void LayoutChanged(CFNotificationCenterRef c, void *o, CFNotificationName n,
                          const void *obj, CFDictionaryRef info)
{
    BuildKeyMap();
}

static void PostKey(CGKeyCode code, BOOL down, CGEventFlags flags, UniChar text)
{
    if (VMTestMode) {
        fprintf(stderr, "KEY %d %d %llx %x\n", code, down, (unsigned long long)flags, text);
        return;
    }
    CGEventRef event = CGEventCreateKeyboardEvent(NULL, code, down);
    CGEventSetFlags(event, flags);
    if (text) CGEventKeyboardSetUnicodeString(event, 1, &text);
    CGEventSetIntegerValueField(event, kCGEventSourceUserData, VMEventMark);
    CGEventPost(kCGHIDEventTap, event);
    CFRelease(event);
}

static int SpecialKey(uint32_t keysym, CGEventFlags *extra)
{
    static const uint8_t functionKeys[] = {122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111};
    static const uint8_t keypad[] = {82, 83, 84, 85, 86, 87, 88, 89, 91, 92};

    if (keysym >= 0xffbe && keysym <= 0xffc9) {
        *extra = kCGEventFlagMaskSecondaryFn;
        return functionKeys[keysym - 0xffbe];
    }
    if (keysym >= 0xffb0 && keysym <= 0xffb9) {
        *extra = kCGEventFlagMaskNumericPad;
        return keypad[keysym - 0xffb0];
    }
    switch (keysym) {
    case 0x20: return kVK_Space;
    case 0xff08: return kVK_Delete;
    case 0xff09: case 0xfe20: return kVK_Tab;
    case 0xff0d: return kVK_Return;
    case 0xff1b: return kVK_Escape;
    case 0xff8d: return kVK_ANSI_KeypadEnter;
    case 0xffaa: return kVK_ANSI_KeypadMultiply;
    case 0xffab: return kVK_ANSI_KeypadPlus;
    case 0xffad: return kVK_ANSI_KeypadMinus;
    case 0xffae: return kVK_ANSI_KeypadDecimal;
    case 0xffaf: return kVK_ANSI_KeypadDivide;
    }
    *extra = kCGEventFlagMaskSecondaryFn;
    switch (keysym) {
    case 0xffff: return kVK_ForwardDelete;
    case 0xff50: return kVK_Home;
    case 0xff55: return kVK_PageUp;
    case 0xff56: return kVK_PageDown;
    case 0xff57: return kVK_End;
    case 0xff63: return kVK_Help;
    }
    *extra = kCGEventFlagMaskSecondaryFn | kCGEventFlagMaskNumericPad;
    switch (keysym) {
    case 0xff51: return kVK_LeftArrow;
    case 0xff52: return kVK_UpArrow;
    case 0xff53: return kVK_RightArrow;
    case 0xff54: return kVK_DownArrow;
    }
    *extra = 0;
    return -1;
}

static int ModifierKey(uint32_t keysym, CGEventFlags *flag)
{
    BOOL control = keysym == 0xffe3 || keysym == 0xffe4;
    BOOL windows = keysym == 0xffeb || keysym == 0xffec || keysym == 0xffe7 || keysym == 0xffe8;
    if (keysym == 0xffe1 || keysym == 0xffe2) { *flag = kCGEventFlagMaskShift; return kVK_Shift; }
    if (keysym == 0xffe9 || keysym == 0xffea) { *flag = kCGEventFlagMaskAlternate; return kVK_Option; }
    if (!control && !windows) return -1;
    if (control == VMControlIsCommand) { *flag = kCGEventFlagMaskCommand; return kVK_Command; }
    *flag = kCGEventFlagMaskControl;
    return kVK_Control;
}

void VMSendKey(uint32_t keysym, BOOL down)
{
    @synchronized (VMFrame.class) {
        CGEventFlags flag = 0;
        int code = ModifierKey(keysym, &flag);
        if (code >= 0) {
            Modifiers = down ? Modifiers | flag : Modifiers & ~flag;
            if (down) [PressedModifiers addObject:@(keysym)];
            else [PressedModifiers removeObject:@(keysym)];
            PostKey((CGKeyCode)code, down, Modifiers, 0);
            return;
        }
        code = SpecialKey(keysym, &flag);
        if (code >= 0) {
            PostKey((CGKeyCode)code, down, Modifiers | flag, 0);
            return;
        }

        UniChar text = 0;
        if (keysym < 0x100 || keysym == 0x20ac) text = (UniChar)keysym;
        else if ((keysym & 0xffff0000) == 0x01000000) text = (UniChar)keysym;
        if (text < 32) return;

        if (Modifiers & (kCGEventFlagMaskCommand | kCGEventFlagMaskControl)) {
            // a shortcut such as Command+C: the plain key counts
            NSString *lower = [NSString stringWithCharacters:&text length:1].lowercaseString;
            NSNumber *entry = CharacterKeys[@([lower characterAtIndex:0])];
            if (entry) PostKey(entry.intValue & 0xff, down, Modifiers, 0);
            return;
        }
        NSNumber *entry = CharacterKeys[@(text)];
        if (entry) {
            CGEventFlags flags = (entry.intValue & 0x100 ? kCGEventFlagMaskShift : 0) |
                                 (entry.intValue & 0x200 ? kCGEventFlagMaskAlternate : 0);
            PostKey(entry.intValue & 0xff, down, flags, 0);
        } else {
            PostKey(0, down, 0, text);
        }
    }
}


// ---- Mouse -----------------------------------------------------------------

static void PostMouse(CGEventType type, CGPoint at, CGMouseButton button, int64_t clicks)
{
    if (VMTestMode) {
        fprintf(stderr, "MOUSE %d %d %d %d %d\n", type, (int)at.x, (int)at.y, button, (int)clicks);
        return;
    }
    CGEventRef event = CGEventCreateMouseEvent(NULL, type, at, button);
    if (clicks) CGEventSetIntegerValueField(event, kCGMouseEventClickState, clicks);
    CGEventSetFlags(event, Modifiers);
    CGEventSetIntegerValueField(event, kCGEventSourceUserData, VMEventMark);
    CGEventPost(kCGHIDEventTap, event);
    CFRelease(event);
}

static uint8_t PressedButtons;
static CGPoint PointerAt;

void VMSendPointer(uint8_t buttons, int x, int y)
{
    static CGPoint clickedAt;
    static double clickedTime;
    static int64_t clicks;
    static const struct { uint8_t bit; CGMouseButton button; CGEventType down, up, drag; } kinds[] = {
        {1, kCGMouseButtonLeft, kCGEventLeftMouseDown, kCGEventLeftMouseUp, kCGEventLeftMouseDragged},
        {4, kCGMouseButtonRight, kCGEventRightMouseDown, kCGEventRightMouseUp, kCGEventRightMouseDragged},
        {2, kCGMouseButtonCenter, kCGEventOtherMouseDown, kCGEventOtherMouseUp, kCGEventOtherMouseDragged},
    };

    @synchronized (VMFrame.class) {
        CGPoint at = CGPointMake(x, y);
        double now = NSProcessInfo.processInfo.systemUptime;

        const uint8_t old = PressedButtons;
        if (!CGPointEqualToPoint(at, PointerAt)) {
            CGEventType type = kCGEventMouseMoved;
            CGMouseButton button = kCGMouseButtonLeft;
            for (int i = 2; i >= 0; i--) {
                if (old & kinds[i].bit) { type = kinds[i].drag; button = kinds[i].button; }
            }
            PostMouse(type, at, button, 0);
            PointerAt = at;
        }
        for (int i = 0; i < 3; i++) {
            BOOL down = (buttons & kinds[i].bit) != 0;
            if (down == ((old & kinds[i].bit) != 0)) continue;
            if (down) {
                BOOL again = now - clickedTime < NSEvent.doubleClickInterval &&
                    fabs(at.x - clickedAt.x) < 5 && fabs(at.y - clickedAt.y) < 5;
                clicks = again ? clicks + 1 : 1;
                clickedTime = now;
                clickedAt = at;
            }
            PostMouse(down ? kinds[i].down : kinds[i].up, at, kinds[i].button, clicks);
        }
        uint8_t pressed = buttons & ~old;
        int vertical = (pressed & 8 ? 3 : 0) - (pressed & 16 ? 3 : 0);
        int horizontal = (pressed & 32 ? 3 : 0) - (pressed & 64 ? 3 : 0);
        if ((vertical || horizontal) && !VMTestMode) {
            CGEventRef event = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitLine, 2,
                                                             vertical, horizontal);
            CGEventSetIntegerValueField(event, kCGEventSourceUserData, VMEventMark);
            CGEventPost(kCGHIDEventTap, event);
            CFRelease(event);
        }
        if (pressed && !VMTestMode) {  // wakes a sleeping screen
            static IOPMAssertionID assertion;
            IOPMAssertionDeclareUserActivity(CFSTR("Veyon"), kIOPMUserActiveLocal, &assertion);
        }
        PressedButtons = buttons;
    }
}

void VMReleaseInput(void)
{
    @synchronized (VMFrame.class) {
        for (NSNumber *keysym in PressedModifiers.allObjects) VMSendKey(keysym.unsignedIntValue, NO);
        Modifiers = 0;
        if (PressedButtons) VMSendPointer(0, (int)PointerAt.x, (int)PointerAt.y);
    }
}
// ---- Permissions -----------------------------------------------------------

BOOL VMMayRecordScreen(void)
{
    if (VMTestMode) return YES;
    if (@available(macOS 10.15, *)) {
        if (PreflightScreenCapture) return PreflightScreenCapture();
        // Early 10.15: without permission the names of other windows are hidden.
        NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(
            kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
        for (NSDictionary *window in windows) {
            if ([window[(id)kCGWindowOwnerName] isEqual:@"Dock"] && window[(id)kCGWindowName]) return YES;
        }
        return NO;
    }
    return YES;  // not needed before macOS 10.15
}

static void OpenPrivacySettings(NSString *section)
{
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:[
        @"x-apple.systempreferences:com.apple.preference.security?" stringByAppendingString:section]]];
}

void VMAskToRecordScreen(void)
{
    if (RequestScreenCapture) RequestScreenCapture();
    else if (DisplayCreateImage) CGImageRelease(DisplayCreateImage(CGMainDisplayID()));
    OpenPrivacySettings(@"Privacy_ScreenCapture");
}

BOOL VMMayControl(void) { return VMTestMode || AXIsProcessTrusted(); }

void VMAskToControl(void)
{
    // adds this app to the list, so that only the check mark is missing
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{
        (__bridge id)kAXTrustedCheckOptionPrompt: @YES });
    OpenPrivacySettings(@"Privacy_Accessibility");
}

void VMDesktopFindFunctions(void)
{
    DisplayCreateImage = dlsym(RTLD_DEFAULT, "CGDisplayCreateImage");
    PreflightScreenCapture = dlsym(RTLD_DEFAULT, "CGPreflightScreenCaptureAccess");
    RequestScreenCapture = dlsym(RTLD_DEFAULT, "CGRequestScreenCaptureAccess");
}

void VMDesktopSetUp(void)
{
    VMDesktopFindFunctions();
    PressedModifiers = [NSMutableSet set];

    NSCursor *arrow = NSCursor.arrowCursor;
    PointerSize = arrow.image.size;
    PointerHotSpot = arrow.hotSpot;
    PointerImage = CGImageRetain([arrow.image CGImageForProposedRect:NULL context:nil hints:nil]);

    BuildKeyMap();
    CFNotificationCenterAddObserver(CFNotificationCenterGetDistributedCenter(), NULL, LayoutChanged,
        kTISNotifySelectedKeyboardInputSourceChanged, NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);
}
