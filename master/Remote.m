// SPDX-License-Identifier: GPL-2.0-or-later
//
// The other side of Veyon's protocol: what Veyon Master does. Follows
// core/src/VeyonConnection.cpp and server/src/VncProxyConnection.cpp in Veyon,
// Copyright (c) Tobias Junghans and the Veyon contributors.

#import "Remote.h"
#import "../src/Protocol.h"
#import <arpa/inet.h>
#import <fcntl.h>
#import <netdb.h>
#import <netinet/tcp.h>
#import <poll.h>
#import <sys/socket.h>
#import <zlib.h>

static const uint32_t MaxMessage = 32 * 1024 * 1024;
static const uint8_t SecurityTypeVeyon = 40, FeatureMessage = 41;
static const int AuthKeyFile = 3;
enum { EncodingRaw = 0, EncodingCopyRect = 1, EncodingZlib = 6, EncodingZRLE = 16, EncodingDesktopSize = -223 };
enum { Tile = 64, MaxSide = 16384 };

static NSString *const Monitoring = @"edad8259-b4ef-4ca5-90e6-f238d0fda694";
static NSString *const ActiveFeatures = @"a0a96fba-425d-414a-aaf4-352b76d7c4f3";
static NSString *const UserInfo = @"79a5e74d-50bd-4aab-8012-0e70dc08cc72";
static NSString *const ScreenLock = @"ccb535a2-1d24-4cc1-a709-8b47d2b2ac79";
static NSString *const InputLock = @"e4a77879-e544-4fec-bc18-e534f33b934c";
static NSString *const TextMessage = @"e75ae9c8-ac17-4d00-8f0d-019348346208";
static NSString *const Reboot = @"4f7d98f0-395a-4fff-b968-e49b8d0f748c";
static NSString *const PowerDown = @"6f5a27a0-0e2f-496e-afcc-7aae62eede10";

static uint32_t Get32(const uint8_t *p)
{
    return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}

static uint16_t Get16(const uint8_t *p) { return (uint16_t)(p[0] << 8 | p[1]); }

@interface VMRemote ()
@property VMState state;
@property (copy) NSString *problem, *user;
@property BOOL locked;
@property int updates;
@end

@implementation VMRemote {
    SecKeyRef _key;
    NSString *_keyName;
    BOOL _stopped, _started, _announced;
    int _socket;             // -1 if there is none; protected by _writeLock
    NSLock *_writeLock, *_pictureLock;
    NSMutableData *_picture;  // protected by _pictureLock, as is its size
    int _width, _height;
    int _connection;         // counts connections, so that old timers do nothing
    z_stream _zrle, _zlib;   // each encoding is one long compressed stream
}

- (instancetype)initWithAddress:(NSString *)address key:(SecKeyRef)key keyName:(NSString *)keyName
{
    if ((self = [super init])) {
        _address = address;
        _key = (SecKeyRef)CFRetain(key);
        _keyName = keyName;
        _socket = -1;
        _writeLock = [NSLock new];
        _pictureLock = [NSLock new];
        _problem = @"Connecting…";
    }
    return self;
}

- (void)dealloc { CFRelease(_key); }

- (void)start
{
    if (_started) return;
    _started = YES;
    [NSThread detachNewThreadSelector:@selector(run) toTarget:self withObject:nil];
}

- (void)stop
{
    self.changed = nil;
    _stopped = YES;
    [self disconnect];
}

- (void)disconnect
{
    [_writeLock lock];
    if (_socket >= 0) shutdown(_socket, SHUT_RDWR);
    [_writeLock unlock];
}

- (void)announce
{
    @synchronized (self) {
        if (_announced) return;  // one call for many quick changes
        _announced = YES;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        @synchronized (self) { self->_announced = NO; }
        if (self.changed) self.changed();
    });
}

- (void)setState:(VMState)state problem:(NSString *)problem
{
    self.problem = problem;
    self.state = state;
    [self announce];
}

// ---- Connecting ------------------------------------------------------------

