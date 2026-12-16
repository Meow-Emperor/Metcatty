// Stage 2 checks for the OpenAI Responses wire codec (docs/ai/spec-appendix-protocols.md §2).
import Foundation

import MetcattyCore

func aiWireResponsesChecks() throws {
    try responsesFullSequence()
    try responsesRequestBody()
    try responsesErrors()
    try responsesFinishReasons()
    try responsesNonStreaming()
}

/// §2.8: reasoning → text → two parallel function calls → completed + usage.
private func responsesFullSequence() throws {
    let sse = #"""
    data: {"type":"response.created","sequence_number":0,"response":{"id":"resp_1","object":"response","created_at":1777600000,"model":"gpt-5.5","status":"in_progress","output":[]}}
    data: {"type":"response.in_progress","response":{"id":"resp_1","status":"in_progress"}}
    data: {"type":"response.output_item.added","output_index":0,"item":{"type":"reasoning","id":"rs_1","summary":[]}}
    data: {"type":"response.reasoning_summary_part.added","item_id":"rs_1","output_index":0,"summary_index":0,"part":{"type":"summary_text","text":""}}
    data: {"type":"response.reasoning_summary_text.delta","item_id":"rs_1","output_index":0,"summary_index":0,"delta":"先查磁盘，"}
    data: {"type":"response.reasoning_summary_text.delta","item_id":"rs_1","output_index":0,"summary_index":0,"delta":"再查内存，可以并行"}
    data: {"type":"response.reasoning_summary_text.done","item_id":"rs_1","output_index":0,"summary_index":0,"text":"先查磁盘，再查内存，可以并行"}
    data: {"type":"response.reasoning_summary_part.done","item_id":"rs_1","output_index":0,"summary_index":0,"part":{"type":"summary_text","text":"先查磁盘，再查内存，可以并行"}}
    data: {"type":"response.output_item.done","output_index":0,"item":{"type":"reasoning","id":"rs_1","summary":[{"type":"summary_text","text":"先查磁盘，再查内存，可以并行"}],"encrypted_content":"gAAAAAB..."}}
    data: {"type":"response.output_item.added","output_index":1,"item":{"type":"message","id":"msg_1","status":"in_progress","role":"assistant","content":[]}}
    data: {"type":"response.content_part.added","item_id":"msg_1","output_index":1,"content_index":0,"part":{"type":"output_text","text":"","annotations":[]}}
    data: {"type":"response.output_text.delta","item_id":"msg_1","output_index":1,"content_index":0,"delta":"我同时查看"}
    data: {"type":"response.output_text.delta","item_id":"msg_1","output_index":1,"content_index":0,"delta":"磁盘和内存。"}
    data: {"type":"response.output_text.done","item_id":"msg_1","output_index":1,"content_index":0,"text":"我同时查看磁盘和内存。"}
    data: {"type":"response.content_part.done","item_id":"msg_1","output_index":1,"content_index":0,"part":{"type":"output_text","text":"我同时查看磁盘和内存。","annotations":[]}}
    data: {"type":"response.output_item.done","output_index":1,"item":{"type":"message","id":"msg_1","status":"completed","role":"assistant","content":[{"type":"output_text","text":"我同时查看磁盘和内存。","annotations":[]}]}}
    data: {"type":"response.output_item.added","output_index":2,"item":{"type":"function_call","id":"fc_a","call_id":"call_a","name":"terminal_execute","arguments":"","status":"in_progress"}}
    data: {"type":"response.function_call_arguments.delta","item_id":"fc_a","output_index":2,"delta":"{\"sessionId\":\"t1\","}
    data: {"type":"response.function_call_arguments.delta","item_id":"fc_a","output_index":2,"delta":"\"command\":\"df -h\"}"}
    data: {"type":"response.function_call_arguments.done","item_id":"fc_a","output_index":2,"arguments":"{\"sessionId\":\"t1\",\"command\":\"df -h\"}"}
    data: {"type":"response.output_item.done","output_index":2,"item":{"type":"function_call","id":"fc_a","call_id":"call_a","name":"terminal_execute","arguments":"{\"sessionId\":\"t1\",\"command\":\"df -h\"}","status":"completed"}}
    data: {"type":"response.output_item.added","output_index":3,"item":{"type":"function_call","id":"fc_b","call_id":"call_b","name":"terminal_execute","arguments":"","status":"in_progress"}}
    data: {"type":"response.function_call_arguments.delta","item_id":"fc_b","output_index":3,"delta":"{\"sessionId\":\"t1\",\"command\":\"free -m\"}"}
    data: {"type":"response.function_call_arguments.done","item_id":"fc_b","output_index":3,"arguments":"{\"sessionId\":\"t1\",\"command\":\"free -m\"}"}
    data: {"type":"response.output_item.done","output_index":3,"item":{"type":"function_call","id":"fc_b","call_id":"call_b","name":"terminal_execute","arguments":"{\"sessionId\":\"t1\",\"command\":\"free -m\"}","status":"completed"}}
    data: {"type":"response.completed","sequence_number":27,"response":{"id":"resp_1","status":"completed","incomplete_details":null,"usage":{"input_tokens":1000,"input_tokens_details":{"cached_tokens":900},"output_tokens":88,"output_tokens_details":{"reasoning_tokens":40},"total_tokens":1088}}}
    """#
    let argsA = #"{"sessionId":"t1","command":"df -h"}"#
    let argsB = #"{"sessionId":"t1","command":"free -m"}"#
    let reasoningReplay = ProviderReplay.responsesReasoning(itemID: "rs_1", encryptedContent: "gAAAAAB...")
    let ev = try parseSSE(sse, with: ResponsesCodec())
    check(ev.first == .responseStarted(id: "resp_1", model: "gpt-5.5"))
    let expected: [AIStreamEvent] = [
        .responseStarted(id: "resp_1", model: "gpt-5.5"),
        .reasoningDelta("先查磁盘，", segmentID: "rs_1"),
        .reasoningDelta("再查内存，可以并行", segmentID: "rs_1"),
        .reasoningSegmentEnd(segmentID: "rs_1", replay: reasoningReplay),
        .textDelta("我同时查看", segmentID: "msg_1"),
        .textDelta("磁盘和内存。", segmentID: "msg_1"),
        .textSegmentEnd(segmentID: "msg_1", replay: .responsesMessage(itemID: "msg_1")),
        .toolCallStart(id: "call_a", name: "terminal_execute"),
        .toolCallArgumentsDelta(id: "call_a", delta: #"{"sessionId":"t1","#),
        .toolCallArgumentsDelta(id: "call_a", delta: #""command":"df -h"}"#),
        .toolCall(id: "call_a", name: "terminal_execute", argumentsJSON: argsA, replay: nil),
        .toolCallStart(id: "call_b", name: "terminal_execute"),
        .toolCallArgumentsDelta(id: "call_b", delta: argsB),
        .toolCall(id: "call_b", name: "terminal_execute", argumentsJSON: argsB, replay: nil),
        .usage(AIUsage(inputTokens: 1000, cachedInputTokens: 900, outputTokens: 88, reasoningTokens: 40)),
        .finish(.toolCalls, raw: "completed"),
    ]
    check(ev == expected)

    var acc = AIStreamAccumulator()
    acc.apply(ev)
    let c = acc.completion(replaySource: "s")
    check(c.message.content == "我同时查看磁盘和内存。")
    check(c.message.reasoningParts == [AIReasoningPart(text: "先查磁盘，再查内存，可以并行", replay: reasoningReplay)])
    check(c.message.textReplay == .responsesMessage(itemID: "msg_1"))
    check(c.message.toolCalls?.map(\.id) == ["call_a", "call_b"])
    check(c.message.toolCalls?.map(\.function.arguments) == [argsA, argsB])
    check(c.finishReason == "tool_calls")
    check(c.usage?.cachedInputTokens == 900 && c.usage?.reasoningTokens == 40)

    // The folded message replays as reasoning item → assistant text (msg_1) → two function_calls.
    let replayBody = try bodyObject(ResponsesCodec().body(
        messages: [AIMessage(role: .user, content: "看看磁盘和内存"), c.message],
        options: AIRequestOptions(model: "gpt-5.5")))
    let input = replayBody["input"]?.arrayValue ?? []
    check(input.count == 5)
    check(input.count == 5 && input[1]["id"] == .string("rs_1") && input[1]["encrypted_content"] == .string("gAAAAAB..."))
    check(input.count == 5 && input[2]["id"] == .string("msg_1") && input[3]["call_id"] == .string("call_a"))

    // Two summary parts of one item stay one segment; an empty encrypted content
    // on output_item.done does not overwrite the one from output_item.added.
    let multi = #"""
    data: {"type":"response.output_item.added","output_index":0,"item":{"type":"reasoning","id":"rs_9","summary":[],"encrypted_content":"enc-added"}}
    data: {"type":"response.reasoning_summary_text.delta","item_id":"rs_9","output_index":0,"summary_index":0,"delta":"A"}
    data: {"type":"response.reasoning_summary_text.delta","item_id":"rs_9","output_index":0,"summary_index":1,"delta":"B"}
    data: {"type":"response.reasoning_text.delta","item_id":"rs_9","output_index":0,"delta":"raw reasoning"}
    data: {"type":"response.output_item.done","output_index":0,"item":{"type":"reasoning","id":"rs_9","summary":[],"encrypted_content":""}}
    data: {"type":"response.output_item.added","output_index":1,"item":{"type":"reasoning","id":"rs_10","summary":[]}}
    data: {"type":"response.output_item.done","output_index":1,"item":{"type":"reasoning","id":"rs_10","summary":[],"encrypted_content":"enc-10"}}
    """#
    let mev = try parseSSE(multi, with: ResponsesCodec())
    check(mev.contains(.reasoningDelta("\n\nB", segmentID: "rs_9")))
    check(!mev.contains(.reasoningDelta("raw reasoning", segmentID: "rs_9")))
    check(mev.contains(.reasoningSegmentEnd(segmentID: "rs_9",
                                            replay: .responsesReasoning(itemID: "rs_9", encryptedContent: "enc-added"))))
    var macc = AIStreamAccumulator()
    macc.apply(mev)
    check(macc.reasoningParts == [
        AIReasoningPart(text: "A\n\nB", replay: .responsesReasoning(itemID: "rs_9", encryptedContent: "enc-added")),
        AIReasoningPart(text: "", replay: .responsesReasoning(itemID: "rs_10", encryptedContent: "enc-10")),
    ])
    check(mev.last == .finish(.other, raw: nil))  // no response.completed
}

/// §2.7 multi-turn request: input order, ids, store/include, tools, reasoning mapping.
private func responsesRequestBody() throws {
    let codec = ResponsesCodec()
    var assistant = AIMessage(role: .assistant, content: "我同时查看磁盘和内存。", toolCalls: [
        AIToolCall(id: "call_a", function: .init(name: "terminal_execute", arguments: #"{"sessionId":"t1","command":"df -h"}"#)),
        AIToolCall(id: "call_b", function: .init(name: "terminal_execute", arguments: "")),
    ])
    assistant.reasoningParts = [
        AIReasoningPart(text: "", replay: .responsesReasoning(itemID: "rs_1", encryptedContent: nil)),  // id-only start piece
        AIReasoningPart(text: "先查磁盘，再查内存，可以并行", replay: .responsesReasoning(itemID: "rs_1", encryptedContent: "gAAAAAB...")),
        AIReasoningPart(text: "old history", replay: .responsesReasoning(itemID: "rs_0", encryptedContent: nil)),  // not replayable
        AIReasoningPart(text: "plain text only"),
    ]
    assistant.textReplay = .responsesMessage(itemID: "msg_1")
    let messages = [
        AIMessage(role: .system, content: "SYS"),
        AIMessage(role: .user, content: "看看磁盘和内存"),
        assistant,
        AIMessage(role: .tool, content: #"{"ok":true,"output":"/dev/sda1"}"#, toolCallId: "call_a"),
        AIMessage(role: .tool, content: #"{"ok":true,"output":"Mem"}"#, toolCallId: "call_b"),
        AIMessage(role: .user, content: "继续"),
    ]
    let tool = AIToolSpec(name: "terminal_execute", description: "Run a command",
                          parameters: .object(["type": .string("object"), "properties": .object([:])]))
    let params = ProviderAdvancedParams(maxTokens: 8192, temperature: 0.3, topP: 0.9, frequencyPenalty: 0.2)

    let body = try bodyObject(codec.body(messages: messages, options: AIRequestOptions(
        model: "gpt-5.5", tools: [tool], stream: true, advanced: params, reasoningEffort: "high")))
    let input = body["input"]?.arrayValue ?? []
    check(input.count == 9)
    guard input.count == 9 else { return }
    check(input[0] == .object(["role": .string("developer"), "content": .string("SYS")]))
    check(input[1] == .object(["role": .string("user"),
                               "content": .array([.object(["type": .string("input_text"), "text": .string("看看磁盘和内存")])])]))
    check(input[2] == .object([
        "type": .string("reasoning"), "id": .string("rs_1"), "encrypted_content": .string("gAAAAAB..."),
        "summary": .array([.object(["type": .string("summary_text"), "text": .string("先查磁盘，再查内存，可以并行")])]),
    ]))
    check(input[3] == .object([
        "role": .string("assistant"), "id": .string("msg_1"),
        "content": .array([.object(["type": .string("output_text"), "text": .string("我同时查看磁盘和内存。")])]),
    ]))
    check(input[4] == .object([
        "type": .string("function_call"), "call_id": .string("call_a"), "name": .string("terminal_execute"),
        "arguments": .string(#"{"sessionId":"t1","command":"df -h"}"#),
    ]))
    check(input[5]["call_id"] == .string("call_b") && input[5]["arguments"] == .string("{}") && input[5]["id"] == nil)
    check(input[6] == .object(["type": .string("function_call_output"), "call_id": .string("call_a"),
                               "output": .string(#"{"ok":true,"output":"/dev/sda1"}"#)]))
    check(input[7]["type"] == .string("function_call_output") && input[7]["call_id"] == .string("call_b"))
    check(input[8]["role"] == .string("user"))
    check(body["model"] == .string("gpt-5.5"))
    check(body["store"] == .bool(false))
    check(body["include"] == .array([.string("reasoning.encrypted_content")]))
    check(body["stream"] == .bool(true))
    check(body["tool_choice"] == nil && body["instructions"] == nil && body["previous_response_id"] == nil)
    check(body["tools"] == .array([.object([
        "type": .string("function"), "name": .string("terminal_execute"), "description": .string("Run a command"),
        "parameters": .object(["type": .string("object"), "properties": .object([:])]),
    ])]))
    check(body["max_output_tokens"] == .number(8192) && body["max_tokens"] == nil)
    check(body["reasoning"] == .object(["effort": .string("high"), "summary": .string("detailed")]))
    check(body["temperature"] == nil && body["top_p"] == nil && body["frequency_penalty"] == nil)

    // Non-reasoning model (grok-4.7, no provider default): system role, sampling kept, no `reasoning`,
    // no tools / stream when not requested.
    let plain = try bodyObject(codec.body(messages: Array(messages.prefix(2)), options: AIRequestOptions(
        model: "grok-4.7", tools: [], stream: false, advanced: params, reasoningEffort: "high")))
    check(plain["input"]?.arrayValue?.first?["role"] == .string("system"))
    check(plain["reasoning"] == nil && plain["tools"] == nil && plain["stream"] == nil)
    check(plain["temperature"] == .number(0.3) && plain["top_p"] == .number(0.9) && plain["frequency_penalty"] == nil)
    check(plain["store"] == .bool(false) && plain["include"] == .array([.string("reasoning.encrypted_content")]))

    // Provider default effort = forceReasoning: developer role and `reasoning` even for grok-4.7.
    let forced = try bodyObject(codec.body(messages: Array(messages.prefix(2)), options: AIRequestOptions(
        model: "grok-4.7", advanced: ProviderAdvancedParams(reasoningEffort: "medium"), reasoningEffort: "medium")))
    check(forced["input"]?.arrayValue?.first?["role"] == .string("developer"))
    check(forced["reasoning"] == .object(["effort": .string("medium"), "summary": .string("detailed")]))

    // effort "none" on gpt-5.1+: no summary, sampling kept. "off" is spelled "none".
    let none = try bodyObject(codec.body(messages: Array(messages.prefix(2)), options: AIRequestOptions(
        model: "gpt-5.2", advanced: ProviderAdvancedParams(temperature: 0.5), reasoningEffort: "off")))
    check(none["reasoning"] == .object(["effort": .string("none")]))
    check(none["temperature"] == .number(0.5))
    let xhigh = try bodyObject(codec.body(messages: Array(messages.prefix(2)), options: AIRequestOptions(
        model: "gpt-5.5", reasoningEffort: "xhigh")))
    check(xhigh["reasoning"]?["effort"] == .string("xhigh"))

    // An assistant without replay data: no reasoning item, no message id.
    let bare = try bodyObject(codec.body(messages: [
        AIMessage(role: .user, content: "hi"),
        { var m = AIMessage(role: .assistant, content: "hello"); m.reasoningParts = [AIReasoningPart(text: "t")]; return m }(),
    ], options: AIRequestOptions(model: "gpt-5.5")))
    check(bare["input"]?.arrayValue?.count == 2)
    check(bare["input"]?.arrayValue?.last?["id"] == nil)
    check(codec.url(baseURL: "https://api.openai.com/v1/", options: AIRequestOptions(model: "m"))?.absoluteString
        == "https://api.openai.com/v1/responses")
}

/// §2.10: error frames before output throw (status from code/type), after output yield `.error` once.
private func responsesErrors() throws {
    var p1 = ResponsesCodec().makeParser()
    _ = try p1.consume(#"{"type":"response.created","response":{"id":"resp_1"}}"#)
    _ = try p1.consume(#"{"type":"response.output_item.added","output_index":0,"item":{"type":"message","id":"msg_1"}}"#)
    do {
        _ = try p1.consume(#"{"type":"error","sequence_number":3,"code":"rate_limit_exceeded","message":"Rate limit reached","param":null}"#)
        check(false)
    } catch let e as AIProviderError {
        check(e.status == 429 && e.isRetryable && e.message == "Rate limit reached")
    }

    var p2 = ResponsesCodec().makeParser()
    do {
        _ = try p2.consume(#"{"type":"error","sequence_number":2,"error":{"type":"insufficient_quota","code":"insufficient_quota","message":"You exceeded your current quota"}}"#)
        check(false)
    } catch let e as AIProviderError {
        check(e.status == 429 && e.message == "You exceeded your current quota")
    }

    var p3 = ResponsesCodec().makeParser()
    do {
        _ = try p3.consume(#"{"type":"response.failed","sequence_number":9,"response":{"id":"resp_1","status":"failed","error":{"code":"server_error","message":"The model failed to generate a response."},"incomplete_details":null,"usage":null}}"#)
        check(false)
    } catch let e as AIProviderError {
        check(e.status == 500 && e.isRetryable && e.message == "The model failed to generate a response.")
    }

    // Wrong endpoint: a Chat Completions chunk is a non-retryable error.
    var p4 = ResponsesCodec().makeParser()
    do {
        _ = try p4.consume(#"{"id":"chatcmpl-1","choices":[{"index":0,"delta":{"content":"hi"}}]}"#)
        check(false)
    } catch let e as AIProviderError {
        check(!e.isRetryable && e.message.contains("Chat Completions"))
    }

    // After output: `.error` events (once per stream), finish reason error.
    var p5 = ResponsesCodec().makeParser()
    _ = try p5.consume(#"{"type":"response.output_item.added","output_index":0,"item":{"type":"message","id":"msg_1"}}"#)
    try check(p5.consume(#"{"type":"response.output_text.delta","item_id":"msg_1","output_index":0,"delta":"hi"}"#)
        == [.textDelta("hi", segmentID: "msg_1")])
    let frame = #"{"type":"error","code":"server_error","message":"boom"}"#
    try check(p5.consume(frame) == [.error(AIProviderError(status: 500, message: "boom", body: frame))])
    try check(p5.consume(frame) == [])
    check(p5.finish() == [.finish(.error, raw: "error")])

    var p6 = ResponsesCodec().makeParser()
    _ = try p6.consume(#"{"type":"response.output_text.delta","item_id":"msg_2","output_index":0,"delta":"x"}"#)
    let failed = try p6.consume(#"{"type":"response.failed","response":{"status":"failed","error":{"code":"server_error","message":"late"},"incomplete_details":null,"usage":{"input_tokens":5,"output_tokens":1}}}"#)
    check(failed.count == 2 && failed.contains(.usage(AIUsage(inputTokens: 5, outputTokens: 1))))
    check(failed.contains { if case .error(let e) = $0 { return e.message == "late" } else { return false } })
    check(p6.finish() == [.finish(.error, raw: "error")])

    // Unknown events and non-JSON payloads are ignored.
    var p7 = ResponsesCodec().makeParser()
    try check(p7.consume(#"{"type":"response.web_search_call.searching","output_index":0}"#) == [])
    try check(p7.consume("not json") == [])
    try check(p7.consume("[DONE]") == [])
}

/// §2.9 finish reasons.
private func responsesFinishReasons() throws {
    func finish(_ sse: String) throws -> AIStreamEvent? { try parseSSE(sse, with: ResponsesCodec()).last }

    let truncated = try parseSSE(#"""
    data: {"type":"response.output_text.delta","item_id":"msg_1","output_index":0,"delta":"partial"}
    data: {"type":"response.incomplete","response":{"id":"resp_1","status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"usage":{"input_tokens":10,"output_tokens":4096}}}
    """#, with: ResponsesCodec())
    check(truncated.last == .finish(.length, raw: "max_output_tokens"))
    check(truncated.contains(.usage(AIUsage(inputTokens: 10, outputTokens: 4096))))

    try check(finish(#"""
    data: {"type":"response.incomplete","response":{"status":"incomplete","incomplete_details":{"reason":"content_filter"}}}
    """#) == .finish(.contentFilter, raw: "content_filter"))
    try check(finish(#"""
    data: {"type":"response.output_text.delta","item_id":"msg_1","output_index":0,"delta":"ok"}
    data: {"type":"response.completed","response":{"status":"completed","incomplete_details":null}}
    """#) == .finish(.stop, raw: "completed"))
    try check(finish(#"""
    data: {"type":"response.incomplete","response":{"status":"incomplete","incomplete_details":{"reason":"something_else"}}}
    """#) == .finish(.other, raw: "something_else"))
    // Usage without counts (gateway): treated as 0, finish still processed.
    let noCounts = try parseSSE(#"""
    data: {"type":"response.completed","response":{"status":"completed","usage":{}}}
    """#, with: ResponsesCodec())
    check(noCounts == [.usage(AIUsage(inputTokens: 0, outputTokens: 0)), .finish(.stop, raw: "completed")])

    var p = ResponsesCodec().makeParser()
    check(p.finish() == [.finish(.other, raw: nil)])
    check(p.finish() == [])
}

/// §8.6.2: a whole non-streaming body through the same parser.
private func responsesNonStreaming() throws {
    let ev = try ResponsesCodec().decodeNonStreaming(Data(#"""
    {"id":"resp_7","object":"response","model":"gpt-5.5","status":"completed","incomplete_details":null,
     "output":[
       {"type":"reasoning","id":"rs_7","summary":[{"type":"summary_text","text":"想一下"}],"encrypted_content":"enc-7"},
       {"type":"message","id":"msg_7","role":"assistant","content":[{"type":"output_text","text":"磁盘巡检","annotations":[]}]},
       {"type":"function_call","id":"fc_7","call_id":"call_7","name":"read_terminal","arguments":"{\"lines\":5}"}
     ],
     "usage":{"input_tokens":12,"input_tokens_details":{"cached_tokens":0},"output_tokens":3,"output_tokens_details":{"reasoning_tokens":1}}}
    """#.utf8))
    check(ev.first == .responseStarted(id: "resp_7", model: "gpt-5.5"))
    check(ev.contains(.reasoningDelta("想一下", segmentID: "rs_7")))
    check(ev.contains(.reasoningSegmentEnd(segmentID: "rs_7", replay: .responsesReasoning(itemID: "rs_7", encryptedContent: "enc-7"))))
    check(ev.contains(.textDelta("磁盘巡检", segmentID: "msg_7")))
    check(ev.contains(.textSegmentEnd(segmentID: "msg_7", replay: .responsesMessage(itemID: "msg_7"))))
    check(ev.contains(.toolCall(id: "call_7", name: "read_terminal", argumentsJSON: #"{"lines":5}"#, replay: nil)))
    check(ev.contains(.usage(AIUsage(inputTokens: 12, cachedInputTokens: 0, outputTokens: 3, reasoningTokens: 1))))
    check(ev.last == .finish(.toolCalls, raw: "completed"))
    var acc = AIStreamAccumulator()
    acc.apply(ev)
    let m = acc.message(replaySource: nil)
    check(m.content == "磁盘巡检" && m.textReplay == .responsesMessage(itemID: "msg_7"))
    check(m.reasoningParts == [AIReasoningPart(text: "想一下", replay: .responsesReasoning(itemID: "rs_7", encryptedContent: "enc-7"))])

    // HTTP 200 + {"error":…} body throws.
    do {
        _ = try ResponsesCodec().decodeNonStreaming(Data(#"{"error":{"message":"bad key","type":"authentication_error"}}"#.utf8))
        check(false)
    } catch let e as AIProviderError {
        check(e.status == 401 && e.message == "bad key")
    }
    // Incomplete non-streaming body.
    let cut = try ResponsesCodec().decodeNonStreaming(Data(#"""
    {"id":"resp_8","status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[]}
    """#.utf8))
    check(cut.last == .finish(.length, raw: "max_output_tokens"))
}
