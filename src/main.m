// SPDX-License-Identifier: GPL-2.0-or-later
//
// Veyon for Mac (unofficial): window, lock screen, and the small helper that
// may restart and shut down the Mac.

#import <Cocoa/Cocoa.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <arpa/inet.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <spawn.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <sys/un.h>
#import "Desktop.h"
#import "Protocol.h"
#import "Server.h"

static NSString *const SettingsPath = @"/Library/Application Support/VeyonMac/settings.plist";
#ifndef VM_SHUTDOWN  // the tests use another program
#define VM_SHUTDOWN "/sbin/shutdown"
#endif
static const char *const HelperSocket = "/var/run/local.veyon-mac.sock";
static NSString *const Title = @"Veyon for Mac (unofficial)";

// ---- Helper (runs as root, started by macOS) -------------------------------

static int RunHelper(void)
{
    struct sockaddr_un address = {.sun_family = AF_UNIX};
    strlcpy(address.sun_path, HelperSocket, sizeof(address.sun_path));
    unlink(HelperSocket);
    int listener = socket(AF_UNIX, SOCK_STREAM, 0);
    if (listener < 0 || bind(listener, (struct sockaddr *)&address, sizeof(address)) ||
        chmod(HelperSocket, 0666) || listen(listener, 4)) return 1;

    while (YES) {
        int fd = accept(listener, NULL, NULL);
        if (fd < 0) { sleep(1); continue; }
        uid_t uid;
        gid_t gid;
        struct stat console;
        struct timeval time = {5, 0};
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &time, sizeof(time));
        char command = 0;
        // Only the person at the Mac, who could restart it anyway.
        if (getpeereid(fd, &uid, &gid) == 0 && stat("/dev/console", &console) == 0 &&
            uid == console.st_uid && read(fd, &command, 1) == 1 && (command == 'S' || command == 'R')) {
            char *arguments[] = {VM_SHUTDOWN, command == 'S' ? "-h" : "-r", "now", NULL};
            char *environment[] = {NULL};
            pid_t pid;
            posix_spawn(&pid, arguments[0], NULL, NULL, arguments, environment);
        }
        close(fd);
    }
}

static BOOL AskHelper(char command)
{
    struct sockaddr_un address = {.sun_family = AF_UNIX};
    strlcpy(address.sun_path, HelperSocket, sizeof(address.sun_path));
    int fd = socket(AF_UNIX, SOCK_STREAM, 0), yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
    BOOL good = fd >= 0 && connect(fd, (struct sockaddr *)&address, sizeof(address)) == 0 &&
        write(fd, &command, 1) == 1;
    if (fd >= 0) close(fd);
    return good;
}

// ---- Lock screen -----------------------------------------------------------

@interface LockWindow : NSWindow
@end

@implementation LockWindow
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }
- (void)keyDown:(NSEvent *)event {}
- (BOOL)performKeyEquivalent:(NSEvent *)event { return YES; }
@end

// ---- App -------------------------------------------------------------------

@interface AppDelegate : NSObject <NSApplicationDelegate, VMServerDelegate>
@property uint16_t port;
@property NSString *settingsPath;
@property BOOL background;
@property NSString *testKey;
@end