- (void)run
{
    while (!_stopped) @autoreleasepool {
        NSString *problem = nil;
        int fd = [self connectWithProblem:&problem];
        if (fd < 0) {
            [self setState:VMStateOffline problem:problem];
        } else {
            [_writeLock lock];
            _socket = fd;
            _connection++;
            [_writeLock unlock];

            memset(&_zrle, 0, sizeof(_zrle));
            memset(&_zlib, 0, sizeof(_zlib));
            inflateInit(&_zrle);
            inflateInit(&_zlib);
            problem = nil;
            if ([self logInWithProblem:&problem]) {
                [self setState:VMStateConnected problem:nil];
                BOOL good = YES;
                while (good && !_stopped) @autoreleasepool { good = [self receive]; }
                if (!_stopped) [self setState:VMStateOffline problem:@"The connection was lost. Trying again…"];
            } else if (!_stopped) {
                [self setState:VMStateRefused problem:problem];
            }
            inflateEnd(&_zrle);
            inflateEnd(&_zlib);

            [_writeLock lock];
            close(_socket);
            _socket = -1;
            _connection++;
            [_writeLock unlock];
        }
        // Veyon blocks nobody for trying again, but slowly is enough
        for (int i = 0; i < 25 && !_stopped; i++) usleep(200 * 1000);
    }
}

- (int)connectWithProblem:(NSString **)problem
{
    NSString *host = _address, *port = @"11100";
    NSRange colon = [host rangeOfString:@":" options:NSBackwardsSearch];
    if (colon.length) {
        port = [host substringFromIndex:NSMaxRange(colon)];
        host = [host substringToIndex:colon.location];
    }
    // Windows PCs answer to NAME.local, or the router knows their plain name
    NSArray *names = [host containsString:@"."] ? @[host] : @[host, [host stringByAppendingString:@".local"]];
    BOOL found = NO;
    for (NSString *name in names) {
        struct addrinfo hints = {.ai_family = AF_INET, .ai_socktype = SOCK_STREAM}, *list = NULL;
        if (_stopped || getaddrinfo(name.UTF8String, port.UTF8String, &hints, &list) != 0) continue;
        found = YES;
        int fd = socket(AF_INET, SOCK_STREAM, 0), yes = 1, error = 0;
        socklen_t length = sizeof(error);
        struct timeval receive = {45, 0}, transmit = {15, 0};
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
        setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &yes, sizeof(yes));
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &yes, sizeof(yes));
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &receive, sizeof(receive));
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &transmit, sizeof(transmit));
        fcntl(fd, F_SETFL, O_NONBLOCK);
        connect(fd, list->ai_addr, list->ai_addrlen);
        freeaddrinfo(list);
        struct pollfd waiting = {.fd = fd, .events = POLLOUT};
        if (poll(&waiting, 1, 5000) == 1 && getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0 && error == 0) {
            fcntl(fd, F_SETFL, 0);
            return fd;
        }
        close(fd);
        if (error == ECONNREFUSED) {
            *problem = @"The computer is on, but Veyon does not answer. Is the Veyon Service running?";
            return -1;
        }
    }
    *problem = found ? @"The computer does not answer. Is it switched on?" :
        @"No computer with this name was found. Is it switched on, and is the name right?";
    return -1;
}

