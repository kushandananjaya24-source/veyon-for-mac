// SPDX-License-Identifier: GPL-2.0-or-later
#import "Server.h"
#import "Desktop.h"
#import "Protocol.h"
#import <arpa/inet.h>
#import <netdb.h>
#import <netinet/tcp.h>
#import <sys/socket.h>
#import <zlib.h>

static const uint32_t MaxAuthMessage = 64 * 1024;
static const uint32_t MaxFeatureMessage = 32 * 1024 * 1024;
static const int MaxSessions = 16, MaxFailures = 5;
static const double BlockSeconds = 60;
static const uint8_t SecurityTypeVeyon = 40, FeatureMessage = 41;
static const int AuthKeyFile = 3;
static const int Version48 = 8;  // VeyonCore::ApplicationVersion::Version_4_8
enum { EncodingRaw = 0, EncodingZRLE = 16, EncodingCursor = -239, EncodingDesktopSize = -223 };
enum { Tile = 64 };

#define FEATURE(name, text) \
    static NSUUID *name(void) { static NSUUID *u; static dispatch_once_t o; \
        dispatch_once(&o, ^{ u = [[NSUUID alloc] initWithUUIDString:@text]; }); return u; }
FEATURE(Monitoring, "edad8259-b4ef-4ca5-90e6-f238d0fda694")
FEATURE(AppVersion, "58f5d5d5-9929-48f4-a995-f221c150ae26")
FEATURE(ActiveFeatures, "a0a96fba-425d-414a-aaf4-352b76d7c4f3")
FEATURE(UserInfo, "79a5e74d-50bd-4aab-8012-0e70dc08cc72")
FEATURE(SessionInfo, "699ed9dd-f58b-477b-a0af-df8105571b3c")
FEATURE(Screens, "d5bbc486-7bc5-4c36-a9a8-1566c8b0091a")
FEATURE(ScreenLock, "ccb535a2-1d24-4cc1-a709-8b47d2b2ac79")
FEATURE(InputLock, "e4a77879-e544-4fec-bc18-e534f33b934c")
FEATURE(TextMessage, "e75ae9c8-ac17-4d00-8f0d-019348346208")
FEATURE(Reboot, "4f7d98f0-395a-4fff-b968-e49b8d0f748c")
FEATURE(PowerDown, "6f5a27a0-0e2f-496e-afcc-7aae62eede10")
FEATURE(PowerDownNow, "a88039f2-6716-40d8-b4e1-9f5cd48e91ed")
FEATURE(PowerDownUpdates, "09bcb3a1-fc11-4d03-8cf1-efd26be8655b")
FEATURE(PowerDownConfirmed, "ea2406be-d5c7-42b8-9f04-53469d3cc34c")
FEATURE(PowerDownDelayed, "352de795-7fc4-4850-bc57-525bcb7033f5")

static double Now(void) { return NSProcessInfo.processInfo.systemUptime; }

static uint32_t Get32(const uint8_t *p)
{
    return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}

static uint16_t Get16(const uint8_t *p) { return (uint16_t)(p[0] << 8 | p[1]); }

static void Put16(NSMutableData *out, int value)
{
    uint8_t b[2] = {(uint8_t)(value >> 8), (uint8_t)value};
    [out appendBytes:b length:2];
}

static void Put32(NSMutableData *out, uint32_t value)
{
    uint8_t b[4] = {(uint8_t)(value >> 24), (uint8_t)(value >> 16), (uint8_t)(value >> 8), (uint8_t)value};
    [out appendBytes:b length:4];
}

/// Veyon Master may send messages as HTML.
static NSString *PlainText(id value, NSUInteger limit)
{
    NSString *text = [value isKindOfClass:NSString.class] ? value : @"";
    if ([text containsString:@"<"] && [text containsString:@">"]) {
        NSArray *rules = @[
            @[@"(?is)<(style|script|head|title)\\b.*?</\\1\\s*>", @""],
            @[@"(?i)<(br|/p|/div|/li|/tr)\\b[^>]*>", @"\n"],
            @[@"(?s)<[^>]*>", @""],
            @[@"&nbsp;", @" "], @[@"&lt;", @"<"], @[@"&gt;", @">"],
            @[@"&quot;", @"\""], @[@"&#39;", @"'"], @[@"&amp;", @"&"],
            @[@"\n{3,}", @"\n\n"],
        ];
        for (NSArray *rule in rules) {
            text = [text stringByReplacingOccurrencesOfString:rule[0] withString:rule[1]
                options:NSRegularExpressionSearch range:NSMakeRange(0, text.length)];
        }
    }
    text = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return text.length > limit ? [text substringToIndex:limit] : text;
}

