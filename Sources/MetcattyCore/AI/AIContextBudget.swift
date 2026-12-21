// Metcatty — GPL-3.0-or-later.
// Context budget, token estimation and compaction pure logic
// (docs/ai/spec-appendix-prompt-context.md §4; ports Netcatty
// infrastructure/ai/harness/tokenEstimator.ts, contextBudget.ts,
// infrastructure/ai/contextCompaction.ts, largeUserInput.ts and the
// 413 emergency text compression).
import Foundation

// MARK: - Token estimation

public enum AIContextEstimator {
    /// Provider character heuristic kind (trace/tests).
    /// providerId containing openai|gpt → "openai-heuristic";
    /// anthropic|claude → "anthropic-heuristic"; google|gemini → "google-heuristic";
    /// anything else → "chars-div-4".
    public static func kind(for providerId: String) -> String {
        let id = providerId.lowercased()
        if id.contains("openai") || id.contains("gpt") { return "openai-heuristic" }
        if id.contains("anthropic") || id.contains("claude") { return "anthropic-heuristic" }
        if id.contains("google") || id.contains("gemini") { return "google-heuristic" }
        return "chars-div-4"
    }

    /// Estimates the token count of a message list.
    /// Weighted chars = utf16(role) + weighted(content) + weighted(toolCalls JSON).
    /// ASCII / Latin text counts 1 unit per character; CJK, Hangul, Kana,
    /// fullwidth forms and emoji count 3 units per character because those
    /// scripts need roughly a token per character (the plain char/4 heuristic
    /// underestimates CJK by ~3–4×).
    public static func estimateTokens(_ messages: [AIMessage], providerId: String) -> Int {
        let kind = kind(for: providerId)
        var chars = 0
        for message in messages {
            chars += weightedUnits(message.role.rawValue)
            chars += weightedUnits(message.content ?? "")
            if let calls = message.toolCalls, !calls.isEmpty,
               let data = try? JSONEncoder().encode(calls),
               let json = String(data: data, encoding: .utf8) {
                chars += weightedUnits(json)
            }
        }
        return tokens(chars: chars, kind: kind)
    }

    /// Estimates the token count of plain text.
    public static func estimateText(_ text: String, providerId: String) -> Int {
        tokens(chars: weightedUnits(text), kind: kind(for: providerId))
    }

    /// Weighted character units: 1 for ordinary characters, 3 for CJK /
    /// Hangul / Kana / fullwidth / emoji.
    public static func weightedUnits(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var total = 0
        for scalar in text.unicodeScalars {
            total += isWideTokenScript(scalar) ? 3 : 1
        }
        return total
    }

    static func isWideTokenScript(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if (0x1100...0x11FF).contains(v) { return true }        // Hangul Jamo
        if (0x2E80...0xA4CF).contains(v) { return true }        // CJK radicals … Yi
        if (0xAC00...0xD7AF).contains(v) { return true }        // Hangul syllables
        if (0xF900...0xFAFF).contains(v) { return true }        // CJK compat ideographs
        if (0xFE30...0xFE4F).contains(v) { return true }        // CJK compat forms
        if (0xFF00...0xFFEF).contains(v) { return true }        // fullwidth / halfwidth forms
        if (0x1F300...0x1FAFF).contains(v) { return true }      // emoji / pictographs
        if (0x20000...0x3FFFF).contains(v) { return true }      // CJK extension planes
        return false
    }

    /// Integer rational forms of the JS heuristics: ceil(chars / 3.5), /3.2, /3.8, /4.
    static func tokens(chars: Int, kind: String) -> Int {
        guard chars > 0 else { return 0 }
        switch kind {
        case "openai-heuristic": return (chars * 2 + 6) / 7      // ceil(chars / 3.5)
        case "anthropic-heuristic": return (chars * 5 + 15) / 16  // ceil(chars / 3.2)
        case "google-heuristic": return (chars * 5 + 18) / 19     // ceil(chars / 3.8)
        default: return (chars + 3) / 4                           // ceil(chars / 4)
        }
    }
}

// MARK: - Budget configuration and thresholds

public struct AIContextBudgetConfig: Sendable, Equatable {
    public var contextWindow: Int
    public var maxOutputTokens: Int
    public var reservedTokens: Int

    public init(contextWindow: Int, maxOutputTokens: Int = 4096, reservedTokens: Int = 0) {
        self.contextWindow = contextWindow
        self.maxOutputTokens = maxOutputTokens
        self.reservedTokens = reservedTokens
    }
}

public struct AIContextThresholds: Sendable, Equatable {
    public let contextWindow: Int
    public let effectiveMaxOutput: Int
    public let buffer: Int
    public let threshold: Int
    public let prewarm: Int

    public init(contextWindow: Int, effectiveMaxOutput: Int, buffer: Int, threshold: Int, prewarm: Int) {
        self.contextWindow = contextWindow
        self.effectiveMaxOutput = effectiveMaxOutput
        self.buffer = buffer
        self.threshold = threshold
        self.prewarm = prewarm
    }

