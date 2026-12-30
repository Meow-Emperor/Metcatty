# Catty Agent 移植：进度记录

更新时间：2026-12-17 15:30

## 目标

Metcatty 现有 AI 功能（Catty Agent）存在异常，要按 Netcatty（`/Users/zzz/Desktop/mycode/Netcatty/Netcatty`）的内置 Catty Agent 重新实现。
范围只包括内置 Catty Agent，以及它依赖的提供商配置、设置页和聊天面板。外部 Agent（Claude Code / Codex / Copilot CLI / Cursor / Codebuddy / Grok）、插件 AI 和外部 MCP 不在范围内。

当前阶段：**阶段 0–5 已完成（12-17）**，下一步阶段 6（P2 能力），以及 GUI 手动核对。

## 阶段 5 完成情况（2026-12-17）

| 项 | 做法 | 位置 |
| --- | --- | --- |
| 授权规则（Core） | `PermissionGrant`（兼容 Netcatty `sessionPattern` 解码）、136 项 `BashArity`、`ShellCommandSplitter`（引号/续行/注释/here-doc/算术/命令替换）、`patternMatches`（`*`、`/body/flags`、精确、通配尾部 ` .*` 可省略）、`isGranted`（所有可授权片段都要覆盖；含命令替换永不放行；host 作用域真正生效）、`patterns(forCommand:)`（高危前缀、`bash/sh/zsh -c`、包装剥离 `sudo/env/xargs/nohup/timeout/nice/time`、`NAME=value` 前置赋值，规则保留包装名）、`makeGrants`、`sanitize` | Core `AI/PermissionGrants.swift` |
| 黑名单接入 | `CommandBlocklist.check` 加 `userRules`/`disabled`；hard-deny 层不可通过 disabled 关闭；用户规则支持 confirm/hardDeny 两层 | Core `AI/AISafety.swift` |
| 审批超时 | `AIApprovalTimeouts` 空闲 300 s / 硬截止 900 s；`ApprovalBroker.wait` 可带 `timedOut` 与空闲超时；`touch` 重算空闲但不越过硬截止；超时只会得到 `timedOut`，不会自动批准；审批卡片悬停/按键调用 touch | Core `AI/ApprovalBroker.swift`；`AI/AIAgentTools.swift`；`AI/Messages/AIToolCallViews.swift` |
| 设置持久化 | UserDefaults：`ai.permissionMode`、`ai.toolOutputMaxChars`、`ai.maxIterations`（默认 200）、`ai.commandTimeout`、`ai.responseIdleTimeout`、`ai.blocklist.userRules`、`ai.blocklist.disabledBuiltIns`、`ai.permissionGrants`、`ai.thinkingLevel`、`ai.quickMessages`；加载时清洗/钳制 | `AI/Model/AISettingsStore.swift` |
| 模式判定与权限流 | `terminal_execute`：observer 直接拒 → 黑名单预检（hardDeny 不出卡片）→ confirm 命中强制审批 → 已有授权/自动模式免卡片 → 审批（超时/拒绝/始终允许）→ 执行前复检。`始终允许` 只对可授权命令显示（confirm 命中、高危前缀、命令替换、剥不开的包装不显示），支持“此主机/所有主机”两种作用域；授权写入 `permissionGrants` 并去重。新增 `evaluateTool` 统一门禁供 P1 写工具使用。system prompt 的 Permission Mode 使用全局模式。命令超时/响应空闲超时/步数上限/输出上限接入运行时 | `AI/AIAgentTools.swift`；`AI/Runtime/AIAgentRuntime.swift`；`AI/Model/AIChatState.swift` |
| 权限 UI | 输入框底栏权限芯片（改全局模式）、思考深度芯片（按当前模型给出档位）；审批卡片新增 Always 菜单（此主机/所有主机，confirm 红卡隐藏且 ⌘↩ 不生效、必须点击并二次确认）；设置页加“安全”子页（权限模式、上限、内置 confirm 规则开关、自定义规则增删、许可记忆表增删）、“聊天”子页加快捷消息编辑；新增文案补入 zh-Hans | `AI/Composer/AIComposer.swift`；`AI/Messages/AIToolCallViews.swift`；`App/Settings/AISettingsTab.swift`；`Resources/Localization/zh-Hans.lproj/Localizable.strings` |
| 上下文压缩 | Core：token 估算（openai/anthropic/google/其他四类）、阈值/prewarm 公式、窗口解析顺序、`safeSplitIndex`、压缩格式/提示词原文、`compactedPrefixMessages`、超长输入（25 000 → 头 12 000 + 尾 4 000）、413 紧急压缩（tool 4 000 / 非 user 8 000）。会话层：`AIContextCompactionRecord`（`contextCompaction`，按消息 id 替换 wire 历史，界面保留原文）。运行时：`/compact` 手动摘要并持久化；超预算时请求内自动摘要（同一轮缓存前缀摘要，不写回）；超长用户输入转存 `ToolOutputStore`；413 紧急压缩后重试一次；用量环估算随消息更新 | Core `AI/AIContextBudget.swift`、`AI/AIChatModels.swift`；`AI/Runtime/AIAgentRuntime.swift` |
| P1 工具 25 个 | Core 规格照抄 Netcatty `cattyToolSpecs.json`（名称/描述/schema/policy）：后台作业 3、SFTP 9、片段 3、端口转发 4、会话 2、工作区 2、Vault 只读 2；`AIClient.defaultTools` 改为全部 29 个。处理器：后台作业 `PTYBackgroundJob`（可见终端 marker 包装、256 KiB 滑窗、offset 增量轮询、^C 停止/30 s 强制结束、10 分钟保留、单会话仅一个作业）；SFTP 通过终端 SSH 连接打开 SFTP（本地会话用 LocalFileBackend），读文件超限转存句柄；片段变量 `{{name}}` 替换后走同一 PTY 执行器；端口转发 start 等待 active/error（15 s）；`session_reconnect`/`session_close`；workspace 信息；Vault 主机仅元数据。全部写工具走 `evaluateTool`（observer/黑名单/授权/审批/超时） | Core `AI/CattyToolsP1.swift`、`AI/CattyTools.swift`、`AIClient.swift`；`AI/Tools/P1ToolHandlers.swift` |
| P1 界面 |  `/compact`、`/stop`、`/rename <标题>` 斜杠命令 + 快捷消息弹层（↑↓/Enter/Esc、无匹配时拦截 Enter、快捷消息插入不发送、编辑/保存）；会话导出 Markdown/JSON/纯文本（NSSavePanel，文件名 `metcatty-<slug>-<日期>`，围栏按内容反引号长度自适应）；撤销上一轮（删除最后一轮并把用户输入放回草稿，提示副作用不回滚）；上下文用量环（≥50% 琥珀 ≥80% 红，tooltip 与无障碍文字值）；历史抽屉搜索（标题+正文、200 ms 防抖、后台读取）；用量行/迭代上限“继续”沿用阶段 4 并接上可配置上限 | Core `AI/AIQuickMessages.swift`、`AI/AIConversationExport.swift`；`AI/Composer/AIComposer.swift`、`AI/Composer/ComposerTextView.swift`、`AI/Panel/AIPanelViews.swift`、`AI/Model/AIChatStore.swift` |