@class VMSession;

@interface VMServer ()
@property (weak) id<VMServerDelegate> delegate;
@property double started;
@property (copy) NSString *lastProblem;
- (void)sessionEnded:(VMSession *)session;
- (void)sessionReady:(VMSession *)session;
- (void)noteFailure:(NSString *)address reason:(NSString *)reason;
- (void)noteSuccess:(NSString *)address;
- (BOOL)isAllowed:(NSString *)address;
- (void)problem:(NSString *)text;
@end

// ---- One connection from a Veyon Master ------------------------------------

@interface VMSession : NSObject
@property NSString *address;
@property BOOL running;
@end

@implementation VMSession {
    __weak VMServer *_server;
    int _socket;
    BOOL _closed, _usedInput;
    NSLock *_writeLock;
    NSCondition *_condition;

    // protected by _condition
    BOOL _requested, _full, _wantsZRLE, _wantsCursor, _wantsDesktopSize;
    double _interval;
    uint8_t _format[13];  // as sent by the master: bits, depth, big endian, colour, 3 x max, 3 x shift

    // used by the sending thread only
    VMFrame *_previous;
    int _width, _height;
    z_stream _zlib;
    BOOL _zlibReady;
}

- (instancetype)initWithSocket:(int)fd address:(NSString *)address server:(VMServer *)server
{
    if ((self = [super init])) {
        _socket = fd;
        _server = server;
        _address = address;
        _writeLock = [NSLock new];
        _condition = [NSCondition new];
        static const uint8_t format[13] = {32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0};
        memcpy(_format, format, sizeof(format));
    }
    return self;
}

- (void)dealloc
{
    if (_zlibReady) deflateEnd(&_zlib);
    close(_socket);
}

- (void)close
{
    [_condition lock];
    _closed = YES;
    self.running = NO;
    [_condition broadcast];
    [_condition unlock];
    shutdown(_socket, SHUT_RDWR);
}

