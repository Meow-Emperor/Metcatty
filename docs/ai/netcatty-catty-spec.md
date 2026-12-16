# Metcatty Catty Agent 重做规格（主文档）

> 日期：2026-12-14　状态：规格定稿前的草案，尚未写代码
> 本文是总纲：讲清楚要做什么、按什么顺序做、每一块的细节去哪个附录查。细节不在这里重抄。

## 目录

1. 目标与范围
2. 现状与问题
3. 总体架构
4. 提供商与配置（→ 附录 A）
5. 线协议与流式解析（→ 附录 B）
6. 会话、System Prompt 与上下文（→ 附录 E）
7. 工具与终端执行（→ 附录 C）
8. 权限、审批与安全（→ 附录 D）
9. 聊天面板与设置页（→ 附录 F）
10. 分阶段落地计划
11. 验证与测试

附 1：诊断问题 → 修复位置对照表
附 2：一致性检查结果
附 3：未确认事项总表

## 1. 目标与范围

### 1.1 目标

Metcatty 现有的 AI 助手（Catty Agent）问题很多：常见网关返回的数据解析失败，DeepSeek 思考模式第二轮必然 400，停止和新对话会把历史写坏，命令在用户看不到的地方执行，回车就能批准命令。详见 `docs/ai/diagnosis.md`。

这次不在原代码上打补丁，而是照着 Netcatty（`/Users/zzz/Desktop/mycode/Netcatty/Netcatty`）内置的 Catty Agent 重新实现。目标是：

1. **能用**：主流提供商（OpenAI 兼容、Anthropic、Gemini、DeepSeek、Ollama 等）都能正常对话，流式输出，推理内容正确回传。
2. **可靠**：停止、新对话、切换会话不会写坏历史，也不会留下挂起的审批卡片。
3. **安全**：命令在用户可见的终端里执行；回车不会批准；高危命令有黑名单；发给模型的工具输出先打码。
4. **与 Netcatty 体验一致**：工具名称、参数、system prompt、审批流程尽量照搬，方便以后对照 Netcatty 更新。

### 1.2 范围

| 在范围内 | 不在范围内 |
|---|---|
| 内置 Catty Agent 的对话循环、流式解析、推理回传 | 外部 Agent：Claude Code、Codex、Copilot CLI、Cursor、Codebuddy、Grok |
| 提供商配置、baseURL 规范化、模型发现、连接测试 | 插件 AI、插件可信 Agent |
| 工具定义与执行（终端、SFTP、Vault、片段、端口转发、本地工具） | 外部 MCP 服务器及其授权 |
| 权限模式、审批、黑名单、打码 | 远程桌面（VNC/RDP）、脚本 DSL、笔记（Metcatty 没有这些功能，见附录 C §5.5） |
| 聊天面板、AI 设置页、会话历史与导出 | 终端选区 AI 浮层 |

### 1.3 约束

- 平台：macOS 15+，SwiftPM 工程，SwiftUI + SwiftTerm + Citadel。
- 本机只有 Command Line Tools，没有 Xcode：视图状态写 `@ViewState`（`typealias ViewState = SwiftUI.State`），不能用 `#Preview`、`@Entry`、Swift Testing 宏；测试用 `swift run core-checks`。
- 网络层用 `URLSession` 手写 HTTP + SSE，**不引入第三方 SDK**。Netcatty 依赖的 Vercel AI SDK 行为，已在附录 B 中按同版本源码整理成线上字段规则。
- 优先不加新依赖。唯一可能的新依赖是 Markdown 方案 C（`swift-markdown`），只作备选（附录 F §6.5）。

### 1.4 文档结构

| 文档 | 内容 | 行数 |
|---|---|---|
| `docs/ai/diagnosis.md` | 现有实现的 24 个问题（D-01 … D-24）及复现脚本 | 304 |
| `docs/ai/spec-appendix-providers.md`（附录 A） | 提供商预设、协议判定、baseURL 规范化、请求头、模型发现、连接测试、视觉能力 | 1018 |
| `docs/ai/spec-appendix-protocols.md`（附录 B） | 四种线协议的请求与 SSE、推理回传、错误与重试、`AIStreamEvent`、Codable 草案 | 2218 |
| `docs/ai/spec-appendix-tools.md`（附录 C） | 77 个工具的完整定义、PTY 执行机制、结果裁剪与外存、Metcatty 映射 | 3929 |
| `docs/ai/spec-appendix-safety.md`（附录 D） | 权限模式、审批状态机、黑名单、主机级权限、打码 | 1248 |
| `docs/ai/spec-appendix-prompt-context.md`（附录 E） | System prompt 原文、会话模型与持久化、标题生成、上下文压缩、停止与取消 | 1234 |
| `docs/ai/spec-appendix-ui.md`（附录 F） | 聊天面板组件、滚动、设置页、文案对照、SwiftUI 实现建议 | 1454 |

附录之间若有冲突，以本文为准（冲突与裁决见附 2）。

## 2. 现状与问题

### 2.1 现有代码

Metcatty 的 AI 部分只有 3 个文件，共 475 行：

| 文件 | 行数 | 职责 |
|---|---|---|
| `Sources/MetcattyCore/AIClient.swift` | 140 | OpenAI Chat Completions 客户端（非流式），两个工具的 schema |
| `Sources/Metcatty/AI/AIAgentModel.swift` | 179 | 对话循环（最多 16 步）、审批 continuation、工具执行 |
| `Sources/Metcatty/AI/AIAgentPanel.swift` | 156 | 面板：消息列表、命令卡片、输入框 |

只有两个工具：`run_command`（在后台另开进程或 SSH exec 通道执行，用户看不到）和 `read_terminal`（借用选区读屏幕）。单一 OpenAI 兼容端点，手填模型，没有会话历史，没有权限模式，没有黑名单。

### 2.2 问题清单

诊断共确认 24 个问题：P0 3 个、P1 10 个、P2 11 个（其中 D-16 经核实不是问题）。

| 级别 | 编号 | 一句话 |
|---|---|---|
| P0 | D-01 | 响应解码过严，15 个样例里 7 个整段失败，错误提示看不出原因 |
| P0 | D-02 | 丢弃 `reasoning_content`，DeepSeek 思考模式 + 工具调用第二轮必然 400 |
| P0 | D-03 | 停止、新对话与审批 continuation 竞态：孤儿 tool 消息、卡片永久挂起、两个循环并发 |
| P1 | D-04 | 非流式 + 120 s 超时，推理模型容易超时，没有进度 |
| P1 | D-05 | baseURL 不规范化（Ollama 不带 `/v1`、粘贴完整地址都 404） |
| P1 | D-06 | 本地 execute 会卡死、不能取消、退出码不准、编码错 |
| P1 | D-07 | SSH execute 没有超时、取消后通道泄漏、误报 exit 0、UTF-8 被切坏 |
| P1 | D-08 | “键入到终端”走广播通道，可能发到所有广播标签页 |
| P1 | D-09 | 回车直接批准命令；没有危险命令拦截 |
| P1 | D-10 | 总是发送 tools，不支持工具的模型直接 400；可能发出非法的 `content:null` |
| P1 | D-11 | 错误不可诊断；停止被显示成 “⚠︎ cancelled” |
| P1 | D-12 | Markdown 只解析行内语法，代码块被压成一行 |
| P1 | D-13 | system prompt 只在首条消息生成，切换终端后上下文和执行目标不一致 |
| P2 | D-14 | `apiKey` 是不可观察的计算属性；钥匙串没有负缓存；无法删除 Key |
| P2 | D-15 | “未配置”判断只拦 openai.com |
| P2 | D-16 | `@ObservationIgnored lazy var ai`——**否认**，不用改 |
| P2 | D-17 | `read_terminal` 破坏用户当前选区 |
| P2 | D-18 | 历史无上限、无上下文压缩 |
| P2 | D-19 | `AIClient.tools` 是非 Sendable 全局状态（Swift 6 下报错） |
| P2 | D-20 | 少量硬编码英文错误文案 |
| P2 | D-21 | 空回复静默结束，`finish_reason` 被忽略 |
| P2 | D-22 | 自动滚动只跟随条目数 |
| P2 | D-23 | 打包后的 .app 访问非本地 HTTP 端点可能被 ATS 拦截 |
| P2 | D-24 | AI 没有任何自动化测试 |

每个问题由哪一章、哪个附录小节修复，见附 1。

### 2.3 为什么重写而不是修补

- D-01、D-02、D-04、D-10 都出在 `AIClient` 的数据模型上：只认一种协议、非流式、字段写死。要支持流式和四种协议，这一层必须重写（第 5 章）。
- D-03 出在 `AIAgentModel` 的循环结构上：审批用裸 continuation、没有轮次编号、`isRunning` 是全局布尔值。补几个 guard 治不了根，要换成按会话的轮次管理（第 6 章、第 8 章）。
- D-06、D-07、D-08 出在执行方式上：另开进程或通道执行。Netcatty 的做法是在用户可见的 PTY 里执行，可以把这三个问题一起去掉（第 7 章）。
- 现有面板只有 156 行，加上会话历史、思考块、工具组、审批卡片、Markdown 块级渲染后结构完全不同（第 9 章）。

