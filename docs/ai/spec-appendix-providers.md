# 规格附录 A：Catty Agent 提供商配置（Provider Config）

> 适用范围：把 Netcatty 内置 AI 助手 **Catty Agent** 的"提供商配置 / baseURL 规范化 / 请求头 / 模型发现 / 连接测试 / 视觉能力"移植到 Swift（`URLSession` 手写 HTTP/SSE，不引入第三方 SDK）。
>
> 出处约定：`相对路径:行号`，根目录为 `/Users/zzz/Desktop/mycode/Netcatty/Netcatty`。代码原文（字符串、正则、默认值、URL）原样复制。
> 标"**未确认**"的条目表示源码中找不到直接证据，移植时需实测。
>
> 线协议（请求体 / SSE 事件）见姊妹文档 `docs/ai/spec-appendix-protocols.md`。

---

## 0. 总体架构速览（移植前必读）

Netcatty 的请求链路分两段（Swift 端可以合并为一段）：

```mermaid
flowchart LR
  A[Renderer: Vercel AI SDK v7<br/>createOpenAI/createAnthropic/createGoogle] -->|自定义 fetch<br/>createBridgeFetchForSDK| B[IPC: netcatty:ai:chat:stream<br/>或 netcatty:ai:fetch]
  B --> C[Main: injectApiKeyIntoRequest<br/>替换 __IPC_SECURED__ / 覆盖自定义头]
  C --> D[Main: isAllowedFetchUrl 主机白名单]
  D --> E[Main: http/https.request<br/>proxy agent + rejectUnauthorized]
  E -->|仅转发 data: 行| A
```

- Renderer 从不持有明文 API Key：SDK 用占位符 `'__IPC_SECURED__'` 构造认证头（`infrastructure/ai/sdk/providers.ts:453`，`infrastructure/ai/sdk/providers.ts:775`），主进程再替换为解密后的真实 key（`electron/bridges/aiBridge.cjs:297`、`electron/bridges/aiBridge.cjs:305-335`）。
- 流式请求：主进程逐行读取响应，**只把 `data:` 行的 payload 通过 IPC 转发**（`event:` 行被丢弃），Renderer 再把每个 payload 重新包成 `data: ${payload}\n\n` 交给 SDK（`electron/bridges/aiBridge.cjs:834-845`、`infrastructure/ai/sdk/providers.ts:579-582`）。因此 **Anthropic / Responses 的事件类型必须从 JSON 的 `type` 字段判定**，不能依赖 SSE `event:` 名。
- Swift 移植建议：无需 IPC 与占位符机制，直接在 `URLRequest` 上写真实头；但 **"自定义头覆盖 SDK 生成头"的合并语义**（见 §5）必须保留。

---

## 1. 类型定义

### 1.1 `AIProviderId` 全列表

出处：`infrastructure/ai/types.ts:8-22`

```ts
export type AIProviderId =
  | 'hualong'
  | 'openai'
  | 'anthropic'
  | 'google'
  | 'ollama'
  | 'openrouter'
  | 'opencode-go'
  | 'qwen'
  | 'deepseek'
  | 'kimi'
  | 'zhipu'
  | 'doubao'
  | 'mimo'
  | 'custom';
```

共 14 个。`providerId` 只决定"路由/显示身份"与少量厂商特例；线协议由 `style` 决定（`infrastructure/ai/types.ts:24-30`）。

### 1.2 相关枚举

| 类型 | 取值 | 出处 |
|---|---|---|
| `ProviderStyle` | `'openai' \| 'anthropic' \| 'google'` | `infrastructure/ai/types.ts:30` |
| `OpenAIApiFormat` | `'chat' \| 'responses'`（默认 `chat`，`responses` 需显式开启） | `infrastructure/ai/types.ts:32-38` |
| `FixedModelProtocol` | `'chat' \| 'responses' \| 'messages' \| 'google'` | `infrastructure/ai/types.ts:506` |

Swift 建议：

```swift
enum AIProviderId: String, Codable, CaseIterable {
    case hualong, openai, anthropic, google, ollama, openrouter
    case opencodeGo = "opencode-go"
    case qwen, deepseek, kimi, zhipu, doubao, mimo, custom
}
enum ProviderStyle: String, Codable { case openai, anthropic, google }
enum OpenAIApiFormat: String, Codable { case chat, responses }
enum FixedModelProtocol: String, Codable { case chat, responses, messages, google }
```

### 1.3 `ProviderConfig` 字段

出处：`infrastructure/ai/types.ts:50-76`；表单保存逻辑：`components/settings/tabs/ai/ProviderConfigForm.tsx:375-440`。

| 字段 | 类型 | 默认值 / 缺省语义 | 含义 | 加密存储 | 出处 |
|---|---|---|---|---|---|
| `id` | `string` | 必填 | 配置实例 ID（同一 providerId 可有多个实例）；主进程按它查找 key 与 `skipTLSVerify` | 否 | `types.ts:51`、`electron/bridges/aiBridge.cjs:279-294` |
| `providerId` | `AIProviderId` | 必填 | 厂商身份 | 否 | `types.ts:52` |
| `name` | `string` | 表单缺省取 `PROVIDER_PRESETS[providerId].name` | 显示名 | 否 | `types.ts:53`、`ProviderConfigForm.tsx:90`、`ProviderConfigForm.tsx:388-404` |
| `style?` | `ProviderStyle` | 缺省按 `providerId` 推导（见 §3） | 线协议族覆盖；fixedProtocol 预设保存时强制清空 | 否 | `types.ts:54-55`、`ProviderConfigForm.tsx:413` |
| `openaiApi?` | `OpenAIApiFormat` | 缺省 = `chat`；仅当 style 解析为 `openai` 且选 `responses` 才保存 | Chat Completions / Responses | 否 | `types.ts:56-60`、`ProviderConfigForm.tsx:414` |
| `iconId?` | `string` | 缺省回落到 `providerId` 图标 | 内置图标 key（见 §2.4） | 否 | `types.ts:61-62` |
| `iconDataUrl?` | `string` | 无 | 用户上传图标 data URL，写入前压缩为 64x64 webp；优先级高于 `iconId` | 否 | `types.ts:63-64` |
| `apiKey?` | `string` | 空 → 保存为 `undefined` | API Key。保存前 `encryptField()`，密文前缀 `enc:v1:`；若加密桥不可用 `encryptField` 会**原样返回明文**（无强制） | 是（`enc:v1:`，可能回退明文） | `types.ts:65`、`ProviderConfigForm.tsx:427-432`、`infrastructure/persistence/secureFieldAdapter.ts:84-89` |
| `baseURL?` | `string` | 空 → `undefined`；ollama 保存规范化后的地址 | 自定义端点 | 否 | `types.ts:66`、`ProviderConfigForm.tsx:405-407` |
| `defaultModel?` | `string` | 空 → `undefined` | 默认模型 ID | 否 | `types.ts:67` |
| `customHeaders?` | `Record<string,string>` | 空对象 | 自定义请求头；**值**逐个加密，且**不允许回退明文**（失败抛 `'Secure header storage is unavailable'`） | 是（仅值，强制） | `types.ts:68`、`infrastructure/ai/providerHeaderCredentials.ts:24-34` |
| `enabled` | `boolean` | 必填 | 是否启用 | 否 | `types.ts:69` |
| `skipTLSVerify?` | `boolean` | `false`（保存时 `false` → `undefined`） | 跳过 TLS 证书校验（自签证书） | 否 | `types.ts:70`、`ProviderConfigForm.tsx:96`、`ProviderConfigForm.tsx:411` |
| `contextWindow?` | `number` | 无 | 用户手填上下文窗口，优先于发现值；必须为正整数 | 否 | `types.ts:71-72`、`ProviderConfigForm.tsx:390-400` |
| `modelContextWindows?` | `Record<string, number>` | 无 | 发现得到的 modelId→窗口；当 baseURL/key/headers/style/skipTLS 变化时清空 | 否 | `types.ts:73-74`、`ProviderConfigForm.tsx:146-163`、`ProviderConfigForm.tsx:205-216` |
| `advancedParams?` | `ProviderAdvancedParams` | 无（全部字段为空时保存为 `undefined`） | 采样参数 | 否 | `types.ts:75`、`ProviderConfigForm.tsx:412` |

加密前缀：`const ENC_PREFIX = "enc:v1:";`（`electron/bridges/aiBridge.cjs:250`）；主进程解密：前缀后为 base64，交给 Electron `safeStorage.decryptString`（`electron/bridges/aiBridge.cjs:260-273`）。不带前缀的值视为明文。

**Swift 移植建议**：用 Keychain 存 `apiKey` 与 `customHeaders` 的值，配置 JSON 中只存 Keychain 引用；保留"header 值加密失败即拒绝保存"的强约束。

### 1.4 `ProviderAdvancedParams` 字段

定义：`infrastructure/ai/types.ts:40-48`；保存时钳制：`components/settings/tabs/ai/ProviderConfigForm.tsx:377-386`；发送：`infrastructure/ai/harness/turnDrivers/cattyStreamProcessor.ts:284-289`。

