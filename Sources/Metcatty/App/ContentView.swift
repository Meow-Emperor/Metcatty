// Metcatty — GPL-3.0-or-later.
import LocalAuthentication
import MetcattyCore
import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 360)
        } detail: {
            DetailView()
                .frame(minWidth: 320)
        }
        .inspector(isPresented: $model.showAIPanel) {
            AIAgentPanel()
                .inspectorColumnWidth(min: 300, ideal: 380, max: 600)
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { model.showQuickSwitcher = true } label: { Label("Quick Connect", systemImage: "magnifyingglass") }
                    .help("Quick connect / switch (⌘K)")
                Button { model.openLocalTerminal() } label: { Label("Local Terminal", systemImage: "terminal") }
                    .help("New local terminal (⌘T)")
                Button { model.splitActive(.horizontal) } label: { Label("Split", systemImage: "rectangle.split.2x1") }
                    .help("Split right (⌘D)")
                    .disabled(model.mainTab?.root == nil)
                Button { model.openSFTPForActive() } label: { Label("SFTP", systemImage: "folder.badge.gearshape") }
                    .help("Open SFTP for the current SSH session")
                    .disabled(model.sftpCandidateHost == nil)
                Button { model.showAIPanel.toggle() } label: { Label("Catty Agent", systemImage: "sparkles") }
                    .help("Catty Agent (⌥⌘I)")
            }
        }
        .sheet(isPresented: $model.showQuickSwitcher) {
            QuickSwitcherView()
        }
        .sheet(item: $model.editingHost) { host in
            HostEditorView(host: host)
        }
        .sheet(isPresented: $model.importSheetShown) {
            ImportSheet()
        }
        .sheet(item: $model.passwordPrompt) { prompt in
            PasswordPromptView(prompt: prompt)
        }
        .sheet(item: $model.hostKeyPrompt) { prompt in
            HostKeyPromptView(prompt: prompt)
        }
        .sheet(item: $model.kbdPrompt) { prompt in
            KeyboardInteractivePromptView(prompt: prompt)
        }
        .sheet(item: Binding(get: { model.transfers.conflict }, set: { if $0 == nil { model.transfers.conflict?.resume(.skip, false) } })) { req in
            ConflictDialog(request: req)
        }
        .alert("Metcatty", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .modifier(GroupDialogs())
        .task {
            model.restoreSessionsIfNeeded()
            model.portForwards.autoStartOnce()
            model.updates.showWindow = { if !model.isLocked { openWindow(id: UpdateWindow.id) } }
            model.updates.start()
        }
        .background(WindowObserver(identifier: "main-window") { _ in
            model.keyTabId = nil
        } onWindow: { _ in
            model.applyWindowOpacity()
        })
        .onChange(of: model.pendingDetach) {
            if let id = model.pendingDetach {
                model.pendingDetach = nil
                openWindow(id: "tab", value: id)
            }
        }
        .onChange(of: model.settings.appearanceRevision) { model.reapplyAppearance() }
        .onChange(of: model.settings.windowOpacity) { model.applyWindowOpacity() }
        .overlay {
            if model.isLocked { LockView() }
        }
    }
}

