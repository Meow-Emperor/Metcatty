// Metcatty — GPL-3.0-or-later.
// Google Gemini wire codec (docs/ai/spec-appendix-protocols.md §4, §5.4–§5.5,
// §8.5, §8.7). Used by style=google providers.
import Foundation

public struct GeminiCodec: AIWireCodec {
    public init() {}

    /// Official sentinel for a Gemini 3 functionCall replayed without a signature (§4.5).
    public static let skipThoughtSignature = "skip_thought_signature_validator"

    public func url(baseURL: String, options: AIRequestOptions) -> URL? {
        let base = BaseURLNormalizer.stripTrailingSlashes(baseURL)
        let model = options.model.hasPrefix("models/") ? String(options.model.dropFirst(7)) : options.model
        let action = options.stream ? ":streamGenerateContent?alt=sse" : ":generateContent"
        return URL(string: "\(base)/models/\(model)\(action)")
    }

    // MARK: Model families

    static func bareModel(_ model: String) -> String {
        let m = model.trimmingCharacters(in: .whitespaces).lowercased()
        return m.hasPrefix("models/") ? String(m.dropFirst(7)) : m
    }

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    /// Gemini 3 (`/^gemini-3[.-]/`, also after a path prefix).
    public static func isGemini3(_ model: String) -> Bool {
        matches(bareModel(model), #"(^|/)gemini-3[.-]"#)
    }

    /// Gemma models get the system prompt folded into the first user turn (§4.6).
    public static func isGemma(_ model: String) -> Bool {
        matches(bareModel(model), #"(^|/)gemma-"#)
    }

    // MARK: Request body (§4.2, §4.4–§4.6, §8.7)

    private struct Content {
        var role: String
        var parts: [JSONValue]
        var json: JSONValue { .object(["role": .string(role), "parts": .array(parts)]) }
    }

    private static func signature(_ replay: ProviderReplay?) -> String? {
        if case .geminiThoughtSignature(let s)? = replay, !s.isEmpty { return s }
        return nil
    }

    /// Tool arguments as a JSON object (`args` must be a Struct); invalid / non-object JSON becomes `{}`.
    static func argsObject(_ json: String) -> JSONValue {
        let trimmed = json.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data),
              case .object = value else { return .object([:]) }
        return value
    }

    public func body(messages: [AIMessage], options: AIRequestOptions) throws -> Data {
        let gemini3 = Self.isGemini3(options.model)
        var systemTexts: [String] = []
        var contents: [Content] = []
        var toolNames: [String: String] = [:]
        var pendingResponses: [JSONValue] = []

        func flushResponses() {
            guard !pendingResponses.isEmpty else { return }
            contents.append(Content(role: "user", parts: pendingResponses))
            pendingResponses = []
        }

        for message in messages {
            switch message.role {
            case .system:
                if let text = message.content, !text.isEmpty { systemTexts.append(text) }
            case .user:
                flushResponses()
                if let text = message.content, !text.isEmpty {
                    contents.append(Content(role: "user", parts: [.object(["text": .string(text)])]))
                }
            case .assistant:
                flushResponses()
                var parts: [JSONValue] = []
                if let text = message.content, !text.isEmpty {
                    var part: [String: JSONValue] = ["text": .string(text)]
                    if let sig = Self.signature(message.textReplay) { part["thoughtSignature"] = .string(sig) }
                    parts.append(.object(part))
                }
                // Gemini reasoning (`thought: true`) is display-only and never replayed (§4.5).
                for (index, call) in (message.toolCalls ?? []).enumerated() {
                    toolNames[call.id] = call.function.name
                    var fc: [String: JSONValue] = [
                        "name": .string(call.function.name),
                        "args": Self.argsObject(call.function.arguments),
                    ]
                    if !call.id.isEmpty { fc["id"] = .string(call.id) }
                    var part: [String: JSONValue] = ["functionCall": .object(fc)]
                    if let sig = Self.signature(call.replay) {
                        part["thoughtSignature"] = .string(sig)
                    } else if gemini3, index == 0 {
                        // Only the first call of a step carries the signature on Gemini 3 (§4.6 note).
                        part["thoughtSignature"] = .string(Self.skipThoughtSignature)
                    }
                    parts.append(.object(part))
                }
                if !parts.isEmpty { contents.append(Content(role: "model", parts: parts)) }
            case .tool:
                let id = message.toolCallId ?? ""
                let name = toolNames[id] ?? "unknown"
                var response: [String: JSONValue] = [
                    "name": .string(name),
                    "response": .object(["name": .string(name), "content": .string(message.content ?? "")]),
                ]
                if !id.isEmpty { response["id"] = .string(id) }
                pendingResponses.append(.object(["functionResponse": .object(response)]))
            }
        }
        flushResponses()

        var body: [String: JSONValue] = [:]
        if !systemTexts.isEmpty {
            if Self.isGemma(options.model) {
                let folded: JSONValue = .object(["text": .string(systemTexts.joined(separator: "\n\n") + "\n\n")])
                if let first = contents.firstIndex(where: { $0.role == "user" }) {
                    contents[first].parts.insert(folded, at: 0)
                } else {
                    contents.insert(Content(role: "user", parts: [folded]), at: 0)
                }
            } else {
                body["systemInstruction"] = .object([
                    "parts": .array(systemTexts.map { .object(["text": .string($0)]) }),
                ])
            }
        }
        body["contents"] = .array(contents.map(\.json))

        if !options.tools.isEmpty {
            let declarations: [JSONValue] = options.tools.map { tool in
                var d: [String: JSONValue] = ["name": .string(tool.name), "description": .string(tool.description)]
                if let parameters = Self.openAPISchema(tool.parameters) { d["parameters"] = parameters }
                return .object(d)
            }
            body["tools"] = .array([.object(["functionDeclarations": .array(declarations)])])
        }

        var generation: [String: JSONValue] = [:]
        let p = options.advanced
        if let max = p.maxTokens { generation["maxOutputTokens"] = .number(Double(max)) }
        if let t = p.temperature { generation["temperature"] = .number(t) }
        if let t = p.topP { generation["topP"] = .number(t) }
        if let thinking = Self.thinkingConfig(model: options.model, effort: options.reasoningEffort) {
            generation["thinkingConfig"] = thinking
        }
        if !generation.isEmpty { body["generationConfig"] = .object(generation) }
        return try JSONEncoder().encode(JSONValue.object(body))
    }

    // MARK: Reasoning effort → thinkingConfig (§5.4, §5.5)

    static let reasoningRank = ["off", "minimal", "low", "medium", "high", "xhigh", "max"]

    /// Visible levels for a Gemini model (§5.4); empty when the model does not think.
    static func thinkingLevels(_ model: String) -> [String] {
        let m = bareModel(model)
        guard matches(m, #"gemini-3|gemini-2\.5|gemini-2\.0-flash-thinking|thinking"#) else { return [] }
        if isGemini3(model) {
            if m.contains("flash-lite-image") { return ["minimal", "high"] }
            if m.contains("gemini-3.7"), m.contains("flash") { return ["low", "medium", "high"] }
            if m.contains("pro"), !m.contains("flash") {
                return m.contains("gemini-3.1") ? ["low", "medium", "high"] : ["low", "high"]
            }
            if m.contains("flash") { return ["minimal", "low", "medium", "high"] }
            return ["low", "medium", "high"]
        }
        let canDisable = matches(m, "flash-lite|flash") && !m.contains("pro")
        return canDisable ? ["off", "low", "medium", "high"] : ["low", "medium", "high"]
    }

    /// `resolveVisibleCattyThinkingLevel` (§5.3).
    static func resolveLevel(_ effort: String, levels: [String]) -> String? {
        guard let first = levels.first else { return nil }
        if levels.contains(effort) { return effort }
        if effort == "off" { return levels.contains("minimal") ? "minimal" : first }
        guard let rank = reasoningRank.firstIndex(of: effort) else { return first }
        if let higher = reasoningRank[(rank + 1)...].first(where: levels.contains) { return higher }
        return reasoningRank[..<rank].reversed().first(where: levels.contains)
    }

    /// `generationConfig.thinkingConfig`, or nil when nothing should be sent.
    public static func thinkingConfig(model: String, effort: String?) -> JSONValue? {
        let e = effort?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        guard !e.isEmpty, e != "default" else { return nil }
        let levels = thinkingLevels(model)
        guard !levels.isEmpty else { return nil }
        if isGemini3(model) {
            // No "off" on Gemini 3: the closest is "minimal" when the model has it, else the default.
            if e == "off", !levels.contains("minimal") { return nil }
            guard let level = resolveLevel(e, levels: levels) else { return nil }
            return .object(["thinkingLevel": .string(level), "includeThoughts": .bool(level != "minimal")])
        }
        // Gemini 2.5 and other thinking models: budgets. "off" only where the model can turn thinking off.
        if e == "off", !levels.contains("off") { return nil }
        guard let level = resolveLevel(e, levels: levels) else { return nil }
        let budget: Int
        switch level {
        case "off": return .object(["thinkingBudget": .number(0), "includeThoughts": .bool(false)])
        case "low": budget = 1024
        case "medium": budget = 8192
        default: budget = 16384
        }
        return .object(["thinkingBudget": .number(Double(budget)), "includeThoughts": .bool(true)])
    }

    // MARK: JSON Schema → Gemini OpenAPI subset (`convertJSONSchemaToOpenAPISchema`, §4.6)

    private static func isEmptyObjectSchema(_ s: [String: JSONValue]) -> Bool {
        guard s["type"] == .string("object") else { return false }
        let props = s["properties"]
        let noProps = props == nil || props == .null || props?.objectValue?.isEmpty == true
        let additional = s["additionalProperties"]
        let noAdditional = additional == nil || additional == .null || additional == .bool(false)
        return noProps && noAdditional
    }

    /// Unknown keywords (`$schema`, `additionalProperties`, …) are dropped; the root
    /// empty-object schema becomes nil (no `parameters`).
    static func openAPISchema(_ schema: JSONValue, isRoot: Bool = true) -> JSONValue? {
        switch schema {
        case .null:
            return nil
        case .bool:
            return .object(["type": .string("boolean"), "properties": .object([:])])
        case .object(let s):
            if isEmptyObjectSchema(s) {
                if isRoot { return nil }
                if let d = s["description"]?.stringValue, !d.isEmpty {
                    return .object(["type": .string("object"), "description": .string(d)])
                }
                return .object(["type": .string("object")])
            }
            var r: [String: JSONValue] = [:]
            if let d = s["description"], !d.isEmptyish { r["description"] = d }
            if let req = s["required"], req != .null { r["required"] = req }
            if let f = s["format"], !f.isEmptyish { r["format"] = f }
            if let c = s["const"] { r["enum"] = .array([c]) }
            if let t = s["type"], t != .null {
                if case .array(let types) = t {
                    let nonNull = types.filter { $0 != .string("null") }
                    if nonNull.isEmpty {
                        r["type"] = .string("null")
                    } else {
                        r["anyOf"] = .array(nonNull.map { .object(["type": $0]) })
                        if nonNull.count != types.count { r["nullable"] = .bool(true) }
                    }
                } else {
                    r["type"] = t
                }
            }
            if let e = s["enum"] { r["enum"] = e }
            if let props = s["properties"]?.objectValue {
                r["properties"] = .object(props.compactMapValues { openAPISchema($0, isRoot: false) })
            }
            if let items = s["items"], items != .null {
                if case .array(let list) = items {
                    r["items"] = .array(list.compactMap { openAPISchema($0, isRoot: false) })
                } else if let converted = openAPISchema(items, isRoot: false) {
                    r["items"] = converted
                }
            }
            if let all = s["allOf"]?.arrayValue {
                r["allOf"] = .array(all.compactMap { openAPISchema($0, isRoot: false) })
            }
            if let any = s["anyOf"]?.arrayValue {
                let isNull: (JSONValue) -> Bool = { $0["type"] == .string("null") }
                if any.contains(where: isNull) {
                    let nonNull = any.filter { !isNull($0) }
                    if nonNull.count == 1 {
                        if let converted = openAPISchema(nonNull[0], isRoot: false)?.objectValue {
                            r["nullable"] = .bool(true)
                            r.merge(converted) { _, new in new }
                        }
                    } else {
                        r["anyOf"] = .array(nonNull.compactMap { openAPISchema($0, isRoot: false) })
                        r["nullable"] = .bool(true)
                    }
                } else {
                    r["anyOf"] = .array(any.compactMap { openAPISchema($0, isRoot: false) })
                }
            }
            if let one = s["oneOf"]?.arrayValue {
                r["oneOf"] = .array(one.compactMap { openAPISchema($0, isRoot: false) })
            }
            if let minLength = s["minLength"] { r["minLength"] = minLength }
            return .object(r)
        default:
            return .object([:])
        }
    }

    // MARK: Parser (§4.3, §4.7–§4.9)

    public func makeParser() -> any AIStreamParser { Parser() }

    struct Parser: AIStreamParser {
        enum Segment { case text, reasoning }

        private var started = false
        private var didOutput = false
        private var finished = false
        private var open: Segment?
        private var segmentID: String?
        private var segmentSignature: String?
        private var segmentCounter = 0
        private var hasToolCalls = false
        private var finishRaw: String?
        private var blockReason: String?

        mutating func consume(_ payload: String) throws -> [AIStreamEvent] {
            let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "[DONE]", let data = trimmed.data(using: .utf8),
                  let value = try? JSONDecoder().decode(JSONValue.self, from: data) else { return [] }
            // Non-SSE `streamGenerateContent` returns a JSON array of chunks; accept it too.
            let chunks: [[String: JSONValue]]
            switch value {
            case .object(let o): chunks = [o]
            case .array(let a): chunks = a.compactMap(\.objectValue)
            default: return []
            }
            var events: [AIStreamEvent] = []
            for chunk in chunks {
                events += try handle(chunk, raw: trimmed)
            }
            return events
        }

        private mutating func handle(_ chunk: [String: JSONValue], raw: String) throws -> [AIStreamEvent] {
            if let error = chunk["error"], error != .null {
                let providerError = Self.providerError(error, body: String(raw.prefix(2000)))
                if !didOutput { throw providerError }
                return [.error(providerError)]
            }
            var events: [AIStreamEvent] = []
            let responseID = chunk["responseId"]?.stringValue
            let model = chunk["modelVersion"]?.stringValue
            if !started, responseID != nil || model != nil {
                started = true
                events.append(.responseStarted(id: responseID, model: model))
            }
            if let reason = chunk["promptFeedback"]?["blockReason"]?.stringValue, !reason.isEmpty {
                blockReason = reason
            }
            // Only the first candidate is read (§4.7).
            if let candidate = chunk["candidates"]?.arrayValue?.first?.objectValue {
                for part in candidate["content"]?["parts"]?.arrayValue ?? [] {
                    events += handlePart(part)
                }
                if let reason = candidate["finishReason"]?.stringValue, !reason.isEmpty {
                    finishRaw = reason
                }
            }
            if let usage = chunk["usageMetadata"], usage.objectValue != nil {
                events.append(.usage(Self.usage(usage)))
            }
            if events.contains(where: \.isOutput) { didOutput = true }
            return events
        }

        private mutating func handlePart(_ value: JSONValue) -> [AIStreamEvent] {
            guard let part = value.objectValue else { return [] }
            let signature = part["thoughtSignature"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }

            if let call = part["functionCall"]?.objectValue {
                var events = closeSegment()
                guard let name = call["name"]?.stringValue, !name.isEmpty else { return events }
                let id = call["id"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? AIToolCall.generatedId()
                let args: String
                switch call["args"] {
                case nil, .null?: args = "{}"
                case .string(let s)?: args = s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "{}" : s
                case let other?: args = other.jsonString
                }
                hasToolCalls = true
                events.append(.toolCallStart(id: id, name: name))
                events.append(.toolCall(id: id, name: name, argumentsJSON: args,
                                        replay: signature.map { .geminiThoughtSignature($0) }))
                return events
            }

            guard let text = part["text"]?.stringValue else { return [] }
            let thoughtValue = part["thought"]
            let isThought = thoughtValue?.boolValue == true || thoughtValue?.stringValue?.lowercased() == "true"
            let kind: Segment = isThought ? .reasoning : .text
            if text.isEmpty {
                // `{text:"", thoughtSignature}` only updates the open segment's signature.
                if open == kind, let signature { segmentSignature = signature }
                return []
            }
            var events: [AIStreamEvent] = []
            if open != kind {
                events += closeSegment()
                open = kind
                segmentID = (isThought ? "r" : "t") + String(segmentCounter)
                segmentCounter += 1
            }
            if let signature { segmentSignature = signature }
            events.append(isThought ? .reasoningDelta(text, segmentID: segmentID) : .textDelta(text, segmentID: segmentID))
            return events
        }

        private mutating func closeSegment() -> [AIStreamEvent] {
            let replay = segmentSignature.map { ProviderReplay.geminiThoughtSignature($0) }
            let id = segmentID
            let kind = open
            open = nil
            segmentID = nil
            segmentSignature = nil
            switch kind {
            case .text?: return [.textSegmentEnd(segmentID: id, replay: replay)]
            case .reasoning?: return [.reasoningSegmentEnd(segmentID: id, replay: replay)]
            case nil: return []
            }
        }

        mutating func finish() -> [AIStreamEvent] {
            guard !finished else { return [] }
            finished = true
            var events = closeSegment()
            let reason = Self.finishReason(finishRaw, hasToolCalls: hasToolCalls, blockReason: blockReason)
            events.append(.finish(reason, raw: finishRaw ?? blockReason))
            return events
        }

        /// `mapGoogleFinishReason` (§4.8); a blocked prompt without a finish reason is a content filter (§4.9).
        static func finishReason(_ raw: String?, hasToolCalls: Bool, blockReason: String?) -> AIFinishReason {
            guard let raw else {
                if blockReason != nil { return .contentFilter }
                return hasToolCalls ? .toolCalls : .other
            }
            switch raw.uppercased() {
            case "STOP": return hasToolCalls ? .toolCalls : .stop
            case "MAX_TOKENS": return .length
            case "SAFETY", "RECITATION", "BLOCKLIST", "PROHIBITED_CONTENT", "SPII", "IMAGE_SAFETY": return .contentFilter
            case "MALFORMED_FUNCTION_CALL": return .error
            default: return .other
            }
        }

        /// Google RPC status names → HTTP status (`inferStatus` does not know most of them).
        static func googleStatus(_ status: String?) -> Int? {
            switch status?.uppercased() {
            case "INVALID_ARGUMENT", "FAILED_PRECONDITION", "OUT_OF_RANGE": 400
            case "UNAUTHENTICATED": 401
            case "PERMISSION_DENIED": 403
            case "NOT_FOUND": 404
            case "ABORTED", "ALREADY_EXISTS": 409
            case "RESOURCE_EXHAUSTED": 429
            case "INTERNAL", "UNKNOWN", "DATA_LOSS": 500
            case "UNIMPLEMENTED": 501
            case "UNAVAILABLE": 503
            case "DEADLINE_EXCEEDED": 504
            default: nil
            }
        }

        /// `{"error":{"code":429,"message":"…","status":"RESOURCE_EXHAUSTED"}}` (§4.9).
        static func providerError(_ value: JSONValue, body: String) -> AIProviderError {
            var status: Int?
            if let code = value["code"]?.intValue, (400...599).contains(code) { status = code }
            if status == nil { status = googleStatus(value["status"]?.stringValue) }
            return AIProviderError.fromErrorValue(value, body: body, status: status)
        }

        /// §4.7: output = candidates + thoughts; reasoning = thoughts.
        static func usage(_ u: JSONValue) -> AIUsage {
            let candidates = u["candidatesTokenCount"]?.intValue
            let thoughts = u["thoughtsTokenCount"]?.intValue
            let output: Int? = candidates == nil && thoughts == nil ? nil : (candidates ?? 0) + (thoughts ?? 0)
            return AIUsage(
                inputTokens: u["promptTokenCount"]?.intValue,
                cachedInputTokens: u["cachedContentTokenCount"]?.intValue,
                outputTokens: output,
                reasoningTokens: thoughts
            )
        }
    }
}
