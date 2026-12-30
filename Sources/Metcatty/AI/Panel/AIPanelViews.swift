// Metcatty — GPL-3.0-or-later.
// Panel header and history drawer (docs/ai/spec-appendix-ui.md §2.1, §2.2).
import AppKit
import MetcattyCore
import SwiftUI
import UniformTypeIdentifiers

struct AIPanelHeader: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openSettings) private var openSettings
    let scope: AISessionScope
    let session: AIChatSessionState?
    @ViewState private var exportError: String?
    @ViewState private var confirmUndo = false

    private var canUndo: Bool {
        guard let session, !session.isRunning else { return false }
        return session.messages.contains { $0.role == .user }
    }

    var body: some View {
        let store = app.aiChats
        HStack(spacing: 8) {
            Label("Catty Agent", systemImage: "sparkles").font(.headline).labelStyle(.titleAndIcon)
                .lineLimit(1).layoutPriority(1)
            if let title = app.ai.scopeTab?.title {
                Text(verbatim: title).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 4)
            iconButton("arrow.uturn.backward", "Undo Last Turn", disabled: !canUndo) { confirmUndo = true }
            Menu {
                Button("Markdown") { export(.markdown) }
                Button("JSON") { export(.json) }
                Button("Plain Text") { export(.plainText) }
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .foregroundStyle(session?.hasContent == true ? Color.secondary : Color.secondary.opacity(0.4))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(session?.hasContent != true)
            .help("Export Conversation")
            .accessibilityLabel("Export Conversation")
            iconButton("clock.arrow.circlepath", "Session history", active: store.historyOpen) {
                store.historyOpen.toggle()
            }
            iconButton("square.and.pencil", "New Chat") { app.ai.newChat(scope: scope) }
            iconButton("gearshape", "Catty Agent Settings…") { openSettings() }
            iconButton("xmark", "Close") { app.showAIPanel = false }
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .alert("Export failed", isPresented: Binding(get: { exportError != nil }, set: { if !$0 { exportError = nil } })) {
            Button("OK") { exportError = nil }
        } message: {
            Text(verbatim: exportError ?? "")
        }
        .confirmationDialog("Undo the last turn?", isPresented: $confirmUndo) {
            Button("Undo Last Turn", role: .destructive) { undoLastTurn() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The last turn is removed from this chat. Side effects of tools that already ran are not undone.")
        }
    }

    private func iconButton(_ symbol: String, _ title: LocalizedStringKey, active: Bool = false,
                            disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .foregroundStyle(disabled ? Color.secondary.opacity(0.4) : (active ? Color.accentColor : Color.secondary))
        }
        .buttonStyle(.borderless)
        .disabled(disabled)
        .help(title)
        .accessibilityLabel(title)
    }

    private func undoLastTurn() {
        guard let session, let text = app.ai.undoLastTurn(session: session) else { return }
        let draft = app.aiChats.draft(for: scope.key)
        let existing = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.text = existing.isEmpty ? text : text + "\n" + draft.text
    }

    private func export(_ format: AIConversationExport.Format) {
        guard let session, session.hasContent else { return }
        let snapshot = session.snapshot
        let content = AIConversationExport.string(for: snapshot, format: format)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = AIConversationExport.filename(for: snapshot, format: format)
        panel.canCreateDirectories = true
        switch format {
        case .markdown: panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        case .json: panel.allowedContentTypes = [.json]
        case .plainText: panel.allowedContentTypes = [.plainText]
        }
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try content.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                exportError = error.localizedDescription
            }
        }
    }
}

struct AIHistoryDrawer: View {
    @Environment(AppModel.self) private var app
    let scope: AISessionScope
    let currentId: String?
    @ViewState private var limit = 80
    @ViewState private var renaming: AIChatIndexEntry?
    @ViewState private var renameText = ""
    @ViewState private var deleting: AIChatIndexEntry?
    @ViewState private var query = ""
    @ViewState private var results: [AIChatIndexEntry] = []
    @ViewState private var searching = false

    var body: some View {
        let rows = app.aiChats.historyRows(for: scope, aliveTargets: app.ai.aliveTargets)
        let showingSearch = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let displayRows = showingSearch ? results : rows
        VStack(spacing: 0) {
            if !rows.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).font(.caption)
                    TextField("Search chats", text: $query).textFieldStyle(.plain)
                    if searching { ProgressView().controlSize(.mini) }
                    if showingSearch {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                            .help("Clear search")
                            .accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                Divider()
            }
            Group {
                if rows.isEmpty {
                    ContentUnavailableView("No previous sessions", systemImage: "clock")
                } else if displayRows.isEmpty {
                    if searching {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ContentUnavailableView("No matching sessions", systemImage: "magnifyingglass")
                    }
                } else {
                    List {
                        ForEach(displayRows.prefix(limit)) { row in
                            AIHistoryRow(row: row, isCurrent: row.id == currentId,
                                         onSelect: { Task { await app.ai.select(row.id, scope: scope) } },
                                         onRename: { renameText = row.title; renaming = row },
                                         onDelete: { deleting = row })
                        }
                        if displayRows.count > limit {
                            Button("Load more sessions (\(displayRows.count - limit) more)") { limit += 80 }
                                .buttonStyle(.borderless)
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .frame(maxHeight: .infinity)
        }
        .task(id: "\(query)|\(rows.map(\.id).joined(separator: ","))") {
            let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !q.isEmpty else { results = []; searching = false; return }
            searching = true
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let found = await app.aiChats.searchRows(rows, query: q)
            guard !Task.isCancelled else { return }
            results = found
            searching = false
        }
        .alert("Rename chat", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Title", text: $renameText)
            Button("Rename") { rename() }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
        .confirmationDialog("Delete this chat?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Delete", role: .destructive) {
                if let row = deleting { Task { await app.ai.delete(row.id) } }
                deleting = nil
            }
        } message: {
            Text(verbatim: deleting.map { AIHistoryRow.displayTitle($0.title) } ?? "")
        }
    }

    private func rename() {
        guard let row = renaming else { return }
        renaming = nil
        Task {
            if let session = await app.aiChats.load(row.id) { app.ai.rename(session, to: renameText) }
        }
    }
}

struct AIHistoryRow: View {
    let row: AIChatIndexEntry
    let isCurrent: Bool
    let onSelect: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void
    @ViewState private var hovering = false

    static func displayTitle(_ title: String) -> String {
        AISessionTitle.isPlaceholder(title) ? String(localized: "Untitled") : title
    }

    var body: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: Self.displayTitle(row.title)).lineLimit(1).truncationMode(.tail)
                    .fontWeight(isCurrent ? .semibold : .regular)
                Text(Self.relative(row.lastMessageAt)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if hovering {
                Button(action: onRename) { Image(systemName: "pencil") }
                    .buttonStyle(.borderless).help("Rename chat").accessibilityLabel("Rename chat")
                Button(action: onDelete) { Image(systemName: "trash") }
                    .buttonStyle(.borderless).help("Delete").accessibilityLabel("Delete")
            }
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 4)
        .background(isCurrent ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Rename chat", action: onRename)
            Button("Delete", role: .destructive, action: onDelete)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onSelect() }
    }

    static func relative(_ date: Date) -> String {
        let seconds = Date().timeIntervalSince(date)
        if seconds < 60 { return String(localized: "Just now") }
        if seconds < 7 * 86_400 {
            let f = RelativeDateTimeFormatter()
            f.unitsStyle = .short
            return f.localizedString(for: date, relativeTo: Date())
        }
        return date.formatted(.dateTime.month().day())
    }
}
