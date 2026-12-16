// Metcatty — GPL-3.0-or-later.
// Providers, presets, protocol resolution, base URL normalization and request
// headers (docs/ai/spec-appendix-providers.md §1–§5, §6–§7).
import Foundation

public enum AIProviderId: String, Codable, CaseIterable, Sendable, Identifiable {
    case hualong, openai, anthropic, google, ollama, openrouter
    case opencodeGo = "opencode-go"
    case qwen, deepseek, kimi, zhipu, doubao, mimo, custom

    public var id: String { rawValue }
    public var preset: ProviderPreset { ProviderPreset.all[self]! }
    /// Every provider except Ollama needs an API key (connection probe / discovery rule).
    public var requiresAPIKey: Bool { self != .ollama }
}

public enum ProviderStyle: String, Codable, CaseIterable, Sendable { case openai, anthropic, google }
public enum OpenAIApiFormat: String, Codable, CaseIterable, Sendable { case chat, responses }
public enum FixedModelProtocol: String, Codable, Sendable { case chat, responses, messages, google }

public struct ProviderPreset: Sendable {
    public var name: String
    public var defaultBaseURL: String
    public var modelsEndpoint: String?
    public var defaultModels: [String]
    public var fixedProtocol = false
    public var modelProtocols: [String: FixedModelProtocol] = [:]
    public var protocolBaseURLs: [FixedModelProtocol: String] = [:]

    public static let all: [AIProviderId: ProviderPreset] = [
        .hualong: .init(name: "HuaLongAI", defaultBaseURL: "https://api.hualong.online/v1", modelsEndpoint: "/models",
                        defaultModels: ["deepseek-v4.1-flash"]),
        .openai: .init(name: "OpenAI", defaultBaseURL: "https://api.openai.com/v1", modelsEndpoint: "/models", defaultModels: []),
        .anthropic: .init(name: "Anthropic", defaultBaseURL: "https://api.anthropic.com", modelsEndpoint: "/v1/models", defaultModels: []),
        .google: .init(name: "Google AI", defaultBaseURL: "https://generativelanguage.googleapis.com/v1beta", modelsEndpoint: nil, defaultModels: []),
        .ollama: .init(name: "Ollama", defaultBaseURL: "http://localhost:11434/v1", modelsEndpoint: "/models", defaultModels: []),
        .openrouter: .init(name: "OpenRouter", defaultBaseURL: "https://openrouter.ai/api/v1", modelsEndpoint: "/models", defaultModels: []),
        .opencodeGo: .init(
            name: "OpenCode Go", defaultBaseURL: "https://opencode.ai/inference/go/openai/v1", modelsEndpoint: "/models",
            defaultModels: [
                "deepseek-v4.1-flash", "deepseek-v4-pro", "glm-5.3", "glm-5.3-flash", "glm-5.2", "kimi-k3", "kimi-k3.1-pro",
                "kimi-k2.7-code", "qwen4-max", "qwen3.8-max", "qwen3.8-flash", "qwen3.7-plus", "minimax-m3", "minimax-m3.1-flash",
                "mimo-v2.6-pro", "mimo-v2.6-flash", "grok-4.7", "gpt-5.6-luna", "gpt-6-luna", "claude-haiku-5-5", "gemini-4-argon",
                "longcat-2.0", "step-5-preview", "hy4", "hy3", "beam-free", "iceman-contributor-free", "longcat-2.5-free", "hy4-flash-free",
            ],
            fixedProtocol: true,
            modelProtocols: [
                "grok-4.7": .responses, "gpt-5.6-luna": .responses, "gpt-6-luna": .responses,
                "muse-spark-1.2-contributor": .responses, "muse-spark-1.3-contributor": .responses,
                "claude-haiku-5-5": .messages, "minimax-m3": .messages, "qwen3.8-max": .messages,
                "qwen3.8-flash": .messages, "qwen3.7-plus": .messages, "qwen4-max": .messages,
                "gemini-4-argon": .google,
            ],
            protocolBaseURLs: [
                .chat: "https://opencode.ai/inference/go/openai/v1",
                .responses: "https://opencode.ai/inference/go/openai/v1",
                .messages: "https://opencode.ai/inference/go/anthropic/v1",
                .google: "https://opencode.ai/inference/go/google/v1beta",
            ]
        ),
        .qwen: .init(name: "Qwen", defaultBaseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1", modelsEndpoint: "/models",
                     defaultModels: ["qwen3.7-plus", "qwen3.7-max", "qwen3.6-plus", "qwen3.6-flash", "qwen3.6-max-preview",
                                     "qwen3.5-plus", "qwen3-coder-plus", "qwen3-coder-flash", "qwen-plus", "qwen-plus-latest"]),
        .deepseek: .init(name: "DeepSeek", defaultBaseURL: "https://api.deepseek.com/v1", modelsEndpoint: "/models",
                         defaultModels: ["deepseek-v4-flash", "deepseek-v4-pro", "deepseek-chat", "deepseek-reasoner"]),
        .kimi: .init(name: "Kimi", defaultBaseURL: "https://api.moonshot.ai/v1", modelsEndpoint: "/models",
                     defaultModels: ["kimi-k2.6", "kimi-k2.5", "moonshot-v1-128k", "moonshot-v1-32k", "moonshot-v1-8k"]),
        .zhipu: .init(name: "Zhipu", defaultBaseURL: "https://open.bigmodel.cn/api/paas/v4", modelsEndpoint: "/models",
                      defaultModels: ["glm-5.1", "glm-5", "glm-5-turbo", "glm-4.7", "glm-4.7-flash", "glm-4.6", "glm-4.5", "glm-4.5-air"]),
        .doubao: .init(name: "Doubao", defaultBaseURL: "https://ark.cn-beijing.volces.com/api/v3", modelsEndpoint: "/models",
                       defaultModels: ["doubao-seed-2-0-pro-260215", "doubao-seed-2-0-lite-260215",
                                       "doubao-seed-2-0-mini-260215", "doubao-seed-2-0-code-preview-260215"]),
        .mimo: .init(name: "Xiaomi MiMo", defaultBaseURL: "https://api.xiaomimimo.com/v1", modelsEndpoint: "/models",
                     defaultModels: ["mimo-v2.5-pro", "mimo-v2.5"]),
        .custom: .init(name: "Custom", defaultBaseURL: "", modelsEndpoint: nil, defaultModels: []),
    ]
}

