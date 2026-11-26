// Metcatty — GPL-3.0-or-later.
// Workspace-level actions: terminal context menu, appearance refresh,
// session restore, quick connect and detached tab windows.
import AppKit
import MetcattyCore
import SwiftTerm
import UniformTypeIdentifiers

// MARK: - Terminal context menu & actions

extension AppModel {
    func terminalMenu(for session: TerminalSession) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        guard let view = session.terminalView else { return menu }
        let tab = tab(of: session)
        if let tab { tab.focusedSessionId = session.id }

        menu.addItem(ActionMenuItem(String(localized: "Copy"), enabled: view.selectionActive) { view.copy(view) })
        menu.addItem(ActionMenuItem(String(localized: "Paste")) { view.paste(view) })
        menu.addItem(ActionMenuItem(String(localized: "Select All")) { view.selectAll() })
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem(String(localized: "Find…")) { view.showFindBar() })
        menu.addItem(ActionMenuItem(String(localized: "Clear Screen")) { session.clearScreen() })
        menu.addItem(ActionMenuItem(String(localized: "Save Current Screen…")) { [weak self] in self?.saveScreen(of: session) })
        menu.addItem(sessionLogToggleItem(for: session))
        menu.addItem(sessionLogSubmenuItem(for: session))
        menu.addItem(.separator())
        if let tab, tab.root != nil {
            menu.addItem(ActionMenuItem(String(localized: "Split Right")) { [weak self] in self?.split(tab, axis: .horizontal) })
            menu.addItem(ActionMenuItem(String(localized: "Split Down")) { [weak self] in self?.split(tab, axis: .vertical) })
            menu.addItem(ActionMenuItem(String(localized: "Broadcast Input to All Sessions"), state: broadcastEnabled ? .on : .off,
                                         enabled: broadcastEnabled || canBroadcast) { [weak self] in self?.broadcastEnabled.toggle() })
            menu.addItem(ActionMenuItem(String(localized: "Include This Tab in Broadcast"), state: tab.broadcastExcluded ? .off : .on) { [weak self] in
                tab.broadcastExcluded.toggle()
                if let self, !self.canBroadcast { self.broadcastEnabled = false }
            })
            menu.addItem(ActionMenuItem(String(localized: "Compose Bar"), state: tab.showComposeBar ? .on : .off) { tab.showComposeBar.toggle() })
            menu.addItem(.separator())
        }
        let encoding = NSMenuItem(title: String(localized: "Encoding"), action: nil, keyEquivalent: "")
        let sub = NSMenu()
        let current = TerminalCharset.isUTF8(session.charset) ? "UTF-8" : session.charset?.uppercased()
        for cs in TerminalCharset.common {
            sub.addItem(ActionMenuItem(cs, state: current == cs ? .on : .off) { session.charset = cs })
        }
        encoding.submenu = sub
        menu.addItem(encoding)
        let font = NSMenuItem(title: String(localized: "Font Size"), action: nil, keyEquivalent: "")
        let fontMenu = NSMenu()
        fontMenu.addItem(ActionMenuItem(String(localized: "Bigger")) { session.adjustFontSize(by: 1) })
        fontMenu.addItem(ActionMenuItem(String(localized: "Smaller")) { session.adjustFontSize(by: -1) })
        fontMenu.addItem(ActionMenuItem(String(localized: "Actual Size")) { session.resetFontSize() })
        font.submenu = fontMenu
        menu.addItem(font)
        if let ssh = session as? SSHSession {
            menu.addItem(.separator())
            menu.addItem(ActionMenuItem(String(localized: "Reconnect")) { ssh.reconnect() })
            menu.addItem(ActionMenuItem(String(localized: "Open SFTP")) { [weak self] in self?.openSFTP(ssh.host) })
            if let tab {
                menu.addItem(ActionMenuItem(String(localized: "SFTP Sidebar"), state: tab.showSFTPPanel ? .on : .off) { tab.showSFTPPanel.toggle() })
            }
            if vault.host(id: ssh.host.id) != nil {
                menu.addItem(ActionMenuItem(String(localized: "Edit Host…")) { [weak self] in self?.editingHost = self?.vault.host(id: ssh.host.id) })
            }
        }
        menu.addItem(.separator())
        if let tab, tab.root != nil {
            menu.addItem(ActionMenuItem(tab.isDetached ? String(localized: "Move Back to Main Window") : String(localized: "Move Tab to New Window")) { [weak self] in
                if tab.isDetached { self?.attach(tab) } else { self?.detach(tab) }
            })
        }
        menu.addItem(ActionMenuItem(String(localized: "Close Pane")) { [weak self] in
            guard let self, let tab else { return }
            self.closePane(session, in: tab)
        })
        return menu
    }

    func saveScreen(of session: TerminalSession) {
        let text = session.visibleScreenText()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        let stamp = Date().formatted(.iso8601.year().month().day().dateSeparator(.dash).time(includingFractionalSeconds: false).timeSeparator(.omitted))
        panel.nameFieldStringValue = "\(session.title.replacingOccurrences(of: "/", with: "-"))-\(stamp).txt"
        let write: (NSApplication.ModalResponse) -> Void = { [weak self] r in
            guard r == .OK, let url = panel.url else { return }
            do { try (text + "\n").write(to: url, atomically: true, encoding: .utf8) } catch { self?.errorMessage = error.localizedDescription }
        }
        if let window = session.terminalView?.window { panel.beginSheetModal(for: window, completionHandler: write) } else { write(panel.runModal()) }
    }

    /// “Start Session Log…” / “Stop Session Log”, with a check mark while recording.
    func sessionLogToggleItem(for session: TerminalSession) -> NSMenuItem {
        let logging = session.isSessionLogging
        let item = ActionMenuItem(
            logging ? String(localized: "Stop Session Log") : String(localized: "Start Session Log…"),
            state: logging ? .on : .off
        ) { [weak self] in
            self?.toggleSessionLog(for: session)
        }
        if logging {
            item.image = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: nil)
        }
        return item
    }

    /// “Session Log” submenu: Open / Show in Finder / Open With… / System Default.
    /// Only enabled once the session has a log file (recording or recorded).
    func sessionLogSubmenuItem(for session: TerminalSession) -> NSMenuItem {
        let available = session.hasSessionLog
        let item = NSMenuItem(title: String(localized: "Session Log"), action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        submenu.addItem(ActionMenuItem(String(localized: "Open"), enabled: available) { [weak self] in
            self?.openSessionLog(for: session)
        })
        submenu.addItem(ActionMenuItem(String(localized: "Show in Finder"), enabled: available) { [weak self] in
            self?.revealSessionLog(for: session)
        })
        submenu.addItem(ActionMenuItem(String(localized: "Open With…"), enabled: available) { [weak self] in
            self?.chooseSessionLogApplication(for: session)
        })
        submenu.addItem(ActionMenuItem(
            String(localized: "Open with System Default"),
            state: sessionLogApplicationName == nil ? .on : .off,
            enabled: available
        ) { [weak self] in
            self?.openSessionLogWithSystemDefault(for: session)
        })
        item.submenu = submenu
        return item
    }

    func adjustActiveFontSize(_ delta: CGFloat) { activeTab?.focusedSession?.adjustFontSize(by: delta) }
    func resetActiveFontSize() { activeTab?.focusedSession?.resetFontSize() }

    /// Find menu: goes to the first responder (terminal or a text editor
    /// window); falls back to the active terminal.
    func performFind(_ action: NSTextFinder.Action) {
        let item = NSMenuItem()
        item.tag = action.rawValue
        let responder = NSApp.keyWindow?.firstResponder
        if let tv = responder as? NSTextView, tv.usesFindBar || tv.usesFindPanel {
            tv.performTextFinderAction(item)
            return
        }
        if let term = responder as? TerminalView {
            term.performTextFinderAction(item)
            return
        }
        guard let view = activeTab?.focusedSession?.terminalView else { return }
        view.window?.makeFirstResponder(view)
        view.performTextFinderAction(item)
    }

    /// Re-applies theme / font / cursor / highlight settings to every open terminal.
    func reapplyAppearance() {
        for tab in tabs {
            for s in tab.sessions {
                let host = s.hostId.flatMap(vault.host(id:)) ?? (s as? SSHSession)?.host
                s.apply(appearance: settings.appearance(for: host))
                s.refreshHighlighter()
            }
        }
    }

    func applyWindowOpacity() {
        for w in NSApp.windows where w.sheetParent == nil && !(w is NSPanel)
            && w.identifier?.rawValue != "com_apple_SwiftUI_Settings_window" {
            w.alphaValue = settings.windowOpacity
        }
    }
}

