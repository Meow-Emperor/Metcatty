// Metcatty — GPL-3.0-or-later.
import AppKit
import Citadel
import Foundation
import MetcattyCore
import NIOCore
import NIOSSH
import SwiftTerm

/// Interactive SSH shell rendered by a SwiftTerm `TerminalView`.
final class SSHSession: TerminalSession {
    let host: Host
    private let connector: SSHConnector
    private let logs: ConnectionLogStore?
    private(set) var connection: SSHConnection?
    private var writer: TTYStdinWriter?
    private var runTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    /// Automatic reconnect attempts made since the last successful connection.
    private var reconnectAttempt = 0
    private var userClosed = false

    init(host: Host, connector: SSHConnector, settings: AppSettings, appearance: TerminalAppearance, logs: ConnectionLogStore?) {
        self.host = host
        self.connector = connector
        self.logs = logs
        super.init(title: host.displayName, hostId: host.id, settings: settings, appearance: appearance)
        if let cs = host.charset, !cs.isEmpty { charset = cs }
    }

    override var isLocal: Bool { false }

    override func start() {
        userClosed = false
        reconnectTask?.cancel()
        reconnectTask = nil
        runTask?.cancel()
        runTask = Task { [weak self] in await self?.run() }
    }

    /// Manual reconnect (resets the automatic attempt counter).
    func reconnect() {
        reconnectAttempt = 0
        feedNotice("\r\n\u{1b}[2m— \(String(localized: "reconnecting")) —\u{1b}[0m\r\n")
        start()
    }

    override func close() {
        userClosed = true
        super.close() // flushes the session log before the transport is torn down
        reconnectTask?.cancel()
        runTask?.cancel()
        let conn = connection
        connection = nil
        writer = nil
        Task { await conn?.close() }
        status = .closed(nil)
    }

    private func feedNotice(_ text: String) {
        terminalView?.feed(text: text)
    }

    private func run() async {
        let address = "\(connector.username(for: host))@\(host.hostname):\(connector.effectivePort(host))"
        let logId = logs?.begin(hostId: host.id, hostLabel: host.displayName, address: address, protocolName: "SSH")
        var connectedThisRun = false
        do {
            status = .connecting(String(localized: "Connecting…"))
            let conn = try await connector.connect(host) { [weak self] message in
                self?.status = .connecting(message)
                self?.feedNotice("\u{1b}[2m\(message)\u{1b}[0m\r\n")
                if let logId { self?.logs?.event(logId, message) }
            }
            try Task.checkCancellation()
            connection = conn
            connectedThisRun = true
            reconnectAttempt = 0
            if let logId { logs?.connected(logId) }
            let request = SSHChannelRequestEvent.PseudoTerminalRequest(
                wantReply: true,
                term: "xterm-256color",
                terminalCharacterWidth: cols,
                terminalRowHeight: rows,
                terminalPixelWidth: 0,
                terminalPixelHeight: 0,
                terminalModes: SSHTerminalModes([:])
            )
            var env = (host.environmentVariables ?? []).map {
                SSHChannelRequestEvent.EnvironmentRequest(wantReply: false, name: $0.name, value: $0.value)
            }
            if TerminalCharset.isUTF8(charset) {
                env.append(.init(wantReply: false, name: "LANG", value: "en_US.UTF-8"))
            }
            env.append(.init(wantReply: false, name: "COLORTERM", value: "truecolor"))

            status = .connected
            let startup = host.startupCommand ?? connector.vault.groupConfig(for: host.group)?.startupCommand
            try await conn.client.withPTY(request, environment: env) { inbound, outbound in
                self.writer = outbound
                try? await outbound.changeSize(cols: self.cols, rows: self.rows, pixelWidth: 0, pixelHeight: 0)
                if let startup, !startup.isEmpty {
                    self.deliverInput(Array((startup + "\r").utf8)[...])
                }
                for try await chunk in inbound {
                    switch chunk {
                    case .stdout(let buffer), .stderr(let buffer):
                        self.receive(Array(buffer: buffer)[...])
                    }
                }
            }
            writer = nil
            if !conn.client.isConnected, !userClosed {
                // The transport died (e.g. keepalive timeout) rather than the shell exiting.
                throw SSHSessionError.connectionLost
            }
            status = .closed(String(localized: "Connection closed"))
            if let logId { logs?.closed(logId, message: String(localized: "Session ended")) }
            feedNotice("\r\n\u{1b}[2m— \(String(localized: "connection closed")) —\u{1b}[0m\r\n")
            // The remote shell ended: nothing will be appended any more.
            stopSessionLog()
            if !userClosed { onShellExit?(self) }
        } catch is CancellationError {
            writer = nil
            if let logId { logs?.closed(logId, message: nil) }
        } catch {
            writer = nil
            let message = Self.describe(error)
            if let logId {
                if connectedThisRun { logs?.closed(logId, message: message) } else { logs?.failed(logId, message: message) }
            }
            feedNotice("\r\n\u{1b}[31m✖ \(message)\u{1b}[0m\r\n")
            let chain = connectedThisRun || reconnectAttempt > 0
            if chain, !userClosed, settings.autoReconnect, reconnectAttempt < settings.autoReconnectAttempts {
                // The log keeps running across an automatic reconnect: it is one
                // continuous session log, exactly like Netcatty's manual log.
                scheduleAutoReconnect(after: message)
            } else {
                status = .failed(message)
                // Nothing will be appended after this point.
                stopSessionLog()
            }
        }
        await connection?.close()
        connection = nil
    }