| 字段 | 类型 | 取值范围（保存时钳制） | 何时发送 | SDK 参数 → 线字段（见协议附录） |
|---|---|---|---|---|
| `maxTokens?` | `number` | `> 0`，`Math.max(1, Math.round(v))` | `!= null` 时作为 `maxOutputTokens` | Chat: `max_tokens`；Responses: `max_output_tokens`；Anthropic: `max_tokens`；Gemini: `generationConfig.maxOutputTokens`（字段名依据官方文档，**SDK 映射未在本地源码核实**） |
| `temperature?` | `number` | `[0, 2]` | `!= null` | Chat: `temperature`（`cattyReasoning.test.ts:613-615` 证实） |
| `topP?` | `number` | `[0, 1]` | `!= null` | Chat: `top_p`（`cattyReasoning.test.ts:615` 证实） |
| `frequencyPenalty?` | `number` | `[-2, 2]` | `!= null` | Chat: `frequency_penalty`（**未确认**） |
| `presencePenalty?` | `number` | `[-2, 2]` | `!= null` | Chat: `presence_penalty`（**未确认**） |
| `reasoningEffort?` | `string` | 仅 `'low' \| 'medium' \| 'high' \| 'xhigh' \| 'max'`（`PROVIDER_REASONING_EFFORT_OPTIONS`） | 作为"提供商级默认思考深度"；composer 芯片优先；`'default'`/空值不发送 | 见协议附录"思考深度映射" |

- `PROVIDER_REASONING_EFFORT_OPTIONS = ['low', 'medium', 'high', 'xhigh', 'max']`：`infrastructure/ai/cattyReasoning.ts:40`。
- 有效深度：`resolveEffectiveCattyReasoningEffort(chip, providerDefault)` —— 芯片非空则用芯片；否则 provider 默认值 `trim().toLowerCase()`，`''` 或 `'default'` → 不发送（`infrastructure/ai/cattyReasoning.ts:59-68`）。
- 缺省输出上限：`DEFAULT_MAX_OUTPUT_TOKENS = 4096`（`infrastructure/ai/harness/contextBudget.ts:12`）——**仅用于上下文压缩预算计算**，`maxTokens` 未配置时**不发送** `max_tokens`（`cattyTurnDriver.ts:358` 只用于预算；`cattyStreamProcessor.ts:284` 仅在 `!= null` 时传）。注意：Anthropic Messages API 要求 `max_tokens` 必填，`@ai-sdk/anthropic` 未配置时会自行填默认值，具体值**未确认**（SDK 源码不在本地）。Swift 端必须自己给 Anthropic 填一个默认值。

---

## 2. `PROVIDER_PRESETS` 完整表

出处：`infrastructure/ai/types.ts:483-657`（`ProviderPreset` 接口 `483-503`，表体 `509-657`）。

`ProviderPreset` 字段（`types.ts:483-503`）：`name`、`defaultBaseURL`、`modelsEndpoint?`、`defaultModels?`（模型下拉的种子建议，**不是**默认选中模型）、`sponsorUrl?`、`fixedProtocol?`、`modelProtocols?`、`protocolBaseURLs?`。

> 注意：`PROVIDER_PRESETS` **没有 `iconId` 字段**，也没有"默认选中模型"字段。图标由 `providerId` 查 `SETTINGS_ICON_PATHS` 决定（§2.4）。"是否需要 apiKey"也不在预设里，而是在连接测试/模型发现中硬编码为"除 `ollama` 外都需要"（`infrastructure/ai/providerConnectionProbe.ts:70`、`infrastructure/ai/cattyProviderModels.ts:132`、`components/settings/tabs/ai/ModelSelector.tsx:120`）。

### 2.1 主表

| providerId | 显示名 `name` | `defaultBaseURL` | `modelsEndpoint` | 推导 style（§3） | openaiApi 默认 | fixedProtocol | 需要 apiKey | 图标（§2.4） | `defaultModels` 数量 | 其他 |
|---|---|---|---|---|---|---|---|---|---|---|
| `hualong` | `HuaLongAI` | `https://api.hualong.online/v1` | `/models` | openai | chat | 否 | 是 | `/ai/providers/hualong-ai.png` | 1 | `sponsorUrl: 'https://netcatty.hualong-ai.com/'` |
| `openai` | `OpenAI` | `https://api.openai.com/v1` | `/models` | openai | chat | 否 | 是 | `/ai/providers/openai.svg` | 0 | — |
| `anthropic` | `Anthropic` | `https://api.anthropic.com` | `/v1/models` | anthropic | — | 否 | 是 | `/ai/providers/anthropic.svg` | 0 | baseURL 不含 `/v1`，聊天时自动补（§4.2） |
| `google` | `Google AI` | `https://generativelanguage.googleapis.com/v1beta` | （无） | google | — | 否 | 是 | `/ai/providers/google.svg` | 0 | 无模型发现；连接测试用 `/models`（§7） |
| `ollama` | `Ollama` | `http://localhost:11434/v1` | `/models` | openai | chat | 否 | **否** | `/ai/providers/ollama.svg` | 0 | 无 key 时 apiKey 用字面量 `'ollama'`（§4.3） |
| `openrouter` | `OpenRouter` | `https://openrouter.ai/api/v1` | `/models` | openai | chat | 否 | 是 | `/ai/providers/openrouter.svg` | 0 | baseURL 为空时回退 `https://openrouter.ai/api/v1`（§4.4） |
| `opencode-go` | `OpenCode Go` | `https://opencode.ai/inference/go/openai/v1` | `/models` | **按模型**（见 2.2） | **按模型** | **是** | 是 | `/ai/providers/opencode-go.svg` | 29 | `modelProtocols` + `protocolBaseURLs`；自动加 `x-opencode-session` 与 UA（§5.3） |
| `qwen` | `Qwen` | `https://dashscope.aliyuncs.com/compatible-mode/v1` | `/models` | openai | chat | 否 | 是 | `/ai/providers/qwen.svg` | 10 | — |
| `deepseek` | `DeepSeek` | `https://api.deepseek.com/v1` | `/models` | openai | chat | 否 | 是 | `/ai/providers/deepseek.svg` | 4 | `reasoning_content` 回传；`prompt_cache_hit_tokens` 归一化（协议附录） |
| `kimi` | `Kimi` | `https://api.moonshot.ai/v1` | `/models` | openai | chat | 否 | 是 | `/ai/providers/kimi.svg` | 5 | — |
| `zhipu` | `Zhipu` | `https://open.bigmodel.cn/api/paas/v4` | `/models` | openai | chat | 否 | 是 | `/ai/providers/zhipu.svg` | 8 | 注意路径是 `/v4` 而非 `/v1` |
| `doubao` | `Doubao` | `https://ark.cn-beijing.volces.com/api/v3` | `/models` | openai | chat | 否 | 是 | `/ai/providers/doubao.svg` | 4 | 路径 `/api/v3` |
| `mimo` | `Xiaomi MiMo` | `https://api.xiaomimimo.com/v1` | `/models` | openai | chat | 否 | 是 | `/ai/providers/xiaomi.svg` | 2 | — |
| `custom` | `Custom` | `''`（空串） | （无） | openai（可改） | chat | 否 | 是 | `/ai/providers/custom.svg` | 0 | 用户自填一切 |

### 2.2 `opencode-go` 的 `modelProtocols`（完整）与 `protocolBaseURLs`

出处：`infrastructure/ai/types.ts:529-548`。未列出的模型一律 `chat`（`types.ts:89`）。

| 模型 ID | 原生协议 | 实际 style | 实际 openaiApi | 请求 baseURL（`protocolBaseURLs`） |
|---|---|---|---|---|
| `grok-4.7` | `responses` | openai | responses | `https://opencode.ai/inference/go/openai/v1` |
| `gpt-5.6-luna` | `responses` | openai | responses | `https://opencode.ai/inference/go/openai/v1` |
| `gpt-6-luna` | `responses` | openai | responses | `https://opencode.ai/inference/go/openai/v1` |
| `muse-spark-1.2-contributor` | `responses` | openai | responses | `https://opencode.ai/inference/go/openai/v1` |
| `muse-spark-1.3-contributor` | `responses` | openai | responses | `https://opencode.ai/inference/go/openai/v1` |
| `claude-haiku-5-5` | `messages` | anthropic | — | `https://opencode.ai/inference/go/anthropic/v1` |
| `minimax-m3` | `messages` | anthropic | — | `https://opencode.ai/inference/go/anthropic/v1` |
| `qwen3.8-max` | `messages` | anthropic | — | `https://opencode.ai/inference/go/anthropic/v1` |
| `qwen3.8-flash` | `messages` | anthropic | — | `https://opencode.ai/inference/go/anthropic/v1` |
| `qwen3.7-plus` | `messages` | anthropic | — | `https://opencode.ai/inference/go/anthropic/v1` |
| `qwen4-max` | `messages` | anthropic | — | `https://opencode.ai/inference/go/anthropic/v1` |
| `gemini-4-argon` | `google` | google | — | `https://opencode.ai/inference/go/google/v1beta` |
| （其他任何 ID） | `chat` | openai | chat | `https://opencode.ai/inference/go/openai/v1` |

测试佐证：`infrastructure/ai/sdkProviders.test.ts:100-147`（`kimi-k3`→`openai.chat`，`grok-4.7`→`openai.responses`，`qwen3.8-max`→anthropic，`gemini-4-argon`→google；Google 流式 URL 为 `https://opencode.ai/inference/go/google/v1beta/models/gemini-4-argon:streamGenerateContent?alt=sse`，见 `sdkProviders.test.ts:564-567`）。

### 2.3 各预设 `defaultModels`（完整）

