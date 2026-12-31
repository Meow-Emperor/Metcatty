// Metcatty — GPL-3.0-or-later.
import AppKit
import Foundation
import MetcattyCore
import Observation

enum SidebarItem: Hashable {
    case hosts(group: String?)
    case keys
    case identities
    case snippets
    case knownHosts
    case portForwarding
    case connectionLogs
    case tab(UUID)
}

struct PasswordPrompt: Identifiable {
    let id = UUID()
    let host: String
    let username: String
    let continuation: CheckedContinuation<String?, Never>
}

struct HostKeyPrompt: Identifiable {
    let id = UUID()
    let check: HostKeyCheck
    let continuation: CheckedContinuation<Bool, Never>
}

struct KeyboardInteractivePrompt: Identifiable {
    let id = UUID()
    let challenge: KeyboardInteractiveChallenge
    let continuation: CheckedContinuation<[String]?, Never>
}

enum GroupDialog: Identifiable, Equatable {
    case create(parent: String?)
    case rename(String)

    var id: String {
        switch self {
        case .create(let p): "create:\(p ?? "")"
        case .rename(let p): "rename:\(p)"
        }
    }
}

@MainActor
@Observable
final class AppModel: SSHInteraction {
    let vault: VaultStore
    let settings = AppSettings()
    /// Shared SFTP transfer queue (dual-pane tabs and terminal side panels).
    let transfers = TransferQueue()
    var tabs: [WorkspaceTab] = []
    var selection: SidebarItem? = .hosts(group: nil)
    var showAIPanel = false
    var editingHost: Host?
    var importSheetShown = false
    var hostKeyPrompt: HostKeyPrompt?
    var passwordPrompt: PasswordPrompt?
    var kbdPrompt: KeyboardInteractivePrompt?
    var errorMessage: String?
    var isLocked = false
    var groupDialog: GroupDialog?
    var groupToDelete: String?
    /// ⌘K quick switcher / quick connect palette.
    var showQuickSwitcher = false
    /// Tab whose window is key (main window selection or a detached tab window).
    var keyTabId: UUID?
    /// Detached tabs waiting for their window to be opened by the UI.
    var pendingDetach: UUID?
    /// Keyboard input is mirrored to the focused pane of every terminal tab
    /// (different sessions), except tabs with `broadcastExcluded`.
    var broadcastEnabled = false
    let connectionLogs: ConnectionLogStore

    @ObservationIgnored private(set) lazy var connector = SSHConnector(vault: vault, interaction: self)
    /// Catty Agent provider list, active model and key state (shared by panel and settings).
    @ObservationIgnored private(set) lazy var aiSettings = AISettingsStore(
        secrets: vault.secrets, defaults: aiStorage.defaults, persist: aiStorage.persistSettings)
    /// Catty Agent chats: sessions, drafts, persistence.
    @ObservationIgnored private(set) lazy var aiChats = AIChatStore(
        persistence: aiStorage.chatDirectory.map { AIChatPersistence(directory: $0) } ?? AIChatPersistence())
    /// Catty Agent turn runtime (one engine per chat session).
    @ObservationIgnored private(set) lazy var ai = AIAgentRuntime(app: self)
    @ObservationIgnored private(set) lazy var portForwards = PortForwardManager(vault: vault, connector: connector)
    @ObservationIgnored lazy var updates = makeUpdateController()
    @ObservationIgnored var didRestoreSessions = false

    /// Where Catty Agent settings and chats are stored (self tests use their own).
    struct AIStorage {
        var defaults: UserDefaults = .standard
        var persistSettings = true
        var chatDirectory: URL?
    }
    @ObservationIgnored private let aiStorage: AIStorage

    init(vault: VaultStore? = nil, aiStorage: AIStorage = AIStorage(), connectionLogs: ConnectionLogStore? = nil) {
        self.aiStorage = aiStorage
        self.connectionLogs = connectionLogs ?? .live()
        self.vault = vault ?? VaultStore.live()
        isLocked = settings.appLockEnabled
        if let err = self.vault.lastError { errorMessage = err }
    }

