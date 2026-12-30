# 阶段 6（P2）实施计划（整合版）

日期：2026-12-21。整合自两份调研草稿（只读，不再修改）：

- 工具部分 R1：`docs/ai/stage6/part-tools.md`（下文简称 **T**，例如 T§2.1）
- 平台部分 R2：`docs/ai/stage6/part-platform.md`（下文简称 **P**，例如 P§4.3）

**2026-12-25 评估后修订**：新增裁定 C17–C32（第 2.4 节）和资源预算（第 1.5 节），受影响的条目已同步修改。草稿里与它们冲突的写法一律作废。

本计划只负责排批次、分文件、定验收、列待决定事项。工具和平台的设计细节以两份草稿为准，这里不重复，只链接章节。草稿与本计划冲突时，**以本计划第 2 节的裁定为准**。看板契约 #2–#6 和整合员裁定 #8 已经并入本计划。

路径约定：Metcatty 路径相对仓库根；Netcatty 路径前缀 `NC:`，相对 `/Users/zzz/Desktop/mycode/Netcatty/Netcatty/`。

---

## 0. 结论摘要

- **首要目标（用户 2026-12-25 明确）：内存占用尽可能小，最终程序尽可能小。** 与功能完整度、与 Netcatty 的一致性冲突时，优先保证这一条。预算见第 1.5 节，做法见裁定 C27–C32。
- **批次**：`6.R` 资源基线与瘦身（最先做）→ `6.0` 合并骨架（串行）→ `6.0.5` 用户 GUI 核对阶段 5 → **波次 1（平台，4 个并行）**：6.1 权限与隐私 / 6.2 作用域与上下文 / 6.3 设置·网络搜索·附件 / 6.4 界面细节与工具守卫 → `6.4.9` 波次 1 合并检查点 → **波次 2（工具，4 个并行）**：6.5 Vault / 6.6 片段与端口规则 / 6.7 传输与恢复 / 6.8 联网与附件工具 → `6.9` 合并收尾。
- **为什么平台在前、工具在后**：所有跨批次依赖都是“平台 → 工具”（6.8 要用 6.3 的附件与网络搜索设置，6.5 的主机级门禁测试要用 6.1 的生效模式，6.8 的隐私报错要用 6.1 的隐私层）。按这个顺序，两个波次内部都没有依赖，每波最多同时运行 4 个子代理。
- **6.0 比两份草稿各自的 B0 都大**：除了合并 T§4.2 和 P§9.2，还要额外预埋 `AIAgentTools.swift` 的门禁与隐私接入点（C4、C17、C18）、附件收发接口（C20）、工具参数落盘脱敏（C21）、2 个隐私文本钩子、`chatDidForget` 分派、`AIComposerDraft.attachments` 存储属性和 `Host.aiMode` 字段（理由见第 2.2 节）。否则波次 1 的批次要去改 6.0 之后已冻结的文件。
- **6.0 开工前必须先处理**（6.R 不受影响）：第 6 节的待决定事项，尤其是 D1（凭据明文落盘）、D2（url_fetch 是否审批）、D10（并行实施方式：同一工作树还是隔离副本）。
- 规格勘误 2 处，见第 7 节（只记录，不改附录）。

---

## 1. 批次总览

### 1.1 批次表

| 编号 | 名称 | 来源（草稿原编号） | 并行 | 规模估计 | 主要依赖 |
|---|---|---|---|---|---|
| **6.R** | 资源基线与瘦身（阶段 6 第一个批次） | 本计划 §3.0、C27–C29 | 串行，单人 | S–M | 无，不依赖任何待决定事项 |
| **6.0** | 合并骨架与拆分（行为不变） | T§4.2 批次 0 + P§9.2 B0 + 本计划 §3 补充 | 串行，单人 | M（约 1100–1500 行改动，大部分是剪切和桩） | 6.R；待决定事项 D1、D10 |
| **6.0.5** | 用户 GUI 核对阶段 5（检查点） | P§8 #1；PROGRESS“未做”第一条 | 用户手动 | 0.5–1 小时 | 6.0 通过回归 |
| **6.1** | 权限与隐私 | P§1、§2、§3（B1） | 波次 1 | L（约 1800–2300 行） | 6.0 |
| **6.2** | 作用域与上下文 | P§4、§5、§8 #5/#6（B2） | 波次 1 | L+（约 2200–2800 行，最大） | 6.0 |
| **6.3** | 设置·网络搜索·附件 | P§6、§7.3、§7.4（B3） | 波次 1 | L（约 1800–2200 行） | 6.0 |
| **6.4** | 界面细节与工具守卫 | P§7.1、§7.2、§7.5、§7.6、§7.7、§8 #4（B4） | 波次 1 | L（约 1600–2000 行） | 6.0 |
| **6.4.9** | 波次 1 合并检查点（含代码审查和用户 GUI 核对，C25） | 本计划新增 | 串行 | M | 6.1–6.4 |
| **6.5** | Vault 工具 11 个 | T§2.1（A1） | 波次 2 | M+（约 1500–1800 行） | 6.4.9（用 6.1 的生效模式） |
| **6.6** | 片段与端口规则工具 7 个 | T§2.2（A2） | 波次 2 | M（约 700–900 行） | 6.4.9 |
| **6.7** | 传输与会话恢复工具 3 个 | T§2.3（B） | 波次 2 | M（约 1000–1300 行） | 6.4.9 |
| **6.8** | 联网与附件工具 4 个 | T§2.4（C） | 波次 2 | M+（约 1300–1600 行） | 6.4.9（用 6.3 的附件和设置、6.1 的隐私） |
| **6.9** | 合并收尾 | T§5.1 目录断言 + P§9.4 通用退出条件 | 串行 | M（含代码审查，C25） | 6.5–6.8 |

规模是含测试的粗估，用来排额度，不是承诺。

### 1.2 依赖图

```mermaid
flowchart TD
  RB["6.R 资源基线与瘦身"] --> S0["6.0 合并骨架（串行）"]
  D["其余待决定事项"] --> S0
  S0 --> G["6.0.5 用户 GUI 核对阶段 5"]
  G --> P1["6.1 权限与隐私"]
  G --> P2["6.2 作用域与上下文"]
  G --> P3["6.3 设置 网络搜索 附件"]
  G --> P4["6.4 界面细节与工具守卫"]
  P1 --> C1["6.4.9 波次 1 合并检查点"]
  P2 --> C1
  P3 --> C1
  P4 --> C1
  C1 --> T1["6.5 Vault 11 个"]
  C1 --> T2["6.6 片段与端口规则 7 个"]
  C1 --> T3["6.7 传输与恢复 3 个"]
  C1 --> T4["6.8 联网与附件 4 个"]
  T1 --> M["6.9 合并收尾"]
  T2 --> M
  T3 --> M
  T4 --> M
  P4 -. "wireEffort 经 6.0 桩接入" .-> P3
  P3 -. "附件模型与网络搜索设置" .-> T4
  P1 -. "主机级生效模式" .-> T1
  P1 -. "隐私层与报错文案" .-> T4
```

### 1.3 并行方式与额度

- **每波最多 4 个子代理，推荐拆成 2+2**（D11）：波次 1 先 6.2+6.3（最大、被依赖最多），再 6.1+6.4；波次 2 先 6.5+6.8，再 6.6+6.7。PROGRESS“注意事项”记录过 403 quota 中断，所以每个批次都要“写完一个文件就存盘”，并在 `docs/ai/stage6/reports/<批次>.md` 留进度。
- **共用 `.build` 的问题**：SwiftPM 会给 `.build` 加锁，多个子代理同时 `swift build` 时会排队，不会写坏缓存。但这只解决了构建缓存的问题。**多个子代理在同一个工作树里改源码时，一个批次改到一半的文件会让其他批次的 `swift build` 也失败**，互相阻塞。所以并行方式需要用户决定（D10），推荐顺序：
  1. 每个批次用独立的 `git worktree`（需要用户批准使用 git），合并时按第 2 节的归属表逐文件取回；
  2. 不用 git：每个批次复制一份仓库到 `/tmp/metcatty-6.x/`，各自有自己的 `.build`（第一次构建较慢），合并时按归属表把**该批次独占的文件**拷回主工作树；
  3. 同一工作树并行（最省事，风险最大）：要求每个批次每次保存后都能编译，构建失败而且报错不在自己的文件里时，等 1–2 分钟再重试，不去修别人的文件。
- 第 2 节的归属表保证同一波次内任意两个批次都不会改同一个文件，所以方式 1 和方式 2 的合并只是逐文件复制，不需要手工三方合并。`Localizable.strings` 是唯一共享的文件（分段追加），合并时按段拼接。
- 自测互不干扰：`scripts/ai-chat-selftest.sh` 每次运行用新的 `/tmp/metcatty-ai-chat-<时间>/` 目录和随机端口（`scripts/ai-chat-selftest.sh:9-25`），可以并行跑。

### 1.4 每个批次的通用退出条件

（资源要求见第 1.5 节，同样是退出条件。）

1. 回归命令全部通过：`swift build`、`swift build -c release`、`swift run core-checks`、`scripts/ai-e2e.sh`、`scripts/ai-chat-selftest.sh`；6.0、6.4.9、6.9 另加 `scripts/bundle.sh`（主规格 §11.5）；
2. `plutil -lint Resources/Localization/zh-Hans.lproj/Localizable.strings`；
3. AI 新代码在 `-strict-concurrency=complete` 下没有新增告警（沿用阶段 3–5 的标准）；
4. 只改了第 2 节分给本批次的文件；需要改别人的文件时，在看板上提请求，由拥有者批次或 6.9 处理；
5. 在 `docs/ai/stage6/reports/<批次>.md` 写批次报告：完成项、断言数量、自测项、未做项、需要用户 GUI 核对的项。**不改** `docs/ai/PROGRESS.md`（由 6.9 统一更新）；
6. 不删除文件；不执行 git（除非 D10 选了 worktree，并且用户已批准）；不安装软件。

### 1.5 资源预算

**体积**（2026-12-25 在 `92d3ea9` 上实测，arm64）：

| 构建方式 | 可执行文件 | gzip 后（近似下载体积） |
|---|---|---|
| 现状：`scripts/bundle.sh` 不去符号 | 31.9 MB | 8.8 MB |
| `strip -rSTx` | 14.8 MB | 6.1 MB |
| `-Osize` + `-no_exported_symbols` + `strip -rSTx` | **11.4 MB** | **5.1 MB** |

另外图标 `AppIcon.icns` 为 1.26 MB。瘦身后的版本只验证了能构建，还没有运行验证。

**终端内存**（SwiftTerm 单独实测，写满短行日志，不含视图和渲染）：

| 列数 | 滚动行数 | 增加 |
|---|---|---|
| 120 | 5 000 | 4.8 MB |
| 120 | 10 000（当前默认） | 6.1 MB |
| 200 | 10 000（当前默认） | 17.5 MB |

**预算**

| 项 | 上限 | 怎么测 |
|---|---|---|
| 可执行文件（arm64，瘦身后） | 阶段 6 结束 ≤ 13 MB | `scripts/bundle.sh` 末尾打印 |
| 单个批次的体积增量 | ≤ 400 KB，超出要在报告里说明原因 | 与上一次合并后的结果比较 |
| 第三方依赖 | 不新增 | `Package.swift` 不变 |
| 空闲内存（1 个本地终端，AI 面板未打开） | 比 6.R 基线增加 ≤ 3 MB | `/usr/bin/footprint`，由用户启动应用后测量 |
| 打开 20 个历史会话再全部切走 | 比打开前增加 ≤ 10 MB | 同上 |
| 常驻内存的会话数 | ≤ 3，另加运行中的 | 自测断言 |
| 各类缓存 | 有字节上限，在自测中断言 | 自测断言 |

内存基线还没有测过，由 6.R 建立；如果上表的内存数字与基线明显不符，在 6.R 报告里提出调整。每个批次报告都要写体积增量，以及新增的常驻内存对象和它的上限。

---

## 2. 跨草稿文件归属总表与冲突裁定

### 2.1 文件归属总表

“6.0 → X”表示 6.0 先建桩或做机械改动，之后归 X 批次独占。“冻结”表示 6.0 之后任何批次都不改，确实需要改时在看板上提出，由 6.9 处理。“只读”表示该批次会调用这个文件，但不修改。

**MetcattyCore（`Sources/MetcattyCore/`）**

