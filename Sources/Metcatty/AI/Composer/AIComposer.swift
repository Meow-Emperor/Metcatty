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

    private var running: Bool { session?.isRunning ?? false }
    private var canSend: Bool { !running && !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        @Bindable var draft = draft
        VStack(alignment: .leading, spacing: 6) {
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
                                 onSubmit: submit, onEscape: escape)
                    .frame(height: height)
            }
            HStack(spacing: 8) {
                ModelPickerChip()
                Spacer(minLength: 4)
                sendButton
            }
        }
        .padding(8)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
        .padding(8)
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

    private func submit() {
        guard canSend else { return }
        if app.ai.send(draft.text, scope: scope) { draft.text = "" }
    }

    private func escape() {
        if running { stop() }
    }

    private func stop() {
        guard let session else { return }
        Task { await app.ai.stop(session) }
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
