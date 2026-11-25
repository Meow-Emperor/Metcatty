// Metcatty — GPL-3.0-or-later.
// One file pane (Netcatty SftpPaneView state): a backend + current folder.
import AppKit
import Foundation
import MetcattyCore
import Observation
import UniformTypeIdentifiers

@MainActor
@Observable
final class FilePaneModel: Identifiable {
    let id = UUID()
    private(set) var backend: (any FileBackend)?
    /// Host shown in the pane (nil = local filesystem).
    private(set) var host: Host?
    var status: SessionStatus = .closed(nil)
    var path = ""
    private(set) var homePath = ""
    var entries: [FileEntry] = []
    var selection: Set<String> = []
    var sortOrder: [KeyPathComparator<FileEntry>] = [KeyPathComparator(\.sortName)]
    var filter = ""
    var showFilter = false
    var showHidden = false
    var loading = false
    var error: String?
    /// Long-running remote operation (archive, move…), shown in the status bar.
    var busy: String?
    /// Short transient message (e.g. "Uploaded x"), shown in the status bar.
    var notice: String?
    /// Shared queue; set by the owner.
    @ObservationIgnored let transfers: TransferQueue
    /// Remote files opened in external apps, uploaded back on change.
    @ObservationIgnored let externalEdits = ExternalEditManager()
    @ObservationIgnored private var ownsBackend = false
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    init(transfers: TransferQueue) { self.transfers = transfers }

    var isLocal: Bool { backend?.isLocal ?? (host == nil) }
    var isConnected: Bool { backend != nil }
    /// Remote shell commands (archives) are possible.
    var canExec: Bool { (backend as? SFTPFileBackend)?.execClient != nil }

