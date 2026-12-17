// Metcatty — GPL-3.0-or-later.
// Catty Agent turn runtime (docs/ai/netcatty-catty-spec.md §3.2, §6.3, §6.4,
// §9.4). One `AIAgentEngine` per chat session (generation-checked turn loop
// in MetcattyCore), with its own ApprovalBroker and PTYCommandRunner, so
// stopping or deleting one chat never touches another. The engine's
// appends and stream events are mirrored into `AIChatSessionState`; the
// persisted messages are the source of truth and the wire history is rebuilt
// from them before every turn (`AIChatReplay`).
import AppKit
import Foundation
import MetcattyCore
import SwiftUI

@MainActor
final class AIAgentRuntime {
    enum Approval: Sendable { case run, typeIntoTerminal, reject, cancelled }

    /// Per-chat run state (engine, approvals, executor, stream buffers).
    @MainActor
    final class Run {
        let engine: AIAgentEngine
        let approvals = ApprovalBroker<Approval>()
        let runner = PTYCommandRunner()
        let dedup = ToolResultDedup()
        /// The model rejected tools in this chat (D-10).
        var toolsDisabled = false
        var toolsDisabledNoticePending = false
        var client: AIClient?
        var config: ProviderConfig?
        var model = ""
        /// Assistant message receiving stream deltas in the current step.
        var streaming: AIChatMessageState?
        var textThrottle: AIStreamThrottle?
        var thinkingThrottle: AIStreamThrottle?
        var thinkingStartedAt: Date?
        /// Title written from the first message; the LLM title only replaces it.
        var fallbackTitle: String?
        var titleTask: Task<Void, Never>?

        init(engine: AIAgentEngine) { self.engine = engine }

        func flushStreams() {
            textThrottle?.flush()
            thinkingThrottle?.flush()
        }
    }

    private unowned let app: AppModel
    /// Full text of truncated tool results (`tool_output_read`), keyed by chat id.
    let outputStore = ToolOutputStore()
    /// Per-string limit of tool results sent to the model (Netcatty default).
    var toolOutputMaxChars = ToolResultFitter.defaultMaxChars
    private var runs: [String: Run] = [:]

    var store: AIChatStore { app.aiChats }
    var settings: AISettingsStore { app.aiSettings }
    var appModel: AppModel { app }

    init(app: AppModel) {
        self.app = app
        app.aiChats.messageCap = { [weak app] in app?.aiSettings.sessionMessageCap ?? AIChatTrim.defaultCap }
        app.aiChats.onEvicted = { [weak self] ids in
            for id in ids { self?.forget(id) }
        }
    }

    // MARK: Scope (terminal tab, P0)

    /// The terminal tab the panel works on: the key window's tab, else the most recent tab with terminals.
    var scopeTab: WorkspaceTab? {
        app.activeTab.flatMap { $0.root != nil ? $0 : nil } ?? app.tabs.last { $0.root != nil }
    }

    func hostId(of session: TerminalSession) -> String? {
        (session as? SSHSession)?.host.id ?? session.hostId
    }

    /// Scope of the panel right now.
    func panelScope() -> AISessionScope {
        guard let tab = scopeTab else { return AISessionScope(type: .global) }
        let hosts = Array(Set(tab.sessions.compactMap(hostId(of:)))).sorted()
        return AISessionScope(type: .terminal, targetId: tab.id.uuidString, hostIds: hosts.isEmpty ? nil : hosts)
    }

    /// Ids of terminal tabs that still exist (chats bound to them are shown there).
    var aliveTargets: Set<String> { Set(app.tabs.filter { $0.root != nil }.map(\.id.uuidString)) }

    /// The tab a chat's tools act on (fixed per chat, not the active tab).
    func tab(for session: AIChatSessionState) -> WorkspaceTab? {
        guard session.scope.type == .terminal, let id = session.scope.targetId else { return nil }
        return app.tabs.first { $0.id.uuidString == id && $0.root != nil }
    }

