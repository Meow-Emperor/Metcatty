// Metcatty — GPL-3.0-or-later.
// Anthropic Messages wire codec (docs/ai/spec-appendix-protocols.md §3, §5.4–§5.5,
// §6.1, §7.2, §8.5–§8.8). Used by the anthropic preset and every provider with
// style=anthropic (Claude Code style gateways, DeepSeek / Ark Anthropic endpoints, …).
import Foundation

public struct AnthropicCodec: AIWireCodec {
    public init() {}

    public func url(baseURL: String, options: AIRequestOptions) -> URL? {
        URL(string: BaseURLNormalizer.stripTrailingSlashes(baseURL) + "/messages")
    }

    // MARK: - Model capabilities (§3.6, §5.4, §5.5)

    struct ClaudeModel: Equatable {
        var family: String
        var major: Int
        var minor: Int
    }

    /// `parseClaudeModel` (cattyReasoning.ts:476-500). Minor ≥ 100 (date suffix) counts as 0.
    static func parseClaudeModel(_ model: String) -> ClaudeModel? {
        let m = model.lowercased()
        func number(_ s: String?) -> Int? { s.flatMap { Int($0) } }
        func minor(_ s: String?) -> Int {
            guard let v = number(s), v < 100 else { return 0 }
            return v
        }
        if let c = anthropicCaptures(#"claude-(opus|sonnet|haiku|fable|mythos)(?:-preview)?(?:[-.](\d+)(?:[-.](\d+))?)?"#, m) {
            return ClaudeModel(family: c[1] ?? "", major: number(c[2]) ?? 5, minor: minor(c[3]))
        }
        if anthropicCaptures(#"claude-3[-.]7"#, m) != nil { return ClaudeModel(family: "sonnet", major: 3, minor: 7) }
        if let c = anthropicCaptures(#"claude-(\d+)(?:[-.](\d+))?"#, m) {
            return ClaudeModel(family: "", major: number(c[1]) ?? 0, minor: minor(c[2]))
        }
        return nil
    }

    /// `max_tokens` default: the model's output limit by model id substring;
    /// unknown models get 4096 and are not clamped (§3.6).
    static func modelOutputLimit(_ model: String) -> (limit: Int, known: Bool) {
        let m = model.lowercased()
        func any(_ needles: [String]) -> Bool { needles.contains { m.contains($0) } }
        if any(["claude-opus-4-7", "claude-opus-4-8", "claude-fable-5", "sonnet-4-6", "opus-4-6"]) { return (128_000, true) }
        if any(["sonnet-4-5", "opus-4-5", "haiku-4-5"]) { return (64_000, true) }
        if m.contains("opus-4-1") { return (32_000, true) }
        if m.contains("claude-sonnet-4-") { return (64_000, true) }
        if m.contains("claude-opus-4-") { return (32_000, true) }
        if m.contains("claude-3-haiku") { return (4096, true) }
        return (4096, false)
    }

    /// Models that reject temperature / top_p even without thinking (§3.6).
    static func dropsSamplingAlways(_ model: String) -> Bool {
        let m = model.lowercased()
        return ["claude-opus-4-7", "claude-opus-4-8", "claude-fable-5"].contains { m.contains($0) }
    }

    enum ThinkingPlan: Equatable {
        /// 3.7 – 4.5: `thinking:{type:"enabled",budget_tokens}`.
        case budget(Int)
        /// 4.6+ / 5+: `thinking:{type:"adaptive"}` + `output_config:{effort}`.
        case adaptive(effort: String)
    }

    /// Reasoning effort → Anthropic `thinking` (§5.5). Nil means "do not send":
    /// no effort, `off`, or a model that is not Claude 3.7+.
    static func thinkingPlan(model: String, effort: String?) -> ThinkingPlan? {
        guard let effort = effort?.trimmingCharacters(in: .whitespaces).lowercased(),
              !effort.isEmpty, !["default", "off", "none"].contains(effort),
              let claude = parseClaudeModel(model),
              claude.major > 3 || (claude.major == 3 && claude.minor >= 7) else { return nil }
        let adaptive = claude.major >= 5 || (claude.major == 4 && claude.minor >= 6)
        if !adaptive {
            switch effort {
            case "minimal", "low": return .budget(4000)
            case "medium": return .budget(10_000)
            case "high", "xhigh", "max": return .budget(20_000)
            default: return nil
            }
        }
        let supportsXHigh = claude.major >= 5 || (claude.major == 4 && claude.minor >= 7)
        switch effort {
        case "minimal", "low": return .adaptive(effort: "low")
        case "medium": return .adaptive(effort: "medium")
        case "high": return .adaptive(effort: "high")
        case "xhigh": return .adaptive(effort: supportsXHigh ? "xhigh" : "max")
        case "max": return .adaptive(effort: "max")
        default: return nil
        }
    }

    /// §7.2 `isInvalidAnthropicThinkingSignatureError`: text match and status nil or 400.
    public static func isInvalidThinkingSignatureError(_ error: AIProviderError) -> Bool {
        guard error.status == nil || error.status == 400 else { return false }
        let text = error.message + "\n" + (error.body ?? "")
        return text.range(of: #"Invalid[\s\S]*signature[\s\S]*thinking|bound to a different conversation"#,
                          options: [.regularExpression, .caseInsensitive]) != nil
    }

    // MARK: - Request body (§3.2, §3.4–§3.6, §6.1, §8.7)

    static let cacheControl: JSONValue = .object(["type": .string("ephemeral")])
    static let scopeBoundary = "\n\n## Current Scope"

    public func body(messages: [AIMessage], options: AIRequestOptions) throws -> Data {
        let official = options.isOfficialAnthropic
        var body: [String: JSONValue] = ["model": .string(options.model)]

        let systemText = messages.filter { $0.role == .system }
            .compactMap(\.content).filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        if !systemText.isEmpty { body["system"] = .array(Self.systemBlocks(systemText, cache: official)) }
        body["messages"] = .array(Self.wireMessages(messages.filter { $0.role != .system }, cache: official))

        if !options.tools.isEmpty {
            body["tools"] = .array(options.tools.map { tool in
                .object([
                    "name": .string(tool.name),
                    "description": .string(tool.description),
                    "input_schema": tool.parameters,
                ])
            })
        }

        let p = options.advanced
        let (limit, known) = Self.modelOutputLimit(options.model)
        var maxTokens = p.maxTokens.flatMap { $0 > 0 ? $0 : nil } ?? limit
        let plan = Self.thinkingPlan(model: options.model, effort: options.reasoningEffort)
        switch plan {
        case .budget(let budget)?:
            body["thinking"] = .object(["type": .string("enabled"), "budget_tokens": .number(Double(budget))])
            maxTokens += budget
            if known, maxTokens > limit { maxTokens = limit }
        case .adaptive(let effort)?:
            body["thinking"] = .object(["type": .string("adaptive")])
            body["output_config"] = .object(["effort": .string(effort)])
        case nil:
            break
        }
        body["max_tokens"] = .number(Double(maxTokens))

        // Thinking (enabled or adaptive) removes temperature / top_p (§3.2, §3.6).
        if plan == nil, !Self.dropsSamplingAlways(options.model) {
            let temperature = p.temperature.map { min(max($0, 0), 1) }
            var topP = p.topP
            if options.model.lowercased().contains("claude"), temperature != nil, topP != nil { topP = nil }
            if let t = temperature { body["temperature"] = .number(t) }
            if let t = topP { body["top_p"] = .number(t) }
        }
        if options.stream { body["stream"] = .bool(true) }
        return try JSONEncoder().encode(JSONValue.object(body))
    }

    /// Text-block array. Official endpoint: split at "\n\n## Current Scope",
    /// static half cached; no marker → the whole prompt is cached (§6.1).
    static func systemBlocks(_ text: String, cache: Bool) -> [JSONValue] {
        func block(_ t: String, cached: Bool) -> JSONValue {
            var o: [String: JSONValue] = ["type": .string("text"), "text": .string(t)]
            if cached { o["cache_control"] = cacheControl }
            return .object(o)
        }
        guard cache else { return [block(text, cached: false)] }
        if let range = text.range(of: scopeBoundary), range.lowerBound > text.startIndex {
            return [block(String(text[..<range.lowerBound]), cached: true),
                    block(String(text[range.lowerBound...]), cached: false)]
        }
        return [block(text, cached: true)]
    }

    private struct WireMessage {
        var role: String
        var blocks: [[String: JSONValue]]
    }

    /// Converts the (already repaired, system-free) history into Anthropic messages:
    /// thinking → text → tool_use per assistant; tool results become `tool_result`
    /// blocks in a user message; adjacent user/tool and adjacent assistant
    /// messages are merged; a trailing assistant text is trimmed.
    static func wireMessages(_ messages: [AIMessage], cache: Bool) -> [JSONValue] {
        var converted: [WireMessage] = messages.map { m in
            switch m.role {
            case .assistant: WireMessage(role: "assistant", blocks: assistantBlocks(m))
            case .tool: WireMessage(role: "user", blocks: [[
                "type": .string("tool_result"),
                "tool_use_id": .string(m.toolCallId ?? ""),
                "content": .string(m.content ?? ""),
            ]])
            case .user, .system:
                WireMessage(role: "user", blocks: (m.content ?? "").isEmpty
                    ? [] : [["type": .string("text"), "text": .string(m.content ?? "")]])
            }
        }

        if cache {
            // Last two user/tool messages get a breakpoint on their last block
            // (§6.1). Consecutive tool messages are one Catty tool message.
            var targets: [Int] = []
            var i = messages.count - 1
            while i >= 0, targets.count < 2 {
                let role = messages[i].role
                guard role == .user || role == .tool else { i -= 1; continue }
                var unitStart = i
                if role == .tool { while unitStart > 0, messages[unitStart - 1].role == .tool { unitStart -= 1 } }
                if let last = (unitStart...i).reversed().first(where: { !converted[$0].blocks.isEmpty }) {
                    targets.append(last)
                }
                i = unitStart - 1
            }
            for t in targets { converted[t].blocks[converted[t].blocks.count - 1]["cache_control"] = cacheControl }
        }

        var merged: [WireMessage] = []
        for message in converted where !message.blocks.isEmpty {
            if let last = merged.last, last.role == message.role {
                merged[merged.count - 1].blocks += message.blocks
            } else {
                merged.append(message)
            }
        }

        // Anthropic rejects trailing whitespace in an assistant prefill (§3.6).
        if let last = merged.last, last.role == "assistant", let block = last.blocks.last,
           block["type"] == .string("text"), let text = block["text"]?.stringValue {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            var blocks = last.blocks
            if trimmed.isEmpty { blocks.removeLast() } else { blocks[blocks.count - 1]["text"] = .string(trimmed) }
            if blocks.isEmpty { merged.removeLast() } else { merged[merged.count - 1].blocks = blocks }
        }

        return merged.map { .object(["role": .string($0.role), "content": .array($0.blocks.map(JSONValue.object))]) }
    }

    /// Signed thinking and redacted thinking are replayed in place; reasoning
    /// without Anthropic replay data is never sent (§3.5).
    static func assistantBlocks(_ m: AIMessage) -> [[String: JSONValue]] {
        var blocks: [[String: JSONValue]] = []
        for part in m.reasoningParts ?? [] {
            switch part.replay {
            case .anthropicSignature(let signature)? where !signature.isEmpty:
                blocks.append(["type": .string("thinking"), "thinking": .string(part.text), "signature": .string(signature)])
            case .anthropicRedacted(let data)? where !data.isEmpty:
                blocks.append(["type": .string("redacted_thinking"), "data": .string(data)])
            default:
                continue
            }
        }
        if let text = m.content, !text.isEmpty {
            blocks.append(["type": .string("text"), "text": .string(text)])
        }
        for call in m.toolCalls ?? [] {
            blocks.append([
                "type": .string("tool_use"),
                "id": .string(call.id),
                "name": .string(call.function.name),
                "input": toolInput(call.function.arguments),
            ])
        }
        return blocks
    }

    /// Arguments JSON string → input object; anything that is not an object becomes `{}`.
    static func toolInput(_ arguments: String) -> JSONValue {
        guard let data = arguments.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data),
              case .object = value else { return .object([:]) }
        return value
    }