验证（2026-12-17）：
- `swift build`、`swift build -c release`、`scripts/bundle.sh` 通过；本项目 AI 新代码无新增告警。
- `swift run core-checks` 全部通过：新增权限 9 组、上下文 9 组、阶段 5 4 组（快捷消息/斜杠、导出、压缩回放、用户规则/关闭内置规则）与审批超时异步检查；原有断言更新为 29 个工具。
- `scripts/ai-e2e.sh`（含 `--pty` 与 13 个 e2e 场景）全部通过；`scripts/ai-chat-selftest.sh`（31 项）全部通过；`METCATTY_AI_SELFTEST` 本地执行层 21 项全部通过（SSH 部分按约定未跑）。
- zh-Hans `Localizable.strings` 通过 `plutil -lint`。

### 阶段 5 审查修复（2026-12-17）

| 问题 | 修复 |
| --- | --- |
| 始终允许可被 `then`/`do`/`{`/`command`/`exec` 等绕过 | `unwrapCommand` 先剥离 shell 关键字/分组，关键字开头的片段、启动器（`command`/`exec`/`find`/`watch`/`ssh`/解释器等）和 shell 命令一律不给规则；`isGranted` 也拒绝关键字开头的片段，旧 `if *`/`command *` 规则失效；`canAlwaysAllow`/`makeGrants` 透传 `disabled`/`userRules` |
| 审批卡片没有 Always 菜单和 touch | `AIApprovalCard` 增加 `始终允许…` 菜单（此主机/所有主机，仅 `canAlwaysAllow`），悬停/点击/按键调用 `touchApproval` 重置空闲计时；confirm 红卡隐藏菜单且 ⌘↩ 不再弹确认框，必须点击“批准一次”再确认 |
| 非命令工具审批卡片看不到内容 | `AIToolRunInfo.summary` + 卡片“Action”区：SFTP 读写/删改/权限显示路径、字节数、内容预览；端口转发显示规则与端口；重连/关闭显示会话 |
| 设置未接入 | `maxIterations` → 引擎 `maxSteps`；`responseIdleTimeout` → 请求 `AITimeouts.idle`；`thinkingEffort` → `effectiveReasoningEffort(chip:)` |
| 413 紧急压缩截断 system prompt | `emergencyCompress` 跳过 `.system` |
| `/compact`、`/stop` 回车不执行、输入丢失 | 斜杠命令先于选单/运行判断解析；`/stop` 随时可执行；`/compact` 仅在运行中或无提供商时保留草稿不发送 |
| 后台作业 baseOffset 累加 | `refreshClean` 直接赋值 `baseOffset = drop`（不足上限时归零） |
| 自动压缩缓存难命中 | 只压缩本轮开始前的稳定前缀（`turnBaseMessageCount`），缓存覆盖条数与哈希校验，跨步/跨轮复用 |
| 超长用户输入重复转存 | `ToolOutputStore.storeIfAbsent` 同内容复用句柄 |
| `/compact` 无法停止/写回已删聊天 | `/compact` 改为 `run.compactTask`，`stop`/删除取消；取消或会话已移除时不再写入 |
| 本地会话 SFTP 可无审批读本机文件 | 本地会话的 `sftp_list`/`stat`/`read_file` 以及写工具一律强制审批（不可“始终允许”） |
| 授权规则不一致 | 本地会话无 hostId 时“此主机”不落盘；串口“跳过关机规则”在判断与保存中一致；`canAlwaysAllow` 受用户规则/关闭内置规则约束 |
| 低优先级 | `sftp_chmod` 接受 `"0"`；`snippets_run` 尊重 `noAutoRun`（仅键入不回车）；`terminal_start` 审批后复检会话占用；导出失败弹窗；缓存提示改为 30 分钟；`vault_hosts_list`/`host_get` 的备注经 `SecretRedactor`；设置页命令类能力强制要求命令模式 |
| 告警 | `AIComposer.swift:415` 弃用插值改为三个固定本地化键 |

