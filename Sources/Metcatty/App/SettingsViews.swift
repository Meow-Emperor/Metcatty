// Metcatty — GPL-3.0-or-later.
// Settings window: general, appearance (themes, fonts, cursor, opacity),
// terminal behaviour (keyword highlighting, paste, copy-on-select),
// connection defaults, Catty Agent and security.
import MetcattyCore
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettingsTab().tabItem { Label("General", systemImage: "gearshape") }
            AppearanceSettingsTab().tabItem { Label("Appearance", systemImage: "paintpalette") }
            TerminalSettingsTab().tabItem { Label("Terminal", systemImage: "terminal") }
            ConnectionSettingsTab().tabItem { Label("Connection", systemImage: "network") }
            AISettingsTab().tabItem { Label("Catty Agent", systemImage: "sparkles") }
            SecuritySettingsTab().tabItem { Label("Security", systemImage: "lock") }
        }
        .frame(width: 620, height: 520)
    }
}

private struct GeneralSettingsTab: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var s = model.settings
        Form {
            Picker("Language", selection: $s.language) {
                ForEach(AppSettings.languages, id: \.id) { lang in
                    Text(verbatim: lang.name).tag(lang.id)
                }
            }
            if s.languageChangedSinceLaunch {
                HStack {
                    Text("Some texts update after restarting Metcatty.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Restart Now") { s.relaunch() }
                }
            }
            Toggle("Reopen previous sessions at launch", isOn: $s.restoreSessions)
                .onChange(of: s.restoreSessions) { model.saveSessionLayout() }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Appearance

private struct AppearanceSettingsTab: View {
    @Environment(AppModel.self) private var model
    @ViewState private var editing: TerminalTheme?

    var body: some View {
        @Bindable var s = model.settings
        Form {
            Section("Theme") {
                Picker("Terminal Theme", selection: $s.themeId) {
                    if !s.customThemes.isEmpty {
                        Section("Custom") {
                            ForEach(s.customThemes) { t in Text(t.name).tag(t.id) }
                        }
                    }
                    Section("Built-in") {
                        ForEach(TerminalTheme.builtin) { t in Text(t.name).tag(t.id) }
                    }
                }
                ThemePreview(theme: TerminalTheme.byId(s.themeId), fontName: s.fontName)
                HStack {
                    Button("Duplicate & Edit…") { editing = TerminalTheme.byId(s.themeId).duplicated() }
                    if TerminalTheme.byId(s.themeId).isCustom {
                        Button("Edit…") { editing = TerminalTheme.byId(s.themeId) }
                        Button("Delete", role: .destructive) { s.deleteCustomTheme(id: s.themeId) }
                    }
                }
            }
            Section("Font") {
                Picker("Font", selection: $s.fontName) {
                    ForEach(AppSettings.monospacedFonts, id: \.self) { Text($0).tag($0) }
                }
                Stepper("Font Size: \(Int(s.fontSize))", value: $s.fontSize, in: 8...32)
            }
            Section("Cursor") {
                Picker("Cursor Style", selection: $s.cursorShape) {
                    ForEach(CursorShape.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                Toggle("Blinking cursor", isOn: $s.cursorBlink)
            }
            Section("Window") {
                HStack {
                    Text("Window Opacity")
                    Slider(value: $s.windowOpacity, in: 0.3...1)
                    Text(verbatim: "\(Int(s.windowOpacity * 100))%").monospacedDigit().frame(width: 44, alignment: .trailing)
                }
            }
            Text("Appearance changes apply to open terminals immediately. Hosts can override the theme and font in their settings.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .sheet(item: $editing) { theme in
            ThemeEditor(theme: theme) { saved in
                model.settings.upsertCustomTheme(saved)
                model.settings.themeId = saved.id
            }
        }
    }
}

struct ThemePreview: View {
    let theme: TerminalTheme
    var fontName = "SF Mono"

    var body: some View {
        let font = Font.custom(fontName, size: 12)
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 0) {
                Text(verbatim: "user@host").foregroundStyle(c(6))
                Text(verbatim: ":").foregroundStyle(c(1))
                Text(verbatim: "~/app").foregroundStyle(c(8))
                Text(verbatim: "$ ls --color").foregroundStyle(c(1))
            }
            HStack(spacing: 8) {
                Text(verbatim: "README.md").foregroundStyle(c(1))
                Text(verbatim: "src/").foregroundStyle(c(8))
                Text(verbatim: "run.sh").foregroundStyle(c(6))
                Text(verbatim: "error").foregroundStyle(c(5))
                Text(verbatim: "warn").foregroundStyle(c(7))
                Text(verbatim: "selected").foregroundStyle(c(1)).background(c(3))
                Rectangle().fill(c(2)).frame(width: 7, height: 14)
            }
            HStack(spacing: 3) {
                ForEach(4..<20, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 2).fill(c(i)).frame(width: 18, height: 10)
                }
            }
        }
        .font(font)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(c(0), in: RoundedRectangle(cornerRadius: 6))
    }

    private func c(_ i: Int) -> Color { Color(nsColor: NSColor(hexString: theme.hex[i])) }
}

private struct ThemeEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ViewState var theme: TerminalTheme
    let onSave: (TerminalTheme) -> Void

    init(theme: TerminalTheme, onSave: @escaping (TerminalTheme) -> Void) {
        _theme = State(initialValue: theme)
        self.onSave = onSave
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                TextField("Name", text: $theme.name)
                Toggle("Dark theme", isOn: $theme.isDark)
                ThemePreview(theme: theme)
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 6) {
                    ForEach(0..<TerminalTheme.slotNames.count, id: \.self) { i in
                        ColorPicker(LocalizedStringKey(TerminalTheme.slotNames[i]), selection: binding(i), supportsOpacity: false)
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    onSave(theme)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(theme.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(12)
        }
        .frame(width: 520, height: 600)
    }

    private func binding(_ i: Int) -> Binding<Color> {
        Binding(
            get: { Color(nsColor: NSColor(hexString: theme.hex[i])) },
            set: { theme.hex[i] = NSColor($0).hexString }
        )
    }
}

// MARK: - Terminal

private struct TerminalSettingsTab: View {
    @Environment(AppModel.self) private var model
    @ViewState private var editingRule: KeywordHighlightRule?

    var body: some View {
        @Bindable var s = model.settings
        Form {
            Section("Behaviour") {
                Toggle("Use Option as Meta key", isOn: $s.optionAsMeta)
                Toggle("Copy text on selection", isOn: $s.copyOnSelect)
                Toggle("Confirm before pasting multiple lines", isOn: $s.confirmMultilinePaste)
                Toggle("Show compose bar in new tabs", isOn: $s.showComposeBar)
                Picker("Scrollback", selection: $s.scrollback) {
                    ForEach([1_000, 5_000, 10_000, 50_000, 100_000], id: \.self) { Text(verbatim: "\($0.formatted()) lines").tag($0) }
                }
            }
            Section {
                Toggle("Highlight keywords in terminal output", isOn: $s.keywordHighlightEnabled)
                ForEach($s.keywordRules) { $rule in
                    HStack {
                        Toggle("", isOn: $rule.enabled).labelsHidden()
                        ColorPicker("", selection: Binding(
                            get: { Color(nsColor: NSColor(hexString: rule.color)) },
                            set: { rule.color = NSColor($0).hexString }
                        ), supportsOpacity: false).labelsHidden()
                        VStack(alignment: .leading, spacing: 1) {
                            Text(LocalizedStringKey(rule.label)).foregroundStyle(Color(nsColor: NSColor(hexString: rule.color)))
                            Text(rule.patterns.joined(separator: "  ")).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Button("Edit…") { editingRule = rule }.controlSize(.small)
                        if !KeywordHighlightRule.defaults.contains(where: { $0.id == rule.id }) {
                            Button(role: .destructive) { s.keywordRules.removeAll { $0.id == rule.id } } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                        }
                    }
                    .disabled(!s.keywordHighlightEnabled)
                }
                HStack {
                    Button("Add Rule…") { editingRule = KeywordHighlightRule(label: "", patterns: [], color: "#22D3EE") }
                    Spacer()
                    Button("Reset to Defaults") { s.keywordRules = KeywordHighlightRule.defaults }
                }
                .disabled(!s.keywordHighlightEnabled)
            } header: {
                Text("Keyword Highlighting")
            } footer: {
                Text("Patterns are case-insensitive regular expressions. Text already colored by programs and full-screen apps (vim, htop…) is left untouched.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Save Folder")
                        Text(verbatim: savedLogDirectoryPath)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Button("Browse…") { chooseSessionLogDirectory() }
                    Button("Open Folder") { openSessionLogFolder() }
                }
                Picker("Log Format", selection: $s.sessionLogFormat) {
                    ForEach(SessionLogFormat.allCases, id: \.self) { format in
                        Text(format.settingTitle).tag(format)
                    }
                }
                Toggle("Add timestamps", isOn: $s.sessionLogTimestamps)
                    .disabled(s.sessionLogFormat == .raw)
                HStack {
                    Spacer()
                    Button("Reset Folder") { s.sessionLogDirectory = "" }
                        .disabled(s.sessionLogDirectory.isEmpty)
                }
            } header: {
                Text("Session Logs")
            } footer: {
                Text("Session logs record terminal output for troubleshooting and audits. An empty folder uses ~/Documents/Metcatty Logs. Timestamps are added to each line of plain-text and HTML logs; raw logs always keep the unmodified stream.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .sheet(item: $editingRule) { rule in
            KeywordRuleEditor(rule: rule) { saved in
                if let i = model.settings.keywordRules.firstIndex(where: { $0.id == saved.id }) {
                    model.settings.keywordRules[i] = saved
                } else {
                    model.settings.keywordRules.append(saved)
                }
            }
        }
    }

    // MARK: Session logs

    /// Folder shown in the settings row (the documented default when unset).
    /// Purely informational: the real folder is created when it is used.
    private var savedLogDirectoryPath: String {
        let configured = model.settings.sessionLogDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        return configured.isEmpty ? "~/Documents/Metcatty Logs" : (configured as NSString).expandingTildeInPath
    }

    private func chooseSessionLogDirectory() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Choose Session Log Folder")
        panel.prompt = String(localized: "Choose")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = model.settings.sessionLogDirectoryURL
        let handler: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            model.settings.sessionLogDirectory = url.path
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            handler(panel.runModal())
        }
    }

    private func openSessionLogFolder() {
        let url = model.settings.sessionLogDirectoryURL
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            NSWorkspace.shared.open(url)
        }
    }
}