能复用的非 AI 模块很多：会话列表、`deliverInput`、`receive`、`terminalContentSnapshot`、SFTP `FileBackend`、`VaultStore`、`PortForwardManager`、钥匙串 `SecretStore`（附录 C §5.1）。

## 3. 总体架构

### 3.1 分层

```mermaid
flowchart TD
  subgraph UI[Metcatty 目标：界面层]
    P[AIAgentPanel 及子视图]
    S[AISettingsTab]
  end
  subgraph State[状态层 @MainActor]
    CS[AIChatStore 会话与草稿]
    AS[AISettingsStore 设置]
  end
  subgraph Agent[Agent 运行层]
    RT[AIAgentRuntime 轮次管理]
    AB[ApprovalBroker 审批]
    TR[ToolRegistry 工具分发]
    CTX[ContextManager 上下文与压缩]
  end
  subgraph Exec[执行层]
    PR[PTYCommandRunner]
    TS[TerminalSession 输出旁路]
    FB[FileBackend / VaultStore / PortForwardManager]
  end
  subgraph Core[MetcattyCore 纯逻辑，可在 core-checks 测试]
    PC[ProviderConfig / baseURL 规范化]
    WP[四种协议编码与 SSE 解析 → AIStreamEvent]
    BL[Blocklist / SecretRedactor / ApprovalRules]
    MB[MarkdownBlockParser]
    HM[AIChatMessage 持久化模型 / 历史修复]
  end
  P --> CS
  S --> AS
  CS --> RT
  RT --> WP
  RT --> AB
  RT --> TR
  RT --> CTX
  TR --> PR
  PR --> TS
  TR --> FB
  AB --> BL
  TR --> BL
  WP --> PC
  P --> MB
  CTX --> HM
```

### 3.2 一轮对话的数据流

```mermaid
sequenceDiagram
  participant U as 用户
  participant RT as AIAgentRuntime
  participant WP as 协议层
  participant AB as ApprovalBroker
  participant EX as 执行层
  U->>RT: send(text, chatSessionId)
  RT->>RT: 分配 generation；刷新 system prompt 环境段；repairHistory；必要时压缩
  loop 每一步（最多 maxIterations）
    RT->>WP: 构造请求（按协议序列化）
    WP-->>RT: AIStreamEvent 流（文本/推理/工具调用/用量/结束）
    RT->>RT: 节流写入消息；保存回放数据
    alt 有工具调用
      RT->>AB: evaluate（权限模式、黑名单、授权规则）
      AB-->>U: 需要时弹审批卡片
      U-->>AB: ⌘↩ 批准 / Esc 拒绝
      AB->>EX: 执行（同一终端串行）
      EX-->>RT: 结果 → 打码 → 裁剪/外存 → tool 消息
    else 没有工具调用
      RT->>RT: 本轮结束，挂用量，必要时生成标题
    end
  end
```

每次 `await` 之后、每次写消息之前，都检查 generation 是否仍是当前值，不是就直接退出（第 6.4 节）。

### 3.3 模块与文件规划

以附录 F §6.1 的视图清单为基础，补上运行层与执行层。新增子目录不用改 `Package.swift`。

| 模块 | 文件（建议） | 来源附录 |
|---|---|---|
| 提供商配置 | `Sources/MetcattyCore/AI/ProviderConfig.swift`、`BaseURLNormalizer.swift`、`ModelDiscovery.swift` | A |
| 协议层 | `Sources/MetcattyCore/AI/Wire/`：`SSELineReader.swift`、`AIStreamEvent.swift`、`ChatCompletionsCodec.swift`、`ResponsesCodec.swift`、`AnthropicCodec.swift`、`GeminiCodec.swift`、`LenientDecoding.swift` | B §8 |
| 会话模型 | `Sources/MetcattyCore/AI/AIChatModels.swift`（Codable 持久化结构）、`ToolMessageIntegrity.swift`、`TokenEstimator.swift` | E §2.6、§4 |
| System prompt | `Sources/MetcattyCore/AI/CattySystemPrompt.swift` | E §1 |
| 安全 | `Sources/MetcattyCore/AI/AISafety.swift`、`Blocklist.swift`、`SecretRedactor.swift`、`CommandArity.swift` | D §6 |
| Markdown | `Sources/MetcattyCore/MarkdownBlocks.swift` | F §6.5 |
| 运行层 | `Sources/Metcatty/AI/Runtime/AIAgentRuntime.swift`、`ApprovalBroker.swift`、`ContextManager.swift` | D §6.3、E §5.4 |
| 工具 | `Sources/Metcatty/AI/Tools/ToolRegistry.swift`、`ToolResultFitter.swift`、`ToolOutputStore.swift`、各类工具实现 | C §5.3 |
| 执行 | `Sources/Metcatty/AI/Exec/PTYCommandRunner.swift`；`TerminalSession` 增加输出旁路与 marker 过滤 | C §5.4 |
| 状态与界面 | `Sources/Metcatty/AI/Model/`、`Panel/`、`Messages/`、`Composer/`、`Markdown/`；设置页 `Sources/Metcatty/App/Settings/AISettingsTab.swift` | F §6.1 |

### 3.4 统一命名（附录之间的命名冲突在这里裁决）

各附录分别给过草案，名字有重叠。实现时按下表：

| 概念 | 采用的名字 | 位置 | 说明 |
|---|---|---|---|
| 持久化的会话 / 消息 / 工具调用 | `AIChatSession`、`AIChatMessage`、`AIToolCall`、`AIToolResult`（Codable struct） | MetcattyCore | 用附录 E §2.6 的定义 |
| 界面上可观察的会话 / 消息 / 工具调用 | `AIChatSessionState`、`AIChatMessageState`、`AIToolCallState`（`@Observable` class） | Metcatty/AI/Model | 附录 F §6.2 的类改名加 `State` 后缀，避免与持久化结构同名 |
| 会话列表与草稿 | `AIChatStore` | 同上 | 附录 F §6.2 |
| 轮次管理 | `AIAgentRuntime` | Metcatty/AI/Runtime | 合并附录 E §5.4 的 `AIChatController` 和附录 D §6.3 对 `AIAgentModel` 的改造；现有 `AIAgentModel` 删除或改名 |
| 轮次编号 | `generation: UUID`，按 `chatSessionId` 存在 `activeTurns` 里 | 同上 | 用附录 E §5.4 的按会话方案，不用附录 D §6.3 的全局 `Int` 计数 |
| 审批结果 | `ApprovalOutcome`（附录 D §6.1） | MetcattyCore | 取代附录 F §6.2 的 `AIApprovalDecision`；continuation 由 `ApprovalBroker` 持有，不放在 `AIToolCallState` 上 |
| 用量 | `AIUsage` | MetcattyCore | 字段用附录 B §8.5 的可选值（`inputTokens`、`cachedInputTokens`、`outputTokens`、`reasoningTokens`），加上附录 E §2.6 的 `estimated`；总数用计算属性。附录 E 的非可选写法和附录 F 的 `AITokenUsage` 都不用 |
| 工具策略 | `ToolPolicy` | MetcattyCore | 字段名用附录 C §5.3（`write`、`sensitiveRead`、`longRunning`、`bypassesObserverBlock`、`bypassesApproval`、`bypassesChatCancel`，与 Netcatty 的 `policy` 一致），再加附录 D §6.1 的 `grantable`；`capabilityId` 放在 `AgentToolSpec` 上，不放在策略里 |
| 权限模式 | `AIPermissionMode`（附录 D §6.1） | MetcattyCore | 附录 C §5.3 草案中的 `PermissionMode` 改用这个名字 |

## 4. 提供商与配置

细节见附录 A。这一章只列要做的决定。

### 4.1 数据模型

- 照搬 Netcatty 的 14 个 `AIProviderId`（`hualong`、`openai`、`anthropic`、`google`、`ollama`、`openrouter`、`opencode-go`、`qwen`、`deepseek`、`kimi`、`zhipu`、`doubao`、`mimo`、`custom`）和 `PROVIDER_PRESETS` 预设表（附录 A §1.1、§2.1）。
- `ProviderConfig` 字段照附录 A §1.3：`id`、`providerId`、`name`、`style`、`openaiApi`、`baseURL`、`defaultModel`、`customHeaders`、`enabled`、`skipTLSVerify`、`contextWindow`、`modelContextWindows`、`advancedParams`。同一 `providerId` 允许多个实例。
- 采样参数 `ProviderAdvancedParams` 按附录 A §1.4 在保存时钳制范围；没有配置的参数不发送。
- “当前提供商”是单选：设置页用“设为当前”单选按钮，不用一排开关表达单选（附录 F §4.2 结论 1）。

### 4.2 密钥存储（修 D-14、D-15）

- API Key 和自定义请求头的**值**都存钥匙串，配置 JSON 里只存引用。请求头值写入钥匙串失败时拒绝保存（与 Netcatty 一致，附录 A §1.3）。
- 视图不直接读钥匙串。`AIChatStore.hasAPIKey[providerId]` 启动时读一次，保存或删除时更新（附录 F §6.2）。
- `SecretStore` 增加负缓存，记住“未找到”和“用户拒绝”，避免反复弹授权窗口（D-14）。
- 设置页提供“删除 Key”按钮（D-14）。
- “需要 Key”的判断与 Netcatty 一致：除 `ollama` 外都需要（附录 A §2）。用这条规则替换现在只拦 openai.com 的判断（D-15）。

