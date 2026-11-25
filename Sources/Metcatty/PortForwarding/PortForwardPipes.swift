// Metcatty — GPL-3.0-or-later.
// SwiftNIO plumbing for SSH port forwarding: byte pipes between a local TCP
// socket and an SSH child channel (direct-tcpip / forwarded-tcpip).
//
// Every splice happens on ONE event loop: listeners and outbound sockets are
// bootstrapped on the SSH client's event loop, so the two glue handlers can
// talk to each other directly without hopping threads.
import Citadel
import Foundation
import MetcattyCore
import NIOCore
import NIOPosix
import NIOSSH
import os

// MARK: - Handlers

/// Pairs two channels: whatever one reads the other writes. Propagates
/// half-close (EOF) and full close, and applies backpressure by deferring
/// `read()` while the partner is not writable.
final class PFGlueHandler: ChannelDuplexHandler {
    typealias InboundIn = NIOAny
    typealias OutboundIn = NIOAny
    typealias OutboundOut = NIOAny

    private var partner: PFGlueHandler?
    private var context: ChannelHandlerContext?
    private var pendingRead = false
    private var inputClosed = false
    private var outputClosed = false

    private init() {}

    static func matchedPair() -> (PFGlueHandler, PFGlueHandler) {
        let a = PFGlueHandler(), b = PFGlueHandler()
        a.partner = b
        b.partner = a
        return (a, b)
    }

    // Calls made by the partner (same event loop).
    private func partnerWrite(_ data: NIOAny) { context?.write(data, promise: nil) }
    private func partnerFlush() { context?.flush() }

    private func partnerWriteEOF() {
        guard let context, !outputClosed else { return }
        outputClosed = true
        let channel = context.channel
        let promise = context.eventLoop.makePromise(of: Void.self)
        // Channels that cannot half-close fall back to a full close.
        promise.futureResult.whenFailure { _ in channel.close(promise: nil) }
        context.close(mode: .output, promise: promise)
        if inputClosed { context.close(promise: nil) }
    }

    private func partnerCloseFull() { context?.close(promise: nil) }

    private func partnerBecameWritable() {
        if pendingRead {
            pendingRead = false
            context?.read()
        }
    }

    private var partnerWritable: Bool { context?.channel.isWritable ?? false }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        if context.channel.isWritable { partner?.partnerBecameWritable() }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
        self.partner = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) { partner?.partnerWrite(data) }
    func channelReadComplete(context: ChannelHandlerContext) { partner?.partnerFlush() }
    func channelInactive(context: ChannelHandlerContext) {
        partner?.partnerCloseFull()
        context.fireChannelInactive()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let event = event as? ChannelEvent, case .inputClosed = event {
            inputClosed = true
            partner?.partnerWriteEOF()
            if outputClosed { context.close(promise: nil) }
            return
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        partner?.partnerCloseFull()
        context.close(promise: nil)
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable { partner?.partnerBecameWritable() }
        context.fireChannelWritabilityChanged()
    }

    func read(context: ChannelHandlerContext) {
        if let partner, partner.partnerWritable {
            context.read()
        } else {
            pendingRead = true
        }
    }
}

/// `SSHChannelData` ↔ `ByteBuffer` for forwarded-tcpip child channels
/// (Citadel's own codec is internal; direct-tcpip channels already get it).
final class PFSSHDataCodec: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    func handlerAdded(context: ChannelHandlerContext) {
        context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).whenFailure { _ in }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        guard case .channel = message.type, case .byteBuffer(let bytes) = message.data else { return }
        context.fireChannelRead(wrapInboundOut(bytes))
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let bytes = unwrapOutboundIn(data)
        context.write(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(bytes))), promise: promise)
    }
}

/// Runs a callback once the SSH child channel is open (confirmed).
final class PFActivationHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = NIOAny
    private var callback: (() -> Void)?

    init(_ callback: @escaping () -> Void) { self.callback = callback }

    private func fire() {
        let cb = callback
        callback = nil
        cb?()
    }

    func handlerAdded(context: ChannelHandlerContext) {
        if context.channel.isActive { fire() }
    }

    func channelActive(context: ChannelHandlerContext) {
        fire()
        context.fireChannelActive()
    }
}