验证：`swift build` 无项目告警、`swift run core-checks`、`scripts/ai-chat-selftest.sh`（31 项）全部通过。

未做 / 已知差距：
- **GUI 手动核对未做**：审批卡片 Always 菜单、confirm 红卡 ⌘↩ 无效、权限芯片、安全设置页、快捷消息弹层、导出保存面板、撤销上一轮、用量环、历史搜索、背景作业卡片。这是阶段 5 退出条件里唯一没完成的部分。
- 工作区作用域：已加 `workspace_get_info` / `workspace_get_session_info`，但聊天面板作用域仍是“当前终端标签页”；`AIScopeType.workspace` 与面板的 workspace 切换未做。`/chats`、`/rebind` 等斜杠命令也仍未做（P2）。
- 权限：主机级 `Host.aiMode` 覆盖（P2）未做；授权规则导入导出未做（安全附录列为 P2）；scheme 与 Netcatty 规则文件互通未做。
- P1 工具：Netcatty 标注“返回字段未确认”的工具（SFTP/片段/端口转发/Vault）采用了合理字段名，与 Netcatty 实际返回可能不完全一致；`snippets_run` 的 `wait` 参数对文本片段无意义（忽略），Metcatty 无脚本 DSL；`terminal_poll` 的流式监控命令限流（watch/tail -f 令牌桶）未做；后台作业仅内存保存，应用退出即丢。
- 上下文：自动压缩结果只用于当前轮请求（与 Netcatty 一致），不写回会话；只有 `/compact` 持久化。两阶段预热、过期结果裁剪、步骤预算守卫、归档 handle、SessionStateStore 重注入属 P2 未做。413 重试按一次紧急压缩实现，未做“有工具进展时新建 assistant / 写操作回放保护”。
- 思考深度芯片的档位是本地启发式（claude/gemini/o 系列/gpt-5/deepseek-v4 等），未移植 Netcatty `cattyReasoning.ts` 完整表；`off` 档未提供。
- 历史搜索未做拼音匹配与索引缓存上限；导出未处理 `netcatty-file` 回复卡片（P2）。
- 未做：提示条（面板命令输出/P2）、跳转导航、附件、代码块高亮、终端选区快捷入口、工作区作用域、设置页“网络搜索”、工具访问/隐私（P2）。

## 阶段 4 完成情况（2026-12-17）