    // MARK: - Parser (§3.3, §3.7–§3.9, §8.6.2)

    public func makeParser() -> any AIStreamParser { Parser() }

    /// stop_reason → unified finish reason (§3.8).
    static func finishReason(_ raw: String?) -> AIFinishReason {
        switch raw {
        case "end_turn", "stop_sequence", "pause_turn": .stop
        case "tool_use": .toolCalls
        case "max_tokens", "model_context_window_exceeded": .length
        case "refusal": .contentFilter
        default: .other
        }
    }

    /// `{type:"error", error:{type, message}}` → provider error. Status comes
    /// from `error.type` (`request_too_large` → 413, otherwise `inferStatus`).
    static func providerError(_ frame: [String: JSONValue], raw: String) -> AIProviderError {
        let value = frame["error"].flatMap { $0 == .null ? nil : $0 } ?? .object(frame)
        let status: Int? = value["type"]?.stringValue == "request_too_large" ? 413 : nil
        return AIProviderError.fromErrorValue(value, body: String(raw.prefix(2000)), status: status)
    }

    struct Parser: AIStreamParser {
        enum Kind { case text, thinking, redacted, toolUse }

        struct Block {
            var kind: Kind
            var id = ""
            var name = ""
            var arguments = ""
            var initialInput: String?
            var signature = ""
            var data = ""
        }