struct DetailView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        switch model.selection {
        case .tab(let id):
            if let tab = model.tabs.first(where: { $0.id == id }), !tab.isDetached {
                WorkspaceTabView(tab: tab)
                    .id(tab.id)
            } else {
                ContentUnavailableView("No Session", systemImage: "terminal")
            }
        case .keys: KeysView()
        case .identities: IdentitiesView()
        case .snippets: SnippetsView()
        case .knownHosts: KnownHostsView()
        case .portForwarding: PortForwardingView()
        case .connectionLogs: ConnectionLogsView()
        case .hosts(let group): HostListView(group: group)
        case nil: HostListView(group: nil)
        }
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        List(selection: $model.selection) {
            Section("Vault") {
                Label("All Hosts", systemImage: "server.rack")
                    .badge(model.vault.hosts.count)
                    .tag(SidebarItem.hosts(group: nil))
                    .contextMenu {
                        Button("New Host…") { model.newHost(inGroup: nil) }
                        Button("New Group…") { model.groupDialog = .create(parent: nil) }
                    }
                OutlineGroup(model.vault.groupTree, children: \.optionalChildren) { node in
                    Label(node.name, systemImage: "folder")
                        .badge(node.hostCount)
                        .tag(SidebarItem.hosts(group: node.path))
                        .contextMenu {
                            Button("New Host…") { model.newHost(inGroup: node.path) }
                            Button("New Subgroup…") { model.groupDialog = .create(parent: node.path) }
                            Divider()
                            Button("Rename…") { model.groupDialog = .rename(node.path) }
                            Button("Delete Group…", role: .destructive) { model.groupToDelete = node.path }
                        }
                }
                Label("Keys", systemImage: "key").tag(SidebarItem.keys)
                Label("Identities", systemImage: "person.crop.circle").tag(SidebarItem.identities)
                Label("Snippets", systemImage: "chevron.left.forwardslash.chevron.right").tag(SidebarItem.snippets)
                Label("Known Hosts", systemImage: "checkmark.shield").tag(SidebarItem.knownHosts)
                Label("Port Forwarding", systemImage: "arrow.left.arrow.right")
                    .badge(model.portForwards.activeCount)
                    .tag(SidebarItem.portForwarding)
                Label("Connection Logs", systemImage: "list.bullet.rectangle")
                    .tag(SidebarItem.connectionLogs)
            }
            Section("Sessions") {
                if model.tabs.isEmpty {
                    Text("No open sessions").foregroundStyle(.secondary).font(.callout)
                }
                ForEach(model.tabs.filter { !$0.isDetached }) { tab in
                    SessionRow(tab: tab)
                        .tag(SidebarItem.tab(tab.id))
                        .contextMenu {
                            if let ssh = tab.focusedSession as? SSHSession {
                                Button("Open SFTP") { model.openSFTP(ssh.host) }
                                Button("Reconnect") { ssh.reconnect() }
                                Divider()
                            }
                            if tab.root != nil {
                                broadcastToggle(tab)
                                Button("Move Tab to New Window") { model.detach(tab) }
                                Divider()
                            }
                            closeButtons(tab)
                        }
                }
                .onMove { model.moveTabs(detached: false, from: $0, to: $1) }
                ForEach(model.tabs.filter(\.isDetached)) { tab in
                    SessionRow(tab: tab)
                        .contentShape(Rectangle())
                        // Simultaneous, so the tap doesn't keep the list from starting a row drag.
                        .simultaneousGesture(TapGesture().onEnded { bringToFront(tab) })
                        .contextMenu {
                            Button("Show Window") { bringToFront(tab) }
                            broadcastToggle(tab)
                            Button("Move Back to Main Window") { model.attach(tab) }
                            Divider()
                            closeButtons(tab)
                        }
                }
                .onMove { model.moveTabs(detached: true, from: $0, to: $1) }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            HStack {
                Menu {
                    Button("New Host…") { model.newHost(inGroup: currentGroup) }
                    Button("New Group…") { model.groupDialog = .create(parent: currentGroup) }
                    Divider()
                    Button("New Local Terminal") { model.openLocalTerminal() }
                    Button("Quick Connect…") { model.showQuickSwitcher = true }
                    Divider()
                    Button("Import from Netcatty…") { model.importSheetShown = true }
                } label: {
                    Image(systemName: "plus")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Add")
                Spacer()
                UpdateSidebarButton()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    private var currentGroup: String? {
        if case .hosts(let g) = model.selection { return g }
        return nil
    }

    private func bringToFront(_ tab: WorkspaceTab) {
        NSApp.windows.first { $0.identifier?.rawValue == "tab-\(tab.id.uuidString)" }?.makeKeyAndOrderFront(nil)
    }

    /// Close items of a session's context menu; "others", "below" and "all"
    /// follow the sidebar's order and include detached windows.
    @ViewBuilder
    private func closeButtons(_ tab: WorkspaceTab) -> some View {
        let ids = model.sidebarTabIds
        let below = SessionOrder.below(tab.id, in: ids)
        Button("Close") { model.closeTab(tab.id) }
        Button("Close Other Sessions") { model.closeTabs(Set(ids).subtracting([tab.id])) }
            .disabled(ids.count < 2)
        Button("Close Sessions Below") { model.closeTabs(Set(below)) }
            .disabled(below.isEmpty)
        Button("Close All Sessions") { model.closeTabs(Set(ids)) }
    }

    private func broadcastToggle(_ tab: WorkspaceTab) -> some View {
        Toggle("Include This Tab in Broadcast", isOn: Binding(get: { !tab.broadcastExcluded }, set: {
            tab.broadcastExcluded = !$0
            if !model.canBroadcast { model.broadcastEnabled = false }
        }))
    }
}

/// Create / rename / delete group dialogs.
private struct GroupDialogs: ViewModifier {
    @Environment(AppModel.self) private var model
    @ViewState private var name = ""

    func body(content: Content) -> some View {
        content
            .alert(dialogTitle, isPresented: Binding(get: { model.groupDialog != nil }, set: { if !$0 { model.groupDialog = nil } })) {
                TextField("Group name", text: $name)
                Button("Cancel", role: .cancel) { model.groupDialog = nil }
                Button(isRename ? LocalizedStringKey("Rename") : LocalizedStringKey("Create")) { model.commitGroupDialog(name: name) }
            } message: {
                if case .create(let parent?) = model.groupDialog {
                    Text("Inside “\(parent)”")
                }
            }
            .onChange(of: model.groupDialog) {
                if case .rename(let path) = model.groupDialog {
                    name = String(path.split(separator: "/").last ?? "")
                } else {
                    name = ""
                }
            }
            .confirmationDialog(
                deleteTitle,
                isPresented: Binding(get: { model.groupToDelete != nil }, set: { if !$0 { model.groupToDelete = nil } }),
                titleVisibility: .visible
            ) {
                Button("Delete Group", role: .destructive) { model.confirmDeleteGroup() }
                Button("Cancel", role: .cancel) { model.groupToDelete = nil }
            } message: {
                Text("\(model.groupToDelete.map(model.vault.hostCount(inGroup:)) ?? 0) host(s) in it will move to the parent group. Hosts are not deleted.")
            }
    }

    private var isRename: Bool {
        if case .rename = model.groupDialog { return true }
        return false
    }

    private var dialogTitle: Text {
        isRename ? Text("Rename Group") : Text("New Group")
    }

    private var deleteTitle: Text {
        Text("Delete group “\(model.groupToDelete ?? "")”?")
    }
}

private struct SessionRow: View {
    @Environment(AppModel.self) private var model
    let tab: WorkspaceTab

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: tab.systemImage)
                .foregroundStyle(statusColor)
            Text(tab.title).lineLimit(1)
            Spacer(minLength: 4)
            if model.isBroadcasting, tab.root != nil, !tab.broadcastExcluded {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .help("Receiving broadcast input")
            }
            Button { model.closeTab(tab.id) } label: { Image(systemName: "xmark").font(.caption2) }
                .buttonStyle(.borderless)
                .opacity(0.6)
        }
    }

    private var statusColor: Color {
        let status = tab.sftp?.status ?? tab.focusedSession?.status ?? .connected
        switch status {
        case .connected: return .green
        case .connecting: return .orange
        case .failed: return .red
        case .closed: return .secondary
        }
    }
}