| 文件 | 拥有者 | 其他批次 | 说明 / 依据 |
|---|---|---|---|
| `Models.swift`（Host 段） | 6.0 → 6.1 | 6.5 只读 | 6.0 加 `Host.aiMode` 字段（裁定 C3）；6.1 做门禁和界面。CodingKeys 在 `Models.swift:177` |
| `VaultStore.swift` | 6.5 | 6.6 只读 | T§4.3；P§1.5 已确认不改它（导入时保留 aiMode 放在 AppModel） |
| `SecretStore.swift` | 6.0 → 6.3 | 6.5 只读 | 6.0 加 `case webSearchKey(providerId:)`，同时补 `account` 的 switch（`SecretStore.swift:21-33` 是穷举 switch） |
| `NetcattyImporter.swift` | 6.1 | — | P§1.5 要求导入时对每台主机显式设 `aiMode = nil`，P§1.4 文件表漏列，归 6.1 |
| `AIClient.swift` | 6.0 → 6.3 | — | 6.0 加 `AIMessage.attachments`；`defaultTools`（`AIClient.swift:258`）**不改**，仍是全部 54 个，按设置过滤放在运行时 |
| `GroupTree.swift`、`PortForwarding.swift` | 不改 | 6.5、6.6 只读 | T§2.1、§2.2 |
| `AI/CattyTools.swift` | 6.0 → 冻结 | — | `all = p0 + p1 + p2`、`available(webSearchReady:)`、`ToolArguments.bool`，都在 6.0 一次完成 |
| `AI/CattyToolsP1.swift` | 不改 | — | |
| `AI/CattyToolsP2.swift` | 6.0 → 冻结 | — | 固定拼接顺序：Vault → 片段/端口 → 传输/恢复 → 联网/附件（T§4.2，保证提示缓存前缀稳定） |
| `AI/CattyToolsP2Vault.swift` / `P2Snippets` / `P2Transfer` / `P2Harness` | 6.0 → 6.5 / 6.6 / 6.7 / 6.8 | — | 6.0 只建空数组 |
| `AI/AISafety.swift` | 不改 | 全部只读 | `AIPermissionMode.stricter` 已有（P§1.1） |
| `AI/PermissionGrants.swift` | 6.1 | — | 只改 `encode(to:)`（`PermissionGrants.swift:62`），多写 `sessionPattern` |
| `AI/PermissionGrantsInterop.swift`（新） | 6.1 | — | P§2.3 |
| `AI/AIPrivacy.swift`（新） | 6.0 → 6.1 | 6.8 只读 | 6.0 建空壳 |
| `AI/AIToolArgumentRedaction.swift`（新，仅当 D1 选 a） | 6.0（完整实现）→ 冻结 | 6.5 只读 | 工具参数写入聊天记录前脱敏（C21） |
| `AI/SecretRedactor.swift` | 6.1 | 6.8 只读 | P§3.4 |
| `AI/CattySystemPrompt.swift` | 6.1 | — | `webSearchEnabled` 字段已经存在（`CattySystemPrompt.swift:42,46,120`），不需要改它来接网络搜索 |
| `AI/Wire/AIStreamEvent.swift`、`AI/Wire/AIStreaming.swift` | 6.1 | — | 加 `privacyUnavailable` 分类和文案。`AIErrorClassifier` 在 `AI/Wire/AIStreaming.swift:274` |
| `AI/ProviderConfig.swift`（只改 `AIRequestTarget`）、`AI/Wire/AIStreamAccumulator.swift`（只改 `AIReplay.filter`） | 6.1 | 6.3 只读 | 推理回放来源带隐私 nonce（C23） |
| `AI/Wire/AIHTTPTransport.swift` | 6.8 | — | 加一个联网工具用的实例（C24） |
| `AI/AIChatPersistence.swift` | 6.1（仅当 D8 同意） | — | 写文件加 0600（现在只有 `.atomic`：`AIChatPersistence.swift:61,128`） |
| `AI/AIChatModels.swift` | 6.0 → 6.3 | 6.8 只读 | 6.0 把第 8–40 行剪到 `AIChatScope.swift`，并加 `AIChatMessage.attachments`、`AIChatSession.usedPrivacy`（C18）；`AIChatReplay.wireHistory`（`AIChatModels.swift:294-300`）的附件占位归 6.3 |
| `AI/AIChatScope.swift`（新，剪切） | 6.0 → 6.2 | — | P§4.4 |
| `AI/AIChatsListing.swift`（新） | 6.2 | — | |
| `AI/AIQuickMessages.swift` | 6.0 → 6.2 | — | 6.0 加 `AISlashCommand.systemEntries` |
| `AI/AIContextBudget.swift` | 6.2 | — | 图片视觉 token 也由 6.2 实现（P§7.3 末尾） |
| `AI/AIStaleContextPruner.swift`、`AI/AISessionState.swift`（新） | 6.2 | — | |
| `AI/ToolResultFitting.swift` | 6.0 → 6.2 | — | 6.0 给 `fit`、`fitTerminalOutput`、`ToolOutputStore.read` 都加 `redact:` 参数（C18）。不做写回放（C19） |
| `AI/AIAgentEngine.swift` | 6.0 → 6.3 | — | 6.0 加 `send(_:attachments:)` |
| `AI/Wire/ChatCompletionsCodec.swift`、`ResponsesCodec.swift`、`AnthropicCodec.swift`、`GeminiCodec.swift` | 6.3 | — | 只有 6.3 能改 codec（P§9.3 冲突说明）。6.3 在 codec 中调用 `CattyReasoning.wireEffort` |
| `AI/CattyReasoning.swift` | 6.0 → 6.4 | 6.3 只调用 `wireEffort` | 6.0 建 `wireEffort` 桩（返回现有行为） |
| `AI/CodeHighlighter.swift`、`AIChatJumpNav.swift`、`AIChatTextFileOffers.swift`、`TerminalMonitorGuard.swift`（新） | 6.4 | — | |
| `AI/AIHistorySearchMatcher.swift`（新） | 6.0 → 6.4 | — | 6.0 建桩（小写包含） |
| `AI/AIConversationExport.swift` | 6.4 | — | |
| `AI/MarkdownBlocks.swift` | 不改 | 6.4 只读 | |
| `AI/ModelDiscovery.swift` | 不改 | 6.3 只读 | 视觉判定来源（P§11 #8） |
| `AI/WebSearchConfig.swift`、`AI/AIChatAttachment.swift`（新） | 6.0 → 6.3 | 6.8 只读 | 6.0 写完整类型（看板 #3、P§6.3、P§10） |
| `AI/WebSearch.swift`、`AI/AIURLFetch.swift`、`AI/NetworkAddressPolicy.swift`、`AI/AIAttachments.swift`（新） | 6.8 | — | T§4.3 |
| `AI/VaultHostDrafts.swift`、`VaultTextImport.swift`（新，后者在 Core 根目录） | 6.5 | — | T§4.3 |
| `AI/SnippetPortForwardDrafts.swift`（新） | 6.6 | — | |
| `AI/LocalPathPolicy.swift`、`AI/SessionRecovery.swift`（新） | 6.7 | — | |

**Metcatty App（`Sources/Metcatty/`）**

| 文件 | 拥有者 | 其他批次 | 说明 / 依据 |
|---|---|---|---|
| `AI/AIAgentTools.swift` | 6.0 → **冻结** | — | 6.0 改完全部接入点和钩子（§3 R3） |
| `AI/Tools/P1ToolHandlers.swift` | 6.0 → 6.4 | 6.5–6.8 只读 helper | 6.0 把 13 个 helper 从 private 改为 internal（行号已核实：`:299,303,308,313,448,475,494,499,714,801,928,964,1165`）；6.4 改 `terminalPoll`（`:420`）。**6.4 不得修改这 13 个 helper 的签名** |
| `AI/Tools/P2ToolHandlers.swift`（新） | 6.0 → 冻结 | — | 只做分派 |
| `AI/Tools/P2VaultHandlers.swift` / `P2SnippetPortForwardHandlers.swift` / `P2TransferRecoverHandlers.swift` / `P2HarnessHandlers.swift`（新） | 6.0 → 6.5 / 6.6 / 6.7 / 6.8 | — | |
| `AI/Runtime/AIAgentRuntime.swift`（主文件） | 6.0 → 6.2 | — | 其他批次只通过 6.0 预留的钩子和扩展文件接入 |
| `AI/Runtime/AIAgentRuntime+Scope.swift`、`+Context.swift`、`+Slash.swift`、`AIRunContextState.swift`（新） | 6.0 → 6.2 | — | |
| `AI/Runtime/AIAgentRuntime+Prompt.swift`、`+Permission.swift`、`+Privacy.swift`（新） | 6.0 → 6.1 | — | |
| `AI/Runtime/AIAgentRuntime+Attachments.swift`（新） | 6.0 → 6.3 | — | |
| ~~`AI/Runtime/AIAgentRuntime+ToolArgs.swift`~~ | 不建 | — | 改为 Core 的 `AIToolArgumentRedaction.swift`（C21） |
| `AI/Runtime/AIChatSelfTest.swift`、`AIChatSelfTest+S6Helpers.swift`（新） | 6.0 → 冻结 | — | |
| `AI/Runtime/AIChatSelfTest+S6Permission.swift` 等 8 个（新） | 各批次一个 | — | 命名见裁定 C8 |
| `AI/Model/AISettingsStore.swift` | 6.0 → 冻结 | — | 6.0 把 `Keys`（`AISettingsStore.swift:102`）和 `write`（`:265`）改为 internal，并挂上两个子对象 |
| `AI/Model/AISettingsStore+Grants.swift`（新） | 6.1 | — | |
| `AI/Model/AIWebSearchSettings.swift`（新） | 6.0 → 6.3 | 6.8 只读 | |
| `AI/Model/AIPrivacySettings.swift`（新） | 6.0 → 6.1 | — | 不含 `selectionAction` 开关（D22） |
| `AI/Model/AIChatStore.swift` | 6.0 → 6.2 | — | 6.0 让 `searchChats`（`AIChatStore.swift:126`）调用 matcher |
| `AI/Model/AIChatState.swift` | 6.0 → 6.3 | — | 两份草稿都没有分配。6.0 给 `AIComposerDraft`（`AIChatState.swift:175`，目前只有 `text`）加 `attachments` 存储属性，给 `AIChatSessionState` 加 `usedPrivacy`（C18） |
| `AI/Composer/AIComposer.swift` | 6.0 → 6.3 | — | |
| `AI/Composer/AIComposerPermissionChip.swift`（新，剪切 `AIComposer.swift:422` 起） | 6.0 → 6.1 | — | |
| `AI/Composer/AIComposerChips.swift`（新，剪切 `ThinkingChip` `:480` 等） | 6.0 → 6.4 | — | |
| `AI/Composer/AIComposerAttachmentStrip.swift`（新，桩）、`AIComposerDraft+Attachments.swift`（新）、`ComposerTextView.swift` | 6.3 | — | |
| `AI/Messages/AIMessageViews.swift` | 6.0 → 6.4 | — | |
| `AI/Messages/AIAttachmentViews.swift`（新，桩） | 6.0 → 6.3 | — | |
| `AI/Messages/AIToolCallViews.swift` | 6.1 | — | 两份草稿都没有分配。6.1 加“主机设置”行（P§1.3），并按 T§6 U-T15 把 vault 写工具的参数原文默认折叠 |
| `AI/Markdown/MarkdownView.swift` | 6.4 | — | |
| `AI/Panel/AIPanelViews.swift` | 6.0 → 6.2 | — | 6.0 只改 `undoLastTurn` 的调用处，把附件放回草稿（C20） |
| `AI/AIAgentPanel.swift` | 6.2 | — | |
| `App/Settings/AISettingsTab.swift` | 6.0 → 冻结 | — | |
| `App/Settings/AISettingsChatPage.swift`（新，剪切） | 6.0 → 6.2（原则上不改） | — | |
| `App/Settings/AISettingsSecurityPage.swift`（新，剪切）、`AISettingsPrivacySection.swift`（新，桩） | 6.0 → 6.1 | — | |
| `App/Settings/AISettingsWebSearchPage.swift`（新，桩） | 6.0 → 6.3 | — | |
| `App/AppModel.swift` | 6.1（只改 `importNetcatty`，`AppModel.swift:369-384`） | 6.7 只读 `transfers`（`:55`） | |
| `App/AppModel+Workspace.swift` | 6.3（只在右键菜单函数里加一项） | — | D9 如果选“做”，标签页 id 恢复改动（`:285-308`）放到 6.9，不与 6.3 同时改 |
| `Terminal/MetTerminalView.swift` | 不改 | — | 不做浮动按钮（D22） |
| `Terminal/Workspace.swift` | 不改（D9） | — | `WorkspaceTab.id = UUID()`（`Workspace.swift:46`） |
| `Vault/HostEditor.swift` | 6.1 | — | |
| `SFTP/TransferQueue.swift` | 6.7 | — | `enqueue` 在 `TransferQueue.swift:78`，`copy` 在 `:227` |
| `SSH/SSHSession.swift` | 6.7 | — | `userClosed` 在 `SSHSession.swift:21`，`reconnect()` 在 `:42` |
| `SSH/SSHConnector.swift`、`PortForwarding/PortForwardManager.swift` | 不改 | 6.5、6.6 只读 | |

**测试、脚本、资源、文档**

| 文件 | 拥有者 | 说明 |
|---|---|---|
| `Tests/CoreChecks/main.swift` | 6.0 → 冻结 | 在 `main.swift:938-948` 的调用列表后面注册 8 个同步和 8 个异步入口 |
| `Tests/CoreChecks/AIStage6PermissionChecks.swift` / `ContextChecks` / `AttachmentChecks` / `UIChecks` / `VaultChecks` / `SnippetPFChecks` / `TransferChecks` / `HarnessChecks`（新） | 6.1 / 6.2 / 6.3 / 6.4 / 6.5 / 6.6 / 6.7 / 6.8 | 6.0 建空函数 |
| `Tests/CoreChecks/AIStage6ScaffoldChecks.swift`（新） | 6.0 → 冻结 | 6.0 自带断言（C18、C20、C21） |
| `Tests/CoreChecks/AIExecChecks.swift` | 6.9 | 工具数量断言（`AIExecChecks.swift:387-388`） |
| `Tests/CoreChecks/AIChecks.swift` | 6.9 核对 | `AIChecks.swift:203` 断言请求体 tools 数等于 `CattyTools.all.count`；web_search 改为条件注册后要核对这个断言走的是哪条路径 |
| `scripts/ai-fake-endpoint.py` | 6.0 → 冻结 | 6.0 一次加齐全部新场景（§3 R15）。之后发现缺场景就在看板登记，6.9 统一补 |
| `scripts/bundle.sh` | 6.R → 冻结 | C27 |
| `scripts/ai-chat-selftest.sh`、`scripts/ai-e2e.sh` | 不改 | |
| `Resources/Localization/zh-Hans.lproj/Localizable.strings` | 6.0 建分段 → 各批次只写自己的段 → 6.9 查重 | |
| `Resources/Localization/en.lproj/Localizable.strings` | **不改** | 只有 37 行，不含 AI 文案（英文就是键），P§9.2 要求也给它分段，没有必要 |
| `docs/ai/PROGRESS.md` | 6.9 | |
| `docs/ai/stage6/reports/<批次>.md`（新） | 各批次 | 批次报告 |

