// Metcatty — GPL-3.0-or-later.
// ssh-agent client (draft-miller-ssh-agent): lists identities and signs
// user-auth payloads through $SSH_AUTH_SOCK. Signing runs off the event loop
// (NIOSSHAsyncSigningPrivateKey) because agents may wait for Touch ID / a
// confirmation dialog (1Password, Secretive, `ssh-add -c`).
import Darwin
import Foundation
import NIOCore
import NIOSSH

enum SSHAgentError: LocalizedError {
    case unavailable
    case io(String)
    case refused
    case protocolError(String)

    var errorDescription: String? {
        switch self {
        case .unavailable: String(localized: "No SSH agent is running (SSH_AUTH_SOCK is not set).")
        case .io(let m): String(localized: "SSH agent I/O error: \(m)")
        case .refused: String(localized: "The SSH agent refused to sign.")
        case .protocolError(let m): String(localized: "SSH agent protocol error: \(m)")
        }
    }
}

final class SSHAgentClient: @unchecked Sendable {
    struct Identity: Sendable {
        var blob: [UInt8]
        var comment: String
        var type: String
    }

    private static let requestIdentities: UInt8 = 11
    private static let identitiesAnswer: UInt8 = 12
    private static let signRequest: UInt8 = 13
    private static let signResponse: UInt8 = 14
    static let flagRSASHA256: UInt32 = 2
    static let flagRSASHA512: UInt32 = 4

    let socketPath: String
    private let lock = NSLock()

    init(socketPath: String) { self.socketPath = socketPath }

    /// Agent from the environment (launchd sets SSH_AUTH_SOCK for GUI apps on macOS).
    static func fromEnvironment() -> SSHAgentClient? {
        guard let path = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"], !path.isEmpty,
              FileManager.default.fileExists(atPath: path) else { return nil }
        return SSHAgentClient(socketPath: path)
    }

    func identities() throws -> [Identity] {
        var r = SSHWireReader(try request([Self.requestIdentities]))
        guard try r.u8() == Self.identitiesAnswer else { throw SSHAgentError.protocolError("identities") }
        let count = try r.u32()
        guard count <= 1024 else { throw SSHAgentError.protocolError("identity count") }
        return try (0..<count).map { _ in
            let blob = try r.string()
            let comment = (try? String(decoding: r.string(), as: UTF8.self)) ?? ""
            var b = SSHWireReader(blob)
            return Identity(blob: blob, comment: comment, type: (try? b.text()) ?? "")
        }
    }

    /// Returns the signature blob (`string algorithm, string signature`).
    func sign(blob: [UInt8], data: [UInt8], flags: UInt32) throws -> [UInt8] {
        var w = SSHWireWriter()
        w.u8(Self.signRequest)
        w.string(blob)
        w.string(data)
        w.u32(flags)
        var r = SSHWireReader(try request(w.bytes))
        guard try r.u8() == Self.signResponse else { throw SSHAgentError.refused }
        return try r.string()
    }

    // MARK: Socket

    private func request(_ payload: [UInt8]) throws -> [UInt8] {
        lock.lock()
        defer { lock.unlock() }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SSHAgentError.io(String(cString: strerror(errno))) }
        defer { close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { throw SSHAgentError.io("socket path too long") }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.copyBytes(from: pathBytes)
            buf[pathBytes.count] = 0
        }
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { throw SSHAgentError.io(String(cString: strerror(errno))) }
        // Agents may block on user confirmation; give them two minutes.
        var timeout = timeval(tv_sec: 120, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var nosig: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))

        var framed = SSHWireWriter()
        framed.string(payload)
        try writeAll(fd, framed.bytes)
        var lenReader = SSHWireReader(try readExactly(fd, 4))
        let length = Int(try lenReader.u32())
        guard length > 0, length <= 256 * 1024 else { throw SSHAgentError.protocolError("response length \(length)") }
        return try readExactly(fd, length)
    }

    private func writeAll(_ fd: Int32, _ bytes: [UInt8]) throws {
        var sent = 0
        while sent < bytes.count {
            let n = bytes[sent...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw SSHAgentError.io(String(cString: strerror(errno))) }
            sent += n
        }
    }

    private func readExactly(_ fd: Int32, _ count: Int) throws -> [UInt8] {
        var out = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            let n = out[got...].withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw SSHAgentError.io(n == 0 ? "connection closed" : String(cString: strerror(errno))) }
            got += n
        }
        return out
    }
}

// MARK: - Agent-backed keys

protocol SSHAlgorithmName { static var name: String { get } }
enum AlgEd25519: SSHAlgorithmName { static let name = "ssh-ed25519" }
enum AlgP256: SSHAlgorithmName { static let name = "ecdsa-sha2-nistp256" }
enum AlgP384: SSHAlgorithmName { static let name = "ecdsa-sha2-nistp384" }
enum AlgP521: SSHAlgorithmName { static let name = "ecdsa-sha2-nistp521" }
enum AlgRSA: SSHAlgorithmName { static let name = "ssh-rsa" }
enum AlgRSASHA512: SSHAlgorithmName { static let name = "rsa-sha2-512" }

