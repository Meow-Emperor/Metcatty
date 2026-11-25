// Metcatty — derived from Netcatty (domain/models/connection.ts), GPL-3.0-or-later.
//
// Persisted models are a subset of Netcatty's shapes so that a Netcatty
// SyncPayload can be decoded directly. Every field is decoded leniently:
// unknown keys are ignored and missing keys fall back to defaults.
//
// Secrets (host passwords, private keys, passphrases, identity passwords)
// are NOT stored in these models on disk; they live in the macOS Keychain
// via `SecretStore`. See `SecretKey`.
import Foundation

// MARK: - Lenient decoding helpers

extension KeyedDecodingContainer {
    func lenient<T: Decodable>(_ type: T.Type, _ key: Key) -> T? {
        (try? decodeIfPresent(type, forKey: key)) ?? nil
    }

    /// Netcatty stores timestamps / ports as JS numbers which may arrive as
    /// floating-point values; accept both.
    func lenientInt(_ key: Key) -> Int? {
        if let v = lenient(Int.self, key) { return v }
        if let d = lenient(Double.self, key), d.isFinite { return Int(d) }
        if let s = lenient(String.self, key) { return Int(s) }
        return nil
    }

    func lenientDouble(_ key: Key) -> Double? {
        if let d = lenient(Double.self, key) { return d }
        if let s = lenient(String.self, key) { return Double(s) }
        return nil
    }
}

public enum HostProtocol: String, Codable, Sendable, CaseIterable, Identifiable {
    case ssh, local, telnet, mosh, et, serial
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .ssh: "SSH"
        case .local: "Local"
        case .telnet: "Telnet"
        case .mosh: "Mosh"
        case .et: "EternalTerminal"
        case .serial: "Serial"
        }
    }
}

public enum HostAuthMethod: String, Codable, Sendable, CaseIterable, Identifiable {
    case auto, password, key, certificate
    public var id: String { rawValue }
}

public struct EnvVar: Codable, Hashable, Sendable {
    public var name: String
    public var value: String
    public init(name: String, value: String) { self.name = name; self.value = value }
}

public struct HostChainConfig: Codable, Hashable, Sendable {
    /// Ordered jump-host ids; first = closest to the client.
    public var hostIds: [String]
    public init(hostIds: [String]) { self.hostIds = hostIds }
}

public struct ProxyConfig: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case http, socks5, command }
    public var type: Kind
    public var host: String
    public var port: Int
    public var command: String?
    public var username: String?
    public init(type: Kind, host: String, port: Int, command: String? = nil, username: String? = nil) {
        self.type = type; self.host = host; self.port = port; self.command = command; self.username = username
    }
}

public struct SftpBookmark: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var path: String
    public var label: String
    public init(id: String = UUID().uuidString, path: String, label: String) {
        self.id = id; self.path = path; self.label = label
    }
}

/// Per-host TOTP authenticator (Netcatty `HostTotpConfig`). The otpauth URI
/// (which holds the secret) lives in the Keychain under `SecretKey.hostTotp`.
public struct HostTotpConfig: Codable, Hashable, Sendable {
    /// Defaults to true: answer matching keyboard-interactive prompts automatically.
    public var autoSubmit: Bool?
    /// Extra regular expression matched against the keyboard-interactive prompt.
    public var promptPattern: String?
    public init(autoSubmit: Bool? = nil, promptPattern: String? = nil) {
        self.autoSubmit = autoSubmit; self.promptPattern = promptPattern
    }
}

// MARK: - Host

