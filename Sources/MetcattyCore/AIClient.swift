// Metcatty — GPL-3.0-or-later.
// Minimal OpenAI-compatible Chat Completions client with tool calling.
// Works with OpenAI, DeepSeek, Moonshot, Ollama (/v1), LM Studio, etc.
//
// Decoding is lenient (docs/ai/netcatty-catty-spec.md §5.3, D-01): missing
// `type` / `id` / `arguments` / `role`, object-shaped arguments, array-shaped
// content and HTTP 200 + {"error":…} bodies are all handled. Assistant
// `reasoning_content` and unknown assistant fields are kept and replayed on
// tool-call continuations (§5.4, D-02).
import Foundation

public struct AIToolCall: Codable, Hashable, Sendable {
    public struct Function: Codable, Hashable, Sendable {
        public var name: String
        /// Always a JSON string; object-shaped arguments are re-serialized.
        public var arguments: String

        public init(name: String, arguments: String) {
            self.name = name; self.arguments = arguments
        }

        enum CodingKeys: String, CodingKey { case name, arguments }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = (try? c.decodeIfPresent(LenientString.self, forKey: .name))?.value ?? ""
            let raw = (try? c.decodeIfPresent(JSONValue.self, forKey: .arguments)) ?? .null
            switch raw {
            case .null: arguments = "{}"
            case .string(let s): arguments = s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "{}" : s
            default: arguments = raw.jsonString
            }
        }
    }

    public var id: String
    public var type: String
    public var function: Function
    /// Provider data replayed with this call (Gemini `thoughtSignature`). Not part of the Chat wire form.
    public var replay: ProviderReplay? = nil

    public init(id: String, type: String = "function", function: Function, replay: ProviderReplay? = nil) {
        self.id = id; self.type = type; self.function = function; self.replay = replay
    }

    enum CodingKeys: String, CodingKey { case id, type, function }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawId = (try? c.decodeIfPresent(LenientString.self, forKey: .id))?.value ?? ""
        id = rawId.isEmpty ? Self.generatedId() : rawId
        // Gateways send "", "tool_call" or null; Chat Completions only knows "function".
        type = "function"
        function = (try? c.decodeIfPresent(Function.self, forKey: .function)) ?? Function(name: "", arguments: "{}")
    }

    public static func generatedId() -> String {
        "call_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(24)
    }
}

public struct AIMessage: Codable, Hashable, Sendable, Identifiable {
    public enum Role: String, Codable, Sendable { case system, user, assistant, tool }
    public var id = UUID()
    public var role: Role
    public var content: String?
    public var toolCalls: [AIToolCall]?
    public var toolCallId: String?
    /// DeepSeek thinking mode, Kimi thinking, …: must be sent back with tool calls.
    public var reasoningContent: String?
    /// Unknown non-empty assistant fields from the provider, replayed together
    /// with `reasoningContent` (Netcatty `openAIChatAssistantFields`).
    public var extraFields: [String: JSONValue]?
    /// Assistant reasoning blocks in order, with replay data (Anthropic
    /// signatures, Responses items). Also the text shown as "thinking".
    public var reasoningParts: [AIReasoningPart]?
    /// Replay data attached to the assistant text (Responses `msg_` id, Gemini signature).
    public var textReplay: ProviderReplay?
    /// "<style>|<baseURL>|<model>" of the request that produced this message.
    /// Replay data is only sent back to the same source (§5.1).
    public var replaySource: String?

    public init(
        role: Role, content: String?, toolCalls: [AIToolCall]? = nil, toolCallId: String? = nil,
        reasoningContent: String? = nil, extraFields: [String: JSONValue]? = nil
    ) {
        self.role = role; self.content = content; self.toolCalls = toolCalls; self.toolCallId = toolCallId
        self.reasoningContent = reasoningContent; self.extraFields = extraFields
    }

    public var hasToolCalls: Bool { !(toolCalls ?? []).isEmpty }

    /// Reasoning text for display (reasoning parts, else `reasoning_content`).
    public var reasoningText: String? {
        let parts = (reasoningParts ?? []).map(\.text).filter { !$0.isEmpty }
        if !parts.isEmpty { return parts.joined(separator: "\n\n") }
        return reasoningContent
    }

    /// Keys never replayed: either modelled above, display-only (`reasoning`,
    /// OpenRouter) or response-only OpenAI fields.
    static let knownKeys: Set<String> = [
        "role", "content", "tool_calls", "tool_call_id", "reasoning_content", "reasoning",
        "refusal", "annotations", "audio", "function_call", "name",
    ]

