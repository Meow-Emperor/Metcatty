# 附录 F：Catty Agent 聊天面板与设置页界面规格

> 来源：Netcatty 源码（根 `Netcatty/Netcatty`）。证据标注：【源码】相对路径:行号；【未确认】表示源码中未找到或无法确定。
> 范围：仅内置 Catty Agent。外部 Agent（Claude Code、Codex、Copilot CLI、Cursor、Codebuddy、Grok）及其卡片、AgentSelector、插件、外部 MCP 界面为“范围外”，只列名称。
> 相关附录：附录 A（spec-appendix-providers.md，提供商字段）、附录 E（spec-appendix-prompt-context.md，会话模型/标题/停止/快捷消息/斜杠命令/导出逻辑）、diagnosis.md（D-09、D-12、D-14/D-15、D-22）。

## 1. 聊天面板整体布局

### 1.1 线框图

会话视图（有消息、正在等待审批）：

```
┌──────────────────────────────────────────────┐
│ [Catty Agent ▾]           [↶][⇩][🕘][＋][✕] │ ← 顶栏，高 32px（h-8）
├──────────────────────────────────────────────┤
│                                     (≡) 跳转 │ ← ChatJumpNav：≥3 条用户消息才显示
│             「加载更早的 N 条消息」           │ ← 尾部窗口之外还有消息时显示
│                       ┌──────────────────┐   │
│                       │ 用户气泡（纯文本）│   │ ← 右对齐，最大宽度 95%
│                       │ [📎附件 chips]    │   │
│                       └──────────────────┘   │
│ ▸ 已思考 3s  预览前 60 字…                   │ ← ThinkingBlock
│ ▸ 活动 · 用量 12.3k 输入 … 输出 …            │ ← AgentActivityGroup（含 token 用量）
│ 助手正文（块级 Markdown，左对齐，满宽）       │
│ ┌ ▾ 使用了 3 个工具 ───────────────────────┐ │ ← ToolCallGroup
│ │ ▸ $ df -h                           ✓    │ │
│ │ ▸ $ cat /etc/os-release             ✓    │ │
│ └──────────────────────────────────────────┘ │
│ ┌ ⚠ $ systemctl restart nginx    （待审批）┐ │ ← 审批卡片（黄色边框）
│ │ 目标: web-01                              │ │
│ │ 会话 / Shell / 工作目录 / 原因            │ │
│ │ 原始命令 [展开][复制命令]                 │ │
│ │ 提示：Enter 批准，Esc 拒绝（Netcatty）    │ │
│ │ [拒绝]   [批准一次]   [始终允许]          │ │
│ └──────────────────────────────────────────┘ │
│ ● ● ●（流式指示：尚无正文和思考时）          │
│                     (↓)                       │ ← 不在底部时显示的“回到底部”按钮
├──────────────────────────────────────────────┤
│ [面板命令提示 / 模型目录警告条（可关闭）]     │
│ ┌──────────────────────────────────────────┐ │
│ │ ══════ 拖动调整高度 ══════               │ │ ← 112–420px，默认 128
│ │ [终端选区·12 行 ✕] [image.png ✕]         │ │ ← 草稿附件
│ │ 向 Catty Agent 提问…                     │ │ ← textarea
│ │ [+] [OpenAI · gpt-5 ▾] [思考:高 ▾] [确认▾]│ │
│ │                              ◔ 32%  (↑) │ │ ← 上下文用量环 + 发送/停止
│ └──────────────────────────────────────────┘ │
└──────────────────────────────────────────────┘
```

草稿视图（空会话）：消息区居中显示 `ai.chat.emptyHint`；当前作用域有历史会话时，输入框上方显示“最近”列表（最多 3 条，标题 + 相对时间）和“查看全部”链接（打开历史抽屉）。【源码】components/AIChatPanelContent.tsx:504-531、components/ai/ChatMessageList.tsx:498-505

历史视图：历史抽屉**替换**消息区和最近列表（不是浮层），输入框仍在底部。【源码】components/AIChatPanelContent.tsx:427-440

### 1.2 结构层次

| 层 | Netcatty 组件 | 说明 | 证据 |
|---|---|---|---|
| 容器 | `AIChatSidePanel`（memo）→ `AIChatSidePanelActive` | 状态与发送逻辑；不可见但有消息、草稿或流的面板保持挂载（`inert` + `aria-hidden`），空面板卸载 | 【源码】components/AIChatSidePanel.tsx:234-244、2632-2639、2950-2974 |
| 视图 | `AIChatPanelContent` | 顶栏 → 插件上下文条（范围外）→ 历史抽屉或（消息列表 + 插件推荐（范围外）+ 最近列表）→ 提示条 → 输入框 | 【源码】components/AIChatPanelContent.tsx:281-630 |
| 面板视图状态 | `aiPanelViewState` | 每个作用域 `draft` / `session(sessionId)` 两种模式；新对话 = draft；发送时 draft 转为新会话 | 【源码】components/ai/aiPanelViewState.ts:36-176；逻辑见附录 E §2.2 |

作用域键为 `${scopeType}:${scopeTargetId}`（terminal / workspace / global），每个作用域有独立的草稿、当前会话和面板视图。【源码】components/AIChatSidePanel.tsx:365；会话归属规则见附录 E §2.2。

### 1.3 位置与尺寸

| 项 | Netcatty | Metcatty 建议 | 证据 |
|---|---|---|---|
| 位置 | 终端层“侧面板”的一个标签页（与脚本、SFTP、主题、笔记等共用），位置可选 left / right / bottom，默认 `left`（键 `netcatty_side_panel_position`） | 保持现有 `.inspector` 挂在 ContentView 右侧；不做位置切换（P2） | 【源码】components/TerminalLayer.tsx:893-896 |
| 宽度 | 默认 420，最小 280，最大 1200，同时保证终端区域至少 320；宽度持久化（`STORAGE_KEY_SIDE_PANEL_WIDTH`） | `.inspectorColumnWidth(min: 280, ideal: 420, max: 1200)`；宽度由系统记忆 | 【源码】application/state/terminalSidePanelWidth.ts:1-3、components/TerminalLayer.tsx:888-892 |
| 顶栏高度 | 32px（`h-8 shrink-0`） | 32pt | 【源码】components/terminalLayer/terminalSidePanelChrome.ts:1 |
| 输入框高度 | 最小 112、默认 128、最大 `min(420, 面板高 − 112)`，用户可拖动 | 同 | 【源码】components/ai/chatInputResize.ts:1-10 |

### 1.4 打开方式与快捷键

| 方式 | Netcatty 行为 | 证据 |
|---|---|---|
| 顶部标签栏 ✨ 按钮（tooltip `topTabs.aiAssistant`） | 派发 `netcatty:toggle-ai-panel` 事件；当前标签页的侧面板已是 AI 时关闭侧面板，否则切换到 AI 标签；Vault 页不响应 | 【源码】components/TopTabs.tsx:1313-1326、components/TerminalLayer.tsx:2380-2394 |
| 快捷键 | **没有 AI 专用快捷键**；通用“切换侧面板” `⌘ + \`（PC `Ctrl + \`） | 【源码】domain/models/keyBindings.ts:309 |
| 关闭 | 顶栏 ✕（仅当宿主传入 `onClosePanel`） | 【源码】components/AIChatPanelContent.tsx:357-372 |
| 设置入口 | AgentSelector 中“管理 Agent”→ 打开设置窗口（`openSettingsWindow`） | 【源码】components/AIChatSidePanel.tsx:1691-1693 |

Metcatty 建议：工具栏按钮 + 菜单项“显示/隐藏 AI 助手”，快捷键建议 `⌥⌘A`（P1，Netcatty 无对应项，属新增，需检查与现有快捷键是否冲突【未确认】）；面板打开时焦点进入输入框。

## 2. 组件清单与交互细节

优先级：**P0** = 首个可用版本必须有；**P1** = 第二批；**P2** = 可延后。通用状态缩写：空 / 流式中 / 等待审批 / 出错 / 已停止。

### 2.0 组件总表

| # | 组件 | Netcatty 源 | 优先级 |
|---|---|---|---|
| 1 | 顶栏（标题、撤销上一轮、导出、历史、新对话、关闭） | AIChatPanelContent.tsx:285-375 | P0（撤销 P1、导出 P1） |
| 2 | 历史抽屉（作用域列表、搜索、重命名、删除、分批加载） | AIChatSessionHistoryDrawer.tsx | P0（搜索/重命名 P1；导入导出备份、“全部聊天”管理器 P2） |
| 3 | 最近会话（空状态） | AIChatPanelContent.tsx:504-531 | P1 |
| 4 | 消息列表与气泡 | ai/ChatMessageList.tsx | P0 |
| 5 | 思考块 | ai/ThinkingBlock.tsx | P1 |
| 6 | 工具调用组 | ai/ToolCallGroup.tsx | P0 |
| 7 | 工具调用卡片 / 审批卡片 | ai-elements/tool-call.tsx | P0 |
| 8 | 终端工具结果卡片（TerminalArtifact） | ai/toolArtifacts/Terminal* | P1；Vault / RemoteDesktop / Plugin 工件：范围外 |
| 9 | 活动与用量（AgentActivityGroup） | ai/AgentActivityGroup.tsx | P2（用量行 P1） |
| 10 | 上下文用量环 | ai/ChatInput.tsx:1200-1213 | P1 |
| 11 | netcatty-file 文件回复卡片 | ai/ChatFileReply.tsx | P2 |
| 12 | 跳转导航 + 回到底部按钮 | ai/ChatJumpNav.tsx、ai-elements/conversation.tsx | 回到底部 P0；跳转导航 P2 |
| 13 | 输入框（textarea、附件、拖动调高、发送/停止） | ai/ChatInput.tsx、ai-elements/prompt-input.tsx | P0 |
| 14 | 模型选择器（Catty 提供商切换模式） | ai/ComposerModelPicker.tsx | P0（置顶/最近/自定义 ID P1） |
| 15 | 思考深度芯片 | ai/ComposerThinkingChip.tsx | P1 |
| 16 | 权限模式芯片（observer / confirm / auto） | ai/ChatInput.tsx:1905-1960 | P1 |
| 17 | 斜杠命令弹层 | ai/SlashCommandPicker.tsx | P1 |
| 18 | 导出菜单 | ai/ConversationExport.tsx | P1 |
| 19 | 提示条（面板命令输出、模型目录警告、加载中） | AIChatPanelContent.tsx:535-581 | P2 |
| 20 | 撤销上一轮 / 从此处分叉 | AIChatSidePanel.tsx:1096-1171、2258-2286 | 撤销 P1；分叉 P2 |
| 21 | 迭代上限提示 + “继续”按钮 | ChatMessageList.tsx:873-883 | P1 |
| 22 | 图片预览灯箱（缩放、拖动） | ChatMessageList.tsx:1076-1120 | P2 |
| — | AgentSelector、外部 Agent 卡片（Claude Code、Codex、Copilot CLI、Cursor、Codebuddy、Grok）、Codex 用户输入卡、Codebuddy elicitation 卡、Codex steer、插件上下文条与推荐提示、外部 MCP 审批宿主、Vault 笔记 @ 引用、用户 Skills | — | 范围外 |

### 2.1 顶栏（P0）

| 元素 | 行为 | 可用条件 | 证据 |
|---|---|---|---|
| 左侧 Agent 选择器 | Netcatty 为 AgentSelector（范围外）。Metcatty 只显示静态标题“Catty Agent”，可加一个“设置”小按钮打开 AI 设置页 | — | 【源码】AIChatPanelContent.tsx:292-303 |
| ↶ 撤销上一轮（P1） | 删除最后一轮（在新分支会话中），把该轮用户输入、附件、Skill 合并回输入框（已输入的文字放后面），toast `ai.chat.undoLastTurnNotice`（提醒工具副作用不会回滚）；防连点 | `!sending && !isStreaming && canUndoLastTurn`（边界不在压缩前缀内，也不在工具调用和结果之间） | 【源码】AIChatPanelContent.tsx:305-320、AIChatSidePanel.tsx:1096-1171 |
| ⇩ 导出 | 见 §2.17 | 会话有消息 | 【源码】ConversationExport.tsx:56 |
| 🕘 历史 | 切换历史抽屉 | `!sending` | 【源码】AIChatPanelContent.tsx:329-342 |
| ＋ 新对话 | 清空当前作用域草稿 → 进入 draft 视图 → 关闭历史 | `!sending` | 【源码】AIChatSidePanel.tsx:1678-1689 |
| ✕ 关闭 | 关闭面板 | 始终 | 【源码】AIChatPanelContent.tsx:357-372 |

`sending` 指“发送前置步骤进行中”（同步提供商配置、加载模型目录）或“撤销上一轮进行中”，此时顶栏按钮全部禁用。【源码】AIChatSidePanel.tsx:2642

### 2.2 历史抽屉（P0 / P1）

| 项 | 规则 | 证据 |
|---|---|---|
| 列表来源 | 当前作用域可见的历史会话（`getScopedHistorySessions`，规则见附录 E §2.2） | 【源码】AIChatSidePanel.tsx:453-467 |
| 标签 | 有全局管理器时显示两个标签：“当前范围”/“全部聊天”（后者为 GlobalAIChatSessionManager：按 Agent 过滤、多选、批量删除、批量重新生成标题、重新绑定作用域、单条导出）→ Metcatty P2 | 【源码】AIChatSessionHistoryDrawer.tsx:120-150、AIChatSidePanel.tsx:2552-2599 |
| 分组 | 当前范围列表**不按日期分组**，平铺显示 | 【源码】AIChatSessionHistoryDrawer.tsx:296-375 |
| 行 | 标题（空标题显示 `ai.chat.untitled`）+ 相对时间（按最后一条消息时间）+ 悬停出现的 ✎ 重命名 / 🗑 删除；当前会话高亮；整行可点击，Enter / 空格也可选中 | 【源码】AIChatSessionHistoryDrawer.tsx:297-372 |
| 相对时间 | <1 分钟“刚刚”；<60 分钟“{n} 分钟前”；<24 小时“{n} 小时前”；<7 天“{n} 天前”；否则本地化“月 日” | 【源码】AIChatSessionHistoryDrawer.tsx:390-401 |
| 分批渲染 | 每批 80 条，底部“加载更多（还有 {n} 条）”；列表或查询变化时重置 | 【源码】AIChatSessionHistoryDrawer.tsx:40、70-74、290-295 |
| 搜索（P1） | 顶部搜索框 + 清除按钮；分片异步扫描（`setTimeout(0)` 让出主线程），扫描中显示 `ai.chat.searchingSessions`；无会话 `noSessions`，无匹配 `noMatchingSessions`；支持拼音匹配；索引缓存上限 64 个会话 / 400 万字符（推断包含消息正文） | 【源码】application/state/useSessionHistorySearch.ts:10-103、application/state/sessionHistorySearch.ts:35-36 |
| 重命名（P1） | 点 ✎ → 行内输入框自动聚焦；Enter 提交、Esc 取消、失焦提交；trim 后为空则不提交。也可用 `/rename 标题`；成功 toast `ai.chat.renameDone` | 【源码】AIChatSessionHistoryDrawer.tsx:100-111、316-336；AIChatSidePanel.tsx:557-569 |
| 删除 | **无确认对话框**，直接删除；若会话正在流式输出先停止；删除的是当前会话或作用域内最后一个会话时，关闭抽屉并进入新草稿。Metcatty 建议加撤销 toast 或确认（P1） | 【源码】AIChatSidePanel.tsx:2288-2328 |
| 菜单（P2） | “…”菜单：多选模式（仅全部聊天）、导入会话、导出会话（整库 JSON 备份，按 id 合并，新者胜） | 【源码】AIChatSessionHistoryDrawer.tsx:155-220、AIChatSidePanel.tsx:677-701 |
| 选择会话 | 切到该会话视图并关闭抽屉；`sending` 时点击无效 | 【源码】AIChatSidePanel.tsx:2247-2256、AIChatPanelContent.tsx:432 |

### 2.3 消息列表与气泡（P0）

| 项 | 规则 | 证据 |
|---|---|---|
| 过滤 | `role === 'system'` 不显示 | 【源码】ChatMessageList.tsx:409-412 |
| 用户气泡 | 右对齐，最大宽 95%，圆角，primary 色 25% 边框、12% 背景；正文按**纯文本**显示（保留换行，不解析 Markdown） | 【源码】ai-elements/messageShell.tsx:13-38、ChatMessageList.tsx:812-813 |
| 用户附件 | 图片缩略图（最大 120×200，点击打开灯箱）；终端选区 chip（终端图标 + 文件名）；笔记 chip（范围外）；普通文件 chip；内容不可用时显示 `ai.chat.attachmentContentUnavailable` | 【源码】ChatMessageList.tsx:768-810 |
| 助手消息 | 左对齐满宽，内部顺序：思考块 → 活动/用量 → 正文（Markdown，经 ChatFileReply）→ 历史未解决工具调用组 → 状态文本（shimmer）→ 迭代上限提示 → 错误框 → “从此处分叉” | 【源码】ChatMessageList.tsx:744-914 |
| 流式指示 | 正在流式且最后一条助手消息还没有正文和思考时，显示三个跳动圆点 | 【源码】ChatMessageList.tsx:1045-1051 |
| 错误框 | 红色边框 + AlertCircle，`errorInfo.message` 全文换行显示；`retryable` 时附 `ai.chat.retryHint`（**只有提示，没有重试按钮**） | 【源码】ChatMessageList.tsx:886-897 |
| 迭代上限 | `iterationLimit` 存在时显示 `ai.chat.iterationLimitReached`（含上限数）+ “继续”按钮（发送 `ai.chat.continue` 文本）；流式中禁用 | 【源码】ChatMessageList.tsx:873-883、AIChatPanelContent.tsx:246 |
| 从此处分叉（P2） | 悬停显示；只对“安全边界”上的已完成助手消息显示，流式中全部隐藏；点击复制前缀为新会话并切换，toast `ai.chat.forkCreated` | 【源码】ChatMessageList.tsx:900-914、AIChatSidePanel.tsx:2265-2286 |
| 复制 / 重试 / 编辑 | Netcatty 消息上**没有**复制、重试、编辑按钮。代码块复制由 Streamdown 自带；命令复制在审批卡片；“编辑”由“撤销上一轮”代替（把上一轮输入放回输入框） | 【源码】ChatMessageList.tsx（全文无 copy/retry/edit 按钮，grep 结果仅 893-894 retryHint） |
| Metcatty 建议 | 助手消息悬停显示“复制全文”（P1，新增）；`retryable` 错误下加“重试”按钮，重发上一条用户消息（P1，新增）；编辑沿用“撤销上一轮”（P1） | — |

消息状态：

| 状态 | 表现 |
|---|---|
| 空 | `ai.chat.emptyHint` 居中；有历史时显示最近列表 |
| 流式中 | 最后一条助手消息正文增量渲染；无内容时三点指示；思考块展开；工具组展开 |
| 等待审批 | 审批卡片出现在列表底部（最后一条助手消息的未完成工具调用），自动滚入视图 |
| 出错 | 错误框；流式状态结束；`executionStatus === 'error'` 时最后的待处理工具组默认折叠 |
| 已停止 | `executionStatus` 由 running 改为 cancelled，清空 statusText；未完成的工具调用显示为“中断”（Slash 图标），放在折叠的工具组里（逻辑见附录 E §5.3）【源码】AIChatSidePanel.tsx:577-595、ChatMessageList.tsx:851-868 |

### 2.4 思考块 ThinkingBlock（P1）

| 状态 | 表现 | 证据 |
|---|---|---|
| 流式中 | 自动展开；标题 `ai.chat.thinking`（shimmer）+ 每秒更新的已用时间；内容区最高 144px（max-h-36），自动滚到底 | 【源码】ai/ThinkingBlock.tsx:47-70、95-106、119-127 |
| 结束 | 自动折叠；标题 `ai.chat.thoughtFor`（{duration}，取 `thinkingDurationMs` 或计时）或 `ai.chat.thought`；折叠时显示前 60 字预览 | 【源码】ai/ThinkingBlock.tsx:40-46、74-112 |
| 交互 | 点击标题展开/折叠（`aria-expanded`） | 【源码】ai/ThinkingBlock.tsx:79-90 |

“流式中”的判定：本消息是最后一条助手消息、会话正在流式、且**正文还为空**。【源码】ChatMessageList.tsx:747-752

### 2.5 工具调用组 ToolCallGroup（P0）

- 连续的 `role === 'tool'` 消息合并为一组；组内只有 1 个结果时不显示组头，直接显示卡片。【源码】ChatMessageList.tsx:592-704
- 组头：▸/▾ + `ai.chat.usedTools`（{n}）。默认展开条件：后面还没有助手回复（Agent 仍在工作）；转为“已解决”时自动折叠一次，之后尊重用户操作。【源码】ai/ToolCallGroup.tsx:25-55、ChatMessageList.tsx:620-622
- 最后一条助手消息中**尚无结果**的工具调用，放在所有工具结果之后单独成组（时间顺序），`executionStatus !== 'error'` 时展开。【源码】ChatMessageList.tsx:917-938

### 2.6 工具调用卡片与审批卡片（P0）

卡片状态（图标与配色）：

| 状态 | 条件 | 图标 / 边框 | 证据 |
|---|---|---|---|
| 等待审批 | `approvalStatus === 'pending'` 且尚未响应 | ShieldAlert 黄；黄色 30% 边框、4% 背景 | 【源码】ai-elements/tool-call.tsx:448-458 |
| 执行中 | `isLoading`（流式中、执行状态 running、非 pending） | Loader2 旋转（蓝） | 【源码】tool-call.tsx:459-460、ChatMessageList.tsx:560 |
| 中断 | 历史消息里未完成且不再 pending | Slash（灰） | 【源码】tool-call.tsx:461-462 |
| 出错 | `isError` | XCircle 红 | 【源码】tool-call.tsx:463-464 |
| 完成 | 有 `result` | CheckCircle2 绿 | 【源码】tool-call.tsx:465-466 |
| 已批准 / 已拒绝 | 审批已处理 | 头部徽标 `ai.chat.toolApproved` / `ai.chat.toolDenied`；绿 / 红边框 | 【源码】tool-call.tsx:450-454、521-530 |

卡片结构：头部（▸/▾ + `$ 命令` 等宽截断，悬停 tooltip 显示最多 240 字；没有命令时显示工具名）；展开后显示参数和结果（结果为格式化文本）。【源码】tool-call.tsx:12、472-520、245-272

审批卡片额外内容与交互：

| 项 | 规则 | 证据 |
|---|---|---|
| 目标 | `ai.chat.targetLabel: <主机/会话标签>` 醒目显示 | 【源码】tool-call.tsx:533-537 |
| 执行上下文 | 会话 ID、Shell、工作目录、原因（`approvalSession` / `approvalShell` / `approvalCwd` / `approvalReason`） | 【源码】tool-call.tsx:545-578 |
| 原始命令 | 标签 `ai.chat.rawCommand`；超过 180 字或含换行时显示“展开/收起”；收起最高 144px，展开最高 384px；“复制命令”成功后 1.5 秒显示 `ai.chat.commandCopied` | 【源码】tool-call.tsx:14-18、352-356、379-386、580-612 |
| 命令冻结 | 进入 pending 时冻结要审阅的命令文本，之后参数再变也不替换（防止审阅中被偷换） | 【源码】tool-call.tsx:425-445 |
| 参数 | 命令被解包或参数中有额外上下文时，另外显示完整调用参数（`ai.chat.approvalInvocation`） | 【源码】tool-call.tsx:346-351、635-640 |
| 按钮 | `ai.chat.reject` / `ai.chat.approveOnce` / `ai.chat.alwaysAllow`；“始终允许”在 `allowSession === false` 或该能力属于“每次都要审批”时隐藏；任一按钮按下后卡片立即进入“已响应”，防重复 | 【源码】tool-call.tsx:362-377、660-692；ChatMessageList.tsx:543-560 |
| 始终允许的效果 | 由能力 ID + 参数生成授权规则（`buildGrantsFromApproval`）持久化到“权限授权”列表（设置页 §4.6） | 【源码】ChatMessageList.tsx:271-289 |
| 自动定位 | pending 时卡片 `scrollIntoView(block: end)`、自动展开、100ms 后**把焦点放到“批准一次”按钮** | 【源码】tool-call.tsx:416-423 |
| 键盘（Netcatty） | 卡片获焦时 Enter = 批准一次（来自嵌套按钮的 Enter 除外），Esc = 拒绝；其他按键、点击、滚动视为“正在审阅”，重置空闲自动拒绝计时 | 【源码】tool-call.tsx:357-361、394-414、474-478 |
| 提示 | `ai.chat.toolApprovalHint` | 【源码】tool-call.tsx:656-659 |

> **D-09 注意**：Netcatty 自动把焦点放到“批准”并让 Enter 批准，正是 D-09 指出的风险模式。Metcatty **不照搬**：不自动聚焦“批准”，不使用 `.defaultAction`，Enter 不批准（键盘方案见 §6.4）。

### 2.7 终端工具结果卡片（P1）

`terminal_execute` 等终端工具的结果由 `parseTerminalToolArtifact` 识别后用 TerminalArtifactCard 显示（命令、输出、退出码等）；识别失败时退回普通 ToolCall 卡片。Vault、RemoteDesktop、Plugin 工件为范围外。【源码】ChatMessageList.tsx:653-664；卡片字段细节【未确认】（未逐行阅读 TerminalArtifactCard.tsx）。

### 2.8 活动与用量 AgentActivityGroup（P2，用量行 P1）

- 有 `agentActivities` 或 `usage` 时显示在助手消息顶部；流式中默认展开。标题 `ai.chat.activity.title`。【源码】ai/AgentActivityGroup.tsx:38-56
- 活动类型：计划更新 `plan_update`（`activity.plan`）、网页搜索 `web_search`（`activity.webSearch`）、文件变更 `file_change`（`activity.fileChanges`，每项按 `activity.file.<kind>` 标注）。【源码】AgentActivityGroup.tsx:61-120
- **用量行**：`用量 [~]总数 · 输入 n · 输出 n [· 缓存 n] [· 推理 n]`；`estimated` 时总数前加 `~`；token 数按 k/M 缩写（`formatTokens`）。【源码】AgentActivityGroup.tsx:139-147

### 2.9 上下文用量环（P1）

- 位置：输入框底栏右侧、发送按钮左边。仅 Catty Agent，且**收到真实 context snapshot 之前不显示**（不显示 0% 占位）。【源码】AIChatSidePanel.tsx:1083-1085
- 百分比 = `inputTokens / contextWindow`，限制在 0–100；≥80% 红、≥50% 琥珀、否则绿；tooltip `ai.chat.contextUsage`（`{used}` / `{max}`，估算值前加 `~`）。【源码】ai/ChatInput.tsx:1200-1213
- 与 `/compact` 配合：`canCompact = Catty && 有会话 && 非流式 && 有提供商 && 模型非空`。【源码】AIChatSidePanel.tsx:1090-1094

### 2.10 netcatty-file 文件回复（P2）

| 项 | 规则 | 证据 |
|---|---|---|
| 识别 | 助手正文中语言标签为 `netcatty-file` 的围栏代码块，块内**恰好一行** JSON `{"name": "...", "content": "..."}`；每条消息最多 4 个；单块编码长度上限 6×256KB+1024；JSON 不合法时原样显示为普通代码块 | 【源码】domain/chatTextFileOffers.ts:3-46 |
| 校验 | `name` ≤128 字、不以 `.` 开头、必须带扩展名、扩展名 ∈ txt/md/csv/tsv/json、不含 `/\:<>"|?*` 和控制字符、不是 Windows 保留名；`content` ≤256KB（UTF-8 字节）且不含 `\0` | 【源码】domain/chatTextFile.shared.mjs:1-19 |
| 流式中 | **不解析**，按普通 Markdown 渲染，结束后再识别 | 【源码】ai/ChatFileReply.tsx:52-53 |
| 卡片 | 文件图标 + 文件名 + `deliveredTextFile.source`；“预览/隐藏预览”；“保存”（保存中禁用）；保存结果 saved / exists / failed / unavailable 行内提示；用户取消不提示；预览最多 32KB，超出显示 `previewPartial` | 【源码】ai/ChatFileReply.tsx:9-48 |

