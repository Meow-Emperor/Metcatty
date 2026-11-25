// Metcatty — GPL-3.0-or-later.
// Private key formats: OpenSSH `openssh-key-v1` (Ed25519 / ECDSA / RSA, plain
// or encrypted with bcrypt-pbkdf + AES-CTR/CBC/GCM), PEM (SEC1 EC, PKCS#8,
// PKCS#1 RSA) and PuTTY PPK v2/v3. RSA keys sign with rsa-sha2-512 / -256
// (RFC 8332) because OpenSSH ≥ 8.8 rejects SHA-1 `ssh-rsa` signatures.
import _CryptoExtras
import Citadel
import CommonCrypto
import Crypto
import Foundation
import NIOCore
import NIOSSH

enum SSHKeyError: LocalizedError {
    case passphraseRequired
    case wrongPassphrase
    case unsupported(String)
    case malformed(String)

    var errorDescription: String? {
        switch self {
        case .passphraseRequired: String(localized: "The private key is encrypted; a passphrase is required.")
        case .wrongPassphrase: String(localized: "Wrong passphrase for the private key.")
        case .unsupported(let what): String(localized: "Unsupported private key: \(what)")
        case .malformed(let what): String(localized: "Malformed private key: \(what)")
        }
    }
}

// MARK: - SSH wire encoding

/// Big-endian SSH wire reader (RFC 4251 § 5).
struct SSHWireReader {
    let bytes: [UInt8]
    private(set) var offset = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    var remaining: Int { bytes.count - offset }
    var rest: [UInt8] { Array(bytes[offset...]) }

