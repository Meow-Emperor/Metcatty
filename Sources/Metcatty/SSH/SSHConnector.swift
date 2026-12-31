// Metcatty — GPL-3.0-or-later.
// SSH connection setup: credential resolution (host → identity → group
// defaults, as in Netcatty), jump-host chains, proxies, keepalive and
// known_hosts (TOFU) verification. Key formats live in SSHKeyFormats.swift,
// the authentication order in SSHAuth.swift.
import Citadel
import Crypto
import Foundation
import MetcattyCore
import NIOCore
import NIOSSH

enum SSHConnectError: LocalizedError {
    case hostKeyRejected(String)
    case unsupportedKey(String)
    case jumpHostMissing(String)
    case jumpLoop
    case cancelled
    case timeout(String)
    case noCertificate

    var errorDescription: String? {
        switch self {
        case .hostKeyRejected(let h): String(localized: "Host key for \(h) was rejected.")
        case .unsupportedKey(let r): String(localized: "Unsupported private key: \(r)")
        case .jumpHostMissing(let id): String(localized: "Jump host \(id) no longer exists in the vault.")
        case .jumpLoop: String(localized: "Jump host chain contains a loop.")
        case .cancelled: String(localized: "Cancelled.")
        case .timeout(let h): String(localized: "Timed out while connecting to \(h).")
        case .noCertificate: String(localized: "Certificate authentication is selected, but no key with a usable certificate is configured.")
        }
    }
}

/// UI callbacks the connector needs (all answered on the main actor).
@MainActor
protocol SSHInteraction: AnyObject {
    /// Unknown or changed host key. Return true to trust (and save) it.
    func confirmHostKey(_ check: HostKeyCheck) async -> Bool
    /// Ask for a password when none is saved. nil = cancel.
    func askPassword(host: String, username: String) async -> String?
    /// keyboard-interactive (RFC 4256) round. Return one answer per prompt, nil = cancel.
    func answerKeyboardInteractive(_ challenge: KeyboardInteractiveChallenge) async -> [String]?
}

/// One SSH_MSG_USERAUTH_INFO_REQUEST, as shown to the user.
struct KeyboardInteractiveChallenge: Sendable {
    struct Prompt: Sendable, Hashable {
        var text: String
        /// false = secret input (SecureField).
        var echo: Bool
        /// Pre-filled answer (e.g. a generated TOTP code); the user can edit it.
        var suggested: String?
    }
    var hostname: String
    var username: String
    var name: String
    var instruction: String
    var prompts: [Prompt]
}

struct HostKeyCheck: Sendable {
    enum Kind: Sendable { case unknown, changed(oldFingerprint: String) }
    var hostname: String
    var port: Int
    var keyType: String
    var publicKeyBase64: String
    var fingerprint: String
    var kind: Kind
}

/// Live connection; jump clients stay open as long as the target client.
final class SSHConnection: @unchecked Sendable {
    let client: SSHClient
    private let hops: [SSHClient]

    init(client: SSHClient, hops: [SSHClient]) {
        self.client = client
        self.hops = hops
    }

    func close() async {
        try? await client.close()
        for hop in hops.reversed() { try? await hop.close() }
    }
}


final class KnownHostsValidator: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    let hostname: String
    let port: Int
    let decide: @Sendable (_ keyType: String, _ base64: String) async -> Bool

    init(hostname: String, port: Int, decide: @escaping @Sendable (String, String) async -> Bool) {
        self.hostname = hostname
        self.port = port
        self.decide = decide
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let parts = String(openSSHPublicKey: hostKey).split(separator: " ")
        guard parts.count >= 2 else {
            validationCompletePromise.fail(SSHConnectError.hostKeyRejected(hostname))
            return
        }
        let keyType = String(parts[0]), b64 = String(parts[1])
        let host = hostname
        Task {
            if await decide(keyType, b64) {
                validationCompletePromise.succeed(())
            } else {
                validationCompletePromise.fail(SSHConnectError.hostKeyRejected(host))
            }
        }
    }

    static func fingerprint(base64: String) -> String {
        guard let blob = Data(base64Encoded: base64) else { return "" }
        let digest = SHA256.hash(data: blob)
        return Data(digest).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }
}

@MainActor
final class SSHConnector {
    let vault: VaultStore
    weak var interaction: SSHInteraction?
    /// TCP connect + handshake timeout (seconds), from Settings → Connection.
    var connectTimeoutSeconds = 20
    /// Keepalive interval (seconds) for hosts that don't set their own; 0 = off.
    var defaultKeepaliveSeconds = 0

