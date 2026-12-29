// SPDX-License-Identifier: GPL-2.0-or-later
#import "Protocol.h"

// QDataStream version Qt_5_5, see core/src/VariantStream.cpp in Veyon
enum {
    TypeBool = 1, TypeInt = 2, TypeLongLong = 4, TypeMap = 8, TypeList = 9,
    TypeString = 10, TypeStringList = 11, TypeBytes = 12, TypeRect = 19, TypeUuid = 30
};

static const int MaxDepth = 3;
static const uint32_t MaxItems = 1024;
static const uint32_t NullLength = 0xffffffff;

@implementation VMRect
@end

@implementation VMStringList
@end

static void AppendU32(NSMutableData *out, uint32_t value)
{
    value = CFSwapInt32HostToBig(value);
    [out appendBytes:&value length:4];
}

static void AppendString(NSMutableData *out, NSString *text)
{
    NSData *data = [text dataUsingEncoding:NSUTF16BigEndianStringEncoding allowLossyConversion:YES];
    AppendU32(out, (uint32_t)data.length);
    [out appendData:data];
}

static void AppendVariant(NSMutableData *out, id value)
{
    void (^head)(uint32_t) = ^(uint32_t type) {
        AppendU32(out, type);
        [out appendBytes:"\0" length:1];
    };

    if ([value isKindOfClass:NSNumber.class]) {
        head(TypeInt);
        AppendU32(out, (uint32_t)[value intValue]);
    } else if ([value isKindOfClass:NSString.class]) {
        head(TypeString);
        AppendString(out, value);
    } else if ([value isKindOfClass:NSData.class]) {
        head(TypeBytes);
        AppendU32(out, (uint32_t)[value length]);
        [out appendData:value];
    } else if ([value isKindOfClass:NSUUID.class]) {
        uuid_t bytes;
        [value getUUIDBytes:bytes];
        head(TypeUuid);
        [out appendBytes:bytes length:16];
    } else if ([value isKindOfClass:VMRect.class]) {
        VMRect *r = value;
        head(TypeRect);
        // QRect is stored as left, top, right, bottom with inclusive edges
        AppendU32(out, (uint32_t)r.x);
        AppendU32(out, (uint32_t)r.y);
        AppendU32(out, (uint32_t)(r.x + r.width - 1));
        AppendU32(out, (uint32_t)(r.y + r.height - 1));
    } else if ([value isKindOfClass:VMStringList.class]) {
        NSArray *items = [value items];
        head(TypeStringList);
        AppendU32(out, (uint32_t)items.count);
        for (NSString *item in items) AppendString(out, item);
    } else if ([value isKindOfClass:NSArray.class]) {
        head(TypeList);
        AppendU32(out, (uint32_t)[value count]);
        for (id item in value) AppendVariant(out, item);
    } else if ([value isKindOfClass:NSDictionary.class]) {
        head(TypeMap);
        AppendU32(out, (uint32_t)[value count]);
        for (NSString *key in value) {
            AppendString(out, key);
            AppendVariant(out, value[key]);
        }
    }
}

NSData *VMPackMessage(NSArray *values)
{
    NSMutableData *body = [NSMutableData data];
    for (id value in values) AppendVariant(body, value);
    NSMutableData *out = [NSMutableData data];
    AppendU32(out, (uint32_t)body.length);
    [out appendData:body];
    return out;
}

@implementation VMReader {
    NSData *_data;
    NSUInteger _pos;
}

- (instancetype)initWithData:(NSData *)data
{
    if ((self = [super init])) _data = data;
    return self;
}

- (const uint8_t *)take:(NSUInteger)count
{
    if (count > _data.length - _pos) return NULL;
    const uint8_t *p = (const uint8_t *)_data.bytes + _pos;
    _pos += count;
    return p;
}

