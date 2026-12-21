// Metcatty — GPL-3.0-or-later.
// Chat storage (docs/ai/netcatty-catty-spec.md §6.2; appendix E §2.3):
// `<dir>/<sessionId>.json` per chat, written atomically, plus `index.json`
// with the rows of the history drawer. At most 1000 chats (oldest by
// `updatedAt` are removed). All file work runs on this actor, serially.
import Foundation

public actor AIChatPersistence {
    public let directory: URL
    private var index: [String: AIChatIndexEntry] = [:]
    private var loaded = false

    public static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Metcatty/AIChats", isDirectory: true)
    }

    public init(directory: URL = AIChatPersistence.defaultDirectory) {
        self.directory = directory
    }

    private static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .millisecondsSince1970
        return e
    }

    private static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .millisecondsSince1970
        return d
    }

    private var indexURL: URL { directory.appendingPathComponent("index.json") }

    private func fileURL(_ id: String) -> URL? {
        // Ids are UUID strings; never let an id act as a path.
        guard !id.isEmpty, id.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else { return nil }
        return directory.appendingPathComponent("\(id).json")
    }

    /// Rows of every saved chat, newest first. Rebuilds the index from the
    /// chat files when `index.json` is missing or unreadable.
    public func loadIndex() -> [AIChatIndexEntry] {
        ensureLoaded()
        return index.values.sorted { $0.lastMessageAt > $1.lastMessageAt }
    }

    public func load(_ id: String) -> AIChatSession? {
        guard let url = fileURL(id), let data = try? Data(contentsOf: url) else { return nil }
        return try? Self.decoder().decode(AIChatSession.self, from: data)
    }

    /// Writes the chat and its index row. Returns ids removed by the 1000-chat cap.
    @discardableResult
    public func save(_ session: AIChatSession) throws -> [String] {
        ensureLoaded()
        guard let url = fileURL(session.id) else { return [] }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Self.encoder().encode(session).write(to: url, options: .atomic)
        index[session.id] = session.indexEntry
        let evicted = enforceCap()
        try writeIndex()
        return evicted
    }

    public func delete(_ id: String) throws {
        ensureLoaded()
        if let url = fileURL(id), FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        index[id] = nil
        try writeIndex()
    }

    /// Full-text search over saved chats (title + message content + tool
    /// results), run on this actor so the UI never scans files on the main
    /// thread. Returns up to `limit` ids in input order.
    public func search(ids: [String], query: String, limit: Int = 80) -> [String] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty, limit > 0 else { return [] }
        var out: [String] = []
        for id in ids {
            guard out.count < limit else { break }
            guard let saved = loadSync(id) else { continue }
            if saved.title.lowercased().contains(q) {
                out.append(id); continue
            }
            if saved.messages.contains(where: { m in
                m.content.lowercased().contains(q)
                    || (m.toolResults?.contains(where: { $0.content.lowercased().contains(q) }) ?? false)
            }) {
                out.append(id)
            }
        }
        return out
    }

    private func loadSync(_ id: String) -> AIChatSession? {
        guard let url = fileURL(id), let data = try? Data(contentsOf: url) else { return nil }
        return try? Self.decoder().decode(AIChatSession.self, from: data)
    }

    // MARK: Private

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        if let data = try? Data(contentsOf: indexURL),
           let rows = try? Self.decoder().decode([AIChatIndexEntry].self, from: data) {
            for r in rows { index[r.id] = r }
            return
        }
        // Rebuild from the chat files.
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for url in files where url.pathExtension == "json" && url.lastPathComponent != "index.json" {
            guard let data = try? Data(contentsOf: url),
                  let s = try? Self.decoder().decode(AIChatSession.self, from: data) else { continue }
            index[s.id] = s.indexEntry
        }
        if !index.isEmpty { try? writeIndex() }
    }

    private func writeIndex() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let rows = index.values.sorted { $0.updatedAt > $1.updatedAt }
        try Self.encoder().encode(rows).write(to: indexURL, options: .atomic)
    }

    private func enforceCap() -> [String] {
        guard index.count > AIChatTrim.maxSessions else { return [] }
        let doomed = index.values.sorted { $0.updatedAt < $1.updatedAt }.prefix(index.count - AIChatTrim.maxSessions).map(\.id)
        for id in doomed {
            if let url = fileURL(id) { try? FileManager.default.removeItem(at: url) }
            index[id] = nil
        }
        return doomed
    }
}
