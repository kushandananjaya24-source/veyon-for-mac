// SPDX-License-Identifier: GPL-2.0-or-later
#import "RemoteWindow.h"
#import <Carbon/Carbon.h>

enum {
    KeyShift = 0xffe1, KeyControl = 0xffe3, KeyAlt = 0xffe9, KeyWindows = 0xffeb,
    KeyDelete = 0xffff, KeyTab = 0xff09, KeyEscape = 0xff1b,
};

// ---- The picture, mouse and keyboard ----------------------------------------

@interface VMRemoteView : NSView
@property (weak) VMRemote *remote;
@property BOOL control;
- (void)releaseKeys;
@end

@implementation VMRemoteView {
    uint8_t _buttons;
    NSMutableDictionary<NSNumber *, NSNumber *> *_pressed;  // key code -> keysym that was sent
    NSEventModifierFlags _flags;
    double _wheel;
}

- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (BOOL)isOpaque { return YES; }
- (BOOL)isFlipped { return YES; }

- (NSRect)pictureRect
{
    NSSize size = self.remote.screenSize, room = self.bounds.size;
    if (size.width < 1 || size.height < 1) return NSZeroRect;
    CGFloat scale = MIN(room.width / size.width, room.height / size.height);
    NSSize shown = NSMakeSize(size.width * scale, size.height * scale);
    return NSMakeRect((room.width - shown.width) / 2, (room.height - shown.height) / 2, shown.width, shown.height);
}

- (void)drawRect:(NSRect)dirty
{
    [NSColor.blackColor set];
    NSRectFill(self.bounds);
    VMRemote *remote = self.remote;
    CGImageRef image = remote.state == VMStateConnected ? [remote copyImage] : NULL;
    if (image) {
        CGContextRef context = NSGraphicsContext.currentContext.CGContext;
        NSRect rect = self.pictureRect;
        CGContextSaveGState(context);
        CGContextTranslateCTM(context, 0, NSMinY(rect) + NSMaxY(rect));
        CGContextScaleCTM(context, 1, -1);
        CGContextSetInterpolationQuality(context, kCGInterpolationMedium);
        CGContextDrawImage(context, rect, image);
        CGContextRestoreGState(context);
        CGImageRelease(image);
        return;
    }
    NSMutableParagraphStyle *centred = [NSMutableParagraphStyle new];
    centred.alignment = NSTextAlignmentCenter;
    [remote.problem ?: @"Connecting…" drawInRect:NSInsetRect(self.bounds, 40, self.bounds.size.height / 2 - 40)
        withAttributes:@{NSFontAttributeName: [NSFont systemFontOfSize:18], NSParagraphStyleAttributeName: centred,
                         NSForegroundColorAttributeName: NSColor.lightGrayColor}];
}

// -- mouse

- (void)updateTrackingAreas
{
    [super updateTrackingAreas];
    for (NSTrackingArea *area in self.trackingAreas) [self removeTrackingArea:area];
    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
        options:NSTrackingMouseMoved | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect owner:self userInfo:nil]];
}

- (void)send:(NSEvent *)event buttons:(uint8_t)buttons
{
    NSRect rect = self.pictureRect;
    if (!self.control || NSIsEmptyRect(rect)) return;
    NSPoint at = [self convertPoint:event.locationInWindow fromView:nil];
    NSSize size = self.remote.screenSize;
    [self.remote sendPointer:buttons x:(int)((at.x - NSMinX(rect)) * size.width / NSWidth(rect))
                           y:(int)((at.y - NSMinY(rect)) * size.height / NSHeight(rect))];
}

- (void)button:(uint8_t)bit down:(BOOL)down event:(NSEvent *)event
{
    _buttons = down ? _buttons | bit : _buttons & ~bit;
    [self send:event buttons:_buttons];
}