| 项 | 做法 | 位置 |
| --- | --- | --- |
| 持久化模型 | `AIChatSession` / `AIChatMessage` / `AIChatToolCall`（带 replay）/ `AIToolRunInfo`（卡片状态）/ `AIToolResult` / `AIProviderContinuation` / `AIChatNotice`；`AIErrorInfo` 改为 Codable。持久化消息是唯一事实来源：每轮发送前用 `AIChatReplay.wireHistory` 重建线上历史（只回放有结果的工具调用，错误/提示行跳过，再过一遍 `AIToolHistory.repair`） | Core `AI/AIChatModels.swift` |
| 存储 | `~/Library/Application Support/Metcatty/AIChats/<id>.json` + `index.json`，原子写，actor 串行，0.7 s 防抖；上限 1000 会话，按 `updatedAt` 淘汰；保存时按安全切点裁到每会话上限（默认 200，50–2000）；id 只允许 `[A-Za-z0-9_-]`；退出前 `applicationShouldTerminate` 先 flush | Core `AI/AIChatPersistence.swift`；`AIChatStore`；`MetcattyApp.swift` |
| 引擎钩子 | `AIAgentEngine` 加 `onAppend`（每次写历史都回调，含停止时补的取消结果）、`replaceHistory`、`lastFailure`（分类后的错误） | Core `AI/AIAgentEngine.swift` |
| 状态层 | `AIChatStore`（会话索引、已加载会话、每作用域 `panelView` 与草稿、历史抽屉开关、防抖保存）；`AIChatSessionState` / `AIChatMessageState` / `AIToolCallState`（@Observable，按“谁会变”拆分）；`AIComposerDraft` 单独对象；`AIStreamThrottle`（首字立即、之后 60 ms、状态切换时 flush） | `AI/Model/` |
| 运行层 | `AIAgentRuntime`：每个聊天一个 `Run`（引擎 + ApprovalBroker + PTYCommandRunner + 去重），停止/删除一个聊天不影响其他聊天；`stop` 顺序：卡片改已取消 → 审批全部以 cancelled 恢复 → ^C → 取消轮次并 await；删除先 stop；切走不影响后台轮次；无提供商/无模型时写用户消息 + 本地提示、不发请求；标题两阶段（首条消息兜底标题 → 回合结束后用当前模型生成，用户改名优先）；作用域 = 终端标签页，打开时只自动续接同一标签页的会话（rank 3），目标标签页已不存在的历史会话选中时重绑到当前标签页 | `AI/Runtime/AIAgentRuntime.swift` |
| 工具 | 改为按聊天的上下文（`AIToolContext`），工具固定作用于该聊天绑定的标签页，不再跟随当前活动标签页；卡片状态写到 `AIToolCallState`（命令在待审批时冻结） | `AI/AIAgentTools.swift` |
| 面板 | 顶栏（历史、新对话、设置、关闭）→ 历史抽屉（替换消息区；重命名、删除确认、每批 80）或消息列表/空状态（最近 3 条）→ 配置提示条 → 输入框 | `AI/AIAgentPanel.swift`、`AI/Panel/AIPanelViews.swift` |
| 消息列表 | 尾部窗口 50 条 +“加载更早”；跟随内容高度（最后一条的 revision、条数、运行状态、待审批数），距底 ≤ 24 pt 视为在底部，上滚脱离并出现 ↓；新审批卡片总是滚入视图；用户气泡纯文本；助手消息：思考块 → 块级 Markdown → 工具组 → 提示 → 迭代上限“继续” → 错误框（摘要 + 可展开“详情” + 可重试提示）→ 用量行 | `AI/Messages/AIMessageViews.swift` |
| 工具卡片 / 审批卡片 | 单个调用直接显示卡片，多个时“已使用 n 个工具”组（未完成时展开）；状态有图标和文字徽标；审批卡片：目标醒目（与当前终端不同时橙色）、原始命令展开/复制、⌘↩ 批准一次、Esc 拒绝、单独回车被吞、不自动抢焦点、高危命令红框且批准（含 ⌘↩）走二次确认、读屏播报与无障碍操作 | `AI/Messages/AIToolCallViews.swift` |
| 块级 Markdown（子代理） | Foundation `.full` 按 `presentationIntent` 切块：标题、段落、列表（嵌套深度、序号）、引用、代码块（语言、复制）、GFM 表格（原生支持）、分隔线；任务列表 Foundation 不支持，改写为 ☐/☑；流式解析只重解析尾部，“安全空行”处冻结前缀；链接只放行 http/https | Core `AI/MarkdownBlocks.swift`；`AI/Markdown/MarkdownView.swift` |
| 输入框 | `NSTextView` 包装：⏎ 发送，⇧⏎/⌥⏎ 换行，组字中回车不发送，Esc 停止；关智能引号/破折号/替换/拼写更正；1 行起自动增高到 200 pt；流式时发送键变停止键；模型芯片弹层（切提供商、搜索、自定义模型 ID、刷新模型列表） | `AI/Composer/` |
| 设置（子代理） | `AISettingsStore`：提供商列表（`ai.providerList`，从阶段 2 的按预设字典和阶段 0 单端点迁移，保留 id 以沿用钥匙串 Key）、当前提供商、composer 选的模型（`ai.activeModel`，空 = 提供商默认模型）、`hasKey` 可观察、自动标题开关、消息上限；设置页分“提供商 / 聊天”两页：列表、设为当前、添加（预设菜单）、编辑 sheet（草稿语义、检测、刷新模型、删除 Key、上下文窗口校验、高级参数）、删除确认 | `AI/Model/AISettingsStore.swift`；`App/Settings/AISettingsTab.swift` |
| 文案 | zh-Hans 新增约 120 条（Netcatty zh-CN 原文，按附录 F 的 Metcatty 列调整） | `Resources/Localization/zh-Hans.lproj/Localizable.strings` |

验证：
- `swift build`、`swift build -c release`、`scripts/bundle.sh` 通过；本项目 AI 新代码在 `-strict-concurrency=complete` 下 0 告警（剩余告警都在 SFTP/SSH/Terminal 旧文件）。
- `scripts/ai-e2e.sh`：core-checks 97 项全部通过（新增 Markdown 7 组、聊天模型 6 组 + 存储 1 组）。
- 新增 `scripts/ai-chat-selftest.sh`（Debug 构建，`METCATTY_AI_CHAT_SELFTEST`，不开窗口，设置只读不写、Key 在内存、聊天写到 /tmp 新目录）：用假端点驱动真实 `AIAgentRuntime` + `AIChatStore`，31 项全过：无提供商提示、工具调用回合、标题、用量、落盘与重读、第二轮回放、5 000 token 长回答（约 6 s 内 98 次写入，预算 ≤ 时长/60 ms）、请求中停止（1 s 内返回、无错误条、立即再发不 400）、两个聊天并行时停一个不影响另一个、运行中删除（不再写文件）、空回复、HTML 错误、输出后出错保留文本、不支持工具降级、DeepSeek 两轮、退出前 flush 全部落盘。
- 假端点新增 `long` 场景。

未做 / 已知差距：
- **GUI 手动核对未做**（附录 F §2.19 五种状态逐项、自动滚动手感、⌘↩ 是否被菜单截走、输入法组字回车、设置页布局与 680×600 窗口）。这是阶段 4 退出条件里唯一没完成的部分，需要用户在真机界面上点一遍。
- P1 未做：斜杠命令、导出、撤销上一轮、上下文用量环、思考深度芯片、权限芯片、拖动调高输入框、附件、历史搜索、代码块“键入到终端”（避免 D-08，暂不接）、回合结束播报之外的减少动态效果。
- 工作区 / 全局作用域未做；没有终端标签页时面板使用 global 作用域（无主机）。
- 标题生成用当前模型、非流式回退走同一 `AIClient`，未做 Netcatty 的 history 模式与命名偏好（P2）。
- 设置子代理指出：保存提供商时先存 Key 再写配置，不是原子操作；自定义请求头仍无编辑界面；Base URL 变化时未清草稿里的 `modelContextWindows`。
- `Sources/Metcatty/AI/AIAgentModel.swift` 已清空为占位注释、`Sources/MetcattyCore/AI/Wire/UnimplementedParser.swift` 无引用，按“不删文件”约定保留，由用户决定是否删除。