    /// Opening a scope resumes its most recent chat (rank 3 only, appendix E §2.2).
    func open(scope: AISessionScope) async {
        let key = scope.key
        if !store.indexLoaded { await store.loadIndex() }
        guard store.panelViews[key] == nil else {
            if case .session(let id) = store.panelView(for: key), store.sessions[id] == nil { _ = await store.load(id) }
            return
        }
        guard let id = store.resumeCandidate(for: scope), await store.load(id) != nil else { return }
        if store.panelViews[key] == nil { store.panelViews[key] = .session(id) }
    }

    // MARK: Chat actions

    /// New chat: the scope goes back to a draft. A running turn keeps going in the background.
    func newChat(scope: AISessionScope) {
        store.panelViews[scope.key] = .draft
        store.historyOpen = false
    }

    /// Shows a saved chat in this scope; a chat whose tab is gone is rebound here.
    func select(_ id: String, scope: AISessionScope) async {
        guard let session = await store.load(id) else { return }
        let alive = session.scope.targetId.map { aliveTargets.contains($0) } ?? false
        if session.scope != scope, !alive, !session.isRunning {
            session.scope = scope
            store.markChanged(session)
        }
        store.panelViews[scope.key] = .session(id)
        store.historyOpen = false
    }

    /// Deletes a chat: stop its turn first, then forget everything (§6.4 rule 6).
    func delete(_ id: String) async {
        if let session = store.sessions[id], session.isRunning { await stop(session) }
        forget(id)
        store.remove(id)
    }

    private func forget(_ id: String) {
        if let run = runs[id] {
            run.titleTask?.cancel()
            run.textThrottle?.cancel()
            run.thinkingThrottle?.cancel()
            run.engine.stop()
        }
        runs[id] = nil
        outputStore.deleteChat(id)
    }

    func rename(_ session: AIChatSessionState, to title: String) {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        session.title = t
        runs[session.id]?.fallbackTitle = nil
        store.markChanged(session)
    }

    // MARK: Send

    /// Sends `text` in the scope's current chat (a draft becomes a new chat).
    /// Returns false when nothing was sent (empty text, turn already running).
    @discardableResult
    func send(_ text: String, scope: AISessionScope) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let key = scope.key
        let session: AIChatSessionState
        if let current = store.currentSession(for: key) {
            session = current
        } else {
            session = store.create(scope: scope)
            store.panelViews[key] = .session(session.id)
        }
        guard !session.isRunning else { return false }
        if session.scope.type == scope.type, session.scope.targetId == scope.targetId {
            session.scope.hostIds = scope.hostIds
        }
        let run = self.run(for: session)
        store.historyOpen = false