Metcatty：保存用 `NSSavePanel`，默认文件名取 `name`，永远不把 `name` 当路径。

### 2.11 跳转导航与回到底部（回到底部 P0，跳转 P2）

- **回到底部**：消息区底部居中 28px 圆形 ↓ 按钮，仅在不处于底部时显示；点击滚到底并解除跳转固定。【源码】ai-elements/conversation.tsx:24-52、ChatMessageList.tsx:1059
- **跳转导航**：右上角 28px 圆形按钮（tooltip `ai.chat.jumpNav`），用户消息 ≥3 条时显示；弹出列表每项为“序号 + 用户消息前 36 字”（空消息显示 `ai.chat.jumpUntitled`）；点外部关闭。【源码】domain/chatJumpNav.ts:5-55、ai/ChatJumpNav.tsx:28-147
- 选择条目：停止自动跟随 → 扩大尾部渲染窗口确保目标已渲染 → `scrollIntoView(smooth, start)`；目标在流式期间保持“固定”，直到流结束后用户回到底部或点 ↓。【源码】ChatMessageList.tsx:428-456、ChatJumpNav.tsx:49-81

### 2.12 输入框 ChatInput（P0）

| 项 | 规则 | 证据 |
|---|---|---|
| 高度 | 不是按内容自动增高，而是**整个输入卡片固定高度、用户拖动调整**：顶部拖动条（`ai.chat.resizeInput`）上下拖；获焦时 ↑/↓ 每次 ±16；范围 112 – min(420, 面板高−112)，默认 128；textarea 在卡片内滚动 | 【源码】ai/chatInputResize.ts:1-45、ChatInput.tsx:510-525、1270-1285 |
| Metcatty 建议 | 采用“随内容自动增高（1 行到上限）+ 可拖动设上限”的组合（P1）；P0 先做固定 112–200 自动增高即可 | — |
| 占位符 | `ai.chat.placeholder`（含 `{agent}` = “Catty Agent”）；无 agent 名时 `placeholderDefault` | 【源码】ChatInput.tsx:1021-1023 |
| Enter | Enter 发送；Shift+Enter 换行；输入法组合中（`isComposing`）忽略 | 【源码】ai-elements/prompt-input.tsx:95-108 |
| 弹层键盘 | 斜杠弹层或 @ 主机弹层打开时，↑/↓ 移动、Enter 选择、Esc 关闭弹层（优先于发送） | 【源码】ChatInput.tsx:888-1000 |
| Esc 停止 | Netcatty **没有** Esc 停止；停止方式为发送按钮变成的 ■ 停止按钮或 `/stop`。Metcatty 建议：输入框获焦、正在流式、且没有弹层打开时 Esc = 停止（P1，新增） | 【源码】prompt-input.tsx:168-200；ChatInput.tsx:1035-1038 |
| 附件入口 | “+”菜单：分组标题 `menuContext`；`menuFiles`（文件）、`menuImage`（`accept="image/*"`，可多选）、`menuMentionNote`（范围外）、`menuMentionHost`（插入 @ 主机）、`menuSlashCommands` | 【源码】ChatInput.tsx:1355-1365、1625-1720 |
| 粘贴 / 拖放 | 粘贴剪贴板中的文件、拖放文件都会加为附件；禁用时忽略 | 【源码】ChatInput.tsx:1000-1019 |
| 附件上限 | 超过 `MAX_AI_CHAT_ATTACHMENT_BYTES` 的文件被拒并 toast `ai.chat.attachmentTooLarge`（{limit} MB）；具体值【未确认】（定义在 application/state/useFileUpload） | 【源码】AIChatSidePanel.tsx:882-892 |
| 附件 chips | 输入框上方；终端选区显示“终端选区 · N 行”（`terminalSelectionAttachment` / `terminalSelectionLines`），可单独移除 | 【源码】ChatInput.tsx:1320-1340 |
| 视觉警告（P2） | 带图片但当前模型不支持视觉时显示琥珀条 `ai.vision.unsupportedModelWarning` + “切换模型” | 【源码】ChatInput.tsx:1223-1243 |
| 草稿 | 文本存在 ref 中，不在每次按键时写全局状态；切换会话、隐藏面板、卸载时 flush 到作用域草稿 | 【源码】AIChatSidePanel.tsx:859-946 |

**发送按钮状态**（`PromptInputSubmit`，32px 圆形）：

| 状态 | 图标 | tooltip | 行为 | 证据 |
|---|---|---|---|---|
| idle | ↑ | Send | 提交 | 【源码】prompt-input.tsx:176-200 |
| streaming | ■ | Stop | 点击 = 停止（停止语义见附录 E §5.2） | 同上 |
| submitted | 旋转 | Waiting... | — | 同上 |
| 禁用 | ↑ 灰 | — | 没有文字且没有终端选区附件，或 `disabled`（`!canSendCurrentAgent`） | 【源码】ChatInput.tsx:180-181、372 |

> 注意：tooltip 文案 Send / Stop / Waiting... / Error 在 Netcatty 中是**硬编码英文**，未本地化。Metcatty 应本地化。

**发送条件**（`handleSend` 实际执行的检查，按顺序）：

1. 笔记引用合法（范围外，Metcatty 省略）。【源码】AIChatSidePanel.tsx:1756
2. trim 后文字非空，**或**有行内文本附件（终端选区），**或**有图片附件。【源码】AIChatSidePanel.tsx:1757-1772
3. 当前会话不在流式中；不在“撤销上一轮”中。【源码】AIChatSidePanel.tsx:1772-1776
4. 发送闸门：按 `会话 id` 或 `draft:<scopeKey>` 去重，同一键同时只能有一次发送。【源码】AIChatSidePanel.tsx:1803-1806、components/ai/draftSendGate.ts:15-28
5. 前置同步（提供商、网页搜索配置）完成后重新确认：作用域没变、面板视图没变（防止旧发送写进新会话）。【源码】AIChatSidePanel.tsx:1812-1877
6. draft 视图 → 先创建会话再写消息；会话视图 → 直接写。【源码】AIChatSidePanel.tsx:1881-1893
7. **没有提供商**：仍写入用户消息，再写一条助手消息 `ai.chat.noProvider`，不请求。**模型为空**：同理写 `ai.chat.noProviderModel`。【源码】AIChatSidePanel.tsx:1908-1936
8. 正常：写用户消息 → 清草稿 → 标记流式 → 写空助手消息（带 model、providerId）→ 调用 Catty Agent → 结束后触发一次标题生成（附录 E §3）。【源码】AIChatSidePanel.tsx:1938-2029

斜杠系统命令在提交时先拦截，不走发送：`/compact`（需 canCompact）、`/stop`、`/rename <标题>`、`/chats`、`/rebind <n>`。详细语义见附录 E §6.2。【源码】ChatInput.tsx:1025-1058

### 2.13 模型选择器 ComposerModelPicker（P0；置顶/最近/自定义 P1）

| 项 | 规则 | 证据 |
|---|---|---|
| 芯片 | Catty 使用“提供商切换”模式：芯片显示提供商图标 + `提供商名 · 模型 ID`，最大宽 168px；未绑定提供商时显示 `ai.chat.selectProvider`（**不**回退到第一个提供商，避免误导） | 【源码】ChatInput.tsx:1085-1106 |
| 弹层 | 宽 260；两个视图：模型列表 / 提供商列表（`ai.chat.providers`）；先选提供商再选模型 | 【源码】ai/ComposerModelPicker.tsx:20-21、158-162、290-335 |
| 搜索 | 顶部搜索框 `ai.chat.searchModels`；输入的 ID 不在列表时出现“使用自定义模型 {id}”，查询框中按 Enter 也会选用 | 【源码】ComposerModelPicker.tsx:182、345-385 |
| 分区 | 置顶（≤8，`pinModel` / `unpinModel`）→ 最近（≤6）→ 全部模型；视觉模型带徽标 `ai.vision.modelSupportsVision` | 【源码】ComposerModelPicker.tsx:388-445、276；infrastructure/ai/composerPicker.ts:9-10 |
| 状态 | 加载中 `ai.chat.loadingModels`；无结果显示目录错误或 `ai.chat.noMatchingModels` | 【源码】ComposerModelPicker.tsx:369-372、447-450 |
| 选择效果 | 写入 `agentProviderMap.catty` 和 `agentModelMap.catty`；若目录给出上下文窗口，写回提供商的 `modelContextWindows[modelId]` | 【源码】AIChatSidePanel.tsx:1176-1193 |
| 生效模型 | `resolveCattyEffectiveModel`：Agent 专属选择优先，否则全局 active provider/model（规则见附录 A） | 【源码】AIChatSidePanel.tsx:1064-1076 |
| 锁定 | 发送前置步骤进行中锁定（`lockTurnConfiguration`） | 【源码】AIChatSidePanel.tsx:2692 |

### 2.14 思考深度芯片（P1）

- 可选级别由 `cattyReasoningLevelsForSelection(provider, modelId)` 按提供商风格和模型名推出（如 `low/medium/high`、`off/low/medium/high/xhigh/max` 等）；**列表为空时不显示芯片**。【源码】ChatInput.tsx:1112-1121、infrastructure/ai/cattyReasoning.ts:18-27、346-375
- 菜单首项“默认”（`ai.chat.thinkingDefault`，不覆盖），之后各级别；`off` 显示 `ai.chat.thinkingOff`；tooltip `ai.chat.thinkingLevel`。【源码】ai/ComposerThinkingChip.tsx:24-110
- 存储：`agentThinkingMap.catty`，作为 `reasoningEffort` 传给请求（映射见附录 A）。【源码】AIChatSidePanel.tsx:1672-1675、2001

### 2.15 权限模式芯片（P1）

三档，弹出菜单每项为“图标 + 名称 + 描述”：`auto`（Zap 绿，`permAuto` / `permAutoDesc`）、`confirm`（ShieldCheck 黄，`permConfirm` / `permConfirmDesc`）、`observer`（Eye 蓝，`permObserver` / `permObserverDesc`）；tooltip `ai.safety.permissionMode`。修改的是**全局**权限模式（与设置页同一个值）。【源码】ChatInput.tsx:1905-1960；语义见附录 E 与安全附录。

### 2.16 斜杠命令弹层（P1）

- 输入以 `/` 开头时，在输入框上方弹出（或从“+”菜单打开，此时在菜单位置弹出）。三个分区：系统命令（`slashSystemCommands`）、快捷消息（`slashQuickMessages`）、用户 Skills（范围外）。【源码】ChatInput.tsx:1570-1600、ai/SlashCommandPicker.tsx:12-34
- 空查询提示 `slashEmptyHint`；无结果 `slashNoResults`。【源码】ChatInput.tsx:764-766
- 键盘：↑/↓ 循环、Enter 选择、Esc 关闭。选择快捷消息 = 直接发送其内容（附带草稿附件）；选择系统命令 = 填入命令文本。【源码】ChatInput.tsx:888-960、1185-1199；命令表与快捷消息逻辑见附录 E §6.1-6.2

### 2.17 导出菜单（P1）

顶栏图标按钮（tooltip `exportConversation`），下拉标题 `exportAs`，三项：Markdown / JSON / Plain Text（`exportMarkdown` / `exportJSON` / `exportPlainText`）；会话无消息时禁用。导出格式见附录 E §6.3。【源码】ai/ConversationExport.tsx:18-80

### 2.18 提示条（P2）

位于输入框上方，同一时刻只显示一种，优先级：面板命令输出（如 `/chats` 列表，`role=status`，最高 192px 可滚动，可关闭）→ steer 警告（范围外）→ 模型目录警告（琥珀色，带“重试”和 ✕）→ 加载模型中。【源码】AIChatPanelContent.tsx:535-581。Catty 只用到第一种。

### 2.19 状态汇总（按组件）

| 组件 | 空 | 流式中 | 等待审批 | 出错 | 已停止 |
|---|---|---|---|---|---|
| 顶栏 | 撤销、导出禁用 | 撤销禁用；其余可用 | 同流式中 | 可用 | 可用 |
| 消息列表 | emptyHint + 最近 | 增量渲染、三点指示、自动跟随 | 卡片滚入视图 | 错误框 | 中断的工具组折叠 |
| 输入框 | 可输入；无内容时发送禁用 | 发送键变 ■ 停止；可继续输入（下一轮）；`/stop` 可用 | 同流式中（审批期间整轮仍在进行） | 恢复 idle | 恢复 idle |
| 模型芯片 | 可选 | 可选（下一轮生效） | 可选 | 可选 | 可选 |
| 历史 / 新对话 | 可用 | 可用（切走不影响后台流） | 可用 | 可用 | 可用 |

## 3. 滚动与性能

### 3.1 自动滚动规则（对应 D-22）

Netcatty 用 `use-stick-to-bottom` 的 `StickToBottom` 容器（`initial="instant"`、`resize="smooth"`、`role="log"`）。【源码】components/ai-elements/conversation.tsx:6-21

| 规则 | 说明 | 证据 |
|---|---|---|
| R1 跟随 | 视口处于底部时，内容**高度**变化（新消息、流式追加文字、思考块增长、工具卡展开、审批卡出现）都会平滑滚到底——跟随的是高度，不是条目数 | 【源码】conversation.tsx:8-13 |
| R2 首屏 | 打开会话时立即（无动画）定位到底部 | 同上 |
| R3 脱离 | 用户向上滚动离开底部 → 停止跟随；出现 ↓ 按钮 | 【源码】conversation.tsx:30-52 |
| R4 恢复 | 点 ↓ 或手动滚回底部 → 恢复跟随 | 同上 |
| R5 跳转固定 | 跳转导航选中目标后 `stopScroll()`；流式期间内容增长不会把视口拉回底部 | 【源码】ChatJumpNav.tsx:49-81 |
| R6 审批 | 审批卡片进入 pending 时 `scrollIntoView(block: end)` | 【源码】tool-call.tsx:416-423 |
| R7 思考块内部 | 思考内容在 144px 高的内部滚动区里自动滚到底，不影响外层 | 【源码】ThinkingBlock.tsx:65-70 |
| R8 切会话 | 切换会话重置尾部窗口和跳转状态，然后按 R2 定位 | 【源码】ChatMessageList.tsx:392-396 |