- (NSData *)receive:(size_t)count
{
    NSMutableData *data = [NSMutableData dataWithLength:count];
    size_t done = 0;
    while (data && done < count) {
        ssize_t n = recv(_socket, (uint8_t *)data.mutableBytes + done, count - done, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return nil;
        done += (size_t)n;
    }
    return data;
}

- (VMReader *)receiveMessage:(uint32_t)limit
{
    NSData *head = [self receive:4];
    if (!head || Get32(head.bytes) > limit) return nil;
    NSData *body = [self receive:Get32(head.bytes)];
    return body ? [[VMReader alloc] initWithData:body] : nil;
}

- (BOOL)send:(NSData *)data
{
    [_writeLock lock];
    const uint8_t *p = data.bytes;
    size_t left = data.length;
    while (left > 0) {
        ssize_t n = send(_socket, p, left, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        p += n;
        left -= (size_t)n;
    }
    [_writeLock unlock];
    if (left > 0) [self close];
    return left == 0;
}

- (BOOL)sendBytes:(const void *)bytes length:(size_t)length
{
    return [self send:[NSData dataWithBytes:bytes length:length]];
}

- (void)setTimeout:(int)seconds
{
    struct timeval time = {seconds, 0};
    setsockopt(_socket, SOL_SOCKET, SO_RCVTIMEO, &time, sizeof(time));
}

- (void)run
{
    @autoreleasepool {
        VMServer *server = _server;
        int yes = 1;
        struct timeval time = {30, 0};
        setsockopt(_socket, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
        setsockopt(_socket, SOL_SOCKET, SO_KEEPALIVE, &yes, sizeof(yes));
        setsockopt(_socket, SOL_SOCKET, SO_SNDTIMEO, &time, sizeof(time));
        setsockopt(_socket, IPPROTO_TCP, TCP_NODELAY, &yes, sizeof(yes));
        [self setTimeout:30];

        if ([server isAllowed:_address] && [self authenticate] && [self initialise]) {
            [self setTimeout:0];
            self.running = YES;
            [server sessionReady:self];
            [NSThread detachNewThreadSelector:@selector(sendScreen) toTarget:self withObject:nil];
            for (NSUUID *info in @[ActiveFeatures(), UserInfo(), SessionInfo(), Screens()]) [self sendInfo:info];
            BOOL good = YES;
            while (good) @autoreleasepool { good = [self handleMessage]; }
            // do not leave a key or button pressed if the connection is lost
            if (_usedInput) VMReleaseInput();
        }
        [self close];
        [server sessionEnded:self];
    }
}

- (BOOL)authenticate
{
    VMServer *server = _server;
    NSDictionary *settings = server.settings;

    if (![self sendBytes:"RFB 003.008\n" length:12]) return NO;
    NSData *version = [self receive:12];
    if (!version || (memcmp(version.bytes, "RFB 003.008\n", 12) && memcmp(version.bytes, "RFB 003.007\n", 12))) return NO;
    uint8_t types[2] = {1, SecurityTypeVeyon};
    if (![self sendBytes:types length:2]) return NO;
    NSData *chosen = [self receive:1];
    if (!chosen || *(const uint8_t *)chosen.bytes != SecurityTypeVeyon) return NO;

    if (![self send:VMPackMessage(@[@1, @(AuthKeyFile)])]) return NO;
    VMReader *reply = [self receiveMessage:MaxAuthMessage];
    if (!reply) return NO;
    id method = [reply read];
    if (![method isKindOfClass:NSNumber.class] || [method intValue] != AuthKeyFile) {
        [server noteFailure:_address reason:
            @"Veyon Master does not use key file authentication. Change this in Veyon Configurator."];
        return NO;
    }
    if (![self send:VMPackMessage(@[])]) return NO;  // acknowledge

    NSMutableData *challenge = [NSMutableData dataWithLength:128];
    if (SecRandomCopyBytes(kSecRandomDefault, 128, challenge.mutableBytes) != errSecSuccess) return NO;
    if (![self send:VMPackMessage(@[challenge])]) return NO;
    [self setTimeout:15];
    double asked = Now();
    reply = [self receiveMessage:MaxAuthMessage];
    [self setTimeout:30];
    if (!reply) {
        // Without a private key, Veyon Master stays silent until the time is up.
        if (Now() - asked > 14) [server problem:[NSString stringWithFormat:@"%@ did not send a key. In Veyon Configurator on that PC, "
            @"the authentication method must be \"Key file authentication\".", _address]];
        return NO;
    }
    id name = [reply read], signature = [reply read];
    NSString *problem = nil;
    if (![name isKindOfClass:NSString.class] || ![signature isKindOfClass:NSData.class]) {
        problem = @"Veyon Master sent an invalid answer.";
    } else {
        // The name does not matter: only the right private key can make this signature.
        SecKeyRef key = VMCopyPublicKey(settings[@"publicKey"], NULL);
        if (!key || !VMVerifySignature(key, challenge, signature)) {
            problem = [NSString stringWithFormat:@"Veyon Master uses another key%@. "
                @"Choose the public key with that name from the Veyon Master PC.",
                VMKeyNameIsValid(name) ? [NSString stringWithFormat:@", named \"%@\"", name] : @""];
        }
        if (key) CFRelease(key);
    }
    if (problem) {
        [server noteFailure:_address reason:problem];
        return NO;
    }
    [server noteSuccess:_address];
    return [self sendBytes:"\0\0\0\0" length:4];
}

- (BOOL)initialise
{
    if (![self receive:1]) return NO;  // ClientInit
    VMFrame *frame = VMCaptureScreen(NO);
    CGRect bounds = CGDisplayBounds(CGMainDisplayID());
    _width = frame ? frame.width : MAX(1, (int)bounds.size.width);
    _height = frame ? frame.height : MAX(1, (int)bounds.size.height);

    NSMutableData *init = [NSMutableData data];
    Put16(init, _width);
    Put16(init, _height);
    [init appendBytes:_format length:13];
    [init appendBytes:"\0\0\0" length:3];
    Put32(init, 3);
    [init appendBytes:"Mac" length:3];
    return [self send:init];
}

// -- messages from Veyon Master

- (BOOL)handleMessage
{
    NSData *data = [self receive:1];
    if (!data) return NO;

    switch (*(const uint8_t *)data.bytes) {
    case 0: {  // SetPixelFormat
        if (!(data = [self receive:19])) return NO;
        const uint8_t *format = (const uint8_t *)data.bytes + 3;
        if ((format[0] != 8 && format[0] != 16 && format[0] != 32) || !format[3] ||
            format[10] > 31 || format[11] > 31 || format[12] > 31) return NO;
        [_condition lock];
        memcpy(_format, format, 13);
        _full = YES;
        [_condition unlock];
        return YES;
    }
    case 2: {  // SetEncodings
        if (!(data = [self receive:3])) return NO;
        int count = Get16((const uint8_t *)data.bytes + 1);
        if (!(data = [self receive:(size_t)count * 4])) return NO;
        [_condition lock];
        _wantsZRLE = _wantsCursor = _wantsDesktopSize = NO;
        for (int i = 0; i < count; i++) {
            int32_t encoding = (int32_t)Get32((const uint8_t *)data.bytes + i * 4);
            if (encoding == EncodingZRLE) _wantsZRLE = YES;
            if (encoding == EncodingCursor) _wantsCursor = YES;
            if (encoding == EncodingDesktopSize) _wantsDesktopSize = YES;
        }
        [_condition unlock];
        return YES;
    }
    case 3: {  // FramebufferUpdateRequest
        if (!(data = [self receive:9])) return NO;
        [_condition lock];
        _requested = YES;
        if (*(const uint8_t *)data.bytes == 0) _full = YES;
        [_condition signal];
        [_condition unlock];
        return YES;
    }
    case 4: {  // KeyEvent
        if (!(data = [self receive:7])) return NO;
        const uint8_t *p = data.bytes;
        VMSendKey(Get32(p + 3), p[0] != 0);
        _usedInput = YES;
        return YES;
    }
    case 5: {  // PointerEvent
        if (!(data = [self receive:5])) return NO;
        const uint8_t *p = data.bytes;
        VMSendPointer(p[0], Get16(p + 1), Get16(p + 3));
        _usedInput = YES;
        return YES;
    }
    case 6: {  // ClientCutText
        if (!(data = [self receive:7])) return NO;
        uint32_t length = Get32((const uint8_t *)data.bytes + 3);
        if (length > MaxFeatureMessage || !(data = [self receive:length])) return NO;
        NSString *text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (VMTestMode) return;
            [NSPasteboard.generalPasteboard clearContents];
            [NSPasteboard.generalPasteboard setString:text forType:NSPasteboardTypeString];
        });
        return YES;
    }
    case 250:  // Xvp
        return [self receive:3] != nil;
    case FeatureMessage: {
        VMReader *reader = [self receiveMessage:MaxFeatureMessage];
        id feature = [reader read], command = [reader read], arguments = [reader read];
        if (![feature isKindOfClass:NSUUID.class] || ![command isKindOfClass:NSNumber.class] ||
            ![arguments isKindOfClass:NSDictionary.class]) return NO;
        [self handleFeature:feature command:[command intValue] arguments:arguments];
        return YES;
    }
    default:
        return NO;
    }
}

- (void)sendFeature:(NSUUID *)feature arguments:(NSDictionary *)arguments
{
    NSMutableData *data = [NSMutableData dataWithBytes:&FeatureMessage length:1];
    [data appendData:VMPackMessage(@[feature, @0, arguments])];
    [self send:data];
}

- (void)sendInfo:(NSUUID *)feature
{
    VMServer *server = _server;
    NSDictionary *arguments;
    if ([feature isEqual:AppVersion()]) {
        arguments = @{@"5": @(Version48)};
    } else if ([feature isEqual:ActiveFeatures()]) {
        VMStringList *list = [VMStringList new];
        VMLock lock = server.activeLock;
        NSUUID *active = lock == VMLockScreen ? ScreenLock() : InputLock();
        list.items = lock == VMLockNone ? @[] :
            @[[NSString stringWithFormat:@"{%@}", active.UUIDString.lowercaseString]];
        arguments = @{@"0": list};
    } else if ([feature isEqual:UserInfo()]) {
        arguments = @{@"0": NSUserName(), @"1": NSFullUserName()};
    } else if ([feature isEqual:SessionInfo()]) {
        // not NSProcessInfo.hostName, which can wait for the name server for a long time
        char name[256] = "";
        gethostname(name, sizeof(name) - 1);
        arguments = @{@"2": @0, @"6": @((int)(Now() - server.started)),
                      @"7": @(name) ?: @"", @"8": @"", @"9": @"", @"10": @""};
    } else {
        VMRect *rect = [VMRect new];
        rect.width = _width;
        rect.height = _height;
        arguments = @{@"3": @[@{@"name": @"Mac", @"geometry": rect}]};
    }
    [self sendFeature:feature arguments:arguments];
}

- (void)handleFeature:(NSUUID *)feature command:(int)command arguments:(NSDictionary *)arguments
{
    int (^number)(NSString *, int) = ^(NSString *key, int fallback) {
        id value = arguments[key];
        return [value isKindOfClass:NSNumber.class] ? [value intValue] : fallback;
    };
    if ([feature isEqual:Monitoring()]) {
        if (command == 0) {  // ping
            [self sendFeature:feature arguments:arguments];
        } else if (command == 1) {
            [_condition lock];
            _interval = MAX(0, MIN(number(@"4", 0), 60000)) / 1000.0;
            [_condition signal];
            [_condition unlock];
        }
        return;
    }
    if ([@[AppVersion(), ActiveFeatures(), UserInfo(), SessionInfo(), Screens()] containsObject:feature]) {
        [self sendInfo:feature];
        return;
    }

    id<VMServerDelegate> delegate = _server.delegate;
    void (^action)(void) = nil;
    if ([feature isEqual:ScreenLock()] || [feature isEqual:InputLock()]) {
        VMLock kind = command != 0 ? VMLockNone : [feature isEqual:ScreenLock()] ? VMLockScreen : VMLockInput;
        action = ^{ [delegate lock:kind]; };
    } else if ([feature isEqual:TextMessage()]) {
        NSString *text = PlainText(arguments[@"0"], 10000), *title = PlainText(arguments[@"2"], 100);
        action = ^{ [delegate showMessage:text title:title.length ? title : @"Message from teacher"]; };
    } else if ([feature isEqual:Reboot()]) {
        action = ^{ [delegate restartMac]; };
    } else if ([@[PowerDown(), PowerDownNow(), PowerDownUpdates()] containsObject:feature]) {
        action = ^{ [delegate shutDownMac]; };
    } else if ([feature isEqual:PowerDownConfirmed()]) {
        action = ^{ [delegate shutDownMacIfUserAgrees]; };
    } else if ([feature isEqual:PowerDownDelayed()]) {
        int seconds = MAX(0, MIN(number(@"0", 60), 86400));
        action = ^{ [delegate shutDownMacAfter:seconds]; };
    }
    if (action) dispatch_async(dispatch_get_main_queue(), action);
}

// -- the picture

- (void)sendScreen
{
    double last = 0;
    while (YES) @autoreleasepool {
        [_condition lock];
        while (!_closed && !_requested) [_condition wait];
        double wait = _full ? 0 : last + _interval - Now();
        if (!_closed && wait > 0) {
            // woken early if the master changes the interval
            [_condition waitUntilDate:[NSDate dateWithTimeIntervalSinceNow:wait]];
            [_condition unlock];
            continue;
        }
        BOOL closed = _closed, full = _full, zrle = _wantsZRLE, resizable = _wantsDesktopSize;
        BOOL pointer = !_wantsCursor;  // the master shows no pointer of its own
        uint8_t format[13];
        memcpy(format, _format, 13);
        _full = NO;
        _requested = NO;  // a request that arrives from now on counts for the next update
        [_condition unlock];
        if (closed) return;

        VMFrame *frame = VMCaptureScreen(pointer);
        NSData *update = nil;
        if (frame && (frame.width != _width || frame.height != _height)) {
            if (!resizable) { [self close]; return; }
            _width = frame.width;
            _height = frame.height;
            _previous = nil;
            NSMutableData *resize = [NSMutableData dataWithBytes:"\0\0\0\1\0\0\0\0" length:8];
            Put16(resize, _width);
            Put16(resize, _height);
            Put32(resize, (uint32_t)EncodingDesktopSize);
            update = resize;
        } else if (frame) {
            update = [self updateWithFrame:frame full:full || !_previous zrle:zrle format:format];
        }
        if (!update) {
            // nothing new: look again soon
            [_condition lock];
            _requested = YES;
            if (full) _full = YES;
            [_condition unlock];
            usleep(100 * 1000);
            continue;
        }
        if (![self send:update]) return;
        last = Now();
    }
}

- (NSData *)updateWithFrame:(VMFrame *)frame full:(BOOL)full zrle:(BOOL)zrle format:(const uint8_t *)format
{
    if (frame == _previous && !full) return nil;
    const int width = frame.width, height = frame.height;
    const uint32_t *pixels = frame.pixels, *old = _previous.pixels;
    NSMutableData *out = [NSMutableData dataWithBytes:"\0\0\0\0" length:4];
    int count = 0;

    // ZRLE sends 3 bytes per pixel, if the colours are in the lower 3 bytes
    uint32_t used = (uint32_t)Get16(format + 4) << format[10] | (uint32_t)Get16(format + 6) << format[11] |
                    (uint32_t)Get16(format + 8) << format[12];
    zrle = zrle && format[0] == 32 && !format[2] && !(used & 0xff000000);

    for (int y = 0; y < height; y += Tile) {
        int h = MIN(Tile, height - y), start = -1;
        for (int x = 0; x < width + Tile; x += Tile) {
            BOOL changed = NO;
            if (x < width) {
                size_t bytes = (size_t)MIN(Tile, width - x) * 4;
                changed = full;
                for (int row = y; !changed && row < y + h; row++) {
                    size_t at = (size_t)row * width + x;
                    changed = memcmp(pixels + at, old + at, bytes) != 0;
                }
            }
            if (changed && start < 0) start = x;
            if (!changed && start >= 0) {
                int w = MIN(x, width) - start;
                Put16(out, start);
                Put16(out, y);
                Put16(out, w);
                Put16(out, h);
                Put32(out, zrle ? EncodingZRLE : EncodingRaw);
                if (zrle) [self appendZRLE:out frame:frame x:start y:y w:w h:h format:format];
                else [self appendRaw:out frame:frame x:start y:y w:w h:h format:format];
                count++;
                start = -1;
            }
        }
    }
    _previous = frame;
    if (count == 0) return nil;
    uint8_t *head = out.mutableBytes;
    head[2] = (uint8_t)(count >> 8);
    head[3] = (uint8_t)count;
    return out;
}

static inline uint32_t Convert(uint32_t pixel, const uint8_t *format)
{
    uint32_t r = pixel >> 16 & 255, g = pixel >> 8 & 255, b = pixel & 255;
    return r * Get16(format + 4) / 255 << format[10] | g * Get16(format + 6) / 255 << format[11] |
           b * Get16(format + 8) / 255 << format[12];
}

- (void)appendRaw:(NSMutableData *)out frame:(VMFrame *)frame x:(int)x y:(int)y w:(int)w h:(int)h
           format:(const uint8_t *)format
{
    int bytes = format[0] / 8;
    NSUInteger start = out.length;
    [out increaseLengthBy:(NSUInteger)w * h * bytes];
    uint8_t *p = (uint8_t *)out.mutableBytes + start;
    for (int row = y; row < y + h; row++) {
        const uint32_t *source = frame.pixels + (size_t)row * frame.width + x;
        for (int i = 0; i < w; i++) {
            uint32_t value = Convert(source[i], format);
            for (int b = 0; b < bytes; b++) *p++ = (uint8_t)(value >> 8 * (format[2] ? bytes - 1 - b : b));
        }
    }
}

- (void)appendZRLE:(NSMutableData *)out frame:(VMFrame *)frame x:(int)x y:(int)y w:(int)w h:(int)h
            format:(const uint8_t *)format
{
    // tiles of one colour, or else plain pixels; zlib does the rest
    NSMutableData *plain = [NSMutableData dataWithLength:(NSUInteger)w * h * 3 + (NSUInteger)(w / Tile + 1) * (h / Tile + 1)];
    uint8_t *begin = plain.mutableBytes, *p = begin;
    for (int ty = y; ty < y + h; ty += Tile) {
        for (int tx = x; tx < x + w; tx += Tile) {
            int tw = MIN(Tile, x + w - tx), th = MIN(Tile, y + h - ty);
            uint32_t first = frame.pixels[(size_t)ty * frame.width + tx];
            BOOL solid = YES;
            for (int row = ty; solid && row < ty + th; row++) {
                const uint32_t *source = frame.pixels + (size_t)row * frame.width + tx;
                for (int i = 0; i < tw; i++) if (source[i] != first) { solid = NO; break; }
            }
            *p++ = solid ? 1 : 0;
            for (int row = ty; row < (solid ? ty + 1 : ty + th); row++) {
                const uint32_t *source = frame.pixels + (size_t)row * frame.width + tx;
                for (int i = 0; i < (solid ? 1 : tw); i++) {
                    uint32_t value = Convert(source[i], format);
                    *p++ = (uint8_t)value;
                    *p++ = (uint8_t)(value >> 8);
                    *p++ = (uint8_t)(value >> 16);
                }
            }
        }
    }

    if (!_zlibReady) _zlibReady = deflateInit(&_zlib, 3) == Z_OK;
    NSUInteger lengthAt = out.length;
    [out increaseLengthBy:4];
    _zlib.next_in = begin;
    _zlib.avail_in = (uInt)(p - begin);
    uint8_t buffer[16384];
    do {
        _zlib.next_out = buffer;
        _zlib.avail_out = sizeof(buffer);
        deflate(&_zlib, Z_SYNC_FLUSH);
        [out appendBytes:buffer length:sizeof(buffer) - _zlib.avail_out];
    } while (_zlib.avail_out == 0);
    uint32_t size = CFSwapInt32HostToBig((uint32_t)(out.length - lengthAt - 4));
    memcpy((uint8_t *)out.mutableBytes + lengthAt, &size, 4);
}

@end

// ---- Server ----------------------------------------------------------------

@implementation VMServer {
    uint16_t _port;
    int _listener;
    NSMutableSet<VMSession *> *_sessions;
    NSMutableDictionary<NSString *, NSMutableArray<NSNumber *> *> *_failures;
    NSMutableDictionary<NSString *, NSNumber *> *_known;  // recognised by name, until when
}

- (instancetype)initWithPort:(uint16_t)port delegate:(id<VMServerDelegate>)delegate
{
    if ((self = [super init])) {
        _port = port;
        _listener = -1;
        _delegate = delegate;
        _started = Now();
        _sessions = [NSMutableSet set];
        _failures = [NSMutableDictionary dictionary];
        _known = [NSMutableDictionary dictionary];
    }
    return self;
}

- (BOOL)isListening { return _listener >= 0; }

- (BOOL)start
{
    if (_listener >= 0) return YES;
    int fd = socket(AF_INET, SOCK_STREAM, 0), yes = 1;
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = htons(_port)};
    address.sin_addr.s_addr = htonl(INADDR_ANY);
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    if (fd < 0 || bind(fd, (struct sockaddr *)&address, sizeof(address)) || listen(fd, 16)) {
        if (fd >= 0) close(fd);
        return NO;
    }
    _listener = fd;
    [NSThread detachNewThreadWithBlock:^{ [self acceptOn:fd]; }];
    return YES;
}

