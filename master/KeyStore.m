// SPDX-License-Identifier: GPL-2.0-or-later
#define __STDC_WANT_LIB_EXT1__ 1  // memset_s
#import "KeyStore.h"
#import "../src/Protocol.h"
#import <CommonCrypto/CommonCrypto.h>

static const int Rounds = 300000;

/// Steps into the DER element at p. Returns its content and moves p behind it.
static BOOL ReadDER(const uint8_t **p, const uint8_t *end, uint8_t tag, const uint8_t **content, size_t *length)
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

SecKeyRef VMCopyPrivateKey(NSString *pem)
{
    NSRange begin = [pem rangeOfString:@"PRIVATE KEY-----"], finish = [pem rangeOfString:@"-----END"];
    if (!begin.length || !finish.length || NSMaxRange(begin) >= finish.location) return NULL;
    NSString *base64 = [pem substringWithRange:NSMakeRange(NSMaxRange(begin), finish.location - NSMaxRange(begin))];
    NSData *der = [[NSData alloc] initWithBase64EncodedString:base64 options:NSDataBase64DecodingIgnoreUnknownCharacters];
    if (!der.length) return NULL;

    // "BEGIN PRIVATE KEY": SEQUENCE { version, algorithm, OCTET STRING key }.
    // The Security framework wants only the inner key, as in "BEGIN RSA PRIVATE KEY".
    const uint8_t *p = der.bytes, *content;
    size_t length;
    NSData *inner = der;
    if (ReadDER(&p, p + der.length, 0x30, &content, &length)) {
        const uint8_t *q = content, *end = content + length;
        if (ReadDER(&q, end, 0x02, &content, &length) && ReadDER(&q, end, 0x30, &content, &length) &&
            ReadDER(&q, end, 0x04, &content, &length)) inner = [NSData dataWithBytes:content length:length];
    }
    NSDictionary *attributes = @{ (id)kSecAttrKeyType: (id)kSecAttrKeyTypeRSA,
                                  (id)kSecAttrKeyClass: (id)kSecAttrKeyClassPrivate };
    return SecKeyCreateWithData((__bridge CFDataRef)inner, (__bridge CFDictionaryRef)attributes, NULL);
}

@implementation VMPrivateKey

