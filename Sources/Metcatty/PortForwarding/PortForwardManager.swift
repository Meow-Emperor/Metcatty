// Metcatty — GPL-3.0-or-later.
// Runtime for SSH port forwarding rules (Netcatty semantics):
//   local   (-L): listen bindAddress:localPort here → direct-tcpip remoteHost:remotePort
//   remote  (-R): server listens bindAddress:localPort → we connect remoteHost:remotePort locally
//   dynamic (-D): SOCKS5 (no-auth, CONNECT) on bindAddress:localPort → direct-tcpip
// One SSH connection per rule; auto-reconnect every 3 s, at most 5 tries.
import AppKit
import Citadel
import Foundation
import MetcattyCore
import NIOCore
import NIOPosix

@MainActor
@Observable
final class PortForwardManager {
    enum Status: Equatable { case inactive, connecting, active, error }

    struct State: Equatable {
        var status: Status = .inactive
        var message: String?
    }

    private final class Tunnel {
        var connection: SSHConnection?
        var listener: Channel?
        var task: Task<Void, Never>?
        var manualStop = false
    }

    private(set) var states: [String: State] = [:]
    @ObservationIgnored private var tunnels: [String: Tunnel] = [:]
    @ObservationIgnored private var retries: [String: Int] = [:]
    @ObservationIgnored private var reconnectTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var didAutoStart = false
    @ObservationIgnored private let vault: VaultStore
    @ObservationIgnored private let connector: SSHConnector

    static let maxRetries = 5

    init(vault: VaultStore, connector: SSHConnector) {
        self.vault = vault
        self.connector = connector
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopAll() }
        }
    }

    func state(_ id: String) -> State { states[id] ?? State() }
    func isRunning(_ id: String) -> Bool { [.active, .connecting].contains(state(id).status) }
    var activeCount: Int { states.values.filter { $0.status == .active }.count }

    // MARK: Control

    func autoStartOnce() {
        guard !didAutoStart else { return }
        didAutoStart = true
        for rule in vault.portForwardingRules where rule.autoStart == true { start(rule.id) }
    }

    func toggle(_ id: String) { isRunning(id) ? stop(id) : start(id) }

    func startAll() { for r in vault.portForwardingRules where !isRunning(r.id) { start(r.id) } }
    func stopAll() { for id in Array(tunnels.keys) { stop(id) } }

    func stop(_ id: String) {
        reconnectTasks.removeValue(forKey: id)?.cancel()
        retries[id] = 0
        if let t = tunnels.removeValue(forKey: id) { teardown(t) }
        states[id] = State()
    }

    func start(_ id: String) {
        reconnectTasks.removeValue(forKey: id)?.cancel()
        if let old = tunnels.removeValue(forKey: id) { teardown(old) }
        guard let rule = vault.rule(id: id) else { return }
        let problems = rule.validate()
        if !problems.isEmpty { fail(id, problems.joined(separator: "\n"), retry: false); return }
        guard let hostId = rule.hostId, let host = vault.host(id: hostId) else {
            fail(id, String(localized: "Host not found"), retry: false); return
        }
        guard host.effectiveProtocol == .ssh else {
            fail(id, String(localized: "The relay host must use SSH."), retry: false); return
        }

        let tunnel = Tunnel()
        tunnels[id] = tunnel
        let attempt = retries[id] ?? 0
        states[id] = State(status: .connecting, message: attempt > 0 ? String(localized: "Reconnecting (\(attempt)/\(Self.maxRetries))…") : nil)

        tunnel.task = Task { [weak self] in
            guard let self else { return }
            do {
                let conn = try await self.connector.connect(host) { _ in }
                guard self.tunnels[id] === tunnel, !tunnel.manualStop else { await conn.close(); return }
                tunnel.connection = conn
                conn.client.onDisconnect { [weak self] in
                    Task { @MainActor in self?.connectionDropped(id, tunnel) }
                }
                switch rule.type {
                case .local:
                    tunnel.listener = try await PFPipes.listenLocal(connection: conn, rule: rule)
                    self.markActive(id)
                case .dynamic:
                    tunnel.listener = try await PFPipes.listenSOCKS(connection: conn, rule: rule)
                    self.markActive(id)
                case .remote:
                    let target = rule.effectiveRemoteHost
                    let targetPort = rule.remotePort ?? 0
                    try await conn.client.withRemotePortForward(
                        host: rule.effectiveBindAddress,
                        port: rule.localPort,
                        onOpen: { [weak self] _ in await self?.markActive(id) },
                        handleChannel: { channel, _ in
                            PFPipes.acceptForwarded(channel, targetHost: target, targetPort: targetPort)
                        }
                    )
                }
            } catch is CancellationError {
            } catch {
                guard self.tunnels[id] === tunnel, !tunnel.manualStop else { return }
                self.tunnels.removeValue(forKey: id)
                self.teardown(tunnel)
                self.fail(id, Self.describe(error, rule: rule), retry: true)
            }
        }
    }

    // MARK: Internals

    private func markActive(_ id: String) {
        retries[id] = 0
        states[id] = State(status: .active)
        vault.markRuleUsed(id: id)
    }

    private func connectionDropped(_ id: String, _ tunnel: Tunnel) {
        guard tunnels[id] === tunnel, !tunnel.manualStop else { return }
        tunnels.removeValue(forKey: id)
        teardown(tunnel)
        fail(id, String(localized: "SSH connection lost."), retry: true)
    }

    private func fail(_ id: String, _ message: String, retry: Bool) {
        states[id] = State(status: .error, message: message)
        guard retry, let rule = vault.rule(id: id), rule.effectiveAutoReconnect else { return }
        let n = (retries[id] ?? 0) + 1
        guard n <= Self.maxRetries else { return }
        retries[id] = n
        reconnectTasks[id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.start(id)
        }
    }

    private func teardown(_ t: Tunnel) {
        t.manualStop = true
        t.task?.cancel()
        t.listener?.close(promise: nil)
        let conn = t.connection
        t.connection = nil
        t.listener = nil
        if let conn { Task { await conn.close() } }
    }

    static func describe(_ error: Error, rule: PortForwardingRule) -> String {
        if let io = error as? IOError {
            switch io.errnoCode {
            case EADDRINUSE: return String(localized: "Port \(rule.localPort) is already in use.")
            case EACCES: return String(localized: "No permission to listen on port \(rule.localPort).")
            case EADDRNOTAVAIL: return String(localized: "Bind address \(rule.effectiveBindAddress) is not available on this Mac.")
            default: break
            }
        }
        if rule.type == .remote, String(describing: error).contains("channelCreationFailed") {
            return String(localized: "The server rejected the remote forward (port in use or forwarding disabled by AllowTcpForwarding/GatewayPorts).")
        }
        return SSHSession.describe(error)
    }
}
