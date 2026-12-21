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
    enum Approval: Sendable, Equatable {
        case run
        case typeIntoTerminal
        case reject
        case cancelled
        case timedOut
        /// Always allow: hostOnly = save for this host only (hostId set);
        /// false = every host (hostId nil).
        case always(hostOnly: Bool)
    }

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
        /// Auto-compaction summary of a stable earlier prefix. Cached across
        /// steps and turns: `autoCompactCoveredCount` messages of the
        /// conversation (system prompt excluded) are replaced by it.
        var autoCompactSummary: String?
        var autoCompactPrefixHash: String?
        var autoCompactCoveredCount = 0
        /// Number of persisted conversation messages before the current turn
        /// started; messages after it belong to this turn and are never
        /// folded into the auto summary.
        var turnBaseMessageCount = 0
        /// Running `/compact` summary task (cancelled by stop / delete).
        var compactTask: Task<Void, Never>?
        /// Background jobs started by terminal_start (jobId → job).
        var backgroundJobs: [String: PTYBackgroundJob] = [:]

        init(engine: AIAgentEngine) { self.engine = engine }

        func flushStreams() {
            textThrottle?.flush()
            thinkingThrottle?.flush()
        }
    }

    private unowned let app: AppModel
    /// Full text of truncated tool results (`tool_output_read`), keyed by chat id.
    let outputStore = ToolOutputStore()
    /// Per-string limit of tool results sent to the model (Settings → Security, default 24 000).
    var toolOutputMaxChars: Int {
        get { settings.toolOutputMaxChars }
        set { settings.toolOutputMaxChars = ToolResultFitter.normalizedMaxChars(newValue) }
    }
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
            run.compactTask?.cancel()
            run.textThrottle?.cancel()
            run.thinkingThrottle?.cancel()
            // Release every background job now: stopping only sends ^C and the
            // monitor would be gone with the run, leaving `aiExecActive` stuck.
            for job in run.backgroundJobs.values { job.abandon() }
            run.backgroundJobs.removeAll()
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

    /// Removes the last user turn (from the last user message onward) and
    /// returns its text so the composer can restore it (appendix F §2.1).
    @discardableResult
    func undoLastTurn(session: AIChatSessionState) -> String? {
        guard !session.isRunning else { return nil }
        guard runs[session.id]?.compactTask == nil else { return nil }
        guard let index = session.messages.lastIndex(where: { $0.role == .user }) else { return nil }
        let text = session.messages[index].text
        let removedIds = Set(session.messages[index...].map(\.id))
        session.messages.removeSubrange(index...)
        if var compaction = session.compaction {
            let removedCompacted = compaction.compactedMessageIds.contains { removedIds.contains($0) }
            if removedCompacted {
                // The summary contains content that was just undone: drop it
                // so the model no longer sees the removed turn in any form.
                session.compaction = nil
            } else {
                let remaining = Set(session.messages.map(\.id))
                compaction.compactedMessageIds = compaction.compactedMessageIds.filter { remaining.contains($0) }
                session.compaction = compaction.compactedMessageIds.isEmpty ? nil : compaction
            }
        }
        let notice = AIChatMessageState(AIChatMessage(role: .assistant))
        notice.addNotice(.undone)
        session.messages.append(notice)
        if let run = runs[session.id] {
            // The automatic summary may cover the undone turn (or a prefix
            // longer than the history now is): rebuild it on the next request.
            run.autoCompactSummary = nil
            run.autoCompactPrefixHash = nil
            run.autoCompactCoveredCount = 0
            updateContextUsage(session: session, run: run)
        }
        store.markChanged(session)
        return text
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
        let run = self.run(for: session)
        guard run.compactTask == nil else { return false }
        if session.scope.type == scope.type, session.scope.targetId == scope.targetId {
            session.scope.hostIds = scope.hostIds
        }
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
        run.engine.maxSteps = settings.maxIterations
        let base = AIChatReplay.wireHistory(session.messages.map(\.snapshot), compaction: session.compaction)
        run.turnBaseMessageCount = base.filter { $0.role != .system }.count
        // Hand the same compacted history to the engine that the usage ring counts.
        run.engine.replaceHistory(base)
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
        // The thinking chip is a global preference. Resolve it against the
        // current model: a model with no reasoning support sends no effort at
        // all (avoids HTTP 400 and a hidden chip the user cannot clear).
        let effort = CattyReasoning.effectiveEffort(provider: config, model: model, chip: settings.thinkingEffort)
        let timeouts = AITimeouts(idle: TimeInterval(settings.responseIdleTimeout), total: AITimeouts().total)
        return AIClient(target: target, tools: toolsOn ? AIClient.defaultTools : [], advanced: advanced,
                        reasoningEffort: effort, timeouts: timeouts)
    }

    // MARK: Stop (the single stop path, §6.4 rule 5)

    func stop(_ session: AIChatSessionState) async {
        guard let run = runs[session.id] else { return }
        run.compactTask?.cancel()
        run.compactTask = nil
        guard session.isRunning else { return }
        run.flushStreams()
        // 1. Unfinished cards → cancelled.
        for m in session.messages where m.role == .assistant {
            for call in m.toolCalls where !call.status.isFinished { call.status = .cancelled }
        }
        // 2. Pending approvals resolve as cancelled (cards stop waiting).
        run.approvals.resolveAll(.cancelled)
            // 3. Running commands get ^C (not killed).
        run.runner.cancelAll()
        // 3b. Background jobs get ^C too and release their session lock.
        for job in run.backgroundJobs.values { job.requestStop() }
        // 4. Cancel the turn and wait until the old loop has really exited.
        let task = run.engine.stop()
        await task?.value
        store.markChanged(session)
    }

    func decide(_ call: AIToolCallState, in session: AIChatSessionState, _ approval: Approval) {
        guard let id = call.approvalId, let run = runs[session.id] else { return }
        run.approvals.resolve(id, approval)
    }

    /// Whether the approval card may offer "Type into Terminal": only tools
    /// that execute a single shell command (typing is just an alternative way
    /// to run that command, never a trigger for terminal_start / snippets_run
    /// or a non-command action).
    func supportsTypeIntoTerminal(_ call: AIToolCallState) -> Bool {
        guard call.command != nil else { return false }
        return call.name == CattyTools.terminalExecute.name
    }
    /// The user is looking at the card: reset the idle timeout (never past the hard deadline).
    func touchApproval(_ call: AIToolCallState, in session: AIChatSessionState) {
        guard let id = call.approvalId, let run = runs[session.id] else { return }
        run.approvals.touch(id, outcome: .timedOut)
    }

    /// Saves "always allow" grants for an approved call.
    func saveGrants(for call: AIToolCallState, hostOnly: Bool, command explicitCommand: String? = nil,
                    skipShellRules: Bool = false) {
        let hostId = hostOnly ? call.approvalHostId : nil
        // A local session has no host id: never silently widen "this host" to every host.
        if hostOnly && (hostId ?? "").isEmpty { return }
        guard let spec = CattyTools.spec(named: call.name) else { return }
        let command = explicitCommand ?? call.command
        let grants = PermissionGrants.makeGrants(
            capabilityId: spec.capabilityId, command: command, hostId: hostId, skipShellRules: skipShellRules,
            disabled: settings.disabledBlockBuiltIns, userRules: settings.userBlockRules)
        guard !grants.isEmpty else { return }
        var merged = settings.permissionGrants
        // Replace an identical rule instead of duplicating it.
        for g in grants {
            merged.removeAll { $0.capabilityId == g.capabilityId && $0.hostId == g.hostId && $0.commandPattern == g.commandPattern }
            merged.append(g)
        }
        settings.permissionGrants = merged
    }

    // MARK: Engine wiring

    func run(for session: AIChatSessionState) -> Run {
        if let r = runs[session.id] { return r }
        let engine = AIAgentEngine(complete: { _, _ in throw CancellationError() }, runTool: { _, _ in "" })
        let run = Run(engine: engine)
        engine.complete = { [weak self, weak session, weak run] messages, sink in
            guard let self, let run, let client = run.client else { throw CancellationError() }
            let prepared = await self.prepareRequest(messages, session: session, run: run)
            do {
                let completion = try await client.complete(messages: prepared, onEvent: sink)
                if completion.toolsWereDisabled, !run.toolsDisabled, session != nil {
                    run.toolsDisabled = true
                    run.toolsDisabledNoticePending = true
                    if var c = run.client { c.tools = []; run.client = c }
                }
                if let session { self.updateContextUsage(session: session, run: run) }
                return completion
            } catch let error as AIProviderError where error.status == 413 {
                // HTTP 413: emergency-compress the payload and retry once (appendix E §4.11).
                guard !Task.isCancelled else { throw error }
                let compressed = AIContextCompaction.emergencyCompress(prepared)
                let completion = try await client.complete(messages: compressed, onEvent: sink)
                if let session { self.updateContextUsage(session: session, run: run) }
                return completion
            }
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
        updateContextUsage(session: session, run: run)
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
        updateContextUsage(session: session, run: run)
        store.markChanged(session)
        generateTitle(session, run: run)
        AccessibilityNotification.Announcement(String(localized: "Catty Agent replied")).post()
    }

    // MARK: Context (appendix E §4)

    /// Refreshes the estimated context usage shown by the composer ring.
    func updateContextUsage(session: AIChatSessionState, run: Run) {
        guard let config = run.config, !run.model.isEmpty else { session.contextUsage = nil; return }
        let window = AIContextBudget.contextWindow(for: config, model: run.model)
        let maxOut = config.advancedParams?.maxTokens ?? AIContextCompaction.defaultMaxOutputTokens
        let history = AIChatReplay.wireHistory(session.messages.map(\.snapshot), compaction: session.compaction)
        let budget = AIContextBudgetConfig(contextWindow: window, maxOutputTokens: maxOut)
        session.contextUsage = AIContextBudget.estimateUsage(
            messages: history, systemPrompt: systemPrompt(for: session),
            tools: CattyTools.all.map(\.wireSpec), providerId: config.providerId.rawValue, config: budget)
    }

    /// Request-side preparation: very long user inputs are moved to the output
    /// store, and an over-budget conversation gets a request-only summary of an
    /// earlier stable prefix (the next step reuses the same summary).
    func prepareRequest(_ messages: [AIMessage], session: AIChatSessionState?, run: Run) async -> [AIMessage] {
        var out = messages
        if let session {
            for i in out.indices where out[i].role == .user {
                guard let content = out[i].content, content.count > 25_000 else { continue }
                // Same content on later requests reuses its handle instead of
                // piling duplicates into the store.
                let handle = outputStore.storeIfAbsent(chatSessionId: session.id, capabilityId: "user.input", content: content)
                out[i].content = AIContextCompaction.fitLargeUserInput(content, handleId: handle).text
            }
        }
        guard let config = run.config, !run.model.isEmpty else { return out }
        let window = AIContextBudget.contextWindow(for: config, model: run.model)
        let maxOut = config.advancedParams?.maxTokens ?? AIContextCompaction.defaultMaxOutputTokens
        let thresholds = AIContextThresholds.compute(AIContextBudgetConfig(contextWindow: window, maxOutputTokens: maxOut))
        // Estimate the real request: messages (system included) + tool schemas.
        let estimate = AIContextBudget.estimateUsage(
            messages: out, systemPrompt: "", tools: CattyTools.all.map(\.wireSpec),
            providerId: config.providerId.rawValue,
            config: AIContextBudgetConfig(contextWindow: window, maxOutputTokens: maxOut)).inputTokens
        guard estimate >= thresholds.threshold else { return out }
        let system = Array(out.prefix { $0.role == .system })
        let conversation = Array(out.dropFirst(system.count))
        let protectRecent = AIContextCompaction.defaultProtectRecentMessages
        // Only messages that existed before this turn are summarized, so the
        // prefix stays stable across steps and the current turn's tool work is
        // never dropped from the request.
        let stableCount = min(run.turnBaseMessageCount, conversation.count)
        var split = 0
        if let s = AIContextCompaction.safeSplitIndex(Array(conversation.prefix(stableCount)), protectRecent: protectRecent) {
            split = s
        }
        // Reuse a cached summary for an unchanged prefix (covers later steps
        // and later turns without another model call). The cached prefix must
        // still end before this turn: undo can make the history shorter than
        // a prefix covered earlier.
        let cachedCovered = min(run.autoCompactCoveredCount, conversation.count)
        if cachedCovered > 0, cachedCovered <= stableCount, let cached = run.autoCompactSummary {
            let covered = AIContextCompaction.formatMessagesForCompaction(Array(conversation.prefix(cachedCovered)))
            if TextCompression.fnv1a(covered) == run.autoCompactPrefixHash, cachedCovered >= split {
                let rest = Array(conversation[cachedCovered...])
                return system + AIContextCompaction.compactedPrefixMessages(summary: cached) + rest
            }
        }
        guard split > 0 else { return out }
        // Never summarize this turn's own messages (the user's request and the
        // current tool work): the covered prefix ends at the turn base.
        let coveredCount = min(max(split, min(run.autoCompactCoveredCount, stableCount)), stableCount)
        guard coveredCount > 0 else { return out }
        // The tail must not start with an orphaned tool result: back up to a
        // safe split point so the call and its results stay together.
        let safeCount = safeAutoCompactPrefix(conversation, upTo: coveredCount)
        guard safeCount > 0 else { return out }
        let head = Array(conversation[..<safeCount])
        let tail = Array(conversation[safeCount...])
        let formatted = AIContextCompaction.formatMessagesForCompaction(head)
        let hash = TextCompression.fnv1a(formatted)
        let summary: String
        if run.autoCompactPrefixHash == hash, let cached = run.autoCompactSummary {
            summary = cached
        } else if let fresh = await summarizeHistory(formatted, config: config, model: run.model), !fresh.isEmpty {
            run.autoCompactSummary = fresh
            run.autoCompactPrefixHash = hash
            run.autoCompactCoveredCount = safeCount
            summary = fresh
        } else {
            return out
        }
        return system + AIContextCompaction.compactedPrefixMessages(summary: summary) + tail
    }

    /// Largest safe split index `<= limit` for an automatic summary: the tail
    /// may not start with a tool result, and may not start right after an
    /// assistant message that still has tool calls.
    private func safeAutoCompactPrefix(_ conversation: [AIMessage], upTo limit: Int) -> Int {
        var cut = max(0, min(limit, conversation.count))
        while cut > 0, cut < conversation.count, conversation[cut].role == .tool { cut -= 1 }
        while cut > 0, conversation[cut - 1].role == .assistant, conversation[cut - 1].hasToolCalls { cut -= 1 }
        return cut
    }

    /// Calls the current model (no tools, temperature 0, 90 s) for a context summary.
    private func summarizeHistory(_ formatted: String, config: ProviderConfig, model: String,
                                  previousSummary: String? = nil) async -> String? {
        let target = AIProviderResolver.resolve(config, model: model, apiKey: settings.apiKey(for: config.id),
                                                customHeaders: settings.customHeaders(for: config))
        var client = AIClient(target: target, tools: [],
                              advanced: ProviderAdvancedParams(maxTokens: AIContextCompaction.summaryMaxOutputTokens, temperature: 0),
                              timeouts: AITimeouts(idle: 90, total: 90))
        client.maxRetries = 0
        var history = formatted
        if let previousSummary, !previousSummary.isEmpty {
            history = "[Previous conversation summary]\n\n\(previousSummary)\n\n\(formatted)"
        }
        let messages = [
            AIMessage(role: .system, content: AIContextCompaction.systemPrompt),
            AIMessage(role: .user, content: AIContextCompaction.summarizePrompt(history: history)),
        ]
        let completion = try? await client.complete(messages: messages)
        let text = completion?.message.content?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }

    /// `/compact`: summarizes earlier messages in a cancellable task and
    /// persists the replacement pair (the panel keeps showing the original
    /// messages).
    func compact(session: AIChatSessionState) {
        guard !session.isRunning else { return }
        let run = self.run(for: session)
        run.compactTask?.cancel()
        run.compactTask = Task { [weak self, weak session] in
            guard let self, let session else { return }
            await self.runCompact(session, run: run)
        }
    }

    private func runCompact(_ session: AIChatSessionState, run: Run) async {
        defer { run.compactTask = nil }
        guard !Task.isCancelled, store.sessions[session.id] === session else { return }
        guard let config = settings.activeProvider, !settings.effectiveModel.isEmpty else { return }
        let model = settings.effectiveModel
        let snapshots = session.messages.map(\.snapshot)
        let existingIds = Set(session.compaction?.compactedMessageIds ?? [])
        guard let split = AIChatReplay.compactionSplitIndex(snapshots, protectRecent: 10, skipping: existingIds) else { return }
        let head = snapshots[..<split].filter { !existingIds.contains($0.id) }
        guard !head.isEmpty else { return }
        let wireHead = AIChatReplay.wireHistory(Array(head))
        let formatted = AIContextCompaction.formatMessagesForCompaction(wireHead)
        guard let summary = await summarizeHistory(formatted, config: config, model: model,
                                                   previousSummary: session.compaction?.summary) else {
            // Cancelled or the chat was deleted while summarizing: write nothing.
            guard !Task.isCancelled, store.sessions[session.id] === session else { return }
            let m = noticeRow(session, run)
            m.errorInfo = AIErrorInfo(kind: .unknown, message: String(localized: "Could not compact the conversation."), retryable: true)
            store.markChanged(session)
            return
        }
        guard !Task.isCancelled, store.sessions[session.id] === session else { return }
        var ids = existingIds
        for m in head { ids.insert(m.id) }
        session.compaction = AIContextCompactionRecord(summary: summary, compactedMessageIds: Array(ids), createdAt: Date())
        // Any auto-compaction prefix cached for this chat predates the new
        // compaction record; drop it so the next turn rebuilds from it.
        run.autoCompactSummary = nil
        run.autoCompactPrefixHash = nil
        run.autoCompactCoveredCount = 0
        let m = noticeRow(session, run)
        m.addNotice(.compacted)
        updateContextUsage(session: session, run: run)
        store.markChanged(session)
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