    func showNotice(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    var title: String {
        host?.displayName ?? String(localized: "Local")
    }

    var subtitle: String {
        host?.addressSummary ?? NSUserName() + "@" + (Foundation.Host.current().localizedName ?? "Mac")
    }

    // MARK: Connection

    func showLocal() {
        detach()
        host = nil
        attach(LocalFileBackend.shared, owned: false)
    }

    func connect(_ host: Host, connector: SSHConnector) {
        detach()
        self.host = host
        status = .connecting(String(localized: "Connecting…"))
        connectTask = Task { [weak self] in
            do {
                let conn = try await connector.connect(host) { [weak self] msg in self?.status = .connecting(msg) }
                let sftp = try await conn.client.openSFTP()
                guard let self, !Task.isCancelled else { try? await sftp.close(); await conn.close(); return }
                self.attach(SFTPFileBackend(sftp: sftp, ownedConnection: conn), owned: true)
            } catch {
                self?.status = .failed(SSHSession.describe(error))
            }
        }
    }

    /// Uses an existing backend (e.g. an SFTP channel on a terminal's connection).
    func attach(_ backend: any FileBackend, owned: Bool, host: Host? = nil, startPath: String? = nil) {
        if let host { self.host = host }
        self.backend = backend
        ownsBackend = owned
        FileBackendRegistry.register(backend)
        status = .connected
        Task {
            homePath = (try? await backend.home()) ?? "/"
            await open(startPath ?? homePath)
        }
    }

    func detach() {
        connectTask?.cancel()
        connectTask = nil
        externalEdits.stop()
        if ownsBackend, let b = backend { Task { await b.close() } }
        backend = nil
        ownsBackend = false
        entries = []
        selection = []
        path = ""
        busy = nil
        status = .closed(nil)
    }

    // MARK: Navigation

    var visibleEntries: [FileEntry] {
        let q = filter.trimmingCharacters(in: .whitespaces).lowercased()
        var list = entries.filter { (showHidden || !$0.isHidden) && (q.isEmpty || $0.name.lowercased().contains(q)) }
        list.sort(using: sortOrder)
        // Directories first regardless of the sort column.
        list = list.filter(\.isDirectory) + list.filter { !$0.isDirectory }
        if path != "/" && !path.isEmpty { list.insert(.parent(of: path), at: 0) }
        return list
    }

    var selectedEntries: [FileEntry] {
        entries.filter { selection.contains($0.id) }
    }

    func open(_ target: String) async {
        guard let backend else { return }
        loading = true
        defer { loading = false }
        do {
            let resolved = try await backend.realPath(target)
            let list = try await backend.list(resolved)
            if resolved != path { selection = []; filter = ""; showFilter = false }
            path = resolved
            entries = list
            error = nil
        } catch {
            NSSound.beep()
            self.error = String(localized: "Cannot open \(target): \(error.localizedDescription)")
        }
    }

    func refresh() { Task { await open(path) } }
    func goUp() { Task { await open(FilePath.parent(path)) } }
    func goHome() { Task { await open(homePath) } }
    func go(_ p: String) {
        let expanded = isLocal ? (p as NSString).expandingTildeInPath : p
        Task { await open(expanded) }
    }

    /// Double-click / Enter.
    func activate(_ entry: FileEntry) {
        if entry.isParentLink || entry.isDirectory { Task { await open(entry.path) }; return }
        if entry.isSymlink {
            // Could be a link to a directory.
            Task {
                if (try? await backend?.list(entry.path)) != nil {
                    await open(entry.path)
                } else {
                    openFile(entry)
                }
            }
            return
        }
        openFile(entry)
    }

    /// Local: default app. Remote: download to a temp folder, open, and
    /// upload back whenever the local copy changes.
    func openFile(_ entry: FileEntry) {
        guard let backend else { return }
        if backend.isLocal {
            NSWorkspace.shared.open(URL(fileURLWithPath: entry.path))
            return
        }
        externalEdits.open(entry, pane: self, app: nil)
    }

    // MARK: Operations

    func perform(_ action: @escaping (any FileBackend) async throws -> Void) {
        guard let backend else { return }
        Task {
            do { try await action(backend) } catch { self.error = error.localizedDescription; NSSound.beep() }
            await open(path)
        }
    }

    func makeFolder(_ name: String) {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        let p = FilePath.join(path, n)
        perform { try await $0.makeDirectory(p) }
    }

    func makeFile(_ name: String) {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        let p = FilePath.join(path, n)
        perform { try await $0.createEmptyFile(p) }
    }

    /// "untitled.txt", "untitled (1).txt", …
    func suggestedNewFileName() -> String {
        let names = Set(entries.map(\.name))
        if !names.contains("untitled.txt") { return "untitled.txt" }
        var n = 1
        while names.contains(FilePath.numbered("untitled.txt", n)) { n += 1 }
        return FilePath.numbered("untitled.txt", n)
    }

    func rename(_ entry: FileEntry, to newName: String) {
        let n = newName.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, n != entry.name else { return }
        let to = FilePath.join(FilePath.parent(entry.path), n)
        perform { try await $0.rename(entry.path, to: to) }
    }

    func delete(_ list: [FileEntry]) {
        let items = list.filter { !$0.isParentLink }
        perform { b in
            for e in items { try await b.remove(e.path, isDirectory: e.isDirectory && !e.isSymlink) }
        }
        selection = []
    }

    func setPermissions(_ entry: FileEntry, mode: UInt32) {
        perform { try await $0.setPermissions(entry.path, mode: mode) }
    }

    func copyPathToPasteboard(_ p: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(p, forType: .string)
    }

    /// Copies (or moves) entries from another pane/backend into `dir` of this pane.
    func receive(_ entries: [FileEntry], from source: any FileBackend, into dir: String? = nil, move: Bool = false) {
        guard let backend else { return }
        let target = dir ?? path
        transfers.enqueue(entries, from: source, to: target, on: backend, move: move) { [weak self] in
            self?.refresh()
        }
    }

    /// NSOpenPanel → upload local files/folders into `dir`.
    func chooseAndUpload(folders: Bool, into dir: String? = nil) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !folders
        panel.canChooseDirectories = folders
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Upload")
        guard panel.runModal() == .OK else { return }
        Task {
            var list: [FileEntry] = []
            for url in panel.urls { if let e = try? await LocalFileBackend.shared.stat(url.path) { list.append(e) } }
            receive(list, from: LocalFileBackend.shared, into: dir)
        }
    }

