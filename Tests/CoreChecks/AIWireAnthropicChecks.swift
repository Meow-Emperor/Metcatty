// Stage 2 checks for the Anthropic Messages wire codec
// (docs/ai/spec-appendix-protocols.md §3, §5.5, §6.1, §7.2, §8.6.2).
import Foundation

import MetcattyCore

func aiWireAnthropicChecks() throws {
    try anthropicFullSequence()
    try anthropicRedactedThinking()
    try anthropicIncompleteStream()
    try anthropicMultiTurnBody()
    try anthropicReasoningParams()
    try anthropicErrors()
    try anthropicStopReasons()
    try anthropicNonStreaming()
    check(AnthropicCodec().url(baseURL: "https://api.anthropic.com/v1/", options: AIRequestOptions(model: "m"))?.absoluteString
        == "https://api.anthropic.com/v1/messages")
}

// MARK: - Streaming

/// §3.7: thinking (signed) → text → two parallel tool_use → message_delta + message_stop.
private func anthropicFullSequence() throws {
    let sse = #"""
    event: message_start
    data: {"type":"message_start","message":{"id":"msg_01","type":"message","role":"assistant","model":"claude-sonnet-4-5","content":[],"stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":100,"cache_creation_input_tokens":0,"cache_read_input_tokens":900,"output_tokens":1}}}

    event: ping
    data: {"type":"ping"}

    event: content_block_start
    data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}
    data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"先查磁盘，"}}
    data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"再查内存，可以并行"}}
    data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"EqQBCgIYAhIM..."}}
    data: {"type":"content_block_stop","index":0}
    data: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}
    data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"我同时查看"}}
    data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"磁盘和内存。"}}
    data: {"type":"content_block_stop","index":1}
    data: {"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"toolu_a","name":"terminal_execute","input":{}}}
    data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":""}}
    data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"sessionId\": \"t1\", "}}
    data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"\"command\": \"df -h\"}"}}
    data: {"type":"content_block_stop","index":2}
    data: {"type":"content_block_start","index":3,"content_block":{"type":"tool_use","id":"toolu_b","name":"terminal_execute","input":{}}}
    data: {"type":"content_block_delta","index":3,"delta":{"type":"input_json_delta","partial_json":"{\"sessionId\": \"t1\", \"command\": \"free -m\"}"}}
    data: {"type":"content_block_stop","index":3}

    event: message_delta
    data: {"type":"message_delta","delta":{"stop_reason":"tool_use","stop_sequence":null},"usage":{"output_tokens":152}}

    event: message_stop
    data: {"type":"message_stop"}
    """#
    let ev = try parseSSE(sse, with: AnthropicCodec())
    let argsA = #"{"sessionId": "t1", "command": "df -h"}"#
    let argsB = #"{"sessionId": "t1", "command": "free -m"}"#
    check(ev.first == .responseStarted(id: "msg_01", model: "claude-sonnet-4-5"))
    check(ev.contains(.reasoningDelta("先查磁盘，", segmentID: "0")))
    check(ev.contains(.reasoningSegmentEnd(segmentID: "0", replay: .anthropicSignature("EqQBCgIYAhIM..."))))
    check(ev.contains(.textDelta("我同时查看", segmentID: "1")))
    check(ev.contains(.textSegmentEnd(segmentID: "1", replay: nil)))
    check(ev.contains(.toolCallStart(id: "toolu_a", name: "terminal_execute")))
    check(ev.contains(.toolCallArgumentsDelta(id: "toolu_a", delta: #"{"sessionId": "t1", "#)))
    check(!ev.contains(.toolCallArgumentsDelta(id: "toolu_a", delta: "")))
    check(ev.contains(.toolCall(id: "toolu_a", name: "terminal_execute", argumentsJSON: argsA, replay: nil)))
    check(ev.contains(.toolCall(id: "toolu_b", name: "terminal_execute", argumentsJSON: argsB, replay: nil)))
    check(ev.contains(.usage(AIUsage(inputTokens: 1000, cachedInputTokens: 900, outputTokens: 1))))
    check(ev.last == .finish(.toolCalls, raw: "tool_use"))
    check(ev.filter { if case .finish = $0 { true } else { false } }.count == 1)
    // tool_use start precedes its completion; the call completes at content_block_stop (before message_delta).
    let startIndex = ev.firstIndex(of: .toolCallStart(id: "toolu_a", name: "terminal_execute")) ?? .max
    let callIndex = ev.firstIndex(of: .toolCall(id: "toolu_a", name: "terminal_execute", argumentsJSON: argsA, replay: nil)) ?? -1
    check(startIndex < callIndex)

    var acc = AIStreamAccumulator()
    acc.apply(ev)
    check(acc.usage == AIUsage(inputTokens: 1000, cachedInputTokens: 900, outputTokens: 152))
    let c = acc.completion(replaySource: "anthropic|x|claude-sonnet-4-5")
    check(c.message.reasoningParts == [AIReasoningPart(text: "先查磁盘，再查内存，可以并行", replay: .anthropicSignature("EqQBCgIYAhIM..."))])
    check(c.message.content == "我同时查看磁盘和内存。")
    check(c.message.toolCalls?.map(\.id) == ["toolu_a", "toolu_b"])
    check(c.message.toolCalls?.map(\.function.arguments) == [argsA, argsB])
    check(c.finishReason == "tool_calls")
    check(c.usage?.inputTokens == 1000 && c.usage?.cachedInputTokens == 900 && c.usage?.outputTokens == 152)
}

/// §3.3: redacted_thinking arrives whole (no delta) and is kept for replay.
private func anthropicRedactedThinking() throws {
    let sse = #"""
    data: {"type":"message_start","message":{"id":"msg_r","model":"claude-sonnet-4-5","content":[],"usage":{"input_tokens":5,"output_tokens":0}}}
    data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}
    data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"need shell "}}
    data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"EqQBCgIYAhIM..."}}
    data: {"type":"content_block_stop","index":0}
    data: {"type":"content_block_start","index":1,"content_block":{"type":"redacted_thinking","data":"EmwKAhgB..."}}
    data: {"type":"content_block_stop","index":1}
    data: {"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"toolu_01","name":"terminal_execute","input":{}}}
    data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"command\": \"pw"}}
    data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"d\"}"}}
    data: {"type":"content_block_stop","index":2}
    data: {"type":"message_delta","delta":{"stop_reason":"tool_use","stop_sequence":null},"usage":{"output_tokens":89}}
    data: {"type":"message_stop"}
    data: {"type":"ping"}
    """#
    let ev = try parseSSE(sse, with: AnthropicCodec())
    check(ev.contains(.reasoningSegmentEnd(segmentID: "1", replay: .anthropicRedacted("EmwKAhgB..."))))
    var acc = AIStreamAccumulator()
    acc.apply(ev)
    let m = acc.message(replaySource: nil)
    check(m.reasoningParts == [
        AIReasoningPart(text: "need shell ", replay: .anthropicSignature("EqQBCgIYAhIM...")),
        AIReasoningPart(text: "", replay: .anthropicRedacted("EmwKAhgB...")),
    ])
    check(m.toolCalls?.first?.function.arguments == #"{"command": "pwd"}"#)
    check(ev.last == .finish(.toolCalls, raw: "tool_use"))
    check(acc.usage == AIUsage(inputTokens: 5, cachedInputTokens: nil, outputTokens: 89))
}

/// §3.7 note 1 + §3.3 tolerance: no message_stop → `.finish(.other)` once, unfinished
/// tool calls dropped; deltas without content_block_start create the block implicitly;
/// a tool_use start with a full `input` and no deltas uses that input.
private func anthropicIncompleteStream() throws {
    let sse = #"""
    data: {"type":"message_start","message":{"id":"m","model":"deepseek-v4-flash","usage":{"input_tokens":3}}}
    data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"implicit"}}
    data: {"type":"content_block_stop","index":0}
    data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_full","name":"read_terminal","input":{"lines":5}}}
    data: {"type":"content_block_stop","index":1}
    data: {"type":"content_block_start","index":2,"content_block":{"type":"text","text":""}}
    data: {"type":"content_block_delta","index":2,"delta":{"type":"text_delta","text":"partial"}}
    data: {"type":"content_block_start","index":3,"content_block":{"type":"tool_use","id":"toolu_cut","name":"run_command","input":{}}}
    data: {"type":"content_block_delta","index":3,"delta":{"type":"input_json_delta","partial_json":"{\"comm"}}
    """#
    let ev = try parseSSE(sse, with: AnthropicCodec())
    check(ev.contains(.reasoningDelta("implicit", segmentID: "0")))
    check(ev.contains(.toolCall(id: "toolu_full", name: "read_terminal", argumentsJSON: #"{"lines":5}"#, replay: nil)))
    check(!ev.contains { if case .toolCall(let id, _, _, _) = $0 { id == "toolu_cut" } else { false } })
    check(ev.contains(.textSegmentEnd(segmentID: "2", replay: nil)))
    check(ev.last == .finish(.other, raw: nil))
    check(ev.filter { if case .finish = $0 { true } else { false } }.count == 1)
}

// MARK: - Request body

private func anthropicHistory() -> [AIMessage] {
    var assistant = AIMessage(role: .assistant, content: "我同时查看磁盘和内存。", toolCalls: [
        AIToolCall(id: "toolu_a", function: .init(name: "terminal_execute", arguments: #"{"sessionId":"t1","command":"df -h"}"#)),
        AIToolCall(id: "toolu_b", function: .init(name: "terminal_execute", arguments: "not json")),
    ])
    assistant.reasoningParts = [
        AIReasoningPart(text: "先查磁盘，再查内存", replay: .anthropicSignature("sig-1")),
        AIReasoningPart(text: "", replay: .anthropicRedacted("RED-1")),
        AIReasoningPart(text: "unsigned reasoning"),
    ]
    return [
        AIMessage(role: .system, content: "STATIC RULES\n\n## Current Scope\nhost=t1"),
        AIMessage(role: .user, content: "看看磁盘和内存"),
        assistant,
        AIMessage(role: .tool, content: #"{"ok":true,"output":"/dev/sda1 40G"}"#, toolCallId: "toolu_a"),
        AIMessage(role: .tool, content: #"{"error":"denied"}"#, toolCallId: "toolu_b"),
        AIMessage(role: .user, content: "继续"),
    ]
}

private func blockTypes(_ message: JSONValue?) -> [String] {
    (message?["content"]?.arrayValue ?? []).compactMap { $0["type"]?.stringValue }
}

/// §3.6 deterministic rules + §6.1 cache_control.
private func anthropicMultiTurnBody() throws {
    let codec = AnthropicCodec()
    let tool = AIToolSpec(name: "terminal_execute", description: "Run a command",
                          parameters: .object(["type": .string("object"), "properties": .object([:])]))
    let data = try codec.body(messages: anthropicHistory(), options: AIRequestOptions(
        model: "my-gateway-model", tools: [tool], stream: true,
        advanced: ProviderAdvancedParams(temperature: 1.5, topP: 0.9, frequencyPenalty: 0.3)))
    let body = try bodyObject(data)
    let raw = String(decoding: data, as: UTF8.self)

    check(body["system"] == .array([.object(["type": .string("text"), "text": .string("STATIC RULES\n\n## Current Scope\nhost=t1")])]))
    check(body["max_tokens"] == .number(4096))
    check(body["tool_choice"] == nil && body["thinking"] == nil && body["output_config"] == nil)
    check(body["stream"] == .bool(true))
    check(body["temperature"] == .number(1) && body["top_p"] == .number(0.9) && body["frequency_penalty"] == nil)
    check(body["tools"] == .array([.object([
        "name": .string("terminal_execute"), "description": .string("Run a command"),
        "input_schema": .object(["type": .string("object"), "properties": .object([:])]),
    ])]))
    check(!raw.contains("cache_control") && !raw.contains("is_error") && !raw.contains("unsigned reasoning"))

    let messages = body["messages"]?.arrayValue ?? []
    check(messages.compactMap { $0["role"]?.stringValue } == ["user", "assistant", "user"])
    check(messages.first?["content"] == .array([.object(["type": .string("text"), "text": .string("看看磁盘和内存")])]))
    let assistant = messages.count > 1 ? messages[1] : nil
    check(blockTypes(assistant) == ["thinking", "redacted_thinking", "text", "tool_use", "tool_use"])
    let blocks = assistant?["content"]?.arrayValue ?? []
    if blocks.count == 5 {
        check(blocks[0] == .object(["type": .string("thinking"), "thinking": .string("先查磁盘，再查内存"), "signature": .string("sig-1")]))
        check(blocks[1] == .object(["type": .string("redacted_thinking"), "data": .string("RED-1")]))
        check(blocks[2]["text"] == .string("我同时查看磁盘和内存。"))
        check(blocks[3] == .object(["type": .string("tool_use"), "id": .string("toolu_a"), "name": .string("terminal_execute"),
                                    "input": .object(["sessionId": .string("t1"), "command": .string("df -h")])]))
        check(blocks[4]["input"] == .object([:]))
    }
    let last = messages.last
    check(blockTypes(last) == ["tool_result", "tool_result", "text"])
    check(last?["content"]?.arrayValue?.first == .object([
        "type": .string("tool_result"), "tool_use_id": .string("toolu_a"), "content": .string(#"{"ok":true,"output":"/dev/sda1 40G"}"#),
    ]))
    check(last?["content"]?.arrayValue?[1]["tool_use_id"] == .string("toolu_b"))
    check(last?["content"]?.arrayValue?.last?["text"] == .string("继续"))

    // Official endpoint: system split + last two user/tool messages cached on their last block.
    let officialData = try codec.body(messages: anthropicHistory(), options: AIRequestOptions(
        model: "claude-sonnet-4-5", tools: [tool], stream: false,
        advanced: ProviderAdvancedParams(temperature: 0.5), reasoningEffort: "high", isOfficialAnthropic: true))
    let official = try bodyObject(officialData)
    let ephemeral = JSONValue.object(["type": .string("ephemeral")])
    check(official["system"] == .array([
        .object(["type": .string("text"), "text": .string("STATIC RULES"), "cache_control": ephemeral]),
        .object(["type": .string("text"), "text": .string("\n\n## Current Scope\nhost=t1")]),
    ]))
    let om = official["messages"]?.arrayValue ?? []
    check(om.count == 3)
    if om.count == 3 {
        check(om[0]["content"]?.arrayValue?.last?["cache_control"] == nil)
        check((om[1]["content"]?.arrayValue ?? []).allSatisfy { $0["cache_control"] == nil })
        let lastBlocks = om[2]["content"]?.arrayValue ?? []
        check(lastBlocks.map { $0["cache_control"] } == [nil, ephemeral, ephemeral])
    }
    check(String(decoding: officialData, as: UTF8.self).components(separatedBy: "cache_control").count - 1 == 3)
    check(official["thinking"] == .object(["type": .string("enabled"), "budget_tokens": .number(20000)]))
    check(official["max_tokens"] == .number(64000))
    check(official["temperature"] == nil && official["top_p"] == nil && official["stream"] == nil)

    // Without a cache marker the whole system prompt is cached; a single user message is the breakpoint.
    let simple = try bodyObject(codec.body(messages: [AIMessage(role: .system, content: "S"), AIMessage(role: .user, content: "hi")],
                                           options: AIRequestOptions(model: "claude-sonnet-4-5", isOfficialAnthropic: true)))
    check(simple["system"] == .array([.object(["type": .string("text"), "text": .string("S"), "cache_control": ephemeral])]))
    check(simple["messages"]?.arrayValue?.first?["content"]?.arrayValue?.first?["cache_control"] == ephemeral)
    check(simple["max_tokens"] == .number(64000))

    // Adjacent assistants merge; the trailing assistant text is trimmed.
    let prefill = try bodyObject(codec.body(messages: [
        AIMessage(role: .user, content: "q"), AIMessage(role: .assistant, content: "a"), AIMessage(role: .assistant, content: "prefill  \n"),
    ], options: AIRequestOptions(model: "claude-3-5-sonnet-20241022", advanced: ProviderAdvancedParams(maxTokens: 500, temperature: 0.2, topP: 0.7))))
    let pm = prefill["messages"]?.arrayValue ?? []
    check(pm.count == 2 && blockTypes(pm.last) == ["text", "text"])
    check(pm.last?["content"]?.arrayValue?.last?["text"] == .string("prefill"))
    check(prefill["max_tokens"] == .number(500))
    check(prefill["temperature"] == .number(0.2) && prefill["top_p"] == nil)  // Claude + both → drop top_p
}

/// §5.5 reasoning effort → thinking / output_config / max_tokens.
private func anthropicReasoningParams() throws {
    func body(_ model: String, _ effort: String?, maxTokens: Int? = nil) throws -> [String: JSONValue] {
        try bodyObject(AnthropicCodec().body(messages: [AIMessage(role: .user, content: "hi")], options: AIRequestOptions(
            model: model, advanced: ProviderAdvancedParams(maxTokens: maxTokens, temperature: 0.3), reasoningEffort: effort)))
    }
    let opus46 = try body("claude-opus-4-6", "xhigh")
    check(opus46["thinking"] == .object(["type": .string("adaptive")]))
    check(opus46["output_config"] == .object(["effort": .string("max")]))
    check(opus46["max_tokens"] == .number(128000) && opus46["temperature"] == nil)
    try check(body("claude-opus-4-7", "xhigh")["output_config"] == .object(["effort": .string("xhigh")]))
    try check(body("claude-sonnet-4-5", "max")["thinking"] == .object(["type": .string("enabled"), "budget_tokens": .number(20000)]))
    try check(body("claude-sonnet-4-5", "low", maxTokens: 1000)["max_tokens"] == .number(5000))
    // Unknown model limit 4096 + 20000 budget, not clamped.
    let sonnet37 = try body("claude-3-7-sonnet-latest", "high")
    check(sonnet37["max_tokens"] == .number(24096) && sonnet37["thinking"]?["budget_tokens"] == .number(10000 * 2))
    // off / non-Claude / pre-3.7 → no thinking, sampling kept.
    let off = try body("claude-sonnet-4-5", "off")
    check(off["thinking"] == nil && off["temperature"] == .number(0.3))
    try check(body("deepseek-v4-flash", "high")["thinking"] == nil)
    try check(body("claude-3-5-sonnet-20241022", "high")["thinking"] == nil)
    // Opus 4.7 drops sampling even without thinking.
    try check(body("claude-opus-4-7", nil)["temperature"] == nil)
}

// MARK: - Errors, stop reasons, non-streaming

/// §3.9: error before output throws (status from error.type); after output it is an event.
private func anthropicErrors() throws {
    var p1 = AnthropicCodec().makeParser()
    do {
        _ = try p1.consume(#"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#)
        check(false)
    } catch let e as AIProviderError {
        check(e.status == 503 && e.isRetryable && e.message == "Overloaded")
    }
    // message_start alone is not output: still thrown.
    var p2 = AnthropicCodec().makeParser()
    _ = try p2.consume(#"{"type":"message_start","message":{"id":"m","usage":{"input_tokens":1}}}"#)
    do {
        _ = try p2.consume(#"{"type":"error","error":{"type":"rate_limit_error","message":"slow"}}"#)
        check(false)
    } catch let e as AIProviderError {
        check(e.status == 429 && e.isRetryable)
    }
    var p3 = AnthropicCodec().makeParser()
    _ = try p3.consume(#"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#)
    _ = try p3.consume(#"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"hi"}}"#)
    let frame = #"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#
    let after = try p3.consume(frame)
    check(after == [.error(AIProviderError(status: 503, message: "Overloaded", body: frame))])
    let tail = p3.finish()
    check(tail == [.textSegmentEnd(segmentID: "0", replay: nil), .finish(.other, raw: nil)])
    check(p3.finish().isEmpty)

    // Non-streaming error body.
    do {
        _ = try AnthropicCodec().decodeNonStreaming(Data(#"{"type":"error","error":{"type":"invalid_request_error","message":"bad"}}"#.utf8))
        check(false)
    } catch let e as AIProviderError {
        check(e.status == 400 && !e.isRetryable && e.message == "bad")
    }

    // §7.2 signature error detection.
    check(AnthropicCodec.isInvalidThinkingSignatureError(AIProviderError(
        status: 400, message: "Invalid signature in thinking block. The block is bound to a different conversation.")))
    check(AnthropicCodec.isInvalidThinkingSignatureError(AIProviderError(status: nil, message: "messages.1: bound to a different conversation")))
    check(!AnthropicCodec.isInvalidThinkingSignatureError(AIProviderError(status: 500, message: "Invalid signature in thinking block")))
    check(!AnthropicCodec.isInvalidThinkingSignatureError(AIProviderError(status: 400, message: "invalid request")))
}

/// §3.8 stop_reason mapping.
private func anthropicStopReasons() throws {
    func finish(_ reason: String) throws -> AIStreamEvent? {
        try parseSSE("""
        data: {"type":"message_start","message":{"id":"m","model":"x","usage":{"input_tokens":1}}}
        data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}
        data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"OK"}}
        data: {"type":"content_block_stop","index":0}
        data: {"type":"message_delta","delta":{"stop_reason":"\(reason)","stop_sequence":null},"usage":{"output_tokens":1}}
        data: {"type":"message_stop"}
        """, with: AnthropicCodec()).last
    }
    try check(finish("end_turn") == .finish(.stop, raw: "end_turn"))
    try check(finish("max_tokens") == .finish(.length, raw: "max_tokens"))
    try check(finish("stop_sequence") == .finish(.stop, raw: "stop_sequence"))
    try check(finish("refusal") == .finish(.contentFilter, raw: "refusal"))
    try check(finish("model_context_window_exceeded") == .finish(.length, raw: "model_context_window_exceeded"))
    try check(finish("compaction") == .finish(.other, raw: "compaction"))
}

/// §8.6.2: a whole non-streaming message through the same parser.
private func anthropicNonStreaming() throws {
    let ev = try AnthropicCodec().decodeNonStreaming(Data(#"""
    {"id":"msg_9","type":"message","role":"assistant","model":"claude-sonnet-4-5",
     "content":[{"type":"thinking","thinking":"想想","signature":"sig-n"},{"type":"redacted_thinking","data":"RD"},
                {"type":"text","text":"磁盘巡检"},{"type":"tool_use","id":"toolu_n","name":"read_terminal","input":{"lines":5}}],
     "stop_reason":"tool_use","stop_sequence":null,
     "usage":{"input_tokens":10,"cache_read_input_tokens":5,"cache_creation_input_tokens":1,"output_tokens":3}}
    """#.utf8))
    check(ev.first == .responseStarted(id: "msg_9", model: "claude-sonnet-4-5"))
    check(ev.contains(.textDelta("磁盘巡检", segmentID: "2")))
    check(ev.contains(.toolCallStart(id: "toolu_n", name: "read_terminal")))
    check(ev.contains(.toolCall(id: "toolu_n", name: "read_terminal", argumentsJSON: #"{"lines":5}"#, replay: nil)))
    check(ev.contains(.usage(AIUsage(inputTokens: 16, cachedInputTokens: 5, outputTokens: 3))))
    check(ev.last == .finish(.toolCalls, raw: "tool_use"))
    check(ev.filter { if case .finish = $0 { true } else { false } }.count == 1)
    var acc = AIStreamAccumulator()
    acc.apply(ev)
    let m = acc.message(replaySource: nil)
    check(m.content == "磁盘巡检")
    check(m.reasoningParts == [AIReasoningPart(text: "想想", replay: .anthropicSignature("sig-n")),
                               AIReasoningPart(text: "", replay: .anthropicRedacted("RD"))])

    let plain = try AnthropicCodec().decodeNonStreaming(Data(#"""
    {"id":"msg_t","type":"message","role":"assistant","content":[{"type":"text","text":"标题"}],"stop_reason":"end_turn","usage":{"input_tokens":2,"output_tokens":1}}
    """#.utf8))
    check(plain.contains(.textDelta("标题", segmentID: "0")) && plain.last == .finish(.stop, raw: "end_turn"))
}