    init(vault: VaultStore, interaction: SSHInteraction?) {
        self.vault = vault
        self.interaction = interaction
    }

    /// Jump hosts in order (closest to client first), group default when the host has none.
    func jumpChain(for host: Host) throws -> [Host] {
        let ids = host.hostChain?.hostIds ?? vault.groupConfig(for: host.group)?.hostChain?.hostIds ?? []
        var seen: Set<String> = [host.id]
        return try ids.map { id in
            guard let h = vault.host(id: id) else { throw SSHConnectError.jumpHostMissing(id) }
            guard seen.insert(id).inserted else { throw SSHConnectError.jumpLoop }
            return h
        }
    }

    func connect(_ host: Host, progress: @escaping (String) -> Void) async throws -> SSHConnection {
        let hops = try jumpChain(for: host)
        let chain = hops + [host]
        let relay = ProgressRelay(progress)
        var clients: [SSHClient] = []
        do {
            for (index, hop) in chain.enumerated() {
                let port = effectivePort(hop)
                let watchdog = HandshakeWatchdog(timeout: connectTimeoutSeconds)
                defer { watchdog.finish() }
                var settings = try makeSettings(for: hop, watchdog: watchdog, relay: relay)
                let channelBox = ChannelBox()
                settings.onChannel = { channel in
                    watchdog.attach(channel)
                    channelBox.channel = channel
                }
                watchdog.start()

                let client: SSHClient
                do {
                    if let previous = clients.last {
                        progress(String(localized: "Connecting to \(hop.displayName) (\(hop.hostname):\(port)) via \(chain[index - 1].displayName)…"))
                        client = try await previous.jump(to: settings)
                    } else if let (proxy, owner) = proxyConfig(for: chain) {
                        progress(proxy.type == .command
                            ? String(localized: "Starting proxy command for \(hop.displayName)…")
                            : String(localized: "Connecting to \(hop.displayName) through proxy \(proxy.host):\(proxy.port)…"))
                        let (channel, handshake) = try await SSHProxyTransport.connect(
                            proxy: proxy,
                            password: vault.secrets.get(.proxyPassword(hostId: owner.id)),
                            targetHost: hop.hostname, targetPort: port,
                            timeout: connectTimeoutSeconds
                        )
                        settings.onChannel = { channel in
                            watchdog.attach(channel)
                            channelBox.channel = channel
                            handshake?.release()
                        }
                        do {
                            client = try await SSHClient.connect(on: channel, settings: settings)
                        } catch {
                            try? await channel.close()
                            throw error
                        }
                    } else {
                        progress(String(localized: "Connecting to \(hop.displayName) (\(hop.hostname):\(port))…"))
                        client = try await SSHClient.connect(to: settings)
                    }
                } catch {
                    if watchdog.timedOut { throw SSHConnectError.timeout(hop.displayName) }
                    throw error
                }
                clients.append(client)

                let keepalive = hop.keepaliveInterval ?? defaultKeepaliveSeconds
                if keepalive > 0, let channel = channelBox.channel {
                    SSHKeepalive.start(on: channel, interval: keepalive)
                }
            }
        } catch {
            for c in clients.reversed() { try? await c.close() }
            throw error
        }
        vault.markConnected(hostId: host.id)
        let target = clients.removeLast()
        return SSHConnection(client: target, hops: clients)
    }

    /// The proxy used to reach the first hop: its own, else the target host's.
    private func proxyConfig(for chain: [Host]) -> (ProxyConfig, Host)? {
        for candidate in [chain.first, chain.last].compactMap({ $0 }) {
            guard let p = candidate.proxyConfig else { continue }
            let usable = p.type == .command
                ? !(p.command ?? "").trimmingCharacters(in: .whitespaces).isEmpty
                : !p.host.isEmpty && p.port > 0
            if usable { return (p, candidate) }
        }
        return nil
    }

    func effectivePort(_ host: Host) -> Int {
        host.port ?? vault.groupConfig(for: host.group)?.port ?? 22
    }

    func username(for host: Host) -> String {
        let group = vault.groupConfig(for: host.group)
        let identity = vault.identity(id: host.identityId ?? group?.identityId)
        if !host.username.isEmpty { return host.username }
        if let u = identity?.username, !u.isEmpty { return u }
        if let u = group?.username, !u.isEmpty { return u }
        return NSUserName()
    }