    /// Choose a local folder (default Downloads) and download entries there.
    func downloadWithPanel(_ list: [FileEntry]) {
        guard let backend else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.prompt = String(localized: "Download")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        transfers.enqueue(list.filter { !$0.isParentLink }, from: backend, to: url.path, on: LocalFileBackend.shared) {}
    }

    // MARK: Drag & drop

    /// Handles dropped URLs into `dir` (nil = current folder). Same-pane drops
    /// onto a folder move; everything else copies.
    @discardableResult
    func handleDrop(urls: [URL], into dir: String?) -> Bool {
        guard backend != nil else { return false }
        let fromThisPane = DragContext.consume() == id
        var local: [URL] = []
        var remote: [UUID: [FileEntry]] = [:]
        for url in urls {
            if url.isFileURL { local.append(url) } else if let (bid, e) = DragContext.parse(url) { remote[bid, default: []].append(e) }
        }
        let target = dir ?? path
        if !local.isEmpty {
            Task {
                var list: [FileEntry] = []
                for u in local { if let e = try? await LocalFileBackend.shared.stat(u.path) { list.append(e) } }
                list.removeAll { $0.path == target || target.hasPrefix($0.path + "/") }
                let move = fromThisPane && isLocal
                if move && dir == nil { return } // dropped on own background: no-op
                receive(list, from: LocalFileBackend.shared, into: target, move: move)
            }
        }
        for (bid, list) in remote {
            guard let src = FileBackendRegistry.backend(bid) else { continue }
            let filtered = list.filter { $0.path != target && !target.hasPrefix($0.path + "/") }
            let move = fromThisPane && src.id == backend?.id
            if move && dir == nil { continue }
            receive(filtered, from: src, into: target, move: move)
        }
        return !urls.isEmpty
    }
}

/// Tracks which pane started the current drag (to tell move vs copy) and
/// encodes remote entries as URLs.
@MainActor
enum DragContext {
    private static var sourcePane: UUID?
    private static var startedAt = Date.distantPast

    static func begin(pane: UUID) {
        sourcePane = pane
        startedAt = Date()
    }

    static func consume() -> UUID? {
        defer { sourcePane = nil }
        // Ignore stale state (e.g. a later drag that came from Finder).
        return Date().timeIntervalSince(startedAt) < 120 ? sourcePane : nil
    }

    static func refURL(backend: UUID, entry: FileEntry) -> URL {
        var c = URLComponents()
        c.scheme = "metcatty-ref"
        c.host = backend.uuidString
        c.queryItems = [
            .init(name: "path", value: entry.path),
            .init(name: "dir", value: entry.isDirectory ? "1" : "0"),
            .init(name: "link", value: entry.isSymlink ? "1" : "0"),
            .init(name: "size", value: entry.size.map(String.init)),
        ]
        return c.url!
    }

    static func parse(_ url: URL) -> (UUID, FileEntry)? {
        guard url.scheme == "metcatty-ref",
              let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let bid = c.host.flatMap(UUID.init(uuidString:)),
              let path = c.queryItems?.first(where: { $0.name == "path" })?.value else { return nil }
        let q = { (n: String) in c.queryItems?.first(where: { $0.name == n })?.value }
        let e = FileEntry(name: FilePath.name(path), path: path, isDirectory: q("dir") == "1", isSymlink: q("link") == "1",
                          size: q("size").flatMap(UInt64.init), modified: nil, permissions: nil, owner: nil)
        return (bid, e)
    }
}
