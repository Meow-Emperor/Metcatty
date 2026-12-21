// Metcatty — GPL-3.0-or-later.
// Persisted Catty Agent chats (docs/ai/netcatty-catty-spec.md §3.4, §6.2–§6.4;
// docs/ai/spec-appendix-prompt-context.md §2, §3). One `AIChatSession` per
// chat; its `messages` are the single source of truth: the wire history sent
// to the model is rebuilt from them (`AIChatReplay`), and the panel shows them.
import Foundation

// MARK: - Scope

public enum AIScopeType: String, Codable, Hashable, Sendable { case terminal, workspace, global }

public struct AISessionScope: Codable, Hashable, Sendable {
    public var type: AIScopeType
    /// Terminal scope: the workspace tab id.
    public var targetId: String?
    /// Hosts of the scope, so the same host in another tab still finds old chats.
    public var hostIds: [String]?

    public init(type: AIScopeType, targetId: String? = nil, hostIds: [String]? = nil) {
        self.type = type; self.targetId = targetId; self.hostIds = hostIds
    }

    public var key: String { "\(type.rawValue):\(targetId ?? "")" }
}

public enum AIScopeMatch {
    /// `getSessionScopeMatchRank` (appendix E §2.2), terminal/global only.
    /// 3 = same target; 2 = shared host; 1 = same type, unrelated target;
    /// 0 = hidden. `sessionTargetAlive`: the chat's own tab still exists
    /// (a chat bound to another live tab is shown there, not here).
    public static func rank(session: AISessionScope, panel: AISessionScope, sessionTargetAlive: Bool) -> Int {
        guard session.type == panel.type else { return 0 }
        if session.targetId == panel.targetId { return 3 }
        if panel.type == .global { return 0 }
        if panel.type == .terminal, sessionTargetAlive { return 0 }
        let a = Set(session.hostIds ?? []), b = Set(panel.hostIds ?? [])
        if !a.isEmpty, !b.isEmpty { return a.isDisjoint(with: b) ? 0 : 2 }
        return 1
    }
}

// MARK: - Messages

/// A tool call with its replay data (the Chat wire `AIToolCall` does not encode `replay`).
public struct AIChatToolCall: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var arguments: String
    public var replay: ProviderReplay?

    public init(id: String, name: String, arguments: String, replay: ProviderReplay? = nil) {
        self.id = id; self.name = name; self.arguments = arguments; self.replay = replay
    }

    public init(_ call: AIToolCall) {
        self.init(id: call.id, name: call.function.name, arguments: call.function.arguments, replay: call.replay)
    }

    public var wire: AIToolCall {
        AIToolCall(id: id, function: .init(name: name, arguments: arguments), replay: replay)
    }
}

/// What happened to a tool call, as shown on its card. Display only, never sent to the model.
public enum AIToolRunStatus: String, Codable, Hashable, Sendable {
    /// Requested by the model, not handled yet.
    case queued
    case awaitingApproval
    case running
    case completed
    case failed
    case rejected
    case cancelled
    /// Refused by the hard-deny blocklist (no approval card).
    case blocked
    /// Nothing was typed (prompt not ready / not recognised / session busy).
    case notSent
    /// Typed into the terminal without Return ("Type into Terminal").
    case typed
    /// Left unfinished by an earlier run of the app.
    case interrupted

    public var isFinished: Bool {
        switch self {
        case .queued, .awaitingApproval, .running: false
        default: true
        }
    }
}

public struct AIToolRunInfo: Codable, Hashable, Sendable {
    public var status: AIToolRunStatus
    /// Host / session label the command runs on.
    public var target: String?
    public var command: String?
    /// Output shown to the user (not redacted).
    public var output: String?
    public var exitCode: Int?
    /// Ran through the invisible fallback channel.
    public var invisible: Bool?
    /// Error text, blocklist rule summary or "not sent" reason.
    public var detail: String?
    /// Confirm-tier blocklist rule summary (red card, click-only approval).
    public var warning: String?
    /// What a non-command tool (SFTP, port forwarding, …) will do, shown on its approval card.
    public var summary: String?

    public init(status: AIToolRunStatus, target: String? = nil, command: String? = nil, output: String? = nil,
                exitCode: Int? = nil, invisible: Bool? = nil, detail: String? = nil, warning: String? = nil,
                summary: String? = nil) {
        self.status = status; self.target = target; self.command = command; self.output = output
        self.exitCode = exitCode; self.invisible = invisible; self.detail = detail; self.warning = warning
        self.summary = summary
    }
}

public struct AIToolResult: Codable, Hashable, Sendable {
    public var toolCallId: String
    /// Exactly what was sent to the model (redacted, fitted).
    public var content: String
    public var isError: Bool

