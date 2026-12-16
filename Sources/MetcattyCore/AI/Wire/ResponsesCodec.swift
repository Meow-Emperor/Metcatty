// Metcatty — GPL-3.0-or-later.
// OpenAI Responses wire codec (docs/ai/spec-appendix-protocols.md §2).
// Used when an openai-style provider is switched to openaiApi=responses.
// Stateless: every request sends `store: false` and asks for
// `reasoning.encrypted_content`, and reasoning items are replayed inline (§2.2).
import Foundation

public struct ResponsesCodec: AIWireCodec {
    public init() {}

    public func url(baseURL: String, options: AIRequestOptions) -> URL? {
        URL(string: BaseURLNormalizer.stripTrailingSlashes(baseURL) + "/responses")
    }

    /// SDK "reasoning model" for Responses (§2.7): `forceReasoning ?? model table`.
    /// Catty sets `forceReasoning` when the provider has an explicit default
    /// reasoning effort (§2.3), which here is `advanced.reasoningEffort`.
    static func isReasoningModel(_ options: AIRequestOptions) -> Bool {
        options.advanced.effectiveReasoningEffort() != nil || ChatCompletionsCodec.isReasoningModel(options.model)
    }

    /// The wire effort: "off" is spelled "none" (§5.5); ""/"default" mean "do not send".
    static func wireEffort(_ effort: String?) -> String? {
        guard let e = effort?.trimmingCharacters(in: .whitespaces).lowercased(), !e.isEmpty, e != "default" else { return nil }
        return e == "off" ? "none" : e
    }

    public func body(messages: [AIMessage], options: AIRequestOptions) throws -> Data {
        let reasoningModel = Self.isReasoningModel(options)
        let effort = Self.wireEffort(options.reasoningEffort)
        var body: [String: JSONValue] = [
            "model": .string(options.model),
            "input": .array(Self.input(messages, reasoningModel: reasoningModel)),
            "store": .bool(false),
            "include": .array([.string("reasoning.encrypted_content")]),
        ]
        if !options.tools.isEmpty {
            body["tools"] = .array(options.tools.map { tool in
                .object([
                    "type": .string("function"),
                    "name": .string(tool.name),
                    "description": .string(tool.description),
                    "parameters": tool.parameters,
                ])
            })
        }
        if options.stream { body["stream"] = .bool(true) }
        let p = options.advanced
        if let max = p.maxTokens { body["max_output_tokens"] = .number(Double(max)) }
        let keepSampling = !reasoningModel
            || (effort == "none" && ChatCompletionsCodec.supportsNonReasoningParameters(options.model))
        if keepSampling {
            if let t = p.temperature { body["temperature"] = .number(t) }
            if let t = p.topP { body["top_p"] = .number(t) }
        }
        // Non-reasoning models never get `reasoning` (the SDK only warns, §2.7).
        if reasoningModel, let effort {
            var reasoning: [String: JSONValue] = ["effort": .string(effort)]
            if effort != "none" { reasoning["summary"] = .string("detailed") }
            body["reasoning"] = .object(reasoning)
        }
        return try JSONEncoder().encode(JSONValue.object(body))
    }

    // MARK: Request input (§2.7, §8.7)

    static func input(_ messages: [AIMessage], reasoningModel: Bool) -> [JSONValue] {
        var items: [JSONValue] = []
        for m in messages {
            switch m.role {
            case .system:
                items.append(.object([
                    "role": .string(reasoningModel ? "developer" : "system"),
                    "content": .string(m.content ?? ""),
                ]))
            case .user:
                items.append(.object([
                    "role": .string("user"),
                    "content": .array([.object(["type": .string("input_text"), "text": .string(m.content ?? "")])]),
                ]))
            case .assistant:
                // Part order: reasoning* → text? → function_call* (§2.7).
                items += reasoningItems(m.reasoningParts ?? [])
                if let text = m.content, !text.isEmpty {
                    var o: [String: JSONValue] = [
                        "role": .string("assistant"),
                        "content": .array([.object(["type": .string("output_text"), "text": .string(text)])]),
                    ]
                    if case .responsesMessage(let id)? = m.textReplay, !id.isEmpty { o["id"] = .string(id) }
                    items.append(.object(o))
                }
                for call in m.toolCalls ?? [] {
                    // No `fc_…` item id: it would not match the output's call_id (§2.7).
                    let args = call.function.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
                    items.append(.object([
                        "type": .string("function_call"),
                        "call_id": .string(call.id),
                        "name": .string(call.function.name),
                        "arguments": .string(args.isEmpty ? "{}" : call.function.arguments),
                    ]))
                }
            case .tool:
                items.append(.object([
                    "type": .string("function_call_output"),
                    "call_id": .string(m.toolCallId ?? ""),
                    "output": .string(m.content ?? ""),
                ]))
            }
        }
        return items
    }

