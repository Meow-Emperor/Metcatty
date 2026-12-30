// Metcatty — derived from Netcatty (components/QuickSwitcher.tsx, QuickConnectWizard.tsx), GPL-3.0-or-later.
// ⌘K palette: quick connect to `user@host[:port]`, jump to hosts, open tabs,
// snippets and common actions.
import MetcattyCore
import SwiftUI

private struct SwitcherItem: Identifiable {
    let id: String
    let icon: String
    let title: String
    let subtitle: String
    let section: LocalizedStringKey
    let run: () -> Void
}

struct QuickSwitcherView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @ViewState private var query = ""
    @ViewState private var selected = 0
    @FocusState private var focused: Bool

    private var items: [SwitcherItem] {
        let q = query.trimmingCharacters(in: .whitespaces)
        let lower = q.lowercased()
        func match(_ s: String) -> Bool { lower.isEmpty || s.lowercased().contains(lower) }
        var out: [SwitcherItem] = []
        if !q.isEmpty, let target = QuickConnectTarget.parse(q), QuickConnectTarget.looksLikeAddress(q) {
            let addr = (target.username.map { "\($0)@" } ?? "") + target.hostname + (target.port.map { ":\($0)" } ?? "")
            out.append(SwitcherItem(id: "quick", icon: "bolt.horizontal.fill", title: String(localized: "Connect to \(addr)"),
                                    subtitle: String(localized: "Quick connect (not saved)"), section: "Quick Connect") { [model] in
                model.quickConnect(q)
            })
        }
        let hosts = model.vault.hosts
            .filter { match($0.displayName) || match($0.hostname) || match($0.username) || $0.tags.contains(where: match) || match($0.group ?? "") }
            .sorted { ($0.lastConnectedAt ?? 0) > ($1.lastConnectedAt ?? 0) }
            .prefix(lower.isEmpty ? 8 : 30)
        for h in hosts {
            out.append(SwitcherItem(id: "host-\(h.id)", icon: h.effectiveProtocol == .local ? "laptopcomputer" : "server.rack",
                                    title: h.displayName, subtitle: h.addressSummary + (h.group.map { " · \($0)" } ?? ""), section: "Hosts") { [model] in
                model.connect(h)
            })
        }
        for t in model.tabs where match(t.title) {
            out.append(SwitcherItem(id: "tab-\(t.id)", icon: t.systemImage, title: t.title, subtitle: String(localized: "Open session"), section: "Sessions") { [model] in
                if t.isDetached {
                    NSApp.windows.first { $0.identifier?.rawValue == "tab-\(t.id.uuidString)" }?.makeKeyAndOrderFront(nil)
                } else {
                    model.selection = .tab(t.id)
                }
            })
        }
        if !lower.isEmpty {
            for s in model.vault.snippets where match(s.label) || match(s.command) {
                out.append(SwitcherItem(id: "snip-\(s.id)", icon: "chevron.left.forwardslash.chevron.right", title: s.label,
                                        subtitle: s.command, section: "Snippets") { [model] in model.sendSnippet(s) })
            }
        }
        let actions: [(String, String, String, () -> Void)] = [
            ("new-local", "terminal", String(localized: "New Local Terminal"), { [model] in model.openLocalTerminal() }),
            ("new-host", "plus", String(localized: "New Host…"), { [model] in model.newHost(inGroup: nil) }),
            ("port-forwarding", "arrow.left.arrow.right", String(localized: "Port Forwarding"), { [model] in model.selection = .portForwarding }),
            ("logs", "list.bullet.rectangle", String(localized: "Connection Logs"), { [model] in model.selection = .connectionLogs }),
            ("snippets", "chevron.left.forwardslash.chevron.right", String(localized: "Snippets"), { [model] in model.selection = .snippets }),
        ]
        for a in actions where match(a.2) {
            out.append(SwitcherItem(id: "action-\(a.0)", icon: a.1, title: a.2, subtitle: "", section: "Actions", run: a.3))
        }
        return out
    }

    var body: some View {
        let items = items
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search hosts, sessions, snippets — or type user@host:port", text: $query)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($focused)
                    .onSubmit { run(items) }
                    .onKeyPress(.downArrow) { selected = min(selected + 1, max(items.count - 1, 0)); return .handled }
                    .onKeyPress(.upArrow) { selected = max(selected - 1, 0); return .handled }
                    .onKeyPress(.escape) { dismiss(); return .handled }
            }
            .padding(14)
            Divider()
            ScrollViewReader { proxy in
                List {
                    ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                        HStack(spacing: 10) {
                            Image(systemName: item.icon).frame(width: 20).foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.title).lineLimit(1)
                                if !item.subtitle.isEmpty {
                                    Text(item.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                            Spacer()
                            Text(item.section).font(.caption2).foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 2)
                        .listRowBackground(idx == selected ? Color.accentColor.opacity(0.2) : Color.clear)
                        .contentShape(Rectangle())
                        .onTapGesture { selected = idx; run(items) }
                        .id(item.id)
                    }
                }
                .listStyle(.plain)
                .onChange(of: selected) {
                    if items.indices.contains(selected) { proxy.scrollTo(items[selected].id) }
                }
            }
            .overlay {
                if items.isEmpty {
                    Text("No results").foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: 560, height: 420)
        .onAppear { focused = true }
        .onChange(of: query) { selected = 0 }
    }

    private func run(_ items: [SwitcherItem]) {
        guard items.indices.contains(selected) else { return }
        let item = items[selected]
        dismiss()
        DispatchQueue.main.async { item.run() }
    }
}

