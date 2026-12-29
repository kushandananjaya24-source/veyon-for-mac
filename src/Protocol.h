// SPDX-License-Identifier: GPL-2.0-or-later
//
// Veyon-compatible client for macOS (unofficial).
// The network protocol follows the Veyon source code, Copyright (c) Tobias
// Junghans and the Veyon contributors, https://github.com/veyon/veyon

#import <Foundation/Foundation.h>
#import <Security/Security.h>

// ---- Qt data format used by Veyon messages -------------------------------

@interface VMRect : NSObject
@property int x, y, width, height;
@end

@interface VMStringList : NSObject
@property NSArray<NSString *> *items;
@end

/// Packs NSNumber (int), NSString, NSData, NSUUID, VMRect, VMStringList,
/// NSArray and NSDictionary into one message including its length.
NSData *VMPackMessage(NSArray *values);

@interface VMReader : NSObject
- (instancetype)initWithData:(NSData *)data;
/// The next value, or nil if the data is invalid.
- (id)read;
@end

// ---- Keys ------------------------------------------------------------------

/// Reads an RSA public key in PEM format. Returns NULL and a message on error.
SecKeyRef VMCopyPublicKey(NSString *pem, NSString **error) CF_RETURNS_RETAINED;
BOOL VMVerifySignature(SecKeyRef key, NSData *message, NSData *signature);
BOOL VMKeyNameIsValid(NSString *name);
