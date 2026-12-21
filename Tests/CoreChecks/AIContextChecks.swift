// Metcatty — GPL-3.0-or-later.
// Context budget and compaction checks
// (docs/ai/spec-appendix-prompt-context.md §4, stage 5).
import Foundation
import MetcattyCore

@MainActor
func runAIContextChecks() {
    run("aiContextEstimatorKinds", aiContextEstimatorKinds)
    run("aiContextThresholds", aiContextThresholds)
    run("aiContextWindowResolution", aiContextWindowResolution)
    run("aiContextSafeSplitIndex", aiContextSafeSplitIndex)
    run("aiContextFormatMessages", aiContextFormatMessages)
    run("aiContextPrompts", aiContextPrompts)
    run("aiContextLargeUserInput", aiContextLargeUserInput)
    run("aiContextEmergencyCompress", aiContextEmergencyCompress)
    run("aiContextUsage", aiContextUsage)
}

func aiContextEstimatorKinds() {
    check(AIContextEstimator.kind(for: "openai") == "openai-heuristic")
    check(AIContextEstimator.kind(for: "my-gpt-5-mini") == "openai-heuristic")
    check(AIContextEstimator.kind(for: "GPT") == "openai-heuristic")
    check(AIContextEstimator.kind(for: "anthropic") == "anthropic-heuristic")
    check(AIContextEstimator.kind(for: "claude-sonnet") == "anthropic-heuristic")
    check(AIContextEstimator.kind(for: "google") == "google-heuristic")
    check(AIContextEstimator.kind(for: "gemini-2.5-pro") == "google-heuristic")
    check(AIContextEstimator.kind(for: "deepseek") == "chars-div-4")
    check(AIContextEstimator.kind(for: "") == "chars-div-4")

    // Text heuristics: ceil(chars / 3.5), /3.2, /3.8, /4.
    check(AIContextEstimator.estimateText("", providerId: "openai") == 0)
    check(AIContextEstimator.estimateText("abcdefghijklmno", providerId: "deepseek") == 4)   // 15 / 4
    check(AIContextEstimator.estimateText("abcdefg", providerId: "openai") == 2)            // 7 / 3.5
    check(AIContextEstimator.estimateText("abcdefghij", providerId: "openai") == 3)         // 10 / 3.5
    check(AIContextEstimator.estimateText("abcdefghijklmnop", providerId: "anthropic") == 5) // 16 / 3.2
    check(AIContextEstimator.estimateText(String(repeating: "a", count: 19), providerId: "google") == 5) // 19 / 3.8

    // UTF-16 code units: Chinese is 1 unit each, emoji is a 2-unit surrogate pair.
    check("你好🙂".utf16.count == 4)
    // CJK / emoji are weighted ×3 (about one token per wide character).
    check(AIContextEstimator.weightedUnits("你好🙂") == 9)
    check(AIContextEstimator.estimateText("你好🙂", providerId: "deepseek") == 3) // ceil(9 / 4)
    check(AIContextEstimator.estimateText(String(repeating: "你", count: 100), providerId: "openai")
          > AIContextEstimator.estimateText(String(repeating: "a", count: 100), providerId: "openai") * 2)

    // Message chars = utf16(role) + utf16(content) (+ toolCalls JSON).
    let user = AIMessage(role: .user, content: "abcdef") // 4 + 6 = 10 chars
    check(AIContextEstimator.estimateTokens([user], providerId: "openai") == 3)      // ceil(10 / 3.5)
    check(AIContextEstimator.estimateTokens([user], providerId: "anthropic") == 4)   // ceil(10 / 3.2)
    check(AIContextEstimator.estimateTokens([user], providerId: "google") == 3)      // ceil(10 / 3.8)
    check(AIContextEstimator.estimateTokens([user], providerId: "deepseek") == 3)    // ceil(10 / 4)
    check(AIContextEstimator.estimateTokens([], providerId: "openai") == 0)

    // Tool-call arguments are included in the character count.
    let shortCall = AIToolCall(id: "c1", function: .init(name: "terminal_execute", arguments: "{}"))
    let longArgs = "{\"command\":\"" + String(repeating: "x", count: 400) + "\"}"
    let longCall = AIToolCall(id: "c1", function: .init(name: "terminal_execute", arguments: longArgs))
    let shortMessage = AIMessage(role: .assistant, content: nil, toolCalls: [shortCall])
    let longMessage = AIMessage(role: .assistant, content: nil, toolCalls: [longCall])
    let shortTokens = AIContextEstimator.estimateTokens([shortMessage], providerId: "deepseek")
    let longTokens = AIContextEstimator.estimateTokens([longMessage], providerId: "deepseek")
    check(longTokens > shortTokens + 90)
}