| providerId | defaultModels（原样，按源码顺序） | 出处 |
|---|---|---|
| `hualong` | `deepseek-v4.1-flash` | `types.ts:514` |
| `opencode-go` | `deepseek-v4.1-flash`, `deepseek-v4-pro`, `glm-5.3`, `glm-5.3-flash`, `glm-5.2`, `kimi-k3`, `kimi-k3.1-pro`, `kimi-k2.7-code`, `qwen4-max`, `qwen3.8-max`, `qwen3.8-flash`, `qwen3.7-plus`, `minimax-m3`, `minimax-m3.1-flash`, `mimo-v2.6-pro`, `mimo-v2.6-flash`, `grok-4.7`, `gpt-5.6-luna`, `gpt-6-luna`, `claude-haiku-5-5`, `gemini-4-argon`, `longcat-2.0`, `step-5-preview`, `hy4`, `hy3`, `beam-free`, `iceman-contributor-free`, `longcat-2.5-free`, `hy4-flash-free` | `types.ts:549-579` |
| `qwen` | `qwen3.7-plus`, `qwen3.7-max`, `qwen3.6-plus`, `qwen3.6-flash`, `qwen3.6-max-preview`, `qwen3.5-plus`, `qwen3-coder-plus`, `qwen3-coder-flash`, `qwen-plus`, `qwen-plus-latest` | `types.ts:585-596` |
| `deepseek` | `deepseek-v4-flash`, `deepseek-v4-pro`, `deepseek-chat`, `deepseek-reasoner` | `types.ts:602-607` |
| `kimi` | `kimi-k2.6`, `kimi-k2.5`, `moonshot-v1-128k`, `moonshot-v1-32k`, `moonshot-v1-8k` | `types.ts:613-619` |
| `zhipu` | `glm-5.1`, `glm-5`, `glm-5-turbo`, `glm-4.7`, `glm-4.7-flash`, `glm-4.6`, `glm-4.5`, `glm-4.5-air` | `types.ts:625-634` |
| `doubao` | `doubao-seed-2-0-pro-260215`, `doubao-seed-2-0-lite-260215`, `doubao-seed-2-0-mini-260215`, `doubao-seed-2-0-code-preview-260215` | `types.ts:640-645` |
| `mimo` | `mimo-v2.5-pro`, `mimo-v2.5` | `types.ts:651-654` |
| 其他 | 无 | — |

模型下拉种子 = `defaultModel`（若有）+ 预设 `defaultModels` 去重（`infrastructure/ai/composerPicker.ts:145-158`）。

### 2.4 图标映射（`public/ai/providers/`）

`providerId` → 图标（缺省图标，`components/settings/tabs/ai/types.ts:285-304`）：

| providerId | 路径 | 背景色 class（`types.ts:306-325`） |
|---|---|---|
| hualong | `/ai/providers/hualong-ai.png` | `border border-border/60 bg-white p-0.5`（全彩，不反色） |
| openai | `/ai/providers/openai.svg` | `bg-emerald-600` |
| anthropic | `/ai/providers/anthropic.svg` | `bg-orange-600` |
| google | `/ai/providers/google.svg` | `bg-blue-600` |
| ollama | `/ai/providers/ollama.svg` | `bg-purple-600` |
| openrouter | `/ai/providers/openrouter.svg` | `bg-pink-600` |
| opencode-go | `/ai/providers/opencode-go.svg` | `bg-[#131010]`（全彩，不反色） |
| qwen | `/ai/providers/qwen.svg` | `bg-[#615CED]` |
| deepseek | `/ai/providers/deepseek.svg` | `bg-[#4D6BFE]` |
| kimi | `/ai/providers/kimi.svg` | `bg-zinc-800` |
| zhipu | `/ai/providers/zhipu.svg` | `bg-[#3859FF]` |
| doubao | `/ai/providers/doubao.svg` | `bg-[#0066FF]` |
| mimo | `/ai/providers/xiaomi.svg` | `bg-[#FF6900]` |
| custom | `/ai/providers/custom.svg` | `bg-zinc-600` |

全彩集合：`FULL_COLOR_PROVIDER_ICONS = new Set(["hualong", "opencode-go"])`（`types.ts:331`）。

可选内置 `iconId`（`BUILTIN_PROVIDER_ICONS`，`components/settings/tabs/ai/types.ts:353-373`）：`hualong`、`anthropic`、`openai`、`google`、`ollama`、`openrouter`、`deepseek`、`moonshot`、`kimi`、`qwen`、`zhipu`、`doubao`、`xiaomi`、`mistral`、`cohere`、`grok`、`perplexity`、`groq`、`huggingface`；文件分别为 `hualong-ai.png` 与同名 `.svg`（`xiaomi.svg`、`moonshot.svg`、`mistral.svg`、`cohere.svg`、`grok.svg`、`perplexity.svg`、`groq.svg`、`huggingface.svg` 等）。目录实际文件：`xiaomi.svg, huggingface.svg, hualong-ai.png, groq.svg, openai.svg, custom.svg, kimi.svg, mistral.svg, deepseek.svg, qwen.svg, google.svg, opencode-go.svg, grok.svg, anthropic.svg, doubao.svg, openrouter.svg, moonshot.svg, ollama.svg, cohere.svg, perplexity.svg, zhipu.svg` + `NOTICE.md`（lobe-icons 子集，MIT）。

图标优先级（`components/settings/tabs/ai/ProviderIconBadge.tsx:55-110`）：`iconDataUrl` > `iconId`（查 `BUILTIN_PROVIDER_ICON_BY_ID`）> `providerId`（查 `SETTINGS_ICON_PATHS`）。非全彩 SVG 渲染时加 `brightness-0 invert`（白色剪影）。

### 2.5 原始 TS 片段（`infrastructure/ai/types.ts:509-657`）

```ts
export const PROVIDER_PRESETS: Record<AIProviderId, ProviderPreset> = {
  hualong: {
    name: 'HuaLongAI',
    defaultBaseURL: 'https://api.hualong.online/v1',
    modelsEndpoint: '/models',
    defaultModels: ['deepseek-v4.1-flash'],
    sponsorUrl: 'https://netcatty.hualong-ai.com/',
  },
  openai: { name: 'OpenAI', defaultBaseURL: 'https://api.openai.com/v1', modelsEndpoint: '/models' },
  anthropic: { name: 'Anthropic', defaultBaseURL: 'https://api.anthropic.com', modelsEndpoint: '/v1/models' },
  google: { name: 'Google AI', defaultBaseURL: 'https://generativelanguage.googleapis.com/v1beta' },
  ollama: { name: 'Ollama', defaultBaseURL: 'http://localhost:11434/v1', modelsEndpoint: '/models' },
  openrouter: { name: 'OpenRouter', defaultBaseURL: 'https://openrouter.ai/api/v1', modelsEndpoint: '/models' },
  'opencode-go': {
    name: 'OpenCode Go',
    defaultBaseURL: 'https://opencode.ai/inference/go/openai/v1',
    modelsEndpoint: '/models',
    fixedProtocol: true,
    modelProtocols: {
      'grok-4.7': 'responses',
      'gpt-5.6-luna': 'responses',
      'gpt-6-luna': 'responses',
      'muse-spark-1.2-contributor': 'responses',
      'muse-spark-1.3-contributor': 'responses',
      'claude-haiku-5-5': 'messages',
      'minimax-m3': 'messages',
      'qwen3.8-max': 'messages',
      'qwen3.8-flash': 'messages',
      'qwen3.7-plus': 'messages',
      'qwen4-max': 'messages',
      'gemini-4-argon': 'google',
    },
    protocolBaseURLs: {
      chat: 'https://opencode.ai/inference/go/openai/v1',
      responses: 'https://opencode.ai/inference/go/openai/v1',
      messages: 'https://opencode.ai/inference/go/anthropic/v1',
      google: 'https://opencode.ai/inference/go/google/v1beta',
    },
    defaultModels: [ /* 见 §2.3，共 29 个 */ ],
  },
  qwen: { name: 'Qwen', defaultBaseURL: 'https://dashscope.aliyuncs.com/compatible-mode/v1', modelsEndpoint: '/models', defaultModels: [/* §2.3 */] },
  deepseek: { name: 'DeepSeek', defaultBaseURL: 'https://api.deepseek.com/v1', modelsEndpoint: '/models', defaultModels: [/* §2.3 */] },
  kimi: { name: 'Kimi', defaultBaseURL: 'https://api.moonshot.ai/v1', modelsEndpoint: '/models', defaultModels: [/* §2.3 */] },
  zhipu: { name: 'Zhipu', defaultBaseURL: 'https://open.bigmodel.cn/api/paas/v4', modelsEndpoint: '/models', defaultModels: [/* §2.3 */] },
  doubao: { name: 'Doubao', defaultBaseURL: 'https://ark.cn-beijing.volces.com/api/v3', modelsEndpoint: '/models', defaultModels: [/* §2.3 */] },
  mimo: { name: 'Xiaomi MiMo', defaultBaseURL: 'https://api.xiaomimimo.com/v1', modelsEndpoint: '/models', defaultModels: [/* §2.3 */] },
  custom: { name: 'Custom', defaultBaseURL: '' },
};
```

### 2.6 Web 搜索提供商（仅列出，细节另文）

`WebSearchProviderId = 'tavily' | 'exa' | 'bocha' | 'deepseek' | 'zhipu' | 'searxng'`；`WebSearchConfig { providerId; apiKey?(enc:v1); apiHost?; enabled; maxResults?(默认 5) }`；预设 `WEB_SEARCH_PROVIDER_PRESETS`：tavily `https://api.tavily.com`、exa `https://api.exa.ai`、bocha `https://api.bochaai.com`、deepseek `https://api.deepseek.com`、zhipu `https://open.bigmodel.cn/api/paas/v4`、searxng `''`（不需要 key，但必须填 apiHost）。出处 `infrastructure/ai/types.ts:404-435`。主进程用占位符 `"__WEB_SEARCH_KEY__"` 注入 key（`electron/bridges/aiBridge.cjs:299`、`electron/bridges/aiBridge/providerHandlers.cjs:81-90`）。

---

## 3. 协议判定逻辑

### 3.1 原始 TS（`infrastructure/ai/types.ts:83-139`）