- (void)mouseDown:(NSEvent *)event { [self button:1 down:YES event:event]; }
- (void)mouseUp:(NSEvent *)event { [self button:1 down:NO event:event]; }
- (void)rightMouseDown:(NSEvent *)event { [self button:4 down:YES event:event]; }
- (void)rightMouseUp:(NSEvent *)event { [self button:4 down:NO event:event]; }
- (void)otherMouseDown:(NSEvent *)event { [self button:2 down:YES event:event]; }
- (void)otherMouseUp:(NSEvent *)event { [self button:2 down:NO event:event]; }
- (void)mouseMoved:(NSEvent *)event { [self send:event buttons:_buttons]; }
- (void)mouseDragged:(NSEvent *)event { [self send:event buttons:_buttons]; }
- (void)rightMouseDragged:(NSEvent *)event { [self send:event buttons:_buttons]; }
- (void)otherMouseDragged:(NSEvent *)event { [self send:event buttons:_buttons]; }

- (void)scrollWheel:(NSEvent *)event
{
    _wheel += event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 30 : event.scrollingDeltaY;
    for (; fabs(_wheel) >= 1; _wheel -= _wheel > 0 ? 1 : -1) {
        [self send:event buttons:_buttons | (_wheel > 0 ? 8 : 16)];
        [self send:event buttons:_buttons];
    }
}

// -- keyboard

static uint32_t SpecialKey(unsigned short code)
{
    switch (code) {
    case kVK_Return: return 0xff0d;
    case kVK_ANSI_KeypadEnter: return 0xff8d;
    case kVK_Tab: return KeyTab;
    case kVK_Delete: return 0xff08;
    case kVK_ForwardDelete: return KeyDelete;
    case kVK_Escape: return KeyEscape;
    case kVK_Home: return 0xff50;
    case kVK_LeftArrow: return 0xff51;
    case kVK_UpArrow: return 0xff52;
    case kVK_RightArrow: return 0xff53;
    case kVK_DownArrow: return 0xff54;
    case kVK_PageUp: return 0xff55;
    case kVK_PageDown: return 0xff56;
    case kVK_End: return 0xff57;
    case kVK_Help: return 0xff63;
    }
    static const unsigned short functions[] = {kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6,
                                               kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12};
    for (uint32_t i = 0; i < 12; i++) if (functions[i] == code) return 0xffbe + i;
    return 0;
}

- (void)keyDown:(NSEvent *)event
{
    if (!self.control) return;
    if (!_pressed) _pressed = [NSMutableDictionary dictionary];
    uint32_t key = SpecialKey(event.keyCode);
    if (!key) {
        // with Command or Control the plain letter counts, as in Ctrl+C
        BOOL shortcut = (event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl)) != 0;
        NSString *text = shortcut ? event.charactersIgnoringModifiers : event.characters;
        if (!text.length) return;
        unichar character = [text characterAtIndex:0];
        if (character < 32 || (character >= 0xf700 && character <= 0xf8ff)) return;
        key = character < 256 ? character : 0x01000000 | character;
    }
    _pressed[@(event.keyCode)] = @(key);
    [self.remote sendKey:key down:YES];
}

- (void)keyUp:(NSEvent *)event
{
    NSNumber *key = _pressed[@(event.keyCode)];
    if (!key) return;
    [self.remote sendKey:key.unsignedIntValue down:NO];
    [_pressed removeObjectForKey:@(event.keyCode)];
}

- (void)flagsChanged:(NSEvent *)event { [self setFlags:event.modifierFlags]; }

- (void)setFlags:(NSEventModifierFlags)flags
{
    if (!self.control) return;
    const NSEventModifierFlags controls = NSEventModifierFlagCommand | NSEventModifierFlagControl;
    struct { NSEventModifierFlags mask; uint32_t key; } kinds[] = {
        {NSEventModifierFlagShift, KeyShift}, {NSEventModifierFlagOption, KeyAlt}, {controls, KeyControl}};
    for (int i = 0; i < 3; i++) {
        BOOL now = (flags & kinds[i].mask) != 0, before = (_flags & kinds[i].mask) != 0;
        if (now != before) [self.remote sendKey:kinds[i].key down:now];
    }
    _flags = flags;
}

- (BOOL)performKeyEquivalent:(NSEvent *)event
{
    // Command+C and the like belong to the other computer, not to our menu
    if (!self.control || self.window.firstResponder != self) return NO;
    [self keyDown:event];
    [self keyUp:event];
    return YES;
}

