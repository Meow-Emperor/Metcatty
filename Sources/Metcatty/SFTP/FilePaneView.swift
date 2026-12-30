// Metcatty — GPL-3.0-or-later.
// One SFTP pane (Netcatty SftpPaneView / SftpPaneToolbar / SftpPaneFileList).
import AppKit
import MetcattyCore
import SwiftUI

struct FilePaneView<Extra: View>: View {
    @Environment(AppModel.self) private var app
    @Bindable var pane: FilePaneModel
    var focused = false
    var onFocus: () -> Void = {}
    /// Present in dual-pane mode: copies entries to the other pane.
    var copyToOther: (([FileEntry]) -> Void)?
    var allowHostPicker = true
    @ViewBuilder var extraToolbar: () -> Extra

    @ViewState private var editingPath = false
    @ViewState private var pathText = ""
    @ViewState private var renaming: FileEntry?
    @ViewState private var renameText = ""
    @ViewState private var newItemIsFolder: Bool?
    @ViewState private var newItemName = ""
    @ViewState private var pendingDelete: [FileEntry] = []
    @ViewState private var chmodEntry: FileEntry?
    @ViewState private var pendingMove: [FileEntry] = []
    @ViewState private var moveText = ""
    @ViewState private var pendingCompress: [FileEntry] = []
    @ViewState private var compressName = ""
    @ViewState private var sendRequest: SendRequest?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
            Divider()
            statusBar
        }
        .background(alignment: .topLeading) {
            if focused {
                Rectangle().fill(Color.accentColor).frame(width: 3).frame(maxHeight: .infinity)
            }
        }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button("Rename") { if let r = renaming { pane.rename(r, to: renameText) }; renaming = nil }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
        .alert(newItemIsFolder == true ? LocalizedStringKey("New Folder") : LocalizedStringKey("New File"),
               isPresented: Binding(get: { newItemIsFolder != nil }, set: { if !$0 { newItemIsFolder = nil } })) {
            TextField("Name", text: $newItemName)
            Button("Create") {
                if newItemIsFolder == true { pane.makeFolder(newItemName) } else { pane.makeFile(newItemName) }
                newItemIsFolder = nil
            }
            Button("Cancel", role: .cancel) { newItemIsFolder = nil }
        }
        .confirmationDialog(Text("Delete \(pendingDelete.count) items?"),
                            isPresented: Binding(get: { !pendingDelete.isEmpty }, set: { if !$0 { pendingDelete = [] } }),
                            titleVisibility: .visible) {
            Button("Delete", role: .destructive) { pane.delete(pendingDelete); pendingDelete = [] }
        } message: {
            Text(deleteMessage)
        }
        .sheet(item: $chmodEntry) { entry in
            PermissionsDialog(entry: entry) { mode in pane.setPermissions(entry, mode: mode) }
        }
        .sheet(isPresented: Binding(get: { !pendingMove.isEmpty }, set: { if !$0 { pendingMove = [] } })) {
            MoveToDialog(items: pendingMove, path: $moveText) { pane.move(pendingMove, to: moveText) }
        }
        .sheet(isPresented: Binding(get: { !pendingCompress.isEmpty }, set: { if !$0 { pendingCompress = [] } })) {
            CompressDialog(items: pendingCompress, name: $compressName) { format in
                pane.compress(pendingCompress, name: compressName, format: format)
            }
        }
        .sheet(item: $sendRequest) { r in
            SendToHostDialog(request: r) { folder in app.send(r.entries, from: pane, to: r.host, folder: folder) }
        }
    }

    // MARK: Header (host + breadcrumb + actions)

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Narrow pane: the buttons move below the host name.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    hostPicker.fixedSize()
                    Spacer(minLength: 4)
                    actions
                }
                VStack(alignment: .leading, spacing: 6) {
                    hostPicker
                    actions
                }
            }
            .buttonStyle(.borderless)
            breadcrumb
            if pane.showFilter {
                TextField("Filter by name…", text: $pane.filter)
                    .textFieldStyle(.roundedBorder)
                    .onKeyPress(.escape) {
                        if pane.filter.isEmpty { pane.showFilter = false } else { pane.filter = "" }
                        return .handled
                    }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var actions: some View {
        HStack(spacing: 6) {
            extraToolbar()
            Group {
                bookmarkMenu
                Button { pane.copyPathToPasteboard(pane.path) } label: { Image(systemName: "doc.on.doc") }
                    .help("Copy current path")
                Button { pane.showFilter.toggle(); if !pane.showFilter { pane.filter = "" } } label: {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                }
                .help("Filter")
                Toggle(isOn: $pane.showHidden) { Image(systemName: pane.showHidden ? "eye" : "eye.slash") }
                    .toggleStyle(.button)
                    .help("Show hidden files")
                Button { newItemName = ""; newItemIsFolder = true } label: { Image(systemName: "folder.badge.plus") }
                    .help("New Folder")
                Button { newItemName = pane.suggestedNewFileName(); newItemIsFolder = false } label: { Image(systemName: "doc.badge.plus") }
                    .help("New File")
                if !pane.isLocal {
                    Menu {
                        Button("Upload Files…") { pane.chooseAndUpload(folders: false) }
                        Button("Upload Folder…") { pane.chooseAndUpload(folders: true) }
                    } label: { Image(systemName: "square.and.arrow.up") }
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Upload")
                }
                Button { pane.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .help("Refresh")
            }
            .disabled(!pane.isConnected)
        }
    }

    private var bookmarkMenu: some View {
        let marks = pane.bookmarks(vault: app.vault)
        return Menu {
            Button("Add Bookmark for Current Folder") { pane.addBookmark(vault: app.vault) }
                .disabled(pane.path.isEmpty || marks.contains { $0.path == pane.path })
            if !marks.isEmpty {
                Divider()
                ForEach(marks) { b in
                    Button { pane.go(b.path) } label: { Text(verbatim: "\(b.label)  —  \(b.path)") }
                }
                Divider()
                Menu("Remove Bookmark") {
                    ForEach(marks) { b in
                        Button { pane.removeBookmark(b, vault: app.vault) } label: { Text(verbatim: b.label + "  —  " + b.path) }
                    }
                }
            }
        } label: {
            Image(systemName: marks.contains { $0.path == pane.path } ? "bookmark.fill" : "bookmark")
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Bookmarks")
    }

    private var hostPicker: some View {
        Menu {
            Button { pane.showLocal() } label: { Label("Local Filesystem", systemImage: "laptopcomputer") }
            let hosts = app.vault.hosts.filter { $0.effectiveProtocol == .ssh }
                .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
            if !hosts.isEmpty {
                Divider()
                ForEach(hosts) { h in
                    Button { pane.connect(h, connector: app.connector) } label: { Text("\(h.displayName)  \(h.addressSummary)") }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: pane.isLocal ? "laptopcomputer" : "server.rack").foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 0) {
                    Text(pane.title).font(.headline).lineLimit(1)
                    Text(pane.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .menuStyle(.borderlessButton)
        .disabled(!allowHostPicker)
        .help("Select host")
    }

    private var breadcrumb: some View {
        HStack(spacing: 2) {
            Button { pane.goHome() } label: { Image(systemName: "house") }
                .buttonStyle(.borderless)
                .help("Go to home folder")
            Button { pane.goUp() } label: { Image(systemName: "arrow.up") }
                .buttonStyle(.borderless)
                .help("Parent folder")
                .disabled(pane.path == "/" || pane.path.isEmpty)
            if editingPath {
                TextField("Path", text: $pathText)
                    .textFieldStyle(.roundedBorder)
                    .font(.callout.monospaced())
                    .onSubmit { pane.go(pathText); editingPath = false }
                    .onKeyPress(.escape) { editingPath = false; return .handled }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        ForEach(Array(segments.enumerated()), id: \.offset) { idx, seg in
                            if idx > 0 { Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary) }
                            Button(seg.name) { pane.go(seg.path) }
                                .buttonStyle(.borderless)
                                .lineLimit(1)
                        }
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { pathText = pane.path; editingPath = true }
                Button { pathText = pane.path; editingPath = true } label: { Image(systemName: "pencil") }
                    .buttonStyle(.borderless)
                    .help("Edit path")
            }
        }
        .font(.callout)
        .disabled(!pane.isConnected)
    }

    private var segments: [(name: String, path: String)] {
        guard !pane.path.isEmpty else { return [] }
        var result: [(String, String)] = [("/", "/")]
        var acc = ""
        for part in pane.path.split(separator: "/") {
            acc += "/" + part
            result.append((String(part), acc))
        }
        return result
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        switch pane.status {
        case .connecting(let msg):
            ProgressView(msg).frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let msg):
            ContentUnavailableView {
                Label("Connection failed", systemImage: "bolt.horizontal.circle")
            } description: { Text(msg) } actions: {
                if let h = pane.host { Button("Retry") { pane.connect(h, connector: app.connector) } }
            }
        case .closed:
            ContentUnavailableView {
                Label("Select a host first", systemImage: "externaldrive.badge.questionmark")
            } description: {
                Text("Choose a local or remote file system to browse")
            } actions: {
                hostPicker.fixedSize()
            }
        case .connected:
            fileTable
        }
    }

    private var fileTable: some View {
        let rows = pane.visibleEntries
        return FileTableView(
            pane: pane,
            rows: rows,
            menu: { menuItems(for: $0) },
            onDeleteRequest: { pendingDelete = $0 },
            onNewFolder: { newItemName = ""; newItemIsFolder = true }
        )
        .overlay {
            if rows.allSatisfy(\.isParentLink) && !pane.loading {
                Text(pane.entries.isEmpty ? LocalizedStringKey("Empty folder") : LocalizedStringKey("No matching files"))
                    .foregroundStyle(.secondary).allowsHitTesting(false)
            }
        }
        .onChange(of: pane.selection) { if !pane.selection.isEmpty { onFocus() } }
    }

    // MARK: Context menu (Netcatty order)

    private func menuItems(for selected: [FileEntry]) -> [FileMenuItem] {
        var items: [FileMenuItem] = []
        let L = { (k: String.LocalizationValue) in String(localized: k) }
        if !selected.isEmpty {
            let single = selected.count == 1 ? selected[0] : nil
            if let e = single {
                items.append(.item(L("Open")) { pane.activate(e) })
                if !e.isDirectory {
                    items.append(.item(L("Edit")) { FileTextEditor.edit(e, pane: pane) })
                    items.append(.item(L("Open with Default App")) { pane.openFile(e) })
                    items.append(.item(L("Open With…")) { pane.openWith(e) })
                }
            }
            if let copyToOther { items.append(.item(L("Copy to Other Side")) { copyToOther(selected) }) }
            let targets = app.sendMenu(for: selected, in: pane) { sendRequest = $0 }
            if !targets.isEmpty { items.append(.submenu(L("Copy to Session/Host"), targets)) }
            if !pane.isLocal { items.append(.item(L("Download…")) { pane.downloadWithPanel(selected) }) }
            items.append(.item(L("Copy")) { pane.copyToPasteboard(selected) })
            items.append(.item(L("Copy File Path")) { pane.copyPathToPasteboard(selected.map(\.path).joined(separator: "\n")) })
            items.append(.separator)
            if let e = single {
                items.append(.item(L("Rename…")) { renameText = e.name; renaming = e })
                if !pane.isLocal { items.append(.item(L("Permissions…")) { chmodEntry = e }) }
            }
            items.append(.item(L("Move To…")) { moveText = pane.path; pendingMove = selected })
            if pane.canExec {
                items.append(.item(L("Compress…")) {
                    compressName = pane.suggestedArchiveName(for: selected)
                    pendingCompress = selected
                })
                if let e = single, !e.isDirectory, ArchiveKind.of(e.name) != nil {
                    items.append(.item(L("Extract Here")) { pane.extract(e) })
                }
            }
            if pane.isLocal {
                items.append(.item(L("Reveal in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting(selected.map { URL(fileURLWithPath: $0.path) })
                })
            }
            items.append(.item(L("Delete…"), destructive: true) { pendingDelete = selected })
            items.append(.separator)
            if let e = single, e.isDirectory, !pane.isLocal {
                items.append(.item(L("Upload Files Here…")) { pane.chooseAndUpload(folders: false, into: e.path) })
                items.append(.item(L("Upload Folder Here…")) { pane.chooseAndUpload(folders: true, into: e.path) })
                items.append(.separator)
            }
        }
        if pane.canPaste { items.append(.item(L("Paste")) { pane.pasteFromPasteboard() }) }
        items.append(.item(L("Refresh")) { pane.refresh() })
        items.append(.item(L("New Folder…")) { newItemName = ""; newItemIsFolder = true })
        items.append(.item(L("New File…")) { newItemName = pane.suggestedNewFileName(); newItemIsFolder = false })
        if !pane.isLocal {
            items.append(.item(L("Upload Files…")) { pane.chooseAndUpload(folders: false) })
            items.append(.item(L("Upload Folder…")) { pane.chooseAndUpload(folders: true) })
        }
        return items
    }

    // MARK: Status

    private var statusBar: some View {
        HStack(spacing: 8) {
            if pane.loading || pane.busy != nil { ProgressView().controlSize(.mini) }
            if let busy = pane.busy {
                Text(busy).lineLimit(1)
            } else {
                Text("\(pane.entries.filter { pane.showHidden || !$0.isHidden }.count) items")
                if !pane.selectedEntries.isEmpty {
                    Text("· \(pane.selectedEntries.count) selected")
                }
            }
            if let notice = pane.notice {
                Text(notice).foregroundStyle(.tint).lineLimit(1)
            }
            if let err = pane.error {
                Text(err).foregroundStyle(.red).lineLimit(1)
                    .onTapGesture { pane.error = nil }
            }
            Spacer()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }

    private var deleteMessage: String {
        let names = pendingDelete.prefix(8).map(\.name).joined(separator: "\n")
        let more = pendingDelete.count > 8 ? "\n…" : ""
        let trash = pane.isLocal ? "\n\n" + String(localized: "Local items are moved to the Trash.") : ""
        return names + more + trash
    }
}

extension FilePaneView where Extra == EmptyView {
    init(pane: FilePaneModel, focused: Bool = false, onFocus: @escaping () -> Void = {},
         copyToOther: (([FileEntry]) -> Void)? = nil) {
        self.init(pane: pane, focused: focused, onFocus: onFocus, copyToOther: copyToOther, extraToolbar: { EmptyView() })
    }
}

// MARK: - Permissions

struct PermissionsDialog: View {
    @Environment(\.dismiss) private var dismiss
    let entry: FileEntry
    let apply: (UInt32) -> Void
    @ViewState private var mode: UInt32 = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Edit Permissions").font(.headline)
                Text(entry.name).foregroundStyle(.secondary)
            }
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                GridRow {
                    Text("")
                    Text(verbatim: "R").bold()
                    Text(verbatim: "W").bold()
                    Text(verbatim: "X").bold()
                }
                row("Owner", shift: 6)
                row("Group (Permissions)", shift: 3)
                row("Others", shift: 0)
            }
            HStack(spacing: 16) {
                Text("Octal: \(String(mode & 0o7777, radix: 8))")
                Text("Symbolic: \(symbolic)")
            }
            .font(.callout.monospaced())
            .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply") { apply(mode & 0o7777); dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 340)
        .onAppear { mode = entry.permissions ?? 0o644 }
    }

    private func row(_ title: LocalizedStringKey, shift: UInt32) -> some View {
        GridRow {
            Text(title)
            ForEach([2, 1, 0], id: \.self) { bit in
                let mask = UInt32(1) << (shift + UInt32(bit))
                Toggle("", isOn: Binding(get: { mode & mask != 0 }, set: { on in if on { mode |= mask } else { mode &= ~mask } }))
                    .labelsHidden()
                    .toggleStyle(.checkbox)
            }
        }
    }

    private var symbolic: String {
        let chars = Array("rwxrwxrwx")
        return (0..<9).map { i in (mode >> (8 - UInt32(i))) & 1 == 1 ? String(chars[i]) : "-" }.joined()
    }
}