### 2.2 冲突与裁定

| # | 冲突点 | R1 说法 | R2 说法 | 裁定 |
|---|---|---|---|---|
| C1 | 两个 B0 | T§4.2 | P§9.2 | 合并为 **6.0**，内容取两者并集再加本表补充项（§3） |
| C2 | `AIAgentRuntime.swift:288/600/623` 改用 `CattyTools.available`，以及 `webSearchEnabled` | 请 R2 平台批次接手，否则由合并阶段做（T§4.4、U-T17） | B0 改 288 和 600，`webSearchEnabled` 在 B1（P§6.3 写“B0 一次改完”，同节又写 B1） | **全部由 6.0 一次改完**。600 和 623 都在要剪到 `+Context.swift` 的 589–756 行内（已核实：`:600`、`:623`）；`webSearchEnabled` 在搬到 `+Prompt.swift` 的 `systemPrompt(for:)` 里直接传 `app.aiSettings.webSearch.isReady`。现在 `AIAgentTools.swift:64-69` 没有传这个参数（默认 false），6.0 之后桩值也是 false，行为不变 |
| C3 | `Host.aiMode` 在 `Models.swift` 里 | A1 要加断言：补丁 `{"aiMode":"auto"}` 不改变 `Host.aiMode`（T§3） | Host 段归 B1（P§9.3） | **字段本身提前到 6.0**：存储属性、CodingKey、宽松解码（`auto` 和未知值解成 nil）、`Host.init` 加默认参数 `nil`。nil 不编码，旧 `vault.json` 读写结果不变。门禁、编辑界面、导入保留归 6.1。这样 6.5 的断言能直接编译，6.5 不碰 `Models.swift` |
| C4 | `AIAgentTools.swift` 冻结，但 6.1 还要在里面加逻辑 | — | P§9.2 只列了 214/241/357/394、`fit`、`handleP2`、`scopeSessions`；P§1.3 要求审批等待后复检生效模式（`:281-288`、`:439-447`），P§3.3 要求隐私 epoch 复检、严格还原失败走 `parseError` 分支（`:78`） | 6.0 冻结前一次加齐以下接入点（空实现，行为不变）：① 派发前 `privacyArgumentError(call, ctx) -> String?`（6.1）；② 两处审批之后调用 `postApprovalRecheck(hostIds:, ctx:) -> String?`（6.1：生效模式变成 observer、隐私 epoch 变化）；③ `evaluateTool` 加参数 `modeHostIds: [String] = []`（C17）；④ `fit`、`fitTerminalOutput`、`readStoredOutput`、`executeResultJSON` 的错误文本都按 `redactToolResults` 决定是否打码（C18）。原来的 `writeReplayIfAny`、`toolDidFinish` 两个钩子取消（C19）。`:241`、`:394` 用的是局部变量 `mode`，只要 214、357 改成取 `effectivePermissionMode`，这两行不用动 |
| C5 | 摘要和标题请求的隐私处理 | — | P§3.3 第 2 条：`summarizeHistory`、`generateTitle` 要经过 `protectText` | `summarizeHistory`（`:688`）会被剪到 `+Context.swift`（6.2），`generateTitle`（`:760`）留在主文件（6.2）。6.0 在两处预埋 `protectTextForModel` / `restoreTextFromModel` 调用，实现放在 `+Privacy.swift`（6.1）。6.2 不实现隐私逻辑 |
| C6 | 删除聊天时清理附件 | 在 `AIChatPersistence` 的删除路径，归 R2（T§2.4） | B0 在 `forget` 中预留 `cleanupAttachments(id)`（P§7.3） | 6.0 在 `forget`（`AIAgentRuntime.swift:159`）末尾放一个统一的 `chatDidForget(id)`，依次调用 `cleanupAttachments(id)`（6.3，`+Attachments.swift`）、`monitorGuardForget(id)`（6.4，监控守卫 `clearPrefix`，P§8 #4）、`run.context.reset()`（6.2）。`AIChatPersistence` 和 `AIChatStore` 都不为附件改动 |
| C7 | 草稿附件放在哪里 | — | `AIComposerDraft+Attachments.swift`（扩展） | Swift 扩展不能加存储属性，`AIComposerDraft`（`AIChatState.swift:175`）只有 `text`。**6.0 加 `var attachments: [AIChatAttachment] = []`**，`AIChatState.swift` 之后归 6.3 |
| C8 | 测试与自测文件命名 | `AIP2VaultChecks.swift`、`AIChatSelfTestP2Vault.swift`、`runP2()` | `AIStage6B1Checks.swift`、`AIChatSelfTest+B1.swift` | 统一为 `Tests/CoreChecks/AIStage6<X>Checks.swift`（函数 `runAIStage6<X>Checks()`、`runAIStage6<X>AsyncChecks() async`）和 `Sources/Metcatty/AI/Runtime/AIChatSelfTest+S6<X>.swift`（函数 `runS6<X>() async`），X ∈ Permission / Context / Attachment / UI / Vault / SnippetPF / Transfer / Harness。共享 helper（`callTool(_:args:approve:)`、读取假端点 echo 日志）放 `AIChatSelfTest+S6Helpers.swift` |
| C9 | 假端点新场景 | `calltool`、`/search` 路由（T§4.2、T§5.2） | `echo`、`toolarge413`、`script`、`vision`（P§9.2） | 6.0 一次加齐 6 个，之后冻结 |
| C10 | 本地化分段 | 只有 zh-Hans | zh-Hans 和 en 都分段 | **只给 zh-Hans 分段**（见 2.1 表） |
| C11 | `P1ToolHandlers.swift` | 批次 0 放开可见性，之后不改（T§4.4） | 归 B4（terminal_poll 守卫、未知 jobId 文案，P§9.3） | 6.0 放开可见性 → 6.4 拥有。波次 2 的工具批次只调用 helper；6.4 不得改这些 helper 的签名 |
| C12 | codec | — | 附件（B3）和思考 off（B4）都要改 3 个 codec | 维持 P§9.3：只有 6.3 改 codec；6.0 建 `CattyReasoning.wireEffort` 桩（返回现有行为），6.3 在 codec 中调用它，6.4 填实现。6.3 的“无附件时请求体逐字节不变”快照**不要**用 off 或受 6.4 影响的档位，否则波次 1 合并后快照会变 |
| C13 | `CattyTools.swift` 的拥有者 | 批次 0，之后不改 | B0，之后归 R1 | 6.0 完整实现 `available(webSearchReady:)`（按名字过滤 `web_search`，不依赖它是否已存在），之后冻结。6.9 只改 `AIExecChecks.swift` |
| C14 | 未分配的文件 | — | — | `NetcattyImporter.swift`、`AIToolCallViews.swift`、`AIChatPersistence.swift`、`AIStreamEvent.swift` / `AIStreaming.swift` 归 6.1；`AIChatState.swift` 归 6.3（见 2.1 表） |
| C15 | 设置页新增入口在 6.0 就会显示 | — | B0 在 `AISettingsTab.Page` 中加 `.webSearch`，聊天页末尾放隐私区块桩 | 为了保持“行为不变”，6.0 让侧栏项受 `AISettingsWebSearchPage.isAvailable`（定义在 6.3 的文件里，桩值 false）控制，隐私区块桩返回 `EmptyView()`。6.3、6.1 在自己的文件里打开，不需要改冻结的 `AISettingsTab.swift` |
| C16 | 自测里的新设置子对象 | — | 子对象注入 defaults、secrets、persist | 自测用只读 defaults 和内存钥匙串（`AIChatSelfTest.swift:27-29`，`AISettingsStore` 的 `persist` 标志在 `AISettingsStore.swift:99-100`）。两个子对象必须使用同一套 defaults、secrets、persist，自测不能写真实 UserDefaults 或钥匙串 |

### 2.3 已核实的关键事实（整合时 grep / 读文件确认）

| 事实 | 证据 |
|---|---|
| `handleP1` 派发在 `AIAgentTools.swift:86`；`parseError` 分支在 `:78`；`Self.error` 在 `:92`；`fit` 在 `:94` | grep 结果与 T、P 一致 |
| 全局模式读取点 `AIAgentTools.swift:214`（terminal_execute）、`:357`（evaluateTool）；`:241`、`:394` 用局部变量 `mode` | 同上 |
| 审批后复检的位置：`AIAgentTools.swift:281-288`（terminal_execute）、`:439-447`（evaluateTool） | 读文件 270–470 行 |
| `AIClient.swift:258`：`defaultTools = CattyTools.all.map(\.wireSpec)`；`CattyTools.swift:90`：`all = p0 + p1` | grep |
| `AIAgentRuntime.swift`：`panelScope` :105、`forget` :159、`send` :225、`makeClient` 的 tools :288、`engine.complete` :362、`mirror` :465、用量环 :600、`prepareRequest` :606、估算 :623、`summarizeHistory` :688、`generateTitle` :760 | grep |
| 当前数量断言：`AIExecChecks.swift:387-388`（defaultTools == all、`p1.count == 25`）；`AIChecks.swift:203` | grep |
| `KeychainSecretStore.set` 对空串执行删除（`SecretStore.swift:104-108`），`InMemorySecretStore` 同样（`:135`）。T§6 U-T05 结案：`vault_hosts_update` 传 `password:""` 可以直接调用 `setHostSecret("", ...)` 清除 | 读文件 |
| Metcatty **没有**任何“导出为 Netcatty 格式”的代码，只有导入（`NetcattyImporter`、`AppModel.importNetcatty`、`VaultPages.swift:392-412`）。P§11 #1 结案 | grep `NSSavePanel`/export |
| `AIChatPersistence` 写聊天文件只用 `.atomic`，没有设权限（`AIChatPersistence.swift:61,128`）；`VaultStore` 写完会设 0600（`VaultStore.swift:57`）。P§11 #5 的现状是“不是 0600” | grep |
| `AIComposerDraft` 只有 `text`（`AIChatState.swift:175-177`） | 读文件 |
| zh-Hans 有 954 行，en 只有 37 行且不含 AI 文案 | `wc -l` / grep |
| 自测使用隔离 vault 和内存钥匙串（`AIChatSelfTest.swift:27`），按场景名拼 baseURL（`:54-64`） | grep |
| 假端点按 URL 第一段路由场景（`ai-fake-endpoint.py:7-8,206`），当前场景有 ok / lenient / error200 / html / deepseek / notools / empty / twocalls / slow / ratelimit / long / midstream / nostream | grep |
| `CattySystemPrompt.swift:69` 已经包含让模型调用 `list_attachments`、`vault_hosts_import`、`vault_hosts_create` 的原文，但这些工具目前不存在；P2 完成后才一致 | grep |

### 2.4 评估后新增的裁定（2026-12-25）

与草稿或本计划其他位置冲突时，以本节为准。