    // MARK: Tabs

    /// Tab shown in the main window.
    var mainTab: WorkspaceTab? {
        guard case .tab(let id) = selection else { return nil }
        return tabs.first { $0.id == id && !$0.isDetached }
    }

    /// Tab of the key window: a detached tab window when it is key, otherwise the main window's tab.
    var activeTab: WorkspaceTab? {
        if let id = keyTabId, let t = tabs.first(where: { $0.id == id && $0.isDetached }) { return t }
        return mainTab
    }

    /// The terminal the AI agent and "send snippet" act on.
    var activeSession: TerminalSession? {
        activeTab?.focusedSession ?? tabs.last(where: { $0.root != nil })?.focusedSession
    }

    func syncConnectorSettings() {
        connector.connectTimeoutSeconds = settings.connectTimeout
        connector.defaultKeepaliveSeconds = settings.keepaliveInterval
    }

    func makeSession(for host: Host?, startDirectory: String? = nil) -> TerminalSession {
        syncConnectorSettings()
        let appearance = settings.appearance(for: host)
        let session: TerminalSession
        if let host, host.effectiveProtocol == .ssh {
            session = SSHSession(host: host, connector: connector, settings: settings, appearance: appearance, logs: connectionLogs)
        } else {
            session = LocalSession(host: host, settings: settings, appearance: appearance, startDirectory: startDirectory)
        }
        session.menuProvider = { [weak self] s in self?.terminalMenu(for: s) }
        session.broadcastTargets = { [weak self, weak session] in
            guard let self, let session else { return [] }
            return self.broadcastTargets(for: session)
        }
        session.onShellExit = { [weak self] s in self?.shellExited(s) }
        return session
    }

    // MARK: Broadcast

    /// Terminal tabs that take part in broadcast.
    var broadcastTabs: [WorkspaceTab] {
        tabs.filter { $0.root != nil && !$0.broadcastExcluded }
    }

    /// Broadcast needs at least two participating sessions.
    var canBroadcast: Bool { broadcastTabs.count > 1 }

    var isBroadcasting: Bool { broadcastEnabled && canBroadcast }

    /// Sessions that receive input typed into `source`: the source itself plus
    /// the focused pane of every other participating tab. Split panes of the
    /// same tab are never targets (they usually are the same host).
    func broadcastTargets(for source: TerminalSession) -> [TerminalSession] {
        guard broadcastEnabled, let sourceTab = tab(of: source), !sourceTab.broadcastExcluded else { return [] }
        var targets: [TerminalSession] = [source]
        for t in broadcastTabs where t !== sourceTab {
            if let s = t.focusedSession, s.status.isLive { targets.append(s) }
        }
        return targets
    }

    /// Shell ended by itself: a split pane closes; a lone pane stays so its
    /// output (and Reconnect) remain visible.
    private func shellExited(_ session: TerminalSession) {
        guard let tab = tab(of: session), tab.sessions.count > 1 else { return }
        closePane(session, in: tab)
    }

    func closePane(_ session: TerminalSession, in tab: WorkspaceTab) {
        if !tab.remove(sessionId: session.id) { closeTab(tab.id) } else { saveSessionLayout() }
        tab.focusedSession?.focus()
    }

    func openLocalTerminal() {
        open(session: makeSession(for: nil))
    }

    func connect(_ host: Host) {
        switch host.effectiveProtocol {
        case .ssh, .local:
            open(session: makeSession(for: host))
        default:
            errorMessage = String(localized: "\(host.effectiveProtocol.displayName) is not supported yet. Supported: SSH and local shell.")
        }
    }

    func open(session: TerminalSession) {
        let tab = WorkspaceTab(session: session)
        tab.showComposeBar = settings.showComposeBar
        tabs.append(tab)
        selection = .tab(tab.id)
        session.start()
        saveSessionLayout()
    }