## 阶段 3 完成情况（2026-12-16）

| 项 | 做法 | 位置 |
| --- | --- | --- |
| 输出旁路与回显隐藏 | `receive` 里解码后：显示过滤器（隐藏包装命令回显和 marker 行，日志与屏幕都看不到）→ 输出旁路（执行器读未过滤文本）→ 会话日志 → 高亮 → 屏幕；多字节字符跨块缓冲；OSC 133 A/B/C/D 跟踪 | `Terminal/TerminalSession.swift`、`AI/Exec/TerminalIntercept.swift`；Core `MarkerDisplayFilter` |
| 在可见终端执行（修 D-06/D-07 主路径） | `PTYCommandRunner`：每终端一把锁 → 状态检查 → 每 50 ms 用 `terminalContentSnapshot` 读光标行判断提示符（≤30 s，认不出返回 `SHELL_READINESS_UNKNOWN`，密码提示为 `SHELL_NOT_READY`，什么都不输入）→ `^K^U` 清半截输入 → 键入包装命令（>512 字节时按 256 字节/20 ms 分段，否则 zsh 会丢字）→ 显示合成回显 → `_S` / `_E:<rc>` 取输出和退出码 → 清洗。无输出 60 s 超时发 ^C；取消发 ^C（150 ms 补发、之后每 5 s，30 s 强制结束）；等提示符时取消不输入任何字节；发送前再查 `isCurrent` | `AI/Exec/PTYCommandRunner.swift`；Core `PTYExecProtocol`、`PTYExecParser`、`ShellPromptDetector`、`ShellReadiness` |
| 包装命令 | 移植 Netcatty POSIX 包装（子 shell `eval`、`trap ':' INT`、关分页器、每行带 marker、>350 字节拆段）和 fish 包装；不含 `_I` 探针行（改为键入时就开始隐藏）和 bash 历史清理；本地按 `LocalSession.shell` 选，SSH 用 exec 通道读一次 `$SHELL`（3 s） | `AI/PTYExecProtocol.swift`、`SSH/SSHSession.swift` |
| 兜底执行（不可见） | 只在 PTY 不可用或 shell 不受支持时用，卡片注明“在后台执行”。本地：`posix_spawn` 新进程组、`-c`、poll 异步读、1 MiB 上限、超时/取消 `killpg` TERM→KILL、后台子进程不卡住、信号不当退出码、cwd 无效回退 HOME。SSH：自持 exec 通道，stdout/stderr 分开、整块按会话字符集解码、无 exit-status 时退出码为 nil、超时/取消/超限立即返回并在后台关闭通道 | `AI/Exec/FallbackExec.swift`；Citadel 新增 `withExec(_:onExitStatus:perform:)` |
| P0 工具 | `get_environment`、`terminal_execute`、`terminal_read_context`（快照读缓冲，不动选区，修 D-17）、`tool_output_read` 替换 `run_command` / `read_terminal`；名字、描述、schema 照抄 Netcatty；作用域 = 当前终端标签页的全部面板，`sessionId` 用 `TerminalSession.id` | Core `CattyTools.swift`；`AI/AIAgentTools.swift` |
| 结果处理 | 打码 → 终端类 `compressVerboseText` → 单字段 24 000 字符头尾截断（20%/80%），原文进 `ToolOutputStore`（内存，30 分钟，句柄/会话/全局上限同 Netcatty），`tool_output_read` 读回（每次 12 000、每轮 24 000）；同轮重复读返回 `[cached] same as turn 1`；错误统一 `{error}`；非 0 退出不算错误 | Core `ToolResultFitting.swift` |
| 打码 | Netcatty 8 条规则原样移植 + `mysql -p<密码>`、`sshpass -p`；对象版按键名整值打码；卡片里给用户看的输出不打码 | Core `SecretRedactor.swift` |
| 黑名单 | hardDeny B1–B7（B5 按“递归强制删除 + 参数是 / ~ $HOME”判定，也查 `bash -c "…"` 内层）：不出审批卡片，只出“已拦截”卡；confirm C1–C10：卡片红字警告，⌘↩ 不生效必须点击。审批前预检 + 执行前复检；整条命令和拆分片段都查；>64 KB 按 confirm；串口会话跳过关机规则 | Core `AISafety.swift`；`AIAgentPanel.swift` |
| System prompt（修 D-13） | 换成 Netcatty `systemPrompt.ts` 原文（只把产品名改成 Metcatty），每次请求重建，不进历史；静态前缀与 `## Current Scope` 之后的动态段分开 | Core `CattySystemPrompt.swift` |
| 停止 | `stop()` 额外调 `runner.cancelAll()` 给正在跑的命令发 ^C | `AIAgentModel.swift` |