@implementation AppDelegate {
    VMServer *_server;
    NSStatusItem *_statusItem;
    NSMenuItem *_statusMenuItem;
    BOOL _sessionActive;

    NSWindow *_window;
    NSStackView *_content, *_advanced;
    NSTextField *_status, *_problem, *_name, *_masters;
    NSTextField *_keyTitle, *_recordTitle, *_controlTitle, *_nameTitle;
    NSTextField *_keyHint, *_recordHint, *_controlHint, *_nameHint;
    NSButton *_keyButton, *_recordButton, *_controlButton, *_commandBox, *_advancedButton;
    BOOL _busy, _checking;  // an administrator command or a permission check is running

    NSArray<LockWindow *> *_lockWindows;
    CFMachPortRef _tap;
    CFRunLoopSourceRef _tapSource;
    VMLock _lock;
    NSDate *_lastMaster;
    NSMutableArray *_panels;
    int _ticks;
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification
{
    VMDesktopSetUp();
    _panels = [NSMutableArray array];
    _sessionActive = YES;
    _lastMaster = [NSDate date];

    _server = [[VMServer alloc] initWithPort:self.port delegate:self];
    [self loadSettings];
    [self buildMenus];
    [self buildWindow];

    // With several users logged in, only the one at the screen may answer.
    NSNotificationCenter *center = NSWorkspace.sharedWorkspace.notificationCenter;
    [center addObserver:self selector:@selector(sessionChanged:)
                   name:NSWorkspaceSessionDidBecomeActiveNotification object:nil];
    [center addObserver:self selector:@selector(sessionChanged:)
                   name:NSWorkspaceSessionDidResignActiveNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(screensChanged:)
        name:NSApplicationDidChangeScreenParametersNotification object:nil];

    [NSTimer scheduledTimerWithTimeInterval:1 target:self selector:@selector(tick:) userInfo:nil repeats:YES];
    [self tick:nil];

    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    BOOL incomplete = !_server.settings[@"publicKey"] || !VMMayRecordScreen() || !VMMayControl();
    if (!self.background || incomplete || [defaults boolForKey:@"showWindow"]) [self showWindow:nil];
    [defaults removeObjectForKey:@"showWindow"];
    if (self.testKey) [self useKeyAt:[NSURL fileURLWithPath:self.testKey]];
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)app hasVisibleWindows:(BOOL)visible
{
    [self showWindow:nil];
    return NO;
}

- (void)sessionChanged:(NSNotification *)notification
{
    _sessionActive = [notification.name isEqual:NSWorkspaceSessionDidBecomeActiveNotification];
    [self tick:nil];
}

- (void)tick:(NSTimer *)timer
{
    _ticks++;
    if (_sessionActive) [_server start];
    else [_server stop];

    if (_server.connectedMasters.count) _lastMaster = [NSDate date];
    if (_lock != VMLockNone) {
        // never leave a Mac locked that nobody can unlock any more
        if (_lastMaster.timeIntervalSinceNow < -120) [self lock:VMLockNone];
        else [self keepLocked];
    }
    [self showStatus];

    // macOS tells only a newly started process that recording is now allowed.
    if (self.background && _window.visible && _ticks % 3 == 0 && !_checking && !VMMayRecordScreen()) {
        _checking = YES;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSTask *task = [NSTask new];
            task.launchPath = NSBundle.mainBundle.executablePath;
            task.arguments = @[@"--may-record"];
            BOOL allowed = NO;
            @try {
                [task launch];
                [task waitUntilExit];
                allowed = task.terminationStatus == 0;
            } @catch (NSException *exception) {
                NSLog(@"%@", exception);
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                self->_checking = NO;
                if (allowed) [self restartApp:nil];
            });
        });
    }
}

- (void)restartApp:(id)sender
{
    [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"showWindow"];
    [NSUserDefaults.standardUserDefaults synchronize];
    exit(0);  // macOS starts it again at once
}

// -- settings

- (void)loadSettings
{
    NSDictionary *settings = [NSDictionary dictionaryWithContentsOfFile:self.settingsPath] ?: @{};
    _server.settings = settings;
    VMControlIsCommand = settings[@"controlIsCommand"] ? [settings[@"controlIsCommand"] boolValue] : YES;
}

/// Runs a command as administrator. macOS itself asks for the password. The app
/// keeps working meanwhile, so that the teacher can still lock this Mac.
- (void)runAsAdministrator:(NSString *)command reason:(NSString *)reason then:(void (^)(void))then
{
    if (_busy) return;
    NSTask *task = [NSTask new];
    if (VMTestMode) {  // test machines need no password
        task.launchPath = @"/usr/bin/sudo";
        task.arguments = @[@"-n", @"/bin/sh", @"-c", command];
    } else {
        task.launchPath = @"/usr/bin/osascript";
        task.arguments = @[@"-e", @"on run argv",
            @"-e", @"do shell script (item 1 of argv) with prompt (item 2 of argv) with administrator privileges",
            @"-e", @"end run", command, reason];
    }
    NSPipe *errors = [NSPipe pipe];
    task.standardError = errors;
    task.standardOutput = NSFileHandle.fileHandleWithNullDevice;
    task.terminationHandler = ^(NSTask *finished) {
        NSData *data = [errors.fileHandleForReading readDataToEndOfFile];
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_busy = NO;
            if (finished.terminationStatus == 0) then();
            else if ([text containsString:@"(-128)"])  // cancelled
                [self alert:@"Nothing was changed." text:@"The administrator password is needed for this. Please try again."];
            else [self alert:@"That did not work." text:text];
        });
    };
    _busy = YES;
    @try {
        [task launch];
    } @catch (NSException *exception) {
        _busy = NO;
        [self alert:@"That did not work." text:exception.reason ?: @""];
    }
}