```ts
export function resolveProviderModelProtocol(providerId, modelId): FixedModelProtocol | undefined {
  const preset = PROVIDER_PRESETS[providerId];
  if (!preset?.fixedProtocol) return undefined;
  return (modelId && preset.modelProtocols?.[modelId]) || 'chat';
}

export function resolveProviderStyle(config, modelId?): ProviderStyle {
  const fixedProtocol = resolveProviderModelProtocol(config.providerId, modelId ?? config.defaultModel);
  if (fixedProtocol === 'messages') return 'anthropic';
  if (fixedProtocol === 'google') return 'google';
  if (fixedProtocol) return 'openai';
  if (config.style) return config.style;
  switch (config.providerId) {
    case 'anthropic': return 'anthropic';
    case 'google': return 'google';
    default: return 'openai';
  }
}

export function resolveProviderDiscoveryStyle(provider): ProviderStyle {
  return PROVIDER_PRESETS[provider.providerId]?.fixedProtocol
    ? 'openai'
    : resolveProviderStyle(provider);
}

export function resolveOpenAIApi(config, modelId?): OpenAIApiFormat {
  if (config.providerId) {
    const fixedProtocol = resolveProviderModelProtocol(config.providerId, modelId ?? config.defaultModel);
    if (fixedProtocol) return fixedProtocol === 'responses' ? 'responses' : 'chat';
  }
  return config.openaiApi === 'responses' ? 'responses' : 'chat';
}
```

要点：
1. **fixedProtocol 优先于用户保存的 `style`/`openaiApi`**（防止旧配置把请求路由错），见注释 `types.ts:126-129`、`types.ts:490-494`。
2. 模型 ID 的来源：调用方传入的 `modelId`，否则 `config.defaultModel`。Catty 每轮把 `activeModelId` 写入 `defaultModel` 再建模型（`infrastructure/ai/harness/turnDrivers/cattyTurnDriver.ts:212`、`cattyTurnDriver.ts:323-327`）。
3. `openaiApi` 只在 style=`openai` 时有意义；非 openai style 会被忽略（`sdkProviders.test.ts:52-59`）。
4. 模型发现永远按 OpenAI 兼容前缀进行（fixedProtocol 时 discovery style 强制 `openai`）。

### 3.2 Swift 伪代码

```swift
func fixedProtocol(_ pid: AIProviderId, _ modelId: String?) -> FixedModelProtocol? {
    guard let preset = PROVIDER_PRESETS[pid], preset.fixedProtocol else { return nil }
    if let m = modelId, !m.isEmpty, let p = preset.modelProtocols[m] { return p }
    return .chat
}

func resolveStyle(_ c: ProviderConfig, modelId: String? = nil) -> ProviderStyle {
    switch fixedProtocol(c.providerId, modelId ?? c.defaultModel) {
    case .messages?: return .anthropic
    case .google?:   return .google
    case .some:      return .openai
    case nil: break
    }
    if let s = c.style { return s }
    switch c.providerId {
    case .anthropic: return .anthropic
    case .google:    return .google
    default:         return .openai
    }
}

func resolveDiscoveryStyle(_ c: ProviderConfig) -> ProviderStyle {
    (PROVIDER_PRESETS[c.providerId]?.fixedProtocol == true) ? .openai : resolveStyle(c)
}

func resolveOpenAIApi(_ c: ProviderConfig, modelId: String? = nil) -> OpenAIApiFormat {
    if let p = fixedProtocol(c.providerId, modelId ?? c.defaultModel) {
        return p == .responses ? .responses : .chat
    }
    return c.openaiApi == .responses ? .responses : .chat
}
```

### 3.3 最终请求端点（`resolveProviderEndpoint`）

出处：`infrastructure/ai/sdk/providers.ts:714-744`。执行顺序（必须照抄顺序）：

```ts
let baseURL = config.baseURL;
let apiKey = safeApiKey;
const fixedProtocol = resolveProviderModelProtocol(config.providerId, config.defaultModel);
if (fixedProtocol) {
  baseURL = PROVIDER_PRESETS[config.providerId]?.protocolBaseURLs?.[fixedProtocol] ?? baseURL;   // ① 固定协议换前缀（覆盖用户 baseURL）
}
if (config.providerId === 'ollama') {
  baseURL = normalizeOllamaSdkBaseURL(baseURL || 'http://localhost:11434/v1');                   // ② ollama 回退 + 规范化
  if (style === 'openai' && !apiKey) {
    apiKey = 'ollama';                                                                             // ③ 本地 ollama 的一次性 key
  }
} else if (config.providerId === 'openrouter') {
  baseURL = baseURL || 'https://openrouter.ai/api/v1';                                             // ④ openrouter 回退（任意 style 都生效）
}
if (style === 'anthropic' && baseURL) {
  baseURL = normalizeAnthropicSdkBaseURL(baseURL);                                                 // ⑤ Anthropic /v1 规范化
}
return { baseURL, apiKey };
```

- `baseURL` 仍为空时由各 SDK 使用内置默认地址：OpenAI SDK 默认 `https://api.openai.com/v1`、Anthropic SDK 默认 `https://api.anthropic.com/v1`、Google SDK 默认 `https://generativelanguage.googleapis.com/v1beta`——**依据各 SDK 通行默认值，本地无 node_modules，未确认**。Swift 端建议：baseURL 为空时直接用对应 preset 的 `defaultBaseURL`（Anthropic 再经 ⑤ 补 `/v1`）。
- 表单在打开时就把 `baseURL` 初始化为 preset 默认值（`components/settings/tabs/ai/ProviderConfigForm.tsx:92`），所以多数存量配置的 `baseURL` 都是非空的。
- **apiKey 为空时**：非 ollama 的 openai style 会不带认证头（SDK 行为，**未确认**是否发送空 Bearer）；Swift 端建议：`apiKey` 为空则不发认证头。

---

## 4. baseURL 规范化规则

### 4.1 通用：去尾斜杠 + 端点拼接（`buildProviderProbeUrl`）

用于 **模型发现与连接测试**（聊天请求的拼接由 SDK 完成，见 4.5）。出处：`infrastructure/ai/providerConnectionProbe.ts:53-62`。

```ts
export function buildProviderProbeUrl(baseURL: string, endpoint: string): string {
  const base = baseURL.replace(/\/+$/, "");
  let path = endpoint.startsWith("/") ? endpoint : `/${endpoint}`;
  if (/\/v1$/i.test(base) && /^\/v1(\/|$)/i.test(path)) {
    path = path.replace(/^\/v1/i, "") || "/";
  }
  return `${base}${path.startsWith("/") ? path : `/${path}`}`;
}
```

规则：base 去掉所有尾部 `/`；若 base 以 `/v1` 结尾（不区分大小写）且 endpoint 以 `/v1` 开头，则去掉 endpoint 的 `/v1` 前缀避免重复。

| 输入 base | endpoint | 输出 | 出处 |
|---|---|---|---|
| `https://api.deepseek.com/v1/` | `/models` | `https://api.deepseek.com/v1/models` | `providerConnectionProbe.test.ts:21-22` |
| `https://api.anthropic.com` | `/v1/models` | `https://api.anthropic.com/v1/models` | `providerConnectionProbe.test.ts:25-26` |
| `https://gateway.example/v1` | `/v1/models` | `https://gateway.example/v1/models` | `providerConnectionProbe.test.ts:34-35` |
| `https://gateway.example/v1/` | `/v1/models` | `https://gateway.example/v1/models` | `providerConnectionProbe.test.ts:38-39` |
| `https://gateway.example/` | `/v1/models` | `https://gateway.example/v1/models` | `providerConnectionProbe.test.ts:42-43` |
| `https://ark.cn-beijing.volces.com/api/plan/v3` | `/models` | `https://ark.cn-beijing.volces.com/api/plan/v3/models` | `providerConnectionProbe.test.ts:277-287` |
| `https://ark.cn-beijing.volces.com/api/plan` | `/v1/models`（anthropic） | `https://ark.cn-beijing.volces.com/api/plan/v1/models` | `providerConnectionProbe.test.ts:298-308` |

> OpenAI 兼容端点**没有**自动补 `/v1` 的规则：`resolveProviderEndpoint` 对 openai style 不改路径（`sdkProviders.test.ts:187-195`：`https://api.deepseek.com` 保持不变，按 4.5 推断聊天 URL 为 `https://api.deepseek.com/chat/completions`）。用户填什么前缀就用什么前缀。

### 4.2 Anthropic 兼容地址（`normalizeAnthropicSdkBaseURL`）

出处：`infrastructure/ai/anthropicCompatBaseUrl.ts:13-55`。

```ts
export function stripTrailingSlashes(url: string): string {
  return url.trim().replace(/\/+$/, "");
}
export function anthropicBaseIncludesV1(baseURL: string): boolean {
  return /\/v1$/i.test(stripTrailingSlashes(baseURL));
}
export function isBareOriginBaseURL(baseURL: string): boolean {
  const trimmed = stripTrailingSlashes(baseURL);
  if (!trimmed) return false;
  try {
    const parsed = new URL(trimmed);
    return !parsed.pathname || parsed.pathname === "/";
  } catch {
    return !trimmed.includes("/") || /^[a-z][a-z0-9+.-]*:\/\/[^/]+$/i.test(trimmed);
  }
}
export function normalizeAnthropicSdkBaseURL(baseURL: string): string {
  const trimmed = stripTrailingSlashes(baseURL);
  if (!trimmed) return trimmed;
  if (anthropicBaseIncludesV1(trimmed)) return trimmed;
  if (trimmed === "https://ark.cn-beijing.volces.com/api/plan") return `${trimmed}/v1`;
  if (!isBareOriginBaseURL(trimmed)) return trimmed;
  return `${trimmed}/v1`;
}
```

