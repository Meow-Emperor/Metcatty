// Metcatty — GPL-3.0-or-later.
// Model-aware reasoning effort resolution (ports Netcatty's cattyReasoning.ts).
// The composer's thinking chip is a global preference; each request resolves
// it against the current model's advertised levels. A model with no known
// reasoning support sends no reasoning_effort at all (avoids HTTP 400 and a
// hidden chip the user cannot clear).
import Foundation

public enum CattyReasoning {
    public static let universalLevels = ["low", "medium", "high"]
    public static let offLevels = ["off", "low", "medium", "high"]
    public static let fullLevels = ["low", "medium", "high", "xhigh", "max"]
    public static let rank = ["off", "minimal", "low", "medium", "high", "xhigh", "max"]

    /// Levels offered by the thinking-depth chip for the selected model.
    public static func levels(provider: ProviderConfig?, model: String) -> [String] {
        guard let provider else { return [] }
        let id = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return [] }
        let style = provider.resolvedStyle(modelId: id)
        switch style {
        case .anthropic:
            guard anthropicSupportsThinking(id) else { return [] }
            return anthropicLevels(id)
        case .google:
            guard googleSupportsThinking(id) else { return [] }
            if isGemini3(id) { return gemini3Levels(id) }
            return googleAllowsDisabled(id) ? offLevels : universalLevels
        case .openai:
            if openAIKnownUnsupported(id) { return [] }
            if !openAILikelySupportsReasoning(id) {
                // Custom relay aliases: an explicit provider default is the
                // user's assertion that the alias reasons.
                if provider.providerId == .custom, let explicit = provider.advancedParams?.reasoningEffort,
                   ProviderAdvancedParams.reasoningEffortOptions.contains(explicit.lowercased()) {
                    return fullLevels
                }
                return []
            }
            if openAIGradedEffort(id) { return fullLevels }
            if openAIExtraHigh(id) {
                return ["low", "medium", "high", "xhigh"]
            }
            if openAINoneReasoning(id) { return fullLevels }
            if openAIMinimalReasoning(id) { return ["minimal", "low", "medium", "high"] }
            return universalLevels
        }
    }

    /// Effective wire effort for a request. Returns nil when the model does
    /// not advertise reasoning levels (the setting is not sent at all), and
    /// clamps an unsupported level to the closest advertised one.
    public static func effectiveEffort(provider: ProviderConfig?, model: String, chip: String?) -> String? {
        guard let provider else { return nil }
        let raw = (chip ?? (provider.advancedParams?.reasoningEffort ?? ""))
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let effort = (raw.isEmpty || raw == "default") ? nil : raw
        guard let effort else { return nil }
        let available = levels(provider: provider, model: model)
        guard !available.isEmpty else { return nil }
        return resolveLevel(effort, levels: available)
    }

    /// Picks a level the model actually advertises; missing mid levels prefer
    /// the next higher advertised value.
    public static func resolveLevel(_ effort: String, levels: [String]) -> String? {
        guard let first = levels.first else { return nil }
        if levels.contains(effort) { return effort }
        if effort == "off" {
            return levels.contains("minimal") ? "minimal" : first
        }
        guard let idx = rank.firstIndex(of: effort) else { return first }
        if idx + 1 < rank.count {
            for candidate in rank[(idx + 1)...] where levels.contains(candidate) { return candidate }
        }
        for candidate in rank[..<idx].reversed() where levels.contains(candidate) { return candidate }
        return first
    }

    // MARK: Model classification

    static func isGemini3(_ model: String) -> Bool {
        model.lowercased().contains("gemini-3")
    }

    private static func gemini3Levels(_ model: String) -> [String] {
        let id = model.lowercased()
        if id.contains("flash-lite-image") { return ["minimal", "high"] }
        if id.contains("gemini-3.7"), id.contains("flash") { return ["low", "medium", "high"] }
        if id.contains("pro"), !id.contains("flash") {
            return id.contains("gemini-3.1") ? ["low", "medium", "high"] : ["low", "high"]
        }
        if id.contains("flash") { return ["minimal", "low", "medium", "high"] }
        return ["low", "medium", "high"]
    }

    private static func googleSupportsThinking(_ model: String) -> Bool {
        let id = model.lowercased()
        return id.contains("gemini-3") || id.contains("gemini-2.5") || id.contains("gemini-2.0-flash-thinking")
            || id.contains("thinking")
    }

    private static func googleAllowsDisabled(_ model: String) -> Bool {
        let id = model.lowercased()
        return (id.contains("flash-lite") || id.contains("flash")) && !id.contains("pro")
    }

    private static func openAIChatSnapshot(_ model: String) -> Bool {
        model.range(of: #"gpt-5(\.\d+)?-chat"#, options: .regularExpression) != nil
    }

    private static func openAIKnownUnsupported(_ model: String) -> Bool {
        let id = model.lowercased()
        if openAIChatSnapshot(id) { return true }
        return id.range(of: #"(^|/)(?:chat)?gpt-(?:4(?:o|[.-]|$)|3\.5(?:[.-]|$))"#, options: .regularExpression) != nil
    }

    private static func openAILikelySupportsReasoning(_ model: String) -> Bool {
        let id = model.lowercased()
        if openAIChatSnapshot(id) { return false }
        if id.range(of: #"(^|[^a-z0-9])o[1-4]([^a-z0-9]|$)"#, options: .regularExpression) != nil { return true }
        if id.contains("gpt-5") || id.contains("gpt-oss") { return true }
        if id.contains("reasoner") || id.contains("reasoning") { return true }
        if id.contains("deepseek-r1") { return true }
        if openAIGradedEffort(id) { return true }
        if id.contains("grok-4") { return true }
        if id.contains("glm-5") || id.contains("kimi-k3") || id.contains("mimo-v2") { return true }
        if id.contains("qwen3"), id.contains("max") || id.contains("plus") { return true }
        return false
    }

    private static func openAIGradedEffort(_ model: String) -> Bool {
        let id = model.lowercased()
        return id.range(of: #"deepseek-(?:v?4|v4\.1)"#, options: .regularExpression) != nil
    }

    private static func openAINoneReasoning(_ model: String) -> Bool {
        let id = model.lowercased()
        if openAIChatSnapshot(id) { return false }
        return id.range(of: #"gpt-5\.(?:[1-9]\d*)"#, options: .regularExpression) != nil
    }

    private static func openAIMinimalReasoning(_ model: String) -> Bool {
        let id = model.lowercased()
        if openAIChatSnapshot(id) || openAINoneReasoning(id) { return false }
        return id.contains("gpt-5") || id.contains("gpt-6")
    }

    private static func openAIExtraHigh(_ model: String) -> Bool {
        let id = model.lowercased()
        if openAIChatSnapshot(id) { return false }
        return id.range(of: #"gpt-5(?:\.\d+)?-codex-max"#, options: .regularExpression) != nil
            || id.range(of: #"(?:^|/)gpt-5\.5(?:-\d{4}-\d{2}-\d{2})?$"#, options: .regularExpression) != nil
    }

    private struct ClaudeModel {
        let family: String
        let major: Int
        let minor: Int
    }

    private static func parseClaude(_ model: String) -> ClaudeModel? {
        let id = model.lowercased()
        guard !id.isEmpty else { return nil }
        if let r = id.range(of: #"claude-(opus|sonnet|haiku|fable|mythos)(?:-preview)?(?:[-.](\d+)(?:[-.](\d+))?)?"#,
                           options: .regularExpression) {
            let text = String(id[r])
            let parts = text.replacingOccurrences(of: "-", with: " ").split(separator: " ")
            let family = parts.count > 1 ? String(parts[1]) : "claude"
            var major = 5
            var minor = 0
            let after = parts.dropFirst(2).compactMap { Int($0) }
            if let m = after.first { major = m }
            if after.count > 1 { minor = after[1] < 100 ? after[1] : 0 }
            // "claude-opus-4-6" → tokens may include "preview"; ignore non-numeric.
            return ClaudeModel(family: family, major: major, minor: minor)
        }
        if let r = id.range(of: #"claude-3[-.]7"#, options: .regularExpression) {
            _ = r
            return ClaudeModel(family: "sonnet", major: 3, minor: 7)
        }
        if let r = id.range(of: #"claude-(\d+)(?:[-.](\d+))?"#, options: .regularExpression) {
            let text = String(id[r])
            let nums = text.split(whereSeparator: { $0 == "-" || $0 == "." }).compactMap { Int($0) }
            if nums.count >= 2 {
                return ClaudeModel(family: "claude", major: nums[0], minor: nums[1] < 100 ? nums[1] : 0)
            }
        }
        return nil
    }

    private static func anthropicSupportsThinking(_ model: String) -> Bool {
        guard let m = parseClaude(model) else { return false }
        return m.major >= 4 || (m.major == 3 && m.minor >= 7)
    }

    private static func anthropicAdaptive(_ model: String) -> Bool {
        guard let m = parseClaude(model) else { return false }
        return m.major >= 5 || (m.major == 4 && m.minor >= 6)
    }

    private static func anthropicAllowsDisabled(_ model: String) -> Bool {
        guard let m = parseClaude(model) else { return true }
        return m.family != "fable" && m.family != "mythos"
    }

    private static func anthropicExtraHigh(_ model: String) -> Bool {
        guard let m = parseClaude(model) else { return false }
        return m.major >= 5 || (m.major == 4 && m.minor >= 7)
    }

    private static func anthropicLevels(_ model: String) -> [String] {
        let allowsDisabled = anthropicAllowsDisabled(model)
        if !anthropicAdaptive(model) {
            return allowsDisabled ? offLevels : universalLevels
        }
        let extra = anthropicExtraHigh(model)
        if !allowsDisabled {
            return extra ? ["low", "medium", "high", "xhigh", "max"] : ["low", "medium", "high", "max"]
        }
        return extra ? ["off", "low", "medium", "high", "xhigh", "max"] : ["off", "low", "medium", "high", "max"]
    }
}
