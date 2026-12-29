// SPDX-License-Identifier: GPL-2.0-or-later
#import <Foundation/Foundation.h>
#import <Security/Security.h>

/// A private key file as Veyon makes it, with the name of the key.
@interface VMPrivateKey : NSObject
@property (copy) NSString *pem;
@property (copy) NSString *name;  // empty if it cannot be told from the file name
/// Accepts <name>/key, <name>_private_key.pem, or a folder with one of them.
+ (instancetype)keyAtURL:(NSURL *)url problem:(NSString **)problem;
@end

SecKeyRef VMCopyPrivateKey(NSString *pem) CF_RETURNS_RETAINED;

/// Encrypts the key with a password: PBKDF2, AES-256-CBC and HMAC-SHA256.
NSDictionary *VMProtectKey(VMPrivateKey *key, NSString *password);
/// Nil if the password is wrong or the data was changed.
VMPrivateKey *VMUnprotectKey(NSDictionary *stored, NSString *password);
