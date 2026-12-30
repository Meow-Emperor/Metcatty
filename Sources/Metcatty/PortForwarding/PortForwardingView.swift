// Metcatty — GPL-3.0-or-later.
// Port forwarding page (Netcatty PortForwardingNew.tsx / RuleCard.tsx).
import MetcattyCore
import SwiftUI

struct PortForwardingView: View {
    @Environment(AppModel.self) private var model
    @ViewState private var search = ""
    @ViewState private var selection: Set<String> = []
    @ViewState private var editing: PortForwardingRule?
    @ViewState private var pendingDelete: PortForwardingRule?

    private var manager: PortForwardManager { model.portForwards }

    var body: some View {
        let rules = model.vault.portForwardingRules.filter { $0.matches(search: search) }
        List(selection: $selection) {
            ForEach(rules) { rule in
                RuleRow(rule: rule)
                    .tag(rule.id)
                    .contextMenu { menu(for: rule) }
                    .onTapGesture(count: 2) { editing = rule }
            }
        }
        .overlay {
            if model.vault.portForwardingRules.isEmpty {
                ContentUnavailableView {
                    Label("Set up port forwarding", systemImage: "arrow.left.arrow.right")
                } description: {
                    Text("Save port forwarding rules to reach databases, web apps and other services.")
                } actions: {
                    newMenu
                }
            } else if rules.isEmpty {
                ContentUnavailableView.search(text: search)
            }
        }
        .searchable(text: $search, placement: .toolbar, prompt: "Search…")
        .navigationTitle("Port Forwarding")
        .navigationSubtitle("\(model.vault.portForwardingRules.count) rules")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { manager.startAll() } label: { Label("Start All", systemImage: "play.circle") }
                    .disabled(model.vault.portForwardingRules.isEmpty)
                Button { manager.stopAll() } label: { Label("Stop All", systemImage: "stop.circle") }
                    .disabled(manager.activeCount == 0 && !model.vault.portForwardingRules.contains { manager.isRunning($0.id) })
                newMenu
            }
        }
        .sheet(item: $editing) { rule in
            RuleEditor(rule: rule, isNew: model.vault.rule(id: rule.id) == nil)
        }
        .confirmationDialog(
            Text("Delete “\(pendingDelete?.displayLabel ?? "")”?"),
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            if let rule = pendingDelete {
                Button(manager.isRunning(rule.id) ? LocalizedStringKey("Close and Delete") : LocalizedStringKey("Delete"), role: .destructive) {
                    manager.stop(rule.id)
                    model.vault.deleteRule(id: rule.id)
                    pendingDelete = nil
                }
            }
        } message: {
            if let rule = pendingDelete, manager.isRunning(rule.id) {
                Text("Port forwarding rule “\(rule.displayLabel)” is running. It will be stopped before deleting.")
            } else {
                Text("This deletes the port forwarding rule.")
            }
        }
    }

    private var newMenu: some View {
        Menu {
            Button("Local Forwarding") { editing = newRule(.local) }
            Button("Remote Forwarding") { editing = newRule(.remote) }
            Button("Dynamic Forwarding (SOCKS)") { editing = newRule(.dynamic) }
        } label: {
            Label("New Forward", systemImage: "plus")
        }
        .fixedSize()
    }

    private func newRule(_ type: PortForwardingType) -> PortForwardingRule {
        var r = PortForwardingRule(type: type, localPort: type == .dynamic ? 1080 : 8080)
        if type != .dynamic { r.remoteHost = "127.0.0.1" }
        return r
    }

    @ViewBuilder
    private func menu(for rule: PortForwardingRule) -> some View {
        if manager.isRunning(rule.id) {
            Button("Stop") { manager.stop(rule.id) }
        } else {
            Button("Start") { manager.start(rule.id) }
        }
        Button("Edit…") { editing = rule }
        Button("Duplicate") { model.vault.duplicateRule(id: rule.id) }
        if rule.type != .remote {
            Button("Copy Address") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("\(rule.effectiveBindAddress):\(rule.localPort)", forType: .string)
            }
        }
        Divider()
        Button("Delete…", role: .destructive) { pendingDelete = rule }
    }
}

private struct RuleRow: View {
    @Environment(AppModel.self) private var model
    let rule: PortForwardingRule