/// Server side of a SOCKS5 handshake on an accepted local socket. Once the
/// CONNECT request is parsed it stops reading and calls `onConnect`; any
/// bytes read afterwards are kept in `pending` until the tunnel is spliced.
final class PFSOCKS5Handler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    static let handshakeTimeout: TimeAmount = .seconds(15)

    private var parser = SOCKS5Handshake()
    private var timeout: Scheduled<Void>?
    private(set) var pending: [UInt8] = []
    private let onConnect: (Channel, String, Int) -> Void

    init(onConnect: @escaping (Channel, String, Int) -> Void) { self.onConnect = onConnect }

    private func armTimeout(_ context: ChannelHandlerContext) {
        timeout?.cancel()
        let channel = context.channel
        timeout = context.eventLoop.scheduleTask(in: Self.handshakeTimeout) { channel.close(promise: nil) }
    }

    func handlerAdded(context: ChannelHandlerContext) { armTimeout(context) }

    func handlerRemoved(context: ChannelHandlerContext) {
        timeout?.cancel()
        timeout = nil
    }

    func channelInactive(context: ChannelHandlerContext) {
        timeout?.cancel()
        context.fireChannelInactive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let bytes = Array(unwrapInboundIn(data).readableBytesView)
        if parser.isFinished {
            pending += bytes
            return
        }
        let out = parser.feed(bytes)
        if !out.reply.isEmpty {
            context.write(wrapOutboundOut(ByteBuffer(bytes: out.reply)), promise: nil)
        }
        switch out.event {
        case .needMore:
            context.flush()
            armTimeout(context)
        case .connect(let host, let port, _, let leftover):
            timeout?.cancel()
            context.flush()
            pending = leftover
            try? context.channel.syncOptions?.setOption(ChannelOptions.autoRead, value: false)
            onConnect(context.channel, host, port)
        case .fail:
            timeout?.cancel()
            let channel = context.channel
            context.writeAndFlush(wrapOutboundOut(ByteBuffer())).whenComplete { _ in channel.close(promise: nil) }
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

// MARK: - Splicing helpers

enum PFPipes {
    static func fallbackOrigin() -> SocketAddress {
        (try? SocketAddress(ipAddress: "127.0.0.1", port: 0)) ?? (try! SocketAddress(ipAddress: "::1", port: 0))
    }

    /// Called on the event loop while initialising an SSH child channel.
    /// Adds the SSH-side glue now; once the channel is open, runs
    /// `beforeSplice`, adds the TCP-side glue and resumes reading the socket.
    static func attach(ssh: Channel, tcp: Channel, beforeSplice: ((Channel, Channel) -> Void)? = nil) -> EventLoopFuture<Void> {
        guard ssh.eventLoop === tcp.eventLoop else {
            return ssh.eventLoop.makeFailedFuture(ChannelError.inappropriateOperationForState)
        }
        let (sshGlue, tcpGlue) = PFGlueHandler.matchedPair()
        do {
            try ssh.pipeline.syncOperations.addHandler(PFActivationHandler {
                guard tcp.isActive else {
                    ssh.close(promise: nil)
                    return
                }
                beforeSplice?(ssh, tcp)
                do {
                    try tcp.pipeline.syncOperations.addHandler(tcpGlue)
                    try tcp.syncOptions?.setOption(ChannelOptions.autoRead, value: true)
                } catch {
                    ssh.close(promise: nil)
                    tcp.close(promise: nil)
                }
            })
            try ssh.pipeline.syncOperations.addHandler(sshGlue)
            return ssh.eventLoop.makeSucceededVoidFuture()
        } catch {
            return ssh.eventLoop.makeFailedFuture(error)
        }
    }

    /// Opens a direct-tcpip channel for an accepted socket and splices them.
    /// On failure only that socket is closed (`onFailure` may write a reply first).
    static func openDirect(
        connection: SSHConnection,
        tcp: Channel,
        host: String,
        port: Int,
        beforeSplice: ((Channel, Channel) -> Void)? = nil,
        onFailure: ((Channel) -> Void)? = nil
    ) {
        let origin = tcp.remoteAddress ?? fallbackOrigin()
        Task {
            do {
                _ = try await connection.client.createDirectTCPIPChannel(
                    using: SSHChannelType.DirectTCPIP(targetHost: host, targetPort: port, originatorAddress: origin)
                ) { ssh in
                    attach(ssh: ssh, tcp: tcp, beforeSplice: beforeSplice)
                }
            } catch {
                if let onFailure { onFailure(tcp) } else { tcp.close(promise: nil) }
            }
        }
    }

    // MARK: Listeners

    static func listenLocal(connection: SSHConnection, rule: PortForwardingRule) async throws -> Channel {
        let host = rule.remoteHost?.trimmingCharacters(in: .whitespaces) ?? ""
        let port = rule.remotePort ?? 0
        return try await ServerBootstrap(group: connection.client.eventLoop)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .childChannelOption(ChannelOptions.autoRead, value: false)
            .childChannelInitializer { tcp in
                openDirect(connection: connection, tcp: tcp, host: host, port: port)
                return tcp.eventLoop.makeSucceededVoidFuture()
            }
            .bind(host: rule.effectiveBindAddress, port: rule.localPort)
            .get()
    }

    static func listenSOCKS(connection: SSHConnection, rule: PortForwardingRule) async throws -> Channel {
        try await ServerBootstrap(group: connection.client.eventLoop)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .childChannelInitializer { tcp in
                do {
                    try tcp.pipeline.syncOperations.addHandler(PFSOCKS5Handler { tcp, host, port in
                        openDirect(
                            connection: connection, tcp: tcp, host: host, port: port,
                            beforeSplice: { ssh, tcp in
                                tcp.writeAndFlush(ByteBuffer(bytes: SOCKS5Handshake.successReply), promise: nil)
                                if let socks = try? tcp.pipeline.syncOperations.handler(type: PFSOCKS5Handler.self) {
                                    let early = socks.pending
                                    tcp.pipeline.syncOperations.removeHandler(socks, promise: nil)
                                    if !early.isEmpty { ssh.writeAndFlush(ByteBuffer(bytes: early), promise: nil) }
                                }
                            },
                            onFailure: { tcp in
                                tcp.writeAndFlush(ByteBuffer(bytes: SOCKS5Handshake.connectionRefusedReply))
                                    .whenComplete { _ in tcp.close(promise: nil) }
                            }
                        )
                    })
                    return tcp.eventLoop.makeSucceededVoidFuture()
                } catch {
                    return tcp.eventLoop.makeFailedFuture(error)
                }
            }
            .bind(host: rule.effectiveBindAddress, port: rule.localPort)
            .get()
    }

    /// Handles one forwarded-tcpip channel of a remote (-R) forward: connect
    /// to the local target and splice. A failed connect rejects the channel.
    static func acceptForwarded(_ channel: Channel, targetHost: String, targetPort: Int) -> EventLoopFuture<Void> {
        do {
            try channel.pipeline.syncOperations.addHandler(PFSSHDataCodec())
        } catch {
            return channel.eventLoop.makeFailedFuture(error)
        }
        return ClientBootstrap(group: channel.eventLoop)
            .channelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .channelOption(ChannelOptions.autoRead, value: false)
            .connectTimeout(.seconds(10))
            .connect(host: targetHost, port: targetPort)
            .flatMap { local in
                attach(ssh: channel, tcp: local).flatMapErrorThrowing { error in
                    local.close(promise: nil)
                    throw error
                }
            }
    }
}

/// Resumes a continuation at most once (remote forward open / failure race).
final class PFOnce: Sendable {
    private let fired = OSAllocatedUnfairLock(initialState: false)
    func run(_ body: () -> Void) {
        let first = fired.withLock { done -> Bool in
            if done { return false }
            done = true
            return true
        }
        if first { body() }
    }
}
