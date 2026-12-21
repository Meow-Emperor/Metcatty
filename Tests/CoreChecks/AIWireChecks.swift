// Stage 2 checks: Chat Completions wire codec, providers, base URLs, headers,
// error classification (docs/ai/netcatty-catty-spec.md §4, §5, §11.1).
import Foundation

import MetcattyCore

func events(_ sse: String, _ codec: any AIWireCodec) throws -> [AIStreamEvent] {
    try parseSSE(sse, with: codec)
}

func bodyObject(_ data: Data) throws -> [String: JSONValue] {
    try JSONDecoder().decode(JSONValue.self, from: data).objectValue ?? [:]
}

// MARK: - Chat Completions

/// spec-appendix-protocols.md §1.3: reasoning → text → two parallel tool calls → finish + usage.
func aiWireChatFullSequence() throws {
    let sse = #"""
    data: {"id":"chatcmpl-9","model":"deepseek-v4-flash","choices":[{"index":0,"delta":{"role":"assistant","content":null,"reasoning_content":""},"finish_reason":null}]}

    data: {"id":"chatcmpl-9","choices":[{"index":0,"delta":{"reasoning_content":"先查磁盘，"},"finish_reason":null}]}
    data: {"id":"chatcmpl-9","choices":[{"index":0,"delta":{"reasoning_content":"再查内存，可以并行"},"finish_reason":null}]}
    data: {"id":"chatcmpl-9","choices":[{"index":0,"delta":{"content":"我同时查看"},"finish_reason":null}]}
    data: {"id":"chatcmpl-9","choices":[{"index":0,"delta":{"content":"磁盘和内存。"},"finish_reason":null}]}
    data: {"id":"chatcmpl-9","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_a","type":"function","function":{"name":"terminal_execute","arguments":""}}]},"finish_reason":null}]}
    data: {"id":"chatcmpl-9","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"sessionId\":\"t1\","}}]},"finish_reason":null}]}
    data: {"id":"chatcmpl-9","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"command\":\"df -h\"}"}}]},"finish_reason":null}]}
    data: {"id":"chatcmpl-9","choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"id":"call_b","type":"function","function":{"name":"terminal_execute","arguments":""}}]},"finish_reason":null}]}
    data: {"id":"chatcmpl-9","choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"function":{"arguments":"{\"sessionId\":\"t1\",\"command\":\"free -m\"}"}}]},"finish_reason":null}]}
    data: {"id":"chatcmpl-9","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}
    data: {"id":"chatcmpl-9","choices":[],"usage":{"prompt_tokens":1000,"completion_tokens":88,"total_tokens":1088,"prompt_tokens_details":{"cached_tokens":900},"completion_tokens_details":{"reasoning_tokens":40},"prompt_cache_hit_tokens":900,"prompt_cache_miss_tokens":100}}
    data: [DONE]
    """#
    let ev = try events(sse, ChatCompletionsCodec())
    check(ev.first == .responseStarted(id: "chatcmpl-9", model: "deepseek-v4-flash"))
    check(ev.contains(.reasoningDelta("先查磁盘，", segmentID: nil)))
    check(ev.contains(.chatReasoningContent("再查内存，可以并行")))
    check(ev.contains(.toolCallStart(id: "call_a", name: "terminal_execute")))
    check(ev.contains(.toolCall(id: "call_a", name: "terminal_execute",
                                argumentsJSON: #"{"sessionId":"t1","command":"df -h"}"#, replay: nil)))
    check(ev.contains(.toolCall(id: "call_b", name: "terminal_execute",
                                argumentsJSON: #"{"sessionId":"t1","command":"free -m"}"#, replay: nil)))
    check(ev.last == .finish(.toolCalls, raw: "tool_calls"))
    check(ev.contains(.usage(AIUsage(inputTokens: 1000, cachedInputTokens: 900, outputTokens: 88, reasoningTokens: 40))))

    var acc = AIStreamAccumulator()
    acc.apply(ev)
    let c = acc.completion(replaySource: "s")
    check(c.message.content == "我同时查看磁盘和内存。")
    check(c.message.reasoningContent == "先查磁盘，再查内存，可以并行")
    check(c.message.reasoningText == "先查磁盘，再查内存，可以并行")
    check(c.message.toolCalls?.map(\.id) == ["call_a", "call_b"])
    check(c.finishReason == "tool_calls")
    check(c.usage?.cachedInputTokens == 900)
}

/// §1.6: tolerant tool-call streams from third-party gateways.
func aiWireChatToolCallNormalization() throws {
    // No id, empty placeholders first, arguments before the name, sparse indexes, type "tool_call",
    // tool calls in choices[1], arguments as an object.
    let sse = #"""
    data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":4,"id":"","type":"","function":{"name":"","arguments":"{\"a\":"}}]}}]}
    data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":4,"id":"","type":"tool_call","function":{"name":"run_command","arguments":"1}"}}]}}]}
    data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"type":null,"function":{"name":"read_terminal","arguments":{"lines":5}}}]}}]}
    data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":4,"id":"","function":{"name":"","arguments":""}}]}}]}
    data: {"choices":[{"index":0,"delta":{}},{"index":1,"delta":{"tool_calls":[{"index":0,"id":"call_z","function":{"name":"read_terminal","arguments":"{}"}}]}}]}
    data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}
    """#
    let ev = try events(sse, ChatCompletionsCodec())
    let calls = ev.compactMap { e -> (String, String, String)? in
        if case .toolCall(let id, let name, let args, _) = e { return (id, name, args) }
        return nil
    }
    check(calls.count == 3)
    check(calls.map(\.1) == ["run_command", "read_terminal", "read_terminal"])
    check(calls[0].2 == #"{"a":1}"#)
    check(calls[0].0.hasPrefix("call_") && calls[1].0.hasPrefix("call_") && calls[0].0 != calls[1].0)
    check(calls[1].2.contains("\"lines\":5"))
    check(calls[2].0 == "call_z")
    // finish_reason "stop" with tool calls still means tool calls for the turn.
    var acc = AIStreamAccumulator()
    acc.apply(ev)
    check(acc.completion(replaySource: nil).finishReason == "tool_calls")
}

/// §1.8: an error frame before output throws (retryable by status); after output it is an event.
func aiWireChatErrorFrames() throws {
    var parser = ChatCompletionsCodec().makeParser()
    do {
        _ = try parser.consume(#"{"error":{"message":"Rate limit","type":"rate_limit_exceeded"}}"#)
        check(false)
    } catch let e as AIProviderError {
        check(e.status == 429 && e.isRetryable && e.message == "Rate limit")
    }
    var p2 = ChatCompletionsCodec().makeParser()
    _ = try p2.consume(#"{"choices":[{"index":0,"delta":{"content":"hi"}}]}"#)
    let after = try p2.consume(#"{"error":{"message":"boom","code":"503"}}"#)
    check(after == [.error(AIProviderError(status: 503, message: "boom", body: #"{"error":{"message":"boom","code":"503"}}"#))])
    check(AIProviderError.inferStatus(code: nil, type: "invalid_request_error") == 400)
    check(AIProviderError.inferStatus(code: nil, type: "authentication_error") == 401)
    check(AIProviderError.inferStatus(code: nil, type: "overloaded") == 503)
}

/// Non-streaming body through the same parser (servers that ignore stream:true).
func aiWireChatNonStreaming() throws {
    let ev = try ChatCompletionsCodec().decodeNonStreaming(Data(#"""
    {"id":"x","choices":[{"index":0,"message":{"role":"assistant","content":"磁盘巡检","reasoning_content":"r",
      "tool_calls":[{"id":"c1","type":"function","function":{"name":"read_terminal","arguments":"{}"}}]},"finish_reason":"tool_calls"}],
     "usage":{"prompt_tokens":10,"completion_tokens":2,"prompt_cache_hit_tokens":8}}
    """#.utf8))
    check(ev.contains(.textDelta("磁盘巡检", segmentID: nil)))
    check(ev.contains(.chatReasoningContent("r")))
    check(ev.contains(.toolCall(id: "c1", name: "read_terminal", argumentsJSON: "{}", replay: nil)))
    check(ev.contains(.usage(AIUsage(inputTokens: 10, cachedInputTokens: 8, outputTokens: 2))))
}

/// §1.2 request rules: no tool_choice, stream_options, developer role and
/// max_completion_tokens for reasoning models, sampling params dropped.
func aiWireChatRequestBody() throws {
    let codec = ChatCompletionsCodec()
    let messages = [AIMessage(role: .system, content: "SYS"), AIMessage(role: .user, content: "hi")]
    let tool = AIToolSpec(name: "t", description: "d", parameters: .object(["type": .string("object")]))
    let params = ProviderAdvancedParams(maxTokens: 100, temperature: 0.4, topP: 0.8, frequencyPenalty: 0.1)
    let plain = try bodyObject(codec.body(messages: messages, options: AIRequestOptions(
        model: "deepseek-v4-flash", tools: [tool], stream: true, advanced: params, reasoningEffort: "high")))
    check(plain["tool_choice"] == nil)
    check(plain["stream"] == .bool(true))
    check(plain["stream_options"]?["include_usage"] == .bool(true))
    check(plain["max_tokens"] == .number(100) && plain["temperature"] == .number(0.4) && plain["frequency_penalty"] == .number(0.1))
    check(plain["reasoning_effort"] == .string("high"))
    check(plain["messages"]?.arrayValue?.first?["role"] == .string("system"))
    check(plain["tools"]?.arrayValue?.first?["function"]?["name"] == .string("t"))

    let reasoning = try bodyObject(codec.body(messages: messages, options: AIRequestOptions(
        model: "gpt-5.2", tools: [], stream: false, advanced: params)))
    check(reasoning["messages"]?.arrayValue?.first?["role"] == .string("developer"))
    check(reasoning["max_completion_tokens"] == .number(100) && reasoning["max_tokens"] == nil)
    check(reasoning["temperature"] == nil && reasoning["top_p"] == nil && reasoning["frequency_penalty"] == nil)
    check(reasoning["tools"] == nil && reasoning["stream"] == nil && reasoning["stream_options"] == nil)
    check(!ChatCompletionsCodec.isReasoningModel("gpt-5-chat-latest"))
    check(!ChatCompletionsCodec.isReasoningModel("openai/gpt-5"))
    check(ChatCompletionsCodec.isReasoningModel("o4-mini"))
}

// MARK: - Providers, base URLs, headers (spec-appendix-providers.md §3–§5)

func aiBaseURLNormalization() {
    typealias N = BaseURLNormalizer
    // §4.1 probe URLs
    check(N.probeURL("https://api.deepseek.com/v1/", endpoint: "/models") == "https://api.deepseek.com/v1/models")
    check(N.probeURL("https://api.anthropic.com", endpoint: "/v1/models") == "https://api.anthropic.com/v1/models")
    check(N.probeURL("https://gateway.example/v1", endpoint: "/v1/models") == "https://gateway.example/v1/models")
    check(N.probeURL("https://gateway.example/v1/", endpoint: "/v1/models") == "https://gateway.example/v1/models")
    check(N.probeURL("https://gateway.example/", endpoint: "/v1/models") == "https://gateway.example/v1/models")
    check(N.probeURL("https://ark.cn-beijing.volces.com/api/plan/v3", endpoint: "/models")
        == "https://ark.cn-beijing.volces.com/api/plan/v3/models")
    // §4.2 Anthropic
    check(N.normalizeAnthropic("https://gateway.example/") == "https://gateway.example/v1")
    check(N.normalizeAnthropic("https://gateway.example/v1") == "https://gateway.example/v1")
    check(N.normalizeAnthropic("https://api.anthropic.com") == "https://api.anthropic.com/v1")
    check(N.normalizeAnthropic("https://proxy.example/anthropic") == "https://proxy.example/anthropic")
    check(N.normalizeAnthropic("https://ark.cn-beijing.volces.com/api/plan") == "https://ark.cn-beijing.volces.com/api/plan/v1")
    check(N.normalizeAnthropic("") == "")
    // §4.3 Ollama
    check(N.normalizeOllama("https://ollama.com") == "https://ollama.com/v1")
    check(N.normalizeOllama("https://ollama.com/") == "https://ollama.com/v1")
    check(N.normalizeOllama("https://ollama.com/api") == "https://ollama.com/v1")
    check(N.normalizeOllama("https://ollama.com/v1") == "https://ollama.com/v1")
    check(N.normalizeOllama("http://localhost:11434/v1/") == "http://localhost:11434/v1")
    // diagnosis D-05: pasted endpoints, missing scheme, whitespace
    check(N.cleanUserInput(" https://api.example.com/v1/chat/completions ") == "https://api.example.com/v1")
    check(N.cleanUserInput("api.openai.com/v1") == "https://api.openai.com/v1")
    check(N.cleanUserInput("127.0.0.1:18765/ok/v1") == "http://127.0.0.1:18765/ok/v1")
    check(N.cleanUserInput("localhost:11434/v1/") == "http://localhost:11434/v1")
    check(N.cleanUserInput("192.168.1.5:8000/v1") == "http://192.168.1.5:8000/v1")
    check(N.cleanUserInput("https://api.anthropic.com/v1/messages") == "https://api.anthropic.com/v1")
    check(N.cleanUserInput("https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse")
        == "https://generativelanguage.googleapis.com/v1beta")
    check(N.cleanUserInput("") == "")
}

func aiProviderResolution() {
    // §3: fixed protocol beats saved style; OpenCode Go per model.
    var go = ProviderConfig(providerId: .opencodeGo, style: .google, openaiApi: .chat, defaultModel: "kimi-k3")
    check(go.resolvedStyle() == .openai && go.resolvedOpenAIApi() == .chat)
    check(go.resolvedStyle(modelId: "grok-4.7") == .openai && go.resolvedOpenAIApi(modelId: "grok-4.7") == .responses)
    check(go.resolvedStyle(modelId: "qwen3.8-max") == .anthropic)
    check(go.resolvedStyle(modelId: "gemini-4-argon") == .google)
    check(go.discoveryStyle == .openai)
    go.defaultModel = "gemini-4-argon"
    let goTarget = AIProviderResolver.resolve(go, model: "gemini-4-argon", apiKey: "k", chatSessionId: "s1")
    check(goTarget.baseURL == "https://opencode.ai/inference/go/google/v1beta")
    check(goTarget.codec.url(baseURL: goTarget.baseURL, options: AIRequestOptions(model: "gemini-4-argon"))?.absoluteString
        == "https://opencode.ai/inference/go/google/v1beta/models/gemini-4-argon:streamGenerateContent?alt=sse")
    check(goTarget.headers["x-goog-api-key"] == "k")

    let openai = ProviderConfig(providerId: .openai, openaiApi: .responses)
    check(openai.resolvedStyle() == .openai && openai.resolvedOpenAIApi() == .responses)
    check(ProviderConfig(providerId: .anthropic).resolvedStyle() == .anthropic)
    check(ProviderConfig(providerId: .google).resolvedStyle() == .google)
    check(ProviderConfig(providerId: .deepseek, style: .anthropic).resolvedStyle() == .anthropic)
    check(!AIProviderId.ollama.requiresAPIKey && AIProviderId.deepseek.requiresAPIKey)

    // §3.3 endpoint resolution
    let ollama = AIProviderResolver.resolve(ProviderConfig(providerId: .ollama), model: "llama3", apiKey: nil)
    check(ollama.baseURL == "http://localhost:11434/v1" && ollama.apiKey == "ollama")
    let ollamaCloud = AIProviderResolver.resolve(ProviderConfig(providerId: .ollama, baseURL: "https://ollama.com/api"),
                                                 model: "m", apiKey: "real")
    check(ollamaCloud.baseURL == "https://ollama.com/v1" && ollamaCloud.headers["Authorization"] == "Bearer real")
    let router = AIProviderResolver.resolve(ProviderConfig(providerId: .openrouter, baseURL: ""), model: "m", apiKey: "k")
    check(router.baseURL == "https://openrouter.ai/api/v1")
    let anthropic = AIProviderResolver.resolve(ProviderConfig(providerId: .anthropic, baseURL: "https://api.anthropic.com"),
                                               model: "claude", apiKey: "k")
    check(anthropic.baseURL == "https://api.anthropic.com/v1" && anthropic.isOfficialAnthropic)
    check(anthropic.headers["x-api-key"] == "k" && anthropic.headers["Authorization"] == nil)
    check(anthropic.headers["anthropic-version"] == "2023-06-01")
    let deepseek = AIProviderResolver.resolve(ProviderConfig(providerId: .deepseek, baseURL: "https://api.deepseek.com"),
                                              model: "deepseek-chat", apiKey: nil)
    check(deepseek.baseURL == "https://api.deepseek.com" && deepseek.headers["Authorization"] == nil)
    check(AIProviderResolver.previewURL(ProviderConfig(providerId: .custom, baseURL: "https://x.example/v1/chat/completions"), model: "m")
        == "https://x.example/v1/chat/completions")
    check(AIProviderResolver.previewURL(ProviderConfig(providerId: .anthropic, baseURL: "https://proxy.example/anthropic"), model: "m")
        == "https://proxy.example/anthropic/messages")
}

func aiHeaderRules() throws {
    // §5.2: custom headers override defaults case-insensitively; custom Anthropic hosts get a Bearer too.
    let h = AIHeaders.chatHeaders(style: .anthropic, apiKey: "k", baseURL: "https://proxy.example/v1", storedBaseURL: "",
                                  customHeaders: ["authorization": "Bearer mine"], chatSessionId: nil)
    check(h["authorization"] == "Bearer mine" && h["Authorization"] == nil && h["x-api-key"] == "k")
    let oc = AIHeaders.chatHeaders(style: .openai, apiKey: "k", baseURL: "https://opencode.ai/inference/go/openai/v1",
                                   storedBaseURL: "https://opencode.ai/inference/go/openai/v1", customHeaders: [:], chatSessionId: "sess")
    check(oc["x-opencode-session"] == "sess" && oc["User-Agent"]?.hasPrefix("Metcatty-AI/") == true)
    // §5.3: discovery sends no auth headers without a key.
    check(AIHeaders.discoveryHeaders(style: .anthropic, apiKey: nil, baseURL: "https://api.anthropic.com", customHeaders: [:]).isEmpty)
    check(AIHeaders.discoveryHeaders(style: .google, apiKey: "g", baseURL: "", customHeaders: ["X-Goog-Api-Key": "o"])
        == ["X-Goog-Api-Key": "o"])
    // §5.1 validation
    try check(AIHeaders.validate([("X-Test", "v"), ("", "")]).count == 1)
    for bad: [(name: String, value: String)] in [[("Content-Length", "1")], [("a b", "v")], [("X", "v"), ("x", "w")], [("X", "line\nbreak")]] {
        do { _ = try AIHeaders.validate(bad); check(false) } catch { check(error as? AIHeaders.ValidationError == .invalid) }
    }
}

func aiErrorClassification() {
    func kind(_ e: Error) -> AIErrorInfo.Kind { AIErrorClassifier.classify(e).kind }
    check(kind(AIProviderError(status: 413, message: "too big")) == .requestTooLarge)
    check(kind(AIProviderError(status: 502, message: "bad gateway")) == .gateway)
    check(AIErrorClassifier.classify(AIProviderError(status: 503, message: "x")).retryable)
    check(kind(AIProviderError(status: 200, message: "<!DOCTYPE html><html>…</html>")) == .html)
    check(kind(AIProviderError(status: 401, message: "Invalid API key")) == .auth)
    check(kind(AIProviderError(status: 429, message: "slow down")) == .rateLimit)
    check(kind(URLError(.notConnectedToInternet)) == .network)
    let partial = AICompletion(message: AIMessage(role: .assistant, content: "Partial"))
    let dropped = AIStreamFailure(partial: partial, error: AIProviderError(status: nil, message: "The network connection was lost."),
                                  network: URLError(.networkConnectionLost))
    check(kind(dropped) == .network && AIErrorClassifier.classify(dropped).retryable)
    check(kind(AIStreamFailure(partial: partial, error: AIProviderError(status: 429, message: "slow"))) == .rateLimit)
    check(kind(NSError(domain: "x", code: 1, userInfo: [NSLocalizedDescriptionKey: "HTTP 504: upstream"])) == .gateway)
    check(AIErrorClassifier.sanitize("see /Users/zzz/secret.txt and https://h/x?api_key=abc") == "see <path> and <url-redacted>")
    check(AIClient.isToolsUnsupported(AIProviderError(status: 400, message: "registry.ollama.ai/library/gemma2:latest does not support tools")))
    check(!AIClient.isToolsUnsupported(AIProviderError(status: 500, message: "does not support tools")))
}

func aiReplayFilterAndFold() {
    var assistant = AIMessage(role: .assistant, content: "", toolCalls: [
        AIToolCall(id: "c", function: .init(name: "run_command", arguments: #"{"command":"ls"}"#), replay: .geminiThoughtSignature("sig")),
    ], reasoningContent: "r")
    assistant.replaySource = "a"
    assistant.reasoningParts = [AIReasoningPart(text: "t", replay: .anthropicSignature("s"))]
    let tool = AIMessage(role: .tool, content: "out", toolCallId: "c")
    let kept = AIReplay.filter([assistant, tool], source: "a")
    check(kept[0].toolCalls?.first?.replay == .geminiThoughtSignature("sig") && kept[0].reasoningContent == "r")
    let other = AIReplay.filter([assistant, tool], source: "b")
    check(other[0].toolCalls?.first?.replay == nil && other[0].reasoningContent == nil)
    check(other[0].reasoningParts == [AIReasoningPart(text: "t")])
    let folded = AIReplay.foldToolHistory([AIMessage(role: .user, content: "q"), assistant, tool])
    check(folded.map(\.role) == [.user, .assistant, .user])
    check(folded[1].content?.contains("[tool run_command call]") == true && !folded[1].hasToolCalls)
    check(folded[2].content == "[tool run_command result]\nout")
}

func aiParamsClamping() {
    let p = ProviderAdvancedParams(maxTokens: 0, temperature: 3, topP: -1, frequencyPenalty: 5, presencePenalty: -5,
                                   reasoningEffort: " HIGH ").clamped()
    check(p.maxTokens == nil && p.temperature == 2 && p.topP == 0 && p.frequencyPenalty == 2 && p.presencePenalty == -2)
    check(p.reasoningEffort == "high")
    check(ProviderAdvancedParams(reasoningEffort: "default").effectiveReasoningEffort() == nil)
    check(ProviderAdvancedParams(reasoningEffort: "low").effectiveReasoningEffort(chip: "max") == "max")
}

func aiSSELineRules() {
    check(extractSSEDataPayload("data:{\"a\":1}") == "{\"a\":1}")
    check(extractSSEDataPayload("  data:  x ") == " x")
    check(extractSSEDataPayload("event: message_start") == nil)
    check(extractSSEDataPayload(": keep-alive") == nil)
    check(sseDataPayloads("event: x\ndata: 1\n\ndata: [DONE]\r\ndata:2\r\n") == ["1", "2"])
}

@MainActor
func runAIWireChecks() {
    run("aiWireChatFullSequence", aiWireChatFullSequence)
    run("aiWireChatToolCallNormalization", aiWireChatToolCallNormalization)
    run("aiWireChatErrorFrames", aiWireChatErrorFrames)
    run("aiWireChatNonStreaming", aiWireChatNonStreaming)
    run("aiWireChatRequestBody", aiWireChatRequestBody)
    run("aiBaseURLNormalization", aiBaseURLNormalization)
    run("aiProviderResolution", aiProviderResolution)
    run("aiHeaderRules", aiHeaderRules)
    run("aiErrorClassification", aiErrorClassification)
    run("aiReplayFilterAndFold", aiReplayFilterAndFold)
    run("aiParamsClamping", aiParamsClamping)
    run("aiSSELineRules", aiSSELineRules)
    run("aiWireResponsesChecks", aiWireResponsesChecks)
    run("aiWireAnthropicChecks", aiWireAnthropicChecks)
    run("aiWireGeminiChecks", aiWireGeminiChecks)
}
