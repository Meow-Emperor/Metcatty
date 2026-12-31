// Metcatty — GPL-3.0-or-later.
import MetcattyCore
import SwiftUI

/// Dual-pane SFTP tab; each side has its own tab strip.
struct SFTPBrowserView: View {
    @Bindable var model: SFTPBrowserModel
    @ViewState private var queueExpanded = true

    var body: some View {
        VStack(spacing: 0) {
            AdaptiveSplit { side(.left) } second: { side(.right) }
            if !model.transfers.items.isEmpty {
                Divider()
                TransferQueueView(queue: model.transfers, expanded: $queueExpanded, limit: 50)
            }
        }
    }

    private func side(_ side: SFTPBrowserModel.Side) -> some View {
        let tabs = model.tabs(side)
        return VStack(spacing: 0) {
            SFTPTabStrip(model: model, side: side, tabs: tabs)
            Divider()
            pane(tabs.current)
        }
    }

    private func pane(_ p: FilePaneModel) -> some View {
        FilePaneView(
            pane: p,
            focused: model.focusedPane == p.id,
            onFocus: { model.focus(p) },
            copyToOther: { entries in model.copyToOther(entries, from: p) }
        )
        .id(p.id) // per-tab view state (path editing, dialogs, table coordinator)
    }
}

/// Netcatty SftpTabBar: one chip per tab, "+" menu (local or host).
private struct SFTPTabStrip: View {
    @Environment(AppModel.self) private var app
    let model: SFTPBrowserModel
    let side: SFTPBrowserModel.Side
    let tabs: SFTPSideTabs

    var body: some View {
        HStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(tabs.panes) { p in chip(p) }
                }
                .padding(.vertical, 4)
            }
            Menu {
                Button { model.addTab(side, host: nil) } label: { Label("Local Filesystem", systemImage: "laptopcomputer") }
                let hosts = app.vault.hosts.filter { $0.effectiveProtocol == .ssh }
                    .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
                if !hosts.isEmpty {
                    Divider()
                    ForEach(hosts) { h in
                        Button { model.addTab(side, host: h) } label: { Text(verbatim: "\(h.displayName)  \(h.addressSummary)") }
                    }
                }
            } label: { Image(systemName: "plus") }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("New Tab")
        }
        .padding(.horizontal, 8)
        .frame(height: 30)
    }

    private func chip(_ p: FilePaneModel) -> some View {
        let selected = tabs.selectedId == p.id
        return HStack(spacing: 4) {
            Circle().fill(dotColor(p)).frame(width: 6, height: 6)
            Image(systemName: p.isLocal ? "laptopcomputer" : "server.rack").font(.caption)
            Text(verbatim: label(p)).lineLimit(1).truncationMode(.middle).font(.callout)
                .frame(maxWidth: 180) // keeps the close button visible in a narrow pane
            Button { model.closeTab(p) } label: { Image(systemName: "xmark").font(.caption2) }
                .buttonStyle(.borderless)
                .help("Close Tab")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(selected ? Color.accentColor.opacity(0.5) : .clear))
        .contentShape(Rectangle())
        .onTapGesture { model.select(p) }
        .help(p.path.isEmpty ? p.title : p.path)
    }

    private func label(_ p: FilePaneModel) -> String {
        if case .closed = p.status, p.host == nil, !p.isConnected { return String(localized: "New Tab") }
        let folder = p.path.isEmpty ? "" : FilePath.name(p.path)
        return folder.isEmpty || folder == "/" ? p.title : "\(p.title) · \(folder)"
    }

    private func dotColor(_ p: FilePaneModel) -> Color {
        switch p.status {
        case .connected: .green
        case .connecting: .orange
        case .failed: .red
        case .closed: .secondary
        }
    }
}

struct TransferQueueView: View {
    let queue: TransferQueue
    @Binding var expanded: Bool
    var limit = 5

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button { expanded.toggle() } label: {
                    Label {
                        Text("Transfers (\(queue.activeCount) active)")
                    } icon: {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    }
                }
                .buttonStyle(.borderless)
                .font(.headline)
                Spacer()
                Button("Clear Finished") { queue.clearFinished() }
                    .buttonStyle(.borderless)
                    .disabled(queue.items.allSatisfy(\.isActive))
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            if expanded {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(queue.items.prefix(limit)) { TransferRow(item: $0, queue: queue) }
                    }
                    .padding(.horizontal, 10).padding(.bottom, 8)
                }
                .frame(maxHeight: 170)
            }
        }
    }
}

