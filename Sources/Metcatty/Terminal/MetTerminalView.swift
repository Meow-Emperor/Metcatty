// Metcatty — GPL-3.0-or-later.
// TerminalView subclass adding Netcatty behaviours: multi-line paste
// confirmation, copy-on-select, a context menu, and keeping emulator replies
// (device attributes, cursor reports…) out of broadcast input.
import AppKit
import SwiftTerm

final class MetTerminalView: TerminalView {
    weak var session: TerminalSession?
    /// The SwiftUI container currently allowed to host this view. Only the
    /// newest container owns it, so a stale container (e.g. in a split
    /// layout that is being torn down) cannot pull the view back.
    weak var hostContainer: TerminalContainerView?

    override func paste(_ sender: Any) {
        guard let session, session.settings.confirmMultilinePaste,
              let text = NSPasteboard.general.string(forType: .string) else {
            super.paste(sender)
            return
        }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
        let meaningful = lines.count - (lines.last?.isEmpty == true ? 1 : 0)
        guard meaningful > 1 || (meaningful == 1 && text.hasSuffix("\n")) else {
            super.paste(sender)
            return
        }
        let alert = NSAlert()
        alert.messageText = String(localized: "Paste \(meaningful) lines?")
        let preview = lines.prefix(8).joined(separator: "\n")
        alert.informativeText = preview + (lines.count > 8 ? "\n…" : "")
        alert.addButton(withTitle: String(localized: "Paste"))
        alert.addButton(withTitle: String(localized: "Paste as One Line"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "Don't ask again")
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            if alert.suppressionButton?.state == .on { session.settings.confirmMultilinePaste = false }
            switch response {
            case .alertFirstButtonReturn:
                self.superPaste(sender)
            case .alertSecondButtonReturn:
                let joined = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
                self.insertText(joined, replacementRange: NSRange(location: NSNotFound, length: 0))
            default:
                break
            }
            self.window?.makeFirstResponder(self)
        }
        if let window { alert.beginSheetModal(for: window, completionHandler: handle) } else { handle(alert.runModal()) }
    }

    private func superPaste(_ sender: Any) { super.paste(sender) }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        if session?.settings.copyOnSelect == true, selectionActive, let text = getSelection(), !text.isEmpty {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        session?.menuProvider?(session!) ?? super.menu(for: event)
    }

    /// Emulator-generated replies go straight to this session's transport,
    /// never through broadcast.
    nonisolated override func send(source: Terminal, data: ArraySlice<UInt8>) {
        let bytes = Array(data)
        if Thread.isMainThread {
            MainActor.assumeIsolated { self.session?.deliverInput(bytes[...]) }
        } else {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.session?.deliverInput(bytes[...]) }
            }
        }
    }

    func showFindBar() {
        let item = NSMenuItem()
        item.tag = NSTextFinder.Action.showFindInterface.rawValue
        performTextFinderAction(item)
    }
}

/// NSMenuItem running a closure.
final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, key: String = "", modifiers: NSEvent.ModifierFlags = .command, state: NSControl.StateValue = .off,
         enabled: Bool = true, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: key)
        keyEquivalentModifierMask = modifiers
        target = self
        self.state = state
        isEnabled = enabled
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func run() { handler() }
}