public struct Host: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var label: String
    public var hostname: String
    public var port: Int?
    public var username: String
    public var identityId: String?
    /// Group path, `/`-separated (e.g. "prod/db").
    public var group: String?
    public var tags: [String]
    public var os: String
    public var `protocol`: HostProtocol?
    /// Reference to an `SSHKey.id`.
    public var identityFileId: String?
    public var identityFilePaths: [String]?
    public var savePassword: Bool?
    public var authMethod: HostAuthMethod?
    public var useSshAgent: Bool?
    public var agentForwarding: Bool?
    public var startupCommand: String?
    public var hostChain: HostChainConfig?
    public var proxyConfig: ProxyConfig?
    public var environmentVariables: [EnvVar]?
    public var charset: String?
    public var theme: String?
    public var fontFamily: String?
    public var fontSize: Double?
    public var keepaliveInterval: Int?
    public var legacyAlgorithms: Bool?
    public var sftpBookmarks: [SftpBookmark]?
    public var distro: String?
    public var pinned: Bool?
    public var lastConnectedAt: Double?
    public var createdAt: Double?
    public var localShell: String?
    public var localShellArgs: [String]?
    public var localStartDir: String?
    public var notes: String?
    public var order: Double?
    /// Prefer keyboard-interactive before password (MFA / PAM hosts).
    public var requiresMfa: Bool?
    public var totp: HostTotpConfig?

    public init(
        id: String = UUID().uuidString,
        label: String,
        hostname: String,
        port: Int? = 22,
        username: String = "",
        group: String? = nil,
        tags: [String] = [],
        protocol proto: HostProtocol = .ssh
    ) {
        self.id = id
        self.label = label
        self.hostname = hostname
        self.port = port
        self.username = username
        self.group = group
        self.tags = tags
        self.os = "linux"
        self.protocol = proto
        self.createdAt = Date().timeIntervalSince1970 * 1000
    }

    public var effectiveProtocol: HostProtocol { self.protocol ?? .ssh }
    public var effectivePort: Int { port ?? (effectiveProtocol == .telnet ? 23 : 22) }
    public var displayName: String { label.isEmpty ? hostname : label }
    /// "user@host:port" summary used in lists.
    public var addressSummary: String {
        let userPart = username.isEmpty ? "" : "\(username)@"
        let portPart = effectivePort == 22 ? "" : ":\(effectivePort)"
        return "\(userPart)\(hostname)\(portPart)"
    }

    enum CodingKeys: String, CodingKey {
        case id, label, hostname, port, username, identityId, group, tags, os
        case `protocol`, identityFileId, identityFilePaths, savePassword, authMethod
        case useSshAgent, agentForwarding, startupCommand, hostChain, proxyConfig
        case environmentVariables, charset, theme, fontFamily, fontSize, keepaliveInterval
        case legacyAlgorithms, sftpBookmarks, distro, pinned, lastConnectedAt, createdAt
        case localShell, localShellArgs, localStartDir, notes, order, requiresMfa, totp
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lenient(String.self, .id) ?? UUID().uuidString
        hostname = c.lenient(String.self, .hostname) ?? ""
        label = c.lenient(String.self, .label) ?? hostname
        port = c.lenientInt(.port)
        username = c.lenient(String.self, .username) ?? ""
        identityId = c.lenient(String.self, .identityId)
        group = c.lenient(String.self, .group).flatMap { $0.isEmpty ? nil : $0 }
        tags = c.lenient([String].self, .tags) ?? []
        os = c.lenient(String.self, .os) ?? "linux"
        // Unknown / plugin protocols decode as nil (treated as SSH).
        `protocol` = c.lenient(String.self, .protocol).flatMap(HostProtocol.init(rawValue:))
        identityFileId = c.lenient(String.self, .identityFileId)
        identityFilePaths = c.lenient([String].self, .identityFilePaths)
        savePassword = c.lenient(Bool.self, .savePassword)
        authMethod = c.lenient(String.self, .authMethod).flatMap(HostAuthMethod.init(rawValue:))
        useSshAgent = c.lenient(Bool.self, .useSshAgent)
        agentForwarding = c.lenient(Bool.self, .agentForwarding)
        startupCommand = c.lenient(String.self, .startupCommand)
        hostChain = c.lenient(HostChainConfig.self, .hostChain)
        proxyConfig = c.lenient(ProxyConfig.self, .proxyConfig)
        environmentVariables = c.lenient([EnvVar].self, .environmentVariables)
        charset = c.lenient(String.self, .charset)
        theme = c.lenient(String.self, .theme)
        fontFamily = c.lenient(String.self, .fontFamily)
        fontSize = c.lenientDouble(.fontSize)
        keepaliveInterval = c.lenientInt(.keepaliveInterval)
        legacyAlgorithms = c.lenient(Bool.self, .legacyAlgorithms)
        sftpBookmarks = c.lenient([SftpBookmark].self, .sftpBookmarks)
        distro = c.lenient(String.self, .distro)
        pinned = c.lenient(Bool.self, .pinned)
        lastConnectedAt = c.lenientDouble(.lastConnectedAt)
        createdAt = c.lenientDouble(.createdAt)
        localShell = c.lenient(String.self, .localShell)
        localShellArgs = c.lenient([String].self, .localShellArgs)
        localStartDir = c.lenient(String.self, .localStartDir)
        notes = c.lenient(String.self, .notes)
        order = c.lenientDouble(.order)
        requiresMfa = c.lenient(Bool.self, .requiresMfa)
        totp = c.lenient(HostTotpConfig.self, .totp)
    }
}

