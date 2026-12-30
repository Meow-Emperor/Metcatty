// Metcatty — GPL-3.0-or-later.
// AppKit NSTableView file list. SwiftUI `Table` swallows drag destinations
// (its NSTableView owns them), so drops never reached `.dropDestination`.
// This view implements selection, sorting, drag source, drop (pane or folder
// row), double-click, context menu and keyboard natively.
import AppKit
import SwiftUI

enum FileMenuItem {
    case item(String, destructive: Bool = false, action: () -> Void)
    case separator
    case header(String)
    case submenu(String, [FileMenuItem])
}

struct FileTableView: NSViewRepresentable {
    let pane: FilePaneModel
    let rows: [FileEntry]
    let menu: ([FileEntry]) -> [FileMenuItem]
    let onDeleteRequest: ([FileEntry]) -> Void
    let onNewFolder: () -> Void

    static let refType = NSPasteboard.PasteboardType("app.metcatty.file-ref")

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = FileNSTableView()
        table.coordinator = context.coordinator
        table.style = .inset
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.allowsTypeSelect = false // custom typeahead in handleKey
        table.allowsColumnReordering = false
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.rowHeight = 22
        table.intercellSpacing = NSSize(width: 6, height: 2)
        for (id, title, width, key) in Coordinator.columns {
            let col = NSTableColumn(identifier: .init(id))
            col.title = String(localized: String.LocalizationValue(title))
            col.width = width
            col.minWidth = id == "name" ? 140 : 50
            if let key { col.sortDescriptorPrototype = NSSortDescriptor(key: key, ascending: true) }
            table.addTableColumn(col)
        }
        table.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked(_:))
        table.registerForDraggedTypes([.fileURL, Self.refType])
        table.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.draggingDestinationFeedbackStyle = .regular
        let menu = NSMenu()
        menu.delegate = context.coordinator
        table.menu = menu

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        context.coordinator.table = table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        c.parent = self
        guard let table = c.table else { return }
        if c.rows.map(\.id) != rows.map(\.id) || c.rows != rows {
            c.rows = rows
            table.reloadData()
        }
        c.applySelection()
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        static let columns: [(String, String, CGFloat, String?)] = [
            ("name", "Name", 260, "name"),
            ("modified", "Modified", 140, "modified"),
            ("size", "Size", 72, "size"),
            ("kind", "Kind", 64, "kind"),
            ("perm", "Permissions", 88, nil),
        ]

        var parent: FileTableView
        var rows: [FileEntry] = []
        weak var table: NSTableView?
        private var syncingSelection = false

        init(_ parent: FileTableView) { self.parent = parent }

        var pane: FilePaneModel { parent.pane }

        // MARK: Data

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let col = tableColumn, rows.indices.contains(row) else { return nil }
            let e = rows[row]
            let id = col.identifier
            let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView) ?? makeCell(id)
            let tf = cell.textField!
            tf.font = .systemFont(ofSize: NSFont.systemFontSize)
            tf.textColor = .labelColor
            switch id.rawValue {
            case "name":
                tf.stringValue = e.name
                if e.isSymlink { tf.font = NSFontManager.shared.convert(.systemFont(ofSize: NSFont.systemFontSize), toHaveTrait: .italicFontMask) }
                let img = NSImage(systemSymbolName: e.systemImage, accessibilityDescription: nil)
                cell.imageView?.image = img
                cell.imageView?.contentTintColor = e.isDirectory ? .controlAccentColor : .secondaryLabelColor
            case "modified":
                tf.stringValue = e.modified?.formatted(date: .abbreviated, time: .shortened) ?? ""
                tf.textColor = .secondaryLabelColor
            case "size":
                tf.stringValue = e.isParentLink ? "" : e.isDirectory ? "--" : e.size.map(ByteCountFormatter.file) ?? ""
                tf.textColor = .secondaryLabelColor
                tf.alignment = .right
            case "kind":
                tf.stringValue = e.kind
                tf.textColor = .secondaryLabelColor
            default:
                tf.stringValue = e.permissionString
                tf.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
                tf.textColor = .secondaryLabelColor
            }
            return cell
        }

        private func makeCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
            let cell = NSTableCellView()
            cell.identifier = id
            let tf = NSTextField(labelWithString: "")
            tf.lineBreakMode = .byTruncatingMiddle
            tf.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(tf)
            cell.textField = tf
            if id.rawValue == "name" {
                let iv = NSImageView()
                iv.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(iv)
                cell.imageView = iv
                NSLayoutConstraint.activate([
                    iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    iv.widthAnchor.constraint(equalToConstant: 16),
                    iv.heightAnchor.constraint(equalToConstant: 16),
                    tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
                ])
            } else {
                tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2).isActive = true
            }
            NSLayoutConstraint.activate([
                tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }

        // MARK: Selection

        func applySelection() {
            guard let table else { return }
            let wanted = IndexSet(rows.indices.filter { pane.selection.contains(rows[$0].id) && !rows[$0].isParentLink })
            if table.selectedRowIndexes != wanted {
                syncingSelection = true
                table.selectRowIndexes(wanted, byExtendingSelection: false)
                syncingSelection = false
            }
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !syncingSelection, let table else { return }
            let ids = Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) && !rows[$0].isParentLink ? rows[$0].id : nil })
            if ids != pane.selection { pane.selection = ids }
        }

        func selectedEntries() -> [FileEntry] {
            guard let table else { return [] }
            return table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0] : nil }.filter { !$0.isParentLink }
        }

        // MARK: Sorting

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard let d = tableView.sortDescriptors.first, let key = d.key else { return }
            let order: SortOrder = d.ascending ? .forward : .reverse
            switch key {
            case "modified": pane.sortOrder = [KeyPathComparator(\.sortModified, order: order)]
            case "size": pane.sortOrder = [KeyPathComparator(\.sortSize, order: order)]
            case "kind": pane.sortOrder = [KeyPathComparator(\.kind, order: order)]
            default: pane.sortOrder = [KeyPathComparator(\.sortName, order: order)]
            }
        }

        // MARK: Activation / keyboard

        @objc func doubleClicked(_ sender: NSTableView) {
            let row = sender.clickedRow
            guard rows.indices.contains(row) else { return }
            pane.activate(rows[row])
        }

        func handleKey(_ event: NSEvent) -> Bool {
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            switch event.keyCode {
            case 36, 76: // return / enter
                let sel = selectedEntries()
                if sel.count == 1 { pane.activate(sel[0]); return true }
                if sel.isEmpty, let table, table.selectedRow == 0, rows.first?.isParentLink == true { pane.goUp(); return true }
                return false
            case 51: // backspace
                if mods.contains(.command) {
                    let sel = selectedEntries()
                    if !sel.isEmpty { parent.onDeleteRequest(sel) }
                } else {
                    pane.goUp()
                }
                return true
            default:
                break
            }
            if mods == .command, event.charactersIgnoringModifiers == "r" { pane.refresh(); return true }
            if mods == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "n" { parent.onNewFolder(); return true }
            if mods == .command, event.keyCode == 126 { pane.goUp(); return true } // ⌘↑
            // Only reached when no menu item claims ⌘C / ⌘V.
            if mods == .command, event.charactersIgnoringModifiers == "c" { copySelection(); return true }
            if mods == .command, event.charactersIgnoringModifiers == "v" { pane.pasteFromPasteboard(); return true }
            return typeahead(event, mods: mods)
        }

        // MARK: Clipboard

        func copySelection() {
            let sel = selectedEntries()
            if sel.isEmpty { NSSound.beep() } else { pane.copyToPasteboard(sel) }
        }

        // MARK: Typeahead (Netcatty domain/sftpTypeahead.ts)

        private var typeaheadBuffer = ""
        private var typeaheadAt = Date.distantPast

        private func typeahead(_ event: NSEvent, mods: NSEvent.ModifierFlags) -> Bool {
            guard mods.isSubset(of: [.shift, .capsLock]), let chars = event.characters, !chars.isEmpty,
                  chars.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0)
                      && !(0xF700...0xF8FF).contains($0.value) }) // function / arrow keys
            else { return false }
            let now = Date()
            if now.timeIntervalSince(typeaheadAt) > 1.0 { typeaheadBuffer = "" }
            // A leading space is not a name prefix (leave it to the table).
            if typeaheadBuffer.isEmpty && chars == " " { return false }
            typeaheadAt = now
            typeaheadBuffer += chars
            let prefix = typeaheadBuffer.lowercased()
            guard let table, let row = rows.indices.first(where: { !rows[$0].isParentLink && rows[$0].name.lowercased().hasPrefix(prefix) }) else {
                return true
            }
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            table.scrollRowToVisible(row)
            return true
        }

        // MARK: Context menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table else { return }
            var entries: [FileEntry] = []
            let clicked = table.clickedRow
            if rows.indices.contains(clicked), !rows[clicked].isParentLink {
                if !table.selectedRowIndexes.contains(clicked) {
                    table.selectRowIndexes(IndexSet(integer: clicked), byExtendingSelection: false)
                }
                entries = selectedEntries()
            }
            fill(menu, with: parent.menu(entries))
        }

        private func fill(_ menu: NSMenu, with items: [FileMenuItem]) {
            for item in items {
                switch item {
                case .separator:
                    if menu.items.last.map({ !$0.isSeparatorItem }) ?? false { menu.addItem(.separator()) }
                case .item(let title, let destructive, let action):
                    let mi = ClosureMenuItem(title: title, action: action)
                    if destructive {
                        mi.attributedTitle = NSAttributedString(string: title, attributes: [.foregroundColor: NSColor.systemRed])
                    }
                    menu.addItem(mi)
                case .header(let title):
                    menu.addItem(.sectionHeader(title: title))
                case .submenu(let title, let children):
                    let mi = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                    let sub = NSMenu(title: title)
                    fill(sub, with: children)
                    mi.submenu = sub
                    menu.addItem(mi)
                }
            }
        }

        // MARK: Drag source

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard rows.indices.contains(row), !rows[row].isParentLink, let backend = pane.backend else { return nil }
            let e = rows[row]
            DragContext.begin(pane: pane.id)
            if backend.isLocal { return URL(fileURLWithPath: e.path) as NSURL }
            // Remote: a file promise (Finder downloads) that also carries the internal ref.
            return RemoteFilePromiseProvider(entry: e, backendId: backend.id, transfers: pane.transfers)
        }

        // MARK: Drop destination

        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                       proposedDropOperation op: NSTableView.DropOperation) -> NSDragOperation {
            guard pane.isConnected else { return [] }
            if op == .on, rows.indices.contains(row), rows[row].isDirectory {
                return sameBackendDrag(info) ? .move : .copy
            }
            // Anything else targets the current folder (whole table highlighted).
            tableView.setDropRow(-1, dropOperation: .on)
            return .copy
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int,
                       dropOperation: NSTableView.DropOperation) -> Bool {
            let pb = info.draggingPasteboard
            var urls = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
            for item in pb.pasteboardItems ?? [] {
                if let s = item.string(forType: FileTableView.refType), let u = URL(string: s) { urls.append(u) }
            }
            let target: String? = (row >= 0 && rows.indices.contains(row) && rows[row].isDirectory) ? rows[row].path : nil
            return pane.handleDrop(urls: urls, into: target)
        }

        private func sameBackendDrag(_ info: NSDraggingInfo) -> Bool {
            (info.draggingSource as? NSTableView) === table
        }
    }
}

final class FileNSTableView: NSTableView {
    weak var coordinator: FileTableView.Coordinator?

    override func keyDown(with event: NSEvent) {
        if coordinator?.handleKey(event) == true { return }
        super.keyDown(with: event)
    }

    // Edit menu ⌘C / ⌘V reach the first responder through these actions.
    @objc func copy(_ sender: Any?) { coordinator?.copySelection() }
    @objc func paste(_ sender: Any?) { coordinator?.pane.pasteFromPasteboard() }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)): return selectedRowIndexes.count > 0
        case #selector(paste(_:)): return coordinator?.pane.canPaste ?? false
        default: return super.validateUserInterfaceItem(item)
        }
    }

    /// Click on empty space clears the selection (Finder behaviour).
    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if row(at: p) < 0 { deselectAll(nil) }
        super.mouseDown(with: event)
    }
}

final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, action: @escaping () -> Void) {
        handler = action
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    @objc private func run() { handler() }
}
