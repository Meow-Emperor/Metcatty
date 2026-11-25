// Metcatty — GPL-3.0-or-later.
// Vault state + JSON persistence (secrets go to `SecretStore`).
import Foundation
import Observation

@MainActor
@Observable
public final class VaultStore {
    public private(set) var snapshot: VaultSnapshot
    public let secrets: SecretStore
    @ObservationIgnored private let fileURL: URL?
    public var lastError: String?

    public var hosts: [Host] { snapshot.hosts }
    public var keys: [SSHKey] { snapshot.keys }
    public var identities: [Identity] { snapshot.identities }
    public var snippets: [Snippet] { snapshot.snippets }
    public var knownHosts: [KnownHost] { snapshot.knownHosts }
    public var groupTree: [GroupNode] { GroupTree.build(hosts: snapshot.hosts, customGroups: snapshot.customGroups) }

    public static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Metcatty", isDirectory: true)
    }

    /// `fileURL == nil` keeps everything in memory (tests / previews).
    public init(fileURL: URL?, secrets: SecretStore) {
        self.fileURL = fileURL
        self.secrets = secrets
        self.snapshot = VaultSnapshot()
        if let fileURL, let data = try? Data(contentsOf: fileURL) {
            do {
                snapshot = try JSONDecoder().decode(VaultSnapshot.self, from: data)
            } catch {
                lastError = String(localized: "Failed to read vault: \(error.localizedDescription)")
                // Keep a copy of the unreadable file instead of overwriting it.
                let backup = fileURL.deletingPathExtension().appendingPathExtension("corrupt-\(Int(Date().timeIntervalSince1970)).json")
                try? FileManager.default.copyItem(at: fileURL, to: backup)
            }
        }
    }

    public static func live() -> VaultStore {
        VaultStore(fileURL: defaultDirectory.appendingPathComponent("vault.json"), secrets: KeychainSecretStore())
    }

    // MARK: Persistence

    public func save() {
        guard let fileURL else { return }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try enc.encode(snapshot)
            try data.write(to: fileURL, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            lastError = String(localized: "Failed to save vault: \(error.localizedDescription)")
        }
    }

    private func mutate(_ body: (inout VaultSnapshot) -> Void) {
        body(&snapshot)
        save()
    }

    // MARK: Hosts

    public func host(id: String) -> Host? { snapshot.hosts.first { $0.id == id } }

    public func upsert(_ host: Host, password: String? = nil) {
        var host = host
        if let g = host.group { host.group = GroupTree.normalize(g).isEmpty ? nil : GroupTree.normalize(g) }
        mutate { s in
            if let i = s.hosts.firstIndex(where: { $0.id == host.id }) { s.hosts[i] = host } else { s.hosts.append(host) }
        }
        if let password { setSecret(password, .hostPassword(hostId: host.id)) }
    }

    public func deleteHost(id: String) {
        mutate { s in
            s.hosts.removeAll { $0.id == id }
            // Drop the deleted host from other hosts' jump chains.
            for i in s.hosts.indices {
                if var chain = s.hosts[i].hostChain {
                    chain.hostIds.removeAll { $0 == id }
                    s.hosts[i].hostChain = chain.hostIds.isEmpty ? nil : chain
                }
            }
        }
        setSecret(nil, .hostPassword(hostId: id))
        setSecret(nil, .hostTotp(hostId: id))
        setSecret(nil, .proxyPassword(hostId: id))
    }

    /// Stores (or clears, with "") an arbitrary host-scoped secret.
    public func setHostSecret(_ value: String?, _ key: SecretKey) {
        guard let value else { return }
        setSecret(value, key)
    }

    public func markConnected(hostId: String) {
        mutate { s in
            if let i = s.hosts.firstIndex(where: { $0.id == hostId }) {
                s.hosts[i].lastConnectedAt = Date().timeIntervalSince1970 * 1000
            }
        }
    }

    public func addGroup(_ path: String) {
        let p = GroupTree.normalize(path)
        guard !p.isEmpty else { return }
        mutate { s in if !s.customGroups.contains(p) { s.customGroups.append(p) } }
    }

    /// Renames/moves a group and everything below it (hosts, sub-groups, configs).
    public func renameGroup(_ oldPath: String, to newPath: String) {
        let old = GroupTree.normalize(oldPath)
        let new = GroupTree.normalize(newPath)
        guard !old.isEmpty, !new.isEmpty, old != new, !new.hasPrefix(old + "/") else { return }
        func remap(_ path: String) -> String? {
            let p = GroupTree.normalize(path)
            if p == old { return new }
            if p.hasPrefix(old + "/") { return new + p.dropFirst(old.count) }
            return nil
        }
        mutate { s in
            for i in s.hosts.indices {
                if let g = s.hosts[i].group, let m = remap(g) { s.hosts[i].group = m }
            }
            var seen = Set<String>()
            s.customGroups = (s.customGroups.map { remap($0) ?? $0 } + [new]).filter { seen.insert($0).inserted }
            for i in s.groupConfigs.indices {
                if let m = remap(s.groupConfigs[i].path) { s.groupConfigs[i].path = m }
            }
        }
    }

    /// Deletes a group and its sub-groups. Hosts inside move to the parent
    /// group (or become ungrouped). Returns the number of hosts moved.
    @discardableResult
    public func deleteGroup(_ path: String) -> Int {
        let target = GroupTree.normalize(path)
        guard !target.isEmpty else { return 0 }
        let parentParts = target.split(separator: "/").dropLast()
        let parent: String? = parentParts.isEmpty ? nil : parentParts.joined(separator: "/")
        var moved = 0
        mutate { s in
            for i in s.hosts.indices where GroupTree.contains(path: target, hostGroup: s.hosts[i].group) {
                s.hosts[i].group = parent
                moved += 1
            }
            s.customGroups.removeAll { GroupTree.contains(path: target, hostGroup: $0) }
            s.groupConfigs.removeAll { GroupTree.contains(path: target, hostGroup: $0.path) }
        }
        return moved
    }

    public func hostCount(inGroup path: String) -> Int {
        snapshot.hosts.filter { GroupTree.contains(path: GroupTree.normalize(path), hostGroup: $0.group) }.count
    }

    public func groupConfig(for path: String?) -> GroupConfig? {
        guard let path else { return nil }
        // Nearest ancestor config wins (prod/db → prod/db, then prod).
        var parts = GroupTree.normalize(path).split(separator: "/").map(String.init)
        while !parts.isEmpty {
            let p = parts.joined(separator: "/")
            if let c = snapshot.groupConfigs.first(where: { GroupTree.normalize($0.path) == p }) { return c }
            parts.removeLast()
        }
        return nil
    }

    // MARK: Keys / identities / snippets

    public func key(id: String?) -> SSHKey? { id.flatMap { id in snapshot.keys.first { $0.id == id } } }
    public func identity(id: String?) -> Identity? { id.flatMap { id in snapshot.identities.first { $0.id == id } } }

    public func upsert(_ key: SSHKey, privateKey: String?, passphrase: String?) {
        mutate { s in
            if let i = s.keys.firstIndex(where: { $0.id == key.id }) { s.keys[i] = key } else { s.keys.append(key) }
        }
        if let privateKey { setSecret(privateKey, .keyPrivate(keyId: key.id)) }
        if let passphrase { setSecret(passphrase, .keyPassphrase(keyId: key.id)) }
    }

    public func deleteKey(id: String) {
        mutate { s in
            s.keys.removeAll { $0.id == id }
            for i in s.hosts.indices where s.hosts[i].identityFileId == id { s.hosts[i].identityFileId = nil }
        }
        setSecret(nil, .keyPrivate(keyId: id))
        setSecret(nil, .keyPassphrase(keyId: id))
    }

    public func upsert(_ identity: Identity, password: String?) {
        mutate { s in
            if let i = s.identities.firstIndex(where: { $0.id == identity.id }) { s.identities[i] = identity } else { s.identities.append(identity) }
        }
        if let password { setSecret(password, .identityPassword(identityId: identity.id)) }
    }

    public func upsert(_ snippet: Snippet) {
        mutate { s in
            if let i = s.snippets.firstIndex(where: { $0.id == snippet.id }) { s.snippets[i] = snippet } else { s.snippets.append(snippet) }
        }
    }

    public func deleteSnippet(id: String) { mutate { $0.snippets.removeAll { $0.id == id } } }

    // MARK: Known hosts

    public func knownHost(hostname: String, port: Int) -> [KnownHost] {
        snapshot.knownHosts.filter { $0.hostname.caseInsensitiveCompare(hostname) == .orderedSame && $0.port == port }
    }

    public func trust(_ entry: KnownHost) {
        mutate { s in
            s.knownHosts.removeAll {
                $0.hostname.caseInsensitiveCompare(entry.hostname) == .orderedSame && $0.port == entry.port && $0.keyType == entry.keyType
            }
            s.knownHosts.append(entry)
        }
    }

    public func deleteKnownHost(id: String) { mutate { $0.knownHosts.removeAll { $0.id == id } } }

    // MARK: Port forwarding rules

    public var portForwardingRules: [PortForwardingRule] { snapshot.portForwardingRules }

    public func rule(id: String) -> PortForwardingRule? { snapshot.portForwardingRules.first { $0.id == id } }

    public func upsert(_ rule: PortForwardingRule) {
        mutate { s in
            if let i = s.portForwardingRules.firstIndex(where: { $0.id == rule.id }) {
                s.portForwardingRules[i] = rule
            } else {
                s.portForwardingRules.append(rule)
            }
        }
    }

    public func deleteRule(id: String) { mutate { $0.portForwardingRules.removeAll { $0.id == id } } }

    /// Copies a rule (new id, label + " (Copy)", no auto-start bookkeeping
    /// changes) and inserts it right after the original. Returns the copy.
    @discardableResult
    public func duplicateRule(id: String) -> PortForwardingRule? {
        guard let idx = snapshot.portForwardingRules.firstIndex(where: { $0.id == id }) else { return nil }
        var copy = snapshot.portForwardingRules[idx]
        copy.id = UUID().uuidString
        copy.label = copy.displayLabel + " (Copy)"
        copy.createdAt = Date().timeIntervalSince1970 * 1000
        copy.lastUsedAt = nil
        mutate { $0.portForwardingRules.insert(copy, at: idx + 1) }
        return copy
    }

    /// Records the last time a rule became active.
    public func markRuleUsed(id: String) {
        mutate { s in
            if let i = s.portForwardingRules.firstIndex(where: { $0.id == id }) {
                s.portForwardingRules[i].lastUsedAt = Date().timeIntervalSince1970 * 1000
            }
        }
    }

    // MARK: Import

    /// Merges an import by id: existing records with the same id are replaced.
    @discardableResult
    public func merge(_ result: ImportResult) -> ImportSummary {
        var summary = ImportSummary()
        mutate { s in
            func mergeById<T: Identifiable>(_ existing: inout [T], _ incoming: [T]) -> Int where T.ID == String {
                for item in incoming {
                    if let i = existing.firstIndex(where: { $0.id == item.id }) { existing[i] = item } else { existing.append(item) }
                }
                return incoming.count
            }
            summary.hosts = mergeById(&s.hosts, result.snapshot.hosts)
            summary.keys = mergeById(&s.keys, result.snapshot.keys)
            summary.identities = mergeById(&s.identities, result.snapshot.identities)
            summary.snippets = mergeById(&s.snippets, result.snapshot.snippets)
            summary.knownHosts = mergeById(&s.knownHosts, result.snapshot.knownHosts)
            summary.portForwardingRules = mergeById(&s.portForwardingRules, result.snapshot.portForwardingRules)
            for g in result.snapshot.customGroups where !s.customGroups.contains(g) { s.customGroups.append(g) }
            for gc in result.snapshot.groupConfigs {
                if let i = s.groupConfigs.firstIndex(where: { $0.path == gc.path }) { s.groupConfigs[i] = gc } else { s.groupConfigs.append(gc) }
            }
        }
        for (key, value) in result.secrets {
            setSecret(value, key)
            summary.secrets += 1
        }
        return summary
    }

    private func setSecret(_ value: String?, _ key: SecretKey) {
        do { try secrets.set(value, for: key) } catch { lastError = error.localizedDescription }
    }
}

public struct ImportSummary: Sendable, Equatable {
    public var hosts = 0, keys = 0, identities = 0, snippets = 0, knownHosts = 0, secrets = 0
    public var portForwardingRules = 0
    public init() {}
}