// MARK: - Detached tab windows

extension AppModel {
    func detach(_ tab: WorkspaceTab) {
        guard !tab.isDetached else { return }
        tab.isDetached = true
        if case .tab(let id) = selection, id == tab.id {
            selection = tabs.last(where: { !$0.isDetached }).map { .tab($0.id) } ?? .hosts(group: nil)
        }
        pendingDetach = tab.id
        saveSessionLayout()
    }

    func attach(_ tab: WorkspaceTab) {
        guard tab.isDetached else { return }
        tab.isDetached = false
        if keyTabId == tab.id { keyTabId = nil }
        // Closing the tab window happens in the view (dismissWindow).
        selection = .tab(tab.id)
        NSApp.windows.first { $0.identifier?.rawValue == "tab-\(tab.id.uuidString)" }?.close()
        saveSessionLayout()
    }

    /// Detached window closed by the user: its sessions end with it.
    func detachedWindowClosed(_ tabId: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabId }), tab.isDetached else { return }
        closeTab(tabId)
    }
}

// MARK: - Quick connect

extension AppModel {
    /// Connects to `user@host[:port]` without saving it; matches an existing vault host first.
    @discardableResult
    func quickConnect(_ text: String) -> Bool {
        guard let target = QuickConnectTarget.parse(text) else {
            errorMessage = String(localized: "Can't parse “\(text)”. Use user@host[:port].")
            return false
        }
        if let existing = vault.hosts.first(where: {
            $0.hostname.caseInsensitiveCompare(target.hostname) == .orderedSame
                && (target.username == nil || $0.username == target.username)
                && (target.port == nil || $0.effectivePort == target.port)
                && $0.effectiveProtocol == .ssh
        }) {
            connect(existing)
            return true
        }
        var host = Host(label: target.hostname, hostname: target.hostname, port: target.port ?? 22, username: target.username ?? "")
        host.id = "quick-" + UUID().uuidString
        open(session: makeSession(for: host))
        return true
    }