### 4.3 协议判定与端点

- 线协议由 `style` 决定，`providerId` 只决定显示身份和少量厂商特例。判定逻辑照附录 A §3.1 的原文，Swift 伪代码见附录 A §3.2。
- 四种协议：OpenAI Chat Completions（默认）、OpenAI Responses（需显式开启）、Anthropic Messages、Google Gemini。`opencode-go` 按模型选协议（附录 A §2.2）。
- 最终请求端点按附录 A §3.3 `resolveProviderEndpoint` 计算。

### 4.4 baseURL 规范化（修 D-05）

按附录 A §4 实现，放在 MetcattyCore 里纯函数化，便于测试：

- 通用：去尾斜杠，拼接端点（§4.1）；
- Anthropic 兼容地址：剥掉多余的 `/v1` 等（§4.2）；
- Ollama 兼容地址：缺 `/v1` 时补上（§4.3）；
- OpenRouter：为空时回退默认地址（§4.4）。

诊断里额外发现的几种输入也要处理：粘贴了完整的 `/chat/completions` 地址、缺 scheme、首尾空格（diagnosis D-05）。设置页实时预览最终端点。

### 4.5 请求头与 TLS

- 自定义请求头的校验和合并顺序照附录 A §5.1–§5.2：**自定义头覆盖 SDK 生成的头**。
- 模型发现和连接测试用的头与聊天请求不同，照附录 A §5.3。
- `skipTLSVerify` 用 `URLSessionDelegate` 的服务器信任回调实现。每个提供商实例用独立的 `URLSession`，避免信任决策串用（附录 A §5.4）。
- ATS（修 D-23）：Info.plist 加 `NSAllowsLocalNetworking = YES`；用户配置了任意 `http://` 主机时需要 `NSAllowsArbitraryLoads` 或按域例外（附录 A §5.4 末尾），并在设置页说明。
- 主进程主机白名单（SSRF 防护）是 Electron 的威胁模型，原生应用不移植；非流式超时、响应体上限等可选约束见附录 A §5.5。

### 4.6 模型发现与连接测试

- 模型发现：端点、请求、响应解析、上下文窗口元数据字段、缓存，照附录 A §6；非流式请求细节见附录 B §8.6。
- 上下文窗口生效顺序：用户手填 > 发现值 > 兜底（附录 A §6.5）。它决定第 6.5 节的压缩阈值。
- 连接测试：输入校验、请求、判定逻辑和文案照附录 A §7。设置页“检测”按钮的交互见附录 F §4.2.4。

### 4.7 视觉能力

是否允许发图片，按附录 A §8 的三层判定：用户设置 → 发现元数据 → 模型名启发式。识别“不支持图片”的报错后提示用户（附录 A §8.4）。附件功能本身是 P1（第 9 章）。

## 5. 线协议与流式解析

细节见附录 B。这一章是最先动手的部分，D-01、D-02 都在这里修。

### 5.1 传输

- `URLSession.bytes(for:)` 逐行读取 SSE，行解析对齐 Netcatty 的 `sseDataLine.cjs`（附录 B §8.1、§8.2）。
- 事件类型从 JSON 的 `type` 字段判定，不依赖 SSE 的 `event:` 行。Netcatty 主进程只转发 `data:` 行，Anthropic 和 Responses 都靠 `type` 分派（附录 A §0）。
- HTTP 200 但响应体不是 SSE（网关返回 JSON 错误或 HTML 页面）要单独识别（附录 B §0.4）。

### 5.2 统一流事件（修 D-04）

四种协议的解析器都只产出附录 B §8.5 定义的 `AIStreamEvent`：`responseStarted`、`textDelta`、`textSegmentEnd`、`reasoningDelta`、`reasoningSegmentEnd`、`chatReasoningContent`、`toolCallStart`、`toolCallArgumentsDelta`、`toolCall`、`usage`、`finish`、`error`。

- 工具执行、审批等本地事件放在另一个 `AgentEvent` 里，不混进 `AIStreamEvent`。
- “已输出”的判定：yield 过文本、推理或工具调用中的任意一个就算已输出。已输出之后出错发 `.error`，不能自动重试；之前出错直接 throw，可按第 5.7 节重试（附录 B §8.5）。
- 每个 case 对应的四种协议事件，见附录 B §8.5 的对照表。

### 5.3 容错解码（修 D-01）

按附录 B §8.8 的原则写 Codable：

- 字段可缺：一律可选，缺了给默认值（工具调用缺 `id` 生成 `call_<uuid>`，缺 `type` 当 `function`，缺 `role` 当 `assistant`）。
- 类型可变：`arguments` 兼容字符串和对象；`content` 兼容字符串、文本块数组和 null；数字兼容字符串。用 `LenientInt`、`LenientString`、`FlexibleText`、`JSONValue` 包一层。
- 未知字段忽略。
- 单帧解码失败：记录并跳过，不终止整个流。
- 错误帧优先：解码前先看是不是 `{"error":...}`，是就给出“提供商返回错误：…”。
- 解码失败时把 codingPath 和响应体前 300 字放进错误详情，不再只显示系统文案（D-11）。
- 编码（请求）反过来要严格：nil 不编码；Chat 的 assistant 带 tool_calls 时 `content` 必须显式写 null；没有 tool_calls 且没有正文时写 `""`（D-10 的 `content:null` 问题）。

### 5.4 推理内容回传（修 D-02）

哪些推理数据必须在后续轮次原样回传，见附录 B §5.1 总表：

| 协议 | 回传内容 | 附录 B |
|---|---|---|
| Chat Completions | assistant 消息上的 `reasoning_content`（DeepSeek 思考模式、Kimi thinking 等） | §5.2 |
| Responses | reasoning item 的 id 与加密内容（`store: false` 无状态模式） | §2.2、§2.6 |
| Anthropic | thinking 块的 `signature`、`redacted_thinking` 的 `data` | §3.5 |
| Gemini | `thoughtSignature`（并行调用时只在第一个 functionCall 上） | §4.5 |

实现上，回放数据用 `ProviderReplay` 挂在消息的对应部件上，随会话一起持久化。更通用的做法是保留 assistant 消息上所有未知字段原样回传（对应 Netcatty 的 `openAIChatAssistantFields`），兼容 `reasoning`、`thinking` 等变体（diagnosis D-02）。

思考深度：芯片优先，其次提供商默认值；`default` 或空值不发送。各协议的可选级别和线上参数映射见附录 B §5.3–§5.5。

### 5.5 多轮消息序列化

中间表示 → 四种协议的规则表见附录 B §8.7，覆盖 system、user 文本与图片、assistant 文本、assistant 推理、工具调用、工具结果、错误工具结果。几条容易错的：

- Chat：推理模型的 system 用 `developer` 角色；推理模型用 `max_completion_tokens`，并删掉 temperature 等采样参数（附录 B §1.2）。
- Responses：system 放进 `input`，不用顶层 `instructions`（附录 B §2.7）。
- Anthropic：`system` 总是文本块数组；`max_tokens` 必填，未配置时取模型上限，未知模型 4096（附录 B §3.6）；Catty 从不发 `is_error`。
- Gemini：工具结果用 `user` 角色的 `functionResponse`；缺 id 时本地生成（附录 B §4.6）。
- 发送前必须先做历史修复（第 6.4 节），保证每个工具调用都有对应结果。

### 5.6 Prompt Cache

- Anthropic 官方端点：显式 `cache_control`，落在消息最后一个内容块上（附录 B §6.1）。
- OpenAI 兼容端点和 Gemini：隐式缓存，只要求 prompt 前缀稳定（附录 B §6.2–§6.3）。这条约束反过来影响 system prompt 的结构：静态在前、动态在后（第 6.1 节）。
- DeepSeek 的 `prompt_cache_hit_tokens` 归一化到 `AIUsage.cachedInputTokens`（附录 B §1.5）。

### 5.7 错误分类与重试（修 D-11）

- 错误分类照附录 B §7.1 `classifyError` 的全部类别：网络、鉴权 401/403、限流 429、上下文过长、请求过大 413、服务器 5xx、解码失败等。每类给本地化提示和建议。
- 自动重试只发生在拿到流之前：默认 2 次，初始 2000 ms、倍数 2，尊重 `retry-after`，只对 408/409/429/≥500 重试（附录 B §0.5、§7.5）。
- 413：强制压缩后重试一次（附录 B §7.3、附录 E §4.11）。
- Anthropic 签名错误：专用重试，去掉无效签名后重发（附录 B §7.2）。
- 取消不是错误：`URLError(.cancelled)` 和 `CancellationError` 一律视为“已取消”，不显示错误条（附录 B §8.3、附录 E §5.4）。

### 5.8 结束原因与降级（修 D-10、D-21）

- 结束原因统一成 `AIFinishReason`（`stop`、`toolCalls`、`length`、`contentFilter`、`error`、`other`）。各协议的取值映射和 UI 提示见附录 B §1.7、§2.9、§3.8、§4.8。`length` 提示“回答被截断”，`contentFilter` 提示“被安全策略拦截”。
- 空回复：显示“模型未返回内容”，不进入历史（D-21）。
- 不支持工具的模型：Netcatty 没有降级。Metcatty 按附录 B §1.10 识别报错后，去掉 `tools` 并把历史里的工具调用折叠成文本，重试一次并提示用户（D-10）。这是本项目自己的设计，需要实测（附 3 B-U1）。