- (BOOL)logInWithProblem:(NSString **)problem
{
    *problem = @"This computer does not answer like Veyon.";
    NSData *data = [self read:12];
    if (!data || memcmp(data.bytes, "RFB 003.", 8)) return NO;
    [self write:[NSData dataWithBytes:"RFB 003.008\n" length:12]];
    if (!(data = [self read:1])) return NO;
    int count = *(const uint8_t *)data.bytes;
    if (count == 0 || !(data = [self read:(size_t)count])) return NO;
    if (!memchr(data.bytes, SecurityTypeVeyon, (size_t)count)) return NO;
    [self write:[NSData dataWithBytes:&SecurityTypeVeyon length:1]];

    VMReader *reader = [self readMessage];
    id types = [reader read];
    BOOL hasKeyFile = NO;
    for (int i = 0; [types isKindOfClass:NSNumber.class] && i < MIN([types intValue], 32); i++) {
        id type = [reader read];
        if ([type isKindOfClass:NSNumber.class] && [type intValue] == AuthKeyFile) hasKeyFile = YES;
    }
    if (!hasKeyFile) {
        if (reader) *problem = @"This computer does not use key files. In Veyon Configurator, set its "
                               @"authentication method to “Key file authentication”.";
        return NO;
    }
    [self write:VMPackMessage(@[@(AuthKeyFile), NSUserName()])];
    if (![self readMessage]) return NO;  // acknowledged
    NSData *challenge = [[self readMessage] read];
    if (![challenge isKindOfClass:NSData.class] || challenge.length != 128) return NO;
    NSData *signature = CFBridgingRelease(SecKeyCreateSignature(_key,
        kSecKeyAlgorithmRSASignatureMessagePKCS1v15SHA512, (__bridge CFDataRef)challenge, NULL));
    if (!signature) { *problem = @"The private key does not work."; return NO; }
    [self write:VMPackMessage(@[_keyName, signature])];

    *problem = [NSString stringWithFormat:@"This computer did not accept the key “%@”. "
                @"Does it have the public key with exactly this name?", _keyName];
    if (!(data = [self read:4]) || Get32(data.bytes) != 0) return NO;

    *problem = @"This computer closed the connection.";
    [self write:[NSData dataWithBytes:"\1" length:1]];  // shared
    if (!(data = [self read:24])) return NO;
    const uint8_t *p = data.bytes;
    int width = Get16(p), height = Get16(p + 2);
    uint32_t name = Get32(p + 20);
    if (name > 4096 || (name && ![self read:name])) return NO;
    if (width == 0 || height == 0) {
        // Veyon's way to say that its access rules do not allow it. The reason follows.
        *problem = @"The access rules of this computer do not allow you to connect.";
        if ((data = [self read:1]) && *(const uint8_t *)data.bytes == FeatureMessage) {
            reader = [self readMessage];
            [reader read];
            [reader read];
            id arguments = [reader read];
            id reason = [arguments isKindOfClass:NSDictionary.class] ? arguments[@"0"] : nil;
            if ([reason isKindOfClass:NSString.class] && [reason length]) *problem = reason;
        }
        return NO;
    }
    if (![self resizeTo:width height:height]) return NO;

    static const uint8_t format[20] = {0, 0, 0, 0, 32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0};
    [self write:[NSData dataWithBytes:format length:sizeof(format)]];
    // Veyon for Windows has zlib but not ZRLE, VeyonMac has ZRLE. Without a common one,
    // the picture comes uncompressed and needs about ten times as much data.
    static const uint8_t encodings[] = {2, 0, 0, 5, 0, 0, 0, EncodingZRLE, 0, 0, 0, EncodingZlib,
                                        0, 0, 0, EncodingCopyRect, 0, 0, 0, EncodingRaw, 0xff, 0xff, 0xff, 0x21};
    [self write:[NSData dataWithBytes:encodings length:sizeof(encodings)]];
    [self requestPicture:NO];
    [self sendFeature:UserInfo command:0 arguments:@{}];
    [self sendFeature:ActiveFeatures command:0 arguments:@{}];
    [self keepAlive];
    return YES;
}

/// A sign of life every 15 seconds. The answer also shows that the other side lives.
- (void)keepAlive
{
    int connection = _connection;
    __weak VMRemote *weak = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 15 * (int64_t)NSEC_PER_SEC),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        VMRemote *remote = weak;
        if (!remote || remote->_stopped || remote->_connection != connection) return;
        [remote sendFeature:Monitoring command:0 arguments:@{}];
        [remote sendFeature:UserInfo command:0 arguments:@{}];
        [remote keepAlive];
    });
}

// ---- Reading and writing ---------------------------------------------------

