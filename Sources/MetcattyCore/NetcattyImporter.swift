// Metcatty — GPL-3.0-or-later.
//
// Imports Netcatty data:
//   * local vault backups (~/Library/Application Support/netcatty/vault-backups/*.json)
//     with `payloadEncoding` = "safeStorage-v1" | "plain-json-v1"
//   * raw SyncPayload JSON (cloud-sync / manual export)
// Secret fields may additionally be wrapped as `enc:v1:<base64 safeStorage blob>`
// (see Netcatty electron/bridges/credentialBridge.cjs).
import CommonCrypto
import Foundation
import Security

public struct ImportResult: Sendable {
    public var snapshot: VaultSnapshot
    public var secrets: [SecretKey: String]
    public var warnings: [String]
}

public enum NetcattyImportError: Error, LocalizedError {
    case notJSON
    case unsupportedFormat
    case unsupportedEncoding(String)
    case safeStorageKeyUnavailable
    case decryptFailed

    public var errorDescription: String? {
        switch self {
        case .notJSON: String(localized: "File is not valid JSON.")
        case .unsupportedFormat: String(localized: "Not a Netcatty backup or SyncPayload file.")
        case .unsupportedEncoding(let e): String(localized: "Unsupported Netcatty backup encoding: \(e)")
        case .safeStorageKeyUnavailable: String(localized: "Could not read the “netcatty Safe Storage” Keychain item. Allow Metcatty access when macOS asks, or export a plain JSON from Netcatty.")
        case .decryptFailed: String(localized: "Failed to decrypt Netcatty data (wrong Safe Storage key?).")
        }
    }
}

// MARK: - Electron safeStorage (macOS OSCrypt v10)

/// Electron `safeStorage` on macOS: key = PBKDF2-SHA1(password from Keychain,
/// salt "saltysalt", 1003 iterations, 16 bytes); AES-128-CBC, IV = 16 spaces,
/// PKCS#7; ciphertext prefixed with ASCII "v10".
public struct ElectronSafeStorage: Sendable {
    private let key: Data

    public init(password: String) {
        var derived = Data(count: kCCKeySizeAES128)
        let salt = Array("saltysalt".utf8)
        let pw = Array(password.utf8)
        _ = derived.withUnsafeMutableBytes { out in
            CCKeyDerivationPBKDF(
                CCPBKDFAlgorithm(kCCPBKDF2), pw.map { Int8(bitPattern: $0) }, pw.count,
                salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003,
                out.bindMemory(to: UInt8.self).baseAddress, kCCKeySizeAES128
            )
        }
        key = derived
    }

