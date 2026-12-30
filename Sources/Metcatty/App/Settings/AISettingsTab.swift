// Metcatty — GPL-3.0-or-later.
// "Catty Agent" settings tab (docs/ai/spec-appendix-ui.md §4.1–§4.2.6, §6.7):
// a provider list with a radio-style "active" selection, a draft-based
// provider editor sheet (test connection, model discovery) and chat options.
import MetcattyCore
import SwiftUI

struct AISettingsTab: View {
    private enum Page: Hashable { case providers, chat, security }

    @ViewState private var page: Page = .providers

    var body: some View {
        VStack(spacing: 0) {
            Picker("Catty Agent Settings", selection: $page) {
                Text("Providers").tag(Page.providers)
                Text("Chat").tag(Page.chat)
                Text("Security").tag(Page.security)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.top, 12)
            .padding(.horizontal, 20)
            switch page {
            case .providers: AIProvidersPage()
            case .chat: AIChatSettingsPage()
            case .security: AISecuritySettingsPage()
            }
        }
    }
}

// MARK: - Providers page

private struct AIProvidersPage: View {
    @Environment(AppModel.self) private var model
    @ViewState private var editing: ProviderConfig?
    @ViewState private var removing: ProviderConfig?

    var body: some View {
        let store = model.aiSettings
        Form {
            Section {
                if store.providers.isEmpty {
                    Text("No providers configured. Add a provider to get started.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 12)
                } else {
                    ForEach(store.providers) { provider in
                        row(provider, store: store)
                    }
                }
            } header: {
                HStack {
                    Text("Providers")
                    Spacer()
                    addMenu(store)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { store.refreshAllKeys() }
        .sheet(item: $editing) { config in
            AIProviderEditor(config: config, store: store)
        }
        .confirmationDialog(
            Text("Remove provider “\(removing?.name ?? "")”?"),
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing
        ) { provider in
            Button("Remove", role: .destructive) { store.removeProvider(provider.id) }
            Button("Cancel", role: .cancel) { removing = nil }
        }
    }

    private func addMenu(_ store: AISettingsStore) -> some View {
        Menu {
            ForEach(AIProviderId.allCases.filter { $0 != .custom }) { preset in
                Button { editing = store.addProvider(preset) } label: { Text(verbatim: preset.preset.name) }
            }
            Divider()
            Button("Add Custom Provider") { editing = store.addProvider(.custom) }
        } label: {
            Label("Add Provider", systemImage: "plus")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private func row(_ provider: ProviderConfig, store: AISettingsStore) -> some View {
        let isActive = store.activeProviderId == provider.id
        return HStack(spacing: 10) {
            Button { store.activate(provider.id) } label: {
                Image(systemName: isActive ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                    .imageScale(.large)
            }
            .buttonStyle(.borderless)
            .help("Use This Provider")
            .accessibilityLabel(Text("Use This Provider"))
            .accessibilityValue(isActive ? Text("Active") : Text(verbatim: ""))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: provider.name).fontWeight(isActive ? .semibold : .regular)
                    if isActive {
                        Text("Active")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                            .foregroundStyle(Color.accentColor)
                    }
                }
                statusLine(provider, hasKey: store.hasKey[provider.id] == true)
            }

            Spacer()

            Button { editing = provider } label: { Image(systemName: "pencil") }
                .buttonStyle(.borderless)
                .help("Configure")
                .accessibilityLabel(Text("Configure"))
            Button { removing = provider } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .help("Remove")
                .accessibilityLabel(Text("Remove"))
        }
        .padding(.vertical, 2)
    }

    /// "API key configured | gpt-5" — the key part is omitted for keyless presets without a key.
    private func statusLine(_ provider: ProviderConfig, hasKey: Bool) -> some View {
        let model = (provider.defaultModel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let showKeyState = hasKey || provider.providerId.requiresAPIKey
        return HStack(spacing: 0) {
            if hasKey {
                Text("API key configured").foregroundStyle(.green)
            } else if provider.providerId.requiresAPIKey {
                Text("No API key").foregroundStyle(.secondary)
            }
            if showKeyState { Text(verbatim: " | ").foregroundStyle(.secondary) }
            if model.isEmpty {
                Text("No model").foregroundStyle(.secondary)
            } else {
                Text(verbatim: model).foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .lineLimit(1)
    }
}

// MARK: - Provider editor

/// Edits a DRAFT copy of a provider; nothing is written until "Save".
private struct AIProviderEditor: View {
    @Environment(\.dismiss) private var dismiss
    let store: AISettingsStore

    @ViewState private var draft: ProviderConfig
    @ViewState private var apiKeyDraft = ""
    @ViewState private var keyLoaded = false
    @ViewState private var showKey = false
    @ViewState private var keyError: String?
    @ViewState private var contextWindowText: String
    @ViewState private var maxTokensText: String
    @ViewState private var showAdvanced = false

    // Transient results, invalidated when connection parameters change.
    @ViewState private var generation = 0
    @ViewState private var fetchedModels: [DiscoveredModel] = []
    @ViewState private var modelsError: String?
    @ViewState private var loadingModels = false
    @ViewState private var probing = false
    @ViewState private var probeText: String?
    @ViewState private var probeHealth: AIConnectionProbe.Health?

    private static let maxSuggestions = 100

    init(config: ProviderConfig, store: AISettingsStore) {
        self.store = store
        _draft = State(initialValue: config)
        _contextWindowText = State(initialValue: config.contextWindow.map(String.init) ?? "")
        _maxTokensText = State(initialValue: config.advancedParams?.maxTokens.map(String.init) ?? "")
    }

    private var preset: ProviderPreset { draft.providerId.preset }

    /// Parameters whose change makes probe results and fetched models stale.
    private struct ConnectionKey: Equatable {
        var baseURL: String?
        var apiKey: String
        var style: ProviderStyle?
        var openaiApi: OpenAIApiFormat?
        var skipTLS: Bool?
    }

    private var connectionKey: ConnectionKey {
        ConnectionKey(baseURL: draft.baseURL, apiKey: apiKeyDraft, style: draft.style,
                      openaiApi: draft.openaiApi, skipTLS: draft.skipTLSVerify)
    }

    private var trimmedKey: String { apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                generalSection
                keySection
                endpointSection
                optionsSection
                advancedSection
                Section {
                    Text("Requests go to \(AIProviderResolver.previewURL(draft, model: draft.defaultModel ?? ""))")
                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            .formStyle(.grouped)
            Divider()
            footer
        }
        .screenFittingFrame(width: 560, height: 600)
        .onAppear(perform: loadKey)
        .onChange(of: connectionKey) { invalidate() }
    }

    // MARK: Sections

    private var generalSection: some View {
        Section {
            TextField("Display Name", text: $draft.name, prompt: Text(verbatim: preset.name))
            if !preset.fixedProtocol {
                Picker("Protocol style", selection: Binding(
                    get: { draft.resolvedStyle() },
                    set: { draft.style = $0 }
                )) {
                    Text("OpenAI-compatible").tag(ProviderStyle.openai)
                    Text("Anthropic-compatible").tag(ProviderStyle.anthropic)
                    Text("Google-compatible").tag(ProviderStyle.google)
                }
                if draft.resolvedStyle() == .openai {
                    Picker("OpenAI API format", selection: Binding(
                        get: { draft.resolvedOpenAIApi() },
                        set: { draft.openaiApi = $0 == .responses ? .responses : nil }
                    )) {
                        Text("Chat Completions").tag(OpenAIApiFormat.chat)
                        Text("Responses").tag(OpenAIApiFormat.responses)
                    }
                }
            }
        }
    }

    private var keySection: some View {
        Section {
            HStack {
                if showKey {
                    TextField("API Key", text: $apiKeyDraft, prompt: Text("Enter API key"))
                } else {
                    SecureField("API Key", text: $apiKeyDraft, prompt: Text("Enter API key"))
                }
                Button { showKey.toggle() } label: { Image(systemName: showKey ? "eye.slash" : "eye") }
                    .buttonStyle(.borderless)
                    .help(showKey ? Text("Hide API Key") : Text("Show API Key"))
                    .accessibilityLabel(showKey ? Text("Hide API Key") : Text("Show API Key"))
            }
            .disabled(!keyLoaded)
            if draft.providerId == .ollama {
                Text("Local Ollama: http://localhost:11434/v1 (no API key). Ollama Cloud: https://ollama.com/v1 plus your cloud API key.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if store.hasKey[draft.id] == true {
                HStack {
                    Spacer()
                    Button("Delete API Key", role: .destructive) { deleteKey() }
                }
            }
            if let keyError {
                Text(verbatim: keyError).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
        }
    }

    private var endpointSection: some View {
        Section {
            if preset.fixedProtocol {
                LabeledContent("Base URL") {
                    Text(verbatim: draft.baseURL ?? preset.defaultBaseURL)
                        .foregroundStyle(.secondary).textSelection(.enabled)
                }
                Text("Fixed by the provider. Metcatty chooses the endpoint path for each model automatically.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                TextField("Base URL", text: Binding(
                    get: { draft.baseURL ?? "" },
                    set: { draft.baseURL = $0 }
                ), prompt: Text(verbatim: preset.defaultBaseURL.isEmpty ? "https://example.com/v1" : preset.defaultBaseURL))
                if draft.resolvedStyle() == .anthropic {
                    Text("Anthropic-compatible: host with or without /v1 (for example https://gateway.example or https://gateway.example/v1). Detection and chat both use /v1/models and /v1/messages.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            modelRow
            if let modelsError {
                Text(verbatim: modelsError).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
            TextField("Context window", text: $contextWindowText, prompt: contextWindowPrompt)
            if contextWindowInvalid {
                Text("Enter a positive whole number, or leave it blank.").font(.caption).foregroundStyle(.red)
            } else {
                Text("Leave blank to use the model list value when available, otherwise Metcatty uses a safe default.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var modelRow: some View {
        let suggestions = modelSuggestions
        return HStack {
            TextField("Default Model", text: Binding(
                get: { draft.defaultModel ?? "" },
                set: { draft.defaultModel = $0 }
            ), prompt: Text("e.g. gpt-4o, claude-sonnet-4-20250514"))
            Menu {
                if loadingModels {
                    Text("Loading models…")
                } else if suggestions.all.isEmpty {
                    Button("Click to load models") { fetchModels() }
                } else {
                    ForEach(suggestions.shown) { m in
                        Button { selectModel(m) } label: {
                            Text(verbatim: m.name == m.id ? m.id : "\(m.name) (\(m.id))")
                        }
                    }
                    if suggestions.all.count > suggestions.shown.count {
                        Divider()
                        Text("Showing first 100 of \(suggestions.all.count) models.")
                    }
                }
            } label: {
                Image(systemName: "list.bullet")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Choose a model")
            .accessibilityLabel(Text("Choose a model"))
            Button { fetchModels() } label: {
                if loadingModels {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .buttonStyle(.borderless)
            .disabled(loadingModels)
            .help("Refresh models")
            .accessibilityLabel(Text("Refresh models"))
        }
    }

    private var optionsSection: some View {
        Section {
            Toggle("Skip TLS certificate verification (for self-signed certs)", isOn: Binding(
                get: { draft.skipTLSVerify ?? false },
                set: { draft.skipTLSVerify = $0 ? true : nil }
            ))
            Toggle("The model supports tool calling", isOn: Binding(
                get: { draft.toolsEnabled != false },
                set: { draft.toolsEnabled = $0 ? nil : false }
            ))
        }
    }

    private var advancedSection: some View {
        Section {
            DisclosureGroup("Advanced Parameters", isExpanded: $showAdvanced) {
                Text("Leave blank to use provider defaults.").font(.caption).foregroundStyle(.secondary)
                TextField("Max output tokens", text: $maxTokensText, prompt: Text("e.g. 4096"))
                if maxTokensInvalid {
                    Text("Enter a positive whole number, or leave it blank.").font(.caption).foregroundStyle(.red)
                }
                Picker("Reasoning effort", selection: Binding(
                    get: { draft.advancedParams?.reasoningEffort ?? "" },
                    set: { effort in
                        var p = draft.advancedParams ?? ProviderAdvancedParams()
                        p.reasoningEffort = effort.isEmpty ? nil : effort
                        draft.advancedParams = p.isEmpty ? nil : p
                    }
                )) {
                    Text("Provider default").tag("")
                    ForEach(ProviderAdvancedParams.reasoningEffortOptions, id: \.self) { Text(verbatim: $0).tag($0) }
                }
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if probing || probeText != nil {
                HStack(spacing: 6) {
                    if probing {
                        ProgressView().controlSize(.small)
                        Text("Testing…").font(.caption).foregroundStyle(.secondary)
                    } else if let probeText {
                        Text(verbatim: probeText)
                            .font(.caption)
                            .foregroundStyle(probeColor)
                            .textSelection(.enabled)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            HStack {
                Button("Test Connection") { testConnection() }.disabled(probing)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(contextWindowInvalid || maxTokensInvalid || !keyLoaded)
            }
        }
        .padding(12)
    }

    // MARK: Derived values

    private var probeColor: Color {
        switch probeHealth {
        case .ok?: .green
        case .warn?: .orange
        default: .red
        }
    }

    private var contextWindowPrompt: Text {
        let model = (draft.defaultModel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let w = draft.modelContextWindows?[model], w > 0 { return Text(verbatim: String(w)) }
        return Text("e.g. 128000")
    }

    /// nil = blank, .some(nil) = invalid, .some(n) = valid positive integer.
    private static func parsePositive(_ text: String) -> Int?? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return nil }
        guard let n = Int(t), n > 0 else { return .some(nil) }
        return .some(n)
    }

    private var contextWindowInvalid: Bool {
        if case .some(nil) = Self.parsePositive(contextWindowText) { return true }
        return false
    }

    private var maxTokensInvalid: Bool {
        if case .some(nil) = Self.parsePositive(maxTokensText) { return true }
        return false
    }

    /// Preset defaults ∪ fetched models, deduplicated by id, sorted by name; first 100 shown.
    private var modelSuggestions: (all: [DiscoveredModel], shown: [DiscoveredModel]) {
        var byId: [String: DiscoveredModel] = [:]
        for id in preset.defaultModels where !id.isEmpty { byId[id] = DiscoveredModel(id: id) }
        for m in fetchedModels where !m.id.isEmpty {
            // Prefer the fetched entry (it may carry a name and context window).
            if let existing = byId[m.id], existing.contextWindow != nil, m.contextWindow == nil { continue }
            byId[m.id] = m
        }
        let all = byId.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return (all, Array(all.prefix(Self.maxSuggestions)))
    }

    // MARK: Actions

    /// Reads the stored key once when the sheet appears (the Keychain is not read in body).
    private func loadKey() {
        guard !keyLoaded else { return }
        apiKeyDraft = store.apiKey(for: draft.id) ?? ""
        keyLoaded = true
    }

    /// Drops probe results and fetched models; in-flight requests are ignored afterwards.
    private func invalidate() {
        generation &+= 1
        fetchedModels = []
        modelsError = nil
        loadingModels = false
        probing = false
        probeText = nil
        probeHealth = nil
    }

    private func selectModel(_ m: DiscoveredModel) {
        draft.defaultModel = m.id
        if let w = m.contextWindow, w > 0 {
            var windows = draft.modelContextWindows ?? [:]
            windows[m.id] = w
            draft.modelContextWindows = windows
        }
    }

    private func fetchModels() {
        let token = generation
        let config = draft
        let key = trimmedKey.isEmpty ? nil : trimmedKey
        let headers = store.customHeaders(for: draft)
        loadingModels = true
        modelsError = nil
        Task {
            let result = await AIModelDiscovery.fetch(config, apiKey: key, customHeaders: headers)
            guard token == generation else { return }
            loadingModels = false
            fetchedModels = result.models
            modelsError = result.error
        }
    }

    private func testConnection() {
        probeText = nil
        probeHealth = nil
        if AIModelDiscovery.baseURL(draft).isEmpty {
            probeHealth = .error
            probeText = String(localized: "Enter a Base URL first")
            return
        }
        if draft.providerId.requiresAPIKey, trimmedKey.isEmpty {
            probeHealth = .error
            probeText = String(localized: "Enter an API key first")
            return
        }
        let token = generation
        let config = draft
        let key = trimmedKey.isEmpty ? nil : trimmedKey
        let headers = store.customHeaders(for: draft)
        probing = true
        Task {
            let health: AIConnectionProbe.Health
            let text: String
            do {
                let result = try await AIConnectionProbe.run(config, apiKey: key, customHeaders: headers)
                health = result.health
                text = result.message
            } catch {
                health = .error
                text = error.localizedDescription
            }
            guard token == generation else { return }
            probeHealth = health
            probeText = text
            probing = false
        }
    }

    private func deleteKey() {
        do {
            try store.deleteKey(for: draft.id)
            apiKeyDraft = ""
            keyError = nil
        } catch {
            keyError = error.localizedDescription
        }
    }

    private func save() {
        var config = draft
        let name = config.name.trimmingCharacters(in: .whitespacesAndNewlines)
        config.name = name.isEmpty ? preset.name : name
        let base = (config.baseURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        config.baseURL = base.isEmpty ? nil : base
        let modelId = (config.defaultModel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        config.defaultModel = modelId.isEmpty ? nil : modelId
        config.contextWindow = Self.parsePositive(contextWindowText) ?? nil
        var params = config.advancedParams ?? ProviderAdvancedParams()
        params.maxTokens = Self.parsePositive(maxTokensText) ?? nil
        params = params.clamped()
        config.advancedParams = params.isEmpty ? nil : params
        do {
            // Empty key = delete (Netcatty semantics).
            try store.saveKey(apiKeyDraft, for: config.id)
        } catch {
            keyError = error.localizedDescription
            return
        }
        store.updateProvider(config)
        dismiss()
    }
}

// MARK: - Chat page

private struct AIChatSettingsPage: View {
    @Environment(AppModel.self) private var model
    @ViewState private var editor: AIQuickMessage?

    var body: some View {
        @Bindable var s = model.aiSettings
        Form {
            Section {
                Toggle("Generate chat titles with the model", isOn: $s.autoLLMTitle)
                Text("After the first reply, the current model writes a short title. A title from the first message is used until then.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Stepper("Messages kept per chat: \(s.sessionMessageCap)", value: $s.sessionMessageCap, in: 50...2000, step: 50)
                Text("Older messages are removed from saved chats beyond this limit.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                let sorted = s.quickMessages.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                if sorted.isEmpty {
                    Text("No quick messages yet. Add one to insert saved text with /slug in the chat composer.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(sorted) { item in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 6) {
                                    Text(verbatim: item.name).font(.callout)
                                    Text(verbatim: "/" + item.slug).font(.caption.monospaced()).foregroundStyle(.secondary)
                                }
                                Text(verbatim: item.description ?? item.content.components(separatedBy: .newlines).prefix(2).joined(separator: " "))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            Spacer()
                            Button { editor = item } label: { Image(systemName: "pencil") }
                                .buttonStyle(.borderless)
                                .help("Edit quick message")
                                .accessibilityLabel("Edit quick message")
                            Button { s.quickMessages.removeAll { $0.id == item.id } } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless)
                                .help("Delete quick message")
                                .accessibilityLabel("Delete quick message")
                        }
                    }
                }
                Button("Add Quick Message") {
                    editor = AIQuickMessage(id: "", name: "", slug: "", content: "", description: nil)
                }
                .controlSize(.small)
            } header: {
                Text("Quick Messages")
            }
        }
        .formStyle(.grouped)
        .sheet(item: $editor) { item in
            AIQuickMessageEditor(message: item, all: s.quickMessages) { saved in
                if let idx = s.quickMessages.firstIndex(where: { $0.id == item.id && !item.id.isEmpty }) {
                    s.quickMessages[idx] = saved
                } else {
                    s.quickMessages.append(saved)
                }
            }
        }
    }
}

private struct AIQuickMessageEditor: View {
    @Environment(\.dismiss) private var dismiss
    let message: AIQuickMessage
    let all: [AIQuickMessage]
    let onSave: (AIQuickMessage) -> Void
    @ViewState private var name: String
    @ViewState private var slug: String
    @ViewState private var slugTouched: Bool
    @ViewState private var summary: String
    @ViewState private var content: String
    @ViewState private var error: String?

    init(message: AIQuickMessage, all: [AIQuickMessage], onSave: @escaping (AIQuickMessage) -> Void) {
        self.message = message
        self.all = all
        self.onSave = onSave
        _name = State(initialValue: message.name)
        _slug = State(initialValue: message.slug)
        _slugTouched = State(initialValue: !message.slug.isEmpty)
        _summary = State(initialValue: message.description ?? "")
        _content = State(initialValue: message.content)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(message.id.isEmpty ? "Add Quick Message" : "Edit Quick Message").font(.headline)
            TextField("Name", text: $name)
                .textFieldStyle(.roundedBorder)
                .onChange(of: name) { _, new in
                    // Regenerate the slug while the name is edited (first
                    // character onward), unless the user edited the slug.
                    if !slugTouched { slug = AIQuickMessages.normalizeSlug(new) }
                }
            HStack {
                Text("/").foregroundStyle(.secondary)
                TextField("command", text: $slug)
                    .textFieldStyle(.roundedBorder)
                    .font(.callout.monospaced())
                    .onChange(of: slug) { _, new in
                        // A slug regenerated from the name does not count as a
                        // manual edit (otherwise only the first character would
                        // ever update the slug).
                        if new != AIQuickMessages.normalizeSlug(name) { slugTouched = true }
                    }
            }
            TextField("Description (optional)", text: $summary).textFieldStyle(.roundedBorder)
            Text("Content").font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $content)
                .font(.callout.monospaced())
                .frame(minHeight: 110)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.separator))
            if let error {
                Text(verbatim: error).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 480, height: 360)
    }

    private func save() {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { error = String(localized: "Enter a name."); return }
        let s = AIQuickMessages.normalizeSlug(slug)
        if AIQuickMessages.reservedSlugs.contains(s) {
            error = String(localized: "That command name is reserved for a system command.")
            return
        }
        guard AIQuickMessages.isValidSlug(s) else { error = String(localized: "The command must use lowercase letters, digits and single dashes."); return }
        let c = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty else { error = String(localized: "Enter the text to insert."); return }
        if all.contains(where: { $0.slug == s && $0.id != message.id }) {
            error = String(localized: "Another quick message already uses /\(s).")
            return
        }
        if message.id.isEmpty && all.count >= AIQuickMessages.maxItems {
            error = String(localized: "You can keep at most 200 quick messages.")
            return
        }
        let desc = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        var saved = message
        saved.name = String(n.prefix(AIQuickMessages.maxName))
        saved.slug = s
        saved.content = String(c.prefix(AIQuickMessages.maxContent))
        saved.description = desc.isEmpty ? nil : String(desc.prefix(AIQuickMessages.maxDescription))
        onSave(saved)
        dismiss()
    }
}

// MARK: - Security page

private struct AISecuritySettingsPage: View {
    @Environment(AppModel.self) private var model
    @ViewState private var addingRule = false
    @ViewState private var addingGrant = false

    var body: some View {
        @Bindable var s = model.aiSettings
        Form {
            Section {
                Picker("Permission mode", selection: $s.permissionMode) {
                    Text("Observer - Read only, no actions").tag(AIPermissionMode.observer)
                    Text("Confirm - Ask before actions").tag(AIPermissionMode.confirm)
                    Text("Auto - Execute freely").tag(AIPermissionMode.auto)
                }
                Text("Controls how the AI interacts with your terminal sessions. Observer mode blocks write operations. Confirm mode asks before running write operations; you can remember matching approvals below. Auto mode executes everything except commands that match the blocklist.")
                    .font(.caption).foregroundStyle(.secondary)
            } header: {
                Text("Permission Mode")
            }

            Section {
                Stepper("Maximum tool iterations: \(s.maxIterations)", value: $s.maxIterations, in: 1...1000)
                Stepper("Tool output limit: \(s.toolOutputMaxChars) characters", value: $s.toolOutputMaxChars, in: 2_000...200_000, step: 1_000)
                TextField("Command timeout (seconds)", value: $s.commandTimeout, format: .number)
                TextField("Model response idle timeout (seconds)", value: $s.responseIdleTimeout, format: .number)
                Text("Approval requests time out after 5 minutes without interaction, or 15 minutes in total. They are rejected, never approved automatically.")
                    .font(.caption).foregroundStyle(.secondary)
            } header: {
                Text("Limits")
            }

            Section {
                ForEach(CommandBlocklist.confirm) { rule in
                    Toggle(isOn: Binding(
                        get: { !s.disabledBlockBuiltIns.contains(rule.id) },
                        set: { on in
                            if on { s.disabledBlockBuiltIns.remove(rule.id) } else { s.disabledBlockBuiltIns.insert(rule.id) }
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: rule.id).font(.callout)
                            Text(verbatim: rule.summary).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Text("Commands matching these rules always need a click approval, even in Auto mode, and can never be “always allowed”. Built-in hard-deny rules (fork bombs, disk formatting, deleting / or ~, …) are always refused and cannot be changed.")
                    .font(.caption).foregroundStyle(.secondary)
            } header: {
                HStack {
                    Text("Command Blocklist")
                    Spacer()
                    Button("Add Rule") { addingRule = true }.controlSize(.small)
                }
            }

            if !s.userBlockRules.isEmpty {
                Section {
                    ForEach(s.userBlockRules) { rule in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(verbatim: rule.pattern).font(.caption.monospaced())
                                Text(verbatim: "\(rule.tier == .hardDeny ? String(localized: "Deny") : String(localized: "Confirm")) · \(rule.summary)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button { s.userBlockRules.removeAll { $0.id == rule.id } } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless)
                                .help("Remove Rule")
                                .accessibilityLabel("Remove Rule")
                        }
                    }
                } header: {
                    Text("Custom Rules")
                }
            }

            Section {
                if s.permissionGrants.isEmpty {
                    Text("No saved rules yet. Approve a tool with “Always allow”, or add one manually.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(s.permissionGrants) { grant in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(verbatim: grant.capabilityId).font(.callout)
                                Text(verbatim: grantSummary(grant)).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button { s.permissionGrants.removeAll { $0.id == grant.id } } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless)
                                .help("Remove Rule")
                                .accessibilityLabel("Remove Rule")
                        }
                    }
                }
                Button("Add Rule") { addingGrant = true }.controlSize(.small)
            } header: {
                Text("Permission Memory")
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $addingRule) { AIAddBlockRuleSheet(store: model.aiSettings) }
        .sheet(isPresented: $addingGrant) { AIAddGrantSheet(store: model.aiSettings, hosts: model.vault.hosts) }
    }

    private func grantSummary(_ grant: PermissionGrant) -> String {
        var parts: [String] = []
        parts.append(grant.commandPattern ?? String(localized: "any command"))
        if let host = grant.hostId {
            let name = model.vault.host(id: host)?.displayName ?? host
            parts.append(String(localized: "this host: \(name)"))
        } else {
            parts.append(String(localized: "all hosts"))
        }
        if let note = grant.note, !note.isEmpty { parts.append(note) }
        return parts.joined(separator: " · ")
    }
}

private struct AIAddBlockRuleSheet: View {
    @Environment(\.dismiss) private var dismiss
    let store: AISettingsStore
    @ViewState private var pattern = ""
    @ViewState private var summary = ""
    @ViewState private var tier: BlockTier = .confirm

    private var valid: Bool { CommandBlocklist.isUsablePattern(pattern) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Blocklist Rule").font(.headline)
            Picker("Action", selection: $tier) {
                Text("Always deny").tag(BlockTier.hardDeny)
                Text("Always ask for approval").tag(BlockTier.confirm)
            }
            TextField("Regular expression", text: $pattern, prompt: Text(verbatim: #"\bterraform\s+destroy\b"#))
                .textFieldStyle(.roundedBorder)
                .font(.callout.monospaced())
            TextField("Description (shown on the approval card)", text: $summary)
                .textFieldStyle(.roundedBorder)
            Text("Uses NSRegularExpression, case-insensitive. A rule must not match an empty string.")
                .font(.caption).foregroundStyle(.secondary)
            if !pattern.trimmingCharacters(in: .whitespaces).isEmpty && !valid {
                Text("Invalid regular expression (or it matches every command).")
                    .font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add") { add() }.keyboardShortcut(.defaultAction).disabled(!valid)
            }
        }
        .padding(16)
        .frame(width: 440)
    }

    private func add() {
        let trimmedPattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let rule = BlockRule(id: "U.\(UUID().uuidString.prefix(8).lowercased())", pattern: trimmedPattern,
                             tier: tier, summary: trimmedSummary.isEmpty ? trimmedPattern : trimmedSummary,
                             builtIn: false)
        store.userBlockRules.append(rule)
        dismiss()
    }
}

private struct AIAddGrantSheet: View {
    @Environment(\.dismiss) private var dismiss
    let store: AISettingsStore
    let hosts: [Host]
    @ViewState private var capability = "terminal.execute"
    @ViewState private var commandPattern = ""
    @ViewState private var hostId = ""
    @ViewState private var note = ""

    /// Capabilities whose tool always runs a shell command: a rule without a
    /// command pattern could never match, so require one.
    private var needsCommandPattern: Bool {
        ["terminal.execute", "terminal.start", "vault.snippets.run"].contains(capability)
    }
    private var canAdd: Bool {
        !needsCommandPattern || !commandPattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static let capabilities = [
        "terminal.execute", "terminal.start", "terminal.stop", "terminal.poll",
        "sftp.write", "sftp.mkdir", "sftp.delete", "sftp.rename", "sftp.chmod",
        "sftp.download", "sftp.upload", "vault.snippets.run",
        "portforward.start", "portforward.stop", "session.reconnect", "session.close",
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Permission Rule").font(.headline)
            Picker("Capability", selection: $capability) {
                ForEach(Self.capabilities, id: \.self) { Text(verbatim: $0).tag($0) }
            }
            TextField("Command pattern (optional, e.g. systemctl status *)", text: $commandPattern)
                .textFieldStyle(.roundedBorder)
                .font(.callout.monospaced())
            Picker("Applies to", selection: $hostId) {
                Text("All hosts").tag("")
                ForEach(hosts) { h in Text(verbatim: h.displayName).tag(h.id) }
            }
            TextField("Note (optional)", text: $note).textFieldStyle(.roundedBorder)
            Text("A command rule only allows commands in which every grantable segment matches the pattern. Commands containing command substitution are never covered.")
                .font(.caption).foregroundStyle(.secondary)
            if !canAdd {
                Text("Enter a command pattern: this capability always runs a command, and a rule without a pattern would never match.")
                    .font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add") { add() }.keyboardShortcut(.defaultAction).disabled(!canAdd)
            }
        }
        .padding(16)
        .frame(width: 460)
    }

    private func add() {
        let pattern = commandPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        let now = Date()
        let grant = PermissionGrant(
            id: "grant_\(Int(now.timeIntervalSince1970 * 1000))_\(String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(6)).lowercased())",
            capabilityId: capability,
            hostId: hostId.isEmpty ? nil : hostId,
            commandPattern: pattern.isEmpty ? nil : pattern,
            createdAt: now.timeIntervalSince1970 * 1000,
            note: note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : note)
        store.permissionGrants.append(grant)
        dismiss()
    }
}