- (void)saveKey:(NSString *)key masters:(NSArray *)masters controlIsCommand:(BOOL)controlIsCommand
{
    NSMutableDictionary *settings = [NSMutableDictionary dictionary];
    settings[@"publicKey"] = key;
    settings[@"masters"] = masters ?: @[];
    settings[@"controlIsCommand"] = @(controlIsCommand);

    NSString *temporary = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    if (![settings writeToFile:temporary atomically:YES]) {
        [self alert:@"The settings could not be saved." text:@"Is the disk of this Mac full?"];
        return;
    }
    NSString *command = [NSString stringWithFormat:
        @"/bin/mkdir -p '%@' && /usr/bin/install -o root -g wheel -m 644 '%@' '%@'; r=$?; /bin/rm -f '%@'; exit $r",
        self.settingsPath.stringByDeletingLastPathComponent, temporary, self.settingsPath, temporary];
    [self runAsAdministrator:command reason:@"VeyonMac wants to save its settings." then:^{
        [self loadSettings];
        [self->_server disconnectMasters];  // Veyon Master connects again by itself
        [self showSettings];
        [self tick:nil];
    }];
}

- (void)chooseKey:(id)sender
{
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.message = @"Select the public key you copied from the Veyon Master PC (the folder or the file in it)";
    panel.prompt = @"Use this key";
    panel.canChooseDirectories = YES;
    [NSApp activateIgnoringOtherApps:YES];
    if ([panel runModal] == NSModalResponseOK) [self useKeyAt:panel.URL];
}