// MARK: - Keys & identities

public enum KeyType: String, Codable, Sendable, CaseIterable {
    case rsa = "RSA"
    case ecdsa = "ECDSA"
    case ed25519 = "ED25519"
    case ed25519SK = "ED25519-SK"
    case ecdsaSK = "ECDSA-SK"
}

public struct SSHKey: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var label: String
    public var type: KeyType
    public var keySize: Int?
    public var publicKey: String?
    public var certificate: String?
    public var savePassphrase: Bool?
    public var source: String
    public var category: String
    public var created: Double
    public var filePath: String?

    public init(id: String = UUID().uuidString, label: String, type: KeyType, publicKey: String? = nil, source: String = "imported") {
        self.id = id
        self.label = label
        self.type = type
        self.publicKey = publicKey
        self.source = source
        self.category = "key"
        self.created = Date().timeIntervalSince1970 * 1000
    }

    enum CodingKeys: String, CodingKey {
        case id, label, type, keySize, publicKey, certificate, savePassphrase, source, category, created, filePath
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lenient(String.self, .id) ?? UUID().uuidString
        label = c.lenient(String.self, .label) ?? "Key"
        type = c.lenient(String.self, .type).flatMap(KeyType.init(rawValue:)) ?? .ed25519
        keySize = c.lenientInt(.keySize)
        publicKey = c.lenient(String.self, .publicKey)
        certificate = c.lenient(String.self, .certificate)
        savePassphrase = c.lenient(Bool.self, .savePassphrase)
        source = c.lenient(String.self, .source) ?? "imported"
        category = c.lenient(String.self, .category) ?? "key"
        created = c.lenientDouble(.created) ?? Date().timeIntervalSince1970 * 1000
        filePath = c.lenient(String.self, .filePath)
    }
}

public struct Identity: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var label: String
    public var username: String
    /// password | key | certificate
    public var authMethod: String
    public var keyId: String?
    public var created: Double

    public init(id: String = UUID().uuidString, label: String, username: String, authMethod: String = "password", keyId: String? = nil) {
        self.id = id; self.label = label; self.username = username
        self.authMethod = authMethod; self.keyId = keyId
        self.created = Date().timeIntervalSince1970 * 1000
    }

    enum CodingKeys: String, CodingKey { case id, label, username, authMethod, keyId, created }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lenient(String.self, .id) ?? UUID().uuidString
        label = c.lenient(String.self, .label) ?? ""
        username = c.lenient(String.self, .username) ?? ""
        authMethod = c.lenient(String.self, .authMethod) ?? "password"
        keyId = c.lenient(String.self, .keyId)
        created = c.lenientDouble(.created) ?? Date().timeIntervalSince1970 * 1000
    }
}

// MARK: - Snippets

public struct Snippet: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var label: String
    public var command: String
    public var tags: [String]?
    public var package: String?
    public var noAutoRun: Bool?
    public var description: String?
    public var order: Double?

    public init(id: String = UUID().uuidString, label: String, command: String) {
        self.id = id; self.label = label; self.command = command
    }

    enum CodingKeys: String, CodingKey { case id, label, command, tags, package, noAutoRun, description, order }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lenient(String.self, .id) ?? UUID().uuidString
        label = c.lenient(String.self, .label) ?? ""
        command = c.lenient(String.self, .command) ?? ""
        tags = c.lenient([String].self, .tags)
        package = c.lenient(String.self, .package)
        noAutoRun = c.lenient(Bool.self, .noAutoRun)
        description = c.lenient(String.self, .description)
        order = c.lenientDouble(.order)
    }
}

// MARK: - Groups

/// Per-group connection defaults; hosts inherit unset values.
public struct GroupConfig: Codable, Hashable, Sendable {
    public var path: String
    public var notes: String?
    public var username: String?
    public var port: Int?
    public var identityId: String?
    public var identityFileId: String?
    public var authMethod: HostAuthMethod?
    public var hostChain: HostChainConfig?
    public var startupCommand: String?
    public var agentForwarding: Bool?

