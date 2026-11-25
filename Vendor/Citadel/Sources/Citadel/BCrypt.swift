// Citadel (MIT License, see LICENSE). Modified for Metcatty: adds CitadelBcryptPBKDF (bottom).
import CCryptoBoringSSL
import CCitadelBcrypt
import Foundation
import Crypto

// Because we don't want to bundle our own SHA512 implementation with BCrypt, we're providing it to the C library
enum _SHA512 {
    static let didInit: Bool = {
        citadel_set_crypto_hash_sha512 { output, input, inputLength in
            CCryptoBoringSSL_EVP_Digest(input, Int(inputLength), output, nil, CCryptoBoringSSL_EVP_sha512(), nil)
        }
        return true
    }()
}

// MARK: - Metcatty

// Modified for Metcatty: public wrapper so the app can decrypt OpenSSH
// private keys of every type (ECDSA included) with the bundled bcrypt_pbkdf.
public enum CitadelBcryptPBKDF {
    /// OpenSSH `bcrypt_pbkdf` (password, salt, rounds) → `keyLength` bytes; nil on failure.
    public static func derive(password: [UInt8], salt: [UInt8], rounds: UInt32, keyLength: Int) -> [UInt8]? {
        guard _SHA512.didInit, !password.isEmpty, !salt.isEmpty, keyLength > 0, rounds > 0 else { return nil }
        var key = [UInt8](repeating: 0, count: keyLength)
        let result = password.withUnsafeBytes { pw in
            citadel_bcrypt_pbkdf(pw.baseAddress!, pw.count, salt, salt.count, &key, keyLength, rounds)
        }
        return result == 0 ? key : nil
    }
}