    func openSFTP(_ host: Host) {
        syncConnectorSettings()
        let model = SFTPBrowserModel(host: host, connector: connector, transfers: transfers)
        let tab = WorkspaceTab(sftp: model)
        tab.sftpHostId = host.id
        tabs.append(tab)
        selection = .tab(tab.id)
        model.connect()
        saveSessionLayout()
    }

    /// SSH host behind the focused terminal (SFTP toolbar button target).
    var sftpCandidateHost: Host? {
        (activeTab?.focusedSession as? SSHSession)?.host
    }

    func openSFTPForActive() {
        if let host = sftpCandidateHost { openSFTP(host) }
    }

    // MARK: Groups

    func newHost(inGroup group: String?) {
        var h = Host(label: "", hostname: "")
        h.group = group
        editingHost = h
    }

    func commitGroupDialog(name: String) {
        let trimmed = GroupTree.normalize(name)
        guard let dialog = groupDialog, !trimmed.isEmpty else { groupDialog = nil; return }
        switch dialog {
        case .create(let parent):
            let path = [parent, trimmed].compactMap { $0 }.joined(separator: "/")
            vault.addGroup(path)
            selection = .hosts(group: GroupTree.normalize(path))
        case .rename(let old):
            let parent = old.split(separator: "/").dropLast().joined(separator: "/")
            let new = parent.isEmpty ? trimmed : parent + "/" + trimmed
            vault.renameGroup(old, to: new)
            if case .hosts(let g?) = selection, GroupTree.contains(path: old, hostGroup: g) {
                selection = .hosts(group: GroupTree.normalize(new + g.dropFirst(old.count)))
            }
        }
        groupDialog = nil
    }

    func confirmDeleteGroup() {
        guard let path = groupToDelete else { return }
        vault.deleteGroup(path)
        if case .hosts(let g?) = selection, GroupTree.contains(path: path, hostGroup: g) {
            selection = .hosts(group: nil)
        }
        groupToDelete = nil
    }

    func splitActive(_ axis: SplitAxis) {
        guard let tab = activeTab, tab.root != nil else { return }
        split(tab, axis: axis)
    }

    func split(_ tab: WorkspaceTab, axis: SplitAxis) {
        // A split opens the same kind of session as the focused pane
        // (local panes start in the focused pane's directory).
        let focused = tab.focusedSession
        let host = focused?.hostId.flatMap(vault.host(id:))
        let cwd = focused is LocalSession ? focused?.currentDirectory.flatMap { URL(string: $0)?.path } : nil
        let session = makeSession(for: host, startDirectory: cwd)
        tab.split(with: session, axis: axis)
        session.start()
        saveSessionLayout()
    }

    /// ⌘W: closes the focused pane of a terminal window; any other key window
    /// (settings, editors, …) is simply closed.
    func closeFocusedPane() {
        let key = NSApp.keyWindow
        let id = key?.identifier?.rawValue ?? ""
        let isTerminalWindow = id == "main-window" || id.hasPrefix("tab-")
        guard isTerminalWindow, let tab = activeTab else {
            key?.performClose(nil)
            return
        }
        if tab.sftp != nil { closeTab(tab.id); return }
        guard let session = tab.focusedSession else { closeTab(tab.id); return }
        closePane(session, in: tab)
    }

    func closeTab(_ id: UUID) { closeTabs([id]) }

    /// Closes several tabs at once (one selection change, one layout save).
    func closeTabs(_ ids: Set<UUID>) {
        let closing = tabs.filter { ids.contains($0.id) }
        guard !closing.isEmpty else { return }
        for tab in closing { tab.closeAll() }
        tabs.removeAll { ids.contains($0.id) }
        if !canBroadcast { broadcastEnabled = false }
        if let key = keyTabId, ids.contains(key) { keyTabId = nil }
        if case .tab(let sel) = selection, ids.contains(sel) {
            let attached = tabs.filter { !$0.isDetached }
            selection = attached.last.map { .tab($0.id) } ?? .hosts(group: nil)
        }
        saveSessionLayout()
    }