/// One configured provider instance. Secrets (API key, custom header values)
/// live in the Keychain; `customHeaderNames` only lists the header names.
public struct ProviderConfig: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var providerId: AIProviderId
    public var name: String
    public var style: ProviderStyle?
    public var openaiApi: OpenAIApiFormat?
    public var baseURL: String?
    public var defaultModel: String?
    public var customHeaderNames: [String]?
    public var enabled: Bool
    public var skipTLSVerify: Bool?
    public var contextWindow: Int?
    public var modelContextWindows: [String: Int]?
    public var advancedParams: ProviderAdvancedParams?
    /// Metcatty: "model supports tool calling" switch (§1.10), default on.
    public var toolsEnabled: Bool?

    public init(id: String = UUID().uuidString, providerId: AIProviderId, name: String? = nil, style: ProviderStyle? = nil,
                openaiApi: OpenAIApiFormat? = nil, baseURL: String? = nil, defaultModel: String? = nil, enabled: Bool = true) {
        self.id = id; self.providerId = providerId; self.name = name ?? providerId.preset.name
        self.style = style; self.openaiApi = openaiApi; self.baseURL = baseURL; self.defaultModel = defaultModel
        self.enabled = enabled
    }

    /// `resolveProviderModelProtocol`: only for presets with fixed protocols.
    public func fixedProtocol(modelId: String? = nil) -> FixedModelProtocol? {
        let preset = providerId.preset
        guard preset.fixedProtocol else { return nil }
        if let m = modelId ?? defaultModel, !m.isEmpty, let p = preset.modelProtocols[m] { return p }
        return .chat
    }

    /// `resolveProviderStyle`: fixed protocol > saved style > provider default.
    public func resolvedStyle(modelId: String? = nil) -> ProviderStyle {
        switch fixedProtocol(modelId: modelId) {
        case .messages?: return .anthropic
        case .google?: return .google
        case .some: return .openai
        case nil: break
        }
        if let style { return style }
        switch providerId {
        case .anthropic: return .anthropic
        case .google: return .google
        default: return .openai
        }
    }

    /// `resolveOpenAIApi`.
    public func resolvedOpenAIApi(modelId: String? = nil) -> OpenAIApiFormat {
        if let p = fixedProtocol(modelId: modelId) { return p == .responses ? .responses : .chat }
        return openaiApi == .responses ? .responses : .chat
    }

    /// Model discovery always uses the OpenAI-compatible prefix for fixed-protocol presets.
    public var discoveryStyle: ProviderStyle {
        providerId.preset.fixedProtocol ? .openai : resolvedStyle()
    }
}

