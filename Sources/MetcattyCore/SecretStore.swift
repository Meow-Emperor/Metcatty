// Metcatty — GPL-3.0-or-later.
// Secrets live in the macOS Keychain, never in vault.json.
import Foundation
import Security

public enum SecretKey: Hashable, Sendable {
    case hostPassword(hostId: String)
    case keyPrivate(keyId: String)
    case keyPassphrase(keyId: String)
    case identityPassword(identityId: String)
    case aiApiKey
    /// otpauth://totp/... URI (holds the TOTP secret).
    case hostTotp(hostId: String)
    /// Password for the host's HTTP / SOCKS5 proxy.
    case proxyPassword(hostId: String)

    public var account: String {
        switch self {
        case .hostTotp(let id): "host.\(id).totp"
        case .proxyPassword(let id): "host.\(id).proxyPassword"
        case .hostPassword(let id): "host.\(id).password"
        case .keyPrivate(let id): "key.\(id).private"
        case .keyPassphrase(let id): "key.\(id).passphrase"
        case .identityPassword(let id): "identity.\(id).password"
        case .aiApiKey: "ai.apiKey"
        }
    }
}

public protocol SecretStore: AnyObject, Sendable {
    func get(_ key: SecretKey) -> String?
    func set(_ value: String?, for key: SecretKey) throws
}

public enum SecretStoreError: Error, LocalizedError {
    case keychain(OSStatus)
    public var errorDescription: String? {
        switch self {
        case .keychain(let s):
            let msg = SecCopyErrorMessageString(s, nil) as String? ?? "unknown"
            return "Keychain error \(s): \(msg)"
        }
    }
}

/// Generic-password items under one service. Values are cached in memory
/// after first read so the Keychain is not hit repeatedly per connection.
public final class KeychainSecretStore: SecretStore, @unchecked Sendable {
    public let service: String
    private var cache: [String: String] = [:]
    private let lock = NSLock()

    public init(service: String = "app.metcatty.vault") {
        self.service = service
    }

    public func get(_ key: SecretKey) -> String? {
        lock.lock(); defer { lock.unlock() }
        if let cached = cache[key.account] { return cached }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data,
              let str = String(data: data, encoding: .utf8) else { return nil }
        cache[key.account] = str
        return str
    }

    public func set(_ value: String?, for key: SecretKey) throws {
        lock.lock(); defer { lock.unlock() }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.account,
        ]
        guard let value, !value.isEmpty else {
            let status = SecItemDelete(base as CFDictionary)
            cache.removeValue(forKey: key.account)
            if status != errSecSuccess && status != errSecItemNotFound { throw SecretStoreError.keychain(status) }
            return
        }
        let data = Data(value.utf8)
        var status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = base
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            add[kSecAttrLabel as String] = "Metcatty: \(key.account)"
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw SecretStoreError.keychain(status) }
        cache[key.account] = value
    }
}

/// For tests and previews.
public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private var values: [String: String] = [:]
    private let lock = NSLock()
    public init() {}
    public func get(_ key: SecretKey) -> String? {
        lock.lock(); defer { lock.unlock() }
        return values[key.account]
    }
    public func set(_ value: String?, for key: SecretKey) throws {
        lock.lock(); defer { lock.unlock() }
        values[key.account] = (value?.isEmpty ?? true) ? nil : value
    }
}