    /// Saved password of the host or its identity; nil when the host is set
    /// to log in without passwords.
    func savedPassword(for host: Host) -> String? {
        let group = vault.groupConfig(for: host.group)
        let method = host.authMethod ?? group?.authMethod ?? .auto
        guard method == .auto || method == .password else { return nil }
        return vault.secrets.get(.hostPassword(hostId: host.id))
            ?? vault.identity(id: host.identityId ?? group?.identityId).flatMap { vault.secrets.get(.identityPassword(identityId: $0.id)) }
    }

    /// Public keys to offer: explicit vault key, identity key, key files, then
    /// the default ~/.ssh keys (auto mode only). Certificates come from the
    /// vault key or a `<key>-cert.pub` file next to it.
    private func collectKeys(for host: Host, authMethod: HostAuthMethod) throws -> [AuthKey] {
        let group = vault.groupConfig(for: host.group)
        let identity = vault.identity(id: host.identityId ?? group?.identityId)
        let legacyRSA = host.legacyAlgorithms == true
        var keys: [AuthKey] = []
        var errors: [String] = []

        func add(text: String, passphrase: String?, certificate: String?, label: String, reportErrors: Bool) {
            do {
                let key = try SSHKeyParser.parse(text, passphrase: passphrase)
                var cert: NIOSSHCertifiedPublicKey?
                if let certificate, !certificate.isEmpty {
                    do { cert = try SSHCertificateLoader.certificate(certificate, for: key) }
                    catch { errors.append("\(label) (certificate): \(error.localizedDescription)") }
                }
                keys.append(AuthKey(key: key, certificate: cert, label: label))
                if legacyRSA, cert == nil, SSHKeyParser.detectTypeName(text) == "ssh-rsa",
                   let sha1 = try? SSHKeyParser.parse(text, passphrase: passphrase, rsaHash: .sha1) {
                    keys.append(AuthKey(key: sha1, certificate: nil, label: label + " (ssh-rsa)"))
                }
            } catch {
                if reportErrors { errors.append("\(label): \(error.localizedDescription)") }
            }
        }

        var seenVaultKeys: Set<String> = []
        func addVaultKey(_ id: String?) {
            guard let id, seenVaultKeys.insert(id).inserted, let pem = vault.secrets.get(.keyPrivate(keyId: id)) else { return }
            let meta = vault.key(id: id)
            add(text: pem, passphrase: vault.secrets.get(.keyPassphrase(keyId: id)),
                certificate: meta?.certificate, label: meta?.label ?? id, reportErrors: true)
        }

        addVaultKey(host.identityFileId ?? group?.identityFileId)
        if identity?.authMethod != "password" { addVaultKey(identity?.keyId) }

        var paths = (host.identityFilePaths ?? []).map { (path: $0, explicit: true) }
        if keys.isEmpty && paths.isEmpty && authMethod == .auto {
            paths = ["~/.ssh/id_ed25519", "~/.ssh/id_ecdsa", "~/.ssh/id_rsa"].map { (path: $0, explicit: false) }
        }
        for entry in paths {
            let path = (entry.path as NSString).expandingTildeInPath
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
                if entry.explicit { errors.append(String(localized: "\(entry.path): file not readable")) }
                continue
            }
            let cert = try? String(contentsOfFile: path + "-cert.pub", encoding: .utf8)
            add(text: text, passphrase: nil, certificate: cert, label: (entry.path as NSString).lastPathComponent, reportErrors: entry.explicit)
        }

