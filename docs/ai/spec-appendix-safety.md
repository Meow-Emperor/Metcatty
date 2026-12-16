# 附录 D：Catty Agent 权限与安全规格

> 来源：Netcatty 源码（根 `Netcatty/Netcatty`）。证据标注：【源码】相对路径:行号；【未确认】表示未在源码中找到直接证据。
> 移植范围：仅内置 Catty Agent。外部 Agent（ACP/Claude Code/Codex 等）与外部 MCP 授权（如 ExternalMcpApprovalsHost）为**范围外**。

## 1. 权限模式

### 1.1 类型、默认值、存储与切换入口

| 项 | 值 | 证据 |
|---|---|---|
| 类型 | `type AIPermissionMode = 'observer' \| 'confirm' \| 'auto'` | 【源码】`infrastructure/ai/types.ts:287` |
| 默认值 | `confirm`。localStorage 中的值不是三者之一（包括缺失）时也回落到 `confirm` | 【源码】`application/state/useAISettingsState.ts:79-83` |
| 存储键 | `netcatty_ai_permission_mode_v1`（全局一份，可同步） | 【源码】`infrastructure/config/storageKeys.ts:220`；`application/syncPayload.ts:629` |
| 设置页切换 | 设置 → AI → Safety → “Permission Mode” 下拉框 | 【源码】`components/settings/tabs/ai/SafetySettings.tsx:113-124` |
| 聊天框切换 | 输入框底部的权限模式菜单（Auto / Confirm / Observer 三项），调用的也是 `setGlobalPermissionMode`，**改的是全局值**，不是只改当前会话 | 【源码】`components/ai/ChatInput.tsx:1934-1956`；`components/AIChatPanelContent.tsx:621` |
| 生效链路 | 修改后同时推给主进程：`aiMcpSetPermissionMode(mode)` | 【源码】`application/state/useAISettingsState.ts:352-365` |
| 每轮取值 | system prompt 用 `context.globalPermissionMode`；工具审批、runtime context 用 `context.permissionMode ?? context.globalPermissionMode`。内置聊天面板不设置 `context.permissionMode`，两者实际相同 | 【源码】`infrastructure/ai/harness/turnDrivers/cattyTurnDriver.ts:254,268,455,533`；`turnDrivers/cattyStreamProcessor.ts:192-193` |
| delegated 轮次 | `runtimeContext.delegated` 为真时不挂 `toolApproval`（插件/委托场景）。**范围外** | 【源码】`turnDrivers/cattyStreamProcessor.ts:192` |

UI 文案（en / zh-CN）【源码】`application/i18n/locales/en/ai.ts:620-625,806-810`、`zh-CN/ai.ts:620-625`：

| 键 | en | zh-CN |
|---|---|---|
| `ai.chat.permObserver` / `…Desc` | Observer / Read only | 观察 / 只读 |
| `ai.chat.permConfirm` / `…Desc` | Confirm / Ask before writes | 确认 / 写操作前确认 |
| `ai.chat.permAuto` / `…Desc` | Auto / Run freely | 自动 / 自由执行 |
| `ai.safety.permissionMode.observer` | Observer - Read only, no actions | — |
| `ai.safety.permissionMode.confirm` | Confirm - Ask before actions | — |
| `ai.safety.permissionMode.auto` | Auto - Execute freely | — |
| `ai.safety.permissionMode.description` | Controls how the AI interacts with your Netcatty terminal sessions. Observer mode blocks write operations that go through Netcatty. External agent CLIs may still have their own local tools and approval flow. | — |

### 1.2 判定算法（`buildCattyToolApproval`）

【源码】`infrastructure/ai/harness/cattyToolApproval.ts:26-94`。每个工具的策略来自生成文件 `infrastructure/ai/harness/generated/cattyToolSpecs.json`（77 个工具，字段 `policy.write / bypassesApproval / bypassesObserverBlock / sensitiveRead / longRunning / requiresChatSession / bypassesChatCancel`）。插件动态工具使用 `dynamicToolPolicies`（范围外）。

```text
onToolCall(toolCall):
  spec = policyByToolName[toolCall.toolName]
  isWrite = spec.policy.write (或动态策略 write)
  if !isWrite                          -> 直接执行（不审批，任何模式）
  if mode == observer && !spec.policy.bypassesObserverBlock
                                       -> denied, reason "Observer mode blocks write operations."
  highRisk = (toolName == remote_desktop_act) && 输入含高风险组合键
  if !highRisk && !needsUserApproval   -> 直接执行
       needsUserApproval = mode == confirm && spec.policy.write && !spec.policy.bypassesApproval
  approved = await requestApproval(toolCallId, toolName, args, chatSessionId, undefined,
                                   highRisk ? "harness.remote_desktop.act:high-risk" : capabilityId)
  approved ? {type: approved} : {type: denied, reason: "User denied tool execution."}
```

要点：
- 审批（AI SDK `toolApproval`）发生在工具 `execute` **之前**；黑名单检查在 `execute` 内部，也就是在**审批之后**（见 §3.5）。【源码】`infrastructure/ai/harness/capabilityTools.ts:943-945`（注释 “SDK approval precedes execute”）
- `terminal_execute` 的执行器在 observer 下还有一层兜底：返回 `Observer mode: command execution is disabled. Switch to Confirm or Auto mode to execute commands.`。【源码】`infrastructure/ai/shared/toolExecutors.ts:78-80`
- `remote_desktop_act` 含高风险组合键时，即使在 auto 模式也必须重新审批，且不能“总是允许”。【源码】`cattyToolApproval.ts:66-87`；测试 `cattyToolApproval.test.ts:99`
- `sensitiveRead` 只是元数据，Catty 审批链路里没有读取它（`grep sensitiveRead` 只出现在生成文件中）。【源码】`harness/generated/cattyToolSpecs.json`；【未确认】其他用途

### 1.3 行为矩阵（按工具）

图例：**R** = 直接执行（无卡片）；**A** = 弹审批卡片（已有匹配的“总是允许”规则时直接执行，见 §2.4）；**D** = 拒绝，原因 `Observer mode blocks write operations.`；**A!** = 每次都必须重新审批（不能授权）。

| 工具类别 | observer | confirm | auto |
|---|---|---|---|
| 只读工具（`write=false`） | R | R | R |
| 写工具，`bypassesObserverBlock=true`（`session_close`、`terminal_stop`，同时 `bypassesApproval=true`） | R | R | R |
| 其余写工具（`write=true`，`bypassesApproval=false`） | D | A | R |
| `remote_desktop_act` 且含高风险组合键 | D | A! | A! |
| 命令类工具（`terminal_execute` / `terminal_start`）命中黑名单 | D（observer 先拦） | 审批通过后在执行时被拒 | 执行时被拒 |

逐工具列表（由 `cattyToolSpecs.json` 生成，`W`=write，`BA`=bypassesApproval，`BO`=bypassesObserverBlock，`SR`=sensitiveRead）：

| # | 工具 | capabilityId | W | BA | BO | SR | observer | confirm | auto |
|---|---|---|---|---|---|---|---|---|---|
| 1 | `get_environment` | `session.environment` |  | ✓ |  |  | R | R | R |
| 2 | `list_attachments` | `attachment.list` |  | ✓ |  |  | R | R | R |
| 3 | `read_attachment` | `attachment.read` |  | ✓ |  | ✓ | R | R | R |
| 4 | `session_reconnect` | `session.reconnect` | ✓ |  |  |  | D | A | R |
| 5 | `session_recover` | `session.recover` | ✓ |  |  |  | D | A | R |
| 6 | `session_close` | `session.close` | ✓ | ✓ | ✓ |  | R | R | R |
| 7 | `terminal_execute` | `terminal.execute` | ✓ |  |  |  | D | A | R |
| 8 | `terminal_start` | `terminal.start` | ✓ |  |  |  | D | A | R |
| 9 | `terminal_poll` | `terminal.poll` |  | ✓ |  |  | R | R | R |
| 10 | `terminal_stop` | `terminal.stop` | ✓ | ✓ | ✓ |  | R | R | R |
| 11 | `sftp_list` | `sftp.list` |  | ✓ |  | ✓ | R | R | R |
| 12 | `sftp_read_file` | `sftp.read` |  | ✓ |  | ✓ | R | R | R |
| 13 | `sftp_write_file` | `sftp.write` | ✓ |  |  |  | D | A | R |
| 14 | `sftp_download` | `sftp.download` | ✓ |  |  |  | D | A | R |
| 15 | `sftp_upload` | `sftp.upload` | ✓ |  |  |  | D | A | R |
| 16 | `sftp_stat` | `sftp.stat` |  | ✓ |  | ✓ | R | R | R |
| 17 | `sftp_home` | `sftp.home` |  | ✓ |  | ✓ | R | R | R |
| 18 | `sftp_mkdir` | `sftp.mkdir` | ✓ |  |  |  | D | A | R |
| 19 | `sftp_delete` | `sftp.delete` | ✓ |  |  |  | D | A | R |
| 20 | `sftp_rename` | `sftp.rename` | ✓ |  |  |  | D | A | R |
| 21 | `sftp_chmod` | `sftp.chmod` | ✓ |  |  |  | D | A | R |
| 22 | `host_get` | `vault.host.get` |  | ✓ |  | ✓ | R | R | R |
| 23 | `vault_hosts_list` | `vault.host.list` |  | ✓ |  | ✓ | R | R | R |
| 24 | `vault_hosts_create` | `vault.hosts.create` | ✓ |  |  |  | D | A | R |
| 25 | `vault_hosts_update` | `vault.host.update` | ✓ |  |  |  | D | A | R |
| 26 | `vault_hosts_delete` | `vault.host.delete` | ✓ |  |  |  | D | A | R |
| 27 | `vault_hosts_import` | `vault.host.import` | ✓ |  |  |  | D | A | R |
| 28 | `host_notes_get` | `vault.host.notes.get` |  | ✓ |  | ✓ | R | R | R |
| 29 | `host_notes_set` | `vault.host.notes.set` | ✓ |  |  |  | D | A | R |
| 30 | `vault_notes_list` | `vault.note.list` |  | ✓ |  |  | R | R | R |
| 31 | `vault_notes_get` | `vault.note.get` |  | ✓ |  |  | R | R | R |
| 32 | `vault_notes_create` | `vault.note.create` | ✓ |  |  |  | D | A | R |
| 33 | `vault_notes_update` | `vault.note.update` | ✓ |  |  |  | D | A | R |
| 34 | `vault_notes_delete` | `vault.note.delete` | ✓ |  |  |  | D | A | R |
| 35 | `vault_notes_import` | `vault.note.import` | ✓ |  |  |  | D | A | R |
| 36 | `vault_identities_list` | `vault.identity.list` |  | ✓ |  | ✓ | R | R | R |
| 37 | `vault_proxy_profiles_list` | `vault.proxyProfile.list` |  | ✓ |  | ✓ | R | R | R |
| 38 | `vault_groups_list` | `vault.group.list` |  | ✓ |  |  | R | R | R |
| 39 | `vault_groups_create` | `vault.group.create` | ✓ |  |  |  | D | A | R |
| 40 | `vault_groups_update` | `vault.group.update` | ✓ |  |  |  | D | A | R |
| 41 | `vault_groups_delete` | `vault.group.delete` | ✓ |  |  |  | D | A | R |
| 42 | `snippets_list` | `vault.snippets.list` |  | ✓ |  |  | R | R | R |
| 43 | `snippets_get` | `vault.snippets.get` |  | ✓ |  |  | R | R | R |
| 44 | `snippets_run` | `vault.snippets.run` | ✓ |  |  |  | D | A | R |
| 45 | `snippets_create` | `vault.snippets.create` | ✓ |  |  |  | D | A | R |
| 46 | `snippets_update` | `vault.snippets.update` | ✓ |  |  |  | D | A | R |
| 47 | `snippets_delete` | `vault.snippets.delete` | ✓ |  |  |  | D | A | R |
| 48 | `scripts_list` | `vault.scripts.list` |  | ✓ |  |  | R | R | R |
| 49 | `scripts_get` | `vault.scripts.get` |  | ✓ |  |  | R | R | R |
| 50 | `scripts_create` | `vault.scripts.create` | ✓ |  |  |  | D | A | R |
| 51 | `scripts_update` | `vault.scripts.update` | ✓ |  |  |  | D | A | R |
| 52 | `scripts_delete` | `vault.scripts.delete` | ✓ |  |  |  | D | A | R |
| 53 | `scripts_run` | `vault.scripts.run` | ✓ |  |  |  | D | A | R |
| 54 | `scripts_reference` | `vault.scripts.reference` |  | ✓ |  |  | R | R | R |
| 55 | `scripts_runs_list` | `vault.scripts.runs.list` |  | ✓ |  |  | R | R | R |
| 56 | `scripts_run_stop` | `vault.scripts.run.stop` | ✓ |  |  |  | D | A | R |
| 57 | `scripts_run_pause` | `vault.scripts.run.pause` | ✓ |  |  |  | D | A | R |
| 58 | `scripts_run_resume` | `vault.scripts.run.resume` | ✓ |  |  |  | D | A | R |
| 59 | `scripts_targets_set` | `vault.scripts.targets.set` | ✓ |  |  |  | D | A | R |
| 60 | `host_connect_scripts_list` | `vault.host.connectScripts.list` |  | ✓ |  |  | R | R | R |
| 61 | `host_connect_scripts_set` | `vault.host.connectScripts.set` | ✓ |  |  |  | D | A | R |
| 62 | `portforward_rules_list` | `portforward.rules.list` |  | ✓ |  |  | R | R | R |
| 63 | `portforward_tunnels_list` | `portforward.tunnels.list` |  | ✓ |  |  | R | R | R |
| 64 | `portforward_rules_create` | `portforward.rules.create` | ✓ |  |  |  | D | A | R |
| 65 | `portforward_rules_update` | `portforward.rules.update` | ✓ |  |  |  | D | A | R |
| 66 | `portforward_rules_duplicate` | `portforward.rules.duplicate` | ✓ |  |  |  | D | A | R |
| 67 | `portforward_rules_delete` | `portforward.rules.delete` | ✓ |  |  |  | D | A | R |
| 68 | `portforward_start` | `portforward.start` | ✓ |  |  |  | D | A | R |
| 69 | `portforward_stop` | `portforward.stop` | ✓ |  |  |  | D | A | R |
| 70 | `tool_output_read` | `harness.tool_output.read` |  | ✓ |  |  | R | R | R |
| 71 | `workspace_get_info` | `harness.workspace.get_info` |  | ✓ |  |  | R | R | R |
| 72 | `workspace_get_session_info` | `harness.workspace.get_session_info` |  | ✓ |  |  | R | R | R |
| 73 | `terminal_read_context` | `harness.terminal.read_context` |  | ✓ |  |  | R | R | R |
| 74 | `remote_desktop_read_screen` | `harness.remote_desktop.read_screen` |  | ✓ |  | ✓ | R | R | R |
| 75 | `remote_desktop_act` | `harness.remote_desktop.act` | ✓ |  |  |  | D | A（高风险时 A!） | R（高风险时 A!） |
| 76 | `web_search` | `harness.web.search` |  | ✓ |  |  | R | R | R |
| 77 | `url_fetch` | `harness.url.fetch` |  | ✓ |  |  | R | R | R |