+ (instancetype)keyAtURL:(NSURL *)url problem:(NSString **)problem
{
    NSFileManager *files = NSFileManager.defaultManager;
    NSNumber *isFolder = nil;
    [url getResourceValue:&isFolder forKey:NSURLIsDirectoryKey error:nil];
    if (isFolder.boolValue) {
        NSMutableArray<NSURL *> *found = [NSMutableArray array];
        NSURL *direct = [url URLByAppendingPathComponent:@"key"];
        if ([files fileExistsAtPath:direct.path]) [found addObject:direct];
        else for (NSURL *item in [files contentsOfDirectoryAtURL:url includingPropertiesForKeys:nil
                                  options:NSDirectoryEnumerationSkipsHiddenFiles error:nil]) {
            NSURL *inside = [item URLByAppendingPathComponent:@"key"];
            if ([files fileExistsAtPath:inside.path]) [found addObject:inside];
            else if ([item.pathExtension.lowercaseString isEqual:@"pem"]) [found addObject:item];
        }
        if (found.count != 1) {
            *problem = found.count ? @"There is more than one key in this folder. Please open it and select the right one." :
                                     @"There is no key in this folder.";
            return nil;
        }
        url = found[0];
    }

    NSNumber *size = nil;
    [url getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
    NSString *pem = size.unsignedLongLongValue > 100000 ? nil :
        [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:nil];
    SecKeyRef key = pem ? VMCopyPrivateKey(pem) : NULL;
    if (!key) {
        *problem = [pem containsString:@"PUBLIC KEY"] ?
            @"This is the PUBLIC key. Veyon Master needs the key from the “private” folder." :
            @"This is not a Veyon private key file.";
        return nil;
    }
    CFRelease(key);

    VMPrivateKey *result = [self new];
    result.pem = pem;
    NSString *name = url.lastPathComponent.stringByDeletingPathExtension;
    if ([name isEqual:@"key"]) name = url.URLByDeletingLastPathComponent.lastPathComponent;
    NSRange suffix = [name rangeOfString:@"_private" options:NSCaseInsensitiveSearch];
    if (suffix.length) name = [name substringToIndex:suffix.location];
    BOOL unclear = !VMKeyNameIsValid(name) || [@[@"private", @"public", @"keys", @"Desktop", @"Downloads", @"Documents"]
        containsObject:name];
    result.name = unclear ? @"" : name;
    return result;
}

@end

// ---- Encryption ------------------------------------------------------------

static BOOL Derive(NSString *password, NSData *salt, int rounds, uint8_t keys[64])
{
    NSData *secret = [password dataUsingEncoding:NSUTF8StringEncoding];
    return CCKeyDerivationPBKDF(kCCPBKDF2, secret.bytes, secret.length, salt.bytes, salt.length,
                                kCCPRFHmacAlgSHA256, (unsigned)rounds, keys, 64) == kCCSuccess;
}

static NSData *Crypt(CCOperation operation, const uint8_t *key, NSData *start, NSData *data)
{
    NSMutableData *out = [NSMutableData dataWithLength:data.length + kCCBlockSizeAES128];
    size_t length = 0;
    CCCryptorStatus status = CCCrypt(operation, kCCAlgorithmAES, kCCOptionPKCS7Padding, key, kCCKeySizeAES256,
                                     start.bytes, data.bytes, data.length, out.mutableBytes, out.length, &length);
    if (status != kCCSuccess) return nil;
    out.length = length;
    return out;
}

static NSData *Seal(const uint8_t *key, NSData *start, NSData *data, NSString *name)
{
    NSMutableData *all = [start mutableCopy];
    [all appendData:data];
    [all appendData:[name dataUsingEncoding:NSUTF8StringEncoding]];
    NSMutableData *seal = [NSMutableData dataWithLength:CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256, key, 32, all.bytes, all.length, seal.mutableBytes);
    return seal;
}

static NSData *Random(size_t length)
{
    NSMutableData *data = [NSMutableData dataWithLength:length];
    return SecRandomCopyBytes(kSecRandomDefault, length, data.mutableBytes) == errSecSuccess ? data : nil;
}

NSDictionary *VMProtectKey(VMPrivateKey *key, NSString *password)
{
    uint8_t keys[64];
    NSData *salt = Random(16), *start = Random(16);
    if (!salt || !start || !Derive(password, salt, Rounds, keys)) return nil;
    NSData *data = Crypt(kCCEncrypt, keys, start, [key.pem dataUsingEncoding:NSUTF8StringEncoding]);
    NSData *seal = data ? Seal(keys + 32, start, data, key.name) : nil;
    memset_s(keys, sizeof(keys), 0, sizeof(keys));
    return seal ? @{@"name": key.name, @"salt": salt, @"rounds": @(Rounds), @"start": start,
                    @"data": data, @"seal": seal} : nil;
}

VMPrivateKey *VMUnprotectKey(NSDictionary *stored, NSString *password)
{
    NSData *salt = stored[@"salt"], *start = stored[@"start"], *data = stored[@"data"], *seal = stored[@"seal"];
    NSString *name = stored[@"name"];
    int rounds = [stored[@"rounds"] intValue];
    uint8_t keys[64];
    if (salt.length != 16 || start.length != 16 || seal.length != 32 || !data.length || !name || rounds < 1 ||
        !Derive(password, salt, rounds, keys)) return nil;
    NSData *right = Seal(keys + 32, start, data, name);
    NSData *plain = timingsafe_bcmp(right.bytes, seal.bytes, 32) == 0 ? Crypt(kCCDecrypt, keys, start, data) : nil;
    memset_s(keys, sizeof(keys), 0, sizeof(keys));
    NSString *pem = plain ? [[NSString alloc] initWithData:plain encoding:NSUTF8StringEncoding] : nil;
    if (!pem) return nil;
    VMPrivateKey *key = [VMPrivateKey new];
    key.pem = pem;
    key.name = name;
    return key;
}