分支（按顺序）：

| # | 条件 | 结果 |
|---|---|---|
| 1 | trim + 去尾 `/` 后为空 | 返回空串 |
| 2 | 以 `/v1` 结尾（`/\/v1$/i`） | 原样（已是 SDK 风格） |
| 3 | 恰好等于 `https://ark.cn-beijing.volces.com/api/plan` | 追加 `/v1`（火山方舟 Agent Plan 特例） |
| 4 | 不是"裸 origin"（有路径） | 原样（自定义代理前缀，聊天请求 `{prefix}/messages`） |
| 5 | 裸 origin（无路径或路径为 `/`） | 追加 `/v1` |

例子（`infrastructure/ai/sdkProviders.test.ts:149-196`、`sdkProviders.test.ts:408-421`）：

| 输入 | 输出（SDK base） | 实际聊天 URL |
|---|---|---|
| `https://gateway.example/` | `https://gateway.example/v1` | `…/v1/messages` |
| `https://gateway.example/v1` | `https://gateway.example/v1` | `https://gateway.example/v1/messages` |
| `https://api.anthropic.com` | `https://api.anthropic.com/v1` | `https://api.anthropic.com/v1/messages` |
| `https://proxy.example/anthropic` | `https://proxy.example/anthropic` | `https://proxy.example/anthropic/messages` |
| `https://ark.cn-beijing.volces.com/api/plan` | `https://ark.cn-beijing.volces.com/api/plan/v1` | `https://ark.cn-beijing.volces.com/api/plan/v1/messages` |

**Swift 注意**：`isBareOriginBaseURL` 中 `new URL()` 解析失败的回退分支（非绝对 URL）也要实现：无 `/` 视为裸；或匹配 `^[a-z][a-z0-9+.-]*:\/\/[^/]+$`（大小写不敏感）。用 `URLComponents(string:)` 判 `path.isEmpty || path == "/"`。

### 4.3 Ollama 兼容地址（`normalizeOllamaSdkBaseURL`）

出处：`infrastructure/ai/ollamaCompatBaseUrl.ts:8-19`。

```ts
export function normalizeOllamaSdkBaseURL(baseURL: string): string {
  const trimmed = baseURL.trim().replace(/\/+$/, '');
  if (/^https?:\/\/ollama\.com$/i.test(trimmed)) {
    return `${trimmed}/v1`;
  }
  const nativeCloud = trimmed.match(/^(https?:\/\/ollama\.com)\/api$/i);
  if (nativeCloud) {
    return `${nativeCloud[1]}/v1`;
  }
  return trimmed || baseURL;
}
```

| # | 条件 | 结果 | 例子（`sdkProviders.test.ts:197-291`） |
|---|---|---|---|
| 0 | 调用前：`baseURL` 为空 | 用 `'http://localhost:11434/v1'`（`providers.ts:729`） | `{providerId:'ollama'}` → `http://localhost:11434/v1`（任意 style） |
| 1 | 匹配 `/^https?:\/\/ollama\.com$/i` | 追加 `/v1` | `https://ollama.com`、`https://ollama.com/` → `https://ollama.com/v1` |
| 2 | 匹配 `/^(https?:\/\/ollama\.com)\/api$/i` | 换成 `$1/v1` | `https://ollama.com/api` → `https://ollama.com/v1` |
| 3 | 其他 | trim + 去尾 `/`；若结果为空返回原值 | `https://ollama.com/v1` 不变；本地地址不变 |

apiKey 规则（`providers.ts:730-732`、`sdkProviders.test.ts:208-246`）：仅当 providerId=`ollama` **且** style=`openai` **且** 无 key（含空串）时用字面量 `'ollama'`；已配置 key（Ollama Cloud）必须保留真实 key（否则 `Authorization: Bearer ollama` 401）；anthropic/google style 不替换。

模型发现/连接测试的 baseURL 同样经过 `normalizeOllamaSdkBaseURL`（`infrastructure/ai/cattyProviderModels.ts:69-73`、`components/settings/tabs/ai/ProviderConfigForm.tsx:143-145`），表单保存时 ollama 存规范化后的地址（`ProviderConfigForm.tsx:405-407`）。

### 4.4 OpenRouter 回退

`baseURL = baseURL || 'https://openrouter.ai/api/v1'`，对所有 style 生效（`providers.ts:733-735`；测试 `sdkProviders.test.ts:77-98`：显式 `https://proxy.example/v1` 不被改写）。

### 4.5 聊天请求 URL 拼接（SDK 行为）

| style / api | URL | 证据 |
|---|---|---|
| openai / chat | `{baseURL}/chat/completions` | `sdkProviders.test.ts:368`（baseURL `https://example.test/v1` → `https://example.test/v1/chat/completions`） |
| openai / responses | `{baseURL}/responses` | **依据 OpenAI 官方文档**（`POST /v1/responses`），本地测试未断言 URL |
| anthropic | `{normalizedBase}/messages` | `sdkProviders.test.ts:419-421` |
| google 流式 | `{baseURL}/models/{model}:streamGenerateContent?alt=sse` | `sdkProviders.test.ts:564-567` |
| google 非流式 | `{baseURL}/models/{model}:generateContent` | `sdkProviders.test.ts:594-597` |

> Google 的 `model` 路径段：SDK 对不以 `models/` 开头的 ID 补 `models/` 前缀（**未确认**，测试只覆盖了裸 ID `gemini-4-argon`）。

---

## 5. 请求头规则与 TLS

### 5.1 自定义请求头的校验（保存与请求前都会校验）

出处：`infrastructure/ai/providerHeaderCredentials.ts:6-22`。

