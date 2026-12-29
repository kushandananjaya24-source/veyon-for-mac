// SPDX-License-Identifier: GPL-2.0-or-later
//
// Veyon Master for Mac (unofficial): sees and controls computers that run Veyon.
// A separate app, so that it cannot disturb the one in src/.

#import <Cocoa/Cocoa.h>
#import <sys/stat.h>
#import "KeyStore.h"
#import "Remote.h"
#import "RemoteWindow.h"
#import "../src/Protocol.h"

static NSString *const Title = @"Veyon Master for Mac (unofficial)";
static NSString *const TileIdentifier = @"computer";

// ---- One computer in the overview ---------------------------------------------

@interface Computer : NSObject
@property (copy) NSString *name, *address;
@property VMRemote *remote;
@end
@implementation Computer
@end

@interface TileView : NSView
@property (nonatomic) BOOL selected;
@property (weak) Computer *computer;
@property (copy) void (^opened)(void);
@end

@implementation TileView

- (BOOL)isFlipped { return YES; }
- (void)setSelected:(BOOL)selected { _selected = selected; self.needsDisplay = YES; }

- (void)drawRect:(NSRect)dirty
{
    VMRemote *remote = self.computer.remote;
    NSRect all = NSInsetRect(self.bounds, 3, 3);
    NSBezierPath *frame = [NSBezierPath bezierPathWithRoundedRect:all xRadius:8 yRadius:8];
    [(self.selected ? NSColor.alternateSelectedControlColor : NSColor.controlBackgroundColor) set];
    [frame fill];

    NSRect screen = NSMakeRect(NSMinX(all) + 6, NSMinY(all) + 6, NSWidth(all) - 12, NSHeight(all) - 48);
    [NSColor.blackColor set];
    NSRectFill(screen);
    CGImageRef image = remote.state == VMStateConnected ? [remote copyImage] : NULL;
    if (image) {
        CGFloat width = CGImageGetWidth(image), height = CGImageGetHeight(image);
        CGFloat scale = MIN(NSWidth(screen) / width, NSHeight(screen) / height);
        NSRect shown = NSMakeRect(NSMidX(screen) - width * scale / 2, NSMidY(screen) - height * scale / 2,
                                  width * scale, height * scale);
        CGContextRef context = NSGraphicsContext.currentContext.CGContext;
        CGContextSaveGState(context);
        CGContextTranslateCTM(context, 0, NSMinY(shown) + NSMaxY(shown));
        CGContextScaleCTM(context, 1, -1);
        CGContextSetInterpolationQuality(context, kCGInterpolationMedium);
        CGContextDrawImage(context, shown, image);
        CGContextRestoreGState(context);
        CGImageRelease(image);
    } else {
        [remote.problem ?: @"" drawInRect:NSInsetRect(screen, 10, 12) withAttributes:@{
            NSFontAttributeName: [NSFont systemFontOfSize:11], NSForegroundColorAttributeName: NSColor.lightGrayColor}];
    }

    NSString *sign = remote.state == VMStateConnected ? @"🟢" : remote.state == VMStateRefused ? @"🟠" : @"⚪️";
    NSColor *colour = self.selected ? NSColor.alternateSelectedControlTextColor : NSColor.labelColor;
    NSMutableParagraphStyle *oneLine = [NSMutableParagraphStyle new];
    oneLine.lineBreakMode = NSLineBreakByTruncatingTail;
    NSString *title = [NSString stringWithFormat:@"%@ %@%@", sign, self.computer.name, remote.locked ? @"  🔒" : @""];
    [title drawInRect:NSMakeRect(NSMinX(screen), NSMaxY(screen) + 5, NSWidth(screen), 18) withAttributes:@{
        NSFontAttributeName: [NSFont boldSystemFontOfSize:13], NSForegroundColorAttributeName: colour,
        NSParagraphStyleAttributeName: oneLine}];
    [(remote.state == VMStateConnected ? remote.user ?: @"" : @"") drawInRect:
        NSMakeRect(NSMinX(screen), NSMaxY(screen) + 22, NSWidth(screen), 16) withAttributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:11], NSForegroundColorAttributeName: colour,
        NSParagraphStyleAttributeName: oneLine}];
}

- (void)mouseDown:(NSEvent *)event
{
    [super mouseDown:event];
    if (event.clickCount == 2 && self.opened) self.opened();
}

@end

@interface TileItem : NSCollectionViewItem
@end

@implementation TileItem
- (void)loadView { self.view = [[TileView alloc] initWithFrame:NSMakeRect(0, 0, 100, 100)]; }
- (void)setSelected:(BOOL)selected
{
    [super setSelected:selected];
    ((TileView *)self.view).selected = selected;
}
@end

// ---- App ------------------------------------------------------------------------