// MARK: - Base URLs (§4)

public enum BaseURLNormalizer {
    public static func stripTrailingSlashes(_ url: String) -> String {
        var s = url.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// Endpoint suffixes users paste by mistake (diagnosis D-05).
    static let pastedEndpointSuffixes = ["/chat/completions", "/responses", "/messages"]

    /// Cleans what the user typed: whitespace, missing scheme (http for
    /// localhost / private addresses, https otherwise), a pasted full endpoint
    /// URL and trailing slashes.
    public static func cleanUserInput(_ raw: String) -> String {
        var s = stripTrailingSlashes(raw)
        guard !s.isEmpty else { return s }
        if !s.contains("://") {
            s = (isLocalHost(s) ? "http://" : "https://") + s
        }
        for suffix in pastedEndpointSuffixes where s.lowercased().hasSuffix(suffix) {
            s.removeLast(suffix.count)
            break
        }
        // Gemini: ".../models/<model>:streamGenerateContent" pasted whole.
        if let range = s.range(of: "/models/", options: [.caseInsensitive, .backwards]),
           s[range.upperBound...].contains(":") {
            s = String(s[..<range.lowerBound])
        }
        return stripTrailingSlashes(s)
    }

    static func isLocalHost(_ hostAndRest: String) -> Bool {
        let host = hostAndRest.split(separator: "/").first.map(String.init)?
            .split(separator: ":").first.map(String.init)?.lowercased() ?? ""
        if host == "localhost" || host.hasSuffix(".local") || host == "[::1]" { return true }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 127 || parts[0] == 10 || (parts[0] == 192 && parts[1] == 168)
            || (parts[0] == 172 && (16...31).contains(parts[1]))
    }

    /// `anthropicBaseIncludesV1` / `isBareOriginBaseURL` / `normalizeAnthropicSdkBaseURL`.
    public static func normalizeAnthropic(_ baseURL: String) -> String {
        let trimmed = stripTrailingSlashes(baseURL)
        guard !trimmed.isEmpty else { return trimmed }
        if trimmed.lowercased().hasSuffix("/v1") { return trimmed }
        if trimmed == "https://ark.cn-beijing.volces.com/api/plan" { return trimmed + "/v1" }
        return isBareOrigin(trimmed) ? trimmed + "/v1" : trimmed
    }

    public static func isBareOrigin(_ baseURL: String) -> Bool {
        let trimmed = stripTrailingSlashes(baseURL)
        guard !trimmed.isEmpty else { return false }
        if let c = URLComponents(string: trimmed), c.scheme != nil, c.host != nil {
            return c.path.isEmpty || c.path == "/"
        }
        if !trimmed.contains("/") { return true }
        return trimmed.range(of: "^[a-z][a-z0-9+.-]*://[^/]+$", options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// `normalizeOllamaSdkBaseURL`.
    public static func normalizeOllama(_ baseURL: String) -> String {
        let trimmed = stripTrailingSlashes(baseURL)
        if trimmed.range(of: "^https?://ollama\\.com$", options: [.regularExpression, .caseInsensitive]) != nil {
            return trimmed + "/v1"
        }
        if trimmed.range(of: "^https?://ollama\\.com/api$", options: [.regularExpression, .caseInsensitive]) != nil {
            return String(trimmed.dropLast(4)) + "/v1"
        }
        return trimmed.isEmpty ? baseURL : trimmed
    }

    /// `buildProviderProbeUrl`: avoids a doubled "/v1".
    public static func probeURL(_ baseURL: String, endpoint: String) -> String {
        let base = stripTrailingSlashes(baseURL)
        var path = endpoint.hasPrefix("/") ? endpoint : "/" + endpoint
        if base.lowercased().hasSuffix("/v1"),
           path.range(of: "^/v1(/|$)", options: [.regularExpression, .caseInsensitive]) != nil {
            path = String(path.dropFirst(3))
            if path.isEmpty { path = "/" }
        }
        return base + (path.hasPrefix("/") ? path : "/" + path)
    }
}

// MARK: - Resolved request target (§3.3, §4.5, §5.2)

public struct AIRequestTarget: Sendable {
    public var style: ProviderStyle
    public var openaiApi: OpenAIApiFormat
    /// Normalized base URL the codec appends its path to.
    public var baseURL: String
    public var apiKey: String?
    public var headers: [String: String]
    public var skipTLSVerify: Bool
    public var model: String

    /// Identifies where replay data came from (§5.1).
    public var replaySource: String { "\(style.rawValue)|\(openaiApi.rawValue)|\(baseURL)|\(model)" }

    public var codec: any AIWireCodec { AIWireCodecs.codec(style: style, api: openaiApi) }

    public var isOfficialAnthropic: Bool {
        style == .anthropic && URLComponents(string: baseURL)?.host?.lowercased() == "api.anthropic.com"
    }
}

/// Codec lookup. The Responses / Anthropic / Gemini codecs register themselves here.
public enum AIWireCodecs {
    public static func codec(style: ProviderStyle, api: OpenAIApiFormat) -> any AIWireCodec {
        switch style {
        case .openai: api == .responses ? ResponsesCodec() : ChatCompletionsCodec()
        case .anthropic: AnthropicCodec()
        case .google: GeminiCodec()
        }
    }
}

public enum AIProviderResolver {
    /// `resolveProviderEndpoint` + header merge, in Netcatty's order.
    public static func resolve(
        _ config: ProviderConfig, model: String, apiKey: String?, customHeaders: [String: String] = [:],
        chatSessionId: String? = nil
    ) -> AIRequestTarget {
        let style = config.resolvedStyle(modelId: model)
        let api = config.resolvedOpenAIApi(modelId: model)
        let stored = BaseURLNormalizer.cleanUserInput(config.baseURL ?? "")
        var baseURL = stored
        var key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        if key?.isEmpty == true { key = nil }
        if let fixed = config.fixedProtocol(modelId: model), let url = config.providerId.preset.protocolBaseURLs[fixed] {
            baseURL = url                                                       // ① fixed protocol prefix
        }
        if config.providerId == .ollama {
            baseURL = BaseURLNormalizer.normalizeOllama(baseURL.isEmpty ? "http://localhost:11434/v1" : baseURL)  // ②
            if style == .openai, key == nil { key = "ollama" }                  // ③
        } else if config.providerId == .openrouter, baseURL.isEmpty {
            baseURL = "https://openrouter.ai/api/v1"                            // ④
        }
        if baseURL.isEmpty { baseURL = config.providerId.preset.defaultBaseURL }
        if baseURL.isEmpty {
            baseURL = switch style {
            case .openai: "https://api.openai.com/v1"
            case .anthropic: "https://api.anthropic.com"
            case .google: "https://generativelanguage.googleapis.com/v1beta"
            }
        }
        if style == .anthropic { baseURL = BaseURLNormalizer.normalizeAnthropic(baseURL) }  // ⑤
        let headers = AIHeaders.chatHeaders(
            style: style, apiKey: key, baseURL: baseURL, storedBaseURL: stored, customHeaders: customHeaders,
            chatSessionId: chatSessionId)
        return AIRequestTarget(style: style, openaiApi: api, baseURL: baseURL, apiKey: key, headers: headers,
                               skipTLSVerify: config.skipTLSVerify ?? false, model: model)
    }

    /// The URL the next chat request goes to (settings preview).
    public static func previewURL(_ config: ProviderConfig, model: String) -> String {
        let target = resolve(config, model: model, apiKey: nil)
        let options = AIRequestOptions(model: model.isEmpty ? "<model>" : model)
        return target.codec.url(baseURL: target.baseURL, options: options)?.absoluteString ?? target.baseURL
    }
}

// MARK: - Headers (§5)

public enum AIHeaders {
    public enum ValidationError: Error, LocalizedError, Equatable {
        case invalid
        public var errorDescription: String? { String(localized: "Invalid or duplicate HTTP header") }
    }

    /// `parseProviderHeaderRows`.
    public static func validate(_ rows: [(name: String, value: String)]) throws -> [(String, String)] {
        var seen = Set<String>()
        var out: [(String, String)] = []
        for row in rows {
            if row.name.isEmpty && row.value.isEmpty { continue }
            let name = row.name.trimmingCharacters(in: .whitespaces)
            let lower = name.lowercased()
            let validName = !name.isEmpty
                && name.range(of: "^[!#$%&'*+.^_`|~0-9A-Za-z-]+$", options: .regularExpression) != nil
            let validValue = row.value.unicodeScalars.allSatisfy { s in
                s == "\t" || (0x20...0x7E).contains(s.value) || (0x80...0xFF).contains(s.value)
            }
            guard validName, validValue, lower != "content-length", lower != "transfer-encoding", !seen.contains(lower) else {
                throw ValidationError.invalid
            }
            seen.insert(lower)
            out.append((name, row.value))
        }
        return out
    }

    static func isCustomAnthropicHost(_ baseURL: String) -> Bool {
        guard let host = URLComponents(string: baseURL)?.host?.lowercased(), !host.isEmpty else { return false }
        return host != "api.anthropic.com"
    }

    static func isOpencode(_ baseURL: String) -> Bool {
        guard let host = URLComponents(string: baseURL)?.host?.lowercased() else { return false }
        return host == "opencode.ai" || host.hasSuffix(".opencode.ai")
    }

    /// Chat request headers: protocol defaults → OpenCode extras → custom headers last (case-insensitive override).
    public static func chatHeaders(
        style: ProviderStyle, apiKey: String?, baseURL: String, storedBaseURL: String,
        customHeaders: [String: String], chatSessionId: String?
    ) -> [String: String] {
        var h: [String: String] = [:]
        func set(_ k: String, _ v: String) {
            for existing in h.keys where existing.lowercased() == k.lowercased() { h.removeValue(forKey: existing) }
            h[k] = v
        }
        let customLower = Set(customHeaders.keys.map { $0.lowercased() })
        switch style {
        case .openai:
            if let apiKey { set("Authorization", "Bearer \(apiKey)") }
        case .anthropic:
            if let apiKey {
                if isCustomAnthropicHost(baseURL) { set("Authorization", "Bearer \(apiKey)") }
                set("x-api-key", apiKey)
            }
            set("anthropic-version", "2023-06-01")
        case .google:
            if let apiKey { set("x-goog-api-key", apiKey) }
        }
        set("Content-Type", "application/json")
        set("Accept", "text/event-stream, application/json")
        if isOpencode(storedBaseURL) {
            if !customLower.contains("x-opencode-session"), let sid = chatSessionId, !sid.isEmpty { set("x-opencode-session", sid) }
            if !customLower.contains("user-agent") { set("User-Agent", "Metcatty-AI/1.0") }
        }
        for (k, v) in customHeaders { set(k, v) }
        return h
    }

    /// Discovery / connection-test headers: no auth at all without a key, no OpenCode extras.
    public static func discoveryHeaders(
        style: ProviderStyle, apiKey: String?, baseURL: String, customHeaders: [String: String]
    ) -> [String: String] {
        var h: [String: String] = [:]
        if let apiKey, !apiKey.isEmpty {
            switch style {
            case .anthropic:
                h["x-api-key"] = apiKey
                if isCustomAnthropicHost(baseURL) { h["Authorization"] = "Bearer \(apiKey)" }
                h["anthropic-version"] = "2023-06-01"
            case .google:
                h["x-goog-api-key"] = apiKey
            case .openai:
                h["Authorization"] = "Bearer \(apiKey)"
            }
        }
        let overridden = Set(customHeaders.keys.map { $0.lowercased() })
        h = h.filter { !overridden.contains($0.key.lowercased()) }
        for (k, v) in customHeaders { h[k] = v }
        return h
    }
}
