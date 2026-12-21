// Metcatty — GPL-3.0-or-later.
// Chat list, per-scope panel view and drafts, and debounced persistence
// (docs/ai/netcatty-catty-spec.md §6.2, §9.1, §9.3; appendix E §2.2–§2.3).
// The runtime (AIAgentRuntime) writes turn events into the sessions; this
// store only owns which chats exist, which one each scope shows, and saving.
import Foundation
import MetcattyCore
import Observation

@MainActor
@Observable
final class AIChatStore {
    /// Rows of every saved chat (index.json), kept in sync with loaded chats.
    private(set) var rows: [AIChatIndexEntry] = []
    /// Chats loaded into memory.
    private(set) var sessions: [String: AIChatSessionState] = [:]
    /// scope key → draft or session (each scope has its own view, §9.1).
    var panelViews: [String: AIPanelView] = [:]
    /// The history drawer replaces the message area.
    var historyOpen = false
    private(set) var indexLoaded = false

    @ObservationIgnored private var drafts: [String: AIComposerDraft] = [:]
    @ObservationIgnored private let persistence: AIChatPersistence
    @ObservationIgnored private var dirty: Set<String> = []
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    /// Messages kept per saved chat (from AISettingsStore).
    @ObservationIgnored var messageCap: () -> Int = { AIChatTrim.defaultCap }
    /// Called with chat ids removed by the 1000-chat cap.
    @ObservationIgnored var onEvicted: ([String]) -> Void = { _ in }

    init(persistence: AIChatPersistence = AIChatPersistence()) {
        self.persistence = persistence
        Task { await loadIndex() }
    }

    func loadIndex() async {
        let loaded = await persistence.loadIndex()
        // Keep rows of chats created before the index finished loading.
        let known = Set(rows.map(\.id))
        rows = (rows + loaded.filter { !known.contains($0.id) }).sorted { $0.lastMessageAt > $1.lastMessageAt }
        indexLoaded = true
    }

    // MARK: Drafts & panel view

    func draft(for scopeKey: String) -> AIComposerDraft {
        if let d = drafts[scopeKey] { return d }
        let d = AIComposerDraft()
        drafts[scopeKey] = d
        return d
    }

    func panelView(for scopeKey: String) -> AIPanelView { panelViews[scopeKey] ?? .draft }

    /// The chat shown for a scope, if it is loaded.
    func currentSession(for scopeKey: String) -> AIChatSessionState? {
        guard case .session(let id) = panelView(for: scopeKey) else { return nil }
        return sessions[id]
    }

    // MARK: Chats

    func create(scope: AISessionScope) -> AIChatSessionState {
        let session = AIChatSessionState(AIChatSession(scope: scope))
        sessions[session.id] = session
        upsertRow(session)
        return session
    }

    /// Loads a saved chat (no-op when already loaded).
    func load(_ id: String) async -> AIChatSessionState? {
        if let s = sessions[id] { return s }
        guard let saved = await persistence.load(id) else { return nil }
        if let s = sessions[id] { return s }   // loaded meanwhile
        let state = AIChatSessionState(saved)
        sessions[id] = state
        return state
    }

    /// Forgets a chat everywhere and deletes its file. Callers stop its turn first.
    func remove(_ id: String) {
        sessions[id] = nil
        rows.removeAll { $0.id == id }
        dirty.remove(id)
        for (key, view) in panelViews where view == .session(id) { panelViews[key] = .draft }
        Task { try? await persistence.delete(id) }
    }

    /// History rows visible from a scope, best match first (appendix E §2.2).
    func historyRows(for scope: AISessionScope, aliveTargets: Set<String>) -> [AIChatIndexEntry] {
        rows.compactMap { row -> (AIChatIndexEntry, Int)? in
            let alive = row.scope.targetId.map { aliveTargets.contains($0) } ?? false
            let rank = AIScopeMatch.rank(session: row.scope, panel: scope, sessionTargetAlive: alive)
            return rank > 0 ? (row, rank) : nil
        }
        .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.lastMessageAt > $1.0.lastMessageAt }
        .map(\.0)
    }

    /// Chat to resume automatically when a scope opens: only exact-scope matches (rank 3).
    func resumeCandidate(for scope: AISessionScope) -> String? {
        rows.filter { $0.scope.type == scope.type && $0.scope.targetId == scope.targetId }
            .max { $0.lastMessageAt < $1.lastMessageAt }?.id
    }

    /// Full-text search over the given history rows (title + message text, case-insensitive).
    /// The scan runs off the main actor and stops as soon as the task is
    /// cancelled (typing in the search field cancels the previous task).
    func searchRows(_ rows: [AIChatIndexEntry], query: String) async -> [AIChatIndexEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return rows }
        // Snapshot in-memory message texts cheaply (copy-on-write strings) on
        // the main actor; matching itself happens off the main thread.
        var snapshot: [String: [String]] = [:]
        for row in rows {
            if let s = sessions[row.id] {
                snapshot[row.id] = s.messages.map(\.text)
            }
        }
        let rowsCopy = rows
        let persistence = self.persistence
        return await Self.searchChats(rows: rowsCopy, snapshot: snapshot, query: q, persistence: persistence)
    }

    private nonisolated static func searchChats(rows: [AIChatIndexEntry], snapshot: [String: [String]],
                                                query q: String, persistence: AIChatPersistence) async -> [AIChatIndexEntry] {
        var out: [AIChatIndexEntry] = []
        for row in rows {
            if Task.isCancelled || out.count >= 80 { break }
            if row.title.lowercased().contains(q) { out.append(row); continue }
            if let texts = snapshot[row.id] {
                if texts.contains(where: { $0.lowercased().contains(q) }) { out.append(row) }
                continue
            }
            if Task.isCancelled { break }
            let ids = await persistence.search(ids: [row.id], query: q, limit: 1)
            if !ids.isEmpty { out.append(row) }
        }
        return out
    }

    // MARK: Saving (debounced, §6.2: 0.5–1 s)

    func markChanged(_ session: AIChatSessionState) {
        guard sessions[session.id] === session else { return }
        session.updatedAt = Date()
        upsertRow(session)
        dirty.insert(session.id)
        guard saveTask == nil else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            await self?.flush()
        }
    }

    /// Chats changed since the last write (checked before quitting).
    var hasUnsavedChanges: Bool { !dirty.isEmpty }

    /// Writes every changed chat now.
    func flush() async {
        saveTask = nil
        let ids = dirty
        dirty = []
        let cap = AIChatTrim.clampCap(messageCap())
        for id in ids {
            guard let s = sessions[id], s.hasContent else { continue }
            var snapshot = s.snapshot
            snapshot.messages = AIChatTrim.trim(snapshot.messages, cap: cap)
            if let evicted = try? await persistence.save(snapshot), !evicted.isEmpty {
                rows.removeAll { evicted.contains($0.id) }
                onEvicted(evicted)
            }
        }
    }

    private func upsertRow(_ s: AIChatSessionState) {
        let row = AIChatIndexEntry(id: s.id, title: s.title, scope: s.scope, createdAt: s.createdAt, updatedAt: s.updatedAt,
                                   lastMessageAt: s.lastMessageAt,
                                   messageCount: s.messages.filter { $0.role == .user || $0.role == .assistant }.count)
        rows.removeAll { $0.id == s.id }
        guard s.hasContent else { return }   // empty chats are not listed
        let i = rows.firstIndex { $0.lastMessageAt < row.lastMessageAt } ?? rows.count
        rows.insert(row, at: i)
    }
}
