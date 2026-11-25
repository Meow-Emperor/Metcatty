// Metcatty — GPL-3.0-or-later.
// Transport helpers for SSHConnector: HTTP CONNECT / SOCKS5 proxies,
// ProxyCommand, keepalive@openssh.com probes and a handshake watchdog that
// pauses while the user answers prompts.
import Foundation
import MetcattyCore
import NIOCore
import NIOPosix
import NIOSSH

enum SSHProxyError: LocalizedError {
    case http(String)
    case socks(String)
    case command(String)
    case closed

    var errorDescription: String? {
        switch self {
        case .http(let m): String(localized: "HTTP proxy: \(m)")
        case .socks(let m): String(localized: "SOCKS5 proxy: \(m)")
        case .command(let m): String(localized: "Proxy command: \(m)")
        case .closed: String(localized: "The proxy closed the connection.")
        }
    }
}

// MARK: - HTTP CONNECT / SOCKS5

/// Performs the proxy handshake, buffering the SSH handler's writes until the
/// tunnel is up. Bytes the proxy delivers after its reply (the SSH server
/// banner may arrive in the same segment) are held until `release()` so they
/// reach the SSH handler once it is installed.
final class ProxyHandshakeHandler: ChannelDuplexHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    enum Kind {
        case http(username: String?, password: String?)
        case socks5(username: String?, password: String?)
    }

    private enum State { case idle, httpResponse, socksGreeting, socksAuth, socksConnect, established, failed }

    let established: EventLoopPromise<Void>
    private let kind: Kind
    private let targetHost: String
    private let targetPort: Int
    private var state = State.idle
    private var buffer: ByteBuffer?
    private var pendingWrites: [(NIOAny, EventLoopPromise<Void>?)] = []
    private var pendingFlush = false
    private var leftover: ByteBuffer?
    private var released = false
    private var context: ChannelHandlerContext?

    init(kind: Kind, targetHost: String, targetPort: Int, eventLoop: EventLoop) {
        self.kind = kind
        self.targetHost = targetHost
        self.targetPort = targetPort
        self.established = eventLoop.makePromise()
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        if context.channel.isActive { begin(context) }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
        complete(.failure(SSHProxyError.closed))
    }

    func channelActive(context: ChannelHandlerContext) {
        begin(context)
        context.fireChannelActive()
    }

    func channelInactive(context: ChannelHandlerContext) {
        if state != .established { fail(context, SSHProxyError.closed) }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if state != .established { complete(.failure(error)) }
        context.fireErrorCaught(error)
    }

    /// Completes `established` once (a second completion would trap in NIO).
    private var completed = false
    private func complete(_ result: Result<Void, Error>) {
        guard !completed else { return }
        completed = true
        established.completeWith(result)
    }

    /// Delivers bytes received after the proxy reply; call once the SSH handlers are installed.
    func release() {
        guard let context else { return }
        context.eventLoop.execute {
            self.released = true
            if let data = self.leftover, data.readableBytes > 0 {
                self.leftover = nil
                context.fireChannelRead(self.wrapInboundOut(data))
                context.fireChannelReadComplete()
            }
        }
    }

    // MARK: Inbound

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var incoming = unwrapInboundIn(data)
        if state == .established {
            if released {
                context.fireChannelRead(data)
            } else {
                leftover = leftover.map { var l = $0; l.writeBuffer(&incoming); return l } ?? incoming
            }
            return
        }
        if buffer == nil { buffer = incoming } else { buffer!.writeBuffer(&incoming) }
        do {
            try process(context)
        } catch {
            fail(context, error)
        }
    }

    // MARK: Outbound

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        if state == .established {
            context.write(data, promise: promise)
        } else {
            pendingWrites.append((data, promise))
        }
    }

    func flush(context: ChannelHandlerContext) {
        if state == .established { context.flush() } else { pendingFlush = true }
    }

    // MARK: Handshake

    private func begin(_ context: ChannelHandlerContext) {
        guard state == .idle else { return }
        var out = context.channel.allocator.buffer(capacity: 256)
        switch kind {
        case .http(let user, let pass):
            let authority = targetHost.contains(":") ? "[\(targetHost)]:\(targetPort)" : "\(targetHost):\(targetPort)"
            var request = "CONNECT \(authority) HTTP/1.1\r\nHost: \(authority)\r\n"
            if let user, !user.isEmpty {
                let token = Data("\(user):\(pass ?? "")".utf8).base64EncodedString()
                request += "Proxy-Authorization: Basic \(token)\r\n"
            }
            request += "\r\n"
            out.writeString(request)
            state = .httpResponse
        case .socks5(let user, _):
            let methods: [UInt8] = (user?.isEmpty == false) ? [0x00, 0x02] : [0x00]
            out.writeBytes([0x05, UInt8(methods.count)] + methods)
            state = .socksGreeting
        }
        context.writeAndFlush(wrapOutboundOut(out), promise: nil)
    }

    private func process(_ context: ChannelHandlerContext) throws {
        guard var buf = buffer else { return }
        switch state {
        case .httpResponse:
            let bytes = Array(buf.readableBytesView)
            guard let end = bytes.firstRange(of: [13, 10, 13, 10]) else {
                if bytes.count > 16 * 1024 { throw SSHProxyError.http("response header too large") }
                return
            }
            let header = String(decoding: bytes[..<end.lowerBound], as: UTF8.self)
            let statusLine = header.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            let parts = statusLine.split(separator: " ")
            guard parts.count >= 2, parts[0].hasPrefix("HTTP/"), parts[1] == "200" else {
                throw SSHProxyError.http(statusLine.isEmpty ? "invalid response" : statusLine)
            }
            buf.moveReaderIndex(forwardBy: end.upperBound)
            buffer = buf
            establish(context)

        case .socksGreeting:
            guard buf.readableBytes >= 2, let reply = buf.readBytes(length: 2) else { return }
            buffer = buf
            guard reply[0] == 0x05 else { throw SSHProxyError.socks("not a SOCKS5 server") }
            switch reply[1] {
            case 0x00:
                sendSocksConnect(context)
            case 0x02:
                guard case .socks5(let user?, let pass) = kind else { throw SSHProxyError.socks("server requires a username") }
                let u = Array(user.utf8.prefix(255)), p = Array((pass ?? "").utf8.prefix(255))
                var out = context.channel.allocator.buffer(capacity: 3 + u.count + p.count)
                out.writeBytes([0x01, UInt8(u.count)] + u + [UInt8(p.count)] + p)
                state = .socksAuth
                context.writeAndFlush(wrapOutboundOut(out), promise: nil)
            default:
                throw SSHProxyError.socks(String(localized: "no acceptable authentication method"))
            }
            try process(context)

        case .socksAuth:
            guard buf.readableBytes >= 2, let reply = buf.readBytes(length: 2) else { return }
            buffer = buf
            guard reply[1] == 0x00 else { throw SSHProxyError.socks(String(localized: "authentication failed")) }
            sendSocksConnect(context)
            try process(context)

        case .socksConnect:
            let bytes = Array(buf.readableBytesView)
            guard bytes.count >= 5 else { return }
            guard bytes[0] == 0x05 else { throw SSHProxyError.socks("invalid reply") }
            guard bytes[1] == 0x00 else { throw SSHProxyError.socks(Self.socksReplyText(bytes[1])) }
            let addressLength: Int
            switch bytes[3] {
            case 0x01: addressLength = 4
            case 0x04: addressLength = 16
            case 0x03: addressLength = 1 + Int(bytes[4])
            default: throw SSHProxyError.socks("invalid address type")
            }
            let total = 4 + addressLength + 2
            guard bytes.count >= total else { return }
            buf.moveReaderIndex(forwardBy: total)
            buffer = buf
            establish(context)

        case .idle, .established, .failed:
            break
        }
    }

    private func sendSocksConnect(_ context: ChannelHandlerContext) {
        var out = context.channel.allocator.buffer(capacity: 300)
        out.writeBytes([0x05, 0x01, 0x00])
        if let v4 = IPv4Address(targetHost) {
            out.writeInteger(UInt8(0x01))
            out.writeBytes(v4)
        } else if let v6 = IPv6Address(targetHost) {
            out.writeInteger(UInt8(0x04))
            out.writeBytes(v6)
        } else {
            let host = Array(targetHost.utf8.prefix(255))
            out.writeBytes([0x03, UInt8(host.count)] + host)
        }
        out.writeInteger(UInt16(clamping: targetPort))
        state = .socksConnect
        context.writeAndFlush(wrapOutboundOut(out), promise: nil)
    }

    private func establish(_ context: ChannelHandlerContext) {
        state = .established
        if let rest = buffer, rest.readableBytes > 0 { leftover = rest }
        buffer = nil
        let writes = pendingWrites
        pendingWrites = []
        for (data, promise) in writes { context.write(data, promise: promise) }
        if pendingFlush || !writes.isEmpty { context.flush() }
        pendingFlush = false
        complete(.success(()))
    }

    private func fail(_ context: ChannelHandlerContext, _ error: Error) {
        guard state != .failed else { return }
        state = .failed
        let writes = pendingWrites
        pendingWrites = []
        for (_, promise) in writes { promise?.fail(error) }
        complete(.failure(error))
        context.close(promise: nil)
    }

    private static func socksReplyText(_ code: UInt8) -> String {
        switch code {
        case 0x01: "general failure"
        case 0x02: "connection not allowed by ruleset"
        case 0x03: "network unreachable"
        case 0x04: "host unreachable"
        case 0x05: "connection refused"
        case 0x06: "TTL expired"
        case 0x07: "command not supported"
        case 0x08: "address type not supported"
        default: "error \(code)"
        }
    }
}