合计 77 个工具：只读 32 个，写 45 个。【源码】`infrastructure/ai/harness/generated/cattyToolSpecs.json`（由 `scripts/generate-capability-tools.cjs` 生成）

### 1.4 `buildPermissionRules` 三段规则原文

完整原文已收录在附录 E（`docs/ai/spec-appendix-prompt-context.md` §1.1，第 253-286 行，对应源码 `infrastructure/ai/cattyAgent/systemPrompt.ts:213-246`）。为便于移植，这里按“拼接后的最终文本”再给一遍（由源码 `join('\n')` 得出，逐字一致）。插入位置是 system prompt 中的 `## Permission Mode: ${permissionMode}` 标题之后（【源码】`systemPrompt.ts:130-132`）。

**observer**

```text
You are in **observer** mode. You may only perform read-only operations:
- Getting workspace and session info (`workspace_get_info`, `workspace_get_session_info`)
- Reading remote desktop screens (`remote_desktop_read_screen`) when a VNC/RDP session is in scope
- Fetching URLs (`url_fetch`)
- Searching the web (`web_search`)

All write and execute operations are denied. If the user asks you to run a command or modify a file, explain that observer mode does not allow it and suggest switching to confirm or auto mode.
```

**confirm**

```text
You are in **confirm** mode. The system will automatically show an approval prompt to the user for write and execute operations:
- Command execution (`terminal_execute`) will pause and show approval buttons in the UI automatically.

You do NOT need to ask the user for confirmation in your text responses. Just call the tool directly — the approval system handles it. Read-only operations are allowed without any approval.
```

**auto**

```text
You are in **auto** mode. You may execute commands and write files without explicit per-action approval, as long as they are not on the blocklist.

Even in auto mode:
- Always present a plan for multi-step tasks before starting.
- Blocked commands are still denied regardless of mode.
- Exercise caution with destructive or irreversible operations.
```

相关的固定条款（附录 E 已收录，这里只引行号）：Guidelines 第 3 条 “Never execute dangerous commands…”（`systemPrompt.ts:104`，附录 E 第 144 行）；结尾的 “Safety Reminder”（`systemPrompt.ts:139-141`，附录 E 第 179-181 行）。

注意：observer 段只列出了 4 类只读工具，但实际放行的是**所有** `write=false` 的工具（如 `sftp_read_file`、`terminal_read_context`、`vault_hosts_list`），见 §1.3。提示词与实现不完全一致，移植时以实现为准。

## 2. 审批流程

### 2.1 状态机

```mermaid
stateDiagram-v2
    [*] --> Check: 写工具调用（confirm 模式，或高风险 remote_desktop_act）
    Check --> Approved: 已有“总是允许”规则匹配（不出卡片，不记 trace）
    Check --> Pending: 无规则匹配 → 记 approval_requested，渲染卡片
    Pending --> Pending: 用户查看（键盘/滚动/点击）→ 重置空闲计时
    Pending --> ApprovedOnce: “允许”/Enter
    Pending --> ApprovedAlways: “始终”→ 生成并持久化授权规则
    Pending --> Denied: “拒绝”/Esc
    Pending --> TimedOut: 空闲 5 分钟或硬截止 15 分钟
    Pending --> Cancelled: 停止本轮 / 清空会话
    ApprovedOnce --> Execute
    ApprovedAlways --> Execute
    Approved --> Execute
    Execute --> [*]: 执行（仍要过黑名单，§3）
    Denied --> [*]: 返回 denied（User denied tool execution.）
    TimedOut --> [*]: 同 Denied
    Cancelled --> [*]: 同 Denied（cancelled=true）
```

| 阶段 | 行为 | 证据 |
|---|---|---|
| 规则预检 | `isGrantedByRules`：先排除 fresh-only 能力，再从 localStorage 重新读取授权规则并 `matchPermissionGrant`；命中时直接 `resolve(true)`，**不**出卡片、**不**记 trace 事件 | 【源码】`infrastructure/ai/shared/approvalGate.ts:150-162,190-192` |
| 去重 | 同一个 `toolCallId` 已在等待时，不再出第二张卡片，挂到原 Promise 上 | 【源码】`approvalGate.ts:194-203` |
| 挂起 | 记 `approval_requested` trace，放进 `pendingApprovals` Map，通知所有 UI 监听者；组件重新挂载时用 `replayPendingApprovals` 补发 | 【源码】`approvalGate.ts:205-269,392-396` |
| 超时 | 空闲 `CATTY_APPROVAL_TIMEOUT_MS = 5 min`；硬截止 = min(3×空闲, 30 min) 且 ≥ 空闲，默认 15 min。用户的查看动作（`cancelApprovalTimeout`）把空闲计时从“现在”重新开始，但不超过硬截止。**超时只会拒绝，从不自动批准** | 【源码】`shared/approvalConstants.ts:1-35`；`approvalGate.ts:207-263,272-296` |
| 用户决定 | `resolveApproval(id, decision)`：删除 pending、resolve Promise；批准且带 `persistGrants` 时调用 `grantPersister` 写入规则；记 `approval_resolved`（`approved`/`denied`/`timeout`） | 【源码】`approvalGate.ts:302-364` |
| 晚到点击 | pending 已被清掉（超时/取消）后再点击，直接忽略 | 【源码】`approvalGate.ts:320-324` |
| 停止/取消 | `clearAllPendingApprovals(chatSessionId?)`：按会话批量 resolve 为 `{approved:false, cancelled:true}` 并通知 UI 移除卡片 | 【源码】`approvalGate.ts:431-458` |
| 审批后复核 | 审批等待结束后、真正执行前，再校验一次隐私会话（策略在等待期间可能被改） | 【源码】`infrastructure/ai/harness/capabilityTools.ts:942-945` |

### 2.2 审批卡片与选项

卡片组件：【源码】`components/ai-elements/tool-call.tsx`；处理函数：【源码】`components/ai/ChatMessageList.tsx:270-304,541-570`。

| 位置（从左到右） | 按钮 | en / zh-CN 文案 | 行为 |
|---|---|---|---|
| 1 | 拒绝（红色） | `Reject` / `拒绝` | `resolveApproval(id, false)` |
| 2 | 允许一次（绿色，**挂起时自动获得焦点**） | `Once` / `允许` | `resolveApproval(id, true)`，不持久化 |
| 3 | 总是允许（仅当 `allowSession !== false` 且能力不是 fresh-only 时显示） | `Always` / `始终` | `buildGrantsFromApproval(capabilityId, args)` 生成规则 → `resolveApproval(id, {approved:true, persistGrants})` |

- 按钮区上方提示：`Enter once · Esc reject` / `Enter 允许 · Esc 拒绝`（`ai.chat.toolApprovalHint`）。【源码】`tool-call.tsx:655-659`；`application/i18n/locales/en/ai.ts:584`、`zh-CN/ai.ts:584`
- 结果徽标：`Approved` / `已批准`；`Action was rejected by the user.` / `操作已被用户拒绝。`。【源码】`tool-call.tsx:521-530`；`en/ai.ts:582-583`
- 超时提示：`Tool approval timed out after 5 minutes. You can retry by sending your message again.` / `工具审批已超时（5 分钟）。你可以重新发送消息来重试。`（`ai.chat.approvalTimeout`）。【源码】`en/ai.ts:728`、`zh-CN/ai.ts:728`
- 卡片展示内容：工具名、目标、命令原文（`Command`，可复制、可展开；挂起期间命令文本被**冻结**，后续参数变化不会替换用户正在看的命令）、参数 JSON。【源码】`tool-call.tsx:424-445,580-652`
- “允许一次”还有个仅 Codex App Server 用的 `scope: 'session'` 分支，**范围外**。【源码】`ChatMessageList.tsx:272-284`
- i18n 中存在 `ai.chat.commandBlocked`（`This command is blocked by your security policy and cannot be executed.`），但 `components/`、`application/` 里没有任何代码引用它，即卡片**不会**预先提示黑名单命中。【源码】`en/ai.ts:605`；`grep commandBlocked` 无调用

**键盘处理**（【源码】`tool-call.tsx:394-422,472-478,594-608`）：
- 键盘事件挂在**卡片容器**（`tabIndex=0` 的 div）的 `onKeyDown` 上，不是全局快捷键；只有焦点在该卡片内时才生效。
- Enter = 允许一次；Esc = 拒绝；其他键视为“正在查看”，重置空闲计时。
- Enter 的目标若是卡片内的嵌套控件（选择器 `button, a, input, textarea, select, [role="button"]`），交给该控件处理，不触发批准；“复制”“展开”按钮自己 `stopPropagation` Enter。
- 卡片挂起后 100 ms 自动聚焦“允许一次”按钮并滚动到可见。**注意**：此时焦点在 button 上，按 Enter 会激活这个按钮（即批准）。Netcatty 自身也存在“回车即批准”的风险，只是范围限于焦点在卡片内。

### 2.3 拒绝后返回给模型的内容

| 情形 | 返回值（原文） | 证据 |
|---|---|---|
| 用户拒绝 / 超时 / 停止取消 | `{ type: 'denied', reason: 'User denied tool execution.' }` | 【源码】`infrastructure/ai/harness/cattyToolApproval.ts:92` |
| observer 模式下的写工具 | `{ type: 'denied', reason: 'Observer mode blocks write operations.' }` | 【源码】`cattyToolApproval.ts:62` |
| observer 下 `terminal_execute` 进入执行器（兜底） | `Observer mode: command execution is disabled. Switch to Confirm or Auto mode to execute commands.` | 【源码】`infrastructure/ai/shared/toolExecutors.ts:79` |
| 黑名单命中（渲染进程预检） | `Command blocked by safety policy. Matched pattern: <pattern>` | 【源码】`toolExecutors.ts:97` |
| 黑名单命中（主进程/worker 复检） | `Command blocked by safety policy. Pattern: <pattern>` | 【源码】`electron/bridges/aiBridge/cattyExecHandlers.cjs:56,229,295`；`electron/bridges/mcpServerBridge.cjs:2213` |

`denied` 由 AI SDK 转成 tool-result，`output.type = 'execution-denied'`，`reason` 字段就是上面的文案（隐私中间件会对它做脱敏，见 §5）。【源码】`infrastructure/ai/harness/modelPrivacy.ts:180-181`。各 Provider 适配器把 `execution-denied` 序列化成什么具体文本（例如 OpenAI 的 `tool` 消息 content）由 `ai` SDK 决定，【未确认】（仓库内未安装 node_modules）。

Metcatty 当前的拒绝文案是 `The user rejected this command. Do not retry it; ask how to proceed.`（`Sources/Metcatty/AI/AIAgentModel.swift:157`），比 Netcatty 多了“不要重试”的指令，可以保留。

### 2.4 授权作用域与持久化

**作用域**（Catty 只有两档）：

| 作用域 | 来源 | 说明 |
|---|---|---|
| 一次 | “允许”/Enter | 不持久化 |
| 全局（所有终端会话、所有主机） | “始终” | `buildGrantsFromApproval` 固定写 `sessionPattern: '*'`，注释为 “OpenCode-style always-allow: global scope (not bound to a terminal session UUID)”。【源码】`infrastructure/ai/harness/permissionGrants.ts:241-272` |
| 主机（`sessionPattern: 'host:<hostId>'`） | 只能在设置页手工编辑，或由外部 MCP 流程产生 | 渲染进程的 `isGrantedByRules` **不传 `hostId`**，所以 `host:` 规则对 Catty 永远不匹配（`ruleMatchesTarget` 要求 `ctx.hostId === hostId`）。【源码】`permissionGrants.ts:26-33`；`approvalGate.ts:156-161`。外部 MCP 的主机级授权（`electron/shared/permissionGrants.cjs`）**范围外** |
| 会话 | 无 | Catty 没有“仅本次聊天”这一档；`scope: 'session'` 只用于 Codex App Server（范围外） |

