// Metcatty — GPL-3.0-or-later.
// AI agent ("Catty Agent" port): chats with the configured model, which can
// inspect the terminals of the current tab and run commands in them (visible
// to the user, docs/ai/netcatty-catty-spec.md §7). Every command requires
// explicit user approval. The turn loop, stop/reset and history repair live
// in `AIAgentEngine` (MetcattyCore); approvals go through `ApprovalBroker` so
// each one is resumed exactly once. Tools are in AIAgentTools.swift.
import Foundation
import MetcattyCore
import Observation

@MainActor
@Observable
final class AIAgentModel {
    enum Approval: Sendable { case run, typeIntoTerminal, reject, cancelled }

    @MainActor
    @Observable
    final class CommandRequest: Identifiable {
        enum State: Equatable {
            case pending, running, done(exitCode: Int?), sentToTerminal, rejected, cancelled, failed(String)
            /// Refused by the hard-deny blocklist; never offered for approval.
            case blocked(String)
            /// Not typed: the prompt was not ready / not recognised.
            case notSent(String)
        }
        let id = UUID()
        let command: String
        let target: String
        let sessionId: UUID
        /// Confirm-tier blocklist hit: shown in red, ⌘↩ does not approve.
        let warning: BlockRule?
        var state: State = .pending
        var output: String = ""
        /// Ran through the invisible fallback (not shown in the terminal).
        var invisible = false

        init(command: String, target: String, sessionId: UUID, warning: BlockRule? = nil, state: State = .pending) {
            self.command = command; self.target = target; self.sessionId = sessionId
            self.warning = warning; self.state = state
        }
    }

    enum Item: Identifiable {
        case user(UUID, String)
        case assistant(UUID, String)
        case command(CommandRequest)
        case note(UUID, String)

        var id: UUID {
            switch self {
            case .user(let id, _), .assistant(let id, _), .note(let id, _): id
            case .command(let r): r.id
            }
        }
    }

    private unowned let app: AppModel
    var items: [Item] = []
    private(set) var isRunning = false
    var draft = ""
    /// Streaming output of the current model step (throttled to ~60 ms).
    private(set) var liveText = ""
    private(set) var liveReasoning = ""
    /// Observable Keychain state: views never read the Keychain directly (D-14).
    private(set) var hasAPIKey = false
    /// The model rejected tools in this conversation; later requests go without them (D-10).
    private(set) var toolsDisabledForChat = false
    @ObservationIgnored private var pendingText = ""
    @ObservationIgnored private var pendingReasoning = ""
    @ObservationIgnored private var flushScheduled = false
    @ObservationIgnored private(set) var conversationId = UUID().uuidString
    @ObservationIgnored let approvals = ApprovalBroker<Approval>()
    @ObservationIgnored private(set) var engine: AIAgentEngine!
    /// Runs approved commands in the visible terminal.
    @ObservationIgnored let runner = PTYCommandRunner()
    /// Full text of truncated tool results (`tool_output_read`).
    @ObservationIgnored let outputStore = ToolOutputStore()
    /// Same-turn duplicate reads (`[cached] same as turn 1 …`).
    @ObservationIgnored let dedup = ToolResultDedup()
    /// Per-string limit of tool results sent to the model (Netcatty default).
    @ObservationIgnored var toolOutputMaxChars = ToolResultFitter.defaultMaxChars

    var appModel: AppModel { app }

    init(app: AppModel) {
        self.app = app
        let engine = AIAgentEngine(
            complete: { _, _ in throw CancellationError() },
            runTool: { _, _ in "" }
        )
        engine.complete = { [weak self] messages, sink in
            guard let self else { throw CancellationError() }
            let completion = try await self.client().complete(messages: messages, onEvent: sink)
            if completion.toolsWereDisabled, !self.toolsDisabledForChat {
                self.toolsDisabledForChat = true
                self.items.append(.note(UUID(), String(localized: "This model does not support tool calls; switched to plain chat.")))
            }
            return completion
        }
        engine.runTool = { [weak self] call, turn in
            guard let self else { return "" }
            return await self.handle(call, turn: turn)
        }
        engine.systemPrompt = { [weak self] in self?.systemPrompt() ?? "" }
        engine.onEvent = { [weak self] event in self?.show(event) }
        engine.onStreamEvent = { [weak self] event in self?.stream(event) }
        engine.onRunningChange = { [weak self] running in
            self?.isRunning = running
            if !running { self?.clearLive() }
        }
        self.engine = engine
        refreshKeyState()
    }

    // MARK: Provider & key