private func IPv4Address(_ s: String) -> [UInt8]? {
    var addr = in_addr()
    guard inet_pton(AF_INET, s, &addr) == 1 else { return nil }
    return withUnsafeBytes(of: &addr) { Array($0) }
}

private func IPv6Address(_ s: String) -> [UInt8]? {
    var addr = in6_addr()
    guard inet_pton(AF_INET6, s.trimmingCharacters(in: CharacterSet(charactersIn: "[]")), &addr) == 1 else { return nil }
    return withUnsafeBytes(of: &addr) { Array($0) }
}

// MARK: - Proxy channels

enum SSHProxyTransport {
    /// TCP channel to `proxy`, with the HTTP/SOCKS handshake handler installed and completed.
    static func connect(
        proxy: ProxyConfig, password: String?, targetHost: String, targetPort: Int, timeout: Int
    ) async throws -> (Channel, ProxyHandshakeHandler?) {
        let group = MultiThreadedEventLoopGroup.singleton
        let loop = group.any()
        switch proxy.type {
        case .command:
            return (try await commandChannel(proxy.command ?? "", host: targetHost, port: targetPort, on: loop), nil)
        case .http, .socks5:
            let kind: ProxyHandshakeHandler.Kind = proxy.type == .http
                ? .http(username: proxy.username, password: password)
                : .socks5(username: proxy.username, password: password)
            let handler = ProxyHandshakeHandler(kind: kind, targetHost: targetHost, targetPort: targetPort, eventLoop: loop)
            let channel = try await ClientBootstrap(group: loop)
                .connectTimeout(.seconds(Int64(timeout)))
                .channelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
                .channelInitializer { ch in
                    ch.eventLoop.makeCompletedFuture(withResultOf: { try ch.pipeline.syncOperations.addHandler(handler) })
                }
                .connect(host: proxy.host, port: proxy.port).get()
            do {
                try await withTimeout(seconds: timeout) { try await handler.established.futureResult.get() }
            } catch {
                try? await channel.close()
                throw error
            }
            return (channel, handler)
        }
    }

