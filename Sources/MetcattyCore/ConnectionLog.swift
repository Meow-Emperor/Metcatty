// Metcatty — derived from Netcatty (domain/connectionLog.ts), GPL-3.0-or-later.
// Connection history: one entry per connection attempt, updated as it
// progresses. Persisted as JSON next to vault.json (no secrets).
import Foundation
import Observation

public struct ConnectionLogEntry: Codable, Hashable, Sendable, Identifiable {
    public enum Outcome: String, Codable, Sendable { case connecting, connected, failed, closed }
    public var id: String
    public var hostId: String?
    public var hostLabel: String
    public var address: String
    public var protocolName: String
    public var startedAt: Date
    public var connectedAt: Date?
    public var endedAt: Date?
    public var outcome: Outcome
    public var message: String?
    /// Progress lines (connecting to jump host …, authentication …).
    public var events: [String]

    public init(hostId: String?, hostLabel: String, address: String, protocolName: String) {
        id = UUID().uuidString
        self.hostId = hostId
        self.hostLabel = hostLabel
        self.address = address
        self.protocolName = protocolName
        startedAt = Date()
        outcome = .connecting
        events = []
    }

    public var duration: TimeInterval? {
        guard let connectedAt else { return nil }
        return (endedAt ?? Date()).timeIntervalSince(connectedAt)
    }
}

@MainActor
@Observable
public final class ConnectionLogStore {
    public private(set) var entries: [ConnectionLogEntry] = []
    @ObservationIgnored private let fileURL: URL?
    @ObservationIgnored private var saveScheduled = false
    public static let limit = 500

    public init(fileURL: URL?) {
        self.fileURL = fileURL
        if let fileURL, let data = try? Data(contentsOf: fileURL) {
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .millisecondsSince1970
            entries = (try? dec.decode([ConnectionLogEntry].self, from: data)) ?? []
        }
        // Entries left "connecting"/"connected" by a crash or quit are closed.
        for i in entries.indices where entries[i].outcome == .connecting || entries[i].outcome == .connected {
            entries[i].outcome = .closed
            entries[i].endedAt = entries[i].endedAt ?? entries[i].connectedAt ?? entries[i].startedAt
        }
    }

    public static func live() -> ConnectionLogStore {
        ConnectionLogStore(fileURL: VaultStore.defaultDirectory.appendingPathComponent("connection-logs.json"))
    }

    @discardableResult
    public func begin(hostId: String?, hostLabel: String, address: String, protocolName: String) -> String {
        let e = ConnectionLogEntry(hostId: hostId, hostLabel: hostLabel, address: address, protocolName: protocolName)
        entries.insert(e, at: 0)
        if entries.count > Self.limit { entries.removeLast(entries.count - Self.limit) }
        scheduleSave()
        return e.id
    }

    public func event(_ id: String, _ text: String) {
        update(id) { if $0.events.count < 50 { $0.events.append(text) } }
    }

    public func connected(_ id: String) {
        update(id) { $0.outcome = .connected; $0.connectedAt = Date() }
    }

    public func failed(_ id: String, message: String) {
        update(id) { $0.outcome = .failed; $0.endedAt = Date(); $0.message = message }
    }

    public func closed(_ id: String, message: String?) {
        update(id) {
            guard $0.outcome == .connecting || $0.outcome == .connected else { return }
            $0.outcome = .closed; $0.endedAt = Date(); $0.message = message
        }
    }

    public func clear() {
        entries.removeAll()
        scheduleSave()
    }

    private func update(_ id: String, _ body: (inout ConnectionLogEntry) -> Void) {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
        body(&entries[i])
        scheduleSave()
    }

    private func scheduleSave() {
        guard fileURL != nil, !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            MainActor.assumeIsolated {
                self?.saveScheduled = false
                self?.save()
            }
        }
    }

    public func save() {
        guard let fileURL else { return }
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .millisecondsSince1970
        guard let data = try? enc.encode(entries) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }
}