@interface AppDelegate : NSObject <NSApplicationDelegate, NSCollectionViewDataSource, NSCollectionViewDelegate>
@property NSString *folder;
@property (copy) NSString *testPassword;  // only for the automated tests
@end

@implementation AppDelegate {
    NSWindow *_window;
    NSCollectionView *_grid;
    NSCollectionViewFlowLayout *_layout;
    NSTextField *_status, *_welcomeText;
    NSButton *_welcomeButton;
    NSStackView *_welcome;
    NSScrollView *_scroll;
    NSArray<NSButton *> *_actions;
    NSSlider *_size;

    VMPrivateKey *_privateKey;  // nil while the app is locked
    SecKeyRef _key;
    NSMutableArray<Computer *> *_computers;
    NSMutableSet<VMRemoteWindow *> *_remoteWindows;
}

- (NSString *)keyPath { return [self.folder stringByAppendingPathComponent:@"key.plist"]; }
- (NSString *)computersPath { return [self.folder stringByAppendingPathComponent:@"computers.plist"]; }
- (BOOL)hasKey { return [NSFileManager.defaultManager fileExistsAtPath:self.keyPath]; }

- (void)applicationDidFinishLaunching:(NSNotification *)notification
{
    [NSFileManager.defaultManager createDirectoryAtPath:self.folder withIntermediateDirectories:YES
        attributes:@{NSFilePosixPermissions: @0700} error:nil];
    _computers = [NSMutableArray array];
    _remoteWindows = [NSMutableSet set];
    for (NSDictionary *entry in [NSArray arrayWithContentsOfFile:self.computersPath]) {
        Computer *computer = [Computer new];
        computer.name = entry[@"name"];
        computer.address = entry[@"address"];
        if (computer.name && computer.address) [_computers addObject:computer];
    }
    [self buildMenu];
    [self buildWindow];
    [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(lockApp:)
        name:NSWorkspaceSessionDidResignActiveNotification object:nil];
    [_window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    [self refresh];
    if (self.testPassword) {
        [self unlockWith:self.testPassword];
        [self performSelector:@selector(testWindows) withObject:nil afterDelay:8];
    } else if (self.hasKey) [self performSelector:@selector(unlock:) withObject:nil afterDelay:0.3];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app { return YES; }

/// For the automated tests: test machines may not allow to photograph the screen,
/// so the windows draw themselves into files.
- (void)testWindows
{
    [self photograph:_window as:@"main"];
    if (!_privateKey || !_computers.count) return;
    _grid.selectionIndexPaths = [NSSet setWithObject:[NSIndexPath indexPathForItem:0 inSection:0]];
    [self openRemote:YES];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        for (VMRemoteWindow *window in self->_remoteWindows) [self photograph:window.window as:@"control"];
    });
}