### 3.2 长会话：尾部窗口（不是真正的虚拟化）

- 消息列表只渲染**最后 50 条**可见消息；顶部按钮“加载更早的 {n} 条消息”每次再加 50 条。【源码】ChatMessageList.tsx:167-168、417-424、578-587
- 跳转到窗口外的消息时，自动扩大窗口到包含目标，且之后不缩回。【源码】ChatMessageList.tsx:417-445
- 历史抽屉每批 80 条。【源码】AIChatSessionHistoryDrawer.tsx:40
- `ChatMessageList` 用自定义比较 `areMessagesEqual` 做 memo；隐藏但保留的面板不渲染消息列表；面板 props 比较只关心本作用域会话对象，其他会话的流式更新不触发本面板重绘。【源码】ChatMessageList.tsx:1176-1221、AIChatSidePanel.tsx:2818-2948
- 输入框文字放在 ref + `useSyncExternalStore`（只订阅“有没有文字”），按键不触发整个面板重绘。【源码】AIChatSidePanel.tsx:870-880、ChatInput.tsx:176-178

### 3.3 Markdown 预热与代码高亮

| 机制 | 说明 | 证据 |
|---|---|---|
| 懒加载 | Markdown 渲染器（Streamdown + CJK 插件）按需 `import()`；加载完成前用纯文本（`whitespace-pre-wrap`）占位，加载失败也退回纯文本 | 【源码】ai-elements/LazyMessageResponse.tsx:20-61 |
| 预热时机 | 列表中出现助手正文时立即预热；发送消息时也预热 | 【源码】ChatMessageList.tsx:397-408、AIChatSidePanel.tsx:1878 |
| 代码高亮 | 只有正文含围栏代码块（`hasMarkdownCodeFence`）才加载 Shiki；在输入框空闲时加载，用户正在打字时暂停（恢复延迟 300ms） | 【源码】ai-elements/messageResponse.tsx:38-60 |
| 空闲判定 | 输入框 2000ms 无活动算空闲；后台任务（同步会话到 MCP、模型目录刷新、Skills 状态）都用 `scheduleWhenAiComposerIdle` 延后，首次延迟默认 4000ms | 【源码】ai/aiMarkdownWarmup.ts:5-11、153-170 |
| 分批水合 | 可选的延迟水合每批 2 条 | 【源码】aiMarkdownWarmup.ts:11、135-150 |
| 重渲染控制 | `MessageResponse` 只在 `children` 字符串或 `isAnimating` 变化时重渲染 | 【源码】messageResponse.tsx:76-83 |

### 3.4 Metcatty 对应做法

1. 滚动：`ScrollViewReader` + 列表末尾放一个固定 id 的底部锚点；用 `onScrollGeometryChange`（macOS 15 可用）判断是否在底部（距底 ≤ 24pt 视为在底部）；`isPinnedToBottom` 为 true 时，监听“最后一条消息的内容长度 + 消息数 + isRunning + 待审批数”的组合值变化并 `scrollTo(bottomID)`。用户上滚则置 false，显示 ↓ 按钮。这样修复 D-22（只跟随条目数）。
2. 长会话：`LazyVStack` + 尾部窗口 50 条 /“加载更早”，与 Netcatty 一致；消息视图按 `id` 做 `Equatable`（`.equatable()`），只有最后一条流式消息会重算。
3. 流式文本：模型层把 delta 累积在 `String` 中，按 50–80ms 节流发布到 `@Observable` 属性，避免每个 token 触发布局（见 §6.3）。
4. 预热：Swift 没有懒加载成本问题，不需要预热；但代码高亮（如果做）放到后台 Task，并在流式结束后才对完整代码块高亮一次。

## 4. 设置页

Netcatty 的设置在独立窗口中，AI 是其中一个标签页（`SettingsTabContent value="ai"`）。标签页内再分 5 个子页，默认打开“提供商”。【源码】components/settings/tabs/SettingsAITab.tsx:273、1065-1073

设置值保存在 `localStorage`（键名见各表“存储”列，均为 `netcatty_ai_*_v1`），修改后立即生效，没有统一的“保存”按钮；只有提供商表单、快捷消息编辑器、隐私对话框、标题模板有自己的保存/应用按钮。【源码】infrastructure/config/storageKeys.ts:217-274、application/state/useAISettingsState.ts:285-335

### 4.0 子页与分区总表

| 子页（标签键） | 分区（按显示顺序） | 范围 | 优先级 | 证据 |
|---|---|---|---|---|
| 提供商 `ai.providers` | 提供商列表 + 添加提供商 | 内置 | P0 | SettingsAITab.tsx:1075-1147 |
| Agents `ai.agents` | Codex、Claude Code、Copilot CLI、Antigravity、Cursor、OpenCode、Grok、CodeBuddy、MiMo、默认 Agent | **范围外** | — | SettingsAITab.tsx:1149-1362 |
| 工具访问 `ai.toolAccess.title` | 工具访问模式（MCP / Skills + CLI） | **范围外**（文案说明它只给外部 Agent 用） | — | SettingsAITab.tsx:1367-1387；en/ai.ts:399 |
| 同上 | 外部 MCP（ExternalMcpCard） | **范围外** | — | SettingsAITab.tsx:1389 |
| 同上 | AI 隐私（AIPrivacySection） | 内置（也作用于 Catty） | P2 | SettingsAITab.tsx:1391；§4.9 |
| 同上 | 聊天快捷入口 | 内置 | P2 | SettingsAITab.tsx:1393-1407；§4.10 |
| 同上 | 聊天历史 | 内置 | P1 | SettingsAITab.tsx:1409-1465；§4.7 |
| 同上 | 用户 Skills | **范围外** | — | SettingsAITab.tsx:1467-1560 |
| 同上 | 快捷消息 | 内置 | P1 | SettingsAITab.tsx:1562-1566；§4.8 |
| 网络搜索 `ai.webSearch.title` | 网络搜索 | 内置 | P1 | SettingsAITab.tsx:1569-1574；§4.3 |
| 安全 `ai.safety.title` | 安全（权限模式、超时、迭代、输出上限、命令黑名单） | 内置 | 权限模式 P0，其余 P1 | SettingsAITab.tsx:1576-1590；§4.4、§4.5 |
| 同上 | 许可记忆表（权限授权） | 内置 | P1 | SettingsAITab.tsx:1591-1598；§4.6 |

### 4.1 Metcatty 线框图（建议）

Metcatty 已有 Settings scene，`TabView` 中有一个“Catty Agent”标签，窗口固定 620×520。【源码】Metcatty Sources/Metcatty/App/SettingsViews.swift:8-19、446-471。建议在该标签内用分段控件切 4 个子页（去掉 Agents 和外部工具相关内容）：

```
┌ Catty Agent ─────────────────────────────────────────────┐
│  [ 提供商 | 聊天 | 网络搜索 | 安全 ]          ← 分段控件 │
├──────────────────────────────────────────────────────────┤
│ 提供商                                     [＋ 添加提供商]│
│ ┌──────────────────────────────────────────────────────┐ │
│ │ (◎) OpenAI   [当前使用]          [✎] [🗑]  [●━ 开] │ │
│ │     API Key 已配置 | gpt-5                            │ │
│ ├──────────────────────────────────────────────────────┤ │
│ │ (◎) DeepSeek                     [✎] [🗑]  [━○ 关] │ │
│ │     未设置 API Key                                    │ │
│ │  ┌ 编辑表单（展开）──────────────────────────────┐  │ │
│ │  │ 显示名称  [DeepSeek              ]           │  │ │
│ │  │ 协议风格  (Anthropic)(OpenAI✓)(Google)        │  │ │
│ │  │ API Key   [••••••••••••      ] [👁]          │  │ │
│ │  │ Base URL  [https://api.deepseek.com ]        │  │ │
│ │  │ 默认模型  [deepseek-chat     ▾] [⟳]          │  │ │
│ │  │ 上下文窗口 [          ]                       │  │ │
│ │  │ ☐ 跳过 TLS 证书验证                          │  │ │
│ │  │ ▸ 高级参数                                    │  │ │
│ │  │ [✓ 保存] [⟳ 检测] [取消]                     │  │ │
│ │  │ 连接正常（182 ms）                            │  │ │
│ │  └──────────────────────────────────────────────┘  │ │
│ └──────────────────────────────────────────────────────┘ │
└──────────────────────────────────────────────────────────┘
```

“聊天”子页 = 聊天历史 + 快捷消息 +（P2）隐私、快捷入口；“安全”子页 = 安全 + 命令黑名单 + 许可记忆表。窗口高度建议放宽到 640 以上，或让各子页 `Form` 自己滚动。

### 4.2 提供商（P0）

字段的完整定义（`ProviderConfig`、预设表、协议判定、baseURL 规范化、请求头规则）见**附录 A**，这里只写界面行为。

#### 4.2.1 列表与卡片

| 元素 | 行为 | 证据 |
|---|---|---|
| 分区标题 | `ai.providers`，右侧“添加提供商”按钮 | SettingsAITab.tsx:1076-1085 |
| 空状态 | 虚线框 + Bot 图标 + `ai.providers.empty` | SettingsAITab.tsx:1086-1092 |
| 卡片头 | 图标 + 名称 + 当前使用徽标 `ai.providers.active`；第二行：`ai.providers.apiKeyConfigured`（绿）或 `ai.providers.noApiKey`（灰）+ “\|”+ 默认模型 | components/settings/tabs/ai/ProviderCard.tsx:31-61 |
| 当前提供商高亮 | `isActive` 时 primary 50% 边框、5% 背景 | ProviderCard.tsx:25-30 |
| ✎ 配置 | tooltip `ai.providers.configure`；再次点击收起；同一时间只展开一张卡片（`editingProviderId`） | ProviderCard.tsx:65-75、SettingsAITab.tsx:1121-1125 |
| 🗑 移除 | tooltip `ai.providers.remove`；弹出确认框 `confirm.removeProvider`（{name}），按钮 `action.remove`（红色） | ProviderCard.tsx:76-86、SettingsAITab.tsx:646-653、1601-1610 |
| 启用开关 | **单选语义**：打开一个 → 设为全局当前提供商、把它的默认模型设为当前模型、关闭其他所有提供商；关闭当前提供商 → 当前提供商和模型都清空 | SettingsAITab.tsx:1100-1120 |
| 删除后的清理 | 删除提供商时同时清理 `agentProviderMap` / `agentModelMap` 中指向它的项；删的是当前提供商时清空当前提供商 | useAISettingsState.ts:224-247 |

#### 4.2.2 添加提供商

- 弹窗标题 `ai.providers.modal.title`；左侧分类导航（“全部”+ 各分类，显示数量）+ 右侧两列卡片网格；顶部搜索框（打开时自动聚焦，`⌘F` 聚焦）；已添加的卡片带“已添加”角标；无结果时 `ai.providers.modal.noResults` + `noResultsHint` + “添加自定义提供商”按钮。【源码】components/settings/tabs/ai/AddProviderModal.tsx:67-146、172-307
- 选中后：新建一条配置（`id = provider_<时间戳>_<随机>`、名称和 baseURL 取预设、`enabled: false`），并**自动展开编辑表单**。【源码】SettingsAITab.tsx:628-643
- Metcatty：P0 用一个 `Menu` 或简单 sheet 列出预设即可；分类、搜索、赞助角标 P2。

#### 4.2.3 编辑表单控件

| 控件 | 类型 | 标签键 | 默认值 | 取值 / 校验 | 联动 | 优先级 | 证据（ProviderConfigForm.tsx） |
|---|---|---|---|---|---|---|---|
| 显示名称 | 文本框 | `ai.providers.name`（占位 `name.placeholder`） | 配置名或预设名 | 保存时 trim；为空则回退预设名 | — | P0 | 90、388-404、446-471 |
| 图标 | 图标选择 + 上传图片 | `icon.change` / `icon.upload` / `icon.reset` | 预设图标 | 只接受 `image/*`，≤5MB，压缩成 64×64 WebP | — | P2 | 31-62、260-283、446-531 |
| 协议风格 | 三选一按钮组（anthropic / openai / google） | `ai.providers.style` | 空 = 按提供商推断，显示“(默认)” | 再点已选项 = 取消覆盖 | `fixedProtocol` 预设隐藏；改变会清空检测结果和模型列表 | P1 | 64、140-142、539-570 |
| OpenAI 请求格式 | 二选一（chat / responses） | `ai.providers.openaiApi` | chat | — | 仅 style=openai 且非固定协议时显示 | P1 | 65、572-598 |
| API Key | 密码框 + 👁 显示切换 | `ai.providers.apiKey` | 解密后的已存值 | 空 = 删除 Key；保存时加密 | 解密中禁用、占位 `apiKey.decrypting` | P0 | 189-203、600-621、427-432 |
| 自定义请求头 | 键值行编辑器 | `ai.providers.headers` | 空 | 名称合法、不重复；禁止 Content-Length / Transfer-Encoding（规则见附录 A §5.1） | 无效时禁用保存和检测，红字 `headers.invalid` | P2 | 665-677 |
| Base URL | 文本框 | `ai.providers.baseUrl` | 预设 `defaultBaseURL` | 不校验格式（规范化见附录 A §4） | 固定协议时只读 + `fixedBaseUrl.help`；anthropic 风格显示 `baseUrl.anthropicHelp`；Ollama 显示 `baseUrl.ollamaHelp` | P0 | 679-702 |
| 默认模型 | 组合框（可输入 + 下拉建议）+ ⟳ 刷新 | `ai.providers.defaultModel` | 空 | 任意字符串 | 见 §4.2.5 | P0 | 704-725 |
| 上下文窗口 | 数字框 | `ai.providers.contextWindow` | 空 | 留空或正整数，否则保存时红字 `contextWindow.error` 并中止保存 | 占位显示模型目录里该模型的窗口值 | P1 | 390-401、727-751 |
| 跳过 TLS 验证 | 复选框 | `ai.providers.skipTLSVerify` | false | — | 影响检测与模型拉取 | P2 | 753-762 |
| 高级参数 | 折叠区（默认收起） | `ai.providers.advancedParams` | 全空 = 提供商默认 | max_tokens ≥1 整数；temperature 0–2（步长 0.1）；top_p 0–1（0.05）；frequency/presence_penalty −2–2（0.1）；保存时钳制到范围 | reasoning_effort 下拉：默认 / low / medium / high / xhigh / max | P1 | 70-76、231-258、377-386、764-865 |
| 保存 | 主按钮 | `common.save` | — | 保存中、解密中、请求头加载失败或无效时禁用 | 成功后收起表单 | P0 | 375-440、870-879 |
| 检测 | 次按钮 | `ai.providers.test` | — | 见 §4.2.4 | — | P0 | 880-889 |
| 取消 | 文字按钮 | `common.cancel` | — | 丢弃草稿 | — | P0 | 890-892 |

表单是**草稿**：所有修改只在点“保存”时写入配置。保存时空字段写成 `undefined`（不存空串）。【源码】ProviderConfigForm.tsx:403-417

#### 4.2.4 连接测试（“检测”）

| 步骤 | 规则 | 证据 |
|---|---|---|
| 1 输入检查 | 缺 Base URL → `ai.providers.test.missingBaseUrl`；需要 Key 但为空 → `test.missingApiKey`；不发请求 | ProviderConfigForm.tsx:290-309 |
| 2 请求 | 用**表单中尚未保存的值**（Key、请求头、风格、TLS）请求模型列表端点；按钮变“检测中…”并旋转图标 | ProviderConfigForm.tsx:311-324、884-889 |
| 3 判定 | 绿 `test.ok`（{latency}）；黄：HTTP 404、响应体不认识、模型数为 0（`test.warn`），或耗时 ≥3000ms（`test.warnSlow`）；红 `test.error`（{detail} = 错误或 `HTTP 状态码`）；环境不支持 `test.unavailable` | ProviderConfigForm.tsx:326-361、infrastructure/ai/providerConnectionProbe.ts:104-155；附录 A §7 |
| 4 显示 | 按钮下方一行小字，颜色同判定；`role=status` + `aria-live=polite` | ProviderConfigForm.tsx:894-908 |
| 5 失效 | 请求序号防串台：Base URL、Key、请求头、风格、TLS 任一变化，立刻清掉结果并作废进行中的检测 | ProviderConfigForm.tsx:164-179、218-229 |

#### 4.2.5 模型列表刷新（默认模型组合框）

| 项 | 规则 | 证据（ModelSelector.tsx） |
|---|---|---|
| 能否拉取 | 有模型端点，且（Ollama 或已填 Key）；否则只显示预设模型 | 118-123 |
| 自动拉取 | 第一次打开下拉时自动拉取一次；失败后不自动重试 | 178-183 |
| ⟳ 按钮 | tooltip `ai.providers.refreshModels`；强制重新拉取；拉取中禁用并旋转 | 233-248 |
| 建议列表 | 预设模型 + 拉取结果合并去重，按名称排序；按输入过滤（ID 或名称包含）；最多显示 100 条，超出显示 `showingModels` | 15-43、164-166、271-306 |
| 空状态 | 加载中 `loadingModels`；出错显示错误原文（`Failed to fetch models (...)`，**英文硬编码**）；无匹配 `noMatchingModels`；没拉过也无预设 `clickToLoadModels` | 62-80、161、255-269 |
| 选中 | 写入模型 ID；若目录带上下文窗口，写到草稿 `modelContextWindows[id]` | 272-279；ProviderConfigForm.tsx:710-715 |
| 失效 | Base URL、端点、Key、请求头、风格、TLS 变化时清空已拉取列表；同时清空草稿中的 `modelContextWindows` | 124-140；ProviderConfigForm.tsx:146-163、205-216 |

Metcatty 建议（P0）：默认模型用 `TextField` + 右侧 `Menu`（列出建议）+ ⟳ 按钮；拉取放在 `Task` 中，用“请求键”比对防串台；错误文案本地化（Netcatty 此处是英文硬编码）。

#### 4.2.6 Metcatty 现状与迁移（对应 D-14 / D-15）

- 现状只有单个 `Base URL` / `Model` / `API Key` 三项，存于 UserDefaults `ai.baseURL`、`ai.model` 和钥匙串 `SecretKey.aiApiKey`；Key 不能删除。【源码】Metcatty Sources/Metcatty/App/SettingsViews.swift:446-471、Sources/Metcatty/Terminal/TerminalAppearance.swift:254-255、Sources/MetcattyCore/SecretStore.swift:11
- 建议：提供商列表存 UserDefaults（如 `ai.providers` JSON，不含 Key）；每个提供商的 Key 存钥匙串（新增 `SecretKey` 分支，按提供商 id 区分，具体命名由实现决定）；首次启动把旧三项迁移成一个“自定义 OpenAI 兼容”提供商并设为当前。
- “已配置 Key”状态用可观察的布尔值（启动读一次，保存/删除时更新），面板和设置页都读它，不直接读钥匙串（修 D-14）；“未配置”判断改为“没有当前提供商，或模型为空，或预设要求 Key 而 Key 为空”（修 D-15）。
- 表单加“删除 API Key”（清空后保存即可，与 Netcatty 一致：空 Key = 删除）。

### 4.3 网络搜索（P1）

整个分区一张卡片，改动立即保存。【源码】components/settings/tabs/ai/WebSearchSettings.tsx:117-213

| 控件 | 类型 | 标签 / 说明键 | 默认值 | 取值 / 校验 | 联动 | 证据 |
|---|---|---|---|---|---|---|
| 启用网络搜索 | 开关 | `ai.webSearch.enable` / `.description` | 关 | — | — | 43-47、120-129 |
| 搜索服务 | 下拉（带图标） | `ai.webSearch.provider` / `.description` | `tavily` | tavily / exa / bocha / deepseek / zhipu / searxng | 切换时清空 Key、apiHost 设为新预设默认地址 | 85-98、132-143；infrastructure/ai/types.ts:405-422 |
| API Key | 密码框 + 👁 | `ai.webSearch.apiKey` / `.description`，占位 `apiKey.placeholder` | 空 | **失焦时**加密保存；清空 = 删除 | SearXNG（`requiresApiKey: false`）时隐藏；解密中禁用 | 100-115、145-171 |
| API 地址 | 文本框 | `ai.webSearch.apiHost`；说明 SearXNG 用 `apiHost.searxngDescription`，其他用 `apiHost.description` | 预设地址（SearXNG 为空） | 输入时即保存；空 = 用预设 | — | 173-190 |
| 最大结果数 | 数字框 | `ai.webSearch.maxResults` / `.description` | 5 | 1–20，超出范围的输入被忽略 | — | 192-211 |