```ts
export function parseProviderHeaderRows(rows: HeaderRow[]): Record<string, string> {
  const entries: [string, string][] = [];
  const names = new Set<string>();
  for (const row of rows) {
    if (!row.name && !row.value) continue;
    const name = row.name.trim();
    if (!/^[!#$%&'*+.^_`|~0-9A-Za-z-]+$/.test(name)
      || /[^\t\x20-\x7e\x80-\xff]/.test(row.value)
      || ['content-length', 'transfer-encoding'].includes(name.toLowerCase())
      || names.has(name.toLowerCase())) {
      throw new Error('Invalid or duplicate HTTP header');
    }
    names.add(name.toLowerCase());
    entries.push([name, row.value]);
  }
  return Object.fromEntries(entries);
}
```

| 规则 | 原文 |
|---|---|
| 名与值都空的行跳过 | `if (!row.name && !row.value) continue;` |
| 名必须是 RFC 7230 token | `/^[!#$%&'*+.^_\`|~0-9A-Za-z-]+$/` |
| 值只允许 HTAB、可见 ASCII、0x80-0xFF | 拒绝 `/[^\t\x20-\x7e\x80-\xff]/` |
| **禁止的头名**（大小写不敏感） | `'content-length'`、`'transfer-encoding'` |
| 名大小写不敏感去重 | `names.has(name.toLowerCase())` |
| 失败文案 | `'Invalid or duplicate HTTP header'` |

> 只有这两个头被禁止。`Authorization`、`x-api-key`、`anthropic-version`、`User-Agent`、`Host` 等都**允许**覆盖（见 5.2）。fixedProtocol 预设（opencode-go）的表单隐藏头编辑器，保存时不改写已存头（`components/settings/tabs/ai/ProviderConfigForm.tsx:422-426`）。

加密：值逐个 `encryptField`，结果必须以 `enc:v1:` 开头且不等于明文，否则抛 `'Secure header storage is unavailable'`（`providerHeaderCredentials.ts:24-34`）；空值不加密。解密失败抛 `'Unable to decrypt custom HTTP headers'`（renderer：`providerHeaderCredentials.ts:36-42`；main：`electron/bridges/aiBridge.cjs:323-327`）。

### 5.2 聊天请求的头合并顺序

```mermaid
flowchart TD
  S1["① SDK 生成认证/协议头<br/>openai: Authorization: Bearer KEY<br/>anthropic: x-api-key: KEY + anthropic-version: 2023-06-01<br/>  (+ Authorization: Bearer KEY 当非官方 host)<br/>google: x-goog-api-key: KEY"] --> S2
  S2["② buildSdkRequestHeaders：customHeaders(密文值) + OpenCode 附加头<br/>作为 SDK headers 传入，同名覆盖 ①"] --> S3
  S3["③ 主进程 injectApiKeyIntoRequest：<br/>替换 __IPC_SECURED__ → 真实 key；<br/>对每个 customHeader：大小写不敏感删除同名头，再写入解密值"] --> S4
  S4["④ withContentLength：有 body 且未设置时加 content-length"]
```

逐条出处：

1. **OpenAI style**：SDK `createOpenAI({ apiKey, baseURL, fetch, headers })`（`infrastructure/ai/sdk/providers.ts:783-789`）→ `Authorization: Bearer <key>`（`modelDiscoveryHeaders.ts:74-76` 同款；SDK 行为）。
2. **Anthropic style**（`infrastructure/ai/sdk/providers.ts:797-815`）：
   - `useCustomBearer = Boolean(apiKey && isCustomAnthropicBaseURL(baseURL))`；`isCustomAnthropicBaseURL` = 可解析且 hostname（小写）`!== "api.anthropic.com"`；空/不可解析 → `false`（`infrastructure/ai/modelDiscoveryHeaders.ts:35-43`）。
   - 官方 host：只发 `x-api-key`，**无** `Authorization`（`sdkProviders.test.ts:394-406`）。
   - 自定义 host：SDK 用 `authToken` 发 `Authorization: Bearer <key>`，同时手动加 `x-api-key: <key>`（除非用户自定义了 `x-api-key`，大小写不敏感检测）（`sdkProviders.test.ts:408-425`）。
   - 用户自定义 `Authorization` 覆盖 Bearer；用户自定义 `X-API-Key` 覆盖 x-api-key（`sdkProviders.test.ts:427-447`）。
   - `anthropic-version: 2023-06-01`（`sdkProviders.test.ts:405`、`sdkProviders.test.ts:424`）。
3. **Google style**：`x-goog-api-key: <key>`（`sdkProviders.test.ts:569`）。主进程也支持把占位符替换进 URL query（`?key=`，`electron/bridges/aiBridge.cjs:317-321`），但当前 SDK 走请求头。
4. **OpenCode 附加头**（`infrastructure/ai/providerRequestHeaders.ts:9-60`）：当 `baseURL` 的 hostname 为 `opencode.ai` 或以 `.opencode.ai` 结尾时：
   - `x-opencode-session: <chatSessionId>`（用户已设同名头则不加；`chatSessionId` 为空不加）。原因：缺失会 HTTP 400 `"Request is missing x-opencode-session and cannot be routed efficiently."`。
   - `User-Agent: Netcatty-AI/1.0`（用户已设则不加）。测试断言 UA `startsWith("Netcatty-AI/1.0")`（`sdkProviders.test.ts:322`），即 SDK 可能追加后缀，**后缀内容未确认**。
   - 注意判定用的是**用户存储的** `config.baseURL`，不是协议替换后的地址（`providers.ts:780`）。
5. **主进程覆盖**（`electron/bridges/aiBridge.cjs:305-335`）：
   ```js
   for (const [name, stored] of Object.entries(resolved.provider.customHeaders || {})) {
     const value = decryptApiKeyValue(stored);
     if (stored.startsWith(ENC_PREFIX) && (!value || value === stored)) {
       throw new Error("Unable to decrypt custom HTTP headers");
     }
     for (const key of Object.keys(patchedHeaders)) {
       if (key.toLowerCase() === name.toLowerCase()) delete patchedHeaders[key];
     }
     Object.defineProperty(patchedHeaders, name, { value, enumerable: true, configurable: true });
   }
   ```
   即：**自定义头永远最后写入、大小写不敏感地覆盖任何 SDK 头（包括 Authorization）**。
6. `content-length`：`electron/bridges/aiBridge.cjs:607-614`（原因：某些代理对 >8KB 的 chunked 请求体断连）。Swift 的 `URLRequest.httpBody` 会自动带 `Content-Length`，无需处理。

**Swift 合并算法建议**：

```swift
var h: [String: String] = [:]           // 用小写 key 存，最后再输出
func set(_ k: String, _ v: String) { h = h.filter { $0.key.lowercased() != k.lowercased() }; h[k] = v }
// ① 协议默认头
switch style {
case .openai:    if let key { set("Authorization", "Bearer \(key)") }
case .anthropic: if let key {
                   if isCustomAnthropicHost(baseURL) { set("Authorization", "Bearer \(key)") }
                   set("x-api-key", key)
                 }
                 set("anthropic-version", "2023-06-01")
case .google:    if let key { set("x-goog-api-key", key) }
}
set("Content-Type", "application/json")
// ② OpenCode
if isOpencode(storedBaseURL) {
    if !customHeaders.keys.contains(where: { $0.lowercased() == "x-opencode-session" }), let sid { set("x-opencode-session", sid) }
    if !customHeaders.keys.contains(where: { $0.lowercased() == "user-agent" }) { set("User-Agent", "Netcatty-AI/1.0") }
}
// ③ 自定义头最后覆盖
for (k, v) in customHeaders { set(k, v) }
```

流式请求额外头（`Accept: text/event-stream` 等）由 SDK 决定，**未确认**；Swift 端建议加 `Accept: text/event-stream`（无副作用）。

### 5.3 模型发现 / 连接测试的头（与聊天不同！）

出处：`infrastructure/ai/modelDiscoveryHeaders.ts:57-92`。

```ts
function buildDefaultModelDiscoveryHeaders(style, apiKey, baseURL?) {
  if (!apiKey) return {};
  switch (style) {
    case "anthropic":
      return {
        "x-api-key": apiKey,
        ...(isCustomAnthropicBaseURL(baseURL) ? { Authorization: `Bearer ${apiKey}` } : {}),
        "anthropic-version": "2023-06-01",
      };
    case "google":
      return { "x-goog-api-key": apiKey };
    case "openai":
    default:
      return { Authorization: `Bearer ${apiKey}` };
  }
}
export function buildModelDiscoveryHeaders(style, apiKey, customHeaders = {}, baseURL?) {
  const headers = buildDefaultModelDiscoveryHeaders(style, apiKey, baseURL);
  const overridden = new Set(Object.keys(customHeaders).map((name) => name.toLowerCase()));
  return Object.fromEntries([
    ...Object.entries(headers).filter(([name]) => !overridden.has(name.toLowerCase())),
    ...Object.entries(customHeaders),
  ]);
}
```

差异：
- **无 key 时一个认证头都不发**（包括 anthropic-version），以便对本地 Ollama 做无认证探测。
- 发现/测试**不加** OpenCode 的 `x-opencode-session` / UA。
- 自定义头在 renderer 解密后直接合并（发现：`cattyProviderModels.ts:139-144`；测试：表单中的明文行 `ProviderConfigForm.tsx:315-324`），调用 `aiFetch` 时**不传 providerId**，因此主进程不会再注入/覆盖（`cattyProviderModels.ts:145-154`、`providerConnectionProbe.ts:200-209`）。

### 5.4 `skipTLSVerify` 的实现

| 路径 | 判定 | 实现 | 出处 |
|---|---|---|---|
| 聊天流（`netcatty:ai:chat:stream`） | 仅看主进程已同步的配置：`config?.skipTLSVerify === true`（按 provider 实例 `id` 查） | `https` 目标时 `reqOpts.rejectUnauthorized = false` | `electron/bridges/aiBridge/providerHandlers.cjs:376`、`electron/bridges/aiBridge.cjs:290-294`、`electron/bridges/aiBridge.cjs:743-748` |
| 非流式 fetch（`netcatty:ai:fetch`，含模型发现/测试/SDK 非流式） | `Boolean(skipTLSVerify \|\| shouldSkipTLSVerify(providerId))`（调用参数或配置任一为真） | 同上 `fetchOpts.rejectUnauthorized = false` | `electron/bridges/aiBridge/providerHandlers.cjs:457`、`providerHandlers.cjs:477-482` |
| 经过 HTTP/SOCKS 代理时 | 代理 agent 构造时**不**传 `rejectUnauthorized`（保护代理这一跳）；目标为 https 时用 `applyInsecureTargetTls` 把 `rejectUnauthorized:false` 强加到隧道内的目标 TLS 握手 | monkey-patch `agent.connect` | `electron/bridges/httpNetworkProxyAgent.cjs:45-79`、`httpNetworkProxyAgent.cjs:110-147` |

语义：**只跳过对 AI 服务端证书的校验，不影响代理本身的 TLS**；对 `http://` 无意义。

**Swift 对应**：

```swift
final class ProviderSessionDelegate: NSObject, URLSessionDataDelegate {
    let skipTLSVerify: Bool
    init(skipTLSVerify: Bool) { self.skipTLSVerify = skipTLSVerify }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            return completionHandler(.performDefaultHandling, nil)
        }
        // 只对目标主机放行；代理认证/代理 TLS 走默认处理
        if skipTLSVerify, challenge.protectionSpace.isProxy() == false {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    // 与 Netcatty 一致：非流式请求默认不跟随重定向（followRedirects 默认 false → MAX_REDIRECTS = 0）
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
```

- 每个 provider 实例（或每个 `skipTLSVerify` 取值）用独立 `URLSession`，避免共享连接池导致信任决策串用。
- **ATS**：本地 Ollama（`http://localhost:11434`）与用户配置的 `http://` provider 需要 `NSAppTransportSecurity` → `NSAllowsLocalNetworking = YES`，任意 http 主机需 `NSAllowsArbitraryLoads`（或按域例外）。
- 代理：Netcatty 用应用级代理设置 + Chromium `session.resolveProxy`（`httpNetworkProxyAgent.cjs:110-147`）；Swift 用 `URLSessionConfiguration.connectionProxyDictionary` 或系统默认即可。

### 5.5 其他主进程网络约束（可选移植）

| 约束 | 值 | 出处 |
|---|---|---|
| 非流式超时 | `timeout: 30000`（ms），超时文案 `"Request timeout"` | `electron/bridges/aiBridge/providerHandlers.cjs:480`、`providerHandlers.cjs:524-527` |
| 非流式重定向 | `followRedirects ? 5 : 0`，重定向目标重新过白名单，否则 `"Redirect target is not allowed"` | `providerHandlers.cjs:453`、`providerHandlers.cjs:489-498` |
| 非流式响应上限 | `10 * 1024 * 1024`，超出 `"Response body exceeded maximum size (10MB)"` | `providerHandlers.cjs:452`、`providerHandlers.cjs:502-508` |
| 流式行缓冲上限 | `MAX_BUFFER_SIZE = 10 * 1024 * 1024`，超出 `"Stream buffer exceeded maximum size (10MB)"` | `electron/bridges/aiBridge.cjs:812`、`aiBridge.cjs:827-829` |
| 错误响应体上限 | `64 * 1024` 字节 | `electron/bridges/aiBridge.cjs:636` |
| 只允许 http/https | `"Only HTTP(S) URLs are allowed"` | `providerHandlers.cjs:361-369` |
| 主机白名单（SSRF 防护） | 内置：`api.hualong.online`、`api.openai.com`、`api.anthropic.com`、`generativelanguage.googleapis.com`、`openrouter.ai`、`api.tavily.com`、`api.exa.ai`、`api.bochaai.com`、`api.deepseek.com`、`open.bigmodel.cn`；另加所有已配置 provider 的 host；`http://` 仅限显式配置为 http 的 host；localhost/127.0.0.1 仅允许端口 `11434, 1234, 3000, 3001, 5000, 5001, 8000, 8080, 8888` + 已配置端口；临时放行 30 秒（`TEMP_ALLOWLIST_TTL = 30_000`）；失败文案 `"URL host is not in the allowed list"` | `providerHandlers.cjs:92-340` |

> 白名单是 Electron 渲染进程不可信模型下的防护。原生 Swift 应用无此威胁模型，可不移植；若保留，注意不要挡住用户配置的自定义 host。

---

## 6. 模型发现（Model Discovery）

有两个调用入口，规则基本一致：

| 入口 | 用途 | 出处 |
|---|---|---|
| `fetchProviderModelCatalog` | 聊天输入框的模型选择器（带 5 分钟缓存） | `infrastructure/ai/cattyProviderModels.ts:109-170`；Hook `components/ai/useProviderModelCatalog.ts:19-81` |
| `ModelSelector.fetchModels` | 设置页"默认模型"下拉（打开时自动拉取） | `components/settings/tabs/ai/ModelSelector.tsx:112-183` |

### 6.1 端点

```ts
export const STYLE_DEFAULT_MODELS_ENDPOINT: Record<ProviderStyle, string | undefined> = {
  openai: "/models",
  anthropic: "/v1/models",
  google: undefined,
};
export function resolveModelsDiscoveryEndpoint(style, presetEndpoint?) {
  return STYLE_DEFAULT_MODELS_ENDPOINT[style] ?? presetEndpoint;
}
```
出处：`infrastructure/ai/modelDiscoveryHeaders.ts:11-28`。

| discovery style | 端点 | 完整 URL（经 §4.1 `buildProviderProbeUrl`） |
|---|---|---|
| openai | `/models` | `{baseURL}/models` |
| anthropic | `/v1/models` | base 以 `/v1` 结尾 → `{base}/models`；否则 `{base}/v1/models` |
| google | `undefined` → 回落 preset `modelsEndpoint`（google 预设没有）→ **不做发现** | — |

- discovery style 用 `resolveProviderDiscoveryStyle`（fixedProtocol → `openai`）（`cattyProviderModels.ts:123`）。设置页用 `style ?? resolveProviderStyle({ providerId })`（`ModelSelector.tsx:114-118`）。
- baseURL：`provider.baseURL || PROVIDER_PRESETS[providerId].defaultBaseURL || ''`，ollama 再经 `normalizeOllamaSdkBaseURL`（`cattyProviderModels.ts:69-73`）。**注意**：发现不使用 `protocolBaseURLs`，也不做 Anthropic `/v1` 规范化（靠 `buildProviderProbeUrl` 的去重）。

### 6.2 请求

- 方法 `GET`，无 body（`cattyProviderModels.ts:145-154`、`ModelSelector.tsx:158`）。
- 头：§5.3 `buildModelDiscoveryHeaders(style, apiKey, decryptedCustomHeaders, baseURL)`。
- `skipTLSVerify` 透传。
- 前置条件：`providerId !== 'ollama'` 时必须有 apiKey，否则直接返回种子列表不请求（`cattyProviderModels.ts:131-134`；设置页 `canFetch = !!effectiveModelsEndpoint && (!needsApiKey || !!apiKey)`，`ModelSelector.tsx:119-121`）。
- 请求前调用 `aiAllowlistAddHost(baseURL)` 临时放行（Swift 无需）。

### 6.3 响应解析

出处：`infrastructure/ai/cattyProviderModels.ts:86-107`（设置页同构：`components/settings/tabs/ai/modelMetadata.ts:5-25`）。

```ts
const rawModels = Array.isArray(record.data) ? record.data
  : Array.isArray(record.models) ? record.models
  : [];
// 每项：必须有非空字符串 id；name = 非空字符串 name ?? id；contextWindow = readDiscoveredModelContextWindow(model)
// 结果按 name.localeCompare 排序
```

- 兼容 `{ "data": [...] }`（OpenAI/Anthropic 风格）与 `{ "models": [...] }`。
- **没有 `id` 的条目被丢弃**——因此 Google ListModels（只有 `name: "models/…"`）即使拿到也解析不出模型；只有连接测试的计数逻辑接受 `name`（§7）。
- `HTTP !ok` → 返回种子 + `error: result.error || 'Failed to fetch models'`；JSON 异常 → `error.message`（`cattyProviderModels.ts:155-169`）。设置页文案：`` `Failed to fetch models (${result.error || "unknown error"})` ``、`"Failed to parse response"`（`ModelSelector.tsx:159-172`）。
- 结果与种子（`defaultModel` + preset `defaultModels`）按 id 合并去重（`infrastructure/ai/composerPicker.ts:160-185`）。

### 6.4 上下文窗口元数据字段（以源码为准）

出处：`infrastructure/ai/discoveredModelMetadata.ts:11-25`。

```ts
const limit = model.limit && typeof model.limit === 'object' ? model.limit : undefined;
return sanitizeContextWindow(
  model.context_length
    ?? model.context_window
    ?? model.contextWindow
    ?? model.context
    ?? model.max_context_tokens
    ?? limit?.context,
);
```

| 优先级 | 字段 | 典型来源 |
|---|---|---|
| 1 | `context_length` | OpenRouter |
| 2 | `context_window` | Vercel 等 |
| 3 | `contextWindow` | 自定义 |
| 4 | `context` | — |
| 5 | `max_context_tokens` | — |
| 6 | `limit.context` | OpenCode Go（`limit: { context, output }`） |

> **不支持** `max_input_tokens`（Anthropic `/v1/models`）与 `inputTokenLimit`（Gemini ListModels）——源码中没有这两个字段名。Swift 端如需支持须自行扩展（属于行为变更）。

`sanitizeContextWindow`（`infrastructure/ai/contextCompaction.ts:86-90`）：`Number(value)`，非有限或 `<= 0` → `undefined`；否则 `Math.max(1, Math.round(num))`。注意 `??` 只跳过 `null/undefined`：若 `context_length` 存在但非法（如 `0`），**不会**再看后面的字段。

测试样例（`components/settings/tabs/ai/modelMetadata.test.ts:10-27`）：

```json
{"data":[
  {"id":"openrouter/model","name":"OpenRouter Model","context_length":131072},
  {"id":"vercel/model","context_window":262144},
  {"id":"custom/model","contextWindow":65536},
  {"id":"opencode-go/deepseek-v4.1-flash","name":"DeepSeek V4.1 Flash","limit":{"context":1000000,"output":384000}}
]}
```
→ 窗口分别为 `131072 / 262144 / 65536 / 1000000`。

### 6.5 上下文窗口的生效顺序与兜底

`resolveContextWindow`（`infrastructure/ai/contextCompaction.ts:72-84`）：

1. `provider.contextWindow`（用户手填）
2. `provider.modelContextWindows[modelId]`（设置页选择模型时由发现结果写入，`components/settings/tabs/ai/modelMetadata.ts:27-35`）
3. `DEFAULT_CONTEXT_WINDOW_TOKENS = 128_000`（`contextCompaction.ts:15`）

### 6.6 缓存

- `CATALOG_TTL_MS = 5 * 60 * 1000`（`cattyProviderModels.ts:35`）；只缓存成功结果。
- 缓存键：`[id, providerId, style ?? '', baseURL ?? '', skipTLSVerify ? '1' : '0', fingerprint(apiKey), fingerprint(JSON.stringify(customHeaders))].join('|')`，fingerprint = `${length}:${FNV-1a 十六进制}`（`cattyProviderModels.ts:37-67`）。

---

## 7. 连接测试（`providerConnectionProbe`）

出处：`infrastructure/ai/providerConnectionProbe.ts:1-221`；UI：`components/settings/tabs/ai/ProviderConfigForm.tsx:290-373`。

### 7.1 输入校验

```ts
if (!input.baseURL.trim()) return { ok: false, reason: "missing_base_url" };
const needsApiKey = input.providerId !== "ollama";
if (needsApiKey && !input.apiKey.trim()) return { ok: false, reason: "missing_api_key" };
```
（`providerConnectionProbe.ts:64-73`）。baseURL 取表单值 `|| preset.defaultBaseURL`，ollama 经规范化（`ProviderConfigForm.tsx:143-145`）。

### 7.2 请求

| 项 | 值 |
|---|---|
| 端点 | `resolveProviderProbeEndpoint(style, preset.modelsEndpoint)`：google → `"/models"`；其余同 §6.1（`providerConnectionProbe.ts:45-51`） |
| style | 表单 style，fixedProtocol 预设强制 `openai`（`ProviderConfigForm.tsx:140-142`） |
| URL | `buildProviderProbeUrl(baseURL.trim(), endpoint)`（§4.1） |
| 方法 | `GET`，无 body |
| 头 | §5.3 `buildModelDiscoveryHeaders(style, apiKey, customHeaders, baseURL)` |
| TLS | `skipTLSVerify` 透传 |
| 超时 | 主进程 aiFetch 默认 30000ms（§5.5） |
| 端点不存在 | `reason: "unavailable"` |

Google 示例：`https://generativelanguage.googleapis.com/v1beta/models` + `x-goog-api-key`。

### 7.3 判定（`classifyProviderProbeResponse`，`providerConnectionProbe.ts:104-155`）

`slowThresholdMs` 默认 `3000`。按顺序：

| # | 条件 | health | error |
|---|---|---|---|
| 1 | `status === 404` | `warn` | `input.error \|\| "Model list not available (HTTP 404)"` |
| 2 | `!ok \|\| status < 200 \|\| status >= 300` | `error` | `input.error \|\| (status ? \`HTTP ${status}\` : "Request failed")` |
| 3 | 响应体不是含 `data[]` 或 `models[]` 的 JSON | `warn` | `"Unexpected response body"` |
| 4 | 模型数为 0 **或** 耗时 `>= slowThresholdMs` | `warn` | —（带 `modelCount`） |
| 5 | 其他 | `ok` | —（带 `modelCount`） |

模型计数：`data` 或 `models` 数组中，`id` 为非空字符串 **或** `name` 为非空字符串 的条目数（`providerConnectionProbe.ts:75-97`）。`status` 缺失时用 `result.ok ? 200 : 0`（`providerConnectionProbe.ts:214`）；网络错误时主进程返回 `status: 0` 与 `error: err.message`。

### 7.4 UI 文案（i18n 键 → 原文）

映射逻辑：`ProviderConfigForm.tsx:297-372`。

| 情况 | 键 | en | zh-CN |
|---|---|---|---|
| 缺 baseURL | `ai.providers.test.missingBaseUrl` | `Enter a Base URL first` | `请先填写 Base URL` |
| 缺 key | `ai.providers.test.missingApiKey` | `Enter an API key first` | `请先填写 API Key` |
| 不可用 | `ai.providers.test.unavailable` | `Connection test is unavailable in this environment` | `当前环境无法进行连接检测` |
| ok | `ai.providers.test.ok` | `Connected ({latency} ms)` | `连接正常（{latency} ms）` |
| warn 且（`modelCount === 0` 或有 `error`） | `ai.providers.test.warn` | `Reached endpoint, but response looks incomplete ({latency} ms)` | `已连通，但响应不完整（{latency} ms）` |
| warn 其他（慢） | `ai.providers.test.warnSlow` | `Connected, but slow ({latency} ms)` | `已连通，但较慢（{latency} ms）` |
| error | `ai.providers.test.error`，`detail = error \|\| (statusCode ? \`HTTP ${statusCode}\` : "error")`；异常时 `detail = err.message` | `Failed ({detail})` | `检测失败（{detail}）` |

文案出处：`application/i18n/locales/en/ai.ts:125-131`、`application/i18n/locales/zh-CN/ai.ts:125-131`（另有 zh-TW、ru、es）。表单任一相关字段（baseURL/apiKey/customHeaders/style/skipTLSVerify/modelsEndpoint）变化即清空测试结果并作废在途请求（`ProviderConfigForm.tsx:164-229`）。

---

## 8. 视觉（图片输入）能力判定

出处：`infrastructure/ai/visionCapability.ts:1-160`、`infrastructure/ai/discoveredModelMetadata.ts:27-93`。

### 8.1 两层判定（`resolveModelVisionSupport`）

1. `supportsVision` 布尔显式给出 → 直接用。
2. `discoveredModel`（`/models` 原始条目）→ `readDiscoveredModelVisionSupport`，返回布尔则用。
3. 否则 → `inferModelVisionSupport(providerId, modelId)` 启发式，返回 `'yes' | 'no' | 'unknown'`。

> Catty 当前调用只传 `providerId` + `modelId`（`infrastructure/ai/harness/turnDrivers/cattyTurnDriver.ts:223-226`），即**实际只走第 3 层**。`unknown` 不阻止发送图片（"never hard-block"）。

### 8.2 发现元数据字段（第 2 层，按顺序，命中即返回）

1. `supports_vision` / `supportsVision` / `vision`（boolean）
2. `input_modalities` ?? `inputModalities`（字符串数组：含 `image`/`vision`/`multimodal` → true，否则 false；空数组/无有效字符串 → 跳过）
3. `architecture.input_modalities` ?? `architecture.inputModalities`（同上）
4. `architecture.modality` 字符串：取 `'->'` 左侧小写；含 `image`/`vision` → true；含 `text` → false
5. `modalities.input`（数组，同 2）
6. `capabilities` 数组含 `vision`/`image` → true；或对象 `capabilities.vision` / `.image` / `.image_input` 为 boolean
7. 否则 `undefined`

### 8.3 启发式（第 3 层）

模型 ID 归一化（`visionCapability.ts:14-25`）：trim + 小写 → 去掉思考后缀 `/\/(off|low|medium|high|xhigh|max)$/i` → 去掉 `:` 之后的 tag → 取最后一个 `/` 之后为 `bare`。

判定顺序（`visionCapability.ts:91-119`）：
1. `bare` 匹配 `/(^|-)vl(\d|\b|-|$)|vision|multimodal/` → `yes`
2. 命中 `KNOWN_TEXT_ONLY_PATTERNS` 任一 → `no`
3. 命中 `KNOWN_VISION_PATTERNS` 任一 → `yes`
4. 否则 `unknown`（providerId 不参与）

`KNOWN_TEXT_ONLY_PATTERNS`（`visionCapability.ts:27-45`，原样）：
```
/^deepseek-(chat|reasoner|coder)\b/
/^deepseek-r1(\b|-|$)/
/^deepseek-v[23](\b|-|\.)/
/^o1-(mini|preview)(\b|-|$)/
/^o3-mini(\b|-|$)/
/^gpt-3\.5\b/
/^gpt-4(-0314|-0613|-32k\b)?$/
/^qwen[0-9.]*-coder(\b|-|$)/
/^qwq(\b|-|$)/
/^codestral(\b|-|$)/
/^devstral(\b|-|$)/
/^llama-?3\.1(\b|-|$)/
/^llama-?3\.3(\b|-|$)/
/^mistral-large(\b|-|$)/
/^claude-(2(\.\d)?|instant)(\b|-|$)/
/^gemini-embedding(\b|-|$)/
/^text-embedding\b/
```

`KNOWN_VISION_PATTERNS`（`visionCapability.ts:47-83`，原样）：
```
/^gpt-4o(\b|-|$)/
/^chatgpt-4o(\b|-|$)/
/^gpt-4\.[15](\b|-|$)/
/^gpt-4-turbo(\b|-|$)/
/^gpt-4-vision(\b|-|$)/
/^gpt-5(\b|-|\.)/
/^o1(\b|-pro|-202\d|$)/
/^o3(\b|-pro|-202\d|$)/
/^o4-mini(\b|-|$)/
/^claude-(3|4|5)(\b|-|\.)/
/^claude-(sonnet|opus|haiku)(\b|-|$)/
/^gemini-/
/^qwen[0-9.]*-vl(\b|-|$)/
/^qwen3\.[567](\b|-|$)/
/^qvq(\b|-|$)/
/^glm-4(\.\d+)?v(\b|-|$)/
/^kimi-k2\.5(\b|-|$)/
/^kimi-vl(\b|-|$)/
/^moonshot-v1-.*vision/
/^doubao-seed(\b|-|$)/
/^doubao-[0-9.]*-?vision(\b|-|$)/
/^deepseek-vl(\d|\b|-|$)/
/^llava(\b|-|$)/
/^bakllava(\b|-|$)/
/^llama-?3\.2-.*vision/
/^llama-?4(\b|-|$)/
/^pixtral(\b|-|$)/
/^internvl(\b|-|$)/
/^minicpm-v(\b|-|$)/
/^gemma-?3(\b|-|$)/
/^grok-(2-vision|3|4)(\b|-|$)/
/^nova-(lite|pro|premier)(\b|-|$)/
/^phi-(3\.5-vision|4-multimodal)(\b|-|$)/
/^mimo-vl(\b|-|$)/
/^step-1v(\b|-|$)/
```

> Swift 注意：JS 正则的 `\b` 与 `NSRegularExpression`（ICU）语义一致（ASCII 单词边界），可直接搬；全部对已小写化的 `bare` 匹配。

### 8.4 供应商"不支持图片"错误识别

`isVisionUnsupportedProviderError`（`visionCapability.ts:139-160`）：从 `Error.message` / 字符串 / `{message}` 取文本，匹配任一（全部 `i`）：
```
/does not support image/i
/image input(?:s)? (?:is |are )?not supported/i
/not a vision model/i
/multimodal.*not supported/i
/image_url.*not supported/i
/unsupported content type.*image/i
/vision.*not supported/i
/cannot process image/i
```

### 8.5 工具结果能否携带图片

`supportsMultimodalToolResult = providerStyle === 'anthropic' || providerStyle === 'google' || (providerStyle === 'openai' && openAIApi === 'responses')`（`infrastructure/ai/harness/turnDrivers/cattyTurnDriver.ts:219-222`）——**Chat Completions 的 `role: tool` 消息不放图片**。用户消息中的图片附件编码见协议附录。

---

## 附：本文"未确认"事项汇总

1. Anthropic 未配置 `maxTokens` 时 `@ai-sdk/anthropic` 自动填入的 `max_tokens` 默认值（§1.4）。
2. `frequencyPenalty` / `presencePenalty` 在各协议上的线字段名与是否被 SDK 丢弃（§1.4）。
3. 各 SDK 在 `baseURL` 为空时的内置默认地址（§3.3）。
4. apiKey 为空时 OpenAI SDK 是否仍发送空 `Authorization`（§3.3）。
5. Google SDK 对模型 ID 自动补 `models/` 前缀的行为（§4.5）。
6. OpenCode 场景下 SDK 是否在 `User-Agent` 后追加后缀及其内容（§5.2）。
7. 流式请求是否带 `Accept: text/event-stream`（§5.2）。