extension SessionLogFormat {
    /// Title used by the settings Picker (“Plain Text (.txt)” …).
    var settingTitle: LocalizedStringKey {
        switch self {
        case .txt: "Plain Text (.txt)"
        case .raw: "Raw (.log)"
        case .html: "HTML (.html)"
        }
    }
}

private struct KeywordRuleEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ViewState private var rule: KeywordHighlightRule
    @ViewState private var patternsText: String
    @ViewState private var sample = "build failed: error 1, 10.0.0.1 ok"
    let onSave: (KeywordHighlightRule) -> Void

    init(rule: KeywordHighlightRule, onSave: @escaping (KeywordHighlightRule) -> Void) {
        _rule = State(initialValue: rule)
        _patternsText = State(initialValue: rule.patterns.joined(separator: "\n"))
        self.onSave = onSave
    }

    private var patterns: [String] {
        patternsText.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private var invalid: [String] { patterns.filter { (try? NSRegularExpression(pattern: $0)) == nil } }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                TextField("Label", text: $rule.label)
                ColorPicker("Color", selection: Binding(
                    get: { Color(nsColor: NSColor(hexString: rule.color)) },
                    set: { rule.color = NSColor($0).hexString }
                ), supportsOpacity: false)
                VStack(alignment: .leading) {
                    Text("Patterns (one regular expression per line)")
                    TextEditor(text: $patternsText).font(.body.monospaced()).frame(height: 110)
                    if !invalid.isEmpty {
                        Text("Invalid: \(invalid.joined(separator: ", "))").font(.caption).foregroundStyle(.red)
                    }
                }
                TextField("Test text", text: $sample)
                Text(previewAttributed).font(.body.monospaced())
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    var r = rule
                    r.patterns = patterns
                    onSave(r)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(rule.label.isEmpty || patterns.isEmpty || !invalid.isEmpty)
            }
            .padding(12)
        }
        .frame(width: 480, height: 480)
    }

    private var previewAttributed: AttributedString {
        var out = AttributedString(sample)
        guard invalid.isEmpty, !patterns.isEmpty,
              let re = try? NSRegularExpression(pattern: patterns.map { "(?:\($0))" }.joined(separator: "|"), options: .caseInsensitive) else { return out }
        let ns = sample as NSString
        for m in re.matches(in: sample, range: NSRange(location: 0, length: ns.length)) {
            if let r = Range(m.range, in: sample), let ar = Range(r, in: out) {
                out[ar].foregroundColor = Color(nsColor: NSColor(hexString: rule.color))
                out[ar].font = .body.monospaced().bold()
            }
        }
        return out
    }
}

