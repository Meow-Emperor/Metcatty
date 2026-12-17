// Metcatty — GPL-3.0-or-later.
// Catty Agent turn loop (docs/ai/netcatty-catty-spec.md §6.4, fixes D-03).
//
// Rules:
// - One turn at a time. Each turn has a `generation`; after every `await`
//   and before every write the loop checks `isCurrent`, so a stopped or
//   replaced turn can never touch the history, the UI or `isRunning`.
// - `stop()` is the single stop path: cancel the task, cancel pending
//   approvals, record "cancelled" results for unanswered tool calls, clear the
//   running state. It is synchronous, so `reset()` and an immediate `send()`
//   see a consistent history; the returned task can be awaited to know when
//   the old loop has actually exited.
// - The history is repaired before every request, and the system prompt is
//   rebuilt for every request instead of being stored in the history.
import Foundation

/// Sendable weak reference used by the stream sink.
private final class WeakEngine: Sendable {
    nonisolated(unsafe) weak var engine: AIAgentEngine?
    init(_ engine: AIAgentEngine) { self.engine = engine }
}

@MainActor
public final class AIAgentEngine {
    /// Identifies one turn. Tool handlers pass it back to `isCurrent`.
    public struct Turn: Hashable, Sendable {
        public let generation: UUID
    }

    public enum Event: Sendable, Equatable {
        /// Visible assistant text.
        case assistant(String)
        /// The model returned neither text nor tool calls.
        case emptyReply(finishReason: String?)
        /// `finish_reason` was "length".
        case truncated
        /// `finish_reason` was "content_filter".
        case contentFiltered
        /// The loop hit `maxSteps`.
        case tooManySteps
        /// A real failure (never emitted for cancellation).
        case failed(String)
    }

    public typealias Complete = @MainActor ([AIMessage], _ stream: @escaping AIClient.EventSink) async throws -> AICompletion
    public typealias RunTool = @MainActor (AIToolCall, Turn) async -> String

    public var maxSteps = 16
    public var systemPrompt: @MainActor () -> String = { "" }
    public var complete: Complete
    public var runTool: RunTool
    public var onEvent: @MainActor (Event) -> Void = { _ in }
    /// Live model output of the current step (text / reasoning deltas, tool-call starts).
    /// Only events of the current turn are forwarded.
    public var onStreamEvent: @MainActor (AIStreamEvent) -> Void = { _ in }
    public var onRunningChange: @MainActor (Bool) -> Void = { _ in }
    /// Every message appended to the history (user, assistant replies, tool
    /// results, results synthesized by `stop()`), in order. The app mirrors
    /// them into the persisted chat.
    public var onAppend: @MainActor (AIMessage) -> Void = { _ in }
    /// Classified error of the last `.failed` event.
    public private(set) var lastFailure: AIErrorInfo?
    /// Usage accumulated over all steps of the last turn.
    public private(set) var lastTurnUsage: AIUsage?

    /// Conversation without the system prompt.
    public private(set) var history: [AIMessage] = []
    public private(set) var isRunning = false {
        didSet { if oldValue != isRunning { onRunningChange(isRunning) } }
    }

    private var active: (turn: Turn, task: Task<Void, Never>)?
    /// Tool calls of the current turn that started executing (vs. still awaiting approval).
    private var executingCallIds: Set<String> = []

    public init(complete: @escaping Complete, runTool: @escaping RunTool) {
        self.complete = complete
        self.runTool = runTool
    }

    // MARK: Public API