- (void)stop
{
    if (_listener >= 0) {
        int fd = _listener;
        _listener = -1;
        shutdown(fd, SHUT_RDWR);
        close(fd);
    }
    [self disconnectMasters];
}

- (void)disconnectMasters
{
    NSArray *sessions;
    @synchronized (self) { sessions = _sessions.allObjects; }
    for (VMSession *session in sessions) [session close];
    @synchronized (_failures) { [_failures removeAllObjects]; }
    self.lastProblem = nil;
}

- (void)acceptOn:(int)listener
{
    while (YES) @autoreleasepool {
        struct sockaddr_in peer;
        socklen_t length = sizeof(peer);
        int fd = accept(listener, (struct sockaddr *)&peer, &length);
        if (fd < 0) {
            if (errno == EINTR || errno == ECONNABORTED) continue;
            if (_listener != listener) return;
            sleep(1);
            continue;
        }
        char text[INET_ADDRSTRLEN];
        inet_ntop(AF_INET, &peer.sin_addr, text, sizeof(text));
        NSString *address = @(text);
        if (!self.settings[@"publicKey"] || [self isBlocked:address]) {
            close(fd);
            continue;
        }
        VMSession *session = nil;
        @synchronized (self) {
            if (_sessions.count < MaxSessions) {
                session = [[VMSession alloc] initWithSocket:fd address:address server:self];
                [_sessions addObject:session];
            }
        }
        if (session) [NSThread detachNewThreadSelector:@selector(run) toTarget:session withObject:nil];
        else close(fd);
    }
}

