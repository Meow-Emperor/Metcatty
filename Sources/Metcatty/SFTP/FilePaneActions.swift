// Metcatty — GPL-3.0-or-later.
// Pane operations: remote archives, Move To, clipboard, Open With, bookmarks.
import AppKit
import Foundation
import MetcattyCore
import Observation

extension FilePaneModel {
    // MARK: Remote archives (SSH exec)

    /// Runs a shell command on the pane's connection with a busy indicator;
    /// stderr (or stdout) is shown on failure. Refreshes afterwards.
    func runRemote(_ command: String, busyMessage: String, failure: String) {
        guard let sftp = backend as? SFTPFileBackend else { return }
        busy = busyMessage
        Task { [weak self] in
            var message: String?
            do {
                let r = try await sftp.exec(command)
                if r.exitCode != 0 {
                    let out = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    let detail = out.isEmpty ? r.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : out
                    message = detail.isEmpty ? String(localized: "Exit code \(r.exitCode)") : detail
                }
            } catch {
                message = error.localizedDescription
            }
            guard let self else { return }
            self.busy = nil
            if let message {
                NSSound.beep()
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = failure
                alert.informativeText = String(message.prefix(4000))
                alert.runModal()
            }
            self.refresh()
        }
    }

    /// Default archive name: the single item's name, else the folder name.
    func suggestedArchiveName(for list: [FileEntry]) -> String {
        if list.count == 1 { return list[0].name }
        let folder = FilePath.name(path)
        return folder.isEmpty || folder == "/" ? "archive" : folder
    }

    func compress(_ list: [FileEntry], name: String, format: ArchiveFormat) {
        let items = list.filter { !$0.isParentLink }
        var base = name.trimmingCharacters(in: .whitespaces)
        if base.lowercased().hasSuffix(format.rawValue) { base = String(base.dropLast(format.rawValue.count)) }
        guard !items.isEmpty, !base.isEmpty, !base.contains("/") else { NSSound.beep(); return }
        let archive = base + format.rawValue
        if entries.contains(where: { $0.name == archive }) {
            error = String(localized: "“\(archive)” already exists.")
            NSSound.beep()
            return
        }
        // Items are selected in the current listing, so names are relative to `path`.
        let names = items.map { FilePath.parent($0.path) == path ? $0.name : $0.path }
        runRemote(format.createCommand(in: path, archive: archive, names: names),
                  busyMessage: String(localized: "Compressing \(archive)…"),
                  failure: String(localized: "Compression failed"))
    }

    func extract(_ entry: FileEntry) {
        guard let kind = ArchiveKind.of(entry.name) else { return }
        runRemote(kind.extractCommand(in: FilePath.parent(entry.path), archive: entry.name),
                  busyMessage: String(localized: "Extracting \(entry.name)…"),
                  failure: String(localized: "Extraction failed"))
    }

    // MARK: Move To

    /// Moves entries into `destination` (absolute or relative to the current folder).
    func move(_ list: [FileEntry], to destination: String) {
        guard let backend else { return }
        let items = list.filter { !$0.isParentLink }
        var input = destination.trimmingCharacters(in: .whitespaces)
        // SFTP realpath doesn't expand "~": use the remote home folder.
        if !isLocal, !homePath.isEmpty, input == "~" || input.hasPrefix("~/") { input = homePath + input.dropFirst() }
        let raw = FilePath.resolve(input, relativeTo: path, local: isLocal)
        busy = String(localized: "Moving…")
        Task { [weak self] in
            var failure: String?
            do {
                let dest = try await backend.realPath(raw)
                guard let info = try await backend.stat(dest), info.isDirectory else {
                    throw NSError(domain: "Metcatty", code: 4, userInfo: [NSLocalizedDescriptionKey:
                        String(localized: "The destination folder “\(raw)” does not exist.")])
                }
                for e in items {
                    if FilePath.parent(e.path) == dest { continue }
                    if dest == e.path || dest.hasPrefix(e.path + "/") {
                        throw NSError(domain: "Metcatty", code: 5, userInfo: [NSLocalizedDescriptionKey:
                            String(localized: "Cannot move “\(e.name)” into itself.")])
                    }
                    let target = FilePath.join(dest, e.name)
                    if try await backend.stat(target) != nil {
                        throw NSError(domain: "Metcatty", code: 6, userInfo: [NSLocalizedDescriptionKey:
                            String(localized: "“\(e.name)” already exists in the destination.")])
                    }
                    try await backend.rename(e.path, to: target)
                }
            } catch {
                failure = error.localizedDescription
            }
            guard let self else { return }
            self.busy = nil
            if let failure { self.error = failure; NSSound.beep() }
            self.selection = []
            self.refresh()
        }
    }

    // MARK: Clipboard