### 5.9 超时

超时常量照附录 B §7.4：首字节超时、流空闲超时（120 s）、单步和整轮上限、工具超时。不再使用“`timeoutInterval: 120` 当总时长上限”的写法（D-04）。

### 5.10 非流式请求

标题生成、上下文压缩摘要、连接测试、模型列表四处不走 SSE，细节见附录 B §8.6。标题生成和压缩摘要复用同一套协议编码，只是不开流。

## 6. 会话、System Prompt 与上下文

细节见附录 E。D-03 的根治方案也在这里（第 6.4 节）。

### 6.1 System Prompt（修 D-13）

- 原文照搬附录 E §1.1（`systemPrompt.ts` 整文件），模板变量来源见附录 E §1.2。插件段恒为空；User Skills 段是可选项，先不做。
- 结构顺序：静态的开场白和 `## Guidelines` 在前，`## Current Scope`、`## Available Sessions`、`## Permission Mode` 等动态段在后，`## Safety Reminder` 收尾（附录 E §1.3）。这是为了 prompt cache 命中（第 5.6 节）。
- **每轮重建，不进历史**（附录 E §1.4）。这样切换终端后模型看到的会话列表总是最新的，修掉 D-13。同一轮内的多步工具循环共用这一轮的 prompt，但工具执行时读取实时会话列表。
- 会话列表的 `sessionId` 用 `TerminalSession.id`（稳定 UUID），不要用数组下标。
- 如果要把当前目录加进 prompt，先把 OSC 7 的 `file://host/path` 转成路径，并且只能放在 `## Current Scope` 之后（附录 E §1.2 末尾）。

### 6.2 会话模型与持久化

- 数据结构用附录 E §2.6 的 Codable 草案（命名见第 3.4 节）。
- 作用域：当前终端标签页（terminal）P0，工作区 P1，全局 P2。`hostIds` 让同一主机换了标签页后仍能看到旧对话（附录 E §2.2）。
- 存储：`~/Library/Application Support/Metcatty/AIChats/<sessionId>.json`，一会话一文件，原子写；另有 `index.json` 供历史抽屉快速加载；actor 串行队列 + 0.5–1 s 防抖（附录 E §2.3）。
- 上限：1000 个会话；每会话默认 200 条，范围 50–2000。裁剪时找安全切点，不能切断“带工具调用的 assistant → tool 结果”（附录 E §2.3）。
- 回放规则：只回放已有结果的工具调用，被中断的调用直接丢弃（附录 E §2.5、§5.3）。

### 6.3 标题自动生成

触发时机、两阶段写入、用哪个模型、请求参数和提示词原文见附录 E §3。用第 5.10 节的非流式请求；停止后仍会在无标题时触发。

### 6.4 轮次管理、停止与历史修复（修 D-03、D-11）

这一节合并附录 E §5.2–§5.4 和附录 D §6.3。规则：

1. **每个聊天会话同时只有一个轮次**。`AIAgentRuntime.activeTurns[chatSessionId]` 存 `{ generation: UUID, task }`；已有活动轮次时拒绝发送（对应 Netcatty 的 `AGENT_TURN_BUSY`）。
2. **每次 `await` 之后、每次写消息之前**调用 `isCurrent(chatSessionId, generation)`：任务已取消或 generation 已变，就直接返回，不写历史、不写 UI。
3. **所有写入按 `(chatSessionId, messageId)` 定位**。会话被删除或替换后，旧循环的写入找不到目标，等于空操作。
4. **运行状态按会话维护**，不用全局 `isRunning`。轮次的 `defer` 只在 `isCurrent` 时清理状态，不能覆盖新轮次（D-03 场景 3）。
5. **停止只有一个入口** `stop(chatSessionId)`，按顺序：
   1. 最后一条消息里 `running` 的工具调用改成 `cancelled`，清掉状态文字；
   2. `ApprovalBroker.cancelAll(in:)`：本会话所有待审批项以 `.cancelled` 恢复，continuation 置 nil，卡片移除；
   3. 取消正在执行的命令：按第 7.5 节发 Ctrl+C，不是终止进程（这里以附录 C 为准，附录 E §5.4 草案中的 `Process.terminate` 只适用于兜底执行路径）；
   4. 取消轮次任务，并 **`await` 它真正结束**；
   5. 只在 generation 未变时清掉 `activeTurns` 项。
6. **改历史之前先停止**：新对话、清空、删除会话、撤销之前，先 `await stop(...)`（D-03 场景 2）。
7. **审批 continuation 只能恢复一次**：用 `withTaskCancellationHandler` 包住，取消时以 `.cancelled` 恢复；恢复统一收口到 `ApprovalBroker.resolve(id:outcome:)`，恢复后立即置 nil；对已不在表里的 id 直接返回（附录 D §6.3）。
8. **发送前修复历史**（`repairToolMessageIntegrity`，附录 E §4.9 ⑤）：给没有结果的工具调用补一条 `isError: true` 的合成结果，删除孤儿 tool 结果。这样即使中途出了意外，下一次请求也不会 400（D-03 场景 1）。
9. **取消不显示错误条**：已输出的文本和思考保留，不追加错误（附录 E §5.3，D-11）。

停止后各部分的处理见附录 E §5.3 的表；被拒绝或取消时回给模型的文本见附录 D §6.3。

### 6.5 上下文管理（修 D-18）

分三档落地（附录 E §4.12）：

| 级别 | 内容 |
|---|---|
| P0 | token 估算 + 阈值计算 + 发送前历史修复 + 工具结果内联上限（默认 24 000 字符，头尾截断） |
| P1 | LLM 摘要压缩（保护最后 10 条、安全切点、压缩提示词原文）、`/compact`、摘要失败退回最近 10 条、413 重试一次、超长用户输入转存 |
| P2 | 过期工具结果裁剪四条规则、步骤级预算守卫、`SessionStateStore` 重注入、两阶段压缩 |

常量、估算公式、阈值、提示词原文见附录 E §4.1–§4.9。上下文窗口取值见第 4.6 节。

### 6.6 快捷消息、斜杠命令与导出

见附录 E §6：快捷消息（P1）、斜杠命令 `/stop`、`/compact`、`/chats`、`/rebind` 等（P1）、Markdown 导出格式（P1）。`/stop` 必须走第 6.4 节的同一个停止入口。

## 7. 工具与终端执行

细节见附录 C。这一章修 D-06、D-07、D-08、D-17、D-19。

### 7.1 工具集与优先级

Netcatty 给 Catty 的工具共 77 个（以生成文件 `cattyToolSpecs.json` 为准，附录 C §1.3）。Metcatty 的分配（附录 C §5.2）：

| 级别 | 数量 | 工具 |
|---|---|---|
| P0 | 4 | `get_environment`、`terminal_execute`、`terminal_read_context`、`tool_output_read` |
| P1 | 25 | 后台作业 `terminal_start` / `terminal_poll` / `terminal_stop`；SFTP 9 个（list、stat、home、read、write、mkdir、delete、rename、chmod）；`snippets_list` / `get` / `run`；端口转发 4 个（规则列表、隧道列表、start、stop）；`session_reconnect` / `session_close`；`workspace_get_info` / `workspace_get_session_info`；`vault_hosts_list` / `host_get` |
| P2 | 25 | Vault 增删改、导入、分组、备注、身份；片段增删改；端口转发规则增删改；`sftp_download` / `upload`；`url_fetch`、`web_search`；附件 2 个；`session_recover` |
| 不做 | 23 | 远程桌面 2、脚本 12、连接后脚本 2、笔记 6、代理配置列表 1（附录 C §5.5） |

工具名、description 原文、输入 schema 一律照附录 C §2 的完整定义，不要改写。这样 Netcatty 更新时可以直接比对。

### 7.2 工具注册（修 D-19）

- 按附录 C §5.3 的 `AgentToolSpec` + `ToolPolicy` 注册。schema 用 Codable 结构体或预序列化的 `Data`，不再用 `static let tools: [[String: Any]]`（Swift 6 报错，D-19）。
- 入参类型只有 string 和 number；数组、对象类参数一律以 JSON 字符串传入，由工具自己解析（附录 C §1.1、§2.0）。
- 条件注册：`web_search` 要求搜索已配置；没有对应会话的工具不注册（附录 C §1.1）。

### 7.3 终端执行（修 D-06、D-07、D-08）

**主路径：在用户可见的 PTY 里执行**，与 Netcatty 一致（附录 C §3、§5.4）。本地和 SSH 走同一套代码。

- 输入一律用 `deliverInput(_:)`，不用 `send(_:)`。`send` 开广播时会扇出到所有广播标签页（D-08）。“键入到终端”、片段运行也一样（现有 `AppModel.sendSnippet` 有同样的问题）。
- 在 `TerminalSession.receive(_:)` 里、字符集解码之后加输出旁路（`outputTaps`）。这样拿到的总是 UTF-8，GBK 等编码由现有 `IconvStream` 处理。
- 在 `view.feed` 之前、会话日志之前过滤含当前 marker 的行，屏幕和日志里都不出现 marker。
- 执行步骤：占锁 → 状态检查（未连接、备用屏幕被占用）→ 等提示符就绪（最多 30 s）→ 清掉用户半截输入 → 发送包装后的命令 → 等 `_S` 开始标记 → 收集输出（上限 1 MiB 字符，丢头保尾）→ 找 `_E:<rc>` 得退出码 → 清洗（去 ANSI、去回显、去提示符）→ 释放。每一步的依据见附录 C §5.4 的表。
- 提示符认不出时命令不发，返回“可恢复、不算失败”的结果（`SHELL_READINESS_UNKNOWN`，附录 C §3.3）。