static BOOL NameHasAddress(NSString *name, NSString *address)
{
    struct addrinfo hints = {.ai_family = AF_INET, .ai_socktype = SOCK_STREAM}, *list = NULL;
    if (getaddrinfo(name.UTF8String, NULL, &hints, &list) != 0) return NO;
    BOOL found = NO;
    for (struct addrinfo *i = list; i && !found; i = i->ai_next) {
        char text[INET_ADDRSTRLEN];
        inet_ntop(AF_INET, &((struct sockaddr_in *)i->ai_addr)->sin_addr, text, sizeof(text));
        found = [address isEqual:@(text)];
    }
    freeaddrinfo(list);
    return found;
}

/// Names are looked up again and again, because addresses may change.
/// Runs on the thread of the session, as a lookup can take some seconds.
- (BOOL)isAllowed:(NSString *)address
{
    NSArray<NSString *> *masters = self.settings[@"masters"];
    if (!masters.count || [masters containsObject:address]) return YES;

    NSString *entry = [address stringByAppendingFormat:@" %@", [masters componentsJoinedByString:@" "]];
    @synchronized (_known) {
        if (_known[entry].doubleValue > Now()) return YES;
    }

    NSMutableSet<NSString *> *names = [NSMutableSet set];
    for (NSString *master in masters) {
        struct in_addr parsed;
        if (inet_pton(AF_INET, master.UTF8String, &parsed) == 1) continue;
        // Windows PCs answer to NAME.local, or the router knows their plain name
        [names addObject:master];
        if (![master containsString:@"."]) [names addObject:[master stringByAppendingString:@".local"]];
    }
    // All at the same time: a name that nobody answers to takes many seconds.
    __block BOOL found = NO;
    dispatch_semaphore_t answer = dispatch_semaphore_create(0);
    dispatch_time_t limit = dispatch_time(DISPATCH_TIME_NOW, 8 * (int64_t)NSEC_PER_SEC);
    for (NSString *name in names) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            if (NameHasAddress(name, address)) found = YES;
            dispatch_semaphore_signal(answer);
        });
    }
    for (NSUInteger i = 0; i < names.count && !found; i++) {
        if (dispatch_semaphore_wait(answer, limit) != 0) break;
    }
    if (found) {
        @synchronized (_known) { _known[entry] = @(Now() + 600); }
        return YES;
    }
    [self problem:[NSString stringWithFormat:
        @"%@ tried to connect, but it is not the PC entered under Advanced (%@). "
        @"If it is your Veyon Master, empty that field and save.",
        address, [masters componentsJoinedByString:@", "]]];
    return NO;
}

