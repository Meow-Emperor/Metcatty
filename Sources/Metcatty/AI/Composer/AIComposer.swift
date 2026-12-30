// Metcatty — GPL-3.0-or-later.
// Composer (docs/ai/spec-appendix-ui.md §2.12–§2.13, §6.6): text view, model
// chip, send / stop button. The draft text lives in its own observable object
// per scope, so typing never re-renders the message list.
import MetcattyCore
import SwiftUI

struct AIComposer: View {
    @Environment(AppModel.self) private var app
    let scope: AISessionScope
    let draft: AIComposerDraft
    let session: AIChatSessionState?
    var focusToken: Int
    @ViewState private var height: CGFloat = 22
    @ViewState private var slashIndex = 0
    @ViewState private var slashDismissed = false

    private var running: Bool { session?.isRunning ?? false }
    private var canSend: Bool { !running && !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Query after the leading "/" while the text is a single slash token.
    private var slashQuery: String? {
        guard !slashDismissed else { return nil }
        let t = draft.text
        guard t.hasPrefix("/") else { return nil }
        let rest = String(t.dropFirst())
        guard !rest.contains(where: { $0.isWhitespace }) else { return nil }
        return rest.lowercased()
    }

    private var slashEntries: [AISlashEntry] {
        guard let q = slashQuery else { return [] }
        var out: [AISlashEntry] = []
        let system: [(String, String, String, String)] = [
            ("compact", String(localized: "Compact context"), String(localized: "Summarize earlier messages"), "arrow.down.right.and.arrow.up.left"),
            ("stop", String(localized: "Stop"), String(localized: "Stop the running turn"), "stop.fill"),
            ("rename", String(localized: "Rename chat"), String(localized: "Type /rename <title>"), "pencil"),
        ]
        for (slug, title, subtitle, icon) in system where slug.hasPrefix(q) || title.lowercased().contains(q) {
            out.append(AISlashEntry(id: "sys-\(slug)", slug: slug, title: title, subtitle: subtitle, icon: icon, quick: nil))
        }
        for m in AIQuickMessages.filter(app.aiSettings.quickMessages, query: q) {
            let subtitle = m.description ?? m.content.components(separatedBy: .newlines).prefix(2).joined(separator: " ")
            out.append(AISlashEntry(id: "qm-\(m.id)", slug: m.slug, title: m.name, subtitle: subtitle, icon: "text.bubble", quick: m))
        }
        return out
    }

    var body: some View {
        @Bindable var draft = draft
        let entries = slashEntries
        VStack(alignment: .leading, spacing: 6) {
            if slashQuery != nil, !entries.isEmpty { slashPicker(entries) }
            ZStack(alignment: .topLeading) {
                if draft.text.isEmpty {
                    Text("Message Catty Agent — ⏎ to send, ⇧⏎ for a new line")
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 4)
                        .padding(.top, 2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                ComposerTextView(text: $draft.text, height: $height, focusToken: focusToken,
                                 accessibilityLabel: String(localized: "Message Catty Agent…"),
                                 onSubmit: submit, onEscape: escape,
                                 onMoveUp: { moveSlash(-1) }, onMoveDown: { moveSlash(1) })
                    .frame(height: height)
            }
            // One row when everything fits, otherwise the model gets its own.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    ModelPickerChip()
                    ThinkingChip()
                    PermissionModeChip()
                    Spacer(minLength: 4)
                    if let usage = session?.contextUsage { ContextUsageRing(usage: usage) }
                    sendButton
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        ModelPickerChip()
                        Spacer(minLength: 4)
                        if let usage = session?.contextUsage { ContextUsageRing(usage: usage) }
                    }
                    HStack(spacing: 8) {
                        ThinkingChip()
                        PermissionModeChip()
                        Spacer(minLength: 4)
                        sendButton
                    }
                }
            }
        }
        .padding(8)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
        .padding(8)
        .onChange(of: draft.text) { _, _ in
            slashDismissed = false
            slashIndex = 0
        }
    }

    @ViewBuilder private func slashPicker(_ entries: [AISlashEntry]) -> some View {
        let selected = entries.isEmpty ? 0 : min(max(slashIndex, 0), entries.count - 1)
        VStack(alignment: .leading, spacing: 0) {
            if entries.isEmpty {
                Text("No matching commands or quick messages.")
                    .font(.caption).foregroundStyle(.secondary).padding(8)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                            Button { choose(entry) } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: entry.icon).frame(width: 16).foregroundStyle(.secondary)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(verbatim: entry.title).font(.callout)
                                        Text(verbatim: entry.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer(minLength: 4)
                                    Text(verbatim: "/" + entry.slug).font(.caption.monospaced()).foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(index == selected ? Color.accentColor.opacity(0.12) : Color.clear,
                                            in: RoundedRectangle(cornerRadius: 6))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
        }
        .padding(4)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
    }

    @ViewBuilder private var sendButton: some View {
        if running {
            Button { stop() } label: {
                Image(systemName: "stop.circle.fill").font(.title2)
            }
            .buttonStyle(.borderless)
            .help("Stop")
            .accessibilityLabel("Stop")
        } else {
            Button { submit() } label: {
                Image(systemName: "arrow.up.circle.fill").font(.title2)
            }
            .buttonStyle(.borderless)
            .disabled(!canSend)
            .help("Send")
            .accessibilityLabel("Send")
        }
    }

    private func choose(_ entry: AISlashEntry) {
        if let quick = entry.quick {
            draft.text = quick.content
        } else if entry.slug == "rename" {
            draft.text = "/rename "
        } else {
            draft.text = "/" + entry.slug
        }
    }

    private func moveSlash(_ delta: Int) -> Bool {
        guard slashQuery != nil else { return false }
        let count = slashEntries.count
        guard count > 0 else { return true }
        slashIndex = (min(max(slashIndex, 0), count - 1) + delta + count) % count
        return true
    }

    private func submit() {
        // System slash commands are checked first: `/compact` and `/stop` must
        // run on Return even while the chooser is open or a turn is running.
        if let command = AISlashCommand.parse(draft.text) {
            switch command {
            case .compact, .stop:
                execute(command)
                return
            case .rename(let title):
                if title.isEmpty, slashQuery != nil {
                    let entries = slashEntries
                    if let entry = entries.first(where: { $0.slug == "rename" }) {
                        choose(entry)
                        return
                    }
                }
                execute(command)
                return
            }
        }
        if slashQuery != nil {
            let entries = slashEntries
            // A plain path like `/etc/hosts` has no matching command or quick
            // message: let it through as normal message text instead of
            // swallowing Return.
            if !entries.isEmpty {
                choose(entries[min(max(slashIndex, 0), entries.count - 1)])
                return
            }
        }
        guard canSend else { return }
        if app.ai.send(draft.text, scope: scope) { draft.text = "" }
    }

    private func execute(_ command: AISlashCommand) {
        switch command {
        case .stop:
            draft.text = ""
            stop()
        case .compact:
            guard let session, !session.isRunning else { return }
            guard app.aiSettings.activeProvider != nil, !app.aiSettings.effectiveModel.isEmpty else {
                return   // keep the text so the user can fix the provider and retry
            }
            draft.text = ""
            app.ai.compact(session: session)
        case .rename(let title):
            guard let session else { return }
            draft.text = ""
            if !title.isEmpty { app.ai.rename(session, to: title) }
        }
    }

    private func escape() {
        if slashQuery != nil { slashDismissed = true; return }
        if running { stop() }
    }

    private func stop() {
        guard let session else { return }
        Task { await app.ai.stop(session) }
    }
}

