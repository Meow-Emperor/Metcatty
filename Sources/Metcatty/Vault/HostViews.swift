// Metcatty — GPL-3.0-or-later.
import MetcattyCore
import SwiftUI

struct HostListView: View {
    @Environment(AppModel.self) private var model
    let group: String?
    @ViewState private var search = ""
    @ViewState private var selection: Set<String> = []
    @ViewState private var pendingDelete: [Host] = []

    private var hosts: [Host] {
        let all = model.vault.hosts.filter { group == nil || GroupTree.contains(path: group!, hostGroup: $0.group) }
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        let filtered = q.isEmpty ? all : all.filter {
            $0.label.lowercased().contains(q) || $0.hostname.lowercased().contains(q)
                || $0.username.lowercased().contains(q) || $0.tags.contains { $0.lowercased().contains(q) }
        }
        return filtered.sorted { a, b in
            if (a.pinned ?? false) != (b.pinned ?? false) { return a.pinned ?? false }
            return a.displayName.localizedStandardCompare(b.displayName) == .orderedAscending
        }
    }

    var body: some View {
        let hosts = hosts
        Group {
            if model.vault.hosts.isEmpty {
                ContentUnavailableView {
                    Label("No Hosts Yet", systemImage: "server.rack")
                } description: {
                    Text("Add a host or import your Netcatty vault.")
                } actions: {
                    Button("New Host") { model.editingHost = newHost() }
                    Button("Import from Netcatty…") { model.importSheetShown = true }
                    Button("Open Local Terminal") { model.openLocalTerminal() }
                }
            } else {
                Table(hosts, selection: $selection) {
                    TableColumn("Name") { host in
                        HStack(spacing: 8) {
                            HostIcon(host: host)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(host.displayName).fontWeight(.medium)
                                if !host.tags.isEmpty {
                                    Text(host.tags.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            if host.pinned == true { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.orange) }
                        }
                    }
                    .width(min: 160, ideal: 240)
                    TableColumn("Address") { host in
                        Text(host.addressSummary).font(.body.monospaced()).foregroundStyle(.secondary)
                    }
                    TableColumn("Group") { host in
                        Text(host.group ?? "—").foregroundStyle(.secondary)
                    }
                    .width(ideal: 120)
                    TableColumn("Last Connected") { host in
                        Text(host.lastConnectedAt.map { Date(timeIntervalSince1970: $0 / 1000).formatted(.relative(presentation: .named)) } ?? "—")
                            .foregroundStyle(.secondary)
                    }
                    .width(ideal: 120)
                }
                .contextMenu(forSelectionType: String.self) { ids in
                    let selected = ids.compactMap(model.vault.host(id:))
                    if let host = selected.first, selected.count == 1 {
                        Button("Connect") { model.connect(host) }
                        Button("Open SFTP") { model.openSFTP(host) }
                            .disabled(host.effectiveProtocol != .ssh)
                        Divider()
                        Button("Edit…") { model.editingHost = host }
                        Button("Duplicate") {
                            var copy = host
                            copy.id = UUID().uuidString
                            copy.label = host.label + " copy"
                            model.vault.upsert(copy, password: model.vault.secrets.get(.hostPassword(hostId: host.id)))
                        }
                        Button(host.pinned == true ? LocalizedStringKey("Unpin") : LocalizedStringKey("Pin")) {
                            var h = host; h.pinned = !(host.pinned ?? false); model.vault.upsert(h)
                        }
                        Button("Copy SSH Command") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString("ssh \(host.username.isEmpty ? "" : host.username + "@")\(host.hostname)\(host.effectivePort == 22 ? "" : " -p \(host.effectivePort)")", forType: .string)
                        }
                    }
                    if !selected.isEmpty {
                        if selected.count > 1 {
                            Button("Connect \(selected.count) Hosts") { selected.forEach(model.connect) }
                        }
                        Divider()
                        Button("Delete…", role: .destructive) { pendingDelete = selected }
                    }
                } primaryAction: { ids in
                    ids.compactMap(model.vault.host(id:)).forEach(model.connect)
                }
                .overlay {
                    if hosts.isEmpty {
                        ContentUnavailableView {
                            Label(search.isEmpty ? LocalizedStringKey("No hosts in this group") : LocalizedStringKey("No matching hosts"), systemImage: "server.rack")
                        } actions: {
                            if search.isEmpty { Button("New Host…") { model.newHost(inGroup: group) } }
                        }
                    }
                }
            }
        }
        .searchable(text: $search, placement: .toolbar, prompt: "Search hosts")
        .navigationTitle(group.map { Text(verbatim: ($0 as NSString).lastPathComponent) } ?? Text("All Hosts"))
        .navigationSubtitle("\(hosts.count) hosts")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { selectedHosts.forEach(model.connect) } label: { Label("Connect", systemImage: "play.fill") }
                    .help("Connect selected hosts")
                    .disabled(selectedHosts.isEmpty)
                Button { if let h = selectedSSHHost { model.openSFTP(h) } } label: { Label("SFTP", systemImage: "folder.badge.gearshape") }
                    .help("Open SFTP for the selected host")
                    .disabled(selectedSSHHost == nil)
                Menu {
                    Button("New Host…") { model.newHost(inGroup: group) }
                    Button("New Group…") { model.groupDialog = .create(parent: group) }
                    Divider()
                    Button("Import from Netcatty…") { model.importSheetShown = true }
                } label: {
                    Label("Add", systemImage: "plus")
                }
                .help("New host (⌘N)")
            }
        }
        .confirmationDialog("Delete \(pendingDelete.count) host(s)?", isPresented: Binding(get: { !pendingDelete.isEmpty }, set: { if !$0 { pendingDelete = [] } })) {
            Button("Delete", role: .destructive) {
                pendingDelete.forEach { model.vault.deleteHost(id: $0.id) }
                pendingDelete = []
            }
        } message: {
            Text(pendingDelete.map(\.displayName).joined(separator: ", "))
        }
    }

    private func newHost() -> Host {
        var h = Host(label: "", hostname: "")
        h.group = group
        return h
    }

    private var selectedHosts: [Host] { selection.compactMap(model.vault.host(id:)) }

    private var selectedSSHHost: Host? {
        let hosts = selectedHosts
        guard hosts.count == 1, hosts[0].effectiveProtocol == .ssh else { return nil }
        return hosts[0]
    }
}

struct HostIcon: View {
    let host: Host
    var body: some View {
        let symbol: String = switch host.effectiveProtocol {
        case .local: "laptopcomputer"
        case .serial: "cable.connector"
        default: host.os == "windows" ? "pc" : host.os == "macos" ? "apple.logo" : "server.rack"
        }
        Image(systemName: symbol)
            .frame(width: 26, height: 26)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.15)))
            .foregroundStyle(Color.accentColor)
    }
}