        private var started = false
        private var didOutput = false
        private var finished = false
        private var stopRaw: String?
        private var blocks: [Int: Block] = [:]
        private var inputTokens: Int?
        private var cacheReadTokens: Int?
        private var cacheCreationTokens: Int?
        private var outputTokens: Int?

        mutating func consume(_ payload: String) throws -> [AIStreamEvent] {
            let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "[DONE]", let frame = parseJSONObject(trimmed) else { return [] }
            let type = frame["type"]?.stringValue

            if type == "error" || (type == nil && frame["error"] != nil && frame["error"] != .null) {
                let error = AnthropicCodec.providerError(frame, raw: trimmed)
                if !didOutput { throw error }
                return [.error(error)]
            }

            var events: [AIStreamEvent] = []
            switch type {
            case "message_start":
                events += messageStart(frame["message"]?.objectValue ?? [:])
            case "content_block_start":
                events += blockStart(frame["index"]?.intValue ?? 0, frame["content_block"]?.objectValue ?? [:])
            case "content_block_delta":
                events += blockDelta(frame["index"]?.intValue ?? 0, frame["delta"]?.objectValue ?? [:])
            case "content_block_stop":
                let index = frame["index"]?.intValue ?? 0
                if let block = blocks.removeValue(forKey: index) { events += close(block, index: index) }
            case "message_delta":
                if let reason = frame["delta"]?["stop_reason"]?.stringValue, !reason.isEmpty { stopRaw = reason }
                if let usage = frame["usage"]?.objectValue {
                    applyUsage(usage)
                    events.append(.usage(currentUsage))
                }
            case "message_stop":
                events += complete(includeToolCalls: true)
            case "message":
                events += nonStreaming(frame)
            case nil where frame["content"]?.arrayValue != nil:
                events += nonStreaming(frame)
            default:
                break  // ping and unknown events are ignored
            }
            if events.contains(where: \.isOutput) { didOutput = true }
            return events
        }