| # | 问题 | 裁定 | 批次 |
|---|---|---|---|
| C17 | **Vault 写工具可以绕过黑名单和主机级 observer**。`startupCommand` 在连接后自动执行，而且 `SSHSession.swift:98` 每次连接都重新读分组配置；T§3 却让分组写工具在 auto 模式免审批，`hostId` 传 nil。改 `hostname`、`port`、跳板后，已存密码会用于新地址 | ① `vault_hosts_update` 改用**免强制审批白名单**：只有 label/name、tags、notes、os 按普通审批，补丁含其他任何字段都 `forceApproval`。② `vault_groups_create/update` 带 `defaults` 或 `newPath` 时 `forceApproval`；`vault_hosts_create` 的目标分组（含继承的上级分组）有配置时也 `forceApproval`。③ 写入非空 `startupCommand` 时，把它作为 `evaluateTool` 的 `command:` 传入：hardDeny 直接拒绝，confirm 层显示红色警告。④ 分组写工具（含改名、删除）把该分组及其子分组内全部主机的 id 传给 `modeHostIds`，按最严格的模式判定；任一主机是 observer 就拒绝。接口为 `effectivePermissionMode(hostIds: [String])`，空数组返回全局模式。⑤ 审批卡片 summary 必须写出新的地址和启动命令 | 6.0 接口；6.1 实现；6.5 使用 |
| C18 | **关闭隐私模式后，历史原文会直接发给模型**；另外 P§3.3 只给 `fit` 加了 `redact:`，而 `terminal_execute` 走 `fitTerminalOutput`，`tool_output_read` 在 `ToolOutputStore.read` 里固定打码 | ① 三个入口都加 `redact: Bool = true`，由 `redactToolResults` 统一控制；`read` 按**读取时**的状态决定，所以关闭后再读旧句柄仍会打码。② `AIChatSession.usedPrivacy: Bool?` 持久化，首次按隐私模式发送时置 true。③ 隐私关闭且 `usedPrivacy == true` 时，`protectForModel` 对历史中的 assistant 正文、工具参数、工具结果执行 `SecretRedactor`，只改请求，不改存储。④ `SecretRedactor` 不处理 IP 和主机名，所以关闭开关时要弹确认框：“旧对话里的 IP 和主机名将以原文发送” | 6.0 接口；6.1 实现 |
| C19 | **写回放会返回过期结果**：运行 `make` → 改代码 → 413 → 再次运行 `make`，得到的是第一次的结果。Netcatty 会排除结果仍在历史中的终端命令（`NC:infrastructure/ai/harness/turnDrivers/cattyMessageBuilder.ts` 的 `collectPreservedTerminalWriteFingerprints`），P§5.3.7 漏了这个条件。Metcatty 每步单独请求，之前的结果本来就在历史里 | **不做写回放**。改为：413 重试时，若本轮已完成的写操作被裁剪或删除，在重注入消息里列出 `Writes already completed this turn:`，每行写工具名、脱敏后的命令或摘要、退出码或状态。模型再次发出相同命令时照常执行和审批 | 6.2 |
| C20 | **附件没有区分显示内容和发送内容**：文本附件拼进正文后，`mirror`（`AIAgentRuntime.swift:465`）会把拼接后的正文存成用户消息，气泡显示整个文件，之后每轮重发。`send`、`mirror`、`undoLastTurn` 都在 6.2 的主文件里，6.3 改不了 | 6.0 预留：① `+Attachments.swift` 的 `buildOutgoing(text:attachments:session:) -> OutgoingUserMessage {displayText, wireText, wireAttachments, attachments}`，桩原样返回文字；② `Run.pendingUserMessage`，`send` 在调用 `engine.send` 前设置，`mirror(.user)` 用它的 `displayText` 和 `attachments` 建消息，然后清空，`engine.send` 返回 false 时也清空；③ `runtime.send` 和 `engine.send` 的空文本检查改为“文字和附件都为空才拒绝”；④ 无提供商分支同样保存附件；⑤ 标题在文字为空时用第一个附件的文件名；⑥ `undoLastTurn` 返回 `UndoneTurn {text, attachments}`，调用处把两者都放回草稿，撤销不删附件文件。6.3 还要让 `wireHistory` 保留只有附件的用户消息（现在 `AIChatModels.swift:314` 会跳过空文本） | 6.0 接口；6.3 实现 |
| C21 | **凭据脱敏太晚**：聊天 0.7 s 后落盘，处理器却可能还在等同一步里前一个工具的审批，明文会留在磁盘上。`vault_hosts_import` 的 `text` 和分组 `defaults.directProxy` 也可能含密码，D1 没有覆盖 | D1 选 a 时：① Core 新建纯函数 `AIToolArgumentRedaction.persisted(toolName:arguments:) -> String`，`mirror(.assistant)` 建 `AIToolCallState` 时调用，明文不进聊天记录；处理器仍使用引擎传入的原始 `call`。② 覆盖 `vault_hosts_create`（要解析 `hosts` 里嵌套的 JSON 字符串）、`vault_hosts_update`、`vault_hosts_import`（`text` 整体换成 `[REDACTED: import text, N chars]`）、`vault_groups_create/update`。③ 这些工具的参数解析失败时，整体换成 `{"redacted":true}`。④ 处理器拒绝值为 `[REDACTED]` 的密码或口令，防止模型把回放里的占位文本当成新密码写入。⑤ 不再建 `+ToolArgs.swift` 和 `overridePersistedArguments`。用户自己在聊天正文里输入的密码不在此范围，仍靠 D8 的 0600 | 6.0；6.5 |
| C22 | **摘要缓存和预热容易失效**：P§5.3.1 先裁剪（第 3 步）再算摘要指纹（第 5 步），裁剪会改变前缀 | ① 切点、摘要指纹都用**裁剪前**（第 0 步之后）的消息计算。② 裁剪规则 R1–R4 只替换内容，不增删消息，保证下标对应。③ 先查摘要缓存，命中时直接替换前缀；裁剪只作用于剩余消息，以及未命中时的摘要输入 | 6.2 |
| C23 | **隐私还原不完整**：P§3.3 的 `restoreCompletion` 只处理正文和工具参数。`mirror` 会用未还原的思考内容覆盖界面文字（`:481`）；断流时的 `AIStreamFailure.partial` 也没有还原。重启后映射表已换，config epoch 却没变，旧的签名推理仍会回放 | ① `mirror` 里的思考文字经 `restoreTextFromModel`；`reasoningContent`、`extraFields` 宽松还原后保存，发送时重新替换；带签名或加密的推理保持原样，只还原显示文字。② `complete` 闭包（含 413 重试）捕获 `AIStreamFailure` 时先还原 `partial` 再抛出。③ 回放来源改用**会话 nonce**：`AIRequestTarget` 加 `privacyNonce: String?`，非 nil 时拼进 `replaySource`；由 `+Privacy.swift` 的 `prepareClient(&client, run:)` 在每次请求前设置。④ `AIReplay.filter` 发现只有 nonce 不同时，只丢签名或加密的推理，**保留 `reasoningContent`**，否则 DeepSeek 思考 + 工具的历史可能报 400（D-02）。⑤ 生效时机统一为**下一次请求**：`protectForModel` 每次比较 config epoch，变化就换新会话；P§3.3“下一轮重建”作废 | 6.0 接口；6.1 实现 |
| C24 | **联网工具会重踩 QUIC 卡死**：T§2.4 让 `url_fetch` 自建 `URLSession`。`AIHTTPTransport` 是草稿之后加入的，用来避免部分网络上 HTTP/3 请求卡死 | `url_fetch`、`web_search` 都通过 `AIHTTPTransport` 发请求，新增一个 30 s 超时的实例，重定向检查用它的 `delegate` 参数。已知限制：`198.18.0.0/15` 属保留段会被拒绝，使用 fake-ip 代理时域名会解析到这里，错误文案要说明原因 | 6.8 |
| C25 | **缺少代码审查**：阶段 5 在自动检查全部通过后，两轮审查仍各查出多项高优先级问题 | ① 6.4.9 和 6.9 各加一次只读代码审查，由没有参与编写的子代理执行，重点看权限、隐私、凭据落盘、停止与竞态、内存能否释放。② 高优先级问题修完并补上断言后才能继续。③ 波次 1 的 GUI 项在 6.4.9 核对，不推迟到 6.9 | 6.4.9、6.9 |
| C26 | **自测缺少终端会话**：现有自测的作用域指向不存在的标签页，主机模式和窗格隔离都测不了。P§5.6 的 4000 token 窗口也不可行，系统提示和工具定义就已超出 | ① 6.0 从 `panelScope()` 拆出 `scope(for: WorkspaceTab)`。② `S6Helpers` 加 `makeLocalTab(hosts:start:)`，用 `LocalSession(host:)` 和 `WorkspaceTab(root:focused:)` 建标签页（先例：`AIExecSelfTest.swift:157`），作用域取自 ①，不写死类型。需要启动 shell 时沿用执行层自测的历史隔离。③ 压缩类自测的窗口按“当前基线估算 + 余量”动态计算，不写固定值 | 6.0；6.1、6.2 使用 |
| C27 | **发布包没有去符号**：31.9 MB 中约 19 MB 是符号表（`scripts/bundle.sh:55` 直接复制构建产物） | ① release 构建加 `-Xswiftc -Osize -Xlinker -no_exported_symbols`，签名前执行 `strip -rSTx`；debug 构建不变。② 未去符号的二进制另存到 `build/symbols/`，用于还原崩溃日志，不放进 .app。③ 验证瘦身版能启动、SSH 能连接、终端大量输出时没有明显变慢；如果 `-Osize` 影响终端速度，只保留 strip。④ 图标 1024 px 那张换成压缩过的图片（需要用户确认画质）。CI 也调用这个脚本（`.github/workflows/` 中的 `scripts/bundle.sh release`），自动生效 | 6.R |
| C28 | **打开过的会话永远不释放**：`AIChatStore.sessions` 和 `AIAgentRuntime.runs` 只在删除会话时清理；引擎在回合结束后还保留一份完整历史，而下次发送前本来就会重建 | ① 回合结束后清空引擎历史（`replaceHistory([])`），撤销、压缩、用量环都改读持久化消息。② 会话切走后，保留最近 2 个，其余连同 `Run` 一起释放。③ 正在显示、运行中、等待审批、有后台作业、正在压缩或生成标题、有未保存改动的会话**不能释放**。④ 释放不等于删除，不能调用 `forget`，否则会删掉输出句柄。⑤ 当前显示的会话必须始终在内存中，否则 `send` 会误建新会话（`AIAgentRuntime.swift:230`）。⑥ 自测第 10 项用 `store.sessions` 计数，要改为按会话文件计数 | 6.R |
| C29 | **命令输出在内存里留多份**：`card.output` 保存未截断的原文（单条命令最多约 2 MiB），随会话常驻，每次保存都重新编码；`ToolOutputStore` 全局上限 3 200 万字符 | ① `card.output` 只保留 64 KB（头 16 KB + 尾 48 KB），界面注明已截断；`AIAgentTools.swift:313` 和 `P1ToolHandlers.swift:906` 共用一个 Core 函数。② `ToolOutputStore` 上限改为：单句柄 100 万字符、单会话 200 万、全局 800 万；有意小于 Netcatty。③ 系统内存紧张时（`DispatchSource.makeMemoryPressureSource`），清空可重建的缓存，并释放不显示的会话。输出句柄不能重建，只在 critical 级别清除 | 6.R |
| C30 | **P§5.3.5 预热和 P§5.3.6 归档代价高**：归档把整段对话再存一份到内存，单份最多 400 万字符；预热会在后台多发一次模型请求 | 两项都不做（D22 已定）。① 不建归档句柄，摘要后也不附归档提示；原始消息仍在聊天文件里。② 摘要失败的退路改为“保留最近 10 条 + 失败提示”，不带句柄。③ 句柄提示只列工具输出句柄，不含归档句柄 | 6.2 |
| C31 | **附件可能瞬间占用大量内存**：20 MiB 图片转成 base64 约 27 MB，再拼进 JSON 请求体，峰值是原图的数倍 | ① 图片发送前用 ImageIO 缩小到最长边 2048 px，单张发送数据 ≤ 5 MB，一条消息合计 ≤ 10 MB；PDF ≤ 10 MB。超出时退化为“不内联”。② 缩略图用 `CGImageSourceCreateThumbnailAtIndex` 直接生成小图，不解码原图。③ `AIWireAttachment` 只在本轮存在，回合结束随引擎历史一起释放。④ `read_attachment` 先查文件大小再读取 | 6.3；6.8 |
| C32 | **草稿里的缓存只限条数，不限大小** | ① 代码高亮：LRU 32 条，且源码合计 ≤ 512 KB；会话释放时清空。② 拼音搜索：不做缓存，扫描时计算，逐个会话用 `autoreleasepool` 包住。③ 隐私映射表：每会话 10 000 条 / 2 MB（原为 8 MB）；已替换消息的缓存合计 ≤ 2 MB，回合结束清空。④ `url_fetch` 响应体上限 2 MB（原为 5 MB）。⑤ 新功能的对象都在首次使用时创建，应用启动时不创建 | 6.1、6.4、6.8 |

---

## 3.0 批次 6.R：资源基线与瘦身（阶段 6 第一个批次）

放在最前面，是因为它不依赖新功能和待决定事项，做完就能减小程序和内存，之后的批次也有了比较基准。它会改变行为，所以不并入“行为不变”的 6.0。

1. 先请用户用现有构建测一次内存基线（第 1.5 节的两种场景），记入 `docs/ai/stage6/reports/6.R.md`；
2. 实施 C27、C28、C29。滚动缓冲默认值保持 10 000 行（D21）；
3. 自测新增：打开 20 个会话后内存中 ≤ 3 个；被释放的会话重新打开后内容一致；运行中、待审批、有后台作业的会话不被释放；`card.output` 和 `ToolOutputStore` 不超过上限；
4. 重新测量体积和内存，写出前后对比；
5. 退出条件：第 1.4 节适用的各项（第 4 条除外，本批次的文件见下），以及用户确认瘦身版能启动、能连接 SSH、终端大量输出时没有明显变慢。

本批次修改的文件：`scripts/bundle.sh`、`AIChatStore.swift`、`AIAgentRuntime.swift`、`AIAgentTools.swift`（只改输出截断）、`P1ToolHandlers.swift`（只改输出截断）、`ToolResultFitting.swift`、`AIChatSelfTest.swift`、新增的输出截断函数及其 core-checks、zh-Hans 的“已截断”文案。完成后全部交给 6.0，再按第 2.1 节分配。

**对 6.0 的影响**：本文引用的源码行号来自 6.R 之前的版本，6.0 开工时要按函数名重新定位。6.0 所说的“与阶段 5 相同”一律指“与 6.R 完成后相同”，测试项数也以 6.R 报告为准。

---

## 3. 6.0 合并骨架清单

原则：**只加扩展点、搬代码，不改行为**。完成后应用的可见行为、请求体、持久化格式都与 6.R 完成后完全相同。

开工前（建议）：如果没有 git，先把要剪切的文件原样复制到 `/tmp/metcatty-6.0-orig/`（只复制，不删除），最后用 `diff` 核对被搬走的函数体逐字一致。如果 D10 选了 worktree，就用 `git diff --color-moved` 审查。

### 3.1 Core