    mutating func u8() throws -> UInt8 {
        guard remaining >= 1 else { throw SSHKeyError.malformed("truncated") }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func u32() throws -> UInt32 {
        let b = try take(4)
        return b.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    mutating func take(_ n: Int) throws -> [UInt8] {
        guard n >= 0, remaining >= n else { throw SSHKeyError.malformed("truncated") }
        defer { offset += n }
        return Array(bytes[offset..<offset + n])
    }

    mutating func string() throws -> [UInt8] { try take(Int(try u32())) }

    mutating func text() throws -> String {
        guard let s = String(bytes: try string(), encoding: .utf8) else { throw SSHKeyError.malformed("invalid string") }
        return s
    }

    /// Unsigned magnitude of an mpint (leading zero bytes removed).
    mutating func mpint() throws -> [UInt8] { Array(try string().drop { $0 == 0 }) }
}

struct SSHWireWriter {
    var bytes: [UInt8] = []

    mutating func u8(_ v: UInt8) { bytes.append(v) }
    mutating func u32(_ v: UInt32) { bytes += [UInt8(v >> 24), UInt8(v >> 16 & 0xff), UInt8(v >> 8 & 0xff), UInt8(v & 0xff)] }
    mutating func string(_ b: [UInt8]) { u32(UInt32(b.count)); bytes += b }
    mutating func string(_ s: String) { string(Array(s.utf8)) }

    mutating func mpint(_ magnitude: [UInt8]) {
        var m = Array(magnitude.drop { $0 == 0 })
        if let first = m.first, first & 0x80 != 0 { m.insert(0, at: 0) }
        string(m)
    }
}

extension ByteBuffer {
    @discardableResult
    mutating func writeSSHBlob(_ bytes: some Sequence<UInt8>) -> Int {
        let array = Array(bytes)
        return writeInteger(UInt32(array.count)) + writeBytes(array)
    }

    mutating func readSSHBlob() -> [UInt8]? {
        let start = readerIndex
        guard let len = readInteger(as: UInt32.self), let bytes = readBytes(length: Int(len)) else {
            moveReaderIndex(to: start)
            return nil
        }
        return bytes
    }
}

// MARK: - RSA with rsa-sha2-* signatures

enum RSAHashAlgorithm: Sendable {
    case sha512, sha256, sha1

    /// Name used in SSH_MSG_USERAUTH_REQUEST and the signature blob.
    var sshName: String {
        switch self {
        case .sha512: "rsa-sha2-512"
        case .sha256: "rsa-sha2-256"
        case .sha1: "ssh-rsa"
        }
    }
}

/// ssh-rsa public key blob; the user-auth algorithm name follows the signing hash.
struct RSASSHPublicKey: NIOSSHPublicKeyProtocol, NIOSSHUserAuthAlgorithmNaming {
    static let publicKeyPrefix = "ssh-rsa"
    let n: [UInt8]
    let e: [UInt8]
    let userAuthAlgorithmName: String

    var rawRepresentation: Data {
        var w = SSHWireWriter()
        w.mpint(e)
        w.mpint(n)
        return Data(w.bytes)
    }

    func isValidSignature<D: DataProtocol>(_ signature: NIOSSHSignatureProtocol, for data: D) -> Bool { false }

    func write(to buffer: inout ByteBuffer) -> Int { buffer.writeBytes(rawRepresentation) }

    static func read(from buffer: inout ByteBuffer) throws -> RSASSHPublicKey {
        throw SSHKeyError.unsupported("reading RSA public keys")
    }
}

/// Signature whose wire body is a single SSH string (RSA flavours).
protocol SSHStringSignature: NIOSSHSignatureProtocol {
    init(rawRepresentation: Data)
}

extension SSHStringSignature {
    func write(to buffer: inout ByteBuffer) -> Int { buffer.writeSSHBlob(rawRepresentation) }

    static func read(from buffer: inout ByteBuffer) throws -> Self {
        guard let bytes = buffer.readSSHBlob() else { throw SSHKeyError.malformed("signature") }
        return Self(rawRepresentation: Data(bytes))
    }
}

struct RSASignatureSHA512: SSHStringSignature {
    static let signaturePrefix = "rsa-sha2-512"
    let rawRepresentation: Data
}

struct RSASignatureSHA256: SSHStringSignature {
    static let signaturePrefix = "rsa-sha2-256"
    let rawRepresentation: Data
}

struct RSASignatureSHA1: SSHStringSignature {
    static let signaturePrefix = "ssh-rsa"
    let rawRepresentation: Data
}

final class RSASHA2PrivateKey: NIOSSHPrivateKeyProtocol, @unchecked Sendable {
    static let keyPrefix = "ssh-rsa"
    let key: _RSA.Signing.PrivateKey
    let n: [UInt8]
    let e: [UInt8]
    let hash: RSAHashAlgorithm

    init(key: _RSA.Signing.PrivateKey, hash: RSAHashAlgorithm = .sha512) throws {
        let primitives = try key.publicKey.getKeyPrimitives()
        self.key = key
        self.n = Array(primitives.modulus)
        self.e = Array(primitives.publicExponent)
        self.hash = hash
    }

    /// OpenSSH / PuTTY components (big-endian magnitudes).
    convenience init(n: [UInt8], e: [UInt8], d: [UInt8], p: [UInt8], q: [UInt8], hash: RSAHashAlgorithm = .sha512) throws {
        try self.init(key: _RSA.Signing.PrivateKey(n: n, e: e, d: d, p: p, q: q), hash: hash)
    }

    var publicKey: NIOSSHPublicKeyProtocol {
        RSASSHPublicKey(n: n, e: e, userAuthAlgorithmName: hash.sshName)
    }

    func signature<D: DataProtocol>(for data: D) throws -> NIOSSHSignatureProtocol {
        switch hash {
        case .sha512:
            RSASignatureSHA512(rawRepresentation: try key.signature(for: SHA512.hash(data: data), padding: .insecurePKCS1v1_5).rawRepresentation)
        case .sha256:
            RSASignatureSHA256(rawRepresentation: try key.signature(for: SHA256.hash(data: data), padding: .insecurePKCS1v1_5).rawRepresentation)
        case .sha1:
            RSASignatureSHA1(rawRepresentation: try key.signature(for: Insecure.SHA1.hash(data: data), padding: .insecurePKCS1v1_5).rawRepresentation)
        }
    }
}

// MARK: - Parser

enum SSHKeyParser {
    /// Parses any supported private key format.
    static func parse(_ text: String, passphrase: String?, rsaHash: RSAHashAlgorithm = .sha512) throws -> NIOSSHPrivateKey {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pass = passphrase.flatMap { $0.isEmpty ? nil : $0 }
        if trimmed.hasPrefix("PuTTY-User-Key-File-") {
            return try parsePPK(trimmed, passphrase: pass, rsaHash: rsaHash)
        }
        if trimmed.contains("BEGIN OPENSSH PRIVATE KEY") {
            return try parseOpenSSH(trimmed, passphrase: pass, rsaHash: rsaHash)
        }
        if trimmed.contains("Proc-Type: 4,ENCRYPTED") || trimmed.contains("BEGIN ENCRYPTED PRIVATE KEY") {
            throw SSHKeyError.unsupported(String(localized: "encrypted PEM keys; convert with `ssh-keygen -p -f <key>` (re-saves as OpenSSH format)"))
        }
        if trimmed.contains("BEGIN EC PRIVATE KEY") || trimmed.contains("BEGIN PRIVATE KEY") {
            if let k = try? P256.Signing.PrivateKey(pemRepresentation: trimmed) { return NIOSSHPrivateKey(p256Key: k) }
            if let k = try? P384.Signing.PrivateKey(pemRepresentation: trimmed) { return NIOSSHPrivateKey(p384Key: k) }
            if let k = try? P521.Signing.PrivateKey(pemRepresentation: trimmed) { return NIOSSHPrivateKey(p521Key: k) }
            if let k = Curve25519.Signing.PrivateKey(pkcs8PEM: trimmed) { return NIOSSHPrivateKey(ed25519Key: k) }
        }
        if trimmed.contains("BEGIN RSA PRIVATE KEY") || trimmed.contains("BEGIN PRIVATE KEY") {
            if let k = try? _RSA.Signing.PrivateKey(unsafePEMRepresentation: trimmed) {
                return NIOSSHPrivateKey(custom: try RSASHA2PrivateKey(key: k, hash: rsaHash))
            }
        }
        throw SSHKeyError.unsupported(String(localized: "expected an OpenSSH, PEM or PuTTY (.ppk) private key"))
    }

    /// Key algorithm name ("ssh-ed25519", "ecdsa-sha2-nistp256", "ssh-rsa"…) without decrypting.
    static func detectTypeName(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("PuTTY-User-Key-File-") {
            let first = trimmed.split(whereSeparator: \.isNewline).first ?? ""
            return first.split(separator: ":", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        if trimmed.contains("BEGIN OPENSSH PRIVATE KEY") {
            guard let der = try? pemBody(trimmed) else { return nil }
            var r = SSHWireReader(der)
            guard (try? r.take(openSSHMagic.count)) == openSSHMagic,
                  (try? r.string()) != nil, (try? r.string()) != nil, (try? r.string()) != nil,
                  (try? r.u32()) != nil, let pub = try? r.string() else { return nil }
            var p = SSHWireReader(pub)
            return try? p.text()
        }
        if trimmed.contains("BEGIN RSA PRIVATE KEY") { return "ssh-rsa" }
        if trimmed.contains("BEGIN EC PRIVATE KEY") || trimmed.contains("BEGIN PRIVATE KEY"),
           let key = try? parse(trimmed, passphrase: nil) {
            return String(openSSHPublicKey: key.publicKey).split(separator: " ").first.map(String.init)
        }
        return nil
    }

    /// Whether the key text needs a passphrase to be used.
    static func isEncrypted(_ text: String) -> Bool {
        do {
            _ = try parse(text, passphrase: nil)
        } catch SSHKeyError.passphraseRequired {
            return true
        } catch {}
        return false
    }

    // MARK: OpenSSH

    private static let openSSHMagic = Array("openssh-key-v1".utf8) + [0]

    static func pemBody(_ pem: String) throws -> [UInt8] {
        let b64 = pem.split(whereSeparator: \.isNewline)
            .filter { !$0.hasPrefix("-----") && !$0.contains(":") }
            .joined()
        guard let data = Data(base64Encoded: b64) else { throw SSHKeyError.malformed("base64") }
        return Array(data)
    }

    static func parseOpenSSH(_ pem: String, passphrase: String?, rsaHash: RSAHashAlgorithm = .sha512) throws -> NIOSSHPrivateKey {
        let der = try pemBody(pem)
        var r = SSHWireReader(der)
        guard try r.take(openSSHMagic.count) == openSSHMagic else { throw SSHKeyError.malformed("not an openssh-key-v1 key") }
        let cipher = try r.text()
        let kdf = try r.text()
        var kdfOptions = SSHWireReader(try r.string())
        guard try r.u32() == 1 else { throw SSHKeyError.unsupported(String(localized: "files with several keys")) }
        _ = try r.string() // public key
        var section = try r.string()

        if cipher != "none" {
            guard kdf == "bcrypt" else { throw SSHKeyError.unsupported("KDF \(kdf)") }
            guard let passphrase else { throw SSHKeyError.passphraseRequired }
            let salt = try kdfOptions.string()
            let rounds = try kdfOptions.u32()
            let spec = try CipherSpec(name: cipher)
            guard let material = CitadelBcryptPBKDF.derive(
                password: Array(passphrase.utf8), salt: salt, rounds: rounds, keyLength: spec.keyLength + spec.ivLength
            ) else { throw SSHKeyError.malformed("bcrypt-pbkdf") }
            let key = Array(material[..<spec.keyLength])
            let iv = Array(material[spec.keyLength...])
            switch spec.mode {
            case .ctr: section = try AESCrypt.run(.ctr, decrypt: true, key: key, iv: iv, data: section)
            case .cbc: section = try AESCrypt.run(.cbc, decrypt: true, key: key, iv: iv, data: section)
            case .gcm:
                let tag = try r.take(16)
                do {
                    let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: iv), ciphertext: section, tag: tag)
                    section = Array(try AES.GCM.open(box, using: SymmetricKey(data: key)))
                } catch {
                    throw SSHKeyError.wrongPassphrase
                }
            }
        }

        var p = SSHWireReader(section)
        let check1 = try p.u32(), check2 = try p.u32()
        guard check1 == check2 else {
            throw cipher == "none" ? SSHKeyError.malformed("check bytes") : SSHKeyError.wrongPassphrase
        }
        let type = try p.text()
        switch type {
        case "ssh-ed25519":
            _ = try p.string()
            let secret = try p.string()
            guard secret.count >= 32 else { throw SSHKeyError.malformed("ed25519 key length") }
            return NIOSSHPrivateKey(ed25519Key: try Curve25519.Signing.PrivateKey(rawRepresentation: secret.prefix(32)))
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            _ = try p.string() // curve
            _ = try p.string() // Q
            return try ecdsaKey(type: type, scalar: try p.mpint())
        case "ssh-rsa":
            let n = try p.mpint(), e = try p.mpint(), d = try p.mpint()
            _ = try p.mpint() // iqmp
            let pp = try p.mpint(), q = try p.mpint()
            return NIOSSHPrivateKey(custom: try RSASHA2PrivateKey(n: n, e: e, d: d, p: pp, q: q, hash: rsaHash))
        default:
            if type.hasPrefix("sk-") {
                throw SSHKeyError.unsupported(String(localized: "FIDO security-key (\(type)) keys; load them into ssh-agent instead"))
            }
            throw SSHKeyError.unsupported(type)
        }
    }

    static func ecdsaKey(type: String, scalar: [UInt8]) throws -> NIOSSHPrivateKey {
        func padded(_ size: Int) throws -> [UInt8] {
            guard scalar.count <= size else { throw SSHKeyError.malformed("ECDSA scalar length") }
            return [UInt8](repeating: 0, count: size - scalar.count) + scalar
        }
        switch type {
        case "ecdsa-sha2-nistp256": return NIOSSHPrivateKey(p256Key: try P256.Signing.PrivateKey(rawRepresentation: try padded(32)))
        case "ecdsa-sha2-nistp384": return NIOSSHPrivateKey(p384Key: try P384.Signing.PrivateKey(rawRepresentation: try padded(48)))
        case "ecdsa-sha2-nistp521": return NIOSSHPrivateKey(p521Key: try P521.Signing.PrivateKey(rawRepresentation: try padded(66)))
        default: throw SSHKeyError.unsupported(type)
        }
    }

    private struct CipherSpec {
        enum Mode { case ctr, cbc, gcm }
        var keyLength: Int
        var ivLength: Int
        var mode: Mode

        init(name: String) throws {
            switch name {
            case "aes128-ctr": (keyLength, ivLength, mode) = (16, 16, .ctr)
            case "aes192-ctr": (keyLength, ivLength, mode) = (24, 16, .ctr)
            case "aes256-ctr": (keyLength, ivLength, mode) = (32, 16, .ctr)
            case "aes128-cbc": (keyLength, ivLength, mode) = (16, 16, .cbc)
            case "aes192-cbc": (keyLength, ivLength, mode) = (24, 16, .cbc)
            case "aes256-cbc": (keyLength, ivLength, mode) = (32, 16, .cbc)
            case "aes128-gcm@openssh.com": (keyLength, ivLength, mode) = (16, 12, .gcm)
            case "aes256-gcm@openssh.com": (keyLength, ivLength, mode) = (32, 12, .gcm)
            default: throw SSHKeyError.unsupported(String(localized: "key cipher \(name)"))
            }
        }
    }

    // MARK: PuTTY PPK

    static func parsePPK(_ text: String, passphrase: String?, rsaHash: RSAHashAlgorithm = .sha512) throws -> NIOSSHPrivateKey {
        // PuTTY writes CRLF; splitting on `.newlines` would turn each CRLF into two breaks.
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        var fields: [String: String] = [:]
        var version = 0
        var type = ""
        var publicBlob: [UInt8] = []
        var privateBlob: [UInt8] = []
        var i = 0
        while i < lines.count {
            let line = lines[i]
            i += 1
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colon])
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if name.hasPrefix("PuTTY-User-Key-File-") {
                version = Int(name.dropFirst("PuTTY-User-Key-File-".count)) ?? 0
                type = value
            } else if name == "Public-Lines" || name == "Private-Lines" {
                let count = Int(value) ?? -1
                guard count >= 0, i + count <= lines.count,
                      let data = Data(base64Encoded: lines[i..<i + count].joined()) else {
                    throw SSHKeyError.malformed("PPK \(name)")
                }
                i += count
                if name == "Public-Lines" { publicBlob = Array(data) } else { privateBlob = Array(data) }
            } else {
                fields[name] = value
            }
        }
        guard version == 2 || version == 3 else { throw SSHKeyError.unsupported("PPK version \(version)") }
        let encryption = fields["Encryption"] ?? "none"
        let comment = fields["Comment"] ?? ""

        let macKey: [UInt8]
        switch encryption {
        case "none":
            macKey = version == 2 ? Digest.sha1(Array("putty-private-key-file-mac-key".utf8)) : []
        case "aes256-cbc":
            guard let passphrase else { throw SSHKeyError.passphraseRequired }
            guard version == 2 else {
                throw SSHKeyError.unsupported(String(localized: "passphrase-protected PPK v3 keys (Argon2); re-export with PuTTYgen as OpenSSH, or as PPK v2"))
            }
            let pw = Array(passphrase.utf8)
            let key = Array((Digest.sha1([0, 0, 0, 0] + pw) + Digest.sha1([0, 0, 0, 1] + pw)).prefix(32))
            privateBlob = try AESCrypt.run(.cbc, decrypt: true, key: key, iv: [UInt8](repeating: 0, count: 16), data: privateBlob)
            macKey = Digest.sha1(Array("putty-private-key-file-mac-key".utf8) + pw)
        default:
            throw SSHKeyError.unsupported("PPK encryption \(encryption)")
        }

        var macInput = SSHWireWriter()
        macInput.string(type)
        macInput.string(encryption)
        macInput.string(comment)
        macInput.string(publicBlob)
        macInput.string(privateBlob)
        let mac = version == 2 ? Digest.hmacSHA1(key: macKey, macInput.bytes) : Digest.hmacSHA256(key: macKey, macInput.bytes)
        if let expected = fields["Private-MAC"], expected.lowercased() != mac.map({ String(format: "%02x", $0) }).joined() {
            throw encryption == "none" ? SSHKeyError.malformed("PPK MAC mismatch") : SSHKeyError.wrongPassphrase
        }

        var pub = SSHWireReader(publicBlob)
        var priv = SSHWireReader(privateBlob)
        guard try pub.text() == type else { throw SSHKeyError.malformed("PPK key type") }
        switch type {
        case "ssh-ed25519":
            let seed = try priv.string()
            guard seed.count == 32 else { throw SSHKeyError.malformed("ed25519 key length") }
            return NIOSSHPrivateKey(ed25519Key: try Curve25519.Signing.PrivateKey(rawRepresentation: seed))
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            return try ecdsaKey(type: type, scalar: try priv.mpint())
        case "ssh-rsa":
            let e = try pub.mpint(), n = try pub.mpint()
            let d = try priv.mpint(), p = try priv.mpint(), q = try priv.mpint()
            return NIOSSHPrivateKey(custom: try RSASHA2PrivateKey(n: n, e: e, d: d, p: p, q: q, hash: rsaHash))
        default:
            throw SSHKeyError.unsupported(type)
        }
    }
}