验证：
- `swift build`、`swift build -c release`、`scripts/bundle.sh` 通过；新代码在 `-strict-concurrency=complete` 下无告警，MetcattyCore 在 `-swift-version 6` 下类型检查无告警。
- `scripts/ai-e2e.sh`：core-checks 83 项全部通过。新增：黑名单 48 条正反例（NSRegularExpression 下跑，含附录 D 的例子，D#10 已确认）、打码 15 条、压缩/截断/外存/读回/TTL、marker 解析（跨块、CRLF、退出码分块、行内结束）、显示过滤器、提示符识别（16 正 12 反、两行提示符、密码提示）、system prompt 结构、工具目录；包装命令在 `/bin/sh`、`/bin/bash`、`/bin/zsh` 里真跑 8 个用例。
- `core-checks --pty`（已并入 ai-e2e.sh）：forkpty 起交互式 zsh 和 bash（独立 rc 与 HISTFILE），实测回显隐藏、`exit 7`、多行、1200 字符长命令、^C 1.6 s 内结束、后台 `sleep 60 &` 不卡、GBK 输出、半截输入不算空闲、清行前缀。
- 应用内自测（Debug 构建，`METCATTY_AI_SELFTEST=<新目录>`，不开窗口，不碰用户 vault/会话/连接日志）：真实 `LocalSession` + SwiftTerm 17 项全过。经用户同意，用本机临时 sshd（127.0.0.1:22622，仅密钥登录，临时目录，`SetEnv ZDOTDIR` 隔离历史，测完 kill）实测 `SSHSession` 17 项 + GBK 会话 3 项 + SSH 兜底通道 4 项，全部通过；取消在 1 s 内生效；`~/.zsh_history` 无 marker。

未做 / 已知差距：
- GUI 手动核对仍未做（卡片红字、⌘↩ 在 confirm 卡片上不生效、“已拦截”卡、“在后台执行”标注）。
- 同一步里的多个工具调用仍按顺序串行（不同终端并行留到以后）。
- 提示符回落兜底（收不到 `_E` 但提示符回来）未做，只能等无输出超时。
- 远端 shell 类型只看登录 shell（`$SHELL`），用户在会话里手动切到别的 shell 时可能包装不对；没有 Netcatty 的活体探针。
- zsh 没有 `HIST_IGNORE_SPACE` 时，包装命令会进用户的 shell 历史（Netcatty 只清理 bash 历史）。
- 权限模式、“始终允许”、审批超时属于阶段 5；黑名单用户规则与设置页也在阶段 5。
- `scripts/ai-fake-endpoint.py` 的端到端场景仍用旧工具名 `run_command` 做协议测试，不影响结果。

## 阶段 2 完成情况（2026-12-16）

| 项 | 做法 | 位置 |
| --- | --- | --- |
| 统一流事件 | `AIStreamEvent` / `ProviderReplay` / `AIFinishReason` / `AIUsage` / `AIProviderError`，`AIWireCodec` + `AIStreamParser` 协议，`AIStreamAccumulator` 折叠成消息 | `Sources/MetcattyCore/AI/Wire/AIStreamEvent.swift`、`AIStreamAccumulator.swift` |
| 四种协议 | Chat Completions（主会话写）；Responses、Anthropic、Gemini（三个子代理并行写，主会话抽查：各 87–108 条断言） | `AI/Wire/*Codec.swift`、`Tests/CoreChecks/AIWire*Checks.swift` |
| D-04 流式 | `URLSession.bytes` 读 SSE；首行判断 SSE/普通 JSON（忽略 `stream:true` 的服务器走非流式回退）；空闲 120 s / 总 30 min；面板 60 ms 节流显示正文与思考 | `AI/Wire/AIStreaming.swift`、`AIAgentModel.swift`、`AIAgentPanel.swift` |
| 重试 | 只在输出前：408/409/429/≥500 与网络错误，2 s/4 s，尊重 `Retry-After(-ms)` ≤ 60 s；输出后出错保留已输出文本并显示错误 | 同上；引擎 `AIStreamFailure` 分支 |
| D-10 降级 | 400/422 + “不支持 tools” → 去掉 tools、历史工具调用折叠成文本重试一次，本会话记住并提示 | `AIClient.complete`、`AIReplay.foldToolHistory` |
| D-11 错误分类 | 413 / 网关 / HTML / 解析 / 401·403 / 429 / 网络 / 超时，清洗路径与带凭证 URL，中英文案 | `AIErrorClassifier` |
| D-05 baseURL | 用户输入清洗（空白、缺 scheme、粘贴完整端点）+ Anthropic `/v1`、Ollama、OpenRouter、probe 去重 `/v1` | `AI/ProviderConfig.swift` `BaseURLNormalizer` |
| 提供商 | 14 个预设、协议判定（固定协议优先）、端点解析、请求头合并（自定义头最后覆盖）、头校验、skipTLS（任务级 delegate） | 同上 |
| 模型发现 / 连接测试 | Core 函数 + 设置页按钮 | `AI/ModelDiscovery.swift` |
| D-14 / D-15 | 钥匙串负缓存；`hasAPIKey` 可观察；删除 Key；“需要 Key”= 除 Ollama 外；按服务商分别存 Key（`ai.provider.<id>.apiKey`），旧 `ai.apiKey` 自动迁到 custom | `SecretStore.swift`、`AIAgentModel.swift` |
| 设置页 | 服务商、协议、OpenAI 接口格式、Base URL、模型（预设/拉取列表）、请求地址预览、Key 保存/删除、工具调用开关、skipTLS、最大输出、思考深度、检测连接 | `SettingsViews.swift` `AISettingsTab`；设置存 `ai.providers` / `ai.activeProvider`，旧 `ai.baseURL`/`ai.model` 迁为 custom |
| D-19 / D-23 | 工具 schema 改 `AIToolSpec` 常量；Info.plist 加 `NSAllowsLocalNetworking` + `NSAllowsArbitraryLoads` | `scripts/bundle.sh` |

