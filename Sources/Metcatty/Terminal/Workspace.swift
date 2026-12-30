// Metcatty — GPL-3.0-or-later.
import Foundation
import Observation

enum SplitAxis { case horizontal, vertical }

/// A node in a tab's split tree: either a terminal leaf or a split container.
@MainActor
@Observable
final class PaneNode: Identifiable {
    let id = UUID()
    var session: TerminalSession?
    var axis: SplitAxis = .horizontal
    var children: [PaneNode] = []
    /// Share of the parent's space, relative to the siblings.
    var weight: Double = 1
    @ObservationIgnored weak var parent: PaneNode?

    init(session: TerminalSession) { self.session = session }
    init(axis: SplitAxis, children: [PaneNode]) {
        self.axis = axis
        self.children = children
        for c in children { c.parent = self }
    }

    var isLeaf: Bool { session != nil }

    var leaves: [TerminalSession] {
        if let session { return [session] }
        return children.flatMap(\.leaves)
    }

    func leaf(for sessionId: UUID) -> PaneNode? {
        if session?.id == sessionId { return self }
        for c in children { if let n = c.leaf(for: sessionId) { return n } }
        return nil
    }
}

@MainActor
@Observable
final class WorkspaceTab: Identifiable {
    enum Content {
        case terminal(PaneNode)
        case sftp(SFTPBrowserModel)
    }

    let id = UUID()
    var root: PaneNode?
    var sftp: SFTPBrowserModel?
    var focusedSessionId: UUID?
    /// Terminal-embedded SFTP side panel (Netcatty SftpSidePanel).
    var showSFTPPanel = false
    /// Opted out of app-wide broadcast (see `AppModel.broadcastEnabled`).
    var broadcastExcluded = false
    /// Compose bar (edit a command line before sending it).
    var showComposeBar = false
    /// Shown in its own window instead of the main window.
    var isDetached = false
    /// Vault host of an SFTP tab (for session restore).
    var sftpHostId: String?
    @ObservationIgnored private var sidePanels: [UUID: SFTPSidePanelModel] = [:]

    func sidePanel(for session: TerminalSession, transfers: TransferQueue) -> SFTPSidePanelModel {
        if let m = sidePanels[session.id] { return m }
        let m = SFTPSidePanelModel(session: session, transfers: transfers)
        sidePanels[session.id] = m
        return m
    }

    init(session: TerminalSession) {
        root = PaneNode(session: session)
        focusedSessionId = session.id
    }

    init(root: PaneNode, focused: UUID?) {
        self.root = root
        focusedSessionId = focused ?? root.leaves.first?.id
    }

    init(sftp: SFTPBrowserModel) { self.sftp = sftp }

    var sessions: [TerminalSession] { root?.leaves ?? [] }

    var focusedSession: TerminalSession? {
        sessions.first { $0.id == focusedSessionId } ?? sessions.first
    }

    var title: String {
        if let sftp { return "SFTP · \(sftp.title)" }
        let s = sessions
        guard let first = focusedSession ?? s.first else { return String(localized: "Empty") }
        return s.count > 1 ? "\(first.title) +\(s.count - 1)" : first.title
    }

    var systemImage: String {
        if sftp != nil { return "folder" }
        return (focusedSession?.isLocal ?? true) ? "terminal" : "network"
    }

    /// Replaces the focused leaf with a split containing it and `newSession`.
    func split(with newSession: TerminalSession, axis: SplitAxis) {
        guard let root else { return }
        guard let focusedId = focusedSession?.id, let leaf = root.leaf(for: focusedId) else { return }
        let newLeaf = PaneNode(session: newSession)
        if let parent = leaf.parent, parent.axis == axis, let idx = parent.children.firstIndex(where: { $0 === leaf }) {
            // The new pane gets an average share; the others keep their proportions.
            newLeaf.weight = parent.children.reduce(0) { $0 + $1.weight } / Double(parent.children.count)
            parent.children.insert(newLeaf, at: idx + 1)
            newLeaf.parent = parent
        } else {
            // Turn the leaf into a container in place (keeps parent links intact).
            let moved = PaneNode(session: leaf.session!)
            leaf.session = nil
            leaf.axis = axis
            leaf.children = [moved, newLeaf]
            moved.parent = leaf
            newLeaf.parent = leaf
        }
        focusedSessionId = newSession.id
    }

    /// Removes a pane; returns false when the tab became empty.
    @discardableResult
    func remove(sessionId: UUID) -> Bool {
        guard let root, let leaf = root.leaf(for: sessionId) else { return !sessions.isEmpty }
        leaf.session?.close()
        sidePanels.removeValue(forKey: sessionId)?.stop()
        if leaf === root {
            self.root = nil
            return false
        }
        guard let parent = leaf.parent else { return true }
        parent.children.removeAll { $0 === leaf }
        if parent.children.count == 1 {
            // Collapse the single remaining child into the parent.
            let only = parent.children[0]
            parent.session = only.session
            parent.axis = only.axis
            parent.children = only.children
            for c in parent.children { c.parent = parent }
        }
        if focusedSessionId == sessionId { focusedSessionId = sessions.first?.id }
        return true
    }

    func closeAll() {
        for p in sidePanels.values { p.stop() }
        sidePanels = [:]
        for s in sessions { s.close() }
        sftp?.disconnect()
    }
}