    /// Starts a turn. Returns false (and changes nothing) while a turn is active.
    @discardableResult
    public func send(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard active == nil, !trimmed.isEmpty else { return false }
        appendHistory(AIMessage(role: .user, content: trimmed))
        let turn = Turn(generation: UUID())
        executingCallIds = []
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runTurn(turn)
        }
        active = (turn, task)
        isRunning = true
        return true
    }

    /// True while `turn` is the active, non-cancelled turn.
    public func isCurrent(_ turn: Turn) -> Bool {
        !Task.isCancelled && active?.turn == turn
    }

    /// Tool handlers call this right before a command starts executing, so a
    /// stop records "cancelled while running" instead of "before approving".
    public func noteToolExecuting(_ callId: String, turn: Turn) {
        guard active?.turn == turn else { return }
        executingCallIds.insert(callId)
    }

    /// Stops the active turn. Returns the old task (await it to know the old
    /// loop has exited), or nil when nothing was running.
    @discardableResult
    public func stop() -> Task<Void, Never>? {
        guard let handle = active else { return nil }
        active = nil
        handle.task.cancel()
        let executing = executingCallIds
        executingCallIds = []
        for id in AIToolHistory.openToolCallIds(in: history) {
            let text = executing.contains(id) ? AIToolHistory.cancelledWhileRunning : AIToolHistory.cancelledBeforeApproval
            appendHistory(AIMessage(role: .tool, content: text, toolCallId: id))
        }
        isRunning = false
        return handle.task
    }

    /// Replaces the history (e.g. with one rebuilt from a saved chat).
    /// Returns false while a turn is active.
    @discardableResult
    public func replaceHistory(_ messages: [AIMessage]) -> Bool {
        guard active == nil else { return false }
        history = messages
        return true
    }

    private func appendHistory(_ message: AIMessage) {
        history.append(message)
        onAppend(message)
    }

    private func fail(_ info: AIErrorInfo) {
        lastFailure = info
        onEvent(.failed(info.message))
    }

    /// Stops and clears the conversation.
    @discardableResult
    public func reset() -> Task<Void, Never>? {
        let task = stop()
        history = []
        return task
    }

    /// The messages sent for the next request: fresh system prompt + repaired history.
    public func requestMessages() -> [AIMessage] {
        let prompt = systemPrompt()
        let head = prompt.isEmpty ? [] : [AIMessage(role: .system, content: prompt)]
        return head + AIToolHistory.repair(history)
    }

    // MARK: Loop

    private func runTurn(_ turn: Turn) async {
        defer {
            if active?.turn == turn {
                active = nil
                executingCallIds = []
                isRunning = false
            }
        }
        lastTurnUsage = nil
        lastFailure = nil
        let box = WeakEngine(self)
        let sink: AIClient.EventSink = { event in
            await MainActor.run {
                guard let engine = box.engine, engine.active?.turn == turn else { return }
                engine.onStreamEvent(event)
            }
        }
        do {
            for _ in 0..<maxSteps {
                guard isCurrent(turn) else { return }
                history = AIToolHistory.repair(history)
                let completion = try await complete(requestMessages(), sink)
                guard isCurrent(turn) else { return }
                if let usage = completion.usage { lastTurnUsage = lastTurnUsage?.adding(usage) ?? usage }

                var reply = completion.message
                reply.role = .assistant
                let text = (reply.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !reply.hasToolCalls && text.isEmpty {
                    // Never store an empty assistant message (D-10, D-21).
                    onEvent(.emptyReply(finishReason: completion.finishReason))
                    return
                }
                appendHistory(reply)
                if !text.isEmpty { onEvent(.assistant(text)) }

                guard let calls = reply.toolCalls, !calls.isEmpty else {
                    switch completion.finishReason {
                    case "length": onEvent(.truncated)
                    case "content_filter": onEvent(.contentFiltered)
                    default: break
                    }
                    return
                }
                for call in calls {
                    guard isCurrent(turn) else { return }
                    let result = await runTool(call, turn)
                    guard isCurrent(turn) else { return }
                    executingCallIds.remove(call.id)
                    appendHistory(AIMessage(role: .tool, content: result, toolCallId: call.id))
                }
            }
            if isCurrent(turn) { onEvent(.tooManySteps) }
        } catch let failure as AIStreamFailure {
            // Error after output: keep the text that arrived (without unfinished tool calls).
            guard isCurrent(turn) else { return }
            let text = (failure.partial.message.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                var partial = failure.partial.message
                partial.toolCalls = nil
                appendHistory(partial)
                onEvent(.assistant(text))
            }
            fail(AIErrorClassifier.classify(failure.error))
        } catch {
            // Errors of a stopped/replaced turn (incl. URLError.cancelled) are not shown (D-11).
            guard isCurrent(turn), !AIClient.isCancellation(error) else { return }
            fail(AIErrorClassifier.classify(error))
        }
    }
}
