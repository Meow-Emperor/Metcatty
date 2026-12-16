// Metcatty — GPL-3.0-or-later.
// Protocol-neutral model stream (docs/ai/spec-appendix-protocols.md §8.5).
// The four wire codecs (Chat Completions, Responses, Anthropic Messages,
// Gemini) only ever produce `AIStreamEvent`s; tool execution, approvals and
// other local events live elsewhere.
import Foundation

/// Provider data that must be replayed verbatim on later turns (§5.1).
public enum ProviderReplay: Codable, Hashable, Sendable {
    /// Anthropic `thinking` block signature.
    case anthropicSignature(String)
    /// Anthropic `redacted_thinking` data.
    case anthropicRedacted(String)
    /// Responses API reasoning item (id + encrypted content, `store: false`).
    case responsesReasoning(itemID: String?, encryptedContent: String?)
    /// Responses API assistant message item id (`msg_…`).
    case responsesMessage(itemID: String)
    /// Gemini `thoughtSignature` on a text or functionCall part.
    case geminiThoughtSignature(String)
}

public enum AIFinishReason: String, Codable, Sendable {
    case stop, toolCalls, length, contentFilter, error, other

    /// The Chat Completions spelling used by `AICompletion.finishReason`.
    public var chatValue: String {
        switch self {
        case .stop: "stop"
        case .toolCalls: "tool_calls"
        case .length: "length"
        case .contentFilter: "content_filter"
        case .error: "error"
        case .other: "other"
        }
    }
}

public struct AIUsage: Codable, Hashable, Sendable {
    /// Total input (Anthropic: input + cache read + cache creation).
    public var inputTokens: Int?
    public var cachedInputTokens: Int?
    /// Total output (Gemini: candidates + thoughts).
    public var outputTokens: Int?
    public var reasoningTokens: Int?
    /// True when the numbers are local estimates rather than provider counts.
    public var estimated: Bool = false

    public init(inputTokens: Int? = nil, cachedInputTokens: Int? = nil, outputTokens: Int? = nil,
                reasoningTokens: Int? = nil, estimated: Bool = false) {
        self.inputTokens = inputTokens; self.cachedInputTokens = cachedInputTokens
        self.outputTokens = outputTokens; self.reasoningTokens = reasoningTokens; self.estimated = estimated
    }

    public var totalTokens: Int? {
        guard inputTokens != nil || outputTokens != nil else { return nil }
        return (inputTokens ?? 0) + (outputTokens ?? 0)
    }

    /// Adds another step's usage (multi-step tool loops accumulate).
    public func adding(_ other: AIUsage) -> AIUsage {
        func sum(_ a: Int?, _ b: Int?) -> Int? { a == nil && b == nil ? nil : (a ?? 0) + (b ?? 0) }
        return AIUsage(
            inputTokens: sum(inputTokens, other.inputTokens),
            cachedInputTokens: sum(cachedInputTokens, other.cachedInputTokens),
            outputTokens: sum(outputTokens, other.outputTokens),
            reasoningTokens: sum(reasoningTokens, other.reasoningTokens),
            estimated: estimated || other.estimated
        )
    }
}

/// An error reported by the provider (HTTP status, error body or error frame).
public struct AIProviderError: Error, LocalizedError, Hashable, Sendable {
    /// HTTP status, or the status inferred from an error frame (§1.8 `getStatusCode`).
    public var status: Int?
    public var message: String
    /// Raw body / frame (for classification and diagnostics).
    public var body: String?
    /// Seconds from `Retry-After` / `retry-after-ms`, when present.
    public var retryAfter: TimeInterval?

    public init(status: Int?, message: String, body: String? = nil, retryAfter: TimeInterval? = nil) {
        self.status = status; self.message = message; self.body = body; self.retryAfter = retryAfter
    }

    /// Same text shape as Netcatty's main process: "HTTP <status>: <detail>".
    public var errorDescription: String? {
        if let status { return "HTTP \(status): \(message)" }
        return message
    }

    /// AI SDK `APICallError.isRetryable`: 408, 409, 429 or ≥ 500.
    public var isRetryable: Bool {
        guard let status else { return false }
        return status == 408 || status == 409 || status == 429 || status >= 500
    }