private struct TransferRow: View {
    let item: TransferItem
    let queue: TransferQueue

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(color)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(item.name).lineLimit(1)
                    Text("→ \(item.targetDir)").foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                    Spacer()
                    if item.state == .running, item.speed > 0 {
                        Text(verbatim: ByteCountFormatter.file(UInt64(item.speed)) + "/s")
                            .foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                .font(.callout)
                ProgressView(value: item.fraction)
                    .progressViewStyle(.linear)
                    .tint(color)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(detail)
            }
            if item.isActive {
                Button { item.task?.cancel() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless).help("Cancel")
            } else {
                if case .failed = item.state {
                    Button { item.restart?() } label: { Image(systemName: "arrow.clockwise.circle") }
                        .buttonStyle(.borderless).help("Retry")
                }
                Button { queue.remove(item) } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless).help("Remove")
            }
        }
    }

    private var route: String { item.route.map { " · \($0)" } ?? "" }

    private var detail: String {
        switch item.state {
        case .queued: return String(localized: "Waiting…")
        case .scanning: return String(localized: "Scanning…")
        case .running:
            let pct = Int(item.fraction * 100)
            let file = item.currentFile.map { " · \($0)" } ?? ""
            return "\(ByteCountFormatter.file(item.transferred)) / \(ByteCountFormatter.file(item.total)) • \(pct)%\(route)\(file)"
        case .done: return String(localized: "Completed") + " · " + ByteCountFormatter.file(item.total) + route
        case .failed(let m): return String(localized: "Failed") + ": " + m
        case .cancelled: return String(localized: "Cancelled")
        case .skipped: return String(localized: "Skipped")
        }
    }

    private var icon: String {
        switch item.state {
        case .done: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .cancelled, .skipped: "slash.circle"
        default: item.isUpload ? "arrow.up.circle" : "arrow.down.circle"
        }
    }

    private var color: Color {
        switch item.state {
        case .done: .green
        case .failed: .red
        case .cancelled, .skipped: .secondary
        default: .accentColor
        }
    }
}

/// "<name> already exists" (Netcatty SftpConflictDialog).
struct ConflictDialog: View {
    let request: ConflictRequest
    @ViewState private var applyAll = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label {
                Text("“\(request.name)” already exists").font(.headline)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            Text(request.targetIsDirectory ? LocalizedStringKey("A folder with the same name already exists at the destination.")
                                           : LocalizedStringKey("A file with the same name already exists at the destination."))
            HStack(alignment: .top, spacing: 20) {
                info("Existing", request.existing)
                info("New", request.incoming)
            }
            if dirMerge {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Merge: keeps items that exist only in the destination.")
                    Text("Replace: deletes items that exist only in the destination. This cannot be undone.").foregroundStyle(.red)
                }
                .font(.caption)
            }
            if request.remaining > 0 {
                Toggle("Apply to the remaining \(request.remaining) conflicts", isOn: $applyAll)
            }
            HStack {
                Button("Stop") { request.resume(.stop, false) }
                Spacer()
                Button("Skip") { request.resume(.skip, applyAll) }
                    .keyboardShortcut(.cancelAction)
                Button("Keep Both") { request.resume(.keepBoth, applyAll) }
                    .keyboardShortcut(dirMerge || fileReplace ? nil : .defaultAction)
                if dirMerge {
                    Button("Merge") { request.resume(.merge, applyAll) }.keyboardShortcut(.defaultAction)
                }
                Button("Replace", role: .destructive) { request.resume(.replace, applyAll) }
                    .keyboardShortcut(fileReplace ? .defaultAction : nil)
            }
        }
        .padding(20)
        .frame(width: 480)
        .interactiveDismissDisabled()
    }

    private var dirMerge: Bool { request.targetIsDirectory && request.sourceIsDirectory }
    private var fileReplace: Bool { !request.targetIsDirectory && !request.sourceIsDirectory }

    private func info(_ title: LocalizedStringKey, _ e: FileEntry) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(e.isDirectory ? "--" : e.size.map(ByteCountFormatter.file) ?? "?").monospacedDigit()
            Text(e.modified?.formatted(date: .abbreviated, time: .shortened) ?? "—").font(.caption).foregroundStyle(.secondary)
        }
    }
}