    var provider: ProviderConfig { app.settings.aiProvider }
    var model: String { (provider.defaultModel ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Reads the active provider's key once (migrating the stage-1 key) and caches the result.
    func refreshKeyState() {
        let config = provider
        var key = app.vault.secrets.get(.aiProviderKey(configId: config.id))
        if key == nil, config.providerId == .custom, let legacy = app.vault.secrets.get(.aiApiKey), !legacy.isEmpty {
            try? app.vault.secrets.set(legacy, for: .aiProviderKey(configId: config.id))
            key = legacy
        }
        hasAPIKey = !(key ?? "").isEmpty
    }

    func saveAPIKey(_ key: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        try app.vault.secrets.set(trimmed.isEmpty ? nil : trimmed, for: .aiProviderKey(configId: provider.id))
        refreshKeyState()
    }

    func deleteAPIKey() throws {
        try app.vault.secrets.set(nil, for: .aiProviderKey(configId: provider.id))
        if provider.providerId == .custom { try? app.vault.secrets.set(nil, for: .aiApiKey) }
        refreshKeyState()
    }

    var apiKey: String? { app.vault.secrets.get(.aiProviderKey(configId: provider.id)) }

    /// Values of the provider's custom headers (names in the config, values in the Keychain).
    func customHeaders(for config: ProviderConfig) -> [String: String] {
        var out: [String: String] = [:]
        for name in config.customHeaderNames ?? [] {
            if let v = app.vault.secrets.get(.aiProviderHeader(configId: config.id, name: name)) { out[name] = v }
        }
        return out
    }

    enum SetupIssue { case model, baseURL, apiKey }

    /// What is missing before the agent can be used, or nil.
    var setupIssue: SetupIssue? {
        let config = provider
        if model.isEmpty { return .model }
        if config.providerId == .custom, BaseURLNormalizer.cleanUserInput(config.baseURL ?? "").isEmpty { return .baseURL }
        if config.providerId.requiresAPIKey, !hasAPIKey { return .apiKey }
        return nil
    }

    var isConfigured: Bool { setupIssue == nil }

    /// New conversation: stops the current turn first, then clears everything.
    func reset() {
        stop()
        engine.reset()
        items = []
        toolsDisabledForChat = false
        outputStore.deleteChat(conversationId)
        conversationId = UUID().uuidString
    }

    /// The single stop path: pending cards become "cancelled", the turn's
    /// unanswered tool calls get cancelled results, a running command gets
    /// ^C, the old loop is discarded.
    func stop() {
        approvals.resolveAll(.cancelled)
        for case .command(let r) in items where r.state == .pending || r.state == .running {
            r.state = .cancelled
        }
        runner.cancelAll()
        engine.stop()
        clearLive()
    }

    func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isRunning else { return }
        guard engine.send(text) else { return }
        draft = ""
        dedup.reset()
        outputStore.beginTurn(chatSessionId: conversationId)
        items.append(.user(UUID(), text))
    }

    func decide(_ request: CommandRequest, _ approval: Approval) {
        approvals.resolve(request.id, approval)
    }

    /// The oldest card still waiting for approval; only it reacts to ⌘↩ / Esc.
    var firstPendingRequestId: UUID? {
        for case .command(let r) in items where r.state == .pending { return r.id }
        return nil
    }

    private func client() -> AIClient {
        let config = provider
        let target = AIProviderResolver.resolve(
            config, model: model, apiKey: apiKey, customHeaders: customHeaders(for: config), chatSessionId: conversationId)
        let advanced = (config.advancedParams ?? ProviderAdvancedParams()).clamped()
        let toolsOn = config.toolsEnabled != false && !toolsDisabledForChat
        return AIClient(target: target, tools: toolsOn ? AIClient.defaultTools : [], advanced: advanced,
                        reasoningEffort: advanced.effectiveReasoningEffort())
    }

    // MARK: Streaming display (throttled, docs/ai/netcatty-catty-spec.md §9.4)

    private func stream(_ event: AIStreamEvent) {
        switch event {
        case .responseStarted:
            clearLive()
        case .textDelta(let delta, _):
            pendingText += delta
            scheduleFlush()
        case .reasoningDelta(let delta, _):
            pendingReasoning += delta
            scheduleFlush()
        default:
            break
        }
    }

    private func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(60))
            self?.flushLive()
        }
    }

    private func flushLive() {
        flushScheduled = false
        if !pendingText.isEmpty { liveText += pendingText; pendingText = "" }
        if !pendingReasoning.isEmpty { liveReasoning += pendingReasoning; pendingReasoning = "" }
    }

    private func clearLive() {
        pendingText = ""; pendingReasoning = ""
        liveText = ""; liveReasoning = ""
    }

    private func show(_ event: AIAgentEngine.Event) {
        switch event {
        case .assistant(let text):
            clearLive()
            items.append(.assistant(UUID(), text))
        case .emptyReply(let reason):
            var note = String(localized: "The model returned no content.")
            if reason == "length" { note += " " + String(localized: "The answer was cut off (length limit).") }
            if reason == "content_filter" { note += " " + String(localized: "The answer was blocked by the provider's safety filter.") }
            items.append(.note(UUID(), note))
        case .truncated:
            items.append(.note(UUID(), String(localized: "The answer was cut off (length limit).")))
        case .contentFiltered:
            items.append(.note(UUID(), String(localized: "The answer was blocked by the provider's safety filter.")))
        case .tooManySteps:
            items.append(.note(UUID(), String(localized: "Stopped after too many tool steps.")))
        case .failed(let message):
            items.append(.note(UUID(), "⚠︎ \(message)"))
        }
    }

    // System prompt and tool handling: AIAgentTools.swift.
}