    /// ⌘C: local entries as file URLs, remote ones as internal refs; both with
    /// the paths as plain text.
    func copyToPasteboard(_ list: [FileEntry]) {
        guard let backend else { return }
        let items = list.filter { !$0.isParentLink }
        guard !items.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        var writers: [NSPasteboardItem] = []
        for (i, e) in items.enumerated() {
            let item = NSPasteboardItem()
            if backend.isLocal {
                item.setString(URL(fileURLWithPath: e.path).absoluteString, forType: .fileURL)
            } else {
                item.setString(DragContext.refURL(backend: backend.id, entry: e).absoluteString, forType: FileTableView.refType)
            }
            if i == 0 { item.setString(items.map(\.path).joined(separator: "\n"), forType: .string) }
            writers.append(item)
        }
        pb.writeObjects(writers)
    }

    var canPaste: Bool {
        guard isConnected else { return false }
        let pb = NSPasteboard.general
        return pb.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            || pb.availableType(from: [FileTableView.refType]) != nil
    }

    /// ⌘V: Finder files are copied in (uploaded for remote panes), internal
    /// refs are transferred like "Copy to Other Side".
    func pasteFromPasteboard(into dir: String? = nil) {
        guard backend != nil else { return }
        let pb = NSPasteboard.general
        let target = dir ?? path
        var refs: [UUID: [FileEntry]] = [:]
        for item in pb.pasteboardItems ?? [] {
            if let s = item.string(forType: FileTableView.refType), let u = URL(string: s), let (bid, e) = DragContext.parse(u) {
                refs[bid, default: []].append(e)
            }
        }
        for (bid, list) in refs {
            guard let src = FileBackendRegistry.backend(bid) else {
                error = String(localized: "The copied items belong to a closed connection.")
                NSSound.beep()
                continue
            }
            receive(list.filter { $0.path != target && !target.hasPrefix($0.path + "/") }, from: src, into: target)
        }
        if refs.isEmpty {
            let urls = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
            guard !urls.isEmpty else { NSSound.beep(); return }
            Task {
                var list: [FileEntry] = []
                for u in urls { if let e = try? await LocalFileBackend.shared.stat(u.path) { list.append(e) } }
                list.removeAll { $0.path == target || target.hasPrefix($0.path + "/") }
                receive(list, from: LocalFileBackend.shared, into: target)
            }
        }
    }

    // MARK: Open With

    func openWith(_ entry: FileEntry) {
        guard let backend, let app = ExternalEditManager.chooseApplication() else { return }
        if backend.isLocal {
            ExternalEditManager.launch(URL(fileURLWithPath: entry.path), app: app)
        } else {
            externalEdits.open(entry, pane: self, app: app)
        }
    }

    // MARK: Bookmarks (remote: Host.sftpBookmarks, local: UserDefaults)

    func bookmarks(vault: VaultStore) -> [SftpBookmark] {
        if isLocal { return LocalBookmarks.shared.items }
        guard let id = host?.id else { return [] }
        return vault.host(id: id)?.sftpBookmarks ?? []
    }

    func addBookmark(vault: VaultStore) {
        guard isConnected, !path.isEmpty else { return }
        let label = path == "/" ? "/" : FilePath.name(path)
        if isLocal {
            LocalBookmarks.shared.add(SftpBookmark(path: path, label: label))
            return
        }
        guard let id = host?.id, var h = vault.host(id: id) else { return }
        var list = h.sftpBookmarks ?? []
        guard !list.contains(where: { $0.path == path }) else { return }
        list.append(SftpBookmark(path: path, label: label))
        h.sftpBookmarks = list
        vault.upsert(h)
    }

    func removeBookmark(_ bookmark: SftpBookmark, vault: VaultStore) {
        if isLocal {
            LocalBookmarks.shared.remove(bookmark)
            return
        }
        guard let id = host?.id, var h = vault.host(id: id) else { return }
        h.sftpBookmarks = (h.sftpBookmarks ?? []).filter { $0.id != bookmark.id }
        vault.upsert(h)
    }
}

/// Local-pane bookmarks persisted in UserDefaults (`sftp.localBookmarks`).
@MainActor
@Observable
final class LocalBookmarks {
    static let shared = LocalBookmarks()
    private static let key = "sftp.localBookmarks"
    private(set) var items: [SftpBookmark]

    private init() {
        let data = UserDefaults.standard.data(forKey: Self.key)
        items = data.flatMap { try? JSONDecoder().decode([SftpBookmark].self, from: $0) } ?? []
    }

    func add(_ b: SftpBookmark) {
        guard !items.contains(where: { $0.path == b.path }) else { return }
        items.append(b)
        save()
    }

    func remove(_ b: SftpBookmark) {
        items.removeAll { $0.id == b.id }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) { UserDefaults.standard.set(data, forKey: Self.key) }
    }
}
