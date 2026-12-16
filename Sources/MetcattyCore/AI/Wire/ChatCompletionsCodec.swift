// Metcatty — GPL-3.0-or-later.
// OpenAI Chat Completions wire codec (docs/ai/spec-appendix-protocols.md §1).
// Used by openai, deepseek, qwen, kimi, zhipu, doubao, mimo, ollama,
// openrouter, hualong and custom providers (style=openai, openaiApi=chat).
import Foundation

public struct ChatCompletionsCodec: AIWireCodec {
    public init() {}

    public func url(baseURL: String, options: AIRequestOptions) -> URL? {
        URL(string: BaseURLNormalizer.stripTrailingSlashes(baseURL) + "/chat/completions")
    }

    /// AI SDK "reasoning model": o1 / o3 / o4-mini / gpt-5 (not gpt-5-chat), by model id prefix only (§1.2).
    public static func isReasoningModel(_ model: String) -> Bool {
        let m = model.lowercased()
        if m.hasPrefix("gpt-5") { return !m.hasPrefix("gpt-5-chat") }
        return m.hasPrefix("o1") || m.hasPrefix("o3") || m.hasPrefix("o4-mini")
    }

    /// gpt-5.1 … gpt-5.6 keep temperature/top_p when reasoning_effort is "none".
    static func supportsNonReasoningParameters(_ model: String) -> Bool {
        let m = model.lowercased()
        return (1...6).contains { m.hasPrefix("gpt-5.\($0)") }
    }

    public func body(messages: [AIMessage], options: AIRequestOptions) throws -> Data {
        let reasoningModel = Self.isReasoningModel(options.model)
        var wire = AIClient.wireMessages(messages)
        if reasoningModel {
            wire = wire.map { value in
                guard var o = value.objectValue, o["role"] == .string("system") else { return value }
                o["role"] = .string("developer")
                return .object(o)
            }
        }
        var body: [String: JSONValue] = [
            "model": .string(options.model),
            "messages": .array(wire),
        ]
        if !options.tools.isEmpty {
            body["tools"] = .array(options.tools.map { tool in
                .object([
                    "type": .string("function"),
                    "function": .object([
                        "name": .string(tool.name),
                        "description": .string(tool.description),
                        "parameters": tool.parameters,
                    ]),
                ])
            })
        }
        if options.stream {
            body["stream"] = .bool(true)
            body["stream_options"] = .object(["include_usage": .bool(true)])
        }
        let p = options.advanced
        if let max = p.maxTokens {
            body[reasoningModel ? "max_completion_tokens" : "max_tokens"] = .number(Double(max))
        }
        let keepSampling = !reasoningModel
            || (options.reasoningEffort == "none" && Self.supportsNonReasoningParameters(options.model))
        if keepSampling {
            if let t = p.temperature { body["temperature"] = .number(t) }
            if let t = p.topP { body["top_p"] = .number(t) }
        }
        if !reasoningModel {
            if let f = p.frequencyPenalty { body["frequency_penalty"] = .number(f) }
            if let f = p.presencePenalty { body["presence_penalty"] = .number(f) }
        }
        if let effort = options.reasoningEffort { body["reasoning_effort"] = .string(effort) }
        return try JSONEncoder().encode(JSONValue.object(body))
    }

    public func makeParser() -> any AIStreamParser { Parser() }

    // MARK: Parser (§1.3, §1.6, §1.7, §1.8)

    struct Parser: AIStreamParser {
        struct ToolAccumulator {
            var id: String?
            var name: String?
            var arguments = ""
            var startedId: String?
        }

        private var started = false
        private var didOutput = false
        private var hadText = false
        private var finished = false
        private var finishRaw: String?
        private var accumulators: [String: ToolAccumulator] = [:]
        private var order: [String] = []

