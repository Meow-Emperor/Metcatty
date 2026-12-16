// Stage 2 checks for the Gemini wire codec (docs/ai/spec-appendix-protocols.md §4).
import Foundation

import MetcattyCore

func aiWireGeminiChecks() throws {
    try geminiFullSequence()
    try geminiTextSignature()
    try geminiRequestBody()
    try geminiSentinelAndGemma()
    try geminiThinkingConfig()
    try geminiErrorsAndBlocking()
    try geminiFinishReasons()
    try geminiNonStreaming()
}

private struct GeminiCall {
    var id: String
    var name: String
    var args: String
    var replay: ProviderReplay?
}

private func geminiToolCalls(_ ev: [AIStreamEvent]) -> [GeminiCall] {
    ev.compactMap { e -> GeminiCall? in
        if case .toolCall(let id, let name, let args, let replay) = e {
            return GeminiCall(id: id, name: name, args: args, replay: replay)
        }
        return nil
    }
}

private func finishCount(_ ev: [AIStreamEvent]) -> Int {
    ev.filter { if case .finish = $0 { return true }; return false }.count
}

/// §4.7: reasoning → text → two parallel functionCalls (signature on the first) → finish + usage.
private func geminiFullSequence() throws {
    let sse = #"""
    data: {"candidates":[{"content":{"role":"model","parts":[{"text":"先查磁盘，","thought":true}]},"index":0}],"usageMetadata":{"promptTokenCount":1000,"totalTokenCount":1000},"modelVersion":"gemini-3-flash-preview","responseId":"r1"}

    data: {"candidates":[{"content":{"role":"model","parts":[{"text":"再查内存，可以并行","thought":true}]},"index":0}],"modelVersion":"gemini-3-flash-preview","responseId":"r1"}

    data: {"candidates":[{"content":{"role":"model","parts":[{"text":"我同时查看"}]},"index":0}],"modelVersion":"gemini-3-flash-preview","responseId":"r1"}

    data: {"candidates":[{"content":{"role":"model","parts":[{"text":"磁盘和内存。"}]},"index":0}],"modelVersion":"gemini-3-flash-preview","responseId":"r1"}

    data: {"candidates":[{"content":{"role":"model","parts":[{"functionCall":{"name":"terminal_execute","args":{"sessionId":"t1","command":"df -h"}},"thoughtSignature":"CiQB0e2Kb..."},{"functionCall":{"name":"terminal_execute","args":{"sessionId":"t1","command":"free -m"}}}]},"finishReason":"STOP","index":0}],"usageMetadata":{"promptTokenCount":1000,"cachedContentTokenCount":900,"candidatesTokenCount":48,"thoughtsTokenCount":40,"totalTokenCount":1088},"modelVersion":"gemini-3-flash-preview","responseId":"r1"}
    """#
    let ev = try parseSSE(sse, with: GeminiCodec())
    check(ev.first == .responseStarted(id: "r1", model: "gemini-3-flash-preview"))
    check(ev.filter { if case .responseStarted = $0 { return true }; return false }.count == 1)
    check(ev.contains(.reasoningDelta("先查磁盘，", segmentID: "r0")))
    check(ev.contains(.reasoningDelta("再查内存，可以并行", segmentID: "r0")))
    check(ev.contains(.reasoningSegmentEnd(segmentID: "r0", replay: nil)))
    check(ev.contains(.textDelta("我同时查看", segmentID: "t1")))
    check(ev.contains(.textSegmentEnd(segmentID: "t1", replay: nil)))
    // The text segment ends before the first tool call.
    let textEnd = ev.firstIndex(of: .textSegmentEnd(segmentID: "t1", replay: nil)) ?? -1
    let firstStart = ev.firstIndex { if case .toolCallStart = $0 { return true }; return false } ?? -1
    check(textEnd >= 0 && firstStart > textEnd)

    let calls = geminiToolCalls(ev)
    check(calls.count == 2)
    check(calls.allSatisfy { $0.id.hasPrefix("call_") } && calls.count == 2 && calls[0].id != calls[1].id)
    check(calls.map(\.name) == ["terminal_execute", "terminal_execute"])
    check(calls.first?.args == #"{"command":"df -h","sessionId":"t1"}"#)
    check(calls.last?.args == #"{"command":"free -m","sessionId":"t1"}"#)
    check(calls.first?.replay == .geminiThoughtSignature("CiQB0e2Kb..."))
    check(calls.count == 2 && calls[1].replay == nil)
    check(ev.contains(.toolCallStart(id: calls.first?.id ?? "", name: "terminal_execute")))
    let usage = AIUsage(inputTokens: 1000, cachedInputTokens: 900, outputTokens: 88, reasoningTokens: 40)
    check(ev.contains(.usage(usage)))
    check(ev.last == .finish(.toolCalls, raw: "STOP"))
    check(finishCount(ev) == 1)

    var acc = AIStreamAccumulator()
    acc.apply(ev)
    let message = acc.message(replaySource: "google|x|gemini-3-flash-preview")
    check(message.content == "我同时查看磁盘和内存。")
    check(message.reasoningText == "先查磁盘，再查内存，可以并行")
    check(message.textReplay == nil)
    check(message.toolCalls?.map(\.id) == calls.map(\.id))
    check(message.toolCalls?.map(\.function.arguments) == calls.map(\.args))
    check(message.toolCalls?.map(\.replay) == [.geminiThoughtSignature("CiQB0e2Kb..."), nil])
    check(acc.usage == usage)
    check(acc.finishReason == .toolCalls)
    check(acc.completion(replaySource: nil).finishReason == "tool_calls")
}

/// §4.3 / §4.7: a text part's thoughtSignature becomes the text segment's replay.
private func geminiTextSignature() throws {
    let sse = #"""
    data: {"candidates":[{"content":{"role":"model","parts":[{"text":"Hello"}]}}]}
    data: {"candidates":[{"content":{"role":"model","parts":[{"text":" world","thoughtSignature":"sig-a"}]}}]}
    data: {"candidates":[{"content":{"role":"model","parts":[{"text":"","thoughtSignature":"sig-text"}]},"finishReason":"STOP"}]}
    """#
    let ev = try parseSSE(sse, with: GeminiCodec())
    check(ev.contains(.textSegmentEnd(segmentID: "t0", replay: .geminiThoughtSignature("sig-text"))))
    check(ev.last == .finish(.stop, raw: "STOP"))
    var acc = AIStreamAccumulator()
    acc.apply(ev)
    check(acc.text == "Hello world")
    check(acc.textReplay == .geminiThoughtSignature("sig-text"))
    check(acc.message(replaySource: nil).textReplay == .geminiThoughtSignature("sig-text"))
}

/// §4.6 multi-turn request: system, roles, signatures, functionCall args, merged functionResponses.
private func geminiRequestBody() throws {
    var assistant = AIMessage(role: .assistant, content: "我同时查看磁盘和内存。", toolCalls: [
        AIToolCall(id: "Xk3vB9aQ2LmP7rTz",
                   function: .init(name: "terminal_execute", arguments: #"{"sessionId":"t1","command":"df -h"}"#),
                   replay: .geminiThoughtSignature("CiQB0e2Kb...")),
        AIToolCall(id: "Pq8sN1cV4WxY6uJh",
                   function: .init(name: "read_file", arguments: #"{"path":"/etc/hosts"}"#)),
    ])
    assistant.textReplay = .geminiThoughtSignature("sig-text")
    assistant.reasoningParts = [AIReasoningPart(text: "display only")]
    let messages = [
        AIMessage(role: .system, content: "<Catty system prompt>"),
        AIMessage(role: .user, content: "看看磁盘和内存"),
        assistant,
        AIMessage(role: .tool, content: #"{"ok":true}"#, toolCallId: "Xk3vB9aQ2LmP7rTz"),
        AIMessage(role: .tool, content: "127.0.0.1 localhost", toolCallId: "Pq8sN1cV4WxY6uJh"),
        AIMessage(role: .user, content: "继续"),
    ]
    let tool = AIToolSpec(name: "terminal_execute", description: "Run a command in a terminal session", parameters: .object([
        "$schema": .string("http://json-schema.org/draft-07/schema#"),
        "type": .string("object"),
        "properties": .object([
            "sessionId": .object(["type": .string("string")]),
            "command": .object(["type": .string("string")]),
            "timeout": .object(["type": .array([.string("integer"), .string("null")])]),
        ]),
        "required": .array([.string("sessionId"), .string("command")]),
        "additionalProperties": .bool(false),
    ]))
    let empty = AIToolSpec(name: "list_hosts", description: "List hosts",
                           parameters: .object(["type": .string("object"), "properties": .object([:])]))
    let options = AIRequestOptions(model: "gemini-3-flash-preview", tools: [tool, empty], stream: true,
                                   advanced: ProviderAdvancedParams(maxTokens: 8192, temperature: 0.4, topP: 0.8),
                                   reasoningEffort: "medium")
    let codec = GeminiCodec()
    let body = try bodyObject(codec.body(messages: messages, options: options))

    check(body["systemInstruction"] == .object(["parts": .array([.object(["text": .string("<Catty system prompt>")])])]))
    check(body["stream"] == nil && body["model"] == nil)
    let contents = body["contents"]?.arrayValue ?? []
    check(contents.map { $0["role"]?.stringValue ?? "" } == ["user", "model", "user", "user"])
    check(contents.first?["parts"] == .array([.object(["text": .string("看看磁盘和内存")])]))

    let modelParts = contents.count > 1 ? (contents[1]["parts"]?.arrayValue ?? []) : []
    check(modelParts.count == 3)  // reasoning is not replayed
    if modelParts.count == 3 {
        check(modelParts[0] == .object(["text": .string("我同时查看磁盘和内存。"), "thoughtSignature": .string("sig-text")]))
        check(modelParts[1]["functionCall"] == .object([
            "id": .string("Xk3vB9aQ2LmP7rTz"), "name": .string("terminal_execute"),
            "args": .object(["sessionId": .string("t1"), "command": .string("df -h")]),
        ]))
        check(modelParts[1]["thoughtSignature"] == .string("CiQB0e2Kb..."))
        check(modelParts[2]["functionCall"]?["args"] == .object(["path": .string("/etc/hosts")]))
        check(modelParts[2]["functionCall"]?["id"] == .string("Pq8sN1cV4WxY6uJh"))
        check(modelParts[2]["thoughtSignature"] == nil)
    }

    let responses = contents.count > 2 ? (contents[2]["parts"]?.arrayValue ?? []) : []
    check(responses.count == 2)
    check(responses.map { $0["functionResponse"]?["name"]?.stringValue ?? "" } == ["terminal_execute", "read_file"])
    check(responses.first?["functionResponse"] == .object([
        "id": .string("Xk3vB9aQ2LmP7rTz"), "name": .string("terminal_execute"),
        "response": .object(["name": .string("terminal_execute"), "content": .string(#"{"ok":true}"#)]),
    ]))
    check(responses.last?["functionResponse"]?["response"] == .object([
        "name": .string("read_file"), "content": .string("127.0.0.1 localhost"),
    ]))
    check(contents.last?["parts"] == .array([.object(["text": .string("继续")])]))

    let declarations = body["tools"]?.arrayValue?.first?["functionDeclarations"]?.arrayValue ?? []
    check(body["tools"]?.arrayValue?.count == 1 && declarations.count == 2)
    check(declarations.first?["name"] == .string("terminal_execute"))
    check(declarations.first?["description"] == .string("Run a command in a terminal session"))
    let params = declarations.first?["parameters"]
    check(params?["type"] == .string("object"))
    check(params?["additionalProperties"] == nil && params?["$schema"] == nil)
    check(params?["required"] == .array([.string("sessionId"), .string("command")]))
    check(params?["properties"]?["command"] == .object(["type": .string("string")]))
    check(params?["properties"]?["timeout"] == .object([
        "anyOf": .array([.object(["type": .string("integer")])]), "nullable": .bool(true),
    ]))
    check(declarations.last?["name"] == .string("list_hosts") && declarations.last?["parameters"] == nil)

    check(body["generationConfig"] == .object([
        "maxOutputTokens": .number(8192), "temperature": .number(0.4), "topP": .number(0.8),
        "thinkingConfig": .object(["thinkingLevel": .string("medium"), "includeThoughts": .bool(true)]),
    ]))

    // No tools / no sampling → no `tools`, no `generationConfig`.
    let plain = try bodyObject(codec.body(messages: [AIMessage(role: .user, content: "hi")],
                                          options: AIRequestOptions(model: "gemini-2.0-flash")))
    check(plain["tools"] == nil && plain["generationConfig"] == nil && plain["systemInstruction"] == nil)

    // URLs (§4.1).
    check(codec.url(baseURL: "https://generativelanguage.googleapis.com/v1beta/", options: options)?.absoluteString
        == "https://generativelanguage.googleapis.com/v1beta/models/gemini-3-flash-preview:streamGenerateContent?alt=sse")
    check(codec.url(baseURL: "https://generativelanguage.googleapis.com/v1beta",
                    options: AIRequestOptions(model: "models/gemini-2.5-flash", stream: false))?.absoluteString
        == "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent")
}

/// §4.5 sentinel (Gemini 3, first call only) and §4.6 Gemma system folding.
private func geminiSentinelAndGemma() throws {
    let assistant = AIMessage(role: .assistant, content: nil, toolCalls: [
        AIToolCall(id: "a", function: .init(name: "t", arguments: "")),
        AIToolCall(id: "b", function: .init(name: "t", arguments: "not json")),
    ])
    let messages = [
        AIMessage(role: .user, content: "go"), assistant,
        AIMessage(role: .tool, content: "1", toolCallId: "a"),
        AIMessage(role: .tool, content: "2", toolCallId: "b"),
    ]
    let codec = GeminiCodec()
    let g3 = try bodyObject(codec.body(messages: messages, options: AIRequestOptions(model: "gemini-3-pro-preview")))
    let g3Parts = g3["contents"]?.arrayValue?.dropFirst().first?["parts"]?.arrayValue ?? []
    check(g3Parts.count == 2)  // empty text dropped
    check(g3Parts.first?["thoughtSignature"] == .string(GeminiCodec.skipThoughtSignature))
    check(g3Parts.last?["thoughtSignature"] == nil)
    check(g3Parts.first?["functionCall"]?["args"] == .object([:]))
    check(g3Parts.last?["functionCall"]?["args"] == .object([:]))

    let g25 = try bodyObject(codec.body(messages: messages, options: AIRequestOptions(model: "gemini-2.5-flash")))
    let g25Parts = g25["contents"]?.arrayValue?.dropFirst().first?["parts"]?.arrayValue ?? []
    check(g25Parts.count == 2 && g25Parts.allSatisfy { $0["thoughtSignature"] == nil })

    let gemma = try bodyObject(codec.body(
        messages: [AIMessage(role: .system, content: "SYS"), AIMessage(role: .user, content: "hello")],
        options: AIRequestOptions(model: "gemma-3-27b-it")))
    check(gemma["systemInstruction"] == nil)
    check(gemma["contents"] == .array([.object([
        "role": .string("user"),
        "parts": .array([.object(["text": .string("SYS\n\n")]), .object(["text": .string("hello")])]),
    ])]))
}

/// §5.4–§5.5 reasoning effort → thinkingConfig.
private func geminiThinkingConfig() throws {
    func tc(_ model: String, _ effort: String?) -> JSONValue? { GeminiCodec.thinkingConfig(model: model, effort: effort) }
    func level(_ l: String, _ include: Bool = true) -> JSONValue {
        .object(["thinkingLevel": .string(l), "includeThoughts": .bool(include)])
    }
    func budget(_ b: Int, _ include: Bool = true) -> JSONValue {
        .object(["thinkingBudget": .number(Double(b)), "includeThoughts": .bool(include)])
    }
    check(tc("gemini-3-flash-preview", "high") == level("high"))
    check(tc("gemini-3-flash-preview", "xhigh") == level("high"))
    check(tc("gemini-3-flash-preview", "max") == level("high"))
    check(tc("gemini-3-flash-preview", "off") == level("minimal", false))
    check(tc("gemini-3-pro-preview", "medium") == level("high"))  // pro (not 3.1): low, high
    check(tc("gemini-3-pro-preview", "off") == nil)
    check(tc("gemini-3.1-pro-preview", "medium") == level("medium"))
    check(tc("gemini-2.5-flash", "off") == budget(0, false))
    check(tc("gemini-2.5-flash", "low") == budget(1024))
    check(tc("gemini-2.5-flash", "medium") == budget(8192))
    check(tc("gemini-2.5-pro", "max") == budget(16384))
    check(tc("gemini-2.5-pro", "off") == nil)
    check(tc("gemini-2.5-pro", "minimal") == budget(1024))
    check(tc("gemini-2.0-flash", "high") == nil)
    check(tc("gemini-3-flash-preview", nil) == nil && tc("gemini-3-flash-preview", "default") == nil)
}

/// §4.9: error objects (before / after output) and promptFeedback blocking.
private func geminiErrorsAndBlocking() throws {
    var parser = GeminiCodec().makeParser()
    do {
        _ = try parser.consume(#"{"error":{"code":429,"message":"Resource has been exhausted","status":"RESOURCE_EXHAUSTED"}}"#)
        check(false)
    } catch let e as AIProviderError {
        check(e.status == 429 && e.isRetryable && e.message == "Resource has been exhausted")
    }
    var byStatus = GeminiCodec().makeParser()
    do {
        _ = try byStatus.consume(#"{"error":{"message":"busy","status":"UNAVAILABLE"}}"#)
        check(false)
    } catch let e as AIProviderError {
        check(e.status == 503 && e.isRetryable)
    }

    var p2 = GeminiCodec().makeParser()
    let first = try p2.consume(#"{"candidates":[{"content":{"role":"model","parts":[{"text":"hi"}]}}]}"#)
    check(first == [.textDelta("hi", segmentID: "t0")])
    let errorFrame = #"{"error":{"code":500,"message":"boom","status":"INTERNAL"}}"#
    let after = try p2.consume(errorFrame)
    check(after == [.error(AIProviderError(status: 500, message: "boom", body: errorFrame))])
    let tail = p2.finish()
    check(tail == [.textSegmentEnd(segmentID: "t0", replay: nil), .finish(.other, raw: nil)])
    check(p2.finish().isEmpty)

    let blocked = try parseSSE(#"""
    data: {"promptFeedback":{"blockReason":"SAFETY","safetyRatings":[{"category":"HARM_CATEGORY_DANGEROUS_CONTENT","probability":"HIGH"}]},"usageMetadata":{"promptTokenCount":120,"totalTokenCount":120}}
    """#, with: GeminiCodec())
    check(blocked == [.usage(AIUsage(inputTokens: 120)), .finish(.contentFilter, raw: "SAFETY")])
}

/// §4.8 finishReason mapping.
private func geminiFinishReasons() throws {
    func finish(_ reason: String) throws -> AIStreamEvent? {
        try parseSSE("data: {\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\"x\"}]},\"finishReason\":\"\(reason)\"}]}",
                     with: GeminiCodec()).last
    }
    try check(finish("MAX_TOKENS") == .finish(.length, raw: "MAX_TOKENS"))
    try check(finish("SAFETY") == .finish(.contentFilter, raw: "SAFETY"))
    try check(finish("RECITATION") == .finish(.contentFilter, raw: "RECITATION"))
    try check(finish("MALFORMED_FUNCTION_CALL") == .finish(.error, raw: "MALFORMED_FUNCTION_CALL"))
    try check(finish("OTHER") == .finish(.other, raw: "OTHER"))
    try check(finish("STOP") == .finish(.stop, raw: "STOP"))
    // No candidates at all → ignored, finish stays "other".
    try check(parseSSE(#"data: {"candidates":[]}"#, with: GeminiCodec()) == [.finish(.other, raw: nil)])
}

/// §8.6.2: non-streaming `generateContent` body through the same parser.
private func geminiNonStreaming() throws {
    let ev = try GeminiCodec().decodeNonStreaming(Data(#"""
    {"candidates":[{"content":{"role":"model","parts":[
        {"text":"想一下","thought":true},
        {"text":"磁盘巡检"},
        {"functionCall":{"id":"fc-1","name":"read_terminal"},"thoughtSignature":"s1"}]},
      "finishReason":"STOP"}],
     "usageMetadata":{"promptTokenCount":10,"candidatesTokenCount":2,"thoughtsTokenCount":3},
     "modelVersion":"gemini-2.5-flash","responseId":"abc"}
    """#.utf8))
    check(ev.first == .responseStarted(id: "abc", model: "gemini-2.5-flash"))
    check(ev.contains(.reasoningDelta("想一下", segmentID: "r0")))
    check(ev.contains(.textDelta("磁盘巡检", segmentID: "t1")))
    check(ev.contains(.toolCall(id: "fc-1", name: "read_terminal", argumentsJSON: "{}", replay: .geminiThoughtSignature("s1"))))
    check(ev.contains(.usage(AIUsage(inputTokens: 10, outputTokens: 5, reasoningTokens: 3))))
    check(ev.last == .finish(.toolCalls, raw: "STOP") && finishCount(ev) == 1)
    var acc = AIStreamAccumulator()
    acc.apply(ev)
    check(acc.text == "磁盘巡检" && acc.toolCalls.map(\.id) == ["fc-1"])
}