    private struct AnyKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        func key(_ s: String) -> AnyKey { AnyKey(stringValue: s) }
        let roleText = (try? c.decodeIfPresent(LenientString.self, forKey: key("role")))?.value ?? ""
        role = Role(rawValue: roleText.lowercased()) ?? .assistant
        content = (try? c.decodeIfPresent(FlexibleText.self, forKey: key("content")))?.text
        if let raw = try? c.decodeIfPresent([JSONValue].self, forKey: key("tool_calls")) {
            let calls = raw.compactMap { value -> AIToolCall? in
                guard case .object = value, let data = try? JSONEncoder().encode(value) else { return nil }
                return try? JSONDecoder().decode(AIToolCall.self, from: data)
            }
            toolCalls = calls.isEmpty ? nil : calls
        } else {
            toolCalls = nil
        }
        toolCallId = (try? c.decodeIfPresent(LenientString.self, forKey: key("tool_call_id")))?.value
        let reasoning = (try? c.decodeIfPresent(LenientString.self, forKey: key("reasoning_content")))?.value
        reasoningContent = (reasoning?.isEmpty ?? true) ? nil : reasoning
        var extras: [String: JSONValue] = [:]
        for k in c.allKeys where !Self.knownKeys.contains(k.stringValue) {
            if let v = try? c.decode(JSONValue.self, forKey: k), !v.isEmptyish { extras[k.stringValue] = v }
        }
        extraFields = extras.isEmpty ? nil : extras
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(JSONValue.object(wireObject(includeContinuation: true)))
    }

    /// The Chat Completions wire form of this message.
    /// - `content` is never null except on an assistant message with tool calls
    ///   and no text (D-10).
    /// - `reasoning_content` and pass-through fields are only written when
    ///   `includeContinuation` is true.
    public func wireObject(includeContinuation: Bool) -> [String: JSONValue] {
        var o: [String: JSONValue] = ["role": .string(role.rawValue)]
        let text = content ?? ""
        if role == .assistant, hasToolCalls {
            o["content"] = text.isEmpty ? .null : .string(text)
            o["tool_calls"] = .array((toolCalls ?? []).map { call in
                .object([
                    "id": .string(call.id),
                    "type": .string("function"),
                    "function": .object([
                        "name": .string(call.function.name),
                        "arguments": .string(call.function.arguments.isEmpty ? "{}" : call.function.arguments),
                    ]),
                ])
            })
        } else {
            o["content"] = .string(text)
        }
        if role == .tool { o["tool_call_id"] = .string(toolCallId ?? "") }
        if role == .assistant, includeContinuation {
            for (k, v) in extraFields ?? [:] where o[k] == nil { o[k] = v }
            if let r = reasoningContent, !r.isEmpty { o["reasoning_content"] = .string(r) }
        }
        return o
    }
}

/// One model reply.
public struct AICompletion: Sendable {
    public var message: AIMessage
    /// Chat Completions spelling: "stop", "tool_calls", "length", "content_filter", "error", "other".
    public var finishReason: String?
    public var usage: AIUsage?
    /// The model rejected tools and the request was retried without them (D-10).
    public var toolsWereDisabled = false

    public init(message: AIMessage, finishReason: String? = nil, usage: AIUsage? = nil) {
        self.message = message; self.finishReason = finishReason; self.usage = usage
    }
}

/// One reasoning block of an assistant message.
public struct AIReasoningPart: Codable, Hashable, Sendable {
    public var text: String
    public var replay: ProviderReplay?
    public init(text: String, replay: ProviderReplay? = nil) { self.text = text; self.replay = replay }
}

public struct AIConfig: Sendable, Equatable {
    public var baseURL: String
    public var model: String
    public var apiKey: String

    public init(baseURL: String, model: String, apiKey: String) {
        self.baseURL = baseURL; self.model = model; self.apiKey = apiKey
    }
}

public enum AIClientError: Error, LocalizedError, Equatable {
    case badURL
    /// Non-2xx status with the raw body.
    case http(Int, String)
    /// HTTP 200 whose body is an error object.
    case provider(String)
    /// The body is not a usable Chat Completions response.
    case decoding(path: String, detail: String, snippet: String)
    case emptyResponse

    public var errorDescription: String? {
        switch self {
        case .badURL:
            return String(localized: "Invalid AI base URL.")
        case .http(let code, let body):
            let detail = ProviderErrorBody.parse(Data(body.utf8))?.displayMessage ?? String(body.prefix(400))
            return String(localized: "AI request failed (\(code)): \(detail)")
        case .provider(let message):
            return String(localized: "The AI provider returned an error: \(message)")
        case .decoding(let path, let detail, let snippet):
            return String(localized: "Could not read the AI response (\(path): \(detail)). Response starts with: \(snippet)")
        case .emptyResponse:
            return String(localized: "AI returned an empty response.")
        }
    }
}

public struct AIClient: Sendable {
    public var target: AIRequestTarget
    public var tools: [AIToolSpec]
    public var advanced: ProviderAdvancedParams
    public var reasoningEffort: String?
    public var timeouts: AITimeouts
    /// Automatic retries before any output (AI SDK default: 2).
    public var maxRetries = 2

