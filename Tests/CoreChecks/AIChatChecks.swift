// Metcatty — GPL-3.0-or-later.
// Persisted chat model, replay, trimming, titles, scope ranking and storage
// (docs/ai/netcatty-catty-spec.md §6.2–§6.4, stage 4).
import Foundation
import MetcattyCore

@MainActor
func runAIChatChecks() {
    run("aiChatReplayRoundTrip", aiChatReplayRoundTrip)
    run("aiChatReplayDropsUnansweredCalls", aiChatReplayDropsUnansweredCalls)
    run("aiChatTrimSafePoint", aiChatTrimSafePoint)
    run("aiChatTitles", aiChatTitles)
    run("aiChatScopeRank", aiChatScopeRank)
    run("aiChatCodableRoundTrip", aiChatCodableRoundTrip)
}

func aiChatReplayRoundTrip() {
    var assistant = AIMessage(role: .assistant, content: nil, toolCalls: [
        AIToolCall(id: "c1", function: .init(name: "terminal_execute", arguments: #"{"command":"df -h"}"#),
                   replay: .geminiThoughtSignature("sig")),
    ], reasoningContent: "think", extraFields: ["x_custom": .string("keep")])
    assistant.replaySource = "openai|https://x|m"
    let wire: [AIMessage] = [
        AIMessage(role: .user, content: "disk?"),
        assistant,
        AIMessage(role: .tool, content: #"{"stdout":"ok"}"#, toolCallId: "c1"),
        AIMessage(role: .assistant, content: "Disk is fine."),
    ]
    var chat = wire.map { AIChatMessage(wire: $0) }
    // Display-only rows are skipped.
    var errorRow = AIChatMessage(role: .assistant)
    errorRow.errorInfo = AIErrorInfo(kind: .network, message: "offline", retryable: true)
    chat.append(errorRow)
    let replay = AIChatReplay.wireHistory(chat)
    check(replay.count == 4)
    check(replay.map(\.role) == [.user, .assistant, .tool, .assistant])
    check(replay[1].toolCalls?.first?.replay == .geminiThoughtSignature("sig"))
    check(replay[1].reasoningContent == "think")
    check(replay[1].extraFields?["x_custom"] == .string("keep"))
    check(replay[1].replaySource == "openai|https://x|m")
    check(replay[1].content == nil)
    check(replay[2].toolCallId == "c1" && replay[2].content == #"{"stdout":"ok"}"#)
    check(replay[3].content == "Disk is fine.")
    check(chat[1].thinking == "think")
}

func aiChatReplayDropsUnansweredCalls() {
    var a = AIChatMessage(role: .assistant, content: "")
    a.toolCalls = [AIChatToolCall(id: "c1", name: "terminal_execute", arguments: "{}"),
                   AIChatToolCall(id: "c2", name: "terminal_execute", arguments: "{}")]
    var t = AIChatMessage(role: .tool)
    t.toolResults = [AIToolResult(toolCallId: "c1", content: "done")]
    let msgs = [AIChatMessage(role: .user, content: "go"), a, t, AIChatMessage(role: .user, content: "next")]
    let replay = AIChatReplay.wireHistory(msgs)
    check(AIToolHistory.problem(in: replay) == nil)
    check(replay[1].toolCalls?.map(\.id) == ["c1"])
    // Assistant with only an unanswered call and no text disappears.
    var b = AIChatMessage(role: .assistant)
    b.toolCalls = [AIChatToolCall(id: "c9", name: "x", arguments: "{}")]
    let r2 = AIChatReplay.wireHistory([AIChatMessage(role: .user, content: "go"), b])
    check(r2.map(\.role) == [.user])
    // Orphan tool result is dropped.
    var orphan = AIChatMessage(role: .tool)
    orphan.toolResults = [AIToolResult(toolCallId: "zz", content: "x")]
    check(AIChatReplay.wireHistory([AIChatMessage(role: .user, content: "go"), orphan]).map(\.role) == [.user])
}

func aiChatTrimSafePoint() {
    var msgs: [AIChatMessage] = []
    for i in 0..<10 {
        msgs.append(AIChatMessage(role: .user, content: "u\(i)"))
        var a = AIChatMessage(role: .assistant)
        a.toolCalls = [AIChatToolCall(id: "c\(i)", name: "t", arguments: "{}")]
        msgs.append(a)
        var t = AIChatMessage(role: .tool)
        t.toolResults = [AIToolResult(toolCallId: "c\(i)", content: "r")]
        msgs.append(t)
    }
    let trimmed = AIChatTrim.trim(msgs, cap: 7)   // would start on a tool message
    check(trimmed.first?.role != .tool)
    check(trimmed.count <= 7)
    check(AIToolHistory.problem(in: AIChatReplay.wireHistory(trimmed)) == nil)
    check(AIChatTrim.trim(msgs, cap: 100).count == msgs.count)
    check(AIChatTrim.clampCap(10) == 50 && AIChatTrim.clampCap(5000) == 2000 && AIChatTrim.clampCap(300) == 300)
}

func aiChatTitles() {
    check(AISessionTitle.fallback("  check   the\n disk  ") == "check the disk")
    let long = String(repeating: "a", count: 60)
    check(AISessionTitle.fallback(long) == String(repeating: "a", count: 50) + "...")
    check(AISessionTitle.isPlaceholder("New Chat") && AISessionTitle.isPlaceholder(" ") && !AISessionTitle.isPlaceholder("x"))
    check(AISessionTitle.normalize("Title: \"Nginx 502 排查\"", fallback: "fb") == "Nginx 502 排查")
    check(AISessionTitle.normalize("**磁盘空间检查**\n", fallback: "fb") == "磁盘空间检查")
    check(AISessionTitle.normalize("  \n ", fallback: "fb") == "fb")
    check(AISessionTitle.systemPrompt(languageLabel: "Simplified Chinese")
        == "You write a concise title for a chat session. Reply with ONLY the title: at most 50 characters, one line, no quotes, no markdown, no explanation. Prefer the user's concrete goal or topic over a generic opening. Write the title in Simplified Chinese.")
    check(AISessionTitle.languageLabel("zh-Hans") == "Simplified Chinese")
    check(AISessionTitle.languageLabel("en-US") == "English")
    check(AISessionTitle.openingInput(["a\tb\n c", String(repeating: "x", count: 700), "third"])
        == "a b c\n" + String(repeating: "x", count: 600) + "...")
    check(AISessionTitle.modelLikelyReasons("deepseek-reasoner") && AISessionTitle.modelLikelyReasons("o3-mini")
        && !AISessionTitle.modelLikelyReasons("gpt-4o"))
}

func aiChatScopeRank() {
    let panel = AISessionScope(type: .terminal, targetId: "tabA", hostIds: ["h1"])
    check(AIScopeMatch.rank(session: AISessionScope(type: .terminal, targetId: "tabA"), panel: panel, sessionTargetAlive: true) == 3)
    check(AIScopeMatch.rank(session: AISessionScope(type: .terminal, targetId: "tabB", hostIds: ["h1"]), panel: panel, sessionTargetAlive: true) == 0)
    check(AIScopeMatch.rank(session: AISessionScope(type: .terminal, targetId: "tabB", hostIds: ["h1"]), panel: panel, sessionTargetAlive: false) == 2)
    check(AIScopeMatch.rank(session: AISessionScope(type: .terminal, targetId: "tabB", hostIds: ["h2"]), panel: panel, sessionTargetAlive: false) == 0)
    check(AIScopeMatch.rank(session: AISessionScope(type: .terminal, targetId: "tabB"), panel: panel, sessionTargetAlive: false) == 1)
    check(AIScopeMatch.rank(session: AISessionScope(type: .global), panel: panel, sessionTargetAlive: false) == 0)
}

func aiChatCodableRoundTrip() {
    var s = AIChatSession(scope: AISessionScope(type: .terminal, targetId: "tab", hostIds: ["h"]))
    var a = AIChatMessage(role: .assistant, content: "hi")
    a.toolCalls = [AIChatToolCall(id: "c", name: "n", arguments: "{}", replay: .anthropicSignature("s"))]
    a.toolRuns = ["c": AIToolRunInfo(status: .completed, target: "web-01", command: "ls", output: "x", exitCode: 0)]
    a.usage = AIUsage(inputTokens: 10, outputTokens: 5)
    a.notices = [.truncated]
    a.continuation = AIProviderContinuation(reasoningParts: [AIReasoningPart(text: "t", replay: .anthropicSignature("s2"))])
    s.messages = [AIChatMessage(role: .user, content: "q"), a]
    let enc = JSONEncoder(); enc.dateEncodingStrategy = .millisecondsSince1970
    let dec = JSONDecoder(); dec.dateDecodingStrategy = .millisecondsSince1970
    guard let data = try? enc.encode(s), let back = try? dec.decode(AIChatSession.self, from: data) else { return check(false) }
    // Dates are stored in milliseconds; compare everything else exactly.
    check(back.messages.count == 2 && back.messages.map(\.id) == s.messages.map(\.id))
    check(back.messages[1].toolCalls == a.toolCalls && back.messages[1].toolRuns == a.toolRuns)
    check(back.messages[1].usage == a.usage && back.messages[1].notices == a.notices)
    check(back.messages[1].continuation == a.continuation)
    check(abs(back.messages[1].timestamp.timeIntervalSince(a.timestamp)) < 0.002)
    check(back.scope == s.scope && back.title == AISessionTitle.placeholder)
    check(back.indexEntry.messageCount == 2)
}

// MARK: - Storage

func runAIChatAsyncChecks() async {
    await MainActor.run { currentTest = "aiChatPersistence" }
    let before = failures
    let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("metcatty-chats-\(UUID().uuidString)", isDirectory: true)
    let store = AIChatPersistence(directory: dir)
    let empty = await store.loadIndex()
    check(empty.isEmpty)
    var s1 = AIChatSession(scope: AISessionScope(type: .terminal, targetId: "t1"))
    s1.messages = [AIChatMessage(role: .user, content: "hello")]
    s1.title = "First"
    var s2 = AIChatSession(scope: AISessionScope(type: .terminal, targetId: "t2"))
    s2.messages = [AIChatMessage(role: .user, content: "second", timestamp: Date().addingTimeInterval(10))]
    _ = try? await store.save(s1)
    _ = try? await store.save(s2)
    let rows = await store.loadIndex()
    check(rows.map(\.id) == [s2.id, s1.id])
    let loaded = await store.load(s1.id)
    check(loaded?.messages.first?.content == "hello")
    let evil = await store.load("../etc/passwd")
    check(evil == nil)
    // A fresh store reads index.json; without it, rebuilds from the files.
    let reopened = AIChatPersistence(directory: dir)
    let reopenedRows = await reopened.loadIndex()
    check(reopenedRows.count == 2)
    try? await store.delete(s1.id)
    let afterDelete = await store.loadIndex()
    check(afterDelete.map(\.id) == [s2.id])
    let gone = await store.load(s1.id)
    check(gone == nil)
    print(failures == before ? "✔ aiChatPersistence" : "✘ aiChatPersistence")
}