struct AISlashEntry: Identifiable {
    let id: String
    let slug: String
    let title: String
    let subtitle: String
    let icon: String
    let quick: AIQuickMessage?
}

/// Context usage ring (appendix F §2.9): percent of the context window used.
struct ContextUsageRing: View {
    let usage: AIContextUsage

    var body: some View {
        let pct = usage.percent
        let color: Color = pct >= 80 ? .red : (pct >= 50 ? .orange : .green)
        HStack(spacing: 3) {
            ZStack {
                Circle().stroke(color.opacity(0.25), lineWidth: 2.5)
                Circle().trim(from: 0, to: CGFloat(min(1, max(0, pct / 100))))
                    .stroke(color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 14, height: 14)
            Text("\(Int(pct.rounded()))%").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        }
        .help(Text(verbatim: String(format: String(localized: "Context usage: ~%lld / %lld tokens"),
                                    usage.inputTokens, usage.contextWindow)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Context usage"))
        .accessibilityValue(Text(verbatim: String(format: String(localized: "Context usage: %lld percent of %lld tokens"),
                                                  Int(pct.rounded()), usage.contextWindow)))
    }
}

/// Provider · model chip with a picker popover (P0: providers, models, search / custom id).
struct ModelPickerChip: View {
    @Environment(AppModel.self) private var app
    @ViewState private var open = false

    var body: some View {
        let settings = app.aiSettings
        Button { open.toggle() } label: {
            HStack(spacing: 4) {
                Image(systemName: "cpu")
                Text(label(settings)).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.caption2)
            }
            .font(.caption)
            .frame(maxWidth: 220, alignment: .leading)
        }
        .buttonStyle(.borderless)
        .help("Select provider and model")
        .accessibilityLabel(Text("Model: \(label(settings))"))
        .popover(isPresented: $open, arrowEdge: .bottom) {
            ModelPickerPopover(close: { open = false })
        }
    }

    private func label(_ s: AISettingsStore) -> String {
        guard let p = s.activeProvider else { return String(localized: "Select provider") }
        let model = s.effectiveModel
        return model.isEmpty ? "\(p.name) · \(String(localized: "No model"))" : "\(p.name) · \(model)"
    }
}

private struct ModelPickerPopover: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openSettings) private var openSettings
    let close: () -> Void
    @ViewState private var query = ""
    @ViewState private var fetched: [DiscoveredModel] = []
    @ViewState private var loading = false
    @ViewState private var error: String?
    @ViewState private var fetchedFor: String?

