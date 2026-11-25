// Metcatty — GPL-3.0-or-later.
// Built-in text editor window (Netcatty TextEditorModal): loads a file via a
// FileBackend, edits it in an NSTextView and saves it back with ⌘S.
import AppKit
import Foundation

@MainActor
enum FileTextEditor {
    static let maxBytes = 5 * 1024 * 1024
    /// Open editors (strong references until their window closes).
    private static var open: [TextEditorController] = []

    /// Loads `entry` and shows an editor window; errors are reported on the pane.
    static func edit(_ entry: FileEntry, pane: FilePaneModel) {
        guard let backend = pane.backend, !entry.isDirectory else { return }
        if let existing = open.first(where: { $0.backendId == backend.id && $0.path == entry.path }) {
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        if let size = entry.size, size > UInt64(maxBytes) {
            showError(String(localized: "“\(entry.name)” is too large to edit (limit 5 MB)."))
            return
        }
        pane.busy = String(localized: "Opening \(entry.name)…")
        Task { [weak pane] in
            defer { pane?.busy = nil }
            do {
                let data = try await backend.readAll(entry.path, limit: maxBytes)
                guard let decoded = decode(data) else {
                    showError(String(localized: "“\(entry.name)” looks like a binary file and cannot be edited."))
                    return
                }
                let location = pane?.host?.displayName ?? String(localized: "Local")
                let controller = TextEditorController(
                    backend: backend, path: entry.path, location: location,
                    text: decoded.text, encoding: decoded.encoding, hasBOM: decoded.hasBOM
                ) { [weak pane] in
                    if let pane, pane.backend?.id == backend.id { pane.refresh() }
                }
                open.append(controller)
                controller.onClose = { [weak controller] in open.removeAll { $0 === controller } }
                controller.showWindow(nil)
            } catch {
                showError(String(localized: "Cannot open “\(entry.name)”: \(error.localizedDescription)"))
            }
        }
    }

    struct Decoded { let text: String; let encoding: String.Encoding; let hasBOM: Bool }

    static let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
        CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))

    /// nil = binary. UTF-8 first, then GB18030, then ISO Latin-1.
    static func decode(_ data: Data) -> Decoded? {
        if data.prefix(8192).contains(0) { return nil }
        var body = data
        var bom = false
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { body = data.dropFirst(3); bom = true }
        if let s = String(data: body, encoding: .utf8) { return Decoded(text: s, encoding: .utf8, hasBOM: bom) }
        if let s = String(data: data, encoding: gb18030) { return Decoded(text: s, encoding: gb18030, hasBOM: false) }
        if let s = String(data: data, encoding: .isoLatin1) { return Decoded(text: s, encoding: .isoLatin1, hasBOM: false) }
        return nil
    }

    static func showError(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Text Editor")
        alert.informativeText = message
        alert.runModal()
    }
}

@MainActor
final class TextEditorController: NSWindowController, NSWindowDelegate, NSTextViewDelegate {
    let backendId: UUID
    let path: String
    private let backend: any FileBackend
    private let location: String
    private var encoding: String.Encoding
    private let hasBOM: Bool
    private let onSaved: () -> Void
    private let textView: NSTextView
    private var dirty = false { didSet { updateTitle() } }
    private var saving = false
    var onClose: (() -> Void)?

    init(backend: any FileBackend, path: String, location: String, text: String,
         encoding: String.Encoding, hasBOM: Bool, onSaved: @escaping () -> Void) {
        self.backend = backend
        self.backendId = backend.id
        self.path = path
        self.location = location
        self.encoding = encoding
        self.hasBOM = hasBOM
        self.onSaved = onSaved

        let scroll = NSTextView.scrollableTextView()
        textView = scroll.documentView as! NSTextView
        let window = EditorWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 620),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        window.minSize = NSSize(width: 360, height: 240)
        window.center()
        super.init(window: window)
        window.delegate = self
        window.editor = self

        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textContainerInset = NSSize(width: 4, height: 6)
        textView.string = text
        textView.delegate = self
        window.initialFirstResponder = textView
        updateTitle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func updateTitle() {
        let name = FilePath.name(path)
        window?.title = (dirty ? "• " : "") + name + " — " + location
        window?.isDocumentEdited = dirty
        window?.subtitle = path
    }

    func textDidChange(_ notification: Notification) {
        if !dirty { dirty = true }
    }

    // MARK: Save

    /// `completion(true)` after a successful save.
    func save(completion: ((Bool) -> Void)? = nil) {
        guard !saving else { completion?(false); return }
        let text = textView.string
        var data: Data
        if let d = text.data(using: encoding) {
            data = d
        } else {
            // Characters the original encoding cannot represent → UTF-8.
            let alert = NSAlert()
            alert.messageText = String(localized: "Save as UTF-8?")
            alert.informativeText = String(localized: "The text contains characters that cannot be saved in the file's original encoding.")
            alert.addButton(withTitle: String(localized: "Save as UTF-8"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { completion?(false); return }
            encoding = .utf8
            data = Data(text.utf8)
        }
        if hasBOM && encoding == .utf8 { data = Data([0xEF, 0xBB, 0xBF]) + data }
        saving = true
        window?.title = String(localized: "Saving…") + " " + FilePath.name(path)
        let backend = backend
        let path = path
        Task { [weak self] in
            var failure: Error?
            do { try await backend.writeAll(path, data: data) } catch { failure = error }
            guard let self else { return }
            self.saving = false
            if let failure {
                self.updateTitle()
                FileTextEditor.showError(String(localized: "Saving failed: \(failure.localizedDescription)"))
                completion?(false)
            } else {
                // Edits typed while saving keep the document dirty.
                self.dirty = self.textView.string != text
                self.updateTitle()
                self.onSaved()
                completion?(true)
            }
        }
    }

    // MARK: Close

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard dirty else { return true }
        let alert = NSAlert()
        alert.messageText = String(localized: "Save changes to “\(FilePath.name(path))”?")
        alert.informativeText = String(localized: "Your changes will be lost if you don't save them.")
        alert.addButton(withTitle: String(localized: "Save"))
        alert.addButton(withTitle: String(localized: "Don't Save"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.beginSheetModal(for: sender) { [weak self] response in
            guard let self else { return }
            switch response {
            case .alertFirstButtonReturn:
                self.save { ok in if ok { self.forceClose() } }
            case .alertSecondButtonReturn:
                self.forceClose()
            default:
                break
            }
        }
        return false
    }

    private func forceClose() {
        dirty = false
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        window?.delegate = nil
        onClose?()
        onClose = nil
    }

    // MARK: Keys (the main menu's ⌘W closes terminal panes, so intercept here)

    fileprivate func handleKeyEquivalent(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        switch (mods, key) {
        case (.command, "s"): save(); return true
        case (.command, "w"): window?.performClose(nil); return true
        case (.command, "f"): finderAction(.showFindInterface); return true
        case (.command, "g"): finderAction(.nextMatch); return true
        case ([.command, .shift], "g"): finderAction(.previousMatch); return true
        case ([.command, .option], "f"): finderAction(.showReplaceInterface); return true
        default: return false
        }
    }

    private func finderAction(_ action: NSTextFinder.Action) {
        let item = NSMenuItem()
        item.tag = action.rawValue
        textView.performTextFinderAction(item)
    }
}

private final class EditorWindow: NSWindow {
    weak var editor: TextEditorController?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if editor?.handleKeyEquivalent(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
}