- (BOOL)read:(size_t)count into:(uint8_t *)buffer
{
    int fd = _socket;  // only this thread changes it
    while (count > 0) {
        ssize_t n = recv(fd, buffer, count, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return NO;
        buffer += n;
        count -= (size_t)n;
    }
    return YES;
}

- (NSData *)read:(size_t)count
{
    NSMutableData *data = [NSMutableData dataWithLength:count];
    return data && [self read:count into:data.mutableBytes] ? data : nil;
}

- (VMReader *)readMessage
{
    NSData *head = [self read:4];
    if (!head || Get32(head.bytes) > MaxMessage) return nil;
    NSData *body = [self read:Get32(head.bytes)];
    return body ? [[VMReader alloc] initWithData:body] : nil;
}

- (void)write:(NSData *)data
{
    [_writeLock lock];
    const uint8_t *p = data.bytes;
    size_t left = data.length;
    while (left > 0 && _socket >= 0) {
        ssize_t n = send(_socket, p, left, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { shutdown(_socket, SHUT_RDWR); break; }
        p += n;
        left -= (size_t)n;
    }
    [_writeLock unlock];
}

- (void)sendFeature:(NSString *)feature command:(int)command arguments:(NSDictionary *)arguments
{
    NSMutableData *data = [NSMutableData dataWithBytes:&FeatureMessage length:1];
    [data appendData:VMPackMessage(@[[[NSUUID alloc] initWithUUIDString:feature], @(command), arguments])];
    [self write:data];
}

- (void)requestPicture:(BOOL)onlyChanges
{
    uint8_t request[10] = {3, onlyChanges, 0, 0, 0, 0, (uint8_t)(_width >> 8), (uint8_t)_width,
                           (uint8_t)(_height >> 8), (uint8_t)_height};
    [self write:[NSData dataWithBytes:request length:sizeof(request)]];
}

// ---- Messages from the computer --------------------------------------------

- (BOOL)receive
{
    uint8_t kind, head[8];
    if (![self read:1 into:&kind]) return NO;
    switch (kind) {
    case 0:
        return [self receivePicture];
    case 1:  // colour map, not used with 32 bits
        return [self read:5 into:head] && [self read:(size_t)Get16(head + 3) * 6] != nil;
    case 2:  // bell
        return YES;
    case 3: {  // clipboard of the other computer: not taken over
        if (![self read:7 into:head]) return NO;
        uint32_t length = Get32(head + 3);
        return length <= MaxMessage && [self read:length] != nil;
    }
    case FeatureMessage: {
        VMReader *reader = [self readMessage];
        id feature = [reader read], command = [reader read], arguments = [reader read];
        if (!feature || !command) return NO;
        if (![feature isKindOfClass:NSUUID.class] || ![arguments isKindOfClass:NSDictionary.class]) return YES;
        NSString *name = [feature UUIDString].lowercaseString;
        if ([name isEqual:UserInfo]) {
            id full = arguments[@"1"], login = arguments[@"0"];
            id text = [full isKindOfClass:NSString.class] && [full length] ? full : login;
            if ([text isKindOfClass:NSString.class] && ![text isEqual:self.user ?: @""]) {
                self.user = text;
                [self announce];
            }
        } else if ([name isEqual:ActiveFeatures] && [arguments[@"0"] isKindOfClass:NSArray.class]) {
            BOOL locked = NO;
            for (id entry in arguments[@"0"]) {
                NSString *text = [[entry description] lowercaseString];
                if ([text containsString:ScreenLock] || [text containsString:InputLock]) locked = YES;
            }
            if (locked != self.locked) { self.locked = locked; [self announce]; }
        }
        return YES;
    }
    default:
        return NO;
    }
}

- (BOOL)resizeTo:(int)width height:(int)height
{
    if (width < 1 || height < 1 || width > MaxSide || height > MaxSide) return NO;
    NSMutableData *picture = [NSMutableData dataWithLength:(NSUInteger)width * height * 4];
    if (!picture) return NO;
    [_pictureLock lock];
    _picture = picture;
    _width = width;
    _height = height;
    [_pictureLock unlock];
    return YES;
}

- (BOOL)receivePicture
{
    uint8_t head[12];
    if (![self read:3 into:head]) return NO;
    int count = Get16(head + 1);
    BOOL resized = NO;
    for (int i = 0; i < count; i++) {
        if (![self read:12 into:head]) return NO;
        int x = Get16(head), y = Get16(head + 2), w = Get16(head + 4), h = Get16(head + 6);
        int encoding = (int32_t)Get32(head + 8);
        if (encoding == EncodingDesktopSize) {
            if (![self resizeTo:w height:h]) return NO;
            resized = YES;
            continue;
        }
        if (x + w > _width || y + h > _height) return NO;
        BOOL good = NO;  // empty areas are allowed
        if (encoding == EncodingRaw) good = [self readRaw:x y:y w:w h:h];
        else if (encoding == EncodingCopyRect) good = [self readCopy:x y:y w:w h:h];
        else if (encoding == EncodingZRLE) good = [self readZRLE:x y:y w:w h:h];
        else if (encoding == EncodingZlib) good = [self readZlib:x y:y w:w h:h];
        if (!good) return NO;
    }
    self.updates++;
    [self announce];

    int connection = _connection;
    double wait = self.interval;
    if (wait <= 0) {
        [self requestPicture:!resized];
    } else {
        __weak VMRemote *weak = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            VMRemote *remote = weak;
            if (remote && !remote->_stopped && remote->_connection == connection) [remote requestPicture:!resized];
        });
    }
    return YES;
}

- (BOOL)readRaw:(int)x y:(int)y w:(int)w h:(int)h
{
    NSData *data = [self read:(size_t)w * h * 4];
    return data && [self drawRaw:data x:x y:y w:w h:h];
}

