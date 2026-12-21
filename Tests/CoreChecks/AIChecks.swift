// AI (Catty Agent) checks. Samples rebuilt from docs/ai/diagnosis.md §2 / §4
// (the original /tmp/metcatty-ai-diag scripts no longer exist).
import Foundation

import MetcattyCore

private func decodeMessage(_ json: String) throws -> AIMessage {
    try JSONDecoder().decode(AIMessage.self, from: Data(json.utf8))
}

private func jsonObject(_ data: Data) throws -> [String: Any] {
    (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
}

// D-01: one assistant message per sample, as found at choices[0].message.

/// A1: the standard OpenAI shape still decodes.
func aiDecodeStandardToolCall() throws {
    let m = try decodeMessage("""
    {"role":"assistant","content":null,"tool_calls":[{"id":"call_1","type":"function",
      "function":{"name":"run_command","arguments":"{\\"command\\":\\"df -h\\"}"}}]}
    """)
    check(m.role == .assistant)
    check(m.toolCalls?.first?.id == "call_1")
    check(m.toolCalls?.first?.function.arguments == "{\"command\":\"df -h\"}")
}

/// B1: tool call without `type`.
func aiDecodeToolCallMissingType() throws {
    let m = try decodeMessage("""
    {"role":"assistant","tool_calls":[{"id":"call_1","function":{"name":"run_command","arguments":"{}"}}]}
    """)
    check(m.toolCalls?.first?.type == "function")
    check(m.toolCalls?.first?.function.name == "run_command")
}

/// B2: tool call without `id` (or with an empty one) gets a generated id.
func aiDecodeToolCallMissingId() throws {
    let m = try decodeMessage("""
    {"role":"assistant","tool_calls":[
      {"type":"function","function":{"name":"read_terminal","arguments":"{}"}},
      {"id":"","type":"function","function":{"name":"read_terminal","arguments":"{}"}}]}
    """)
    let ids = m.toolCalls?.map(\.id) ?? []
    check(ids.count == 2)
    check(ids.allSatisfy { $0.hasPrefix("call_") && $0.count > 5 })
    check(Set(ids).count == 2)
}

/// B3: `arguments` sent as a JSON object instead of a string.
func aiDecodeToolCallObjectArguments() throws {
    let m = try decodeMessage("""
    {"role":"assistant","tool_calls":[{"id":"c","type":"function",
      "function":{"name":"run_command","arguments":{"command":"uptime"}}}]}
    """)
    let args = m.toolCalls?.first?.function.arguments ?? ""
    let parsed = try jsonObject(Data(args.utf8))
    check(parsed["command"] as? String == "uptime")
}

/// B4: `arguments` missing entirely.
func aiDecodeToolCallMissingArguments() throws {
    let m = try decodeMessage("""
    {"role":"assistant","tool_calls":[{"id":"c","type":"function","function":{"name":"read_terminal"}}]}
    """)
    check(m.toolCalls?.first?.function.arguments == "{}")
}

/// D1: `content` as an array of text parts.
func aiDecodeContentArray() throws {
    let m = try decodeMessage("""
    {"role":"assistant","content":[{"type":"text","text":"Hello, "},{"type":"output_text","text":"world"},{"type":"image"}]}
    """)
    check(m.content == "Hello, world")
}

/// D2/D3: `content` missing or null.
func aiDecodeContentMissingOrNull() throws {
    try check(decodeMessage(#"{"role":"assistant"}"#).content == nil)
    try check(decodeMessage(#"{"role":"assistant","content":null}"#).content == nil)
}

/// E1: `role` missing defaults to assistant.
func aiDecodeRoleMissing() throws {
    let m = try decodeMessage(#"{"content":"hi"}"#)
    check(m.role == .assistant)
    check(m.content == "hi")
}

/// C1 (D-02): DeepSeek thinking mode — `reasoning_content` must survive the
/// round trip on an assistant message that carries tool calls.
func aiReasoningContentRoundTrip() throws {
    let m = try decodeMessage("""
    {"role":"assistant","content":"","reasoning_content":"Need disk usage first.",
     "tool_calls":[{"id":"call_A","type":"function","function":{"name":"run_command","arguments":"{}"}}]}
    """)
    let encoded = try jsonObject(try JSONEncoder().encode(m))
    check(encoded["reasoning_content"] as? String == "Need disk usage first.")
}

/// D-10: an assistant message without tool calls must never encode `content: null`.
func aiAssistantWithoutToolCallsNeverEncodesNull() throws {
    let m = AIMessage(role: .assistant, content: nil)
    let encoded = try jsonObject(try JSONEncoder().encode(m))
    check(encoded["content"] as? String == "")
    // With tool calls and no text, `content` is an explicit null.
    let withCalls = AIMessage(role: .assistant, content: "", toolCalls: [
        AIToolCall(id: "c", function: .init(name: "read_terminal", arguments: "")),
    ])
    let wire = withCalls.wireObject(includeContinuation: false)
    check(wire["content"] == .null)
    check(wire["tool_calls"]?.jsonString.contains("\"arguments\":\"{}\"") == true)
}

// MARK: - Response level (D-01, D-21)

private func completion(_ json: String) throws -> AICompletion {
    try AIClient.decodeCompletion(Data(json.utf8))
}

private func completionError(_ json: String) -> AIClientError? {
    do { _ = try completion(json); return nil } catch { return error as? AIClientError }
}

func aiResponseStandardAndFinishReason() throws {
    let c = try completion("""
    {"id":"x","choices":[{"index":0,"message":{"role":"assistant","content":null,"tool_calls":[
      {"id":"call_1","type":"function","function":{"name":"run_command","arguments":"{}"}}]},
      "finish_reason":"tool_calls"}],"usage":{"prompt_tokens":"12"}}
    """)
    check(c.finishReason == "tool_calls")
    check(c.message.toolCalls?.count == 1)
    let empty = try completion(#"{"choices":[{"message":{"content":null},"finish_reason":"length"}]}"#)
    check(empty.message.role == .assistant)
    check(empty.message.content == nil)
    check(empty.finishReason == "length")
    // A malformed first choice is skipped, not fatal.
    let lossy = try completion(#"{"choices":["junk",{"message":{"content":"ok"}}]}"#)
    check(lossy.message.content == "ok")
}

/// E2: HTTP 200 + error object → readable provider error.
func aiResponseErrorBody() {
    check(completionError(#"{"error":{"message":"You exceeded your current quota.","type":"insufficient_quota"}}"#)
        == .provider("You exceeded your current quota."))
    check(completionError(#"{"error":"model not found"}"#) == .provider("model not found"))
    check(completionError(#"{"detail":"Not authenticated"}"#) == .provider("Not authenticated"))
    check(completionError(#"{"choices":[]}"#) == .emptyResponse)
    // An HTTP error body is summarized by its message.
    let http = AIClientError.http(401, #"{"error":{"message":"Invalid API key"}}"#).errorDescription ?? ""
    check(http.contains("401") && http.contains("Invalid API key"))
}

/// Undecodable bodies report the path and the start of the body.
func aiResponseUndecodable() {
    guard case .decoding(let path, _, let snippet)? =
        completionError("<html><body><h1>502 Bad Gateway</h1></body></html>") else { return check(false) }
    check(path == "<root>")
    check(snippet.contains("502 Bad Gateway"))
    let text = AIClientError.decoding(path: "<root>", detail: "x", snippet: "<html>").errorDescription ?? ""
    check(text.contains("<html>"))
}

func aiCancellationIsNotAnError() {
    check(AIClient.isCancellation(CancellationError()))
    check(AIClient.isCancellation(URLError(.cancelled)))
    check(AIClient.isCancellation(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)))
    check(!AIClient.isCancellation(URLError(.timedOut)))
}

// MARK: - Wire rules (D-02)

/// Reasoning and pass-through fields are replayed on assistant messages that
/// carry tool calls or follow a tool message (Netcatty
/// providersBridgeFetch.test.ts: messages[1] / messages[3]).
func aiReasoningReplayRule() throws {
    let call = { (id: String) in [AIToolCall(id: id, function: .init(name: "run_command", arguments: "{}"))] }
    let first = try decodeMessage("""
    {"role":"assistant","content":"","reasoning_content":"first tool reasoning","reasoning_details":[{"type":"x"}],
     "refusal":null,"annotations":[],"tool_calls":[{"id":"a","type":"function","function":{"name":"run_command","arguments":"{}"}}]}
    """)
    check(first.extraFields?.keys.sorted() == ["reasoning_details"])
    let history: [AIMessage] = [
        AIMessage(role: .user, content: "check"),
        first,
        AIMessage(role: .tool, content: "ok", toolCallId: "a"),
        AIMessage(role: .assistant, content: nil, toolCalls: call("b"), reasoningContent: "second tool reasoning"),
        AIMessage(role: .tool, content: "ok", toolCallId: "b"),
        AIMessage(role: .assistant, content: "done", reasoningContent: "after tool"),
        AIMessage(role: .user, content: "thanks"),
        AIMessage(role: .assistant, content: "bye", reasoningContent: "plain chat"),
    ]
    let wire = AIClient.wireMessages(history).map { $0.objectValue ?? [:] }
    check(wire[1]["reasoning_content"] == .string("first tool reasoning"))
    check(wire[1]["reasoning_details"] != nil)
    check(wire[1]["refusal"] == nil && wire[1]["annotations"] == nil)
    check(wire[3]["reasoning_content"] == .string("second tool reasoning"))
    check(wire[5]["reasoning_content"] == .string("after tool"))
    check(wire[7]["reasoning_content"] == nil)
    check(wire[0]["reasoning_content"] == nil)

    let body = try jsonObject(try AIClient(config: AIConfig(baseURL: "", model: "m", apiKey: "")).requestBody(messages: history))
    check((body["tools"] as? [Any])?.count == CattyTools.all.count)
    check(body["model"] as? String == "m")
}

// MARK: - History repair (D-03)

func aiHistoryRepair() {
    let calls = [
        AIToolCall(id: "A", function: .init(name: "run_command", arguments: "{}")),
        AIToolCall(id: "B", function: .init(name: "run_command", arguments: "{}")),
    ]
    let broken: [AIMessage] = [
        AIMessage(role: .tool, content: "orphan", toolCallId: "Z"),
        AIMessage(role: .user, content: "hi"),
        AIMessage(role: .assistant, content: nil, toolCalls: calls),
        AIMessage(role: .tool, content: "b result", toolCallId: "B"),
        AIMessage(role: .tool, content: "dup", toolCallId: "B"),
        AIMessage(role: .user, content: "next"),
    ]
    check(AIToolHistory.problem(in: broken) != nil)
    check(AIToolHistory.openToolCallIds(in: broken) == ["A"])
    let fixed = AIToolHistory.repair(broken)
    check(AIToolHistory.problem(in: fixed) == nil)
    check(fixed.map(\.role) == [.user, .assistant, .tool, .tool, .user])
    check(fixed[2].toolCallId == "A" && fixed[2].content == AIToolHistory.interruptedResult)
    check(fixed[3].toolCallId == "B" && fixed[3].content == "b result")
    check(AIToolHistory.repair(fixed) == fixed)
}

// MARK: - stop / reset races (D-03, diagnosis stop_race scenarios)

@MainActor
private final class RaceHarness {
    var replies: [AICompletion] = []
    var requests: [[AIMessage]] = []
    var events: [AIAgentEngine.Event] = []
    var cards: [(id: UUID, callId: String)] = []
    var cardsCreated = 0
    let broker = ApprovalBroker<Bool>()
    var executeForever = false
    let engine: AIAgentEngine

    init() {
        engine = AIAgentEngine(complete: { _, _ in throw CancellationError() }, runTool: { _, _ in "" })
        engine.systemPrompt = { "SYSTEM" }
        engine.complete = { [unowned self] messages, _ in
            requests.append(messages)
            // Mimics OpenAI-compatible servers: a broken tool history is a 400.
            if let problem = AIToolHistory.problem(in: messages) { throw AIClientError.http(400, problem) }
            if replies.isEmpty { return AICompletion(message: AIMessage(role: .assistant, content: "done"), finishReason: "stop") }
            return replies.removeFirst()
        }
        engine.runTool = { [unowned self] call, turn in
            let id = UUID()
            cards.append((id, call.id))
            cardsCreated += 1
            let approved = await broker.wait(for: id, cancelled: false)
            cards.removeAll { $0.id == id }
            guard engine.isCurrent(turn) else { return "stale" }
            guard approved else { return "rejected" }
            engine.noteToolExecuting(call.id, turn: turn)
            if executeForever { try? await Task.sleep(for: .seconds(30)) }
            return "ran \(call.id)"
        }
        engine.onEvent = { [unowned self] in events.append($0) }
    }

    static func toolReply(_ ids: String...) -> AICompletion {
        AICompletion(message: AIMessage(role: .assistant, content: nil, toolCalls: ids.map {
            AIToolCall(id: $0, function: .init(name: "run_command", arguments: #"{"command":"du -sh /var"}"#))
        }), finishReason: "tool_calls")
    }

    var failures: [String] {
        events.compactMap { if case .failed(let m) = $0 { return m } else { return nil } }
    }

    func until(_ condition: () -> Bool) async {
        for _ in 0..<2_000 where !condition() { await Task.yield() }
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }
}

/// Scenario 1: stop at the first of two approval cards.
@MainActor
func aiStopRaceMultipleToolCalls() async {
    let h = RaceHarness()
    h.replies = [RaceHarness.toolReply("call_A", "call_B")]
    check(h.engine.send("check disk"))
    await h.until { !h.cards.isEmpty }
    check(h.cards.map(\.callId) == ["call_A"])
    await h.engine.stop()?.value
    check(!h.engine.isRunning)
    check(h.cards.isEmpty && !h.broker.hasPending)
    check(h.cardsCreated == 1)  // no second card after stop
    check(AIToolHistory.problem(in: h.engine.history) == nil)
    check(h.engine.history.filter { $0.role == .tool }.map(\.content)
        == [AIToolHistory.cancelledBeforeApproval, AIToolHistory.cancelledBeforeApproval])
    // The next message goes through (no 400).
    check(h.engine.send("again"))
    await h.until { !h.engine.isRunning }
    check(h.failures.isEmpty)
    check(h.events.last == .assistant("done"))
    check(h.requests.last?.first?.role == .system)
}

/// Scenario 2: "New conversation" while a card waits.
@MainActor
func aiStopRaceResetWhileWaiting() async {
    let h = RaceHarness()
    h.replies = [RaceHarness.toolReply("call_A")]
    h.engine.send("first")
    await h.until { !h.cards.isEmpty }
    await h.engine.reset()?.value
    check(h.engine.history.isEmpty)
    check(h.cards.isEmpty && !h.broker.hasPending)
    h.engine.send("hello")
    await h.until { !h.engine.isRunning }
    check(h.requests.last?.map(\.role) == [.system, .user])
    check(h.requests.last?.last?.content == "hello")
    check(h.failures.isEmpty)
}

/// Scenario 3: stop, then send immediately — the old loop must not clear the
/// new turn's running state or write into its history.
@MainActor
func aiStopRaceSendRightAfterStop() async {
    let h = RaceHarness()
    h.replies = [RaceHarness.toolReply("call_A"), RaceHarness.toolReply("call_C")]
    h.engine.send("first")
    await h.until { !h.cards.isEmpty }
    let old = h.engine.stop()
    check(h.engine.send("second"))
    await old?.value
    await h.until { h.cards.contains { $0.callId == "call_C" } }
    check(h.engine.isRunning)
    check(h.cards.map(\.callId) == ["call_C"])
    check(!h.engine.history.contains { $0.content == "stale" })
    h.broker.resolve(h.cards[0].id, true)
    await h.until { !h.engine.isRunning }
    check(h.failures.isEmpty)
    check(AIToolHistory.problem(in: h.engine.history) == nil)
    check(h.engine.history.contains { $0.role == .tool && $0.content == "ran call_C" })
}

/// Stopping a running command records "cancelled while running"; stopping a
/// request in flight shows no error (D-11).
@MainActor
func aiStopWhileRunningAndWhileRequesting() async {
    let h = RaceHarness()
    h.executeForever = true
    h.replies = [RaceHarness.toolReply("call_A")]
    h.engine.send("run")
    await h.until { !h.cards.isEmpty }
    h.broker.resolve(h.cards[0].id, true)
    await h.until { h.cards.isEmpty }
    await h.engine.stop()?.value
    check(h.engine.history.last?.content == AIToolHistory.cancelledWhileRunning)

    let slow = RaceHarness()
    slow.engine.complete = { _, _ in
        try await Task.sleep(for: .seconds(30))
        throw URLError(.cancelled)
    }
    slow.engine.send("slow")
    await slow.until { slow.engine.isRunning }
    try? await Task.sleep(for: .milliseconds(20))
    await slow.engine.stop()?.value
    check(slow.events.isEmpty)
    check(slow.engine.history.map(\.role) == [.user])

    // Empty replies never enter the history.
    let empty = RaceHarness()
    empty.replies = [AICompletion(message: AIMessage(role: .assistant, content: nil), finishReason: "length")]
    empty.engine.send("x")
    await empty.until { !empty.engine.isRunning }
    check(empty.events == [.emptyReply(finishReason: "length")])
    check(empty.engine.history.map(\.role) == [.user])
}

@MainActor
func runAsync(_ name: String, _ body: @MainActor () async throws -> Void) async {
    currentTest = name
    let before = failures
    do { try await body() } catch {
        failures += 1
        print("  ✘ \(name) threw \(error)")
    }
    print(failures == before ? "✔ \(name)" : "✘ \(name)")
}

@MainActor
func runAIAsyncChecks() async {
    await runAsync("aiStopRaceMultipleToolCalls", aiStopRaceMultipleToolCalls)
    await runAsync("aiStopRaceResetWhileWaiting", aiStopRaceResetWhileWaiting)
    await runAsync("aiStopRaceSendRightAfterStop", aiStopRaceSendRightAfterStop)
    await runAsync("aiStopWhileRunningAndWhileRequesting", aiStopWhileRunningAndWhileRequesting)
}

// MARK: - End to end against scripts/ai-fake-endpoint.py

/// `swift run core-checks --e2e http://127.0.0.1:<port>` (see scripts/ai-e2e.sh).
@MainActor
func runAIEndToEnd(base: String) async {
    @MainActor
    func turn(_ scenario: String, stopAfter: Duration? = nil) async -> (AIAgentEngine, [AIAgentEngine.Event], Int) {
        var events: [AIAgentEngine.Event] = []
        var tools = 0
        let client = AIClient(config: AIConfig(baseURL: "\(base)/\(scenario)/v1", model: "fake", apiKey: "sk-test"))
        let engine = AIAgentEngine(
            complete: { try await client.complete(messages: $0, onEvent: $1) },
            runTool: { call, _ in tools += 1; return "exit code: 0\nran \(call.function.arguments)" }
        )
        engine.systemPrompt = { "You are a test." }
        engine.onEvent = { events.append($0) }
        engine.send("How is the disk?")
        if let stopAfter {
            try? await Task.sleep(for: stopAfter)
            await engine.stop()?.value
        }
        for _ in 0..<1_000 where engine.isRunning { try? await Task.sleep(for: .milliseconds(10)) }
        return (engine, events, tools)
    }

    await runAsync("e2e ok") {
        let (_, events, tools) = await turn("ok")
        check(tools == 1 && events == [.assistant("All good.")])
    }
    await runAsync("e2e lenient (missing type/id/role, object arguments, content array)") {
        let (engine, events, tools) = await turn("lenient")
        check(tools == 1 && events == [.assistant("All good.")])
        check(engine.history[1].toolCalls?.first?.function.arguments.contains("uptime") == true)
    }
    await runAsync("e2e deepseek thinking + two tool rounds") {
        let (engine, events, tools) = await turn("deepseek")
        check(tools == 2)
        check(events == [.assistant("Disk is fine.")])
        check(engine.history.filter { $0.reasoningContent != nil }.count == 3)
    }
    await runAsync("e2e two tool calls in one reply") {
        let (_, events, tools) = await turn("twocalls")
        check(tools == 2 && events == [.assistant("Both done.")])
    }
    await runAsync("e2e HTTP 200 + error") {
        let (_, events, _) = await turn("error200")
        guard case .failed(let m)? = events.first else { return check(false) }
        check(m.contains("You exceeded your current quota."))
    }
    await runAsync("e2e HTML body") {
        let (_, events, _) = await turn("html")
        guard case .failed(let m)? = events.first else { return check(false) }
        check(m.contains("502 Bad Gateway"))
    }
    await runAsync("e2e empty reply") {
        let (engine, events, _) = await turn("empty")
        check(events == [.emptyReply(finishReason: "length")])
        check(engine.history.count == 1)
    }
    await runAsync("e2e stop during request (no error shown)") {
        let start = Date()
        let (_, events, _) = await turn("slow", stopAfter: .milliseconds(300))
        check(events.isEmpty)
        check(Date().timeIntervalSince(start) < 2)
    }
    await runAsync("e2e model without tool support falls back to plain chat") {
        let (_, events, _) = await turn("notools")
        check(events == [.assistant("Plain answer without tools.")])
    }
    await runAsync("e2e server ignores stream:true (plain JSON fallback)") {
        let (_, events, tools) = await turn("nostream")
        check(tools == 1 && events == [.assistant("All good.")])
    }
    await runAsync("e2e error frame after output keeps the partial text") {
        let (engine, events, _) = await turn("midstream")
        check(events.first == .assistant("Partial answer"))
        guard case .failed(let m)? = events.last else { return check(false) }
        check(m.contains("upstream connection reset"))
        check(engine.history.last?.content == "Partial answer")
    }
    await runAsync("e2e HTTP 429 is retried before output") {
        let (_, events, tools) = await turn("ratelimit")
        check(tools == 1 && events == [.assistant("All good.")])
    }
    await runAsync("e2e connection lost after output: no replay, partial kept, network error") {
        let start = Date()
        let (engine, events, _) = await turn("dropstream")
        // A retry would wait 2 s + 4 s and replay the deltas already shown.
        check(Date().timeIntervalSince(start) < 2)
        check(events.first == .assistant("Partial answer"))
        guard case .failed(let m)? = events.last else { return check(false) }
        check(m.contains("Could not reach the AI provider"))
        check(engine.history.last?.content == "Partial answer")
    }
}