    public init(toolCallId: String, content: String, isError: Bool = false) {
        self.toolCallId = toolCallId; self.content = content; self.isError = isError
    }
}

/// Provider data needed to replay an assistant message (appendix B §5).
public struct AIProviderContinuation: Codable, Hashable, Sendable {
    public var reasoningContent: String?
    public var reasoningParts: [AIReasoningPart]?
    public var textReplay: ProviderReplay?
    public var replaySource: String?
    public var extraFields: [String: JSONValue]?

    public init(reasoningContent: String? = nil, reasoningParts: [AIReasoningPart]? = nil, textReplay: ProviderReplay? = nil,
                replaySource: String? = nil, extraFields: [String: JSONValue]? = nil) {
        self.reasoningContent = reasoningContent; self.reasoningParts = reasoningParts; self.textReplay = textReplay
        self.replaySource = replaySource; self.extraFields = extraFields
    }

    public var isEmpty: Bool {
        reasoningContent == nil && (reasoningParts ?? []).isEmpty && textReplay == nil && replaySource == nil
            && (extraFields ?? [:]).isEmpty
    }
}

/// Display-only notes attached to an assistant message (localized by the UI).
public enum AIChatNotice: String, Codable, Hashable, Sendable {
    /// The model returned neither text nor tool calls.
    case emptyReply
    /// finish reason `length`.
    case truncated
    /// finish reason `content_filter`.
    case contentFiltered
    /// The model rejected tools; the chat continues without them.
    case toolsDisabled
    /// No provider configured (no request sent).
    case noProvider
    /// No model configured (no request sent).
    case noModel
    /// The user ran /compact and older messages were summarized.
    case compacted
    /// The last turn was removed (undo); tool side effects are not undone.
    case undone
}

/// Persisted result of `/compact`: messages with these ids are replaced in the
/// wire history by the summary pair (appendix E §4.10). The panel still shows
/// the original messages.
public struct AIContextCompactionRecord: Codable, Hashable, Sendable {
    public var summary: String
    public var compactedMessageIds: [String]
    public var createdAt: Date

    public init(summary: String, compactedMessageIds: [String], createdAt: Date = Date()) {
        self.summary = summary; self.compactedMessageIds = compactedMessageIds; self.createdAt = createdAt
    }
}

public struct AIChatMessage: Codable, Hashable, Sendable, Identifiable {
    public enum Role: String, Codable, Hashable, Sendable { case user, assistant, tool, system }

    public var id: String
    public var role: Role
    /// user: plain text; assistant: Markdown; tool: empty (see `toolResults`).
    public var content: String
    public var thinking: String?
    public var thinkingDurationMs: Int?
    public var continuation: AIProviderContinuation?
    public var toolCalls: [AIChatToolCall]?
    /// Card state per tool call id (assistant messages).
    public var toolRuns: [String: AIToolRunInfo]?
    public var toolResults: [AIToolResult]?
    public var usage: AIUsage?
    public var timestamp: Date
    public var model: String?
    public var providerId: String?
    /// The turn hit the tool-step limit.
    public var iterationLimit: Int?
    public var errorInfo: AIErrorInfo?
    public var notices: [AIChatNotice]?

    public init(id: String = UUID().uuidString, role: Role, content: String = "", timestamp: Date = Date()) {
        self.id = id; self.role = role; self.content = content; self.timestamp = timestamp
    }

    /// Mirrors a wire message appended to the engine history.
    public init(wire m: AIMessage, timestamp: Date = Date()) {
        let role: Role = switch m.role {
        case .user: .user
        case .assistant: .assistant
        case .tool: .tool
        case .system: .system
        }
        self.init(role: role, content: role == .tool ? "" : (m.content ?? ""), timestamp: timestamp)
        if role == .tool {
            toolResults = [AIToolResult(toolCallId: m.toolCallId ?? "", content: m.content ?? "")]
        }
        if role == .assistant { applyWireAssistant(m) }
    }

    /// Copies the replay-relevant parts of a wire assistant message.
    public mutating func applyWireAssistant(_ m: AIMessage) {
        content = m.content ?? ""
        if let text = m.reasoningText, !text.isEmpty { thinking = text }
        let calls = (m.toolCalls ?? []).map(AIChatToolCall.init)
        toolCalls = calls.isEmpty ? nil : calls
        let c = AIProviderContinuation(reasoningContent: m.reasoningContent, reasoningParts: m.reasoningParts,
                                       textReplay: m.textReplay, replaySource: m.replaySource, extraFields: m.extraFields)
        continuation = c.isEmpty ? nil : c
    }

    public var hasToolCalls: Bool { !(toolCalls ?? []).isEmpty }