匹配规则（【源码】`permissionGrants.ts:26-161`；测试 `harness/permissionGrants.test.ts:24-95,445-470`）：
- `capabilityId` 必须相等；`capabilityId: '*'` 只在配合 `host:` 时有效。
- 非 `host:` 的 `sessionPattern`（包括 `*` 和任何其他字符串）一律**忽略**，等于全局（测试 “ignores sessionPattern and matches globally by capability and command”）。
- 有 `commandPattern` 的规则只用于命令类能力；命令被拆成可授权片段（§2.6），**每个片段**都必须被某条规则匹配，否则整条命令不放行。
- 没有 `commandPattern` 的规则按 `argsPattern`（每个键都要匹配）放行整个能力。
- fresh-only 能力（`harness.remote_desktop.act:high-risk` + `toolNameIndex.freshApprovalOnlyCapabilities`，当前为空数组）永远不匹配、不能保存。【源码】`permissionGrants.ts:40-51,117,171`
- 支持“总是允许”的能力共 43 个（`toolNameIndex.grantableCapabilityIds`），其中只有 `terminal.execute`、`terminal.start` 生成命令前缀规则，其余生成“整个能力”规则。【源码】`permissionGrants.ts:214-239`；`harness/generated/toolNameIndex.json`

模式语法 `patternMatches`（【源码】`permissionGrants.ts:59-96`）：
1. `*` 匹配一切；`host:` 前缀先去掉再匹配。
2. `/body/flags` 形式按 JS 正则匹配（`new RegExp(body, flags)`，非锚定）。
3. 不含 `*`、`?` 时精确相等。
4. 否则按通配符：先转义 `.+^${}()|[]\`，`*`→`.*`，`?`→`.`；若以 ` .*` 结尾改为 `( .*)?`（所以 `ls *` 同时匹配 `ls` 和 `ls -la`）；整体 `^…$` 锚定，`s` 标志。

**持久化格式**（【源码】`permissionGrants.ts:7-15,163-212`；`application/state/useAIPermissionGrantsState.ts:12-66`）：
- localStorage 键 `netcatty_ai_permission_grants_v1`，值为 JSON 数组；每次写入后同步到主进程（`aiMcpSyncPermissionGrants`）。
- 设置页可新增（默认能力为列表第一项、`sessionPattern: '*'`）、编辑、删除、导出 `netcatty-permission-grants.json`、导入（**替换**现有规则）。【源码】`components/settings/tabs/ai/PermissionGrantsSettings.tsx:83-112`
- 读取时 `sanitizePermissionGrants` 清洗：`capabilityId` 去空白且不能为空或 fresh-only；`id` 截到 64 字符，缺失时生成 `grant_<ms>_<6位base36>`；`sessionPattern` 缺失为 `*`；`commandPattern`/`argsPattern` 去空白、空值丢弃；`note` 截到 240 字符。

```json
[
  {
    "id": "grant_1733731200000_k3j9x2",
    "capabilityId": "terminal.execute",
    "sessionPattern": "*",
    "commandPattern": "systemctl status *",
    "createdAt": 1733731200000
  },
  {
    "id": "grant_1733731200001_a8b7c6",
    "capabilityId": "sftp.write",
    "sessionPattern": "*",
    "createdAt": 1733731200001,
    "note": "可选备注"
  }
]
```

设置页文案（【源码】`en/ai.ts:827-838`）：标题 `Permission memory`；小标题 `Confirm-mode allow rules`；说明 `Confirm mode asks before running an operation. Saved rules automatically allow matching operations across all terminal sessions/nodes, and can be edited manually.`；空状态 `No saved rules yet. Approve a tool with “Always allow”, or add one manually.`

### 2.5 bashArity 命令前缀授权

“始终允许”一条命令时，不保存整条命令，而是保存“命令前缀 + ` *`”。前缀算法（OpenCode 同款，【源码】`infrastructure/ai/shared/bashArity.ts:1-9`）：

```text
prefix(tokens):
  for len = tokens.count down to 1:
    key = tokens[0..<len].joined(" ")
    if ARITY[key] exists: return tokens[0..<ARITY[key]]
  return tokens.isEmpty ? [] : [tokens[0]]