func aiContextThresholds() {
    let config = AIContextBudgetConfig(contextWindow: 128_000)
    let t = AIContextThresholds.compute(config)
    check(t.contextWindow == 128_000)
    check(t.effectiveMaxOutput == 4096)
    check(t.buffer == 15_000)
    check(t.threshold == 108_754)
    check(t.prewarm == 95_954)

    // maxOutput 20000 is capped by the 25% window share (60000 → 15000).
    let capped = AIContextThresholds.compute(AIContextBudgetConfig(contextWindow: 60_000, maxOutputTokens: 20_000))
    check(capped.effectiveMaxOutput == 15_000)
    // A 128000 window can hold the 20000 output reserve.
    let kept = AIContextThresholds.compute(AIContextBudgetConfig(contextWindow: 128_000, maxOutputTokens: 20_000))
    check(kept.effectiveMaxOutput == 20_000)

    // Minimum output reserve of 256 tokens.
    let tiny = AIContextThresholds.compute(AIContextBudgetConfig(contextWindow: 512))
    check(tiny.effectiveMaxOutput == 256)
    check(tiny.threshold >= 1 && tiny.prewarm >= 1)
    let zero = AIContextThresholds.compute(AIContextBudgetConfig(contextWindow: 0))
    check(zero.threshold == 1 && zero.prewarm == 1)
}

func aiContextWindowResolution() {
    check(AIContextBudget.contextWindow(for: nil, model: "gpt-x") == 128_000)

    var provider = ProviderConfig(providerId: .openai)
    provider.contextWindow = 200_000
    provider.modelContextWindows = ["gpt-x": 64_000]
    // Manual contextWindow wins over discovered modelContextWindows.
    check(AIContextBudget.contextWindow(for: provider, model: "gpt-x") == 200_000)

    provider.contextWindow = nil
    check(AIContextBudget.contextWindow(for: provider, model: "gpt-x") == 64_000)
    check(AIContextBudget.contextWindow(for: provider, model: "unknown") == 128_000)
    // An empty model id does not look up the map.
    check(AIContextBudget.contextWindow(for: provider, model: "") == 128_000)

    // Invalid values fall through to the next source.
    provider.contextWindow = 0
    provider.modelContextWindows = ["gpt-x": 64_000, "bad": 0]
    check(AIContextBudget.contextWindow(for: provider, model: "gpt-x") == 64_000)
    check(AIContextBudget.contextWindow(for: provider, model: "bad") == 128_000)
    provider.contextWindow = -5
    check(AIContextBudget.contextWindow(for: provider, model: "gpt-x") == 64_000)
    check(AIContextBudget.contextWindow(for: provider, model: "bad") == 128_000)
}

func aiContextSafeSplitIndex() {
    check(AIContextCompaction.safeSplitIndex([]) == nil)
    let five = (0..<5).map { AIMessage(role: $0 % 2 == 0 ? .user : .assistant, content: "m\($0)") }
    check(AIContextCompaction.safeSplitIndex(five) == nil)

    // Simple history: protects the last 10 messages.
    let twenty = (0..<20).map { AIMessage(role: $0 % 2 == 0 ? .user : .assistant, content: "m\($0)") }
    check(AIContextCompaction.safeSplitIndex(twenty) == 10)
    check(AIContextCompaction.safeSplitIndex(twenty, protectRecent: 5) == 15)
    let ten = Array(twenty.prefix(10))
    check(AIContextCompaction.safeSplitIndex(ten) == nil)
    let eleven = Array(twenty.prefix(11))
    check(AIContextCompaction.safeSplitIndex(eleven) == 1)
    // protectRecent 0 keeps the whole history.
    check(AIContextCompaction.safeSplitIndex(five, protectRecent: 0) == 5)

    // A split landing on a tool result backs up across the whole call group.
    var withTools: [AIMessage] = []
    for i in 0..<20 {
        if i == 9 {
            withTools.append(AIMessage(role: .assistant, content: nil, toolCalls: [
                AIToolCall(id: "c1", function: .init(name: "read", arguments: "{}")),
                AIToolCall(id: "c2", function: .init(name: "read", arguments: "{}")),
            ]))
        } else if i == 10 || i == 11 {
            withTools.append(AIMessage(role: .tool, content: "ok", toolCallId: i == 10 ? "c1" : "c2"))
        } else {
            withTools.append(AIMessage(role: i % 2 == 0 ? .user : .assistant, content: "m\(i)"))
        }
    }
    // Initial split 10 is a tool message → moves to 9, keeping the tool-calling
    // assistant and its results together in the protected tail.
    check(AIContextCompaction.safeSplitIndex(withTools) == 9)

    // A split directly after an assistant tool call moves before the call.
    var afterCall = (0..<15).map { AIMessage(role: $0 % 2 == 0 ? .user : .assistant, content: "m\($0)") }
    afterCall[4] = AIMessage(role: .assistant, content: nil, toolCalls: [
        AIToolCall(id: "c1", function: .init(name: "read", arguments: "{}")),
    ])
    check(AIContextCompaction.safeSplitIndex(afterCall) == 4)
}