    public static func compute(_ config: AIContextBudgetConfig) -> AIContextThresholds {
        let cw = max(0, config.contextWindow)
        let requestedOutput = max(0, config.maxOutputTokens)
        // effMaxOut = min(maxOutputTokens, max(256, floor(contextWindow * 0.25)))
        let cappedByWindow = max(256, cw / 4)
        let effMaxOut = min(requestedOutput, cappedByWindow)
        // remaining = max(0, contextWindow - effMaxOut)
        let remaining = max(0, cw - effMaxOut)
        // buffer = min(max(effMaxOut, ceil(0.2 * remaining)), 15000)
        let ratioBuffer = (remaining + 4) / 5
        let buffer = min(max(effMaxOut, ratioBuffer), 15_000)
        // threshold = max(1, contextWindow - effMaxOut - buffer - 150)
        let threshold = max(1, cw - effMaxOut - buffer - AIContextCompaction.compactionPromptReserve)
        // prewarm = max(1, threshold - ceil(contextWindow * 0.1))
        let prewarm = max(1, threshold - (cw + 9) / 10)
        return AIContextThresholds(
            contextWindow: cw,
            effectiveMaxOutput: effMaxOut,
            buffer: buffer,
            threshold: threshold,
            prewarm: prewarm
        )
    }
}

// MARK: - Budget helpers

public enum AIContextBudget {
    /// Current context window: provider.contextWindow → provider.modelContextWindows[model] → 128_000.
    public static func contextWindow(for provider: ProviderConfig?, model: String) -> Int {
        if let manual = sanitized(provider?.contextWindow) { return manual }
        if !model.isEmpty, let discovered = sanitized(provider?.modelContextWindows?[model]) { return discovered }
        return AIContextCompaction.defaultContextWindowTokens
    }

    /// Current context usage for the usage meter. `tools` (full schemas:
    /// names, descriptions, JSON Schema parameters) is preferred over
    /// `toolNames`; descriptions and schemas are a large share of the prompt.
    public static func estimateUsage(
        messages: [AIMessage],
        systemPrompt: String,
        toolNames: [String] = [],
        tools: [AIToolSpec] = [],
        providerId: String,
        config: AIContextBudgetConfig
    ) -> AIContextUsage {
        let messageTokens = AIContextEstimator.estimateTokens(messages, providerId: providerId)
        let systemTokens = systemPrompt.isEmpty ? 0 : AIContextEstimator.estimateText(systemPrompt, providerId: providerId)
        let toolTokens: Int
        if !tools.isEmpty {
            toolTokens = AIContextEstimator.estimateText(toolsJSON(tools), providerId: providerId)
        } else if !toolNames.isEmpty {
            toolTokens = AIContextEstimator.estimateText(toolNamesJSON(toolNames), providerId: providerId)
        } else {
            toolTokens = 0
        }
        let reserved = max(0, config.reservedTokens)
        let total = messageTokens + systemTokens + toolTokens + reserved
        return AIContextUsage(
            inputTokens: total,
            contextWindow: config.contextWindow,
            thresholds: AIContextThresholds.compute(config)
        )
    }

    /// JSON shape of the tool definitions sent in the request (approximate).
    private static func toolsJSON(_ tools: [AIToolSpec]) -> String {
        tools.map { t in
            "\"\(t.name)\":{\"description\":\(JSONValue.string(t.description).jsonString),\"parameters\":\(t.parameters.jsonString)}"
        }.joined(separator: ",")
    }

    private static func sanitized(_ value: Int?) -> Int? {
        guard let value, value > 0 else { return nil }
        return max(1, value)
    }