    /// `ProxyCommand`: %h / %p / %% are substituted; stdin/stdout become the transport.
    static func commandChannel(_ template: String, host: String, port: Int, on loop: EventLoop) async throws -> Channel {
        let trimmed = template.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SSHProxyError.command(String(localized: "empty command")) }
        var command = ""
        var it = trimmed.makeIterator()
        while let c = it.next() {
            guard c == "%" else { command.append(c); continue }
            switch it.next() {
            case "h": command += host
            case "p": command += String(port)
            case "%": command += "%"
            case let other?: command += "%" + String(other)
            case nil: command += "%"
            }
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw SSHProxyError.command(error.localizedDescription)
        }
        // NIO takes ownership of duplicated descriptors; the Pipes close their own.
        let input = dup(stdout.fileHandleForReading.fileDescriptor)
        let output = dup(stdin.fileHandleForWriting.fileDescriptor)
        try? stdout.fileHandleForReading.close()
        try? stdin.fileHandleForWriting.close()
        do {
            let channel = try await NIOPipeBootstrap(group: loop).takingOwnershipOfDescriptors(input: input, output: output).get()
            channel.closeFuture.whenComplete { _ in if process.isRunning { process.terminate() } }
            return channel
        } catch {
            process.terminate()
            throw SSHProxyError.command(error.localizedDescription)
        }
    }
}