验证：`swift build`、`swift build -c release`、`scripts/ai-e2e.sh`（core-checks 共 73 项全部通过，含 13 个端到端场景：流式、宽松解析、DeepSeek 两轮、两个工具调用、200+error、HTML、空回复、请求中停止、不支持工具降级、非流式回退、输出后出错、429 重试）、`scripts/bundle.sh`、AI Core 在 `-swift-version 6` 下类型检查无告警。

未做 / 已知差距：
- GUI 未手动核对（设置页、流式显示、阶段 1 的键盘行为）。
- 自定义请求头只有 Core 支持（名字在配置、值在钥匙串），设置页还没有编辑界面。
- 子代理建议、尚未采纳：`AIRequestOptions.forceReasoning`；Responses §2.6“推理不可回放时整组丢弃工具调用”需在跨轮历史层实现；图片附件（三种协议都缺 `AIMessage` 附件字段）；Gemini 区分“提示词被拦截”与“输出被拦截”；思考档位解析抽成共享模块。
- Anthropic 签名错误专用重试、413 强制压缩重试未接（只做了识别）。
- `Sources/MetcattyCore/AI/Wire/UnimplementedParser.swift` 已无引用，按“不删文件”约定保留，可由用户决定删除。

## 阶段 0 / 1 完成情况（2026-12-16）

| 项 | 做法 | 位置 |
| --- | --- | --- |
| 阶段 0 测试基建 | core-checks 新增 AI 分组；先在旧代码上跑出 8 项预期失败（B1–B4、D1、E1、C1 回传、D-10 编码），再改代码 | `Tests/CoreChecks/AIChecks.swift` |
| 假端点 | python3 标准库，场景：ok / lenient / error200 / html / deepseek / notools / empty / twocalls / slow，`stream:true` 时回 SSE | `scripts/ai-fake-endpoint.py` |
| e2e 一键脚本 | 起假端点 → `core-checks --e2e URL`；日志写到新建的 `/tmp/metcatty-ai-e2e-<时间>/` | `scripts/ai-e2e.sh` |
| D-01 | `AIToolCall`/`AIMessage` 手写容错解码；`AIClient.decodeCompletion` 先认错误体，坏 choice 跳过，解码失败带 codingPath + 前 300 字 | `Sources/MetcattyCore/AIClient.swift`、`AI/AIJSON.swift` |
| D-02 | `reasoningContent` + `extraFields`（未知非空字段）按 Netcatty 规则回传：带 tool_calls 或跟在 tool 后的 assistant | 同上，`AIClient.wireMessages` |
| D-03 | `AIAgentEngine`（按轮 generation、`isCurrent`、同步 `stop()`/`reset()` 返回旧 task 可 await、停止时补 cancelled 结果、发请求前 `AIToolHistory.repair`）；`ApprovalBroker`（唯一 resolve、`withTaskCancellationHandler`） | `Sources/MetcattyCore/AI/` |
| D-10（编码一半） | 无 tool_calls 的 assistant 写 `""`；有 tool_calls 且无文本写 null；空回复不进历史 | 同上 |
| D-11（取消一半） | `URLError(.cancelled)` / `CancellationError` 不显示错误 | `AIClient.isCancellation` |
| D-08 | “键入到终端”改 `deliverInput`，只键入不回车 | `Sources/Metcatty/AI/AIAgentModel.swift` |
| D-09（键盘一半） | 删 `.defaultAction`；卡片可获焦，获焦时 ⌘↩ 批准（仅最早一张）、Esc 拒绝、单独回车被吞掉；其余卡片显示“排队中” | `Sources/Metcatty/AI/AIAgentPanel.swift` |
| 顺带 | D-19（tools 改计算属性 `toolSchemas`）；system prompt 每次请求重建、OSC 7 转路径（D-13 的一部分）；`finish_reason` length / content_filter 提示（D-21 逻辑） | — |

验证：`swift build`、`swift build -c release`、`swift run core-checks`（含 4 个竞态场景）、`scripts/ai-e2e.sh`（9 个端到端场景）、`scripts/bundle.sh` 全部通过；AI 核心文件在 `-swift-version 6` 下类型检查无告警；严格并发构建项目源码 0 告警。

未做 / 待手动核对：
- GUI 手动核对未做：开广播时“键入到终端”只到当前标签页；焦点不在卡片时回车不批准；⌘↩ / Esc 行为。
- `notools` 场景目前仍是 400 报错（降级属于阶段 2）。
- 执行层（D-06/D-07）未动：停止时正在跑的命令可能继续在后台运行，历史里记为 “Cancelled while running”。

## 任务状态（规格阶段）