- (void)photograph:(NSWindow *)window as:(NSString *)name
{
    NSView *view = window.contentView.superview;
    NSBitmapImageRep *bitmap = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
    [view cacheDisplayInRect:view.bounds toBitmapImageRep:bitmap];
    [[bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:
        [self.folder stringByAppendingPathComponent:[name stringByAppendingString:@".png"]] atomically:YES];
    printf("window %s: \"%s\", visible %d, %d x %d, status \"%s\"\n", name.UTF8String, window.title.UTF8String,
           window.visible, (int)NSWidth(window.frame), (int)NSHeight(window.frame), _status.stringValue.UTF8String);
    fflush(stdout);
}

// -- key and password

- (void)chooseKey:(id)sender
{
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.message = @"Select the PRIVATE key from the Veyon Master PC (the folder or the file in it)";
    panel.prompt = @"Use this key";
    panel.canChooseDirectories = YES;
    if ([panel runModal] != NSModalResponseOK) return;

    NSString *problem = nil;
    VMPrivateKey *key = [VMPrivateKey keyAtURL:panel.URL problem:&problem];
    if (!key) { [self say:@"This key does not work." text:problem]; return; }
    while (!key.name.length) {
        NSString *name = [self ask:@"What is the name of this key in Veyon?"
            text:@"It is the name of the folder the key was in, for example: teacher" button:@"OK" secret:NO];
        if (!name) return;
        if (VMKeyNameIsValid(name)) key.name = name;
        else [self say:@"This name is not valid." text:@"Key names have only letters, digits, - and _."];
    }

    NSString *password = nil;
    while (!password) {
        password = [self ask:@"Choose a password for Veyon Master on this Mac"
            text:@"The key can control all your computers. This password protects it, so that nobody else at "
                 @"this Mac can use it. You will need it each time you open this app. Use at least 6 characters."
            button:@"Continue" secret:YES];
        if (!password) return;
        if (password.length < 6) {
            [self say:@"This password is too short." text:@"Please use at least 6 characters."];
            password = nil;
            continue;
        }
        NSString *again = [self ask:@"Type the password again" text:@"" button:@"Save" secret:YES];
        if (!again) return;
        if (![again isEqual:password]) {
            [self say:@"The two passwords are different." text:@"Please try again."];
            password = nil;
        }
    }
    if (![self storeKey:key password:password]) return;
    [self unlockWith:password];
    [self say:@"The key is saved and protected."
         text:@"Now delete the private key from the USB stick and from this Mac. Only the Veyon Master PC and this "
              @"app should have it."];
    if (_computers.count == 0) [self addComputers:nil];
}

- (BOOL)storeKey:(VMPrivateKey *)key password:(NSString *)password
{
    NSDictionary *stored = VMProtectKey(key, password);
    if (![stored writeToFile:self.keyPath atomically:YES]) {
        [self say:@"The key could not be saved." text:@"Is the disk of this Mac full?"];
        return NO;
    }
    chmod(self.keyPath.fileSystemRepresentation, 0600);
    return YES;
}

- (BOOL)unlockWith:(NSString *)password
{
    VMPrivateKey *key = VMUnprotectKey([NSDictionary dictionaryWithContentsOfFile:self.keyPath], password);
    SecKeyRef secret = key ? VMCopyPrivateKey(key.pem) : NULL;
    if (!secret) return NO;
    if (_key) CFRelease(_key);
    _key = secret;
    _privateKey = key;
    for (Computer *computer in _computers) [self connect:computer];
    [self refresh];
    return YES;
}

- (void)unlock:(id)sender
{
    if (!self.hasKey) { [self chooseKey:nil]; return; }
    for (int tries = 0; !_privateKey; tries++) {
        NSString *password = [self ask:tries ? @"Wrong password. Please try again." : @"Password for Veyon Master"
            text:@"Enter the password you chose for this app." button:@"Open" secret:YES];
        if (!password) return;
        if ([self unlockWith:password]) return;
        usleep(700 * 1000);
    }
}

- (void)lockApp:(id)sender
{
    for (Computer *computer in _computers) { [computer.remote stop]; computer.remote = nil; }
    for (VMRemoteWindow *window in _remoteWindows.allObjects) [window close];
    if (_key) CFRelease(_key);
    _key = NULL;
    _privateKey = nil;
    [self refresh];
}

- (void)forgetKey:(id)sender
{
    if (![self confirm:@"Remove the key from this app?" text:@"You need the private key file again to continue later."
                button:@"Remove"]) return;
    [self lockApp:nil];
    [NSFileManager.defaultManager removeItemAtPath:self.keyPath error:nil];
    [self refresh];
}

// -- computers

- (void)connect:(Computer *)computer
{
    [computer.remote stop];
    computer.remote = nil;
    if (!_key) return;
    VMRemote *remote = [[VMRemote alloc] initWithAddress:computer.address key:_key keyName:_privateKey.name];
    remote.interval = 1;
    __weak AppDelegate *weak = self;
    __weak Computer *weakComputer = computer;
    remote.changed = ^{ [weak redraw:weakComputer]; };
    computer.remote = remote;
    [remote start];
}

- (void)redraw:(Computer *)computer
{
    NSUInteger index = [_computers indexOfObject:computer];
    if (index == NSNotFound) return;
    [_grid itemAtIndexPath:[NSIndexPath indexPathForItem:(NSInteger)index inSection:0]].view.needsDisplay = YES;
    [self showStatus];
}

- (void)saveComputers
{
    NSMutableArray *list = [NSMutableArray array];
    for (Computer *computer in _computers) [list addObject:@{@"name": computer.name, @"address": computer.address}];
    [list writeToFile:self.computersPath atomically:YES];
}

- (int)add:(NSArray<NSArray<NSString *> *> *)entries
{
    int added = 0;
    for (NSArray<NSString *> *entry in entries) {
        BOOL known = NO;
        for (Computer *other in _computers)
            if ([other.address caseInsensitiveCompare:entry[1]] == NSOrderedSame) known = YES;
        if (known) continue;
        Computer *computer = [Computer new];
        computer.name = entry[0];
        computer.address = entry[1];
        [_computers addObject:computer];
        [self connect:computer];
        added++;
    }
    if (added) [self saveComputers];
    [self refresh];
    return added;
}

/// "PC-01" or "Front row = PC-01". Returns nil if it is not a computer name.
static NSArray<NSString *> *ParseLine(NSString *line)
{
    NSCharacterSet *space = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    NSCharacterSet *invalid = [NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-_:"].invertedSet;
    NSArray<NSString *> *parts = [line componentsSeparatedByString:@"="];
    NSString *address = [parts.lastObject stringByTrimmingCharactersInSet:space];
    NSString *name = [parts.firstObject stringByTrimmingCharactersInSet:space];
    if (parts.count > 2 || !address.length || !name.length || address.length > 253 ||
        [address rangeOfCharacterFromSet:invalid].length) return nil;
    return @[name, address];
}

- (void)addComputers:(id)sender
{
    NSTextView *text = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 340, 180)];
    text.font = [NSFont systemFontOfSize:14];
    text.richText = NO;
    text.automaticDashSubstitutionEnabled = NO;
    text.automaticSpellingCorrectionEnabled = NO;
    text.automaticTextReplacementEnabled = NO;
    text.continuousSpellCheckingEnabled = NO;
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 340, 180)];
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    scroll.documentView = text;

    NSAlert *alert = [NSAlert new];
    alert.messageText = @"Add computers";
    alert.informativeText = @"Type the names of the computers, one per line, exactly as in Veyon Configurator. "
                            @"For example:\n\nPC-01\nPC-02\n\nOr use a file that you saved in Veyon Configurator "
                            @"with File > Save settings to file.";
    alert.accessoryView = scroll;
    [alert addButtonWithTitle:@"Add"];
    [alert addButtonWithTitle:@"Cancel"];
    [alert addButtonWithTitle:@"Use Veyon file…"];
    [alert layout];
    alert.window.initialFirstResponder = text;
    NSModalResponse answer = [alert runModal];
    if (answer == NSAlertThirdButtonReturn) { [self importFile]; return; }
    if (answer != NSAlertFirstButtonReturn) return;

    NSMutableArray *entries = [NSMutableArray array], *wrong = [NSMutableArray array];
    for (NSString *line in [text.string componentsSeparatedByCharactersInSet:
             [NSCharacterSet characterSetWithCharactersInString:@"\n\r,;"]]) {
        if (![line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].length) continue;
        NSArray *entry = ParseLine(line);
        [entry ? entries : wrong addObject:entry ?: line];
    }
    [self add:entries];
    if (wrong.count) [self say:@"These names were not added, because they are not valid:"
                          text:[wrong componentsJoinedByString:@"\n"]];
}