    var body: some View {
        let state = model.portForwards.state(rule.id)
        HStack(spacing: 10) {
            Text(rule.type.badge)
                .font(.headline.monospaced())
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 6).fill(badgeColor.opacity(0.2)))
                .foregroundStyle(badgeColor)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(rule.displayLabel).fontWeight(.medium)
                    Circle().fill(statusColor(state.status)).frame(width: 7, height: 7)
                        .help(state.message ?? "")
                }
                Text(summary).font(.caption.monospaced()).foregroundStyle(.secondary)
                HStack(spacing: 4) {
                    Image(systemName: "server.rack").font(.caption2)
                    Text(relayName).font(.caption)
                    if let msg = state.message {
                        Text("· \(msg)").font(.caption).foregroundStyle(state.status == .error ? .red : .secondary).lineLimit(1)
                    }
                }
                .foregroundStyle(.secondary)
            }
            Spacer()
            if state.status == .connecting {
                ProgressView().controlSize(.small)
            }
            Button { model.portForwards.toggle(rule.id) } label: {
                Image(systemName: model.portForwards.isRunning(rule.id) ? "stop.fill" : "play.fill")
            }
            .buttonStyle(.borderless)
            .help(model.portForwards.isRunning(rule.id) ? LocalizedStringKey("Stop") : LocalizedStringKey("Start"))
        }
        .padding(.vertical, 3)
    }

    private var summary: String {
        let bind = rule.effectiveBindAddress
        let target = "\(rule.effectiveRemoteHost):\(rule.remotePort.map(String.init) ?? "?")"
        switch rule.type {
        case .local: return String(localized: "Local \(bind):\(rule.localPort) → SSH tunnel → remote \(target)")
        case .remote: return String(localized: "Remote \(bind):\(rule.localPort) → SSH tunnel → local \(target)")
        case .dynamic: return String(localized: "SOCKS listening on \(bind):\(rule.localPort)")
        }
    }

    private var relayName: String {
        guard let h = rule.hostId.flatMap(model.vault.host(id:)) else { return String(localized: "No relay host configured") }
        return "\(h.displayName) (\(h.addressSummary))"
    }

    private var badgeColor: Color {
        switch rule.type {
        case .local: .cyan
        case .remote: .indigo
        case .dynamic: .purple
        }
    }

    private func statusColor(_ s: PortForwardManager.Status) -> Color {
        switch s {
        case .inactive: .gray
        case .connecting: .yellow
        case .active: .green
        case .error: .red
        }
    }
}

private struct RuleEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @ViewState var rule: PortForwardingRule
    let isNew: Bool
    @ViewState private var errors: [String] = []

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Picker("Type", selection: $rule.type) {
                    Text("Local").tag(PortForwardingType.local)
                    Text("Remote").tag(PortForwardingType.remote)
                    Text("Dynamic").tag(PortForwardingType.dynamic)
                }
                .pickerStyle(.segmented)
                Text(typeDescription).font(.caption).foregroundStyle(.secondary)

                TextField("Label", text: $rule.label, prompt: Text(rule.autoLabel))
                Picker("Relay Host", selection: Binding(get: { rule.hostId ?? "" }, set: { rule.hostId = $0.isEmpty ? nil : $0 })) {
                    Text("Select a host").tag("")
                    ForEach(model.vault.hosts.filter { $0.effectiveProtocol == .ssh }) { h in
                        Text("\(h.displayName) (\(h.addressSummary))").tag(h.id)
                    }
                }
                Section(rule.type == .remote ? LocalizedStringKey("Remote Listener") : LocalizedStringKey("Local Listener")) {
                    TextField(rule.type == .remote ? LocalizedStringKey("Remote Port") : LocalizedStringKey("Local Port"),
                              value: $rule.localPort, format: .number.grouping(.never), prompt: Text(verbatim: "8080"))
                    TextField("Bind Address", text: $rule.bindAddress, prompt: Text(verbatim: "127.0.0.1"))
                }
                if rule.type != .dynamic {
                    Section(rule.type == .remote ? LocalizedStringKey("Local Destination") : LocalizedStringKey("Destination")) {
                        TextField("Destination Address", text: Binding(get: { rule.remoteHost ?? "" }, set: { rule.remoteHost = $0 }),
                                  prompt: Text(verbatim: "127.0.0.1"))
                        TextField("Destination Port", value: Binding(get: { rule.remotePort ?? 0 }, set: { rule.remotePort = $0 }),
                                  format: .number.grouping(.never), prompt: Text(verbatim: "3306"))
                    }
                }
                Section {
                    Toggle(isOn: Binding(get: { rule.autoStart ?? false }, set: { rule.autoStart = $0 })) {
                        Text("Auto Start")
                        Text("Start this rule when Metcatty launches")
                    }
                    Toggle(isOn: Binding(get: { rule.effectiveAutoReconnect }, set: { rule.autoReconnect = $0 })) {
                        Text("Auto Reconnect")
                        Text("Reconnect automatically when the connection drops")
                    }
                }
                if !errors.isEmpty {
                    ForEach(errors, id: \.self) { Text($0).foregroundStyle(.red).font(.callout) }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? LocalizedStringKey("Create Rule") : LocalizedStringKey("Save Changes")) { save() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .screenFittingFrame(width: 480, height: 600)
    }

    private var typeDescription: LocalizedStringKey {
        switch rule.type {
        case .local: "Local forwarding lets you reach a remote service port as if it were local."
        case .remote: "Remote forwarding opens a port on the server and forwards connections to this Mac."
        case .dynamic: "Dynamic forwarding turns Metcatty into a SOCKS5 proxy."
        }
    }

    private func save() {
        if rule.type == .dynamic { rule.remoteHost = nil; rule.remotePort = nil }
        errors = rule.validate()
        guard errors.isEmpty else { return }
        let wasRunning = model.portForwards.isRunning(rule.id)
        model.vault.upsert(rule)
        if wasRunning { model.portForwards.start(rule.id) }
        dismiss()
    }
}