func aiContextFormatMessages() {
    let messages: [AIMessage] = [
        AIMessage(role: .user, content: "hello <tag> & friends with Bearer abcdefgh12345678"),
        AIMessage(role: .assistant, content: nil, toolCalls: [
            AIToolCall(id: "c1", function: .init(name: "run_command", arguments: "{\"command\":\"echo hi\"}")),
        ]),
        AIMessage(role: .tool, content: "ok", toolCallId: "c2"),
    ]
    let formatted = AIContextCompaction.formatMessagesForCompaction(messages)
    check(formatted.contains("<message index=\"1\" role=\"user\">\n"))
    check(formatted.contains("<message index=\"2\" role=\"assistant\">\n"))
    check(formatted.contains("<message index=\"3\" role=\"tool\">\n"))
    check(formatted.contains("hello &lt;tag&gt; &amp; friends"))
    check(!formatted.contains("<tag>"))
    check(formatted.contains("Bearer [REDACTED]"))
    check(!formatted.contains("abcdefgh12345678"))
    check(formatted.contains("[tool_calls]"))
    check(formatted.contains("run_command"))
    check(formatted.contains("echo hi"))
    check(formatted.contains("[tool_call_id: c2]"))
    // Messages are separated by a blank line.
    check(formatted.components(separatedBy: "\n\n").count == 3)
}

func aiContextPrompts() {
    let expectedSystem = [
        "You are summarizing a long Metcatty agent conversation so it can continue without exceeding the model context window.",
        "",
        "Create a concise but complete summary that preserves:",
        "- the user's current goal and requirements",
        "- important decisions and constraints",
        "- terminal hosts, paths, commands, files, errors, and results that still matter",
        "- what has already been tried",
        "- unresolved tasks or blockers",
        "",
        "Do not add new advice. Only summarize what happened.",
    ].joined(separator: "\n")
    check(AIContextCompaction.systemPrompt == expectedSystem)
    check(!AIContextCompaction.systemPrompt.contains("Netcatty"))

    check(AIContextCompaction.firstPassPrompt(prefix: "PREFIX")
        == "Create the first-pass note for this stable earlier prefix. Preserve exact decisions, paths, commands, errors, and unfinished work:\n\nPREFIX")
    check(AIContextCompaction.summarizePrompt(history: "HIST")
        == "Summarize this earlier conversation context for the next model turn:\n\nHIST")

    let prefix = AIContextCompaction.compactedPrefixMessages(summary: "  the summary \n")
    check(prefix.count == 2)
    check(prefix[0].role == .user)
    check(prefix[0].content == "[Previous conversation summary]\n\nthe summary\n\n[Continue with the recent messages below.]")
    check(prefix[1].role == .assistant)
    check(prefix[1].content == "I understand the previous conversation summary and will continue from the recent messages.")
}