    /// Saves a quick-connect host into the vault (opens the editor).
    func saveQuickHost(_ host: Host) {
        var h = host
        h.id = UUID().uuidString
        editingHost = h
    }
}

// MARK: - Session restore

/// Serializable workspace layout (hosts only, never secrets).
indirect enum SavedPane: Codable {
    case leaf(hostId: String?, directory: String?)
    case split(vertical: Bool, children: [SavedPane])
}

struct SavedTab: Codable {
    var root: SavedPane?
    var sftpHostId: String?
}

extension AppModel {
    private static let layoutKey = "workspace.savedTabs"

    func saveSessionLayout() {
        guard didRestoreSessions else { return }
        guard settings.restoreSessions else {
            UserDefaults.standard.removeObject(forKey: Self.layoutKey)
            return
        }
        func encode(_ node: PaneNode) -> SavedPane? {
            if let s = node.session {
                if let ssh = s as? SSHSession {
                    // Quick-connect hosts are not in the vault and are not restored.
                    return vault.host(id: ssh.host.id) == nil ? nil : .leaf(hostId: ssh.host.id, directory: nil)
                }
                return .leaf(hostId: s.hostId, directory: s.currentDirectory.flatMap { URL(string: $0)?.path })
            }
            let kids = node.children.compactMap(encode)
            if kids.isEmpty { return nil }
            return kids.count == 1 ? kids[0] : .split(vertical: node.axis == .vertical, children: kids)
        }
        let saved: [SavedTab] = tabs.compactMap { tab in
            if tab.sftp != nil {
                guard let hid = tab.sftpHostId, vault.host(id: hid) != nil else { return nil }
                return SavedTab(root: nil, sftpHostId: hid)
            }
            guard let root = tab.root, let pane = encode(root) else { return nil }
            return SavedTab(root: pane, sftpHostId: nil)
        }
        UserDefaults.standard.set(try? JSONEncoder().encode(saved), forKey: Self.layoutKey)
    }

    /// Reopens the tabs of the previous launch (once).
    func restoreSessionsIfNeeded() {
        guard !didRestoreSessions else { return }
        defer { didRestoreSessions = true }
        guard settings.restoreSessions,
              let data = UserDefaults.standard.data(forKey: Self.layoutKey),
              let saved = try? JSONDecoder().decode([SavedTab].self, from: data), !saved.isEmpty else { return }
        func build(_ pane: SavedPane) -> PaneNode? {
            switch pane {
            case .leaf(let hostId, let dir):
                let host = hostId.flatMap(vault.host(id:))
                if hostId != nil && host == nil { return nil }
                return PaneNode(session: makeSession(for: host, startDirectory: dir))
            case .split(let vertical, let children):
                let kids = children.compactMap(build)
                if kids.isEmpty { return nil }
                if kids.count == 1 { return kids[0] }
                return PaneNode(axis: vertical ? .vertical : .horizontal, children: kids)
            }
        }
        for t in saved {
            if let hid = t.sftpHostId, let host = vault.host(id: hid) {
                openSFTP(host)
            } else if let pane = t.root, let root = build(pane) {
                let tab = WorkspaceTab(root: root, focused: nil)
                tab.showComposeBar = settings.showComposeBar
                tabs.append(tab)
                for s in tab.sessions { s.start() }
            }
        }
        if let last = tabs.last { selection = .tab(last.id) }
    }
}