    /// Reasoning parts → reasoning items (§2.7 "推理回放"): parts with the same
    /// item id merge into one item, a later non-empty encrypted content wins,
    /// empty texts add no summary, and with `store: false` every item without
    /// `encrypted_content` is dropped.
    static func reasoningItems(_ parts: [AIReasoningPart]) -> [JSONValue] {
        struct Item { var id: String?; var encrypted: String?; var summary: [String] }
        var merged: [Item] = []
        var indexByID: [String: Int] = [:]
        for part in parts {
            guard case .responsesReasoning(let rawID, let rawEncrypted)? = part.replay else { continue }
            let id = rawID.flatMap { $0.isEmpty ? nil : $0 }
            let encrypted = rawEncrypted.flatMap { $0.isEmpty ? nil : $0 }
            if let id, let i = indexByID[id] {
                if let encrypted { merged[i].encrypted = encrypted }
                if !part.text.isEmpty { merged[i].summary.append(part.text) }
            } else {
                if let id { indexByID[id] = merged.count }
                merged.append(Item(id: id, encrypted: encrypted, summary: part.text.isEmpty ? [] : [part.text]))
            }
        }
        return merged.compactMap { item in
            guard let encrypted = item.encrypted else { return nil }
            var o: [String: JSONValue] = [
                "type": .string("reasoning"),
                "encrypted_content": .string(encrypted),
                "summary": .array(item.summary.map { .object(["type": .string("summary_text"), "text": .string($0)]) }),
            ]
            if let id = item.id { o["id"] = .string(id) }
            return .object(o)
        }
    }

    public func makeParser() -> any AIStreamParser { Parser() }

    // MARK: Parser (§2.4, §2.8, §2.9, §2.10)

    static let chatStreamMessage = "Received a Chat Completions stream while using the OpenAI Responses API. "
        + "Switch this provider's API to Chat Completions."

    struct Parser: AIStreamParser {
        struct Item {
            var kind: String
            var id: String?
            var callID: String?
            var name: String?
            var arguments = ""
            var encrypted: String?
            var hadDelta = false
            var summaryIndex: Int?
            var started = false
            var done = false
        }

        private var started = false
        private var didOutput = false
        private var finished = false
        private var errorEmitted = false
        private var hasFunctionCall = false
        /// "completed" | "incomplete" | "failed" | "error"; nil until a terminal event.
        private var terminalStatus: String?
        private var incompleteReason: String?
        private var items: [Int: Item] = [:]
        private var indexByItemID: [String: Int] = [:]
        private var nextSyntheticIndex = -1