- 存储：`netcatty_ai_web_search_v1`（整个对象；为 null 时删除键）。【源码】useAISettingsState.ts:319-325、storageKeys.ts:243
- “可用”判定 `isWebSearchReady`：已启用；需要 Key 的服务已有 Key；SearXNG 必须有 apiHost；apiHost 必须是合法 URL。不可用时不向模型提供搜索工具【未确认：工具注入位置未在本附录核对，见工具附录】。【源码】infrastructure/ai/types.ts:425-435
- Metcatty：Key 存钥匙串；`Picker` + `SecureField` + `TextField` + `Stepper`/数字框；用 `.onSubmit` + 失焦（`@FocusState` 变化）保存 Key。

### 4.4 安全（权限模式 P0，其余 P1）

一张卡片，五行；改动立即保存。【源码】components/settings/tabs/ai/SafetySettings.tsx:109-223

| 控件 | 类型 | 标签 / 说明键 | 默认值 | 范围 / 校验 | 存储 | 证据 |
|---|---|---|---|---|---|---|
| 权限模式 | 下拉 | `ai.safety.permissionMode` / `.description`；选项 `permissionMode.observer` / `.confirm` / `.auto` | `confirm` | 三选一；读取到非法值回退 `confirm` | `netcatty_ai_permission_mode_v1` | SafetySettings.tsx:103-124；useAISettingsState.ts:79-83 |
| 内置 AI 响应等待时间 | 数字框 + “秒” | `ai.safety.responseIdleTimeout` / `.description` / `.unit` | 120 | 1–86400 | `netcatty_ai_response_idle_timeout_v1` | SafetySettings.tsx:126-146；types.ts:463-464、473-476 |
| 命令超时 | 数字框 + “秒” | `ai.safety.commandTimeout` / `.description` / `.unit` | 60 | 1–86400 | `netcatty_ai_command_timeout_v1` | SafetySettings.tsx:148-167；types.ts:461-462、468-471 |
| 最大迭代次数 | 数字框 | `ai.safety.maxIterations` / `.description` | 200 | 1–1000，取整；≤0 的输入被忽略 | `netcatty_ai_max_iterations_v1` | SafetySettings.tsx:169-185；types.ts:465-466、478-481 |
| 内置 AI 工具输出限制 | 数字框 + “字符”，步长 1000 | `ai.safety.toolOutputMaxChars` / `.description` / `.unit` | 24000 | 2000–200000；输入时只接受范围内的值；失焦或回车时规范化，空或非数字恢复原值 | `netcatty_ai_tool_output_max_chars_v1` | SafetySettings.tsx:48-68、187-222；domain/aiToolOutputLimit.ts |
| 底部说明 | 文字 | `ai.safety.note` | — | — | — | SafetySettings.tsx:298-300 |

- 数字框的通用规则：输入非数字时忽略；写入时钳制到范围。【源码】useAISettingsState.ts:291-317
- 权限模式与聊天面板的权限芯片（§2.15）是**同一个全局值**。各模式语义见附录 D §1。
- Metcatty：权限模式用 `Picker`（`.menu`）；数字项用 `TextField(value:format:)` + 单位文字，提交时钳制；“响应等待”对应 Metcatty 现在固定的 120s 请求超时（D-04），实现流式后改为空闲超时。

### 4.5 命令黑名单（P1）

| 元素 | 行为 | 证据（SafetySettings.tsx） |
|---|---|---|
| 标题 / 说明 | `ai.safety.blocklist` / `.description` | 228-234 |
| 恢复默认 | 文字按钮 `blocklist.reset`：替换为默认列表并清空错误 | 235-242 |
| 每行 | 等宽文本框（占位 `blocklist.placeholder`）+ ✕ 删除 | 246-283 |
| 校验 | 每次输入用 `new RegExp` 校验；无效时红框 + 行下显示错误原文（JS 引擎报错，**未本地化**）；无效规则**仍会保存** | 70-101、279-281 |
| 添加 | `blocklist.add`：追加空行 | 286-294 |
| 默认值 / 存储 / 迁移 | 默认列表与匹配算法见附录 D §3；存储 `netcatty_ai_command_blocklist_v1`；读取时自动迁移旧条目 | application/state/commandBlocklistSettings.ts:6-26 |

Metcatty 建议：用 `NSRegularExpression` 校验，错误文案本地化（如“正则表达式无效”）；无效行**不参与匹配**并在保存时提示（比 Netcatty 更严）。

### 4.6 许可记忆表（权限授权，P1）

审批卡片上“始终允许”生成的规则就存在这里（§2.6）。授权作用域与匹配规则见附录 D §2.4。【源码】components/settings/tabs/ai/PermissionGrantsSettings.tsx:114-259

| 元素 | 行为 | 证据（PermissionGrantsSettings.tsx） |
|---|---|---|
| 标题 | 分区 `ai.safety.grants.title`；卡内小标题 `grants.heading` + 说明 `grants.description` | 115-121 |
| 添加规则 | `grants.add`：新增一行，能力 = 第一个可授权能力（兜底 `terminal.execute`），会话模式 `*` | 83-90、123-126 |
| 导出 JSON | `grants.export`：下载 `netcatty-permission-grants.json` | 92-101、127-130 |
| 导入 JSON | `grants.import`：选 `.json` 文件，**替换**全部规则；解析失败时红字显示错误原文 | 103-112、131-156 |
| 空状态 | `grants.empty` | 158-161 |
| 表格列 | 能力（下拉；`*` 显示为 `ai.externalMcp.allowHost`；会话模式以 `host:` 开头时下方显示“目标: 备注或主机”）/ 命令模式（仅支持的能力可填，占位 `lscpu *`，否则显示 —）/ 备注 / 🗑（tooltip `grants.remove`） | 163-255 |
| 联动 | 改成不支持命令模式的能力时清空命令模式；文本 trim 后为空存为 undefined | 198-206、219-233 |
| 存储 | `netcatty_ai_permission_grants_v1` | storageKeys.ts:246 |

- 表格**没有**“会话模式”列（键 `ai.safety.grants.sessionPattern` 存在但此处未使用）。【源码】PermissionGrantsSettings.tsx:171-183
- 删除没有确认。Metcatty 建议：P1 用 `Table`（macOS）或 `List` 行；删除支持 ⌫；导入前确认“将替换全部规则”。

### 4.7 聊天历史（P1）

| 控件 | 类型 | 标签 / 说明键 | 默认值 | 范围 / 校验 | 存储 | 证据 |
|---|---|---|---|---|---|---|
| 每个会话保留的消息数 | 数字框 + “条消息” | `ai.chatHistory.messageCap` / `.description` / `.unit` | 200 | 50–2000，取整钳制 | `netcatty_ai_session_message_cap_v1` | SettingsAITab.tsx:1414-1434；domain/aiSessionMessageCap.ts:10-21 |
| 本地聊天历史大小 | 行 + “估算”按钮 | `ai.chatHistory.storageUsage` / `.description`；按钮 `.measure` / `.measuring`；结果 `.result`（+ `.partial`）；失败 `.error` | — | 点击才计算 | — | components/settings/tabs/ai/ChatHistoryStorageUsage.tsx:15-41 |
| 自动生成会话标题 | 开关 | `ai.chatHistory.autoLlmTitle` / `.description` | 开 | — | `netcatty_ai_auto_llm_title_v1` | SettingsAITab.tsx:1436-1446；useAISettingsState.ts:175 |
| 标题模型 | 提供商下拉 + 模型下拉 | `ai.chatHistory.titleModel` / `.description`；首项 `titleModel.useCurrentCatty`；无可用提供商 `titleModel.none`；占位 `providerPlaceholder` / `modelPlaceholder` | null = 跟随当前 Catty 模型 | providerId、modelId 都非空才保存，否则视为 null | `netcatty_ai_title_model_v1` | SettingsAITab.tsx:1447-1462；components/settings/tabs/ai/TitleModelPicker.tsx:25-128；useAISettingsState.ts:62-71、186-193 |
| 手动标题提示词 | 多行文本（5 行）+ “保存偏好”/“恢复默认” | `ai.chatHistory.namingPreference` / `.help`；按钮 `.save` / `.reset`；状态 `.saved` / `.resetDone` / `.failed` | 内置默认模板（英文，3 行规则） | ≤480 字；与默认相同时存为空 | `netcatty_ai_title_naming_preference_v1` | components/settings/tabs/ai/TitleNamingPreference.tsx:12-60；domain/aiSessionTitle.ts:5-9 |

标题生成逻辑见附录 E §3。Metcatty：消息上限 P1；存储估算 P2；标题模型和模板 P2（P1 先固定用当前模型）。

### 4.8 快捷消息（P1）

| 元素 | 行为 | 证据（QuickMessagesSettings.tsx） |
|---|---|---|
| 标题 / 说明 | `ai.quickMessages.title` / `.description`；右上“添加快捷消息”`ai.quickMessages.add`（编辑器打开时禁用） | 156-170 |
| 编辑器 | 卡片内展开：标题 `createTitle` / `editTitle`；字段：名称（≤120）、命令（前缀 `/`，≤48，等宽）、说明（可选，≤240）、内容（多行 5 行，≤10000，等宽）；取消 / 保存 | 172-249；infrastructure/ai/quickMessages.ts:33-39 |
| 命令自动生成 | 用户没改过命令时，随名称自动生成 slug；手动输入时规范化 | 81-92 |
| 校验（保存时，按顺序） | 名称必填 `error.nameRequired` → 命令格式 `^[a-z0-9]+(-[a-z0-9]+)*$` `error.invalidSlug` → 内容必填 `error.contentRequired` → 新建时不超过 200 条 `error.maxItems` → 命令不重复 `error.slugTaken` → 不与用户 Skill 冲突 `error.slugConflictsWithSkill`（Metcatty 无 Skills，可省） | 94-118；quickMessages.ts:41-54 |
| 列表 | 按名称排序；每行：💬 名称 `/slug`、说明、内容前 2 行；✎ 编辑、🗑 删除（`window.confirm` + `confirmDelete`） | 47-50、145-152、252-296 |
| 空状态 | `ai.quickMessages.empty` | 297-300 |
| 存储 | `netcatty_ai_quick_messages_v1`；读写都经过 `sanitizeQuickMessages`（截断、去重、上限 200） | useAISettingsState.ts:327-335；quickMessages.ts:77-94 |

在聊天面板中的用法见 §2.16 与附录 E §6.1。Metcatty：编辑器用 sheet；删除确认用 `.confirmationDialog`。

### 4.9 AI 隐私（P2）

- 卡片显示摘要：`ai.toolSettings.privacyOn` / `privacyOff` + “私有 IP: 启用/禁用 · {cidrs} 个 IP 段 · {patterns} 个规则”；按钮 `ai.toolSettings.configurePrivacy` 打开对话框。【源码】components/settings/tabs/ai/AIPrivacySection.tsx:61-84
- 对话框：启用文本脱敏（开关，默认关）、脱敏私有 IP（开关，默认关）、额外 IP 段（每行一个 CIDR）、自定义正则（每行一个 RE2 兼容规则）；说明 `privacy.connectionScope` 与琥珀色 `privacy.reconnect`；有改动时显示 `toolSettings.unsaved`；“应用”按钮 `privacy.apply`（应用中 `privacy.applying`）；成功 `privacy.applied`，失败 `privacy.failed` + 原因；其他窗口改了设置时提示 `toolSettings.conflict` 并禁止应用。【源码】AIPrivacySection.tsx:11-59、85-146；application/state/useExternalMcpToggleState.ts:219-225
- 存储 `netcatty_ai_privacy_v1`。【源码】storageKeys.ts:268
- 说明文案明确它也作用于 Catty（`ai.privacy.description`）。Metcatty 首版可不做；做时与附录 E 的上下文构建一起实现。

### 4.10 聊天快捷入口（P2）

一个开关：`ai.chatShortcuts.selectionAction`（说明 `.description`），默认开，存储 `netcatty_ai_show_terminal_selection_action_v1`；开启时在终端选区旁显示 AI 小按钮，点它把选区作为附件加入对话（§2.12 终端选区 chip）。【源码】SettingsAITab.tsx:1393-1407；useAISettingsState.ts:542-545

Metcatty：终端右键菜单加“添加到 Catty Agent 对话”即可（P1），浮动按钮 P2。

### 4.11 范围外分区（只列名称）

| 分区 | 标题键 | 证据 |
|---|---|---|
| Codex CLI（连接、登录、运行时、原生提问开关） | `ai.codex` | SettingsAITab.tsx:1150-1185 |
| Claude Code（路径、配置目录、环境变量） | `ai.claude.title` | 1187-1206 |
| GitHub Copilot CLI | `ai.copilot.title` | 1208-1221 |
| Antigravity CLI | `ai.agy.title` | 1223-1237 |
| Cursor | `ai.cursor.title` | 1239-1253 |
| OpenCode | `ai.opencode.title` | 1255-1278 |
| Grok Build | `ai.grok.title` | 1280-1299 |
| CodeBuddy Code | `ai.codebuddy.title` | 1301-1329 |
| MiMo Code | `ai.mimo.title` | 1331-1344 |
| 默认 Agent（仅有多个 Agent 时显示） | `ai.defaultAgent` | 1346-1361 |
| 工具访问模式（MCP / Skills + CLI） | `ai.toolAccess.title` | 1367-1387 |
| 外部 MCP（含 HTTP、客户端配置、审批提醒、空闲超时等） | 见 ExternalMcpCard.tsx / ExternalMcpHttpSection.tsx | 1389 |
| 用户 Skills | `ai.userSkills.title` | 1467-1560 |
| 插件设置 | 独立的插件标签页（SettingsPluginsTab.tsx） | components/settings/tabs/ |

### 4.12 Metcatty 设置项存储建议汇总

| 设置 | Netcatty 键 | Metcatty 建议 | 优先级 |
|---|---|---|---|
| 提供商列表 | `netcatty_ai_providers_v1` | UserDefaults `ai.providers`（JSON，不含密钥） | P0 |
| 当前提供商 / 模型 | `netcatty_ai_active_provider_v1` / `netcatty_ai_active_model_v1` | `ai.activeProviderId` / `ai.activeModelId` | P0 |
| Catty 专属提供商 / 模型 / 思考深度 | `netcatty_ai_agent_provider_map_v1` / `..._agent_model_map_v1` / `..._agent_thinking_map_v1` | 只有一个 Agent，可合并到当前提供商/模型；思考深度 `ai.thinkingLevel` | P1 |
| 提供商 Key、请求头 | 加密后存在配置里 | 钥匙串 | P0（请求头 P2） |
| 权限模式 | `netcatty_ai_permission_mode_v1` | `ai.permissionMode`（默认 `confirm`） | P0 |
| 超时 / 迭代 / 输出上限 | 见 §4.4 | `ai.responseIdleTimeout` / `ai.commandTimeout` / `ai.maxIterations` / `ai.toolOutputMaxChars` | P1 |
| 命令黑名单 | `netcatty_ai_command_blocklist_v1` | `ai.commandBlocklist` | P1 |
| 许可记忆表 | `netcatty_ai_permission_grants_v1` | `ai.permissionGrants`（JSON） | P1 |
| 网络搜索 | `netcatty_ai_web_search_v1` | `ai.webSearch`（JSON，Key 在钥匙串） | P1 |
| 快捷消息 | `netcatty_ai_quick_messages_v1` | `ai.quickMessages` | P1 |
| 消息上限 / 自动标题 / 标题模型 / 模板 | 见 §4.7 | `ai.sessionMessageCap` / `ai.autoTitle` / `ai.titleModel` / `ai.titleNamingPreference` | P1–P2 |
| 隐私 | `netcatty_ai_privacy_v1` | `ai.privacy` | P2 |

键名沿用 Metcatty 现有 `ai.baseURL` 这种“点分小写”风格。【源码】Metcatty Sources/Metcatty/Terminal/TerminalAppearance.swift:254-255

## 5. 文案对照表

说明：

- en、zh-CN 两列从 `application/i18n/locales/en/ai.ts` 和 `application/i18n/locales/zh-CN/ai.ts` 原文复制（`common.*`、`confirm.*`、`action.*` 来自同目录 `core.ts`）。两个文件都是 991 行，键按相同行号排列。
- “Metcatty zh-Hans”列只在建议与 zh-CN 不同时填写，“—”表示照用 zh-CN。修改原因：与 Metcatty 已有译法统一（它把 `API Key` 译为“API 密钥”、用“批准”而不是“允许”）【源码】Metcatty Resources/Localization/zh-Hans.lproj/Localizable.strings:236-262；去掉 Netcatty 专有的路径或功能；修正 zh-CN 中前后不一致的地方。
- Metcatty 的 `Localizable.strings` 以英文原文为键（如 `"Reject" = "拒绝";`），所以移植时“键”列只作对照，实际键用 en 文本。占位符要换：`{n}`、`{count}`、`{limit}` 等数字 → `%lld`；`{name}`、`{title}`、`{model}` 等文本 → `%@`；多个占位符用 `%1$@`、`%2$@`。
- 只收内置 Catty Agent 用到的键。外部 Agent（`ai.codex.*`、`ai.grok.*`、`ai.codebuddy.*`、`ai.planReview.*`）、AgentSelector、外部 MCP、笔记 @ 引用（`ai.chat.mentionNote*`）、用户 Skills、“全部聊天”管理器内部的其余 `ai.chat.manager*` 键（P2，用到时再补）不收。

### 5.1 入口与面板（顶栏、提示条、面板级 toast）

| 键 | en | zh-CN | Metcatty zh-Hans | 使用位置 |
|---|---|---|---|---|
| `topTabs.aiAssistant` | AI Assistant | AI 助手 | — | 顶部 ✨ 按钮 tooltip（TopTabs.tsx） |
| `ai.chat.newChat` | New Chat | 新对话 | — | 顶栏 ＋ |
| `ai.chat.sessionHistory` | Session history | 会话历史 | — | 顶栏 🕘 |
| `ai.chat.undoLastTurn` | Undo last turn | 撤销上一轮 | — | 顶栏 ↶ |
| `ai.chat.undoLastTurnNotice` | Original chat kept. Commands and file changes are not undone. Return to the original chat for saved full outputs and existing background tasks. | 原对话已保留。已执行的命令和文件修改不会撤销；之前保存的完整输出和后台任务，请回原对话查看。 | — | 撤销后 toast |
| `ai.chat.recent` | Recent | 最近 | — | 空状态最近列表标题；模型选择器“最近”分区 |
| `ai.chat.viewAll` | View All | 查看全部 | — | 最近列表链接 |
| `ai.chat.untitled` | Untitled | 无标题 | — | 无标题会话 |
| `ai.chat.preparing` | Preparing… | 准备中… | — | 发送前置步骤状态 |
| `ai.chat.noProvider` | No AI provider is configured. Go to \*\*Settings → AI → Providers\*\* to add and enable a provider. | 尚未配置 AI 提供商。请前往 \*\*设置 → AI → 提供商\*\* 添加并启用一个提供商。 | 尚未配置 AI 提供商。请前往 \*\*设置 → Catty Agent → 提供商\*\* 添加并启用一个提供商。 | 无提供商时写入的助手消息 |
| `ai.chat.noProviderModel` | No default model — set one in Settings → AI → Providers. | 未配置默认模型——前往 设置 → AI → 提供商 设置。 | 未配置默认模型，请前往 设置 → Catty Agent → 提供商 设置。 | 模型为空时写入的助手消息 |
| `ai.chat.attachmentTooLarge` | Attachment is too large (limit {limit}). Choose a smaller file. | 附件太大了（上限 {limit}），请换一个更小的文件。 | — | 附件超限 toast |
| `ai.chat.forkCreated` | Branched into a new chat — the original stays in history. | 已分叉到新对话，原对话保留在历史中。 | — | 分叉后 toast（P2） |
| `ai.chat.renameDone` | Chat renamed to "{title}". | 聊天已重命名为「{title}」。 | 会话已重命名为“{title}”。 | `/rename`、行内重命名 |
| `ai.chat.renameNoActive` | No active chat to rename. | 当前没有可重命名的聊天。 | 当前没有可重命名的会话。 | `/rename` |
| `ai.chat.renameUsage` | Usage: /rename <new title> | 用法：/rename <新标题> | — | `/rename` |
| `ai.chat.rebindDone` | Chat "{title}" rebound to this panel. | 聊天“{title}”已重绑到此面板。 | — | `/rebind`（P2） |
| `ai.chat.rebindUnavailable` | No rebind target in this panel scope. | 当前面板范围内没有可用的重绑目标。 | — | `/rebind` |
| `ai.chat.rebindUsage` | Usage: /rebind <number from /chats> | 用法：/rebind <序号> | — | `/rebind` |
| `ai.chat.chatsScopeTerminal` | Terminal | 终端 | — | `/chats` 输出 |
| `ai.chat.chatsScopeWorkspace` | Workspace | 工作区 | — | `/chats` 输出 |
| `ai.chat.modelCatalogWarning` | Could not refresh the live model list. Showing the last available or built-in models. | 暂时无法更新实时模型列表，当前显示上次可用或内置的模型。 | — | 模型目录警告条 |
| `ai.chat.modelCatalogRetry` | Retry | 重试 | — | 警告条按钮 |
| `ai.chat.loadingModels` | Loading models... | 正在加载模型... | 正在加载模型… | 提示条、模型选择器 |