- (void)importFile
{
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.message = @"Select the settings file of Veyon Configurator (.json)";
    panel.allowedFileTypes = @[@"json"];
    if ([panel runModal] != NSModalResponseOK) return;
    NSArray *entries = [self computersInFile:panel.URL.path];
    if (!entries.count) [self say:@"There are no computers in this file." text:@"Please add the names by hand."];
    else [self say:[NSString stringWithFormat:@"%d computers were added.", [self add:entries]] text:@""];
}

- (NSArray *)computersInFile:(NSString *)path
{
    NSData *data = [NSData dataWithContentsOfFile:path];
    id root = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    NSMutableArray *entries = [NSMutableArray array];
    for (NSString *section in @[@"BuiltinDirectory", @"LocalData"]) {
        id part = [root isKindOfClass:NSDictionary.class] ? root[section] : nil;
        id objects = [part isKindOfClass:NSDictionary.class] ? part[@"NetworkObjects"] : nil;
        id list = [objects isKindOfClass:NSDictionary.class] ? objects[@"JsonStoreArray"] : objects;
        for (id entry in [list isKindOfClass:NSArray.class] ? list : @[]) {
            if (![entry isKindOfClass:NSDictionary.class] || [entry[@"Type"] intValue] != 3) continue;  // 3: a computer
            NSString *address = [entry[@"HostAddress"] description], *name = [entry[@"Name"] description];
            NSArray *parsed = ParseLine(address ?: @"");
            if (parsed) [entries addObject:@[name.length ? name : address, parsed[1]]];
        }
    }
    return entries;
}

- (void)removeComputers:(id)sender
{
    NSArray<Computer *> *chosen = self.selection;
    if (!chosen.count) { [self say:@"Please select a computer first." text:@""]; return; }
    if (![self confirm:[NSString stringWithFormat:@"Remove %@ from the list?", [self names:chosen]]
                  text:@"Nothing changes on the computer itself." button:@"Remove"]) return;
    for (Computer *computer in chosen) { [computer.remote stop]; [_computers removeObject:computer]; }
    [self saveComputers];
    [self refresh];
}

// -- actions

- (NSArray<Computer *> *)selection
{
    NSMutableArray *chosen = [NSMutableArray array];
    for (NSIndexPath *path in _grid.selectionIndexPaths)
        if ((NSUInteger)path.item < _computers.count) [chosen addObject:_computers[(NSUInteger)path.item]];
    return chosen;
}

- (NSString *)names:(NSArray<Computer *> *)computers
{
    return computers.count > 3 ? [NSString stringWithFormat:@"%d computers", (int)computers.count] :
        [[computers valueForKey:@"name"] componentsJoinedByString:@", "];
}