        mutating func finish() -> [AIStreamEvent] {
            guard !finished else { return [] }
            finished = true
            // No message_stop: keep text/reasoning, drop unfinished tool calls (§3.7).
            return closeAll(includeToolCalls: false) + [.finish(.other, raw: nil)]
        }

        // MARK: Events

        private mutating func messageStart(_ message: [String: JSONValue]) -> [AIStreamEvent] {
            var events: [AIStreamEvent] = []
            if !started {
                started = true
                events.append(.responseStarted(id: message["id"]?.stringValue, model: message["model"]?.stringValue))
            }
            if let reason = message["stop_reason"]?.stringValue, !reason.isEmpty { stopRaw = reason }
            if let usage = message["usage"]?.objectValue {
                applyUsage(usage)
                events.append(.usage(currentUsage))
            }
            return events
        }

        private mutating func blockStart(_ index: Int, _ block: [String: JSONValue]) -> [AIStreamEvent] {
            let segment = "\(index)"
            switch block["type"]?.stringValue {
            case "text":
                blocks[index] = Block(kind: .text)
                if let text = block["text"]?.stringValue, !text.isEmpty { return [.textDelta(text, segmentID: segment)] }
            case "thinking":
                var b = Block(kind: .thinking)
                b.signature = block["signature"]?.stringValue ?? ""
                blocks[index] = b
                if let text = block["thinking"]?.stringValue, !text.isEmpty { return [.reasoningDelta(text, segmentID: segment)] }
            case "redacted_thinking":
                var b = Block(kind: .redacted)
                b.data = block["data"]?.stringValue ?? ""
                blocks[index] = b
            case "tool_use":
                var b = Block(kind: .toolUse)
                let id = block["id"]?.stringValue ?? ""
                b.id = id.isEmpty ? AIToolCall.generatedId() : id
                b.name = block["name"]?.stringValue ?? ""
                if let input = block["input"], case .object(let o) = input, !o.isEmpty { b.initialInput = input.jsonString }
                blocks[index] = b
                return [.toolCallStart(id: b.id, name: b.name)]
            default:
                break
            }
            return []
        }

