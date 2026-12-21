// Metcatty — GPL-3.0-or-later.
// Observable chat state for the panel (docs/ai/netcatty-catty-spec.md §3.4,
// §9.3; docs/ai/spec-appendix-ui.md §6.2). Granularity follows "what
// changes": a session, a message and a tool call are separate objects, so
// while streaming only the last assistant message is invalidated. Each class
// converts to / from its Codable counterpart in MetcattyCore (AIChatModels).
import Foundation
import MetcattyCore
import Observation

@MainActor
@Observable
final class AIToolCallState: Identifiable {
    let id: String
    let name: String
    var arguments: String
    @ObservationIgnored var replay: ProviderReplay?
    var status: AIToolRunStatus
    var target: String?
    /// Frozen when the card starts waiting for approval (never replaced while reviewing).
    var command: String?
    var output: String?
    var exitCode: Int?
    var invisible = false
    var detail: String?
    var warning: String?
    /// Human-readable description of a non-command tool action (approval card).
    var summary: String?
    /// Key in the session's ApprovalBroker while waiting.
    @ObservationIgnored var approvalId: UUID?
    /// Whether the approval card may offer "Always allow" (stage 5).
    var canAlwaysAllow = false
    /// Whether the target has a host id (offers "this host" scope).
    var hasApprovalHost = false
    /// Host id of the target session (nil for local terminals), used when saving grants.
    @ObservationIgnored var approvalHostId: String?
    /// Session id of the target (used by non-command tools).
    @ObservationIgnored var approvalSessionId: String?

    init(call: AIChatToolCall, run: AIToolRunInfo?) {
        id = call.id; name = call.name; arguments = call.arguments; replay = call.replay
        status = run?.status ?? .queued
        target = run?.target; command = run?.command; output = run?.output; exitCode = run?.exitCode
        invisible = run?.invisible ?? false; detail = run?.detail; warning = run?.warning
        summary = run?.summary
        // A card left waiting / running by an earlier run of the app.
        if !status.isFinished, run != nil { status = .interrupted }
    }

    var call: AIChatToolCall { AIChatToolCall(id: id, name: name, arguments: arguments, replay: replay) }

    var runInfo: AIToolRunInfo {
        AIToolRunInfo(status: status, target: target, command: command, output: output, exitCode: exitCode,
                      invisible: invisible ? true : nil, detail: detail, warning: warning, summary: summary)
    }

    /// The command shown in the card header: only the frozen command set by the
    /// tool handler. Never read `arguments["command"]` (a model could add a
    /// fake `command` field to a non-command tool call and spoof the card).
    var displayCommand: String? { command }
}

@MainActor
@Observable
final class AIChatMessageState: Identifiable {
    let id: String
    let role: AIChatMessage.Role
    var text: String
    var thinking: String
    var thinkingDurationMs: Int?
    var toolCalls: [AIToolCallState]
    var usage: AIUsage?
    var timestamp: Date
    var model: String?
    var providerId: String?
    var iterationLimit: Int?
    var errorInfo: AIErrorInfo?
    var notices: [AIChatNotice]
    /// Receiving stream deltas right now.
    var isStreaming = false
    @ObservationIgnored var continuation: AIProviderContinuation?
    @ObservationIgnored var toolResults: [AIToolResult]
    /// Bumped on every flush; the message list follows content height with it.
    var revision = 0

    init(_ m: AIChatMessage) {
        id = m.id; role = m.role; text = m.content; thinking = m.thinking ?? ""
        thinkingDurationMs = m.thinkingDurationMs
        toolCalls = (m.toolCalls ?? []).map { AIToolCallState(call: $0, run: m.toolRuns?[$0.id]) }
        usage = m.usage; timestamp = m.timestamp; model = m.model; providerId = m.providerId
        iterationLimit = m.iterationLimit; errorInfo = m.errorInfo; notices = m.notices ?? []
        continuation = m.continuation; toolResults = m.toolResults ?? []
    }

    var snapshot: AIChatMessage {
        var m = AIChatMessage(id: id, role: role, content: text, timestamp: timestamp)
        m.thinking = thinking.isEmpty ? nil : thinking
        m.thinkingDurationMs = thinkingDurationMs
        m.continuation = continuation
        if !toolCalls.isEmpty {
            m.toolCalls = toolCalls.map(\.call)
            m.toolRuns = Dictionary(uniqueKeysWithValues: toolCalls.map { ($0.id, $0.runInfo) })
        }
        m.toolResults = toolResults.isEmpty ? nil : toolResults
        m.usage = usage; m.model = model; m.providerId = providerId
        m.iterationLimit = iterationLimit; m.errorInfo = errorInfo
        m.notices = notices.isEmpty ? nil : notices
        return m
    }

    /// Shown in the list (tool messages are folded into their tool-call cards).
    var isVisible: Bool {
        switch role {
        case .user: true
        case .assistant: !text.isEmpty || !thinking.isEmpty || !toolCalls.isEmpty || errorInfo != nil
            || !notices.isEmpty || iterationLimit != nil || isStreaming
        case .tool, .system: false
        }
    }

    func addNotice(_ notice: AIChatNotice) {
        if !notices.contains(notice) { notices.append(notice) }
    }
}

@MainActor
@Observable
final class AIChatSessionState: Identifiable {
    let id: String
    var title: String
    var scope: AISessionScope
    var messages: [AIChatMessageState]
    let createdAt: Date
    var updatedAt: Date
    /// A turn is active (per chat, never global — spec §6.4 rule 4).
    var isRunning = false
    /// Approval cards currently waiting in this chat.
    var pendingApprovals = 0
    /// `/compact` summary replacing older messages on the wire.
    var compaction: AIContextCompactionRecord?
    /// Estimated context usage shown by the ring (nil until a turn has run).
    var contextUsage: AIContextUsage?

    init(_ s: AIChatSession) {
        id = s.id; title = s.title; scope = s.scope; createdAt = s.createdAt; updatedAt = s.updatedAt
        messages = s.messages.map(AIChatMessageState.init)
        compaction = s.contextCompaction
    }

    var snapshot: AIChatSession {
        AIChatSession(id: id, title: title, scope: scope, messages: messages.map(\.snapshot),
                      createdAt: createdAt, updatedAt: updatedAt, contextCompaction: compaction)
    }

    var lastMessageAt: Date { messages.last?.timestamp ?? updatedAt }

    /// All writes locate their target by id; a missing id (deleted / replaced) is a no-op (§6.4 rule 3).
    func message(_ id: String) -> AIChatMessageState? { messages.first { $0.id == id } }

    func toolCall(_ id: String) -> AIToolCallState? {
        for m in messages.reversed() where m.role == .assistant {
            if let c = m.toolCalls.first(where: { $0.id == id }) { return c }
        }
        return nil
    }

    var visibleMessages: [AIChatMessageState] { messages.filter(\.isVisible) }

    var hasContent: Bool { messages.contains { $0.role == .user || $0.role == .assistant } }
}

/// Composer text of one scope. Separate object: typing never invalidates the message list.
@MainActor
@Observable
final class AIComposerDraft {
    var text = ""
}

enum AIPanelView: Hashable {
    case draft
    case session(String)
}
