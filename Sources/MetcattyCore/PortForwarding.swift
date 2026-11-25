// Metcatty — derived from Netcatty (domain/models/portForwarding.ts,
// electron/bridges/socks5Request.cjs), GPL-3.0-or-later.
//
// Port-forwarding rules (persisted, Netcatty-compatible) and a pure SOCKS5
// CONNECT handshake parser used by dynamic (-D) forwards.
import Foundation

// MARK: - Rule model

public enum PortForwardingType: String, Codable, Sendable, CaseIterable, Identifiable {
    case local, remote, dynamic
    public var id: String { rawValue }

    /// One-letter badge shown in lists (L / R / D).
    public var badge: String {
        switch self {
        case .local: "L"
        case .remote: "R"
        case .dynamic: "D"
        }
    }
}

/// A saved SSH port-forwarding rule. Runtime status (`status` / `error` in
/// Netcatty) is intentionally not part of this model: it is ignored when
/// decoding and never persisted.
///
/// Field semantics follow Netcatty:
/// * local:   listen on `bindAddress:localPort` locally → `remoteHost:remotePort` via SSH.
/// * remote:  server listens on `bindAddress:localPort` → `remoteHost:remotePort` on this Mac.
/// * dynamic: SOCKS5 proxy on `bindAddress:localPort` locally.
public struct PortForwardingRule: Codable, Identifiable, Hashable, Sendable {
    public static let defaultBindAddress = "127.0.0.1"

    public var id: String
    public var label: String
    public var order: Double?
    public var type: PortForwardingType
    public var localPort: Int
    public var bindAddress: String
    public var remoteHost: String?
    public var remotePort: Int?
    public var hostId: String?
    public var autoStart: Bool?
    public var autoReconnect: Bool?
    public var createdAt: Double
    public var lastUsedAt: Double?

    public init(
        id: String = UUID().uuidString,
        label: String = "",
        type: PortForwardingType = .local,
        localPort: Int = 0,
        bindAddress: String = PortForwardingRule.defaultBindAddress,
        remoteHost: String? = nil,
        remotePort: Int? = nil,
        hostId: String? = nil,
        autoStart: Bool? = nil,
        autoReconnect: Bool? = nil
    ) {
        self.id = id
        self.label = label
        self.type = type
        self.localPort = localPort
        self.bindAddress = bindAddress
        self.remoteHost = remoteHost
        self.remotePort = remotePort
        self.hostId = hostId
        self.autoStart = autoStart
        self.autoReconnect = autoReconnect
        self.createdAt = Date().timeIntervalSince1970 * 1000
    }

    enum CodingKeys: String, CodingKey {
        case id, label, order, type, localPort, bindAddress, remoteHost, remotePort
        case hostId, autoStart, autoReconnect, createdAt, lastUsedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lenient(String.self, .id) ?? UUID().uuidString
        label = c.lenient(String.self, .label) ?? ""
        order = c.lenientDouble(.order)
        type = c.lenient(String.self, .type).flatMap(PortForwardingType.init(rawValue:)) ?? .local
        localPort = c.lenientInt(.localPort) ?? 0
        let bind = c.lenient(String.self, .bindAddress)?.trimmingCharacters(in: .whitespaces) ?? ""
        bindAddress = bind.isEmpty ? Self.defaultBindAddress : bind
        remoteHost = c.lenient(String.self, .remoteHost)
        remotePort = c.lenientInt(.remotePort)
        hostId = c.lenient(String.self, .hostId).flatMap { $0.isEmpty ? nil : $0 }
        autoStart = c.lenient(Bool.self, .autoStart)
        autoReconnect = c.lenient(Bool.self, .autoReconnect)
        createdAt = c.lenientDouble(.createdAt) ?? Date().timeIntervalSince1970 * 1000
        lastUsedAt = c.lenientDouble(.lastUsedAt)
    }

    // MARK: Helpers

    /// Netcatty: auto-reconnect defaults to on for auto-start rules.
    public var effectiveAutoReconnect: Bool { autoReconnect ?? (autoStart == true) }

    /// Target host with the remote-forward default (127.0.0.1) applied.
    public var effectiveRemoteHost: String {
        let h = (remoteHost ?? "").trimmingCharacters(in: .whitespaces)
        return h.isEmpty ? Self.defaultBindAddress : h
    }

    public var effectiveBindAddress: String {
        let b = bindAddress.trimmingCharacters(in: .whitespaces)
        return b.isEmpty ? Self.defaultBindAddress : b
    }

    /// Netcatty's generated label (`Local:8080 -> db:3306`, `SOCKS:1080`).
    public var autoLabel: String {
        let target = "\(remoteHost ?? ""):\(remotePort.map(String.init) ?? "")"
        switch type {
        case .local: return "Local:\(localPort) -> \(target)"
        case .remote: return "Remote:\(localPort) -> \(target)"
        case .dynamic: return "SOCKS:\(localPort)"
        }
    }

    public var displayLabel: String {
        let t = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? autoLabel : t
    }

    public static func isValidPort(_ port: Int?) -> Bool {
        guard let port else { return false }
        return (1...65535).contains(port)
    }

    /// Localized validation errors; empty when the rule can be saved / started.
    public func validate() -> [String] {
        var errors: [String] = []
        if !Self.isValidPort(localPort) {
            errors.append(type == .remote
                ? String(localized: "Remote port must be an integer between 1 and 65535.")
                : String(localized: "Local port must be an integer between 1 and 65535."))
        }
        if (hostId ?? "").isEmpty {
            errors.append(String(localized: "Select a relay host."))
        }
        if type != .dynamic {
            if (remoteHost ?? "").trimmingCharacters(in: .whitespaces).isEmpty {
                errors.append(String(localized: "Destination address is required."))
            }
            if !Self.isValidPort(remotePort) {
                errors.append(String(localized: "Destination port must be an integer between 1 and 65535."))
            }
        }
        return errors
    }