    var body: some View {
        let settings = app.aiSettings
        VStack(alignment: .leading, spacing: 8) {
            if settings.providers.isEmpty {
                Text("No providers configured. Add a provider to get started.").font(.callout).foregroundStyle(.secondary)
            } else {
                Picker("Provider", selection: Binding(
                    get: { settings.activeProviderId ?? "" },
                    set: { settings.activate($0.isEmpty ? nil : $0); fetched = []; error = nil; fetchedFor = nil }
                )) {
                    if settings.activeProviderId == nil { Text("Select provider").tag("") }
                    ForEach(settings.providers) { Text(verbatim: $0.name).tag($0.id) }
                }
                if settings.activeProvider != nil {
                    HStack {
                        TextField("Search models", text: $query)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { useQuery() }
                        Button { fetch(force: true) } label: {
                            if loading { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.clockwise") }
                        }
                        .buttonStyle(.borderless)
                        .help("Refresh model list")
                        .accessibilityLabel("Refresh model list")
                    }
                    modelList(settings)
                }
            }
            Divider()
            Button("Catty Agent Settings…") { close(); openSettings() }
                .buttonStyle(.borderless)
        }
        .padding(12)
        .frame(width: 280)
        .onAppear { fetch(force: false) }
    }

    @ViewBuilder private func modelList(_ settings: AISettingsStore) -> some View {
        let models = filtered(settings)
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if !trimmed.isEmpty, !models.contains(trimmed) {
                    row(String(localized: "Use “\(trimmed)”"), id: trimmed, selected: false)
                }
                ForEach(models, id: \.self) { id in
                    row(id, id: id, selected: id == settings.effectiveModel)
                }
                if models.isEmpty, trimmed.isEmpty {
                    Text(loading ? "Loading models…" : (error ?? String(localized: "No matching models")))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxHeight: 260)
    }

    private func row(_ title: String, id: String, selected: Bool) -> some View {
        Button {
            select(id)
        } label: {
            HStack {
                Text(verbatim: title).lineLimit(1).truncationMode(.middle)
                Spacer()
                if selected { Image(systemName: "checkmark") }
            }
            .contentShape(Rectangle())
            .padding(.vertical, 3)
        }
        .buttonStyle(.plain)
    }

    private func filtered(_ settings: AISettingsStore) -> [String] {
        guard let p = settings.activeProvider else { return [] }
        var ids = p.providerId.preset.defaultModels + fetched.map(\.id)
        if let d = p.defaultModel, !d.isEmpty { ids.insert(d, at: 0) }
        var seen = Set<String>()
        ids = ids.filter { seen.insert($0).inserted }
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? ids : ids.filter { $0.lowercased().contains(q) }
    }

    private func useQuery() {
        let q = query.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty { select(q) }
    }

    private func select(_ id: String) {
        let settings = app.aiSettings
        settings.activeModel = id == settings.activeProvider?.defaultModel ? nil : id
        if let m = fetched.first(where: { $0.id == id }), let w = m.contextWindow, var p = settings.activeProvider {
            p.modelContextWindows = (p.modelContextWindows ?? [:]).merging([id: w]) { $1 }
            settings.updateProvider(p)
        }
        close()
    }

    private func fetch(force: Bool) {
        let settings = app.aiSettings
        guard let p = settings.activeProvider, !loading else { return }
        if !force, fetchedFor == p.id { return }
        let key = settings.apiKey(for: p.id)
        if p.providerId.requiresAPIKey, (key ?? "").isEmpty { return }
        loading = true
        error = nil
        let headers = settings.customHeaders(for: p)
        let id = p.id
        Task {
            let result = await AIModelDiscovery.fetch(p, apiKey: key, customHeaders: headers)
            loading = false
            guard app.aiSettings.activeProviderId == id else { return }
            fetchedFor = id
            fetched = result.models
            error = result.error
        }
    }
}

/// Permission mode chip (stage 5, appendix F §2.15): changes the global mode.
struct PermissionModeChip: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let s = app.aiSettings
        Menu {
            Button { s.permissionMode = .auto } label: { Text("Auto — Run freely") }
            Button { s.permissionMode = .confirm } label: { Text("Confirm — Ask before writes") }
            Button { s.permissionMode = .observer } label: { Text("Observer — Read only") }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon(s.permissionMode))
                Text(label(s.permissionMode)).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2)
            }
            .font(.caption)
            .foregroundStyle(color(s.permissionMode))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Permission mode")
        .accessibilityLabel(Text(modeAccessibilityLabel(s.permissionMode)))
    }

    private func modeAccessibilityLabel(_ m: AIPermissionMode) -> String {
        switch m {
        case .auto: String(localized: "Permission mode: Auto")
        case .confirm: String(localized: "Permission mode: Confirm")
        case .observer: String(localized: "Permission mode: Observer")
        }
    }

    private func label(_ m: AIPermissionMode) -> LocalizedStringKey {
        switch m {
        case .auto: "Auto"
        case .confirm: "Confirm"
        case .observer: "Observer"
        }
    }

    private func icon(_ m: AIPermissionMode) -> String {
        switch m {
        case .auto: "bolt.fill"
        case .confirm: "checkmark.shield.fill"
        case .observer: "eye.fill"
        }
    }

    private func color(_ m: AIPermissionMode) -> Color {
        switch m {
        case .auto: .green
        case .confirm: .orange
        case .observer: .blue
        }
    }
}

/// Thinking-depth chip (appendix F §2.14). Hidden when the model has no known levels.
struct ThinkingChip: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let s = app.aiSettings
        let levels = CattyReasoning.levels(provider: s.activeProvider, model: s.effectiveModel)
        if !levels.isEmpty {
            Menu {
                Button { s.thinkingEffort = nil } label: { Text("Default") }
                ForEach(levels, id: \.self) { level in
                    Button { s.thinkingEffort = level } label: {
                        Text(verbatim: level.capitalized)
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "brain")
                    Text(thinkingLabel(levels)).lineLimit(1)
                    Image(systemName: "chevron.down").font(.caption2)
                }
                .font(.caption)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Thinking level")
            .accessibilityLabel(Text("Thinking level: \(thinkingLabel(levels))"))
        }
    }

    private func thinkingLabel(_ levels: [String]) -> String {
        let raw = app.aiSettings.thinkingEffort?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        guard !raw.isEmpty, raw != "default", let resolved = CattyReasoning.resolveLevel(raw, levels: levels) else {
            return String(localized: "Default")
        }
        return resolved.capitalized
    }
}