- (BOOL)readZlib:(int)x y:(int)y w:(int)w h:(int)h
{
    NSData *data = [self inflate:&_zlib expected:(NSUInteger)w * h * 4 limit:(NSUInteger)w * h * 4];
    return data.length == (NSUInteger)w * h * 4 && [self drawRaw:data x:x y:y w:w h:h];
}

- (BOOL)drawRaw:(NSData *)data x:(int)x y:(int)y w:(int)w h:(int)h
{
    [_pictureLock lock];
    uint32_t *picture = _picture.mutableBytes;
    for (int row = 0; row < h; row++)
        memcpy(picture + (size_t)(y + row) * _width + x, (const uint8_t *)data.bytes + (size_t)row * w * 4, (size_t)w * 4);
    [_pictureLock unlock];
    return YES;
}

- (BOOL)readCopy:(int)x y:(int)y w:(int)w h:(int)h
{
    uint8_t from[4];
    if (![self read:4 into:from]) return NO;
    int fx = Get16(from), fy = Get16(from + 2);
    if (fx + w > _width || fy + h > _height) return NO;
    [_pictureLock lock];
    uint32_t *picture = _picture.mutableBytes;
    for (int i = 0; i < h; i++) {
        int row = fy < y ? h - 1 - i : i;  // the two areas may overlap
        memmove(picture + (size_t)(y + row) * _width + x, picture + (size_t)(fy + row) * _width + fx, (size_t)w * 4);
    }
    [_pictureLock unlock];
    return YES;
}

/// Reads one compressed part. Nil if it is damaged or longer than the limit.
- (NSData *)inflate:(z_stream *)stream expected:(NSUInteger)expected limit:(NSUInteger)limit
{
    uint8_t size[4];
    if (![self read:4 into:size] || Get32(size) > MaxMessage * 4) return nil;
    NSData *packed = [self read:Get32(size)];
    if (!packed) return nil;

    // one byte more than needed, so that inflate() can always reach the end of its input
    NSMutableData *plain = [NSMutableData dataWithLength:expected + 1];
    NSUInteger used = 0;
    stream->next_in = (Bytef *)packed.bytes;
    stream->avail_in = (uInt)packed.length;
    do {
        if (used == plain.length) {
            if (used > limit) return nil;
            [plain increaseLengthBy:plain.length / 2 + 1];
        }
        stream->next_out = (Bytef *)plain.mutableBytes + used;
        stream->avail_out = (uInt)(plain.length - used);
        int result = inflate(stream, Z_SYNC_FLUSH);
        used = plain.length - stream->avail_out;
        if (result == Z_BUF_ERROR && stream->avail_in == 0) break;  // nothing left
        if (result != Z_OK) return nil;
    } while (stream->avail_in > 0 || stream->avail_out == 0);
    if (used > limit) return nil;
    plain.length = used;
    return plain;
}

- (BOOL)readZRLE:(int)x y:(int)y w:(int)w h:(int)h
{
    NSUInteger pixels = (NSUInteger)w * h;
    NSData *plain = [self inflate:&_zrle expected:pixels * 3 + 4096 limit:pixels * 8 + 65536];
    if (!plain) return NO;

    const uint8_t *p = plain.bytes, *end = p + plain.length;
    BOOL good = YES;
    [_pictureLock lock];
    for (int ty = y; good && ty < y + h; ty += Tile)
        for (int tx = x; good && tx < x + w; tx += Tile)
            good = [self readTile:&p end:end x:tx y:ty w:MIN(Tile, x + w - tx) h:MIN(Tile, y + h - ty)];
    [_pictureLock unlock];
    return good;
}

static inline uint32_t Pixel(const uint8_t *p) { return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16; }