| 任务 | 产出 | 状态 |
| --- | --- | --- |
| 1. 诊断现有 AI 异常 | `diagnosis.md`（304 行） | ✅ 完成 |
| 2. 附录 A 提供商 | `spec-appendix-providers.md`（1018 行） | ✅ 完成 |
| 2. 附录 B 线协议 | `spec-appendix-protocols.md`（约 2220 行） | ✅ 完成（12-11）：补了 2.7–2.12、3.6–3.11、4.6–4.11，新增 8.5 `AIStreamEvent`、8.6 非流式请求、8.7 序列化规则、8.8 Codable 草案；旧的 8 条未确认已全部核实，剩 6 条需实测 |
| 2. 附录 C 工具与执行 | `spec-appendix-tools.md`（约 3930 行） | ✅ 完成（12-11）：§3 执行机制、§4 结果上下文、§5 Metcatty 映射、§6 未确认 U-01–U-15 |
| 2. 附录 D 权限与安全 | `spec-appendix-safety.md`（1248 行） | ✅ 完成（12-11）：§3 黑名单、§4 HostAIPermission（Netcatty 中是死代码）、§5 脱敏、§6 落地建议、§7 未确认 11 项 |
| 2. 附录 E System Prompt 与会话上下文 | `spec-appendix-prompt-context.md`（1234 行） | ✅ 完成 |
| 2. 附录 F 聊天面板与设置页 UI | `spec-appendix-ui.md`（约 1455 行） | ✅ 完成（12-11）：§4 设置页、§5 文案对照、§6 SwiftUI 建议、§7 未确认 U1–U10 |
| 2. 主文档（11 章 + 一致性检查） | `netcatty-catty-spec.md`（900 行） | ✅ 完成（12-14）：11 章 + 附 1 诊断→修复对照 + 附 2 一致性检查 + 附 3 未确认总表 |

## 附录中的关键结论（写主文档时要用）

- 终端执行：在用户可见的 PTY 里执行；用随机标记 `_S` / `_E:<rc>` 判断边界并取退出码；无输出超时默认 60 s；取消发 `\x03`；发送前最多等 30 s 让 shell 回到提示符。Metcatty 改用 `deliverInput`，可修 D-08；主路径不再另开进程或通道，从根上避开 D-06/D-07（附录 C §3、§5.4）
- 同一会话的工具调用串行执行，不同会话可以并行；结果截断按头 20%、尾 80%，原文用 `tool_output_read` 读回（附录 C §3.6、§4）
- P0 工具：`get_environment`、`terminal_execute`、`terminal_read_context`、`tool_output_read`；暂不做 23 个（附录 C §5）
- D-03：每轮带编号；审批走统一入口；停止时给未完成的工具调用补“已取消”结果；发请求前做历史修复（附录 D §6）
- D-09：回车永远不批准；焦点在卡片上时 ⌘↩ 批准、Esc 拒绝；黑名单在弹卡片之前检查（附录 D §6.4、附录 F §6.4）
- D-12：用 Foundation 的 `.full` 解析 Markdown，按 `presentationIntent` 拆成块渲染，不引入新依赖（附录 F §6.5）
- D-01/D-02：容错解码草案见附录 B §8.8；`reasoning_content` 回传见附录 B §5.2
- AI 面板快捷键沿用现有的 `⌥⌘I`（附录 F）

## 诊断结论摘要（详见 diagnosis.md）

- P0：D-01 解码不容错（15 个样例中 7 个失败）；D-02 不回传 `reasoning_content`（DeepSeek 思考模式 + 工具调用第二轮返回 400）；D-03 停止/重置与审批 continuation 竞态（卡片永久挂起、旧循环写入新会话）
- P1：D-04 非流式；D-05 baseURL 规范化；D-06/D-07 本地与 SSH execute 缺陷；D-08 键入走了广播；D-09 回车直接批准且没有黑名单；D-10 不支持工具的模型无降级；D-11 取消被显示成错误；D-12 Markdown 只解析行内语法；D-13 system prompt 不随会话更新
- 复现脚本：原在 `/tmp/metcatty-ai-diag/`，已被系统清理，需重建

## 下次继续

阶段 0–5 已完成。先做阶段 5 的 GUI 手动核对（见上面“未做”第一条），再进入阶段 6（P2 能力）：P2 工具 25 个（Vault 增删改/分组/备注/身份、片段增删改、端口转发规则增删改、sftp_download/upload、url_fetch/web_search、附件、session_recover）、主机级 `Host.aiMode`、可逆假名隐私模式、网络搜索与 `url_fetch`、附件、上下文管理 P2、全局作用域、跳转导航与代码高亮；以及阶段 5 差距里的工作区作用域、`/chats`、`/rebind`、授权规则导入导出、`normalize`/`disabled` 等。回归：`scripts/ai-e2e.sh`（core-checks）、`scripts/ai-chat-selftest.sh`（聊天运行时）、`METCATTY_AI_SELFTEST`（执行层；SSH 部分需临时 sshd，须先征得用户同意）。

阶段 6 实施计划已出（2026-12-21）：`docs/ai/stage6-plan.md`（批次、文件归属、验收、待决定事项），调研草稿 `docs/ai/stage6/part-tools.md`、`docs/ai/stage6/part-platform.md`；2026-12-25 已评估并修订，首要目标是内存占用和程序体积尽可能小。**第一个批次是 6.R 资源瘦身**（计划 §3.0，尚未开工，不依赖待决定事项）；6.0 开工前先处理计划第 6 节其余的待决定事项（D21、D22 已定）。

## 注意事项（规格阶段）

- 12-09 那次运行因 API 额度不足（403 quota）中断，附录 C/D 节点耗费约 2500 万 token 却没有落盘。12-11 这次改为每写完一节就存盘，附录 B 的子代理同样撞上 5 小时额度上限失败，但内容已经落盘，只剩目录和汇总由主会话补齐。并行节点会同时消耗额度，开始前先确认余额。
- 约束：只写 `docs/ai/` 下的文档，不改源码，不安装软件，不 git commit，不删除文件。