| # | 文件 | 动作 | “行为不变”的验证 |
|---|---|---|---|
| S1 | `Sources/MetcattyCore/AI/CattyTools.swift` | `all = p0 + p1 + p2`；`static func available(webSearchReady: Bool) -> [AgentToolSpec]`（为 false 时去掉名为 `web_search` 的项）；`ToolArguments.bool(_:)`（接受 `true/false/"true"/"false"/"1"/"0"`，T§2.0） | `p2` 为空，所以 `all.count` 仍是 29；`AIExecChecks.swift:387-388` 通过 |
| S2 | 新建 `AI/CattyToolsP2.swift`、`CattyToolsP2Vault.swift`、`CattyToolsP2Snippets.swift`、`CattyToolsP2Transfer.swift`、`CattyToolsP2Harness.swift` | `p2 = p2Vault + p2SnippetsPortForward + p2TransferRecover + p2HarnessAttachments`，4 个空数组 | 同上 |
| S3 | 新建 `AI/WebSearchConfig.swift` | P§6.3 的完整类型（`WebSearchProviderId`、`WebSearchPreset`、`WebSearchConfig`、`isReady`、`effectiveApiHost`、`effectiveMaxResults`），预设照 `NC:infrastructure/ai/types.ts:405-435` | 没有引用方 |
| S4 | 新建 `AI/AIChatAttachment.swift` | P§10 的完整类型：`AIChatAttachment {id, filename, mediaType, filePath?, sizeBytes?, terminalSelection?, lineCount?, previewText?, inlineText?}`、`AIWireAttachment {mediaType, filename?, data}` | 没有引用方 |
| S5 | `SecretStore.swift` | `case webSearchKey(providerId: String)`，account 为 `ai.webSearch.<providerId>.apiKey` | 现有 account 不变 |
| S6 | `Models.swift` | `Host.aiMode: AIPermissionMode?`：CodingKey、宽松解码（`auto` 和未知值得到 nil）、`init` 默认参数 nil（裁定 C3） | 现有 vault 相关 core-checks 通过；nil 不编码，旧 `vault.json` 读入再写出后内容不变 |
| S7 | `AIClient.swift` | `AIMessage.attachments: [AIWireAttachment]?`，不参与现有编码 | AIWire 快照断言不变 |
| S8 | `AI/AIAgentEngine.swift` | `send(_ text:, attachments: [AIWireAttachment] = [])`，透传到本轮 user 消息 | 现有调用点不变 |
| S9 | `AI/AIChatModels.swift` | 第 8–40 行（Scope）原样剪到新建的 `AI/AIChatScope.swift`；`AIChatMessage.attachments: [AIChatAttachment]?`、`AIChatSession.usedPrivacy: Bool?`（`decodeIfPresent`，nil 不编码） | 旧聊天 JSON 解码后再编码内容不变（AIChat 存储组断言） |
| S10 | `AI/AIQuickMessages.swift` | `AISlashCommand.systemEntries`：把 `AIComposer.swift:34-38` 的硬编码表搬到 Core（compact / stop / rename） | 选择器显示的条目不变 |
| S11 | `AI/ToolResultFitting.swift` | `fit`、`fitTerminalOutput`、`ToolOutputStore.read` 都加 `redact: Bool = true`（C18） | 默认值保持现有行为 |
| S12 | `AI/CattyReasoning.swift` | `enum WireReasoning`、`wireEffort(provider:model:resolved:)` 桩（原样返回现有 effort） | codec 输出不变 |
| S13 | 新建 `AI/AIPrivacy.swift` | `AIPrivacyConfig`、`AIPrivacySession`（`protect` 原样返回）、`AIPrivacyError` 空壳 | 没有调用方会改变数据 |
| S14 | 新建 `AI/AIHistorySearchMatcher.swift` | `matches(text, query)` 桩 = 现在的小写包含 | 历史搜索结果不变 |
| S15 | 新建 `AI/AIToolArgumentRedaction.swift`（D1 选 a） | `persisted(toolName:arguments:)` 完整实现（C21） | 只处理 P2 的 Vault 工具名，现有 29 个工具的参数原样返回 |

### 3.2 App

| # | 文件 | 动作 | “行为不变”的验证 |
|---|---|---|---|
| R1 | `AI/Runtime/AIAgentRuntime.swift` | ① `Run`（`:29`）加 `let context = AIRunContextState()`、`var privacy: AIPrivacySession?`、`var pendingUserMessage: OutgoingUserMessage?`；② `engine.complete`（`:362-382`）改为调用 `prepareClient` → `protectForModel` → `client.complete(onEvent: restoringSink)` → `restoreCompletion`，413 分支调用 `retryAfter413`（桩里原样放现有的 `emergencyCompress` 重试逻辑）；③ `:288` 改为 `CattyTools.available(webSearchReady: app.aiSettings.webSearch.isReady).map(\.wireSpec)`（工具开关关闭时仍传 `[]`）；④ `send(_:attachments:scope:)`，保留旧签名作为便捷重载，并按 C20 接入 `buildOutgoing`、`pendingUserMessage`、空文本检查和 `undoLastTurn` 的新返回值；`AIStreamFailure` 先经 `restoreCompletion` 再抛出（C23）；⑤ `forget`（`:159`）末尾调用 `chatDidForget(id)`；⑥ `mirror`（`:465`）末尾调用 `contextDidAppend(message, session:, run:)`，思考文字经 `restoreTextFromModel`（C23），工具参数经 `AIToolArgumentRedaction.persisted`（C21）；⑦ `summarizeHistory`、`generateTitle` 预埋 `protectTextForModel` / `restoreTextFromModel`；⑧ 第 93–150 行（作用域）剪到 `+Scope.swift`，第 589–756 行（上下文，含 `:600`、`:623` 的 `available` 改动）剪到 `+Context.swift` | 自测 31 项全过；假端点日志里请求体 tools 仍是 29 个；`git diff` 或 `diff` 显示只有搬移和桩调用 |
| R2 | 新建 `AI/Runtime/AIAgentRuntime+Scope.swift`、`+Context.swift`、`+Prompt.swift`、`+Permission.swift`、`+Privacy.swift`、`+Slash.swift`、`+Attachments.swift`、`AIRunContextState.swift` | `+Prompt`：从 `AIAgentTools.swift:64-71` 搬来 `systemPrompt(for:)`，调用 `scopeDescriptor(for:)`（桩返回现在的 `.terminal` 描述）、`permissionOverrides(for:)`（桩返回空）、`webSearchEnabled: app.aiSettings.webSearch.isReady`；`+Scope`：拆出 `scope(for: WorkspaceTab)`（C26）；`+Permission`：`effectivePermissionMode(hostId:)`、`effectivePermissionMode(hostIds:)` 桩返回全局模式；`+Privacy`：钩子原样返回，`prepareClient` 不做修改，`redactToolResults` 为 true，`privacyArgumentError` 和 `postApprovalRecheck` 返回 nil；`+Slash`：搬来 `AIComposer.execute` 的逻辑，入口为 `perform(_:scope:session:draft:)`；`+Attachments`：`cleanupAttachments` 空实现，`buildOutgoing` 原样返回文字 | system prompt 文本逐字不变（core-checks 的 prompt 结构断言 + 自测请求体对比） |
| R3 | `AI/AIAgentTools.swift` | `:214`、`:357` 改为 `effectivePermissionMode(...)`；`fit`、`fitTerminalOutput`、`readStoredOutput`、`executeResultJSON` 的错误文本都按 `redactToolResults` 处理；`:86` 之后加 `if let p2 = await handleP2(call, args: args, ctx: ctx) { return p2.jsonString }`；`scopeSessions`（`:25`）改为调用 `+Scope` 的 `sessions(for:)`；加入裁定 C4 的接入点（含 `evaluateTool` 的 `modeHostIds`）；`systemPrompt(for:)` 搬走。**之后冻结** | 自测里 observer / confirm / auto 三种模式的已有场景结果不变 |
| R4 | 新建 `AI/Tools/P2ToolHandlers.swift` + 4 个处理器桩 | `handleP2` 依次调用 `handleP2Vault`、`handleP2Snippets`、`handleP2Transfer`、`handleP2Harness`，第一个非 nil 的结果胜出；4 个桩都返回 nil | 没有 P2 工具，不会被调用 |
| R5 | `AI/Tools/P1ToolHandlers.swift` | 13 个 helper 从 `private` 改为 internal（行号见 2.1 表），不改逻辑 | 编译通过即可 |
| R6 | `AI/Model/AISettingsStore.swift` + 新建 `AIWebSearchSettings.swift`、`AIPrivacySettings.swift` | `Keys` 改为 internal 的 `AISettingsKeys`，`write` 改为 internal；`@ObservationIgnored let webSearch: AIWebSearchSettings`、`let privacy: AIPrivacySettings`（同一套 defaults / secrets / persist，裁定 C16）；子对象桩：`config = nil`、`isReady = false`、`hasKey` 恒为 false、`apiKey(for:)` 返回 nil；隐私配置默认关闭 | 设置页显示和存储键不变 |
| R7 | `AI/Model/AIChatState.swift` | `AIComposerDraft.attachments`（裁定 C7） | 不显示 |
| R8 | `AI/Model/AIChatStore.swift` | `searchChats` 改为调用 `AIHistorySearchMatcher.matches` | 历史搜索结果不变 |
| R9 | `AI/Composer/AIComposer.swift` | 系统命令表改读 Core；`execute` 改为委托 `app.ai.perform`；`PermissionModeChip`（`:422`）剪到 `AIComposerPermissionChip.swift`；`ModelPickerChip`、`ThinkingChip`（`:480`）、`ContextUsageRing` 剪到 `AIComposerChips.swift`；输入框上方放 `AIComposerAttachmentStrip(draft:)`（桩返回 `EmptyView()`） | `/compact`、`/stop`、`/rename` 自测与核对项不变 |
| R10 | `AI/Messages/AIMessageViews.swift` + 新建 `AIAttachmentViews.swift` | 用户气泡调用 `AIUserAttachmentStrip(message:)`（桩返回 `EmptyView()`） | 不显示 |
| R11 | `App/Settings/AISettingsTab.swift` + 新建 `AISettingsChatPage.swift`、`AISettingsSecurityPage.swift`、`AISettingsPrivacySection.swift`、`AISettingsWebSearchPage.swift` | 聊天页、安全页（含两个 sheet）原样剪出；`Page`（`AISettingsTab.swift:9`）加 `.webSearch`，侧栏项受 `AISettingsWebSearchPage.isAvailable` 控制（桩值 false）；聊天页末尾放 `AIPrivacySection()` 桩（返回 `EmptyView()`）。**之后冻结** | 设置页外观不变（6.0.5 由用户核对） |
| R12 | `Resources/Localization/zh-Hans.lproj/Localizable.strings` | 文件末尾加 8 个分段注释：`/* === Stage 6 · 6.1 Permission & Privacy === */` … `/* === Stage 6 · 6.8 Harness === */` | `plutil -lint` 通过 |
| R13 | `Tests/CoreChecks/main.swift` + 8 个新建的 `AIStage6<X>Checks.swift` | 在 `main.swift:944` 后注册 8 个同步入口，在 `:948` 后注册 8 个异步入口，函数都是空的 | core-checks 通过数与 6.R 完成后一致 |
| R14 | `AI/Runtime/AIChatSelfTest.swift` + 新建 `AIChatSelfTest+S6Helpers.swift` 和 8 个 `AIChatSelfTest+S6<X>.swift` | `run()` 末尾（`finish()` 之前）调用 `await runStage6()`；helper 里提供 `callTool(_ name:, args:, approve: Bool) async -> String`（发送 `CALL {...}`，经 `run.approvals` 自动批准或拒绝，返回工具结果文本）、`readEchoLog()` 和 `makeLocalTab(hosts:start:)`（C26）；全部放在 `#if DEBUG` 里 | 自测项数与 6.R 完成后一致 |
| R15 | `scripts/ai-fake-endpoint.py` | 新增场景：`calltool`（最后一条 user 消息以 `CALL ` 开头时发出指定工具调用，收到结果后回答 `RESULT: <前 2000 字>`，T§4.2）；`GET /<scenario>/search`（返回 SearXNG 格式 JSON，T§5.2）；`echo`（把请求体写入日志，P§3.5）；`toolarge413`（第一次返回 413，P§5.6）；`script`（按请求序号返回预设回复）；`vision`（回显 user content 的部件类型，P§7.3） | 现有 13 个 e2e 场景和自测不变 |
| R16 | `AI/Panel/AIPanelViews.swift` | `undoLastTurn` 调用处改用 `UndoneTurn`，附件一并放回草稿（C20） | 没有附件时与现在一致 |

### 3.3 6.0 验收

- 1.4 节的通用退出条件；
- 6.R 完成后已有的 core-checks、e2e 场景、自测项全部通过且没有减少；6.0 只在 `AIStage6ScaffoldChecks.swift` 新增断言：`redact:` 默认值保持现状、`SecretRedactor` 重复执行结果不变、C21 的全部工具（含嵌套 JSON 和解析失败）、`usedPrivacy` 旧数据解码；
- 被搬走的函数体逐字一致（用 `/tmp/metcatty-6.0-orig/` 的副本 `diff`，或 `git diff --color-moved`）；
- 新增的空入口都被调用到（在空函数里临时打一行日志，确认后删掉这行）；
- 写 `docs/ai/stage6/reports/6.0.md`，列出所有钩子的签名，作为波次 1 的接口说明。

---

## 4. 6.0.5 检查点：用户核对阶段 5 GUI