        if authMethod == .certificate {
            keys = keys.filter { $0.certificate != nil }
            if keys.isEmpty {
                if !errors.isEmpty { throw SSHConnectError.unsupportedKey(errors.joined(separator: "; ")) }
                throw SSHConnectError.noCertificate
            }
        }
        if authMethod == .key && keys.isEmpty && !errors.isEmpty && host.useSshAgent != true {
            throw SSHConnectError.unsupportedKey(errors.joined(separator: "; "))
        }
        // Certified keys first: a server that trusts the CA accepts them on the first try.
        return keys.filter { $0.certificate != nil } + keys.filter { $0.certificate == nil }
    }

    private func makeSettings(for host: Host, watchdog: HandshakeWatchdog, relay: ProgressRelay) throws -> SSHClientSettings {
        let group = vault.groupConfig(for: host.group)
        let user = username(for: host)
        let authMethod = host.authMethod ?? group?.authMethod ?? .auto
        let usesKeys = authMethod != .password
        let usesPassword = authMethod == .auto || authMethod == .password

        var options = MultiAuthDelegate.Options(username: user, hostname: host.hostname, keys: [])
        if usesKeys {
            options.keys = try collectKeys(for: host, authMethod: authMethod)
            if host.useSshAgent == true && authMethod != .certificate {
                options.agent = SSHAgentClient.fromEnvironment()
                if options.agent == nil { relay(SSHAgentError.unavailable.localizedDescription) }
            }
        }
        options.legacyRSA = host.legacyAlgorithms == true
        options.allowPassword = usesPassword
        if usesPassword {
            options.password = savedPassword(for: host)
        }
        options.preferKeyboardInteractive = host.requiresMfa == true
        if let uri = vault.secrets.get(.hostTotp(hostId: host.id)), let totp = TOTPConfig(uri: uri) {
            options.totp = totp
            options.totpPattern = host.totp?.promptPattern
            options.totpAutoSubmit = host.totp?.autoSubmit ?? true
        }

        let displayHost = host.hostname
        let callbacks = MultiAuthDelegate.Callbacks(
            askPassword: { @Sendable [weak self] in
                watchdog.pause()
                defer { watchdog.resume() }
                guard let self else { return nil }
                return await self.promptPassword(host: displayHost, username: user)
            },
            answerKeyboardInteractive: { @Sendable [weak self] challenge in
                watchdog.pause()
                defer { watchdog.resume() }
                guard let self else { return nil }
                return await self.promptKeyboardInteractive(challenge)
            },
            log: { message in relay(message) }
        )
        let delegate = MultiAuthDelegate(options: options, callbacks: callbacks)

        let hostname = host.hostname
        let port = effectivePort(host)
        let validator = KnownHostsValidator(hostname: hostname, port: port) { @Sendable [weak self] keyType, b64 in
            watchdog.pause()
            defer { watchdog.resume() }
            guard let self else { return false }
            return await self.verifyHostKey(hostname: hostname, port: port, keyType: keyType, base64: b64)
        }

        var settings = SSHClientSettings(
            host: hostname,
            port: port,
            authenticationMethod: { .custom(delegate) },
            hostKeyValidator: .custom(validator)
        )
        settings.connectTimeout = .seconds(Int64(connectTimeoutSeconds))
        // The watchdog replaces Citadel's fixed 10 s login deadline so that
        // prompts the user is still answering don't time the handshake out.
        settings.loginTimeout = nil
        if host.legacyAlgorithms == true { settings.algorithms = .all }
        return settings
    }

    private func promptKeyboardInteractive(_ challenge: KeyboardInteractiveChallenge) async -> [String]? {
        guard let interaction else { return nil }
        return await interaction.answerKeyboardInteractive(challenge)
    }

    private func promptPassword(host: String, username: String) async -> String? {
        guard let interaction else { return nil }
        return await interaction.askPassword(host: host, username: username)
    }

    private func verifyHostKey(hostname: String, port: Int, keyType: String, base64: String) async -> Bool {
        let fp = KnownHostsValidator.fingerprint(base64: base64)
        let known = vault.knownHost(hostname: hostname, port: port)
        if known.contains(where: { $0.publicKey == base64 || $0.fingerprint == fp || $0.publicKey == fp || $0.publicKey == "SHA256:" + fp }) {
            return true
        }
        let changed = known.first { $0.keyType == keyType }
        let check = HostKeyCheck(
            hostname: hostname, port: port, keyType: keyType, publicKeyBase64: base64, fingerprint: fp,
            kind: changed.map { .changed(oldFingerprint: $0.fingerprint ?? $0.publicKey) } ?? .unknown
        )
        guard let interaction, await interaction.confirmHostKey(check) else { return false }
        vault.trust(KnownHost(hostname: hostname, port: port, keyType: keyType, publicKey: base64, fingerprint: fp))
        return true
    }
}

/// Forwards progress lines from any thread to the main-actor callback.
final class ProgressRelay: @unchecked Sendable {
    private let progress: (String) -> Void

    init(_ progress: @escaping (String) -> Void) { self.progress = progress }

    func callAsFunction(_ message: String) {
        Task { @MainActor in self.progress(message) }
    }
}

/// Transport channel captured by `SSHClientSettings.onChannel` (event loop → caller).
final class ChannelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Channel?

    var channel: Channel? {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}