    /// Case-insensitive search over label / type / ports / target host.
    public func matches(search: String) -> Bool {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return true }
        let fields = [displayLabel, type.rawValue, String(localPort), remotePort.map(String.init) ?? "", remoteHost ?? "", bindAddress]
        return fields.contains { $0.lowercased().contains(q) }
    }
}

// MARK: - SOCKS5 handshake (RFC 1928, no-auth CONNECT only)

/// Incremental SOCKS5 server-side handshake. Feed raw client bytes; it
/// returns bytes to send back and whether to connect / keep waiting / fail.
/// Bytes after the CONNECT request are returned as `leftover` and must be
/// forwarded to the target once the tunnel is open.
public struct SOCKS5Handshake: Sendable {
    public static let maxHandshakeBytes = 1024
    public static let successReply: [UInt8] = [0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0]
    /// Sent when the tunnel to the requested target cannot be opened.
    public static let connectionRefusedReply: [UInt8] = failureReply(0x05)

    public static func failureReply(_ code: UInt8) -> [UInt8] {
        [0x05, code, 0x00, 0x01, 0, 0, 0, 0, 0, 0]
    }

    public enum AddressType: Equatable, Sendable { case ipv4, domain, ipv6 }

    public enum Event: Equatable, Sendable {
        case needMore
        case connect(host: String, port: Int, addressType: AddressType, leftover: [UInt8])
        /// Send `output` (if any), then close the client socket.
        case fail(reason: String)
    }

    public struct Output: Equatable, Sendable {
        /// Bytes to write to the client before acting on `event`.
        public var reply: [UInt8]
        public var event: Event
    }

    private enum Phase: Sendable { case greeting, request, finished }
    private var phase: Phase = .greeting
    private var buffer: [UInt8] = []

    public init() {}

    public var isFinished: Bool { phase == .finished }

    public mutating func feed(_ bytes: [UInt8]) -> Output {
        var reply: [UInt8] = []
        guard phase != .finished else { return Output(reply: [], event: .fail(reason: "handshake already finished")) }
        buffer += bytes
        if buffer.count > Self.maxHandshakeBytes {
            return finish(reply, .fail(reason: "SOCKS5 handshake too large"), failCode: 0x01)
        }

        if phase == .greeting {
            guard buffer.count >= 2 else { return Output(reply: reply, event: .needMore) }
            let count = Int(buffer[1])
            guard buffer[0] == 0x05, count >= 1 else {
                return finish(reply, .fail(reason: "not a SOCKS5 greeting"), failCode: nil)
            }
            guard buffer.count >= 2 + count else { return Output(reply: reply, event: .needMore) }
            let methods = buffer[2 ..< 2 + count]
            buffer.removeFirst(2 + count)
            guard methods.contains(0x00) else {
                phase = .finished
                buffer = []
                return Output(reply: [0x05, 0xFF], event: .fail(reason: "no acceptable auth method"))
            }
            reply += [0x05, 0x00]
            phase = .request
        }

        // phase == .request
        guard buffer.count >= 4 else { return Output(reply: reply, event: .needMore) }
        guard buffer[0] == 0x05, buffer[2] == 0x00 else {
            return finish(reply, .fail(reason: "malformed SOCKS5 request"), failCode: 0x01)
        }
        guard buffer[1] == 0x01 else {
            return finish(reply, .fail(reason: "unsupported SOCKS5 command \(buffer[1])"), failCode: 0x07)
        }
        let atyp = buffer[3]
        let addrStart: Int
        let addrLen: Int
        let type: AddressType
        switch atyp {
        case 0x01: type = .ipv4; addrStart = 4; addrLen = 4
        case 0x04: type = .ipv6; addrStart = 4; addrLen = 16
        case 0x03:
            guard buffer.count >= 5 else { return Output(reply: reply, event: .needMore) }
            type = .domain; addrStart = 5; addrLen = Int(buffer[4])
            if addrLen == 0 { return finish(reply, .fail(reason: "empty domain"), failCode: 0x08) }
        default:
            return finish(reply, .fail(reason: "unsupported address type \(atyp)"), failCode: 0x08)
        }
        let addrEnd = addrStart + addrLen
        guard buffer.count >= addrEnd + 2 else { return Output(reply: reply, event: .needMore) }
        let addr = Array(buffer[addrStart ..< addrEnd])
        let host: String
        switch type {
        case .ipv4: host = addr.map(String.init).joined(separator: ".")
        case .ipv6:
            host = stride(from: 0, to: 16, by: 2)
                .map { String(UInt16(addr[$0]) << 8 | UInt16(addr[$0 + 1]), radix: 16) }
                .joined(separator: ":")
        case .domain: host = String(decoding: addr, as: UTF8.self)
        }
        let port = Int(buffer[addrEnd]) << 8 | Int(buffer[addrEnd + 1])
        guard !host.isEmpty, port != 0 else {
            return finish(reply, .fail(reason: "invalid target"), failCode: 0x08)
        }
        let leftover = Array(buffer[(addrEnd + 2)...])
        buffer = []
        phase = .finished
        return Output(reply: reply, event: .connect(host: host, port: port, addressType: type, leftover: leftover))
    }

    private mutating func finish(_ reply: [UInt8], _ event: Event, failCode: UInt8?) -> Output {
        phase = .finished
        buffer = []
        return Output(reply: reply + (failCode.map(Self.failureReply) ?? []), event: event)
    }
}