private extension Curve25519.Signing.PrivateKey {
    /// PKCS#8 Ed25519: the raw 32-byte seed is the last 32 bytes of the DER.
    init?(pkcs8PEM pem: String) {
        guard pem.contains("BEGIN PRIVATE KEY"), let der = try? SSHKeyParser.pemBody(pem), der.count == 48 else { return nil }
        try? self.init(rawRepresentation: der.suffix(32))
    }
}

// MARK: - Crypto helpers (CommonCrypto)

enum AESCrypt {
    enum Mode { case ctr, cbc }

    static func run(_ mode: Mode, decrypt: Bool, key: [UInt8], iv: [UInt8], data: [UInt8]) throws -> [UInt8] {
        if mode == .cbc, data.count % kCCBlockSizeAES128 != 0 { throw SSHKeyError.malformed("cipher block size") }
        var cryptor: CCCryptorRef?
        var status = CCCryptorCreateWithMode(
            CCOperation(decrypt ? kCCDecrypt : kCCEncrypt),
            CCMode(mode == .ctr ? kCCModeCTR : kCCModeCBC),
            CCAlgorithm(kCCAlgorithmAES),
            CCPadding(ccNoPadding),
            iv, key, key.count, nil, 0, 0,
            mode == .ctr ? CCModeOptions(kCCModeOptionCTR_BE) : 0,
            &cryptor
        )
        guard status == kCCSuccess, let cryptor else { throw SSHKeyError.malformed("AES setup (\(status))") }
        defer { CCCryptorRelease(cryptor) }
        var out = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128)
        var moved = 0
        status = CCCryptorUpdate(cryptor, data, data.count, &out, out.count, &moved)
        guard status == kCCSuccess else { throw SSHKeyError.malformed("AES (\(status))") }
        return Array(out[..<moved])
    }
}