// MARK: - Connection logs

struct ConnectionLogsView: View {
    @Environment(AppModel.self) private var model
    @ViewState private var selection: ConnectionLogEntry.ID?
    @ViewState private var search = ""

    var body: some View {
        let q = search.lowercased()
        let entries = model.connectionLogs.entries.filter {
            q.isEmpty || $0.hostLabel.lowercased().contains(q) || $0.address.lowercased().contains(q) || ($0.message ?? "").lowercased().contains(q)
        }
        let detail = selection.flatMap { id in entries.first { $0.id == id } }
        AdaptiveSplit(minFirst: 320, minSecond: 240, idealSecond: 300, showsSecond: detail != nil) {
            Table(entries, selection: $selection) {
                TableColumn("Status") { e in
                    Label(statusText(e.outcome), systemImage: statusIcon(e.outcome))
                        .foregroundStyle(statusColor(e.outcome))
                }
                .width(min: 90, ideal: 110)
                TableColumn("Host") { e in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(e.hostLabel)
                        Text(e.address).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                }
                TableColumn("Started") { e in
                    Text(e.startedAt.formatted(date: .abbreviated, time: .standard)).foregroundStyle(.secondary)
                }
                .width(ideal: 160)
                TableColumn("Duration") { e in
                    Text(e.duration.map(Self.formatDuration) ?? "—").foregroundStyle(.secondary)
                }
                .width(ideal: 80)
                TableColumn("Message") { e in
                    Text(e.message ?? "").foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .contextMenu(forSelectionType: ConnectionLogEntry.ID.self) { ids in
                if let e = ids.first.flatMap({ id in entries.first { $0.id == id } }), let hid = e.hostId, let host = model.vault.host(id: hid) {
                    Button("Connect") { model.connect(host) }
                }
            } primaryAction: { ids in
                if let e = ids.first.flatMap({ id in entries.first { $0.id == id } }), let hid = e.hostId, let host = model.vault.host(id: hid) {
                    model.connect(host)
                }
            }
        } second: {
            if let e = detail {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(e.hostLabel).font(.headline)
                        Text(e.address).font(.callout.monospaced()).textSelection(.enabled)
                        if let m = e.message { Text(m).foregroundStyle(statusColor(e.outcome)).textSelection(.enabled) }
                        Divider()
                        ForEach(Array(e.events.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .overlay {
            if model.connectionLogs.entries.isEmpty {
                ContentUnavailableView("No Connections Yet", systemImage: "list.bullet.rectangle", description: Text("Every SSH connection attempt is recorded here."))
            }
        }
        .searchable(text: $search, placement: .toolbar)
        .navigationTitle("Connection Logs")
        .toolbar {
            Button(role: .destructive) { model.connectionLogs.clear() } label: { Label("Clear", systemImage: "trash") }
                .disabled(model.connectionLogs.entries.isEmpty)
        }
    }

    private func statusText(_ o: ConnectionLogEntry.Outcome) -> LocalizedStringKey {
        switch o {
        case .connecting: "Connecting"
        case .connected: "Connected"
        case .failed: "Failed"
        case .closed: "Closed"
        }
    }

    private func statusIcon(_ o: ConnectionLogEntry.Outcome) -> String {
        switch o {
        case .connecting: "bolt.horizontal"
        case .connected: "checkmark.circle.fill"
        case .failed: "xmark.octagon.fill"
        case .closed: "stop.circle"
        }
    }

    private func statusColor(_ o: ConnectionLogEntry.Outcome) -> Color {
        switch o {
        case .connecting: .orange
        case .connected: .green
        case .failed: .red
        case .closed: .secondary
        }
    }

    static func formatDuration(_ t: TimeInterval) -> String {
        let s = Int(t)
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \(s % 3600 / 60)m"
    }
}