**兜底路径：不可见执行**，只在 PTY 不可用时使用，卡片上写明“后台执行，不在终端显示”：

- SSH：自己持有 channel，超时、取消、截断时 `channel.close()`；stdout、stderr 分别累积后统一解码；没收到 exit-status 时退出码为 nil，不是 0（D-07）。
- 本地：`posix_spawn` 建新进程组，超时或取消时 `killpg`；异步读并设上限；返回 `{exitCode, signal, timedOut}`；cwd 无效回退到 `$HOME`；用 `-c` 而不是 `-lc`（D-06）。

### 7.4 并发与串行

模型一步里可能返回多个工具调用。规则（附录 C §3.6）：**同一终端严格按模型输出的顺序串行执行，不同终端之间可以并行**。每个 `TerminalSession` 一把执行锁。

### 7.5 超时与取消

- 无输出超时默认 60 s，到期发 Ctrl+C，返回 `Command timed out after <N>s without output`（附录 C §3.7）。
- 取消：`withTaskCancellationHandler` 包住整个执行；取消时发 `\x03`，150 ms 后补一次，之后每 5 s 一次，30 s 后强制结束并注明“进程可能仍在运行”。还在等提示符时取消，直接结束，不写任何字节（附录 C §5.4）。
- `bypassesChatCancel` 的工具（如 `terminal_stop`）在停止后仍可执行（附录 C §3.9）。
- 已知风险：Netcatty 里“停止之后才从队列放行的命令”可能仍会写入终端（附 3 C-U-11）。Metcatty 在放行前再检查一次 `isCurrent`，避免这个问题。

### 7.6 工具结果处理

每个工具结果进入历史之前依次经过（附录 C §4）：

1. **打码**：`SecretRedactor`，移植 Netcatty 的 8 条规则，补上 `mysql -p<密码>`、`sshpass -p`（附录 D §5.1、§6.7）。只对发给模型的内容打码，卡片里给用户看的不打码。
2. **压缩**：终端输出跑 `compressVerboseText`（附录 C §2.0）。
3. **裁剪**：单个字符串字段超过上限（默认 24 000，范围 2 000–200 000）时头尾截断，原文存进 `ToolOutputStore`（内存，30 分钟过期），结果里附 handle，模型用 `tool_output_read` 读回。`tool_output_read` 自身的结果不裁剪。
4. **去重**：同一轮内参数相同的读类调用返回 `[cached] same as turn N`（附录 C §4.2）。
5. **错误格式**：统一 `{"error": "..."}`，文案见附录 C §4.4。

第 6.5 节的步骤级压缩会再给工具结果留出余量，不会把已经裁剪过的结果再截一次（附录 C §4.1 第 3 道）。

### 7.7 读终端（修 D-17）

`terminal_read_context` 用 `terminalContentSnapshot(region:)` 直接读缓冲，不再借用选区，支持 `viewport` / `tail` / `head` / `lines`（附录 C §5.2.2）。高频调用的性能需要实测（附 3 C-U-14）。

## 8. 权限、审批与安全

细节见附录 D。这一章修 D-09，并给出与 Netcatty 不同的地方及理由。

### 8.1 权限模式

- 三种模式 `observer`（只读）/ `confirm`（写操作前确认）/ `auto`（自由执行），默认 `confirm`；存储值缺失或非法时也回落到 `confirm`（附录 D §1.1）。
- 判定照 `buildCattyToolApproval`（附录 D §1.2）：不是写操作 → 直接执行；observer 下写操作被拒（`terminal_stop`、`session_close` 例外）；confirm 下写操作要审批；auto 下全部免审批。每个工具的行为见附录 D §1.3 的矩阵。
- system prompt 的 `## Permission Mode` 段用附录 D §1.4 的三段原文。
- 聊天框里的权限芯片改的是**全局值**，不是只改当前会话（与 Netcatty 一致）。

**落地节奏**：阶段 1–3 只有 `confirm` 的行为（每个写操作都审批），模式切换和芯片在阶段 5 加（P1）。附录 F §4.4 把设置页的权限模式标成 P0，这里以本文为准，降为 P1（见附 2）。

### 8.2 判定流程

按附录 D §6.2，与 Netcatty 最大的不同是**黑名单在审批之前预检**：

```text
evaluate(call):
  mode = stricter(全局模式, 主机模式 ?? 全局模式)
  不是写操作                         -> 执行
  observer 且工具不能绕过 observer   -> 拒绝
  命令类工具：
    命中 hardDeny                    -> 拒绝，只显示“已拦截”说明卡
    命中 confirm 规则                -> 必须审批；卡片红色提示；不显示“始终允许”
  有匹配的授权规则（且未命中 confirm）-> 执行
  auto 且未命中 confirm               -> 执行
  其他                               -> 审批
  审批通过后、执行前：再查一次黑名单
```

“键入到终端”也走同一套检查。

### 8.3 审批卡片（修 D-09）

附录 D §6.4 和附录 F §6.4 的结论一致：

| 按键 | 条件 | 行为 |
|---|---|---|
| Return | 任何时候 | **不批准**。焦点在输入框时照常发送消息 |
| ⌘↩ | 焦点在该卡片内 | 批准一次 |
| Esc | 焦点在该卡片内 | 拒绝 |
| Tab / Shift-Tab | — | 在按钮间移动，Space 激活 |

- 删除 `.keyboardShortcut(.defaultAction)`。
- 卡片出现时不抢焦点，只滚动到可见并高亮。这一点**故意不照搬** Netcatty：Netcatty 自动聚焦“批准”按钮，按 Enter 就批准。
- 多张待审批卡片时，只有最早的一张响应 ⌘↩，其余显示“排队中”。
- 命中 `confirm` 规则的卡片，⌘↩ 也不生效，必须鼠标点击，并用红色写出规则说明。
- 卡片醒目显示目标主机和会话。命令在进入待审批时冻结，之后不能被改（附录 F §2.6）。
- **“键入到终端”保留为 Metcatty 独有选项，改为只键入、不回车**：用 `deliverInput` 写入命令文本，由用户检查后自己按回车。这样它真正成为“我想先改一改再执行”的出口，而不是另一条不捕获输出的执行路径。这是本文的新决定，附录 D、F 都没有写。
- 审批超时：空闲 5 分钟、硬上限 15 分钟（附录 D §6.8，P1）。
- 拒绝、超时、取消、observer、hardDeny 各自回给模型的文本见附录 D §6.3 的表。

### 8.4 命令黑名单

Netcatty 有 21 条正则，但实测有漏拦（不带 sudo 的 `curl | bash`、`find -delete`）和误拦（`echo shutdown`），而且检查在批准之后（附录 D §3.6、§3.7）。Metcatty 改成两层（附录 D §6.5）：

| 层 | 规则 | 行为 | 优先级 |
|---|---|---|---|
| hardDeny | B1–B7：fork 炸弹、`mkfs`、`dd` 写块设备、重定向写块设备、删根目录或家目录、递归改根目录权限、`diskutil` 抹盘 | 任何模式、任何授权都直接拒绝；内置，不可删改 | P0 |
| confirm | C1–C10：`rm -rf`、关机重启、下载后执行、base64 解码后执行、`eval` 与命令替换、`sudo`、`find -delete`、覆盖 `/etc`、杀 init、`chmod 777` | 必须审批，auto 模式也审批，不能“始终允许”；内置规则可单条关闭 | P1 |

- 匹配用 `NSRegularExpression`（不区分大小写），同时检查整条命令和拆分后的每个片段；在后台队列匹配，命令超过 64 KB 直接按 confirm 处理。
- 用户只能新增规则；保存前丢弃空白条目，拒绝能匹配空串的正则。
- 串口会话跳过 shell 黑名单（至少跳过关机规则，Cisco 的 `shutdown` 是关接口）。
- 这些正则只在 Node 上跑过 36 条正反例，`NSRegularExpression` 下需要用同一批用例在 core-checks 里验证（附 3 D#10）。

### 8.5 “始终允许”

- 按 bashArity 计算命令前缀生成授权规则（附录 D §2.5）。
- 附录 D §6.4 补了 Netcatty 的几个缺口，Metcatty 照补：高危前缀（`rm`、`dd`、`chmod`、`kill`、`systemctl` 非只读子命令等）不显示“始终”；先剥掉 `sudo`、`env`、`nohup` 等包装再算前缀；含命令替换的命令不显示“始终”，已有规则也不能放行。
- 授权作用域给两个选项：“此主机始终允许”和“所有主机始终允许”，匹配时真正传入当前 `hostId`（Netcatty 的主机级规则对 Catty 不生效，附录 D §2.4）。
- 设置页“许可记忆表”可以查看和删除（附录 F §4.6，P1）。

### 8.6 主机级权限