6.0 只是机械拆分，正好用来确认拆分没有改变界面行为（P§8 #1）。请用户在 6.0 构建出的应用上逐项点一遍（来自 `docs/ai/PROGRESS.md:54`）：

1. 审批卡片“始终允许…”菜单（此主机 / 所有主机）；
2. confirm 红卡上 ⌘↩ 不生效，必须点击并二次确认；
3. 输入框底栏权限芯片、思考芯片（6.0 刚把它们搬到新文件）；
4. 设置页“安全”子页（6.0 刚把它搬到新文件）：权限模式、上限、内置规则开关、自定义规则、许可记忆表；
5. 快捷消息弹层（↑↓ / Enter / Esc）和 `/compact`、`/stop`、`/rename`（6.0 刚把执行逻辑搬到 `+Slash.swift`）；
6. 会话导出（Markdown / JSON / 纯文本）保存面板；
7. 撤销上一轮；
8. 上下文用量环的颜色和 tooltip；
9. 历史抽屉搜索（6.0 刚换成 matcher 桩）；
10. 后台作业卡片。

发现问题时：如果是 6.0 引入的，由 6.0 修复后再进入波次 1；如果是阶段 5 原有的问题，记入 6.9 的修复清单，不阻塞波次 1。

---

## 5. 各批次

各批次共用的回归命令见 1.4 节，下表不再重复。“条目”一栏只链接草稿章节。

### 5.1 批次 6.1 权限与隐私（波次 1）

| 项 | 内容 |
|---|---|
| 目标 | 主机级 `aiMode`（只能收紧）真正生效；授权规则与 Netcatty 规则文件互通；可逆假名隐私模式和设置；Permission 段的主机覆盖说明 |
| 条目 | P§1（aiMode：门禁、编辑界面、芯片小锁、审批卡片“主机设置”行、导入保留）；P§2（`PermissionGrantsInterop`、修复 `PermissionGrant.encode` 不写 `sessionPattern` 的缺陷、导入导出界面）；P§3（`AIPrivacy` 完整实现、三个钩子、epoch 复检、fail-closed、设置区块；以 C18、C23 为准）；C17 的 `effectivePermissionMode(hostIds:)`；T§6 U-T15（vault 写工具参数默认折叠）；D8 同意时：聊天文件 0600、附件目录 0700 |
| 独占文件 | `Models.swift`（Host 段）、`NetcattyImporter.swift`、`AI/PermissionGrants.swift`、`AI/PermissionGrantsInterop.swift`、`AI/AIPrivacy.swift`、`AI/SecretRedactor.swift`、`AI/CattySystemPrompt.swift`、`AI/Wire/AIStreamEvent.swift`、`AI/Wire/AIStreaming.swift`、`AI/ProviderConfig.swift`（只改 `AIRequestTarget`）、`AI/Wire/AIStreamAccumulator.swift`（只改 `AIReplay.filter`）、`AI/AIChatPersistence.swift`（D8）、`AIAgentRuntime+Prompt/+Permission/+Privacy.swift`、`AIComposerPermissionChip.swift`、`AIToolCallViews.swift`、`AISettingsSecurityPage.swift`、`AISettingsPrivacySection.swift`、`AIPrivacySettings.swift`、`AISettingsStore+Grants.swift`、`Vault/HostEditor.swift`、`App/AppModel.swift`（只改 `importNetcatty`）、`AIStage6PermissionChecks.swift`、`AIChatSelfTest+S6Permission.swift`、zh-Hans 的 6.1 段 |
| 依赖 | 6.0。`AIWireAttachment` 类型已由 6.0 建好（`protect` 遇到图片或 PDF 时 fail-closed），不依赖 6.3 |
| core-checks | P§1.6 六条（aiMode 解码与编码、3×3 生效模式表、导入置 nil、`preserveLocalAIModes`、prompt 覆盖段与静态前缀哈希不变）；P§2.6 十一条（argsPattern 整条跳过、`*` 能力跳过、`host:` 为空跳过、正则识别与 ReDoS、非命令能力带命令模式跳过、未知能力保留、导出有 `sessionPattern`、往返不变、merge 去重、非数组报错）；D7 选“拒绝”时加一条高危前缀规则被拒；P§3.5 八条（占位符复用、规则往返、私网 IP 开关与 CIDR、严格与宽松还原、逐字符流式还原、上限、图片 fail-closed、替换结果不再扫描）；`redact:false` 时三个入口都不打码；`usedPrivacy` 聊天在关闭后，请求里的正文、参数、结果都已打码；只有 nonce 不同时丢签名推理、保留 `reasoningContent`；多主机取最严格模式 |
| 自测 | `hostObserverBlocksWrite`、`hostConfirmOverridesAuto`、`grantDoesNotBypassObserver`、`privacyRoundTrip`（用 `echo` 场景断言请求体里没有原文、有 `[NC_`）、`privacyUnknownToken`、`privacyFailClosed`（请求数为 0）、`privacyEpochChange`、`privacyOffRedactsHistory`、`privacyTerminalExecute`（终端输出以占位符发出，不是 `[REDACTED]`）、`privacyThinkingAndPartialRestored`（界面和存储里没有 `[NC_`） |
| GUI | 主机编辑页“Catty Agent”分节三个选项和说明（全局为 observer 时文字变化）；芯片小锁和 tooltip；审批卡片“主机设置”行；规则导出后在 Netcatty 中导入（用户在 Netcatty 上手动核对一次）；导入确认框三个按钮和报告；inactive 行灰色；隐私卡片摘要、sheet 逐行标红、“应用”后下一次请求生效；关闭隐私时的确认框；fail-closed 错误框文案 |
| 规模 | L |
| 风险 | 流式还原的切分（256 字符尾巴）；占位符被模型改写导致工具参数还原失败（设计上返回错误、不执行）；带签名的推理回放（按 nonce 判断，C23）；隐私开启后工具结果不再打码，聊天 JSON 里是原文（D8）；`HostEditor.swift` 是非 AI 文件，改动只限新增一个分节 |

### 5.2 批次 6.2 作用域与上下文（波次 1）

| 项 | 内容 |
|---|---|
| 目标 | workspace / terminal / global 三种作用域定稿，`/chats`、`/rebind`、提示条、hostIds 续接；上下文 P2 全部（裁剪、守卫、SessionState 重注入、413 按轮重试；不做写回放、两阶段预热和对话归档，C19、C30） |
| 条目 | P§4（类型映射、旧数据 schema 迁移、rank 补全、全局作用域、`/chats` 与 `/rebind`、提示条、hostIds 续接）；P§5（流水线 0–9、四条裁剪规则、预算守卫、SessionState、413；以 C19、C22、C30 为准）；P§8 #5（作业记录进入 SessionState，重启后不持久化）、#6（提示条） |
| 独占文件 | `AIAgentRuntime.swift`（主文件）、`+Scope.swift`、`+Context.swift`、`+Slash.swift`、`AIRunContextState.swift`、`AI/AIChatScope.swift`、`AI/AIChatsListing.swift`、`AI/AIQuickMessages.swift`、`AI/AIContextBudget.swift`、`AI/AIStaleContextPruner.swift`、`AI/AISessionState.swift`、`AI/ToolResultFitting.swift`、`AI/Model/AIChatStore.swift`、`AI/Panel/AIPanelViews.swift`、`AI/AIAgentPanel.swift`、`AISettingsChatPage.swift`（原则上不改）、`AIStage6ContextChecks.swift`、`AIChatSelfTest+S6Context.swift`、zh-Hans 的 6.2 段 |
| 依赖 | 6.0。重注入消息里的 `Permission mode:` 行调用 6.1 的 `permissionOverrides(for:)`，6.0 已有桩；视觉 token 计数读 `AIMessage.attachments`（6.0 已有字段） |
| core-checks | P§4.5 六条（旧 JSON 迁移为 workspace、rank 7 条、斜杠解析、`AIChatsListing` 文本与 `NC:components/ai/aiChatsListing.test.ts` 一致、rebind 解析、名为 `chats` 的快捷消息保留但被隐藏）；P§5.6 十条（四条规则正反例、只读工具名判定、守卫三档、句柄提示在尾部、重注入格式、413 后列出本轮已完成的写操作（C19）、裁剪前后摘要指纹不变且消息数不变（C22）、413 按轮计数、Anthropic 尾部 user 合并）；图片视觉 token（每张 1200 / 600） |
| 自测 | `globalScopeNoSessions`、`rebindStopsRunning`、`paneScopeIsolation`、`stalePruneUnderPressure`、`summaryFailFallback`、`retry413Once`（`toolarge413` 场景）、`writesListedAfter413`（重发相同命令会再次执行）、`summaryCachedAcrossSteps`（同一轮多步只请求一次摘要）（`script` 场景）。窗口大小按 C26 动态计算 |
| GUI | 标签页 / 窗格切换控件（只在 2 个以上窗格时出现）；`/chats` 提示条的滚动、关闭和读屏播报；`/rebind` 后面板切换；没有终端时的空状态文案；“继续与 <主机> 的上次对话”按钮；长会话不卡顿；压缩中执行 `/stop` |
| 规模 | L+（最大批次。额度紧时可以拆成 6.2a 作用域、6.2b 上下文两个子代理串行，文件不重叠：6.2a 拿 `+Scope/+Slash/AIChatScope/AIChatsListing/AIQuickMessages/AIChatStore/AIPanelViews/AIAgentPanel`，6.2b 拿 `+Context/AIRunContextState/AIContextBudget/AIStaleContextPruner/AISessionState/ToolResultFitting`；主文件 `AIAgentRuntime.swift` 归 6.2a） |
| 风险 | 作用域迁移让旧会话全部悬空（本来就因为标签页 id 每次启动都变而悬空，P§4.3）；413 网关先返回 200 再在流中报错（`discardEmptyPlaceholder` 兜底，P§11 #7） |

### 5.3 批次 6.3 设置·网络搜索·附件（波次 1）

| 项 | 内容 |
|---|---|
| 目标 | 网络搜索设置页（6 个提供商、按提供商存 Key、`isReady`）；附件的添加、存储、显示、四种协议编码和历史回放占位；终端选区快捷入口 |
| 条目 | P§6（设置键、读取接口、设置页控件）；P§7.3（入口、拖入、粘贴、存储、20 MiB 上限、芯片、QuickLook、视觉警告、发送形状、四个 codec、历史回放占位）；P§7.4（只做右键菜单，D22）；附件大小以 C31 为准；P§9.3 codec 冲突说明（在 codec 中调用 `wireEffort`） |
| 独占文件 | `AI/WebSearchConfig.swift`、`AI/AIChatAttachment.swift`、`SecretStore.swift`、`AIClient.swift`、`AI/AIAgentEngine.swift`、`AI/AIChatModels.swift`、4 个 codec、`AI/Model/AIChatState.swift`、`AI/Model/AIWebSearchSettings.swift`、`AISettingsWebSearchPage.swift`、`AI/Composer/AIComposer.swift`、`ComposerTextView.swift`、`AIComposerAttachmentStrip.swift`、`AIComposerDraft+Attachments.swift`、`Messages/AIAttachmentViews.swift`、`AIAgentRuntime+Attachments.swift`、`App/AppModel+Workspace.swift`（只加右键菜单项）、`AIStage6AttachmentChecks.swift`、`AIChatSelfTest+S6Attachment.swift`、zh-Hans 的 6.3 段 |
| 依赖 | 6.0。文本附件判定（`AIAttachmentReader.isText`）R1 原计划放在 6.8 的 `AIAttachments.swift`，但 6.3 发送时就要用。**裁定**：6.3 在 `AIChatAttachment.swift` 里实现 `AIChatAttachment.isTextLike(filename:mediaType:)`（规则照 `NC:electron/bridges/mcpServerBridge.cjs:1162-1175`），6.8 的 Reader 直接调用它，不再重复实现 |
| core-checks | P§6.4（`isReady` 真值表、配置解码回退与钳制、钥匙串 account）；`CattyTools.available` 过滤断言由 6.9 统一写，这里不重复；P§7.3 六条（四个 codec 的附件快照、无附件时请求体逐字节不变、历史占位、选区内联、超长转存、20 MiB 上限、旧聊天 JSON 解码）；持久化的用户消息只含显示文字、不含附件正文，只有附件的消息不会被 `wireHistory` 跳过（C20）；P§7.4 选区附件的文件名、preview、lineCount；`isTextLike` 表 |
| 自测 | `webSearchToolGating`（未就绪时请求体 tools 里没有 web_search；就绪后在 6.9 加入 web_search 时再断言“有”）、`imageAttachmentWire`（`vision` 场景）、`attachmentReplayPlaceholder`、`attachmentOnlyMessage`、`textAttachmentNotInBubble`、`undoRestoresAttachments`、`deleteChatRemovesAttachments` |
| GUI | 网络搜索子页全部控件（切换提供商时 Key 状态变化、SearXNG 隐藏 Key、失焦保存、状态行）；拖入、粘贴截图、“+”菜单；芯片移除、QuickLook；超过 20 MB 的提示；视觉警告条；终端右键“添加到 Catty Agent 对话” |
| 规模 | L |
| 风险 | PDF file part 在中转站的兼容性（D13）；`ComposerTextView.paste` 改动影响普通粘贴；SwiftTerm 选区坐标（P§11 #9，右键菜单保底）；附件的显示与发送分离按 C20 实现，不改主文件；草稿附件先放 `attachments/draft-<scopeKey 哈希>/`，发送时移动，要测异常退出后的残留 |