func aiContextLargeUserInput() {
    let exact = String(repeating: "a", count: 25_000)
    let exactResult = AIContextCompaction.fitLargeUserInput(exact, handleId: "h")
    check(!exactResult.truncated && exactResult.text == exact)

    let long = String(repeating: "H", count: 20_000) + String(repeating: "T", count: 10_000)
    let result = AIContextCompaction.fitLargeUserInput(long, handleId: "out_abc")
    check(result.truncated)
    check(result.text.hasPrefix(String(repeating: "H", count: 12_000)))
    check(result.text.hasSuffix(String(repeating: "T", count: 4_000)))
    check(result.text.contains("[... large user input moved to saved output: 30000 chars, handleId=out_abc. Use tool_output_read with range or search for omitted details ...]"))
    check(result.text.count < long.count)

    // Without a handle the text is still head/tail truncated with a notice.
    let noHandle = AIContextCompaction.fitLargeUserInput(long)
    check(noHandle.truncated)
    check(noHandle.text.hasPrefix(String(repeating: "H", count: 12_000)))
    check(noHandle.text.hasSuffix(String(repeating: "T", count: 4_000)))
    check(noHandle.text.contains("large user input truncated: 30000 chars"))

    // Just over the threshold also triggers.
    let over = AIContextCompaction.fitLargeUserInput(String(repeating: "z", count: 25_001), handleId: "h")
    check(over.truncated)
}

func aiContextEmergencyCompress() {
    let userText = String(repeating: "U", count: 20_000)
    let toolText = String(repeating: "A", count: 6_000) + String(repeating: "B", count: 6_000)
    let assistantText = String(repeating: "C", count: 12_000) + String(repeating: "D", count: 12_000)
    let systemText = String(repeating: "S", count: 9_000)
    let messages: [AIMessage] = [
        AIMessage(role: .user, content: userText),
        AIMessage(role: .tool, content: toolText, toolCallId: "c1"),
        AIMessage(role: .assistant, content: assistantText),
        AIMessage(role: .system, content: systemText),
        AIMessage(role: .assistant, content: "short"),
    ]
    let out = AIContextCompaction.emergencyCompress(messages)
    check(out.count == messages.count)
    check(out[0].content == userText)
    check(out[1].toolCallId == "c1")
    check(out[1].content!.count <= 4_000)
    check(out[1].content!.contains("[... output truncated for request size ...]"))
    check(out[1].content!.hasPrefix("AAAA"))
    check(out[1].content!.hasSuffix("BBBB"))
    check(out[2].content!.count <= 8_000)
    check(out[2].content!.count > 4_000)
    check(out[2].content!.contains("[... output truncated for request size ...]"))
    check(out[2].content!.hasPrefix("CCCC"))
    check(out[2].content!.hasSuffix("DDDD"))
    check(out[3].content == systemText)        // system prompt is never truncated
    check(out[4].content == "short")
    // Input is value-typed and untouched.
    check(messages[1].content == toolText && messages[2].content == assistantText)
}

func aiContextUsage() {
    let config = AIContextBudgetConfig(contextWindow: 128_000)
    let messages = [AIMessage(role: .user, content: "hi")]
    let usage = AIContextBudget.estimateUsage(
        messages: messages, systemPrompt: "", toolNames: [], providerId: "deepseek", config: config
    )
    // "user"(4) + "hi"(2) = 6 chars → ceil(6 / 4) = 2 tokens.
    check(usage.inputTokens == 2)
    check(usage.contextWindow == 128_000)
    check(usage.thresholds == AIContextThresholds.compute(config))
    check(abs(usage.percent - 2.0 / 128_000.0 * 100.0) < 1e-9)

    // System prompt + tool names + reserved tokens all add to the estimate.
    let withExtras = AIContextBudget.estimateUsage(
        messages: messages,
        systemPrompt: String(repeating: "s", count: 400),
        toolNames: ["terminal_execute", "sftp_read"],
        providerId: "deepseek",
        config: AIContextBudgetConfig(contextWindow: 128_000, reservedTokens: 1_000)
    )
    check(withExtras.inputTokens > usage.inputTokens + 1_000)
    let noTools = AIContextBudget.estimateUsage(
        messages: messages,
        systemPrompt: "",
        toolNames: [],
        providerId: "deepseek",
        config: AIContextBudgetConfig(contextWindow: 128_000, reservedTokens: 1_000)
    )
    check(noTools.inputTokens == usage.inputTokens + 1_000)

    // percent is clamped to 0...100.
    let over = AIContextUsage(inputTokens: 256_000, contextWindow: 128_000, thresholds: usage.thresholds)
    check(over.percent == 100)
    let half = AIContextUsage(inputTokens: 65_000, contextWindow: 130_000, thresholds: usage.thresholds)
    check(abs(half.percent - 50) < 1e-9)
    let zeroWindow = AIContextUsage(inputTokens: 10, contextWindow: 0, thresholds: usage.thresholds)
    check(zeroWindow.percent == 0)
}