Netcatty 的 `HostAIPermission` 是死代码：有类型和存储，没有界面，也没有代码读它（附录 D §4）。Metcatty 另做 `Host.aiMode: AIPermissionMode?`，只能**收紧**、不能放宽：`effective = stricter(global, host.aiMode ?? global)`。导入 Netcatty 数据时忽略原字段（附录 D §6.6，P2）。

### 8.7 打码与隐私

- P0：`SecretRedactor`（第 7.6 节），作用于工具结果、读终端快照、历史回放、以后的压缩摘要。用户自己输入的消息不打码（与 Netcatty 一致）。
- `AIClient` 不打印请求体；调试日志只记长度和角色。
- 可逆假名隐私模式（会话内把密钥换成占位符、回来再换回）工程量大，放 P2（附录 D §5.2）。
- Vault 类工具在源头就去掉密码、私钥等字段，用字段白名单（附录 D §5.3）。

### 8.8 持久化

照附录 D §6.8：全局权限模式、黑名单用户规则、关闭的内置规则 id、授权规则存 UserDefaults；主机覆盖随 `vault.json`；API Key 仍在钥匙串。

## 9. 聊天面板与设置页

细节见附录 F。这一章修 D-12、D-20、D-21、D-22。

### 9.1 布局与入口

- 位置：保持现有 `.inspector` 挂在主窗口右侧，宽度 `min 280 / ideal 420 / max 1200`（附录 F §1.3）。
- 结构：顶栏 → 历史抽屉 或（消息列表 + 最近会话）→ 提示条 → 输入框。历史抽屉替换消息区，不是浮层（附录 F §1.1）。
- 快捷键沿用现有的 `⌥⌘I`（`Sources/Metcatty/App/MetcattyApp.swift:134`）。附录 F §1.4 建议的 `⌥⌘A` 作废（附 2）。
- 每个作用域有独立的草稿、当前会话和面板视图（附录 F §1.2）。

### 9.2 组件与优先级

组件清单见附录 F §2.0。P0 组件：顶栏（标题、历史、新对话、关闭）、历史抽屉（列表、删除）、消息列表与气泡、工具调用组、工具卡片与审批卡片、回到底部按钮、输入框、模型选择器。思考块、权限与思考芯片、斜杠命令、导出、撤销上一轮、用量行、上下文用量环是 P1。各组件在空、流式、等待审批、出错、已停止五种状态下的表现见附录 F §2.19。

### 9.3 状态模型

用附录 F §6.2 的草案，按第 3.4 节改名：`AIChatStore`、`AIChatSessionState`、`AIChatMessageState`、`AIToolCallState`。原则：

- 粒度按“谁会变”切：会话、消息、工具调用各是一个 `@Observable` 对象，流式时只有最后一条助手消息在变。
- 视图不读钥匙串，也不读背后是外部存储的计算属性（D-14）。
- 运行逻辑（`AIAgentRuntime`）和界面状态（`AIChatStore`）分开，运行层只往会话里写事件。
- 草稿文字单独一个对象，按键不会让消息列表重算。

### 9.4 流式文本节流

附录 E §5.1 建议约 33 ms，附录 F §6.3 建议 60 ms。以附录 F 为准：

- delta 先进非观察的缓冲区，每 60 ms 合并一次写入消息；
- 第一个字立即显示；
- 结束、出错、停止、开始调用工具时立即刷新；
- 验收：一段 5 000 token 的回答，主线程写入次数应在“时长 ÷ 60 ms”量级。

### 9.5 自动滚动（修 D-22）

规则 R1–R8 见附录 F §3.1，Swift 做法见附录 F §3.4：底部锚点 + `onScrollGeometryChange` 判断是否在底部（距底 ≤ 24 pt），跟随的是**内容高度**（最后一条消息长度、消息数、运行状态、待审批数），不是条目数。用户上滚就停止跟随并显示 ↓ 按钮。长会话只渲染最后 50 条，顶部“加载更早”每次再加 50 条。

### 9.6 Markdown（修 D-12）

方案 A（附录 F §6.5），不加新依赖：用 Foundation 的 `.full` 语法解析，按 `presentationIntent` 拆成块，标题、段落、列表、引用、代码块、表格各用单独的视图画；代码块用等宽字体加背景，带“复制”按钮。块解析放在 MetcattyCore（`MarkdownBlockParser`），可在 core-checks 测试。流式时只重新解析最后一个没写完的块。

两个待验证点：选区不能跨块是否可接受；`.full` 对 GFM 表格、任务列表的支持程度（附 3 F-U8、F-U9）。不够用时再评估方案 B（`NSTextView`）或方案 C（`swift-markdown`，新依赖）。

### 9.7 输入框

换成 `NSTextView` 包装（附录 F §6.6）：⏎ 发送，⇧⏎ / ⌥⏎ 换行；输入法组字期间（`hasMarkedText`）回车不发送；关掉智能引号等自动替换，免得命令被改坏。流式期间发送键变成停止键。

### 9.8 提示与错误显示（修 D-11、D-21）

- 错误框显示分类后的本地化提示（第 5.7 节），可展开看详情（状态码、codingPath、响应体前 300 字）。
- 结束原因 `length`、`contentFilter` 显示提示条；空回复显示“模型未返回内容”（第 5.8 节）。
- 达到步数上限时显示提示和“继续”按钮（附录 F §2.0 第 21 项，P1）。
- 取消不显示错误。

### 9.9 设置页

结构见附录 F §4 和 §6.7，从现有 `SettingsViews.swift` 拆出 `AISettingsTab`：

| 子页 | 内容 | 优先级 |
|---|---|---|
| 提供商 | 列表与卡片、“设为当前”、添加、编辑表单、检测、刷新模型、删除 Key | P0 |
| 安全 | 权限模式、审批超时、步数上限、工具输出上限、命令黑名单（confirm 层与用户规则）、许可记忆表 | P1 |
| 工具访问 | 聊天历史上限与存储、快捷消息 | P1 |
| 工具访问 | AI 隐私、聊天快捷入口 | P2 |
| 网络搜索 | 搜索提供商配置 | P2（随 `web_search` 工具；附录 F §4.0 标的是 P1，见附 2） |

外部 Agent、工具访问模式、外部 MCP、用户 Skills 分区不做（附录 F §4.11）。存储建议汇总见附录 F §4.12。

### 9.10 文案与本地化（修 D-20）

- en / zh-CN 文案从 Netcatty locales 原文复制，见附录 F §5；Netcatty 里写死的英文、需要 Metcatty 新增翻译的见附录 F §5.9。
- 写入 `Resources/Localization/en.lproj/Localizable.strings` 和 `Resources/Localization/zh-Hans.lproj/Localizable.strings`。
- 诊断里的硬编码英文（`"Not supported"`、`"Session is not connected"`、`"⚠︎ cancelled"`）统一改成本地化错误。

### 9.11 可访问性

附录 F §6.8。P0：图标按钮都有 `.help` 和 `.accessibilityLabel`；消息行带“你：”/“Catty Agent：”前缀；审批卡片出现时播报，提供“批准一次”“拒绝”两个无障碍操作，状态用文字徽标而不只靠颜色；焦点顺序为输入框 → 发送 → 底栏芯片 → 消息列表。P1：回合结束时播报一次；减少动态效果；上下文用量环提供文字值。

## 10. 分阶段落地计划

原则：先让现有的最小 Agent 不再出错（阶段 1），再换底座（阶段 2–3），再换界面（阶段 4），最后补能力（阶段 5–6）。每个阶段结束时 `swift build`（debug 和 release）、`swift run core-checks`、`scripts/bundle.sh` 都要通过，并能独立交付。

```mermaid
flowchart LR
  S0[阶段 0 测试基建] --> S1[阶段 1 修 P0]
  S1 --> S2[阶段 2 协议层与提供商]
  S2 --> S3[阶段 3 执行层与 P0 工具]
  S2 --> S4[阶段 4 新聊天面板]
  S3 --> S4
  S4 --> S5[阶段 5 P1 能力]
  S5 --> S6[阶段 6 P2 能力]
```

### 阶段 0：测试基建（修 D-24 的前一半）

- 在 `Tests/CoreChecks/` 加 AI 分组。按 diagnosis.md 第 2、4 节的描述，重建 15 个解码样例（B1–B4、C1–C2、D1–D3、E1–E2 等）、baseURL 样例、`stop_race` 三个场景。原复现脚本 `/tmp/metcatty-ai-diag/` 已被系统清理，只能按报告重建。
- 用 python3 标准库 `http.server` 写一个假端点脚本，放在 `scripts/ai-fake-endpoint.py`（不安装任何包），能按场景返回：正常、缺字段、HTTP 200 + error、DeepSeek 规则（缺 `reasoning_content` 时 400）、不支持 tools、流式 SSE。
- 退出条件：新增检查能跑，并且在现有代码上**按预期失败**（先证明能抓到问题）。

### 阶段 1：修 P0（D-01、D-02、D-03），顺手修两处一行改动

范围尽量小：仍是 Chat Completions、仍是现有两个工具和现有面板。不动的东西以后会被阶段 2–4 替换，这一阶段的目标是让用户手里的版本先不出错。

