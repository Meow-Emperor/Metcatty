// Metcatty — GPL-3.0-or-later.
// Catty Agent settings (docs/ai/netcatty-catty-spec.md §4, §9.9;
// docs/ai/spec-appendix-ui.md §4.2, §4.12): the provider list, the active
// provider and model, chat options, and observable API-key state. Keys and
// custom header values live in the Keychain; views never read the Keychain
// directly (D-14) — they read `hasKey`.
import Foundation
import MetcattyCore
import Observation

@MainActor
@Observable
final class AISettingsStore {
    /// Configured providers, in display order (UserDefaults `ai.providerList`, no secrets).
    var providers: [ProviderConfig] { didSet { saveProviders() } }
    /// Id of the active provider configuration, nil = none (`ai.activeProviderConfig`).
    var activeProviderId: String? { didSet { write(activeProviderId, Keys.active) } }
    /// Model chosen in the composer; nil = the provider's default model (`ai.activeModel`).
    var activeModel: String? { didSet { write(activeModel, Keys.activeModel) } }
    /// Generate an LLM title after the first turn (Netcatty default on).
    var autoLLMTitle: Bool { didSet { write(autoLLMTitle, Keys.autoTitle) } }
    /// Messages kept per chat (50–2000, default 200).
    var sessionMessageCap: Int {
        didSet {
            let clamped = AIChatTrim.clampCap(sessionMessageCap)
            if clamped != sessionMessageCap { sessionMessageCap = clamped; return }
            write(sessionMessageCap, Keys.messageCap)
        }
    }
    /// configId → an API key is stored. Updated on save / delete / refresh.
    private(set) var hasKey: [String: Bool] = [:]
    /// Global Catty Agent permission mode (`ai.permissionMode`, default confirm).
    var permissionMode: AIPermissionMode {
        didSet { write(permissionMode.rawValue, Keys.permissionMode) }
    }
    /// Max characters of one tool result sent to the model (2 000–200 000, default 24 000).
    var toolOutputMaxChars: Int {
        didSet {
            let clamped = ToolResultFitter.normalizedMaxChars(toolOutputMaxChars)
            if clamped != toolOutputMaxChars { toolOutputMaxChars = clamped; return }
            write(toolOutputMaxChars, Keys.toolOutputMaxChars)
        }
    }
    /// Tool-loop step limit (1–1000, default 200).
    var maxIterations: Int {
        didSet {
            let clamped = min(max(maxIterations, 1), 1000)
            if clamped != maxIterations { maxIterations = clamped; return }
            write(maxIterations, Keys.maxIterations)
        }
    }
    /// Seconds without output before an execute command times out (default 60).
    var commandTimeout: Int {
        didSet {
            let clamped = min(max(commandTimeout, 1), 86_400)
            if clamped != commandTimeout { commandTimeout = clamped; return }
            write(commandTimeout, Keys.commandTimeout)
        }
    }
    /// Seconds of silence before the model stream times out (default 120).
    var responseIdleTimeout: Int {
        didSet {
            let clamped = min(max(responseIdleTimeout, 1), 86_400)
            if clamped != responseIdleTimeout { responseIdleTimeout = clamped; return }
            write(responseIdleTimeout, Keys.responseIdleTimeout)
        }
    }
    /// Rules added by the user in Settings → Security (tier hardDeny or confirm).
    var userBlockRules: [BlockRule] {
        didSet { write(try? JSONEncoder().encode(userBlockRules), Keys.userBlockRules) }
    }
    /// Ids of built-in confirm rules switched off (hard-deny rules cannot be disabled).
    var disabledBlockBuiltIns: Set<String> {
        didSet { write(try? JSONEncoder().encode(Array(disabledBlockBuiltIns).sorted()), Keys.disabledBuiltIns) }
    }
    /// Remembered "always allow" approvals (`ai.permissionGrants`).
    var permissionGrants: [PermissionGrant] {
        didSet {
            let cleaned = PermissionGrants.sanitize(permissionGrants)
            if cleaned != permissionGrants { permissionGrants = cleaned; return }
            write(try? JSONEncoder().encode(cleaned), Keys.permissionGrants)
        }
    }
    /// Thinking-depth chip override (`ai.thinkingLevel`); nil = provider default.
    var thinkingEffort: String? {
        didSet { write(thinkingEffort, Keys.thinkingLevel) }
    }
    /// Slash-triggered quick messages (`ai.quickMessages`, sanitize on write).
    var quickMessages: [AIQuickMessage] {
        didSet {
            let cleaned = AIQuickMessages.sanitize(quickMessages)
            if cleaned != quickMessages { quickMessages = cleaned; return }
            write(try? JSONEncoder().encode(cleaned), Keys.quickMessages)
        }
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let secrets: SecretStore
    /// False for self tests: read the given defaults, never write them.
    @ObservationIgnored private let persist: Bool

    private enum Keys {
        static let list = "ai.providerList"
        static let active = "ai.activeProviderConfig"
        static let activeModel = "ai.activeModel"
        static let autoTitle = "ai.autoLLMTitle"
        static let messageCap = "ai.sessionMessageCap"
        static let permissionMode = "ai.permissionMode"
        static let toolOutputMaxChars = "ai.toolOutputMaxChars"
        static let maxIterations = "ai.maxIterations"
        static let commandTimeout = "ai.commandTimeout"
        static let responseIdleTimeout = "ai.responseIdleTimeout"
        static let userBlockRules = "ai.blocklist.userRules"
        static let disabledBuiltIns = "ai.blocklist.disabledBuiltIns"
        static let permissionGrants = "ai.permissionGrants"
        static let thinkingLevel = "ai.thinkingLevel"
        static let quickMessages = "ai.quickMessages"
        // Stage 2 storage (one config per preset) and stage 0 single endpoint.
        static let legacyDict = "ai.providers"
        static let legacyActive = "ai.activeProvider"
        static let legacyBaseURL = "ai.baseURL"
        static let legacyModel = "ai.model"
    }

    init(secrets: SecretStore, defaults: UserDefaults = .standard, persist: Bool = true) {
        self.defaults = defaults
        self.secrets = secrets
        self.persist = persist
        let loaded = Self.load(defaults)
        providers = loaded.providers
        activeProviderId = loaded.active
        activeModel = defaults.string(forKey: Keys.activeModel)
        autoLLMTitle = defaults.object(forKey: Keys.autoTitle) as? Bool ?? true
        sessionMessageCap = AIChatTrim.clampCap(defaults.object(forKey: Keys.messageCap) as? Int ?? AIChatTrim.defaultCap)
        permissionMode = AIPermissionMode(stored: defaults.string(forKey: Keys.permissionMode))
        toolOutputMaxChars = ToolResultFitter.normalizedMaxChars(defaults.object(forKey: Keys.toolOutputMaxChars) as? Int)
        let iterations = defaults.object(forKey: Keys.maxIterations) as? Int ?? 200
        maxIterations = min(max(iterations, 1), 1000)
        let cmdTimeout = defaults.object(forKey: Keys.commandTimeout) as? Int ?? 60
        commandTimeout = min(max(cmdTimeout, 1), 86_400)
        let idleTimeout = defaults.object(forKey: Keys.responseIdleTimeout) as? Int ?? 120
        responseIdleTimeout = min(max(idleTimeout, 1), 86_400)
        let loadedRules = defaults.data(forKey: Keys.userBlockRules)
            .flatMap { try? JSONDecoder().decode([BlockRule].self, from: $0) } ?? []
        userBlockRules = loadedRules.filter { CommandBlocklist.isUsablePattern($0.pattern) }
        let loadedDisabled = defaults.data(forKey: Keys.disabledBuiltIns)
            .flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        disabledBlockBuiltIns = Set(loadedDisabled)
        let loadedGrants = defaults.data(forKey: Keys.permissionGrants)
            .flatMap { try? JSONDecoder().decode([PermissionGrant].self, from: $0) } ?? []
        permissionGrants = PermissionGrants.sanitize(loadedGrants)
        let effort = defaults.string(forKey: Keys.thinkingLevel)
        thinkingEffort = (effort?.isEmpty ?? true) ? nil : effort
        let loadedQuick = defaults.data(forKey: Keys.quickMessages)
            .flatMap { try? JSONDecoder().decode([AIQuickMessage].self, from: $0) } ?? []
        quickMessages = AIQuickMessages.sanitize(loadedQuick)
        if loaded.migrated { saveProviders(); write(activeProviderId, Keys.active) }
        if persist { migrateLegacyKey() }
        if let id = activeProviderId { refreshKey(for: id) }
    }

    // MARK: Active provider / model

    var activeProvider: ProviderConfig? {
        guard let id = activeProviderId else { return nil }
        return providers.first { $0.id == id }
    }

    /// Model used for requests: the composer choice, else the provider default.
    var effectiveModel: String {
        let chosen = (activeModel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !chosen.isEmpty { return chosen }
        return (activeProvider?.defaultModel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Makes `id` the active provider; the model resets to its default.
    func activate(_ id: String?) {
        activeProviderId = id
        activeModel = nil
        if let id { refreshKey(for: id) }
    }

    func provider(id: String) -> ProviderConfig? { providers.first { $0.id == id } }

    enum SetupIssue: Equatable { case noProvider, model, baseURL, apiKey }

    /// What is missing before the agent can be used, or nil (D-15).
    var setupIssue: SetupIssue? {
        guard let config = activeProvider else { return .noProvider }
        if effectiveModel.isEmpty { return .model }
        if config.providerId == .custom, BaseURLNormalizer.cleanUserInput(config.baseURL ?? "").isEmpty { return .baseURL }
        if config.providerId.requiresAPIKey, hasKey[config.id] != true { return .apiKey }
        return nil
    }

    // MARK: Provider list

    /// Adds a provider from a preset (Netcatty: `provider_<time>_<random>`), returns it.
    @discardableResult
    func addProvider(_ preset: AIProviderId) -> ProviderConfig {
        let id = "provider_\(Int(Date().timeIntervalSince1970 * 1000))_\(UUID().uuidString.prefix(6).lowercased())"
        let config = ProviderConfig(id: id, providerId: preset, name: preset.preset.name,
                                    baseURL: preset.preset.defaultBaseURL.isEmpty ? nil : preset.preset.defaultBaseURL,
                                    defaultModel: preset.preset.defaultModels.first)
        providers.append(config)
        hasKey[id] = false
        if activeProviderId == nil { activate(id) }
        return config
    }

    func updateProvider(_ config: ProviderConfig) {
        guard let i = providers.firstIndex(where: { $0.id == config.id }) else { return }
        providers[i] = config
    }

    /// Removes the provider and its secrets; clears the active selection when needed.
    func removeProvider(_ id: String) {
        guard let config = provider(id: id) else { return }
        try? secrets.set(nil, for: .aiProviderKey(configId: id))
        for name in config.customHeaderNames ?? [] { try? secrets.set(nil, for: .aiProviderHeader(configId: id, name: name)) }
        providers.removeAll { $0.id == id }
        hasKey[id] = nil
        if activeProviderId == id { activate(nil) }
    }

    // MARK: Keys (Keychain)

    func apiKey(for id: String) -> String? { secrets.get(.aiProviderKey(configId: id)) }

    func refreshKey(for id: String) {
        hasKey[id] = !(apiKey(for: id) ?? "").isEmpty
    }

    func refreshAllKeys() {
        for p in providers { refreshKey(for: p.id) }
    }

    /// Saves the key; an empty key deletes it (Netcatty: empty = delete).
    func saveKey(_ key: String, for id: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        try secrets.set(trimmed.isEmpty ? nil : trimmed, for: .aiProviderKey(configId: id))
        refreshKey(for: id)
    }

    func deleteKey(for id: String) throws {
        try secrets.set(nil, for: .aiProviderKey(configId: id))
        refreshKey(for: id)
    }

    /// Values of the provider's custom headers (names in the config, values in the Keychain).
    func customHeaders(for config: ProviderConfig) -> [String: String] {
        var out: [String: String] = [:]
        for name in config.customHeaderNames ?? [] {
            if let v = secrets.get(.aiProviderHeader(configId: config.id, name: name)) { out[name] = v }
        }
        return out
    }

    // MARK: Persistence & migration

    private func saveProviders() {
        write(try? JSONEncoder().encode(providers), Keys.list)
    }

    private func write(_ value: Any?, _ key: String) {
        guard persist else { return }
        defaults.set(value, forKey: key)
    }

    private static func load(_ d: UserDefaults) -> (providers: [ProviderConfig], active: String?, migrated: Bool) {
        if let data = d.data(forKey: Keys.list), let list = try? JSONDecoder().decode([ProviderConfig].self, from: data) {
            let active = d.string(forKey: Keys.active).flatMap { id in list.contains { $0.id == id } ? id : nil }
            return (list, active, false)
        }
        // Stage 2: one config per preset, keyed by provider id (ids kept, so Keychain keys stay valid).
        if let data = d.data(forKey: Keys.legacyDict),
           var dict = try? JSONDecoder().decode([String: ProviderConfig].self, from: data) {
            let legacyActive = d.string(forKey: Keys.legacyActive)
            // Stage 2 created the active preset's config lazily; keep it even if never edited.
            if let raw = legacyActive, dict[raw] == nil, let preset = AIProviderId(rawValue: raw) {
                dict[raw] = ProviderConfig(id: raw, providerId: preset)
            }
            let order = AIProviderId.allCases.map(\.rawValue)
            let list = dict.values.sorted { (order.firstIndex(of: $0.id) ?? 99) < (order.firstIndex(of: $1.id) ?? 99) }
            let active = list.first { $0.id == legacyActive }?.id ?? list.first?.id
            return (list, active, true)
        }
        // Stage 0: single OpenAI-compatible endpoint.
        if let legacyURL = d.string(forKey: Keys.legacyBaseURL) {
            var custom = ProviderConfig(id: AIProviderId.custom.rawValue, providerId: .custom, style: .openai,
                                        baseURL: legacyURL, defaultModel: d.string(forKey: Keys.legacyModel) ?? "gpt-4o-mini")
            custom.openaiApi = .chat
            return ([custom], custom.id, true)
        }
        return ([], nil, false)
    }

    /// The stage-0 key (`ai.apiKey`) belongs to the migrated custom provider.
    private func migrateLegacyKey() {
        guard let custom = providers.first(where: { $0.id == AIProviderId.custom.rawValue }),
              secrets.get(.aiProviderKey(configId: custom.id)) == nil,
              let legacy = secrets.get(.aiApiKey), !legacy.isEmpty else { return }
        try? secrets.set(legacy, for: .aiProviderKey(configId: custom.id))
    }
}