- (void)useKeyAt:(NSURL *)url
{
    NSNumber *isFolder = nil;
    [url getResourceValue:&isFolder forKey:NSURLIsDirectoryKey error:nil];
    if (isFolder.boolValue) {
        // Veyon stores keys as <name>/key. Also accept the folder above it, if
        // it holds only one key.
        NSMutableArray<NSURL *> *found = [NSMutableArray array];
        NSURL *direct = [url URLByAppendingPathComponent:@"key"];
        if ([NSFileManager.defaultManager fileExistsAtPath:direct.path]) [found addObject:direct];
        else {
            for (NSURL *item in [NSFileManager.defaultManager contentsOfDirectoryAtURL:url
                    includingPropertiesForKeys:nil options:NSDirectoryEnumerationSkipsHiddenFiles error:nil]) {
                NSURL *inside = [item URLByAppendingPathComponent:@"key"];
                if ([NSFileManager.defaultManager fileExistsAtPath:inside.path]) [found addObject:inside];
                else if ([item.pathExtension.lowercaseString isEqual:@"pem"]) [found addObject:item];
            }
        }
        if (found.count != 1) {
            [self alert:found.count ? @"There is more than one key in this folder." : @"There is no key in this folder."
                   text:@"Please open the folder and select the public key of your Veyon Master."];
            return;
        }
        url = found[0];
    }

    NSNumber *size = nil;
    [url getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
    NSString *problem = @"This is not a Veyon public key file.";
    NSString *text = size.unsignedLongLongValue > 100000 ? nil :
        [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:nil];
    SecKeyRef key = text ? VMCopyPublicKey(text, &problem) : NULL;
    if (!key) {
        [self alert:@"This file does not work." text:problem];
        return;
    }
    CFRelease(key);
    [self saveKey:text masters:_server.settings[@"masters"] controlIsCommand:VMControlIsCommand];
}

- (void)saveAdvanced:(id)sender
{
    NSMutableArray *masters = [NSMutableArray array];
    NSCharacterSet *separators = [NSCharacterSet characterSetWithCharactersInString:@" ,;"];
    NSCharacterSet *invalid = [NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-_"].invertedSet;
    for (NSString *name in [_masters.stringValue componentsSeparatedByCharactersInSet:separators]) {
        if (!name.length) continue;
        if (name.length > 253 || [name rangeOfCharacterFromSet:invalid].length) {
            [self alert:@"This PC name is not valid."
                   text:@"A name looks like TEACHER-PC. You can also leave this field empty."];
            return;
        }
        [masters addObject:name];
    }
    [self saveKey:_server.settings[@"publicKey"] masters:masters
        controlIsCommand:_commandBox.state == NSControlStateValueOn];
}

- (void)uninstall:(id)sender
{
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"Remove Veyon for Mac?";
    alert.informativeText = @"The app and its settings will be deleted from this Mac.";
    [alert addButtonWithTitle:@"Remove"];
    [alert addButtonWithTitle:@"Cancel"];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;
    NSString *script = [NSBundle.mainBundle pathForResource:@"uninstall" ofType:@"sh"];
    [self runAsAdministrator:[NSString stringWithFormat:@"/bin/bash '%@' %d", script, getuid()]
                      reason:@"VeyonMac wants to remove itself." then:^{ [self->_window close]; }];
}

// -- window

static const CGFloat ContentWidth = 480;

static NSTextField *Label(NSString *text)
{
    NSTextField *label = [NSTextField wrappingLabelWithString:text];
    label.selectable = NO;
    [label.widthAnchor constraintEqualToConstant:ContentWidth].active = YES;
    return label;
}

static NSTextField *Hint(NSString *text)
{
    NSTextField *label = Label(text);
    label.textColor = NSColor.secondaryLabelColor;
    label.font = [NSFont systemFontOfSize:12];
    return label;
}

/// A line with text on the left and a button on the right.
static NSStackView *Row(NSTextField *label, NSView *right)
{
    NSStackView *row = [NSStackView stackViewWithViews:@[label, right]];
    [label setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [row.widthAnchor constraintEqualToConstant:ContentWidth].active = YES;
    return row;
}

static NSStackView *Column(NSArray<NSView *> *views)
{
    NSStackView *column = [NSStackView stackViewWithViews:views];
    column.orientation = NSUserInterfaceLayoutOrientationVertical;
    column.alignment = NSLayoutAttributeLeading;
    column.spacing = 6;
    return column;
}

- (NSButton *)button:(NSString *)title action:(SEL)action
{
    return [NSButton buttonWithTitle:title target:self action:action];
}

- (NSTextField *)stepTitle
{
    NSTextField *label = [NSTextField labelWithString:@""];
    label.font = [NSFont boldSystemFontOfSize:14];
    return label;
}

- (void)buildWindow
{
    _status = Label(@"");
    _status.font = [NSFont systemFontOfSize:17 weight:NSFontWeightSemibold];
    _problem = Label(@"");
    _problem.textColor = NSColor.systemRedColor;

    _keyTitle = self.stepTitle;
    _keyButton = [self button:@"Choose key…" action:@selector(chooseKey:)];
    _keyHint = Hint(@"Select the folder you copied from the “public” folder of the Veyon Master PC. "
                    @"Then enter the password of this Mac.");
    _recordTitle = self.stepTitle;
    _recordButton = [self button:@"Allow…" action:@selector(allowRecording:)];
    _controlTitle = self.stepTitle;
    _controlButton = [self button:@"Allow…" action:@selector(allowControl:)];
    NSString *lock = @"";
    if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion < 13)
        lock = @" If the list is grey, first click the lock at the bottom left of that window.";
    _recordHint = Hint([NSString stringWithFormat:@"Click Allow, then tick VeyonMac in the list.%@ "
                        @"If macOS wants to quit VeyonMac, agree. It opens again by itself.", lock]);
    _controlHint = Hint([@"Click Allow, then tick VeyonMac in the list." stringByAppendingString:lock]);
    _nameTitle = self.stepTitle;
    _nameHint = Hint(@"In Veyon Configurator, open “Locations & computers”, add a computer, and type this name "
                     @"into “Host address/IP”:");
    _name = [NSTextField labelWithString:@""];
    _name.font = [NSFont systemFontOfSize:18 weight:NSFontWeightMedium];
    _name.selectable = YES;
    _name.lineBreakMode = NSLineBreakByTruncatingTail;
    [_name setContentCompressionResistancePriority:200 forOrientation:NSLayoutConstraintOrientationHorizontal];

    _masters = [NSTextField textFieldWithString:@""];
    _masters.placeholderString = @"empty = every PC with your private key";
    [_masters.widthAnchor constraintEqualToConstant:270].active = YES;
    _commandBox = [NSButton checkboxWithTitle:@"The Ctrl key of the Windows PC works as ⌘ Command" target:nil action:nil];
    NSString *version = NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"";
    _advanced = Column(@[
        Row([NSTextField labelWithString:@"Only allow this PC (name):"], _masters),
        _commandBox,
        Row([NSTextField labelWithString:@""], [self button:@"Save" action:@selector(saveAdvanced:)]),
        Row([NSTextField labelWithString:[@"Version " stringByAppendingString:version]],
            [self button:@"Uninstall…" action:@selector(uninstall:)]),
    ]);
    _advanced.hidden = YES;
    _advancedButton = [self button:@"Advanced settings" action:@selector(toggleAdvanced:)];

    _content = Column(@[
        Column(@[_status, _problem]),
        Column(@[Row(_keyTitle, _keyButton), _keyHint]),
        Column(@[Row(_recordTitle, _recordButton), _recordHint]),
        Column(@[Row(_controlTitle, _controlButton), _controlHint]),
        Column(@[_nameTitle, _nameHint, Row(_name, [self button:@"Copy" action:@selector(copyName:)])]),
        _advancedButton,
        _advanced,
    ]);
    _content.spacing = 18;
    _content.edgeInsets = NSEdgeInsetsMake(20, 20, 20, 20);

    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, ContentWidth + 40, 400)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable
        backing:NSBackingStoreBuffered defer:NO];
    _window.title = Title;
    _window.releasedWhenClosed = NO;
    _window.contentView = _content;
    [self showSettings];
}