    private func scheduleAutoReconnect(after message: String) {
        reconnectAttempt += 1
        let delay = min(30, 2 << min(reconnectAttempt - 1, 4)) // 2, 4, 8, 16, 30 s
        let attempt = reconnectAttempt, total = settings.autoReconnectAttempts
        status = .connecting(String(localized: "Connection lost. Reconnecting in \(delay)s (attempt \(attempt) of \(total))…"))
        feedNotice("\u{1b}[2m\(String(localized: "Reconnecting in \(delay)s (attempt \(attempt) of \(total))…"))\u{1b}[0m\r\n")
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, !self.userClosed else { return }
            self.runTask = Task { [weak self] in await self?.run() }
        }
    }

    static func describe(_ error: Error) -> String {
        if let e = error as? LocalizedError, let d = e.errorDescription { return d }
        let text = String(describing: error)
        if text.contains("allAuthenticationOptionsFailed") || text.contains("authentication") {
            return String(localized: "Authentication failed (\(text))")
        }
        return text
    }

    // MARK: AI execution

    /// Remote login shell flavour, probed once per session (3 s, exec channel).
    private(set) var remoteShellKind: ShellKind?
    private var shellProbe: Task<ShellKind, Never>?

    override var aiShellKind: ShellKind { remoteShellKind ?? .posix }

    /// The interactive channel is open; otherwise only the invisible fallback works.
    override var canExecuteInPTY: Bool { status == .connected && writer != nil }

    /// Reads the login shell (`$SHELL`) so fish gets the fish wrapper. Falls
    /// back to POSIX when the probe fails or takes longer than 3 s.
    func ensureShellKind() async {
        guard remoteShellKind == nil, let raw = connection?.client else { return }
        let client = UncheckedSendable(value: raw)
        if shellProbe == nil {
            shellProbe = Task {
                await withTaskGroup(of: ShellKind?.self) { group in
                    group.addTask {
                        guard let out = try? await client.value.executeCommand("printf %s \"$SHELL\"", maxResponseSize: 4096) else { return nil }
                        let path = String(buffer: out).trimmingCharacters(in: .whitespacesAndNewlines)
                        return path.isEmpty ? nil : ShellKind(shellPath: path)
                    }
                    group.addTask {
                        try? await Task.sleep(for: .seconds(3))
                        return nil
                    }
                    let first = await group.next() ?? nil
                    group.cancelAll()
                    return first ?? .posix
                }
            }
        }
        remoteShellKind = await shellProbe?.value ?? .posix
    }

    /// Invisible fallback through an exec channel (fixes D-07).
    override func executeFallback(_ command: String, timeout: TimeInterval) async -> TerminalExecResult {
        guard let client = connection?.client else {
            return .failure("No terminal stream or SSH client available for this session")
        }
        let outcome = await SSHFallbackExec.run(client: client, command: command, timeout: timeout,
                                                limit: LocalFallbackExec.outputLimit)
        return outcome.result(charset: charset)
    }

    // MARK: Transport

    override func transmit(_ bytes: ArraySlice<UInt8>) {
        guard let writer else { return }
        let buffer = ByteBuffer(bytes: bytes)
        Task { try? await writer.write(buffer) }
    }

    override func terminalResized(cols: Int, rows: Int) {
        guard let writer else { return }
        Task { try? await writer.changeSize(cols: cols, rows: rows, pixelWidth: 0, pixelHeight: 0) }
    }
}

enum SSHSessionError: LocalizedError {
    case connectionLost
    var errorDescription: String? { String(localized: "Connection lost") }
}
