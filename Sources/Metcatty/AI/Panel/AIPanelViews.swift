// Metcatty — GPL-3.0-or-later.
// Panel header and history drawer (docs/ai/spec-appendix-ui.md §2.1, §2.2).
import MetcattyCore
import SwiftUI

struct AIPanelHeader: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openSettings) private var openSettings
    let scope: AISessionScope
    let session: AIChatSessionState?

    var body: some View {
        let store = app.aiChats
        HStack(spacing: 8) {
            Label("Catty Agent", systemImage: "sparkles").font(.headline).labelStyle(.titleAndIcon)
            if let title = app.ai.scopeTab?.title {
                Text(verbatim: title).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 4)
            iconButton("clock.arrow.circlepath", "Session history", active: store.historyOpen) {
                store.historyOpen.toggle()
            }
            iconButton("square.and.pencil", "New Chat") { app.ai.newChat(scope: scope) }
            iconButton("gearshape", "Catty Agent Settings…") { openSettings() }
            iconButton("xmark", "Close") { app.showAIPanel = false }
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
    }

    private func iconButton(_ symbol: String, _ title: LocalizedStringKey, active: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).foregroundStyle(active ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.borderless)
        .help(title)
        .accessibilityLabel(title)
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

    var body: some View {
        let rows = app.aiChats.historyRows(for: scope, aliveTargets: app.ai.aliveTargets)
        Group {
            if rows.isEmpty {
                ContentUnavailableView("No previous sessions", systemImage: "clock")
            } else {
                List {
                    ForEach(rows.prefix(limit)) { row in
                        AIHistoryRow(row: row, isCurrent: row.id == currentId,
                                     onSelect: { Task { await app.ai.select(row.id, scope: scope) } },
                                     onRename: { renameText = row.title; renaming = row },
                                     onDelete: { deleting = row })
                    }
                    if rows.count > limit {
                        Button("Load more sessions (\(rows.count - limit) more)") { limit += 80 }
                            .buttonStyle(.borderless)
                    }
                }
                .listStyle(.plain)
            }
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