- (BOOL)u32:(uint32_t *)value
{
    const uint8_t *p = [self take:4];
    if (!p) return NO;
    *value = (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
    return YES;
}

- (NSString *)string
{
    uint32_t length;
    if (![self u32:&length]) return nil;
    if (length == NullLength) return @"";
    const uint8_t *p = [self take:length];
    if (!p || length % 2) return nil;
    return [[NSString alloc] initWithBytes:p length:length encoding:NSUTF16BigEndianStringEncoding];
}

- (id)read { return [self readAtDepth:0]; }

- (id)readAtDepth:(int)depth
{
    uint32_t type, count;
    if (depth > MaxDepth || ![self u32:&type] || ![self take:1]) return nil;

    switch (type) {
    case TypeBool: {
        const uint8_t *p = [self take:1];
        return p ? @(*p != 0) : nil;
    }
    case TypeInt:
        return [self u32:&count] ? @((int32_t)count) : nil;
    case TypeLongLong: {
        uint32_t high, low;
        if (![self u32:&high] || ![self u32:&low]) return nil;
        return @((int64_t)((uint64_t)high << 32 | low));
    }
    case TypeString:
        return [self string];
    case TypeBytes: {
        if (![self u32:&count]) return nil;
        if (count == NullLength) return [NSData data];
        const uint8_t *p = [self take:count];
        return p ? [NSData dataWithBytes:p length:count] : nil;
    }
    case TypeUuid: {
        const uint8_t *p = [self take:16];
        return p ? [[NSUUID alloc] initWithUUIDBytes:p] : nil;
    }
    case TypeRect: {
        uint32_t v[4];
        for (int i = 0; i < 4; i++) if (![self u32:&v[i]]) return nil;
        VMRect *r = [VMRect new];
        r.x = (int32_t)v[0];
        r.y = (int32_t)v[1];
        r.width = (int32_t)(v[2] - v[0] + 1);
        r.height = (int32_t)(v[3] - v[1] + 1);
        return r;
    }
    case TypeStringList:
    case TypeList: {
        if (![self u32:&count] || count > MaxItems) return nil;
        NSMutableArray *items = [NSMutableArray array];
        for (uint32_t i = 0; i < count; i++) {
            id item = type == TypeList ? [self readAtDepth:depth + 1] : [self string];
            if (!item) return nil;
            [items addObject:item];
        }
        return items;
    }
    case TypeMap: {
        if (![self u32:&count] || count > MaxItems) return nil;
        NSMutableDictionary *map = [NSMutableDictionary dictionary];
        for (uint32_t i = 0; i < count; i++) {
            NSString *key = [self string];
            id value = key ? [self readAtDepth:depth + 1] : nil;
            if (!value) return nil;
            map[key] = value;
        }
        return map;
    }
    default:
        return nil;
    }
}

@end

// ---- Keys ------------------------------------------------------------------

/// Steps into the DER element at p. Returns its content and moves p behind it.
static BOOL ReadDER(const uint8_t **p, const uint8_t *end, uint8_t tag,
                    const uint8_t **content, size_t *length)
{
    const uint8_t *q = *p;
    if (end - q < 2 || *q++ != tag) return NO;
    size_t size = *q++;
    if (size & 0x80) {
        size_t bytes = size & 0x7f;
        if (bytes == 0 || bytes > 4 || (size_t)(end - q) < bytes) return NO;
        size = 0;
        while (bytes--) size = size << 8 | *q++;
    }
    if ((size_t)(end - q) < size) return NO;
    *content = q;
    *length = size;
    *p = q + size;
    return YES;
}

SecKeyRef VMCopyPublicKey(NSString *pem, NSString **error)
{
    NSString *problem = @"This is not a Veyon public key file.";
    SecKeyRef key = NULL;

    if ([pem containsString:@"PRIVATE KEY"]) {
        problem = @"This is the PRIVATE key. Please choose the key from the \"public\" folder, "
                  @"and delete the private key from this Mac.";
    } else {
        NSRange begin = [pem rangeOfString:@"PUBLIC KEY-----"];
        NSRange finish = [pem rangeOfString:@"-----END"];
        if (begin.length && finish.length && NSMaxRange(begin) < finish.location) {
            NSString *base64 = [pem substringWithRange:
                NSMakeRange(NSMaxRange(begin), finish.location - NSMaxRange(begin))];
            NSData *der = [[NSData alloc] initWithBase64EncodedString:base64
                options:NSDataBase64DecodingIgnoreUnknownCharacters];

            // SubjectPublicKeyInfo: SEQUENCE { SEQUENCE algorithm, BIT STRING key }.
            // The Security framework wants only the inner key.
            const uint8_t *p = der.bytes, *end = p + der.length, *content;
            size_t length;
            NSData *inner = der;
            if (der && ReadDER(&p, end, 0x30, &content, &length)) {
                const uint8_t *q = content, *contentEnd = content + length;
                if (ReadDER(&q, contentEnd, 0x30, &content, &length) &&
                    ReadDER(&q, contentEnd, 0x03, &content, &length) && length > 1) {
                    inner = [NSData dataWithBytes:content + 1 length:length - 1];
                }
            }
            if (inner.length) {
                NSDictionary *attributes = @{
                    (id)kSecAttrKeyType: (id)kSecAttrKeyTypeRSA,
                    (id)kSecAttrKeyClass: (id)kSecAttrKeyClassPublic,
                };
                key = SecKeyCreateWithData((__bridge CFDataRef)inner,
                                           (__bridge CFDictionaryRef)attributes, NULL);
            }
        }
    }
    if (!key && error) *error = problem;
    return key;
}

BOOL VMVerifySignature(SecKeyRef key, NSData *message, NSData *signature)
{
    return SecKeyVerifySignature(key, kSecKeyAlgorithmRSASignatureMessagePKCS1v15SHA512,
                                 (__bridge CFDataRef)message, (__bridge CFDataRef)signature, NULL);
}

BOOL VMKeyNameIsValid(NSString *name)
{
    NSMutableCharacterSet *allowed = [NSMutableCharacterSet alphanumericCharacterSet];
    [allowed addCharactersInString:@"-_"];
    return name.length > 0 && name.length <= 128 &&
        [name rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound;
}