### 5.4 批次 6.4 界面细节与工具守卫（波次 1）

| 项 | 内容 |
|---|---|
| 目标 | 代码高亮、跳转导航、思考档位完整表和 off 映射、历史搜索拼音、netcatty-file 卡片、`terminal_poll` 监控限流 |
| 条目 | P§7.1、§7.2、§7.5（含 6 条差异，特别是 gpt-5.1+ 档位和 off 被原样发成 `reasoning_effort:"off"`）、§7.6、§7.7；P§8 #4（监控守卫）、#5 的未知 jobId 文案；P§8 #18 的 Responses `forceReasoning` 并入 §7.5 |
| 独占文件 | `AI/CattyReasoning.swift`、`AI/CodeHighlighter.swift`、`AI/AIChatJumpNav.swift`、`AI/AIHistorySearchMatcher.swift`、`AI/AIChatTextFileOffers.swift`、`AI/AIConversationExport.swift`、`AI/TerminalMonitorGuard.swift`、`AI/Markdown/MarkdownView.swift`、`AI/Messages/AIMessageViews.swift`、`AI/Composer/AIComposerChips.swift`、`AI/Tools/P1ToolHandlers.swift`、`AIStage6UIChecks.swift`、`AIChatSelfTest+S6UI.swift`、zh-Hans 的 6.4 段 |
| 依赖 | 6.0。**不改 codec**：只实现 `wireEffort`，由 6.3 在 codec 中调用（裁定 C12）。如果 6.3 先合并，6.4 合并后 off 映射自动生效；6.4.9 要跑一次 off 的请求体快照 |
| core-checks | 高亮各语言族与上限；跳转条目、截断、空消息标签；`NC:infrastructure/ai/cattyReasoning.test.ts` 约 40 个模型名样例的表驱动断言、off 在三种协议下的 `wireEffort` 结果；拼音 4 条（`bushu`、`bsfwq`、`fuwuqi`、全角、不使用缓存，C32）；netcatty-file 8 条与纯文本导出；监控守卫（令牌桶、抑制计数、30 s 停止、`isStreamingMonitorCommand` 正反例） |
| 自测 | `monitorPollThrottled`、`unknownJobAfterRestart` |
| GUI | 代码块深浅两种主题的颜色、流式结束后才上色、复制得到纯文本；跳转按钮（少于 3 条用户消息时不显示、跳到被“加载更早”隐藏的消息、流式中不被拉回底部）；思考芯片在 gpt-5.1、claude-opus-4.7、gemini-2.5-flash 下的档位和“关闭思考”；拼音搜索；文件卡片的预览、保存、用户取消时不提示 |
| 规模 | L |
| 风险 | 自研正则高亮的边界情况（未闭合字符串、超长行，设了 20 000 字符 / 1 000 行上限）；模型名样例与 Metcatty 自定义前缀的命名差异（P§11 #13）；`P1ToolHandlers.swift` 是波次 2 的 helper 来源，**不得改 13 个 helper 的签名** |

### 5.5 检查点 6.4.9：波次 1 合并

- 按 1.3 节的方式把 6.1–6.4 的独占文件合回主工作树，按段拼接 zh-Hans；
- 跑一遍全量回归，额外确认：①6.3 的 codec 加上 6.4 的 `wireEffort` 后，off 档在三种协议下的请求体符合 P§7.5；②6.1 的隐私钩子和 6.2 的流水线串起来后，`privacyRoundTrip` 和 `stalePruneUnderPressure` 同时通过；③设置页的网络搜索和隐私入口已经出现；
- 运行 `scripts/bundle.sh`；
- 做一次只读代码审查（C25），高优先级问题修完并补断言；
- 汇总 6.1–6.4 报告里的 GUI 项，请用户在波次 2 开始前集中核对，不推迟到 6.9；
- 在看板上发布“波次 1 已合并”，并列出波次 2 可用的接口：`effectivePermissionMode(hostId:)`、`effectivePermissionMode(hostIds:)`、`evaluateTool` 的 `modeHostIds`、`app.aiSettings.webSearch.{config, hasKey, apiKey(for:), isReady}`、`AIChatAttachment.isTextLike`、`run.privacy`、隐私开启状态的读取方法。

### 5.6 批次 6.5 Vault 工具 11 个（波次 2）

| 项 | 内容 |
|---|---|
| 目标 | `vault_hosts_create/update/delete/import`、`host_notes_get/set`、`vault_identities_list`、`vault_groups_list/create/update/delete` |
| 条目 | T§1（规格行号）、T§2.0（通用约定）、T§2.1（逐工具映射）、T§3（门禁表：删除、导入、删组强制审批；带凭据或超过 5 台的创建、涉及凭据或身份的更新强制审批；**主机更新和分组写工具以 C17 为准**）；`aiMode` 白名单排除（T§3 说明、看板 #3/#4） |
| 独占文件 | `VaultStore.swift`（`addHosts`、`upsertGroupConfig`、`deleteGroup(_:deleteHosts:)`、访问器）、`AI/VaultHostDrafts.swift`、`VaultTextImport.swift`、`AI/CattyToolsP2Vault.swift`、`AI/Tools/P2VaultHandlers.swift`、`AIStage6VaultChecks.swift`、`AIChatSelfTest+S6Vault.swift`、zh-Hans 的 6.5 段 |
| 依赖 | 6.4.9。针对已有主机的写工具把该主机 id 传给 `evaluateTool`，新建主机类传 nil，分组写工具传 `modeHostIds`（C17）；参数落盘脱敏由 6.0 完成，处理器只需拒绝 `[REDACTED]` 口令（C21）；D4 决定 dryRun 是否审批；D15 决定删组后主机去向 |
| core-checks | T§5.1 的 schema、policy（写工具 `grantable == false`）、A1 逻辑全部条目（drafts 两种形式、别名、端口和协议校验、去重键、`skipDuplicates=false`、补丁空串清除、跳板环、被跳板引用时拒绝删除、`deleteGroup(deleteHosts:true)` 清钥匙串、ssh_config 与 CSV 解析、previewHosts 无凭据键）；**补丁 `{"aiMode":"auto"}` 不改变 `Host.aiMode`、并出现在 `ignoredFields`**；脱敏（结果里没有输入的密码原文）；C17 的强制审批白名单逐字段断言、分组影响的主机集合（含子分组和继承）；密码为 `[REDACTED]` 时拒绝 |
| 自测 | T§5.2 A1 的 6 个场景；新增 `vaultUpdateBlockedByHostObserver`（全局 auto、目标主机 observer，`vault_hosts_update` 被拒绝）、`groupStartupCommandGated`（auto 模式仍出卡片，hardDeny 命令直接拒绝）、`groupUpdateBlockedByObserverHost`、`credentialsNeverOnDisk`（同一步两个调用，第一个停在审批时检查已落盘的 JSON，含 import） |
| GUI | 审批卡片 summary 的中文、删除主机的红色 warning、forceApproval 卡片没有“始终允许”、参数默认折叠（6.1 做的 UI 在 vault 工具上的效果） |
| 规模 | M+ |
| 风险 | 凭据参数落盘（D1）；`passphrase + keyPath` 无法保存（T§6 U-T08，返回 warning）；导入只支持 ssh_config / CSV（D14）；`VaultStore.deleteHost` 会静默从跳板链移除，必须在调用前检查（T§2.1） |

### 5.7 批次 6.6 片段与端口规则工具 7 个（波次 2）

| 项 | 内容 |
|---|---|
| 目标 | `snippets_create/update/delete`、`portforward_rules_create/update/duplicate/delete` |
| 条目 | T§2.2；T§3（非回环 bindAddress 强制审批并显示 warning） |
| 独占文件 | `AI/SnippetPortForwardDrafts.swift`、`AI/CattyToolsP2Snippets.swift`、`AI/Tools/P2SnippetPortForwardHandlers.swift`、`AIStage6SnippetPFChecks.swift`、`AIChatSelfTest+S6SnippetPF.swift`、zh-Hans 的 6.6 段。**不改** `VaultStore.swift`、`PortForwardManager.swift` |
| 依赖 | 6.4.9。端口规则工具把 `rule.hostId` 传给 `evaluateTool` |
| core-checks | T§5.1 A2 逻辑（`kind=script` 拒绝、tags 两种格式、`ignoredFields`、`validate` 错误透传、回环判定正反例、只改 label 时不停隧道）+ schema / policy |
| 自测 | T§5.2 A2 的 3 个场景 |
| GUI | bindAddress=0.0.0.0 时的 warning 文案；隧道运行中修改规则时的提示 |
| 规模 | M |
| 风险 | 低。`snippets_delete` 对不存在的 id 现在会静默成功（`VaultStore.swift:211`），处理器要先检查 |

### 5.8 批次 6.7 传输与会话恢复工具 3 个（波次 2）

| 项 | 内容 |
|---|---|
| 目标 | `sftp_download`、`sftp_upload`（单文件、强制审批、本机路径策略）、`session_recover`（有界重连和状态报告） |
| 条目 | T§2.3（`enqueueAgentFile`、后端生命周期、路径规则、`LocalPathPolicy` 黑名单、无进度 120 s 超时、返回字段；`SessionRecoveryPolicy` 的数值与状态映射） |
| 独占文件 | `SFTP/TransferQueue.swift`、`SSH/SSHSession.swift`、`AI/LocalPathPolicy.swift`、`AI/SessionRecovery.swift`、`AI/CattyToolsP2Transfer.swift`、`AI/Tools/P2TransferRecoverHandlers.swift`、`AIStage6TransferChecks.swift`、`AIChatSelfTest+S6Transfer.swift`、zh-Hans 的 6.7 段 |
| 依赖 | 6.4.9。`sftp_*` 和 `session_recover` 传会话的 hostId；D16 决定已连接时是否出卡片；D17 决定下载目标已存在时的处理 |
| core-checks | T§5.1 B 逻辑（`~` 展开、相对路径拒绝、下载和上传黑名单、`..` 归一化、符号链接 `realpath`；`SessionRecoveryPolicy` 注入时钟：20 s、3 次、2 s / 5 s 退避、120 s incident、并发返回 pending、用户关闭返回 `RECOVERY_CANCELLED`、认证失败停止） |
| 自测 | `session_recover` 无会话时报错（T§5.2）；本地会话调用 `sftp_download` 报“需要 SSH 会话” |
| GUI / 真机 | T§5.3：真实 SSH 的小文件和 ≥1 GB 大文件、传输面板显示和取消、聊天停止时中断、无进度超时、目标已存在时报错；断网或 kill sshd 后调用 `session_recover`、认证失败、用户关闭后调用。**需要本机临时 sshd（阶段 3 的 `127.0.0.1:22622` 方案），执行前必须征得用户同意** |
| 规模 | M |
| 风险 | `TransferQueue.swift`、`SSHSession.swift` 都是非 AI 文件，改动只限新增 API 和只读访问器，不改现有传输和重连逻辑；SFTP 和终端共用一条 SSH 连接，大文件传输可能让终端变慢（T§6 U-T14） |

### 5.9 批次 6.8 联网与附件工具 4 个（波次 2）

| 项 | 内容 |
|---|---|
| 目标 | `url_fetch`（比 Netcatty 更严的 SSRF 防护）、`web_search`（6 个提供商的请求和结果归一化）、`list_attachments`、`read_attachment` |
| 条目 | T§2.4（url_fetch 的 7 条 SSRF 规则、内容处理、秘密检测；web_search 的注册条件、端点白名单；请求统一走 `AIHTTPTransport`，C24；附件工具的作用域、内联附件、隐私模式报错、256 KiB 非文本上限） |
| 独占文件 | `AI/AIURLFetch.swift`、`AI/WebSearch.swift`、`AI/AIAttachments.swift`（Reader、大小上限、本聊天附件并集查询，调用 6.3 的 `isTextLike`）、`AI/NetworkAddressPolicy.swift`、`AI/Wire/AIHTTPTransport.swift`、`AI/CattyToolsP2Harness.swift`、`AI/Tools/P2HarnessHandlers.swift`、`AIStage6HarnessChecks.swift`、`AIChatSelfTest+S6Harness.swift`、zh-Hans 的 6.8 段。**不改** `SecretStore.swift`、`WebSearchConfig.swift`、`AIChatAttachment.swift`、`AIAgentRuntime.swift` |
| 依赖 | 6.4.9（6.3 的附件与设置、6.1 的隐私状态）。D2 决定 url_fetch / web_search 是否审批；D3 决定端口规则 |
| core-checks | T§5.1 C 逻辑（`NetworkAddressPolicy` 各类地址与十进制、十六进制 IP 写法；scheme 和 userinfo；`maxLength` 钳制与截断标记；URL 含 token 时拒绝；6 个提供商请求构造与响应归一化用固定样本；`maxResults` 钳制；按 filename / filePath 查找；非文本超过 256 KiB 报错；隐私开启时非文本返回 `modelPrivacy.ts:31` 文案） |
| 自测 | T§5.2 C 的场景：`url_fetch` 对 127.0.0.1、localhost、http 全部报错且不发请求；`web_search` 未配置时不在 tools 里；`web_search` 指向假端点 `/search`（searxng + apiHost=127.0.0.1）后归一化正确；`list_attachments` / `read_attachment` 读到 6.3 写入的附件，读未登记路径报错 |
| GUI / 真机 | T§5.3：真实 https 页面（重定向到内网被拦截、302 链、5 MB 上限、非文本 MIME）；至少实测一个搜索提供商（Tavily 或 SearXNG），需要用户提供 Key 或自建实例 |
| 规模 | M+ |
| 风险 | DNS 解析检查与 `URLSession` 再次解析之间的 TOCTOU 窗口（T§6 U-T10，P2 接受）；fake-ip 代理下 `url_fetch` 不可用（C24）；免审批带来的外泄（D2）；DeepSeek 搜索接口路径未实测（T§6 U-T12） |