        mutating func consume(_ payload: String) throws -> [AIStreamEvent] {
            let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "[DONE]", let chunk = parseJSONObject(trimmed) else { return [] }
            let snippet = String(trimmed.prefix(2000))
            var events: [AIStreamEvent] = []

            switch chunk["type"]?.stringValue {
            case nil:
                if let error = chunk["error"], error != .null {
                    // HTTP 200 + {"error":…} (non-streaming fallback, §0.4).
                    terminalStatus = "error"; incompleteReason = nil
                    return try fail(AIProviderError.fromErrorValue(error, body: snippet))
                }
                if chunk["choices"]?.arrayValue != nil {
                    // Wrong endpoint: a Chat Completions chunk (§2.10). Not retryable.
                    return try fail(AIProviderError(status: nil, message: ResponsesCodec.chatStreamMessage, body: snippet))
                }
                guard chunk["output"]?.arrayValue != nil else { return [] }
                events = try decodeWholeResponse(chunk, snippet: snippet)

            case "response.created":
                if !started {
                    started = true
                    let r = chunk["response"]
                    events.append(.responseStarted(id: r?["id"]?.stringValue, model: r?["model"]?.stringValue))
                }

            case "response.output_item.added":
                guard let item = chunk["item"]?.objectValue else { return [] }
                events += itemAdded(item, index: chunk["output_index"]?.intValue)

            case "response.reasoning_summary_text.delta":
                guard let delta = chunk["delta"]?.stringValue, !delta.isEmpty else { return [] }
                let index = slot(chunk, kind: "reasoning")
                var item = items[index]!
                let summaryIndex = chunk["summary_index"]?.intValue ?? 0
                // A new summary part of the same item: keep one segment, separate with a blank line.
                let prefix = item.hadDelta && item.summaryIndex != summaryIndex ? "\n\n" : ""
                item.hadDelta = true
                item.summaryIndex = summaryIndex
                items[index] = item
                events.append(.reasoningDelta(prefix + delta, segmentID: Self.reasoningSegment(item, index)))

            case "response.output_text.delta":
                guard let delta = chunk["delta"]?.stringValue, !delta.isEmpty else { return [] }
                let index = slot(chunk, kind: "message")
                items[index]!.hadDelta = true
                events.append(.textDelta(delta, segmentID: items[index]!.id))

            case "response.function_call_arguments.delta":
                // Matched by output_index (the SDK does not use item_id, §2.8).
                guard let delta = chunk["delta"]?.stringValue, !delta.isEmpty,
                      let index = existingSlot(chunk), var item = items[index], item.kind == "function_call" else { return [] }
                item.arguments += delta
                items[index] = item
                if item.started, let id = item.callID { events.append(.toolCallArgumentsDelta(id: id, delta: delta)) }

            case "response.output_item.done":
                guard let item = chunk["item"]?.objectValue else { return [] }
                events += itemDone(item, index: chunk["output_index"]?.intValue)

            case "response.completed", "response.incomplete":
                let r = chunk["response"]
                if let usage = r?["usage"], usage.objectValue != nil { events.append(.usage(Self.usage(usage))) }
                terminalStatus = r?["status"]?.stringValue
                    ?? (chunk["type"]?.stringValue == "response.completed" ? "completed" : "incomplete")
                incompleteReason = r?["incomplete_details"]?["reason"]?.stringValue

            case "response.failed":
                let r = chunk["response"]
                if let usage = r?["usage"], usage.objectValue != nil { events.append(.usage(Self.usage(usage))) }
                terminalStatus = "failed"
                incompleteReason = r?["incomplete_details"]?["reason"]?.stringValue
                if let error = r?["error"], error["message"]?.stringValue != nil {
                    events += try fail(AIProviderError.fromErrorValue(error, body: snippet))
                }

            case "error":
                terminalStatus = "error"; incompleteReason = nil
                events += try fail(Self.errorFrame(chunk, body: snippet))

            default:
                // response.in_progress, content_part.*, *.done text events, reasoning_text.delta, … (§2.8).
                break
            }
            if events.contains(where: \.isOutput) { didOutput = true }
            return events
        }

        mutating func finish() -> [AIStreamEvent] {
            guard !finished else { return [] }
            finished = true
            let (reason, raw) = Self.finishReason(status: terminalStatus, reason: incompleteReason,
                                                  hasFunctionCall: hasFunctionCall)
            return [.finish(reason, raw: raw)]
        }

        // MARK: Items