    public mutating func addNotice(_ notice: AIChatNotice) {
        var list = notices ?? []
        if !list.contains(notice) { list.append(notice) }
        notices = list
    }
}

// MARK: - Session

public struct AIChatSession: Codable, Identifiable, Sendable {
    public static let placeholderTitle = AISessionTitle.placeholder

    public var id: String
    public var title: String
    public var agentId: String
    public var scope: AISessionScope
    public var messages: [AIChatMessage]
    public var createdAt: Date
    public var updatedAt: Date
    /// `/compact` summary (older messages replaced in the wire history only).
    public var contextCompaction: AIContextCompactionRecord?

    public init(id: String = UUID().uuidString, title: String = AISessionTitle.placeholder, scope: AISessionScope,
                messages: [AIChatMessage] = [], createdAt: Date = Date(), updatedAt: Date = Date(),
                contextCompaction: AIContextCompactionRecord? = nil) {
        self.id = id; self.title = title; self.agentId = "catty"; self.scope = scope
        self.messages = messages; self.createdAt = createdAt; self.updatedAt = updatedAt
        self.contextCompaction = contextCompaction
    }

    public var lastMessageAt: Date { messages.last?.timestamp ?? updatedAt }

    public var indexEntry: AIChatIndexEntry {
        AIChatIndexEntry(id: id, title: title, scope: scope, createdAt: createdAt, updatedAt: updatedAt,
                         lastMessageAt: lastMessageAt,
                         messageCount: messages.filter { $0.role == .user || $0.role == .assistant }.count)
    }
}

/// Lightweight row of `index.json` for the history drawer.
public struct AIChatIndexEntry: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var scope: AISessionScope
    public var createdAt: Date
    public var updatedAt: Date
    public var lastMessageAt: Date
    public var messageCount: Int

    public init(id: String, title: String, scope: AISessionScope, createdAt: Date, updatedAt: Date,
                lastMessageAt: Date, messageCount: Int) {
        self.id = id; self.title = title; self.scope = scope; self.createdAt = createdAt
        self.updatedAt = updatedAt; self.lastMessageAt = lastMessageAt; self.messageCount = messageCount
    }
}

// MARK: - Replay (appendix E §2.5)

public enum AIChatReplay {
    /// The wire history for the next request, without the system prompt.
    /// Only tool calls that have a recorded result are replayed (interrupted
    /// calls are dropped); assistant messages that end up with neither text
    /// nor tool calls (error / notice rows) are skipped. The result is then
    /// passed through `AIToolHistory.repair` as a last safety net.
    public static func wireHistory(_ messages: [AIChatMessage], compaction: AIContextCompactionRecord? = nil) -> [AIMessage] {
        let skipped = Set(compaction?.compactedMessageIds ?? [])
        var answered: Set<String> = []
        for m in messages where m.role == .tool {
            for r in m.toolResults ?? [] { answered.insert(r.toolCallId) }
        }
        var out: [AIMessage] = []
        for m in messages {
            if skipped.contains(m.id) { continue }
            switch m.role {
            case .system:
                continue
            case .user:
                let text = m.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { out.append(AIMessage(role: .user, content: m.content)) }
            case .assistant:
                let calls = (m.toolCalls ?? []).filter { answered.contains($0.id) }
                let text = m.content.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty || !calls.isEmpty else { continue }
                var w = AIMessage(role: .assistant, content: m.content.isEmpty ? nil : m.content,
                                  toolCalls: calls.isEmpty ? nil : calls.map(\.wire),
                                  reasoningContent: m.continuation?.reasoningContent,
                                  extraFields: m.continuation?.extraFields)
                w.reasoningParts = m.continuation?.reasoningParts
                w.textReplay = m.continuation?.textReplay
                w.replaySource = m.continuation?.replaySource
                out.append(w)
            case .tool:
                for r in m.toolResults ?? [] {
                    out.append(AIMessage(role: .tool, content: r.content, toolCallId: r.toolCallId))
                }
            }
        }
        if let compaction, !compaction.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            out = AIContextCompaction.compactedPrefixMessages(summary: compaction.summary) + out
        }
        return AIToolHistory.repair(out)
    }

    /// Safe split point over persisted messages for `/compact`: everything
    /// before the returned index gets summarized; the tail keeps at least
    /// `protectRecent` messages and never starts inside a tool result.
    public static func compactionSplitIndex(_ messages: [AIChatMessage], protectRecent: Int = 10,
                                            skipping: Set<String> = []) -> Int? {
        let active = messages.filter { !skipping.contains($0.id) && $0.role != .system }
        guard active.count > max(protectRecent, 0), protectRecent >= 0 else { return nil }
        var cut = active.count - protectRecent
        while cut > 0, active[cut].role == .tool { cut -= 1 }
        guard cut > 0 else { return nil }
        let targetId = active[cut].id
        return messages.firstIndex { $0.id == targetId }
    }
}

