// Metcatty — derived from Netcatty (domain/totp.shared.cjs), GPL-3.0-or-later.
// RFC 6238 TOTP from an otpauth:// URI (or a bare base32 secret).
import CommonCrypto
import Foundation

public struct TOTPConfig: Equatable, Sendable {
    public enum Algorithm: String, Sendable { case sha1 = "SHA1", sha256 = "SHA256", sha512 = "SHA512" }
    public var secret: [UInt8]
    public var algorithm: Algorithm = .sha1
    public var digits = 6
    public var period = 30
    public var issuer: String?
    public var account: String?

    /// Accepts `otpauth://totp/Label?secret=...&digits=6&period=30&algorithm=SHA1`
    /// or a bare base32 secret.
    public init?(uri: String) {
        let text = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("otpauth://") {
            guard let comps = URLComponents(string: text), comps.host?.lowercased() == "totp" else { return nil }
            let items = Dictionary((comps.queryItems ?? []).map { ($0.name.lowercased(), $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
            guard let s = items["secret"], let bytes = TOTP.base32Decode(s), bytes.count >= 10 else { return nil }
            secret = bytes
            if let a = items["algorithm"].flatMap({ Algorithm(rawValue: $0.uppercased()) }) { algorithm = a }
            if let d = items["digits"].flatMap(Int.init), (6...8).contains(d) { digits = d }
            if let p = items["period"].flatMap(Int.init), p > 0 { period = p }
            issuer = items["issuer"]
            let label = comps.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            account = label.isEmpty ? nil : label
        } else {
            guard let bytes = TOTP.base32Decode(text), bytes.count >= 10 else { return nil }
            secret = bytes
        }
    }
}

public enum TOTP {
    public static func base32Decode(_ input: String) -> [UInt8]? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        let cleaned = input.uppercased().filter { !$0.isWhitespace && $0 != "=" && $0 != "-" }
        guard !cleaned.isEmpty else { return nil }
        var bits = 0, value = 0
        var out: [UInt8] = []
        for ch in cleaned {
            guard let idx = alphabet.firstIndex(of: ch) else { return nil }
            value = (value << 5) | idx
            bits += 5
            if bits >= 8 {
                bits -= 8
                out.append(UInt8((value >> bits) & 0xff))
            }
            value &= 0xffff
        }
        return out
    }

    public static func code(_ config: TOTPConfig, at date: Date = Date()) -> String {
        var counter = UInt64(floor(date.timeIntervalSince1970 / Double(config.period))).bigEndian
        let message = withUnsafeBytes(of: &counter) { Array($0) }
        let (alg, len): (CCHmacAlgorithm, Int) = switch config.algorithm {
        case .sha1: (CCHmacAlgorithm(kCCHmacAlgSHA1), Int(CC_SHA1_DIGEST_LENGTH))
        case .sha256: (CCHmacAlgorithm(kCCHmacAlgSHA256), Int(CC_SHA256_DIGEST_LENGTH))
        case .sha512: (CCHmacAlgorithm(kCCHmacAlgSHA512), Int(CC_SHA512_DIGEST_LENGTH))
        }
        var mac = [UInt8](repeating: 0, count: len)
        CCHmac(alg, config.secret, config.secret.count, message, message.count, &mac)
        let offset = Int(mac[len - 1] & 0x0f)
        let binary = (UInt32(mac[offset] & 0x7f) << 24) | (UInt32(mac[offset + 1]) << 16)
            | (UInt32(mac[offset + 2]) << 8) | UInt32(mac[offset + 3])
        var mod: UInt32 = 1
        for _ in 0..<config.digits { mod *= 10 }
        let s = String(binary % mod)
        return String(repeating: "0", count: max(0, config.digits - s.count)) + s
    }

    /// Seconds left in the current period.
    public static func remaining(_ config: TOTPConfig, at date: Date = Date()) -> Int {
        config.period - Int(date.timeIntervalSince1970) % config.period
    }

    private static let builtinPrompts = [
        #"^\[OTP Code\]:\s*$"#,
        #"^\[MFA auth\]:\s*$"#,
        #"^Verification code:\s*$"#,
        #"(?i)(one[- ]time|otp|totp|authenticator|verification|2fa|mfa|google).*(code|password|token)"#,
        #"(?i)^\s*(token|passcode|otp)\s*:?\s*$"#,
    ]
    /// SMS / email / menus must never be auto-answered.
    private static let nonTotp = #"(?i)(sms|e-?mail|text message|phone|call me|push|select|choose|menu|\[y/n\]|yes/no|password for|new password)"#

    /// Whether a keyboard-interactive prompt asks for a TOTP code.
    public static func isTotpPrompt(_ prompt: String, extraPattern: String? = nil) -> Bool {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 1024 else { return false }
        if text.range(of: nonTotp, options: .regularExpression) != nil { return false }
        if let extra = extraPattern, !extra.isEmpty, extra.count <= 200,
           text.range(of: extra, options: .regularExpression) != nil { return true }
        return builtinPrompts.contains { text.range(of: $0, options: .regularExpression) != nil }
    }
}