- (void)showSettings
{
    _masters.stringValue = [_server.settings[@"masters"] componentsJoinedByString:@", "] ?: @"";
    _commandBox.state = VMControlIsCommand ? NSControlStateValueOn : NSControlStateValueOff;
}

- (void)toggleAdvanced:(id)sender
{
    _advanced.hidden = !_advanced.hidden;
    if (!_advanced.hidden) [self showSettings];
    [self fitWindow];
}

/// Makes the window as high as its content. Its upper edge stays where it is.
- (void)fitWindow
{
    NSSize size = _content.fittingSize;
    NSRect old = _window.frame;
    NSRect new = [_window frameRectForContentRect:NSMakeRect(0, 0, size.width, size.height)];
    if (NSEqualSizes(old.size, new.size)) return;
    new.origin = NSMakePoint(old.origin.x, NSMaxY(old) - new.size.height);
    [_window setFrame:[_window constrainFrameRect:new toScreen:_window.screen] display:YES];
}

- (void)showWindow:(id)sender
{
    BOOL opening = !_window.visible;
    [NSApp activateIgnoringOtherApps:YES];
    [_window makeKeyAndOrderFront:nil];
    [self showStatus];
    if (opening) [_window center];
}

- (void)allowRecording:(id)sender
{
    // macOS may quit this app now; then show the window again
    [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"showWindow"];
    VMAskToRecordScreen();
}

- (void)allowControl:(id)sender { VMAskToControl(); }

- (void)copyName:(NSButton *)button
{
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:self.ownName forType:NSPasteboardTypeString];
    button.title = @"Copied";
}