enum Digest {
    static func sha1(_ data: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        _ = CC_SHA1(data, CC_LONG(data.count), &out)
        return out
    }

    static func hmacSHA1(key: [UInt8], _ data: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA1), key, key.count, data, data.count, &out)
        return out
    }

    static func hmacSHA256(key: [UInt8], _ data: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA256), key, key.count, data, data.count, &out)
        return out
    }
}

// MARK: - Certificates

enum SSHCertificateLoader {
    /// Parses an OpenSSH user certificate line (`…-cert-v01@openssh.com AAAA… comment`)
    /// and checks it certifies `key`. RSA certificates are not supported by NIOSSH.
    static func certificate(_ text: String, for key: NIOSSHPrivateKey) throws -> NIOSSHCertifiedPublicKey {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.contains("-cert-v01@openssh.com") else {
            throw SSHKeyError.malformed(String(localized: "not an OpenSSH certificate"))
        }
        if line.hasPrefix("ssh-rsa-cert") {
            throw SSHKeyError.unsupported(String(localized: "RSA certificates; use an Ed25519 or ECDSA certificate"))
        }
        let parts = line.split(separator: " ")
        let normalized = parts.prefix(2).joined(separator: " ")
        let pub = try NIOSSHPublicKey(openSSHPublicKey: normalized)
        guard let cert = NIOSSHCertifiedPublicKey(pub) else {
            throw SSHKeyError.malformed(String(localized: "not an OpenSSH certificate"))
        }
        guard cert.key == key.publicKey else {
            throw SSHKeyError.malformed(String(localized: "the certificate does not belong to this private key"))
        }
        return cert
    }
}
