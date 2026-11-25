// Metcatty — GPL-3.0-or-later.
// Open remote files in external apps and upload them back when the local
// copy changes (Netcatty electron/bridges/fileWatcherBridge.cjs).
import AppKit
import Foundation
import UniformTypeIdentifiers

@MainActor
final class ExternalEditManager {
    private struct Watched {
        let localURL: URL
        let remotePath: String
        let backendId: UUID
        var modified: Date?
        var size: UInt64?
        /// A change was seen; upload once the file has been stable for a tick.
        var pending = false
        var uploading = false
    }

    /// Per-pane session folder; removed on stop().
    private var root: URL?
    private var watched: [Watched] = []
    private var pollTask: Task<Void, Never>?
    private weak var pane: FilePaneModel?

    /// Downloads `entry` into the session folder (remote name kept), opens it
    /// with `app` (nil = default app) and starts watching it.
    func open(_ entry: FileEntry, pane: FilePaneModel, app: URL?) {
        guard let backend = pane.backend, !backend.isLocal else { return }
        self.pane = pane
        let base = root ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("Metcatty/edit-\(UUID().uuidString)", isDirectory: true)
        root = base
        // One sub-folder per file so equal names from different folders don't clash.
        let dir = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            pane.error = error.localizedDescription
            return
        }
        let url = dir.appendingPathComponent(entry.name)
        let box = ItemBox()
        let items = pane.transfers.enqueue([entry], from: backend, to: dir.path, on: LocalFileBackend.shared) { [weak self] in
            guard let self, box.item?.state == .done,
                  FileManager.default.fileExists(atPath: url.path) else { return }
            // Retried transfers call back again: only watch once.
            if !self.watched.contains(where: { $0.localURL == url }) {
                let attrs = Self.attributes(url)
                self.watched.append(Watched(localURL: url, remotePath: entry.path, backendId: backend.id,
                                            modified: attrs.modified, size: attrs.size))
                self.startPolling()
            }
            Self.launch(url, app: app)
        }
        box.item = items.first
        if items.isEmpty { try? FileManager.default.removeItem(at: dir) }
    }

    /// Weak, so the transfer item and its callback don't retain each other.
    private final class ItemBox { weak var item: TransferItem? }

    static func launch(_ url: URL, app: URL?) {
        if let app {
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    /// NSOpenPanel in /Applications.
    static func chooseApplication() -> URL? {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Open")
        panel.message = String(localized: "Choose an application to open the file with")
        return panel.runModal() == .OK ? panel.url : nil
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
        watched = []
        if let root { try? FileManager.default.removeItem(at: root) }
        root = nil
    }

    private func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled, let self else { return }
                self.poll()
            }
        }
    }

    private static func attributes(_ url: URL) -> (modified: Date?, size: UInt64?) {
        let a = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (a?[.modificationDate] as? Date, (a?[.size] as? NSNumber)?.uint64Value)
    }

    private func poll() {
        for i in watched.indices {
            let w = watched[i]
            guard !w.uploading, FileManager.default.fileExists(atPath: w.localURL.path) else { continue }
            let now = Self.attributes(w.localURL)
            if now.modified != w.modified || now.size != w.size {
                // Still changing (or just changed): wait for one stable tick.
                watched[i].modified = now.modified
                watched[i].size = now.size
                watched[i].pending = true
            } else if w.pending {
                watched[i].pending = false
                upload(index: i)
            }
        }
    }

    private func upload(index: Int) {
        let w = watched[index]
        guard let pane, let backend = pane.backend, backend.id == w.backendId else { return }
        watched[index].uploading = true
        let name = w.localURL.lastPathComponent
        pane.showNotice(String(localized: "Uploading \(name)…"))
        Task { [weak self, weak pane] in
            var failure: String?
            do {
                let data = try Data(contentsOf: w.localURL)
                try await backend.writeAll(w.remotePath, data: data)
            } catch {
                failure = error.localizedDescription
            }
            guard let self else { return }
            if let i = self.watched.firstIndex(where: { $0.localURL == w.localURL }) { self.watched[i].uploading = false }
            if let failure {
                pane?.error = String(localized: "Upload of \(name) failed: \(failure)")
            } else {
                pane?.showNotice(String(localized: "Uploaded \(name)"))
                if let pane, FilePath.parent(w.remotePath) == pane.path { pane.refresh() }
            }
        }
    }
}