### 5.2 历史抽屉

| 键 | en | zh-CN | Metcatty zh-Hans | 使用位置 |
|---|---|---|---|---|
| `ai.chat.managerScopeTab` | Current chats | 当前会话 | — | 抽屉标签（有全局管理器时） |
| `ai.chat.managerAllChatsTab` | All chats | 全部会话 | — | 抽屉标签（P2） |
| `ai.chat.allSessions` | All Sessions | 所有会话 | — | 抽屉 |
| `ai.chat.managerMoreActions` | More actions | 更多操作 | — | “…”菜单 |
| `ai.chat.searchSessions` | Search titles and recent content… | 搜索标题和近期内容… | — | 搜索框占位 |
| `ai.chat.clearSessionSearch` | Clear session search | 清空会话搜索 | — | 清除按钮 |
| `ai.chat.searchingSessions` | Searching... | 搜索中… | — | 搜索中 |
| `ai.chat.noSessions` | No previous sessions | 没有历史会话 | — | 空列表 |
| `ai.chat.noMatchingSessions` | No matches in titles or recent retained content | 标题和近期保留的内容中没有匹配结果 | — | 无匹配 |
| `ai.chat.loadMoreSessions` | Load more sessions ({n} more) | 加载更多会话（还有 {n} 条） | — | 分批加载 |
| `ai.chat.renameChat` | Rename chat | 重命名聊天 | 重命名会话 | 行 ✎ |
| `ai.chat.justNow` | Just now | 刚刚 | — | 相对时间 |
| `ai.chat.minutesAgo` | {n}m ago | {n}分钟前 | {n} 分钟前 | 相对时间 |
| `ai.chat.hoursAgo` | {n}h ago | {n}小时前 | {n} 小时前 | 相对时间 |
| `ai.chat.daysAgo` | {n}d ago | {n}天前 | {n} 天前 | 相对时间 |
| `ai.chat.importSessions` | Import AI chats | 导入 AI 会话 | — | “…”菜单（P2） |
| `ai.chat.exportSessions` | Export AI chats | 导出 AI 会话 | — | “…”菜单（P2） |
| `ai.chat.importDone` | Imported {n} AI chat(s). | 已导入 {n} 个 AI 会话。 | — | 导入结果 |
| `ai.chat.importNone` | No AI chats found in the selected file. | 所选文件中没有可导入的 AI 会话。 | — | 导入结果 |
| `ai.chat.exportDone` | AI chats exported to {path}. | AI 会话已导出到 {path}。 | — | 导出结果 |
| `ai.chat.exportDoneNoPath` | AI chats exported. | AI 会话已导出。 | — | 导出结果 |
| `ai.chat.exportUnavailable` | AI chat export is unavailable in this environment. | 当前环境不支持导出 AI 会话。 | — | 导出失败 |

Metcatty 相对时间建议直接用 `RelativeDateTimeFormatter`，可不迁移这 4 个键。

### 5.3 消息列表与跳转

| 键 | en | zh-CN | Metcatty zh-Hans | 使用位置 |
|---|---|---|---|---|
| `ai.chat.emptyHint` | Ask about your servers, run commands, or get help with configurations. | 询问服务器相关问题、执行命令或获取配置帮助。 | — | 空会话居中提示 |
| `ai.chat.loadEarlierMessages` | Load earlier messages ({n} more) | 加载更早的消息（还有 {n} 条） | — | 尾部窗口顶部按钮 |
| `ai.chat.attachmentContentUnavailable` | Content not available on this device | 附件内容未保留在此设备 | — | 用户附件 |
| `ai.chat.retryHint` | You can retry by sending your message again. | 你可以重新发送消息来重试。 | — | 可重试错误框 |
| `ai.chat.iterationLimitReached` | Tool-loop limit ({limit} iterations) reached. You can continue in this chat. Running terminal jobs are not stopped. | 已达到工具循环上限（{limit} 次迭代）。你可以在此对话中继续，正在运行的终端任务不会停止。 | — | 迭代上限提示 |
| `ai.chat.continue` | Continue | 继续 | — | 迭代上限“继续”按钮及其发送文本 |
| `ai.chat.forkFromHere` | Fork from here | 从此处分叉 | — | 助手消息悬停（P2） |
| `ai.chat.jumpNav` | Jump to message | 跳转到消息 | — | 跳转导航按钮（P2） |
| `ai.chat.jumpUntitled` | (empty message) | （空消息） | — | 跳转列表 |

### 5.4 思考块、工具组、活动与用量

| 键 | en | zh-CN | Metcatty zh-Hans | 使用位置 |
|---|---|---|---|---|
| `ai.chat.thinking` | Thinking | 思考中 | — | 思考块（流式） |
| `ai.chat.thought` | Thought | 思考 | 思考过程 | 思考块（无时长） |
| `ai.chat.thoughtFor` | Thought for {duration} | 思考了 {duration} | 已思考 {duration} | 思考块（结束） |
| `ai.chat.usedTools` | Tools used: {n} | 已使用 {n} 个工具 | — | 工具组头 |
| `ai.chat.activity.title` | Agent activity | Agent 活动 | — | 活动组（P2） |
| `ai.chat.activity.plan` | Plan | 计划 | — | 活动：计划 |
| `ai.chat.activity.webSearch` | Web search | 网页搜索 | 网络搜索 | 活动：搜索（与设置页“网络搜索”统一） |
| `ai.chat.activity.fileChanges` | File changes | 文件变更 | — | 活动：文件 |
| `ai.chat.activity.status.running` | Running | 进行中 | — | 活动状态 |
| `ai.chat.activity.status.completed` | Completed | 已完成 | — | 活动状态 |
| `ai.chat.activity.status.failed` | Failed | 失败 | — | 活动状态 |
| `ai.chat.activity.file.add` | Add | 新增 | — | 文件变更种类 |
| `ai.chat.activity.file.update` | Update | 修改 | — | 文件变更种类 |
| `ai.chat.activity.file.delete` | Delete | 删除 | — | 文件变更种类 |
| `ai.chat.activity.usage` | Tokens | Token | — | 用量行（P1） |
| `ai.chat.activity.usage.input` | in | 输入 | — | 用量行 |
| `ai.chat.activity.usage.output` | out | 输出 | — | 用量行 |
| `ai.chat.activity.usage.cached` | cached | 缓存 | — | 用量行 |
| `ai.chat.activity.usage.reasoning` | reasoning | 推理 | — | 用量行 |

### 5.5 工具卡片与审批卡片

| 键 | en | zh-CN | Metcatty zh-Hans | 使用位置 |
|---|---|---|---|---|
| `ai.chat.targetLabel` | Target | 目标 | — | 审批卡片目标；许可记忆表 |
| `ai.chat.approvalSession` | Session | 会话 | — | 执行上下文 |
| `ai.chat.approvalShell` | Shell | Shell | — | 执行上下文 |
| `ai.chat.approvalCwd` | Cwd | 目录 | 工作目录 | 执行上下文 |
| `ai.chat.approvalReason` | Reason | 原因 | — | 执行上下文 |
| `ai.chat.rawCommand` | Command | 命令 | — | 原始命令标签 |
| `ai.chat.expand` | Expand | 展开 | — | 长命令 |
| `ai.chat.collapse` | Collapse | 收起 | — | 长命令 |
| `ai.chat.copyCommand` | Copy | 复制 | 复制命令 | 复制按钮 |
| `ai.chat.commandCopied` | Copied | 已复制 | — | 复制后 1.5 秒 |
| `ai.chat.approvalInvocation` | Invocation | 调用详情 | — | 完整参数 |
| `ai.chat.reject` | Reject | 拒绝 | — | 审批按钮（Metcatty 已有同译） |
| `ai.chat.approveOnce` | Once | 允许 | 批准一次 | 审批按钮 |
| `ai.chat.alwaysAllow` | Always | 始终 | 始终批准 | 审批按钮 |
| `ai.chat.toolApprovalHint` | Enter once · Esc reject | Enter 允许 · Esc 拒绝 | ⌘↩ 批准一次 · Esc 拒绝 | 审批提示（Metcatty 键位不同，见 §6.4；en 也要改，如 “⌘↩ approve once · Esc reject”） |
| `ai.chat.toolApproved` | Approved | 已批准 | — | 卡片徽标 |
| `ai.chat.toolDenied` | Action was rejected by the user. | 操作已被用户拒绝。 | — | 卡片徽标 / 结果 |

en 侧建议：`Once` / `Always` 单独出现时含义不清，Metcatty 的 en 文本建议用 “Approve Once” / “Always Approve”。

### 5.6 输入框、附件、权限芯片、斜杠命令

| 键 | en | zh-CN | Metcatty zh-Hans | 使用位置 |
|---|---|---|---|---|
| `ai.chat.placeholder` | Message {agent} — @ to include context, / for commands | 向 {agent} 发送消息 — @ 引用上下文，/ 使用命令 | 给 {agent} 发消息 — / 使用命令 | 输入框占位（Metcatty P0 不做 @ 引用时去掉前半句；做了再恢复） |
| `ai.chat.placeholderDefault` | Message Catty Agent... | 向 Catty Agent 发送消息... | 给 Catty Agent 发消息… | 无 agent 名时（与 Metcatty 现有 “Message Catty Agent…” 统一） |
| `ai.chat.resizeInput` | Drag to resize the message input | 拖动调整消息输入框高度 | — | 拖动条 |
| `ai.chat.attach` | Attach | 附件 | 添加附件 | “+”按钮 |
| `ai.chat.menuContext` | Context | 上下文 | — | “+”菜单分组 |
| `ai.chat.menuFiles` | Files | 文件 | — | “+”菜单 |
| `ai.chat.menuImage` | Image | 图片 | — | “+”菜单 |
| `ai.chat.menuMentionHost` | Mention Host | 提及主机 | — | “+”菜单 |
| `ai.chat.menuSlashCommands` | Slash Commands | 快捷命令 | 斜杠命令 | “+”菜单（与“快捷消息”区分） |
| `ai.chat.terminalSelectionAttachment` | Terminal selection | 终端选区 | — | 附件 chip |
| `ai.chat.terminalSelectionLines` | lines: {count} | {count} 行 | — | 附件 chip |
| `ai.chat.contextUsage` | Context usage: {used} / {max} tokens | 上下文使用：{used} / {max} tokens | 上下文用量：{used} / {max} tokens | 用量环 tooltip |
| `ai.vision.unsupportedModelWarning` | Current model ({model}) does not support image input. Switch to a vision-capable model to read remote screens. | 当前模型（{model}）不支持图片输入，切换至支持视觉的模型即可看图读屏。 | 当前模型（{model}）不支持图片输入，请切换到支持视觉的模型。 | 视觉警告条（P2；“读屏”指远程桌面，Metcatty 无此功能） |
| `ai.vision.switchModel` | Switch model | 切换模型 | — | 视觉警告条按钮 |
| `ai.safety.permissionMode` | Permission Mode | 权限模式 | — | 权限芯片 tooltip；设置页 |
| `ai.chat.permObserver` | Observer | 观察 | 观察者 | 权限芯片（与设置页“观察者”统一） |
| `ai.chat.permObserverDesc` | Read only | 只读 | — | 权限芯片 |
| `ai.chat.permConfirm` | Confirm | 确认 | — | 权限芯片 |
| `ai.chat.permConfirmDesc` | Ask before writes | 写操作前确认 | — | 权限芯片 |
| `ai.chat.permAuto` | Auto | 自动 | — | 权限芯片 |
| `ai.chat.permAutoDesc` | Run freely | 自由执行 | — | 权限芯片 |
| `ai.chat.slashCommands` | Slash commands | 快捷命令 | 斜杠命令 | 斜杠弹层 |
| `ai.chat.slashSystemCommands` | Commands | 系统命令 | — | 斜杠弹层分区 |
| `ai.chat.slashQuickMessages` | Quick messages | 快捷消息 | — | 斜杠弹层分区 |
| `ai.chat.slashEmptyHint` | Add prompts in Settings → AI → Quick Messages. | 可在 设置 → AI → 快捷消息 中添加常用提示词。 | 可在 设置 → Catty Agent → 聊天 → 快捷消息 中添加常用提示词。 | 斜杠弹层空提示 |
| `ai.chat.slashNoResults` | No matching commands | 没有匹配的命令 | — | 斜杠弹层无结果 |
| `ai.chat.slashCompactDesc` | Summarize earlier conversation context | 压缩较早的会话上下文 | — | `/compact` 说明 |
| `ai.chat.slashStopDesc` | Stop the current AI turn and cancel in-flight tools | 停止当前 AI 回合并取消进行中的工具 | — | `/stop` 说明 |
| `ai.chat.slashRenameDesc` | Rename the current chat (/rename <title>) | 重命名当前聊天（/rename <标题>） | 重命名当前会话（/rename <标题>） | `/rename` 说明 |
| `ai.chat.slashChatsDesc` | List the chats visible to this panel | 列出此面板可见的聊天 | 列出此面板可见的会话 | `/chats` 说明 |
| `ai.chat.slashRebindDesc` | Rebind a disconnected chat to this panel (/rebind <n>) | 将断联的聊天重绑到此面板（/rebind <序号>） | — | `/rebind` 说明 |

系统命令的名称（Compact context / Stop / Rename chat / List chats / Rebind chat）在 Netcatty 中是**硬编码英文**，没有 i18n 键。【源码】infrastructure/ai/quickMessages.ts:125-129。Metcatty 应本地化（建议：压缩上下文 / 停止 / 重命名会话 / 列出会话 / 重新绑定会话）。

### 5.7 模型选择器与思考深度

| 键 | en | zh-CN | Metcatty zh-Hans | 使用位置 |
|---|---|---|---|---|
| `ai.chat.selectProvider` | Select provider | 选择提供商 | — | 模型芯片（未绑定）、弹层 |
| `ai.chat.selectModel` | Select model | 选择模型 | — | 模型芯片 |
| `ai.chat.selectProviderAndModel` | Select provider and model | 选择提供商和模型 | — | 模型芯片 tooltip |
| `ai.chat.noModel` | No model | 未选择模型 | — | 模型芯片 |
| `ai.chat.providers` | Providers | 提供商 | — | 弹层提供商视图 |
| `ai.chat.models` | Models | 模型 | — | 弹层模型视图 |
| `ai.chat.searchModels` | Search models | 搜索模型 | — | 弹层搜索框 |
| `ai.chat.useCustomModel` | Use "{id}" | 使用 “{id}” | 使用“{id}” | 自定义模型 ID |
| `ai.chat.pinned` | Pinned | 已固定 | — | 置顶分区（P1） |
| `ai.chat.pinModel` | Pin model | 固定模型 | — | 置顶操作 |
| `ai.chat.unpinModel` | Unpin model | 取消固定 | — | 置顶操作 |
| `ai.chat.refreshModelList` | Refresh model list | 刷新模型列表 | — | 弹层刷新 |
| `ai.chat.noMatchingModels` | No matching models | 没有匹配的模型 | — | 弹层无结果 |
| `ai.chat.modelCatalogSourceLive` | Live catalog | 实时目录 | — | 目录来源 |
| `ai.chat.modelCatalogSourceCached` | Cached · last success {time} | 缓存 · 上次成功 {time} | — | 目录来源 |
| `ai.chat.modelCatalogSourceCachedNoTime` | Cached | 缓存 | — | 目录来源 |
| `ai.chat.modelCatalogSourcePresets` | Built-in default list | 内置默认列表 | — | 目录来源 |
| `ai.vision.modelSupportsVision` | Supports image input | 支持图片输入 | — | 视觉徽标 |
| `ai.chat.thinkingLevel` | Thinking | 思考强度 | — | 思考芯片 tooltip（P1） |
| `ai.chat.thinkingDefault` | Provider default | 跟随提供商默认 | — | 思考菜单首项 |
| `ai.chat.thinkingOff` | Off | 关闭 | — | 思考级别 off |

### 5.8 导出与文件回复

| 键 | en | zh-CN | Metcatty zh-Hans | 使用位置 |
|---|---|---|---|---|
| `ai.chat.exportConversation` | Export conversation | 导出对话 | — | 顶栏 ⇩ tooltip（P1） |
| `ai.chat.exportAs` | Export As | 导出为 | — | 导出菜单标题 |
| `ai.chat.exportMarkdown` | Markdown | Markdown | — | 导出菜单 |
| `ai.chat.exportJSON` | JSON | JSON | — | 导出菜单 |
| `ai.chat.exportPlainText` | Plain Text | 纯文本 | — | 导出菜单 |
| `ai.chat.deliveredTextFile.source` | Text included in this reply | 文件正文已包含在回复中 | — | 文件回复卡片（P2） |
| `ai.chat.deliveredTextFile.preview` | Preview | 预览 | — | 文件回复卡片 |
| `ai.chat.deliveredTextFile.hidePreview` | Hide preview | 收起预览 | — | 文件回复卡片 |
| `ai.chat.deliveredTextFile.save` | Save as | 另存为 | 存储为… | 文件回复卡片（与 macOS 菜单用语一致） |
| `ai.chat.deliveredTextFile.saving` | Saving… | 正在保存… | — | 文件回复卡片 |
| `ai.chat.deliveredTextFile.saved` | File saved | 文件已保存 | — | 保存结果 |
| `ai.chat.deliveredTextFile.exists` | That file exists. Choose another name. | 文件已存在，请另选名称。 | — | 保存结果 |
| `ai.chat.deliveredTextFile.failed` | Could not save this file. | 无法保存该文件。 | — | 保存结果 |
| `ai.chat.deliveredTextFile.unavailable` | Saving is not available in this window. | 此窗口不支持保存。 | — | 保存结果 |
| `ai.chat.deliveredTextFile.previewPartial` | Preview is shortened. Saving keeps the full file. | 预览已截短，保存时保留完整文件。 | — | 预览超 32KB |

### 5.9 Netcatty 中硬编码、Metcatty 需新增的文案

| 位置 | Netcatty 原文 | Metcatty en 建议 | Metcatty zh-Hans 建议 | 证据 |
|---|---|---|---|---|
| 发送按钮 tooltip | Send / Stop / Waiting... | Send / Stop / Waiting… | 发送 / 停止 / 等待中… | components/ai-elements/prompt-input.tsx:188-195 |
| 模型拉取失败 | Failed to fetch models ({error}) | Couldn’t load models (%@) | 无法加载模型列表（%@） | components/settings/tabs/ai/ModelSelector.tsx:161 |
| 正则校验错误 | JS 引擎报错原文 | Invalid regular expression | 正则表达式无效 | components/settings/tabs/ai/SafetySettings.tsx:87-92 |
| 斜杠系统命令名 | Compact context / Stop / Rename chat / List chats / Rebind chat | 同左 | 压缩上下文 / 停止 / 重命名会话 / 列出会话 / 重新绑定会话 | infrastructure/ai/quickMessages.ts:125-129 |
| 回到底部按钮 | 无文字（仅图标）【未确认：是否有 aria-label】 | Scroll to Bottom | 滚动到底部 | components/ai-elements/conversation.tsx:24-52 |
| 复制消息全文（新增，§2.3） | — | Copy Message | 拷贝消息 | — |
| 重试（新增，§2.3） | — | Retry | 重试 | — |

### 5.10 设置页：提供商