/// The name under which other computers find this Mac, whatever its address is.
- (NSString *)ownName
{
    NSString *name = CFBridgingRelease(SCDynamicStoreCopyLocalHostName(NULL));
    return name.length ? [name stringByAppendingString:@".local"] : @"unknown";
}

- (BOOL)hasNetwork
{
    BOOL result = NO;
    struct ifaddrs *list = NULL;
    getifaddrs(&list);
    for (struct ifaddrs *i = list; i && !result; i = i->ifa_next) {
        if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET || (i->ifa_flags & IFF_LOOPBACK) ||
            !(i->ifa_flags & IFF_UP) || strncmp(i->ifa_name, "en", 2)) continue;
        // 169.254.x.x: the cable is plugged in, but no router has answered
        result = ntohl(((struct sockaddr_in *)i->ifa_addr)->sin_addr.s_addr) >> 16 != 0xa9fe;
    }
    freeifaddrs(list);
    return result;
}

static void SetText(NSTextField *label, NSString *text)
{
    // only when it changes, so that text can be selected
    if (![label.stringValue isEqual:text]) label.stringValue = text;
}

- (void)showStatus
{
    BOOL key = _server.settings[@"publicKey"] != nil, record = VMMayRecordScreen(), control = VMMayControl();
    BOOL connected = _server.connectedMasters.count > 0, ready = key && record && control;
    NSString *text;
    if (!ready) text = @"🔴 Not ready yet. Please do the steps below.";
    else if (!_server.isListening) text = @"🔴 Another program uses port 11100. Please restart this Mac.";
    else if (connected) text = @"🟢 Connected. Everything works.";
    else if (!self.hasNetwork) text = @"🟠 This Mac has no network connection.";
    else text = @"🟡 This Mac is ready. Waiting for Veyon Master…";
    _statusMenuItem.title = text;
    if (!_window.visible) return;

    SetText(_status, text);
    SetText(_problem, _server.lastProblem ?: @"");
    _problem.hidden = _server.lastProblem == nil;

    NSString *(^tick)(BOOL) = ^(BOOL done) { return done ? @"✅" : @"⬜️"; };
    SetText(_keyTitle, [tick(key) stringByAppendingString:@"  Step 1: Choose the Veyon key"]);
    SetText(_recordTitle, [tick(record) stringByAppendingString:@"  Step 2: Allow to show the screen"]);
    SetText(_controlTitle, [tick(control) stringByAppendingString:@"  Step 3: Allow mouse and keyboard"]);
    SetText(_nameTitle, [tick(connected) stringByAppendingString:@"  Step 4: Add this Mac on the Veyon Master PC"]);
    SetText(_name, self.ownName);
    NSString *title = _busy ? @"Please wait…" : key ? @"Change key…" : @"Choose key…";
    if (![_keyButton.title isEqual:title]) _keyButton.title = title;
    _keyButton.enabled = !_busy;
    _keyHint.hidden = key;
    _recordHint.hidden = _recordButton.hidden = record;
    _controlHint.hidden = _controlButton.hidden = control;

    // the button for the next step is blue
    _keyButton.keyEquivalent = !key ? @"\r" : @"";
    _recordButton.keyEquivalent = key && !record ? @"\r" : @"";
    _controlButton.keyEquivalent = key && record && !control ? @"\r" : @"";
    [self fitWindow];
}