        private mutating func itemAdded(_ item: [String: JSONValue], index rawIndex: Int?) -> [AIStreamEvent] {
            let kind = item["type"]?.stringValue ?? ""
            guard ["reasoning", "message", "function_call"].contains(kind) else { return [] }
            let index = rawIndex ?? syntheticIndex()
            var state = items[index] ?? Item(kind: kind)
            state.kind = kind
            if let id = Self.nonEmpty(item["id"]) { state.id = id; indexByItemID[id] = index }
            var events: [AIStreamEvent] = []
            switch kind {
            case "reasoning":
                if let enc = Self.nonEmpty(item["encrypted_content"]) { state.encrypted = enc }
            case "function_call":
                state.callID = Self.nonEmpty(item["call_id"]) ?? state.callID ?? AIToolCall.generatedId()
                state.name = Self.nonEmpty(item["name"]) ?? state.name
                if let args = item["arguments"]?.stringValue { state.arguments = args }
                if !state.started, let name = state.name, let id = state.callID {
                    state.started = true
                    events.append(.toolCallStart(id: id, name: name))
                    if !state.arguments.isEmpty { events.append(.toolCallArgumentsDelta(id: id, delta: state.arguments)) }
                }
            default:
                break
            }
            items[index] = state
            return events
        }

        private mutating func itemDone(_ item: [String: JSONValue], index rawIndex: Int?) -> [AIStreamEvent] {
            let kind = item["type"]?.stringValue ?? ""
            guard ["reasoning", "message", "function_call"].contains(kind) else { return [] }
            let itemID = Self.nonEmpty(item["id"])
            let index = rawIndex ?? itemID.flatMap { indexByItemID[$0] } ?? syntheticIndex()
            var state = items[index] ?? Item(kind: kind)
            state.kind = kind
            if let itemID { state.id = itemID; indexByItemID[itemID] = index }
            guard !state.done else { return [] }
            state.done = true
            var events: [AIStreamEvent] = []
            switch kind {
            case "reasoning":
                // Only a non-empty encrypted content may replace a stored one (§2.4).
                if let enc = Self.nonEmpty(item["encrypted_content"]) { state.encrypted = enc }
                let segment = Self.reasoningSegment(state, index)
                if !state.hadDelta {
                    // Non-streaming body or a gateway that skipped the deltas.
                    let texts = (item["summary"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.filter { !$0.isEmpty }
                    if !texts.isEmpty { events.append(.reasoningDelta(texts.joined(separator: "\n\n"), segmentID: segment)) }
                }
                let replay: ProviderReplay? = state.id == nil && state.encrypted == nil
                    ? nil : .responsesReasoning(itemID: state.id, encryptedContent: state.encrypted)
                events.append(.reasoningSegmentEnd(segmentID: segment, replay: replay))
            case "message":
                var hasText = state.hadDelta
                if !state.hadDelta {
                    let text = (item["content"]?.arrayValue ?? []).compactMap { part -> String? in
                        let type = part["type"]?.stringValue
                        guard type == nil || type == "output_text" else { return nil }
                        return part["text"]?.stringValue
                    }.joined()
                    if !text.isEmpty { hasText = true; events.append(.textDelta(text, segmentID: state.id)) }
                }
                let replay: ProviderReplay? = hasText ? state.id.map { .responsesMessage(itemID: $0) } : nil
                events.append(.textSegmentEnd(segmentID: state.id, replay: replay))
            default:  // function_call
                let callID = state.callID ?? Self.nonEmpty(item["call_id"]) ?? AIToolCall.generatedId()
                let name = Self.nonEmpty(item["name"]) ?? state.name ?? ""
                // `item.arguments` wins over the concatenated deltas (§2.8).
                var args: String
                switch item["arguments"] {
                case .string(let s)? where !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty: args = s
                case .object(let o)?: args = JSONValue.object(o).jsonString
                default: args = state.arguments
                }
                if args.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { args = "{}" }
                state.callID = callID; state.name = name; state.arguments = args
                if !name.isEmpty {
                    hasFunctionCall = true
                    events.append(.toolCall(id: callID, name: name, argumentsJSON: args, replay: nil))
                }
            }
            items[index] = state
            return events
        }

        /// A whole non-streaming body `{"id","output":[…],"usage",…}` (§8.6.2).
        private mutating func decodeWholeResponse(_ body: [String: JSONValue], snippet: String) throws -> [AIStreamEvent] {
            var events: [AIStreamEvent] = []
            if !started {
                started = true
                events.append(.responseStarted(id: body["id"]?.stringValue, model: body["model"]?.stringValue))
            }
            for (i, raw) in (body["output"]?.arrayValue ?? []).enumerated() {
                guard let item = raw.objectValue else { continue }
                events += itemAdded(item, index: i).filter { if case .toolCallArgumentsDelta = $0 { false } else { true } }
                events += itemDone(item, index: i)
            }
            if let usage = body["usage"], usage.objectValue != nil { events.append(.usage(Self.usage(usage))) }
            terminalStatus = body["status"]?.stringValue ?? "completed"
            incompleteReason = body["incomplete_details"]?["reason"]?.stringValue
            if events.contains(where: \.isOutput) { didOutput = true }
            if terminalStatus == "failed", let error = body["error"], error["message"]?.stringValue != nil {
                events += try fail(AIProviderError.fromErrorValue(error, body: snippet))
            }
            return events
        }

        // MARK: Helpers

        /// Throws before any output; afterwards yields `.error` once per stream (§2.10).
        private mutating func fail(_ error: AIProviderError) throws -> [AIStreamEvent] {
            if !didOutput { throw error }
            guard !errorEmitted else { return [] }
            errorEmitted = true
            return [.error(error)]
        }

        /// The slot of a delta event, creating the item when `output_item.added` was skipped.
        private mutating func slot(_ chunk: [String: JSONValue], kind: String) -> Int {
            if let index = existingSlot(chunk), items[index] != nil { return index }
            let index = chunk["output_index"]?.intValue ?? syntheticIndex()
            var item = Item(kind: kind)
            if let id = Self.nonEmpty(chunk["item_id"]) { item.id = id; indexByItemID[id] = index }
            items[index] = item
            return index
        }

        private func existingSlot(_ chunk: [String: JSONValue]) -> Int? {
            if let index = chunk["output_index"]?.intValue, items[index] != nil { return index }
            return Self.nonEmpty(chunk["item_id"]).flatMap { indexByItemID[$0] }
        }

        private mutating func syntheticIndex() -> Int {
            defer { nextSyntheticIndex -= 1 }
            return nextSyntheticIndex
        }

        static func reasoningSegment(_ item: Item, _ index: Int) -> String {
            item.id ?? "reasoning:\(index)"
        }

        static func nonEmpty(_ value: JSONValue?) -> String? {
            guard let s = value?.stringValue, !s.isEmpty else { return nil }
            return s
        }

        /// `{"type":"error","code","message"}` or `{"type":"error","error":{type,code,message}}` (§2.10).
        static func errorFrame(_ chunk: [String: JSONValue], body: String) -> AIProviderError {
            let nested = chunk["error"]?.objectValue
            func text(_ v: JSONValue?) -> String? {
                guard let v, v != .null else { return nil }
                return v.stringValue ?? v.jsonString
            }
            let message = chunk["message"]?.stringValue ?? nested?["message"]?.stringValue ?? "Unknown stream error"
            let code = text(chunk["code"]) ?? text(nested?["code"])
            let type = nested?["type"]?.stringValue
            return AIProviderError(status: AIProviderError.inferStatus(code: code, type: type), message: message, body: body)
        }

        /// §2.9: `incomplete_details.reason` plus "did this step call a function".
        static func finishReason(status: String?, reason: String?, hasFunctionCall: Bool) -> (AIFinishReason, String?) {
            switch reason {
            case "max_output_tokens": return (.length, reason)
            case "content_filter": return (.contentFilter, reason)
            case let r?: return (hasFunctionCall ? .toolCalls : .other, r)
            case nil:
                switch status {
                case nil: return (.other, nil)  // stream ended without a terminal event
                case "failed", "error": return (.error, "error")
                case let s?: return (hasFunctionCall ? .toolCalls : .stop, s)
                }
            }
        }

        /// §2.8 usage: missing input/output counts are 0.
        static func usage(_ u: JSONValue) -> AIUsage {
            AIUsage(
                inputTokens: u["input_tokens"]?.intValue ?? 0,
                cachedInputTokens: u["input_tokens_details"]?["cached_tokens"]?.intValue,
                outputTokens: u["output_tokens"]?.intValue ?? 0,
                reasoningTokens: u["output_tokens_details"]?["reasoning_tokens"]?.intValue
            )
        }
    }
}