        // No provider / no model: keep the message, answer locally, send nothing (appendix F §2.12 step 7).
        guard let config = settings.activeProvider, !settings.effectiveModel.isEmpty else {
            session.messages.append(AIChatMessageState(AIChatMessage(role: .user, content: trimmed)))
            let note = AIChatMessageState(AIChatMessage(role: .assistant))
            note.addNotice(settings.activeProvider == nil ? .noProvider : .noModel)
            session.messages.append(note)
            setFallbackTitle(session, run: run, text: trimmed)
            store.markChanged(session)
            return true
        }
        let model = settings.effectiveModel
        run.config = config
        run.model = model
        run.client = makeClient(config: config, model: model, chatId: session.id, toolsDisabled: run.toolsDisabled)
        run.engine.replaceHistory(AIChatReplay.wireHistory(session.messages.map(\.snapshot)))
        guard run.engine.send(trimmed) else { return false }
        run.dedup.reset()
        outputStore.beginTurn(chatSessionId: session.id)
        setFallbackTitle(session, run: run, text: trimmed)
        store.markChanged(session)
        return true
    }

    private func setFallbackTitle(_ session: AIChatSessionState, run: Run, text: String) {
        guard AISessionTitle.isPlaceholder(session.title) else { return }
        let fallback = AISessionTitle.fallback(text)
        session.title = fallback
        run.fallbackTitle = fallback
    }

    private func makeClient(config: ProviderConfig, model: String, chatId: String, toolsDisabled: Bool) -> AIClient {
        let target = AIProviderResolver.resolve(config, model: model, apiKey: settings.apiKey(for: config.id),
                                                customHeaders: settings.customHeaders(for: config), chatSessionId: chatId)
        let advanced = (config.advancedParams ?? ProviderAdvancedParams()).clamped()
        let toolsOn = config.toolsEnabled != false && !toolsDisabled
        return AIClient(target: target, tools: toolsOn ? AIClient.defaultTools : [], advanced: advanced,
                        reasoningEffort: advanced.effectiveReasoningEffort())
    }

    // MARK: Stop (the single stop path, §6.4 rule 5)

    func stop(_ session: AIChatSessionState) async {
        guard let run = runs[session.id], session.isRunning else { return }
        run.flushStreams()
        // 1. Unfinished cards → cancelled.
        for m in session.messages where m.role == .assistant {
            for call in m.toolCalls where !call.status.isFinished { call.status = .cancelled }
        }
        // 2. Pending approvals resolve as cancelled (cards stop waiting).
        run.approvals.resolveAll(.cancelled)
        // 3. Running commands get ^C (not killed).
        run.runner.cancelAll()
        // 4. Cancel the turn and wait until the old loop has really exited.
        let task = run.engine.stop()
        await task?.value
        store.markChanged(session)
    }

    func decide(_ call: AIToolCallState, in session: AIChatSessionState, _ approval: Approval) {
        guard let id = call.approvalId, let run = runs[session.id] else { return }
        run.approvals.resolve(id, approval)
    }

    // MARK: Engine wiring

    func run(for session: AIChatSessionState) -> Run {
        if let r = runs[session.id] { return r }
        let engine = AIAgentEngine(complete: { _, _ in throw CancellationError() }, runTool: { _, _ in "" })
        let run = Run(engine: engine)
        engine.complete = { [weak run, weak session] messages, sink in
            guard let run, let client = run.client else { throw CancellationError() }
            let completion = try await client.complete(messages: messages, onEvent: sink)
            if completion.toolsWereDisabled, !run.toolsDisabled, session != nil {
                run.toolsDisabled = true
                run.toolsDisabledNoticePending = true
                if var c = run.client { c.tools = []; run.client = c }
            }
            return completion
        }
        engine.runTool = { [weak self, weak session, weak run] call, turn in
            guard let self, let session, let run else { return "" }
            return await self.handle(call, turn: turn, session: session, run: run)
        }
        engine.systemPrompt = { [weak self, weak session] in
            guard let self, let session else { return "" }
            return self.systemPrompt(for: session)
        }
        engine.onStreamEvent = { [weak self, weak session, weak run] event in
            guard let self, let session, let run else { return }
            self.stream(event, session: session, run: run)
        }
        engine.onAppend = { [weak self, weak session, weak run] message in
            guard let self, let session, let run else { return }
            self.mirror(message, session: session, run: run)
        }
        engine.onEvent = { [weak self, weak session, weak run] event in
            guard let self, let session, let run else { return }
            self.show(event, session: session, run: run)
        }
        engine.onRunningChange = { [weak self, weak session, weak run] running in
            guard let self, let session, let run else { return }
            session.isRunning = running
            if !running { self.turnEnded(session: session, run: run) }
        }
        runs[session.id] = run
        return run
    }

    /// The assistant message of the current step, created on its first delta.
    private func streamingMessage(_ session: AIChatSessionState, _ run: Run) -> AIChatMessageState {
        if let m = run.streaming, session.message(m.id) === m { return m }
        let m = AIChatMessageState(AIChatMessage(role: .assistant))
        m.isStreaming = true
        m.model = run.model
        m.providerId = run.config?.id
        session.messages.append(m)
        run.streaming = m
        run.thinkingStartedAt = nil
        run.textThrottle = AIStreamThrottle { [weak session, weak m] chunk in
            guard let session, let m, session.message(m.id) === m else { return }
            m.text += chunk
            m.revision += 1
        }
        run.thinkingThrottle = AIStreamThrottle { [weak session, weak m] chunk in
            guard let session, let m, session.message(m.id) === m else { return }
            m.thinking += chunk
            m.revision += 1
        }
        return m
    }

    private func endThinking(_ m: AIChatMessageState, _ run: Run) {
        guard let start = run.thinkingStartedAt else { return }
        run.thinkingThrottle?.flush()
        m.thinkingDurationMs = Int(Date().timeIntervalSince(start) * 1000)
        run.thinkingStartedAt = nil
    }

    private func stream(_ event: AIStreamEvent, session: AIChatSessionState, run: Run) {
        switch event {
        case .textDelta(let delta, _):
            let m = streamingMessage(session, run)
            endThinking(m, run)
            run.textThrottle?.append(delta)
        case .reasoningDelta(let delta, _):
            let m = streamingMessage(session, run)
            if run.thinkingStartedAt == nil {
                run.textThrottle?.flush()
                run.thinkingStartedAt = Date()
            }
            _ = m
            run.thinkingThrottle?.append(delta)
        case .toolCallStart:
            let m = streamingMessage(session, run)
            endThinking(m, run)
            run.flushStreams()
        default:
            break
        }
    }

    private func mirror(_ message: AIMessage, session: AIChatSessionState, run: Run) {
        switch message.role {
        case .user:
            session.messages.append(AIChatMessageState(AIChatMessage(wire: message)))
        case .assistant:
            run.flushStreams()
            let m: AIChatMessageState
            if let s = run.streaming, session.message(s.id) === s { m = s } else {
                m = AIChatMessageState(AIChatMessage(role: .assistant))
                m.model = run.model
                m.providerId = run.config?.id
                session.messages.append(m)
            }
            endThinking(m, run)
            let wire = AIChatMessage(wire: message)
            m.text = wire.content
            if let t = wire.thinking, !t.isEmpty { m.thinking = t }
            m.continuation = wire.continuation
            m.toolCalls = (wire.toolCalls ?? []).map { AIToolCallState(call: $0, run: nil) }
            m.isStreaming = false
            m.revision += 1
            if run.toolsDisabledNoticePending {
                m.addNotice(.toolsDisabled)
                run.toolsDisabledNoticePending = false
            }
            run.streaming = nil
        case .tool:
            let content = message.content ?? ""
            let isError = Self.isErrorResult(content)
            var saved = AIChatMessage(wire: message)
            saved.toolResults = [AIToolResult(toolCallId: message.toolCallId ?? "", content: content, isError: isError)]
            session.messages.append(AIChatMessageState(saved))
            if let id = message.toolCallId, let call = session.toolCall(id), !call.status.isFinished {
                if content == AIToolHistory.cancelledBeforeApproval || content == AIToolHistory.cancelledWhileRunning {
                    call.status = .cancelled
                } else if isError {
                    call.status = .failed
                    call.detail = call.detail ?? Self.errorText(content)
                } else {
                    call.status = .completed
                }
            }
        case .system:
            break
        }
        store.markChanged(session)
    }

    static func isErrorResult(_ content: String) -> Bool {
        guard content.hasPrefix("{"), let data = content.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return obj["error"] != nil
    }

    static func errorText(_ content: String) -> String? {
        guard let data = content.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj["error"] as? String
    }

    /// The last assistant message of the session (for notices of this turn).
    private func lastAssistant(_ session: AIChatSessionState) -> AIChatMessageState? {
        guard let last = session.messages.last(where: { $0.role == .assistant }),
              let lastUser = session.messages.lastIndex(where: { $0.role == .user }),
              let index = session.messages.firstIndex(where: { $0 === last }), index > lastUser else { return nil }
        return last
    }

    private func noticeRow(_ session: AIChatSessionState, _ run: Run) -> AIChatMessageState {
        let m = AIChatMessageState(AIChatMessage(role: .assistant))
        m.model = run.model
        m.providerId = run.config?.id
        session.messages.append(m)
        return m
    }

    /// Drops the current step's placeholder when nothing arrived.
    private func discardEmptyPlaceholder(_ session: AIChatSessionState, _ run: Run) {
        run.flushStreams()
        guard let m = run.streaming else { return }
        m.isStreaming = false
        if m.text.isEmpty && m.thinking.isEmpty && m.toolCalls.isEmpty {
            session.messages.removeAll { $0 === m }
        }
        run.streaming = nil
    }

    private func show(_ event: AIAgentEngine.Event, session: AIChatSessionState, run: Run) {
        switch event {
        case .assistant:
            break   // already mirrored by onAppend
        case .emptyReply(let reason):
            discardEmptyPlaceholder(session, run)
            let m = noticeRow(session, run)
            m.addNotice(.emptyReply)
            if reason == "length" { m.addNotice(.truncated) }
            if reason == "content_filter" { m.addNotice(.contentFiltered) }
        case .truncated:
            (lastAssistant(session) ?? noticeRow(session, run)).addNotice(.truncated)
        case .contentFiltered:
            (lastAssistant(session) ?? noticeRow(session, run)).addNotice(.contentFiltered)
        case .tooManySteps:
            (lastAssistant(session) ?? noticeRow(session, run)).iterationLimit = run.engine.maxSteps
        case .failed(let message):
            discardEmptyPlaceholder(session, run)
            let m = noticeRow(session, run)
            m.errorInfo = run.engine.lastFailure ?? AIErrorInfo(kind: .unknown, message: message, retryable: false)
        }
        store.markChanged(session)
    }

    private func turnEnded(session: AIChatSessionState, run: Run) {
        // Stopped mid-stream: keep what arrived (no error, §6.4 rule 9), drop an empty placeholder.
        discardEmptyPlaceholder(session, run)
        if let usage = run.engine.lastTurnUsage, let last = lastAssistant(session), last.errorInfo == nil {
            last.usage = usage
        }
        store.markChanged(session)
        generateTitle(session, run: run)
        AccessibilityNotification.Announcement(String(localized: "Catty Agent replied")).post()
    }

    // MARK: Titles (appendix E §3)

    private func generateTitle(_ session: AIChatSessionState, run: Run) {
        guard settings.autoLLMTitle, run.titleTask == nil, let fallback = run.fallbackTitle, session.title == fallback,
              let config = run.config, !run.model.isEmpty else { return }
        let input = AISessionTitle.openingInput(session.messages.filter { $0.role == .user }.map(\.text))
        guard !input.isEmpty else { return }
        let lang = app.settings.language == "system" ? (Locale.preferredLanguages.first ?? "en") : app.settings.language
        let model = run.model
        let reasons = AISessionTitle.modelLikelyReasons(model)
        let target = AIProviderResolver.resolve(config, model: model, apiKey: settings.apiKey(for: config.id),
                                                customHeaders: settings.customHeaders(for: config))
        var client = AIClient(target: target, tools: [],
                              advanced: ProviderAdvancedParams(maxTokens: reasons ? 1536 : 64, temperature: reasons ? nil : 0),
                              timeouts: AITimeouts(idle: 20, total: 30))
        client.maxRetries = 0
        let messages = [AIMessage(role: .system, content: AISessionTitle.systemPrompt(languageLabel: AISessionTitle.languageLabel(lang))),
                        AIMessage(role: .user, content: input)]
        run.titleTask = Task { [weak self, weak session, weak run] in
            let completion = try? await client.complete(messages: messages)
            guard let self, let session, let run else { return }
            run.titleTask = nil
            run.fallbackTitle = nil
            guard !Task.isCancelled, let text = completion?.message.content else { return }
            let title = AISessionTitle.normalize(text, fallback: fallback)
            // The user's own rename wins.
            if session.title == fallback, title != fallback {
                session.title = title
                self.store.markChanged(session)
            }
        }
    }
}