        private mutating func blockDelta(_ index: Int, _ delta: [String: JSONValue]) -> [AIStreamEvent] {
            let segment = "\(index)"
            switch delta["type"]?.stringValue {
            case "text_delta":
                // Compatible endpoints may skip content_block_start: create the block implicitly (§3.3).
                if blocks[index] == nil { blocks[index] = Block(kind: .text) }
                if let text = delta["text"]?.stringValue, !text.isEmpty { return [.textDelta(text, segmentID: segment)] }
            case "thinking_delta":
                if blocks[index] == nil { blocks[index] = Block(kind: .thinking) }
                if let text = delta["thinking"]?.stringValue, !text.isEmpty { return [.reasoningDelta(text, segmentID: segment)] }
            case "signature_delta":
                if blocks[index] == nil { blocks[index] = Block(kind: .thinking) }
                if let signature = delta["signature"]?.stringValue { blocks[index]?.signature += signature }
            case "input_json_delta":
                guard var b = blocks[index], b.kind == .toolUse,
                      let partial = delta["partial_json"]?.stringValue, !partial.isEmpty else { break }
                b.arguments += partial
                blocks[index] = b
                return [.toolCallArgumentsDelta(id: b.id, delta: partial)]
            default:
                break
            }
            return []
        }

        private func close(_ block: Block, index: Int) -> [AIStreamEvent] {
            let segment = "\(index)"
            switch block.kind {
            case .text:
                return [.textSegmentEnd(segmentID: segment, replay: nil)]
            case .thinking:
                return [.reasoningSegmentEnd(segmentID: segment,
                                             replay: block.signature.isEmpty ? nil : .anthropicSignature(block.signature))]
            case .redacted:
                guard !block.data.isEmpty else { return [] }
                return [.reasoningSegmentEnd(segmentID: segment, replay: .anthropicRedacted(block.data))]
            case .toolUse:
                let args = block.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
                return [.toolCall(id: block.id, name: block.name,
                                  argumentsJSON: args.isEmpty ? (block.initialInput ?? "{}") : args, replay: nil)]
            }
        }

        private mutating func closeAll(includeToolCalls: Bool) -> [AIStreamEvent] {
            var events: [AIStreamEvent] = []
            for index in blocks.keys.sorted() {
                guard let block = blocks[index], includeToolCalls || block.kind != .toolUse else { continue }
                events += close(block, index: index)
            }
            blocks.removeAll()
            return events
        }

        /// message_stop (or the end of a non-streaming body): the only place `.finish` is mapped.
        private mutating func complete(includeToolCalls: Bool) -> [AIStreamEvent] {
            guard !finished else { return [] }
            finished = true
            return closeAll(includeToolCalls: includeToolCalls)
                + [.finish(AnthropicCodec.finishReason(stopRaw), raw: stopRaw)]
        }

        /// Whole `{"type":"message","content":[…]}` body (§8.6.2).
        private mutating func nonStreaming(_ message: [String: JSONValue]) -> [AIStreamEvent] {
            var events = messageStart(message)
            for (index, raw) in (message["content"]?.arrayValue ?? []).enumerated() {
                guard let block = raw.objectValue else { continue }
                events += blockStart(index, block)
                if let open = blocks.removeValue(forKey: index) { events += close(open, index: index) }
            }
            return events + complete(includeToolCalls: true)
        }

        // MARK: Usage (§3.7: input = input + cache read + cache creation)

        private mutating func applyUsage(_ u: [String: JSONValue]) {
            if let v = u["input_tokens"]?.intValue { inputTokens = v }
            if let v = u["cache_read_input_tokens"]?.intValue { cacheReadTokens = v }
            if let v = u["cache_creation_input_tokens"]?.intValue { cacheCreationTokens = v }
            if let v = u["output_tokens"]?.intValue { outputTokens = v }
        }

        private var currentUsage: AIUsage {
            let anyInput = inputTokens != nil || cacheReadTokens != nil || cacheCreationTokens != nil
            return AIUsage(
                inputTokens: anyInput ? (inputTokens ?? 0) + (cacheReadTokens ?? 0) + (cacheCreationTokens ?? 0) : nil,
                cachedInputTokens: cacheReadTokens,
                outputTokens: outputTokens
            )
        }
    }
}

/// Capture groups of the first match (nil for groups that did not participate).
private func anthropicCaptures(_ pattern: String, _ text: String) -> [String?]? {
    guard let regex = try? NSRegularExpression(pattern: pattern),
          let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
    return (0..<match.numberOfRanges).map { i in
        let r = match.range(at: i)
        guard r.location != NSNotFound, let range = Range(r, in: text) else { return nil }
        return String(text[range])
    }
}