/// The selected computers, or after a question all of them. Only connected ones.
- (NSArray<Computer *> *)targetsFor:(NSString *)action always:(BOOL)always
{
    NSArray<Computer *> *chosen = self.selection;
    BOOL all = chosen.count == 0;
    if (all) chosen = _computers;
    NSMutableArray *ready = [NSMutableArray array];
    for (Computer *computer in chosen) if (computer.remote.state == VMStateConnected) [ready addObject:computer];
    if (!ready.count) {
        [self say:all ? @"No computer is connected." : @"This computer is not connected."
             text:@"A connected computer has a green dot."];
        return nil;
    }
    if (all || always) {
        NSString *who = all ? [NSString stringWithFormat:@"ALL %d connected computers", (int)ready.count] : [self names:ready];
        if (![self confirm:[NSString stringWithFormat:@"%@ %@?", action, who]
                      text:all ? @"You did not select a computer, so this is for all of them." : @"Unsaved work there may be lost."
                    button:action]) return nil;
    }
    return ready;
}

- (void)openRemote:(BOOL)control
{
    NSArray<Computer *> *chosen = self.selection;
    if (chosen.count != 1) { [self say:@"Please select one computer first." text:@"Click its picture."]; return; }
    if (!_key) return;
    // a connection of its own: fast, while the overview stays slow
    VMRemote *remote = [[VMRemote alloc] initWithAddress:chosen[0].address key:_key keyName:_privateKey.name];
    VMRemoteWindow *window = [[VMRemoteWindow alloc] initWithRemote:remote title:chosen[0].name control:control];
    __weak VMRemoteWindow *weak = window;
    window.closed = ^{
        VMRemoteWindow *strong = weak;
        if (strong) dispatch_async(dispatch_get_main_queue(), ^{ [self->_remoteWindows removeObject:strong]; });
    };
    [_remoteWindows addObject:window];
    [remote start];
    [window showWindow:nil];
}

- (void)control:(id)sender { [self openRemote:YES]; }
- (void)view:(id)sender { [self openRemote:NO]; }

- (void)lock:(id)sender { for (Computer *c in [self targetsFor:@"Lock" always:NO]) [c.remote lock:YES]; }
- (void)unlockComputers:(id)sender { for (Computer *c in [self targetsFor:@"Unlock" always:NO]) [c.remote lock:NO]; }
- (void)restart:(id)sender { for (Computer *c in [self targetsFor:@"Restart" always:YES]) [c.remote restart]; }
- (void)shutDown:(id)sender { for (Computer *c in [self targetsFor:@"Shut down" always:YES]) [c.remote shutDown]; }

- (void)message:(id)sender
{
    NSArray<Computer *> *targets = [self targetsFor:@"Send a message to" always:NO];
    if (!targets.count) return;
    NSString *text = [self ask:[NSString stringWithFormat:@"Message to %@", [self names:targets]] text:@"" button:@"Send" secret:NO];
    if (text.length) for (Computer *computer in targets) [computer.remote showMessage:text];
}

// -- dialogs

- (void)say:(NSString *)message text:(NSString *)text
{
    NSAlert *alert = [NSAlert new];
    alert.messageText = message;
    alert.informativeText = text ?: @"";
    [NSApp activateIgnoringOtherApps:YES];
    [alert runModal];
}

- (BOOL)confirm:(NSString *)message text:(NSString *)text button:(NSString *)button
{
    NSAlert *alert = [NSAlert new];
    alert.messageText = message;
    alert.informativeText = text;
    [alert addButtonWithTitle:button];
    [alert addButtonWithTitle:@"Cancel"];
    return [alert runModal] == NSAlertFirstButtonReturn;
}

- (NSString *)ask:(NSString *)message text:(NSString *)text button:(NSString *)button secret:(BOOL)secret
{
    NSTextField *field = [secret ? [NSSecureTextField alloc] : [NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 300, 24)];
    NSAlert *alert = [NSAlert new];
    alert.messageText = message;
    alert.informativeText = text;
    alert.accessoryView = field;
    [alert addButtonWithTitle:button];
    [alert addButtonWithTitle:@"Cancel"];
    [alert layout];
    alert.window.initialFirstResponder = field;
    [NSApp activateIgnoringOtherApps:YES];
    return [alert runModal] == NSAlertFirstButtonReturn ? field.stringValue : nil;
}

// -- window

- (NSButton *)button:(NSString *)title action:(SEL)action
{
    return [NSButton buttonWithTitle:title target:self action:action];
}