        mutating func consume(_ payload: String) throws -> [AIStreamEvent] {
            let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "[DONE]", let chunk = parseJSONObject(trimmed) else { return [] }
            var events: [AIStreamEvent] = []

            if let error = chunk["error"], error != .null {
                let providerError = AIProviderError.fromErrorValue(error, body: String(trimmed.prefix(2000)))
                if !didOutput { throw providerError }
                return [.error(providerError)]
            }
            if !started, chunk["id"] != nil || chunk["model"] != nil {
                started = true
                events.append(.responseStarted(id: chunk["id"]?.stringValue, model: chunk["model"]?.stringValue))
            }
            if let usage = chunk["usage"], usage != .null { events.append(.usage(Self.usage(usage))) }

            for (position, choice) in (chunk["choices"]?.arrayValue ?? []).enumerated() {
                guard let c = choice.objectValue else { continue }
                // Streaming `delta`, or the non-streaming `message` (fallback path).
                let delta = c["delta"]?.objectValue ?? c["message"]?.objectValue ?? [:]
                let choiceIndex = c["index"]?.intValue ?? position
                if let rc = delta["reasoning_content"]?.stringValue, !rc.isEmpty {
                    events.append(.reasoningDelta(rc, segmentID: nil))
                    events.append(.chatReasoningContent(rc))
                } else if let r = delta["reasoning"]?.stringValue, !r.isEmpty {
                    events.append(.reasoningDelta(r, segmentID: nil))  // OpenRouter: display only
                }
                if position == 0, let content = delta["content"], let text = Self.text(content), !text.isEmpty {
                    hadText = true
                    events.append(.textDelta(text, segmentID: nil))
                }
                for (k, raw) in (delta["tool_calls"]?.arrayValue ?? []).enumerated() {
                    guard let tc = raw.objectValue else { continue }
                    events += mergeToolCall(tc, key: "\(choiceIndex):\(tc["index"]?.intValue ?? k)")
                }
                if position == 0, let reason = c["finish_reason"]?.stringValue, !reason.isEmpty {
                    finishRaw = reason
                }
            }
            if events.contains(where: \.isOutput) { didOutput = true }
            return events
        }

        private mutating func mergeToolCall(_ tc: [String: JSONValue], key: String) -> [AIStreamEvent] {
            if accumulators[key] == nil { accumulators[key] = ToolAccumulator(); order.append(key) }
            var acc = accumulators[key]!
            var events: [AIStreamEvent] = []
            if let id = tc["id"]?.stringValue, !id.isEmpty, acc.startedId == nil { acc.id = id }
            let fn = tc["function"]?.objectValue ?? [:]
            if let name = fn["name"]?.stringValue, !name.isEmpty, acc.name == nil { acc.name = name }
            var argDelta = ""
            switch fn["arguments"] {
            case .string(let s)?: argDelta = s
            case .some(.null), nil: break
            case .some(let v): argDelta = v.jsonString  // object-shaped arguments
            }
            acc.arguments += argDelta
            if acc.startedId == nil, let name = acc.name {
                let id = acc.id ?? AIToolCall.generatedId()
                acc.startedId = id
                events.append(.toolCallStart(id: id, name: name))
                if !acc.arguments.isEmpty { events.append(.toolCallArgumentsDelta(id: id, delta: acc.arguments)) }
            } else if let id = acc.startedId, !argDelta.isEmpty {
                events.append(.toolCallArgumentsDelta(id: id, delta: argDelta))
            }
            accumulators[key] = acc
            return events
        }

        mutating func finish() -> [AIStreamEvent] {
            guard !finished else { return [] }
            finished = true
            var events: [AIStreamEvent] = []
            if hadText { events.append(.textSegmentEnd(segmentID: nil, replay: nil)) }
            for key in order {
                guard let acc = accumulators[key], let name = acc.name, let id = acc.startedId else { continue }
                let args = acc.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
                events.append(.toolCall(id: id, name: name, argumentsJSON: args.isEmpty ? "{}" : args, replay: nil))
            }
            events.append(.finish(Self.finishReason(finishRaw), raw: finishRaw))
            return events
        }

        static func finishReason(_ raw: String?) -> AIFinishReason {
            switch raw {
            case "stop": .stop
            case "tool_calls", "function_call": .toolCalls
            case "length": .length
            case "content_filter": .contentFilter
            default: .other
            }
        }

        static func text(_ value: JSONValue) -> String? {
            switch value {
            case .string(let s): return s
            case .array(let parts):
                let pieces = parts.compactMap { p -> String? in
                    if case .string(let s) = p { return s }
                    return p["text"]?.stringValue
                }
                return pieces.joined()
            default: return nil
            }
        }

        /// Includes DeepSeek `prompt_cache_hit_tokens` normalization (§1.5).
        static func usage(_ u: JSONValue) -> AIUsage {
            let prompt = u["prompt_tokens"]?.intValue
            var cached = u["prompt_tokens_details"]?["cached_tokens"]?.intValue
            if cached == nil, let hit = u["prompt_cache_hit_tokens"]?.intValue, hit >= 0, hit <= (prompt ?? .max) {
                cached = hit
            }
            return AIUsage(
                inputTokens: prompt,
                cachedInputTokens: cached,
                outputTokens: u["completion_tokens"]?.intValue,
                reasoningTokens: u["completion_tokens_details"]?["reasoning_tokens"]?.intValue
            )
        }
    }
}