- (void)buildMenus
{
    _statusItem = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    _statusItem.button.title = @"V";
    _statusItem.button.toolTip = Title;
    NSMenu *menu = [NSMenu new];
    menu.autoenablesItems = NO;
    _statusMenuItem = [menu addItemWithTitle:@"" action:nil keyEquivalent:@""];
    _statusMenuItem.enabled = NO;
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:@"Settings…" action:@selector(showWindow:) keyEquivalent:@""].target = self;
    if (self.background)
        [menu addItemWithTitle:@"Restart this app" action:@selector(restartApp:) keyEquivalent:@""].target = self;
    _statusItem.menu = menu;

    // makes copy and paste work in the text fields
    NSMenu *main = [NSMenu new], *edit = [[NSMenu alloc] initWithTitle:@"Edit"];
    [main addItem:[NSMenuItem new]];
    NSMenuItem *editItem = [NSMenuItem new];
    editItem.submenu = edit;
    [main addItem:editItem];
    [edit addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [edit addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [edit addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [edit addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    [edit addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
    NSApp.mainMenu = main;
}

- (void)alert:(NSString *)message text:(NSString *)text
{
    if (VMTestMode) { fprintf(stderr, "ALERT %s|%s\n", message.UTF8String, text.UTF8String); return; }
    NSAlert *alert = [NSAlert new];
    alert.messageText = message;
    alert.informativeText = text;
    [NSApp activateIgnoringOtherApps:YES];
    [alert runModal];
}

// -- what Veyon Master asks for

- (void)mastersChanged { [self showStatus]; }

- (void)showPanel:(NSString *)text title:(NSString *)title question:(void (^)(void))action button:(NSString *)button
{
    // An alert without a modal loop, so that lock and the like still work.
    NSAlert *alert = [NSAlert new];
    alert.messageText = title;
    alert.informativeText = text;
    [alert addButtonWithTitle:action ? button : @"OK"];
    if (action) [alert addButtonWithTitle:@"Cancel"];
    [alert layout];
    NSWindow *window = alert.window;
    window.level = NSModalPanelWindowLevel;
    void (^done)(NSButton *) = ^(NSButton *clicked) {
        [window orderOut:nil];
        [self->_panels removeObject:alert];
        if (action && clicked == alert.buttons[0]) action();
    };
    for (NSButton *each in alert.buttons) {
        each.target = self;
        each.action = @selector(panelClicked:);
        each.cell.representedObject = done;
    }
    [_panels addObject:alert];
    [window center];
    [NSApp activateIgnoringOtherApps:YES];
    [window makeKeyAndOrderFront:nil];
}

- (void)panelClicked:(NSButton *)button
{
    void (^done)(NSButton *) = button.cell.representedObject;
    done(button);
}

- (void)showMessage:(NSString *)text title:(NSString *)title
{
    if (VMTestMode) fprintf(stderr, "MESSAGE %s|%s\n", title.UTF8String, text.UTF8String);
    [self showPanel:text title:title question:nil button:nil];
}

- (void)power:(char)command
{
    if (VMTestMode) { fprintf(stderr, "POWER %c\n", command); return; }
    if (!AskHelper(command)) NSLog(@"the helper for restart and shutdown does not answer");
}

- (void)restartMac { [self power:'R']; }
- (void)shutDownMac { [self power:'S']; }

- (void)shutDownMacIfUserAgrees
{
    [self showPanel:@"Your teacher wants to shut down this Mac. Save your work first."
              title:@"Shut down now?" question:^{ [self shutDownMac]; } button:@"Shut Down"];
}

- (void)shutDownMacAfter:(int)seconds
{
    [self showPanel:[NSString stringWithFormat:@"This Mac will shut down in %d seconds. Save your work now.", seconds]
              title:@"Shutting down soon" question:nil button:nil];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)seconds * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{ [self shutDownMac]; });
}

// -- lock

static CGEventRef BlockInput(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *context)
{
    AppDelegate *app = (__bridge AppDelegate *)context;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (app->_tap) CGEventTapEnable(app->_tap, true);
        return event;
    }
    return CGEventGetIntegerValueField(event, kCGEventSourceUserData) == VMEventMark ? event : NULL;
}

- (void)lock:(VMLock)kind
{
    if (VMTestMode) fprintf(stderr, "LOCK %d\n", kind);
    if (kind == _lock) { _server.activeLock = kind; return; }
    [self removeLock];
    _lock = kind;
    if (kind != VMLockNone) {
        _lastMaster = [NSDate date];
        if (!VMTestMode) {
            _tap = CGEventTapCreate(kCGHIDEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault,
                                    kCGEventMaskForAllEvents, BlockInput, (__bridge void *)self);
            if (_tap) {
                _tapSource = CFMachPortCreateRunLoopSource(NULL, _tap, 0);
                CFRunLoopAddSource(CFRunLoopGetMain(), _tapSource, kCFRunLoopCommonModes);
            }
        }
        // "Lock input devices" leaves the desktop visible; without the event
        // tap an almost clear window has to catch the input.
        if (kind == VMLockScreen || !_tap) [self coverScreens];
    }
    _server.activeLock = kind;
}

- (void)removeLock
{
    if (_tap) {
        CGEventTapEnable(_tap, false);
        CFRunLoopRemoveSource(CFRunLoopGetMain(), _tapSource, kCFRunLoopCommonModes);
        CFMachPortInvalidate(_tap);
        CFRelease(_tapSource);
        CFRelease(_tap);
        _tap = NULL;
        _tapSource = NULL;
    }
    if (_lockWindows) {
        for (NSWindow *window in _lockWindows) [window orderOut:nil];
        _lockWindows = nil;
        NSApp.presentationOptions = NSApplicationPresentationDefault;
        [NSApp hide:nil];
        [NSApp unhideWithoutActivation];
    }
}

- (void)coverScreens
{
    NSArray *old = _lockWindows;
    NSMutableArray *windows = [NSMutableArray array];
    BOOL black = _lock == VMLockScreen;
    for (NSScreen *screen in NSScreen.screens) {
        LockWindow *window = [[LockWindow alloc] initWithContentRect:screen.frame
            styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        window.releasedWhenClosed = NO;
        window.level = CGShieldingWindowLevel();
        window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
            NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorIgnoresCycle |
            NSWindowCollectionBehaviorFullScreenAuxiliary;
        window.opaque = black;
        window.backgroundColor = black ? NSColor.blackColor : [NSColor colorWithWhite:0 alpha:0.01];
        window.ignoresMouseEvents = NO;
        if (black) {
            NSTextField *label = [NSTextField labelWithString:@"This Mac is locked by the teacher"];
            label.font = [NSFont systemFontOfSize:32];
            label.textColor = NSColor.lightGrayColor;
            [label sizeToFit];
            label.frameOrigin = NSMakePoint((screen.frame.size.width - label.frame.size.width) / 2,
                                            screen.frame.size.height / 2);
            [window.contentView addSubview:label];
        }
        [window setFrame:screen.frame display:YES];
        [windows addObject:window];
    }
    _lockWindows = windows;
    [self keepLocked];
    for (NSWindow *window in old) [window orderOut:nil];
}

- (void)keepLocked
{
    if (!_lockWindows) return;
    [NSApp activateIgnoringOtherApps:YES];
    NSApp.presentationOptions = NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar |
        NSApplicationPresentationDisableAppleMenu | NSApplicationPresentationDisableProcessSwitching |
        NSApplicationPresentationDisableForceQuit | NSApplicationPresentationDisableSessionTermination |
        NSApplicationPresentationDisableHideApplication;
    for (NSWindow *window in _lockWindows) [window orderFrontRegardless];
    [_lockWindows.firstObject makeKeyWindow];
}

- (void)screensChanged:(NSNotification *)notification
{
    if (_lockWindows) [self coverScreens];
}

@end

int main(int argc, const char *argv[])
{
    @autoreleasepool {
        NSArray<NSString *> *arguments = NSProcessInfo.processInfo.arguments;
        if ([arguments containsObject:@"--helper"]) return RunHelper();

        if ([arguments containsObject:@"--may-record"]) {
            VMDesktopFindFunctions();
            return VMMayRecordScreen() ? 0 : 1;
        }
        NSApplication *app = NSApplication.sharedApplication;

        AppDelegate *delegate = [AppDelegate new];
        delegate.port = 11100;
        delegate.settingsPath = SettingsPath;
        delegate.background = [arguments containsObject:@"--background"];
        // for the automated tests: --test <port> <settings file> [key to choose]
        NSUInteger test = [arguments indexOfObject:@"--test"];
        if (test != NSNotFound && test + 2 < arguments.count) {
            VMTestMode = YES;
            delegate.port = (uint16_t)arguments[test + 1].intValue;
            delegate.settingsPath = arguments[test + 2];
            VMTestSmallMarker = [arguments[test + 2] stringByAppendingString:@".small"];
            if (test + 3 < arguments.count) delegate.testKey = arguments[test + 3];
        }
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