    /// Reads the Electron Safe Storage password of an app from the login
    /// Keychain. macOS will prompt the user to allow access.
    public static func readKeychainPassword(service: String = "netcatty Safe Storage", account: String = "netcatty Key") -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func decrypt(_ blob: Data) throws -> Data {
        let prefix = Data("v10".utf8)
        guard blob.count > prefix.count, blob.prefix(3) == prefix else { throw NetcattyImportError.decryptFailed }
        let cipher = blob.dropFirst(3)
        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
        var out = Data(count: cipher.count + kCCBlockSizeAES128)
        var outLen = 0
        let outCapacity = out.count
        let status = out.withUnsafeMutableBytes { outPtr in
            cipher.withUnsafeBytes { inPtr in
                iv.withUnsafeBytes { ivPtr in
                    key.withUnsafeBytes { keyPtr in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                keyPtr.baseAddress, key.count, ivPtr.baseAddress,
                                inPtr.baseAddress, cipher.count,
                                outPtr.baseAddress, outCapacity, &outLen)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw NetcattyImportError.decryptFailed }
        return out.prefix(outLen)
    }

    /// Test helper / round-trip support.
    public func encrypt(_ plain: Data) throws -> Data {
        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
        var out = Data(count: plain.count + kCCBlockSizeAES128)
        var outLen = 0
        let outCapacity = out.count
        let status = out.withUnsafeMutableBytes { outPtr in
            plain.withUnsafeBytes { inPtr in
                iv.withUnsafeBytes { ivPtr in
                    key.withUnsafeBytes { keyPtr in
                        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                keyPtr.baseAddress, key.count, ivPtr.baseAddress,
                                inPtr.baseAddress, plain.count,
                                outPtr.baseAddress, outCapacity, &outLen)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw NetcattyImportError.decryptFailed }
        return Data("v10".utf8) + out.prefix(outLen)
    }
}

// MARK: - Importer

public struct NetcattyImporter {
    /// Lazily supplies the safeStorage helper (reading the Keychain prompts
    /// the user, so only do it when encrypted data is actually present).
    public var safeStorageProvider: () -> ElectronSafeStorage?

    public init(safeStorageProvider: @escaping () -> ElectronSafeStorage? = {
        ElectronSafeStorage.readKeychainPassword().map(ElectronSafeStorage.init(password:))
    }) {
        self.safeStorageProvider = safeStorageProvider
    }

    public static var defaultBackupDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("netcatty/vault-backups", isDirectory: true)
    }

    /// Newest local Netcatty vault backup, if any.
    public static func latestLocalBackup(in dir: URL = defaultBackupDirectory) -> URL? {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files
            .filter { $0.lastPathComponent.hasPrefix("vault-backup-") && $0.pathExtension == "json" }
            .max { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da < db
            }
    }

    public func importFile(at url: URL) throws -> ImportResult {
        try importData(Data(contentsOf: url))
    }

    public func importData(_ data: Data) throws -> ImportResult {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw NetcattyImportError.notJSON }
        var cachedStorage: ElectronSafeStorage??
        func storage() throws -> ElectronSafeStorage {
            if cachedStorage == nil { cachedStorage = .some(safeStorageProvider()) }
            guard let s = cachedStorage! else { throw NetcattyImportError.safeStorageKeyUnavailable }
            return s
        }

        let payload: [String: Any]
        if let encoding = root["payloadEncoding"] as? String, let payloadData = root["payloadData"] as? String {
            let json: Data
            switch encoding {
            case "safeStorage-v1":
                guard let blob = Data(base64Encoded: payloadData) else { throw NetcattyImportError.decryptFailed }
                json = try storage().decrypt(blob)
            case "plain-json-v1":
                json = Data(payloadData.utf8)
            default:
                throw NetcattyImportError.unsupportedEncoding(encoding)
            }
            guard let obj = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else { throw NetcattyImportError.decryptFailed }
            payload = obj
        } else if root["hosts"] != nil || root["keys"] != nil {
            payload = root
        } else if let inner = root["payload"] as? [String: Any] {
            payload = inner
        } else {
            throw NetcattyImportError.unsupportedFormat
        }
        return try convert(payload: payload, storage: storage)
    }

    private func convert(payload: [String: Any], storage: () throws -> ElectronSafeStorage) throws -> ImportResult {
        var warnings: [String] = []
        var secrets: [SecretKey: String] = [:]

        func decodeArray<T: Decodable>(_ key: String, as: T.Type) -> [T] {
            guard let arr = payload[key] as? [Any],
                  let data = try? JSONSerialization.data(withJSONObject: arr),
                  let out = try? JSONDecoder().decode([T].self, from: data) else { return [] }
            return out
        }
        func secret(_ raw: Any?, label: String) -> String? {
            guard let s = raw as? String, !s.isEmpty else { return nil }
            guard s.hasPrefix("enc:v1:") else { return s }
            do {
                guard let blob = Data(base64Encoded: String(s.dropFirst("enc:v1:".count))) else { throw NetcattyImportError.decryptFailed }
                return String(data: try storage().decrypt(blob), encoding: .utf8)
            } catch {
                warnings.append(String(localized: "Could not decrypt \(label): \(error.localizedDescription)"))
                return nil
            }
        }

        let rawHosts = payload["hosts"] as? [[String: Any]] ?? []
        var hosts = decodeArray("hosts", as: Host.self)
        // Skip plugin protocols (not supported) but keep everything else.
        let skippedPlugin = rawHosts.filter { ($0["protocol"] as? String)?.hasPrefix("plugin:") == true }.compactMap { $0["id"] as? String }
        if !skippedPlugin.isEmpty {
            hosts.removeAll { skippedPlugin.contains($0.id) }
            warnings.append(String(localized: "Skipped \(skippedPlugin.count) plugin-protocol host(s)."))
        }
        for raw in rawHosts {
            guard let id = raw["id"] as? String else { continue }
            if let pw = secret(raw["password"], label: "password of host \(raw["label"] as? String ?? id)") {
                secrets[.hostPassword(hostId: id)] = pw
            }
            if let totp = raw["totp"] as? [String: Any],
               let uri = secret(totp["uri"], label: "TOTP of host \(raw["label"] as? String ?? id)") {
                secrets[.hostTotp(hostId: id)] = uri
            }
            if let proxy = raw["proxyConfig"] as? [String: Any],
               let pw = secret(proxy["password"], label: "proxy password of host \(raw["label"] as? String ?? id)") {
                secrets[.proxyPassword(hostId: id)] = pw
            }
        }

        let keys = decodeArray("keys", as: SSHKey.self)
        for raw in payload["keys"] as? [[String: Any]] ?? [] {
            guard let id = raw["id"] as? String else { continue }
            let name = raw["label"] as? String ?? id
            if let pk = secret(raw["privateKey"], label: "private key \(name)") { secrets[.keyPrivate(keyId: id)] = pk }
            if let pp = secret(raw["passphrase"], label: "passphrase of key \(name)") { secrets[.keyPassphrase(keyId: id)] = pp }
        }

        let identities = decodeArray("identities", as: Identity.self)
        for raw in payload["identities"] as? [[String: Any]] ?? [] {
            guard let id = raw["id"] as? String else { continue }
            if let pw = secret(raw["password"], label: "password of identity \(raw["label"] as? String ?? id)") {
                secrets[.identityPassword(identityId: id)] = pw
            }
        }

        let snapshot = VaultSnapshot(
            hosts: hosts,
            keys: keys,
            identities: identities,
            snippets: decodeArray("snippets", as: Snippet.self),
            customGroups: (payload["customGroups"] as? [String] ?? []).map(GroupTree.normalize).filter { !$0.isEmpty },
            groupConfigs: decodeArray("groupConfigs", as: GroupConfig.self),
            knownHosts: decodeArray("knownHosts", as: KnownHost.self),
            portForwardingRules: decodeArray("portForwardingRules", as: PortForwardingRule.self)
        )
        return ImportResult(snapshot: snapshot, secrets: secrets, warnings: warnings)
    }
}