// MARK: - Message cap (appendix E §2.3)

public enum AIChatTrim {
    public static let defaultCap = 200
    public static let capRange = 50...2000
    public static let maxSessions = 1000

    public static func clampCap(_ value: Int) -> Int { min(max(value, capRange.lowerBound), capRange.upperBound) }

    /// Keeps about the last `cap` messages, starting at a safe point: never on
    /// a tool message, so an assistant tool call is never separated from its results.
    public static func trim(_ messages: [AIChatMessage], cap: Int) -> [AIChatMessage] {
        guard messages.count > cap, cap > 0 else { return messages }
        var start = messages.count - cap
        while start < messages.count, messages[start].role == .tool { start += 1 }
        return Array(messages[start...])
    }
}

// MARK: - Titles (appendix E §3)

public enum AISessionTitle {
    public static let placeholder = "New Chat"
    public static let maxChars = 50

    public static func isPlaceholder(_ title: String) -> Bool {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty || t == placeholder
    }

    /// `buildFallbackTitle`: collapse whitespace, ≤ 50 characters + "...".
    public static func fallback(_ text: String) -> String {
        let collapsed = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        guard collapsed.count > maxChars else { return collapsed }
        return String(collapsed.prefix(maxChars)) + "..."
    }

    static let systemLines = [
        "You write a concise title for a chat session.",
        "Reply with ONLY the title: at most 50 characters, one line, no quotes, no markdown, no explanation.",
        "Prefer the user's concrete goal or topic over a generic opening.",
    ]

    /// `buildTitleSystemPrompt` (opening mode).
    public static func systemPrompt(languageLabel: String?) -> String {
        guard let languageLabel, !languageLabel.isEmpty else { return systemLines.joined(separator: " ") }
        return (systemLines + ["Write the title in \(languageLabel)."]).joined(separator: " ")
    }

    /// UI language → English name used in the prompt.
    public static func languageLabel(_ identifier: String) -> String? {
        let id = identifier.lowercased()
        if id.hasPrefix("zh") {
            return id.contains("hant") || id.contains("tw") || id.contains("hk") ? "Traditional Chinese" : "Simplified Chinese"
        }
        if id.hasPrefix("en") { return "English" }
        if id.hasPrefix("ja") { return "Japanese" }
        if id.hasPrefix("ko") { return "Korean" }
        return nil
    }

    /// Opening-mode input: first two user messages, control characters → spaces,
    /// whitespace collapsed, each ≤ 600 characters, total ≤ 1200.
    public static func openingInput(_ userTexts: [String]) -> String {
        var parts: [String] = []
        var total = 0
        for raw in userTexts.prefix(2) {
            let cleaned = String(raw.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : Character($0) })
            var text = cleaned.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            if text.isEmpty { continue }
            if text.count > 600 { text = String(text.prefix(600)) + "..." }
            if total + text.count > 1200 { text = String(text.prefix(max(0, 1200 - total))) }
            if text.isEmpty { break }
            parts.append(text)
            total += text.count
        }
        return parts.joined(separator: "\n")
    }

    /// Output normalization: control characters, whitespace, wrapping quotes /
    /// markdown, a "Title:" prefix; empty → fallback; ≤ 50 characters + "...".
    public static func normalize(_ raw: String, fallback: String) -> String {
        let cleaned = String(raw.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : Character($0) })
        var s = cleaned.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        if let r = s.range(of: #"^\s*title\s*[:：]\s*"#, options: [.regularExpression, .caseInsensitive]) { s.removeSubrange(r) }
        let wrap: Set<Character> = ["`", "\"", "“", "”", "'", "*", "#"]
        while let f = s.first, wrap.contains(f) { s.removeFirst() }
        while let l = s.last, wrap.contains(l) { s.removeLast() }
        s = s.trimmingCharacters(in: .whitespaces)
        if s.isEmpty { return fallback }
        return s.count > maxChars ? String(s.prefix(maxChars)) + "..." : s
    }

    /// Models that think even when asked not to: give them a larger budget.
    public static func modelLikelyReasons(_ model: String) -> Bool {
        let m = model.lowercased()
        if m.range(of: #"(^|[^a-z0-9])o[1-4]([^a-z0-9]|$)"#, options: .regularExpression) != nil { return true }
        return ["r1", "qwq", "qwen3", "reasoner", "reasoning", "thinking"].contains { m.contains($0) }
    }
}