/// One tile of at most 64 x 64 pixels, see RFC 6143, section 7.7.6.
- (BOOL)readTile:(const uint8_t **)position end:(const uint8_t *)end x:(int)x y:(int)y w:(int)w h:(int)h
{
    const uint8_t *p = *position;
    uint32_t *picture = _picture.mutableBytes, palette[128];
    const int stride = _width, total = w * h;
    if (p >= end) return NO;
    int kind = *p++, colours = kind & 127;
    if (kind == 1) colours = 1;

    if (kind == 0) {
        if (end - p < total * 3) return NO;
        for (int row = 0; row < h; row++)
            for (int i = 0; i < w; i++, p += 3) picture[(size_t)(y + row) * stride + x + i] = Pixel(p);
        *position = p;
        return YES;
    }
    if ((kind > 16 && kind < 128) || kind == 129) return NO;
    if (end - p < colours * 3) return NO;
    for (int i = 0; i < colours; i++, p += 3) palette[i] = Pixel(p);

    if (kind == 1) {
        for (int row = 0; row < h; row++)
            for (int i = 0; i < w; i++) picture[(size_t)(y + row) * stride + x + i] = palette[0];
    } else if (kind < 128) {
        int bits = colours == 2 ? 1 : colours <= 4 ? 2 : 4;
        int bytes = (w * bits + 7) / 8;
        if (end - p < bytes * h) return NO;
        for (int row = 0; row < h; row++, p += bytes) {
            for (int i = 0; i < w; i++) {
                int index = p[i * bits / 8] >> (8 - bits - i * bits % 8) & ((1 << bits) - 1);
                if (index >= colours) return NO;
                picture[(size_t)(y + row) * stride + x + i] = palette[index];
            }
        }
    } else {
        for (int done = 0; done < total;) {
            uint32_t colour;
            BOOL run = YES;
            if (kind == 128) {
                if (end - p < 3) return NO;
                colour = Pixel(p);
                p += 3;
            } else {
                if (p >= end) return NO;
                run = (*p & 128) != 0;
                int index = *p++ & 127;
                if (index >= colours) return NO;
                colour = palette[index];
            }
            int length = 1;
            if (run) {
                uint8_t part;
                do {
                    if (p >= end) return NO;
                    part = *p++;
                    length += part;
                } while (part == 255 && length <= total);
            }
            if (length > total - done) return NO;
            for (; length > 0; length--, done++)
                picture[(size_t)(y + done / w) * stride + x + done % w] = colour;
        }
    }
    *position = p;
    return YES;
}

// ---- For the window --------------------------------------------------------

- (NSSize)screenSize
{
    [_pictureLock lock];
    NSSize size = NSMakeSize(_width, _height);
    [_pictureLock unlock];
    return size;
}

- (NSData *)pixels
{
    [_pictureLock lock];
    NSData *data = [_picture copy];
    [_pictureLock unlock];
    return data;
}

- (CGImageRef)copyImage
{
    [_pictureLock lock];
    NSData *data = [_picture copy];
    int width = _width, height = _height;
    [_pictureLock unlock];
    if (!data) return NULL;
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
    CGColorSpaceRef colours = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGImageRef image = CGImageCreate((size_t)width, (size_t)height, 8, 32, (size_t)width * 4, colours,
        kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little, provider, NULL, true, kCGRenderingIntentDefault);
    CGColorSpaceRelease(colours);
    CGDataProviderRelease(provider);
    return image;
}

- (void)sendKey:(uint32_t)keysym down:(BOOL)down
{
    if (self.state != VMStateConnected) return;
    uint8_t event[8] = {4, down, 0, 0, (uint8_t)(keysym >> 24), (uint8_t)(keysym >> 16),
                        (uint8_t)(keysym >> 8), (uint8_t)keysym};
    [self write:[NSData dataWithBytes:event length:sizeof(event)]];
}

- (void)sendPointer:(uint8_t)buttons x:(int)x y:(int)y
{
    if (self.state != VMStateConnected) return;
    NSSize size = self.screenSize;
    x = MAX(0, MIN(x, (int)size.width - 1));
    y = MAX(0, MIN(y, (int)size.height - 1));
    uint8_t event[6] = {5, buttons, (uint8_t)(x >> 8), (uint8_t)x, (uint8_t)(y >> 8), (uint8_t)y};
    [self write:[NSData dataWithBytes:event length:sizeof(event)]];
}

- (void)lock:(BOOL)lock
{
    [self sendFeature:ScreenLock command:lock ? 0 : 1 arguments:@{}];
}

- (void)showMessage:(NSString *)text
{
    // Veyon shows messages as HTML
    text = [text stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"];
    text = [text stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"];
    text = [text stringByReplacingOccurrencesOfString:@">" withString:@"&gt;"];
    text = [text stringByReplacingOccurrencesOfString:@"\n" withString:@"<br>"];
    text = [NSString stringWithFormat:@"<p>%@</p>", text];  // VeyonMac recognizes HTML by its tags
    [self sendFeature:TextMessage command:0 arguments:@{@"0": text, @"1": @1, @"2": @""}];
}

- (void)restart { [self sendFeature:Reboot command:0 arguments:@{}]; }
- (void)shutDown { [self sendFeature:PowerDown command:0 arguments:@{}]; }

@end
