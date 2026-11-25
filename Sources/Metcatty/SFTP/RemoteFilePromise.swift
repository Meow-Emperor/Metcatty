// Metcatty — GPL-3.0-or-later.
// Dragging remote entries to Finder: a file promise that downloads through
// the TransferQueue, while still carrying the internal `app.metcatty.file-ref`
// so pane-to-pane drags keep working (Netcatty localFileDragBridge.cjs).
import AppKit
import UniformTypeIdentifiers

final class RemoteFilePromiseProvider: NSFilePromiseProvider, NSFilePromiseProviderDelegate {
    private let entry: FileEntry
    private let backendId: UUID
    private let refString: String
    private weak var transfers: TransferQueue?
    /// Providers alive until their promise is fulfilled (the delegate is weak).
    @MainActor private static var pending: Set<RemoteFilePromiseProvider> = []

    @MainActor
    init(entry: FileEntry, backendId: UUID, transfers: TransferQueue) {
        self.entry = entry
        self.backendId = backendId
        self.transfers = transfers
        self.refString = DragContext.refURL(backend: backendId, entry: entry).absoluteString
        super.init()
        let ext = (entry.name as NSString).pathExtension
        fileType = entry.isDirectory ? UTType.folder.identifier
            : (UTType(filenameExtension: ext)?.identifier ?? UTType.data.identifier)
        delegate = self
    }

    // MARK: Internal ref alongside the promise

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        [FileTableView.refType] + super.writableTypes(for: pasteboard)
    }

    override func writingOptions(forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions {
        type == FileTableView.refType ? [] : super.writingOptions(forType: type, pasteboard: pasteboard)
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        type == FileTableView.refType ? refString : super.pasteboardPropertyList(forType: type)
    }

    // MARK: NSFilePromiseProviderDelegate

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        entry.name
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { .main }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL,
                             completionHandler: @escaping (Error?) -> Void) {
        MainActor.assumeIsolated { fulfil(url, completionHandler) }
    }

    @MainActor
    private func fulfil(_ url: URL, _ completionHandler: @escaping (Error?) -> Void) {
        Self.pending.insert(self)
        var done = false
        let finish: (Error?) -> Void = { [self] error in
            guard !done else { return }
            done = true
            completionHandler(error)
            Self.pending.remove(self)
        }
        guard let transfers, let source = FileBackendRegistry.backend(backendId) else {
            finish(CocoaError(.fileReadNoSuchFile))
            return
        }
        // The receiver chooses the final URL (it may rename on conflicts).
        let named = FileEntry(name: url.lastPathComponent, path: entry.path, isDirectory: entry.isDirectory,
                              isSymlink: entry.isSymlink, size: entry.size, modified: entry.modified,
                              permissions: entry.permissions, owner: entry.owner)
        let box = ItemBox()
        let items = transfers.enqueue([named], from: source, to: url.deletingLastPathComponent().path,
                                      on: LocalFileBackend.shared) {
            switch box.item?.state {
            case .done?: finish(nil)
            case .failed(let msg)?:
                finish(NSError(domain: "Metcatty", code: 7, userInfo: [NSLocalizedDescriptionKey: msg]))
            default: finish(CocoaError(.userCancelled))
            }
        }
        box.item = items.first
        if items.isEmpty { finish(CocoaError(.fileReadNoSuchFile)) }
    }

    private final class ItemBox { weak var item: TransferItem? }
}
