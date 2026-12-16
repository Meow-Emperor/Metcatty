// Metcatty — GPL-3.0-or-later.
// Folds `AIStreamEvent`s into one assistant message (text, reasoning blocks,
// tool calls, replay data, usage, finish reason).
import Foundation

public struct AIStreamAccumulator: Sendable {
    public private(set) var text = ""
    public private(set) var textReplay: ProviderReplay?
    public private(set) var reasoningParts: [AIReasoningPart] = []
    public private(set) var chatReasoningContent = ""
    public private(set) var toolCalls: [AIToolCall] = []
    public private(set) var usage: AIUsage?
    public private(set) var finishReason: AIFinishReason?
    public private(set) var rawFinishReason: String?
    public private(set) var streamError: AIProviderError?
    public private(set) var didOutput = false

    private var reasoningSegment: String?
    private var reasoningOpen = false

    public init() {}

    public mutating func apply(_ event: AIStreamEvent) {
        if event.isOutput { didOutput = true }
        switch event {
        case .responseStarted:
            break
        case .textDelta(let delta, _):
            text += delta
        case .textSegmentEnd(_, let replay):
            if let replay { textReplay = replay }
        case .reasoningDelta(let delta, let segment):
            if reasoningOpen, segment == reasoningSegment, !reasoningParts.isEmpty {
                reasoningParts[reasoningParts.count - 1].text += delta
            } else {
                reasoningParts.append(AIReasoningPart(text: delta))
                reasoningSegment = segment
                reasoningOpen = true
            }
        case .reasoningSegmentEnd(let segment, let replay):
            if reasoningOpen, segment == reasoningSegment, !reasoningParts.isEmpty {
                if let replay { reasoningParts[reasoningParts.count - 1].replay = replay }
            } else if let replay {
                // e.g. Anthropic redacted_thinking: no visible text, only data.
                reasoningParts.append(AIReasoningPart(text: "", replay: replay))
            }
            reasoningOpen = false
            reasoningSegment = nil
        case .chatReasoningContent(let delta):
            chatReasoningContent += delta
        case .toolCallStart, .toolCallArgumentsDelta:
            break
        case .toolCall(let id, let name, let args, let replay):
            let callId = id.isEmpty ? AIToolCall.generatedId() : id
            toolCalls.append(AIToolCall(id: callId, function: .init(name: name, arguments: args.isEmpty ? "{}" : args), replay: replay))
        case .usage(let u):
            usage = u
        case .finish(let reason, let raw):
            finishReason = reason
            rawFinishReason = raw
        case .error(let error):
            streamError = error
        }
    }

    public mutating func apply(_ events: [AIStreamEvent]) {
        for e in events { apply(e) }
    }

    /// The assistant message so far.
    public func message(replaySource: String?) -> AIMessage {
        var m = AIMessage(role: .assistant, content: text, toolCalls: toolCalls.isEmpty ? nil : toolCalls)
        m.reasoningContent = chatReasoningContent.isEmpty ? nil : chatReasoningContent
        let parts = reasoningParts.filter { !$0.text.isEmpty || $0.replay != nil }
        m.reasoningParts = parts.isEmpty ? nil : parts
        m.textReplay = textReplay
        m.replaySource = replaySource
        return m
    }

    public func completion(replaySource: String?) -> AICompletion {
        var reason = finishReason
        if reason == nil || reason == .other || reason == .stop, !toolCalls.isEmpty { reason = .toolCalls }
        let raw: String? = reason.map { r in r == .other ? (rawFinishReason ?? "other") : r.chatValue }
        return AICompletion(message: message(replaySource: replaySource), finishReason: raw, usage: usage)
    }
}

public enum AIReplay {
    /// Removes replay data that came from a different provider/model than
    /// `source` (§5.1: switching model or config never replays foreign data).
    public static func filter(_ messages: [AIMessage], source: String) -> [AIMessage] {
        messages.map { m in
            guard m.role == .assistant, m.replaySource != source else { return m }
            var copy = m
            copy.textReplay = nil
            copy.reasoningParts = copy.reasoningParts?.map { AIReasoningPart(text: $0.text) }
            copy.toolCalls = copy.toolCalls?.map { var c = $0; c.replay = nil; return c }
            if m.replaySource != nil {
                // Chat `reasoning_content` and pass-through fields are provider specific too.
                copy.reasoningContent = nil
                copy.extraFields = nil
            }
            return copy
        }
    }

    /// Folds tool calls and results into plain text for a model without tool
    /// support (docs/ai/spec-appendix-protocols.md §1.10).
    public static func foldToolHistory(_ messages: [AIMessage]) -> [AIMessage] {
        var names: [String: String] = [:]
        return messages.map { m in
            switch m.role {
            case .assistant where m.hasToolCalls:
                var lines: [String] = []
                if let text = m.content, !text.isEmpty { lines.append(text) }
                for call in m.toolCalls ?? [] {
                    names[call.id] = call.function.name
                    lines.append("[tool \(call.function.name) call] \(call.function.arguments)")
                }
                var copy = AIMessage(role: .assistant, content: lines.joined(separator: "\n"))
                copy.replaySource = m.replaySource
                return copy
            case .tool:
                let name = m.toolCallId.flatMap { names[$0] } ?? "unknown"
                return AIMessage(role: .user, content: "[tool \(name) result]\n\(m.content ?? "")")
            default:
                return m
            }
        }
    }
}