func withTimeout<T: Sendable>(seconds: Int, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            throw ChannelError.connectTimeout(.seconds(Int64(seconds)))
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}

// MARK: - Keepalive

/// Sends `keepalive@openssh.com` every `interval` seconds (ServerAliveInterval);
/// closes the connection after `maxMissed` unanswered probes (ServerAliveCountMax).
/// Any reply, including SSH_MSG_REQUEST_FAILURE, proves the peer is alive.
enum SSHKeepalive {
    static func start(on channel: Channel, interval: Int, maxMissed: Int = 3) {
        guard interval > 0 else { return }
        channel.eventLoop.execute {
            guard let handler = try? channel.pipeline.syncOperations.handler(type: NIOSSHHandler.self) else { return }
            let box = NIOLoopBound(handler, eventLoop: channel.eventLoop)
            let outstanding = NIOLoopBoundBox(0, eventLoop: channel.eventLoop)
            channel.eventLoop.scheduleRepeatedTask(initialDelay: .seconds(Int64(interval)), delay: .seconds(Int64(interval))) { task in
                guard channel.isActive else { task.cancel(); return }
                if outstanding.value >= maxMissed {
                    task.cancel()
                    channel.close(promise: nil)
                    return
                }
                outstanding.value += 1
                let reply = channel.eventLoop.makePromise(of: ByteBuffer?.self)
                reply.futureResult.whenComplete { _ in outstanding.value = 0 }
                box.value.sendGlobalRequest(name: "keepalive@openssh.com", wantReply: true, promise: reply)
            }
        }
    }
}

// MARK: - Handshake watchdog

/// Replaces Citadel's fixed login timeout: the clock only runs while no
/// prompt (password, keyboard-interactive, host key) is waiting for the user.
final class HandshakeWatchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var channel: Channel?
    private var pauses = 0
    private var elapsed: Double = 0
    private var finished = false
    private(set) var timedOut = false
    private var task: Task<Void, Never>?
    let timeout: Double

    init(timeout: Int) { self.timeout = Double(max(timeout, 5)) }

    func attach(_ channel: Channel) { lock.withLock { self.channel = channel } }
    func pause() { lock.withLock { pauses += 1 } }
    func resume() { lock.withLock { pauses = max(0, pauses - 1) } }

    func start() {
        task = Task.detached { [weak self] in
            let tick = 0.25
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self else { return }
                let fire: Channel? = self.lock.withLock {
                    guard !self.finished else { return nil }
                    if self.pauses == 0 { self.elapsed += tick }
                    guard self.elapsed >= self.timeout, let ch = self.channel else { return nil }
                    self.timedOut = true
                    self.finished = true
                    return ch
                }
                if let fire {
                    fire.close(promise: nil)
                    return
                }
            }
        }
    }

    func finish() {
        lock.withLock { finished = true }
        task?.cancel()
    }
}