| 项 | 做法 | 依据 |
|---|---|---|
| D-01 | `AIClient` 的响应模型改成容错解码：手写 `init(from:)`，补默认值，兼容字符串/对象/数组；先认错误帧；错误详情带 codingPath 和响应体前 300 字 | 第 5.3 节；附录 B §8.8.1–§8.8.3 |
| D-02 | assistant 消息加 `reasoningContent`，按原字段名解码并回传；保留其余未知字段原样回传 | 第 5.4 节；附录 B §5.2 |
| D-03 | 引入 `ApprovalBroker`（统一 resolve、恢复后置 nil、`withTaskCancellationHandler`）；按会话的 generation；`stop()` 等旧循环结束；`reset()` 先 stop；发送前 `repairToolMessageIntegrity`；`isRunning` 只由当前 generation 维护 | 第 6.4 节；附录 D §6.3；附录 E §5.4 |
| D-10（编码一半） | 无 tool_calls 的 assistant 不写 `content:null`；空回复不进历史 | 第 5.3 节 |
| D-11（取消一半） | `URLError(.cancelled)` 视为取消，不显示 “⚠︎ cancelled” | 第 5.7 节 |
| D-08 | “键入到终端”改用 `deliverInput` | 第 7.3 节 |
| D-09（键盘一半） | 删 `.defaultAction`；⌘↩ / Esc 只在卡片获焦时生效 | 第 8.3 节 |

退出条件：

- 15 个解码样例全部通过；
- 假端点 DeepSeek 场景两轮工具调用成功；
- `stop_race` 三个场景：没有孤儿 tool 消息、没有挂起卡片、停止后立即发送不报 400、运行状态正确；
- 手动：开广播时“键入到终端”只到当前标签页；焦点不在卡片时按回车不会批准。

### 阶段 2：协议层与提供商（D-04、D-05、D-10、D-11、D-14、D-15、D-19、D-23）

- MetcattyCore 新建 `AI/Wire/`：SSE 行读取、`AIStreamEvent`、Chat Completions 编解码（流式 + 非流式回退）。随后加 Anthropic、Gemini、Responses。
- 错误分类与重试、超时常量、结束原因映射、不支持工具时的降级。
- `ProviderConfig` + 预设表 + 协议判定 + baseURL 规范化 + 请求头合并 + `skipTLSVerify`。
- 模型发现、连接测试（先做 Core 层函数，界面在阶段 4）。
- 钥匙串负缓存、`hasAPIKey`、删除 Key；“需要 Key”的判断换成预设规则。
- Info.plist ATS 配置。
- 退出条件：四种协议各有 core-checks 用例（附录 B 中每种协议的“推理 → 文本 → 两个并行工具调用 → 结束 + usage”完整 SSE 序列作为输入，断言产出的事件序列）；baseURL 样例全部通过；现有面板接上流式后能边生成边显示。

### 阶段 3：执行层与 P0 工具（D-06、D-07、D-13、D-17，安全 P0）

- `TerminalSession`：输出旁路、marker 行过滤（在日志和屏幕之前）。
- `PTYCommandRunner`：就绪检测、命令包装、marker、退出码、清洗、超时、取消、执行锁。
- 兜底执行路径按 D-06 / D-07 修好。
- `ToolRegistry` + `AgentToolSpec`；P0 工具 `get_environment`、`terminal_execute`、`terminal_read_context`、`tool_output_read` 替换现有的 `run_command`、`read_terminal`。
- `SecretRedactor`、`ToolResultFitter`、`ToolOutputStore`。
- 黑名单 hardDeny 层（B1–B7），审批前预检 + 执行前复检。
- system prompt 换成附录 E 原文，每轮重建。
- 退出条件：本地终端和 SSH 会话（见第 11.3 节）都能执行、拿到正确退出码；GBK 会话输出正确；取消在 1 s 内生效；后台子进程（`sleep 60 &`）不会卡住；黑名单和打码的 core-checks 用例通过（含附录 D 的 36 条正反例）。

### 阶段 4：新聊天面板（D-12、D-20、D-21、D-22）

- 按第 3.4 节命名建状态层；按附录 F §6.1 拆视图。
- 块级 Markdown、流式节流、自动滚动、`NSTextView` 输入框、审批卡片（键盘与焦点按第 8.3 节）、工具调用组。
- 会话持久化、历史抽屉、标题生成。
- 设置页“提供商”子页（P0 部分）。
- 文案与本地化；错误、结束原因、空回复的提示。
- 退出条件：附录 F §2.19 的五种状态逐项手动核对；5 000 token 回答的主线程写入次数符合第 9.4 节；切换会话、删除会话时不出现 D-03 的任何现象。

### 阶段 5：P1 能力

- 权限模式（observer / confirm / auto）与芯片；黑名单 confirm 层与设置页；“始终允许”与许可记忆表；审批超时。
- 上下文压缩 P1 部分、`/compact`、413 重试。
- P1 工具 25 个（第 7.1 节），每加一个写工具都接入审批与 observer 规则。
- 思考块与思考深度芯片、斜杠命令、导出、快捷消息、撤销上一轮、用量行、上下文用量环、迭代上限“继续”。
- 工作区作用域。

### 阶段 6：P2 能力

P2 工具 25 个；主机级 `aiMode`；可逆假名隐私模式；网络搜索与 `url_fetch`；附件；上下文管理 P2；全局作用域；跳转导航、代码高亮等界面细节。

## 11. 验证与测试

### 11.1 自动化（`swift run core-checks`）

只用已有工具：Swift CLT 和 python3 标准库，不安装任何包。

| 分组 | 内容 | 来源 |
|---|---|---|
| 解码 | 15 个响应样例；四种协议的完整 SSE 序列 → `AIStreamEvent` 序列；单帧坏数据跳过；HTTP 200 + error | diagnosis D-01；附录 B §1–§4、§8.8 |
| 编码 | 多轮序列化规则表逐行断言；`reasoning_content` 回传；`content:null` 规则；Anthropic `max_tokens` 默认值 | 附录 B §5、§8.7 |
| 提供商 | baseURL 规范化样例；协议判定；请求头合并顺序 | 附录 A §3–§5 |
| 历史 | `repairToolMessageIntegrity`；安全切点；token 估算 | 附录 E §2.3、§4 |
| 安全 | 黑名单 36 条正反例（ICU 下重跑）；bashArity 前缀；“始终允许”的限制；打码规则（含 mysql、sshpass） | 附录 D §2.5、§6.4–§6.7 |
| 工具 | marker 解析与退出码；输出清洗；头尾截断；去重指纹 | 附录 C §3.4–§3.5、§4 |
| Markdown | 块切分：代码块、列表、表格、未闭合的流式块 | 附录 F §6.5 |
| 竞态 | `stop_race` 三个场景用假的流和假的审批驱动 | diagnosis D-03 |

### 11.2 假端点

`scripts/ai-fake-endpoint.py`（阶段 0 新建）模拟各协议和各种异常。端到端场景至少包括：DeepSeek 思考 + 工具两轮、不支持 tools 的降级、流内错误、413、限流 429 带 `retry-after`、停止时流在中途。

### 11.3 SSH 执行

诊断时本机没有可用的 SSH 测试服务器（D-07 未实测）。本机有 `/usr/sbin/sshd`，可以用临时配置在高端口起一个只监听 127.0.0.1 的实例来测。这需要用户同意后再做；测试输出写到新建的专用目录，不删除任何文件。

### 11.4 手动核对（GUI）

- 广播开启时 AI 的输入只到目标标签页（D-08）。
- 审批卡片：回车不批准；⌘↩ 只在卡片获焦时生效；多卡片排队；confirm 规则卡片必须点击（D-09）。
- 输入法组字时回车不发送。
- 自动滚动：流式跟随、上滚脱离、↓ 恢复、审批卡片滚入视图（D-22）。
- 停止：在审批中、执行中、流式中、压缩中各停一次，检查卡片、终端和历史。
- 打包后的 .app 访问 `http://` 内网端点（D-23）。

### 11.5 每阶段的构建门槛

`swift build`、`swift build -c release`、`swift run core-checks`、`scripts/bundle.sh` 全部通过；`-strict-concurrency=complete` 下 AI 相关新代码没有新增警告。

## 附 1：诊断问题 → 修复位置对照表

| 编号 | 级别 | 本文 | 附录 | 阶段 |
|---|---|---|---|---|
| D-01 解码过严 | P0 | 5.3 | B §8.8 | 1 |
| D-02 推理不回传 | P0 | 5.4 | B §5.1–§5.2 | 1 |
| D-03 停止竞态 | P0 | 6.4 | D §6.3；E §5.2–§5.4 | 1 |
| D-04 非流式 | P1 | 5.2、5.9 | B §8.1–§8.5、§7.4 | 2 |
| D-05 baseURL | P1 | 4.4 | A §4 | 2 |
| D-06 本地 execute | P1 | 7.3、7.5 | C §5.4 | 3 |
| D-07 SSH execute | P1 | 7.3、7.5 | C §5.4 | 3 |
| D-08 键入走广播 | P1 | 7.3、8.3 | C §5.4 | 1 |
| D-09 回车批准、无黑名单 | P1 | 8.3、8.4 | D §6.4–§6.5；F §6.4 | 键盘 1；hardDeny 3；confirm 层 5 |
| D-10 无降级、`content:null` | P1 | 5.3、5.8 | B §1.10、§8.8 | 编码 1；降级 2 |
| D-11 错误不可诊断、取消显示错误 | P1 | 5.3、5.7、9.8 | B §7.1、§8.3；E §5.4 | 取消 1；分类 2；界面 4 |
| D-12 Markdown | P1 | 9.6 | F §6.5 | 4 |
| D-13 prompt 不刷新 | P1 | 6.1 | E §1.4 | 3 |
| D-14 apiKey 不可观察 | P2 | 4.2 | F §4.2.6、§6.2 | 2 |
| D-15 “未配置”判断 | P2 | 4.2 | A §2；F §4.2.6 | 2 |
| D-16 | P2 | 不用改 | — | — |
| D-17 读终端破坏选区 | P2 | 7.7 | C §5.2.2 | 3 |
| D-18 无上下文压缩 | P2 | 6.5 | E §4 | P0 部分 3；P1 部分 5 |
| D-19 非 Sendable 全局 | P2 | 7.2 | C §5.3 | 2 |
| D-20 本地化缺口 | P2 | 9.10 | F §5 | 4 |
| D-21 空回复静默 | P2 | 5.8、9.8 | B §1.7 | 2（逻辑）、4（界面） |
| D-22 滚动只跟条目数 | P2 | 9.5 | F §3.1、§3.4 | 4 |
| D-23 ATS | P2 | 4.5 | A §5.4 | 2 |
| D-24 无测试 | P2 | 11 | — | 0 起每阶段 |