    /// Status inferred from an error frame's `code` / `type` (§1.8 `getStatusCode`).
    public static func inferStatus(code: String?, type: String?) -> Int {
        if let code, let n = Int(code.trimmingCharacters(in: .whitespaces)), (400...599).contains(n) { return n }
        let text = ((code ?? "") + " " + (type ?? "")).lowercased()
        if text.contains("request_too_large") || text.contains("too_large") { return 413 }
        if text.contains("insufficient_quota") || text.contains("rate_limit") || text.contains("resource_exhausted") { return 429 }
        if text.contains("authentication") || text.contains("unauthenticated") { return 401 }
        if text.contains("permission") { return 403 }
        if text.contains("not_found") { return 404 }
        if text.contains("invalid") || text.contains("bad_request") || text.contains("context_length")
            || text.contains("failed_precondition") { return 400 }
        if text.contains("overload") || text.contains("unavailable") { return 503 }
        if text.contains("timeout") || text.contains("deadline_exceeded") { return 504 }
        return 500
    }

    /// Builds an error from a JSON error object (`{"message","type","code"}`) or string.
    public static func fromErrorValue(_ value: JSONValue, body: String?, status: Int? = nil) -> AIProviderError {
        switch value {
        case .object(let o):
            let message = o["message"]?.stringValue ?? o["error"]?.stringValue ?? value.jsonString
            let code = o["code"].map { $0.stringValue ?? $0.jsonString }
            let type = o["type"]?.stringValue ?? o["status"]?.stringValue
            return AIProviderError(status: status ?? inferStatus(code: code, type: type), message: message, body: body)
        case .string(let s):
            return AIProviderError(status: status ?? 500, message: s, body: body)
        default:
            return AIProviderError(status: status ?? 500, message: value.jsonString, body: body)
        }
    }
}

/// Protocol-neutral model output (§8.5).
public enum AIStreamEvent: Hashable, Sendable {
    /// Response id / model (not "output"; does not block retries).
    case responseStarted(id: String?, model: String?)
    case textDelta(String, segmentID: String?)
    case textSegmentEnd(segmentID: String?, replay: ProviderReplay?)
    case reasoningDelta(String, segmentID: String?)
    case reasoningSegmentEnd(segmentID: String?, replay: ProviderReplay?)
    /// Chat Completions `reasoning_content`, only replayed on the next request (§5.2).
    case chatReasoningContent(String)
    case toolCallStart(id: String, name: String)
    case toolCallArgumentsDelta(id: String, delta: String)
    /// Complete call; `argumentsJSON` is never empty ("{}" at least).
    case toolCall(id: String, name: String, argumentsJSON: String, replay: ProviderReplay?)
    /// Usage of this step (later values replace earlier ones within a step).
    case usage(AIUsage)
    case finish(AIFinishReason, raw: String?)
    /// A stream error after output was produced. Errors before any output are thrown instead.
    case error(AIProviderError)

    /// "Output" per §8.5: text, reasoning or tool calls.
    public var isOutput: Bool {
        switch self {
        case .textDelta, .reasoningDelta, .toolCallStart, .toolCall: true
        default: false
        }
    }
}

/// A tool definition, serialized per protocol by each codec.
public struct AIToolSpec: Hashable, Sendable {
    public var name: String
    public var description: String
    /// JSON Schema object.
    public var parameters: JSONValue

    public init(name: String, description: String, parameters: JSONValue) {
        self.name = name; self.description = description; self.parameters = parameters
    }
}

/// Sampling parameters (docs/ai/spec-appendix-providers.md §1.4). Nil fields are not sent.
public struct ProviderAdvancedParams: Codable, Hashable, Sendable {
    public var maxTokens: Int?
    public var temperature: Double?
    public var topP: Double?
    public var frequencyPenalty: Double?
    public var presencePenalty: Double?
    /// "low" | "medium" | "high" | "xhigh" | "max"; "" / "default" mean "do not send".
    public var reasoningEffort: String?

    public init(maxTokens: Int? = nil, temperature: Double? = nil, topP: Double? = nil,
                frequencyPenalty: Double? = nil, presencePenalty: Double? = nil, reasoningEffort: String? = nil) {
        self.maxTokens = maxTokens; self.temperature = temperature; self.topP = topP
        self.frequencyPenalty = frequencyPenalty; self.presencePenalty = presencePenalty; self.reasoningEffort = reasoningEffort
    }

    public static let reasoningEffortOptions = ["low", "medium", "high", "xhigh", "max"]

    /// Save-time clamping (ProviderConfigForm.tsx:377-386).
    public func clamped() -> ProviderAdvancedParams {
        func clamp(_ v: Double?, _ lo: Double, _ hi: Double) -> Double? { v.map { min(max($0, lo), hi) } }
        let effort = reasoningEffort?.trimmingCharacters(in: .whitespaces).lowercased()
        return ProviderAdvancedParams(
            maxTokens: maxTokens.flatMap { $0 > 0 ? max(1, $0) : nil },
            temperature: clamp(temperature, 0, 2),
            topP: clamp(topP, 0, 1),
            frequencyPenalty: clamp(frequencyPenalty, -2, 2),
            presencePenalty: clamp(presencePenalty, -2, 2),
            reasoningEffort: effort.flatMap { Self.reasoningEffortOptions.contains($0) ? $0 : nil }
        )
    }