// MARK: - Prompts

struct PasswordPromptView: View {
    @Environment(AppModel.self) private var model
    let prompt: PasswordPrompt
    @ViewState private var password = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Password required", systemImage: "lock").font(.headline)
            Text("\(prompt.username)@\(prompt.host)").foregroundStyle(.secondary)
            SecureField("Password", text: $password)
                .textFieldStyle(.roundedBorder)
                .onSubmit { model.resolvePassword(password) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { model.resolvePassword(nil) }
                    .keyboardShortcut(.cancelAction)
                Button("Connect") { model.resolvePassword(password) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 360)
        .interactiveDismissDisabled()
    }
}

struct HostKeyPromptView: View {
    @Environment(AppModel.self) private var model
    let prompt: HostKeyPrompt

    var body: some View {
        let c = prompt.check
        VStack(alignment: .leading, spacing: 12) {
            switch c.kind {
            case .unknown:
                Label("Unknown host", systemImage: "questionmark.diamond").font(.headline)
                Text("The authenticity of \(c.hostname):\(c.port) can't be established.")
            case .changed(let old):
                Label("Host key changed!", systemImage: "exclamationmark.triangle.fill")
                    .font(.headline).foregroundStyle(.red)
                Text("The host key for \(c.hostname):\(c.port) is different from the saved one. This could mean someone is intercepting the connection.")
                Text("Previous: \(old)").font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            }
            GroupBox {
                VStack(alignment: .leading, spacing: 4) {
                    Text(c.keyType).font(.caption).foregroundStyle(.secondary)
                    Text("SHA256:\(c.fingerprint)").font(.body.monospaced()).textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { model.resolveHostKey(false) }
                    .keyboardShortcut(.cancelAction)
                Button(isChanged ? LocalizedStringKey("Replace and Connect") : LocalizedStringKey("Trust and Connect")) { model.resolveHostKey(true) }
                    .keyboardShortcut(isChanged ? nil : .defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
        .interactiveDismissDisabled()
    }

    private var isChanged: Bool {
        if case .changed = prompt.check.kind { return true }
        return false
    }
}

struct KeyboardInteractivePromptView: View {
    @Environment(AppModel.self) private var model
    let prompt: KeyboardInteractivePrompt
    @ViewState private var answers: [String]

    init(prompt: KeyboardInteractivePrompt) {
        self.prompt = prompt
        _answers = State(initialValue: prompt.challenge.prompts.map { $0.suggested ?? "" })
    }

    var body: some View {
        let c = prompt.challenge
        VStack(alignment: .leading, spacing: 12) {
            Label(c.name.isEmpty ? String(localized: "Authentication required") : c.name, systemImage: "person.badge.key")
                .font(.headline)
            Text(verbatim: "\(c.username)@\(c.hostname)").foregroundStyle(.secondary)
            if !c.instruction.isEmpty {
                Text(c.instruction).font(.callout).textSelection(.enabled)
            }
            ForEach(Array(c.prompts.enumerated()), id: \.offset) { idx, p in
                VStack(alignment: .leading, spacing: 4) {
                    Text(p.text.trimmingCharacters(in: .whitespaces)).font(.callout)
                    Group {
                        if p.echo {
                            TextField("", text: $answers[idx])
                        } else {
                            SecureField("", text: $answers[idx])
                        }
                    }
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { model.resolveKeyboardInteractive(answers) }
                }
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { model.resolveKeyboardInteractive(nil) }
                    .keyboardShortcut(.cancelAction)
                Button("Continue") { model.resolveKeyboardInteractive(answers) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 400)
        .interactiveDismissDisabled()
    }
}

// MARK: - App lock

struct LockView: View {
    @Environment(AppModel.self) private var model
    @ViewState private var error: String?

    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThickMaterial).ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "lock.fill").font(.system(size: 44)).foregroundStyle(.secondary)
                Text("Metcatty is locked").font(.title2.weight(.semibold))
                Button("Unlock with Touch ID") { unlock() }
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                if let error { Text(error).foregroundStyle(.red).font(.callout) }
            }
        }
        .onAppear { unlock() }
    }

    private func unlock() {
        let ctx = LAContext()
        var err: NSError?
        // deviceOwnerAuthentication falls back to the login password when Touch ID is unavailable.
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            model.isLocked = false
            return
        }
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: String(localized: "unlock your Metcatty vault")) { ok, e in
            DispatchQueue.main.async {
                if ok { model.isLocked = false } else { error = e?.localizedDescription }
            }
        }
    }
}