    /// Netcatty `estimateUnknownTokens({ tools: toolNames })`: JSON char count of the object.
    private static func toolNamesJSON(_ names: [String]) -> String {
        struct Payload: Encodable { let tools: [String] }
        guard let data = try? JSONEncoder().encode(Payload(tools: names)) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Current context usage for the usage ring.
public struct AIContextUsage: Sendable, Equatable {
    /// Estimated current input (messages + system + tools).
    public var inputTokens: Int
    public var contextWindow: Int
    public var thresholds: AIContextThresholds

    public init(inputTokens: Int, contextWindow: Int, thresholds: AIContextThresholds) {
        self.inputTokens = inputTokens
        self.contextWindow = contextWindow
        self.thresholds = thresholds
    }

    /// 0...100 percentage of the context window.
    public var percent: Double {
        guard contextWindow > 0 else { return 0 }
        return min(100, max(0, Double(inputTokens) / Double(contextWindow) * 100))
    }
}

// MARK: - Compaction

public enum AIContextCompaction {
    public static let defaultContextWindowTokens = 128_000
    public static let defaultProtectRecentMessages = 10
    public static let defaultMaxOutputTokens = 4096
    public static let compactionPromptReserve = 150
    public static let summaryMaxOutputTokens = 1600

    static let emergencyToolResultChars = 4_000
    static let emergencyMessageTextChars = 8_000

    static let largeUserInputThresholdChars = 25_000
    static let largeUserInputHeadChars = 12_000
    static let largeUserInputTailChars = 4_000

    /// Safe split index: `messages[..<i]` is summarized and `messages[i...]` is
    /// protected. Protects at least `protectRecent` trailing messages, never cuts
    /// between an assistant tool call and its tool results, and returns nil when
    /// the head would be empty.
    public static func safeSplitIndex(
        _ messages: [AIMessage],
        protectRecent: Int = 10
    ) -> Int? {
        var splitAt = max(0, messages.count - max(0, protectRecent))
        while splitAt > 0, splitAt < messages.count, messages[splitAt].role == .tool {
            splitAt -= 1
        }
        while splitAt > 0,
              messages[splitAt - 1].role == .assistant,
              messages[splitAt - 1].hasToolCalls {
            splitAt -= 1
        }
        return splitAt > 0 ? splitAt : nil
    }

    /// Formats messages for the summarization prompt:
    /// `<message index="i" role="r">\ncontent\n</message>` joined by blank lines.
    /// Content is secret-redacted before XML escaping; tool calls and tool call
    /// ids are written as plain text.
    public static func formatMessagesForCompaction(_ messages: [AIMessage]) -> String {
        var entries: [String] = []
        entries.reserveCapacity(messages.count)
        for (offset, message) in messages.enumerated() {
            var parts: [String] = []
            if let content = message.content, !content.isEmpty {
                parts.append(content)
            }
            if message.role == .assistant, let calls = message.toolCalls, !calls.isEmpty {
                let lines = calls.map { call in
                    "[tool_call] id=\(call.id) name=\(call.function.name) arguments=\(call.function.arguments)"
                }
                parts.append("[tool_calls]\n" + lines.joined(separator: "\n"))
            }
            if message.role == .tool, let id = message.toolCallId, !id.isEmpty {
                parts.append("[tool_call_id: \(id)]")
            }
            let body = escapeXML(SecretRedactor.redact(parts.joined(separator: "\n")))
            let role = escapeXML(message.role.rawValue)
            entries.append("<message index=\"\(offset + 1)\" role=\"\(role)\">\n\(body)\n</message>")
        }
        return entries.joined(separator: "\n\n")
    }

    /// Compaction summary system prompt (Netcatty wording, product name changed).
    public static let systemPrompt = """
    You are summarizing a long Metcatty agent conversation so it can continue without exceeding the model context window.

    Create a concise but complete summary that preserves:
    - the user's current goal and requirements
    - important decisions and constraints
    - terminal hosts, paths, commands, files, errors, and results that still matter
    - what has already been tried
    - unresolved tasks or blockers

    Do not add new advice. Only summarize what happened.
    """

    /// First-pass note user message.
    public static func firstPassPrompt(prefix: String) -> String {
        "Create the first-pass note for this stable earlier prefix. Preserve exact decisions, paths, commands, errors, and unfinished work:\n\n\(prefix)"
    }

    /// Summarization user message.
    public static func summarizePrompt(history: String) -> String {
        "Summarize this earlier conversation context for the next model turn:\n\n\(history)"
    }

    /// Replacement prefix messages after compaction (summary user + acknowledgement assistant).
    public static func compactedPrefixMessages(summary: String) -> [AIMessage] {
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        return [
            AIMessage(
                role: .user,
                content: "[Previous conversation summary]\n\n\(trimmed)\n\n[Continue with the recent messages below.]"
            ),
            AIMessage(
                role: .assistant,
                content: "I understand the previous conversation summary and will continue from the recent messages."
            ),
        ]
    }

    /// Oversized user input: over 25 000 UTF-16 units → head 12 000 + notice + tail 4 000.
    /// Shorter text is returned unchanged.
    public static func fitLargeUserInput(
        _ text: String,
        handleId: String? = nil
    ) -> (text: String, truncated: Bool) {
        let total = text.utf16.count
        guard total > largeUserInputThresholdChars else { return (text, false) }
        let head = String(text.prefix(largeUserInputHeadChars))
        let tail = String(text.suffix(largeUserInputTailChars))
        let notice: String
        if let handleId, !handleId.isEmpty {
            notice = "\n\n[... large user input moved to saved output: \(total) chars, handleId=\(handleId). Use tool_output_read with range or search for omitted details ...]\n\n"
        } else {
            notice = "\n\n[... large user input truncated: \(total) chars, showing the first \(largeUserInputHeadChars) and last \(largeUserInputTailChars) chars ...]\n\n"
        }
        return (head + notice + tail, true)
    }

    /// HTTP 413 emergency compression: tool messages truncated to 4 000 chars,
    /// other non-user, non-system message text to 8 000 chars (head/tail), user
    /// text untouched. The system prompt is never truncated: it carries the
    /// safety rules and is typically already long.
    public static func emergencyCompress(_ messages: [AIMessage]) -> [AIMessage] {
        messages.map { message in
            guard message.role != .user, message.role != .system, let content = message.content else { return message }
            let limit = message.role == .tool ? emergencyToolResultChars : emergencyMessageTextChars
            guard content.count > limit else { return message }
            var copy = message
            copy.content = TextCompression.truncateHeadTail(content, maxChars: limit)
            return copy
        }
    }

    static func escapeXML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