    /// The effort to send, or nil (`resolveEffectiveCattyReasoningEffort`, chip first).
    public func effectiveReasoningEffort(chip: String? = nil) -> String? {
        if let chip = chip?.trimmingCharacters(in: .whitespaces), !chip.isEmpty, chip != "default" { return chip }
        let value = reasoningEffort?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        return value.isEmpty || value == "default" ? nil : value
    }

    public var isEmpty: Bool { self == ProviderAdvancedParams() }
}

/// Everything a codec needs besides the messages.
public struct AIRequestOptions: Sendable {
    public var model: String
    public var tools: [AIToolSpec]
    public var stream: Bool
    public var advanced: ProviderAdvancedParams
    /// Effective reasoning effort (already resolved), or nil.
    public var reasoningEffort: String?
    /// Anthropic: the request goes to api.anthropic.com (explicit cache_control, §6.1).
    public var isOfficialAnthropic: Bool

    public init(model: String, tools: [AIToolSpec] = [], stream: Bool = true,
                advanced: ProviderAdvancedParams = ProviderAdvancedParams(), reasoningEffort: String? = nil,
                isOfficialAnthropic: Bool = false) {
        self.model = model; self.tools = tools; self.stream = stream; self.advanced = advanced
        self.reasoningEffort = reasoningEffort; self.isOfficialAnthropic = isOfficialAnthropic
    }
}

/// Incremental parser for one response. `consume` gets one SSE `data:` payload
/// (or, for non-streaming fallbacks, the whole JSON body); it throws an
/// `AIProviderError` for an error frame that arrives before any output and
/// returns `.error` for one after output. `finish` flushes pending state
/// (tool calls, segment ends, `.finish`).
public protocol AIStreamParser {
    mutating func consume(_ payload: String) throws -> [AIStreamEvent]
    mutating func finish() -> [AIStreamEvent]
}

/// One wire protocol.
public protocol AIWireCodec: Sendable {
    /// Request URL for `baseURL` (already normalized by `AIProviderResolver`).
    func url(baseURL: String, options: AIRequestOptions) -> URL?
    /// JSON body. `messages` include the system prompt first; histories are already repaired.
    func body(messages: [AIMessage], options: AIRequestOptions) throws -> Data
    func makeParser() -> any AIStreamParser
}

extension AIWireCodec {
    /// Parses a complete non-streaming JSON body with the same parser.
    public func decodeNonStreaming(_ data: Data) throws -> [AIStreamEvent] {
        var parser = makeParser()
        var events = try parser.consume(String(decoding: data, as: UTF8.self))
        events += parser.finish()
        return events
    }
}

/// `extractSseDataPayload` (Netcatty sseDataLine.cjs): trim, must start with
/// "data:", drop at most one leading space. Every `data:` line is one event.
public func extractSSEDataPayload(_ rawLine: some StringProtocol) -> String? {
    let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
    guard line.hasPrefix("data:") else { return nil }
    var payload = line.dropFirst(5)
    if payload.first == " " { payload = payload.dropFirst() }
    return String(payload)
}

/// Splits a whole SSE text into `data:` payloads, dropping `[DONE]` (tests, fallbacks).
public func sseDataPayloads(_ text: String) -> [String] {
    text.split(omittingEmptySubsequences: true, whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" })
        .compactMap { extractSSEDataPayload($0) }
        .filter { $0.trimmingCharacters(in: .whitespaces) != "[DONE]" }
}

/// Runs a parser over a full SSE text (tests).
public func parseSSE(_ text: String, with codec: any AIWireCodec) throws -> [AIStreamEvent] {
    var parser = codec.makeParser()
    var events: [AIStreamEvent] = []
    for payload in sseDataPayloads(text) { events += try parser.consume(payload) }
    events += parser.finish()
    return events
}

/// Parses a payload into a JSON object, or nil when it is not a JSON object.
public func parseJSONObject(_ payload: String) -> [String: JSONValue]? {
    guard let data = payload.data(using: .utf8),
          let value = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
    return value.objectValue
}

extension JSONValue {
    public var intValue: Int? {
        switch self {
        case .number(let n): Int(exactly: n.rounded()) ?? Int(n)
        case .string(let s): Int(s)
        default: nil
        }
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public subscript(key: String) -> JSONValue? { objectValue?[key] }
}