// MARK: - Connection

private struct ConnectionSettingsTab: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var s = model.settings
        Form {
            Section("SSH") {
                Stepper("Connection timeout: \(s.connectTimeout) s", value: $s.connectTimeout, in: 5...120, step: 5)
                Picker("Keepalive interval", selection: $s.keepaliveInterval) {
                    Text("Off").tag(0)
                    ForEach([10, 15, 30, 60, 120], id: \.self) { Text(verbatim: "\($0) s").tag($0) }
                }
                Text("Hosts can override the keepalive interval. After 3 unanswered keepalives the connection is treated as lost.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Reconnect") {
                Toggle("Reconnect automatically when a connection drops", isOn: $s.autoReconnect)
                Stepper("Maximum attempts: \(s.autoReconnectAttempts)", value: $s.autoReconnectAttempts, in: 1...20)
                    .disabled(!s.autoReconnect)
                Text("Only connections that were established and then lost are retried (2, 4, 8, 16, 30 s back-off). A shell that exits normally is not reconnected.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onChange(of: s.connectTimeout) { model.syncConnectorSettings() }
        .onChange(of: s.keepaliveInterval) { model.syncConnectorSettings() }
    }
}

// MARK: - Catty Agent

private struct AISettingsTab: View {
    @Environment(AppModel.self) private var model
    @ViewState private var apiKey = ""
    @ViewState private var keyError: String?
    @ViewState private var models: [DiscoveredModel] = []
    @ViewState private var modelsError: String?
    @ViewState private var loadingModels = false
    @ViewState private var probeText: String?
    @ViewState private var probeHealth: AIConnectionProbe.Health?
    @ViewState private var probing = false

    var body: some View {
        let ai = model.ai
        let config = model.settings.aiProvider
        let preset = config.providerId.preset
        Form {
            Section("Provider") {
                Picker("Provider", selection: Binding(
                    get: { model.settings.aiActiveProvider },
                    set: { model.settings.aiActiveProvider = $0; ai.refreshKeyState(); resetTransient() }
                )) {
                    ForEach(AIProviderId.allCases) { Text(verbatim: $0.preset.name).tag($0) }
                }
                if !preset.fixedProtocol {
                    Picker("Protocol", selection: Binding(
                        get: { config.resolvedStyle() },
                        set: { style in update { $0.style = style } }
                    )) {
                        Text("OpenAI compatible").tag(ProviderStyle.openai)
                        Text("Anthropic Messages").tag(ProviderStyle.anthropic)
                        Text("Google Gemini").tag(ProviderStyle.google)
                    }
                    if config.resolvedStyle() == .openai {
                        Picker("OpenAI API", selection: Binding(
                            get: { config.resolvedOpenAIApi() },
                            set: { api in update { $0.openaiApi = api == .responses ? .responses : nil } }
                        )) {
                            Text(verbatim: "Chat Completions").tag(OpenAIApiFormat.chat)
                            Text(verbatim: "Responses").tag(OpenAIApiFormat.responses)
                        }
                    }
                }
                TextField("Base URL", text: Binding(
                    get: { config.baseURL ?? preset.defaultBaseURL },
                    set: { url in update { $0.baseURL = url } }
                ), prompt: Text(verbatim: preset.defaultBaseURL.isEmpty ? "https://example.com/v1" : preset.defaultBaseURL))
                HStack {
                    TextField("Model", text: Binding(
                        get: { config.defaultModel ?? "" },
                        set: { m in update { $0.defaultModel = m } }
                    ))
                    Menu {
                        ForEach(modelChoices(config)) { m in
                            Button(m.name == m.id ? m.id : "\(m.name) (\(m.id))") { selectModel(m) }
                        }
                    } label: { Image(systemName: "list.bullet") }
                        .menuStyle(.borderlessButton).fixedSize()
                        .disabled(modelChoices(config).isEmpty)
                    Button { fetchModels() } label: {
                        if loadingModels { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.clockwise") }
                    }
                    .buttonStyle(.borderless).help("Fetch models from the provider")
                }
                if let modelsError { Text(modelsError).font(.caption).foregroundStyle(.orange) }
                Text("Requests go to \(AIProviderResolver.previewURL(config, model: config.defaultModel ?? ""))")
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Section("API Key") {
                SecureField("API Key", text: $apiKey,
                            prompt: ai.hasAPIKey ? Text("•••••• (saved in Keychain)") : Text(verbatim: "sk-…"))
                    .onSubmit { saveKey() }
                HStack {
                    if ai.hasAPIKey {
                        Button("Delete API Key", role: .destructive) { deleteKey() }
                    }
                    Spacer()
                    Button("Save API Key") { saveKey() }.disabled(apiKey.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if let keyError { Text(keyError).font(.caption).foregroundStyle(.red) }
                if !config.providerId.requiresAPIKey {
                    Text("Local Ollama works without a key; Ollama Cloud needs one.").font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Options") {
                Toggle("The model supports tool calling", isOn: Binding(
                    get: { config.toolsEnabled != false },
                    set: { on in update { $0.toolsEnabled = on ? nil : false } }
                ))
                Toggle("Skip TLS certificate verification (self-signed endpoints)", isOn: Binding(
                    get: { config.skipTLSVerify ?? false },
                    set: { on in update { $0.skipTLSVerify = on ? true : nil } }
                ))
                TextField("Max output tokens", text: Binding(
                    get: { config.advancedParams?.maxTokens.map(String.init) ?? "" },
                    set: { text in updateParams { $0.maxTokens = Int(text.trimmingCharacters(in: .whitespaces)) } }
                ), prompt: Text("Provider default"))
                Picker("Reasoning effort", selection: Binding(
                    get: { config.advancedParams?.reasoningEffort ?? "" },
                    set: { effort in updateParams { $0.reasoningEffort = effort.isEmpty ? nil : effort } }
                )) {
                    Text("Provider default").tag("")
                    ForEach(ProviderAdvancedParams.reasoningEffortOptions, id: \.self) { Text(verbatim: $0).tag($0) }
                }
                Text("Plain http:// endpoints are allowed. Outside your local network, prefer HTTPS: API keys are sent in clear text over http.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                HStack {
                    Button("Test Connection") { testConnection() }.disabled(probing)
                    if probing { ProgressView().controlSize(.small) }
                    if let probeText {
                        Text(probeText).font(.caption)
                            .foregroundStyle(probeHealth == .ok ? .green : probeHealth == .warn ? .orange : .red)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func update(_ change: (inout ProviderConfig) -> Void) {
        var c = model.settings.aiProvider
        change(&c)
        model.settings.aiProvider = c
        probeText = nil; probeHealth = nil
    }

    private func updateParams(_ change: (inout ProviderAdvancedParams) -> Void) {
        update { c in
            var p = c.advancedParams ?? ProviderAdvancedParams()
            change(&p)
            p = p.clamped()
            c.advancedParams = p.isEmpty ? nil : p
        }
    }

    private func resetTransient() {
        apiKey = ""; keyError = nil; models = []; modelsError = nil; probeText = nil; probeHealth = nil
    }

    private func modelChoices(_ config: ProviderConfig) -> [DiscoveredModel] {
        if !models.isEmpty { return models }
        return config.providerId.preset.defaultModels.map { DiscoveredModel(id: $0) }
    }

    private func selectModel(_ m: DiscoveredModel) {
        update { c in
            c.defaultModel = m.id
            if let w = m.contextWindow { c.modelContextWindows = (c.modelContextWindows ?? [:]).merging([m.id: w]) { $1 } }
        }
    }

    private func saveKey() {
        do {
            try model.ai.saveAPIKey(apiKey)
            apiKey = ""; keyError = nil
        } catch {
            keyError = error.localizedDescription
        }
    }

    private func deleteKey() {
        do { try model.ai.deleteAPIKey(); keyError = nil } catch { keyError = error.localizedDescription }
    }

    private func fetchModels() {
        let ai = model.ai
        let config = model.settings.aiProvider
        let key = apiKey.trimmingCharacters(in: .whitespaces).isEmpty ? ai.apiKey : apiKey
        let headers = ai.customHeaders(for: config)
        loadingModels = true
        Task {
            let result = await AIModelDiscovery.fetch(config, apiKey: key, customHeaders: headers)
            loadingModels = false
            models = result.models
            modelsError = result.error
        }
    }

    private func testConnection() {
        let ai = model.ai
        let config = model.settings.aiProvider
        let key = apiKey.trimmingCharacters(in: .whitespaces).isEmpty ? ai.apiKey : apiKey
        let headers = ai.customHeaders(for: config)
        probing = true; probeText = nil
        Task {
            do {
                let result = try await AIConnectionProbe.run(config, apiKey: key, customHeaders: headers)
                probeHealth = result.health
                probeText = result.message
            } catch {
                probeHealth = .error
                probeText = error.localizedDescription
            }
            probing = false
        }
    }
}

// MARK: - Security

private struct SecuritySettingsTab: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var s = model.settings
        Form {
            Toggle("Require Touch ID / password when Metcatty starts", isOn: $s.appLockEnabled)
            Button("Lock Now") { model.isLocked = true }
            Text("Passwords, private keys and the AI API key are stored in the macOS Keychain (service “app.metcatty.vault”). Hosts and settings live in ~/Library/Application Support/Metcatty/vault.json.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }
}