/// Public key blob exactly as the agent reported it.
struct AgentPublicKey<K: SSHAlgorithmName>: NIOSSHPublicKeyProtocol, NIOSSHUserAuthAlgorithmNaming {
    static var publicKeyPrefix: String { K.name }
    /// Blob without its leading type string.
    let body: [UInt8]
    let userAuthAlgorithmName: String

    var rawRepresentation: Data { Data(body) }
    func isValidSignature<D: DataProtocol>(_ signature: NIOSSHSignatureProtocol, for data: D) -> Bool { false }
    func write(to buffer: inout ByteBuffer) -> Int { buffer.writeBytes(body) }
    static func read(from buffer: inout ByteBuffer) throws -> Self { throw SSHAgentError.protocolError("read") }
}

/// Signature as returned by the agent; `body` follows the algorithm name.
struct AgentSignature<S: SSHAlgorithmName>: NIOSSHSignatureProtocol {
    static var signaturePrefix: String { S.name }
    let body: [UInt8]

    var rawRepresentation: Data { Data(body) }
    func write(to buffer: inout ByteBuffer) -> Int { buffer.writeBytes(body) }
    static func read(from buffer: inout ByteBuffer) throws -> Self { throw SSHAgentError.protocolError("read") }
}

final class AgentPrivateKey<K: SSHAlgorithmName, S: SSHAlgorithmName>: NIOSSHAsyncSigningPrivateKey, @unchecked Sendable {
    static var keyPrefix: String { K.name }
    let agent: SSHAgentClient
    let blob: [UInt8]
    let body: [UInt8]
    let flags: UInt32

    init(agent: SSHAgentClient, blob: [UInt8], body: [UInt8], flags: UInt32) {
        self.agent = agent
        self.blob = blob
        self.body = body
        self.flags = flags
    }

    var publicKey: NIOSSHPublicKeyProtocol { AgentPublicKey<K>(body: body, userAuthAlgorithmName: S.name) }

    func signature<D: DataProtocol>(for data: D) throws -> NIOSSHSignatureProtocol {
        try makeSignature(agent.sign(blob: blob, data: Array(data), flags: flags))
    }

    func signature(for data: ByteBuffer, eventLoop: EventLoop) -> EventLoopFuture<NIOSSHSignatureProtocol> {
        let promise = eventLoop.makePromise(of: NIOSSHSignatureProtocol.self)
        let bytes = Array(data.readableBytesView)
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                promise.succeed(try self.makeSignature(self.agent.sign(blob: self.blob, data: bytes, flags: self.flags)))
            } catch {
                promise.fail(error)
            }
        }
        return promise.futureResult
    }

    private func makeSignature(_ sigBlob: [UInt8]) throws -> NIOSSHSignatureProtocol {
        var r = SSHWireReader(sigBlob)
        let algorithm = try r.text()
        guard algorithm == S.name else { throw SSHAgentError.protocolError("agent signed with \(algorithm), expected \(S.name)") }
        return AgentSignature<S>(body: r.rest)
    }
}

enum SSHAgentKeys {
    /// NIOSSH keys for an agent identity (RSA additionally as SHA-1 `ssh-rsa`
    /// when `legacyRSA`); empty for types we cannot offer (certificates, FIDO, DSA).
    static func keys(for identity: SSHAgentClient.Identity, agent: SSHAgentClient, legacyRSA: Bool) -> [NIOSSHPrivateKey] {
        guard let key = key(for: identity, agent: agent) else { return [] }
        guard legacyRSA, identity.type == AlgRSA.name else { return [key] }
        var r = SSHWireReader(identity.blob)
        _ = try? r.text()
        return [key, NIOSSHPrivateKey(custom: AgentPrivateKey<AlgRSA, AlgRSA>(agent: agent, blob: identity.blob, body: r.rest, flags: 0))]
    }

    /// NIOSSH key for an agent identity; nil for types we cannot offer
    /// (certificates, FIDO keys, DSA).
    static func key(for identity: SSHAgentClient.Identity, agent: SSHAgentClient) -> NIOSSHPrivateKey? {
        var r = SSHWireReader(identity.blob)
        guard (try? r.text()) == identity.type else { return nil }
        let body = r.rest
        switch identity.type {
        case AlgEd25519.name:
            return NIOSSHPrivateKey(custom: AgentPrivateKey<AlgEd25519, AlgEd25519>(agent: agent, blob: identity.blob, body: body, flags: 0))
        case AlgP256.name:
            return NIOSSHPrivateKey(custom: AgentPrivateKey<AlgP256, AlgP256>(agent: agent, blob: identity.blob, body: body, flags: 0))
        case AlgP384.name:
            return NIOSSHPrivateKey(custom: AgentPrivateKey<AlgP384, AlgP384>(agent: agent, blob: identity.blob, body: body, flags: 0))
        case AlgP521.name:
            return NIOSSHPrivateKey(custom: AgentPrivateKey<AlgP521, AlgP521>(agent: agent, blob: identity.blob, body: body, flags: 0))
        case AlgRSA.name:
            return NIOSSHPrivateKey(custom: AgentPrivateKey<AlgRSA, AlgRSASHA512>(
                agent: agent, blob: identity.blob, body: body, flags: SSHAgentClient.flagRSASHA512))
        default:
            return nil
        }
    }
}