## 附 2：一致性检查结果

检查日期 2026-12-14。按“附录 A–F 定稿后不再修改”的约定，下面的冲突都在本文裁决，附录原文保持不动。

### 2.1 交叉引用

用脚本扫描六份附录里所有 `§x.y` 形式的引用，核对目标小节是否存在：

| 类型 | 数量 | 失效 |
|---|---|---|
| 附录内部引用 | 660 | 0 |
| 附录之间的引用（“附录 X §…”） | 44 | 0 |

局限：脚本只检查小节**存在**，不检查引用的**内容**是否对得上。附录 B 在原有 2.1–2.6、3.1–3.5、4.1–4.5 之后追加了新小节，旧小节编号没有变，所以其他附录指向附录 B 的引用仍然有效。

### 2.2 优先级冲突

| 事项 | 附录说法 | 裁决 | 理由 |
|---|---|---|---|
| D-08 “键入到终端”改用 `deliverInput` | 附录 C §5.6：P0；附录 D §6.9：P1 | P0，放阶段 1 | 一行改动，且关系到命令发到哪台机器 |
| 权限模式切换 | 附录 F §4.0、§4.4：设置页 P0；附录 D §6.9：P1 | P1，放阶段 5 | 阶段 1–4 只保留 confirm 行为已经安全；模式切换涉及 observer 规则和全部写工具，跟工具一起上更稳 |
| `tool_output_read` | 附录 C §5.2.7：P0；附录 E §4.12：“归档 handle 与 `tool_output_read`” P2 | 工具本身 P0，放阶段 3；压缩产生的归档 handle 仍是 P2 | 结果裁剪是 P0，没有读回工具，被截掉的输出就永久丢失 |
| 网络搜索设置页 | 附录 F §4.0、§4.3：P1；附录 C §5.2.7 `web_search`：P2 | P2 | 设置页只服务于这个工具，跟工具同步 |

### 2.3 设计冲突

| 事项 | 冲突 | 裁决 |
|---|---|---|
| 轮次编号 | 附录 D §6.3：`AIAgentModel` 里全局 `Int` 计数；附录 E §5.4：按会话的 `UUID` | 用附录 E（第 3.4 节、第 6.4 节） |
| 停止时如何中止命令 | 附录 E §5.4 草案：`Process.terminate` / 关闭 SSH 通道；附录 C §5.4：PTY 里发 Ctrl+C | 用附录 C；附录 E 的做法只用于兜底执行路径（第 6.4 节） |
| 流式节流间隔 | 附录 E §5.1：约 33 ms；附录 F §6.3：60 ms | 60 ms（第 9.4 节） |
| 审批结果类型 | 附录 F §6.2：`AIApprovalDecision {once, always, reject}`，continuation 挂在 `AIToolCallState` 上；附录 D §6.1：`ApprovalOutcome`（含取消、超时、拦截、键入终端） | 用附录 D，continuation 由 `ApprovalBroker` 持有 |
| 会话与消息类型同名 | 附录 E §2.6 的 Codable struct 与附录 F §6.2 的 `@Observable` class 都叫 `AIChatSession` / `AIChatMessage` | 持久化用原名，界面层加 `State` 后缀（第 3.4 节） |
| `AIUsage` 字段 | 附录 B §8.5 全可选；附录 E §2.6 非可选并带 `totalTokens`、`estimated` | 合并（第 3.4 节） |
| `ToolPolicy` 字段名 | 附录 C §5.3 `write`；附录 D §6.1 `isWrite`、带 `capabilityId` | 合并（第 3.4 节） |
| 面板快捷键 | 附录 F §1.4 建议新增 `⌥⌘A`；附录 F §7 U1 发现现有代码已绑定 `⌥⌘I` | 沿用 `⌥⌘I` |
| “键入到终端” | 现有实现与附录 D 都是发送命令加回车 | 只键入、不回车（第 8.3 节，本文新决定） |

### 2.4 已被其他附录解决、但原附录仍标“未确认”的条目

| 原位置 | 事项 | 已在哪里确认 |
|---|---|---|
| 附录 A 未确认 1、§1.4 | Anthropic 未配置 `maxTokens` 时的默认值 | 附录 B §3.6：取模型上限，未知模型 4096 |
| 附录 A §1.4 | Responses、Gemini 的 `maxOutputTokens` 线上字段 | 附录 B §2.7、§4.6 |
| 附录 E 未确认 7 | SDK 默认重试次数与退避 | 附录 B §0.5、§7.5 |
| 附录 B 旧汇总 8 条 | developer 角色、`stream_options` 等 | 附录 B 文末汇总已改为“已确认” |

另外，附录 C 的 U-01、U-09、U-10、U-12 和附录 D 未确认 2，理由都写着“SDK 源码不在仓库”。附录 B 用的办法（读 unpkg 上与 `package-lock.json` 同版本的 SDK 发布包源码）同样适用于这几条，可以按同样的方法核实。

### 2.5 其他发现

- 附录 F §1.4 正文仍写着建议 `⌥⌘A`，以附录 F §7 U1 和本文为准。
- 诊断报告引用的复现脚本目录 `/tmp/metcatty-ai-diag/` 已不存在（2026-12-14 核对），需要在阶段 0 按报告重建。

## 附 3：未确认事项总表

各附录的未确认项都已在附录末尾汇总，这里只列数量和**影响实现的项**。编号写法：附录 B、C、F 用原附录里的编号（如 B-U1、C-U-11、F-U7）；附录 A、D、E 原文只有序号，写成 A#7、D#10、E#3，以免和诊断编号 D-xx 混淆。

| 来源 | 数量 | 位置 |
|---|---|---|
| 附录 A | 7（其中 1 项已由附录 B 确认） | A 文末 |
| 附录 B | 6 | B 文末“仍未确认” |
| 附录 C | 15（U-01 至 U-15） | C §6 |
| 附录 D | 11 | D §7 |
| 附录 E | 9（其中 1 项已由附录 B 确认） | E §7 |
| 附录 F | 10（U1 至 U10，U1 已有结论） | F §7 |

影响实现、需要在对应阶段先确认的：

| 编号 | 事项 | 阶段 | 怎么确认 |
|---|---|---|---|
| B-U1、B-U2 | 不支持工具时的降级方案（本项目自己的设计） | 2 | 假端点 + 一个真实的不支持 tools 的模型 |
| B-U5 | Gemini 流式中途出错的格式 | 2 | 抓包 |
| A#7 | 流式请求是否需要 `Accept: text/event-stream` | 2 | 抓包或直接带上（无害） |
| C-U-11 | 停止后才放行的命令是否仍会写入终端 | 3 | Metcatty 设计上已规避（第 7.5 节），实现后用竞态用例验证 |
| C-U-13 | SwiftTerm 是否解析 OSC 133，能否用于就绪检测 | 3 | 读 SwiftTerm 源码 |
| C-U-14 | `terminalContentSnapshot` 每 50 ms 调用的性能 | 3 | 实测 |
| D#10 | 黑名单与打码正则在 `NSRegularExpression` 下的表现 | 3 | core-checks 复用 36 条正反例 |
| D#7 | 密码输入期间 AI 读终端是否会看到回显 | 3 | 读 Netcatty `TerminalLayer.tsx` 调用点；Metcatty 侧检测密码提示时拒绝读屏 |
| F-U7 | `onKeyPress` 读 ⌘ 修饰键；⌘↩ 是否被菜单快捷键截走 | 1 | 实现时实测 |
| F-U9 | `.full` Markdown 对 GFM 表格的支持 | 4 | core-checks 用例 |
| F-U10 | 现有 `TextField` 在输入法组字时回车是否误发送 | 4 | 手动实测；无论结果都换 `NSTextView` |
| E#3、E#4 | 停止时被取消的审批是否会追加 “Tool execution denied.”；中断的工具在界面上怎么显示 | 1 | Metcatty 自行规定：取消的审批不追加 tool 消息，由历史修复补合成结果；界面显示“已取消” |

其余未确认项（Netcatty 内部字段细节、Netcatty 自身的 bug 候选、P2 功能的细节）不阻塞落地，做到对应功能时再查。