- (void)problem:(NSString *)text
{
    NSLog(@"%@", text);
    self.lastProblem = text;
    [self changed];
}

- (void)changed
{
    dispatch_async(dispatch_get_main_queue(), ^{ [self.delegate mastersChanged]; });
}

- (void)sessionReady:(VMSession *)session
{
    NSLog(@"%@ connected", session.address);
    self.lastProblem = nil;
    [self changed];
}

- (void)sessionEnded:(VMSession *)session
{
    @synchronized (self) { [_sessions removeObject:session]; }
    [self changed];
}

- (NSArray *)connectedMasters
{
    NSMutableSet *addresses = [NSMutableSet set];
    @synchronized (self) {
        for (VMSession *session in _sessions) if (session.running) [addresses addObject:session.address];
    }
    return [addresses.allObjects sortedArrayUsingSelector:@selector(compare:)];
}

// A few wrong logins block that computer for a minute.

- (void)noteFailure:(NSString *)address reason:(NSString *)reason
{
    @synchronized (_failures) {
        if (!_failures[address]) _failures[address] = [NSMutableArray array];
        [_failures[address] addObject:@(Now())];
    }
    [self problem:[NSString stringWithFormat:@"%@: %@", address, reason]];
}

- (void)noteSuccess:(NSString *)address
{
    @synchronized (_failures) { [_failures removeObjectForKey:address]; }
}

- (BOOL)isBlocked:(NSString *)address
{
    @synchronized (_failures) {
        double limit = Now() - BlockSeconds;
        [_failures[address] filterUsingPredicate:[NSPredicate predicateWithBlock:
            ^BOOL(NSNumber *time, NSDictionary *bindings) { return time.doubleValue > limit; }]];
        if (_failures[address].count == 0) [_failures removeObjectForKey:address];
        return _failures[address].count >= MaxFailures;
    }
}

- (void)setActiveLock:(VMLock)lock
{
    _activeLock = lock;
    NSArray *sessions;
    @synchronized (self) { sessions = _sessions.allObjects; }
    // not on the main thread: a slow network must not freeze the Mac
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        for (VMSession *session in sessions) if (session.running) [session sendInfo:ActiveFeatures()];
    });
}

@end