### 5.10 批次 6.9 合并收尾

| 项 | 内容 |
|---|---|
| 合并 | 按 1.3 节取回 6.5–6.8 的独占文件；zh-Hans 按段拼接，查重复键，`plutil -lint` |
| 目录断言（`Tests/CoreChecks/AIExecChecks.swift`） | `CattyTools.p2.count == 25`；`CattyTools.all.count == 54`；名称集合与 T§1.1 一致且没有重复；`AIClient.defaultTools.map(\.name) == CattyTools.all.map(\.name)`（保留 `:387`）；`available(webSearchReady:false)` 不含 `web_search`、为 true 时包含；核对 `AIChecks.swift:203` |
| 补充自测 | `webSearchToolGating` 补上“就绪后有 web_search”的断言；各批次在看板登记的假端点缺口在这里补到 `scripts/ai-fake-endpoint.py` |
| 资源 | 按第 1.5 节逐项测量，与 6.R 基线对比；超出预算的项先处理再收尾 |
| 回归 | 1.4 节全部命令（含 `scripts/bundle.sh`）+ 自测项数与各批次报告之和一致 |
| 代码审查 | 对全部阶段 6 改动做一次只读审查（C25），高优先级问题修完并补断言后才算完成 |
| 文档 | 更新 `docs/ai/PROGRESS.md`：阶段 6 完成情况表、验证数字、未做与已知差距（来自 8 份批次报告）、GUI 待核对清单 |
| GUI 总核对 | 汇总 6.1–6.8 的 GUI 项（波次 1 的项已在 6.4.9 核对，这里只复查受波次 2 影响的部分）交给用户；真机项（SSH、外网、搜索提供商）在征得用户同意后执行 |
| 可选 | D9 选“做”时，在这里改 `Terminal/Workspace.swift` 和 `App/AppModel+Workspace.swift:285-308`（会话恢复沿用标签页 id） |

---

## 6. 待用户决定事项

开工前请逐条拍板。“推荐”是整合员的建议；标“已结案”的只需确认。

| # | 事项 | 选项 | 推荐 | 影响批次 |
|---|---|---|---|---|
| D1 | **凭据参数明文落盘**（T§2.0、U-T01）：`vault_hosts_create/update` 的 `password`/`passphrase`、`vault_hosts_import` 的 `text`、分组 `defaults.directProxy` 会以原文存在 `AIChatToolCall.arguments` 中，随聊天写入 `AIChats/<id>.json` | a. 写入聊天记录时就脱敏，处理器用内存里的原始参数（C21；之后的回放里模型看到的是 `[REDACTED]`）；b. 只在界面隐藏，磁盘上仍是原文；c. 不处理，只靠 D8 的 0600 | **a + D8**。6.0 提供 `AIToolArgumentRedaction`；6.5 自测断言聊天 JSON 里没有密码；6.9 用 Anthropic（thinking 签名）、OpenAI Responses、DeepSeek 各做一次两轮回放实测，如果某个提供商因此报错，回退到 b + D8 | 6.0、6.5、6.9 |
| D2 | **url_fetch / web_search 免审批与外泄**（T§6 U-T09）：模型可以把会话里读到的秘密拼进 URL 或搜索词发出去 | a. 照 Netcatty 都免审批，只加秘密检测（URL 或查询词经 `SecretRedactor` 后有变化就拒绝）；b. confirm 模式下 `url_fetch` 需要审批（auto 模式免），`web_search` 免审批（只发往用户配置的提供商），两者都保留秘密检测；c. 两者在 confirm 模式下都需要审批 | **b**。`url_fetch` 的目标主机由模型决定，风险明显高于只发往固定提供商的 `web_search` | 6.8 |
| D3 | **url_fetch 端口限制**（T§6 U-T11） | a. 只允许 443；b. 允许 443 和 8443；c. 任意端口，但仍然只允许 https，并做解析后 IP 检查 | **c**。真正的防护是“拒绝私网、回环等地址”，限制公网主机的端口作用很小，还会挡掉合法的 `:8443` | 6.8 |
| D4 | **`vault_hosts_create` 的 dryRun 是否审批**（T§6 U-T16） | a. 照 Netcatty 也要审批；b. dryRun 免审批（不写入，结果不含凭据） | **b** | 6.5 |
| D5 | 导出为 Netcatty 格式时去掉 `aiMode`（P§11 #1） | **已结案**：整合时核实 Metcatty 没有任何导出到 Netcatty 的代码（见 2.3）。以后如果新增导出功能，导出时去掉 `aiMode` | 只需确认 | — |
| D6 | PROGRESS 里 `normalize / disabled` 的原意（P§11 #2） | a. 指授权规则自身的 disabled 字段；b. 指已关闭的内置 confirm 规则和黑名单；c. 两种理解都按 P§2.3 处理：不新增 disabled 字段（避免导入 Netcatty 后规则重新生效），导入报告标出受黑名单约束的规则 | **c**（P§2.3 已按此设计）。如果原意另有所指，请说明 | 6.1 |
| D7 | 导入文件里的高危前缀命令规则（`rm *`、`dd *` 等，P§11 #3） | a. 导入时拒绝，计入报告；b. 保留并警告 | **a**，与“始终允许”永远不为高危前缀生成规则的限制一致 | 6.1 |
| D8 | 聊天文件权限 0600（P§11 #5） | a. 聊天 JSON 和 `index.json` 设 0600，附件目录设 0700；b. 不改 | **a**。已核实现在没有设置权限（`AIChatPersistence.swift:61,128`），而 vault 是 0600（`VaultStore.swift:57`） | 6.1 |
| D9 | 会话恢复时沿用原标签页 id，让 rank 3 续接跨重启生效（P§4.3、P§11 #6）。需要改非 AI 文件 `Terminal/Workspace.swift` 和 `App/AppModel+Workspace.swift` | a. 做，放在 6.9（避免与 6.3 同时改 `AppModel+Workspace.swift`）；b. 不做，列入阶段 7 候选 | **b**。6.2 已经提供“继续与 <主机> 的上次对话”按钮作为替代 | 6.9 |
| D10 | **并行实施方式**（新问题，见 1.3） | a. 每个批次一个 `git worktree`（需要批准使用 git）；b. 不用 git，每个批次复制仓库到 `/tmp/metcatty-6.x/`，合并时按归属表拷回；c. 同一工作树并行 | **a**；不允许 git 时选 **b**。c 只在每波 ≤2 个子代理时考虑 | 全部 |
| D11 | **每波并行数与额度**（新问题） | a. 每波 4 个；b. 每波 2+2（顺序见 1.3）；c. 全部串行 | **b**。阶段 6 估计新增 1.3–1.6 万行，接近现有 AI 代码总量，4 个批次同时合并难以审查。开工前确认余额（PROGRESS 记录过 403 quota 中断） | 全部 |
| D12 | 隐私模式下 system prompt 中的主机名也被替换（P§11 #4） | a. 照 Netcatty 全部替换；b. 主机 label 加白名单 | **a**，实测后再决定是否放开 label | 6.1 |
| D13 | PDF 附件发送（P§11 #10） | a. 只对官方提供商（OpenAI、Anthropic、Gemini）内联 PDF，其他提供商退化为“不内联 + read_attachment”；b. 所有提供商都发；c. 不发 PDF | **a** | 6.3 |
| D14 | `vault_hosts_import` 只实现 ssh_config 和 CSV（T§6 U-T06） | a. 接受，其他 4 种格式返回“不支持”，引导模型改用 `vault_hosts_create`；b. 加做 putty / mobaxterm / securecrt / finalshell | **a** | 6.5 |
| D15 | 删除分组时主机去向（T§6 U-T07） | a. 移到父组（与 Metcatty 现有界面一致，结果里写 `movedTo`）；b. 照 Netcatty 移到根 | **a** | 6.5 |
| D16 | `session_recover` 在会话已连接时是否出审批卡片（T§2.3） | a. 不出卡片，直接返回 ready（没有副作用）；b. 照 Netcatty 统一审批 | **a** | 6.7 |
| D17 | `sftp_download` 本机目标已存在（T§6 U-T03） | a. 报错，不覆盖，让模型换路径；b. 审批卡片写“将覆盖”，批准后覆盖 | **a** | 6.7 |
| D18 | web_search 的 Key 按提供商分别保存（有意偏离 Netcatty“切换即清空”，看板 #3） | a. 接受；b. 照 Netcatty 切换即清空 | **a** | 6.3 |
| D19 | 阶段 2 / 4 遗留的可选项：标题 history 模式和命名偏好、自定义请求头编辑界面、Gemini 区分“提示词被拦截 / 输出被拦截”（P§8 #17、#18） | a. 本阶段不做，列入阶段 7；b. 放进 6.3 或 6.4 | **a**，避免波次 1 继续变大 | — |
| D20 | 占位文件 `Sources/Metcatty/AI/AIAgentModel.swift`、无引用的 `Sources/MetcattyCore/AI/Wire/UnimplementedParser.swift`（P§8 #19） | a. 继续保留；b. 由用户自己删除 | **a**，阶段 6 结束后再统一决定。按约定，子代理不删除文件 | — |
| D21 | **终端滚动缓冲默认值**（现为 10 000 行，写满后每个终端约 6–17 MB） | a. 新用户默认改为 5 000 行，已手动设置过的不变；b. 保持 10 000 | **已定：b**（用户 2026-12-25，暂时不改）。原推荐为 a，以后可以再议 | — |
| D22 | **为节省资源砍掉的功能**：两阶段预热、对话归档句柄、终端选区浮动按钮（保留右键菜单） | a. 都不做；b. 照 Netcatty 全做 | **已定：a**（用户 2026-12-25）。前两项增加内存或请求数，浮动按钮需要持续跟踪选区，收益都不大 | 6.2、6.3 |

---

## 7. 规格勘误（只记录，不改附录）

| # | 位置 | 原文 | 更正 | 依据 |
|---|---|---|---|---|
| E1 | `docs/ai/spec-appendix-tools.md:3074`（web_search）、`:3109`（url_fetch） | 证据只写了文件名 `toolExecutors.ts:185-206` / `:215-252`，没有写目录，放在 harness 能力的上下文里容易被理解成 `harness/toolExecutors.ts` | 执行器在 `NC:infrastructure/ai/shared/toolExecutors.ts`，`harness/` 下没有这个文件（整合时用 grep 核实了 `shared/toolExecutors.ts:232` 处的 url_fetch 代码）。注：T§0 说“附录写的是 `harness/toolExecutors.ts`”，整合时在附录原文中**没有**找到这个字符串，只找到上面这种不带目录的写法；结论（真实路径在 `shared/`）不变 | T§0 第 1 条；grep |
| E2 | `docs/ai/spec-appendix-tools.md:41`（“恢复卡住/异常的终端会话”）、`:283`（“用于会话卡住/等待输入/忙的恢复”）、`:3580`（“可先用发送 Ctrl+C + 读屏代替”）、`:3898`（“先定义卡住的判定”） | 把 `session_recover` 理解为恢复卡住的会话，建议用 Ctrl+C 代替 | `session_recover` 是**断线会话的原地有界重连和状态检查**：每次调用最多 20 s、每个故障周期 120 s、最多重连 3 次、退避 2 s / 5 s；遇到认证失败、忙碌作业、用户取消、不可用时停止；从不新开标签页，从不键入或回放命令（`NC:electron/capabilities/services/sessionRecoveryService.cjs:12-110`）。附录 `:262` 照抄的工具描述原文本身是对的。Metcatty 实现见 T§2.3 | T§0 第 2 条、T§1.4 |

---

## 8. 派工提示词要点（给主会话）

每个子代理的提示词都要自包含，至少写明：

1. 批次编号和目标；本计划对应小节、两份草稿的相关章节路径；
2. **独占文件清单**（从第 2.1 节摘录）和“其他文件一律不改，需要时在看板提请求”；
3. 已冻结文件：`AIAgentTools.swift`、`AISettingsTab.swift`、`AISettingsStore.swift`、`CattyTools.swift`、`CattyToolsP2.swift`、`P2ToolHandlers.swift`、`Tests/CoreChecks/main.swift`、`AIChatSelfTest.swift`、`AIChatSelfTest+S6Helpers.swift`、`scripts/ai-fake-endpoint.py`；
4. 6.0 报告（`docs/ai/stage6/reports/6.0.md`）里的钩子签名；波次 2 再加 6.4.9 发布的接口清单；
5. 与本批次有关的待决定事项的用户决定结果，以及第 2.4 节中涉及本批次的裁定**原文**（草稿里的旧写法已作废）；
6. 环境约束：macOS 15+、只有 Command Line Tools，视图状态写 `@ViewState`，测试用 `swift run core-checks`；不安装软件、不删除文件、不执行 git（除非 D10 选 a 且已批准）；
7. 退出条件：1.4 节全部、1.5 节资源预算；写批次报告（含体积增量和新增常驻对象的上限）；
8. `todo-todo-manage` 纪律：返回前 `action=get`，确认全部 completed；
9. 建议附 acceptance 清单：回归命令全部通过（带证据）、只改了独占文件、批次报告已写、新增断言数和自测数。