    public init(target: AIRequestTarget, tools: [AIToolSpec] = AIClient.defaultTools,
                advanced: ProviderAdvancedParams = ProviderAdvancedParams(), reasoningEffort: String? = nil,
                timeouts: AITimeouts = AITimeouts()) {
        self.target = target; self.tools = tools; self.advanced = advanced
        self.reasoningEffort = reasoningEffort; self.timeouts = timeouts
    }

    /// Legacy single-endpoint configuration: an OpenAI-compatible Chat Completions endpoint.
    public init(config: AIConfig) {
        var provider = ProviderConfig(id: "legacy", providerId: .custom, style: .openai, baseURL: config.baseURL, defaultModel: config.model)
        provider.openaiApi = .chat
        self.init(target: AIProviderResolver.resolve(provider, model: config.model, apiKey: config.apiKey))
    }

    /// Tools exposed to the model: the P0 + P1 Catty set (docs/ai/netcatty-catty-spec.md §7.1).
    public static let defaultTools: [AIToolSpec] = CattyTools.all.map(\.wireSpec)

    /// Chat Completions `messages`. Reasoning and pass-through fields are only
    /// replayed on assistant messages that carry tool calls or follow a tool
    /// message — the same rule as Netcatty's `applyOpenAIChatContinuationToBody`.
    public static func wireMessages(_ messages: [AIMessage]) -> [JSONValue] {
        var previousWasTool = false
        return messages.map { m in
            let continuation = m.role == .assistant && (m.hasToolCalls || previousWasTool)
            previousWasTool = m.role == .tool
            return .object(m.wireObject(includeContinuation: continuation))
        }
    }

    func options(stream: Bool, includeTools: Bool) -> AIRequestOptions {
        AIRequestOptions(model: target.model, tools: includeTools ? tools : [], stream: stream, advanced: advanced,
                         reasoningEffort: reasoningEffort, isOfficialAnthropic: target.isOfficialAnthropic)
    }

    /// The request body for `messages` (non-streaming; tests and diagnostics).
    public func requestBody(messages: [AIMessage], stream: Bool = false) throws -> Data {
        try target.codec.body(messages: messages, options: options(stream: stream, includeTools: true))
    }

    // MARK: Response decoding

    private struct Envelope: Decodable {
        struct Choice: Decodable {
            let message: AIMessage?
            let finishReason: String?
            enum CodingKeys: String, CodingKey { case message; case finishReason = "finish_reason" }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                message = try? c.decodeIfPresent(AIMessage.self, forKey: .message)
                finishReason = (try? c.decodeIfPresent(LenientString.self, forKey: .finishReason))?.value
            }
        }
        let choices: [Choice]
        let error: JSONValue?
        enum CodingKeys: String, CodingKey { case choices, error }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let raw = (try? c.decodeIfPresent([JSONValue].self, forKey: .choices)) ?? []
            choices = raw.compactMap { value in
                guard let data = try? JSONEncoder().encode(value) else { return nil }
                return try? JSONDecoder().decode(Choice.self, from: data)
            }
            error = try? c.decodeIfPresent(JSONValue.self, forKey: .error)
        }
    }

    /// Decodes a non-streaming Chat Completions body. Error bodies win over
    /// missing choices; undecodable bodies report the coding path and the
    /// first 300 characters.
    public static func decodeCompletion(_ data: Data) throws -> AICompletion {
        let envelope: Envelope
        do {
            envelope = try JSONDecoder().decode(Envelope.self, from: data)
        } catch let error as DecodingError {
            throw Self.decodingError(error, data: data)
        }
        guard let choice = envelope.choices.first else {
            if let error = envelope.error, error != .null {
                throw AIClientError.provider(ProviderErrorBody.parse(data)?.displayMessage ?? error.jsonString)
            }
            if let message = ProviderErrorBody.parse(data)?.displayMessage { throw AIClientError.provider(message) }
            throw AIClientError.emptyResponse
        }
        var message = choice.message ?? AIMessage(role: .assistant, content: nil)
        message.role = .assistant
        return AICompletion(message: message, finishReason: choice.finishReason)
    }

    static func decodingError(_ error: DecodingError, data: Data) -> AIClientError {
        let context: DecodingError.Context
        switch error {
        case .typeMismatch(_, let c), .valueNotFound(_, let c), .keyNotFound(_, let c), .dataCorrupted(let c): context = c
        @unknown default: return .decoding(path: "<root>", detail: "\(error)", snippet: snippet(data))
        }
        let path = context.codingPath.map { $0.intValue.map { "[\($0)]" } ?? $0.stringValue }.joined(separator: ".")
        return .decoding(path: path.isEmpty ? "<root>" : path, detail: context.debugDescription, snippet: snippet(data))
    }

    static func snippet(_ data: Data) -> String {
        let text = String(decoding: data.prefix(1200), as: UTF8.self)
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(text.prefix(300))
    }

    /// `CancellationError` and `URLError(.cancelled)` both mean "the user stopped" (D-11).
    public static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let url = error as? URLError, url.code == .cancelled { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }
}