    /// Tab ids in the order the sidebar shows them: main window tabs, then detached ones.
    var sidebarTabIds: [UUID] {
        (tabs.filter { !$0.isDetached } + tabs.filter(\.isDetached)).map(\.id)
    }

    /// Sidebar drag: reorders the main window tabs or the detached ones
    /// (offsets are those of the dragged group).
    func moveTabs(detached: Bool, from source: IndexSet, to destination: Int) {
        tabs = SessionOrder.move(tabs, inGroup: { $0.isDetached == detached }, from: source, to: destination)
        saveSessionLayout()
    }

    func selectTab(offset: Int) {
        let attached = tabs.filter { !$0.isDetached }
        guard !attached.isEmpty else { return }
        let current = mainTab.flatMap { t in attached.firstIndex { $0.id == t.id } } ?? -1
        let next = ((current + offset) % attached.count + attached.count) % attached.count
        selection = .tab(attached[next].id)
    }

    func sendSnippet(_ snippet: Snippet) {
        guard let session = activeSession else {
            errorMessage = String(localized: "Open a terminal first.")
            return
        }
        let text = snippet.command.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r")
        session.send(snippet.noAutoRun == true ? text : text + "\r")
        if let tab = tab(of: session), !tab.isDetached { selection = .tab(tab.id) }
    }

    func tab(of session: TerminalSession) -> WorkspaceTab? {
        tabs.first { $0.sessions.contains { $0 === session } }
    }

    // MARK: SSHInteraction

    func confirmHostKey(_ check: HostKeyCheck) async -> Bool {
        await withCheckedContinuation { cont in
            if let pending = hostKeyPrompt { pending.continuation.resume(returning: false) }
            hostKeyPrompt = HostKeyPrompt(check: check, continuation: cont)
        }
    }

    func askPassword(host: String, username: String) async -> String? {
        await withCheckedContinuation { cont in
            if let pending = passwordPrompt { pending.continuation.resume(returning: nil) }
            passwordPrompt = PasswordPrompt(host: host, username: username, continuation: cont)
        }
    }

    func resolveHostKey(_ trust: Bool) {
        hostKeyPrompt?.continuation.resume(returning: trust)
        hostKeyPrompt = nil
    }

    func resolvePassword(_ password: String?) {
        passwordPrompt?.continuation.resume(returning: password)
        passwordPrompt = nil
    }

    func answerKeyboardInteractive(_ challenge: KeyboardInteractiveChallenge) async -> [String]? {
        await withCheckedContinuation { cont in
            if let pending = kbdPrompt { pending.continuation.resume(returning: nil) }
            kbdPrompt = KeyboardInteractivePrompt(challenge: challenge, continuation: cont)
        }
    }

    func resolveKeyboardInteractive(_ answers: [String]?) {
        kbdPrompt?.continuation.resume(returning: answers)
        kbdPrompt = nil
    }

    // MARK: Import

    func importNetcatty(from url: URL?) -> String {
        do {
            guard let file = url ?? NetcattyImporter.latestLocalBackup() else {
                return String(localized: "No Netcatty vault backup found in ~/Library/Application Support/netcatty/vault-backups.")
            }
            let result = try NetcattyImporter().importFile(at: file)
            let s = vault.merge(result)
            var lines = [String(localized: "Imported from \(file.lastPathComponent):"),
                         "• " + String(localized: "\(s.hosts) hosts, \(s.keys) keys, \(s.identities) identities, \(s.snippets) snippets, \(s.knownHosts) known hosts"),
                         "• " + String(localized: "\(s.secrets) secrets stored in Keychain")]
            lines += result.warnings.map { "⚠︎ \($0)" }
            return lines.joined(separator: "\n")
        } catch {
            return String(localized: "Import failed: \(error.localizedDescription)")
        }
    }
}