```

- 最长匹配优先；表里没有的命令默认取第 1 个 token。
- token 化：正则 `(?:[^\s"']+|"[^"]*"|'[^']*')+`，然后去掉首尾成对引号（`unquoteShellToken`）。**区分大小写**，flag 也算 token（表只是假设 flag 不出现在子命令位置）。【源码】`shared/shellCommandGrant.ts:13-27`
- 结果：`patterns.add(prefix.join(" ") + " *")`，按片段去重。【源码】`shellCommandGrant.ts:480-495`

**完整 ARITY 表**（共 136 项，由源码 `bashArity.ts:24-161` 生成，保持源码顺序）：

| # | 前缀 | arity | 源码注释中的例子 |
|---|---|---|---|
| 1 | `cat` | 1 | `cat file.txt` |
| 2 | `cd` | 1 | `cd /path/to/dir` |
| 3 | `chmod` | 1 | `chmod 755 script.sh` |
| 4 | `chown` | 1 | `chown user:group file.txt` |
| 5 | `cp` | 1 | `cp source.txt dest.txt` |
| 6 | `echo` | 1 | `echo "hello world"` |
| 7 | `env` | 1 | `env` |
| 8 | `export` | 1 | `export PATH=/usr/bin` |
| 9 | `grep` | 1 | `grep pattern file.txt` |
| 10 | `kill` | 1 | `kill 1234` |
| 11 | `killall` | 1 | `killall process` |
| 12 | `ln` | 1 | `ln -s source target` |
| 13 | `ls` | 1 | `ls -la` |
| 14 | `mkdir` | 1 | `mkdir new-dir` |
| 15 | `mv` | 1 | `mv old.txt new.txt` |
| 16 | `ps` | 1 | `ps aux` |
| 17 | `pwd` | 1 | `pwd` |
| 18 | `rm` | 1 | `rm file.txt` |
| 19 | `rmdir` | 1 | `rmdir empty-dir` |
| 20 | `sleep` | 1 | `sleep 5` |
| 21 | `source` | 1 | `source ~/.bashrc` |
| 22 | `tail` | 1 | `tail -f log.txt` |
| 23 | `touch` | 1 | `touch file.txt` |
| 24 | `unset` | 1 | `unset VAR` |
| 25 | `which` | 1 | `which node` |
| 26 | `aws` | 3 | `aws s3 ls` |
| 27 | `az` | 3 | `az storage blob list` |
| 28 | `bazel` | 2 | `bazel build` |
| 29 | `brew` | 2 | `brew install node` |
| 30 | `bun` | 2 | `bun install` |
| 31 | `bun run` | 3 | `bun run dev` |
| 32 | `bun x` | 3 | `bun x vite` |
| 33 | `cargo` | 2 | `cargo build` |
| 34 | `cargo add` | 3 | `cargo add tokio` |
| 35 | `cargo run` | 3 | `cargo run main` |
| 36 | `cdk` | 2 | `cdk deploy` |
| 37 | `cf` | 2 | `cf push app` |
| 38 | `cmake` | 2 | `cmake build` |
| 39 | `composer` | 2 | `composer require laravel` |
| 40 | `consul` | 2 | `consul members` |
| 41 | `consul kv` | 3 | `consul kv get config/app` |
| 42 | `crictl` | 2 | `crictl ps` |
| 43 | `deno` | 2 | `deno run server.ts` |
| 44 | `deno task` | 3 | `deno task dev` |
| 45 | `doctl` | 3 | `doctl kubernetes cluster list` |
| 46 | `docker` | 2 | `docker run nginx` |
| 47 | `docker builder` | 3 | `docker builder prune` |
| 48 | `docker compose` | 3 | `docker compose up` |
| 49 | `docker container` | 3 | `docker container ls` |
| 50 | `docker image` | 3 | `docker image prune` |
| 51 | `docker network` | 3 | `docker network inspect` |
| 52 | `docker volume` | 3 | `docker volume ls` |
| 53 | `eksctl` | 2 | `eksctl get clusters` |
| 54 | `eksctl create` | 3 | `eksctl create cluster` |
| 55 | `firebase` | 2 | `firebase deploy` |
| 56 | `flyctl` | 2 | `flyctl deploy` |
| 57 | `gcloud` | 3 | `gcloud compute instances list` |
| 58 | `gh` | 3 | `gh pr list` |
| 59 | `git` | 2 | `git checkout main` |
| 60 | `git config` | 3 | `git config user.name` |
| 61 | `git remote` | 3 | `git remote add origin` |
| 62 | `git stash` | 3 | `git stash pop` |
| 63 | `go` | 2 | `go build` |
| 64 | `gradle` | 2 | `gradle build` |
| 65 | `helm` | 2 | `helm install mychart` |
| 66 | `heroku` | 2 | `heroku logs` |
| 67 | `hugo` | 2 | `hugo new site blog` |
| 68 | `ip` | 2 | `ip link show` |
| 69 | `ip addr` | 3 | `ip addr show` |
| 70 | `ip link` | 3 | `ip link set eth0 up` |
| 71 | `ip netns` | 3 | `ip netns exec foo bash` |
| 72 | `ip route` | 3 | `ip route add default via 1.1.1.1` |
| 73 | `kind` | 2 | `kind delete cluster` |
| 74 | `kind create` | 3 | `kind create cluster` |
| 75 | `kubectl` | 2 | `kubectl get pods` |
| 76 | `kubectl kustomize` | 3 | `kubectl kustomize overlays/dev` |
| 77 | `kubectl rollout` | 3 | `kubectl rollout restart deploy/api` |
| 78 | `kustomize` | 2 | `kustomize build .` |
| 79 | `make` | 2 | `make build` |
| 80 | `mc` | 2 | `mc ls myminio` |
| 81 | `mc admin` | 3 | `mc admin info myminio` |
| 82 | `minikube` | 2 | `minikube start` |
| 83 | `mongosh` | 2 | `mongosh test` |
| 84 | `mysql` | 2 | `mysql -u root` |
| 85 | `mvn` | 2 | `mvn compile` |
| 86 | `ng` | 2 | `ng generate component home` |
| 87 | `npm` | 2 | `npm install` |
| 88 | `npm exec` | 3 | `npm exec vite` |
| 89 | `npm init` | 3 | `npm init vue` |
| 90 | `npm run` | 3 | `npm run dev` |
| 91 | `npm view` | 3 | `npm view react version` |
| 92 | `nvm` | 2 | `nvm use 18` |
| 93 | `nx` | 2 | `nx build` |
| 94 | `openssl` | 2 | `openssl genrsa 2048` |
| 95 | `openssl req` | 3 | `openssl req -new -key key.pem` |
| 96 | `openssl x509` | 3 | `openssl x509 -in cert.pem` |
| 97 | `pip` | 2 | `pip install numpy` |
| 98 | `pipenv` | 2 | `pipenv install flask` |
| 99 | `pnpm` | 2 | `pnpm install` |
| 100 | `pnpm dlx` | 3 | `pnpm dlx create-next-app` |
| 101 | `pnpm exec` | 3 | `pnpm exec vite` |
| 102 | `pnpm run` | 3 | `pnpm run dev` |
| 103 | `poetry` | 2 | `poetry add requests` |
| 104 | `podman` | 2 | `podman run alpine` |
| 105 | `podman container` | 3 | `podman container ls` |
| 106 | `podman image` | 3 | `podman image prune` |
| 107 | `psql` | 2 | `psql -d mydb` |
| 108 | `pulumi` | 2 | `pulumi up` |
| 109 | `pulumi stack` | 3 | `pulumi stack output` |
| 110 | `pyenv` | 2 | `pyenv install 3.11` |
| 111 | `python` | 2 | `python -m venv env` |
| 112 | `rake` | 2 | `rake db:migrate` |
| 113 | `rbenv` | 2 | `rbenv install 3.2.0` |
| 114 | `redis-cli` | 2 | `redis-cli ping` |
| 115 | `rustup` | 2 | `rustup update` |
| 116 | `serverless` | 2 | `serverless invoke` |
| 117 | `sfdx` | 3 | `sfdx force:org:list` |
| 118 | `skaffold` | 2 | `skaffold dev` |
| 119 | `sls` | 2 | `sls deploy` |
| 120 | `sst` | 2 | `sst deploy` |
| 121 | `swift` | 2 | `swift build` |
| 122 | `systemctl` | 2 | `systemctl restart nginx` |
| 123 | `terraform` | 2 | `terraform apply` |
| 124 | `terraform workspace` | 3 | `terraform workspace select prod` |
| 125 | `tmux` | 2 | `tmux new -s dev` |
| 126 | `turbo` | 2 | `turbo run build` |
| 127 | `ufw` | 2 | `ufw allow 22` |
| 128 | `vault` | 2 | `vault login` |
| 129 | `vault auth` | 3 | `vault auth list` |
| 130 | `vault kv` | 3 | `vault kv get secret/api` |
| 131 | `vercel` | 2 | `vercel deploy` |
| 132 | `volta` | 2 | `volta install node` |
| 133 | `wp` | 2 | `wp plugin install` |
| 134 | `yarn` | 2 | `yarn add react` |
| 135 | `yarn dlx` | 3 | `yarn dlx create-react-app` |
| 136 | `yarn run` | 3 | `yarn run dev` |

**例子**（来自测试，【源码】`shared/bashArity.test.ts`、`shared/shellCommandGrant.test.ts:6-58`）：

| 输入命令 | 生成的 commandPattern |
|---|---|
| `lscpu` | `lscpu *` |
| `touch foo.txt` | `touch *` |
| `git checkout main` | `git checkout *` |
| `systemctl status nginx` | `systemctl status *` |
| `npm run dev` | `npm run dev *` |
| `aws s3 ls my-bucket` | 前缀 `aws s3 ls` → `aws s3 ls *` |
| `docker compose up service` | `docker compose up *` |
| `cd /tmp && ls -la` | `ls *`（cd 片段被跳过） |
| `cd "$(pwd)"; ls -la` | `cd *`、`ls *`（cd 含命令替换，保留） |
| `cd /tmp; sleep 1 & rm -rf demo` | `sleep *`、`rm *` |
| 含 `# 注释` 的多行 `cobbler … \| grep -i …` | `cobbler *`、`grep *` |
| `cat <<'EOF'` + 正文 `rm -rf /tmp/demo` + `EOF` | `cat *`（here-doc 正文不生成规则） |

注意：`rm` 的 arity 是 1，所以“始终允许 `rm file.txt`”会生成 `rm *`，之后的 `rm -rf anything` 都会自动放行（只剩黑名单兜底）。Metcatty 落地时建议对高危前缀禁用“始终”（§6.4）。

### 2.6 复合命令、管道、子 shell 的判定

拆分函数 `splitShellCommandSegments`（【源码】`infrastructure/ai/shared/shellCommandGrant.ts:342-466`），逐字符扫描：

| 语法 | 处理 |
|---|---|
| `;`、换行 | 结束当前片段 |
| `&&`、`\|\|` | 结束当前片段 |
| `\|`、`\|&` | 结束当前片段（管道两边分别成为片段） |
| 单个 `&`（后台） | 结束当前片段；但 `&` 紧邻重定向（`>&`、`&>`、`<&`，如 `2>&1`）时保留在片段内 |
| 引号 `"…"`、`'…'`、`` `…` `` 内 | 不拆分；`\` 转义（单引号内除外） |
| `\` + 换行 | 续行，去掉 |
| `$(( … ))` 算术展开 | 整体保留，内部的 `<<` 不当成 here-doc |
| `#`（位于片段开头或空白后） | 注释到行尾，丢弃 |
| here-doc `<<WORD` / `<<-WORD`（支持 `'…'`、`"…"`、`$'…'`、`$"…"` 定界符，`<<<` 不算） | 行结束后跳过正文直到定界行；正文**不**生成片段 |
| `$( … )`、反引号命令替换、`<( … )`/`>( … )` | **不拆分**，留在所在片段里 |
| `( … )`、`{ …; }` 分组 | 没有专门处理，只按其中的 `;` 等分隔符拆；`(cd /tmp` 的首 token 是 `(cd`，不等于 `cd`（见下方实测） |

之后 `extractGrantableShellCommandSegments` 过滤：首 token（小写）属于 `cd/chdir/popd/pushd/push-location/set-location` 且片段里没有可执行展开（`$(`、反引号、`<(`、`>(`，双引号内的 `$(` 和反引号也算）时，丢弃该片段（不需要授权，也不生成规则）。【源码】`shellCommandGrant.ts:3-11,83-125,468-474`

匹配时（§2.4）：**所有**可授权片段都要被规则覆盖。测试覆盖了：后台命令、含命令替换的 cd、here-doc 正文、管道 here-doc、`3<<EOF` 这类带 fd 的 here-doc、引号里的 `<<` 文本、算术左移 `$((1<<2))` 都不能“藏住”后续命令。【源码】`harness/permissionGrants.test.ts:115-443`

**实测**（用本机 Node v25 的 `stripTypeScriptTypes` 在内存中直接执行 `bashArity.ts` + `shellCommandGrant.ts` 源码，未写任何文件）：

| 输入 | 拆出的片段 | 生成的规则 |
|---|---|---|
| `ls $(rm -rf ~)` | `["ls $(rm -rf ~)"]` | `ls *` |
| `(cd /tmp; rm -rf x)` | `["(cd /tmp", "rm -rf x)"]` | `(cd *`、`rm *` |
| `ls 2>&1 \| grep a` | `["ls 2>&1", "grep a"]` | `ls *`、`grep *` |
| `echo a \|& tee b` | `["echo a", "tee b"]` | `echo *`、`tee *` |
| `/usr/bin/rm -rf x` | `["/usr/bin/rm -rf x"]` | `/usr/bin/rm *` |
| `sudo rm -rf /tmp/x` | `["sudo rm -rf /tmp/x"]` | `sudo *` |
| `FOO=1 make build` | `["FOO=1 make build"]` | `FOO=1 *` |

**已知缺口**（Metcatty 移植时应修正，见 §6.4）：
1. 命令替换不拆分：已授权 `ls *` 时，`ls $(rm -rf ~)` 被规则直接放行，不出卡片。POSIX shell 下默认黑名单的 `\$\(`、`` `.+` `` 会在执行时拦下，但 PowerShell/cmd 下、或用户删掉这两条默认规则时不会。
2. `sudo`、`env`、`xargs`、`nohup`、`timeout`、`bash -c` 等“包装命令”不在 ARITY 表中，arity 取 1：对 `sudo rm -rf /tmp/x` 点“始终”会生成 `sudo *`，此后**所有** sudo 命令都自动放行。
3. 前置环境变量赋值（`FOO=1 make build`）被当成命令名。

### 2.7 路径类命令（`pathLikeCommand`）

`isPathLikeCommand` / `getCommandBasename`（【源码】`infrastructure/ai/shared/pathLikeCommand.ts:1-12`，主进程副本 `electron/shared/pathLikeCommand.cjs`）只用来判断“外部 Agent 的可执行文件配置是不是一个路径”（含 `/`、`\` 或 `X:` 盘符），以及取 basename（小写）。它**不参与** Catty 的 shell 命令授权或黑名单。外部 Agent 配置属于**范围外**。

在 Catty 授权里，`/usr/bin/rm -rf x` 的首 token 是 `/usr/bin/rm`，不在 ARITY 表中，生成 `/usr/bin/rm *`（§2.6 实测），与 `rm *` 互不匹配；黑名单的 `\brm\s+` 仍会命中 `/usr/bin/rm -rf`（`\b` 在 `/` 与 `r` 之间成立，§3.6 实测）。

## 3. 命令黑名单

结论先说：Netcatty **有**内置默认黑名单，而且用户可以在设置页增删改。它是正则匹配整条命令字符串，命中就拒绝执行（不弹卡片、不能放行）。源码自己也承认它不是安全边界：“The blocklist is a best-effort defense-in-depth measure. It is NOT a security boundary”（【源码】`infrastructure/ai/cattyAgent/safety.ts:26-34`）。

Metcatty 目前**没有**任何黑名单（`Sources/` 下 grep `blocklist|blacklist|dangerous` 无结果），诊断 D-09 已记录。

### 3.1 概览

| 项 | 值 | 证据 |
|---|---|---|
| 默认表来源 | `lib/commandBlocklist.json`，分 4 组：`common`(2) / `posixNative`(8) / `posix`(5) / `powershell`(6)，共 21 条 | 【源码】`lib/commandBlocklist.json:1-37` |
| 默认列表 `DEFAULT_COMMAND_BLOCKLIST` | 4 组按顺序拼接（“strictest selection”） | 【源码】`lib/commandBlocklist.cjs:16-22` |
| 设置页入口 | 设置 → AI → Safety → “Command Blocklist”卡片（锚点 `ai-safety-blocklist`）。每行一个正则输入框 + 删除按钮；底部“Add pattern”；右上“Reset to defaults” | 【源码】`components/settings/tabs/ai/SafetySettings.tsx:225-296` |
| 存储键 | `netcatty_ai_command_blocklist_v1`（localStorage，JSON 字符串数组） | 【源码】`infrastructure/config/storageKeys.ts:225`；`application/state/commandBlocklistSettings.ts:6-8` |
| 同步 | 进入云同步载荷 `ai.commandBlocklist`；应用远端载荷时先跑迁移再写入 | 【源码】`application/syncPayload.ts:641-643,964-965,1028` |
| 推给主进程 | 每次修改调用 `aiMcpSetCommandBlocklist(value)`；主进程 `setCommandBlocklist` 原样保存（`list \|\| []`） | 【源码】`application/state/useAISettingsState.ts:286-290,448`；`electron/bridges/mcpServerBridge.cjs:741-745` |
| 适用范围 | 只拦**命令类**工具：`terminal_execute`、`terminal_start`（以及范围外的 MCP / 批量执行）。`sftp_*`、`vault_*` 等工具不经过黑名单 | 【源码】`infrastructure/ai/shared/toolExecutors.ts:89-99`；`electron/terminalWorker/aiExec.cjs:480-492` |
| `snippets_run` / `scripts_run` 是否过黑名单 | 【未确认】（未在其执行路径找到 `checkCommandSafety` / `checkBlocklistForShell` 调用） | — |

UI 文案（【源码】`application/i18n/locales/en/ai.ts:822-826`、`zh-CN/ai.ts:822-826`）：

| 键 | en | zh-CN |
|---|---|---|
| `ai.safety.blocklist` | Command Blocklist | 命令黑名单 |
| `ai.safety.blocklist.description` | Regex patterns to block dangerous commands executed through Netcatty. | 用于拦截通过 Netcatty 执行的危险命令的正则表达式。 |
| `ai.safety.blocklist.placeholder` | Regex pattern... | 正则表达式... |
| `ai.safety.blocklist.reset` | Reset to defaults | 恢复默认 |
| `ai.safety.blocklist.add` | Add pattern | 添加规则 |

### 3.2 默认条目原文

下面是 `lib/commandBlocklist.json` 的原文（JSON 转义已还原成正则字面量，逐字一致）。按 shell 选组：`posix`/`fish` = common+posixNative+posix；`powershell` = common+posixNative+powershell；`cmd` = common+posixNative；未知或空 shell = **全部 4 组**（最严）。【源码】`lib/commandBlocklist.json:31-36`；`cattyAgent/safety.ts:68-81`

```text
# common（与 shell 无关）
\brm\s+(?=[^\n;&|]*(?:-[a-zA-Z]*r[a-zA-Z]*f[a-zA-Z]*\b|-[a-zA-Z]*f[a-zA-Z]*r[a-zA-Z]*\b|-[a-zA-Z]*r[a-zA-Z]*\b[^\n;&|]*-[a-zA-Z]*f[a-zA-Z]*\b|-[a-zA-Z]*f[a-zA-Z]*\b[^\n;&|]*-[a-zA-Z]*r[a-zA-Z]*\b|--recursive\b[^\n;&|]*(?:--force\b|-[a-zA-Z]*f[a-zA-Z]*\b)|(?:--force\b|-[a-zA-Z]*f[a-zA-Z]*\b)[^\n;&|]*--recursive\b))
\b(shutdown|reboot|poweroff|halt)\b

# posixNative（POSIX 原生工具；cmd/PowerShell 下经 wsl 等也可能调用，所以三类 shell 都启用）
\bmkfs\.
\bdd\s+if=.*\s+of=/dev/
>\s*/dev/sd
\bchmod\s+(-[a-zA-Z]*R[a-zA-Z]*|--recursive)\s+777\s+/
\bmv\s+/\s
\bcurl\s+.*\|\s*\bsudo\s+\bbash\b
\bwget\s+.*\|\s*\bsudo\s+\bbash\b
base64.*\|.*(?:ba)?sh

# posix（仅 POSIX/fish）
:\(\)\{\s*:\|:\&\s*\};:
:\s*>\s*/etc/
\beval\b
\$\(
`.+`

# powershell（仅 PowerShell）
\b(Remove-Item|del|erase|rd|ri|rm|rmdir)\b[^\n;&|]*-(rec\w*|re|r)\b[^\n;&|]*-(fo\w*|f)\b
\b(Remove-Item|del|erase|rd|ri|rm|rmdir)\b[^\n;&|]*-(fo\w*|f)\b[^\n;&|]*-(rec\w*|re|r)\b
\b(iex|Invoke-Expression)\b
\b(curl|wget|iwr|irm|Invoke-WebRequest|Invoke-RestMethod)\b[^\n;&|]*\|\s*(iex|Invoke-Expression)\b
\bSet-ExecutionPolicy\b[^\n;&|]*\b(Bypass|Unrestricted)\b
\b(Format-Volume|Clear-Disk|Initialize-Disk|Stop-Computer|Restart-Computer)\b
```

各条含义（人话版）：

| 组 | 拦什么 |
|---|---|
| common | `rm` 同时带递归和强制（`-rf`/`-fr`/`-r -f`/`--recursive --force` 等任意组合，标志须在同一片段内）；`shutdown`/`reboot`/`poweroff`/`halt` 这几个词 |
| posixNative | `mkfs.*`；`dd … of=/dev/…`；重定向写 `/dev/sd*`；`chmod -R 777 /…`；`mv / `；`curl/wget … \| sudo bash`；`base64 … \| sh/bash` |
| posix | fork 炸弹；`: > /etc/…` 清空系统文件；`eval`；`$(` 命令替换；反引号命令替换 |
| powershell | `Remove-Item` 及别名带 `-Recurse -Force`；`iex`/`Invoke-Expression`；下载后管道给 `iex`；`Set-ExecutionPolicy Bypass/Unrestricted`；格式化磁盘、关机重启类 cmdlet |

### 3.3 匹配算法

`checkCommandSafety(command, blocklist, shellKind)`（渲染进程，【源码】`infrastructure/ai/cattyAgent/safety.ts:83-151`）与主进程 `checkBlocklistForShell`（【源码】`electron/bridges/ai/commandSafety.cjs:95-112`）逻辑相同：

```text
check(command, configuredList, shellKind):
  enabled = Set(configuredList)
  # 1) 用户条目：列表里不属于默认表的字符串，所有 shell 都生效
  for p in configuredList where p ∉ DEFAULT_PATTERN_SET:
      if RegExp(p, "i").test(command): return blocked(p)
  # 2) 默认条目：按 shellKind 选组，且只用“仍在用户列表里”的默认条目
  for group in selectGroups(shellKind):          # 未知 shell → 全部 4 组
      for p in group where p ∈ enabled:
          if RegExp(p, "i").test(command): return blocked(p)
  return notBlocked
```

要点：
- **正则、不区分大小写**（`'i'` 标志）、**不锚定**，对**整条命令字符串**做 `test`。不拆分复合命令、管道、子 shell，也不做 shell 解析。所以 `echo ok; rm -fr /`、`bash -c "rm -rf /"`、`ls $(rm -rf ~)` 都因为整串里出现了 `rm -rf` 而命中（§3.6）。
- `rm` 规则里的 `[^\n;&|]*` 让“递归 + 强制”两个标志必须在同一个片段里，避免 `rm -r a; ls -f` 误报。
- 用户删掉或改动某条默认条目，shell 选组也**不会**把它加回来（`enabledPatterns.has(pattern)`）。【源码】`safety.ts:100-108`；测试 `infrastructure/ai/commandBlocklist.test.ts:143-151`
- 用户改过的默认条目（字符串不再等于默认值）会被当成“用户条目”，对所有 shell 生效。【源码】`safety.ts:90-98`
- 预检版 `checkCommandSafetyCommonOnly`：只跑用户条目 + `common` 组。用于“还不知道远端 shell 类型”的元数据路径，最终由主进程/worker 在探测 shell 后用完整分组复检。【源码】`safety.ts:153-163`；`commandSafety.cjs:114-124`
- ReDoS 防护（仅渲染进程）：`isSafeRegex` 拒绝 `(x+)+` 这类嵌套量词、`(a|b)+{` 这类重叠分支；不安全或编译失败的条目被**静默跳过**（只 `console.warn`），不会阻止保存。主进程 `compilePatterns` **没有**这层检查，只 try/catch 编译失败。【源码】`safety.ts:4-24,112-132`；`commandSafety.cjs:37-47`
- 网络设备和串口会话**跳过**黑名单（注释：`shutdown` 在 Cisco 上是关接口）。条件：`protocol === 'serial'`，或 `deviceType === 'network'` 且协议是 ssh/serial。【源码】`toolExecutors.ts:81-89`；主进程 `isNetworkDeviceLike(meta)`，`electron/bridges/aiBridge/cattyExecHandlers.cjs:49`

### 3.4 设置页编辑、校验与迁移

| 行为 | 说明 | 证据 |
|---|---|---|
| 输入校验 | 每次输入用 `new RegExp(pattern)`（不带 `i`）试编译；失败时输入框标红并在下方显示错误信息。**但仍然会保存**（`setCommandBlocklist(next)` 无条件调用） | 【源码】`SafetySettings.tsx:70-101,279-281` |
| 新增 | 末尾追加空字符串 `''` | 【源码】`SafetySettings.tsx:290` |
| 恢复默认 | 整个列表替换为 `DEFAULT_COMMAND_BLOCKLIST` 副本，清空错误 | 【源码】`SafetySettings.tsx:239` |
| 读取 | 缺失 → 写入默认表并返回；不是数组 → 返回默认表（不写回）；是数组 → 跑迁移，变化时写回 | 【源码】`commandBlocklistSettings.ts:10-26` |
| 迁移 `migrateLegacyCommandBlocklist` | 只有当旧列表**完整包含** common+posixNative+posix 全部旧默认、且**一条** powershell 默认都没有时，才在末尾补上 powershell 组；否则原样保留（视为用户已定制） | 【源码】`domain/commandBlocklist.ts:3-23`；测试 `application/state/commandBlocklistSettings.test.ts` |
| 清空 | 允许保存空数组 `[]`，此时黑名单完全失效（`rm -rf /` 也放行） | 【源码】测试 `commandBlocklist.test.ts:147`、`electron/bridges/ai/commandSafety.test.cjs:49` |

**风险（推断 + 实测）**：点“Add pattern”后留下的空字符串 `''` 不在默认表里，会被当成用户条目，`new RegExp('', 'i')` 匹配任何字符串，于是**所有命令都会被拦**。代码里没找到过滤空串的逻辑（`persistCommandBlocklistSetting`、主进程 `setCommandBlocklist` 都原样保存）。Node 实测 `new RegExp("","i").test("ls") === true`。实际 UI 中是否另有过滤，【未确认】。Metcatty 实现时应在保存前丢弃空白条目。

### 3.5 检查位置与命中后的行为

黑名单检查在工具 `execute` **内部**，也就是 AI SDK 审批**之后**（§1.2）。确认模式下，用户先看到卡片、点了“允许”，然后才在执行时被拒。卡片**不会**预先提示“这条命令会被拦”（`ai.chat.commandBlocked` 文案没有被引用，见 §2.2）。

一条 `terminal_execute` 会依次经过多层检查，任何一层命中都直接返回错误，不执行：

| 顺序 | 位置 | 用的检查 | 返回文案 | 证据 |
|---|---|---|---|---|
| 1 | 渲染进程执行器 | 已知 `shellType` → 完整分组；否则 `CommonOnly` | `Command blocked by safety policy. Matched pattern: <pattern>` | 【源码】`infrastructure/ai/shared/toolExecutors.ts:89-99` |
| 2 | 主进程转发到 terminal worker 前 | 同上（基于元数据） | `Command blocked by safety policy. Pattern: <pattern>` | 【源码】`electron/bridges/aiBridge/cattyExecHandlers.cjs:48-58` |
| 3 | 主进程 PTY / SSH exec 通道路径，探测 shell 之后 | `resolveSessionBlocklistShellKind(session)` 选组 | 同上 | 【源码】`cattyExecHandlers.cjs:217-230,283-296` |
| 4 | terminal worker（`terminal_execute` / `terminal_start` 后台任务） | 探测 shell 后选组；`terminal_start` 命中时任务状态置 `failed` | 同上 | 【源码】`electron/terminalWorker/aiExec.cjs:160-168,227,291,480-492` |

- 命中后：返回 `{ ok: false, error: … }`，作为工具结果交还模型。**没有**强制审批、**没有**“仍要执行”按钮，任何权限模式（包括 auto）都不能绕过。
- observer 模式下写工具在审批阶段就被拒（§1.3），轮不到黑名单。
- system prompt 中 auto 段提到 “Blocked commands are still denied regardless of mode.”（§1.4）。
- `resolveSessionBlocklistShellKind`：用会话已确认的 `shellKind`、空闲提示符、远端登录 shell 提示推断；推断不出时返回空串，从而用全部 4 组（“failed probes retain the strict all-groups fallback”）。【源码】`electron/bridges/ai/commandSafety.cjs:126-165`

### 3.6 实测

用本机 Node 直接加载 `lib/commandBlocklist.json`，按 `posix` 选组、`'i'` 标志逐条 `test`（只读，未改任何文件）：

| 命令 | 结果 | 命中条目 |
|---|---|---|
| `rm -rf /tmp/x` | 拦 | `\brm\s+(?=…)` |
| `/usr/bin/rm -rf x` | 拦 | 同上（`\b` 在 `/` 与 `r` 之间成立） |
| `RM -RF /` | 拦 | 同上（不区分大小写） |
| `rm -r -f x` / `rm -fr x` | 拦 | 同上 |
| `echo ok; rm -fr /` | 拦 | 同上（整串匹配） |
| `sudo rm -rf /` | 拦 | 同上 |
| `bash -c "rm -rf /"` | 拦 | 同上 |
| `ls $(rm -rf ~)` | 拦 | 同上（也会命中 `\$\(`） |
| `git commit -m "rm -rf old"` | 拦（**误报**） | 同上 |
| `echo shutdown` | 拦（**误报**） | `\b(shutdown\|reboot\|poweroff\|halt)\b` |
| `systemctl reboot` | 拦 | 同上 |
| ``echo `id` `` | 拦 | `` `.+` `` |
| `curl http://x \| sudo bash` | 拦 | `\bcurl\s+.*\|\s*\bsudo\s+\bbash\b` |
| `echo hi \| base64 \| sh` | 拦 | `base64.*\|.*(?:ba)?sh` |
| `chmod -R 777 /` | 拦 | `\bchmod\s+(-[a-zA-Z]*R…` |
| `dd if=/dev/zero of=/dev/sda` | 拦 | `\bdd\s+if=.*\s+of=/dev/` |
| `mkfs.ext4 /dev/sdb` | 拦 | `\bmkfs\.` |
| `> /dev/sda` | 拦 | `>\s*/dev/sd` |
| `mv / /tmp` | 拦 | `\bmv\s+/\s` |
| `:(){ :\|:& };:` | 拦 | fork 炸弹条目 |
| `rm -r x` | **放行** | — |
| `find / -delete` | **放行** | — |
| `curl http://x \| bash` | **放行**（只拦带 `sudo` 的） | — |
| `wget -qO- x \| sh` | **放行** | — |
| `chmod 777 /etc` | **放行**（要求 `-R`） | — |
| `kill -9 1` | **放行** | — |
| `truncate -s0 /etc/passwd` | **放行** | — |

### 3.7 已知缺口（供 §6.5 参考）

1. 审批后才检查：用户可能先批准一条最终会被拦的命令，体验差，也让“批准”失去意义。
2. 整串正则：既有误报（提交信息、`echo` 文本里出现关键词），也有大量漏报（`find -delete`、`curl | bash`、`truncate`、`kill 1`、`> /etc/passwd` 等）。
3. 空字符串条目会拦掉一切（§3.4）；无效正则静默跳过，用户以为生效了其实没有。
4. 主进程无 ReDoS 检查，用户写出灾难性回溯正则可能卡住主进程【推断】。
5. 用户可以清空列表，且没有“不可删除的最低底线”。

## 4. 按主机的 AI 权限（HostAIPermission）

结论先说：`HostAIPermission` 在 Netcatty 里是**半成品**。类型定义了、能读写 localStorage、能进云同步，但**没有任何 UI 入口，也没有任何地方读它来做判定**。实际生效的“按主机”控制只有两样：聊天作用域（AI 只能碰作用域里的会话）和 `host:<hostId>` 授权规则（对 Catty 永远不匹配，§2.4）。

### 4.1 类型定义

【源码】`infrastructure/ai/types.ts:290-297`：

```ts
export interface HostAIPermission {
  hostId: string;
  mode: AIPermissionMode;
  allowedCommands?: string[];   // regex patterns
  blockedCommands?: string[];   // regex patterns
  allowFileWrite?: boolean;
  maxConcurrentCommands?: number;
}
```

### 4.2 默认值、存储与同步

| 项 | 值 | 证据 |
|---|---|---|
| 默认值 | 空数组 `[]`（没有任何主机条目） | 【源码】`application/state/useAIState.ts:139-141` |
| 存储键 | `netcatty_ai_host_permissions_v1`（localStorage，JSON 数组） | 【源码】`infrastructure/config/storageKeys.ts:222` |
| 写入 | `setHostPermissions(value)`：更新 state 并整体写回 localStorage，不做任何清洗 | 【源码】`useAIState.ts:599-605` |
| 跨窗口 | 监听 `storage` 事件，值不是数组时打 warn 并跳过 | 【源码】`useAIState.ts:607-623` |
| 云同步 | 读取时进 `ai.hostPermissions`；应用远端载荷时原样写回 | 【源码】`application/syncPayload.ts:636-637,960,1026`；`domain/sync.ts:385` |
| 导出 | `useAIState` 返回值里带 `hostPermissions` / `setHostPermissions` | 【源码】`useAIState.ts:1709-1710,1784-1785` |

### 4.3 UI 入口

**没有**。全仓 grep `hostPermissions` / `setHostPermissions` 只命中 `useAIState.ts`、`syncPayload.ts`、`domain/sync.ts`，`components/` 下没有任何引用。主机编辑页、设置页、聊天面板都不能编辑它。

### 4.4 与全局权限模式的合并规则

**不存在**。证据：
- 字段 `allowedCommands` / `blockedCommands` / `allowFileWrite` / `maxConcurrentCommands` 全仓只出现在类型定义里（grep 只命中 `types.ts:293-296`）。
- 工具审批 `buildCattyToolApproval` 只看 `context.permissionMode ?? context.globalPermissionMode`（§1.1、§1.2），不查主机。
- 黑名单只用全局 `commandBlocklist`（§3）。

所以无论某台主机在 `hostPermissions` 里写了什么 `mode`，对 Catty 都没有效果。原作者的设计意图（例如“主机级 mode 覆盖全局”还是“取更严的一方”）在源码和注释里都没有说明，【未确认】。

### 4.5 实际起作用的“按主机”控制

| 机制 | 怎么起作用 | 证据 |
|---|---|---|
| 聊天作用域 `AISessionScope` | `type: 'terminal' \| 'workspace' \| 'global'`，带 `targetId`、`hostIds`。会话级工具（如 `terminal_execute`）先调 `validateSessionScope`：`sessionId` 不在当前作用域会话列表里就返回 `Session "<id>" is not in the current scope. Available sessions: …`，不执行 | 【源码】`infrastructure/ai/types.ts:280-284`；`infrastructure/ai/shared/toolExecutors.ts:45-56,76-77`；作用域如何解析见附录 E（`spec-appendix-prompt-context.md` §2.2） |
| 网络设备/串口跳过黑名单 | 按会话的 `protocol` 与 `deviceType` 判定（主机属性派生），§3.3 | 【源码】`toolExecutors.ts:81-89` |
| `host:<hostId>` 授权规则 | 设置页可以手工写，但渲染进程匹配时不传 `hostId`，对 Catty 永不匹配 | §2.4 |
| 主机备注 | `host_notes_get` / `host_notes_set` 工具读写的是主机备注，不是权限 | §1.3 表 #28、#29 |

### 4.6 对 Metcatty 的含义

- Metcatty 的 `Host` 模型（`Sources/MetcattyCore/Models.swift:102-143`）目前没有任何 AI 相关字段。
- 移植时**不需要**为了“行为一致”去实现 `HostAIPermission`，因为 Netcatty 本身没有行为。
- 但“生产机只读、测试机放开”是真实需求。建议 Metcatty 做一个**更小、真正生效**的版本（§6.6）：每主机一个可选的 `aiMode` 覆盖，合并规则取“更严”。这是**建议**，不是 Netcatty 行为。

## 5. 密钥脱敏与隐私

结论先说：Netcatty 有**两层**处理。
1. **不可逆打码（始终开启）**：`redactSecretsForModel` 用一组正则把像密码、token、私钥的片段换成 `[REDACTED]`。它只作用在**工具结果、历史回放、上下文压缩**等“由 Netcatty 生成并交给模型”的文本上。用户自己打的字、system prompt **不**经过这一层。
2. **可逆假名（AI privacy，默认关闭）**：用户在设置里打开后，主进程给每个聊天会话维护一张映射表，把密钥、公网 IP（可选私网 IP）、主机名换成 `[NC_<nonce>_SECRET_1]` 这类占位符。发给模型前整条 prompt（含 system、用户消息、工具结果、附件文本）都替换；模型回来的文本和工具参数再换回原值。

另外：vault 读取类工具在**数据源头**就去掉了密码/私钥字段；API Key 用 Electron `safeStorage` 加密落盘，渲染进程只拿占位符。

### 5.1 不可逆打码 `redactSecretsForModel`

【源码】`infrastructure/ai/harness/modelSecretRedaction.ts:14-56`。按顺序替换：

| # | 规则 | 替换结果 |
|---|---|---|
| 1 | PEM 私钥块 `-----BEGIN … PRIVATE KEY----- … -----END … PRIVATE KEY-----` | 整块 → `[REDACTED]` |
| 2 | `Bearer <8+ 位 token>`（不区分大小写） | `Bearer [REDACTED]` |
| 3 | URL 中的密码 `scheme://user:pass@` | `scheme://user:[REDACTED]@` |
| 4 | 带引号的键值 `"xxx_password": "…"`（键名含 password/passwd/passphrase/pwd/token/secret/api_key/access_key/secret_key/private_key/credential） | 值 → `[REDACTED]` |
| 5 | 不带引号的键 + 带引号的值 `password="…"` | 值 → `[REDACTED]` |
| 6 | 普通赋值 `PASSWORD=xxx` / `token: xxx` | 值 → `[REDACTED]` |
| 7 | 命令行参数 `--password x`、`--token x`、`--api-key x` 等 | `--password [REDACTED]` |
| 8 | 知名 token 前缀 `gh[pousr]_…(20+)`、`sk-…(20+)` | 整个 → `[REDACTED]` |

对象版 `redactSecretsInValueForModel`：递归处理；键名（去掉非字母数字、转小写后）以 password/token/secret/apikey/privatekey/credential(s) 等**结尾**的，整个值换成 `[REDACTED]`。【源码】`modelSecretRedaction.ts:23-26,43-56`

**调用点**（Catty 相关）：

| 内容 | 位置 |
|---|---|
| 工具结果中的每个字符串（大结果裁剪前先打码） | 【源码】`infrastructure/ai/harness/toolResultFitting.ts:83-85` |
| 终端命令的 stdout / stderr / command | 【源码】`harness/terminalCompression.ts:52-62,90` |
| `tool_output_read` 读回的已存输出 | 【源码】`harness/capabilityTools.ts:346` |
| 历史回放：旧 tool-call 参数、旧 tool-result 文本 | 【源码】`harness/turnDrivers/cattyMessageBuilder.ts:362,416`；`harness/cattyHistoryReplay.ts:81,155` |
| 会话状态摘要里的 `lastCommand`、后台任务命令 | 【源码】`harness/sessionState.ts:286,293` |
| 过期上下文裁剪后的占位文本 | 【源码】`harness/staleContextPruner.ts:307,413` |
| 上下文压缩（摘要）输入 | 【源码】`infrastructure/ai/contextCompaction.ts:237-238` |
| 会话标题生成的输入 | 【源码】`infrastructure/ai/sessionTitleGeneration.ts:364-375,454` |
| UI 事件里的工具参数/结果（agent runtime） | 【源码】`harness/agentRuntime.ts:179,186` |

**不经过**这一层的：用户在输入框里打的消息；system prompt（含主机名、主机备注、作用域信息，见附录 E）；模型自己的输出。【推断：调用点清单中没有它们】

开启可逆隐私后，这一层对该会话**自动跳过**（`hasReversibleModelPrivacy(chatSessionId)` 为真直接返回原值），避免与占位符冲突。【源码】`modelSecretRedaction.ts:2-12,30,45`

**实测**（本机 Node 直接 import 该 `.ts` 文件，只读）：

| 输入 | 输出 | 结论 |
|---|---|---|
| `export DB_PASSWORD=hunter2` | `export DB_PASSWORD=[REDACTED]` | 命中 |
| `AWS_SECRET_ACCESS_KEY=…` | `AWS_SECRET_ACCESS_KEY=[REDACTED]` | 命中 |
| `curl -H "Authorization: Bearer …"` | `Bearer [REDACTED]` | 命中 |
| `git clone https://bob:…@github.com/…` | `https://bob:[REDACTED]@…` | 命中 |
| `{"api_key": "…"}` | `{"api_key":"[REDACTED]"}` | 命中 |
| PEM 私钥块 | `[REDACTED]` | 命中 |
| `{password:"x", nested:{apiKey:"y", note:"token=abc"}}`（对象版） | `password`、`apiKey` → `[REDACTED]`；`note` 里 `token=` 后的值被打码 | 命中 |
| `mysql -u root -phunter2` | 原样 | **漏** |
| `sshpass -p hunter2 ssh root@10.0.0.1` | 原样 | **漏** |
| `password is hunter2` | 原样 | **漏**（无 `=`/`:`） |

### 5.2 可逆假名（AI privacy）

| 项 | 值 | 证据 |
|---|---|---|
| 开关与选项 | `enabled`（默认 false）、`redactPrivateIps`（默认 false）、`cidrs`（≤100 条 CIDR）、`patterns`（≤100 条 RE2 正则，不能匹配空串） | 【源码】`electron/mcp/externalMcpRedaction.cjs:20,39-72` |
| 存储键 | `netcatty_ai_privacy_v1`（localStorage），推给主进程 `aiPrivacyService.configure` | 【源码】`infrastructure/config/storageKeys.ts:268`；`application/state/useExternalMcpToggleState.ts:232,281` |
| 设置页 | 设置 → AI → “AI privacy” 卡片 → 对话框：启用开关、私网 IP 开关、CIDR 多行框、正则多行框、Apply | 【源码】`components/settings/tabs/ai/AIPrivacySection.tsx:61-149` |
| 占位符格式 | `[NC_<12 位 hex nonce>_<IP\|HOST\|SECRET>_<序号>]`，同一会话内同一原值复用同一占位符 | 【源码】`externalMcpRedaction.cjs:21-22,146-161` |
| 识别内容 | 键名为密钥类的整个值；PEM 私钥；Bearer；URL 密码；`key=value` / `"key": "value"`；`--password` 类参数；`ghp_`/`sk-` token；用户正则；公网 IPv4/IPv6（私网仅在 `redactPrivateIps` 或命中自定义 CIDR 时）；键名为 host/hostname/address/ip/server/endpoint 等的主机名 | 【源码】`externalMcpRedaction.cjs:78-118,169-306` |
| 二进制 | 开启时拒绝 image/audio/base64 附件，报 `AI privacy protection cannot inspect this attachment. Use a text attachment instead.` | 【源码】`infrastructure/ai/harness/modelPrivacy.ts:31,101-110,145-171`；`externalMcpRedaction.cjs:308-320` |
| 映射表位置 | 只在主进程闭包内，渲染进程只知道开关；每会话最多 10000 条/8 MB；最多 64 个会话 | 【源码】`electron/shared/aiPrivacyService.cjs:16-41,118-135`；`externalMcpRedaction.cjs:16-19` |
| 失败策略 | **fail-closed**：隐私服务不可用、配置未加载、配置被改过，都直接报错不发请求：`AI privacy protection is unavailable. No unprotected request was sent.` | 【源码】`modelPrivacy.ts:30,54-95`；`aiPrivacyService.cjs:8-14,183-185` |
| 改配置 | 任何配置变化都会让所有已绑定会话“退役”，旧会话再用就报 `AI privacy session is unavailable or its settings changed; start a new chat` | 【源码】`aiPrivacyService.cjs:49-66,73-91` |

接入方式：每轮开始 `initializeModelPrivacy` 绑定会话策略（关闭时也绑定），然后 `protectModel` 用 AI SDK 中间件包住模型。【源码】`harness/turnDrivers/cattyTurnDriver.ts:128,323`；`modelPrivacy.ts:272-341`

中间件做的事（【源码】`modelPrivacy.ts:118-240,272-333`）：
- **发出前** `redactModelPrompt`：system 文本、用户文本、reasoning、文本类附件（含文件名）、tool-call 参数、tool-result 值（`read_attachment` 先去掉 `base64Data`）、`execution-denied` 的 `reason`、审批回复的 `reason`，**一次性批量**替换。遇到未知的消息部件类型直接报错（不放行）。带签名的旧 reasoning 如果含敏感内容，报错让用户新开会话。
- **回来后**：文本流按块还原占位符（为避免占位符被切断，会暂存可能是前缀的尾巴，最长 256 字符）；工具调用参数用 `restoreStrict` 还原——只认本会话签发过的占位符。
- **审批后复核**：审批等待结束、真正执行前调用 `assertModelPrivacySession`，策略在等待期间变了就拒绝执行。【源码】`modelPrivacy.ts:35-51`；`capabilityTools.ts:942-945`

UI 文案（【源码】`application/i18n/locales/en/ai.ts:449-464`）：

| 键 | en |
|---|---|
| `ai.privacy.title` | AI privacy |
| `ai.privacy.description` | Filters known sensitive text patterns in Netcatty-managed context and tool results for Catty, integrated agents and external MCP clients. Off by default. It cannot detect every secret. Binary tool responses are blocked while enabled. |
| `ai.privacy.boundary` | Only Netcatty-managed data and tools are covered. Third-party agents' native tools, direct file access and other MCP servers remain outside this boundary. |
| `ai.privacy.enable` | Enable text redaction |
| `ai.privacy.privateIps` | Redact private IP addresses |
| `ai.privacy.patterns.description` | One RE2-compatible pattern per line, without / delimiters or flags. Unsupported or unsafe patterns are rejected. |
| `ai.privacy.reconnect` | Apply changes, then start a new managed conversation and reconnect external MCP clients. Existing conversations and connections must not reuse placeholders. |

### 5.3 vault 读取工具与 `sensitiveRead`

- `sensitiveRead` 只是工具元数据，Catty 审批链路不读它（§1.2）。真正的保护在**数据源头**。
- `host_get`：`sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase`、`totp`，以及 `proxyConfig.password`。【源码】`infrastructure/ai/vaultAgentBridgeClient.ts:85-91,133-147`
- `vault_hosts_list`：只返回 `id/label/hostname/port/username/protocol/group/tags/os/createdAt/connectScriptIds/loginScriptId` 白名单字段。【源码】`vaultAgentBridgeClient.ts:149-164`
- `vault_identities_list`：只返回 `id/label/username/authMethod/keyId`；`vault_proxy_profiles_list` 返回 `id/label/type/host/port…`，不含密码。【源码】`vaultAgentBridgeClient.ts:1265-1285`；代理列表其余字段【未确认】（只读到 1285 行）
- 写工具 `vault_hosts_update` 的可写字段**包含** `password`（模型可以替用户设置密码）。【源码】`vaultAgentBridgeClient.ts:103-131`
- 注意：主机名、IP、用户名**不**算敏感，默认会原样发给模型；只有开了 AI privacy 才会换成占位符（§5.2）。

### 5.4 附件与剪贴板

- 附件：默认情况下，`read_attachment` 的结果走工具结果打码（§5.1）。开了 AI privacy 时，只接受 UTF-8 文本类 MIME（`text/*`、json、xml、javascript、yaml、toml、x-sh、csv），二进制一律拒绝；文件名也参与替换。【源码】`modelPrivacy.ts:101-110,145-173`；测试 `modelPrivacy.test.ts:147,167`
- 剪贴板：Catty 没有直接读剪贴板的工具（§1.3 工具表中没有）。剪贴板相关的敏感提示只出现在插件权限说明里（`clipboard.read`：“Read copied text, which may contain passwords or other sensitive data.”），属于插件平台，**范围外**。【源码】`domain/pluginPermissionDescriptions.cjs:19`
- 终端里的密码输入：Netcatty 用 `isTerminalSensitiveInputActive(sessionId)` 判断终端是否正处于密码输入（如 sudo 提示），用于阻止广播输入、片段注入等。【源码】`components/terminal/runtime/terminalSensitiveInputRegistry.ts:1-15`；`components/TerminalLayer.tsx:1407-1474,2491-2617`。它是否也用来拦截 AI 的 `terminal_execute` / `terminal_read_context`，【未确认】（`TerminalLayer.tsx` 中的具体调用者未逐一核对）。

### 5.5 日志

- AI trace 事件（`approval_requested` 等，§2.1）里的工具参数/结果走 `redactSecretsInValueForModel` / `redactSecretsForModel`（`agentRuntime.ts:179,186`）。
- `electron/bridges/terminalLogSanitizer.cjs` / `domain/terminalLogSanitizer.shared.cjs` 只处理 ANSI 控制序列，把终端流渲染成纯文本/HTML 会话日志，**不做**密钥脱敏。【源码】`domain/terminalLogSanitizer.shared.cjs:1-12`
- 主进程解密 API Key 失败时只打印错误信息，不打印密钥。【源码】`electron/bridges/aiBridge.cjs:269-271`
- 其他 `console.*` 日志是否会带出命令原文或密钥，【未确认】。

### 5.6 API Key 存储

| 项 | 值 | 证据 |
|---|---|---|
| 存储 | provider 列表存 localStorage `netcatty_ai_providers_v1`；`apiKey` 字段是 `enc:v1:<base64>`（Electron `safeStorage` 加密，macOS 上由钥匙串里的 “netcatty Safe Storage” 派生密钥） | 【源码】`infrastructure/config/storageKeys.ts:217`；`electron/bridges/credentialBridge.cjs:1-16,94-129` |
| 渲染进程 | 发请求时只放占位符 `__IPC_SECURED__`，主进程在真正发 HTTP 前替换成解密后的 key；Google 类放在 URL `?key=` 的也一样处理 | 【源码】`electron/bridges/aiBridge.cjs:250-335` |
| 自定义请求头 | 每个值单独加密；解密失败直接报 `Unable to decrypt custom HTTP headers`，不发请求 | 【源码】`infrastructure/ai/providerHeaderCredentials.ts:24-36`；`aiBridge.cjs:323-333` |
| 云同步 | 设备绑定的 `enc:v1` key 不进入可移植的同步载荷 | 【源码】`application/syncPayload.test.ts:383`（测试注释） |
| safeStorage 不可用 | 原样存明文（例如 Linux 无 libsecret） | 【源码】`credentialBridge.cjs:12-13,98-100` |

Metcatty 现状：API Key 已经存在 macOS 钥匙串（`SecretKey.aiApiKey`，服务名 `app.metcatty.vault`），`aiBaseURL` / `aiModel` 在 UserDefaults。【源码（Metcatty）】`Sources/Metcatty/AI/AIAgentModel.swift:54-57`；`Sources/MetcattyCore/SecretStore.swift:6-11`；`Sources/Metcatty/Terminal/TerminalAppearance.swift:191-192`；`Sources/Metcatty/App/SettingsViews.swift:483`。但 Metcatty 目前**没有任何**发给模型前的打码：`read_terminal` 和 `run_command` 的输出原样进入 `history`（`AIAgentModel.swift:142-169`）。

### 5.7 对 Metcatty 的要点

1. 必做：在“工具结果 → history”这一步套一层与 §5.1 等价的打码（P0，§6.7）。成本低，收益大。
2. 打码规则建议补上实测漏掉的 `-p<密码>`（mysql）、`sshpass -p`，见 §6.7。
3. 可逆假名（§5.2）工程量大（流式还原、占位符边界、参数严格还原、fail-closed），放 P2。
4. 如果以后做 vault 工具，照搬 §5.3 的字段白名单思路：源头就不给。

## 6. Metcatty 落地建议

本节全部是**建议**，不是 Netcatty 行为。凡与 Netcatty 不同的地方都写明原因。

现状回顾（Metcatty）：只有 `run_command`、`read_terminal` 两个工具；每条命令都弹卡片，三个按钮 Run / Type into Terminal / Reject；没有权限模式、没有黑名单、没有打码；`Run` 带 `.keyboardShortcut(.defaultAction)`。【源码（Metcatty）】`Sources/MetcattyCore/AIClient.swift:77-83`；`Sources/Metcatty/AI/AIAgentModel.swift:139-178`；`Sources/Metcatty/AI/AIAgentPanel.swift:120-128`

### 6.1 数据模型（Swift 草案）

```swift
// MetcattyCore/AISafety.swift（草案）
public enum AIPermissionMode: String, Codable, CaseIterable, Sendable {
    case observer, confirm, auto
    /// 越大越严：observer > confirm > auto
    var strictness: Int { switch self { case .auto: 0; case .confirm: 1; case .observer: 2 } }
    static func stricter(_ a: Self, _ b: Self) -> Self { a.strictness >= b.strictness ? a : b }
}

public struct ToolPolicy: Sendable {
    public var isWrite: Bool                 // 对应 Netcatty policy.write
    public var bypassesApproval: Bool        // 如 terminal_stop
    public var bypassesObserverBlock: Bool
    public var capabilityId: String          // 如 "terminal.execute"
    public var grantable: Bool               // 能否“始终允许”
}

public struct PermissionGrant: Codable, Identifiable, Hashable, Sendable {
    public var id: String                    // "grant_<ms>_<6位base36>"，与 Netcatty 一致便于导入
    public var capabilityId: String
    public var hostId: String?               // nil = 全局；与 Netcatty 不同：真的按主机匹配
    public var commandPattern: String?       // 如 "systemctl status *"
    public var createdAt: Double
    public var note: String?
}

public enum BlockTier: String, Codable, Sendable {
    case hardDeny        // 直接拒绝，任何模式、任何授权都不能放行，用户不能删
    case confirm         // 必须出卡片；不允许“始终”；auto 模式也出卡片
}

public struct BlockRule: Codable, Identifiable, Hashable, Sendable {
    public var id: String                    // 内置规则用固定 id，如 "B1.forkbomb"
    public var pattern: String               // NSRegularExpression，大小写不敏感
    public var tier: BlockTier
    public var summary: String               // 卡片上显示的人话说明
    public var builtIn: Bool
}

public enum ApprovalOutcome: Sendable, Equatable {
    case approvedOnce
    case approvedAlways(PermissionGrant)
    case typeIntoTerminal                    // Metcatty 独有选项，也要过黑名单
    case rejected
    case timedOut
    case cancelled                           // 停止本轮 / 新对话
    case blocked(ruleId: String)             // 黑名单 hardDeny
}
```

`Host` 增加一个可选字段（§6.6）：

```swift
public var aiMode: AIPermissionMode?        // nil = 跟随全局
```

### 6.2 判定流程

每次工具调用按下面顺序走。与 Netcatty 最大的不同：**黑名单在审批之前预检**，这样卡片能提前告诉用户“这条会被拦”或“这条是高危”。

```text
evaluate(call):
  mode = stricter(globalMode, host.aiMode ?? globalMode)          # §6.6
  policy = policies[call.tool]
  if !policy.isWrite                     -> 执行（read_terminal 等）
  if mode == observer && !policy.bypassesObserverBlock -> 拒绝 "Observer mode blocks write operations."
  if call 是命令类:
      hit = blocklist.check(command, shellKind)                    # §6.5
      if hit.tier == hardDeny            -> 拒绝（不出审批卡片，只出一张“已拦截”说明卡）
      if hit.tier == confirm             -> 必须审批；卡片红色提示 hit.summary；隐藏“始终”
  if 有匹配的 PermissionGrant（且未命中 confirm 规则） -> 执行
  if mode == auto && 未命中 confirm 规则   -> 执行
  else                                   -> 审批（§6.3）
  审批通过后、真正执行前：再跑一次 blocklist.check（防止规则在等待期间被改）
```

`Type into Terminal` 也必须走同样的检查。现在它直接 `session.send(command + "\r")`，绕过了一切（`AIAgentModel.swift:158-161`）；同时它走广播通道（D-08），应改为只发给本会话。

### 6.3 审批状态机（修 D-03）

D-03 的根因：取消 Task 不会唤醒 `withCheckedContinuation`；`stop()` 只拒绝了当时已有的卡片；旧 `runLoop` 醒来后继续处理下一个 tool_call、继续写 `history`；`reset()` 没把 continuation 置 nil；`isRunning` 被旧循环的 `defer` 改写。【诊断】`docs/ai/diagnosis.md` D-03

修法分四块：

**(1) 每轮一个 generation，旧循环一律作废**

```swift
private var generation = 0

func send() {
    // ...追加 user 消息...
    generation += 1
    let gen = generation
    isRunning = true
    runTask = Task { await runLoop(gen) }
}

private func runLoop(_ gen: Int) async {
    defer { if gen == generation { isRunning = false } }   // 只有当前轮能改 isRunning
    do {
        for _ in 0..<maxSteps {
            let reply = try await client.complete(messages: history)
            guard gen == generation, !Task.isCancelled else { return }   // 每个 await 之后都检查
            history.append(reply)
            for call in reply.toolCalls ?? [] {
                let result = await handle(call, gen)
                guard gen == generation else { return }                  // 不写 history，不加卡片
                history.append(.tool(result, id: call.id))
            }
        }
    } catch {
        guard gen == generation else { return }   // 旧轮的错误（含 URLError.cancelled，D-11）不显示
        // ...显示错误...
    }
}
```

**(2) 审批收口到一个 broker，取消能唤醒等待**

```swift
@MainActor final class ApprovalBroker {
    private var pending: [UUID: (req: CommandRequest, gen: Int, cont: CheckedContinuation<ApprovalOutcome, Never>)] = [:]

    func waitForDecision(_ req: CommandRequest, gen: Int) async -> ApprovalOutcome {
        let id = req.id                                 // onCancel 里只捕获 id
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                if Task.isCancelled { cont.resume(returning: .cancelled); return }
                pending[req.id] = (req, gen, cont)
                req.state = .pending
                scheduleTimeout(req.id)                 // 空闲 5 min / 硬截止 15 min，超时 = .timedOut
            }
        } onCancel: {
            Task { @MainActor in self.resolve(id, .cancelled) }   // 先于登记触发时，由上面的 isCancelled 兜住
        }
    }

    /// 唯一的 resume 出口：先删再 resume，重复调用、晚到点击都安全
    func resolve(_ id: UUID, _ outcome: ApprovalOutcome) {
        guard let entry = pending.removeValue(forKey: id) else { return }
        entry.req.state = .init(outcome)
        entry.cont.resume(returning: outcome)
    }

    func cancelAll() { for id in Array(pending.keys) { resolve(id, .cancelled) } }
}
```

- 超时只拒绝，从不自动批准（与 Netcatty 一致，§2.1）。空闲时间以用户最后一次与卡片交互为准。
- `decide(_:_:)` 改为调用 `broker.resolve`，不再直接碰 continuation。

**(3) 停止 / 新对话的收尾顺序**

```swift
func stop() {
    generation += 1             // 先作废旧循环
    runTask?.cancel()
    broker.cancelAll()          // 唤醒所有挂起的审批，卡片状态 → 已取消
    closeOpenToolCalls()        // 补齐孤儿 tool 消息
    isRunning = false
}

func reset() {
    stop()
    items = []
    history = []                // 下一次 send() 会重新插入 system prompt
}
```

**(4) 孤儿 tool 消息补结果**

OpenAI 兼容接口要求：assistant 消息里的每个 `tool_call.id` 后面都必须有一条对应的 `tool` 消息，否则下一次请求 400（D-03 现象 1）。

```text
closeOpenToolCalls():
  last = history 中最后一条带 toolCalls 的 assistant 消息
  for id in last.toolCalls.ids where history 中没有 toolCallId == id 的 tool 消息:
      history.append(tool(id, 文案按情况选))
```

| 情况 | 补的 tool 内容（建议文案） |
|---|---|
| 还在等审批 | `Cancelled: the user stopped this turn before approving the command. Do not retry unless asked.` |
| 已批准但还没开始执行 | 同上 |
| 正在执行时被停止 | `Cancelled while running. The command may still be running on the host; output was not captured.`（SSH 通道取消后远端可能还在跑，见 D-07） |

另外在每次发请求前跑一次 `repairHistory()` 兜底：给缺结果的 tool_call 补 `Cancelled` 结果；丢掉找不到对应 tool_call 的 `tool` 消息。【推断：Netcatty 用 AI SDK 管理消息，未找到等价的显式修复函数，【未确认】】

返回给模型的文案汇总：

| 结果 | 文案 |
|---|---|
| 拒绝 | `The user rejected this command. Do not retry it; ask how to proceed.`（保留 Metcatty 现有文案，§2.3） |
| 超时 | `The approval request timed out. The command was not run.` |
| 取消 | 见上表 |
| observer | `Observer mode blocks write operations.`（与 Netcatty 一致） |
| hardDeny | `Command blocked by safety policy. Rule: <id> (<summary>). Do not try to bypass it with wrappers or alternate shells.`（后半句来自 Netcatty 的工具 CLI 说明，【源码】`skills/netcatty-tool-cli/references/errors.md:11`） |

### 6.4 审批卡片键盘（修 D-09）与“始终允许”的限制

**键盘**（macOS 15，可用 `focusable()` + `onKeyPress`）：

| 按键 | 条件 | 行为 |
|---|---|---|
| Return（无修饰键） | 任何时候 | **不批准**。焦点在输入框时照常发送消息；焦点在卡片时忽略 |
| ⌘↩ | 焦点在该卡片内 | 批准一次 |
| Esc | 焦点在该卡片内 | 拒绝 |
| Tab / Shift-Tab | — | 在按钮间移动；按钮上按 Space 才激活（系统默认） |

要点：
- 删除 `Button("Run").keyboardShortcut(.defaultAction)`（`AIAgentPanel.swift:122`）。SwiftUI 的 `keyboardShortcut` 是窗口级的，多张卡片时还会冲突。
- 卡片出现时**不**自动把焦点移到“批准”按钮（Netcatty 这样做，等于 Enter 即批准，§2.2）。只滚动到可见并高亮。
- 同时有多张待审批卡片时，只有最早的一张响应 ⌘↩，其余显示“排队中”。
- 命中 `confirm` 规则（§6.5）的卡片：⌘↩ 也不生效，必须鼠标点击“批准”，并在卡片上用红色写出规则说明。
- 提示文案：`⌘↩ approve once · Esc reject` / `⌘↩ 批准一次 · Esc 拒绝`（附录 F 已列出）。

**“始终允许”的限制**（修正 §2.5、§2.6 的已知缺口）：

| 情况 | 处理 |
|---|---|
| 命中 `confirm` 规则 | 不显示“始终” |
| 前缀是高危命令：`rm`、`dd`、`mkfs*`、`chmod`、`chown`、`kill`、`killall`、`shutdown`、`reboot`、`systemctl`（除 `status`/`show`/`list-*`/`is-*`）、`iptables`、`ufw` | 不显示“始终”。原因：`rm` 的 arity 是 1，“始终允许 `rm a`” 会生成 `rm *`（§2.5） |
| 包装命令：`sudo`、`env`、`xargs`、`nohup`、`timeout`、`nice`、`time`、`bash -c`、`sh -c`、`zsh -c` | 先剥掉包装再算前缀（`sudo systemctl status x` → `sudo systemctl status *`）；剥不开（如 `bash -c "…"`）就不显示“始终” |
| 前置环境变量 `FOO=1 make` | 计算前缀时跳过 `NAME=value` 形式的 token，规则里保留 `FOO=1` 前缀之外的部分【建议】 |
| 含命令替换 `$(…)`、反引号、`<(…)` | 不显示“始终”，且已有规则**不能**放行（Netcatty 会放行 `ls $(rm -rf ~)`，§2.6 缺口 1） |
| 授权作用域 | 卡片上给两个选项：“此主机始终允许”（写 `hostId`）、“所有主机始终允许”。匹配时真正传入当前 `hostId`（Netcatty 的 `host:` 规则对 Catty 不生效，§2.4） |

### 6.5 黑名单（最小集，建议）

Netcatty 的 21 条默认规则（§3.2）可以作为参考，但它有明显缺陷（§3.7）。建议 Metcatty 分两层，规则 id 固定，便于设置页开关和导入导出。

**匹配方式**：
- `NSRegularExpression`，选项 `.caseInsensitive`。
- 同时检查**整条命令**和用 §2.6 拆分器拆出的**每个片段**（拆分器也是“始终允许”需要的，一份代码两用）。
- `hardDeny` 层内置、不可删、不可改；`confirm` 层内置可单条关闭；用户只能**新增** `confirm` 或 `hardDeny` 规则。
- 保存前丢弃空白条目；拒绝能匹配空串的正则（仿 Netcatty 隐私正则的做法，`externalMcpRedaction.cjs:62-66`）；限制单条长度 ≤ 512、总条数 ≤ 100。
- 在后台队列匹配，命令长度超过 64 KB 直接按 `confirm` 处理（防止病态正则卡主线程）。

**hardDeny（直接拒绝）**：

| id | 正则（建议） | 拦什么 |
|---|---|---|
| `B1.forkbomb` | `:\(\)\s*\{\s*:\s*\|\s*:\s*&\s*\}\s*;\s*:` | fork 炸弹 |
| `B2.mkfs` | `\bmkfs(\.\w+)?\b` | 格式化文件系统 |
| `B3.dd-device` | `\bdd\b[^\n;&\|]*\bof=/dev/(sd\|nvme\|disk\|rdisk\|hd\|vd\|xvd\|mmcblk)` | dd 写块设备 |
| `B4.redirect-device` | `>\s*/dev/(sd\|nvme\|disk\|rdisk\|hd\|vd\|xvd\|mmcblk)` | 重定向写块设备 |
| `B5.rm-root` | 条件组合：命中 Netcatty 的 rm 递归+强制规则（§3.2 common 第 1 条），**并且**参数里有独立的 `/`、`/*`、`~`、`~/`、`$HOME`、`$HOME/` | 删根目录或家目录 |
| `B6.chmod-root` | `\bch(mod\|own)\s+(-[a-z]*R[a-z]*\|--recursive)\b[^\n;&\|]*\s/(\*)?(\s\|$)` | 递归改根目录权限/属主 |
| `B7.diskutil-erase` | `\bdiskutil\s+(eraseDisk\|eraseVolume\|zeroDisk\|randomDisk\|secureErase\|partitionDisk)\b` | macOS 本地抹盘（Metcatty 有本地 shell，Netcatty 表里没有） |

（表格中的 `\|` 是 Markdown 转义，实际正则里是 `|`。）

**confirm（必须审批、不可“始终”，auto 模式也出卡片）**：

| id | 正则（建议） | 说明 |
|---|---|---|
| `C1.rm-rf` | Netcatty common 第 1 条原文（§3.2） | 递归强制删除 |
| `C2.power` | `\b(shutdown\|reboot\|poweroff\|halt)\b\|\binit\s+[06]\b` | 关机重启（Netcatty 是 hardDeny；降为 confirm，因为运维场景确实需要，且误报多，见 §3.6） |
| `C3.pipe-shell` | `\b(curl\|wget)\b[^\n;&]*\|\s*(sudo\s+)?(ba\|z\|da\|k)?sh\b` | 下载后直接执行（Netcatty 只拦带 sudo 的） |
| `C4.base64-shell` | `base64[^\n]*\|[^\n]*\b(ba\|z)?sh\b` | 解码后执行 |
| `C5.eval-subst` | 三条任一：`\beval\b`；`\$\(`；反引号 `` `.+` `` | 动态执行、命令替换（Netcatty 在 POSIX 下直接拦；Metcatty 降为 confirm，避免误伤 `echo $(date)`） |
| `C6.sudo` | `(^\|[;&\|(]\s*)sudo\b` | 提权 |
| `C7.find-delete` | `\bfind\b[^\n;&\|]*\s-(delete\|exec\s+rm)\b` | 批量删除 |
| `C8.overwrite-etc` | `(^\|[^>])>\s*/etc/\|\btruncate\b` | 覆盖系统配置 |
| `C9.kill-init` | `\bkill\b[^\n;&\|]*\s1(\s\|$)\|\bkillall\b` | 杀 init / 批量杀进程 |
| `C10.chmod-777` | `\bchmod\s+(-[a-z]*\s+)*0?777\b` | 放开全部权限 |

验证：B1–B4、B6、B7、C3、C6–C10 以及 §6.7 的 mysql 规则，已用本机 Node（JS 正则，`i` 标志）跑过 36 条正反例，全部符合预期（例如 `curl x | shasum`、`echo x >> /etc/hosts`、`kill 1234`、`mysql -u root -p db` 都**不**命中）。ICU（`NSRegularExpression`）与 JS 在这些语法上应一致，但未实测，【未确认】。

网络设备与串口会话：Metcatty 的 `HostProtocol` 已有 `serial`（还有 `telnet`）【源码（Metcatty）】`Sources/MetcattyCore/Models.swift:35-36`，但没有 Netcatty 那样的 `deviceType == 'network'` 标记。建议照 Netcatty（§3.3）对 `serial` 会话跳过 shell 黑名单（至少跳过 `C2.power`，Cisco 的 `shutdown` 是关接口）；telnet 到网络设备的情况先按普通 shell 处理，【未确认】是否需要单独标记。

### 6.6 主机级权限覆盖（建议）

- 字段：`Host.aiMode: AIPermissionMode?`，存在 `vault.json`。`Host` 有显式 `CodingKeys`（`Sources/MetcattyCore/Models.swift:183` 附近），新字段要加进去；用 `decodeIfPresent`，旧文件缺字段时为 nil。
- 合并：`effective = stricter(global, host.aiMode ?? global)`。主机只能**收紧**，不能放宽。这样“全局 auto + 生产机 confirm/observer”能工作，而全局 observer 时任何主机都不会被放开。
- UI：主机编辑页“AI”小节一个三选一下拉 + “跟随全局”；聊天面板顶部的目标主机名旁显示生效模式。
- 本地 shell 用全局模式。
- 导入 Netcatty 时**忽略** `netcatty_ai_host_permissions_v1`（Netcatty 里没有行为，§4.4）。

### 6.7 发给模型前的打码（建议）

- 新增 `SecretRedactor`（MetcattyCore，纯函数，便于单测），移植 §5.1 的 8 条规则和对象版键名规则。
- 补充实测漏掉的两类：
  - `\b(mysql|mysqldump|mariadb|mysqladmin)\b[^\n]*?\s-p(?=\S)(\S+)` → 只替换第 2 组。
  - `\bsshpass\s+-p\s*(\S+)` → 替换第 1 组。
- 作用点：`read_terminal` 快照、`run_command` 输出（在截断前打码）、历史回放、以后的上下文压缩。**卡片里给用户看的输出不打码**（用户本来就能看到终端）。
- 不打码：用户自己输入的消息（与 Netcatty 一致）。
- 日志：`AIClient` 不要打印请求体；调试日志只打印长度和消息角色。
- API Key：维持现状（钥匙串）。自定义请求头如果以后加入，也进钥匙串。
- 可逆假名（§5.2）放 P2。

### 6.8 持久化

| 数据 | 位置 | 键 / 字段（建议） | 说明 |
|---|---|---|---|
| 全局权限模式 | UserDefaults | `ai.permissionMode` | 缺失或非法 → `confirm`（与 Netcatty 一致） |
| 黑名单用户规则 | UserDefaults | `ai.blocklist.userRules`（JSON `[BlockRule]`） | 只存用户新增的，不存内置 |
| 关闭的内置 confirm 规则 | UserDefaults | `ai.blocklist.disabledBuiltIns`（`[String]` 规则 id） | 只存 id，内置规则升级时不需要 Netcatty 那种迁移（§3.4） |
| 授权规则 | UserDefaults | `ai.permissionGrants`（JSON `[PermissionGrant]`） | 不是密钥，不进钥匙串；设置页可看、可删、可导出 |
| 主机覆盖 | `vault.json` | `Host.aiMode` | 随主机一起导入导出 |
| 审批超时 | 常量 | 空闲 300 s，硬截止 900 s | 先不做设置项 |
| API Key | 钥匙串 | `SecretKey.aiApiKey`（已有） | 不变 |

### 6.9 优先级

| 级别 | 项 | 关联 |
|---|---|---|
| **P0** | 审批 broker + generation + 孤儿 tool 消息补齐 + `repairHistory` | D-03，§6.3 |
| **P0** | 去掉 `.defaultAction`，Return 不批准；⌘↩ / Esc 仅卡片获焦时生效 | D-09，§6.4 |
| **P0** | 黑名单 hardDeny 层（B1–B7），审批前预检 + 执行前复检；`Type into Terminal` 同样检查 | D-09，§6.2、§6.5 |
| **P0** | 工具输出打码 `SecretRedactor` | §6.7 |
| **P1** | 权限模式 observer / confirm / auto + system prompt 三段规则（§1.4） | §1 |
| **P1** | 黑名单 confirm 层（C1–C10）+ 设置页 | §6.5 |
| **P1** | 审批超时（5 min / 15 min） | §2.1 |
| **P1** | “始终允许” + bashArity 前缀（含 §6.4 的限制）+ 授权规则设置页 | §2.4–2.6，§6.4 |
| **P1** | `Type into Terminal` 只发本会话，不走广播 | D-08 |
| **P2** | 主机级 `aiMode` 覆盖 | §6.6 |
| **P2** | 可逆假名隐私模式 | §5.2 |
| **P2** | 授权规则导入导出、与 Netcatty 规则文件互通 | §2.4 |

## 7. 未确认事项汇总

全文共 11 处【未确认】（不含开头的图例说明）。

| # | 位置 | 事项 | 影响 | 建议怎么确认 |
|---|---|---|---|---|
| 1 | §1.2 | `sensitiveRead` 除生成文件外是否还有别的用途 | 低：Catty 审批不读它 | 全仓 grep 运行时代码（含 `electron/`） |
| 2 | §2.3 | AI SDK 把 `execution-denied` 序列化成哪种 provider 文本 | 中：决定 Metcatty 拒绝文案的格式参考 | 安装依赖后读 `ai` 包的 OpenAI 适配器 |
| 3 | §3.1 | `snippets_run` / `scripts_run` 是否经过命令黑名单 | 中：片段/脚本可能绕过黑名单 | 跟踪 `vault.snippets.run` / `vault.scripts.run` 的执行路径 |
| 4 | §3.4 | 设置页留下的空字符串黑名单条目是否会拦掉所有命令（UI 是否另有过滤） | 中：Netcatty 自身 bug 候选；Metcatty 已按“丢弃空白条目”设计 | 在 Netcatty 里添加空行后执行任意命令实测 |
| 5 | §4.4 | `HostAIPermission` 原设计意图（主机覆盖全局，还是取更严） | 低：Netcatty 无行为；Metcatty 按“取更严”设计（§6.6） | 查 Netcatty 提交历史 / issue |
| 6 | §5.3 | `vault_proxy_profiles_list` 返回的其余字段是否含敏感信息 | 低：Metcatty 暂无该工具 | 读 `vaultAgentBridgeClient.ts:1277` 之后的代码 |
| 7 | §5.4 | `isTerminalSensitiveInputActive` 是否也拦截 AI 执行/读终端 | 中：密码提示期间 AI 读终端可能看到用户输入回显 | 逐一核对 `TerminalLayer.tsx` 中各调用点的调用者 |
| 8 | §5.5 | 其他 `console.*` 日志是否带出命令原文或密钥 | 低–中 | grep `console.` + `command` / `apiKey` |
| 9 | §6.3 | Netcatty 是否有与 `repairHistory()` 等价的历史修复逻辑 | 低：Metcatty 自己实现即可 | 读 AI SDK 消息转换与 `cattyMessageBuilder.ts` |
| 10 | §6.5 | 建议的黑名单/打码正则在 ICU（`NSRegularExpression`）下是否与 JS 实测一致 | 中：上线前必须单测 | 在 Metcatty 单测中复用 §6.5 的 36 条正反例 |
| 11 | §6.5 | telnet 到网络设备的会话是否需要单独标记以跳过 shell 黑名单 | 低 | 产品决策；或参考 Netcatty `deviceType` 的来源 |

另有几处标为【推断】的结论（不是【未确认】，但没有直接运行验证）：
- 主进程黑名单没有 ReDoS 检查，病态正则可能卡住主进程（§3.7 第 4 条）。
- 默认情况下用户消息和 system prompt 不经过不可逆打码（§5.1）。