- (void)buildWindow
{
    _actions = @[
        [self button:@"Control" action:@selector(control:)], [self button:@"Watch" action:@selector(view:)],
        [self button:@"Lock" action:@selector(lock:)], [self button:@"Unlock" action:@selector(unlockComputers:)],
        [self button:@"Message…" action:@selector(message:)],
        [self button:@"Restart…" action:@selector(restart:)], [self button:@"Shut down…" action:@selector(shutDown:)],
    ];
    NSStackView *bar = [NSStackView stackViewWithViews:_actions];
    [bar setCustomSpacing:20 afterView:_actions[1]];
    [bar setCustomSpacing:20 afterView:_actions[4]];
    [bar addView:[self button:@"Add computers…" action:@selector(addComputers:)] inGravity:NSStackViewGravityTrailing];
    bar.edgeInsets = NSEdgeInsetsMake(10, 12, 10, 12);

    _layout = [NSCollectionViewFlowLayout new];
    _layout.sectionInset = NSEdgeInsetsMake(10, 10, 10, 10);
    _grid = [[NSCollectionView alloc] initWithFrame:NSMakeRect(0, 0, 900, 500)];
    _grid.collectionViewLayout = _layout;
    _grid.dataSource = self;
    _grid.delegate = self;
    _grid.selectable = YES;
    _grid.allowsMultipleSelection = YES;
    _grid.allowsEmptySelection = YES;
    [_grid registerClass:TileItem.class forItemWithIdentifier:TileIdentifier];
    NSMenu *menu = [NSMenu new];
    [menu addItemWithTitle:@"Control" action:@selector(control:) keyEquivalent:@""];
    [menu addItemWithTitle:@"Watch" action:@selector(view:) keyEquivalent:@""];
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:@"Remove from the list…" action:@selector(removeComputers:) keyEquivalent:@""];
    _grid.menu = menu;
    _scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    _scroll.hasVerticalScroller = YES;
    _scroll.documentView = _grid;
    [_scroll setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationVertical];

    _welcomeText = [NSTextField wrappingLabelWithString:@""];
    _welcomeText.alignment = NSTextAlignmentCenter;
    _welcomeText.font = [NSFont systemFontOfSize:16];
    _welcomeText.selectable = NO;
    [_welcomeText.widthAnchor constraintEqualToConstant:520].active = YES;
    _welcomeButton = [self button:@"" action:@selector(unlock:)];
    _welcomeButton.keyEquivalent = @"\r";
    _welcome = [NSStackView stackViewWithViews:@[_welcomeText, _welcomeButton]];
    _welcome.orientation = NSUserInterfaceLayoutOrientationVertical;
    _welcome.spacing = 16;
    _welcome.edgeInsets = NSEdgeInsetsMake(90, 0, 0, 0);
    [_welcome setHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationVertical];

    _status = [NSTextField labelWithString:@""];
    _size = [NSSlider sliderWithValue:240 minValue:140 maxValue:600 target:self action:@selector(resizeTiles:)];
    double saved = [NSUserDefaults.standardUserDefaults doubleForKey:@"tileWidth"];
    if (saved >= 140) _size.doubleValue = saved;
    [_size.widthAnchor constraintEqualToConstant:150].active = YES;
    NSStackView *bottom = [NSStackView stackViewWithViews:@[_status]];
    [bottom addView:[NSTextField labelWithString:@"Size:"] inGravity:NSStackViewGravityTrailing];
    [bottom addView:_size inGravity:NSStackViewGravityTrailing];
    bottom.edgeInsets = NSEdgeInsetsMake(6, 12, 6, 12);

    NSStackView *content = [NSStackView stackViewWithViews:@[bar, _scroll, _welcome, bottom]];
    content.orientation = NSUserInterfaceLayoutOrientationVertical;
    content.spacing = 0;
    for (NSView *view in @[bar, _scroll, bottom]) {
        NSLayoutConstraint *wide = [view.widthAnchor constraintEqualToAnchor:content.widthAnchor];
        wide.active = YES;
    }
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 960, 640)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable |
                  NSWindowStyleMaskResizable
        backing:NSBackingStoreBuffered defer:NO];
    _window.title = Title;
    _window.releasedWhenClosed = NO;
    _window.contentMinSize = NSMakeSize(860, 400);
    _window.contentView = content;
    [_window center];
    [_window setFrameAutosaveName:@"main"];
    [self resizeTiles:nil];
}

- (void)resizeTiles:(id)sender
{
    CGFloat width = floor(_size.doubleValue);
    _layout.itemSize = NSMakeSize(width, floor((width - 18) * 10 / 16) + 60);
    if (sender) [NSUserDefaults.standardUserDefaults setDouble:width forKey:@"tileWidth"];
}

- (void)refresh
{
    BOOL open = _privateKey != nil, empty = _computers.count == 0;
    _scroll.hidden = !open || empty;
    _welcome.hidden = !_scroll.hidden;
    if (!self.hasKey) {
        _welcomeText.stringValue = @"Welcome!\n\nTo see and control your computers, this app needs the private key of your "
            @"Veyon Master PC. It is the folder in\nC:\\ProgramData\\Veyon\\keys\\private\n\nCopy it with a USB stick, "
            @"and delete it from the stick afterwards.";
        _welcomeButton.title = @"Choose private key…";
        _welcomeButton.action = @selector(chooseKey:);
    } else if (!open) {
        _welcomeText.stringValue = @"Veyon Master is locked.";
        _welcomeButton.title = @"Enter password…";
        _welcomeButton.action = @selector(unlock:);
    } else {
        _welcomeText.stringValue = @"No computers yet.";
        _welcomeButton.title = @"Add computers…";
        _welcomeButton.action = @selector(addComputers:);
    }
    for (NSButton *button in _actions) button.enabled = open && !empty;
    [_grid reloadData];
    [self showStatus];
}

