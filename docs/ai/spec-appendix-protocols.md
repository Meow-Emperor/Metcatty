# 规格附录 B：Catty Agent 线协议（Wire Protocols）

> 适用范围：Swift 端用 `URLSession` 手写 HTTP + SSE，复刻 Netcatty Catty Agent 通过 Vercel AI SDK v7（`@ai-sdk/openai` / `@ai-sdk/anthropic` / `@ai-sdk/google`）发出的请求与流解析行为。
>
> **证据等级标注**（每条结论都注明其一）：
> - 【源码】可直接证实，附 `相对路径:行号`。两类来源：① Netcatty 源码或测试（根：`/Users/zzz/Desktop/mycode/Netcatty/Netcatty`），路径直接写相对路径；② Vercel AI SDK 源码，路径写成 `@ai-sdk/<包>@<版本>/src/...:行号` 或 `ai@<版本>/src/...`（在同一小节已写明前缀时可省略前缀）。Netcatty 本地仓库**没有 `node_modules`**，SDK 源码取自 unpkg 上与 `package-lock.json` **同版本**的发布包（发布包自带 `src/`），行号以该版本为准。
> - 【官方文档】依据官方 API 文档或 unpkg 页面链接，附 URL。部分早期写成的小节用 unpkg 链接 + 【官方文档】标注 SDK 源码，含义与②相同。
> - 【未确认】两者都无法证实，移植时需抓包核对。
>
> **关于 SDK 行为的取证**：Netcatty 的 `package-lock.json` 锁定 `ai@7.0.2`（`package-lock.json:9745-9746`）、`@ai-sdk/openai@4.0.11`（`:238-239`）、`@ai-sdk/anthropic@4.0.0`（`:186-187`）、`@ai-sdk/google@4.0.0`（`:221-222`）、`@ai-sdk/provider-utils@5.0.0`（`:300-301`）、`@ai-sdk/provider@4.0.0`（`:287-288`）。这些版本发布到 npm 的包里带有 `src/`，本文直接阅读 unpkg 上**同版本**的源码来确认 SDK 生成的线上字段，标为【官方文档】并附 unpkg URL（例如 `https://unpkg.com/@ai-sdk/openai@4.0.11/src/chat/openai-chat-language-model.ts`）。这比 API 文档更贴近 Netcatty 实际发出的请求；但它仍是 SDK 源码而不是抓包结果，网关的实际行为以抓包为准。
>
> 配置层（provider、baseURL、请求头、TLS）见 `docs/ai/spec-appendix-providers.md`。

## 目录

- 0 公共部分：0.1 传输层｜0.2 Catty 传给 SDK 的参数｜0.3 消息模型｜0.4 HTTP 层错误与“200 但不是 SSE”｜0.5 SDK 自动重试
- 1 OpenAI Chat Completions：1.1 端点与请求头｜1.2 完整多轮请求｜1.3 SSE 与解析｜1.4 工具结果回传与配对修复｜1.5 DeepSeek 缓存用量｜1.6 工具调用流容错｜1.7 解析状态机与 finish_reason｜1.8 流内错误｜1.9 图片/附件｜1.10 不支持工具时的降级
- 2 OpenAI Responses：2.1–2.6（原有）｜2.7 SDK 请求规则与完整多轮示例｜2.8 完整 SSE 序列与解析状态机｜2.9 结束原因｜2.10 流内错误｜2.11 图片/附件｜2.12 降级
- 3 Anthropic Messages：3.1–3.5（原有）｜3.6 SDK 请求规则与完整多轮示例｜3.7 完整 SSE 序列与解析状态机｜3.8 stop_reason｜3.9 流内错误｜3.10 图片/附件｜3.11 降级
- 4 Google Gemini：4.1–4.5（原有）｜4.6 SDK 请求规则与完整多轮示例｜4.7 完整 SSE 序列与解析状态机｜4.8 finishReason｜4.9 流内错误与 promptFeedback｜4.10 图片/附件｜4.11 降级
- 5 推理内容回传与思考深度｜6 Prompt Cache｜7 错误分类与重试
- 8 Swift 实现提示：8.1–8.4（原有）｜**8.5 统一流事件模型 `AIStreamEvent`**｜**8.6 非流式请求（标题、压缩、连接测试、模型列表）**｜**8.7 多轮消息序列化规则**｜**8.8 Swift Codable 类型草案**
- 附：“未确认”事项汇总（已逐条更新结论）

---

## 0. 公共部分

### 0.1 传输层：Netcatty 实际如何收发 SSE

1. 流式判定【源码】`infrastructure/ai/sdk/providers.ts:84-105`：URL 路径以 `:streamGenerateContent` 结尾且 query `alt=sse`（Google）→ 流式；否则看 JSON body 的 `"stream": true`（OpenAI / Anthropic）。
2. 主进程发 `POST`，`res.setEncoding("utf8")` 做**连续** UTF-8 解码（避免多字节字符被 chunk 切断）【源码】`electron/bridges/aiBridge.cjs:743-763`。
3. 按 `\n` 切行，每行调用 `extractSseDataPayload`，**只转发 `data:` 行的 payload**，`event:`、`id:`、`:` 注释、空行全部丢弃；流结束时把残余缓冲也按同规则处理一次【源码】`electron/bridges/aiBridge.cjs:831-858`。
4. `extractSseDataPayload` 规则【源码】`electron/bridges/ai/sseDataLine.cjs:12-17`：
   ```js
   const trimmed = typeof line === "string" ? line.trim() : "";
   if (!trimmed.startsWith("data:")) return null;
   const payload = trimmed.slice("data:".length);
   return payload.startsWith(" ") ? payload.slice(1) : payload;
   ```
   ——兼容 `data:{json}`（无空格，AxonHub 0.9 等代理，issue #3020）。**每个 `data:` 行被当作独立事件**，不做多行 data 拼接。
5. Renderer 侧对每个 payload：先做工具调用归一化（§1.6）→ DeepSeek 缓存字段归一化（§1.5）→ 抓取 `reasoning_content`（§5.2）→ 重新包装成 `data: ${payload}\n\n` 交给 SDK 解析【源码】`infrastructure/ai/sdk/providers.ts:570-583`。`[DONE]` 原样透传（`providers.ts:172`）。
6. 非 2xx：主进程读取错误体（上限 64KB），抽取 `parsed?.error?.message || parsed?.message || parsed?.detail || errorBody.slice(0, 500)`，发出 `HTTP ${statusCode}: ${errorDetail}` 流错误；Renderer 构造同状态码的 JSON `{"error":{"message": ...}}` 响应交给 SDK【源码】`electron/bridges/aiBridge.cjs:767-804`、`infrastructure/ai/sdk/providers.ts:644-658`。
7. 连接建立前失败（DNS、代理、白名单）→ Renderer 合成 **HTTP 502**，body `{"error":{"message": result.error || 'Stream request failed'}}`；若是用户取消则抛 `AbortError`，不当作错误【源码】`infrastructure/ai/sdk/providers.ts:628-642`。

> **对 Swift 的直接后果**：Anthropic 与 OpenAI Responses 的事件类型必须用 data JSON 内的 `"type"` 字段判别（Netcatty 本身就是这样工作的，因为 `event:` 行被丢掉了）。

### 0.2 Catty 发给 SDK 的参数（决定线上出现哪些字段）

`streamText({...})` 调用【源码】`infrastructure/ai/harness/turnDrivers/cattyStreamProcessor.ts:185-290`：