- (void)releaseKeys
{
    [self setFlags:0];
    for (NSNumber *key in _pressed.allValues) [self.remote sendKey:key.unsignedIntValue down:NO];
    [_pressed removeAllObjects];
}

@end

// ---- The window --------------------------------------------------------------

@implementation VMRemoteWindow {
    VMRemote *_remote;
    VMRemoteView *_view;
    NSString *_title;
    BOOL _sized, _control;
}

- (instancetype)initWithRemote:(VMRemote *)remote title:(NSString *)title control:(BOOL)control
{
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1000, 620)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable |
                  NSWindowStyleMaskResizable
        backing:NSBackingStoreBuffered defer:NO];
    if ((self = [super initWithWindow:window])) {
        _remote = remote;
        _title = title;
        _control = control;
        window.delegate = self;
        window.releasedWhenClosed = NO;
        window.contentMinSize = NSMakeSize(400, 300);
        window.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;

        _view = [[VMRemoteView alloc] initWithFrame:NSZeroRect];
        _view.remote = remote;
        _view.control = control;
        [_view setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationVertical];

        NSStackView *bar = [NSStackView stackViewWithViews:@[
            [NSTextField labelWithString:control ? @"⌘ Command works as Ctrl. Send:" : @"You can only watch in this window."]]];
        if (control) {
            [bar addArrangedSubview:[NSButton buttonWithTitle:@"Ctrl+Alt+Del" target:self action:@selector(sendCtrlAltDel:)]];
            [bar addArrangedSubview:[NSButton buttonWithTitle:@"Windows key" target:self action:@selector(sendWindows:)]];
            [bar addArrangedSubview:[NSButton buttonWithTitle:@"Alt+Tab" target:self action:@selector(sendAltTab:)]];
        }
        bar.edgeInsets = NSEdgeInsetsMake(6, 10, 6, 10);
        NSStackView *content = [NSStackView stackViewWithViews:@[bar, _view]];
        content.orientation = NSUserInterfaceLayoutOrientationVertical;
        content.alignment = NSLayoutAttributeLeading;
        content.spacing = 0;
        window.contentView = content;
        [_view.widthAnchor constraintEqualToAnchor:content.widthAnchor].active = YES;

        __weak VMRemoteWindow *weak = self;
        remote.changed = ^{ [weak update]; };
        [self update];
        [window makeFirstResponder:_view];
        [window center];
    }
    return self;
}

- (void)update
{
    NSString *user = _remote.user.length ? [NSString stringWithFormat:@" – %@", _remote.user] : @"";
    self.window.title = [NSString stringWithFormat:@"%@%@%@", _control ? @"Control: " : @"View: ", _title, user];
    NSSize size = _remote.screenSize;
    if (!_sized && _remote.state == VMStateConnected && size.width > 0) {
        _sized = YES;  // first picture: give the window the same shape
        NSSize room = self.window.screen.visibleFrame.size;
        CGFloat scale = MIN(1, MIN((room.width - 80) / size.width, (room.height - 120) / size.height));
        CGFloat bar = NSHeight(self.window.contentView.bounds) - NSHeight(_view.bounds);
        [self.window setContentSize:NSMakeSize(size.width * scale, size.height * scale + bar)];
        [self.window center];
    }
    _view.needsDisplay = YES;
}

- (void)press:(NSArray<NSNumber *> *)keys
{
    for (NSNumber *key in keys) [_remote sendKey:key.unsignedIntValue down:YES];
    for (NSNumber *key in keys.reverseObjectEnumerator) [_remote sendKey:key.unsignedIntValue down:NO];
    [self.window makeFirstResponder:_view];
}

- (void)sendCtrlAltDel:(id)sender { [self press:@[@(KeyControl), @(KeyAlt), @(KeyDelete)]]; }
- (void)sendWindows:(id)sender { [self press:@[@(KeyWindows)]]; }
- (void)sendAltTab:(id)sender { [self press:@[@(KeyAlt), @(KeyTab)]]; }

- (void)windowDidResignKey:(NSNotification *)notification { [_view releaseKeys]; }

- (void)windowWillClose:(NSNotification *)notification
{
    [_view releaseKeys];
    [_remote stop];
    if (self.closed) self.closed();
}

@end