- (void)showStatus
{
    int connected = 0;
    for (Computer *computer in _computers) if (computer.remote.state == VMStateConnected) connected++;
    int chosen = (int)_grid.selectionIndexPaths.count;
    NSString *text = !_privateKey ? @"" : [NSString stringWithFormat:@"%d of %d connected%@", connected, (int)_computers.count,
        chosen ? [NSString stringWithFormat:@"   –   %d selected", chosen] : @"   –   Click a computer to select it, double-click to control it"];
    if (![_status.stringValue isEqual:text]) _status.stringValue = text;
}

- (void)buildMenu
{
    NSMenu *main = [NSMenu new];
    NSMenu *(^section)(NSString *) = ^(NSString *title) {
        NSMenuItem *item = [NSMenuItem new];
        NSMenu *menu = [[NSMenu alloc] initWithTitle:title];
        item.submenu = menu;
        [main addItem:item];
        return menu;
    };
    NSMenu *app = section(@"Veyon Master");
    [app addItemWithTitle:@"About Veyon Master for Mac" action:@selector(about:) keyEquivalent:@""];
    [app addItem:NSMenuItem.separatorItem];
    [app addItemWithTitle:@"Lock This App" action:@selector(lockApp:) keyEquivalent:@"l"];
    [app addItemWithTitle:@"Remove Key…" action:@selector(forgetKey:) keyEquivalent:@""];
    [app addItem:NSMenuItem.separatorItem];
    [app addItemWithTitle:@"Quit" action:@selector(terminate:) keyEquivalent:@"q"];
    NSMenu *edit = section(@"Edit");
    [edit addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [edit addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [edit addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [edit addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    NSMenu *computers = section(@"Computers");
    [computers addItemWithTitle:@"Add Computers…" action:@selector(addComputers:) keyEquivalent:@"n"];
    [computers addItemWithTitle:@"Remove From the List…" action:@selector(removeComputers:) keyEquivalent:@""];
    NSMenu *window = section(@"Window");
    [window addItemWithTitle:@"Minimise" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    [window addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
    NSApp.mainMenu = main;
    NSApp.windowsMenu = window;
}

- (void)about:(id)sender
{
    NSString *text = @"Created by Kushan Dananjaya, kushanict.com\n\nBased on the source code of Veyon by Tobias "
        @"Junghans and the Veyon contributors. Not made or supported by the Veyon project.\n\nFree software under the "
        @"GNU General Public License, version 2 or later.";
    [NSApp orderFrontStandardAboutPanelWithOptions:@{
        @"ApplicationName": @"Veyon Master for Mac (unofficial)",
        @"Credits": [[NSAttributedString alloc] initWithString:text attributes:@{
            NSFontAttributeName: [NSFont systemFontOfSize:11], NSForegroundColorAttributeName: NSColor.labelColor}]}];
}

// -- the grid

- (NSInteger)collectionView:(NSCollectionView *)view numberOfItemsInSection:(NSInteger)section
{
    return _privateKey ? (NSInteger)_computers.count : 0;
}

- (NSCollectionViewItem *)collectionView:(NSCollectionView *)view itemForRepresentedObjectAtIndexPath:(NSIndexPath *)path
{
    NSCollectionViewItem *item = [view makeItemWithIdentifier:TileIdentifier forIndexPath:path];
    TileView *tile = (TileView *)item.view;
    tile.computer = _computers[(NSUInteger)path.item];
    tile.toolTip = tile.computer.address;
    __weak AppDelegate *weak = self;
    tile.opened = ^{ [weak control:nil]; };
    tile.needsDisplay = YES;
    return item;
}

- (void)collectionView:(NSCollectionView *)view didSelectItemsAtIndexPaths:(NSSet<NSIndexPath *> *)paths { [self showStatus]; }
- (void)collectionView:(NSCollectionView *)view didDeselectItemsAtIndexPaths:(NSSet<NSIndexPath *> *)paths { [self showStatus]; }

@end

// ---- Command line, for the tests --------------------------------------------------

/// --remote <address> <private key> <key name> <command> [arguments] ...
static int RunCommands(NSArray<NSString *> *arguments)
{
    NSString *problem = nil;
    VMPrivateKey *key = [VMPrivateKey keyAtURL:[NSURL fileURLWithPath:arguments[1]] problem:&problem];
    if (!key) { fprintf(stderr, "%s\n", problem.UTF8String); return 2; }
    SecKeyRef secret = VMCopyPrivateKey(key.pem);
    VMRemote *remote = [[VMRemote alloc] initWithAddress:arguments[0] key:secret keyName:arguments[2]];
    [remote start];
    void (^wait)(double) = ^(double seconds) {
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
    };
    for (int i = 0; i < 200 && !(remote.state == VMStateConnected && remote.updates > 0); i++) {
        if (remote.state == VMStateRefused) break;
        wait(0.1);
    }
    if (remote.state != VMStateConnected) { printf("not connected: %s\n", remote.problem.UTF8String); return 1; }
    wait(1);
    NSSize size = remote.screenSize;
    printf("connected, screen %d x %d, user %s\n", (int)size.width, (int)size.height, remote.user.UTF8String ?: "-");

    for (NSUInteger i = 3; i < arguments.count; i++) {
        NSString *command = arguments[i], *next = i + 1 < arguments.count ? arguments[i + 1] : @"";
        if ([command isEqual:@"wait"]) { wait(next.doubleValue); i++; }
        else if ([command isEqual:@"lock"]) [remote lock:YES];
        else if ([command isEqual:@"unlock"]) [remote lock:NO];
        else if ([command isEqual:@"restart"]) [remote restart];
        else if ([command isEqual:@"shutdown"]) [remote shutDown];
        else if ([command isEqual:@"message"]) { [remote showMessage:next]; i++; }
        else if ([command isEqual:@"click"]) {
            NSArray<NSString *> *at = [next componentsSeparatedByString:@","];
            for (int buttons = 0; buttons < 3; buttons++) {
                [remote sendPointer:buttons == 1 x:at[0].intValue y:at[1].intValue];
                wait(0.1);
            }
            i++;
        } else if ([command isEqual:@"key"] || [command isEqual:@"type"]) {
            BOOL one = [command isEqual:@"key"];
            for (NSUInteger c = 0; c < (one ? 1 : next.length); c++) {
                uint32_t symbol = one ? (uint32_t)strtoul(next.UTF8String, NULL, 16) : [next characterAtIndex:c];
                [remote sendKey:symbol down:YES];
                [remote sendKey:symbol down:NO];
                wait(0.05);
            }
            i++;
        } else if ([command isEqual:@"picture"]) {
            CGImageRef image = [remote copyImage];
            NSBitmapImageRep *bitmap = [[NSBitmapImageRep alloc] initWithCGImage:image];
            [[bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:next atomically:YES];
            CGImageRelease(image);
            i++;
        } else if ([command isEqual:@"pixels"]) { [remote.pixels writeToFile:next atomically:YES]; i++; }
        else if ([command isEqual:@"state"]) {
            printf("state %d, updates %d, locked %d, user %s\n", remote.state, remote.updates, remote.locked,
                   remote.user.UTF8String ?: "-");
        } else { fprintf(stderr, "unknown command %s\n", command.UTF8String); return 2; }
        if (remote.state != VMStateConnected) { printf("lost: %s\n", remote.problem.UTF8String); return 1; }
        fflush(stdout);
    }
    wait(0.5);
    return 0;
}

int main(int argc, const char *argv[])
{
    @autoreleasepool {
        NSArray<NSString *> *arguments = NSProcessInfo.processInfo.arguments;
        NSUInteger remote = [arguments indexOfObject:@"--remote"];
        if (remote != NSNotFound && remote + 3 < arguments.count)
            return RunCommands([arguments subarrayWithRange:NSMakeRange(remote + 1, arguments.count - remote - 1)]);
        // --protect <private key> <password> <folder>: stores a key without the window
        NSUInteger protect = [arguments indexOfObject:@"--protect"];
        if (protect != NSNotFound && protect + 3 < arguments.count) {
            NSString *problem = nil;
            VMPrivateKey *key = [VMPrivateKey keyAtURL:[NSURL fileURLWithPath:arguments[protect + 1]] problem:&problem];
            if (!key) { printf("%s\n", problem.UTF8String); return 1; }
            NSDictionary *stored = VMProtectKey(key, arguments[protect + 2]);
            VMPrivateKey *again = VMUnprotectKey(stored, arguments[protect + 2]);
            BOOL good = [again.pem isEqual:key.pem] && [again.name isEqual:key.name] && !VMUnprotectKey(stored, @"wrong one");
            [stored writeToFile:[arguments[protect + 3] stringByAppendingPathComponent:@"key.plist"] atomically:YES];
            printf("key %s, %s\n", key.name.UTF8String, good ? "protected" : "PROBLEM");
            return good ? 0 : 1;
        }

        NSApplication *app = NSApplication.sharedApplication;
        AppDelegate *delegate = [AppDelegate new];
        NSString *support = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES)[0];
        delegate.folder = [support stringByAppendingPathComponent:@"VeyonMacMaster"];
        // --test <folder> <password>
        NSUInteger test = [arguments indexOfObject:@"--test"];
        if (test != NSNotFound && test + 2 < arguments.count) {
            delegate.folder = arguments[test + 1];
            delegate.testPassword = arguments[test + 2];
        }
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