| 参数 | 值 | 线上效果 |
|---|---|---|
| `messages` | `buildCattySdkMessages()` 结果，经 `prepareCattyMessagesForStream` 与 prompt-cache 预处理 | 各协议的消息数组 |
| `instructions` | system prompt（字符串；Anthropic 官方端点时拆成两段 system 消息，§6） | Chat: system 消息；Anthropic: `system`；Gemini: `systemInstruction`；Responses: 见 §2 |
| `tools` | Catty 工具集（JSON Schema） | 各协议的工具定义 |
| `toolChoice` | **未传** | 线上**不发送** `tool_choice`：Chat 的 `prepareChatTools` 在 `toolChoice == null` 时返回 `toolChoice: undefined`；`tools` 为空数组时连 `tools` 也省略【官方文档】[openai-chat-prepare-tools.ts](https://unpkg.com/@ai-sdk/openai@4.0.11/src/chat/openai-chat-prepare-tools.ts "toolChoice 为空时返回 undefined；tools 为空数组改为 undefined")。省略即各 API 的默认 `auto` |
| `maxOutputTokens` | 仅 `advancedParams.maxTokens != null` | 见各协议 |
| `temperature` / `topP` / `frequencyPenalty` / `presencePenalty` | 仅非空时 | 见各协议 |
| `providerOptions` | `applyResponsesApiStatelessStoreOption(buildCattyReasoningProviderOptions(...))` | 推理参数、Responses 的 `store:false` + `include` |
| `include` | `{ rawChunks: true }` | 让 Catty 拿到原始 chunk 抓 `reasoning_content` |
| `maxRetries` | **未传** → SDK 默认 **2 次**重试，初始延迟 2000 ms、倍数 2 | SDK 内部重试，见 §0.5、§7.5【官方文档】[prepare-retries.ts](https://unpkg.com/ai@7.0.2/src/util/prepare-retries.ts "maxRetries ?? 2") |
| `stopWhen` | `isStepCount(maxIterations)`，默认 200 步 | 多步工具循环上限（`infrastructure/ai/types.ts:465`） |
| `timeout` | `buildCattyStreamTimeouts(...)` | §7.4 |

### 0.3 Catty 的消息模型（协议无关的中间表示）

`buildCattySdkMessages`【源码】`infrastructure/ai/harness/turnDrivers/cattyMessageBuilder.ts:213-459` 产出的消息序列：

- 若有上下文压缩摘要，最前面插入两条（`cattyMessageBuilder.ts:250-259`）：
  - user：`` `[Previous conversation summary]\n\n${summary}\n\n[Continue with the recent messages below.]` ``
  - assistant：`'I understand the previous conversation summary and will continue from the recent messages.'`
- user：文本，或 `[{type:'text'}, {type:'file', data: base64, mediaType, filename?}]`（图片附件不带 filename）（`cattyMessageBuilder.ts:429-452`）。
- assistant：内容部件按顺序 `reasoning*` → `text?` → `tool-call*`；只有 text 时折叠成字符串（`aiChatStreamingSupport.ts:247`）。`tool-call.input` 为参数对象（敏感信息先脱敏）。
- tool：`[{type:'tool-result', toolCallId, toolName(缺失时 'unknown'), output:{type:'text', value}}]`（`cattyMessageBuilder.ts:398-424`）。
- 发送前 `prepareCattyMessagesForStream`：`pruneMessages({ reasoning: preserveReasoning ? 'none' : 'all', emptyMessages: 'remove' })`；`preserveReasoning = (Responses 且 store:false) || style==='anthropic'`；即 **Chat Completions 与 Gemini 的 SDK 级 reasoning 部件会被剥离**（Chat 改走 `reasoning_content` 体注入，§5.2）【源码】`infrastructure/ai/harness/cattyRuntime.ts:274-292`、`cattyTurnDriver.ts:371-382`。
- 结果为空时拒绝发送：`'Invalid prompt: Catty refused an empty messages array (#4102).'`（`cattyStreamProcessor.ts:174-176`）。
- 孤立 UTF-16 代理项替换为 U+FFFD（`providers.ts:752-758`，测试 `providersBridgeFetch.test.ts:1350-1427`）。Swift `String` 本身不能含孤立代理项，但**解析**含 `\udXXX` 的 JSON（例如工具输出）时要容错。

### 0.4 HTTP 层错误与“HTTP 200 但响应体不是 SSE”

四个协议共用同一条传输路径，所以以下行为对四个协议都成立：

| 情况 | Netcatty 实际行为 | 证据 | Swift 建议 |
|---|---|---|---|
| 非 2xx | 主进程读错误体（≤64KB），抽 `error.message` / `message` / `detail` / 前 500 字符，发 `HTTP ${status}: ${detail}` 流错误；Renderer 再构造 `{"error":{"message":detail}}` 交给 SDK，SDK 抛 `APICallError`（带状态码） | 【源码】`electron/bridges/aiBridge.cjs:767-804`、`infrastructure/ai/sdk/providers.ts:644-658` | 同样抽取，文案用 `HTTP \(status): \(detail)`，便于 §7.1 正则提取状态码 |
| 连接建立前失败 | 合成 **502**；用户取消则为 `AbortError` | 【源码】`providers.ts:628-642` | 映射为 `.network`；取消映射为 `.cancelled` |
| **HTTP 200 + 纯 JSON 错误体**（例如网关返回 `{"error":{...}}` 且不带 `data:` 前缀） | 主进程**只转发 `data:` 行**，这种响应体被整段丢弃；SDK 收到空流，最终 `finishReason = other` 且没有任何内容，界面上就是一条空回复 | 【源码】`aiBridge.cjs:831-858`（只处理 `extractSseDataPayload` 非空的行） | **不要照搬**。收到 200 后先看 `Content-Type`：不是 `text/event-stream` 时按普通 JSON 读完整体；若顶层有 `error`（或 Anthropic 的 `{"type":"error"}`）就按 HTTP 错误处理（状态码按 §1.8 的 `getStatusCode` 规则推断），否则报“响应格式不是 SSE” |
| HTTP 200 + SSE，流里出现 error 帧 | 各协议不同，见 §1.8、§2.10、§3.9、§4.9 | — | 统一转成 `AIStreamEvent.error`（§8.5） |
| 非流式请求（标题生成等）HTTP 200 + error JSON | SDK 用响应 schema 校验失败，报类型校验错误，被 `classifyError` 归为“解析失败” | 【官方文档】`createJsonResponseHandler`（[openai-chat-language-model.ts](https://unpkg.com/@ai-sdk/openai@4.0.11/src/chat/openai-chat-language-model.ts "doGenerate 用 createJsonResponseHandler(openaiChatResponseSchema) 解析")）；【源码】`infrastructure/ai/errorClassifier.ts:123-134` | 先检查顶层 `error` 再解码（对应 diagnosis D-01） |

### 0.5 SDK 自动重试（Catty 主对话实际生效的部分）

- `streamText` 未传 `maxRetries` → 默认 2【官方文档】[prepare-retries.ts](https://unpkg.com/ai@7.0.2/src/util/prepare-retries.ts "maxRetriesResult = maxRetries ?? 2")。
- 退避：初始 2000 ms，每次 ×2（2 s、4 s）；若响应头有 `retry-after-ms` 或 `retry-after`，且换算后在 0–60 s 内（或小于指数退避值），用响应头的值；用户取消不重试【官方文档】[retry-with-exponential-backoff.ts](https://unpkg.com/ai@7.0.2/src/util/retry-with-exponential-backoff.ts "maxRetries=2, initialDelayInMs=2000, backoffFactor=2；尊重 retry-after-ms / retry-after（0–60s）")。
- 哪些错误会重试：`APICallError.isRetryable` 为 true，默认规则是状态码 408、409、429 或 ≥500【官方文档】[api-call-error.ts](https://unpkg.com/@ai-sdk/provider@4.0.0/src/errors/api-call-error.ts "isRetryable = 408 || 409 || 429 || >= 500")。因此 Netcatty 合成的 502（连接失败）也会被 SDK 重试 2 次。
- **重试只发生在拿到流之前**：每一步（step）里，`retry(...)` 包住的是返回流对象的 `streamLanguageModelCall(...)`【官方文档】[stream-text.ts](https://unpkg.com/ai@7.0.2/src/generate-text/stream-text.ts "每个 step 内 prepareRetries 后 retry(async () => streamLanguageModelCall(...))")，也就是 HTTP 状态码错误，以及各 SDK 在“首个输出之前”主动抛出的流错误（OpenAI 的 `throwIfOpenAIStreamErrorBeforeOutput`，§1.8；Anthropic 首块 error，§3.7）。流已经开始输出后再出错，不会重试，只会产生一个 error 部件。多步工具循环中每一步各自有 2 次重试额度。
- Swift 建议：照此实现——只在**尚未向 UI 发出任何增量**时重试，最多 2 次，2 s / 4 s，尊重 `Retry-After(-ms)`（上限 60 s），取消立即停止。

---

## 1. OpenAI Chat Completions（style=`openai`，openaiApi=`chat`，默认）

适用：openai、hualong、ollama、openrouter、qwen、deepseek、kimi、zhipu、doubao、mimo、custom（默认）、opencode-go 的非特例模型。

### 1.1 端点与请求头

- `POST {baseURL}/chat/completions`【源码】`infrastructure/ai/sdkProviders.test.ts:368`。baseURL 规则见附录 A §3.3/§4。
- `Authorization: Bearer <apiKey>`、`Content-Type: application/json`；自定义头最后覆盖（附录 A §5.2：① SDK 认证头 → ② 用户自定义头 + OpenCode 附加头（`x-opencode-session`、`User-Agent`）→ ③ 主进程用解密后的自定义头大小写不敏感地再覆盖一次 → ④ `content-length`）。
- 流式与非流式同一个端点，区别只在 body 的 `"stream": true`（Netcatty 主进程据此决定走 SSE 通道，`providers.ts:96-101`）。
- 参考：[OpenAI Chat API](https://platform.openai.com/docs/api-reference/chat-streaming "OpenAI Chat Completions 创建接口与流式分块对象参考")。

### 1.2 请求 JSON：完整多轮示例

场景：system → user → assistant（推理 + 两个并行工具调用）→ 两条工具结果 → 下一轮 user（带图片）。模型为 DeepSeek V4（SDK 不把它当作 OpenAI 推理模型，所以保留 `temperature`/`top_p`、使用 `max_tokens` 与 `system` 角色）。

```jsonc
{
  "model": "deepseek-v4-flash",
  "messages": [
    { "role": "system", "content": "<Catty system prompt>" },                      // 见下方“system 角色”
    { "role": "user", "content": "看看磁盘和内存" },                                 // 单个文本部件 → 字符串【官方文档】convert-to-openai-chat-messages.ts
    { "role": "assistant",
      "content": null,                                                             // 有 tool_calls 且无文本时 SDK 发 null（不是 ""）【官方文档】同上
      "reasoning_content": "先查磁盘，再查内存，可以并行",                          // Netcatty 在 body 层注入，§5.2【源码】providerContinuation.ts:368-410
      "tool_calls": [
        { "id": "call_a", "type": "function",
          "function": { "name": "terminal_execute", "arguments": "{\"sessionId\":\"t1\",\"command\":\"df -h\"}" } },
        { "id": "call_b", "type": "function",
          "function": { "name": "terminal_execute", "arguments": "{\"sessionId\":\"t1\",\"command\":\"free -m\"}" } } ] },
                                                                                   // arguments = JSON.stringify(input ?? {})【官方文档】同上
    { "role": "tool", "tool_call_id": "call_a", "content": "{\"ok\":true,\"output\":\"/dev/sda1 40G 12G ...\"}" },
    { "role": "tool", "tool_call_id": "call_b", "content": "{\"ok\":true,\"output\":\"Mem: 3936 1200 ...\"}" },
                                                                                   // 每个结果一条 tool 消息，顺序与 tool_calls 一致【源码】providersBridgeFetch.test.ts:1322-1324
    { "role": "assistant", "content": "磁盘 30% 已用，内存充足。",
      "reasoning_content": "两个结果都正常" },                                    // 紧跟 tool 之后的 assistant 也注入（§5.2 判定条件）
    { "role": "user", "content": [                                                 // 多部件 → 数组【源码】sdkProviders.test.ts:369-372
        { "type": "text", "text": "这张截图里的报错是什么？" },
        { "type": "image_url", "image_url": { "url": "data:image/png;base64,iVBORw0KGgo=" } } ] }
  ],
  "tools": [
    { "type": "function",
      "function": { "name": "terminal_execute", "description": "Run a command in a terminal session",
                    "parameters": { "type": "object",
                                    "properties": { "sessionId": { "type": "string" }, "command": { "type": "string" } },
                                    "required": ["sessionId", "command"] } } }
  ],                                                                               // 仅当工具定义了 strict 才带 "strict"【官方文档】openai-chat-prepare-tools.ts
  "stream": true,
  "stream_options": { "include_usage": true },                                     // 流式时 SDK 无条件附加【官方文档】openai-chat-language-model.ts doStream
  "max_tokens": 8192,                                                              // 仅配置 maxTokens 时；推理模型改为 max_completion_tokens（见下）
  "temperature": 0.4,                                                              // 【源码】cattyReasoning.test.ts:613-615
  "top_p": 0.8,
  "frequency_penalty": 0.1,                                                        // 仅配置时；推理模型会被删除
  "reasoning_effort": "high"                                                       // 【源码】cattyReasoning.test.ts:500、617
}
```

SDK 的字段规则【官方文档】[openai-chat-language-model.ts](https://unpkg.com/@ai-sdk/openai@4.0.11/src/chat/openai-chat-language-model.ts "getArgs：reasoning 模型删 temperature/top_p/penalty，max_tokens→max_completion_tokens；doStream 加 stream_options.include_usage")、[openai-language-model-capabilities.ts](https://unpkg.com/@ai-sdk/openai@4.0.11/src/openai-language-model-capabilities.ts "isReasoningModel：o1/o3/o4-mini/gpt-5（非 gpt-5-chat）开头；supportsNonReasoningParameters：gpt-5.1–5.6")、[convert-to-openai-chat-messages.ts](https://unpkg.com/@ai-sdk/openai@4.0.11/src/chat/convert-to-openai-chat-messages.ts "system/developer 角色；assistant 有 tool_calls 时 content 为 text||null；tool 输出 text 原样")：

| 项目 | 规则 |
|---|---|
| “SDK 推理模型”判定 | `modelId` 以 `o1`、`o3`、`o4-mini` 开头，或以 `gpt-5` 开头但不以 `gpt-5-chat` 开头。**只看 modelId 前缀**，`deepseek-*`、`grok-*`、`openai/gpt-5`（带厂商前缀）都不算 |
| system 角色 | SDK 推理模型 → `"role": "developer"`；其他 → `"role": "system"` |
| `max_tokens` | SDK 推理模型 → 改写为 `max_completion_tokens`，删除 `max_tokens`；其他保持 `max_tokens` |
| `temperature` / `top_p` | SDK 推理模型删除，**例外**：`reasoning_effort == "none"` 且模型以 `gpt-5.1`～`gpt-5.6` 开头时保留 |
| `frequency_penalty` / `presence_penalty` | SDK 推理模型一律删除 |
| `reasoning_effort` | 只要 Catty 给了就原样发送，不看是否推理模型（Catty 自己按 §5.4 决定给不给） |
| `stream_options` | 流式时固定 `{"include_usage": true}`；非流式不发 |
| `tool_choice` | Catty 不传 → 不发送（§0.2） |
| `parallel_tool_calls` | Catty 不传 → 不发送 |
| assistant `content` | 只有工具调用 → `null`；有文本 → 文本字符串；无工具也无文本 → `""` |
| tool `content` | Catty 的 `output.type='text'` → 原字符串；Chat 的 tool 消息**不放图片**（附录 A §8.5） |
| user `content` | 只有一个文本部件 → 字符串；否则部件数组 |

> Swift 注意：diagnosis D-10 指出 Metcatty 可能发出 `{"role":"assistant","content":null}`（无 tool_calls）。按 SDK 规则，只有带 `tool_calls` 时才能为 `null`，否则写 `""`；空回复本身最好不进入历史（§8.7）。

### 1.3 SSE 事件与解析

示例【源码】`infrastructure/ai/harness/cattyPromptCache.test.ts:95-102`、`providersBridgeFetch.test.ts:383-391`：

```text
data: {"id":"chatcmpl-test","object":"chat.completion.chunk","created":1777600000,"model":"deepseek-v4-flash","choices":[{"index":0,"delta":{"reasoning_content":"need disk "},"finish_reason":null}]}

data: {"id":"chatcmpl-test","object":"chat.completion.chunk","created":1777600000,"model":"deepseek-v4-flash","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"terminal_exec","arguments":"{}"}}]},"finish_reason":null}]}

data: {"id":"chatcmpl-test","object":"chat.completion.chunk","created":1777600000,"model":"deepseek-v4-flash","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}

data: {"id":"response","object":"chat.completion.chunk","created":0,"model":"test-model","choices":[],"usage":{"prompt_tokens":1000,"completion_tokens":1,"total_tokens":1001,"prompt_cache_hit_tokens":900,"prompt_cache_miss_tokens":100}}

data: [DONE]
```

**完整示例：推理 → 文本 → 两个并行工具调用 → 结束 + usage**（字段形状依据上面的 Netcatty fixture 与【官方文档】[OpenAI Chat streaming](https://platform.openai.com/docs/api-reference/chat-streaming "chat.completion.chunk：choices[].delta.content / tool_calls[index]，finish_reason，stream_options.include_usage 时末尾 usage chunk")；`reasoning_content` 是 DeepSeek 等厂商扩展字段【官方文档】[DeepSeek 思考模式](https://api-docs.deepseek.com/zh-cn/guides/thinking_mode/ "流式时 delta.reasoning_content 先于 delta.content 输出")。为便于阅读省略了每行相同的 `"object":"chat.completion.chunk","created":1777600000,"model":"deepseek-v4-flash"`；SSE 事件之间的空行也省略）：

```text
data: {"id":"chatcmpl-9","choices":[{"index":0,"delta":{"role":"assistant","content":null,"reasoning_content":""},"finish_reason":null}]}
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
```

拼接过程：`tool_calls[index=0]` 首片给出 `id=call_a`、`name`，第 2、3 片只带 `arguments` 增量 → 拼成 `{"sessionId":"t1","command":"df -h"}`；`index=1` 同理。`finish_reason:"tool_calls"` 到达后（或流结束时）对每个累加器解析 JSON，发出两个 `toolCall` 事件（§8.5）。部分网关会把多个 index 放在同一个 chunk 的 `tool_calls` 数组里，或把工具调用放在 `choices[1]`，见 §1.6。

| 字段 | 规则 | 证据 |
|---|---|---|
| `choices[0].delta.content` | 追加到正文 | 【源码】`providersBridgeFetch.test.ts:424`、【官方文档】 |
| `choices[*].delta.reasoning_content` | 追加到思考文本；**同时**累加到"回传字段" `reasoning_content`（§5.2）。注意：Netcatty 汇总 **所有 choices** 的 `reasoning_content`，并兼容非流式的 `message.reasoning_content` | 【源码】`infrastructure/ai/providerContinuation.ts:315-335` |
| `delta.reasoning`（OpenRouter 风格） | Netcatty **不抓取也不回传**；SDK 的 chunk schema 里**没有** `reasoning` / `reasoning_content` 字段，`doStream` 也不处理，所以 Netcatty **不显示**这类思考文本【源码】`@ai-sdk/openai@4.0.11/src/chat/openai-chat-api.ts`（全文只有 usage 里的 `reasoning_tokens`）、`src/chat/openai-chat-language-model.ts`（无 `reasoning` 字段读取）。Swift 建议：仅显示，不回传 | — |
| `delta.tool_calls[]` | 按 `index` 聚合：首片带 `id`/`function.name`，后续片只带 `function.arguments` 字符串增量，逐片拼接。需要容错，见 §1.6 | 【源码】`providers.ts:158-420` |
| `finish_reason` | `stop` / `tool_calls` / `length` / `content_filter` 等；`tool_calls` 时执行工具并发起下一步 | 【源码】`providersBridgeFetch.test.ts:421-425` |
| `usage` | 末尾 `choices: []` 的独立 chunk；`prompt_tokens`、`completion_tokens`、`total_tokens`、`prompt_tokens_details.cached_tokens`（缓存命中）、`completion_tokens_details.reasoning_tokens`【官方文档】 | 【源码】`cattyPromptCache.test.ts:99-101` |
| `[DONE]` | 流结束标记，忽略 | 【源码】`cattyPromptCache.test.ts:102`、`providers.ts:172` |

Catty 内部的 usage 汇总：`promptTokens = inputTokens`、`cachedPromptTokens = inputTokenDetails.cacheReadTokens`、`completionTokens = outputTokens`、`reasoningTokens = outputTokenDetails.reasoningTokens`、`totalTokens = input + output`（`cattyStreamProcessor.ts:252-268`、`cattyStreamProcessor.ts:739-751`）。多步工具循环中 usage **跨步累加**（测试：两步各 900 缓存 → `cachedInputTokens = 1800`，`cattyPromptCache.test.ts:177-186`）。

### 1.4 工具结果回传格式

```json
{ "role": "assistant", "content": "", "tool_calls": [ { "id": "call_1", "type": "function", "function": { "name": "terminal_exec", "arguments": "{\"command\":\"pwd\"}" } } ] }
{ "role": "tool", "tool_call_id": "call_1", "content": "{\"ok\":true}" }
```
【源码】`providersBridgeFetch.test.ts:156-157`、`providersBridgeFetch.test.ts:1322-1324`（多工具时每个 `tool_call_id` 一条 tool 消息）。

**发送前修复**（`repairOpenAIChatToolResultPairsInBody`，【源码】`infrastructure/ai/providerContinuation.ts:419-506`）：遍历 `messages`：
1. 不紧跟在带 `tool_calls` 的 assistant 后面的 `role:'tool'` 消息 → 删除。
2. 对每个带 `tool_calls` 的 assistant，收集其后连续的 tool 消息；只保留有对应 `tool_call_id` 结果的 `tool_calls`，并把 tool 消息按 `tool_calls` 顺序重排、去重。
3. 若一个都对不上：assistant 有内容则去掉 `tool_calls` 保留文本，否则整条删除。

（原因：中断的工具循环会让 OpenAI 兼容接口 400，导致会话永久卡死。）

### 1.5 DeepSeek 缓存用量归一化

【源码】`infrastructure/ai/openAIChatCacheUsage.ts:1-17`：若 chunk 文本含 `prompt_cache_hit_tokens`，且 `usage.prompt_cache_hit_tokens` 为非负安全整数、不大于 `prompt_tokens`、且 `usage.prompt_tokens_details.cached_tokens == null`，则写入 `usage.prompt_tokens_details.cached_tokens = prompt_cache_hit_tokens`。流式与非流式响应都会做（`providers.ts:579`、`providers.ts:686`）。测试：`hit=900, miss=100` → `cacheReadTokens=900, noCacheTokens=100`（`providersBridgeFetch.test.ts:1328-1348`）。

### 1.6 工具调用流的容错归一化（第三方兼容网关必需）

【源码】`createOpenAIChatToolCallNormalizer`，`infrastructure/ai/sdk/providers.ts:158-420`。每个 chunk 先过它再交给 SDK。Swift 自写累加器时要实现同等容错：

| 异常形态 | 处理 | 测试 |
|---|---|---|
| 首片无 `id` | 合成 `` `call_netcatty_${requestIdToken}_${choiceIndex}_${toolCallIndex}` ``（`requestIdToken = requestId.replace(/[^a-zA-Z0-9_-]/g, '_')`） | `providersBridgeFetch.test.ts:469-573` |
| `id: ''`、`type: ''`、`name: ''` 的空占位片，真名在后续片 | 缓冲（pending），直到出现非空 `function.name` 才算"开始" | `providersBridgeFetch.test.ts:680-794` |
| 后续片继续带 `id:''`、`type:''`、`name:''` | 用已记住的 id/name 覆盖，`name: ''` 不得覆盖已有名字 | `providersBridgeFetch.test.ts:796-903`、`providersBridgeFetch.test.ts:1016-1131` |
| `arguments` 先于 `id`/`name` 到达 | 缓冲合并：`arguments` 字符串拼接（`mergeOpenAIChatToolCallDeltas`，`providers.ts:331-365`） | `providersBridgeFetch.test.ts:905-1014` |
| `type` 非 `'function'`（如 `'tool_call'`、`''`、`null`） | 统一改为 `'function'`（`providers.ts:367-379`） | `providersBridgeFetch.test.ts:1016-1131` |
| 工具调用出现在 `choices[1]` 等非 0 位置 | SDK 只读 `choices[0]`；Netcatty 以 `choiceIndex:toolCallIndex` 为键追踪，首次转发到 0 号位时注入**完整的已累计 arguments**，并补回记住的 name | `providersBridgeFetch.test.ts:1133-1255` |
| `index` 稀疏或乱序（如 1、4） | 重新映射为从 0 开始的稠密 index（按首次出现顺序）；续片按原 index 关联 | `providersBridgeFetch.test.ts:1257-1326` |
| 顶层缺 `id` | 正常继续 | `providersBridgeFetch.test.ts:575-678` |

Swift 建议数据结构：`[String /*"\(choice):\(index)"*/: ToolCallAccumulator { id?, name?, argsBuffer }]`；只有拿到非空 name 后才"发出"工具调用开始；`finish_reason` 出现或流结束时，对每个累加器 `JSONDecoder` 解析 `argsBuffer`（空串视为 `{}`）。

### 1.7 解析状态机与 `finish_reason`

**SDK 的流解析状态**【官方文档】[openai-chat-language-model.ts](https://unpkg.com/@ai-sdk/openai@4.0.11/src/chat/openai-chat-language-model.ts "doStream：finishReason 初值 other；error 块 → error；delta.content → text-delta(id '0')；tool_calls → StreamingToolCallTracker；flush 时 text-end + tracker.flush + finish")：

1. `finishReason` 初值 `{unified:'other'}`；`usage` 初值空。
2. 每个 chunk：解析失败 → `finishReason='error'` 并发 `error` 部件（流继续）；含顶层 `error` → 同上。
3. 首个带元数据（`id`/`model`/`created`）的 chunk 发 `response-metadata`（Azure 可能先发一个只有 `prompt_filter_results` 的 chunk，跳过）。
4. `usage != null` → 记录（通常在 `choices: []` 的末尾 chunk）。
5. **只读 `choices[0]`**：`finish_reason != null` → 更新结束原因；`delta.content != null` → 文本增量（单一文本块 id `'0'`）；`delta.tool_calls` → 交给工具调用累加器。`delta.reasoning_content` **SDK 不处理**，由 Netcatty 在 raw chunk 层抓取（§5.2）。
6. 流结束（`[DONE]` 或连接关闭）→ 关闭文本块、对未完成的工具调用做 flush（解析累计的 arguments）、发 `finish`。

**多步继续条件**：AI SDK **不看 `finish_reason`**，只要本步出现客户端工具调用并且全部执行完（或被拒绝），且未达到 `stopWhen`，就发起下一步【官方文档】[stream-text.ts](https://unpkg.com/ai@7.0.2/src/generate-text/stream-text.ts "Continue if: client tool calls all executed or denied, and stop condition not met")。所以网关返回 `finish_reason:"stop"` 但带了 `tool_calls` 时，Netcatty 照样执行工具并继续。**Swift 也应以“是否收到完整工具调用”为准，不以 `finish_reason` 为准。**

**结束原因取值表**（`mapOpenAIFinishReason`，【官方文档】[map-openai-finish-reason.ts](https://unpkg.com/@ai-sdk/openai@4.0.11/src/chat/map-openai-finish-reason.ts "stop→stop, length→length, content_filter→content-filter, function_call/tool_calls→tool-calls, 其他→other")）：

| 线上 `finish_reason` | 统一值 | 含义 | Netcatty UI | Swift 建议 UI 提示（对应 diagnosis D-21） |
|---|---|---|---|---|
| `stop` | `stop` | 正常结束 | 无 | 无；若无文本也无工具调用 → “模型未返回内容” |
| `tool_calls` / `function_call` | `tool-calls` | 请求调用工具 | 进入工具执行 | 无 |
| `length` | `length` | 达到 `max_tokens` 截断 | **无提示**（`finishReason` 只写入 `step_end` 事件，`cattyStreamProcessor.ts:245`）【源码】 | “回答因长度上限被截断”，提供“继续”按钮 |
| `content_filter` | `content-filter` | 被安全策略拦截 | 无提示【源码，同上】 | “内容被提供商安全策略拦截” |
| 缺失 / `null` / 其他字符串（如 `insufficient_system_resource`、`network_error`） | `other` | 未知 | 无 | 有内容时不提示；无内容时显示原始值 |

### 1.8 流内错误（HTTP 200 + SSE 里出现 error）

形态：`data: {"error":{"message":"...","type":"...","code":"..."}}`。SDK 的 chunk schema 是“正常 chunk ∪ `{error:{message, type?, param?, code?}}`”【官方文档】[openai-error.ts](https://unpkg.com/@ai-sdk/openai@4.0.11/src/openai-error.ts "error.message 必填，type/param/code 宽松处理以兼容第三方")。

处理分两种【官方文档】[openai-stream-error.ts](https://unpkg.com/@ai-sdk/openai@4.0.11/src/openai-stream-error.ts "throwIfOpenAIStreamErrorBeforeOutput：首个输出 chunk 之前的 error 帧抛 APICallError，状态码由 code/type 推断")：

- **在第一个输出 chunk 之前**（输出 = 非空 `content`、`tool_calls` 或 `annotations`）：抛 `APICallError`，`responseBody` 为该帧 JSON。状态码 `getStatusCode`：`code` 是 400–599 的数字或三位数字字符串 → 直接用；否则看 `code`+`type` 拼接后的小写文本：含 `insufficient_quota`/`rate_limit` → 429，`authentication` → 401，`permission` → 403，`not_found` → 404，`invalid`/`bad_request`/`context_length` → 400，`overload` → 503，`timeout` → 504，其余 500。因为是 `APICallError`，429/5xx 会被 SDK 自动重试（§0.5）。
- **在输出之后**：发 `error` 部件，`finishReason='error'`，流继续读到结束。Netcatty 收到 `error` 部件后追加一条错误消息（`cattyStreamProcessor.ts:673-712`）【源码】。

Swift：在 §8.5 的解析器里，“尚未 yield 过 `textDelta`/`toolCall*`”时遇到 error 帧，按上面的规则映射成 HTTP 错误（可重试）；之后遇到则 yield `.error` 并结束本步。

### 1.9 图片 / 附件输入

用户消息的文件部件【官方文档】[convert-to-openai-chat-messages.ts](https://unpkg.com/@ai-sdk/openai@4.0.11/src/chat/convert-to-openai-chat-messages.ts "image/* → image_url（data URL，可带 detail）；audio → input_audio；application/pdf → file.file_data")：

```json
{ "role": "user", "content": [
  { "type": "text", "text": "这张截图里的报错是什么？" },
  { "type": "image_url", "image_url": { "url": "data:image/png;base64,iVBORw0KGgo=" } },
  { "type": "file", "file": { "filename": "report.pdf", "file_data": "data:application/pdf;base64,JVBERi0=" } }
] }
```

- Netcatty 的图片部件不带 `filename`，非图片带（`cattyMessageBuilder.ts:441-447`）【源码】；`detail` 只有设置了 `providerOptions.openai.imageDetail` 才出现，Catty 不设置 → 不发。
- PDF 以外的非图片文件（如 `text/plain`）SDK 会抛 `UnsupportedFunctionalityError`；Catty 把文本类附件内联进提示文本（`isInlineTextAttachment`，`cattyMessageBuilder.ts:432-434`）【源码】，所以线上不会出现。
- tool 消息**不放图片**（附录 A §8.5）。模型不支持图片时的报错识别见附录 A §8.4。

### 1.10 不支持工具时的降级

- **Netcatty 没有此降级**：`ModelInfo.supportsTools` 字段已定义（`infrastructure/ai/types.ts:146`），但全仓库没有任何读取点；Catty 每轮都发 `tools`（工具集为空时 SDK 才省略，§0.2）【源码】。遇到 `does not support tools` 时就是一条普通的 `unknown` 错误。
- 典型报错（diagnosis D-10 实测）：Ollama `400 {"error":{"message":"registry.ollama.ai/library/gemma2:latest does not support tools"}}`。
- **Swift 建议默认做法**（【未确认】的设计，Netcatty 无对应实现）：
  1. 错误文本（小写）匹配 `/does not support tools|tools? (?:is|are) not supported|tool[_ ]?calling (?:is )?not supported|function calling (?:is )?not supported|unsupported parameter.*tools/` 且状态码为 400/422 → 视为“不支持工具”。
  2. 去掉 `tools`（以及历史中的 `tool_calls`/tool 消息：把它们折叠成纯文本 `"[tool <name> result]\n<content>"`，否则部分实现仍会 400）重试**一次**，并在会话上记住 `toolsDisabled = true`，UI 提示“当前模型不支持工具调用，已切换为纯聊天”。
  3. 设置页提供“模型支持工具调用”开关，默认开。

---

## 2. OpenAI Responses（style=`openai`，openaiApi=`responses`）

适用：用户把 openai 兼容 provider 切到 Responses；opencode-go 的 `grok-4.7`、`gpt-5.6-luna`、`gpt-6-luna`、`muse-spark-1.2-contributor`、`muse-spark-1.3-contributor`。

### 2.1 端点与请求头

- `POST {baseURL}/responses`【官方文档】[OpenAI Streaming API responses](https://platform.openai.com/docs/guides/streaming-responses "Responses API 以 stream=true 走 SSE，事件按 type 区分")；本地测试只断言了 SDK 选择 `openai.responses`（`infrastructure/ai/sdkProviders.test.ts:43-50`、`sdkProviders.test.ts:135-138`）。
- 头同 Chat：`Authorization: Bearer <apiKey>`。

### 2.2 Catty 的强制选项：无状态（`store: false`）

【源码】`infrastructure/ai/cattyReasoning.ts:86-133`：只要 style=openai 且 api=responses，**每一轮**都加：

```ts
openai: { ...options?.openai, store: false, include: [...existingInclude, 'reasoning.encrypted_content'] }
```

原因（源码注释原意）：Responses 默认 `store: true`，SDK 会以服务器端 item 引用（`rs_…`）回放推理；中转站常不持久化 item，下一轮报 `"Item with id 'rs_…' not found. Items are not persisted when \`store\` is set to false."`。改为 `store:false` 并请求 `reasoning.encrypted_content`，把推理 item **内联**回放。测试样例：`{ openai: { reasoningEffort: 'high', store: false, include: ['reasoning.encrypted_content'] } }`（`cattyReasoning.test.ts:323`）。

> **Netcatty 不使用 `previous_response_id`**（源码无此字段），会话完全由客户端回放维持。

### 2.3 请求 JSON 示例

```jsonc
{
  "model": "grok-4.7",
  "input": [
    { "role": "system", "content": "<Catty system prompt>" },          // 已确认：input 内的 system/developer 消息，不用顶层 instructions（§2.7）
    { "role": "user", "content": [
        { "type": "input_text", "text": "inspect the host" },
        { "type": "input_image", "image_url": "data:image/png;base64,..." } ] },   // 【官方文档】
    { "type": "reasoning", "id": "rs_new",                             // 回放的推理 item：id = providerOptions.openai.itemId
      "encrypted_content": "enc-abc",                                  // = providerOptions.openai.reasoningEncryptedContent
      "summary": [ { "type": "summary_text", "text": "step1-plan" } ] },          // 【官方文档】；字段映射【源码】cattyMessageBuilder.ts:78-176
    { "type": "function_call", "call_id": "call_1", "name": "terminal_execute",
      "arguments": "{\"command\":\"pwd\"}" },                          // 【官方文档】；SDK 对普通函数调用不发 fc_… item id（§2.7）
    { "type": "function_call_output", "call_id": "call_1", "output": "{\"ok\":true}" },   // 【官方文档】
    { "role": "assistant", "content": [ { "type": "output_text", "text": "..." } ] }     // 【官方文档】
  ],
  "tools": [ { "type": "function", "name": "terminal_execute", "description": "...",
               "parameters": { "type": "object", "properties": {} } } ],             // 【官方文档】（扁平结构，不同于 Chat）
  "stream": true,
  "store": false,                                                      // 【源码】cattyReasoning.ts:121-124
  "include": ["reasoning.encrypted_content"],                          // 【源码】cattyReasoning.ts:112、125-128
  "reasoning": { "effort": "high" },                                   // 【源码】cattyReasoning.test.ts:500、617（body.reasoning.effort）
  "max_output_tokens": 8192                                            // 仅配置 maxTokens 时；【官方文档】字段名
}
```

- `forceReasoning: true`：当 provider 配置了显式默认深度且走 Responses 时附加的 SDK 选项（`cattyReasoning.ts:164`），作用是让 SDK 把未知模型也当推理模型处理、照常发送 `reasoning` 参数；**不是线上字段**。已确认其 SDK 内部效果（§2.7）：`isReasoningModel = forceReasoning ?? (modelId 以 o1/o3/o4-mini/gpt-5 开头且非 gpt-5-chat)`，它同时决定 ① 是否发送 `reasoning` 对象 ② system 角色用 `developer` ③ 删除 `temperature`/`top_p`。Swift 端等价做法见 §2.7 表格。
- 多模态工具结果：Responses 允许工具结果带图片（附录 A §8.5），`function_call_output.output` 为内容数组 `[{type:'input_text',text},{type:'input_image',image_url:'data:…'}]`（§2.11）。

### 2.4 SSE 事件（按 `type` 字段分派）

【官方文档】[Streaming API responses](https://platform.openai.com/docs/guides/streaming-responses "列出 response.created / output_text.delta / function_call_arguments.delta / output_item.added/done / completed 等事件")：

```text
data: {"type":"response.created","response":{"id":"resp_1","status":"in_progress",...}}
data: {"type":"response.output_item.added","output_index":0,"item":{"type":"reasoning","id":"rs_1","summary":[]}}
data: {"type":"response.reasoning_summary_text.delta","item_id":"rs_1","output_index":0,"summary_index":0,"delta":"step1-"}
data: {"type":"response.output_item.done","output_index":0,"item":{"type":"reasoning","id":"rs_1","summary":[...],"encrypted_content":"enc-step1"}}
data: {"type":"response.output_item.added","output_index":1,"item":{"type":"function_call","id":"fc_1","call_id":"call_1","name":"terminal_execute","arguments":""}}
data: {"type":"response.function_call_arguments.delta","item_id":"fc_1","output_index":1,"delta":"{\"command\":"}
data: {"type":"response.function_call_arguments.done","item_id":"fc_1","output_index":1,"arguments":"{\"command\":\"pwd\"}"}
data: {"type":"response.output_item.done","output_index":1,"item":{"type":"function_call","id":"fc_1","call_id":"call_1","name":"terminal_execute","arguments":"{\"command\":\"pwd\"}"}}
data: {"type":"response.output_item.added","output_index":2,"item":{"type":"message","id":"msg_1","role":"assistant","content":[]}}
data: {"type":"response.output_text.delta","item_id":"msg_1","output_index":2,"content_index":0,"delta":"Done."}
data: {"type":"response.completed","response":{"id":"resp_1","status":"completed","usage":{"input_tokens":1000,"input_tokens_details":{"cached_tokens":900},"output_tokens":20,"output_tokens_details":{"reasoning_tokens":12},"total_tokens":1020}}}
```

| 事件 | 处理 |
|---|---|
| `response.output_item.added` (item.type=`reasoning`) | 开始一个推理段，记录 `item.id`（= Netcatty 的 `providerMetadata.openai.itemId`，【源码】`cattyStreamProcessor.test.ts:435-441`） |
| `response.reasoning_summary_text.delta` | 追加思考文本。`response.reasoning_text.delta`（原始推理文本，部分网关/模型会发）**不在 SDK schema 里**，被当作 `unknown_chunk` 忽略，Netcatty 不显示也不回放【源码】`@ai-sdk/openai@4.0.11/src/responses/openai-responses-api.ts:1110-1147`。Swift 可选择显示，但不要回放 |
| `response.output_item.done` (item.type=`reasoning`) | 取 `item.encrypted_content` → 持久化为 `reasoningEncryptedContent`；**只有非空字符串才写入**，`null`/缺失不得覆盖已存值【源码】`cattyStreamProcessor.ts:101-112`、`cattyStreamProcessor.ts:577-600` |
| `response.output_item.added` (item.type=`function_call`) | 开始工具调用：`call_id`、`name`、item `id` |
| `response.function_call_arguments.delta` / `.done` | SDK 只用 `.delta`（按 `output_index` 关联）；`.done` 被忽略，完整参数取自 `output_item.done` 的 `item.arguments`（§2.8） |
| `response.output_text.delta` | 追加正文 |
| `response.completed` | 取 `response.usage`；`input_tokens_details.cached_tokens` → 缓存命中（§2.8） |
| `response.incomplete` / `response.failed` / `error` | 见 §2.9、§2.10 |

### 2.5 工具结果回传

```json
{ "type": "function_call", "call_id": "call_1", "name": "terminal_execute", "arguments": "{\"command\":\"pwd\"}" }
{ "type": "function_call_output", "call_id": "call_1", "output": "{\"ok\":true}" }
```
【官方文档】。**无状态模式下，推理 item 必须与其配对的 function_call/function_call_output 一起回放**，否则 API 拒绝（【源码】注释 `cattyMessageBuilder.ts:63-77`）。

### 2.6 推理回放规则（Netcatty 实际逻辑）

【源码】`infrastructure/ai/harness/turnDrivers/cattyMessageBuilder.ts:78-176`、`cattyMessageBuilder.ts:270-372`：

1. **可回放性按 item id 判定**：同一 `itemId` 的多个片段（start 片只有 id、delta 片、end 片带密文）中，只要**任一片**带非空 `reasoningEncryptedContent`，该 item 的所有片段都可回放；回放时丢掉"空文本且无密文"的 id-only 起始片以免 id 重复（`cattyMessageBuilder.ts:156-176`）。
2. **不可回放**：某 `itemId` 没有任何片段带密文（旧版只记录了 id 的历史）；或所有推理片既无 itemId 又无密文（`cattyMessageBuilder.ts:118-146`）。
3. **整组丢弃**：当前是 Responses 且该 assistant 消息有已完成的工具调用，并且 (a) 推理不可回放，或 (b) 推理来源不匹配（来自别的模型/配置的 Responses 推理元数据；或同一配置下换了模型且存在无 Chat 字段的推理片）→ 丢弃这组 `function_call` 及其 `function_call_output`，**只回放 assistant 的纯文本**（`cattyMessageBuilder.ts:294-336`、`cattyMessageBuilder.ts:398-401`）。
4. 历史里存有 Chat 的 `openAIChatAssistantFields`（说明当时走的是 Chat）时，切到 Responses 后**不**把那段推理当 Responses item 回放（`cattyMessageBuilder.ts:277-287`）。
5. 来源匹配 = `providerConfigId`、`providerType`、`modelId` 三者全等（`infrastructure/ai/providerContinuation.ts:286-294`）。

### 2.7 SDK 生成请求的确定规则与完整多轮示例

以下规则读自 `@ai-sdk/openai@4.0.11` 源码（路径前缀 `@ai-sdk/openai@4.0.11/src/responses/`，下文简写为 `responses/`）：

| 项目 | 规则 | 证据 |
|---|---|---|
| “SDK 推理模型” | `isReasoningModel = providerOptions.openai.forceReasoning ?? 模型能力表判定`。能力表与 Chat 相同（§1.2：`o1`/`o3`/`o4-mini`/`gpt-5` 开头且不是 `gpt-5-chat`） | 【源码】`responses/openai-responses-language-model.ts:208-209` |
| system 消息 | 放进 `input` 数组：推理模型 → `{"role":"developer","content":"..."}`，否则 `{"role":"system","content":"..."}`，`content` 是字符串。**不用顶层 `instructions`**：只有设置了 `providerOptions.openai.instructions` 才发，Catty 不设 | 【源码】`responses/openai-responses-language-model.ts:252-256`、`:366`；`responses/convert-to-openai-responses-input.ts:106-163` |
| `reasoning` 对象 | 只在 `isReasoningModel` 为真且有 effort 时发送。**effort 不是 `none` 时 SDK 自动加 `summary: "detailed"`**。所以线上是 `{"effort":"high","summary":"detailed"}`。非推理模型（如没有显式默认深度的 `grok-4.7`）即使 Catty 给了 `reasoningEffort` 也**不发**，只产生一条 warning | 【源码】`responses/openai-responses-language-model.ts:196-206`、`:385-404`、`:436-445` |
| `temperature` / `top_p` | 推理模型删除；例外：effort=`none` 且模型支持非推理参数（gpt-5.1～5.6） | 【源码】`responses/openai-responses-language-model.ts:409-435` |
| `max_output_tokens` | = Catty 的 `maxOutputTokens`，未配置不发 | 【源码】`responses/openai-responses-language-model.ts:336` |
| `store` / `include` | Catty 固定 `store:false`；SDK 在 `store===false && isReasoningModel` 时也会加 `reasoning.encrypted_content`，去重后只出现一次 | 【源码】`responses/openai-responses-language-model.ts:277-285`、`:324-329`、`:364-368`；`infrastructure/ai/cattyReasoning.ts:114-133` |
| `parallel_tool_calls` / `previous_response_id` / `prompt_cache_key` / `truncation` | Catty 都不设 → 不发 | 【源码】`responses/openai-responses-language-model.ts:359-374` |
| `tools` | 扁平：`{"type":"function","name","description","parameters"}`；工具定义带 `strict` 时才有 `strict`。工具数组为空 → 不发 `tools` 也不发 `tool_choice`；Catty 不传 toolChoice → 不发 `tool_choice` | 【源码】`responses/openai-responses-prepare-tools.ts:72-79`、`:394-411` |
| user 文本 / 图片 | 文本 → `{"type":"input_text","text"}`；图片 → `{"type":"input_image","image_url":"data:<mime>;base64,..."}`（`detail` 仅在设置 `imageDetail` 时出现） | 【源码】`responses/convert-to-openai-responses-input.ts:165-243` |
| assistant 文本 | `{"role":"assistant","content":[{"type":"output_text","text"}],"id":"msg_…"}`。`id` 取自该文本部件的 `providerOptions.openai.itemId`，没有就不带。`store:false` 时**不会**改成 `item_reference` | 【源码】`responses/convert-to-openai-responses-input.ts:297-326` |
| assistant 工具调用 | `{"type":"function_call","call_id","name","arguments"}`，`arguments` 是 JSON 字符串。**普通函数调用不带 `fc_…` 的 item `id`**（源码注释：带了会和 `function_call_output` 的 `call_id` 对不上，报 `No tool call found for function call output with call_id`） | 【源码】`responses/convert-to-openai-responses-input.ts:397-422`、`:496-503` |
| 工具结果 | `{"type":"function_call_output","call_id","output"}`；Catty 的 `output.type='text'` → `output` 为原字符串；`content` 类型 → 内容数组（§2.11） | 【源码】`responses/convert-to-openai-responses-input.ts:979-1084` |
| 推理回放 | 同一 `itemId` 的多个推理部件合并成**一个** item：`{"type":"reasoning","id","encrypted_content","summary":[{"type":"summary_text","text"}...]}`；后出现的非空密文覆盖前面的；空文本部件不加 summary。没有 `itemId` 但有密文 → 不带 `id` 的 reasoning item。`store:false` 时最后**删除所有没有 `encrypted_content` 的 reasoning item** | 【源码】`responses/convert-to-openai-responses-input.ts:609-711`、`:1097-1118` |

**完整多轮请求示例**（第二次请求：system → user → 上一步的推理 + 文本 + 两个并行工具调用 → 两条工具结果；模型 `gpt-5.5`，属于 SDK 推理模型，所以 system 用 `developer`，且没有 `temperature`）：

```jsonc
{
  "model": "gpt-5.5",
  "input": [
    { "role": "developer", "content": "<Catty system prompt>" },                  // 推理模型 → developer；否则 "system"
    { "role": "user", "content": [ { "type": "input_text", "text": "看看磁盘和内存" } ] },
    { "type": "reasoning", "id": "rs_1",
      "encrypted_content": "gAAAAAB...",                                          // 来自上一轮 output_item.done
      "summary": [ { "type": "summary_text", "text": "先查磁盘，再查内存，可以并行" } ] },
    { "role": "assistant", "id": "msg_1",
      "content": [ { "type": "output_text", "text": "我同时查看磁盘和内存。" } ] },
    { "type": "function_call", "call_id": "call_a", "name": "terminal_execute",
      "arguments": "{\"sessionId\":\"t1\",\"command\":\"df -h\"}" },              // 不带 "id":"fc_a"
    { "type": "function_call", "call_id": "call_b", "name": "terminal_execute",
      "arguments": "{\"sessionId\":\"t1\",\"command\":\"free -m\"}" },
    { "type": "function_call_output", "call_id": "call_a", "output": "{\"ok\":true,\"output\":\"/dev/sda1 40G 12G ...\"}" },
    { "type": "function_call_output", "call_id": "call_b", "output": "{\"ok\":true,\"output\":\"Mem: 3936 1200 ...\"}" }
  ],
  "tools": [ { "type": "function", "name": "terminal_execute", "description": "Run a command in a terminal session",
               "parameters": { "type": "object",
                               "properties": { "sessionId": { "type": "string" }, "command": { "type": "string" } },
                               "required": ["sessionId", "command"] } } ],
  "stream": true,
  "store": false,
  "include": ["reasoning.encrypted_content"],
  "reasoning": { "effort": "high", "summary": "detailed" },
  "max_output_tokens": 8192                                                       // 仅配置 maxTokens 时
}
```

顺序说明：SDK 按 Catty 消息的部件顺序输出（`reasoning*` → `text?` → `tool-call*`，§0.3），所以 reasoning item 在 assistant 文本之前，function_call 在文本之后。第三轮时，本轮的 assistant 文本（“磁盘 30% 已用…”）以 `{"role":"assistant",...}` 追加在两条 `function_call_output` 之后。

> 与 §2.3 示例的差异：§2.3 的 `input` 里 system 用的是 `"system"`（`grok-4.7` 非 SDK 推理模型），且 `reasoning` 只写了 `effort`。按上面的规则，`grok-4.7` 没有 `forceReasoning` 时其实**不会发送** `reasoning`；有 `forceReasoning` 时 system 会变成 `developer`，`reasoning` 会带 `summary:"detailed"`。

### 2.8 完整 SSE 序列与解析状态机

**推理 → 文本 → 两个并行工具调用 → 结束 + usage**。事件名和字段按 SDK 的 chunk schema（`responses/openai-responses-api.ts:533-1148`）与【官方文档】[Streaming API responses](https://platform.openai.com/docs/guides/streaming-responses "Responses 流事件：response.created、output_item.added/done、output_text.delta、function_call_arguments.delta、response.completed")。官方事件每条都带递增的 `sequence_number`；为便于阅读，下面只在首尾写出，`response` 对象也做了省略：

```text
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
```

Responses 流没有 `[DONE]` 行，以 `response.completed`（或 `incomplete` / `failed`）结束后连接关闭。若网关补发 `data: [DONE]`，按 §8.1 忽略即可。

**SDK 实际认识的事件**（其他 `type` 一律落入 `unknown_chunk` 并忽略，【源码】`responses/openai-responses-api.ts:1141-1147`）：

| 事件 | SDK 行为 | Swift 处理 | 证据 |
|---|---|---|---|
| `response.created` | 记录 `response.id`、`model`，发 `response-metadata` | 记录 id；**不算输出** | 【源码】`responses/openai-responses-language-model.ts:2029-2036` |
| `response.in_progress`、`response.content_part.*`、`response.output_text.done`、`response.reasoning_summary_text.done`、`response.function_call_arguments.done` | 不在 schema 中 → `unknown_chunk`，忽略 | 忽略 | 【源码】同上 `:1141-1147` |
| `response.output_item.added` · `reasoning` | 记下 `item.id`、`encrypted_content`；发 `reasoning-start`，id=`<item.id>:0` | 开始推理段 | 【源码】`:1451-1471` |
| `response.reasoning_summary_part.added` | `summary_index > 0` 时开新推理段（id=`<item_id>:<summary_index>`） | 推理换段（UI 可加空行） | 【源码】`:2050-2092` |
| `response.reasoning_summary_text.delta` | `reasoning-delta` | `.reasoningDelta` | 【源码】`:2093-2103` |
| `response.reasoning_summary_part.done` | `store:false` 时只标记“可结束”，等 `output_item.done` 再结束（因为密文在那里） | 不做事 | 【源码】`:2104-2128` |
| `response.output_item.done` · `reasoning` | 对所有未结束的段发 `reasoning-end`，附 `itemId` + `reasoningEncryptedContent`（缺失为 `null`） | `.reasoningEnd(itemId, encrypted)`；**只有非空密文才覆盖已存值**（§2.4） | 【源码】`:1880-1908` |
| `response.output_item.added` · `message` | `text-start`，id=`item.id` | 记录 `msg_…`（回放时作为 assistant 文本的 `id`） | 【源码】`:1436-1450` |
| `response.output_text.delta` | `text-delta`（按 `item_id`） | `.textDelta` | 【源码】`:2037-2049` |
| `response.output_item.done` · `message` | `text-end` | 结束文本段 | 【源码】`:1473-1488` |
| `response.output_item.added` · `function_call` | 按 **`output_index`** 记 `{call_id, name}`，发 `tool-input-start` | `.toolCallStart(id: call_id, name)` | 【源码】`:1248-1259` |
| `response.function_call_arguments.delta` | 按 **`output_index`**（不是 `item_id`）找到调用，发 `tool-input-delta` | `.toolCallArgsDelta` | 【源码】`:1922-1931` |
| `response.output_item.done` · `function_call` | `tool-call`，`input` 取 **`item.arguments`**（不是拼接的 delta）；`hasFunctionCall = true` | `.toolCall(id: call_id, name, argsJSON: item.arguments)`；`item.arguments` 缺失时回退到拼接值 | 【源码】`:1489-1518` |
| `response.completed` / `response.incomplete` | 记录结束原因与 `usage`（§2.9） | `.finish` | 【源码】`:2129-2143` |
| `response.failed` | §2.10 | §2.10 | 【源码】`:2144-2175` |
| `error` | §2.10 | §2.10 | 【源码】`:2244-2248` |
| 流结束（flush） | 发 `finish`（结束原因初值 `other`，usage 为空时全部 `undefined`） | 没收到 `response.completed` 就断流 → 按 `other` 处理，提示“响应不完整” | 【源码】`:2251-2267`、`:1161-1164` |

usage 换算【源码】`responses/convert-openai-responses-usage.ts:18-58`：`inputTokens.total = input_tokens`，`cacheRead = input_tokens_details.cached_tokens ?? 0`，`outputTokens.total = output_tokens`，`reasoning = output_tokens_details.reasoning_tokens ?? 0`。注意 usage schema 要求 `input_tokens`、`output_tokens` 为数字（`responses/openai-responses-api.ts:580-597`）。网关省略这两个字段时，这条 `response.completed` 不匹配正式 schema，会落入最后的兜底分支 `{type: string}` → `unknown_chunk` 被**静默忽略**（`:1141-1147`）：结束原因停在 `other`，usage 为空。Swift 解码时把它们设为可选，缺失按 0，并且照常处理结束事件。

### 2.9 结束原因

`mapOpenAIResponseFinishReason`【源码】`responses/map-openai-responses-finish-reason.ts:3-22`，输入是 `response.incomplete_details?.reason`，外加“本步是否出现过客户端函数调用”：

| 线上情况 | 统一值 | Netcatty UI | Swift 建议 UI |
|---|---|---|---|
| `response.completed`，`incomplete_details` 为 `null`，有 `function_call` | `tool-calls` | 执行工具，继续下一步 | 无 |
| 同上，无 `function_call` | `stop` | 无 | 无；没有任何文本 → “模型未返回内容” |
| `response.incomplete`，`reason = "max_output_tokens"` | `length` | **无提示**（只写入 `step_end`，`cattyStreamProcessor.ts:245`）【源码】 | “回答因长度上限被截断”+“继续”按钮 |
| `response.incomplete`，`reason = "content_filter"` | `content-filter` | 无提示 | “内容被提供商安全策略拦截” |
| `response.incomplete`，其他 `reason` | 有函数调用 → `tool-calls`；否则 `other` | 无 | 有内容不提示；无内容显示原始 reason |
| `response.failed`，有 `incomplete_details.reason` | 按上面映射 | 同上 | 同上 |
| `response.failed`，无 reason | `error`（`raw: "error"`） | 见 §2.10 | 见 §2.10 |
| `error` 事件 | `error` | 见 §2.10 | 见 §2.10 |
| 断流、没有收到结束事件 | `other` | 无 | “响应不完整，可重试” |

多步继续规则与 Chat 相同：只看“本步是否收到完整的客户端工具调用”，不看结束原因（§1.7）。

### 2.10 流内错误（HTTP 200 后 SSE 里出现的 error）

Responses 有三种错误帧，SDK 都接受【源码】`responses/openai-responses-api.ts:530-552`、`:606-644`：

```text
data: {"type":"error","sequence_number":3,"code":"rate_limit_exceeded","message":"Rate limit reached ...","param":null}
data: {"type":"error","sequence_number":2,"error":{"type":"insufficient_quota","code":"insufficient_quota","message":"You exceeded your current quota ...","param":null}}
data: {"type":"response.failed","sequence_number":9,"response":{"id":"resp_1","status":"failed","error":{"code":"server_error","message":"The model failed to generate a response."},"incomplete_details":null,"usage":null}}
```

- 第一种是官方文档里的 `ResponseErrorEvent`（`code`/`message`/`param` 在顶层）；第二种是 SDK 注释里记录的实测形态（`insufficient_quota`，HTTP 200 后立刻出现）；第三种是响应级失败。
- 三种 schema 都把 `sequence_number` 设为必填（嵌套形态还要求 `error.type`、`error.code` 为字符串）。网关省略这些字段时，这一帧不匹配错误 schema，会落入兜底分支变成 `unknown_chunk`，**错误被静默吞掉**，用户只看到一条空回复。Swift 不要强制这些字段：只要 `type == "error"` 就当错误处理，`message` 依次取 `message`、`error.message`。
- **首个输出之前**出现（`response.created`、`response.failed`、`error`、未知事件都不算输出；`response.output_item.added` 起就算）：SDK 抛 `APICallError`，状态码规则与 §1.8 的 `getStatusCode` 完全相同（同一个 `throwIfOpenAIStreamErrorBeforeOutput`）。`response.failed` 只有在 `response.error.message` 是字符串时才会这样处理。429/5xx 会被 SDK 自动重试（§0.5）【源码】`responses/openai-responses-language-model.ts:1138-1149`、`:2428-2436`；`openai-stream-error.ts:11-165`（`@ai-sdk/openai@4.0.11/src/`）。
- **输出之后**出现：`error` 帧 → `error` 部件，结束原因 `error`；`response.failed` → 结束原因按 §2.9，`response.error` 非空时发一次 `error` 部件（同一流里只发一次）。流继续读到结束【源码】`responses/openai-responses-language-model.ts:2144-2175`、`:2244-2248`。Catty 收到 `error` 部件后追加一条错误消息（`cattyStreamProcessor.ts:673-712`）【源码】。
- **端点用错**：Responses 端点却收到 Chat Completions 格式的 chunk（有 `choices` 数组、没有字符串 `type`）时，SDK 生成专门的不可重试错误：`Received a Chat Completions stream while using the OpenAI Responses API. ...`【源码】`responses/openai-responses-language-model.ts:1229-1243`、`:2284-2320`。Swift 建议同样检测，并提示用户把该 provider 切回 Chat Completions。

### 2.11 图片 / 附件输入

用户消息【源码】`responses/convert-to-openai-responses-input.ts:183-283`：

```json
{ "role": "user", "content": [
  { "type": "input_text", "text": "这张截图里的报错是什么？" },
  { "type": "input_image", "image_url": "data:image/png;base64,iVBORw0KGgo=" },
  { "type": "input_file", "filename": "report.pdf", "file_data": "data:application/pdf;base64,JVBERi0=" }
] }
```

- 图片 → `input_image`，`image_url` 为 data URL；`detail` 只有设置 `providerOptions.openai.imageDetail` 才出现，Catty 不设。
- PDF → `input_file`，`filename` 缺失时 SDK 用 `part-<序号>.pdf`。PDF 以外的非图片文件 SDK 抛 `UnsupportedFunctionalityError`；Catty 把文本附件内联进提示（§1.9），线上不会出现。

工具结果带图片（目前只有远程桌面截图工具会产生 `output.type='content'`，【源码】`infrastructure/ai/harness/capabilityTools.ts:836-884`；能力判定见附录 A §8.5）【源码】`responses/convert-to-openai-responses-input.ts:992-1077`：

```json
{ "type": "function_call_output", "call_id": "call_s", "output": [
  { "type": "input_text", "text": "{\"ok\":true,\"captureId\":\"cap_1\"}" },
  { "type": "input_image", "image_url": "data:image/png;base64,iVBORw0KGgo=" }
] }
```

非图片文件在工具结果里变成 `{"type":"input_file","filename": <filename ?? "data">,"file_data":"data:..."}`。

### 2.12 不支持工具时的降级

与 Chat 相同：Netcatty **没有**降级逻辑，`supportsTools` 字段未被读取（§1.10）【源码】。Responses 端点多为 OpenAI 官方或较新的网关，基本都支持函数工具；若遇到 `does not support tools` 类报错，按 §1.10 的 Swift 建议处理。降级重试时要同时去掉历史里的 `function_call` / `function_call_output` / `reasoning` item（把工具调用和结果折叠成 assistant / user 文本），否则仍会 400【未确认：该折叠方案没有 Netcatty 实现可对照，需实测】。

---

## 3. Anthropic Messages（style=`anthropic`）

适用：anthropic 预设、任意 provider 手动选 anthropic style（Claude Code 风格网关、火山方舟 Agent Plan、DeepSeek Anthropic 端点等）、opencode-go 的 messages 模型。

### 3.1 端点与请求头

- `POST {normalizedBase}/messages`，`normalizedBase` 见附录 A §4.2（如 `https://api.anthropic.com/v1/messages`）【源码】`infrastructure/ai/sdkProviders.test.ts:419-421`。
- 头【源码】`sdkProviders.test.ts:378-448`：
  - 官方 `api.anthropic.com`：`x-api-key: <key>`、`anthropic-version: 2023-06-01`，**无** `Authorization`。
  - 其他 host：`Authorization: Bearer <key>` + `x-api-key: <key>` + `anthropic-version: 2023-06-01`。
  - 自定义头大小写不敏感覆盖。
- 参考：[Anthropic Streaming messages](https://docs.anthropic.com/en/docs/build-with-claude/streaming "message_start → content_block_start/delta/stop → message_delta → message_stop；thinking_delta 与 signature_delta")。

### 3.2 请求 JSON 示例

```jsonc
{
  "model": "claude-sonnet-4-5",
  "max_tokens": 64000,                                  // 必填。未配置 maxTokens 时 = 模型上限（sonnet-4-5 为 64000，未知模型 4096）；
                                                         // budget 思考时再加 budget_tokens，已知模型截到上限（§3.6）【源码】
  "system": [                                           // 官方端点 + prompt cache 时为两段【源码】cattyPromptCache.test.ts:224-232
    { "type": "text", "text": "<静态部分：system prompt 中 '\n\n## Current Scope' 之前>",
      "cache_control": { "type": "ephemeral" } },
    { "type": "text", "text": "\n\n## Current Scope ...<动态部分>" }
  ],                                                    // 非官方端点：不带 cache_control（cattyPromptCache.test.ts:239-246）；SDK 总是发文本块数组（§3.6）【源码】
  "messages": [
    { "role": "user", "content": [ { "type": "text", "text": "inspect the host" } ] },
    { "role": "assistant", "content": [
        { "type": "thinking", "thinking": "need shell context", "signature": "sig-1" },    // 回放：providerOptions.anthropic.signature【源码】providerContinuation.test.ts:195-201
        { "type": "text", "text": "Checking." },
        { "type": "tool_use", "id": "toolu_01", "name": "terminal_execute",
          "input": { "sessionId": "terminal-1", "command": "pwd" } } ] },
    { "role": "user", "content": [
        { "type": "tool_result", "tool_use_id": "toolu_01", "content": "{\"ok\":true}",
          "cache_control": { "type": "ephemeral" } } ] }                                   // 官方端点：最后两个 user/tool 消息打断点，§6.1
  ],
  "tools": [ { "name": "terminal_execute", "description": "...",
               "input_schema": { "type": "object", "properties": {}, "required": [] } } ],  // 【官方文档】
  "thinking": { "type": "enabled", "budget_tokens": 20000 },                              // 或 {"type":"adaptive"}；Catty 的 {type:'disabled'} 不上线（§3.6）
  "output_config": { "effort": "high" },                                                  // 仅 adaptive 思考（Claude 4.6+/5）【源码】anthropic-language-model.ts:454-462
  "stream": true
}
```

- `thinking.budget_tokens` 由 SDK 选项 `budgetTokens` 直接映射【源码】`@ai-sdk/anthropic@4.0.0/src/anthropic-language-model.ts:447-453`。
- 启用思考（enabled / adaptive）时 SDK **自动删除** `temperature`、`top_p`、`top_k`，并产生 warning【源码】`@ai-sdk/anthropic@4.0.0/src/anthropic-language-model.ts:618-643`。Swift 端照做。
- 图片附件见 §3.10。

### 3.3 SSE 事件与解析（按 data 中 `type` 分派）

Netcatty 测试 fixture（纯文本回合）【源码】`infrastructure/ai/harness/cattyPromptCache.test.ts:73-83`：

```text
data: {"type":"message_start","message":{"id":"response-1","type":"message","role":"assistant","model":"claude-sonnet-4-5","content":[],"stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":100,"output_tokens":0,"cache_read_input_tokens":900,"cache_creation_input_tokens":0}}}
data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}
data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"OK"}}
data: {"type":"content_block_stop","index":0}
data: {"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":1}}
data: {"type":"message_stop"}
```

思考 + 工具回合【官方文档】[Anthropic Streaming](https://docs.anthropic.com/en/docs/build-with-claude/streaming "thinking_delta 后紧跟 signature_delta 再 content_block_stop；input_json_delta 为部分 JSON 字符串")：

```text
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
data: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}
```

| 事件 / delta | 处理 |
|---|---|
| `message_start` | 记录 `message.usage`：`input_tokens`、`cache_read_input_tokens`（→ Catty `cachedPromptTokens`，测试 900，`cattyPromptCache.test.ts:233-236`）、`cache_creation_input_tokens` |
| `content_block_start` | 按 `index` 建块：`text` / `thinking` / `redacted_thinking`（整块到达，无 delta，`data` 为不透明密文）/ `tool_use`（`id`、`name`） |
| `text_delta` | 追加正文 |
| `thinking_delta` | 追加思考文本 |
| `signature_delta` | 记录该 thinking 块的 `signature`（在 `content_block_stop` 之前到达） |
| `input_json_delta` | 拼接 `partial_json`，`content_block_stop` 时整体解析（空串视为 `{}`） |
| `content_block_stop` | 封闭块 |
| `message_delta` | `delta.stop_reason`（`end_turn`/`tool_use`/`max_tokens`/`stop_sequence`）；`usage.output_tokens` 为**累计值**【官方文档】 |
| `message_stop` | 结束 |
| `ping` | 忽略 |
| `error` | 见 §3.9（首个事件即 error 时转成 HTTP 错误；`overloaded_error` 对应 529） |

**第三方兼容端点的乱序容错**【源码】`infrastructure/ai/shared/streamStateErrors.ts:1-50`：DeepSeek `deepseek-v4-flash` 等可能**不发 `content_block_start` 就直接发 thinking delta**，SDK 会产生 `reasoning part <id> not found` 错误。Netcatty 用正则 `/^(?:reasoning|text)\s+part\s+\S+\s+not\s+found$/i` 识别并静默丢弃，不插入错误消息（否则会拆散 tool_use/tool_result 相邻关系导致下一轮 400 `tool_use ids were found without tool_result blocks immediately after`）。**Swift 建议**：收到未知 index 的 delta 时**隐式创建**对应类型的块，而不是丢弃。

### 3.4 工具结果回传

```json
{ "role": "assistant", "content": [ { "type": "tool_use", "id": "toolu_01", "name": "terminal_execute", "input": { "command": "pwd" } } ] }
{ "role": "user", "content": [ { "type": "tool_result", "tool_use_id": "toolu_01", "content": "{\"ok\":true}" } ] }
```
【官方文档】。tool_result 必须紧跟在含对应 tool_use 的 assistant 之后；Catty 的 tool 消息由 SDK 转成 user 角色（与相邻 user 消息合并）。**Catty 从不设置 `is_error`**：SDK 只对 `error-text`/`error-json` 类型的输出加 `"is_error": true`，而 Catty 的工具结果（包括失败结果 `{"error": "..."}`）一律是 `output.type='text'`【源码】`@ai-sdk/anthropic@4.0.0/src/convert-to-anthropic-prompt.ts:525-534`、`infrastructure/ai/harness/turnDrivers/cattyMessageBuilder.ts:411-419`。Swift 可以选择对失败结果加 `is_error: true`（Anthropic 支持），但这偏离 Netcatty 行为。Anthropic 支持工具结果里放图片（§3.10、附录 A §8.5）。

### 3.5 thinking 块回放（签名绑定）规则

【源码】`infrastructure/ai/harness/anthropicThinkingBinding.ts:1-89`、`cattyTurnDriver.ts:372-382`、`cattyTurnDriver.ts:588-598`、`cattyTurnDriver.ts:671-727`、`cattyMessageBuilder.ts:242-248`：

1. **必须回放**：style=anthropic 时 `preserveReasoning = true`，历史 assistant 的 thinking 块（含 `signature`）原样回传。注释原文："every content[type=thinking] block (with its signature) captured on prior assistant turns must be echoed back verbatim on subsequent requests that carry tools, or the API rejects the turn with \"The `content[].thinking` in the thinking mode must be passed back to the API\""（`cattyTurnDriver.ts:372-379`）。
2. **签名绑定前缀**：签名与"system + tools + 之前全部 messages"绑定。只要客户端改动了前缀（截短 tool_result、删早期轮次、注入压缩摘要），后续签名会失效，报 `"Invalid signature in thinking block. The block is bound to a different conversation."`。
3. **剥离时机**：
   - （需 `providerAllowsAnthropicSignedThinkingRemoval` 为 true）有压缩摘要时构建历史：跳过带签名的 reasoning 部件（未签名的保留）（`cattyMessageBuilder.ts:247-248`、`cattyMessageBuilder.ts:341`）。
   - （需同上为 true）每步 `prepareStep` 若改动了消息（`prepared.didAdjust`）：剥离所有带 `providerOptions.anthropic.signature` 的 reasoning 部件（`cattyTurnDriver.ts:588-598`）。
   - 遇到签名错误（只要 style=anthropic，**该分支不检查** DeepSeek 例外）：剥离后**整轮重试一次**；若没有可剥离的则直接抛错（`cattyTurnDriver.ts:671-727`）。
4. **DeepSeek 例外**：`providerId === 'deepseek'`、或 `baseURL` 含 `deepseek.com`、或模型 ID 含 `deepseek` → **不允许剥离**（DeepSeek 的 Anthropic 兼容端点要求 thinking 块随回放的工具调用一起出现）（`anthropicThinkingBinding.ts:75-88`）。
5. 签名错误识别（`errorClassifier.ts:81-92`）：文本匹配 `/Invalid[\s\S]*signature[\s\S]*thinking|bound to a different conversation/i`，且状态码缺失或为 400。
6. `redacted_thinking`：Netcatty 源码未单独处理；SDK 收到 `redacted_thinking` 块时发 `reasoning-start`，provider 元数据为 `{ anthropic: { redactedData: <data> } }`；回放时 reasoning 部件带 `providerOptions.anthropic.redactedData` 就序列化成 `{"type":"redacted_thinking","data":...}`（有 `signature` 时优先当 thinking 块）。Netcatty 通用地持久化/回放 `providerOptions`（`cattyStreamProcessor.ts:531-548`），所以能原样回放【源码】`@ai-sdk/anthropic@4.0.0/src/anthropic-language-model.ts:1604-1616`、`src/convert-to-anthropic-prompt.ts:611-656`。Swift：原样存 `{"type":"redacted_thinking","data":...}` 并按原位置回放。

### 3.6 SDK 生成请求的确定规则与完整多轮示例

以下规则读自 `@ai-sdk/anthropic@4.0.0` 源码（路径前缀 `@ai-sdk/anthropic@4.0.0/src/`，下文省略前缀）：

| 项目 | 规则 | 证据 |
|---|---|---|
| `max_tokens` | `maxOutputTokens ?? 模型上限`。模型上限按 modelId 子串：`claude-opus-4-7`/`4-8`/`claude-fable-5` 与 `sonnet-4-6`/`opus-4-6` → 128000；`sonnet-4-5`/`opus-4-5`/`haiku-4-5` → 64000；`opus-4-1` → 32000；其他 `claude-sonnet-4-` → 64000；其他 `claude-opus-4-` → 32000；`claude-3-haiku` 和**未知模型** → 4096 | 【源码】`anthropic-language-model.ts:433`、`:2568-2660` |
| 启用 budget 思考 | `max_tokens = 上面的值 + budget_tokens`；如果是已知模型且结果超过模型上限，就截到上限。例：`claude-sonnet-4-5` + high（20000）、未配置 maxTokens → 64000+20000 → 截到 **64000**；未知模型 → 4096+20000 = **24096** | 【源码】`anthropic-language-model.ts:645-674` |
| `thinking` | `{type:'enabled', budgetTokens}` → `"thinking":{"type":"enabled","budget_tokens":N}`；`{type:'adaptive'}` → `"thinking":{"type":"adaptive"}`；**`{type:'disabled'}` 不会出现在线上**（只有 enabled/adaptive 才写 `thinking`）。`enabled` 却没给 budget 时 SDK 用 1024 | 【源码】`anthropic-language-model.ts:421-453`、`:601-616` |
| `output_config` | Catty 给了 `effort` 时 → `"output_config":{"effort":"high"}` | 【源码】`anthropic-language-model.ts:454-462` |
| `temperature` / `top_p` / `top_k` | 启用思考（enabled 或 adaptive）时**全部删除**；`claude-opus-4-7`/`4-8`/`claude-fable-5` 无论是否思考都删除；不思考时，若是 Claude 模型且同时给了 `temperature` 和 `top_p`，删除 `top_p`；`temperature` 被夹到 0–1 | 【源码】`anthropic-language-model.ts:238-252`、`:303-328`、`:618-659` |
| `system` | **总是文本块数组** `[{"type":"text","text":...,"cache_control"?}]`，不会是字符串。Catty 有两段 system（官方端点 prompt cache）时为两个块；第二个及以后的 system 消息如果出现在对话中间，会变成 `role:"system"` 消息并加 beta 头（Catty 不会这样发） | 【源码】`convert-to-anthropic-prompt.ts:135-153` |
| 消息合并 | 相邻的 user 与 tool 消息合并成**一条** `role:"user"` 消息；相邻 assistant 消息合并成一条 | 【源码】`convert-to-anthropic-prompt.ts:155-157`、`:551-553` |
| `tool_use` | `{"type":"tool_use","id","name","input": <对象>}` | 【源码】`convert-to-anthropic-prompt.ts:799-806` |
| `tool_result` | `{"type":"tool_result","tool_use_id","content": <字符串或块数组>,"is_error"?}`。`is_error: true` **只在** output 类型为 `error-text`/`error-json` 时出现；Catty 的工具结果一律 `output.type='text'`（错误也是 `{"error":...}` 文本），所以**线上从不带 `is_error`** | 【源码】`convert-to-anthropic-prompt.ts:510-534`；`infrastructure/ai/harness/turnDrivers/cattyMessageBuilder.ts:403-420` |
| `cache_control` 落点 | 消息级 cacheControl 写在该消息**最后一个内容块**上（user 文本、tool_result 等）；thinking / redacted_thinking 块不能带；值为 `undefined` 时 JSON 中不出现 | 【源码】`convert-to-anthropic-prompt.ts:163-181`、`:378-397`、`:566-579`、`:620-640` |
| 末尾 assistant 文本 | 如果整个请求最后一块是 assistant 且最后一部件是文本，SDK 会 `trim()` 它（Anthropic 不允许预填尾随空白） | 【源码】`convert-to-anthropic-prompt.ts:595-606` |
| `tools` | `{"name","description","input_schema"}`，工具定义带 cacheControl 时有 `cache_control`；`tool_choice` 在 Catty 不传 toolChoice 时**不发** | 【源码】`anthropic-prepare-tools.ts:74-104`、`:387-394` |

**完整多轮请求示例**（官方端点、`claude-sonnet-4-5`、high 思考、未配置 maxTokens；第二次请求）：

```jsonc
{
  "model": "claude-sonnet-4-5",
  "max_tokens": 64000,                                            // 64000 + 20000 → 截到模型上限 64000
  "thinking": { "type": "enabled", "budget_tokens": 20000 },      // 无 temperature / top_p（思考时被删除）
  "system": [
    { "type": "text", "text": "<system prompt 中 '\n\n## Current Scope' 之前的部分>", "cache_control": { "type": "ephemeral" } },
    { "type": "text", "text": "\n\n## Current Scope ...<动态部分>" }
  ],
  "messages": [
    { "role": "user", "content": [
        { "type": "text", "text": "看看磁盘和内存", "cache_control": { "type": "ephemeral" } } ] },   // 倒数第二条 user/tool → 断点
    { "role": "assistant", "content": [
        { "type": "thinking", "thinking": "先查磁盘，再查内存，可以并行", "signature": "EqQBCgIYAhIM..." },
        { "type": "text", "text": "我同时查看磁盘和内存。" },
        { "type": "tool_use", "id": "toolu_a", "name": "terminal_execute", "input": { "sessionId": "t1", "command": "df -h" } },
        { "type": "tool_use", "id": "toolu_b", "name": "terminal_execute", "input": { "sessionId": "t1", "command": "free -m" } } ] },
    { "role": "user", "content": [                                                                   // Catty 的一条 tool 消息（两个结果）
        { "type": "tool_result", "tool_use_id": "toolu_a", "content": "{\"ok\":true,\"output\":\"/dev/sda1 40G 12G ...\"}" },
        { "type": "tool_result", "tool_use_id": "toolu_b", "content": "{\"ok\":true,\"output\":\"Mem: 3936 1200 ...\"}",
          "cache_control": { "type": "ephemeral" } } ] }                                              // 最后一条 user/tool → 断点，落在最后一块
  ],
  "tools": [ { "name": "terminal_execute", "description": "Run a command in a terminal session",
               "input_schema": { "type": "object",
                                 "properties": { "sessionId": { "type": "string" }, "command": { "type": "string" } },
                                 "required": ["sessionId", "command"] } } ],
  "stream": true
}
```

第三轮：本轮 assistant（可能又有 thinking + 文本）追加在后面，下一条用户消息再以 `role:"user"` 追加；断点随之移动到最后两条 user/tool 消息（§6.1）。请求头：`x-api-key`、`anthropic-version: 2023-06-01`；带 PDF 时 SDK 还会加 `anthropic-beta: pdfs-2024-09-25`（§3.10）。

### 3.7 完整 SSE 序列与解析状态机

**推理 → 文本 → 两个并行工具调用 → 结束 + usage**（事件名与字段依据 SDK 的 `anthropicChunkSchema`（`anthropic-api.ts:1000-1466`）与【官方文档】[Anthropic Streaming](https://docs.anthropic.com/en/docs/build-with-claude/streaming "message_start → content_block_start/delta/stop → message_delta → message_stop；ping；error 事件")）：

```text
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
```

（Anthropic 每条 `data:` 前都有对应的 `event:` 行，中间几条为节省篇幅省略。Netcatty 丢弃 `event:` 行，只按 data 里的 `type` 分派，§0.1。流里没有 `[DONE]`。）

**SDK 状态机**（`anthropic-language-model.ts:1476-2517`）：

| 事件 | SDK 行为 | Swift 处理 |
|---|---|---|
| `message_start` | 记录 `usage.input_tokens`、`cache_read_input_tokens`、`cache_creation_input_tokens`（后两者缺失按 0）；`message.stop_reason` 非空时先记结束原因；发 `response-metadata`。`usage.input_tokens` 在 schema 里**必填** | `.responseStarted(id, model)` + 记录输入用量；`input_tokens` 缺失按 0 |
| `ping` | 忽略 | 忽略 |
| `content_block_start` · `text` | 建文本块，id=`String(index)` | 建块 |
| `content_block_start` · `thinking` | 建推理块 | 建块 |
| `content_block_start` · `redacted_thinking` | 建推理块，`redactedData = data` | 存密文，原位回放 |
| `content_block_start` · `tool_use` | 建工具块 `{id, name, input:''}`；`input` 非空对象时先作为初始参数 | `.toolCallStart(id, name)` |
| `text_delta` | `text-delta` | `.textDelta` |
| `thinking_delta` | `reasoning-delta` | `.reasoningDelta` |
| `signature_delta` | 当前块是 thinking 时发空 `reasoning-delta`，元数据 `{anthropic:{signature}}` | `.reasoningSignature(signature)`，挂到当前 thinking 块 |
| `input_json_delta` | 空字符串跳过；否则拼接 | `.toolCallArgsDelta` |
| `content_block_stop` | 文本 → `text-end`；推理 → `reasoning-end`；工具 → `tool-call`，参数为拼接串，**空串改成 `{}`** | 工具块：解析 JSON（空 → `{}`），发 `.toolCall` |
| `message_delta` | `usage.output_tokens`（**累计值**，覆盖而不是相加）；带 `input_tokens`/`cache_*` 时也覆盖；记结束原因 | 覆盖用量，记结束原因 |
| `message_stop` | **这时才发 `finish`**（含结束原因和 usage） | `.finish` |
| `error` | 见 §3.9 | 见 §3.9 |
| 其他未知 `type` | schema 是严格的 discriminated union，**没有兜底分支**：未知事件解析失败 → 发 `error` 部件（流继续） | 未知事件直接忽略，不要报错 |

usage 换算【源码】`convert-anthropic-usage.ts:44-108`：`inputTokens.total = input_tokens + cache_creation_input_tokens + cache_read_input_tokens`，`noCache = input_tokens`，`cacheRead = cache_read_input_tokens`；`outputTokens.total = output_tokens`，Anthropic 不单独报告推理 token（`reasoning` 为 `undefined`）。

两点要注意：

1. 没有 `message_stop` 就断流时，SDK 不会从模型层发 `finish`。Swift 应视为“响应不完整”：已收到的文本保留，未 `content_block_stop` 的工具调用丢弃，不执行。
2. `content_block_start` 缺失时（DeepSeek 等兼容端点，§3.3）SDK 仍按 `String(index)` 发 delta，AI SDK 上层找不到该部件就报 `reasoning part <id> not found`，Netcatty 静默丢弃。Swift 按 §3.3 的建议隐式建块。

### 3.8 `stop_reason` 取值与映射

`mapAnthropicStopReason`【源码】`map-anthropic-stop-reason.ts:6-30`：

| 线上 `stop_reason` | 统一值 | 含义 | Netcatty UI | Swift 建议 UI |
|---|---|---|---|---|
| `end_turn` | `stop` | 正常结束 | 无 | 无；无内容时“模型未返回内容” |
| `stop_sequence` | `stop` | 命中停止序列（Catty 不设停止序列） | 无 | 无 |
| `pause_turn` | `stop` | 服务端工具（web search 等）长任务暂停，需要把回复原样回传继续（Catty 不用服务端工具，正常不会出现） | 无 | 视为结束；可提示“模型暂停，可继续” |
| `tool_use` | `tool-calls` | 请求调用工具 | 执行工具 | 无 |
| `max_tokens` | `length` | 达到 `max_tokens` | **无提示**（`cattyStreamProcessor.ts:245`）【源码】 | “回答因长度上限被截断”+“继续” |
| `model_context_window_exceeded` | `length` | 上下文窗口用尽 | 无提示 | “上下文已满，建议压缩或新开对话” |
| `refusal` | `content-filter` | 模型拒绝（安全策略） | 无提示 | “模型拒绝了该请求” |
| `compaction` | `other` | 服务端上下文压缩（Catty 不启用） | 无 | 无 |
| 缺失 / 其他字符串 | `other` | 未知 | 无 | 有内容不提示；无内容显示原始值 |

`pause_turn`、`refusal` 的含义依据【官方文档】[Handling stop reasons](https://docs.anthropic.com/en/api/handling-stop-reasons "stop_reason 取值：end_turn、max_tokens、stop_sequence、tool_use、pause_turn、refusal 等")。多步继续同样只看是否收到完整工具调用（§1.7）。

### 3.9 流内错误（HTTP 200 后 SSE 里出现的 error）

形态：

```text
event: error
data: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}
```

schema：`{type:'error', error:{type: string, message: string}}`，两个字段都必填【源码】`anthropic-api.ts:1381-1387`。

- **第一个事件就是 error**（在 `message_start` 之前）：SDK 读第一块时把它转成 `APICallError` 抛出。`error.type == "overloaded_error"` → 状态码 **529**、`isRetryable: true`（会被 SDK 自动重试，§0.5）；其他类型 → 状态码 **500**、`isRetryable: false`（**不重试**，尽管 500 平时可重试）【源码】`anthropic-language-model.ts:2519-2552`。
- **`message_start` 之后**出现：发 `error` 部件（`error` = 原始 `{type, message}` 对象），流继续；之后通常不会再有 `message_stop`，所以也没有 `finish`【源码】`anthropic-language-model.ts:2505-2508`。Catty 追加错误消息；若 `message` 匹配签名错误正则则走 §3.5 的剥离重试（`cattyStreamProcessor.ts:688-697`）【源码】。
- `error.type` 与 HTTP 状态的对应（Swift 用于分类和重试判断）【官方文档】[Anthropic Errors](https://docs.anthropic.com/en/api/errors "invalid_request_error 400、authentication_error 401、permission_error 403、not_found_error 404、request_too_large 413、rate_limit_error 429、api_error 500、overloaded_error 529")：`invalid_request_error` 400、`authentication_error` 401、`permission_error` 403、`not_found_error` 404、`request_too_large` 413、`rate_limit_error` 429、`api_error` 500、`overloaded_error` 529。Swift 建议：未输出前遇到 429/500/529 类按可重试处理（比 SDK 多重试 `api_error`、`rate_limit_error`，属于【未确认】的设计选择）。

### 3.10 图片 / 附件输入

用户消息【源码】`convert-to-anthropic-prompt.ts:253-345`：

```json
{ "role": "user", "content": [
  { "type": "text", "text": "这张截图里的报错是什么？" },
  { "type": "image", "source": { "type": "base64", "media_type": "image/png", "data": "iVBORw0KGgo=" } },
  { "type": "document", "source": { "type": "base64", "media_type": "application/pdf", "data": "JVBERi0=" }, "title": "report.pdf" }
] }
```

- 图片 → `image` 块，`source.type = "base64"`（URL 图片则是 `{"type":"url","url":...}`，Catty 只发 base64）。
- PDF → `document` 块，并在请求头加 `anthropic-beta: pdfs-2024-09-25`；`title` = `providerOptions.anthropic.title ?? filename`，Catty 的非图片附件带 `filename`，所以就是文件名【源码】`convert-to-anthropic-prompt.ts:272-310`。`text/plain` 文件 SDK 会转成 `{"type":"document","source":{"type":"text","media_type":"text/plain","data":...}}`（`:311-345`），但 Catty 把文本附件内联进提示（§1.9），线上不会出现。
- 工具结果带图片：`tool_result.content` 变成块数组【源码】`convert-to-anthropic-prompt.ts:399-509`：

```json
{ "type": "tool_result", "tool_use_id": "toolu_s", "content": [
  { "type": "text", "text": "{\"ok\":true,\"captureId\":\"cap_1\"}" },
  { "type": "image", "source": { "type": "base64", "media_type": "image/png", "data": "iVBORw0KGgo=" } }
] }
```

### 3.11 不支持工具时的降级

Netcatty 无降级（§1.10）【源码】。Anthropic 官方端点所有 Claude 3+ 模型都支持工具；风险主要来自 Anthropic 兼容网关后面挂的非 Claude 模型。Swift 按 §1.10 的规则识别报错后重试一次；去掉 `tools` 时，历史里的 `tool_use` / `tool_result` 块也要折叠成文本——Anthropic 是否允许“请求里有 `tool_use` 块但没有 `tools` 定义”【未确认：未在源码或官方文档中查到明确规定，需实测】，保守起见一律折叠。thinking 块折叠后签名失效，应一并去掉。

---

## 4. Google Gemini（style=`google`）

适用：google 预设、手动选 google style 的 provider、opencode-go 的 `gemini-4-argon`。

### 4.1 端点与请求头

- 流式：`POST {baseURL}/models/{model}:streamGenerateContent?alt=sse`；非流式：`POST {baseURL}/models/{model}:generateContent`【源码】`infrastructure/ai/sdkProviders.test.ts:564-567`、`sdkProviders.test.ts:594-597`。默认 baseURL `https://generativelanguage.googleapis.com/v1beta`。
- 头：`x-goog-api-key: <key>`（Bearer 会被 Google 拒绝）【源码】`sdkProviders.test.ts:569`、`infrastructure/ai/modelDiscoveryHeaders.ts:51`。主进程也支持 `?key=` 形式的占位符替换（`electron/bridges/aiBridge.cjs:317-321`），当前 SDK 不使用。
- 流式判定靠 URL，不在 body 里放 `stream`：`assert.equal(streamCalls[0].body.stream, undefined)`【源码】`sdkProviders.test.ts:568`。
- 参考：[Gemini generate-content API](https://ai.google.dev/api/generate-content "generateContent / streamGenerateContent 方法与 usageMetadata 字段定义")。

### 4.2 请求 JSON 示例

```jsonc
{
  "systemInstruction": { "parts": [ { "text": "<Catty system prompt>" } ] },     // 【官方文档】
  "contents": [
    { "role": "user", "parts": [
        { "text": "inspect the host" },
        { "inlineData": { "mimeType": "image/png", "data": "iVBORw0KGgo=" } } ] },
    { "role": "model", "parts": [
        { "text": "Checking." },
        { "functionCall": { "id": "Xk3vB9...", "name": "terminal_execute", "args": { "command": "pwd" } },   // id = SDK 的 toolCallId（§4.6）
          "thoughtSignature": "sig-1" } ] },                                       // 回放：providerOptions.google.thoughtSignature【源码】providerContinuation.test.ts:283-290
    { "role": "user", "parts": [                                                   // 已确认：工具结果用 "user" 角色（§4.6）
        { "functionResponse": { "id": "Xk3vB9...", "name": "terminal_execute",
                                "response": { "name": "terminal_execute", "content": "{\"ok\":true}" } } } ] }   // 已确认：response = {name, content}（§4.6）
  ],
  "tools": [ { "functionDeclarations": [
      { "name": "terminal_execute", "description": "...",
        "parameters": { "type": "object", "properties": { "command": { "type": "string" } } } } ] } ],   // 【官方文档】
  "generationConfig": {
    "maxOutputTokens": 8192,                                                       // 仅配置 maxTokens 时【官方文档字段名】
    "temperature": 0.4,
    "topP": 0.8,
    "thinkingConfig": { "thinkingLevel": "high", "includeThoughts": true }        // 或 { "thinkingBudget": 16384, "includeThoughts": true }，§5.5【源码】cattyReasoning.ts:203-242
  }
}
```

### 4.3 SSE 事件与解析

Netcatty 测试 fixture【源码】`infrastructure/ai/sdkProviders.test.ts:519-529`：

```text
data: {"candidates":[{"content":{"role":"model","parts":[{"text":"streamed "}]}}]}
data: {"candidates":[{"content":{"role":"model","parts":[{"text":"reply"}]},"finishReason":"STOP"}]}
```

思考 / 工具 / 用量【官方文档】[Gemini generate-content API](https://ai.google.dev/api/generate-content "GenerateContentResponse：candidates、promptFeedback、usageMetadata(promptTokenCount/cachedContentTokenCount/candidatesTokenCount/thoughtsTokenCount/totalTokenCount)")：

```text
data: {"candidates":[{"content":{"role":"model","parts":[{"text":"need shell context","thought":true}]}}]}
data: {"candidates":[{"content":{"role":"model","parts":[{"functionCall":{"name":"terminal_execute","args":{"command":"pwd"}},"thoughtSignature":"sig-1"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":1000,"cachedContentTokenCount":900,"candidatesTokenCount":20,"thoughtsTokenCount":12,"totalTokenCount":1032}}
```

| 字段 | 处理 |
|---|---|
| `candidates[0].content.parts[].text` 且无 `thought` | 追加正文 |
| `parts[].text` 且 `thought: true` | 追加思考文本（`includeThoughts: true` 时才会出现） |
| `parts[].functionCall` | 通常**整块到达**（不是增量），`args` 为对象。工具调用 ID = `functionCall.id ?? generateId()`：Gemini 不给 id 时，SDK 用 `@ai-sdk/provider-utils` 的 `generateId` 生成 16 位字母数字随机串（无前缀）【源码】`@ai-sdk/google@4.0.0/src/google-language-model.ts:972-1008`、`src/google-provider.ts:192`；`@ai-sdk/provider-utils@5.0.0/src/generate-id.ts:14-16` |
| `parts[].thoughtSignature` | 存到对应部件的 provider 元数据：工具调用 → `toolCallProviderOptionsById[callId].google.thoughtSignature`；文本 → `textProviderOptions.google.thoughtSignature`【源码】`infrastructure/ai/harness/turnDrivers/cattyStreamProcessor.ts:512-530`、`cattyStreamProcessor.ts:623-647` |
| `finishReason` | `STOP` / `MAX_TOKENS` / `SAFETY` 等；`STOP` 且本步有 functionCall → 工具调用结束（§4.8） |
| `usageMetadata` | `promptTokenCount`、`cachedContentTokenCount`（缓存）、`candidatesTokenCount`、`thoughtsTokenCount`、`totalTokenCount` |
| `promptFeedback.blockReason` | 提示被拦截，无 candidates（§4.9） |

### 4.4 工具结果回传

```json
{ "role": "model", "parts": [ { "functionCall": { "id": "Xk3vB9...", "name": "terminal_execute", "args": { "command": "pwd" } }, "thoughtSignature": "sig-1" } ] }
{ "role": "user",  "parts": [ { "functionResponse": { "id": "Xk3vB9...", "name": "terminal_execute", "response": { "name": "terminal_execute", "content": "{\"ok\":true}" } } } ] }
```
已确认【源码】`@ai-sdk/google@4.0.0/src/convert-to-google-messages.ts:479-489`、`:566-604`：

- 工具结果放在 **`role: "user"`** 的 content 里（不是 `function` 角色）；一条 Catty tool 消息的多个结果放进同一个 `parts` 数组。
- `functionResponse = { id?, name, response: { name, content } }`。`content` 对 Catty 的 `output.type='text'` 就是原字符串；`json` 类型是对象。`id` 是 SDK 的 `toolCallId`（Gemini 给的或 SDK 生成的），总会带上。
- 回放的 `functionCall` 同样带 `id`。官方文档里 `functionResponse` 主要按 **name** 与调用对应，并行调用时按顺序一一对应【官方文档】[Function calling](https://ai.google.dev/gemini-api/docs/function-calling "函数声明 → 模型返回调用 → 应用执行 → 回传结果")；`id` 是附加的。

### 4.5 thoughtSignature 回放

- Netcatty 把签名当不透明 provider 元数据，保存在工具调用/文本部件上，回放时原样附回【源码】`cattyMessageBuilder.ts:349-365`（`textProviderOptions`、`toolCallProviderOptionsById[tc.id]`）。
- Gemini 的 `thought:true` 思考文本本身**不回放**：style=google 时 `preserveReasoning=false`，reasoning 部件被 `pruneMessages` 剥离（`cattyRuntime.ts:274-292`、`cattyTurnDriver.ts:371-382`），但挂在 functionCall 部件上的 `thoughtSignature` 不受影响。
- 来源必须匹配（providerConfigId + providerType + modelId），否则签名不回放（`cattyMessageBuilder.ts:271-276`）。
- Gemini 3（modelId 匹配 `/^gemini-3[.-]/`）回放 `functionCall` 却**没有**签名时，SDK 自动填入官方哨兵值 `"skip_thought_signature_validator"` 并产生 warning，避免 400【源码】`@ai-sdk/google@4.0.0/src/convert-to-google-messages.ts:21-28`、`:459-463`、`:623-638`；`src/google-language-model.ts:224`。官方文档也允许这个值（§4.6 引用）。Swift 的使用范围见 §4.6 末尾的说明。

### 4.6 SDK 生成请求的确定规则与完整多轮示例

以下规则读自 `@ai-sdk/google@4.0.0` 源码（路径前缀 `@ai-sdk/google@4.0.0/src/`，下文省略前缀）：

| 项目 | 规则 | 证据 |
|---|---|---|
| URL | `{baseURL}/{modelPath}:streamGenerateContent?alt=sse`；`modelPath` = modelId 含 `/` 时原样，否则 `models/{modelId}` | 【源码】`google-language-model.ts:551-554`、`get-model-path.ts:1-3` |
| system | 只能出现在开头，全部放进 `systemInstruction.parts[]`（每条一个 `{text}`）；**Gemma 模型**（modelId 以 `gemma-` 开头）不发 `systemInstruction`，改为拼到第一条 user 消息最前面 | 【源码】`convert-to-google-messages.ts:248-258`、`:610-645`；`google-language-model.ts:223`、`:319` |
| user | `{role:"user", parts:[{text} 或 {inlineData:{mimeType,data}}]}` | 【源码】`convert-to-google-messages.ts:260-331` |
| assistant | `role:"model"`；文本 `{text, thoughtSignature?}`（空文本丢弃）；推理 `{text, thought:true, thoughtSignature?}`（Catty 已剥离，不会出现）；工具调用 `{functionCall:{id,name,args}, thoughtSignature?}` | 【源码】`convert-to-google-messages.ts:334-489` |
| 工具结果 | §4.4；Gemini 3 支持把图片放进 `functionResponse.parts`，其他模型把图片作为独立的 `inlineData` 部件 + 一句说明文字 | 【源码】`convert-to-google-messages.ts:65-190`、`:566-599`；`google-language-model.ts:224-225` |
| `tools` | `[{"functionDeclarations":[{name, description: description ?? "", parameters}]}]`；`parameters` 先由 `convertJSONSchemaToOpenAPISchema` 转成 Gemini 接受的 OpenAPI 子集 | 【源码】`google-prepare-tools.ts:248-278` |
| `toolConfig` | Catty 不传 toolChoice → **不发**；只有工具带 `strict: true` 时才发 `{"functionCallingConfig":{"mode":"VALIDATED"}}` | 【源码】`google-prepare-tools.ts:271-278` |
| `generationConfig` | `maxOutputTokens`、`temperature`、`topK`、`topP`、`frequencyPenalty`、`presencePenalty`、`thinkingConfig`；值为 `undefined` 的不出现。`thinkingConfig` = Catty 传的 `providerOptions.google.thinkingConfig`（§5.5） | 【源码】`google-language-model.ts:246-254`、`:279-317` |
| 流式标志 | 不在 body 里；靠 URL（§4.1） | 【源码】同上 |

**完整多轮请求示例**（`gemini-3-flash-preview`、medium 思考；第二次请求，上一步模型并行调用了两个工具）：

```jsonc
// POST https://generativelanguage.googleapis.com/v1beta/models/gemini-3-flash-preview:streamGenerateContent?alt=sse
// x-goog-api-key: <key>
{
  "generationConfig": {
    "thinkingConfig": { "thinkingLevel": "medium", "includeThoughts": true }   // Gemini 3 用 thinkingLevel；2.5 用 thinkingBudget（§5.5）
  },
  "contents": [
    { "role": "user", "parts": [ { "text": "看看磁盘和内存" } ] },
    { "role": "model", "parts": [                                               // thought:true 的推理文本已被 Catty 剥离
        { "text": "我同时查看磁盘和内存。" },
        { "functionCall": { "id": "Xk3vB9aQ2LmP7rTz", "name": "terminal_execute", "args": { "sessionId": "t1", "command": "df -h" } },
          "thoughtSignature": "CiQB0e2Kb..." },                                 // Gemini 3：签名只在第一个 functionCall 上
        { "functionCall": { "id": "Pq8sN1cV4WxY6uJh", "name": "terminal_execute", "args": { "sessionId": "t1", "command": "free -m" } } } ] },
    { "role": "user", "parts": [
        { "functionResponse": { "id": "Xk3vB9aQ2LmP7rTz", "name": "terminal_execute",
            "response": { "name": "terminal_execute", "content": "{\"ok\":true,\"output\":\"/dev/sda1 40G 12G ...\"}" } } },
        { "functionResponse": { "id": "Pq8sN1cV4WxY6uJh", "name": "terminal_execute",
            "response": { "name": "terminal_execute", "content": "{\"ok\":true,\"output\":\"Mem: 3936 1200 ...\"}" } } } ] }
  ],
  "systemInstruction": { "parts": [ { "text": "<Catty system prompt>" } ] },
  "tools": [ { "functionDeclarations": [
      { "name": "terminal_execute", "description": "Run a command in a terminal session",
        "parameters": { "type": "object",
                        "properties": { "sessionId": { "type": "string" }, "command": { "type": "string" } },
                        "required": ["sessionId", "command"] } } ] } ]
}
```

“签名只在第一个 functionCall 上”依据【官方文档】[Thought signatures（存档）](https://web.archive.org/web/20260113214539/https:/ai.google.dev/gemini-api/docs/thought-signatures "Gemini 3 并行函数调用时 thought_signature 只附在第一个 functionCall 部件上；Gemini 2.5 附在第一个部件上（不论类型）；当前轮缺签名报 400；可用 skip_thought_signature_validator 跳过校验")、[Vertex AI Thought signatures](https://docs.cloud.google.com/gemini-enterprise-agent-platform/models/thinking/thought-signatures "并行调用只有第一个 functionCall 带签名；必须先列出所有 functionCall 再列出所有 functionResponse，且顺序一致")：Gemini 3 有函数调用时签名在**第一个 functionCall 部件**上；Gemini 2.5 则在**第一个部件**上（不论类型）；回放时必须“全部 functionCall 在前、全部 functionResponse 在后、顺序一致”，交错排列会 400。Swift 规则很简单：**哪个部件收到签名，就把签名原样挂回哪个部件**，不要挪动、合并或补齐。

> 关于哨兵值的差异：SDK 对 Gemini 3 的**每个**缺签名的 `functionCall` 都写入 `skip_thought_signature_validator`（`convert-to-google-messages.ts:459-463`），包括并行调用中本来就不该有签名的第 2、3 个。官方文档说哨兵值是“最后手段，会影响模型表现”。Swift 建议只在“某一步的第一个 functionCall 缺签名”时写哨兵值，其余保持没有签名【设计建议，偏离 SDK 行为】。

### 4.7 完整 SSE 序列与解析状态机

**推理 → 文本 → 两个并行工具调用 → 结束 + usage**（字段依据 SDK 的 `chunkSchema`（`google-language-model.ts:1533-1557`、内容 schema `:1383-1433`）与【官方文档】[generate-content API](https://ai.google.dev/api/generate-content "GenerateContentResponse：candidates[].content.parts、finishReason、usageMetadata、promptFeedback")）。Gemini 每个 SSE 事件都是一个完整的 `GenerateContentResponse` 片段，没有事件类型字段：

```text
data: {"candidates":[{"content":{"role":"model","parts":[{"text":"先查磁盘，","thought":true}]},"index":0}],"usageMetadata":{"promptTokenCount":1000,"totalTokenCount":1000},"modelVersion":"gemini-3-flash-preview","responseId":"r1"}

data: {"candidates":[{"content":{"role":"model","parts":[{"text":"再查内存，可以并行","thought":true}]},"index":0}],"modelVersion":"gemini-3-flash-preview","responseId":"r1"}

data: {"candidates":[{"content":{"role":"model","parts":[{"text":"我同时查看"}]},"index":0}],"modelVersion":"gemini-3-flash-preview","responseId":"r1"}

data: {"candidates":[{"content":{"role":"model","parts":[{"text":"磁盘和内存。"}]},"index":0}],"modelVersion":"gemini-3-flash-preview","responseId":"r1"}

data: {"candidates":[{"content":{"role":"model","parts":[{"functionCall":{"name":"terminal_execute","args":{"sessionId":"t1","command":"df -h"}},"thoughtSignature":"CiQB0e2Kb..."},{"functionCall":{"name":"terminal_execute","args":{"sessionId":"t1","command":"free -m"}}}]},"finishReason":"STOP","index":0}],"usageMetadata":{"promptTokenCount":1000,"cachedContentTokenCount":900,"candidatesTokenCount":48,"thoughtsTokenCount":40,"totalTokenCount":1088},"modelVersion":"gemini-3-flash-preview","responseId":"r1"}
```

流没有 `[DONE]`，最后一块带 `finishReason` 后连接关闭。

**SDK 状态机**（`google-language-model.ts:563-1080`）：

| 输入 | SDK 行为 | Swift 处理 |
|---|---|---|
| 每块的 `usageMetadata` | 有就覆盖保存（以最后一次为准） | 同 |
| `candidates` 缺失或为空数组 | 直接返回，不做任何事 | 忽略该块 |
| `parts[]` 依序处理 | 保持原顺序 | 保持原顺序 |
| `{text, thought:true}` | 关闭当前文本块；没有推理块就新开（id 为递增数字串）；发 `reasoning-delta` | `.reasoningDelta` |
| `{text}`（无 thought） | 关闭当前推理块；没有文本块就新开；发 `text-delta`；带 `thoughtSignature` 时作为该块元数据 | `.textDelta`；签名存到当前文本段 |
| `{text:"", thoughtSignature}` | 空文本：若有当前文本块，发一个空 `text-delta` 只为携带签名 | 只更新签名 |
| `{functionCall:{name,args}}`（完整） | `id ?? generateId()`；依次发 `tool-input-start`、`tool-input-delta`（整段 JSON）、`tool-input-end`、`tool-call`；`hasToolCalls = true` | `.toolCall(id, name, argsJSON)`；签名挂到这个调用 |
| `{functionCall:{name}}` 无 `args` | 作为无参调用，`input = "{}"` | 同 |
| `functionCall.partialArgs` / `willContinue` | 流式函数参数（仅 Vertex 开启 `streamFunctionCallArguments` 时出现，Catty 不用） | 可忽略 |
| `candidate.finishReason` 非空 | 映射结束原因（§4.8）；同时记录 `promptFeedback`、`safetyRatings`、`finishMessage` 到 provider 元数据 | `.finish` 的原因 |
| 流结束（flush） | 关闭未关闭的文本/推理块，发 `finish` | 同 |

usage 换算【源码】`convert-google-usage.ts:18-58`：`inputTokens.total = promptTokenCount`，`cacheRead = cachedContentTokenCount`，`noCache = prompt - cached`；`outputTokens.total = candidatesTokenCount + thoughtsTokenCount`，`reasoning = thoughtsTokenCount`。注意 Gemini 的 `candidatesTokenCount` **不含**思考 token，与 OpenAI 不同。

Gemini 的 chunk schema 很宽松（所有字段 `nullish`，未知字段忽略），只取 `candidates[0]`。Swift 同样只看第一个 candidate。

### 4.8 `finishReason` 取值与映射

`mapGoogleFinishReason`【源码】`map-google-finish-reason.ts:3-29`：

| 线上 `finishReason` | 统一值 | 含义 | Netcatty UI | Swift 建议 UI |
|---|---|---|---|---|
| `STOP` + 本步有 functionCall | `tool-calls` | 请求调用工具 | 执行工具 | 无 |
| `STOP` | `stop` | 正常结束 | 无 | 无；无内容 → “模型未返回内容” |
| `MAX_TOKENS` | `length` | 达到 `maxOutputTokens`（思考 token 也算在内） | **无提示**（`cattyStreamProcessor.ts:245`）【源码】 | “回答因长度上限被截断”+“继续” |
| `SAFETY`、`RECITATION`、`BLOCKLIST`、`PROHIBITED_CONTENT`、`SPII`、`IMAGE_SAFETY` | `content-filter` | 安全/版权/敏感信息拦截 | 无提示 | “内容被 Google 安全策略拦截（原因：<原值>）”；有 `finishMessage` 时一并显示 |
| `MALFORMED_FUNCTION_CALL` | **`error`** | 模型生成的函数调用格式错误 | 无提示，回复通常为空 | “模型生成的工具调用格式错误，可重试” |
| `FINISH_REASON_UNSPECIFIED`、`OTHER`、其他字符串 | `other` | 未知 | 无 | 有内容不提示；无内容显示原始值 |
| 从未出现 `finishReason`（如 prompt 被拦截） | `other`（初值） | 见 §4.9 | 空回复 | 见 §4.9 |

### 4.9 流内错误与 `promptFeedback`

**1. SSE 里的 error 帧**。Gemini 流式中途出错时可能发 `data: {"error":{"code":500,"message":"...","status":"INTERNAL"}}`（与 HTTP 错误体同形，`google-error.ts:9-19` 定义了这个形状，但只用于非 2xx 响应）。SDK 的流 chunk schema **没有 `error` 字段**且所有字段可空，所以这一帧会“解析成功”且 `candidates` 为空 → **被静默忽略**【源码】`google-language-model.ts:640-663`、`:1533-1557`。Netcatty 也没有额外处理，用户看到的是“回复突然结束”。流内是否真的会出现这种帧【未确认：官方文档没有描述流式中途的错误格式，需抓包】。

Swift 建议：每个 data payload 先看顶层有没有 `error` 对象；有就按 HTTP 错误处理（状态码取 `error.code`，文案取 `error.message`），在“尚未输出”时允许重试（§0.5）。

**2. prompt 被拦截（`promptFeedback.blockReason`）**：

```text
data: {"promptFeedback":{"blockReason":"SAFETY","safetyRatings":[{"category":"HARM_CATEGORY_DANGEROUS_CONTENT","probability":"HIGH"}]},"usageMetadata":{"promptTokenCount":120,"totalTokenCount":120}}
```

没有 `candidates`，SDK 直接跳过该块，结束原因保持 `other`，`promptFeedback` 也只有在出现 `finishReason` 时才写入元数据——这里不会写入【源码】`google-language-model.ts:658-663`、`:1039-1057`。Netcatty 的结果是一条空回复。`blockReason` 的取值（`SAFETY`、`OTHER`、`BLOCKLIST`、`PROHIBITED_CONTENT`、`IMAGE_SAFETY` 等）依据【官方文档】[generate-content API](https://ai.google.dev/api/generate-content "PromptFeedback.blockReason：BLOCK_REASON_UNSPECIFIED、SAFETY、OTHER、BLOCKLIST、PROHIBITED_CONTENT、IMAGE_SAFETY")。

Swift 建议：看到 `promptFeedback.blockReason` 就结束本步，显示“请求被 Google 拦截（原因：<blockReason>）”，不要显示成空回复。

**3. 非 2xx**：错误体 `{"error":{"code":400,"message":"...","status":"INVALID_ARGUMENT"}}`，SDK 取 `error.message`【源码】`google-error.ts:9-26`。走 §0.4 的统一处理。

### 4.10 图片 / 附件输入

用户消息【源码】`convert-to-google-messages.ts:272-322`：

```json
{ "role": "user", "parts": [
  { "text": "这张截图里的报错是什么？" },
  { "inlineData": { "mimeType": "image/png", "data": "iVBORw0KGgo=" } },
  { "inlineData": { "mimeType": "application/pdf", "data": "JVBERi0=" } }
] }
```

- 所有 base64 文件（图片、PDF 等）一律 `inlineData`，`data` 是**纯 base64**（不带 `data:` 前缀）。URL 文件是 `fileData:{mimeType,fileUri}`，Catty 不用。
- 工具结果带图片：Gemini 3 →
  `{"functionResponse":{"id","name","response":{"name","content":"<文本>"},"parts":[{"inlineData":{"mimeType":"image/png","data":"..."}}]}}`；
  其他模型 → 一个只含文本的 `functionResponse`，后面跟独立的 `{"inlineData":...}` 和 `{"text":"Tool executed successfully and returned this image as a response"}`【源码】`convert-to-google-messages.ts:65-190`。

### 4.11 不支持工具时的降级

Netcatty 无降级（§1.10）【源码】。Google 官方的 Gemini 模型都支持函数调用；Gemma 系列在 Gemini API 上是否支持 `functionDeclarations`【未确认：未查到官方明确说明】。Swift 按 §1.10 识别报错后重试一次：去掉 `tools`，把历史里的 `functionCall` / `functionResponse` 部件折叠成文本部件，同时丢掉 `thoughtSignature`。

---

## 5. 推理内容回传与思考深度

### 5.1 总表：哪些推理数据必须在后续轮次回传

| 协议 | 回传内容 | 何时回传 | 存储位置（Netcatty `ProviderContinuation`） | 出处 |
|---|---|---|---|---|
| Chat Completions | assistant 消息上的 `reasoning_content` 字符串 | 该 assistant 消息**带 `tool_calls`**，或**紧跟在 tool 结果之后**；且本轮模型确实流出过 `reasoning_content`（或历史 `thinking` 可作回退） | `openAIChatAssistantFields.reasoning_content` | `infrastructure/ai/providerContinuation.ts:296-410`、`cattyMessageBuilder.ts:178-193` |
| Responses | `reasoning` item（`id` + `encrypted_content` + summary） | 每轮（无状态），尤其必须与配对的 function_call/output 一起 | `reasoningParts[].providerOptions.openai.{itemId, reasoningEncryptedContent}` | §2.6 |
| Anthropic | `thinking` 块（`thinking` + `signature`）、`redacted_thinking` 块 | 每轮原样回传（含工具的请求尤其必须） | `reasoningParts[].providerOptions.anthropic.signature` | §3.5 |
| Gemini | 部件上的 `thoughtSignature` | 回放对应的 functionCall / text 部件时 | `toolCallProviderOptionsById[id].google.thoughtSignature`、`textProviderOptions.google.thoughtSignature` | §4.5 |

通用前提：只有**来源匹配**（`providerConfigId` + `providerType` + `modelId` 全等）的 continuation 才回放；换模型/换配置后旧推理不发送（`providerContinuation.ts:286-294`、`cattyMessageBuilder.ts:271-276`）。合并时来源变化会丢弃旧 continuation（`providerContinuation.ts:228-234`）。

### 5.2 Chat Completions `reasoning_content` 回传（DeepSeek 思考模式等）

**抓取**【源码】`infrastructure/ai/providerContinuation.ts:315-335`、`infrastructure/ai/sdk/providers.ts:117-156`：
1. 对每个原始 chunk，拼接所有 `choices[*].delta.reasoning_content`（或非流式 `message.reasoning_content`）。
2. 抓到的内容先进入 `pendingFields`；当某个 chunk 含非空 `tool_calls` 时，为本次响应在共享数组末尾分配**一个槽位**并把 pending 刷入；之后再抓到的 reasoning 继续合并进同一槽位（字符串拼接）。
3. 同时 `cattyStreamProcessor` 把 `{ reasoning_content }` 持久化到该 assistant 消息的 `providerContinuation.openAIChatAssistantFields`，并把文本追加到 `thinking`（`cattyStreamProcessor.ts:375-395`、`cattyStreamProcessor.ts:550-576`）。

**注入**【源码】`applyOpenAIChatContinuationToBody`，`providerContinuation.ts:368-410`（在主进程发出前改写 JSON body，`providers.ts:509-514`）：

```ts
let fieldIndex = 0; let previousMessageWasTool = false;
messages.map((message) => {
  const isToolMessage = message.role === 'tool';
  const needsContinuationFields = message.role === 'assistant'
    && (hasToolCalls(message) || previousMessageWasTool);
  previousMessageWasTool = isToolMessage;
  if (!needsContinuationFields) return message;
  const fields = compactAssistantFields(assistantFieldsByContinuationMessage[fieldIndex]);  // 去掉 undefined/null/'' 值
  fieldIndex += 1;                                                                        // 无论有无值都推进
  if (!fields) return message;
  return { ...message, ...mergeAssistantFields(message, fields) };
});
```

槽位数组 = 历史中满足同一条件的 assistant 消息各自的字段（`collectOpenAIChatAssistantFieldsForMessages`，`cattyMessageBuilder.ts:178-193`）+ 本轮工具循环中实时新增的槽位。**顺序对齐是关键**：两边用完全相同的"带 tool_calls 或跟在 tool 后"判定。

**历史回退**（`getOpenAIChatAssistantFieldsForHistoryMessage`，`providerContinuation.ts:296-313`）：没有匹配来源的 continuation 时，若 `message.providerId === source.providerType` 且（`source.modelId` 为空或 `message.model === source.modelId`）且 `message.thinking.trim()` 非空 → 用 `{ reasoning_content: thinking }`。

测试样例（`providersBridgeFetch.test.ts:270-364`）：两轮工具调用后第三次请求中，`messages[1].reasoning_content === 'first tool reasoning'`、`messages[3].reasoning_content === 'second tool reasoning'`。

> 适用于**所有** Chat Completions provider（不限 DeepSeek）——只要模型流出了 `reasoning_content`。Responses 模式下不注入（`cattyMessageBuilder.ts:288-293`）。

Swift 简化实现：每个 assistant 消息对象直接保存 `reasoningContent: String?`；序列化 Chat 请求时，对"带 tool_calls 或前一条是 tool"的 assistant 消息写入 `"reasoning_content"`（非空才写）。

### 5.3 有效思考深度的计算

```
effective = chipEffort.trim() 非空 ? chipEffort : providerDefault.trim().toLowerCase()   // '' 或 'default' → 不发送
levels    = cattyReasoningLevelsForSelection(provider, modelId)
resolved  = levels 非空 ? resolveVisibleCattyThinkingLevel(levels, effective) : effective
```
【源码】`infrastructure/ai/cattyReasoning.ts:59-68`、`cattyReasoning.ts:135-148`。

`resolveVisibleCattyThinkingLevel`（`cattyReasoning.ts:411-431`）：`REASONING_RANK = ['off','minimal','low','medium','high','xhigh','max']`。命中则原样；`off` 不可用时取 `minimal`（若有）否则 `levels[0]`；未知值取 `levels[0]`；否则先找**更高**的最近可用级别，再找更低的。

### 5.4 各协议可选级别（UI 芯片 / 合法输入）

`CATTY_REASONING_LEVELS = ['off', 'low', 'medium', 'high']`（`infrastructure/ai/composerPicker.ts:4`）。

| 协议 | 模型条件 | 可选级别 | 出处 |
|---|---|---|---|
| openai | 已知不支持：`/gpt-5(?:\.\d+)?-chat/` 或 `/(^\|\/)(?:chat)?gpt-(?:4(?:o\|[.-]\|$)\|3\.5(?:[.-]\|$))/` | `[]`（不发送） | `cattyReasoning.ts:434-441` |
| openai | 不像推理模型（见下方正则）且非"custom + 显式默认" | `[]` | `cattyReasoning.ts:363-373` |
| openai | 不像推理模型，但 `providerId==='custom'` 且 `advancedParams.reasoningEffort` 合法 | `low, medium, high, xhigh, max` | 同上 |
| openai | `/deepseek-(?:v?4\|v4\.1)/` | `low, medium, high, xhigh, max` | `cattyReasoning.ts:312-316`、`376` |
| openai | `/gpt-5(?:\.\d+)?-codex-max/` 或 `/(?:^\|\/)gpt-5\.5(?:-\d{4}-\d{2}-\d{2})?$/`，且支持 none | `off, low, medium, high, xhigh` | `cattyReasoning.ts:322-327`、`377-381` |
| openai | 同上但不支持 none | `low, medium, high, xhigh` | 同上 |
| openai | `/gpt-5\.(?:[1-9]\d*)/`（GPT-5.1+，支持 `none`） | `off, low, medium, high` | `cattyReasoning.ts:293-297`、`382` |
| openai | `/gpt-5/`（原版 GPT-5，支持 `minimal`） | `minimal, low, medium, high` | `cattyReasoning.ts:300-305`、`383` |
| openai | 其他推理模型 | `low, medium, high` | `cattyReasoning.ts:384` |
| anthropic | 非 Claude 3.7+/4+/5+ | `[]` | `cattyReasoning.ts:276-281` |
| anthropic | 3.7 ~ 4.5（budget 思考），可关闭 | `off, low, medium, high` | `cattyReasoning.ts:394-398` |
| anthropic | 4.6（adaptive），可关闭 / 不可关闭 | `off, low, medium, high, max` / `low, medium, high, max` | `cattyReasoning.ts:399-403` |
| anthropic | 4.7+ / 5+（adaptive + xhigh），可关闭 / 不可关闭（fable、mythos） | `off, low, medium, high, xhigh, max` / `low, medium, high, xhigh, max` | 同上；测试 `cattyReasoning.test.ts:532-566` |
| google | 不匹配 `/gemini-3\|gemini-2\.5\|gemini-2\.0-flash-thinking\|thinking/` | `[]` | `cattyReasoning.ts:283-286` |
| google | Gemini 3：`flash-lite-image` | `minimal, high` | `cattyReasoning.ts:447-456` |
| google | Gemini 3：`gemini-3.7` 且 `flash` | `low, medium, high` | 同上 |
| google | Gemini 3：含 `pro` 不含 `flash`：`gemini-3.1` → `low, medium, high`；否则 `low, high` | 同上 |
| google | Gemini 3：含 `flash` | `minimal, low, medium, high` | 同上 |
| google | Gemini 3：其他 | `low, medium, high` | 同上 |
| google | 非 Gemini 3，可关闭（`/flash-lite\|flash/` 且无 `pro`） | `off, low, medium, high` | `cattyReasoning.ts:356-361`、`458-461` |
| google | 非 Gemini 3，不可关闭 | `low, medium, high` | 同上 |

"像推理模型"判定 `openaiModelLikelySupportsReasoning`（`cattyReasoning.ts:330-343`，小写后）：`/(^|[^a-z0-9])o[1-4]([^a-z0-9]|$)/`、`/gpt-5/`、`/gpt-oss/`、`/reasoner|reasoning/`、`/deepseek-r1/`、graded（DeepSeek V4）、`/grok-4/` 任一命中（且不是 chat 快照）。

Claude 版本解析 `parseClaudeModel`（`cattyReasoning.ts:476-500`）：
```
/claude-(opus|sonnet|haiku|fable|mythos)(?:-preview)?(?:[-.](\d+)(?:[-.](\d+))?)?/   // 无主版本号时 major 默认 5
/claude-3[-.]7/                                                                    // → sonnet 3.7
/claude-(\d+)(?:[-.](\d+))?/                                                       // 裸 claude-N-M
```
minor ≥ 100（日期后缀如 `20250514`）视为 0。adaptive = major ≥ 5 或 4.6+；xhigh = major ≥ 5 或 4.7+；可关闭 = family 不是 `fable`/`mythos`。

### 5.5 思考深度 → 线上参数映射

【源码】`infrastructure/ai/cattyReasoning.ts:5-15`、`135-265`；测试 `cattyReasoning.test.ts`。

| resolved | OpenAI Chat | OpenAI Responses | Anthropic budget 型（3.7–4.5） | Anthropic adaptive（4.6） | Anthropic adaptive（4.7+/5） | Gemini 3 | Gemini 2.5 |
|---|---|---|---|---|---|---|---|
| `off` | GPT-5.1+：`"reasoning_effort":"none"`；否则不发 | `"reasoning":{"effort":"none"}`（同条件） | 不发 | Catty 给 SDK `thinking:{type:'disabled'}`（fable/mythos 不给），但 SDK **不把 disabled 写到线上**，等于不发 `thinking`【源码】`@ai-sdk/anthropic@4.0.0/src/anthropic-language-model.ts:421-453` | 同左 | （级别表无 off，已被映射） | 可关闭模型：`thinkingConfig:{thinkingBudget:0, includeThoughts:false}`；否则不发 |
| `minimal` | `"reasoning_effort":"minimal"` | `"reasoning":{"effort":"minimal"}` | （不在级别表） | `effort:"low"` | `effort:"low"` | `thinkingLevel:"minimal", includeThoughts:false` | （不在级别表） |
| `low` | `"low"` | `{"effort":"low"}` | `thinking:{type:"enabled", budget_tokens:4000}` | `thinking:{type:"adaptive"}` + `output_config:{effort:"low"}` | 同左 | `thinkingLevel:"low", includeThoughts:true` | `thinkingBudget:1024, includeThoughts:true` |
| `medium` | `"medium"` | `{"effort":"medium"}` | `budget_tokens:10000` | adaptive + `effort:"medium"` | 同左 | `thinkingLevel:"medium"` | `thinkingBudget:8192` |
| `high` | `"high"` | `{"effort":"high"}` | `budget_tokens:20000` | adaptive + `effort:"high"` | 同左 | `thinkingLevel:"high"` | `thinkingBudget:16384` |
| `xhigh` | `"xhigh"`（仅级别表含 xhigh 的模型） | `{"effort":"xhigh"}` | 钳到 high → `20000` | 钳到 `effort:"max"` | `effort:"xhigh"` | 钳到 `high` | 钳到 `16384` |
| `max` | `"max"`（DeepSeek V4 / custom 显式） | `{"effort":"max"}` | 钳到 high → `20000` | `effort:"max"` | `effort:"max"` | 钳到 `high` | 钳到 `16384` |

关键测试：
- `buildCattyReasoningProviderOptions({providerId:'anthropic'}, 'max', 'claude-sonnet-4-5')` → `{ anthropic: { thinking: { type: 'enabled', budgetTokens: 20_000 } } }`（`cattyReasoning.test.ts:567-571`）。
- `'xhigh'` on `claude-opus-4-6` → `{ thinking: { type: 'adaptive' }, effort: 'max' }`（`cattyReasoning.test.ts:543-546`）。
- GPT-5.5 `xhigh`/`max` → `reasoning_effort: 'xhigh'`（Chat）/ `reasoning.effort: 'xhigh'`（Responses）（`cattyReasoning.test.ts:482-503`）。
- DeepSeek V4 / custom 别名 `max` → `max`（`cattyReasoning.test.ts:505-530`）。
- `deepseek-chat` 即使配置默认 high 也不发；`deepseek-reasoner` 发 `high`（`cattyReasoning.test.ts:635-640`）。
- 已知不支持模型（`gpt-4o`、`gpt-4.1`、`gpt-5-chat-latest` 等）不发（`cattyReasoning.test.ts:624-632`）。

预算预留（仅用于本地上下文预算，不上线）：`estimateReasoningOutputReserve` 取 `anthropic.thinking.budgetTokens` 或 `google.thinkingConfig.thinkingBudget`（`cattyReasoning.ts:71-84`）。

---

## 6. Prompt Cache 相关字段

### 6.1 Anthropic：显式 `cache_control`（仅官方端点）

【源码】`infrastructure/ai/harness/cattyPromptCache.ts:1-56`：

```ts
const CACHE_CONTROL = { type: 'ephemeral' } as const;
officialEndpoint = new URL(endpoint.baseURL || 'https://api.anthropic.com').origin === 'https://api.anthropic.com';
const enabled = /^anthropic(?:\.|$)/.test(provider) && officialEndpoint;
const boundary = systemPrompt.indexOf('\n\n## Current Scope');
```

| 位置 | 规则 |
|---|---|
| 启用条件 | SDK provider 名以 `anthropic` 开头（即 style=anthropic）**且**解析后的 baseURL 的 origin 恰为 `https://api.anthropic.com`。任何兼容网关（含 openrouter/ollama 回退地址）一律不发（测试 `cattyPromptCache.test.ts:239-258`） |
| system | 在 `'\n\n## Current Scope'` 处切成两段：第一段（静态）带 `cache_control: {type:'ephemeral'}`；第二段（含该标记起的动态部分）不带。找不到标记则整段带缓存（`cattyPromptCache.ts:21-31`；测试 `cattyPromptCache.test.ts:224-232`） |
| messages | 从后往前找**最后两条** `role` 为 `user` 或 `tool` 的消息加断点；其他消息上 Catty 先前加的 `cacheControl`/`cache_control` 一律清除（保证最多 2 个移动断点 + 1 个 system 断点）（`cattyPromptCache.ts:36-54`）。每个 step（`prepareStep`）重新计算 |
| 线上落点 | SDK 把消息级 `cacheControl` 写到该消息**最后一个内容块**上（tool 消息即最后一个 `tool_result` 块；thinking 块不能带）【源码】`@ai-sdk/anthropic@4.0.0/src/convert-to-anthropic-prompt.ts:163-181`、`:378-397`（Netcatty 测试也断言最后一条消息 JSON 中含 `cache_control`，`cattyPromptCache.test.ts:232`）。tool 消息在线上是 user 角色的 `tool_result` 块 |
| 不改签名内容 | 不触碰 reasoning（签名）内容 |

缓存命中读取：`message_start.message.usage.cache_read_input_tokens` → `cachedPromptTokens`（测试 900）。

### 6.2 OpenAI / 兼容端点：隐式缓存

- Catty **不发送** `cache_control`、`prompt_cache_key` 或任何缓存参数（源码无 `prompt_cache_key`；测试断言 OpenAI 兼容请求不含 `cache_control`，`cattyPromptCache.test.ts:185`）。
- 依赖"前缀不变"获得隐式缓存：Catty 刻意保持已发送消息是下一次请求的**精确前缀**（工具结果不重写、history 回放与 live 结果字节一致），测试 `assertRequestPrefix`（`cattyPromptCache.test.ts:164-213`）；requestPayloadCompression 注释也说明是为了保留 prompt-cache 前缀（`infrastructure/ai/requestPayloadCompression.ts:263-268`）。
- OpenCode：`x-opencode-session` 头用于路由与 prompt cache 亲和（附录 A §5.2）。
- 命中读取：Chat `usage.prompt_tokens_details.cached_tokens`（DeepSeek `prompt_cache_hit_tokens` 归一化，§1.5）；Responses `usage.input_tokens_details.cached_tokens`【官方文档】。

### 6.3 Gemini

- Catty 不使用 `cachedContent`；命中读取 `usageMetadata.cachedContentTokenCount`【官方文档】。

---

## 7. 错误分类与重试

### 7.1 `classifyError` 全部类别

【源码】`infrastructure/ai/errorClassifier.ts:148-208`。输出 `{ type, message, retryable }`，`type` 取值域为 `'network' | 'auth' | 'timeout' | 'provider' | 'agent' | 'unknown'`（`infrastructure/ai/types.ts:223-227`），但 `classifyError` 实际只产生 `network` / `provider` / `unknown`。按顺序判断：

| # | 类别 | 匹配条件（原文） | type | retryable | 文案（原文，`${sanitizedRaw}` 为清洗后原始错误） |
|---|---|---|---|---|---|
| 1 | 请求过大 | `isRequestTooLargeError`：`statusCode === 413` 或 `/\brequest entity too large\b/i` 或 `/\b413\b(?!\s*ms\b).*\b(payload\|request\|too large\|entity)\b/i`（对 message + `\n` + responseBody） | `network` | `false` | `` `Request too large (HTTP 413). The AI gateway rejected the payload — this usually means the request body exceeded the proxy's size limit (for example nginx \`client_max_body_size\`). Try sending a shorter message, fewer/smaller attachments, or raising the proxy limit.\n\nRaw: ${sanitizedRaw}` `` |
| 2 | 网关错误 | `statusCode === 502 \|\| 503 \|\| 504` | `network` | **`true`** | `` `AI gateway error (HTTP ${statusCode}). The proxy in front of the provider returned an error — the upstream AI service may be unreachable or timing out.\n\nRaw: ${sanitizedRaw}` `` |
| 3 | HTML 错误页 | message 或 responseBody `looksLikeHtml` | `provider` | `false` | `` `The server returned an HTML error page instead of a JSON response. This almost always means a proxy (nginx / CDN / gateway) between you and the AI provider intercepted the request — commonly due to a size limit, auth failure, or the upstream service being down.\n\nRaw: ${sanitizedRaw}` `` |
| 4 | 解析失败 | `looksLikeZodParseError` | `provider` | `false` | `` `The AI response could not be parsed as a valid chat completion. A proxy may have replaced or truncated the response body, or the provider returned a non-standard format. If you just sent a large request, check for a request-size limit on any intermediate proxy.\n\nRaw: ${sanitizedRaw}` `` |
| 5 | 其他 | — | `unknown` | `false` | `sanitizedRaw` |

辅助规则：
- **原始消息**：`Error.message` / 字符串 / `{message}` / `JSON.stringify(error)`；空则 `'Unknown error'`（`errorClassifier.ts:9-21`、`149`）。
- **状态码提取**（`errorClassifier.ts:29-50`）：先看 `error.statusCode`、`error.status`、`error.cause.statusCode`；否则依次用正则：
  ```
  /\bHTTP\s*(4\d{2}|5\d{2})\b/i
  /\bstatus(?:Code)?\s*[:=]?\s*(4\d{2}|5\d{2})\b/i
  /\bcode\s*[:=]\s*(4\d{2}|5\d{2})\b/i
  /^\s*(4\d{2}|5\d{2})\b(?!\s*ms\b)/i
  ```
  （主进程流错误格式正是 `HTTP ${statusCode}: ${errorDetail}`，可被第一条命中。）
- **HTML 判定**（`errorClassifier.ts:94-121`）：小写后前 200 字符（去前导空白）以 `<!doctype html`、`<html`、`<head`、`<body` 开头；或全文含 `<!doctype html`、`<html>`、`<html `，或匹配 `/<center>\s*<h1>/`。
- **解析错误判定**（`errorClassifier.ts:123-134`）：`/\bExpected '[^']+' to be (a|an) /i`、`/\binvalid json response\b/i`、`/\btype validation failed\b/i`。
- **清洗** `sanitizeErrorMessage`（`errorClassifier.ts:210-231`）：
  - 路径 → `<path>`：`/(?:\/Users\/|\/home\/|\/tmp\/|\/var\/|[A-Z]:\\)[^\s"'`,;)}\]>]*/gi`
  - 带凭证 query 的 URL → `<url-redacted>`：`/https?:\/\/[^\s"']*[?&](key|token|api_key|apikey|secret|access_token|auth)=[^\s"'&]*/gi`
  - 超过 `MAX_ERROR_MESSAGE_LENGTH = 500` 截断并加 `...`
- **UI**：`retryable` 为 true 时消息下显示"重试"按钮（`components/ai/ChatMessageList.tsx:893`）；错误以一条 `role:'assistant', content:'', errorInfo` 消息追加（`application/state/useAIChatStreaming.ts:187-207`、`cattyStreamProcessor.ts:673-712`）。用户取消（`signal.aborted`）不报错。
- **被静默忽略的错误**：SDK 内部状态错误 `/^(?:reasoning|text)\s+part\s+\S+\s+not\s+found$/i`（§3.3）。
- **视觉不支持错误**：见附录 A §8.4（独立识别函数，不在 `classifyError` 中）。

### 7.2 Anthropic 签名错误（专用重试）

`isInvalidAnthropicThinkingSignatureError`（`errorClassifier.ts:81-92`）：combined 文本匹配 `/Invalid[\s\S]*signature[\s\S]*thinking|bound to a different conversation/i`，且提取到的状态码为 `undefined` 或 `400`。仅 style=anthropic 时触发"剥离签名推理后重试一次"（§3.5、§7.3）。

### 7.3 请求过大（413）重试：`cattyRequestTooLargeRetry`

触发：流读取异常或 `error` chunk 满足 `isRequestTooLargeError` → 包装为 `CattyRequestTooLargeRetryError`（`name = 'CattyRequestTooLargeRetryError'`，`statusCode = 413`，携带 `cattyHadToolProgress`、原 `status`、`responseBody`）（`infrastructure/ai/cattyRequestTooLargeRetry.ts:29-45`、`cattyStreamProcessor.ts:488-498`、`cattyStreamProcessor.ts:680-687`）。

策略（`infrastructure/ai/harness/turnDrivers/cattyTurnDriver.ts:618-670`）：**每轮只重试 1 次**，无退避：
1. 若本轮已有工具进展（`hadToolProgress`，即已收到过 tool-call/tool-result）：从最新会话重建历史（保留已完成的工具调用/结果），新建一条 assistant 消息继续；收集已执行过的终端写命令指纹，启用"写操作回放保护"（避免重复执行，`ctx.toolResultDedup.enableWriteReplay`）。
2. 否则：清空当前 assistant 消息（content、thinking、providerContinuation、toolCalls、errorInfo、executionStatus、pendingApproval）。
3. 强制上下文压缩：`compactMessages(retryBaseMessages, { force: true, compressForRequestTooLargeRetry: true })`，trigger 记为 `'413-retry'`，且**不传** `maxToolResultChars`，从而走紧急上限（`cattyTurnDriver.ts:405-431`）。
4. 再 `prepareMessagesForStream` 后重跑一次 `runStream`；再次失败直接抛出给 `reportStreamError`。

紧急压缩做了什么（`infrastructure/ai/requestPayloadCompression.ts:1-333`）：

| 对象 | 处理 | 常量 |
|---|---|---|
| user 文本 | **不动**（避免改坏用户命令） | — |
| assistant/system 字符串、非 user 的 text 部件 | 去 ANSI、合并 `\r` 帧、去控制字符、长 base64 → `[base64-like payload omitted: N chars]`、≥4 连续空行压成 3、长行（>2000）截中间、相同行连续重复只留 3 行；然后头尾截断 | `RETRY_MAX_MESSAGE_TEXT_CHARS = 8_000`、`MAX_VERBOSE_LINE_CHARS = 2_000` |
| tool-result 文本/JSON | 同上压缩后头尾截断 | `RETRY_MAX_TOOL_RESULT_CHARS = 4_000` |
| 截断标记 | `"\n\n[... output truncated for request size ...]\n\n"`；默认头 20%（≥ `HEAD_CHARS = 800`）、余下给尾（`TAIL_CHARS = 4_000` 为最小参考） | `requestPayloadCompression.ts:4-9`、`94-136` |
| 图片/文件附件 | 413 重试时（`preserveAttachments` 不为 true）替换为文本：`` `[${label} attachment omitted to keep the AI request small: ${details}]` ``；工具结果中的文件 → `[image omitted for request size: filename=…, mediaType=…]` | `requestPayloadCompression.ts:205-333` |

### 7.4 超时常量

**Renderer（`streamText` 超时，`infrastructure/ai/harness/streamTimeouts.ts:1-54`）**：

```ts
const THIRTY_MINUTES_MS = 30 * 60 * 1000;
const TEN_MINUTES_MS = 10 * 60 * 1000;
const TWO_MINUTES_MS = 2 * 60 * 1000;
const NINETY_SECONDS_MS = 90 * 1000;
const COMPACTION_TIMEOUT_MS = 90 * 1000;
const MAX_ABORT_TIMEOUT_MS = 2_147_483_647;

approvalBudgetMs       = permissionMode === 'confirm' ? CATTY_APPROVAL_HARD_DEADLINE_MS : 0;   // 15 min
stepCount              = maxIterations > 0 ? floor(maxIterations) : 1;
commandTimeoutBudgetMs = commandTimeoutMs > 0 ? commandTimeoutMs + approvalBudgetMs + 90s : 0;
responseIdleTimeoutMs  = responseIdleTimeoutMs > 0 ? responseIdleTimeoutMs : 2 min;
stepBudgetMs           = max(10 min, responseIdleTimeoutMs + 90s + commandTimeoutBudgetMs);
totalBudgetMs          = max(30 min, stepBudgetMs * stepCount);
return {
  totalMs: totalBudgetMs <= MAX_ABORT_TIMEOUT_MS ? totalBudgetMs : undefined,   // 整轮总超时
  stepMs:  stepBudgetMs,                                                         // 单步（一次模型调用+工具）
  chunkMs: max(responseIdleTimeoutMs, commandTimeoutBudgetMs),                   // 两个流 chunk 之间的最大间隔
  toolMs:  max(CATTY_APPROVAL_HARD_DEADLINE_MS + 90s, commandTimeoutBudgetMs),   // 单个工具执行
};
```

| 常量 | 值 | 出处 |
|---|---|---|
| `DEFAULT_RESPONSE_IDLE_TIMEOUT_SECONDS` | `2 * 60`（120 s，设置项 `responseIdleTimeout`），上限 `24 * 60 * 60` | `infrastructure/ai/types.ts:463-476` |
| `DEFAULT_COMMAND_TIMEOUT_SECONDS` | `60`，上限 `24 * 60 * 60` | `types.ts:461-471` |
| `DEFAULT_MAX_ITERATIONS` | `200`，上限 `1000` | `types.ts:465-481` |
| `CATTY_APPROVAL_TIMEOUT_MS` | `5 * 60 * 1000` | `infrastructure/ai/shared/approvalConstants.ts:2` |
| `CATTY_APPROVAL_HARD_DEADLINE_MS` | `15 * 60 * 1000` | `approvalConstants.ts:8` |
| 压缩摘要调用超时 | `90 * 1000` | `streamTimeouts.ts:8`、`51-54` |

默认值算例（`auto` 模式，idle 120s，命令 60s，200 步）：`commandTimeoutBudgetMs = 150_000`；`stepMs = 600_000`；`totalMs = 120_000_000`；`chunkMs = 150_000`；`toolMs = 990_000`。

**主进程 HTTP 流（`electron/bridges/aiBridge.cjs:542-565`、`aiBridge.cjs:616-887`）**：

| 常量 | 值 | 语义 |
|---|---|---|
| `DEFAULT_AI_STREAM_TOTAL_TIMEOUT_MS` | `30 * 60 * 1000` | 单个 HTTP 流的硬总时长 |
| `DEFAULT_AI_STREAM_IDLE_TIMEOUT_MS` | `2 * 60 * 1000` | 无任何数据（含思考 token）的空闲时长；每收到 chunk 重置 |
| `MAX_AI_STREAM_IDLE_TIMEOUT_MS` | `24 * 60 * 60 * 1000` | 空闲上限 |
| `AI_STREAM_IDLE_TOTAL_HEADROOM_MS` | `90 * 1000` | 显式传入 idle 时：`total = max(idle + 90s, 30min)` |
| `req.timeout` | `= idleTimeoutMs` | socket 层空闲（含首字节前等待） |
| 插件/委托请求 | idle `min(15_000, …)`、total `min(60_000, …)`、响应 ≤ `131_072` 字节 | `aiBridge.cjs:632-635`、`817-823` |
| 非流式 `aiFetch` | `timeout: 30000` | `providerHandlers.cjs:480` |

Catty 把设置里的 `responseIdleTimeout`（秒）×1000 作为 `streamIdleTimeoutMs` 传给主进程（`cattyTurnDriver.ts:316-334`、`providers.ts:619-626`）。超时错误原文：`` `AI stream idle deadline exceeded after ${idleTimeoutMs} ms` ``、`` `AI stream total deadline exceeded after ${totalTimeoutMs} ms` ``（`aiBridge.cjs:651-657`、`875-877`）。

> 没有单独的"首字节超时"：首字节前的等待同样受 idle 计时器与 `req.timeout` 约束。

### 7.5 其他重试 / 退避

| 机制 | 说明 | 出处 |
|---|---|---|
| SDK 内置重试 | Catty 的 `streamText` 未传 `maxRetries`，使用 AI SDK 默认值：**2 次**，初始 2000 ms、倍数 2，尊重 `retry-after-ms`/`retry-after`（0–60 s），只对 408/409/429/≥500 重试，且只发生在拿到流之前（§0.5）【源码】`ai@7.0.2/src/util/prepare-retries.ts:37`、`src/util/retry-with-exponential-backoff.ts:62-69`。上下文压缩的 `generateText` 也用默认值（§8.6.3）。其他调用点显式 `maxRetries: 0`（标题生成、插件模型调用） | `cattyStreamProcessor.ts:185-290`；`infrastructure/ai/sessionTitleGeneration.ts:495`、`infrastructure/ai/plugin/modelInvocationAdapter.ts:49` |
| 413 重试 | 1 次，强制压缩 | §7.3 |
| Anthropic 签名重试 | 1 次，剥离签名推理 | §3.5 |
| `retryable` 手动重试 | 仅 502/503/504 显示重试按钮，由用户触发 | §7.1 |
| 应用层退避 | Netcatty 没有针对模型请求的指数退避代码（grep `backoff` 仅命中会话重连工具说明） | `infrastructure/ai/harness/generated/cattyToolSpecs.json:69` |

Swift 建议：照 SDK 默认行为实现——仅对 408/409/429/5xx 与连接失败、且尚未向 UI 发出任何增量时重试 2 次，退避 2 s / 4 s，尊重 `Retry-After(-ms)`（上限 60 s），用户取消立即停止（§0.5）。

---

## 8. Swift 实现提示

### 8.1 SSE 行解析（对齐 `sseDataLine.cjs`）

```swift
/// 与 Netcatty extractSseDataPayload 等价：trim → 必须以 "data:" 开头 → 去掉最多一个前导空格。
@inline(__always)
func extractSseDataPayload(_ rawLine: String) -> String? {
    let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)   // 同 JS String.trim()
    guard line.hasPrefix("data:") else { return nil }                    // event:/id:/:注释/空行 → 丢弃
    var payload = line.dropFirst(5)
    if payload.first == " " { payload = payload.dropFirst() }
    return String(payload)
}
```

- **每个 `data:` 行是一个独立事件**（Netcatty 不做多行 data 拼接）。若想兼容规范的多行 data，可在遇到空行时拼接，但需确认不会改变已有网关的行为。
- `payload == "[DONE]"`（trim 后）→ 结束标记，不解析 JSON。
- payload 非 JSON → 跳过（Netcatty 的归一化器对非 JSON 原样透传，SDK 层面会报解析错误）。
- 事件类型从 JSON 的 `type`（Anthropic/Responses）或结构（Chat 的 `choices`、Gemini 的 `candidates`）判定，不依赖 `event:` 行。
- 单行缓冲上限 10 MB，超出报错 `"Stream buffer exceeded maximum size (10MB)"`（`aiBridge.cjs:812-829`）。

### 8.2 用 `URLSession.bytes(for:)` 逐行读取

```swift
func streamChat(request: URLRequest, session: URLSession,
                idleTimeout: TimeInterval, totalTimeout: TimeInterval,
                onPayload: @escaping (String) throws -> Void) async throws {
    let (bytes, response) = try await session.bytes(for: request)
    guard let http = response as? HTTPURLResponse else { throw AIError.badResponse }
    guard (200..<300).contains(http.statusCode) else {
        // 与主进程一致：读错误体（≤64KB），抽取 error.message / message / detail / 前 500 字符
        var body = Data()
        for try await b in bytes { body.append(b); if body.count > 64 * 1024 { break } }
        throw AIError.http(status: http.statusCode, detail: extractErrorDetail(body, fallback: HTTPURLResponse.localizedString(forStatusCode: http.statusCode)))
        // 对外文案格式建议沿用 "HTTP \(status): \(detail)"，以便 §7.1 的状态码正则命中
    }
    try await withThrowingTaskGroup(of: Void.self) { group in
        let watchdog = IdleWatchdog(idle: idleTimeout, total: totalTimeout)   // 每行 touch() 重置 idle
        group.addTask { try await watchdog.run() }                         // 超时抛 "AI stream idle deadline exceeded after N ms"
        group.addTask {
            for try await line in bytes.lines {                            // AsyncLineSequence：处理 \n、\r\n，按 UTF-8 连续解码
                await watchdog.touch()
                guard let payload = extractSseDataPayload(line) else { continue }
                if payload.trimmingCharacters(in: .whitespaces) == "[DONE]" { continue }
                try onPayload(payload)
            }
        }
        try await group.next(); group.cancelAll()
    }
}
```

要点：
- `bytes.lines` 会跳过空行（SSE 事件分隔符），正好符合"只取 data 行"的语义。
- UTF-8 必须流式连续解码（`AsyncBytes.lines` 已处理），不要按网络块各自 `String(decoding:)`（Netcatty 在主进程特意 `setEncoding("utf8")`）。
- `URLSessionConfiguration.timeoutIntervalForRequest` 是"两次收到数据之间"的超时，可直接设为 idle 超时；`timeoutIntervalForResource` 设为总超时。
- 请求体用 `httpBody`（自动 `Content-Length`），避免 chunked 上传（部分代理对 >8KB chunked 体断连，`aiBridge.cjs:600-614`）。

### 8.3 取消语义

| Netcatty 行为 | Swift 对应 |
|---|---|
| `AbortSignal` → `aiChatCancel(requestId)` → 主进程 `controller.abort()`，销毁请求（`providers.ts:604-615`、`providerHandlers.cjs:394-403`） | `Task.cancel()` → `bytes` 迭代抛 `CancellationError` / `URLError.cancelled`；在 `withTaskCancellationHandler` 中调用 `dataTask.cancel()` |
| 连接建立前取消（代理解析中）也必须表现为 `AbortError`，而非 502（`providers.ts:628-634`、`aiBridge.cjs:621-690`） | 先注册取消再 `await session.bytes(for:)`；捕获 `URLError.cancelled` 统一映射为 `.cancelled` |
| 取消不显示错误：`if (abortSignal.aborted) return;`（`useAIChatStreaming.ts:192`） | UI 层对 `.cancelled` 静默 |
| 取消后已流出的文本/工具结果保留；未完成的工具调用在下一轮发送前由 §1.4 的修复逻辑清理 | 同样在序列化请求前执行"tool_calls ↔ tool 结果配对修复" |
| 流 buffer 超限、idle/total 超时 → 作为错误（非取消）上报 | 区分 `.timeout` 与 `.cancelled` |

### 8.4 其他移植要点

- 每次请求前对消息做：空消息剔除（不得为空数组）、Chat 的 tool 配对修复、`reasoning_content` 注入、Anthropic 签名剥离判定、prompt cache 断点重算。
- 解析 JSON 时对孤立代理项（`\udXXX`）容错；序列化前把它替换成 U+FFFD（Netcatty `toWellFormedValue`）。
- usage 跨步累加，最后挂到本轮最后一条 assistant 消息上（`cattyStreamProcessor.ts:737-751`）。

### 8.5 统一流事件模型 `AIStreamEvent`

**Catty 实际消费的事件**。`cattyStreamProcessor` 读 AI SDK 的 `fullStream`，按 `chunk.type` 分派【源码】`infrastructure/ai/harness/turnDrivers/cattyStreamProcessor.ts:511-716`：

| SDK 部件 | Catty 做什么 | 行号 |
|---|---|---|
| `text` / `text-delta` | 先冲刷待写的推理；`providerMetadata` 存成 `textProviderOptions`（Gemini 文本签名、Responses 文本 itemId）；文本节流追加 | `:512-530` |
| `reasoning` / `reasoning-start` / `reasoning-delta` | 先冲刷待写的文本；把文本和 `providerMetadata`（Anthropic `signature`/`redactedData`、Responses `itemId`）缓冲成推理部件；追加到 `thinking` | `:531-549` |
| `raw` | 从原始 chunk 抓 Chat 的 `reasoning_content`（§5.2），存进 `openAIChatAssistantFields` 并追加到 `thinking` | `:550-576` |
| `reasoning-end` | 只有带非空 `reasoningEncryptedContent` 时才写入（Responses 密文），否则忽略 | `:577-600` |
| `finish` / `finish-step` | 冲刷缓冲 | `:601-606` |
| `text-start` / `text-end` / `start` / `start-step` / `tool-approval-request` | 忽略 | `:607-612` |
| `tool-call` | 冲刷；`hadToolProgress = true`；在 assistant 消息上追加 `toolCalls`，状态 `running`；`providerMetadata` 存到 `toolCallProviderOptionsById[id]`（Gemini 签名） | `:623-648` |
| `tool-result` / `tool-error` / `tool-output-denied` / `tool-approval-response(approved=false)` | 工具执行层产生的本地事件，写入工具结果 UI | `:613-622`、`:649-672` |
| `error` | 依次判断：SDK 状态错误（§3.3）→ 静默；413 → 抛出走 §7.3；Anthropic 签名错误 → 抛出走 §3.5；其他 → 追加一条 `errorInfo` 错误消息 | `:673-713` |
| （回调）`onStepEnd` / `onEnd` | 记录 `step_end`（含 `finishReason`）和 `usage` 事件；最终把累计 usage 写到最后一条 assistant 消息 | `:232-270`、`:724-751` |

`tool-input-start` / `tool-input-delta` / `tool-input-end` Catty **不处理**（落到 `default`），所以 Netcatty UI 不显示“参数生成中”的增量，只在 `tool-call` 时一次性显示。

**Swift 建议的枚举**。只覆盖“线上协议 → 模型输出”这一层；工具执行、审批等本地事件放在另一个 `AgentEvent` 里，不混进来：

```swift
/// 协议无关的模型流事件。四种协议的解析器都只产出这些 case。
enum AIStreamEvent: Sendable {
    /// 拿到响应 id / 模型名（不算“已输出”，不影响重试判断）
    case responseStarted(id: String?, model: String?)

    /// 正文增量。segmentID：Responses 为 msg_ item id，Anthropic 为 block index，其余可为 nil
    case textDelta(String, segmentID: String?)
    /// 正文段结束，携带需要回放的元数据（Responses 的 itemId、Gemini 文本上的 thoughtSignature）
    case textSegmentEnd(segmentID: String?, replay: ProviderReplay?)

    /// 推理增量（UI 显示用）
    case reasoningDelta(String, segmentID: String?)
    /// 推理段结束，携带回放数据（Anthropic signature / redacted data、Responses itemId+密文）
    case reasoningSegmentEnd(segmentID: String?, replay: ProviderReplay?)
    /// Chat Completions 的 reasoning_content 原文（只用于下一轮回传，§5.2）
    case chatReasoningContent(String)

    /// 工具调用开始（参数还没收齐）——UI 可显示“正在准备调用 xxx”
    case toolCallStart(id: String, name: String)
    /// 工具参数增量（可选，仅用于 UI）
    case toolCallArgumentsDelta(id: String, delta: String)
    /// 完整工具调用：argumentsJSON 已拼好，空串已改成 "{}"
    case toolCall(id: String, name: String, argumentsJSON: String, replay: ProviderReplay?)

    /// 本步用量（可多次出现，后到覆盖先到；跨步由上层累加）
    case usage(AIUsage)
    /// 本步结束
    case finish(AIFinishReason, raw: String?)
    /// 已经输出过内容之后的流内错误；输出前的错误不走这里，直接 throw AIProviderError（可重试）
    case error(AIProviderError)
}

/// 需要原样回放的供应商数据（对应 Netcatty 的 providerOptions / ProviderContinuation）
enum ProviderReplay: Sendable, Codable, Hashable {
    case anthropicSignature(String)                         // thinking 块的 signature
    case anthropicRedacted(String)                          // redacted_thinking 的 data
    case responsesReasoning(itemID: String?, encryptedContent: String?)
    case responsesMessage(itemID: String)                   // assistant 文本的 msg_ id
    case geminiThoughtSignature(String)
}

enum AIFinishReason: String, Sendable, Codable {
    case stop, toolCalls, length, contentFilter, error, other
}

struct AIUsage: Sendable, Codable, Hashable {
    var inputTokens: Int?          // 总输入（Anthropic 为 input + cache_read + cache_creation）
    var cachedInputTokens: Int?    // 缓存命中
    var outputTokens: Int?         // 总输出（Gemini 为 candidates + thoughts）
    var reasoningTokens: Int?
}
```

**每个 case 对应的协议事件**：

| `AIStreamEvent` | Chat Completions（§1） | Responses（§2） | Anthropic（§3） | Gemini（§4） |
|---|---|---|---|---|
| `.responseStarted` | 首个带 `id`/`model` 的 chunk | `response.created` | `message_start` | 首个 chunk 的 `responseId`/`modelVersion`（SDK 不取，可选） |
| `.textDelta` | `choices[0].delta.content` | `response.output_text.delta` | `content_block_delta` · `text_delta` | `parts[].text`（无 `thought`） |
| `.textSegmentEnd` | 流结束 | `response.output_item.done` · `message`（replay=`responsesMessage`） | `content_block_stop`（文本块） | 文本段被推理/工具打断或流结束；带 `thoughtSignature` 时 replay=`geminiThoughtSignature` |
| `.reasoningDelta` | `delta.reasoning_content`（Netcatty 走 raw 抓取）；`delta.reasoning`（SDK 不处理，§1.3） | `response.reasoning_summary_text.delta` | `thinking_delta` | `parts[].text` + `thought:true` |
| `.reasoningSegmentEnd` | — | `response.output_item.done` · `reasoning`（replay=`responsesReasoning`，密文为空时不覆盖） | `content_block_stop`（thinking / redacted_thinking 块；replay 取 `signature_delta` 或 `redacted_thinking.data`） | 推理段被打断或流结束（Gemini 推理不回放） |
| `.chatReasoningContent` | 所有 `choices[*].delta.reasoning_content` 拼接 | — | — | — |
| `.toolCallStart` | `tool_calls[i]` 首次拿到非空 `function.name`（§1.6） | `response.output_item.added` · `function_call` | `content_block_start` · `tool_use` | 与 `.toolCall` 同时（整块到达） |
| `.toolCallArgumentsDelta` | `tool_calls[i].function.arguments` 片段 | `response.function_call_arguments.delta`（按 `output_index`） | `input_json_delta`（空串跳过） | 无（`partialArgs` 仅 Vertex） |
| `.toolCall` | `finish_reason` 出现或流结束时，逐个解析累加器 | `response.output_item.done` · `function_call`，参数取 `item.arguments` | `content_block_stop`（tool_use 块） | `parts[].functionCall`；id = `functionCall.id ?? 本地生成`；replay=`geminiThoughtSignature`（如有） |
| `.usage` | 末尾 `choices: []` 的 usage chunk | `response.completed`/`incomplete`/`failed` 的 `response.usage` | `message_start`（输入）+ `message_delta`（输出累计） | 任意 chunk 的 `usageMetadata`（取最后一次） |
| `.finish` | `finish_reason`（§1.7） | `incomplete_details.reason` + 是否有函数调用（§2.9） | `message_delta.stop_reason`，在 `message_stop` 时发出（§3.8） | `candidates[0].finishReason`（§4.8） |
| `.error` | 输出后的 `{"error":{...}}` chunk（§1.8） | 输出后的 `error` / `response.failed`（§2.10） | `message_start` 之后的 `error` 事件（§3.9） | 顶层 `error` 对象（SDK 不处理，§4.9） |
| （throw，不发事件） | 输出前的 error chunk | 输出前的 `error` / `response.failed` | 第一个事件就是 `error` | Swift 自定：输出前的顶层 `error` |

**“已输出”的判定**（决定流内错误是 throw 还是 `.error`、能否自动重试）：一旦 yield 过 `.textDelta`、`.reasoningDelta`、`.toolCallStart` 或 `.toolCall` 中的任意一个，就算已输出。这与 OpenAI SDK 的 `isOutputChunk` 基本一致（Responses：除 `response.created`/`failed`/`error`/未知外都算，§2.10）。

**每步结束时的上层逻辑**（对齐 AI SDK `streamText` 多步循环，§1.7）：收到 `.toolCall` 就执行工具；本步结束时只要有已完成的工具调用且未达到步数上限，就发起下一步；结束原因只用于 UI 提示（§1.7、§2.9、§3.8、§4.8 的“Swift 建议 UI”列）。

### 8.6 非流式请求：标题生成、上下文压缩、连接测试、模型列表

Netcatty 有四处不走 SSE 的请求。前两个通过 AI SDK 的 `generateText`（各协议的 `doGenerate`），后两个直接 `GET`。

#### 8.6.1 传输方式

- `generateText` 生成的 body **没有** `"stream": true`（Gemini 用 `:generateContent` 而不是 `:streamGenerateContent?alt=sse`），所以 Netcatty 走非流式分支：主进程 `aiFetch` 发请求、整段读回，Renderer 再包成 `Response` 交给 SDK；OpenAI Chat 的 DeepSeek 缓存字段同样归一化【源码】`infrastructure/ai/sdk/providers.ts:674-690`。
- 主进程非流式请求超时 `30000` ms【源码】`electron/bridges/aiBridge/providerHandlers.cjs:480`。
- 端点与请求头和流式完全相同（§1.1、§2.1、§3.1、§4.1）。

#### 8.6.2 会话标题生成

【源码】`infrastructure/ai/sessionTitleGeneration.ts:42-51`、`:181-204`、`:411-510`：

| 参数 | 值 |
|---|---|
| `instructions`（system） | 首轮：`TITLE_SYSTEM_PROMPT_LINES` 三句拼接，界面语言可识别时再加 `Write the title in <语言>.`；历史重命名模式另有一组固定指令（`:47-58`、`:85-92`、`:472-478`） |
| `messages` | 单条 user 消息：首轮取前两条用户消息（每条 ≤600 字、合计 ≤1200 字，`:37-38`、`:296-297`）；历史模式为 `role: excerpt` 行（`:288-294`）。内容先做隐私脱敏 |
| `maxOutputTokens` | 推理未激活：`64`，并且 `temperature: 0`；推理仍激活（如 `deepseek-reasoner`、`o3`、名字含 `reasoning`/`thinking` 的模型）：`max(1536, 推理预留 + 256)`，不设温度（`:42-44`、`:163-204`） |
| `providerOptions` | `buildCattyReasoningProviderOptions(config, 'off', modelId)`：能关就关（GPT-5.1+ → `reasoning_effort:"none"`；Gemini 2.5 可关闭型 → `thinkingBudget:0`；Anthropic adaptive → `thinking:{type:'disabled'}`，线上等于不发，§3.6）；Responses 再加 `store:false` + `include`（`:185-186`） |
| `maxRetries` | `0`（不重试，`:495`） |
| `timeout` | `{ totalMs: 30_000, chunkMs: 20_000 }`；模型实例的 `streamIdleTimeoutMs: 20_000`（`:467`、`:497`） |
| 失败处理 | 任何异常都返回本地兜底标题，不抛出（`:500-504`） |

各协议的非流式响应与取文本方式（SDK `doGenerate`，`result.text` = 所有 text 部件拼接，不含推理）：

| 协议 | 线上请求差异 | 响应示例 | 取文本 | 证据 |
|---|---|---|---|---|
| Chat | 无 `stream`、无 `stream_options` | `{"id":"…","choices":[{"index":0,"message":{"role":"assistant","content":"磁盘巡检","reasoning_content":"…"},"finish_reason":"stop"}],"usage":{…}}` | `choices[0].message.content`（可为 `null`）；`reasoning_content` 不算文本 | 【源码】`@ai-sdk/openai@4.0.11/src/chat/openai-chat-api.ts:28-100`、`src/chat/openai-chat-language-model.ts:342-440` |
| Responses | 无 `stream` | `{"id":"resp_…","output":[{"type":"reasoning",…},{"type":"message","id":"msg_…","content":[{"type":"output_text","text":"磁盘巡检"}]}],"incomplete_details":null,"usage":{…}}` | 遍历 `output`，取 `type=="message"` 的 `content[].output_text.text` | 【源码】`@ai-sdk/openai@4.0.11/src/responses/openai-responses-language-model.ts:525-1110` |
| Anthropic | 无 `stream` | `{"id":"msg_…","type":"message","role":"assistant","content":[{"type":"text","text":"磁盘巡检"}],"stop_reason":"end_turn","usage":{…}}` | `content[]` 中 `type=="text"` 的 `text` | 【源码】`@ai-sdk/anthropic@4.0.0/src/anthropic-language-model.ts:873-1370` |
| Gemini | URL 改为 `:generateContent` | `{"candidates":[{"content":{"role":"model","parts":[{"text":"磁盘巡检"}]},"finishReason":"STOP"}],"usageMetadata":{…}}` | `candidates[0].content.parts[]` 中无 `thought` 的 `text` | 【源码】`@ai-sdk/google@4.0.0/src/google-language-model.ts:350-525` |

非流式时的坑：

- **Gemini 的非流式 schema 要求 `candidates` 必须存在**（`google-language-model.ts:1487-1499`）。prompt 被拦截时响应只有 `promptFeedback`，SDK 报类型校验失败，被 `classifyError` 归为“解析失败”（§7.1 第 4 类）。Swift：先看 `promptFeedback.blockReason`。
- **HTTP 200 + `{"error":…}`**：同 §0.4 最后一行，先查顶层 `error` 再解码（D-01）。
- 推理模型的“文本”可能为空（预算被推理吃光）。Netcatty 靠调大 `maxOutputTokens` 规避；Swift 收到空文本时用兜底标题。
- 标题后处理 `normalizeGeneratedTitle`：去控制字符、合并空白、去首尾引号/反引号/`*`/`#`、去 `Title:` 前缀、超长截断加 `...`（`:385-396`）。

#### 8.6.3 上下文压缩摘要

同样是 `generateText`，但**没有**传 `maxRetries`（SDK 默认重试 2 次，§0.5）：`instructions = CONTEXT_COMPACTION_SYSTEM_PROMPT`，单条 user 消息（“Summarize this earlier conversation context …” + 格式化后的历史），`maxOutputTokens = COMPACTION_SUMMARY_MAX_OUTPUT_TOKENS = 1600`（按上下文窗口再收紧），`temperature: 0`，超时 90 s【源码】`infrastructure/ai/harness/cattyRuntime.ts:108-120`、`:172-183`；`infrastructure/ai/harness/contextBudget.ts:11`；§7.4。

#### 8.6.4 连接测试（设置页“测试”按钮）

【源码】`infrastructure/ai/providerConnectionProbe.ts:45-221`、`infrastructure/ai/modelDiscoveryHeaders.ts:11-92`：

| 项目 | 规则 |
|---|---|
| 方法 / URL | `GET {baseURL}{endpoint}`。endpoint：openai → `/models`；anthropic → `/v1/models`；google → `/models`。baseURL 已以 `/v1` 结尾且 endpoint 以 `/v1` 开头时去掉重复的 `/v1`（`:53-62`） |
| 请求头 | openai：`Authorization: Bearer <key>`；anthropic：`x-api-key` + `anthropic-version: 2023-06-01`，非 `api.anthropic.com` 再加 `Authorization: Bearer`；google：`x-goog-api-key`。没有 key 时不带认证头（Ollama）。用户自定义头按名字大小写不敏感地覆盖默认头 |
| 前置校验 | baseURL 为空 → `missing_base_url`；非 Ollama 且 key 为空 → `missing_api_key`（`:64-73`） |
| 结果分级 | HTTP 404 → 黄色 `"Model list not available (HTTP 404)"`；其他非 2xx → 红色 `HTTP <status>` 或错误文本；2xx 但解析不出模型数组 → 黄色 `"Unexpected response body"`；模型数为 0 或耗时 ≥ 3000 ms → 黄色；否则绿色（`:104-155`） |
| 模型计数 | 取 `data[]`，没有则 `models[]`；元素有非空 `id`（OpenAI 兼容）或非空 `name`（Google，如 `models/gemini-…`）才计数（`:75-97`） |

#### 8.6.5 模型列表

【源码】`infrastructure/ai/cattyProviderModels.ts:57-170`、`components/settings/tabs/ai/ModelSelector.tsx:142-176`、`components/settings/tabs/ai/modelMetadata.ts:5-25`、`infrastructure/ai/discoveredModelMetadata.ts:11-25`：

- 端点：openai → `/models`；anthropic → `/v1/models`；**google 没有端点，不请求**，只用预置模型。固定协议的预设 provider 一律按 openai 处理（`types.ts:117-123`）。Ollama 的 baseURL 先规范化。
- 请求头同连接测试。非 Ollama 且没有 key 时不请求。
- 解析：取 `data[]`，没有则 `models[]`；只保留 `id` 为非空字符串的元素（所以 Google 的 `name`-only 列表在这里拿不到模型）；`name` 缺失时用 `id`；上下文窗口依次取 `context_length` → `context_window` → `contextWindow` → `context` → `max_context_tokens` → `limit.context`；按名称排序，与预置模型合并。
- 缓存：5 分钟，键包含 provider id、style、baseURL、TLS 选项、API key 指纹、自定义头指纹（`:34-67`）。
- 失败：返回预置模型 + 错误文本，不抛出。

响应示例（OpenAI 兼容）：

```json
{ "object": "list", "data": [
  { "id": "deepseek-v4-flash", "object": "model", "owned_by": "deepseek" },
  { "id": "qwen3-max", "object": "model", "context_length": 262144 }
] }
```

Anthropic `/v1/models`：`{"data":[{"type":"model","id":"claude-sonnet-4-5","display_name":"Claude Sonnet 4.5","created_at":"…"}],"has_more":false,…}`【官方文档】[Anthropic List Models](https://docs.anthropic.com/en/api/models-list "GET /v1/models 返回 data[]：type、id、display_name、created_at，以及 has_more/first_id/last_id 分页字段")。Netcatty 只取 `id`、`name`，不用 `display_name`，也不翻页。

Swift 建议：Codable 只声明 `data`/`models` 两个可选数组，元素按 `[String: JSONValue]` 解码再挑字段（§8.8），避免某个元素字段类型不对导致整个列表失败（D-01）。

### 8.7 多轮消息序列化规则（中间表示 → 四种协议）

**中间表示**（对应 Catty 的 SDK 消息，§0.3；Swift 侧建议这样存，四种协议都从它序列化）：

```swift
struct AIConversationMessage: Codable, Sendable {
    enum Role: String, Codable, Sendable { case system, user, assistant, tool }
    var role: Role
    var parts: [AIPart]
    /// 仅 assistant：Chat Completions 回传用的 reasoning_content（§5.2）
    var chatReasoningContent: String?
    /// 生成这条消息的 providerConfigId + providerType + modelId；不匹配时不回放任何 ProviderReplay（§5.1）
    var replaySource: ReplaySource?
}

enum AIPart: Codable, Sendable {
    case text(String, replay: ProviderReplay?)                         // replay：Responses msg id / Gemini 文本签名
    case image(base64: String, mediaType: String)
    case file(base64: String, mediaType: String, filename: String?)    // 目前只有 PDF 会真正上线
    case reasoning(String, replay: ProviderReplay?)                     // Anthropic 签名 / redacted；Responses itemId+密文
    case toolCall(id: String, name: String, argumentsJSON: String, replay: ProviderReplay?)
    case toolResult(callID: String, name: String, output: ToolOutput)
}

enum ToolOutput: Codable, Sendable {
    case text(String)                                                   // Catty 的成功和失败结果都是这个
    case content([ToolOutputItem])                                      // 文本 + 图片（远程桌面截图）
}
enum ToolOutputItem: Codable, Sendable { case text(String); case image(base64: String, mediaType: String) }
```

**序列化规则表**（每格都是 SDK 的实际行为；“—”表示不出现）：

| 中间表示 | Chat Completions | Responses | Anthropic Messages | Gemini |
|---|---|---|---|---|
| system | `{"role":"system","content":"…"}`；SDK 推理模型用 `"developer"`（§1.2） | `input` 里 `{"role":"system"\|"developer","content":"…"}`，同样按推理模型判定；不用顶层 `instructions`（§2.7） | 顶层 `system: [{type:text,text,cache_control?}]`，官方端点拆两段（§3.6、§6.1） | 顶层 `systemInstruction.parts[{text}]`；Gemma 拼到首条 user（§4.6） |
| user 纯文本（单个文本部件） | `"content":"…"`（字符串） | `content:[{type:input_text,text}]` | `content:[{type:text,text}]`（可能带 `cache_control`） | `parts:[{text}]` |
| user 图片 | `{type:image_url,image_url:{url:"data:<mime>;base64,…"}}`（§1.9） | `{type:input_image,image_url:"data:…"}`（§2.11） | `{type:image,source:{type:base64,media_type,data}}`（§3.10） | `{inlineData:{mimeType,data}}`，data 不带前缀（§4.10） |
| user PDF | `{type:file,file:{filename,file_data:"data:application/pdf;base64,…"}}` | `{type:input_file,filename,file_data:"data:…"}` | `{type:document,source:{type:base64,media_type:"application/pdf",data},title}` + beta 头 | `{inlineData:{mimeType:"application/pdf",data}}` |
| user 文本类附件 | Catty 内联进文本（§1.9），不出现 | 同左 | 同左 | 同左 |
| assistant 文本 | 只有文本 → `"content":"…"` | `{role:assistant,content:[{type:output_text,text}],id?:"msg_…"}` | `{type:text,text}`；请求末尾的 assistant 文本会被 trim | `{text,thoughtSignature?}`；空文本丢弃 |
| assistant 推理（可回放） | 不作为部件发送（Catty 剥离，§0.3） | `{type:reasoning,id?,encrypted_content,summary:[{type:summary_text,text}]}`；同 id 合并；无密文的整条删除（§2.7） | 有 `signature` → `{type:thinking,thinking,signature}`；有 `redactedData` → `{type:redacted_thinking,data}`（§3.5、§3.6） | 不发送（Catty 剥离）；签名挂在文本/工具部件上（§4.5） |
| assistant Chat 推理回传 | assistant 消息加 `"reasoning_content":"…"`（仅带 tool_calls 或紧跟 tool 结果的 assistant，§5.2） | — | — | — |
| 工具调用 | `tool_calls:[{id,type:"function",function:{name,arguments:"<JSON 字符串>"}}]`；此时无文本则 `content:null` | `{type:function_call,call_id,name,arguments:"<JSON 字符串>"}`；不带 `fc_` id | `{type:tool_use,id,name,input:<对象>}` | `{functionCall:{id,name,args:<对象>},thoughtSignature?}`；Gemini 3 缺签名时 SDK 写哨兵值（§4.5） |
| 并行工具调用 | 同一条 assistant 的 `tool_calls` 数组 | 连续多个 `function_call` item | 同一 assistant 的多个 `tool_use` 块 | 同一 `model` content 的多个 `functionCall` 部件；签名只在第一个（Gemini 3） |
| 部件顺序 | 推理（不发）→ 文本 → 工具调用 | reasoning item → assistant 文本 → function_call | thinking → text → tool_use | text → functionCall |
| 工具结果（文本） | 每个结果一条 `{role:"tool",tool_call_id,content:"…"}`，顺序与 `tool_calls` 一致（§1.4） | 每个结果一个 `{type:function_call_output,call_id,output:"…"}` | 合并进一条 `role:"user"`：`{type:tool_result,tool_use_id,content:"…"}`；与相邻 user 消息合并（§3.6） | 合并进一条 `role:"user"`：`{functionResponse:{id,name,response:{name,content:"…"}}}`（§4.4） |
| 工具结果（失败） | 与成功相同，内容是失败文本 | 同左 | 同左；**不带** `is_error`（§3.4） | 同左 |
| 工具结果（含图片） | Chat 的 tool 消息不放图片（附录 A §8.5）；Catty 只发文本 | `output:[{type:input_text},{type:input_image,image_url}]`（§2.11） | `content:[{type:text},{type:image,source}]`（§3.10） | Gemini 3：`functionResponse.parts[{inlineData}]`；其他：独立 `inlineData` + 说明文字（§4.10） |
| 中断的工具调用（无结果） | 发送前修复：删掉没有结果的 `tool_calls`，孤立 tool 消息删除（§1.4） | Catty 构建历史时只回放已配对的调用（附录 E）；推理不可回放时整组丢弃（§2.6） | 同左；否则 400 `tool_use ids were found without tool_result blocks` | 同左 |
| 空 assistant（无文本、无工具） | `"content":""`（不要发 `null`，D-10）；最好不进历史 | `pruneMessages({emptyMessages:'remove'})` 已删除（§0.3） | 同左 | 同左 |
| 压缩摘要 | 开头插入 user（摘要）+ assistant（确认）两条普通文本消息（§0.3） | 同左 | 同左；有摘要时剥离带签名的 thinking（§3.5） | 同左 |
| 相邻同角色 | 原样多条 | 原样多条 item | user+tool 合并为一条 user；相邻 assistant 合并（§3.6） | SDK 不合并，原样多条 content【源码】`@ai-sdk/google@4.0.0/src/convert-to-google-messages.ts:246-606` |

**Swift 序列化顺序**（每次请求前，对应 §8.4 第一条）：

1. 去掉空消息和空部件。
2. 按 `replaySource` 判断哪些 `ProviderReplay` 可回放；不匹配的一律丢掉（换模型/换配置后，§5.1）。
3. 工具调用与结果配对修复（§1.4 的三条规则）。Netcatty 只在 Chat 的 body 层做这一步，其他协议靠构建历史时“只回放已配对的调用”；Swift 建议统一在中间表示上做，四种协议共用。
4. 协议专属处理：Chat 注入 `reasoning_content`；Anthropic 判定是否剥离签名 thinking、重算 `cache_control` 断点；Responses 丢弃不可回放的推理组；Gemini 3 补哨兵签名。
5. 按上表序列化。

### 8.8 Swift Codable 类型草案

目标：修掉 diagnosis D-01（字段缺失、类型变化、`content` 为数组、HTTP 200 + `error` 体都会让整次解码失败）。下面是草案，不是最终代码。

#### 8.8.1 容错原则

| 原则 | 做法 | 对应问题 |
|---|---|---|
| 字段可缺 | 响应侧所有字段都是 Optional；只有真正无法继续的情况才报错（例如 Responses 事件没有 `type`） | D-01：`AIToolCall.type`/`id` 必填导致 keyNotFound |
| 类型可变 | 字符串字段接受 String / Number / Bool；数字字段接受 Int / Double / 数字字符串；`arguments` 接受 String 或 Object（对象转回 JSON 字符串）；`content` 接受 String / null / 文本部件数组 | D-01：`content` 为数组、`arguments` 为对象 |
| 未知字段忽略 | 不用 `[String: Any]` 严格解码；未知 `type` 的事件、未知部件直接跳过，不报错（Anthropic SDK 会把未知事件当错误，§3.7，Swift 不跟） | 新事件类型、厂商扩展字段 |
| 数组元素单个失败不拖垮整体 | 用 `LossyArray`：逐个解码，失败的元素丢掉并记日志 | 网关返回的个别畸形 tool_call / model |
| 先查错误再解码 | 解码 chunk 前先看顶层 `error`（四种协议都可能出现，§0.4、§1.8、§2.10、§3.9、§4.9） | D-01：HTTP 200 + `{"error":…}` 被报成 keyNotFound |
| 不用全局 key 策略 | 不设 `keyDecodingStrategy = .convertFromSnakeCase`（Gemini 是 camelCase，OpenAI/Anthropic 是 snake_case），每个类型写明 `CodingKeys` | 混用风格时字段静默丢失 |
| 保留原文 | 解码失败时记录 `codingPath` 和 payload 前 300 字（D-01 修复建议） | 便于排查 |

#### 8.8.2 通用工具类型

```swift
/// 任意 JSON。用于 tool 参数、Anthropic tool_use.input、Gemini functionCall.args、未知字段透传。
enum JSONValue: Codable, Hashable, Sendable {
    case null, bool(Bool), number(Double), string(String)
    case array([JSONValue]), object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }
    func encode(to encoder: Encoder) throws { /* 按 case 原样编码 */ }

    /// 对象/数组 → 紧凑 JSON 字符串；字符串原样返回（用于把对象形式的 arguments 转回字符串）
    var jsonString: String { /* 实现：JSONSerialization 编码对象/数组；.string 直接返回原字符串 */ "" }
}

/// 宽松字符串：String / Int / Double / Bool 都转成 String，其他为 nil，永不抛错
struct LenientString: Decodable, Hashable, Sendable {
    let value: String?
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) { value = s }
        else if let i = try? c.decode(Int.self) { value = String(i) }
        else if let d = try? c.decode(Double.self) { value = String(d) }
        else if let b = try? c.decode(Bool.self) { value = String(b) }
        else { value = nil }
    }
}

/// 宽松整数：Int / Double / "123" 都接受
struct LenientInt: Decodable, Hashable, Sendable {
    let value: Int?
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let i = try? c.decode(Int.self) { value = i }
        else if let d = try? c.decode(Double.self) { value = Int(d) }
        else if let s = try? c.decode(String.self) { value = Int(s) }
        else { value = nil }
    }
}

/// 逐个解码，坏元素跳过
struct LossyArray<Element: Decodable>: Decodable {
    var elements: [Element] = []
    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        while !c.isAtEnd {
            if let e = try? c.decode(Element.self) { elements.append(e) }
            else { _ = try? c.decode(JSONValue.self) }   // 吃掉坏元素，继续
        }
    }
}

/// OpenAI 风格的 content：String / null / [{type:"text",text}] / [{type:"output_text",text}]
struct FlexibleText: Decodable, Sendable {
    let text: String?
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { text = nil; return }
        if let s = try? c.decode(String.self) { text = s; return }
        if let parts = try? c.decode([JSONValue].self) {
            text = parts.compactMap { part -> String? in
                guard case .object(let o) = part, case .string(let t)? = o["text"] else { return nil }
                return t
            }.joined()
            return
        }
        text = nil
    }
}

/// 各协议共用的错误体：{"error":"…"} / {"error":{message,type,code,status,param}} / {"message":…} / {"detail":…}
struct ProviderErrorBody: Decodable, Sendable {
    struct Inner: Decodable, Sendable {
        let message: String?
        let type: String?
        let code: LenientString?      // OpenAI 是字符串，Gemini 是数字
        let status: String?           // Gemini："INVALID_ARGUMENT" 等
        let param: String?
    }
    let error: Inner?
    let errorText: String?            // error 是字符串时
    let message: String?
    let detail: String?
    // init(from:)：error 先按 Inner 解，失败再按 String 解；都失败则为 nil
    /// 与 Netcatty 主进程一致：error.message → message → detail（§0.1 第 6 条）
    var displayMessage: String? { error?.message ?? errorText ?? message ?? detail }
}
```

#### 8.8.3 OpenAI Chat Completions

```swift
// ---------- 请求（Encodable，只编码非 nil 字段；content 的 null 要显式编码） ----------
struct ChatRequest: Encodable {
    let model: String
    let messages: [ChatMessage]
    var tools: [ChatTool]?                 // 空数组时置 nil（§0.2）
    var stream: Bool? = true
    var streamOptions: StreamOptions? = .init(includeUsage: true)
    var maxTokens: Int?                    // 非 SDK 推理模型
    var maxCompletionTokens: Int?          // SDK 推理模型（§1.2）
    var temperature: Double?, topP: Double?, frequencyPenalty: Double?, presencePenalty: Double?
    var reasoningEffort: String?
    struct StreamOptions: Encodable { let includeUsage: Bool
        enum CodingKeys: String, CodingKey { case includeUsage = "include_usage" } }
    enum CodingKeys: String, CodingKey {
        case model, messages, tools, stream, temperature
        case streamOptions = "stream_options", maxTokens = "max_tokens"
        case maxCompletionTokens = "max_completion_tokens", topP = "top_p"
        case frequencyPenalty = "frequency_penalty", presencePenalty = "presence_penalty"
        case reasoningEffort = "reasoning_effort"
    }
}

enum ChatMessage: Encodable {
    case system(String, role: String = "system")                          // 或 "developer"
    case user([ChatUserPart])                                             // 只有一个文本部件时编码成字符串
    case assistant(text: String?, toolCalls: [ChatToolCall], reasoningContent: String?)
    case tool(toolCallID: String, content: String)
    // encode(to:)：assistant 有 toolCalls 且 text 为空 → "content": null；
    //              无 toolCalls → "content": text ?? ""（§1.2 表格最后几行）；
    //              reasoningContent 非空才写 "reasoning_content"（§5.2）
}
enum ChatUserPart: Encodable {
    case text(String)                                                     // {"type":"text","text"}
    case imageDataURL(String)                                             // {"type":"image_url","image_url":{"url"}}
    case file(filename: String, dataURL: String)                          // {"type":"file","file":{"filename","file_data"}}
}
struct ChatToolCall: Codable { let id: String; var type = "function"; let function: Fn
    struct Fn: Codable { let name: String; let arguments: String } }
struct ChatTool: Encodable { var type = "function"; let function: Fn
    struct Fn: Encodable { let name: String; let description: String; let parameters: JSONValue; var strict: Bool? } }

// ---------- 流块 / 非流式响应（Decodable，全部可选） ----------
struct ChatChunk: Decodable {
    let id: String?
    let model: String?
    let choices: LossyArray<Choice>?
    let usage: Usage?
    let error: ProviderErrorBody.Inner?           // 流内错误帧 {"error":{…}}（§1.8）

    struct Choice: Decodable {
        let index: LenientInt?
        let delta: Delta?                          // 流式
        let message: Delta?                        // 非流式（标题生成，§8.6）
        let finishReason: String?
        enum CodingKeys: String, CodingKey { case index, delta, message; case finishReason = "finish_reason" }
    }
    struct Delta: Decodable {
        let role: String?
        let content: FlexibleText?                 // String / null / 部件数组
        let reasoningContent: String?              // DeepSeek 等（§5.2）
        let reasoning: String?                     // OpenRouter 风格：只显示，不回传（§1.3）
        let toolCalls: LossyArray<ToolCallDelta>?
        enum CodingKeys: String, CodingKey {
            case role, content, reasoning
            case reasoningContent = "reasoning_content", toolCalls = "tool_calls"
        }
    }
    struct ToolCallDelta: Decodable {
        let index: LenientInt?                     // 可能缺失、稀疏、乱序（§1.6）
        let id: String?                            // 可能缺失或为 ""
        let type: String?                          // 可能是 "" / "tool_call" / null，一律当 function
        let function: Fn?
        struct Fn: Decodable {
            let name: String?
            let arguments: String?                 // init(from:)：String 原样；Object/Array → JSONValue.jsonString
        }
    }
    struct Usage: Decodable {
        let promptTokens: LenientInt?, completionTokens: LenientInt?, totalTokens: LenientInt?
        let promptTokensDetails: PromptDetails?, completionTokensDetails: CompletionDetails?
        let promptCacheHitTokens: LenientInt?      // DeepSeek（§1.5）
        struct PromptDetails: Decodable { let cachedTokens: LenientInt?
            enum CodingKeys: String, CodingKey { case cachedTokens = "cached_tokens" } }
        struct CompletionDetails: Decodable { let reasoningTokens: LenientInt?
            enum CodingKeys: String, CodingKey { case reasoningTokens = "reasoning_tokens" } }
        enum CodingKeys: String, CodingKey {
            case promptTokens = "prompt_tokens", completionTokens = "completion_tokens", totalTokens = "total_tokens"
            case promptTokensDetails = "prompt_tokens_details", completionTokensDetails = "completion_tokens_details"
            case promptCacheHitTokens = "prompt_cache_hit_tokens"
        }
    }
}
```

#### 8.8.4 OpenAI Responses

```swift
// ---------- 请求 ----------
struct ResponsesRequest: Encodable {
    let model: String
    let input: [ResponsesInputItem]
    var tools: [ResponsesTool]?
    var stream: Bool? = true
    var store: Bool? = false                           // Catty 固定（§2.2）
    var include: [String]? = ["reasoning.encrypted_content"]
    var reasoning: Reasoning?                          // 仅推理模型（§2.7）
    var maxOutputTokens: Int?
    var temperature: Double?, topP: Double?
    struct Reasoning: Encodable { var effort: String?; var summary: String? }   // summary = "detailed"
    enum CodingKeys: String, CodingKey {
        case model, input, tools, stream, store, include, reasoning, temperature
        case maxOutputTokens = "max_output_tokens", topP = "top_p"
    }
}
enum ResponsesInputItem: Encodable {
    case message(role: String, content: ResponsesContent, id: String?)   // role: system/developer/user/assistant
    case reasoning(id: String?, encryptedContent: String, summary: [String])
    case functionCall(callID: String, name: String, arguments: String)    // 不带 fc_ id（§2.7）
    case functionCallOutput(callID: String, output: ResponsesToolOutput)
}
enum ResponsesContent: Encodable {
    case string(String)                                                    // system/developer
    case parts([Part])
    enum Part: Encodable { case inputText(String), inputImage(dataURL: String),
                           inputFile(filename: String, dataURL: String), outputText(String) }
}
enum ResponsesToolOutput: Encodable { case string(String), parts([ResponsesContent.Part]) }
struct ResponsesTool: Encodable { var type = "function"; let name: String
    let description: String; let parameters: JSONValue; var strict: Bool? }

// ---------- 流事件：一个宽松结构体，按 type 分派 ----------
struct ResponsesEvent: Decodable {
    let type: String                                   // 唯一必需字段；缺失则跳过该帧
    let sequenceNumber: LenientInt?                    // SDK 视为必填，Swift 不强制（§2.10）
    let outputIndex: LenientInt?
    let itemID: String?
    let summaryIndex: LenientInt?
    let delta: String?
    let item: Item?
    let response: ResponseObject?
    // error 事件两种形态（§2.10）
    let code: LenientString?
    let message: String?
    let error: ProviderErrorBody.Inner?

    struct Item: Decodable {
        let type: String?                              // reasoning / message / function_call / …
        let id: String?
        let callID: String?
        let name: String?
        let arguments: String?                         // 同 Chat：对象也接受
        let encryptedContent: String?
        let summary: LossyArray<SummaryPart>?
        let content: LossyArray<SummaryPart>?          // message 的 output_text 部件，结构同 {type,text}
        struct SummaryPart: Decodable { let type: String?; let text: String? }
        enum CodingKeys: String, CodingKey {
            case type, id, name, arguments, summary, content
            case callID = "call_id", encryptedContent = "encrypted_content"
        }
    }
    struct ResponseObject: Decodable {
        let id: String?
        let model: String?
        let status: String?
        let incompleteDetails: Incomplete?
        let error: ProviderErrorBody.Inner?
        let usage: Usage?
        let output: LossyArray<Item>?                  // 非流式响应（§8.6）
        struct Incomplete: Decodable { let reason: String? }
        struct Usage: Decodable {
            let inputTokens: LenientInt?, outputTokens: LenientInt?   // SDK 必填，Swift 可选（§2.8）
            let inputTokensDetails: Details?, outputTokensDetails: Details?
            struct Details: Decodable { let cachedTokens: LenientInt?; let reasoningTokens: LenientInt?
                enum CodingKeys: String, CodingKey { case cachedTokens = "cached_tokens", reasoningTokens = "reasoning_tokens" } }
            enum CodingKeys: String, CodingKey {
                case inputTokens = "input_tokens", outputTokens = "output_tokens"
                case inputTokensDetails = "input_tokens_details", outputTokensDetails = "output_tokens_details"
            }
        }
        enum CodingKeys: String, CodingKey { case id, model, status, error, usage, output
            case incompleteDetails = "incomplete_details" }
    }
    enum CodingKeys: String, CodingKey {
        case type, delta, item, response, code, message, error
        case sequenceNumber = "sequence_number", outputIndex = "output_index"
        case itemID = "item_id", summaryIndex = "summary_index"
    }
}
```

#### 8.8.5 Anthropic Messages

```swift
// ---------- 请求 ----------
struct AnthropicRequest: Encodable {
    let model: String
    let maxTokens: Int                                 // 必填（§3.6 的计算规则）
    var system: [TextBlock]?
    let messages: [AnthropicMessage]
    var tools: [AnthropicTool]?
    var thinking: Thinking?                            // 只有 enabled / adaptive 才编码
    var outputConfig: OutputConfig?
    var temperature: Double?, topP: Double?            // 启用思考时必须为 nil（§3.6）
    var stream: Bool? = true
    struct TextBlock: Encodable { var type = "text"; let text: String; var cacheControl: CacheControl? }
    struct CacheControl: Encodable { var type = "ephemeral" }
    struct Thinking: Encodable { let type: String; var budgetTokens: Int? }
    struct OutputConfig: Encodable { let effort: String }
    // CodingKeys：max_tokens、output_config、top_p、budget_tokens、cache_control
}
struct AnthropicMessage: Encodable { let role: String; let content: [AnthropicBlock] }   // user / assistant
enum AnthropicBlock: Encodable {
    case text(String, cacheControl: Bool)
    case image(mediaType: String, base64: String)
    case document(base64PDF: String, title: String?)
    case thinking(text: String, signature: String)
    case redactedThinking(data: String)
    case toolUse(id: String, name: String, input: JSONValue)          // input 是对象，不是字符串
    case toolResult(toolUseID: String, content: ToolResultContent, isError: Bool?, cacheControl: Bool)
    enum ToolResultContent: Encodable { case text(String), blocks([AnthropicBlock]) }
}
struct AnthropicTool: Encodable { let name: String; let description: String
    let inputSchema: JSONValue; var cacheControl: AnthropicRequest.CacheControl? }

// ---------- 流事件 ----------
struct AnthropicEvent: Decodable {
    let type: String
    let index: LenientInt?
    let message: Message?                              // message_start
    let contentBlock: Block?                           // content_block_start
    let delta: Delta?                                  // content_block_delta / message_delta
    let usage: Usage?                                  // message_delta
    let error: ProviderErrorBody.Inner?                // error 事件：{type, message}

    struct Message: Decodable {
        let id: String?, model: String?, stopReason: String?
        let usage: Usage?
        let content: LossyArray<Block>?                // 非流式响应（§8.6）
        enum CodingKeys: String, CodingKey { case id, model, usage, content; case stopReason = "stop_reason" }
    }
    struct Block: Decodable {
        let type: String?                              // text / thinking / redacted_thinking / tool_use
        let id: String?, name: String?
        let input: JSONValue?
        let text: String?, thinking: String?, signature: String?, data: String?
    }
    struct Delta: Decodable {
        let type: String?                              // text_delta / thinking_delta / signature_delta / input_json_delta
        let text: String?, thinking: String?, signature: String?
        let partialJSON: String?
        let stopReason: String?, stopSequence: String?
        enum CodingKeys: String, CodingKey {
            case type, text, thinking, signature
            case partialJSON = "partial_json", stopReason = "stop_reason", stopSequence = "stop_sequence"
        }
    }
    struct Usage: Decodable {
        let inputTokens: LenientInt?, outputTokens: LenientInt?
        let cacheReadInputTokens: LenientInt?, cacheCreationInputTokens: LenientInt?
        enum CodingKeys: String, CodingKey {
            case inputTokens = "input_tokens", outputTokens = "output_tokens"
            case cacheReadInputTokens = "cache_read_input_tokens"
            case cacheCreationInputTokens = "cache_creation_input_tokens"
        }
    }
    enum CodingKeys: String, CodingKey { case type, index, message, delta, usage, error
        case contentBlock = "content_block" }
}
```

#### 8.8.6 Google Gemini

```swift
// ---------- 请求（camelCase，不需要 CodingKeys 改名） ----------
struct GeminiRequest: Encodable {
    let contents: [GeminiContent]
    var systemInstruction: GeminiContent?             // role 为 nil
    var tools: [ToolGroup]?
    var generationConfig: GenerationConfig?
    struct ToolGroup: Encodable { let functionDeclarations: [FunctionDeclaration] }
    struct FunctionDeclaration: Encodable { let name: String; let description: String; let parameters: JSONValue }
    struct GenerationConfig: Encodable {
        var maxOutputTokens: Int?, temperature: Double?, topP: Double?
        var thinkingConfig: ThinkingConfig?
        struct ThinkingConfig: Encodable { var thinkingBudget: Int?; var thinkingLevel: String?; var includeThoughts: Bool? }
    }
}
struct GeminiContent: Codable { var role: String?; var parts: [GeminiPart] }       // user / model
struct GeminiPart: Codable {
    var text: String?
    var thought: Bool?                                 // 解码时也接受 "true" 字符串更稳妥
    var thoughtSignature: String?
    var inlineData: InlineData?
    var functionCall: FunctionCall?
    var functionResponse: FunctionResponse?
    struct InlineData: Codable { let mimeType: String; let data: String }          // data 为纯 base64
    struct FunctionCall: Codable { var id: String?; var name: String?; var args: JSONValue? }
    struct FunctionResponse: Codable {
        var id: String?; let name: String
        let response: ResponseBody                     // {name, content}（§4.4）
        var parts: [GeminiPart]?                       // Gemini 3 工具结果图片（§4.10）
        struct ResponseBody: Codable { let name: String; let content: JSONValue }
    }
}

// ---------- 流块 / 非流式响应 ----------
struct GeminiChunk: Decodable {
    let candidates: LossyArray<Candidate>?             // 可能缺失或为空（§4.7）
    let usageMetadata: UsageMetadata?
    let promptFeedback: PromptFeedback?                // §4.9
    let error: ProviderErrorBody.Inner?                // 顶层 error（SDK 不认，Swift 要认，§4.9）
    let modelVersion: String?, responseId: String?

    struct Candidate: Decodable {
        let content: Content?
        let finishReason: String?
        let finishMessage: String?
        struct Content: Decodable { let role: String?; let parts: LossyArray<GeminiPart>? }
    }
    struct UsageMetadata: Decodable {
        let promptTokenCount: LenientInt?, cachedContentTokenCount: LenientInt?
        let candidatesTokenCount: LenientInt?, thoughtsTokenCount: LenientInt?, totalTokenCount: LenientInt?
    }
    struct PromptFeedback: Decodable { let blockReason: String? }
}
```

#### 8.8.7 解析入口

```swift
/// 每个 SSE data payload 的统一入口（§8.1 取出 payload 之后）
func decodePayload<T: Decodable>(_ payload: String, as: T.Type) -> Result<T, AIDecodeFailure> {
    guard let data = payload.data(using: .utf8) else { return .failure(.notUTF8) }
    // 1. 先看是不是错误帧：四种协议的错误都能被 ProviderErrorBody 读出 message
    // 2. 再按协议类型解码；失败返回 .failure(.decoding(codingPath, preview: payload.prefix(300)))
    // 3. 解码失败的单帧：记录并跳过，不终止整个流（与 SDK 的“发 error 部件、继续读”一致）
    fatalError("草案")
}
```

实现时要注意的 Swift 细节：

- **合成的 `init(from:)` 不够宽松**：Optional 属性用的是 `decodeIfPresent`，键缺失或为 `null` 没问题，但**键存在且类型不对**（比如 `error` 是字符串、`index` 是字符串）仍然抛 `typeMismatch`，整帧失败。所以上面凡是“类型可能变”的字段都用了 `LenientInt` / `LenientString` / `FlexibleText` / `JSONValue` 包一层；其余字段若担心，就手写 `init(from:)`，逐个 `try?`。
- `LenientInt` 等包装类型本身作为 Optional 属性时，键存在但值为 `null` 会得到 `nil`（`decodeIfPresent` 先判 nil），符合预期。
- `arguments` 的对象形式：`ToolCallDelta.Fn` 与 `ResponsesEvent.Item` 需要手写 `init(from:)`：先 `try? decode(String.self)`，失败再 `try? decode(JSONValue.self).jsonString`。
- 编码侧（请求）相反，要**严格**：nil 字段不编码（`encodeIfPresent`），但 Chat 的 assistant `content: null` 必须显式 `encodeNil`；Anthropic 的 `thinking` 为 disabled 时整个字段不编码。

---

## 附：本文"未确认"事项汇总

### 已确认（旧版汇总中的 8 条，结论见正文）

| # | 原问题 | 结论 | 位置 |
|---|---|---|---|
| 1 | Chat：推理模型的 system 是否改用 `developer` | 是。SDK 认定的推理模型用 `"role":"developer"`，其他用 `system` | §1.2 |
| 2 | Chat：流式是否自动加 `stream_options` | 是。流式时固定 `{"include_usage": true}`，非流式不发 | §1.2 |
| 3 | Chat：推理模型是否把 `max_tokens` 换成 `max_completion_tokens` | 是，并删掉 `max_tokens`，同时删掉 temperature/top_p/penalty | §1.2 |
| 4 | 未设 `toolChoice` 时是否省略 `tool_choice` | 是，Chat / Responses / Anthropic 都不发 | §1.2、§2.7、§3.6 |
| 5 | Responses：system 放哪；`forceReasoning` 的效果；多模态工具结果 | system 放 `input`（推理模型用 developer），不用 `instructions`；`forceReasoning` 让 SDK 把未知模型当推理模型；图片结果的序列化见 §2.11 | §2.3、§2.7、§2.11 |
| 6 | Anthropic：`max_tokens` 默认值、`system` 形式、思考时的采样参数、`is_error`、`redacted_thinking` 键名、`cache_control` 落点 | 默认取模型上限（未知模型 4096，思考时加 budget 后再截）；`system` 总是文本块数组；思考时删掉 temperature/top_p；Catty 从不发 `is_error`；键名 `redactedData`；落在消息最后一个内容块 | §3.5、§3.6 |
| 7 | Gemini：工具结果角色、`functionResponse` 结构、缺 id 时如何生成 | `user` 角色；`{id, name, response:{name, content}}`；缺 id 时 SDK 用 `generateId()` 生成 16 位随机串 | §4.4、§4.6、§4.7 |
| 8 | SDK 默认 `maxRetries` 与退避 | 2 次，初始 2000 ms、倍数 2，尊重 `retry-after`，只在拿到流之前重试 | §0.5、§7.5 |

### 仍未确认（需实测或抓包）

| # | 问题 | 位置 | 怎么确认 |
|---|---|---|---|
| U1 | Chat 不支持工具时的 Swift 降级方案（Netcatty 没有对应实现，是本文提出的设计） | §1.10 | 找一个不支持 tools 的模型，实测报错文本和重试结果 |
| U2 | Responses 降级时折叠历史工具调用的方案 | §2.12 | 同上 |
| U3 | Anthropic 对 429/500/529 比 SDK 多重试几类错误，属于设计选择 | §3.9 | 实现后观察限流场景 |
| U4 | Anthropic 不支持工具时的报错形式 | §3.11 | 实测兼容网关 |
| U5 | Gemini 流式中途出错的 SSE 格式 | §4.9 | 抓包 |
| U6 | Gemma 系列在 Gemini API 上是否支持 `functionDeclarations` | §4.11 | 实测 |

另外：本文的 SDK 结论来自 unpkg 上同版本发布包的源码，不是抓包结果。第三方网关的实际行为仍以抓包为准。