    public init(path: String) { self.path = path }

    enum CodingKeys: String, CodingKey {
        case path, notes, username, port, identityId, identityFileId, authMethod, hostChain, startupCommand, agentForwarding
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = c.lenient(String.self, .path) ?? ""
        notes = c.lenient(String.self, .notes)
        username = c.lenient(String.self, .username)
        port = c.lenientInt(.port)
        identityId = c.lenient(String.self, .identityId)
        identityFileId = c.lenient(String.self, .identityFileId)
        authMethod = c.lenient(String.self, .authMethod).flatMap(HostAuthMethod.init(rawValue:))
        hostChain = c.lenient(HostChainConfig.self, .hostChain)
        startupCommand = c.lenient(String.self, .startupCommand)
        agentForwarding = c.lenient(Bool.self, .agentForwarding)
    }
}

// MARK: - Known hosts

public struct KnownHost: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var hostname: String
    public var port: Int
    /// ssh-ed25519, ecdsa-sha2-nistp256, ssh-rsa, ...
    public var keyType: String
    /// Base64 public key blob (OpenSSH wire format) or a fingerprint for
    /// entries imported from Netcatty that only kept the fingerprint.
    public var publicKey: String
    /// SHA256 fingerprint without the `SHA256:` prefix.
    public var fingerprint: String?
    public var discoveredAt: Double
    public var lastSeen: Double?

    public init(hostname: String, port: Int, keyType: String, publicKey: String, fingerprint: String?) {
        self.id = UUID().uuidString
        self.hostname = hostname
        self.port = port
        self.keyType = keyType
        self.publicKey = publicKey
        self.fingerprint = fingerprint
        self.discoveredAt = Date().timeIntervalSince1970 * 1000
    }

    enum CodingKeys: String, CodingKey { case id, hostname, port, keyType, publicKey, fingerprint, discoveredAt, lastSeen }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lenient(String.self, .id) ?? UUID().uuidString
        hostname = c.lenient(String.self, .hostname) ?? ""
        port = c.lenientInt(.port) ?? 22
        keyType = c.lenient(String.self, .keyType) ?? ""
        publicKey = c.lenient(String.self, .publicKey) ?? ""
        fingerprint = c.lenient(String.self, .fingerprint)
        discoveredAt = c.lenientDouble(.discoveredAt) ?? Date().timeIntervalSince1970 * 1000
        lastSeen = c.lenientDouble(.lastSeen)
    }
}

// MARK: - Vault snapshot (on-disk format, secrets stripped)

public struct VaultSnapshot: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public var version: Int
    public var hosts: [Host]
    public var keys: [SSHKey]
    public var identities: [Identity]
    public var snippets: [Snippet]
    public var customGroups: [String]
    public var groupConfigs: [GroupConfig]
    public var knownHosts: [KnownHost]
    public var portForwardingRules: [PortForwardingRule]

    public init(
        hosts: [Host] = [], keys: [SSHKey] = [], identities: [Identity] = [], snippets: [Snippet] = [],
        customGroups: [String] = [], groupConfigs: [GroupConfig] = [], knownHosts: [KnownHost] = [],
        portForwardingRules: [PortForwardingRule] = []
    ) {
        self.version = Self.currentVersion
        self.hosts = hosts; self.keys = keys; self.identities = identities; self.snippets = snippets
        self.customGroups = customGroups; self.groupConfigs = groupConfigs; self.knownHosts = knownHosts
        self.portForwardingRules = portForwardingRules
    }

    enum CodingKeys: String, CodingKey {
        case version, hosts, keys, identities, snippets, customGroups, groupConfigs, knownHosts, portForwardingRules
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = c.lenientInt(.version) ?? Self.currentVersion
        hosts = c.lenient([Host].self, .hosts) ?? []
        keys = c.lenient([SSHKey].self, .keys) ?? []
        identities = c.lenient([Identity].self, .identities) ?? []
        snippets = c.lenient([Snippet].self, .snippets) ?? []
        customGroups = c.lenient([String].self, .customGroups) ?? []
        groupConfigs = c.lenient([GroupConfig].self, .groupConfigs) ?? []
        knownHosts = c.lenient([KnownHost].self, .knownHosts) ?? []
        portForwardingRules = c.lenient([PortForwardingRule].self, .portForwardingRules) ?? []
    }
}