| 键 | en | zh-CN | Metcatty zh-Hans | 使用位置 |
|---|---|---|---|---|
| `ai.providers` | Providers | 提供商 | — | 子页 / 分区标题 |
| `ai.providers.empty` | No providers configured. Add a provider to get started. | 尚未配置提供商。添加一个提供商以开始使用。 | — | 空状态 |
| `ai.providers.add` | Add Provider | 添加提供商 | — | 添加按钮 |
| `ai.providers.modal.title` | Add AI Provider | 添加 AI 提供商 | — | 添加弹窗 |
| `ai.providers.modal.searchPlaceholder` | Search providers, models, or domains... | 搜索提供商、模型或域名... | 搜索提供商、模型或域名… | 添加弹窗（P2） |
| `ai.providers.modal.clearSearch` | Clear search | 清除搜索 | — | 添加弹窗 |
| `ai.providers.modal.categoriesLabel` | Provider categories | 提供商分类 | — | 添加弹窗 |
| `ai.providers.modal.added` | Added | 已添加 | — | 已添加角标 |
| `ai.providers.modal.noResults` | No matching providers | 未找到匹配的提供商 | — | 添加弹窗 |
| `ai.providers.modal.noResultsHint` | Try another keyword, or set up any OpenAI / Anthropic / Google compatible endpoint manually. | 换个关键词试试，或直接添加自定义 OpenAI / Anthropic / Google 兼容接口。 | — | 添加弹窗 |
| `ai.providers.modal.useCustom` | Add Custom Provider | 添加自定义提供商 | — | 添加弹窗 |
| `ai.providers.modal.customName` | Custom | 自定义 | — | 自定义提供商名 |
| `ai.providers.modal.subtitle.ollama` | Local or Ollama Cloud · localhost:11434 | 本地或 Ollama Cloud · localhost:11434 | — | 预设副标题 |
| `ai.providers.modal.subtitle.custom` | OpenAI / Anthropic / Google compatible | OpenAI / Anthropic / Google 兼容接口 | — | 预设副标题 |
| `ai.providers.active` | Active | 活跃 | 当前使用 | 卡片徽标 |
| `ai.providers.apiKeyConfigured` | API key configured | API Key 已配置 | API 密钥已配置 | 卡片状态 |
| `ai.providers.noApiKey` | No API key | 未设置 API Key | 未设置 API 密钥 | 卡片状态 |
| `ai.providers.configure` | Configure | 配置 | — | ✎ tooltip |
| `ai.providers.remove` | Remove | 移除 | — | 🗑 tooltip |
| `confirm.removeProvider` | Remove provider "{name}"? | 移除提供商 "{name}"？ | 移除提供商“{name}”？ | 删除确认（core.ts） |
| `action.remove` | Remove | 移除 | — | 删除确认按钮（core.ts） |
| `ai.providers.name` | Display Name | 显示名称 | — | 表单 |
| `ai.providers.name.placeholder` | e.g. My Provider | 例如 我的提供商 | 例如：我的提供商 | 表单 |
| `ai.providers.style` | Protocol style | 协议风格 | — | 表单 |
| `ai.providers.style.anthropic` | Anthropic-compatible | Anthropic 兼容 | — | 表单 |
| `ai.providers.style.openai` | OpenAI-compatible | OpenAI 兼容 | — | 表单 |
| `ai.providers.style.google` | Google-compatible | Google 兼容 | — | 表单 |
| `ai.providers.style.inherited` | auto | 默认 | 自动 | 表单（未覆盖时的标注） |
| `ai.providers.style.help` | Selects which API format requests use. Override when a third-party endpoint speaks a different dialect than its provider type suggests. | 决定请求使用哪种 API 格式。当第三方端点的协议与其提供商类型不一致时，可手动覆盖。 | — | 表单 |
| `ai.providers.openaiApi` | OpenAI API format | OpenAI 请求格式 | — | 表单 |
| `ai.providers.openaiApi.chat` | Chat Completions | Chat Completions | — | 表单 |
| `ai.providers.openaiApi.responses` | Responses | Responses | — | 表单 |
| `ai.providers.openaiApi.help` | Chat Completions works with most OpenAI-compatible endpoints. Responses can raise cache hit rates on relays that support /v1/responses. | 默认 Chat Completions，兼容大多数 OpenAI 兼容接口。部分中转站在 Responses（/v1/responses）上缓存命中率更高。 | — | 表单 |
| `ai.providers.icon.change` | Change icon | 修改图标 | — | 表单（P2） |
| `ai.providers.icon.upload` | Upload image | 上传图片 | — | 表单 |
| `ai.providers.icon.reset` | Reset | 恢复默认 | — | 表单 |
| `ai.providers.icon.close` | Close | 收起 | — | 表单 |
| `ai.providers.icon.uploadedNote` | Custom icon (64×64 WebP) | 自定义图标（64×64 WebP） | — | 表单 |
| `ai.providers.icon.errorType` | Please choose an image file. | 请选择图片文件。 | — | 表单 |
| `ai.providers.headers` | Custom HTTP Headers | 自定义 HTTP 请求头 | — | 表单（P2） |
| `ai.providers.headers.help` | Optional headers for this provider. Values are hidden and encrypted when saved. | 为此服务添加可选请求头。内容会隐藏显示并在保存时加密。 | 为此提供商添加可选请求头。内容会隐藏显示，并保存在钥匙串中。 | 表单 |
| `ai.providers.headers.name` | Header name | 请求头名称 | — | 表单 |
| `ai.providers.headers.value` | Header value | 请求头内容 | — | 表单 |
| `ai.providers.headers.add` | Add header | 添加请求头 | — | 表单 |
| `ai.providers.headers.remove` | Remove header | 删除请求头 | — | 表单 |
| `ai.providers.headers.invalid` | Use valid, unique HTTP headers. Content-Length and Transfer-Encoding are managed automatically. | 请填写有效且不重复的请求头。Content-Length 和 Transfer-Encoding 由应用自动设置。 | — | 表单校验 |
| `ai.providers.headers.loadError` | Unable to unlock saved headers. Cancel and try again after unlocking your system keychain. | 无法解锁已保存的请求头。请取消编辑，解锁系统钥匙串后重试。 | — | 表单 |
| `ai.providers.headers.saveError` | Unable to save securely. Check that your system keychain is available and try again. | 无法安全保存。请确认系统钥匙串可用后重试。 | — | 表单 |
| `ai.providers.apiKey` | API Key | API Key | API 密钥 | 表单 |
| `ai.providers.apiKey.placeholder` | Enter API key | 输入 API Key | 输入 API 密钥 | 表单 |
| `ai.providers.apiKey.decrypting` | Decrypting... | 解密中... | 正在读取钥匙串… | 表单（Metcatty 从钥匙串读，不是“解密”） |
| `ai.providers.fixedBaseUrl.help` | Fixed by the provider. Netcatty chooses the endpoint path for each model automatically. | 由提供商固定，Netcatty 会按模型自动选择对应的接口路径。 | 由提供商固定，Metcatty 会按模型自动选择对应的接口路径。 | 表单 |
| `ai.providers.baseUrl` | Base URL | Base URL | 接口地址 | 表单（Metcatty 现有译法） |
| `ai.providers.baseUrl.anthropicHelp` | Anthropic-compatible: host with or without /v1 (for example https://gateway.example or https://gateway.example/v1). Detection and chat both use /v1/models and /v1/messages. | Anthropic 兼容：可填不带或带 /v1 的主机（例如 https://gateway.example 或 https://gateway.example/v1）。检测与聊天都会请求 /v1/models、/v1/messages。 | — | 表单 |
| `ai.providers.baseUrl.ollamaHelp` | Local Ollama: http://localhost:11434/v1 (no API key). Ollama Cloud: https://ollama.com/v1 plus your cloud API key. | 本地 Ollama：http://localhost:11434/v1（无需 API Key）。Ollama Cloud：https://ollama.com/v1，并填写 Cloud API Key。 | 本地 Ollama：http://localhost:11434/v1（无需 API 密钥）。Ollama Cloud：https://ollama.com/v1，并填写 Cloud API 密钥。 | 表单 |
| `ai.providers.skipTLSVerify` | Skip TLS certificate verification (for self-signed certs) | 跳过 TLS 证书验证（用于自签名证书） | — | 表单（P2） |
| `ai.providers.defaultModel` | Default Model | 默认模型 | — | 表单 |
| `ai.providers.defaultModel.placeholder` | e.g. gpt-4o, claude-sonnet-4-20250514 | 例如 gpt-4o, claude-sonnet-4-20250514 | 例如：gpt-4o、claude-sonnet-4-20250514 | 表单 |
| `ai.providers.contextWindow` | Context window | 上下文窗口 | — | 表单 |
| `ai.providers.contextWindow.placeholder` | e.g. 128000 | 例如 128000 | 例如：128000 | 表单 |
| `ai.providers.contextWindow.help` | Leave blank to use the model list value when available, otherwise Netcatty uses a safe default. | 留空时优先使用模型列表返回的值；如果没有，Netcatty 会使用安全默认值。 | 留空时优先使用模型列表返回的值；如果没有，Metcatty 会使用安全默认值。 | 表单 |
| `ai.providers.contextWindow.error` | Enter a positive whole number, or leave it blank. | 请输入正整数，或留空。 | — | 表单校验 |
| `ai.providers.refreshModels` | Refresh models | 刷新模型列表 | — | ⟳ tooltip |
| `ai.providers.searchModel` | Search or type model ID... | 搜索或输入模型 ID... | 搜索或输入模型 ID… | 默认模型占位 |
| `ai.providers.loadingModels` | Loading models... | 加载模型中... | 正在加载模型… | 下拉状态 |
| `ai.providers.noMatchingModels` | No matching models | 没有匹配的模型 | — | 下拉状态 |
| `ai.providers.clickToLoadModels` | Click to load models | 点击加载模型 | — | 下拉状态 |
| `ai.providers.showingModels` | Showing first 100 of {count} models. Type to filter. | 显示前 100 个，共 {count} 个模型。输入以筛选。 | — | 下拉页脚 |
| `ai.providers.test` | Test | 检测 | 检测连接 | 检测按钮 |
| `ai.providers.test.testing` | Testing… | 检测中… | — | 检测中 |
| `ai.providers.test.ok` | Connected ({latency} ms) | 连接正常（{latency} ms） | — | 检测结果 |
| `ai.providers.test.warn` | Reached endpoint, but response looks incomplete ({latency} ms) | 已连通，但响应不完整（{latency} ms） | — | 检测结果 |
| `ai.providers.test.warnSlow` | Connected, but slow ({latency} ms) | 已连通，但较慢（{latency} ms） | — | 检测结果 |
| `ai.providers.test.error` | Failed ({detail}) | 检测失败（{detail}） | — | 检测结果 |
| `ai.providers.test.missingBaseUrl` | Enter a Base URL first | 请先填写 Base URL | 请先填写接口地址 | 检测结果 |
| `ai.providers.test.missingApiKey` | Enter an API key first | 请先填写 API Key | 请先填写 API 密钥 | 检测结果 |
| `ai.providers.test.unavailable` | Connection test is unavailable in this environment | 当前环境无法进行连接检测 | — | 检测结果 |
| `ai.providers.advancedParams` | Advanced Parameters | 高级参数 | — | 折叠区 |
| `ai.providers.advancedParams.hint` | Leave blank to use provider defaults. | 留空则使用提供商默认值。 | — | 折叠区 |
| `ai.providers.advancedParams.maxTokens.placeholder` | e.g. 4096 | 例如 4096 | 例如：4096 | 折叠区 |
| `ai.providers.advancedParams.default` | Provider default | 提供商默认 | — | 折叠区占位 |
| `ai.providers.advancedParams.reasoningEffort.help` | xhigh and max are only sent when the selected model supports them; otherwise they are clamped to the deepest supported level. | 仅当所选模型支持时才会发送 xhigh 和 max，否则自动收敛到该模型支持的最高档位。 | — | 折叠区 |
| `common.save` | Save | 保存 | — | 保存按钮（core.ts） |
| `common.cancel` | Cancel | 取消 | — | 取消按钮（core.ts） |

### 5.11 设置页：网络搜索

| 键 | en | zh-CN | Metcatty zh-Hans | 使用位置 |
|---|---|---|---|---|
| `ai.webSearch.title` | Web Search | 网络搜索 | — | 子页 / 分区标题 |
| `ai.webSearch.enable` | Enable Web Search | 启用网络搜索 | — | 开关 |
| `ai.webSearch.enable.description` | Allow the AI agent to search the web for current information. | 允许 AI 代理搜索互联网获取最新信息。 | 允许 Catty Agent 搜索互联网获取最新信息。 | 开关说明 |
| `ai.webSearch.provider` | Search Provider | 搜索供应商 | 搜索服务 | 下拉 |
| `ai.webSearch.provider.description` | Choose a web search API provider. | 选择一个网络搜索 API 供应商。 | 选择一个网络搜索 API 服务。 | 下拉说明 |
| `ai.webSearch.apiKey` | API Key | API 密钥 | — | 密码框 |
| `ai.webSearch.apiKey.description` | API key for the selected search provider. | 所选搜索供应商的 API 密钥。 | 所选搜索服务的 API 密钥。 | 密码框说明 |
| `ai.webSearch.apiKey.placeholder` | Enter API key... | 输入 API 密钥... | 输入 API 密钥… | 密码框占位 |
| `ai.webSearch.apiHost` | API Host | API 地址 | — | 文本框 |
| `ai.webSearch.apiHost.description` | Custom API endpoint. Leave default unless you use a proxy. | 自定义 API 端点。除非使用代理，否则保持默认值。 | — | 文本框说明 |
| `ai.webSearch.apiHost.searxngDescription` | URL of your SearXNG instance (required). | SearXNG 实例的 URL（必填）。 | — | SearXNG 时的说明 |
| `ai.webSearch.maxResults` | Max Results | 最大结果数 | — | 数字框 |
| `ai.webSearch.maxResults.description` | Maximum number of search results to return (1-20). | 搜索返回的最大结果数（1-20）。 | — | 数字框说明 |

### 5.12 设置页：安全、命令黑名单、许可记忆表

| 键 | en | zh-CN | Metcatty zh-Hans | 使用位置 |
|---|---|---|---|---|
| `ai.safety.title` | Safety | 安全 | — | 子页 / 分区标题 |
| `ai.safety.permissionMode` | Permission Mode | 权限模式 | — | 下拉 |
| `ai.safety.permissionMode.description` | Controls how the AI interacts with your Netcatty terminal sessions. Observer mode blocks write operations that go through Netcatty. External agent CLIs may still have their own local tools and approval flow. | 控制 AI 通过 Netcatty 访问终端会话的方式。观察者模式会阻止经由 Netcatty 的写操作；外部 Agent CLI 可能仍有自己的本机工具和审批流程。 | 控制 Catty Agent 访问终端会话的方式。观察者模式会阻止所有写操作。 | 下拉说明（去掉外部 Agent 句） |
| `ai.safety.permissionMode.observer` | Observer - Read only, no actions | 观察者 - 只读，禁止操作 | 观察者：只读，禁止操作 | 下拉选项 |
| `ai.safety.permissionMode.confirm` | Confirm - Ask before actions | 确认 - 操作前询问 | 确认：操作前询问 | 下拉选项 |
| `ai.safety.permissionMode.auto` | Auto - Execute freely | 自动 - 自由执行 | 自动：自由执行 | 下拉选项 |
| `ai.safety.responseIdleTimeout` | Built-in AI Response Wait | 内置 AI 响应等待时间 | 响应等待时间 | 数字框（Metcatty 只有内置 Agent） |
| `ai.safety.responseIdleTimeout.description` | Cancel a built-in AI request after this many seconds without a new response. This setting does not control total response time or command execution. | 内置 AI 请求连续这么多秒没有收到新响应时会被取消。这个设置不控制整段响应总时长，也不影响命令超时。 | AI 请求连续这么多秒没有收到新响应时会被取消。这个设置不控制整段响应总时长，也不影响命令超时。 | 数字框说明 |
| `ai.safety.responseIdleTimeout.unit` | sec | 秒 | — | 单位 |
| `ai.safety.commandTimeout` | Command Timeout | 命令超时 | — | 数字框 |
| `ai.safety.commandTimeout.description` | Maximum seconds a command can run before being terminated through Netcatty execution. | 通过 Netcatty 执行命令时允许运行的最长秒数，超时将被终止。 | Catty Agent 执行命令时允许运行的最长秒数，超时将被终止。 | 数字框说明 |
| `ai.safety.commandTimeout.unit` | sec | 秒 | — | 单位 |
| `ai.safety.maxIterations` | Max Iterations | 最大迭代次数 | — | 数字框 |
| `ai.safety.maxIterations.description` | Maximum number of AI tool-use loops to prevent runaway execution. External agents may have their own internal iteration limits that take precedence. | 防止 AI 失控执行的最大工具调用循环次数。外部 Agent 可能有自己的内部迭代限制，以其为准。 | 防止 AI 失控执行的最大工具调用循环次数。 | 数字框说明 |
| `ai.safety.toolOutputMaxChars` | Built-in AI Tool Output Limit | 内置 AI 工具输出限制 | 工具输出限制 | 数字框 |
| `ai.safety.toolOutputMaxChars.description` | Maximum characters kept inline per built-in AI tool result (such as terminal commands or SFTP reads) before truncating and spilling the full output to a saved handle (2,000–200,000). | 内置 AI 单次工具调用（如终端命令或 SFTP 读取）直接返回的最大字符数，超出后会截断并将完整结果保存为可读取的句柄（2,000–200,000）。 | — | 数字框说明 |
| `ai.safety.toolOutputMaxChars.unit` | chars | 字符 | — | 单位 |
| `ai.safety.blocklist` | Command Blocklist | 命令黑名单 | — | 黑名单标题 |
| `ai.safety.blocklist.description` | Regex patterns to block dangerous commands executed through Netcatty. | 用于拦截通过 Netcatty 执行的危险命令的正则表达式。 | 用于拦截 Catty Agent 危险命令的正则表达式。 | 黑名单说明 |
| `ai.safety.blocklist.placeholder` | Regex pattern... | 正则表达式... | 正则表达式… | 行占位 |
| `ai.safety.blocklist.reset` | Reset to defaults | 恢复默认 | — | 按钮 |
| `ai.safety.blocklist.add` | Add pattern | 添加规则 | — | 按钮 |
| `ai.safety.note` | These safety settings are enforced for actions that go through Netcatty. External agent CLIs may also expose local tools that are governed by the agent itself. | 这些安全设置会约束经由 Netcatty 执行的操作。外部 Agent CLI 也可能提供本机工具，那部分由 Agent 自己的控制规则约束。 | 这些安全设置会约束 Catty Agent 执行的所有操作。 | 底部说明 |
| `ai.safety.grants.title` | Permission memory | 许可记忆表 | 已记住的批准 | 分区标题 |
| `ai.safety.grants.heading` | Confirm-mode allow rules | Confirm 模式放行规则 | “确认”模式放行规则 | 卡内标题 |
| `ai.safety.grants.description` | Confirm mode asks before running an operation. Saved rules automatically allow matching operations across all terminal sessions/nodes, and can be edited manually. | Confirm 模式会先询问再执行；保存为规则后，匹配的同类操作会自动放行。规则对所有终端节点/会话生效，也可手动编辑。 | “确认”模式会先询问再执行；保存为规则后，匹配的同类操作会自动放行。规则对所有终端会话生效，也可手动编辑。 | 说明 |
| `ai.safety.grants.empty` | No saved rules yet. Approve a tool with “Always allow”, or add one manually. | 尚无规则。可在审批时选择「一律许可」，或手动添加。 | 尚无规则。可在审批时选择“始终批准”，或手动添加。 | 空状态（zh-CN 的「一律许可」与按钮文字“始终”不一致） |
| `ai.safety.grants.capability` | Capability | 能力 | — | 表头 |
| `ai.safety.grants.commandPattern` | Command pattern (optional) | 命令模式（可选） | — | 表头 |
| `ai.safety.grants.note` | Note (optional) | 备注（可选） | — | 表头 |
| `ai.safety.grants.sessionPattern` | Session pattern | 节点/会话模式 | 会话模式 | 键存在但表格未使用 |
| `ai.safety.grants.add` | Add rule | 添加规则 | — | 按钮 |
| `ai.safety.grants.remove` | Remove | 删除 | — | 🗑 tooltip |
| `ai.safety.grants.export` | Export JSON | 导出 JSON | — | 按钮 |
| `ai.safety.grants.import` | Import JSON | 导入 JSON | — | 按钮 |
| `ai.externalMcp.allowHost` | This server | 此服务器 | — | 能力下拉中 `*` 的显示名 |

### 5.13 设置页：聊天历史、快捷消息、快捷入口

| 键 | en | zh-CN | Metcatty zh-Hans | 使用位置 |
|---|---|---|---|---|
| `ai.chatHistory.title` | Chat History | 聊天历史 | 会话历史 | 分区标题（与面板“会话历史”统一） |
| `ai.chatHistory.messageCap` | Messages kept per chat | 每个会话保留的消息数 | — | 数字框 |
| `ai.chatHistory.messageCap.description` | Maximum number of messages stored per chat (50–2000). Lowering it drops the oldest messages from storage on the next write. Larger values increase storage and cloud-sync size. | 每个会话最多存储的消息条数（50–2000）。调低后会在下一次写入时从存储中丢弃最旧的消息。数值越大，存储占用和云同步体积也越大。 | 每个会话最多存储的消息条数（50–2000）。调低后会在下一次写入时从存储中丢弃最旧的消息。数值越大，占用的存储空间也越大。 | 说明（Metcatty 暂无云同步） |
| `ai.chatHistory.messageCap.unit` | messages | 条消息 | — | 单位 |
| `ai.chatHistory.storageUsage` | Local chat history size | 本地聊天历史大小 | — | 估算行（P2） |
| `ai.chatHistory.storageUsage.description` | Estimate the size of saved chat records as UTF-8 JSON. | 按 UTF-8 JSON 估算已保存的聊天记录大小。 | — | 估算行 |
| `ai.chatHistory.storageUsage.measure` | Measure | 估算 | — | 按钮 |
| `ai.chatHistory.storageUsage.measuring` | Measuring… | 正在估算… | — | 按钮 |
| `ai.chatHistory.storageUsage.result` | Saved records · {count}. Estimated JSON size · {size}. | 已保存 {count} 条记录，JSON 大小约为 {size}。 | — | 结果 |
| `ai.chatHistory.storageUsage.partial` | Records excluded from the size estimate · {count}. | 其中 {count} 条记录未计入大小估算。 | — | 结果 |
| `ai.chatHistory.storageUsage.error` | Could not read the local chat history. Try again. | 无法读取本地聊天历史，请重试。 | — | 结果 |
| `ai.chatHistory.autoLlmTitle` | Auto-generate chat titles | 自动生成会话标题 | — | 开关 |
| `ai.chatHistory.autoLlmTitle.description` | Use a small one-shot LLM call to write a short title after the first message. Falls back to the first line if unavailable. Local setting only. | 首条消息后用一次轻量 LLM 调用生成简短标题；不可用时回退为首句。仅本机生效。 | — | 开关说明 |
| `ai.chatHistory.titleModel` | Title model | 标题模型 | — | 下拉（P2） |
| `ai.chatHistory.titleModel.description` | Provider and model for automatic and manual titles. Manual renaming sends short excerpts from across the conversation. Defaults to the current Catty model. | 用于自动和手动生成标题的提供商和模型。手动重命名会发送覆盖会话不同阶段的短摘录。默认使用当前 Catty 模型。 | — | 下拉说明 |
| `ai.chatHistory.titleModel.none` | No enabled provider available. | 没有可用的 provider。 | 没有可用的提供商。 | 下拉 |
| `ai.chatHistory.titleModel.useCurrentCatty` | Use current Catty model | 使用当前 Catty 模型 | — | 下拉首项 |
| `ai.chatHistory.titleModel.unavailable` | Unavailable | 不可用 | — | 下拉 |
| `ai.chatHistory.titleModel.providerPlaceholder` | Select provider | 选择 provider | 选择提供商 | 下拉占位 |
| `ai.chatHistory.titleModel.modelPlaceholder` | Select model | 选择模型 | — | 下拉占位 |
| `ai.chatHistory.namingPreference` | Manual title template | 手动标题提示词 | — | 多行文本（P2） |
| `ai.chatHistory.namingPreference.help` | Edit the rules for manually regenerating titles. A saved template replaces the default and stays on this device until used. Do not enter credentials. | 可编辑整个命名模板。保存后替换默认模板，仅保存在本机，手动重新生成标题时才会发送。请勿填写密钥或密码。 | — | 说明 |
| `ai.chatHistory.namingPreference.save` | Save preference | 保存偏好 | — | 按钮 |
| `ai.chatHistory.namingPreference.reset` | Restore default | 恢复默认 | — | 按钮 |
| `ai.chatHistory.namingPreference.saved` | Preference saved. | 偏好已保存。 | — | 状态 |
| `ai.chatHistory.namingPreference.resetDone` | Default restored. | 已恢复默认。 | — | 状态 |
| `ai.chatHistory.namingPreference.failed` | Could not save the preference. | 未能保存偏好。 | — | 状态 |
| `ai.quickMessages.title` | Quick Messages | 快捷消息 | — | 分区标题 |
| `ai.quickMessages.description` | Create reusable prompts you can insert from the AI chat with / or the quick-message button. Unlike user skills, quick messages fill the composer with text. | 创建常用提示词，在 AI 聊天框输入 / 或点击快捷按钮即可插入到输入框。与用户 Skills 不同，快捷消息会直接填入消息内容。 | 创建常用提示词，在 AI 聊天框输入 / 即可选用。 | 说明（Metcatty 无 Skills；选择后行为见 §2.16，是直接发送） |
| `ai.quickMessages.add` | Add Quick Message | 添加快捷消息 | — | 按钮 |
| `ai.quickMessages.createTitle` | New Quick Message | 新建快捷消息 | — | 编辑器标题 |
| `ai.quickMessages.editTitle` | Edit Quick Message | 编辑快捷消息 | — | 编辑器标题、✎ |
| `ai.quickMessages.name` | Name | 名称 | — | 字段 |
| `ai.quickMessages.name.placeholder` | e.g. Check disk space | 例如：检查磁盘空间 | — | 字段占位 |
| `ai.quickMessages.slug` | Command | 命令 | — | 字段 |
| `ai.quickMessages.slug.placeholder` | disk-check | disk-check | — | 字段占位 |
| `ai.quickMessages.descriptionField` | Description (optional) | 说明（可选） | — | 字段 |
| `ai.quickMessages.descriptionField.placeholder` | Short hint about what this prompt does | 简短描述这条快捷消息的用途 | — | 字段占位 |
| `ai.quickMessages.content` | Message content | 消息内容 | — | 字段 |
| `ai.quickMessages.content.placeholder` | Full prompt text to insert when selected... | 输入选择后要插入的完整提示词... | 输入选择后要发送的完整提示词… | 字段占位 |
| `ai.quickMessages.empty` | No quick messages yet. Add a few prompts you use often. | 还没有快捷消息。添加几条常用提示，聊天时就能一键插入。 | 还没有快捷消息。添加几条常用提示，聊天时就能一键发送。 | 空状态 |
| `ai.quickMessages.confirmDelete` | Delete quick message "{name}"? | 确定删除快捷消息「{name}」吗？ | 确定删除快捷消息“{name}”吗？ | 删除确认 |
| `ai.quickMessages.error.nameRequired` | Name is required. | 请填写名称。 | — | 校验 |
| `ai.quickMessages.error.invalidSlug` | Command may only contain lowercase letters, numbers, and hyphens. | 命令只能包含小写字母、数字和连字符。 | — | 校验 |
| `ai.quickMessages.error.contentRequired` | Message content is required. | 请填写消息内容。 | — | 校验 |
| `ai.quickMessages.error.slugTaken` | This command is already used by another quick message. | 该命令已被其他快捷消息使用。 | — | 校验 |
| `ai.quickMessages.error.maxItems` | You can save at most {max} quick messages. | 最多只能保存 {max} 条快捷消息。 | — | 校验 |
| `ai.chatShortcuts.title` | Chat Shortcuts | 聊天快捷入口 | — | 分区标题（P2） |
| `ai.chatShortcuts.selectionAction` | Show Add to Conversation when selecting terminal text | 选中终端内容时显示“添加到对话” | — | 开关 |
| `ai.chatShortcuts.selectionAction.description` | Show a small AI button next to selected terminal text. | 在终端里选中文本后显示 AI 快捷按钮。 | — | 开关说明 |

“快捷消息”的 zh-CN 描述说“插入到输入框”，但 §2.16 记录的实际行为是选择后**直接发送**（ChatInput.tsx:1185-1199）。Metcatty 文案按实际行为写；若改为“填入输入框”，则保留 zh-CN 原文。

### 5.14 设置页：AI 隐私（P2）

| 键 | en | zh-CN | Metcatty zh-Hans | 使用位置 |
|---|---|---|---|---|
| `ai.privacy.title` | AI privacy | AI 隐私 | — | 分区标题、对话框标题 |
| `ai.privacy.description` | Filters known sensitive text patterns in Netcatty-managed context and tool results for Catty, integrated agents and external MCP clients. Off by default. It cannot detect every secret. Binary tool responses are blocked while enabled. | 为 Catty、集成 Agent 和外部 MCP 客户端过滤 Netcatty 管理的上下文及工具结果中已知的敏感文本模式。默认关闭，无法识别所有机密。启用时会阻止二进制工具响应。 | 过滤发送给 Catty Agent 的上下文及工具结果中已知的敏感文本模式。默认关闭，无法识别所有机密。启用时会阻止二进制工具响应。 | 说明 |
| `ai.privacy.boundary` | Only Netcatty-managed data and tools are covered. Third-party agents' native tools, direct file access and other MCP servers remain outside this boundary. | 仅覆盖 Netcatty 管理的数据和工具。第三方 Agent 的原生工具、直接读取的文件及其他 MCP 服务器不在保护范围内。 | （Metcatty 可不显示） | 说明 |
| `ai.privacy.enable` | Enable text redaction | 启用文本脱敏 | — | 开关 |
| `ai.privacy.privateIps` | Redact private IP addresses | 隐藏私有 IP 地址 | — | 开关 |
| `ai.privacy.privateIps.description` | Also hide private and local IP addresses in returned text. | 同时隐藏返回文本中的私有和本地 IP 地址。 | — | 开关说明 |
| `ai.privacy.cidrs` | Additional IP ranges (CIDR) | 附加 IP 网段（CIDR） | — | 多行文本 |
| `ai.privacy.cidrs.description` | One IPv4 or IPv6 CIDR per line. Leave empty to use only built-in rules. | 每行一个 IPv4 或 IPv6 CIDR。留空则仅使用内置规则。 | — | 说明 |
| `ai.privacy.patterns` | Custom regular expressions | 自定义正则表达式 | — | 多行文本 |
| `ai.privacy.patterns.description` | One RE2-compatible pattern per line, without / delimiters or flags. Unsupported or unsafe patterns are rejected. | 每行一个兼容 RE2 的模式，不含 / 分隔符或标志。不支持或不安全的模式会被拒绝。 | 每行一个正则表达式，不含 / 分隔符或标志。不支持或不安全的模式会被拒绝。 | 说明（Metcatty 用 NSRegularExpression，不是 RE2） |
| `ai.privacy.connectionScope` | Placeholders stay stable within one managed conversation or external MCP connection. Original values are restored only through Netcatty-managed tool calls in that same scope. | 占位符在同一个受管对话或外部 MCP 连接内保持稳定。只有同一范围内的 Netcatty 受管工具调用才能还原原始值。 | 占位符在同一个会话内保持稳定。只有同一会话内的工具调用才能还原原始值。 | 说明 |
| `ai.privacy.reconnect` | Apply changes, then start a new managed conversation and reconnect external MCP clients. Existing conversations and connections must not reuse placeholders. | 应用更改后，请新建受管对话并重新连接外部 MCP 客户端。已有对话和连接不得复用占位符。 | 应用更改后，请新建会话。已有会话不得复用占位符。 | 琥珀色提示 |
| `ai.privacy.apply` | Apply | 应用 | — | 按钮 |
| `ai.privacy.applying` | Applying... | 正在应用... | 正在应用… | 按钮 |
| `ai.privacy.applied` | AI privacy settings applied. Start a new managed conversation and reconnect external MCP clients. | AI 隐私设置已应用。请新建受管对话并重新连接外部 MCP 客户端。 | AI 隐私设置已应用。请新建会话。 | 结果 |
| `ai.privacy.failed` | AI privacy settings were not applied. | AI 隐私设置未应用。 | — | 结果 |
| `ai.toolSettings.privacyOn` | Text redaction enabled | 已启用文本脱敏 | — | 摘要 |
| `ai.toolSettings.privacyOff` | Text redaction disabled | 未启用文本脱敏 | — | 摘要 |
| `ai.toolSettings.ruleSummary` | {cidrs} additional IP ranges · {patterns} custom patterns | {cidrs} 个附加 IP 范围 · {patterns} 条自定义规则 | — | 摘要 |
| `ai.toolSettings.configurePrivacy` | Configure privacy | 配置隐私 | 配置隐私… | 按钮（打开对话框，按 macOS 习惯加省略号） |
| `ai.toolSettings.unsaved` | Unsaved changes | 有未保存的更改 | — | 对话框 |
| `ai.toolSettings.conflict` | Settings changed in another window. Your draft is preserved. Cancel and reopen to load the saved settings. | 设置已在另一窗口更改，当前草稿已保留。请取消并重新打开以加载已保存的设置。 | （Metcatty 单进程共享模型，可不需要） | 对话框 |
| `common.enabled` | Enabled | 已启用 | — | 摘要（core.ts） |
| `common.disabled` | Disabled | 已禁用 | — | 摘要（core.ts） |

## 6. SwiftUI 实现建议

前提：目标 macOS 15+；本机只有 Command Line Tools，没有 Xcode。所以：

- 视图状态一律写 `@ViewState`（`typealias ViewState = SwiftUI.State`），**不要写 `@State`**。【源码】Metcatty Sources/Metcatty/App/TypeAliases.swift:10-14
- `@Observable`、`@Bindable`、`@Environment`、`@FocusState`、`.onKeyPress`、`NSViewRepresentable` 都可用，项目里已有先例。【源码】Metcatty Sources/Metcatty/App/QuickSwitcher.swift:21、83-85、Sources/Metcatty/SFTP/FileTableView.swift:14
- 避免其他依赖宏插件的写法：`#Preview`、`@Entry`（EnvironmentValues）、Swift Testing 的 `@Test`。测试沿用 `swift run core-checks`（普通可执行目标）。【源码】Metcatty Package.swift:46-53
- 不引入新依赖为优先。本节所有方案只用系统框架；需要依赖的地方单独标出。

### 6.1 视图拆分（文件 / 类型清单）

| 文件（建议路径） | 主要类型 | 职责 | 对应 Netcatty | 优先级 |
|---|---|---|---|---|
| `Sources/Metcatty/AI/AIAgentPanel.swift`（改造现有） | `AIAgentPanel` | 容器：顶栏 + 历史抽屉 或（消息列表 + 最近列表）+ 提示条 + 输入框；未配置时显示引导 | AIChatPanelContent | P0 |
| `Sources/Metcatty/AI/Panel/AIPanelHeader.swift` | `AIPanelHeader` | 标题、撤销、导出、历史、新对话 | §2.1 | P0 |
| `Sources/Metcatty/AI/Panel/AIHistoryDrawer.swift` | `AIHistoryDrawer`、`AIHistoryRow` | 会话列表、搜索、重命名、删除 | §2.2 | P0（搜索/重命名 P1） |
| `Sources/Metcatty/AI/Messages/AIMessageList.swift` | `AIMessageList` | 滚动、跟随底部、尾部窗口、回到底部按钮 | ChatMessageList + conversation | P0 |
| `Sources/Metcatty/AI/Messages/AIMessageRow.swift` | `AIUserBubble`、`AIAssistantMessage`、`AIErrorBox` | 用户气泡（纯文本）、助手消息（思考 → 用量 → 正文 → 工具 → 错误） | §2.3 | P0 |
| `Sources/Metcatty/AI/Messages/AIThinkingBlock.swift` | `AIThinkingBlock` | 思考块 | ThinkingBlock | P1 |
| `Sources/Metcatty/AI/Messages/AIToolCallViews.swift` | `AIToolCallGroup`、`AIToolCallCard` | 工具组、普通工具卡片 | ToolCallGroup、tool-call | P0 |
| `Sources/Metcatty/AI/Messages/AIApprovalCard.swift` | `AIApprovalCard` | 审批卡片（§6.4） | tool-call（pending） | P0 |
| `Sources/Metcatty/AI/Markdown/MarkdownView.swift` | `MarkdownView`、`MarkdownBlockView`、`CodeBlockView`、`MarkdownTableView` | 块级渲染（§6.5） | MessageResponse / Streamdown | P0 |
| `Sources/MetcattyCore/MarkdownBlocks.swift` | `MarkdownBlock`、`MarkdownBlockParser` | 纯逻辑：把 Markdown 切成块；放 Core 方便 `core-checks` 测试 | — | P0 |
| `Sources/Metcatty/AI/Composer/AIComposer.swift` | `AIComposer` | 附件条、输入框、底栏芯片、发送/停止 | ChatInput | P0 |
| `Sources/Metcatty/AI/Composer/ComposerTextView.swift` | `ComposerTextView`（`NSViewRepresentable`，包 `NSTextView`） | 多行输入、⏎ 发送、⇧⏎ 换行、IME（§6.6） | prompt-input | P0 |
| `Sources/Metcatty/AI/Composer/ComposerChips.swift` | `ModelPickerChip`、`ThinkingChip`、`PermissionChip`、`ContextUsageRing` | 底栏芯片 | ComposerModelPicker 等 | 模型 P0，其余 P1 |
| `Sources/Metcatty/AI/Composer/SlashCommandPopover.swift` | `SlashCommandPopover` | 斜杠弹层 | SlashCommandPicker | P1 |
| `Sources/Metcatty/AI/Model/AIChatStore.swift` | `AIChatStore`、`AIChatSession`、`AIChatMessage`、`AIToolCallState` | 状态模型（§6.2） | aiPanelViewState + 会话存储 | P0 |
| `Sources/Metcatty/AI/Model/AIStreamThrottle.swift` | `AIStreamThrottle` | 流式节流（§6.3） | — | P0 |
| `Sources/Metcatty/AI/AIAgentModel.swift`（改造现有） | `AIAgentModel` | 只负责运行一轮 Agent 循环，把事件写入 `AIChatSession` | cattyAgent | P0 |
| `Sources/Metcatty/App/Settings/AISettingsTab.swift`（从 SettingsViews.swift 拆出） | `AISettingsTab`、`AIProvidersPage`、`AIProviderEditor`、`AIChatSettingsPage`、`AIWebSearchPage`、`AISafetyPage` | 设置页（§6.7） | SettingsAITab | P0 |
| `Sources/MetcattyCore/AISettings.swift` | `AIProviderConfig`（Codable）、`AIPermissionMode`、`AIWebSearchConfig`、`AIQuickMessage` | 设置数据结构 + 默认值 + 钳制函数（纯逻辑，可测） | types.ts | P0 |

SwiftPM 的 `Sources/Metcatty` 目标按目录递归收文件，新增子目录不用改 `Package.swift`。【源码】Metcatty Package.swift:32-44

### 6.2 状态模型（`@Observable` 草案）

原则：

1. **粒度按“谁会变”切**。会话列表、单个会话、单条消息、单个工具调用各是一个 `@Observable` 对象。流式时只有最后一条助手消息的 `text` 在变，其他行不会重算（对应 Netcatty 的 `areMessagesEqual` memo，§3.2）。
2. 视图不直接读钥匙串，也不读计算属性背后的外部存储（D-14）。
3. 运行逻辑（`AIAgentModel`）和界面状态（`AIChatStore`）分开；`AIAgentModel` 只往会话里写事件。

```swift
import Foundation
import Observation
import MetcattyCore

enum AIScopeKey: Hashable, Codable { case terminal(String), workspace(String), global }

@MainActor @Observable
final class AIChatStore {
    var sessions: [UUID: AIChatSession] = [:]          // 已加载的会话
    var panelView: [AIScopeKey: AIPanelView] = [:]      // 每个作用域：draft 或 session(id)
    var drafts: [AIScopeKey: AIComposerDraft] = [:]      // 每个作用域的草稿
    var hasAPIKey: [String: Bool] = [:]                 // providerId → 是否已存 Key（D-14）
    var historyOpen = false
    @ObservationIgnored var persistence: AIChatPersistence?   // 存盘不参与观察
}

enum AIPanelView: Hashable { case draft, session(UUID) }

@MainActor @Observable
final class AIChatSession: Identifiable {
    let id: UUID
    var title: String
    var scope: AIScopeKey
    var messages: [AIChatMessage] = []
    var status: Status = .idle          // idle / sending / streaming / awaitingApproval / error / cancelled
    var contextUsage: (used: Int, max: Int, estimated: Bool)?
    var updatedAt: Date
    enum Status: Equatable { case idle, sending, streaming, awaitingApproval, error, cancelled }
    // init 省略
}

@MainActor @Observable
final class AIChatMessage: Identifiable {
    enum Role { case user, assistant, tool, system }
    let id: UUID
    let role: Role
    var text: String                    // 流式时由 AIStreamThrottle 批量追加
    var thinking: String = ""
    var thinkingDuration: Duration?
    var toolCalls: [AIToolCallState] = []
    var usage: AITokenUsage?
    var error: AIErrorInfo?             // message + retryable
    var iterationLimit: Int?
    var attachments: [AIAttachment] = []
    // init 省略
}

@MainActor @Observable
final class AIToolCallState: Identifiable {
    enum Phase: Equatable { case pendingApproval, running, done, failed(String), interrupted, rejected }
    let id: String                      // tool_call_id
    let name: String
    let frozenCommand: String?          // 进入 pending 时冻结（§2.6 命令冻结）
    let target: String                  // 主机 / 会话标签，醒目显示
    var arguments: String
    var phase: Phase
    var output: String = ""
    var exitCode: Int?
    @ObservationIgnored var decision: CheckedContinuation<AIApprovalDecision, Never>?
}

enum AIApprovalDecision { case once, always, reject }
```

- 设置用独立的 `@Observable final class AISettingsStore`（读写 UserDefaults，Key 走钥匙串），沿用现有 `AppSettings` 的写法：属性 `didSet` 时写回 UserDefaults。【源码】Metcatty Sources/Metcatty/Terminal/TerminalAppearance.swift:235-258
- 审批 continuation 只能恢复一次：`decide(_:)` 里先取出再置 nil；`stop()` / 切会话 / 删会话时统一用 `.reject` 恢复所有未决 continuation（D-03）。
- 草稿文字不放进会被整面板观察的属性里：`AIComposerDraft` 单独一个 `@Observable` 对象，只有输入框读它，按键不会让消息列表重算（对应 §3.2 最后一条）。

### 6.3 流式文本节流

目标：每个 token 不触发一次布局；首个 token 不要等；结束时不丢尾巴。§3.4 第 3 条引用的就是本节。

**规则**

| # | 规则 | 原因 |
|---|---|---|
| T1 | delta 先进缓冲区（非观察属性），每 **50–80ms**（建议 60ms）合并一次写入 `AIChatMessage.text` | 一次写入 = 一次 SwiftUI 更新 |
| T2 | 第一个 delta 立即写入，之后才开始节流 | 首字延迟不增加 |
| T3 | 以下时刻**立即 flush**：流结束、出错、用户停止、开始工具调用、正文与思考切换 | 状态切换前文本必须完整 |
| T4 | 正文和思考用两个独立的节流器 | 两块 UI 独立更新 |
| T5 | 自动滚动只在 flush 时检查一次（§3.4 第 1 条的组合值包含 `text.count`），不按 token 滚动 | 滚动频率与刷新频率一致 |
| T6 | Markdown 解析也按 flush 节奏：已闭合的块缓存，只重新解析最后一个未闭合块（§6.5） | 长回答时解析成本不随长度线性增长 |
| T7 | 后台窗口或面板隐藏时可把间隔放宽到 250ms【未确认：是否值得做，需实测】 | 省电 |

**草案**

```swift
@MainActor
final class AIStreamThrottle {
    private var pending = ""
    private var timer: Task<Void, Never>?
    private var hasFlushedOnce = false
    private let interval: Duration
    private let sink: (String) -> Void            // 例如 { message.text += $0 }

    init(interval: Duration = .milliseconds(60), sink: @escaping (String) -> Void) {
        self.interval = interval
        self.sink = sink
    }

    func append(_ delta: String) {
        pending += delta
        if !hasFlushedOnce { flush(); return }     // T2
        guard timer == nil else { return }
        timer = Task { [weak self, interval] in
            try? await Task.sleep(for: interval)
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    func flush() {                                 // T3：结束、出错、停止、工具调用前都要调用
        timer?.cancel()
        timer = nil
        guard !pending.isEmpty else { return }
        let chunk = pending
        pending = ""
        hasFlushedOnce = true
        sink(chunk)
    }
}
```

- 网络层（`AIClient` 的 SSE 解析）在后台产出 delta，通过 `AsyncStream` 交给 `@MainActor` 的 `AIAgentModel`；节流器在主线程上，不需要锁。
- 停止时先 `flush()` 再改状态为 `cancelled`，保证已收到的文字留在消息里。
- 验收：一段 5,000 token 的回答，主线程上 `text` 写入次数应在“时长 ÷ 60ms”量级，而不是 5,000 次（可以在 `sink` 里计数验证）。

### 6.4 审批卡片：键盘与焦点（修 D-09）

现状问题：`Button("Run") … .keyboardShortcut(.defaultAction)`，焦点不在输入框时按回车就会批准；多张卡片同时 pending 时有多个默认按钮。【源码】Metcatty Sources/Metcatty/AI/AIAgentPanel.swift:122；diagnosis.md D-09。Netcatty 的做法（自动聚焦“批准”、Enter 批准）同样有风险，不照搬（§2.6）。

**规则（P0）**

| # | 规则 |
|---|---|
| K1 | 去掉 `.keyboardShortcut(.defaultAction)`；任何审批按钮都不注册窗口级快捷键 |
| K2 | 新卡片出现时**不移动焦点**。输入框里正在打字的人不会被打断，回车也不会误批准 |
| K3 | 卡片整体 `.focusable()` 并配 `@FocusState`；用户点击卡片空白处或 Tab 进入卡片后，卡片获得焦点（显示焦点环） |
| K4 | 卡片获焦时：`⌘↩` = 批准一次；`Esc` = 拒绝；单独的 `↩` **不做任何事**（或只展开/收起原始命令）。用 `.onKeyPress` 处理并返回 `.handled`，Esc 不再传给输入框的“停止” |
| K5 | 按钮顺序：拒绝（左）→ 批准一次 → 始终批准（右）；“始终批准”在不允许时隐藏（§2.6）。按下任一按钮后卡片立即进入“已响应”，按钮禁用，防重复 |
| K6 | 命中命令黑名单（附录 D §3）或被判为高危的命令：卡片红色边框；“批准”改为弹出 `.confirmationDialog` 二次确认；`⌘↩` 也走二次确认；不提供“始终批准” |
| K7 | 卡片顶部醒目显示目标（`ai.chat.targetLabel` + 主机名）；目标与当前活动终端不同时加警告色（D-13） |
| K8 | 多张卡片 pending 时各自独立；Tab 顺序按时间先后；没有“全部批准” |
| K9 | 卡片出现时滚动到可见（§3.1 R6），并用 `AccessibilityNotification.Announcement` 播报“等待批准：<命令前 60 字>”（§6.8） |
| K10 | 提示文字改为 `⌘↩ 批准一次 · Esc 拒绝`（§5.5），只在卡片获焦时显示，避免误导 |

```swift
struct AIApprovalCard: View {
    let call: AIToolCallState
    let onDecide: (AIApprovalDecision) -> Void
    @FocusState private var focused: Bool
    @ViewState private var responded = false
    @ViewState private var confirmDangerous = false
    var isDangerous: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // 目标、执行上下文、原始命令（展开/复制）……
            HStack {
                Button("Reject", role: .destructive) { decide(.reject) }
                Spacer()
                Button("Approve Once") { approveOnce() }
                Button("Always Approve") { decide(.always) }.opacity(isDangerous ? 0 : 1).disabled(isDangerous)
            }
            .disabled(responded)
            if focused { Text("⌘↩ approve once · Esc reject").font(.caption).foregroundStyle(.secondary) }
        }
        .focusable()
        .focused($focused)
        .onKeyPress(.return, phases: .down) { press in
            guard press.modifiers.contains(.command) else { return .ignored }   // 单独 ↩ 不批准
            approveOnce(); return .handled
        }
        .onKeyPress(.escape) { decide(.reject); return .handled }
        .confirmationDialog("Run a dangerous command?", isPresented: $confirmDangerous) {
            Button("Run", role: .destructive) { decide(.once) }
        }
    }

    private func approveOnce() { isDangerous ? (confirmDangerous = true) : decide(.once) }
    private func decide(_ d: AIApprovalDecision) {
        guard !responded else { return }
        responded = true
        onDecide(d)
    }
}
```

（代码仅示意；“始终批准”隐藏应直接不渲染，这里为了简短用了 opacity。`onKeyPress(_:phases:action:)` 的修饰键读取方式需在实现时按 SDK 核对【未确认】。）

### 6.5 Markdown 渲染（修 D-12）

现状：`AttributedString(markdown:, interpretedSyntax: .inlineOnlyPreservingWhitespace)` 只认行内语法，代码块被压成一行；改成 `.full` 后 `Text` 也不会画块级结构。【源码】Metcatty Sources/Metcatty/AI/AIAgentPanel.swift:89；diagnosis.md D-12

**方案 A（推荐，P0，零依赖）：用 Foundation 的 `.full` 解析结果按块拆分**

1. `AttributedString(markdown: text, options: .init(interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible))`。
2. 遍历 `runs`，按每个 run 的 `presentationIntent`（macOS 12+）分组成块：段落、标题（`header(level:)`）、代码块（`codeBlock(languageHint:)`）、有序/无序列表项（`orderedList` / `unorderedList` + `listItem(ordinal:)`）、引用（`blockQuote`）、表格（`table` / `tableHeaderRow` / `tableRow` / `tableCell`）、分隔线（`thematicBreak`）。
3. 每个块渲染成独立视图：
   - 段落、标题、列表项、引用：`Text(AttributedString 切片)`；行内粗体、斜体、行内代码、链接由 `Text` 自己处理；标题用 `.font(.title3/.headline)`；列表用 `HStack(alignment: .firstTextBaseline)` 画符号或序号，按嵌套深度缩进；引用左侧加竖线。
   - 代码块：`CodeBlockView` —— 顶部一行显示语言标识 + “复制”按钮 +（命令类语言 `bash/sh/zsh/shell/console`）“键入到终端”按钮；正文 `Text(code).font(.system(.callout, design: .monospaced))`，放在 `ScrollView(.horizontal)` 里，不自动换行，保留所有空白；背景 `.quaternary`，圆角 6。
   - 表格：`Grid`（macOS 13+），表头加粗，列间分隔线；超宽时外层 `ScrollView(.horizontal)`。
4. 每个块 `.textSelection(.enabled)`。限制：选区不能跨块【未确认：是否可接受；不接受就需要 `NSTextView` 方案 B】。
5. 链接点击只放行 `http` / `https`；用 `.environment(\.openURL, OpenURLAction { … })` 拦截。

**流式下的处理（与 §6.3 T6 配合）**

- 把文本切成“稳定前缀 + 尾部”：稳定前缀 = 最后一个**不在代码围栏内**的空行之前的内容。稳定前缀解析一次、按长度缓存；每次 flush 只解析尾部。
- 尾部有未闭合的 ```` ``` ````：临时补一个闭合围栏再解析，这样流式中的代码块也按代码块显示，不会闪成普通段落。
- 块的 `id` 用“块序号 + 块类型”，稳定前缀里的块 id 不变，`ForEach` 不会重建它们。
- 用户消息仍按纯文本显示（与 Netcatty 一致，§2.3）。

**方案 B（P2，备选）**：`NSTextView`（TextKit 2）只读视图，把整条消息渲染成一个 `NSAttributedString`，用段落样式和文本块画代码背景。好处是可跨块选择；代价是高度计算和 SwiftUI 布局配合复杂。

**方案 C（需新依赖，单独评估）**：`swift-markdown`（Apple，cmark-gfm）。解析更完整（GFM 表格、任务列表、删除线），但属于新依赖，且仍要自己写渲染视图。【未确认：Foundation 解析器对 GFM 表格、任务列表的支持程度需在 macOS 15 上实测，不够用再考虑方案 C】

**代码高亮**：P2。零依赖做法是对少数语言（shell、JSON、YAML）做关键字/字符串/注释的正则着色，只在块闭合后做一次（§3.4 第 4 条）。

**netcatty-file 文件回复**（§2.10，P2）：在块解析阶段识别语言为 `netcatty-file` 的代码块，流式中不识别，结束后替换为文件卡片。

**验收用例（放进 `core-checks`）**：D-12 里的 ```` ```bash\ndu -sh /var/* | sort -h\n``` ```` 必须解析成 1 个代码块、语言 `bash`、内容含换行；`## 磁盘情况` 解析成 2 级标题；`- 根分区` 解析成无序列表项。

### 6.6 输入框

**建议用 `NSTextView` 包装（`ComposerTextView: NSViewRepresentable`），P0。** 原因：SwiftUI `TextField(axis: .vertical)` 对“⏎ 发送 / ⇧⏎ 换行 / 组字期间不发送”的控制不够细。现在的写法是 `TextField(..., axis: .vertical).onSubmit { ai.send() }`。【源码】Metcatty Sources/Metcatty/AI/AIAgentPanel.swift:52-55。它在输入法组字时按回车的行为【未确认：需实测中文、日文输入法】。

| 项 | 规则 | 实现要点 |
|---|---|---|
| ⏎ | 发送（满足 §2.12 发送条件时） | `NSTextViewDelegate.textView(_:doCommandBy:)` 收到 `insertNewline(_:)` 时，若**无修饰键**则调用发送并返回 `true` |
| ⇧⏎ / ⌥⏎ | 换行 | 同一回调里检查 `NSApp.currentEvent?.modifierFlags` 含 `.shift` 或 `.option` 时返回 `false`，让 `NSTextView` 正常插入换行 |
| IME 组字 | 组字期间回车只确认候选，**不发送** | 先判断 `textView.hasMarkedText()`，为真时返回 `false`；正常情况下输入法会先消费回车，这一步是双保险（对应 Netcatty 的 `isComposing` 检查） |
| 弹层打开时 | ↑/↓ 移动、⏎ 选择、Esc 关闭弹层（优先于发送和停止） | `doCommandBy` 中处理 `moveUp(_:)` / `moveDown(_:)` / `cancelOperation(_:)` |
| Esc | 没有弹层且正在流式时 = 停止（§2.12，P1） | `cancelOperation(_:)` |
| 高度 | 随内容增高：1 行起，最多约 8 行（P0 固定上限 200pt）；超出后内部滚动 | 用 `layoutManager.usedRect` 或 TextKit 2 的 `usageBoundsForTextContainer` 计算，回传给 SwiftUI 的 `frame(height:)` |
| 拖动调高 | P1：顶部拖动条，范围 112 – min(420, 面板高 − 112)（§1.3） | `DragGesture` 改 `maxHeight` |
| 粘贴 / 拖放 | 粘贴图片或文件、拖放文件 → 附件（P1） | 覆写 `readSelection(from:type:)` 或在包装视图上 `.onDrop` |
| 纯文本 | 关闭富文本、自动替换（智能引号、破折号、自动拼写更正），否则命令会被改坏 | `isRichText = false`、`isAutomaticQuoteSubstitutionEnabled = false`、`isAutomaticDashSubstitutionEnabled = false`、`isAutomaticTextReplacementEnabled = false`、`isAutomaticSpellingCorrectionEnabled = false` |
| 占位符 | `ai.chat.placeholder`（§5.6） | 空文本时在上面叠一个 `Text`，`allowsHitTesting(false)` |
| 焦点 | 面板打开时聚焦输入框（§1.4）；发送后保持焦点 | `makeNSView` 后 `window?.makeFirstResponder` |
| 草稿 | 文字只存在 `AIComposerDraft`；切会话、隐藏面板时写回作用域草稿（§2.12） | — |

发送按钮：32pt 圆形，四态 idle / streaming（■ 停止）/ submitted（转圈）/ 禁用（§2.12）；tooltip 本地化（§5.9）。

### 6.7 设置页结构

- 继续用现有 `Settings { SettingsView() }` scene 和 `TabView`，“Catty Agent”标签保留。【源码】Metcatty Sources/Metcatty/App/MetcattyApp.swift:50-51、Sources/Metcatty/App/SettingsViews.swift:8-19
- 现在 `.frame(width: 620, height: 520)` 加在整个 `TabView` 上，所有标签同高。建议把尺寸下放到各标签，AI 标签用约 680×620，或保持外框但让 AI 子页内部滚动（`Form` 本身可滚动）。
- AI 标签内顶部 `Picker(selection: $page) { … }.pickerStyle(.segmented)` 切 4 个子页（提供商 / 聊天 / 网络搜索 / 安全，§4.1）；`page` 用 `@ViewState`，可选用 `@AppStorage` 记住上次子页。
- 每个子页一个 `Form { Section(...) { … } }.formStyle(.grouped)`，与其他标签一致。【源码】Metcatty Sources/Metcatty/App/SettingsViews.swift:27-44
- 提供商：
  - 列表放在一个 `Section` 里，每行：图标、名称、Key 状态、默认模型、“当前使用”标记、编辑和删除按钮。
  - Netcatty 的启用开关其实是单选（§4.2.1）。Metcatty 不要用一排 `Toggle` 表达单选，改为每行一个“设为当前”单选按钮（或顶部 `Picker("当前提供商")`），读屏和视觉都更清楚。
  - 编辑用 `.sheet` 打开 `AIProviderEditor`（一个 `Form`），草稿状态放在编辑器自己的 `@ViewState` 里，“保存”时一次性写回（与 Netcatty 草稿语义一致，§4.2.3）；“检测”和“刷新模型”在编辑器内，结果用 `@ViewState` 保存，参数变化时清空（§4.2.4、§4.2.5）。
  - 删除用 `.confirmationDialog`（§4.2.1）。
- 数字项：`TextField(value:format:)` + 单位 `Text`，失焦或回车时钳制（§4.4）；范围写在 `MetcattyCore/AISettings.swift` 的钳制函数里，`core-checks` 覆盖。
- 密钥项：`SecureField` + “显示”切换（可用 `TextField` 替换显示）；保存后清空输入框，状态显示“已配置”；提供“删除”按钮（D-14）。
- 列表编辑（命令黑名单、许可记忆表、快捷消息）：`List` 或 `Table` 行内编辑；增删按钮放在 `Section` 页脚；快捷消息编辑用 `.sheet`。
- 设置与面板共享同一个 `AISettingsStore`（通过 `.environment` 注入），单进程内即时生效，不需要 Netcatty 的跨窗口冲突提示（§5.14）。

### 6.8 可访问性

| 项 | 规则 | 优先级 |
|---|---|---|
| 图标按钮 | 顶栏、复制、刷新、删除等只有图标的按钮都要 `.help(...)` + `.accessibilityLabel(...)`（Netcatty 的回到底部按钮无文字，§5.9） | P0 |
| 消息行 | 每条消息 `.accessibilityElement(children: .contain)`，前缀标签“你：” / “Catty Agent：”；助手正文按块暴露，代码块标注“代码，语言 bash” | P0 |
| 流式播报 | 不逐 token 播报；回合结束时播报一次“Catty Agent 已回复”；出错时播报错误首句 | P1 |
| 审批卡片 | 出现时播报（§6.4 K9）；卡片提供 `.accessibilityAction(named: "批准一次")`、`"拒绝"`；状态用文字徽标，不只靠颜色（黄 / 绿 / 红） | P0 |
| 焦点顺序 | 输入框 → 发送 → 底栏芯片 → 消息列表；审批卡片可 Tab 进入（§6.4 K3） | P0 |
| 减少动态效果 | `@Environment(\.accessibilityReduceMotion)` 为真时，滚动、思考块展开不做动画，三点指示改为静态“正在生成…” | P1 |
| 对比度 | 状态色（琥珀、红、绿）在浅色和深色模式下都要满足对比度；用系统语义色（`.orange`、`.red`、`.green` + `.secondary`） | P1 |
| 设置页 | 每个控件有可见标签；说明文字用 `Text(...).font(.caption).foregroundStyle(.secondary)` 放在控件下方，并通过 `.accessibilityHint` 关联 | P1 |
| 上下文用量环 | 环本身是图形，要提供文字值：“上下文用量 32%” | P1 |

### 6.9 优先级汇总

| 优先级 | 内容 |
|---|---|
| P0 | 视图拆分与 `@Observable` 状态模型（§6.1、§6.2）；流式节流（§6.3）；审批卡片去掉回车批准、卡片内 ⌘↩ / Esc、高危二次确认（§6.4 K1–K6）；块级 Markdown 方案 A + 代码块复制（§6.5）；`NSTextView` 输入框的 ⏎ / ⇧⏎ / IME（§6.6）；设置页提供商列表、编辑 sheet、检测、刷新模型、删除 Key（§6.7）；基本可访问性标签（§6.8） |
| P1 | 思考块、权限 / 思考芯片、斜杠弹层、拖动调高、Esc 停止、附件粘贴拖放；代码块“键入到终端”（注意 D-08 广播问题）；网络搜索、安全子页、命令黑名单、许可记忆表、快捷消息、会话历史设置；流式结束播报、减少动态效果 |
| P2 | Markdown 方案 B / C、代码高亮、netcatty-file 卡片；后台降频（T7）；隐私设置、快捷入口浮动按钮、存储估算、标题模型与模板；添加提供商弹窗的分类与搜索 |

## 7. 未确认事项汇总

| # | 位置 | 事项 | 建议的确认方式 / 线索 |
|---|---|---|---|
| U1 | §1.4 | 面板快捷键建议 `⌥⌘A` 是否与现有快捷键冲突 | 线索：Metcatty 现有代码**已给 AI 面板绑定 `⌥⌘I`**（Sources/Metcatty/App/MetcattyApp.swift:134，tooltip 见 ContentView.swift:35）。建议沿用 `⌥⌘I`，不再新增 `⌥⌘A` |
| U2 | §2.7 | TerminalArtifactCard 显示哪些字段（命令、输出、退出码之外） | 逐行阅读 components/ai/toolArtifacts/Terminal*.tsx |
| U3 | §2.12 | 附件大小上限 `MAX_AI_CHAT_ATTACHMENT_BYTES` 的具体值 | 读 application/state/useFileUpload 中的常量定义 |
| U4 | §4.3 | 网络搜索不可用时，搜索工具从哪里被移出工具列表 | 对照工具附录（spec-appendix-tools.md）中 web search 工具的注入条件 |
| U5 | §5.9 | Netcatty 回到底部按钮是否有 `aria-label` | 读 components/ai-elements/conversation.tsx:24-52；无论结果如何，Metcatty 都要加标签 |
| U6 | §6.3 T7 | 后台或隐藏时把节流间隔放宽到 250ms 是否值得 | 实现后用 Instruments 比较 CPU 占用 |
| U7 | §6.4 | `onKeyPress(_:phases:action:)` 中读取 ⌘ 修饰键的写法 | 实现时按 macOS 15 SDK 的 `KeyPress.modifiers` 核对，并实测 ⌘↩ 是否先被菜单快捷键截走 |
| U8 | §6.5 | 方案 A 选区不能跨块是否可接受 | 产品决定；不可接受则改方案 B（NSTextView） |
| U9 | §6.5 | Foundation `.full` 解析器对 GFM 表格、任务列表、删除线的支持程度 | 在 macOS 15 上写 `core-checks` 用例实测；不够用再评估方案 C（swift-markdown，新依赖） |
| U10 | §6.6 | 现有 `TextField(axis: .vertical).onSubmit` 在中文 / 日文输入法组字时按回车是否会误发送 | 手动实测；无论结果如何，P0 都建议换成 NSTextView 包装 |

合计 **10** 项。本附录 §1–§3 中原有的 3 项（U1–U3）已一并收入。
