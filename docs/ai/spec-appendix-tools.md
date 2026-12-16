# 附录 C：Catty Agent 工具与执行机制

> 范围：Netcatty 内置 AI 助手 Catty Agent 的工具定义、PTY 执行与输出捕获、工具结果上下文处理，以及到 Metcatty（SwiftUI + SwiftTerm + Citadel）的映射。
> 证据标注：【源码】路径相对 `Netcatty/Netcatty`；【未确认】表示未能在源码中核实。

## 1. 工具总表

### 1.1 单一来源与注册方式

- **单一来源**：`electron/capabilities/catalog/*.cjs`（能力目录）+ `electron/capabilities/schemas/toolInputs.cjs`（`TOOL_INPUT_FIELDS` 入参字段、`MODEL_DESCRIPTION_HINTS` 描述补充），由 `scripts/generate-capability-tools.cjs` 调用 `electron/capabilities/codegen/toolSurfaces.cjs:listCattyToolSpecs()` 生成 `infrastructure/ai/harness/generated/cattyToolSpecs.json`。【源码】scripts/generate-capability-tools.cjs:20-23；electron/capabilities/codegen/toolSurfaces.cjs:168-190
- 描述 = `capability.description + " " + MODEL_DESCRIPTION_HINTS[id]`（若有）。【源码】electron/capabilities/codegen/toolSurfaces.cjs:51-55
- 入选条件：`status === implemented`、不在 `CATTY_CAPABILITY_DENYLIST`、在 `TOOL_INPUT_FIELDS` 中有入参定义、且有 builtin/global RPC、MCP 工具名或纯本地（harness）实现。【源码】electron/capabilities/codegen/toolSurfaces.cjs:150-162
- 运行时注册：`createCattyToolsFromCatalog()` 遍历 cattyToolSpecs，对每个 spec 调 `createCatalogTool()`（AI SDK `tool({description, inputSchema, execute})`）。两个条件跳过：`web_search` 需 `isWebSearchReady(webSearchConfig)`；`remote_desktop_read_screen`/`remote_desktop_act` 需作用域中至少一个 VNC/RDP 会话。`allowedCapabilityIds` 过滤只被插件可信 Agent 使用（范围外）。【源码】infrastructure/ai/harness/capabilityTools.ts:1465-1531；infrastructure/ai/pluginAgent/trustedAgentRuntime.ts:169
- 入参 schema 只支持两种类型：`number` → `z.number()`，其余一律 `z.string()`；数组/对象类参数（如 `hosts`、`actions`、`tags`）都以 **JSON 字符串** 传入，由主进程解析。【源码】infrastructure/ai/harness/capabilityTools.ts:128-138

### 1.2 核对命令与结果

```bash
# 工具数量（生成文件为准）
grep -c '"toolName"' infrastructure/ai/harness/generated/cattyToolSpecs.json      # => 77
python3 -c "import json;print(len(json.load(open('infrastructure/ai/harness/generated/cattyToolSpecs.json'))))"  # => 77
# 任务描述中的 terminal_exec 是否存在
grep -rnw terminal_exec --include='*.ts' --include='*.cjs' --include='*.json' infrastructure electron domain
# => 只在 infrastructure/ai/providersBridgeFetch.test.ts:102/210/257 作为测试用的假工具名出现；不是真实工具。
#    真实的是 terminal_execute（capability terminal.execute）。
# 与 globalAgentToolSpecs.json 对比
# => 仅全局 Agent 有：host_open（vault.host.open）
# => 仅 Catty 有：tool_output_read、workspace_get_info、workspace_get_session_info、remote_desktop_act、web_search、url_fetch
```

### 1.3 全部 77 个工具

图例：策略列 W=write、S=sensitiveRead、L=longRunning（取自 spec.policy）。observer 列：write 且未设 `bypassesObserverBlock` 的工具在 observer 模式被拒（`terminal_stop`、`session_close` 设了 bypass，observer 下仍可用）。confirm 列：`write && !bypassesApproval` 时在 confirm 模式需用户审批；auto 模式全部免审批。【源码】infrastructure/ai/harness/cattyToolApproval.ts:26-93；electron/capabilities/policy.cjs:11-27

| # | 工具 | capabilityId | RPC 方法 | 用途 | 策略 | observer | confirm | 注册条件 |
|---|---|---|---|---|---|---|---|---|
| 1 | `get_environment` | `session.environment` | `netcatty/getContext` | 列出当前 AI 作用域内的终端会话（sessionId/主机/协议/连接状态/端口转发） | — | 可用 | 免审批 | — |
| 2 | `list_attachments` | `attachment.list` | `netcatty/listAttachments` | 列出本次聊天的用户附件 | — | 可用 | 免审批 | — |
| 3 | `read_attachment` | `attachment.read` | `netcatty/readAttachment` | 读取一个用户附件 | S | 可用 | 免审批 | — |
| 4 | `session_reconnect` | `session.reconnect` | `session/reconnect` | 重连一个断开的终端会话 | W | 禁用 | 需审批 | — |
| 5 | `session_recover` | `session.recover` | `session/recover` | 恢复卡住/异常的终端会话 | W | 禁用 | 需审批 | — |
| 6 | `session_close` | `session.close` | `session/close` | 关闭一个终端会话 | W | 可用 | 免审批 | — |
| 7 | `terminal_execute` | `terminal.execute` | `netcatty/exec` | 在可见终端的子 shell 中执行短命令并等待结束（≈60s 内） | WL | 禁用 | 需审批 | — |
| 8 | `terminal_start` | `terminal.start` | `netcatty/jobStart` | 在终端中启动长命令作为后台作业，返回 jobId | WL | 禁用 | 需审批 | — |
| 9 | `terminal_poll` | `terminal.poll` | `netcatty/jobPoll` | 按 offset 增量读取后台作业输出与状态 | — | 可用 | 免审批 | — |
| 10 | `terminal_stop` | `terminal.stop` | `netcatty/jobStop` | 停止后台作业（发送 Ctrl+C） | W | 可用 | 免审批 | — |
| 11 | `sftp_list` | `sftp.list` | `netcatty/sftp/list` | 列远端目录 | SL | 可用 | 免审批 | — |
| 12 | `sftp_read_file` | `sftp.read` | `netcatty/sftp/read` | 读远端文本文件 | SL | 可用 | 免审批 | — |
| 13 | `sftp_write_file` | `sftp.write` | `netcatty/sftp/write` | 写远端文本文件 | WL | 禁用 | 需审批 | — |
| 14 | `sftp_download` | `sftp.download` | `netcatty/sftp/download` | 远端文件下载到本地路径 | WL | 禁用 | 需审批 | — |
| 15 | `sftp_upload` | `sftp.upload` | `netcatty/sftp/upload` | 本地文件上传到远端 | WL | 禁用 | 需审批 | — |
| 16 | `sftp_stat` | `sftp.stat` | `netcatty/sftp/stat` | 查询远端路径元数据 | SL | 可用 | 免审批 | — |
| 17 | `sftp_home` | `sftp.home` | `netcatty/sftp/home` | 取远端家目录 | SL | 可用 | 免审批 | — |
| 18 | `sftp_mkdir` | `sftp.mkdir` | `netcatty/sftp/mkdir` | 建远端目录 | WL | 禁用 | 需审批 | — |
| 19 | `sftp_delete` | `sftp.delete` | `netcatty/sftp/delete` | 删远端文件/目录 | WL | 禁用 | 需审批 | — |
| 20 | `sftp_rename` | `sftp.rename` | `netcatty/sftp/rename` | 重命名/移动远端路径 | WL | 禁用 | 需审批 | — |
| 21 | `sftp_chmod` | `sftp.chmod` | `netcatty/sftp/chmod` | 改远端权限 | WL | 禁用 | 需审批 | — |
| 22 | `host_get` | `vault.host.get` | `vault/host/get` | 读单个保存的主机 | S | 可用 | 免审批 | — |
| 23 | `vault_hosts_list` | `vault.host.list` | `vault/hosts/list` | 搜索/列出保存的主机 | S | 可用 | 免审批 | — |
| 24 | `vault_hosts_create` | `vault.hosts.create` | `vault/hosts/create` | 批量创建主机 | W | 禁用 | 需审批 | — |
| 25 | `vault_hosts_update` | `vault.host.update` | `vault/hosts/update` | 更新主机字段 | W | 禁用 | 需审批 | — |
| 26 | `vault_hosts_delete` | `vault.host.delete` | `vault/hosts/delete` | 删除主机 | W | 禁用 | 需审批 | — |
| 27 | `vault_hosts_import` | `vault.host.import` | `vault/hosts/import` | 从文本导入主机（ssh_config/CSV 等） | W | 禁用 | 需审批 | — |
| 28 | `host_notes_get` | `vault.host.notes.get` | `vault/host/notes/get` | 读主机备注 | S | 可用 | 免审批 | — |
| 29 | `host_notes_set` | `vault.host.notes.set` | `vault/host/notes/set` | 写主机备注 | W | 禁用 | 需审批 | — |
| 30 | `vault_notes_list` | `vault.note.list` | `vault/notes/list` | 列笔记 | — | 可用 | 免审批 | — |
| 31 | `vault_notes_get` | `vault.note.get` | `vault/notes/get` | 分段/检索读取笔记 | — | 可用 | 免审批 | — |
| 32 | `vault_notes_create` | `vault.note.create` | `vault/notes/create` | 建笔记 | W | 禁用 | 需审批 | — |
| 33 | `vault_notes_update` | `vault.note.update` | `vault/notes/update` | 改笔记 | W | 禁用 | 需审批 | — |
| 34 | `vault_notes_delete` | `vault.note.delete` | `vault/notes/delete` | 删笔记 | W | 禁用 | 需审批 | — |
| 35 | `vault_notes_import` | `vault.note.import` | `vault/notes/import` | 导入笔记文档 | W | 禁用 | 需审批 | — |
| 36 | `vault_identities_list` | `vault.identity.list` | `vault/identities/list` | 列身份（凭据，不含明文） | S | 可用 | 免审批 | — |
| 37 | `vault_proxy_profiles_list` | `vault.proxyProfile.list` | `vault/proxyProfiles/list` | 列代理配置 | S | 可用 | 免审批 | — |
| 38 | `vault_groups_list` | `vault.group.list` | `vault/groups/list` | 列主机分组 | — | 可用 | 免审批 | — |
| 39 | `vault_groups_create` | `vault.group.create` | `vault/groups/create` | 建分组 | W | 禁用 | 需审批 | — |
| 40 | `vault_groups_update` | `vault.group.update` | `vault/groups/update` | 改分组 | W | 禁用 | 需审批 | — |
| 41 | `vault_groups_delete` | `vault.group.delete` | `vault/groups/delete` | 删分组 | W | 禁用 | 需审批 | — |
| 42 | `snippets_list` | `vault.snippets.list` | `vault/snippets/list` | 列代码片段 | — | 可用 | 免审批 | — |
| 43 | `snippets_get` | `vault.snippets.get` | `vault/snippets/get` | 读片段 | — | 可用 | 免审批 | — |
| 44 | `snippets_run` | `vault.snippets.run` | `vault/snippets/run` | 在会话中运行片段 | WL | 禁用 | 需审批 | — |
| 45 | `snippets_create` | `vault.snippets.create` | `vault/snippets/create` | 建片段 | W | 禁用 | 需审批 | — |
| 46 | `snippets_update` | `vault.snippets.update` | `vault/snippets/update` | 改片段 | W | 禁用 | 需审批 | — |
| 47 | `snippets_delete` | `vault.snippets.delete` | `vault/snippets/delete` | 删片段 | W | 禁用 | 需审批 | — |
| 48 | `scripts_list` | `vault.scripts.list` | `vault/scripts/list` | 列脚本 | — | 可用 | 免审批 | — |
| 49 | `scripts_get` | `vault.scripts.get` | `vault/scripts/get` | 读脚本 | — | 可用 | 免审批 | — |
| 50 | `scripts_create` | `vault.scripts.create` | `vault/scripts/create` | 建脚本 | W | 禁用 | 需审批 | — |
| 51 | `scripts_update` | `vault.scripts.update` | `vault/scripts/update` | 改脚本 | W | 禁用 | 需审批 | — |
| 52 | `scripts_delete` | `vault.scripts.delete` | `vault/scripts/delete` | 删脚本 | W | 禁用 | 需审批 | — |
| 53 | `scripts_run` | `vault.scripts.run` | `vault/scripts/run` | 在会话中运行脚本 | WL | 禁用 | 需审批 | — |
| 54 | `scripts_reference` | `vault.scripts.reference` | `vault/scripts/reference` | 脚本 DSL 参考 | — | 可用 | 免审批 | — |
| 55 | `scripts_runs_list` | `vault.scripts.runs.list` | `vault/scripts/runs/list` | 列脚本运行记录 | — | 可用 | 免审批 | — |
| 56 | `scripts_run_stop` | `vault.scripts.run.stop` | `vault/scripts/run/stop` | 停止脚本运行 | W | 禁用 | 需审批 | — |
| 57 | `scripts_run_pause` | `vault.scripts.run.pause` | `vault/scripts/run/pause` | 暂停脚本运行 | W | 禁用 | 需审批 | — |
| 58 | `scripts_run_resume` | `vault.scripts.run.resume` | `vault/scripts/run/resume` | 恢复脚本运行 | W | 禁用 | 需审批 | — |
| 59 | `scripts_targets_set` | `vault.scripts.targets.set` | `vault/scripts/targets/set` | 设置脚本目标主机 | W | 禁用 | 需审批 | — |
| 60 | `host_connect_scripts_list` | `vault.host.connectScripts.list` | `vault/host/connectScripts/list` | 列主机连接后脚本 | — | 可用 | 免审批 | — |
| 61 | `host_connect_scripts_set` | `vault.host.connectScripts.set` | `vault/host/connectScripts/set` | 设置主机连接后脚本 | W | 禁用 | 需审批 | — |
| 62 | `portforward_rules_list` | `portforward.rules.list` | `portforward/rules/list` | 列端口转发规则 | — | 可用 | 免审批 | — |
| 63 | `portforward_tunnels_list` | `portforward.tunnels.list` | `portforward/tunnels/list` | 列活动隧道 | — | 可用 | 免审批 | — |
| 64 | `portforward_rules_create` | `portforward.rules.create` | `portforward/rules/create` | 建转发规则 | W | 禁用 | 需审批 | — |
| 65 | `portforward_rules_update` | `portforward.rules.update` | `portforward/rules/update` | 改转发规则 | W | 禁用 | 需审批 | — |
| 66 | `portforward_rules_duplicate` | `portforward.rules.duplicate` | `portforward/rules/duplicate` | 复制转发规则 | W | 禁用 | 需审批 | — |
| 67 | `portforward_rules_delete` | `portforward.rules.delete` | `portforward/rules/delete` | 删转发规则 | W | 禁用 | 需审批 | — |
| 68 | `portforward_start` | `portforward.start` | `portforward/start` | 启动转发 | WL | 禁用 | 需审批 | — |
| 69 | `portforward_stop` | `portforward.stop` | `portforward/stop` | 停止转发 | W | 禁用 | 需审批 | — |
| 70 | `tool_output_read` | `harness.tool_output.read` | 本地执行 | 按 handleId 读取被外存的大工具输出 | — | 可用 | 免审批 | — |
| 71 | `workspace_get_info` | `harness.workspace.get_info` | 本地执行 | 当前工作区与会话概览 | — | 可用 | 免审批 | — |
| 72 | `workspace_get_session_info` | `harness.workspace.get_session_info` | 本地执行 | 单个会话详情 | — | 可用 | 免审批 | — |
| 73 | `terminal_read_context` | `harness.terminal.read_context` | `netcatty/readContext` | 只读读取终端屏幕/回滚缓冲的一段 | — | 可用 | 免审批 | — |
| 74 | `remote_desktop_read_screen` | `harness.remote_desktop.read_screen` | `netcatty/readRemoteScreen` | 截取 VNC/RDP 画面（图像） | S | 可用 | 免审批 | 仅作用域含 VNC/RDP 会话 |
| 75 | `remote_desktop_act` | `harness.remote_desktop.act` | 本地执行 | 向 VNC/RDP 发送鼠标键盘动作 | W | 禁用 | 需审批 | 仅作用域含 VNC/RDP 会话 |
| 76 | `web_search` | `harness.web.search` | 本地执行 | 联网搜索 | — | 可用 | 免审批 | 仅 webSearchConfig 就绪 |
| 77 | `url_fetch` | `harness.url.fetch` | 本地执行 | 抓取 https 网页文本 | — | 可用 | 免审批 | — |

全部 77 个均为内置 Catty Agent 工具，属于移植范围；在 Metcatty 中能否实现见 §5。

### 1.4 范围外（只列名称）

| 名称 | 原因 |
|---|---|
| `terminal_execute_bulk`、`terminal_start_bulk`、`terminal_poll_bulk`、`terminal_stop_bulk` | 仅 MCP，`CATTY_CAPABILITY_DENYLIST` 排除【源码】electron/capabilities/codegen/toolSurfaces.cjs:99-111 |
| `meta.status`、`session.cancel`、`session.resume`、`session.get` | CLI/meta 能力，同上 denylist |
| `host_open` | 仅全局 Agent（globalAgentToolSpecs.json） |
| 插件工具（名称为 `qualifiedName`，描述前缀 `[插件名]`） | 插件 AI 工具，动态注册【源码】infrastructure/ai/harness/capabilityTools.ts:1410-1463,1533-1548 |
| 外部 MCP 服务器工具、外部 Agent（Claude Code / Codex / CodeBuddy / Copilot 等 SDK Agent）的自带工具 | 外部 Agent 与外部 MCP |


## 2. 工具完整定义

### 2.0 通用约定（所有工具适用）

1. **Schema 生成**：`buildZodObject(spec.inputShape)`：`type==='number'` → `z.number()`，否则 `z.string()`；`description` 用 `.describe()`；`optional` → `.optional()`。下文 JSON Schema 由本文档按此规则从 `cattyToolSpecs.json` 机械导出（`type/properties/required/additionalProperties:false`）。AI SDK（`ai@^7`，`zod@^4.3.6`）实际序列化时是否附带 `$schema` 等键【未确认】（仓库未安装 node_modules，无法运行确认）。【源码】infrastructure/ai/harness/capabilityTools.ts:128-138；package.json:119,162
2. **执行包裹**（`createCatalogTool.execute`）顺序：① 计算会话队列键并 `reserveSessionSlot`；② `abortSignal.aborted` → `{ error: 'Tool call cancelled before it could start.' }`；③ `await slot.ready`；④ `assertModelPrivacySession`；⑤ 按 capability 分派（`terminal.execute` 专用分支 / harness 本地执行 / RPC `bridge.aiCapability(rpcMethod, args, chatSessionId)`）；⑥ 结果裁剪；⑦ `toolOutputStore.flush` + `resolveRestartPersistenceNotices`；⑧ `finally slot.release()`。【源码】infrastructure/ai/harness/capabilityTools.ts:921-1280
3. **RPC 失败形状**：bridge 不存在 → `{ error: 'Capability bridge is unavailable in this environment.' }`；返回 `{ok:false,error}` → 统一改写为 `{ error: <error> || 'Capability call failed.' }`；无 rpcMethod → `{ error: 'Capability "<id>" has no RPC binding.' }`。【源码】capabilityTools.ts:145-159,1062-1064
4. **返回给模型的文本**：`execute` 返回 JS 对象，由 AI SDK 作为 tool-result（JSON）交给 provider 适配层序列化为文本；只有 `remote_desktop_*` 自定义了 `toModelOutput`（图像）。因此模型看到的是**结果对象的 JSON 文本**。【源码】capabilityTools.ts:1283-1286；具体的 JSON→文本序列化在各 provider 适配层，见附录 B（spec-appendix-protocols.md）。
5. **通用裁剪** `fitCapabilityResultForModel` → `fitLargeToolResultForModel`：递归遍历结果对象，对**每个字符串字段**：先 `redactSecretsForModel`；`terminal.*` 与 `harness.terminal.read_context` 额外先跑 `compressVerboseText`；长度超过 `maxStringChars` 时用 `truncateTextWithHeadAndTail` 截断并把原文存入 ToolOutputStore，追加：
   `\n\n[tool output handle: capability=<capabilityId> field=<字段路径> chars=<原长度> truncated for model context handleId=<id> restartPersistence=unavailable (read before closing the app)]`。
   `maxStringChars` = 设置项“工具输出上限”（Catty 驱动总会传入，`normalizeAiToolOutputMaxChars`，默认 24 000，范围 2 000–200 000）；模块内兜底 8 000。`tool_output_read` 与 `remote_desktop_*` 不走此裁剪。【源码】capabilityTools.ts:199-238；infrastructure/ai/harness/toolResultFitting.ts:5-140；infrastructure/ai/harness/turnDrivers/cattyTurnDriver.ts:228；domain/aiToolOutputLimit.ts:11-38
6. **`compressVerboseText`**：去 ANSI；`\r\n`→`\n`；折叠 `\r` 重绘帧；删除除 `\t\n\r` 外的控制字符；≥500 字符的类 base64 串替换为 `[base64-like payload omitted: N chars]`；4 个以上连续空行压到 3 个；单行 >2 000 字符改为“头 960 + `[... long line shortened: N chars ...]` + 尾 960”；同一行连续重复超过 2 次的部分丢弃。【源码】infrastructure/ai/requestPayloadCompression.ts:6-13,42-92
7. **`truncateTextWithHeadAndTail(value, max)`**：marker 为 `\n\n[... output truncated for request size ...]\n\n`；预算 `budget = max - marker.length`；默认头 `max(800, floor(budget*0.2))`，尾 = 剩余；结果 = `head.trimEnd() + marker + tail.trimStart()`。即**保留约 20% 头、80% 尾**。【源码】infrastructure/ai/requestPayloadCompression.ts:94-135
8. **会话串行化**：见 §3.6。**审批/observer**：见 §1.3 与附录 D（安全）。

### 2.1 会话与环境

#### `get_environment`

- capabilityId `session.environment`；RPC `netcatty/getContext`；localExecution=false
- policy：write=false, sensitiveRead=false, longRunning=false, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
List scoped terminal sessions available to the agent. Call this first for any task involving a live Netcatty terminal, remote server, SSH session, SFTP path, or terminal tab. Select the target by label or hostname, then pass its sessionId to terminal and SFTP tools. Call it again after the user opens, closes, or renames a session.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {},
  "additionalProperties": false
}
```

- **返回**（主进程 `handleGetContext`）：
  `{ environment:'netcatty-terminal', description:<长指引文本>, hosts:[{sessionId, hostname, label, os, username, protocol, shellType, deviceType, connected, hostId, hostChain, activePortForwards}], hostCount, activePortForwardTunnels, tools:<toolHints> }`；作用域为空时 `{ environment, description:'No hosts are available in the current scope.', hosts:[], hostCount:0, tools }`。`description` 原文要点：多会话终端管理器；serial（shellType raw）原样发送；`connected:false` 的会话仍在作用域内、SSH 自动重连保持同一 sessionId；network 设备（deviceType network）不包装、无退出码。【源码】electron/bridges/mcpServerBridge.cjs:2940-3072
- **示例**：`{"environment":"netcatty-terminal","hosts":[{"sessionId":"s-1","hostname":"10.0.0.5","label":"web-1","os":"linux","username":"root","protocol":"ssh","shellType":"posix","deviceType":"","connected":true,"hostId":"h-9","hostChain":[],"activePortForwards":[]}],"hostCount":1,...}`
- **去重**：指纹 `get_environment:hash(chatSessionId, workspaceId, sessions.length)`；同一聊天再次调用且会话数未变时返回字符串 `[cached] same as turn <N> for get_environment`（§4.2）。【源码】capabilityTools.ts:1178-1195
- **截断**：§2.0-5。**超时**：RPC 默认 30 s（非 longRunning）。【源码】electron/capabilities/constants.cjs:38-44；electron/capabilities/rpcTimeouts.cjs:28-70
- **错误**：`chatSessionId or scopedSessionIds is required.`（抛出）。

#### `list_attachments`

- capabilityId `attachment.list`；RPC `netcatty/listAttachments`；localExecution=false
- policy：write=false, sensitiveRead=false, longRunning=false, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
List user-attached files in the current AI chat scope.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {},
  "additionalProperties": false
}
```

- **返回/错误**：主进程 `handleListAttachments` 列出当前聊天作用域内的附件元数据；具体字段【未确认】（未逐行阅读）。【源码】electron/bridges/mcpServerBridge.cjs:1151

#### `read_attachment`

- capabilityId `attachment.read`；RPC `netcatty/readAttachment`；localExecution=false
- policy：write=false, sensitiveRead=true, longRunning=false, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
Read a user-attached file from the current AI chat scope.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "filePath": {
      "type": "string",
      "description": "Exact local attachment path."
    },
    "filename": {
      "type": "string",
      "description": "Attachment filename from list_attachments."
    }
  },
  "additionalProperties": false
}
```

- **返回/错误**：主进程 `handleReadAttachment` 按 `filePath` 或 `filename` 读取附件文本；字段与大小上限【未确认】。结果字符串按 §2.0-5 裁剪。【源码】electron/bridges/mcpServerBridge.cjs:1200

#### `session_reconnect`

- capabilityId `session.reconnect`；RPC `session/reconnect`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Request reconnect of a disconnected session in the current scope, preserving its tab and workspace. Does not restart connected sessions or replay commands. Returns acknowledgement, not shell readiness. Recovery is limited to three attempts with 2/5 second backoff in a 120 second incident; inspect authentication or exhausted recovery instead of retrying indefinitely.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "sessionId": {
      "type": "string",
      "description": "An existing disconnected terminal session ID in the current granted scope."
    }
  },
  "required": [
    "sessionId"
  ],
  "additionalProperties": false
}
```

- **返回/错误**：由 `electron/capabilities/services/sessionRecoveryService.cjs` 处理（重连断开的会话，sessionId 不变）；结果字段【未确认】。write 工具，confirm 模式需审批；observer 禁用。

#### `session_recover`

- capabilityId `session.recover`；RPC `session/recover`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Inspect and recover a scoped disconnected session in place. Automatically applies bounded reconnect/backoff for up to 20 seconds per call and reports ready only once the transport is restored (still-offline budgets return pending); shellReady is advisory (true/false/null) and, when unconfirmed, nextAction "inspect_shell" asks you to verify the prompt before typing. Stops for authentication, busy jobs, cancellation or unavailable state. Never creates tabs or executes/replays commands.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "sessionId": {
      "type": "string",
      "description": "The existing terminal session ID in the current granted scope. Recovery preserves this session and never replays commands."
    }
  },
  "required": [
    "sessionId"
  ],
  "additionalProperties": false
}
```

- **返回/错误**：同上服务，用于“会话卡住/等待输入/忙”的恢复（`waitingForInput`/`busy` 状态，见 shellReadinessState 注释引用 sessionRecoveryService.cjs:55-56,101-102）；结果字段【未确认】。

#### `session_close`

- capabilityId `session.close`；RPC `session/close`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=true, bypassesObserverBlock=true, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
Close a terminal session previously opened by host_open in the current AI scope.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "sessionId": {
      "type": "string",
      "description": "The session ID returned by host_open."
    }
  },
  "required": [
    "sessionId"
  ],
  "additionalProperties": false
}
```

- **返回/错误**：关闭会话；spec 中 `bypassesApproval=true`、`bypassesObserverBlock=true`，因此 confirm 模式免审批、observer 模式也可用。结果字段【未确认】。

### 2.2 终端

#### `terminal_execute`

- capabilityId `terminal.execute`；RPC `netcatty/exec`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=true, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Execute a short command in a terminal session and wait for completion. Use this instead of the local shell when the command is intended for a Netcatty terminal or remote host. Call get_environment first to resolve the sessionId. Use only for commands expected to finish within about 60 seconds. For long-running commands use terminal_start and terminal_poll. Commands run in an isolated subshell of the visible terminal: the user sees the output live, but shell state such as cd, export, or set does not persist between calls — use absolute paths or combine cd with the command (cd /path && cmd). If the shell prompt cannot be recognized while the connection is alive and no busy signal is present, the command is NOT sent and the tool returns SHELL_READINESS_UNKNOWN (a recoverable, non-terminal result, not a failed command): do not blind-type into a possible password prompt — inspect the terminal read-only with get_environment or terminal_read_context, re-check readiness after the user presses Enter, reuse another idle session, or ask the user to confirm the prompt before retrying.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "sessionId": {
      "type": "string",
      "description": "The terminal session ID to execute on."
    },
    "command": {
      "type": "string",
      "description": "The shell command to execute in the target session."
    }
  },
  "required": [
    "sessionId",
    "command"
  ],
  "additionalProperties": false
}
```

- **执行链路**：`createCatalogTool`（terminal.execute 专用分支）→ `executeTerminalExecute`（渲染端校验）→ `bridge.aiExec` → IPC `netcatty:ai:exec`（`cattyExecHandlers.cjs`，会话互斥 + 提示符预热）→ `terminalWorkerManager.request('netcatty:ai:exec')` → worker `handleWorkerAiExec` → `execViaPty`/`execViaRawPty`/`execViaChannel`（§3）。【源码】capabilityTools.ts:947-1038；infrastructure/ai/shared/toolExecutors.ts:66-129；electron/bridges/aiBridge/cattyExecHandlers.cjs:60-140；electron/terminalWorker/aiExec.cjs:138-328
- **返回（成功/命令非 0 退出）**：`{ stdout, stderr, exitCode, command, sessionId }`。PTY 路径 stdout 与 stderr 合并在 `stdout`，`stderr` 恒为 `""`；只有 SSH exec 通道回退路径分开。`exitCode`：普通会话缺失时为 `-1`；network 设备/serial 为 `null`（厂商 CLI 无退出码）。【源码】toolExecutors.ts:117-128；ptyExec.cjs:610-632
- **示例**：
  `{"stdout":"Filesystem  Size  Used Avail Use% Mounted on\n/dev/sda1   40G   12G   26G  32% /","stderr":"","exitCode":0,"command":"df -h /","sessionId":"s-1"}`
- **返回（执行失败且有部分输出）**：`{ error:<裁剪后的错误文本>, stdout, stderr, exitCode, command, sessionId }`；**无输出的失败**：`{ error }`。【源码】capabilityTools.ts:1000-1022
- **返回（SHELL_READINESS_UNKNOWN，命令未发送）**：故意不带 `error`/`ok:false`，以免被当成失败：`{ content:[{ type:'text', text:<SHELL_READINESS_UNKNOWN_MESSAGE> }], code:'SHELL_READINESS_UNKNOWN' }`。且不写入已完成写入去重。【源码】capabilityTools.ts:973-999
- **压缩后重放**：同一 `(chatSessionId, sessionId, command)` 在请求压缩重试时已执行过 → 不再执行，返回 `{ ...原结果, replayedCompletedResult:true, note:'The command already executed before request compaction; its recorded result was replayed and the command was not executed again.' }`。【源码】capabilityTools.ts:949-963；infrastructure/ai/harness/toolResultDedup.ts:37-71,113
- **截断/压缩**（`fitTerminalExecuteResultForModel`）：stdout、stderr 各自 `redact → compressVerboseText → truncateTextWithHeadAndTail`；上限 stdout = 设置值（默认 24 000），stderr = `min(设置值, max(2 000, floor(设置值/2)))`（默认 12 000）。任一被截断时整段原文 `command: …\n\nstdout:\n…\n\nstderr:\n…` 存入 ToolOutputStore，并在 stdout（及非空 stderr）末尾追加：
  `\n\n[output handle: session=<sessionId> command=<command> stdout=<原长> chars truncated for model context handleId=<id> restartPersistence=unavailable (read before closing the app)]`。
  另外 PTY 捕获层本身只保留最后 1 MiB 字符（`DEFAULT_FOREGROUND_PTY_CAPTURE_CHARS`），exec 通道硬上限 1 MiB 字节。【源码】infrastructure/ai/harness/terminalCompression.ts:9-116；ptyExec.cjs:36,132-134,1117-1126
- **超时**：`commandTimeoutMs` 取设置（默认 60 000 ms）。Catty 路径是**无输出超时**（每收到一块输出就重置），超时发送 Ctrl+C 并返回 `Command timed out after <N>s without output`；起始哨兵未在 timeoutMs 内出现 → `Command startup timed out — start marker never arrived`；就绪等待最多 30 s；“墙钟超时”仅 MCP 路径启用（`enforceWallTimeout`），文案 `Command timed out (<N>s)`。RPC 层：longRunning 工具 = `max(30s, 操作 60s + 5s)`，confirm 模式再加审批 110 s。【源码】ptyExec.cjs:208-279,1024-1060；electron/capabilities/rpcTimeouts.cjs:28-70；electron/capabilities/constants.cjs:38-44
- **错误文案原文**（按出现层次）：
  - 渲染端：`Missing sessionId or command`；`Session "<id>" is not in the current scope. Available sessions: <ids>`；`Observer mode: command execution is disabled. Switch to Confirm or Auto mode to execute commands.`；`Command blocked by safety policy. Matched pattern: <p>`（toolExecutors.ts:73-98）
  - IPC/主进程：`Unauthorized IPC sender`；`Execution blocked: permission mode is 'observer'`；`Session already has another command request awaiting approval or startup. Wait for it to finish before starting a new command.`（mcpServerBridge.cjs:2860）
  - worker：`Session not found`；`Session already has a long-running command in progress. Wait for it to finish or stop it before starting another command.`；`Remote desktop (VNC|RDP) sessions do not support terminal command execution.`；`AI execution is not supported for this local shell executable. Configure the local terminal to use bash/zsh/sh, fish, PowerShell/pwsh, or cmd.exe.`；`Command blocked by safety policy. Pattern: <p>`；`Network device session has no writable PTY stream for command execution`；`No terminal stream or SSH client available for this session`；`Serial file transfer is already in progress`；`AI privacy session is unavailable or its settings changed; start a new chat`（aiExec.cjs:46,121-319）
  - PTY 执行：`Shell prompt is not ready (startup, busy program, pending input, or unrecognized prompt); no command was sent`（code `SHELL_NOT_READY`）；`SHELL_READINESS_UNKNOWN_MESSAGE`（原文见 §3.3）；`Terminal is still waiting for the shell prompt after the previous command`（code `SHELL_PROMPT_PENDING`，抛出）；`Could not inspect shell prompt; no command was sent`；`Shell prompt changed while checking authorization; no command was sent`；`Execution authorization timed out; no command was sent`（code `EXECUTION_NOT_AUTHORIZED`）；`Cancelled`；`Cancelled (forced — process may still be running)`；`Stream closed unexpectedly`；`Process exited`；`Stream error: <msg>`；`Terminal input timed out waiting for drain`；`Terminal input failed: <msg>`（ptyExec.cjs:104-1060）
  - exec 通道：`Command timed out (<N>s) while opening SSH exec channel`；`Failed to create exec stream`；`Command output exceeded the 1048576 byte limit`；`Command timed out (<N>s)`；`Command terminated unexpectedly (connection lost or signal)`（ptyExec.cjs:1117-1310）
  - 包裹层：`Tool call cancelled before it could start.`

#### `terminal_start`

- capabilityId `terminal.start`；RPC `netcatty/jobStart`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=true, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Start a long-running command in a terminal session. Use this instead of the local shell for long-running commands on a Netcatty terminal or remote host. Call get_environment first to resolve the sessionId. Prefer for builds, scans, log-following, or anything likely to exceed about 2 minutes. Shell state such as cd or export does not persist between calls — combine cd with the command.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "sessionId": {
      "type": "string",
      "description": "The terminal session ID to start a long-running command on."
    },
    "command": {
      "type": "string",
      "description": "The command to start in the target session."
    }
  },
  "required": [
    "sessionId",
    "command"
  ],
  "additionalProperties": false
}
```

- **返回**：`{ ok:true, jobId:'job_<base36时间>_<12hex>', sessionId, command, status:'running', startedAt, outputMode:'foreground-mirrored', recommendedPollIntervalMs:30000 }`（输出同时在用户终端可见）。【源码】electron/terminalWorker/aiExec.cjs:96-98,591-601
- **示例**：`{"ok":true,"jobId":"job_m3k2a1_9f0c1d2e3a4b","sessionId":"s-1","command":"apt-get update","status":"running","startedAt":1765260000000,"outputMode":"foreground-mirrored","recommendedPollIntervalMs":30000}`
- **约束**：每会话同时只能有一个后台作业（`activeSessionJobs`），作业运行期间该会话的 `terminal_execute` 也会被拒；作业整体超时 `max(设置值, 1 小时)`；起始哨兵等待固定 30 s；输出缓冲上限 256 KiB 字符（保留尾部，`outputBaseOffset` 前移）；完成后保留 10 分钟。【源码】aiExec.cjs:42-45,121-127,495-498；backgroundJobOutput.cjs:3-5；ptyExec.cjs:260-279
- **压缩后重放**：同 `(chatSessionId, sessionId, command)` → `{ ...原结果, replayedCompletedResult:true, note:'The background command already started before request compaction; its recorded job was replayed and no second job was created.' }`。【源码】capabilityTools.ts:1066-1084,1262-1269
- **错误**：`sessionId and command are required`；`Invalid command`；`Session not found`；`Background execution currently supports shell-backed PTY sessions only.`；`Background execution requires a writable PTY-backed terminal session.`；本地 shell 不支持、远程桌面、安全策略、会话忙（同 terminal_execute）；`Cancelled`（附 jobId、status:'cancelled'）。【源码】aiExec.cjs:349-492

#### `terminal_poll`

- capabilityId `terminal.poll`；RPC `netcatty/jobPoll`；localExecution=false
- policy：write=false, sensitiveRead=false, longRunning=false, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
Poll incremental output from a long-running terminal job. Wait at least about 30 seconds between polls unless output justifies checking sooner.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "jobId": {
      "type": "string",
      "description": "The background job ID returned by terminal_start."
    },
    "offset": {
      "type": "number",
      "description": "Character offset from a previous poll (default 0)."
    }
  },
  "required": [
    "jobId"
  ],
  "additionalProperties": false
}
```

- **返回**（`serializeBackgroundJob`）：`{ ok:true, jobId, sessionId, command, status:'running'|'stopping'|'completed'|'failed'|'cancelled', completed, exitCode, error, code?, startedAt, updatedAt, output, nextOffset, totalOutputChars, outputBaseOffset, outputTruncated, recommendedPollIntervalMs:30000 }`。`output` 为从 `offset` 起的增量文本，已折叠 `\r` 进度条重绘；`nextOffset` 单调递增，下次轮询传回。非 0 退出 → `status:'failed'`、`error:'Command exited with code <N>'`。【源码】electron/bridges/ai/backgroundJobOutput.cjs:108-181；aiExec.cjs:556-588
- **示例**：`{"ok":true,"jobId":"job_…","status":"running","completed":false,"exitCode":null,"error":null,"output":"Get:1 http://… InRelease\n","nextOffset":812,"totalOutputChars":812,"outputBaseOffset":0,"outputTruncated":false,"recommendedPollIntervalMs":30000,…}`
- **流式监控命令限流**：命令匹配 `watch`、`tail/journalctl … -f|--follow`、`kubectl … logs -f`、`docker [compose] logs -f` 时启用令牌桶：突发 10、每 2 s 回填 1；单行截到 500 字符、每批 3 000 字符；无令牌时输出替换为 `[monitor batch suppressed by rate limit; suppressed=<n>]`；持续过载 30 s 自动调用 `netcatty/jobStop`，输出替换为 `[monitor stop requested after sustained overload; <n> batches were suppressed. Narrow the command with grep/awk before restarting it.]`（停止失败时为 `[automatic monitor stop failed after sustained overload; …]`）；批次被截短时原文外存并追加 `[monitor batch archived before shortening: rawChars=<n> handleId=<id>]` 三行提示。【源码】infrastructure/ai/harness/terminalMonitorGuard.ts:4-130；capabilityTools.ts:240-265,1104-1154
- **去重**：指纹含 `(jobId, outputBaseOffset, nextOffset, status, hash(output))`，完全相同的轮询返回 `[cached] same as turn <N> for terminal_poll`。随后按 §2.0-5 裁剪。【源码】capabilityTools.ts:1155-1175
- **错误**：`jobId is required`；`Background job not found`（作业不存在、已过 10 分钟保留期或属于其他聊天）。【源码】aiExec.cjs:604-612

#### `terminal_stop`

- capabilityId `terminal.stop`；RPC `netcatty/jobStop`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=true, bypassesObserverBlock=true, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
Stop a long-running terminal job.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "jobId": {
      "type": "string",
      "description": "The background job ID returned by terminal_start."
    }
  },
  "required": [
    "jobId"
  ],
  "additionalProperties": false
}
```

- **返回**：与 `terminal_poll` 相同的作业快照（offset 0）；运行中作业被置为 `status:'stopping'`、`error:'Cancellation requested'`，之后轮询可见 `cancelled`。停止机制：向 PTY 写 `\x03`，150 ms 后补发一次，每 5 s 重发，30 s 后强制结束（`Cancelled (forced — process may still be running)`）。【源码】aiExec.cjs:614-632；ptyExec.cjs:345-395
- **错误**：`jobId is required`；`Background job not found`；cancel 抛错时 `{ok:false,error:<msg>}`。observer 模式也可用（bypassesObserverBlock）。

### 2.3 SFTP

#### `sftp_list`

- capabilityId `sftp.list`；RPC `netcatty/sftp/list`；localExecution=false
- policy：write=false, sensitiveRead=true, longRunning=true, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
List a remote directory over the session file backend (SFTP or SCP-mode).
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "sessionId": {
      "type": "string",
      "description": "SFTP session ID."
    },
    "path": {
      "type": "string",
      "description": "Remote directory path."
    }
  },
  "required": [
    "sessionId",
    "path"
  ],
  "additionalProperties": false
}
```

- **返回/错误**：主进程 SFTP 能力处理（RPC 见上；处理函数位置【未确认】，能力定义在 electron/capabilities/catalog/sftp.cjs）。结果 JSON 的字符串字段按 §2.0-5 裁剪（默认 24 000）。longRunning → RPC 超时同 terminal_execute 的计算方式（§2.2）。具体返回字段【未确认】。

#### `sftp_read_file`

- capabilityId `sftp.read`；RPC `netcatty/sftp/read`；localExecution=false
- policy：write=false, sensitiveRead=true, longRunning=true, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
Read a remote file over the session file backend (SFTP or SCP-mode).
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "sessionId": {
      "type": "string",
      "description": "SFTP session ID."
    },
    "path": {
      "type": "string",
      "description": "Remote file path to read."
    }
  },
  "required": [
    "sessionId",
    "path"
  ],
  "additionalProperties": false
}
```

- **特殊处理**（capabilityTools.ts 中 `capabilityId` 同时含 `sftp` 与 `read` 的分支）：上限 `sftpMaxChars = 设置值 ?? 24 000`（`MAX_LIVE_SFTP_READ_CHARS`）。
  - 去重：指纹 `(sessionId, path)`，同一聊天重复读取同一文件返回 `[cached] same as turn <N> for sftp_read_file`。
  - `content` 超过上限 → 整文件外存，返回 `{ ok:true, path, preview:<handle 预览>, totalChars, handleId, note:'Full file content is available only until the app closes. Use tool_output_read now.' }`。
  - 否则按 §2.0-5 裁剪后原样返回。【源码】capabilityTools.ts:197,1197-1251
- **示例**：`{"ok":true,"path":"/etc/nginx/nginx.conf","preview":"user www-data;\nworker_processes auto;…","totalChars":58231,"handleId":"to_…","note":"Full file content is available only until the app closes. Use tool_output_read now."}`
- 主进程返回的其余字段与错误文案【未确认】。

#### `sftp_write_file`

- capabilityId `sftp.write`；RPC `netcatty/sftp/write`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=true, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Write a remote file over the session file backend (SFTP or SCP-mode).
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "sessionId": {
      "type": "string",
      "description": "SFTP session ID."
    },
    "path": {
      "type": "string",
      "description": "Remote file path to write."
    },
    "content": {
      "type": "string",
      "description": "File content to write."
    }
  },
  "required": [
    "sessionId",
    "path",
    "content"
  ],
  "additionalProperties": false
}
```

- **返回/错误**：主进程 SFTP 能力处理（RPC 见上；处理函数位置【未确认】，能力定义在 electron/capabilities/catalog/sftp.cjs）。结果 JSON 的字符串字段按 §2.0-5 裁剪（默认 24 000）。longRunning → RPC 超时同 terminal_execute 的计算方式（§2.2）。具体返回字段【未确认】。 write 工具：confirm 模式需审批，observer 禁用。

#### `sftp_download`

- capabilityId `sftp.download`；RPC `netcatty/sftp/download`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=true, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Download a remote file to a local path.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "sessionId": {
      "type": "string",
      "description": "SFTP session ID."
    },
    "remotePath": {
      "type": "string",
      "description": "Remote file path to download."
    },
    "localPath": {
      "type": "string",
      "description": "Local destination path."
    }
  },
  "required": [
    "sessionId",
    "remotePath",
    "localPath"
  ],
  "additionalProperties": false
}
```

- **返回/错误**：主进程 SFTP 能力处理（RPC 见上；处理函数位置【未确认】，能力定义在 electron/capabilities/catalog/sftp.cjs）。结果 JSON 的字符串字段按 §2.0-5 裁剪（默认 24 000）。longRunning → RPC 超时同 terminal_execute 的计算方式（§2.2）。具体返回字段【未确认】。

#### `sftp_upload`

- capabilityId `sftp.upload`；RPC `netcatty/sftp/upload`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=true, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Upload a local file to a remote path.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "sessionId": {
      "type": "string",
      "description": "SFTP session ID."
    },
    "localPath": {
      "type": "string",
      "description": "Local file path to upload."
    },
    "remotePath": {
      "type": "string",
      "description": "Remote destination path."
    }
  },
  "required": [
    "sessionId",
    "localPath",
    "remotePath"
  ],
  "additionalProperties": false
}
```

- **返回/错误**：主进程 SFTP 能力处理（RPC 见上；处理函数位置【未确认】，能力定义在 electron/capabilities/catalog/sftp.cjs）。结果 JSON 的字符串字段按 §2.0-5 裁剪（默认 24 000）。longRunning → RPC 超时同 terminal_execute 的计算方式（§2.2）。具体返回字段【未确认】。

#### `sftp_stat`

- capabilityId `sftp.stat`；RPC `netcatty/sftp/stat`；localExecution=false
- policy：write=false, sensitiveRead=true, longRunning=true, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
Get remote file metadata over the session file backend (SFTP or SCP-mode).
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "sessionId": {
      "type": "string",
      "description": "SFTP session ID."
    },
    "path": {
      "type": "string",
      "description": "Remote path to stat."
    }
  },
  "required": [
    "sessionId",
    "path"
  ],
  "additionalProperties": false
}
```

- **返回/错误**：主进程 SFTP 能力处理（RPC 见上；处理函数位置【未确认】，能力定义在 electron/capabilities/catalog/sftp.cjs）。结果 JSON 的字符串字段按 §2.0-5 裁剪（默认 24 000）。longRunning → RPC 超时同 terminal_execute 的计算方式（§2.2）。具体返回字段【未确认】。

#### `sftp_home`

- capabilityId `sftp.home`；RPC `netcatty/sftp/home`；localExecution=false
- policy：write=false, sensitiveRead=true, longRunning=true, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
Get the remote home directory for a session.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "sessionId": {
      "type": "string",
      "description": "SFTP session ID."
    }
  },
  "required": [
    "sessionId"
  ],
  "additionalProperties": false
}
```

- **返回/错误**：主进程 SFTP 能力处理（RPC 见上；处理函数位置【未确认】，能力定义在 electron/capabilities/catalog/sftp.cjs）。结果 JSON 的字符串字段按 §2.0-5 裁剪（默认 24 000）。longRunning → RPC 超时同 terminal_execute 的计算方式（§2.2）。具体返回字段【未确认】。

#### `sftp_mkdir`

- capabilityId `sftp.mkdir`；RPC `netcatty/sftp/mkdir`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=true, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Create a remote directory over the session file backend (SFTP or SCP-mode).
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "sessionId": {
      "type": "string",
      "description": "SFTP session ID."
    },
    "path": {
      "type": "string",
      "description": "Remote directory path to create."
    }
  },
  "required": [
    "sessionId",
    "path"
  ],
  "additionalProperties": false
}
```

- **返回/错误**：主进程 SFTP 能力处理（RPC 见上；处理函数位置【未确认】，能力定义在 electron/capabilities/catalog/sftp.cjs）。结果 JSON 的字符串字段按 §2.0-5 裁剪（默认 24 000）。longRunning → RPC 超时同 terminal_execute 的计算方式（§2.2）。具体返回字段【未确认】。

#### `sftp_delete`

- capabilityId `sftp.delete`；RPC `netcatty/sftp/delete`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=true, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Delete a remote file or directory over the session file backend (SFTP or SCP-mode).
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "sessionId": {
      "type": "string",
      "description": "SFTP session ID."
    },
    "path": {
      "type": "string",
      "description": "Remote file or directory path to delete."
    }
  },
  "required": [
    "sessionId",
    "path"
  ],
  "additionalProperties": false
}
```

- **返回/错误**：主进程 SFTP 能力处理（RPC 见上；处理函数位置【未确认】，能力定义在 electron/capabilities/catalog/sftp.cjs）。结果 JSON 的字符串字段按 §2.0-5 裁剪（默认 24 000）。longRunning → RPC 超时同 terminal_execute 的计算方式（§2.2）。具体返回字段【未确认】。

#### `sftp_rename`

- capabilityId `sftp.rename`；RPC `netcatty/sftp/rename`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=true, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Rename a remote file or directory over the session file backend (SFTP or SCP-mode).
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "sessionId": {
      "type": "string",
      "description": "SFTP session ID."
    },
    "oldPath": {
      "type": "string",
      "description": "Current remote path."
    },
    "newPath": {
      "type": "string",
      "description": "New remote path."
    }
  },
  "required": [
    "sessionId",
    "oldPath",
    "newPath"
  ],
  "additionalProperties": false
}
```

- **返回/错误**：主进程 SFTP 能力处理（RPC 见上；处理函数位置【未确认】，能力定义在 electron/capabilities/catalog/sftp.cjs）。结果 JSON 的字符串字段按 §2.0-5 裁剪（默认 24 000）。longRunning → RPC 超时同 terminal_execute 的计算方式（§2.2）。具体返回字段【未确认】。

#### `sftp_chmod`

- capabilityId `sftp.chmod`；RPC `netcatty/sftp/chmod`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=true, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Change remote file permissions over the session file backend (SFTP or SCP-mode).
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "sessionId": {
      "type": "string",
      "description": "SFTP session ID."
    },
    "path": {
      "type": "string",
      "description": "Remote file path."
    },
    "mode": {
      "type": "string",
      "description": "Octal permission mode (e.g. 755)."
    }
  },
  "required": [
    "sessionId",
    "path",
    "mode"
  ],
  "additionalProperties": false
}
```

- **返回/错误**：主进程 SFTP 能力处理（RPC 见上；处理函数位置【未确认】，能力定义在 electron/capabilities/catalog/sftp.cjs）。结果 JSON 的字符串字段按 §2.0-5 裁剪（默认 24 000）。longRunning → RPC 超时同 terminal_execute 的计算方式（§2.2）。具体返回字段【未确认】。

### 2.4 Vault：主机、备注、笔记、身份、代理、分组

#### `host_get`

- capabilityId `vault.host.get`；RPC `vault/host/get`；localExecution=false
- policy：write=false, sensitiveRead=true, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
Get host metadata from the vault.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "hostId": {
      "type": "string",
      "description": "Vault host ID."
    }
  },
  "required": [
    "hostId"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `vault_hosts_list`

- capabilityId `vault.host.list`；RPC `vault/hosts/list`；localExecution=false
- policy：write=false, sensitiveRead=true, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
List saved hosts in the vault (metadata only — no passwords or keys). Use when the user names a saved Netcatty host but get_environment has no matching live session. Resolve the hostId here, call host_open, then call get_environment to obtain the new sessionId. Use query with the host name the user gave, or group, to narrow the list instead of returning every host.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "query": {
      "type": "string",
      "description": "Optional case-insensitive search text. Every space-separated word must match the label, hostname, username, or tags. Does not search group."
    },
    "group": {
      "type": "string",
      "description": "Optional group path (e.g. prod). Includes subgroups: prod matches prod/web but not production. Case-sensitive."
    }
  },
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `vault_hosts_create`

- capabilityId `vault.hosts.create`；RPC `vault/hosts/create`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Create vault hosts from structured host objects. Use when the user wants to add/create a host (Vault → Hosts). NOT for Vault → Notes sidebar documentation. Use when the user wants to add/create a host in Vault → Hosts (创建主机、SSH 连接凭据). NOT for Vault → Notes sidebar docs. Put SSH password in password, or a local private-key file path in keyPath. If that key is encrypted and the user supplied its passphrase, put it in passphrase so later connections do not prompt. Put long remarks/admin tables in host notes. Never fall back to vault_notes_create if this fails.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "hosts": {
      "type": "string",
      "description": "JSON array of host objects you extracted from the user's text. Each object: hostname (required; host/ip aliases accepted), label (name alias accepted), port, username, password, keyPath or keypath (local private-key file path), passphrase (saved passphrase for that key path), group, tags (array or comma-separated string), notes (Host Details remarks — NOT Vault sidebar Notes), protocol (ssh|telnet|local), os (linux|windows|macos)."
    },
    "dryRun": {
      "type": "string",
      "description": "Set to true to validate and preview without writing to the vault."
    },
    "skipDuplicates": {
      "type": "string",
      "description": "Set to false to create even when a matching host already exists (default true)."
    }
  },
  "required": [
    "hosts"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `vault_hosts_update`

- capabilityId `vault.host.update`；RPC `vault/hosts/update`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Update selected fields on an existing vault host. Use vault_hosts_list first to resolve the hostId. Update only fields the user requested. Use vault_hosts_list first to resolve hostId. Empty group, tags, notes, password, keyPath, or passphrase values clear those fields or saved credentials.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "hostId": {
      "type": "string",
      "description": "Vault host ID from vault_hosts_list."
    },
    "label": {
      "type": "string",
      "description": "New display name."
    },
    "name": {
      "type": "string",
      "description": "Alias for label."
    },
    "hostname": {
      "type": "string",
      "description": "New hostname or IP address."
    },
    "host": {
      "type": "string",
      "description": "Alias for hostname."
    },
    "ip": {
      "type": "string",
      "description": "Alias for hostname."
    },
    "port": {
      "type": "number",
      "description": "New connection port (1-65535)."
    },
    "username": {
      "type": "string",
      "description": "New login username. Clears any reusable identity binding so this value takes effect."
    },
    "password": {
      "type": "string",
      "description": "New password without changing key-based login. Password identities are detached so the new value takes effect. Empty string clears it and blocks inherited saved passwords. Pair with keyPath set to an empty string to switch from key login to password login."
    },
    "savePassword": {
      "type": "string",
      "description": "Set to true or false to enable or disable saved passwords. Pass true when setting a new password after clearing one."
    },
    "keyPath": {
      "type": "string",
      "description": "Local private-key file path. Empty string clears and blocks an inherited path."
    },
    "keypath": {
      "type": "string",
      "description": "Alias for keyPath."
    },
    "passphrase": {
      "type": "string",
      "description": "Saved passphrase for the host's local private-key path. Empty string clears the saved passphrase."
    },
    "group": {
      "type": "string",
      "description": "New group path. Empty string moves the host to the root."
    },
    "tags": {
      "type": "string",
      "description": "JSON array or comma-separated tag names. Empty string clears tags."
    },
    "notes": {
      "type": "string",
      "description": "Host Details remarks. Empty string clears notes."
    },
    "protocol": {
      "type": "string",
      "description": "New protocol: ssh, telnet, local, or serial."
    },
    "os": {
      "type": "string",
      "description": "Operating system override: auto (default), linux, windows, macos, freebsd, or unknown. Use auto to use detected system information; network device mode is separate."
    },
    "identityId": {
      "type": "string",
      "description": "Reusable identity ID from vault_identities_list. Empty string detaches the identity."
    },
    "jumpHostIds": {
      "type": "string",
      "description": "JSON array of vault host IDs in jump order. Empty array clears the chain."
    },
    "proxyProfileId": {
      "type": "string",
      "description": "Reusable proxy ID from vault_proxy_profiles_list. Empty string removes it so the group or global default applies."
    },
    "startupCommand": {
      "type": "string",
      "description": "Command to run after connecting. Empty string clears it."
    },
    "startupCommandRunMode": {
      "type": "string",
      "description": "paste or lineDelay."
    },
    "environmentVariables": {
      "type": "string",
      "description": "JSON object or array of {name,value} entries. Empty object clears them."
    },
    "moshEnabled": {
      "type": "string",
      "description": "true or false."
    },
    "moshServerPath": {
      "type": "string",
      "description": "Optional mosh-server path."
    },
    "etEnabled": {
      "type": "string",
      "description": "true or false."
    },
    "etPort": {
      "type": "number",
      "description": "Eternal Terminal server port."
    },
    "serialConfig": {
      "type": "string",
      "description": "JSON object for serial connections: path, baudRate, and optional dataBits, stopBits, parity, flowControl, localEcho, lineMode, backspaceBehavior (default or ctrl-h), byteOrientedBackspace (boolean, default false; enable only for devices that delete bytes rather than characters). Existing backspaceBehavior and byteOrientedBackspace are preserved when omitted."
    }
  },
  "required": [
    "hostId"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `vault_hosts_delete`

- capabilityId `vault.host.delete`；RPC `vault/hosts/delete`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Delete a saved vault host by id. Use vault_hosts_list first to resolve the hostId. Permanently deletes one saved host. Use vault_hosts_list first to resolve hostId and rely on the normal write approval flow before deleting.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "hostId": {
      "type": "string",
      "description": "Vault host ID from vault_hosts_list."
    }
  },
  "required": [
    "hostId"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `vault_hosts_import`

- capabilityId `vault.host.import`；RPC `vault/hosts/import`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Parse known host export file formats (PuTTY, MobaXterm, CSV, SecureCRT, FinalShell, ssh_config) into vault hosts. For arbitrary unstructured text, map to host objects and use vault_hosts_create instead. Only for text in known export formats (PuTTY reg, MobaXterm ini, CSV template, SecureCRT, FinalShell JSON, ssh_config). If attached host text is unknown or auto-detection fails, use read_attachment content, extract fields yourself, and call vault_hosts_create.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "format": {
      "type": "string",
      "description": "Import format: csv, putty, mobaxterm, securecrt, finalshell, ssh_config, or auto to detect from text."
    },
    "text": {
      "type": "string",
      "description": "Exported host data text to import."
    },
    "dryRun": {
      "type": "string",
      "description": "Set to true to parse and preview without writing to the vault."
    },
    "skipDuplicates": {
      "type": "string",
      "description": "Set to false to import even when a matching host already exists (default true)."
    },
    "fileName": {
      "type": "string",
      "description": "Optional source file name (helps SecureCRT .ini parsing)."
    }
  },
  "required": [
    "format",
    "text"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `host_notes_get`

- capabilityId `vault.host.notes.get`；RPC `vault/host/notes/get`；localExecution=false
- policy：write=false, sensitiveRead=true, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
Read host metadata notes attached to a saved host (Host Details panel — not Vault sidebar Notes). Host metadata notes on a saved host — not Vault → Notes sidebar entries.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "hostId": {
      "type": "string",
      "description": "Vault host ID."
    }
  },
  "required": [
    "hostId"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `host_notes_set`

- capabilityId `vault.host.notes.set`；RPC `vault/host/notes/set`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Update host metadata notes on a saved host (Host Details panel — not Vault sidebar Notes). Host metadata notes on a saved host — not Vault → Notes sidebar entries. Prefer vault_notes_create/update when the user wants vault notes they can open in the Notes sidebar.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "hostId": {
      "type": "string",
      "description": "Vault host ID."
    },
    "notes": {
      "type": "string",
      "description": "Host metadata notes (Host Details — not Vault sidebar Notes)."
    }
  },
  "required": [
    "hostId",
    "notes"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `vault_notes_list`

- capabilityId `vault.note.list`；RPC `vault/notes/list`；localExecution=false
- policy：write=false, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
List notes in Vault → Notes (markdown notes visible in the vault sidebar).
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {},
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `vault_notes_get`

- capabilityId `vault.note.get`；RPC `vault/notes/get`；localExecution=false
- policy：write=false, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
Read or search a Vault → Notes entry by exact id, at most 6000 characters per call. Content is only the returned range, not necessarily the whole note. Follow nextOffset with expectedUpdatedAt until null for a complete read; query searches only return matching excerpts. Read every range without query before summarizing the whole note or replacing its content; never treat unread text as absent. For long notes, retain section summaries rather than repeatedly loading all ranges. If the note changed, restart.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "noteId": {
      "type": "string",
      "description": "Vault note ID from vault_notes_list."
    },
    "offset": {
      "type": "number",
      "description": "Zero-based UTF-16 offset; default 0. Continue with returned nextOffset."
    },
    "maxChars": {
      "type": "number",
      "description": "Maximum excerpt length in UTF-16 units, at least 2; default and hard cap 6000."
    },
    "query": {
      "type": "string",
      "description": "Optional case-sensitive literal search, 1-200 UTF-16 units. Returns an excerpt starting at the next match at/after offset; matchOffset=null means no match. Keep query when continuing search."
    },
    "expectedUpdatedAt": {
      "type": "number",
      "description": "Pass note.updatedAt from the first read on subsequent reads to detect changes; restart if it changed."
    }
  },
  "required": [
    "noteId"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `vault_notes_create`

- capabilityId `vault.note.create`；RPC `vault/notes/create`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Create a note in Vault → Notes sidebar (markdown documentation). NOT for adding SSH hosts — use vault_hosts_create for that. Use ONLY when the user wants markdown documentation in Vault → Notes sidebar (保险箱笔记). Do NOT use when the user asked to create/add a host — use vault_hosts_create instead.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "title": {
      "type": "string",
      "description": "Note title shown in Vault → Notes."
    },
    "content": {
      "type": "string",
      "description": "Markdown note body. An empty string creates an empty note."
    },
    "group": {
      "type": "string",
      "description": "Optional folder path (e.g. infra/prod)."
    },
    "linkedHostIds": {
      "type": "string",
      "description": "Optional JSON array of vault host IDs to link."
    },
    "tags": {
      "type": "string",
      "description": "Optional JSON array of tag strings."
    }
  },
  "required": [
    "title",
    "content"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `vault_notes_update`

- capabilityId `vault.note.update`；RPC `vault/notes/update`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Update an existing Vault → Notes entry by id. Update an existing Vault → Notes entry (visible in the vault notes sidebar).
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "noteId": {
      "type": "string",
      "description": "Vault note ID to update."
    },
    "title": {
      "type": "string",
      "description": "New title."
    },
    "content": {
      "type": "string",
      "description": "New markdown body. An empty string clears the body."
    },
    "group": {
      "type": "string",
      "description": "New folder path. An empty string clears the folder."
    },
    "linkedHostIds": {
      "type": "string",
      "description": "Optional JSON array of vault host IDs to link."
    },
    "tags": {
      "type": "string",
      "description": "Optional JSON array of tag strings."
    }
  },
  "required": [
    "noteId"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `vault_notes_delete`

- capabilityId `vault.note.delete`；RPC `vault/notes/delete`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Delete a Vault → Notes entry by id.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "noteId": {
      "type": "string",
      "description": "Vault note ID to delete."
    }
  },
  "required": [
    "noteId"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `vault_notes_import`

- capabilityId `vault.note.import`；RPC `vault/notes/import`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Import one or more markdown documents into Vault → Notes. Titles come from an explicit title, the first level-one heading, or the file name. NOT for adding SSH hosts. Import generated or attached markdown into Vault → Notes. Use content plus fileName for one document, or documents for a batch. This creates notes; it does not add SSH hosts. Confirm mode asks the user to approve the import.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "content": {
      "type": "string",
      "description": "Markdown body for a single document. An empty string is valid. Omit when documents is set."
    },
    "fileName": {
      "type": "string",
      "description": "Source file name for a single document, such as runbook.md. Used when the body has no heading."
    },
    "title": {
      "type": "string",
      "description": "Optional title override for a single document. Otherwise the first level-one heading or file name is used."
    },
    "documents": {
      "type": "string",
      "description": "JSON array of {fileName, content, title?} for a batch import. Do not combine with content."
    },
    "group": {
      "type": "string",
      "description": "Optional folder path applied to every imported note."
    }
  },
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `vault_identities_list`

- capabilityId `vault.identity.list`；RPC `vault/identities/list`；localExecution=false
- policy：write=false, sensitiveRead=true, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
List reusable vault identities without passwords, private keys, or passphrases.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {},
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `vault_proxy_profiles_list`

- capabilityId `vault.proxyProfile.list`；RPC `vault/proxyProfiles/list`；localExecution=false
- policy：write=false, sensitiveRead=true, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
List reusable proxy profiles without credentials.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {},
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `vault_groups_list`

- capabilityId `vault.group.list`；RPC `vault/groups/list`；localExecution=false
- policy：write=false, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
List vault groups and their safe default settings.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {},
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `vault_groups_create`

- capabilityId `vault.group.create`；RPC `vault/groups/create`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Create a vault group with optional default connection settings.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "path": {
      "type": "string",
      "description": "New group path, for example prod/web."
    },
    "defaults": {
      "type": "string",
      "description": "JSON object of group defaults: username, identityId, proxyProfileId, directProxy, jumpHostIds, startupCommand, environmentVariables, moshEnabled, moshServerPath, etEnabled, etPort."
    }
  },
  "required": [
    "path"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `vault_groups_update`

- capabilityId `vault.group.update`；RPC `vault/groups/update`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Update or rename a vault group and its default connection settings.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "path": {
      "type": "string",
      "description": "Existing group path."
    },
    "newPath": {
      "type": "string",
      "description": "Optional replacement path to rename or move the group and descendants."
    },
    "defaults": {
      "type": "string",
      "description": "JSON object containing only group defaults to change."
    }
  },
  "required": [
    "path"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `vault_groups_delete`

- capabilityId `vault.group.delete`；RPC `vault/groups/delete`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Delete a vault group, moving its hosts to the root unless deleteHosts is true.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "path": {
      "type": "string",
      "description": "Group path to delete, including descendants."
    },
    "deleteHosts": {
      "type": "string",
      "description": "Set true to delete hosts in the group; default moves them to the root."
    }
  },
  "required": [
    "path"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

### 2.5 片段与脚本

#### `snippets_list`

- capabilityId `vault.snippets.list`；RPC `vault/snippets/list`；localExecution=false
- policy：write=false, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
List code snippets stored in the vault.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {},
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `snippets_get`

- capabilityId `vault.snippets.get`；RPC `vault/snippets/get`；localExecution=false
- policy：write=false, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
Get a single code snippet from the vault.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "snippetId": {
      "type": "string",
      "description": "Snippet ID."
    }
  },
  "required": [
    "snippetId"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `snippets_run`

- capabilityId `vault.snippets.run`；RPC `vault/snippets/run`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=true, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Run a vault snippet or automation script in a terminal session. Text snippets paste shell commands; scripts (kind=script) run via the nct JavaScript runtime. Text snippets (kind=snippet) paste shell commands with optional named placeholders written with two curly braces on each side. Scripts (kind=script) run via nct JavaScript runtime — use scripts_run for script-only workflows.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "snippetId": {
      "type": "string",
      "description": "Snippet ID to run."
    },
    "sessionId": {
      "type": "string",
      "description": "Terminal session ID to execute on."
    },
    "variables": {
      "type": "string",
      "description": "JSON object of snippet variable values."
    },
    "wait": {
      "type": "string",
      "description": "Set to true to wait for script completion when kind=script."
    }
  },
  "required": [
    "snippetId",
    "sessionId"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。
- 运行通过 `executeSnippetOrScriptRun`（vaultAgentBridgeClient.ts:492）把片段内容发到目标会话；`wait` 控制是否等待完成。longRunning，write。细节【未确认】。

#### `snippets_create`

- capabilityId `vault.snippets.create`；RPC `vault/snippets/create`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Create a vault snippet or automation script (set kind=script for nct automation). Create vault snippets (shell text) or scripts (kind=script, nct JavaScript). For multi-step terminal automation use kind=script and call scripts_reference.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "label": {
      "type": "string",
      "description": "Snippet or script label."
    },
    "content": {
      "type": "string",
      "description": "Snippet command text or script JavaScript source."
    },
    "kind": {
      "type": "string",
      "description": "snippet (default) or script for nct automation."
    },
    "tags": {
      "type": "string",
      "description": "Optional JSON array of tag strings."
    },
    "targets": {
      "type": "string",
      "description": "Optional JSON array of vault host IDs."
    },
    "targetGroups": {
      "type": "string",
      "description": "Optional JSON array of dynamic vault group paths."
    },
    "targetsAllHosts": {
      "type": "string",
      "description": "Set true to target all connectable hosts."
    },
    "package": {
      "type": "string",
      "description": "Optional vault package path."
    },
    "shortkey": {
      "type": "string",
      "description": "Optional keyboard shortcut."
    },
    "noAutoRun": {
      "type": "string",
      "description": "For text snippets: paste without pressing Enter."
    },
    "multiLineRunMode": {
      "type": "string",
      "description": "For multi-line text snippets: paste (default) or lineDelay."
    },
    "language": {
      "type": "string",
      "description": "javascript or python (UI label only; runtime is JS)."
    },
    "description": {
      "type": "string",
      "description": "Optional script description."
    },
    "trigger": {
      "type": "string",
      "description": "manual, onConnect, or onOutput (scripts)."
    },
    "triggerPattern": {
      "type": "string",
      "description": "Regex when trigger=onOutput."
    }
  },
  "required": [
    "label",
    "content"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `snippets_update`

- capabilityId `vault.snippets.update`；RPC `vault/snippets/update`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Update an existing vault snippet or automation script by id.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "snippetId": {
      "type": "string",
      "description": "Snippet ID to update."
    },
    "label": {
      "type": "string",
      "description": "New label."
    },
    "content": {
      "type": "string",
      "description": "New command or script source."
    },
    "kind": {
      "type": "string",
      "description": "snippet or script."
    },
    "tags": {
      "type": "string",
      "description": "Optional JSON array of tag strings."
    },
    "targets": {
      "type": "string",
      "description": "Optional JSON array of vault host IDs."
    },
    "targetGroups": {
      "type": "string",
      "description": "Optional JSON array of dynamic vault group paths."
    },
    "targetsAllHosts": {
      "type": "string",
      "description": "Set true to target all connectable hosts."
    },
    "package": {
      "type": "string",
      "description": "Optional vault package path."
    },
    "shortkey": {
      "type": "string",
      "description": "Optional keyboard shortcut."
    },
    "noAutoRun": {
      "type": "string",
      "description": "For text snippets: paste without pressing Enter."
    },
    "multiLineRunMode": {
      "type": "string",
      "description": "For multi-line text snippets: paste (default) or lineDelay."
    },
    "language": {
      "type": "string",
      "description": "javascript or python."
    },
    "description": {
      "type": "string",
      "description": "Optional script description."
    },
    "trigger": {
      "type": "string",
      "description": "manual, onConnect, or onOutput."
    },
    "triggerPattern": {
      "type": "string",
      "description": "Regex when trigger=onOutput."
    }
  },
  "required": [
    "snippetId"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `snippets_delete`

- capabilityId `vault.snippets.delete`；RPC `vault/snippets/delete`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Delete a vault snippet or automation script by id.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "snippetId": {
      "type": "string",
      "description": "Snippet ID to delete."
    }
  },
  "required": [
    "snippetId"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `scripts_list`

- capabilityId `vault.scripts.list`；RPC `vault/scripts/list`；localExecution=false
- policy：write=false, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
List automation scripts (kind=script) in the vault.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {},
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `scripts_get`

- capabilityId `vault.scripts.get`；RPC `vault/scripts/get`；localExecution=false
- policy：write=false, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
Get a single automation script including JavaScript source.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "scriptId": {
      "type": "string",
      "description": "Automation script ID."
    }
  },
  "required": [
    "scriptId"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `scripts_create`

- capabilityId `vault.scripts.create`；RPC `vault/scripts/create`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Create an automation script using the nct JavaScript API. Call scripts_reference first when authoring nct automation. Create nct automation scripts. Call scripts_reference first to learn the nct API, triggers, and source wrapping rules.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "label": {
      "type": "string",
      "description": "Script label."
    },
    "content": {
      "type": "string",
      "description": "JavaScript automation source using nct.* API."
    },
    "tags": {
      "type": "string",
      "description": "Optional JSON array of tag strings."
    },
    "targets": {
      "type": "string",
      "description": "Optional JSON array of vault host IDs."
    },
    "targetGroups": {
      "type": "string",
      "description": "Optional JSON array of dynamic vault group paths."
    },
    "targetsAllHosts": {
      "type": "string",
      "description": "Set true to target all connectable hosts."
    },
    "package": {
      "type": "string",
      "description": "Optional vault package path."
    },
    "description": {
      "type": "string",
      "description": "Optional script description."
    },
    "trigger": {
      "type": "string",
      "description": "manual (default), onConnect, or onOutput."
    },
    "triggerPattern": {
      "type": "string",
      "description": "Regex when trigger=onOutput."
    }
  },
  "required": [
    "label",
    "content"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `scripts_update`

- capabilityId `vault.scripts.update`；RPC `vault/scripts/update`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Update an automation script by id (partial fields).
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "scriptId": {
      "type": "string",
      "description": "Script ID to update."
    },
    "label": {
      "type": "string",
      "description": "New label."
    },
    "content": {
      "type": "string",
      "description": "New JavaScript source."
    },
    "tags": {
      "type": "string",
      "description": "Optional JSON array of tag strings."
    },
    "targets": {
      "type": "string",
      "description": "Optional JSON array of vault host IDs."
    },
    "targetGroups": {
      "type": "string",
      "description": "Optional JSON array of dynamic vault group paths."
    },
    "targetsAllHosts": {
      "type": "string",
      "description": "Set true to target all connectable hosts."
    },
    "package": {
      "type": "string",
      "description": "Optional vault package path."
    },
    "description": {
      "type": "string",
      "description": "Optional script description."
    },
    "trigger": {
      "type": "string",
      "description": "manual, onConnect, or onOutput."
    },
    "triggerPattern": {
      "type": "string",
      "description": "Regex when trigger=onOutput."
    }
  },
  "required": [
    "scriptId"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `scripts_delete`

- capabilityId `vault.scripts.delete`；RPC `vault/scripts/delete`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Delete an automation script and remove host connect bindings.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "scriptId": {
      "type": "string",
      "description": "Script ID to delete."
    }
  },
  "required": [
    "scriptId"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `scripts_run`

- capabilityId `vault.scripts.run`；RPC `vault/scripts/run`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=true, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Run an automation script in a terminal session via the nct runtime. Set wait=true to block until completion. Runs automation scripts in the nct JavaScript sandbox. Use wait=true to block until completion. Prefer over terminal_execute for await nct.screen.* workflows.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "scriptId": {
      "type": "string",
      "description": "Script ID to run."
    },
    "sessionId": {
      "type": "string",
      "description": "Terminal session ID."
    },
    "wait": {
      "type": "string",
      "description": "Set to true to block until the script completes."
    }
  },
  "required": [
    "scriptId",
    "sessionId"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。
- 同上，脚本（Netcatty 脚本 DSL）可 `wait`；运行记录由 `scripts_runs_list`/`scripts_run_stop|pause|resume` 管理。细节【未确认】。

#### `scripts_reference`

- capabilityId `vault.scripts.reference`；RPC `vault/scripts/reference`；localExecution=false
- policy：write=false, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
Return Netcatty automation script syntax: nct API, triggers, host targeting, and source wrapping rules. Returns full Netcatty automation script syntax reference (nct API, triggers, host targeting). Read before authoring scripts.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {},
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `scripts_runs_list`

- capabilityId `vault.scripts.runs.list`；RPC `vault/scripts/runs/list`；localExecution=false
- policy：write=false, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
List automation script runs (optionally filter by sessionId).
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "sessionId": {
      "type": "string",
      "description": "Optional terminal session ID filter."
    }
  },
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `scripts_run_stop`

- capabilityId `vault.scripts.run.stop`；RPC `vault/scripts/run/stop`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Stop a running automation script by runId.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "runId": {
      "type": "string",
      "description": "Script run ID from scripts_run or scripts_runs_list."
    }
  },
  "required": [
    "runId"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `scripts_run_pause`

- capabilityId `vault.scripts.run.pause`；RPC `vault/scripts/run/pause`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Pause a running automation script by runId.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "runId": {
      "type": "string",
      "description": "Script run ID to pause."
    }
  },
  "required": [
    "runId"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `scripts_run_resume`

- capabilityId `vault.scripts.run.resume`；RPC `vault/scripts/run/resume`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Resume a paused automation script by runId.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "runId": {
      "type": "string",
      "description": "Script run ID to resume."
    }
  },
  "required": [
    "runId"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `scripts_targets_set`

- capabilityId `vault.scripts.targets.set`；RPC `vault/scripts/targets/set`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Set host IDs, dynamic group paths, or targetsAllHosts for an automation script. onConnect host IDs sync host connect queues.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "scriptId": {
      "type": "string",
      "description": "Script ID."
    },
    "targets": {
      "type": "string",
      "description": "JSON array of vault host IDs (omit when targetsAllHosts=true)."
    },
    "targetGroups": {
      "type": "string",
      "description": "JSON array of dynamic vault group paths (omit when targetsAllHosts=true)."
    },
    "targetsAllHosts": {
      "type": "string",
      "description": "Set true to target all connectable hosts."
    }
  },
  "required": [
    "scriptId"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `host_connect_scripts_list`

- capabilityId `vault.host.connectScripts.list`；RPC `vault/host/connectScripts/list`；localExecution=false
- policy：write=false, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
List resolved onConnect automation scripts for a host (global, dynamic group, then host queue).
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "hostId": {
      "type": "string",
      "description": "Vault host ID."
    }
  },
  "required": [
    "hostId"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `host_connect_scripts_set`

- capabilityId `vault.host.connectScripts.set`；RPC `vault/host/connectScripts/set`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Set ordered onConnect script IDs for a host (host-specific queue; globals run separately). Sets per-host onConnect script queue order. Global and matching dynamic-group scripts run first automatically.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "hostId": {
      "type": "string",
      "description": "Vault host ID."
    },
    "scriptIds": {
      "type": "string",
      "description": "JSON array of onConnect script IDs in run order."
    }
  },
  "required": [
    "hostId",
    "scriptIds"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

### 2.6 端口转发

#### `portforward_rules_list`

- capabilityId `portforward.rules.list`；RPC `portforward/rules/list`；localExecution=false
- policy：write=false, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
List persisted port forwarding rules.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {},
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `portforward_tunnels_list`

- capabilityId `portforward.tunnels.list`；RPC `portforward/tunnels/list`；localExecution=false
- policy：write=false, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
List active port forwarding tunnels.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {},
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `portforward_rules_create`

- capabilityId `portforward.rules.create`；RPC `portforward/rules/create`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Create a persisted port forwarding rule.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "label": {
      "type": "string",
      "description": "Rule label."
    },
    "type": {
      "type": "string",
      "description": "local, remote, or dynamic."
    },
    "localPort": {
      "type": "number",
      "description": "Local listening port (1-65535)."
    },
    "bindAddress": {
      "type": "string",
      "description": "Bind address; default 127.0.0.1."
    },
    "remoteHost": {
      "type": "string",
      "description": "Required except for dynamic forwarding."
    },
    "remotePort": {
      "type": "number",
      "description": "Required except for dynamic forwarding."
    },
    "hostId": {
      "type": "string",
      "description": "Vault host ID used for the tunnel."
    },
    "autoStart": {
      "type": "string",
      "description": "true or false."
    },
    "autoReconnect": {
      "type": "string",
      "description": "true or false. Reconnect automatically after unexpected disconnects."
    }
  },
  "required": [
    "type",
    "localPort",
    "hostId"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `portforward_rules_update`

- capabilityId `portforward.rules.update`；RPC `portforward/rules/update`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Update a persisted port forwarding rule.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "ruleId": {
      "type": "string",
      "description": "Port forwarding rule ID."
    },
    "label": {
      "type": "string",
      "description": "New rule label."
    },
    "type": {
      "type": "string",
      "description": "local, remote, or dynamic."
    },
    "localPort": {
      "type": "number",
      "description": "Local listening port."
    },
    "bindAddress": {
      "type": "string",
      "description": "Bind address."
    },
    "remoteHost": {
      "type": "string",
      "description": "Remote host."
    },
    "remotePort": {
      "type": "number",
      "description": "Remote port."
    },
    "hostId": {
      "type": "string",
      "description": "Vault host ID used for the tunnel."
    },
    "autoStart": {
      "type": "string",
      "description": "true or false."
    },
    "autoReconnect": {
      "type": "string",
      "description": "true or false. Reconnect automatically after unexpected disconnects."
    }
  },
  "required": [
    "ruleId"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `portforward_rules_duplicate`

- capabilityId `portforward.rules.duplicate`；RPC `portforward/rules/duplicate`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Duplicate a persisted port forwarding rule.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "ruleId": {
      "type": "string",
      "description": "Port forwarding rule ID to copy."
    }
  },
  "required": [
    "ruleId"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `portforward_rules_delete`

- capabilityId `portforward.rules.delete`；RPC `portforward/rules/delete`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Delete a persisted port forwarding rule.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "ruleId": {
      "type": "string",
      "description": "Port forwarding rule ID to delete."
    }
  },
  "required": [
    "ruleId"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

#### `portforward_start`

- capabilityId `portforward.start`；RPC `portforward/start`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=true, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Start a port forwarding tunnel for a rule.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "ruleId": {
      "type": "string",
      "description": "Port forwarding rule ID."
    }
  },
  "required": [
    "ruleId"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。
- 与 `electron/capabilities/services/portforwardService.cjs` 协作启动隧道。

#### `portforward_stop`

- capabilityId `portforward.stop`；RPC `portforward/stop`；localExecution=false
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=false, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Stop an active port forwarding tunnel.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "ruleId": {
      "type": "string",
      "description": "Port forwarding rule ID."
    }
  },
  "required": [
    "ruleId"
  ],
  "additionalProperties": false
}
```

- **实现**：渲染进程 `infrastructure/ai/vaultAgentBridgeClient.ts` 按 capabilityId 分派（例如 portforward.* 在 :1574-1640）。主机对象经 `sanitizeHostForAgent` 去掉 `password`、`telnetPassword`、`privateKey`、`passphrase` 等敏感键及 `proxyConfig.password` 后再返回（:85-147）。数组/对象参数以 JSON 字符串传入。结果按 §2.0-5 裁剪。各工具具体返回字段与错误文案【未确认】（未逐个阅读，移植时以该文件为准）。

### 2.7 Harness 本地工具（只读上下文、外存、远程桌面、联网）

#### `tool_output_read`

- capabilityId `harness.tool_output.read`；RPC 无（渲染进程本地执行）；localExecution=true
- policy：write=false, sensitiveRead=false, longRunning=false, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
Read stored tool output by handle id when a prior tool result was truncated.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "handleId": {
      "type": "string",
      "description": "Tool output handle id from a prior truncated result."
    },
    "mode": {
      "type": "string",
      "description": "Which portion to read: head, tail, range, search, or bounded full."
    },
    "maxChars": {
      "type": "number",
      "description": "Requested characters to return. The service enforces a hard upper bound."
    },
    "offset": {
      "type": "number",
      "description": "Zero-based character offset for range reads or search continuation."
    },
    "query": {
      "type": "string",
      "description": "Case-insensitive search text when mode is search."
    }
  },
  "required": [
    "handleId"
  ],
  "additionalProperties": false
}
```

- **实现**：本地执行。`maxChars` 取 `min(12 000, 请求值)`；**每轮**累计预算 24 000 字符（`takeBudget('tool-output-read', …, 24000)`），超出返回 `This turn has reached its 24000-character saved-output read budget. Continue in the next turn or narrow the search.`；不走 §2.0-5 裁剪，但对 `content` 做 `redactSecretsForModel`。【源码】capabilityTools.ts:314-347；toolOutputStore.ts:64
- **mode**：`head`（默认）/`tail`/`full`（同 head 取前 maxChars）/`range`（从 `offset`）/`search`（大小写不敏感，从 `offset` 起最多 20 处，每处前后各 320 字符，格式 `[match offset=<n>]\n<片段>`，无匹配 `No matches found for "<q>".`，缺 query 为 `Search query is required.`）。【源码】toolOutputStore.ts:74-75,743-850
- **返回**：`{ handleId, mode, content, totalChars, storedChars, sourceTruncated, startOffset, endOffset, nextOffset, hasMore, matchOffsets? }`。
- **错误**：`Tool output store is unavailable.`；`Handle "<id>" was not found for this chat session.`
- **存储上限**：单 handle 4 000 000 字符；每会话 64 个 / 8 000 000 字符；全局 256 个 / 32 000 000 字符；TTL 30 分钟；仅内存，应用关闭即失（文案中的 `restartPersistence=unavailable`）。【源码】toolOutputStore.ts:64-73

#### `workspace_get_info`

- capabilityId `harness.workspace.get_info`；RPC 无（渲染进程本地执行）；localExecution=true
- policy：write=false, sensitiveRead=false, longRunning=false, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
Get information about the current workspace, including all terminal sessions and their connection status.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {},
  "additionalProperties": false
}
```

- **返回**：`{ workspaceId, workspaceName, sessions:[{ sessionId, hostname, label, os, username, protocol, shellType, deviceType, connected, …合并自 get_environment 的 host 字段 }], activePortForwardTunnels }`。去重与 `get_environment` 相同（`[cached] same as turn <N> for workspace_get_info`）。【源码】capabilityTools.ts:348-378；toolExecutors.ts:131-167

#### `workspace_get_session_info`

- capabilityId `harness.workspace.get_session_info`；RPC 无（渲染进程本地执行）；localExecution=true
- policy：write=false, sensitiveRead=false, longRunning=false, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
Get detailed information about a specific terminal or SFTP session.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "sessionId": {
      "type": "string",
      "description": "The session ID to get information about."
    }
  },
  "required": [
    "sessionId"
  ],
  "additionalProperties": false
}
```

- **返回**：该会话完整的 `ExecutorContext.sessions[i]` 对象，合并 `get_environment` 中同 sessionId 的 host 字段。
- **错误**：`Session not found: <sessionId>`。【源码】capabilityTools.ts:379-396；toolExecutors.ts:169-179

#### `terminal_read_context`

- capabilityId `harness.terminal.read_context`；RPC `netcatty/readContext`；localExecution=false
- policy：write=false, sensitiveRead=false, longRunning=false, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
Read a bounded slice of the current terminal screen or scrollback from the active AI scope.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "sessionId": {
      "type": "string",
      "description": "Terminal session ID. Required when the current AI scope contains more than one terminal."
    },
    "range": {
      "type": "string",
      "description": "Which terminal slice to read: viewport, tail, head, or lines. Defaults to viewport."
    },
    "startLine": {
      "type": "number",
      "description": "Zero-based terminal buffer line to start from when range is lines."
    },
    "maxLines": {
      "type": "number",
      "description": "Maximum terminal rows to return. Defaults to 80, capped at 300."
    }
  },
  "additionalProperties": false
}
```

- **实现**：本地执行（只读，不进会话队列）。`sessionId` 省略时仅在作用域只有 1 个会话时自动选择。分离窗口中的会话走 RPC `netcatty/readContext`，否则调用渲染端 `scopeCtx.readTerminalContext`（读 xterm 缓冲，不动选区）。【源码】capabilityTools.ts:397-466
- **参数规范化**：`range` ∈ viewport(默认)/tail/head/lines；`maxLines` 默认 80，上限 300；`lines` 模式从 `startLine` 起。【源码】domain/terminalContextRead.ts:1-143
- **返回**：`{ ok:true, sessionId, label?, range, content, totalLines, startLine, endLine, returnedLines, hasMoreBefore, hasMoreAfter, source:'live'|'snapshot', alternateScreen?, cursorLine?, cursorAtLineEnd?, readinessContext? }`。`content` 经 `compressVerboseText` + 上限裁剪（§2.0-5）。【源码】domain/terminalContextRead.ts:32-49
- **示例**：`{"ok":true,"sessionId":"s-1","range":"tail","content":"root@web-1:~# systemctl status nginx\n● nginx.service …","totalLines":512,"startLine":432,"endLine":511,"returnedLines":80,"hasMoreBefore":true,"hasMoreAfter":false,"source":"live"}`
- **去重**：指纹 `(sessionId, startLine, endLine, range, hash(content))` → `[cached] same as turn <N> for terminal_read_context`。
- **错误**：`sessionId is required because the current AI scope contains multiple terminal sessions.`；`Terminal session "<id>" is not in the current AI scope.`；`Remote desktop (VNC|RDP) sessions are graphical and do not support terminal_read_context. Use remote_desktop_read_screen instead.`；`Terminal context reader is unavailable for this AI scope.`；`Failed to read terminal context.`

#### `remote_desktop_read_screen`

- capabilityId `harness.remote_desktop.read_screen`；RPC `netcatty/readRemoteScreen`；localExecution=false
- policy：write=false, sensitiveRead=true, longRunning=false, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
Capture a read-only screenshot of a connected VNC or RDP remote desktop session in the active AI scope. Use this for graphical VNC or RDP sessions (which have no text PTY). Start with a full-screen standard capture; pass grid="true" when you need precise 0-1000 coordinates before clicking with remote_desktop_act. If small dialog or log text is hard to read, re-call with cropX/cropY/cropWidth/cropHeight (0-1000 permille coordinates) and quality="high" for a crisp 1:1 native-pixel zoom.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "sessionId": {
      "type": "string",
      "description": "Remote desktop (VNC/RDP) session ID. Optional when the current AI scope contains only one remote desktop session."
    },
    "quality": {
      "type": "string",
      "description": "Capture quality preset: standard (default, up to 1280px max edge) or high (up to 1920px max edge for dense text)."
    },
    "cropX": {
      "type": "number",
      "description": "Optional crop left edge in 0-1000 normalized permille coordinates of the full desktop width."
    },
    "cropY": {
      "type": "number",
      "description": "Optional crop top edge in 0-1000 normalized permille coordinates of the full desktop height."
    },
    "cropWidth": {
      "type": "number",
      "description": "Optional crop width in 1-1000 normalized permille coordinates. Must be provided together with cropX, cropY, and cropHeight."
    },
    "cropHeight": {
      "type": "number",
      "description": "Optional crop height in 1-1000 normalized permille coordinates. Must be provided together with cropX, cropY, and cropWidth."
    },
    "grid": {
      "type": "string",
      "description": "Set to true to draw a translucent 0-1000 global coordinate grid overlay on the captured screenshot (useful before clicking with remote_desktop_act). Default false."
    }
  },
  "additionalProperties": false
}
```

- **实现**：本地执行；仅当作用域有 VNC/RDP 会话时注册。模型不支持视觉（`modelVisionSupport==='no'`）→ `{ok:false, code:'VISION_UNSUPPORTED', error:'The current model<(id)> does not support image input. Ask the user to switch to a vision-capable model (such as Claude, GPT-4o/4.1/5, or Gemini) to view the remote desktop screen.'}`。成功返回元数据 `{ ok:true, captureId, sessionId, protocol, hostLabel, hostname, width, height, naturalWidth, naturalHeight, crop?, grid?, mediaType, capturedAt }`，`toModelOutput` 把截图作为 file 内容附上；不支持多模态 tool result 的 provider（Chat Completions）改为下一条 user 消息附图，并在文本后加 `[Screenshot attached in the following user message for Chat Completions compatibility.]`。其他错误：`No VNC or RDP remote desktop session is available in the current AI scope.`、`sessionId is required because the current AI scope contains multiple remote desktop sessions.`、`Remote desktop session "<id>" is not in the current AI scope.`、`Session "<id>" is not a VNC/RDP remote desktop session. Use terminal_read_context for terminal sessions.`、`Remote desktop session "<id>" is disconnected. Ask the user to reconnect it first.`、`INVALID_CROP`。【源码】capabilityTools.ts:467-613,836-906

#### `remote_desktop_act`

- capabilityId `harness.remote_desktop.act`；RPC 无（渲染进程本地执行）；localExecution=true
- policy：write=true, sensitiveRead=false, longRunning=false, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=false, bypassesChatCancel=false
- description 原文：

```text
Perform mouse and keyboard actions on a connected VNC or RDP remote desktop session in the active AI scope. Use this to interact with graphical VNC or RDP sessions (which have no text PTY). Always inspect the screen first with remote_desktop_read_screen (pass grid="true" for exact 0-1000 coordinates). Batch up to 12 logical steps per call (for example click an input field, type text, and press Enter). By default a post-action verification screenshot is captured automatically after settleMs; inspect it before acting again. High-risk OS chords (Ctrl+Alt+Del, Alt+F4, Win+R, Win+L, Ctrl+Shift+Esc, Cmd+Q) always require explicit user confirmation. If USER_PREEMPTED, AI_READ_BLOCKED, or SESSION_VIEW_ONLY is returned, stop and check with the user.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "sessionId": {
      "type": "string",
      "description": "Remote desktop (VNC/RDP) session ID. Optional when the current AI scope contains only one remote desktop session."
    },
    "actions": {
      "type": "string",
      "description": "JSON array of 1-12 mouse/keyboard actions in 0-1000 normalized permille coordinates. Supported types: click ({type:\"click\",x,y,button?,clickCount?,modifiers?}), move ({type:\"move\",x,y}), drag ({type:\"drag\",fromX,fromY,toX,toY,button?,steps?}), scroll ({type:\"scroll\",x,y,deltaX?,deltaY?}), type ({type:\"type\",text}), key ({type:\"key\",key}), wait ({type:\"wait\",ms})."
    },
    "captureAfter": {
      "type": "string",
      "description": "Set to false to skip capturing a post-action verification screenshot. Default true."
    },
    "settleMs": {
      "type": "number",
      "description": "Milliseconds to wait after actions before capturing the post-action screenshot (default 350, clamped 0-3000)."
    },
    "quality": {
      "type": "string",
      "description": "Post-action screenshot quality preset: standard (default) or high."
    },
    "grid": {
      "type": "string",
      "description": "Set to true to overlay a 0-1000 coordinate grid on the post-action screenshot. Default false."
    }
  },
  "required": [
    "actions"
  ],
  "additionalProperties": false
}
```

- **实现**：本地执行；`actions` 为 JSON 字符串，经 `validateAndNormalizeRemoteDesktopActions` 校验；高危组合键（`findHighRiskRemoteDesktopActions`）即使 auto 模式也强制新审批；执行后默认 `captureAfter=true`，等待 `settleMs`（默认 350，范围 0–3000）再截图；每次写审计日志。错误码：`INVALID_SCOPE`/`OUT_OF_SCOPE`/`UNSUPPORTED_PROTOCOL`/`SESSION_DISCONNECTED`/`INVALID_ACTIONS`/`USER_PREEMPTED`/`AI_READ_BLOCKED`/`SESSION_VIEW_ONLY`。【源码】capabilityTools.ts:614-793；cattyToolApproval.ts:65-87

#### `web_search`

- capabilityId `harness.web.search`；RPC 无（渲染进程本地执行）；localExecution=true
- policy：write=false, sensitiveRead=false, longRunning=false, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
Search the web for current information when configured in AI settings.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "query": {
      "type": "string",
      "description": "The search query to look up on the web."
    },
    "maxResults": {
      "type": "number",
      "description": "Maximum number of search results to return."
    }
  },
  "required": [
    "query"
  ],
  "additionalProperties": false
}
```

- **实现**：本地执行；仅 `isWebSearchReady(webSearchConfig)` 时注册。`maxResults` 夹到 1–20（缺省取配置值或 5），provider 结果再截断到 maxResults。返回 `{ results:[{ title, url, content }] }`。
- **错误**：`Web search is not enabled. Please configure a search provider in Settings → AI.`；`Missing search query`；`Web search failed: <msg>`。【源码】toolExecutors.ts:185-206

#### `url_fetch`

- capabilityId `harness.url.fetch`；RPC 无（渲染进程本地执行）；localExecution=true
- policy：write=false, sensitiveRead=false, longRunning=false, requiresChatSession=true, bypassesObserverBlock=false, bypassesApproval=true, bypassesChatCancel=true
- description 原文：

```text
Fetch and read the content of an HTTPS URL.
```

- 输入 JSON Schema：

```json
{
  "type": "object",
  "properties": {
    "url": {
      "type": "string",
      "description": "The HTTPS URL to fetch."
    },
    "maxLength": {
      "type": "number",
      "description": "Maximum characters to return (default 50000)."
    }
  },
  "required": [
    "url"
  ],
  "additionalProperties": false
}
```

- **实现**：本地执行，经 `bridge.aiFetch(url,'GET',{ 'User-Agent':'Netcatty-AI/1.0', Accept:… }, …, skipHostCheck=true, followRedirects=true)`。`maxLength` 夹到 1–200 000（默认 50 000），超出截断并追加 `\n\n[Content truncated]`；之后仍会经过 §2.0-5（默认 24 000）裁剪。返回 `{ url, content, status }`。去重：同 URL → `[cached] same as turn <N> for url_fetch`。
- **错误**：`Invalid URL. Must start with https://`；`aiFetch is not available on the bridge`；`HTTP <status>` 或 bridge 错误文本；`URL fetch failed: <msg>`。【源码】toolExecutors.ts:215-252；capabilityTools.ts:798-806


## 3. 执行机制

### 3.1 全流程总览

一次工具调用从模型输出到结果回传，分 6 步：

1. **注册**：`cattyTurnDriver` 每轮调用 `createCattyToolsFromCatalog()` 生成 `tools` 和 `toolsContext`，同时把 `toolOutputMaxChars` 规范化后传进去。【源码】infrastructure/ai/harness/turnDrivers/cattyTurnDriver.ts:228-241
2. **发起流**：`processCattyStream` 调 AI SDK `streamText({ tools, toolsContext, runtimeContext, toolApproval, stopWhen, abortSignal: signal, timeout })`。`toolApproval` 由 `buildCattyToolApproval` 生成（委托 Agent 不传）；`stopWhen` 在达到 `maxIterations` 时停止；`timeout` 见 §3.7。【源码】infrastructure/ai/harness/turnDrivers/cattyStreamProcessor.ts:183-210
3. **审批**：SDK 在调用 `execute` 之前先走 `toolApproval`。拒绝时流里出现 `tool-approval-response(approved=false)` 或 `tool-output-denied`，UI 追加“被拒绝”的工具结果，`execute` 不会运行。审批规则见附录 D。【源码】cattyStreamProcessor.ts:611-622,668-672
4. **执行**：SDK 对同一步里的所有工具调用并发执行 `execute`（`Promise.all`，见 §3.6）。`createCatalogTool.execute` 的包裹顺序见 §2.0-2：占会话队列位 → 检查 `abortSignal` → 等前一个调用释放 → 隐私会话校验 → 按 capability 分派三条路：
   - `terminal.execute`：专用分支，走 `executeTerminalExecute` → `bridge.aiExec`（IPC `netcatty:ai:exec`）。【源码】infrastructure/ai/harness/capabilityTools.ts:947-1038
   - `localExecution` 或 `harness.*`：渲染进程本地执行 `executeLocalCattyCapability`。【源码】capabilityTools.ts:1040-1060
   - 其余：`invokeCapabilityRpc` → `bridge.aiCapability(rpcMethod, args, chatSessionId)` → IPC `netcatty:ai:capability` → 主进程 `mcpServerBridge.dispatchBuiltinRpc`。【源码】capabilityTools.ts:145-159,1086-1091；electron/bridges/aiBridge/cattyExecHandlers.cjs:369-386
5. **结果整形**：裁剪（§4.1）、去重（§4.2）、外存（§4.3），再 `toolOutputStore.flush` 并替换 `restartPersistence` 提示。最后 `finally` 释放队列位。【源码】capabilityTools.ts:1253-1279
6. **回传**：`execute` 返回 JS 对象。SDK 产生 `tool-result` 块，UI 侧把对象 `JSON.stringify` 后挂到对应 `toolCallId`，并用 `isToolResultError` 判断是否标红；`execute` 抛异常时产生 `tool-error` 块，用 `formatToolErrorContent` 生成文本。下一步请求里，SDK 把结果作为 tool-result 消息发给模型。【源码】cattyStreamProcessor.ts:623-667

```mermaid
sequenceDiagram
  participant M as 模型
  participant SDK as AI SDK streamText
  participant T as createCatalogTool.execute
  participant Main as 主进程/terminal worker
  M->>SDK: tool_use(name, input)
  SDK->>SDK: toolApproval（confirm 模式可能弹审批）
  SDK->>T: execute(args, {abortSignal, context})
  T->>T: reserveSessionSlot → await ready
  T->>Main: aiExec / aiCapability（IPC）
  Main-->>T: {ok, stdout, exitCode, error...}
  T->>T: 裁剪 / 去重 / 外存
  T-->>SDK: 结果对象
  SDK-->>M: tool_result（下一步请求）
```

### 3.2 terminal_execute 的分派层次

`terminal_execute` 不走通用 RPC，链路最长，共 5 层：

| 层 | 位置 | 做什么 |
|---|---|---|
| 1 包裹 | `createCatalogTool` 专用分支 | 压缩重放检查；给 `abortSignal` 挂 `aiCattyCancelExec`；调用执行器；按结果分成 SHELL_READINESS_UNKNOWN / 失败 / 成功三种形状。【源码】capabilityTools.ts:947-1038 |
| 2 渲染端校验 | `executeTerminalExecute` | 参数非空、sessionId 在作用域内、非 observer、本地黑名单预检（网络设备跳过）；调 `bridge.aiExec`；把 `exitCode` 缺失补成 `-1`（网络设备为 `null`）。【源码】infrastructure/ai/shared/toolExecutors.ts:66-129 |
| 3 IPC 处理 | `ipcMain.handle("netcatty:ai:exec")` | 校验发送者；observer 再拦一次；隐私会话校验；会话在主进程 `sessions` 中则就地执行，否则转发给 terminal worker（`proxyCattyExecToWorker`）。两条路都先 `getSessionBusyError` + `reserveSessionExecution(sessionId,"exec")` 拿会话锁，结束后释放。【源码】electron/bridges/aiBridge/cattyExecHandlers.cjs:32-103,114-162 |
| 4 选执行器 | 主进程分支或 worker `handleWorkerAiExec` | 按会话类型选：网络设备/串口 → `execViaRawPty`；有可写 PTY → 先 `ensureSessionShellKindForExec` 探测 shell 类型，再黑名单复查，再 `execViaPty`；无 PTY 但有 SSH client 且非单通道 → `execViaChannel`；都没有 → `No terminal stream or SSH client available for this session`。【源码】cattyExecHandlers.cjs:186-322；electron/terminalWorker/aiExec.cjs:144-327 |
| 5 PTY 执行 | `startPtyJob`（`execViaPty` 只是取它的 `resultPromise`） | 就绪等待 → 授权复核 → 写入探针/包装命令 → 解析哨兵 → 返回。见 §3.3–§3.5。【源码】electron/bridges/ai/ptyExec.cjs:55-1106 |

要点：

- 本地终端（node-pty）和 SSH shell 都走 `execViaPty`，用的是**用户正在看的那个 PTY**。用户能看到命令和输出。
- 主进程路径传 `execViaPty` 的选项里**没有** `enforceWallTimeout`（注释写明 Catty 不强制墙钟超时）；worker 路径透传 `payload.enforceWallTimeout === true`，Catty 的 IPC 不传，所以同样关闭。【源码】cattyExecHandlers.cjs:264-267；aiExec.cjs:272；cattyExecHandlers.cjs:87-97
- `proxyCattyExecToWorker` 在转发前还会调用 `rehydrateWorkerPromptForExec` 做“提示符预热”，失败直接返回错误；之后再查一次 observer。【源码】cattyExecHandlers.cjs:71-86

### 3.3 shell 就绪检测与发送前授权

发命令前要确认“shell 正停在空提示符上”。否则可能把命令打进密码提示、编辑器或半截输入里。

**1. 提示符等待（`waitingForPrompt`）**

- 条件：调用方传了 `getReadyPrompt`（会话有 `_promptTrackTail` 时才传）。【源码】cattyExecHandlers.cjs:251-254；ptyExec.cjs:86
- 每 50 ms 调一次 `getReadyPrompt()`（= `getFreshIdlePrompt(session) || getVisibleIdlePrompt(session)`），拿到非空提示符就记为 `expectedPrompt`，按它重新推断 shell 类型，然后进入授权复核。【源码】ptyExec.cjs:1024-1056
- 预算：`min(promptWaitTimeoutMs, 30000)`，默认 30 s。到时仍为空 → `finishUnready`。【源码】ptyExec.cjs:1025,1047-1053
- `getReadyPrompt` 抛异常 → `Could not inspect shell prompt; no command was sent`（code `SHELL_NOT_READY`）。【源码】ptyExec.cjs:1032-1036

**2. 超时后的判定（`classifyShellReadiness`）**

`finishUnready` 调 `classifyReadiness()`，只有返回 `"unknown"` 才给出可恢复结果，其余一律按“忙”硬拦。【源码】ptyExec.cjs:95-112

判为 busy（硬拦，code `SHELL_NOT_READY`）的情况：【源码】electron/bridges/ai/shellReadinessState.cjs:74-105

- 没有 session、有自己的任务在跑、传输已断；
- OSC 133 显示命令在跑（`osc133Ready === false`），或提示符正在重绘 / 续行 / 用户已在提示符上打了字；
- `waitingForInput` 或 `busy` 为真；`status` 为 `disconnected` / `stopped`；
- 最后一行像密码提示（`password:`、`[sudo] password for x:`、`passphrase`、`pin`、`Sorry, try again.`）；
- JumpServer 资产选择菜单。

其余情况判为 `unknown`：连接活着，没有忙的证据，只是提示符认不出（自定义主题、starship、root 提示符等）。

`SHELL_READINESS_UNKNOWN_MESSAGE` 原文（数组 `join(" ")`）：【源码】shellReadinessState.cjs:29-40

```text
Shell readiness unknown (SHELL_READINESS_UNKNOWN): the terminal connection is alive and no busy, pending-input, or credential-prompt signal was observed, but the prompt could not be recognized (custom theme, colored/starship/root prompt, or continuation). The command was NOT sent — never blind-type into a possible password prompt, editor, or half-typed command. This is a recoverable, non-terminal state, not a failed command. Read-only next steps: call get_environment or terminal_read_context to inspect the visible buffer, re-check readiness after the user presses Enter or a recognized prompt appears, reuse another idle session, or ask the user to confirm the prompt before retrying. Retrying once the prompt is recognized is safe.
```

包裹层把它变成**非错误**形状 `{ content:[{type:'text',text}], code:'SHELL_READINESS_UNKNOWN' }`，不写入完成去重，允许稍后重试。【源码】capabilityTools.ts:991-999

**3. 授权复核（`beforeInput`）**

- 提示符就绪后、写第一个字节前，调用 `beforeInput()`（主进程路径 = 隐私会话校验；worker 路径 = `checkWorkerExecution`，异步往返主进程）。【源码】ptyExec.cjs:964-1005；cattyExecHandlers.cjs:232；aiExec.cjs:234-237
- 复核超时 30 s → `Execution authorization timed out; no command was sent`（code `EXECUTION_NOT_AUTHORIZED`）。【源码】ptyExec.cjs:971
- 复核通过后再读一次提示符，若已变空 → `Shell prompt changed while checking authorization; no command was sent`。【源码】ptyExec.cjs:983-990

**4. 上一条命令的提示符还没回来**

上一条命令收到结束哨兵、但提示符迟迟不回时，PTY 被记入 `promptRecoveryPendingPtys`。只有两种情况会这样：Windows OpenSSH 的 cmd→PowerShell 路径（`waitForReturnedPrompt`，等 30 s `END_MARKER_PROMPT_WAIT_MS`）；或墙钟超时触发时已有 `pendingEnd`。下一次执行若 `expectedPrompt` 里仍提取不到空闲提示符，直接抛 `Terminal is still waiting for the shell prompt after the previous command`（code `SHELL_PROMPT_PENDING`）。【源码】ptyExec.cjs:37-38,118-131,202-206,240-243,440-452

**5. shell 类型探测**

- 执行前 `ensureSessionShellKindForExec`：远端会话还不知道 shell 类型时，开一个 exec 通道跑探测命令，默认超时 3 s，可被取消。【源码】electron/bridges/ai/sessionShellKind.cjs:45,434-460
- 进入 PTY 后，posix/fish 还会先发一个“活体探针”`buildLiveShellProbe`：读 `/proc/$PPID/comm`（或 `ps -p $PPID`），输出 `<marker>_P:<name>` 和 `<marker>_Q`，据此决定用 POSIX 还是 fish 包装。zsh/fish 跳过 bash 历史清理。【源码】electron/bridges/ai/liveShellProbe.cjs:7-50；ptyExec.cjs:661-681

### 3.4 命令包装、完成检测与退出码

**哨兵（marker）**：每次执行生成一个随机串 `__NCMCP_<base36 时间>_<32 位 hex>__`，派生出几种后缀行：【源码】ptyExec.cjs:114

| 后缀 | 谁打印 | 作用 |
|---|---|---|
| `_I` | 包装/探针开头 `printf '\n%s\n'` | 通知渲染端开始隐藏回显（另见 `onEchoSuppressionPrime` 提前经数据通道送一行 `_I`） |
| `_P:<name>` / `_Q` | 活体探针 | 回报父进程名（shell 类型）与探针结束 |
| `_S` | 包装命令，真正执行前 | 开始捕获输出的边界 |
| `_E:<rc>` | 包装命令，执行后 | 完成信号 + 退出码 |
| `_R` | `finish` 时若从未见到 `_S` | 通知渲染端取消隐藏（`onProbeAborted`） |

【源码】electron/bridges/ai/ptyExecHelpers.cjs:360-366；liveShellProbe.cjs:13；ptyExec.cjs:529-535；cattyExecHandlers.cjs:242-249

**POSIX 包装**（bash/zsh/sh/ash 等，`buildPosixWrapperBody`），逻辑等价于：【源码】ptyExecHelpers.cjs:325-367,403-449

```sh
 <M>=0; printf '\n%s\n' '<M>_I'
 : '<M>'; <M>_cmd='<用户命令，单引号转义>'; \
: '<M>'; { printf '\n%s\n' '<M>_S'; trap ':' INT; ( PAGER=cat SYSTEMD_PAGER= GIT_PAGER=cat LESS= eval "$<M>_cmd" ); __NCMCP_rc=$?; trap - INT; \
: '<M>'; printf '%s\n' '<M>_E:'"$__NCMCP_rc"; \
: '<M>'; <bash 历史清理>; \
: '<M>'; (exit $__NCMCP_rc); }
```

设计要点（源码注释原意）：

- 行首空格：配合 `HISTCONTROL=ignorespace` / `HIST_IGNORE_SPACE` 不进历史；另有 bash 专用的 `history -d` 清理。【源码】ptyExecHelpers.cjs:296-323,441-448
- `eval` 放在子 shell `( … )` 里：`exit`、`set -e`、`cd`、`export` 只影响子 shell，不会弄坏用户的登录 shell。代价是 `cd`/`export` 不跨调用保留，工具描述里已告诉模型。【源码】ptyExecHelpers.cjs:427-439
- `trap ':' INT`：Ctrl+C 只打断子进程，不打断包装组，保证 `_E` 一定能打印。【源码】ptyExecHelpers.cjs:422-426
- 关闭分页器：`PAGER=cat` 等，避免 `git log` 卡在 less。
- 命令字符串超过 350 字节时拆成多段 `printf`，每段 ≤300 字节；每个物理行都带 `: '<M>'`，以兼容 BusyBox 512 字节行编辑器并让回显过滤器能识别。【源码】ptyExecHelpers.cjs:327-354,356-359
- 写入前先发“清空当前输入行”前缀：POSIX `\x0b\x15`（Ctrl+K、Ctrl+U），PowerShell 一串 vi/emacs 清行键，cmd `\x1b`，raw 设备不发。`singleChannelSsh` 会话跳过。【源码】ptyExecHelpers.cjs:274-294；ptyExec.cjs:953

**其他 shell**：fish 用 `begin … end` + `function --on-signal INT` 在 Ctrl+C 时补打 `_E:130`；PowerShell 用 `Invoke-Expression`，退出码取 `$LASTEXITCODE`，否则 `$?` 映射 0/1，异常为 1；cmd 用 `call cmd /d /s /c` + `%errorlevel%`。【源码】ptyExecHelpers.cjs:375-401

**完成检测**（三条路，先到先得）：

1. **结束哨兵**（主路径）：`findEndMarker` 找 `<M>_E:` 后紧跟的数字。启动前要求它位于行首（防止把回显里的包装命令当完成）；`_S` 之后允许行内出现。数字即退出码，取不到数字就继续找。【源码】ptyExecHelpers.cjs:453-475；ptyExec.cjs:411-453
2. **提示符回落**：输出末尾恰好等于 `expectedPrompt`，前台等 250 ms（后台作业 30 s）仍如此 → `finish(output, null, null)`，退出码为 `null`，最终被补成 `0`（成功）。用于哨兵丢失但 shell 已回到提示符的情况。【源码】ptyExec.cjs:397-409,623-628
3. **启动前就看到 `_E`**：`_S` 没匹配上但 `preStartOutput` 里已有结束哨兵（回显被关等情况）→ 取最后一个 `_S` 之后到 `_E` 之前作为输出。【源码】ptyExec.cjs:730-743

**退出码规则**：

- 成功形状 `ok = exitCode===0 || exitCode===null`；`exitCode` 缺省补 0。【源码】ptyExec.cjs:622-631
- 失败形状 `exitCode` 缺省补 -1；取消时缺省 130。【源码】ptyExec.cjs:608-621
- 渲染端再补一次：普通会话缺失 → -1，网络设备/串口 → `null`。【源码】toolExecutors.ts:113,126
- 非 0 退出**不算工具失败**：`ok:false` 但没有 `error` 字段，`executeTerminalExecute` 走成功分支，模型看到 `{stdout, stderr, exitCode}` 自行判断。【源码】toolExecutors.ts:102-128

### 3.5 输出捕获与清洗

**订阅**：`subscribeToPtyData(ptyStream, onData)` 订阅 PTY 数据；`StringDecoder('utf8')` 处理跨块的多字节字符。【源码】ptyExec.cjs:170,635-659,795

**两个缓冲**：

- `output`：`_S` 之后的原始文本，用于找哨兵、算 stdout。上限 `captureLimitChars` = 前台 1 MiB 字符（`DEFAULT_FOREGROUND_PTY_CAPTURE_CHARS`），后台作业 256 KiB 字符；超出丢头保尾（`appendBoundedOutput`）。【源码】ptyExec.cjs:36,132-134,519-524；ptyExecHelpers.cjs:500-519
- `visibleOutput`：去掉控制序列后的可见文本，给后台作业轮询用，`outputBaseOffset` 记录已丢弃的字符数。【源码】ptyExec.cjs:465-517
- 启动前的 `preStartOutput` 同样限 1 MiB，`pendingStart` 只留 `marker.length + 256`。【源码】ptyExec.cjs:745-754

**回显处理**：

- 命令回显：`_S` 匹配成功后，取**最后一个** `_S` 行之后的内容作为输出起点，回显的包装命令自然被丢弃。【源码】ptyExec.cjs:701-727
- 用户看到的终端：包装命令的回显由渲染端 preload 的 `filterMcpChunk` 按行过滤（含 `__NCMCP_` 的行整行丢弃，跨块拼接，`_I/_Q` 开始隐藏、`_S/_E/_R` 结束隐藏，单行缓冲上限 64 KiB）。随后主进程经 `netcatty:data` 发一条 `syntheticEcho`（`formatSyntheticEcho` 把 `\n` 统一成 `\r\n`），让用户看到干净的原始命令。【源码】electron/preload.cjs:111-330；shellUtils.cjs:57-66；cattyExecHandlers.cjs:256-263

**最终清洗**（`normalizePtyOutput`）：【源码】ptyExecHelpers.cjs:477-498；ptyExec.cjs:588-607

1. `stripAnsi`：去 OSC、控制串（DCS/APC 等）、CSI、短 ESC 序列。【源码】shellUtils.cjs:49-55
2. 删除所有 `\r`（行尾统一为 `\n`）。
3. `stripMarkers`：删掉含本次 marker 的整行（只认本次的 marker，用户输出里出现 `__NCMCP_demo` 不受影响）。
4. 末尾若等于 `expectedPrompt`，切掉。
5. `trim()`。

之后在渲染端还有一层 `fitTerminalExecuteResultForModel`（脱敏 → `compressVerboseText` → 头尾截断，§2.2 / §4.1）。

**raw 执行（网络设备/串口）**：不发 marker。写入命令后靠**空闲判定**结束：默认 `idleMs=3000`，前 2 个数据块按 2 倍算；清洗时去 ANSI、去 `\r`，首行若等于或以命令结尾则视为回显删除；`exitCode` 恒为 `null`。【源码】ptyExec.cjs:1331-1420

### 3.6 并发与串行规则

AI SDK 会把同一步的所有 tool call 用 `Promise.all` 并发执行。Netcatty 在两层把它们排成串行。【源码】infrastructure/ai/shared/sessionExecutionQueue.ts:1-29

**第 1 层：渲染端会话队列**（主要机制）

- 键：`resolveSessionQueueKey`。只读的 `harness.*` 工具不排队（返回 `null`）；参数里有 `sessionId` 时键为 `<chatSessionId>:<sessionId>`；否则为 `<chatSessionId>:<toolName>`。【源码】capabilityTools.ts:812-826
- 结果：同一聊天里，对**同一终端会话**的所有工具（execute、start、poll、sftp_*…）严格按模型发出的顺序执行；不同会话之间并行；没有 sessionId 的工具按工具名串行（例如两次 `vault_hosts_update` 依次跑）。
- `reserveSessionSlot` 在 `execute` 入口**同步**占位，所以顺序由模型输出顺序决定，与各自审批何时通过无关；`slot.ready` 等前一位 `release()`；任务抛错不会卡住队列。【源码】sessionExecutionQueue.ts:33-95；capabilityTools.ts:929-942,1277-1279
- 注意：SDK 审批发生在 `execute` 之前（§3.1 第 3 步），所以多个审批弹窗可能同时出现，但真正执行仍然排队。

**第 2 层：主进程会话锁**（兜底）

- `reserveSessionExecution(sessionId, kind)`：每个终端会话同时只允许一个执行（`exec` 或 `job`）。占用时返回 `Session already has another command in progress. …` 或 `… a long-running command in progress. …`。【源码】electron/bridges/mcpServerBridge/backgroundJobs.cjs:174-204
- worker 里另有 `activeSessionJobs`：后台作业在跑时，同会话的 `terminal_execute` 直接拒绝。【源码】aiExec.cjs:121-127,173-174
- 同一聊天内还有 `beginChatExecution` 限制“一个聊天同时只有一条命令在等审批或启动”（错误文案见 §2.2）。【源码】electron/bridges/mcpServerBridge.cjs:965-975

### 3.7 超时常量

| 名称 | 值 | 作用 | 【源码】 |
|---|---|---|---|
| `commandTimeoutMs`（设置“命令超时”） | 默认 60 s，范围 1 s–24 h | 前台命令的**无输出超时**；每收到输出就重置；到时发 Ctrl+C，返回 `Command timed out after <N>s without output` | infrastructure/ai/types.ts:461-471；electron/bridges/mcpServerBridge.cjs:189,752；ptyExec.cjs:208-220 |
| 启动超时 | 前台 = `commandTimeoutMs`；后台 30 s | 写完输入后到 `_S` 出现；到时 Ctrl+C，`Command startup timed out — start marker never arrived` | ptyExec.cjs:250-279,883-891 |
| 墙钟超时 | `commandTimeoutMs` | 仅 `enforceWallTimeout` 时启用（MCP 路径），Catty 关闭 | ptyExec.cjs:222-248 |
| 提示符就绪等待 | ≤30 s，轮询 50 ms | §3.3 | ptyExec.cjs:1024-1056 |
| 授权复核 | 30 s | §3.3 | ptyExec.cjs:971 |
| `_E` 后等提示符 | 30 s（`END_MARKER_PROMPT_WAIT_MS`） | 仅 cmd→PowerShell 路径 | ptyExec.cjs:37,444-452 |
| 提示符回落 | 前台 250 ms；后台 30 s | §3.4 完成检测 2 | ptyExec.cjs:397-409 |
| 取消重发 | 150 ms 补发一次，之后每 5 s；30 s 强制结束 | §3.9 | ptyExec.cjs:135-136,345-395 |
| 写入背压 | 前台 `commandTimeoutMs`；后台 30 s | `drain` 未到 → `Terminal input timed out waiting for drain` | ptyExec.cjs:923-933 |
| 大输入节流 | >1 KiB 时每批 128 字符、间隔 30 ms（仅探针/堡垒机模式） | 防止 shell 输入队列溢出 | ptyExec.cjs:902-910 |
| shell 类型探测 | 3 s | exec 通道探测 | sessionShellKind.cjs:45 |
| raw 空闲 | 3 s（前 2 块 6 s） | 网络设备/串口完成判定 | ptyExec.cjs:1334,1411-1419 |
| 后台作业总超时 | `max(设置值, 1 h)` | §3.8 | aiExec.cjs:42 |
| RPC 超时 | 默认 30 s；longRunning = `max(30 s, 操作 60 s + 5 s)`；confirm 模式需审批再加 110 s | 主进程 RPC 等待 | electron/capabilities/rpcTimeouts.cjs:26-66；electron/capabilities/constants.cjs:38-45 |
| SDK `toolMs` | `max(15 min + 90 s, commandTimeoutBudget)`，其中 `commandTimeoutBudget = commandTimeoutMs + (confirm ? 15 min : 0) + 90 s` | 单个工具调用在 SDK 层的超时 | infrastructure/ai/harness/streamTimeouts.ts:19-49；infrastructure/ai/shared/approvalConstants.ts:8 |
| SDK `stepMs` / `totalMs` / `chunkMs` | `stepMs = max(10 min, 响应空闲(默认 2 min)+90 s + commandTimeoutBudget)`；`totalMs = max(30 min, stepMs × maxIterations)`；`chunkMs = max(响应空闲, commandTimeoutBudget)` | 整轮/单步/流块超时 | streamTimeouts.ts:19-49 |

SDK `toolMs` 超时后 `execute` 内部如何收尾（是否触发 `abortSignal`）【未确认】（AI SDK 源码不在仓库，未安装 node_modules）。

### 3.8 长时间运行命令：terminal_start / poll / stop

`terminal_execute` 只适合 ≈60 s 内结束的命令（描述里写明）。更长的命令走后台作业三件套。工具字段与返回见 §2.2，这里讲机制。

**启动**（`netcatty/jobStart` → worker `handleWorkerAiJobStart`）：

- 复用同一个 `startPtyJob`，区别只在参数：`maxBufferedChars = 256 KiB`（打开后台模式）、`normalizeFinalOutput = false`、`timeoutMs = max(设置值, 1 h)`。其余（就绪等待、授权复核、探针、包装、回显过滤、合成回显）与前台相同。【源码】aiExec.cjs:495-544
- 命令仍然在**用户可见的 PTY** 里跑（返回 `outputMode:'foreground-mirrored'`）。作业期间该终端被占用，用户也能看到输出。【源码】aiExec.cjs:591-600
- 启动即返回 `jobId`，不等完成。`activeSessionJobs.set(sessionId, jobId)` 占住会话，完成/失败/取消时删除。【源码】aiExec.cjs:416,557-589
- 后台模式的差异：启动超时固定 30 s；提示符回落延迟 30 s（避免子 shell/REPL 的同款提示符被误判为完成）；写入背压 30 s。【源码】ptyExec.cjs:260-262,400-404,932

**结果判定**（`resultPromise.then`）：`error==='Cancelled'` 或含 `forced` → `cancelled`；其他 `error` → `failed`；`exitCode` 为非 0 数字 → `failed` + `Command exited with code <N>`；否则 `completed`。输出用 `storeCompletedWorkerJobOutput` 存入作业，最多 256 KiB 字符。【源码】aiExec.cjs:557-582

**轮询**：`getSnapshot()` 在 `_S` 出现前返回空输出和 0 偏移，防止前置噪声推进 `nextOffset`；之后返回 `visibleOutput` 与 `outputBaseOffset`。`serializeBackgroundJob` 从调用方给的 `offset` 起切片，并折叠 `\r` 进度条。完成的作业保留 10 分钟。【源码】ptyExec.cjs:1062-1077；electron/bridges/ai/backgroundJobOutput.cjs:3-5,108-181

**停止**：`handleWorkerAiJobStop` 对 `running` 作业调 `handle.cancel()`（即 `requestCancel`，§3.9），立刻把状态标成 `stopping`、`error:'Cancellation requested'` 并返回快照；最终状态要靠下次轮询看到。作业不属于本聊天时返回 `Background job not found`。【源码】aiExec.cjs:614-632

**渲染端附加处理**（只对 poll）：流式监控命令限流、批次外存、去重，见 §2.2 与 §4.2。【源码】capabilityTools.ts:1104-1175

### 3.9 取消与 bypassesChatCancel

**用户点“停止”时**，`stopAgentTurn` 并行做 4 件事：【源码】infrastructure/ai/harness/agentStop.ts:31-63

1. `abortController.abort()`：中止 `streamText`，SDK 把 `abortSignal` 传给每个进行中的 `execute`。
2. `clearAllPendingApprovals(chatSessionId)`：撤掉待审批弹窗。
3. `aiCattyCancelExec(chatSessionId)` → IPC `netcatty:ai:catty:cancel`：`cancelPtyExecsForSession`（取消本聊天所有进行中的 PTY/exec/raw 执行）、`cancelSftpOpsForSession`、取消 worker 后台作业。【源码】electron/bridges/aiBridge/cattyExecHandlers.cjs:329-352
4. `aiSetChatSessionCancelled(chatSessionId, true)` → `applyChatSessionCancelled`：把聊天标为已取消，并再次取消 PTY 执行、主进程与 worker 后台作业、待审批、SFTP 操作。【源码】electron/bridges/mcpServerBridge.cjs:3107-3126

新一轮开始时 `clearChatSessionCancelled` 清掉标记。【源码】agentStop.ts:68-73

**进行中的工具怎么收尾**：

- 还没开始：`execute` 入口看到 `abortSignal.aborted` → `{ error: 'Tool call cancelled before it could start.' }`。注意这个检查在 `await slot.ready` **之前**，只查一次。【源码】capabilityTools.ts:938-942
- `terminal_execute` 进行中：`abortSignal` 的监听器再调一次 `aiCattyCancelExec`。PTY 侧 `requestCancel()`：
  - 还在等提示符或等授权：立即 `finish('', 130, 'Cancelled')`，什么都没写进终端。【源码】ptyExec.cjs:345-351
  - 已收到 `_E`：不再发 Ctrl+C（命令已完成，不打扰刚恢复的提示符）。【源码】ptyExec.cjs:352-356
  - 命令在跑：写 `\x03`；150 ms 后补发一次；之后每 5 s 重发；看到提示符回来就结束为 `Cancelled`；30 s 仍未结束 → `Cancelled (forced — process may still be running)`。启动前取消且没有已知提示符时，2 s 后直接结束。【源码】ptyExec.cjs:357-395,755-761,770-778
  - Ctrl+C 只作为终端数据发送，不发 SSH signal 请求（OpenSSH 会拒绝并污染日志）。【源码】ptyExec.cjs:301-343
- 探测阶段（`ensureSessionShellKindForExec`）、worker 授权复核、worker 提示符预热都登记在 `activePtyExecs` 里，也能被取消。【源码】cattyExecHandlers.cjs:214-221；aiExec.cjs:48-64；mcpServerBridge.cjs:1917-1945
- SDK 收到中止后如何处理仍在等待的 `execute` Promise（结果是否还写回 UI）【未确认】（AI SDK 源码不在仓库）。
- 主进程路径（会话不在 worker）里，`netcatty:ai:exec` 处理器本身不检查 `isChatSessionCancelled`；中止后才从队列放行的 `terminal_execute` 是否还会写入终端【未确认】（代码上 `aborted` 只在排队前检查一次，需运行验证）。【源码】capabilityTools.ts:936-971；cattyExecHandlers.cjs:114-162

**`bypassesChatCancel` 的含义**：只在主进程 RPC 权限判定里生效。`write && !bypassesChatCancel && chatSessionCancelled` → 直接拒绝，文案 `Operation cancelled: the SDK agent session was stopped.`。【源码】electron/capabilities/policy.cjs:8,54-66；electron/bridges/mcpServerBridge/capabilityRpcDispatch.cjs:165-172

- 读工具一律 `bypassesChatCancel=true`（取消后仍可读）。
- 77 个 Catty 工具里，写工具中只有 `terminal_stop` 和 `session_close` 为 `true`（取消后仍能停作业、关会话）；`terminal_execute`、`terminal_start`、SFTP 写、Vault 写等均为 `false`。各工具取值见 §2 每个工具的 policy 行。【源码】infrastructure/ai/harness/generated/cattyToolSpecs.json（本文 §2.1 `session_close`、§2.2 `terminal_stop` 的 policy 行）

### 3.10 本地终端、SSH 与其他会话的差异

| 会话类型 | 执行器 | 用户可见 | 退出码 | stderr | 特殊点 |
|---|---|---|---|---|---|
| 本地终端（node-pty） | `execViaPty` | 是 | 有 | 合并进 stdout | `shellKind==='unknown'`（非 bash/zsh/sh/fish/pwsh/cmd）直接拒绝【源码】cattyExecHandlers.cjs:187-193 |
| SSH shell | `execViaPty` | 是 | 有 | 合并进 stdout | 先用 exec 通道探测登录 shell；Windows OpenSSH / 堡垒机按单个码点写入（`bastionKeystrokes`）；`singleChannelSsh` 不发清行前缀【源码】cattyExecHandlers.cjs:217-242 |
| SSH 无 PTY（兜底） | `execViaChannel`（新开 exec 通道） | 否 | 有 | 分开 | 输出硬上限 1 MiB 字节；单通道 SSH 不可用【源码】cattyExecHandlers.cjs:278-303；ptyExec.cjs:1117-1310 |
| Mosh | `execViaPty` | 是 | 有 | 合并 | 运行时 protocol 为 `mosh`，不按网络设备处理【源码】cattyExecHandlers.cjs:164-171 |
| 网络设备（`deviceType:network` 的 SSH） | `execViaRawPty` | 是 | `null` | — | 不包装、不发 marker，空闲 3 s 判完成；跳过黑名单【源码】cattyExecHandlers.cjs:197-208；toolExecutors.ts:81-99 |
| 串口 | `execViaRawPty` | 是 | `null` | — | YMODEM/ZMODEM 传输中拒绝【源码】cattyExecHandlers.cjs:305-319 |
| VNC/RDP | 不支持 | — | — | — | worker 返回 `Remote desktop (VNC) sessions do not support terminal command execution.`（RDP 同理）【源码】aiExec.cjs:178-183 |

PTY 路径里 stdout/stderr 无法区分，`stderr` 恒为 `""`。【源码】ptyExec.cjs:610-632

### 3.11 会话未连接时的行为

- **环境里仍然列出**：断开或重连中的会话保留在 `get_environment` 结果里，`connected:false`。说明文字告诉模型：SSH 自动重连保持同一 sessionId，等待后重试；不活跃的断开标签可能需要用户操作。【源码】mcpServerBridge.cjs:3004-3039,3062
- **执行时**：
  - 会话对象不存在 → `Session not found`。【源码】cattyExecHandlers.cjs:41-43；aiExec.cjs:169-172
  - 会话在但没有可写流也没有 SSH client → `No terminal stream or SSH client available for this session`。【源码】cattyExecHandlers.cjs:321-322
  - 有 PTY 但状态为 `disconnected`/`stopped`：走提示符等待的会话（有 `_promptTrackTail`）在 30 s 后被判为 busy → `SHELL_NOT_READY`，命令不发送。【源码】shellReadinessState.cjs:95；ptyExec.cjs:1047-1053
  - 执行中流关闭 / 进程退出 / 流出错 → `Stream closed unexpectedly` / `Process exited` / `Stream error: <msg>`，并带上已捕获的输出；若已收到 `_E`，按正常完成返回。【源码】ptyExec.cjs:813-852
  - exec 通道中途断开 → `Command terminated unexpectedly (connection lost or signal)`。【源码】ptyExec.cjs:1269
- **恢复手段**：模型可调 `session_reconnect` / `session_recover`（§2.1）；`session_recover` 的 `inspectRecovery` 在未连接时把 `shellReady` 报为 `false`。【源码】mcpServerBridge.cjs:1960-1980

## 4. 工具结果的上下文处理

工具结果在进入模型前后共经过 4 道处理：执行层缓冲上限 → 结果层裁剪/去重/外存（每次调用）→ 步骤层压缩与清理（每次请求模型前）→ 整轮压缩（预算超限或 413 时）。

### 4.1 结果截断规则

**第 1 道：执行层缓冲**（防止内存爆）

- 前台 PTY 只保留最后 1 MiB 字符；后台作业 256 KiB 字符；exec 通道 1 MiB 字节硬上限（超出报错）。见 §3.5。

**第 2 道：结果层裁剪**（每次 `execute` 返回前）

- 通用：`fitCapabilityResultForModel` → `fitLargeToolResultForModel`，**逐个字符串字段**处理：先 `redactSecretsForModel` 脱敏；`terminal.*` 与 `harness.terminal.read_context` 再跑 `compressVerboseText`；仍超过 `maxStringChars` 时 `truncateTextWithHeadAndTail` 截断（约 20% 头 + 80% 尾），原文存入 ToolOutputStore 并追加句柄说明。【源码】capabilityTools.ts:199-238；infrastructure/ai/harness/toolResultFitting.ts:17-140
- `maxStringChars`：设置“工具输出上限”，默认 24 000，范围 2 000–200 000；模块兜底 8 000（`MAX_LIVE_TOOL_STRING_CHARS`）。【源码】domain/aiToolOutputLimit.ts:11-38；toolResultFitting.ts:5
- 不裁剪：`tool_output_read`、`remote_desktop_read_screen`、`remote_desktop_act`。【源码】capabilityTools.ts:208-214
- `terminal_execute` 专用：`fitTerminalExecuteResultForModel`，stdout 上限 = 设置值，stderr 上限 = `min(设置值, max(2 000, 设置值/2))`。见 §2.2。【源码】infrastructure/ai/harness/terminalCompression.ts:9-116
- SFTP 读（capabilityId 含 `sftp` 且含 `read`）：`content` 超过上限（默认 24 000，`MAX_LIVE_SFTP_READ_CHARS`）时**整体换成预览**：`{ ok:true, path, preview, totalChars, handleId, note:'Full file content is available only until the app closes. Use tool_output_read now.' }`。【源码】capabilityTools.ts:197,1197-1251
- `url_fetch` 先按自己的 `maxLength`（默认 50 000）截断并加 `[Content truncated]`，再走通用裁剪。见 §2.7。

`compressVerboseText` 与 `truncateTextWithHeadAndTail` 的细节见 §2.0-6、§2.0-7。

**第 3 道：步骤层压缩**（每次请求模型前，`prepareStep` → `prepareStepContext` → `compressMessagesForRequestTooLargeRetry(preserveAttachments:true, maxToolResultChars)`）【源码】cattyTurnDriver.ts:568-610；contextManager.ts:440-447

- tool-result 文本上限 = `设置值 + max(2 048, 设置值 × 0.5)`（默认 24 000 + 12 000 = 36 000）。留出余量是为了给 JSON 包装留空间，保证“已经裁剪过的结果”不会被二次截断，也让实时结果（`json`）与历史重放结果（`text`）字节一致，不破坏提示缓存。【源码】infrastructure/ai/requestPayloadCompression.ts:205-293
- 普通 text 部分上限 8 000（`RETRY_MAX_MESSAGE_TEXT_CHARS`）。【源码】requestPayloadCompression.ts:5,200-203

**第 4 道：413 重试**

- 请求返回 HTTP 413 时，turn driver 强制压缩并重试一次；此时 `maxToolResultChars` 传 `undefined`，tool-result 文本降到 4 000（`RETRY_MAX_TOOL_RESULT_CHARS`），图片替换为 `[image omitted for request size: filename=…, mediaType=…]`。【源码】cattyTurnDriver.ts:431,620-640；requestPayloadCompression.ts:4,214-229,281-292
- 重试前若已有工具进展，已完成的 `terminal_execute`/`terminal_start` 会被**重放**而不是再执行一次（§4.2）。

### 4.2 重复调用去重

**实例范围**：`ToolResultDedup` 在每次 `runTurnInternal`（即用户发一条消息开始的一轮）里新建，并立即 `beginTurn()`。所以去重只在**同一轮的多个步骤之间**有效，跨轮不保留；轮号恒为 1，文案实际总是 `turn 1`。【源码】infrastructure/ai/harness/agentRuntime.ts:135-140；toolResultDedup.ts:10-35

**提示文案**：`[cached] same as turn <N> for <toolName>`（返回**字符串**而不是对象，随后仍经过 §4.1 裁剪）。【源码】toolResultDedup.ts:97-99；capabilityTools.ts:182-195

**哪些工具去重、指纹是什么**：

| 工具 | 指纹内容 | 【源码】 |
|---|---|---|
| `get_environment` | `chatSessionId`、`workspaceId`、会话数（竖线连接） | capabilityTools.ts:1178-1195 |
| `terminal_poll` | `jobId`、`outputBaseOffset`、`nextOffset`、`status`、`hash(output)` | capabilityTools.ts:1155-1175 |
| `sftp_read_file`（及其他 `sftp*read*`） | `sessionId`、`path` | capabilityTools.ts:1197-1214 |
| `workspace_get_info`、`terminal_read_context`、`url_fetch` | 见 §2.7 各条 | capabilityTools.ts:348-466,798-806 |

`hashToolResult` 是 FNV-1a 32 位哈希（base36）；缓存条目只保存 160 字符预览。【源码】toolResultDedup.ts:88-95,116-138

注意 `sftp_read_file` 的指纹不含内容哈希：同一轮里文件被改写后再读，仍会得到 `[cached]`。这是源码现状，移植时可考虑加入 `mtime` 或内容哈希。【源码】capabilityTools.ts:1200-1203

**写操作重放**（另一种去重，只在 413 重试时启用）：

- `terminal_execute` 和 `terminal_start` 成功（或带输出的失败）后，用 `(chatSessionId, sessionId, command)` 记录结果。【源码】toolResultDedup.ts:37-41,106-114；capabilityTools.ts:1021,1033,1262-1269
- 413 重试时 `enableWriteReplay(preservedFingerprints)`：同样的命令不会再执行，而是返回记录的结果并加 `replayedCompletedResult:true` 与 `note`。已保留在 UI 历史中的那几条会被预先消费，避免重放两次。【源码】cattyTurnDriver.ts:631-664,724；toolResultDedup.ts:51-71
- `SHELL_READINESS_UNKNOWN` 不记录（命令没发出去）。【源码】capabilityTools.ts:988-999

**每轮读取预算**：`tool_output_read` 每轮最多读 24 000 字符（`takeBudget`），超出返回 `This turn has reached its 24000-character saved-output read budget. …`。见 §2.7。

### 4.3 大输出外存与 tool_output_read

**什么时候存**：

| 场景 | 存什么 | 追加给模型的提示 | 【源码】 |
|---|---|---|---|
| 任意字符串字段超上限 | 该字段原文 | `[tool output handle: capability=<id> field=<路径> chars=<原长> truncated for model context handleId=<id> restartPersistence=unavailable (read before closing the app)]` | toolResultFitting.ts:96-140 |
| `terminal_execute` 被截断 | `command + stdout + stderr` 全文 | `[output handle: session=… command=… stdout=<原长> chars truncated for model context handleId=… …]` | terminalCompression.ts:9-116 |
| SFTP 读超上限 | 文件全文 | 整个结果换成 `preview + handleId + note` | capabilityTools.ts:1216-1240 |
| 监控类 poll 批次被截短 | 批次原文 | `[monitor batch archived before shortening: rawChars=<n> handleId=<id>]` + 两行说明 | capabilityTools.ts:1133-1147 |

**存储**：`ToolOutputStore`，每个 `AgentRuntime` 按聊天会话取一个实例。上限：单个句柄 4 000 000 字符；每聊天 64 个 / 8 000 000 字符；全局 256 个 / 32 000 000 字符；TTL 30 分钟。默认不配置 `persistence`、`spillThresholdChars=0`，即只在内存，应用关闭即失。【源码】toolOutputStore.ts:64-77,116-127；agentRuntime.ts:60,138

**收尾**：每次 `execute` 结束都 `flush(chatSessionId)`，并用 `resolveRestartPersistenceNotices` 改写提示里的 `restartPersistence=…` 字样。【源码】capabilityTools.ts:1272-1275

**提醒模型**：从第 2 步起，`prepareStepContext` 查 `listPendingHandles`；若某句柄所在的结果已被清理掉（上下文里找不到这个 id），就在消息末尾追加一条 user 消息 `[Tool output handles available: <id>, …]`。【源码】contextManager.ts:457-494

**读取**：`tool_output_read`（参数、模式、每次 12 000 / 每轮 24 000 上限、错误文案见 §2.7）。整轮压缩时也会把未读句柄列表交给摘要器。【源码】cattyTurnDriver.ts:415-431

### 4.4 错误结果格式

模型看到的错误都是 JSON 对象（或 JSON 字符串）。常见形状：

| 来源 | 形状 | 【源码】 |
|---|---|---|
| RPC 返回 `ok:false` | `{ error: <msg> }`，`msg` 为空时用 `'Capability call failed.'`（丢弃 `ok`、`code`） | capabilityTools.ts:145-159 |
| bridge 缺失 / 无 RPC 绑定 | `{ error: 'Capability bridge is unavailable in this environment.' }` / `{ error: 'Capability "<id>" has no RPC binding.' }` | capabilityTools.ts:151-153,1062-1064 |
| 本地执行器未注册 | `{ error: 'No local executor registered for "<id>".' }` | capabilityTools.ts:807-808 |
| 未开始就被取消 | `{ error: 'Tool call cancelled before it could start.' }` | capabilityTools.ts:938-940 |
| `terminal_execute` 失败且有输出 | `{ error, stdout, stderr, exitCode, command, sessionId }`，各字段都经过裁剪 | capabilityTools.ts:1000-1022 |
| `terminal_execute` 失败无输出 | `{ error }` | capabilityTools.ts:1000 |
| `terminal_execute` 非 0 退出 | **不是错误**：`{ stdout, stderr, exitCode≠0, command, sessionId }` | toolExecutors.ts:117-128 |
| 提示符认不出 | **不是错误**：`{ content:[{type:'text',text}], code:'SHELL_READINESS_UNKNOWN' }` | capabilityTools.ts:991-998 |
| 后台作业 | `{ ok:true, status:'failed', error:'Command exited with code <N>' … }` | aiExec.cjs:575-579 |
| `execute` 抛异常 | SDK 产生 `tool-error`，UI 文本为 `formatToolErrorContent`：`{"error":"<message>"}`，兜底 `Tool execution failed.` | cattyStreamProcessor.ts:659-667；infrastructure/ai/aiChatStreamingSupport.ts:91-99 |
| 用户拒绝审批 | UI 追加“被拒绝”结果；模型侧内容由 SDK 生成【未确认】具体文本 | cattyStreamProcessor.ts:613-622,668-672 |

**错误判定**（`isToolResultError`，决定 UI 标红、是否阻断会话）：对象含字符串 `error`，或 `ok === false` → 错误；`code === 'SHELL_READINESS_UNKNOWN'` 永远不算错误；字符串会先尝试 `JSON.parse` 再判断。【源码】aiChatStreamingSupport.ts:101-135

上下文清理器里另有一个更宽的判定：文本里只要包含 `error`（不分大小写）就算错误，错误结果不参与清理。【源码】staleContextPruner.ts:203-229

### 4.5 结果在后续轮次中的压缩与清理

每次请求模型前（每一步），`prepareStepContext` 依次做：【源码】contextManager.ts:418-496

1. `repairToolMessageIntegrity`：修复 tool_call/tool_result 不配对（避免 provider 400）。
2. `pruneStaleToolContext`（见下）。
3. 步骤层压缩（§4.1 第 3 道）。
4. `applyStepBudgetGuard`：仍超预算时从头部删旧消息，保护最近若干条。
5. 补发未读句柄提示（§4.3）。

**`pruneStaleToolContext` 规则**：【源码】staleContextPruner.ts:342-451

- **始终执行**：远程桌面截图最多保留最近 2 张（`MAX_RETAINED_REMOTE_SCREEN_IMAGES`），更早的换成 `[earlier remote desktop screenshot omitted: sessionId=…, capturedAt=…, crop=…]`；工具调用参数做脱敏。【源码】staleContextPruner.ts:5-9,85-200,355-358,421
- **只在预算压力下执行**（`underBudgetPressure`：估算输入 token ≥ 压缩阈值，或强制/413）：【源码】contextManager.ts:168-187；contextBudget.ts:34-98
  - 同一读目标（`terminal_poll` 的 jobId+offset、`terminal_read_context` 的会话+范围、SFTP 读的会话+路径、附件 id）只留最新一次，旧的换成 `[superseded read: <key>]`。【源码】staleContextPruner.ts:255-285,424-430
  - 每个终端会话的 `terminal_execute` 只留最近 2 次，更早的换成 `[earlier terminal output omitted: command=<脱敏后的命令>]`。【源码】staleContextPruner.ts:287-292,398-417,431-434
  - 距今超过 10 个用户轮的只读工具结果（工具名含 read/get/list/search/fetch/inspect/status/info/poll 且不含写动词）换成 `[older tool result omitted: tool=<名>, chars=<n>]`。【源码】staleContextPruner.ts:244-253,435-439
  - 距今 ≥3 个用户轮且超过 4 000 字符的结果，缩成头 1 500 + `[... tool result shortened: <n> chars omitted ...]` + 尾 1 500。【源码】staleContextPruner.ts:440-442
  - 错误结果不动。

**整轮压缩**：预算超限时在轮前做 LLM 摘要（`compactCattyMessages`），并把未读句柄与会话状态一并交给摘要器。摘要提示词与流程属于附录 E 的范围。【源码】cattyTurnDriver.ts:410-431

**压缩阈值**：`threshold = 上下文窗口 − 有效最大输出 − 缓冲 − 150`；缓冲 = `min(max(最大输出, ⌈0.2 × (窗口 − 最大输出)⌉), 15 000)`；有效最大输出 = `min(设置值(默认 4 096), max(256, 窗口 × 0.25))`。【源码】contextBudget.ts:8-51

### 4.6 图片类结果

- 只有 `remote_desktop_read_screen` 和 `remote_desktop_act` 产出图片。它们自定义 `toModelOutput`，把截图作为 file 内容放进 tool-result。【源码】capabilityTools.ts:913-915,1283-1286
- 模型不支持视觉 → 直接返回 `VISION_UNSUPPORTED` 错误，不截图。见 §2.7。
- provider 不支持多模态 tool-result（OpenAI Chat Completions）→ 截图先进 `pendingScreenImages` 队列，下一步 `prepareStep` 里由 `drainPendingRemoteScreenImagesIntoMessages` 作为合成 user 消息附上（文本以 `[Captured remote desktop frame:` 开头），tool-result 文本后加 `[Screenshot attached in the following user message for Chat Completions compatibility.]`。【源码】capabilityTools.ts:114-126；cattyTurnDriver.ts:568-572；staleContextPruner.ts:8,73-83
- 保留策略：最近 2 张，见 §4.5。413 重试时所有图片都换成文字占位，见 §4.1。
- 用户附件里的图片在步骤层压缩中保留（`preserveAttachments:true`）。【源码】contextManager.ts:440-446

## 5. Metcatty 映射

本节的 Metcatty 路径相对 `Metcatty/` 仓库根，标注为【Metcatty】。

### 5.1 现状

**AI 部分**只有 2 个工具：

| Metcatty 工具 | 实现 | 对应 Netcatty | 主要差距 |
|---|---|---|---|
| `run_command`（参数 `command`、`reason`） | 用户审批后二选一：“运行”= `session.execute(command)`（**不在可见终端里**，单独开进程/exec 通道）；“键入终端”= `session.send(command + "\r")`，不捕获输出 | `terminal_execute` | 不可见、无就绪检测、无 marker、超时/取消/退出码有缺陷（D-06/D-07），键入走广播（D-08），输出只截尾 12 000 字符 |
| `read_terminal`（参数 `lines`） | `snapshotText(lines:)`，限 5–400 行 | `terminal_read_context` | 只取尾部；靠 `selectAll()` 读缓冲，会破坏选区（D-17） |

【Metcatty】Sources/MetcattyCore/AIClient.swift:77-105；Sources/Metcatty/AI/AIAgentModel.swift:139-178；Sources/Metcatty/Terminal/TerminalSession.swift:162-192

**调度方式**：`runLoop` 最多 16 步；同一步多个工具调用**严格串行**（`for call in calls { await handle(call) }`）；非流式请求，120 s 超时；无结果裁剪、无去重、无外存、无上下文压缩。【Metcatty】AIAgentModel.swift:114-137；AIClient.swift:107-139

**可复用的非 AI 模块**：

| 能力 | Metcatty 模块 / API | 【Metcatty】 |
|---|---|---|
| 会话列表、活动会话 | `AppModel.tabs: [WorkspaceTab]`、`WorkspaceTab.sessions`、`AppModel.activeSession` | Sources/Metcatty/App/AppModel.swift:56,105-107；Sources/Metcatty/Terminal/Workspace.swift:40,81 |
| 会话类型 | 只有 `SSHSession` 与 `LocalSession`（Telnet/Mosh/ET/Serial 主机目前都落到 `LocalSession`） | AppModel.swift:114-122；Sources/MetcattyCore/Models.swift:35-48 |
| 会话状态 | `SessionStatus`：`connecting / connected / closed / failed` | TerminalSession.swift:13-25 |
| 终端输入 | `deliverInput(_:)`（只发本会话）、`send(_:)`（经 SwiftTerm → `send(source:data:)`，开广播时扇出） | TerminalSession.swift:110-118,331-337 |
| 终端输出 | `receive(_:)`：字符集解码 → 会话日志 → 关键字高亮 → `view.feed` | TerminalSession.swift:98-108 |
| 屏幕读取 | `snapshotText`、`visibleScreenText`、`terminalContentSnapshot(region:)`、`isAlternateScreenActive` | TerminalSession.swift:162-232 |
| SSH 连接 | `SSHSession.connection?.client`（Citadel `SSHClient`）；`withPTY` 跑交互 shell；`reconnect()`、`close()` | Sources/Metcatty/SSH/SSHSession.swift:15,42-58,99-111 |
| Citadel 执行接口 | `executeCommand`、`executeCommandStream`、`executeCommandPair`、`withPTY`、`withTTY` | Vendor/Citadel/Sources/Citadel/TTY/Client/TTY.swift:201,254,350,400,508 |
| SFTP | `FileBackend` 协议：`home/realPath/list/stat/makeDirectory/createEmptyFile/rename/remove/setPermissions/reader/writer/close`；`SFTPFileBackend` 可借用终端的 SSH 连接；`readAll/writeAll` 扩展 | Sources/Metcatty/SFTP/FileBackend.swift:102-118,216-353；Sources/Metcatty/SFTP/SFTPSidePanel.swift:28-57；Sources/Metcatty/SFTP/FileBackendExtras.swift:8-40 |
| 传输队列 | `TransferQueue`（上传/下载、冲突处理） | Sources/Metcatty/SFTP/TransferQueue.swift:62 |
| Vault | `VaultStore`：主机 `upsert/deleteHost/host(id:)`、分组 `addGroup/renameGroup/deleteGroup/groupConfig`、密钥、身份、片段 `upsert/deleteSnippet`、端口转发规则 `upsert/deleteRule/duplicateRule`、导入 `merge` | Sources/MetcattyCore/VaultStore.swift:14-275 |
| 主机备注 | `Host.notes`、`GroupConfig.notes` | Models.swift:139,347 |
| 片段 | `Snippet { label, command, tags, package, noAutoRun, description }` | Models.swift:313-340 |
| 端口转发 | `PortForwardManager.start/stop/state/isRunning`（每条规则一条独立 SSH 连接） | Sources/Metcatty/PortForwarding/PortForwardManager.swift:16-110 |
| 导入 | `NetcattyImporter`（只支持 Netcatty 备份格式） | Sources/MetcattyCore/NetcattyImporter.swift:123 |

### 5.2 按类别映射

优先级含义：**P0** = 最小可用 Agent（能看环境、能在可见终端安全执行、能读回被截断的输出）；**P1** = 补齐常用运维能力；**P2** = 完整对齐或依赖 Metcatty 先补业务功能。

#### 5.2.1 会话与环境

| 工具 | Metcatty 对应 | 优先级 | 说明 |
|---|---|---|---|
| `get_environment` | 遍历 `AppModel.tabs` → `sessions`，读 `SSHSession.host`、`status`、`currentDirectory`、`PortForwardManager.states` | P0 | 需新增 `SessionRegistry`（§5.3）给每个会话一个稳定 `sessionId`（现有 `TerminalSession.id: UUID` 可直接用）；断开会话保留并标 `connected:false` |
| `workspace_get_info` | 同上，按当前 `WorkspaceTab` 过滤 | P1 | 与 `get_environment` 共用数据源 |
| `workspace_get_session_info` | 单个 `TerminalSession` 详情 | P1 | 同上 |
| `session_reconnect` | `SSHSession.reconnect()` | P1 | 本地会话无对应，返回错误 |
| `session_close` | `TerminalSession.close()` + 从 `WorkspaceTab` 移除（`remove(sessionId:)`） | P1 | Workspace.swift:121 |
| `session_recover` | 无 | P2 | Netcatty 的“卡住恢复”依赖 sessionRecoveryService；Metcatty 可先用“发送 Ctrl+C + 读屏”代替 |
| `list_attachments` / `read_attachment` | 无（AI 面板没有附件功能） | P2 | 先做附件 UI 再做工具 |

#### 5.2.2 终端

| 工具 | Metcatty 对应 | 优先级 | 说明 |
|---|---|---|---|
| `terminal_execute` | 现有 `run_command` / `TerminalSession.execute` | P0 | **重写**为在可见 PTY 中执行（§5.4），修复 D-06/D-07/D-08 |
| `terminal_read_context` | 现有 `read_terminal` / `snapshotText` | P0 | 改用 `terminalContentSnapshot(region:)` 读缓冲，不动选区（修 D-17）；支持 `viewport/tail/head/lines` |
| `terminal_start` / `terminal_poll` / `terminal_stop` | 无 | P1 | 复用 §5.4 的 `PTYCommandRunner`，加后台模式（256 KiB 环形缓冲、offset 轮询） |

#### 5.2.3 SFTP

| 工具 | Metcatty 对应 | 优先级 | 说明 |
|---|---|---|---|
| `sftp_list` / `sftp_stat` / `sftp_home` | `FileBackend.list/stat/home` | P1 | 用 `conn.client.openSFTP()` 借用终端连接（同 `SFTPSidePanel.start`）；本地会话用 `LocalFileBackend` |
| `sftp_read_file` | `FileBackend.readAll(_:limit:)` | P1 | 超限外存 + 预览（§4.1） |
| `sftp_write_file` | `FileBackend.writeAll(_:data:)` | P1 | write，需审批 |
| `sftp_mkdir` / `sftp_delete` / `sftp_rename` / `sftp_chmod` | `makeDirectory` / `remove` / `rename` / `setPermissions` | P1 | 删除目录是递归的（FileBackend.swift:300-309），审批卡片要写明 |
| `sftp_download` / `sftp_upload` | `TransferQueue` 或 `reader/writer` 流式复制 | P2 | 涉及本地路径与沙盒权限 |

#### 5.2.4 Vault

| 工具 | Metcatty 对应 | 优先级 | 说明 |
|---|---|---|---|
| `vault_hosts_list` / `host_get` | `VaultStore.hosts` / `host(id:)` | P1 | 返回前去掉密码、私钥等（参照 Netcatty `sanitizeHostForAgent`）；Metcatty 的密码在 `SecretStore`，`Host` 本身不含明文，仍需审一遍字段 |
| `vault_hosts_create` / `vault_hosts_update` / `vault_hosts_delete` | `upsert` / `deleteHost` | P2 | |
| `vault_hosts_import` | `NetcattyImporter` + `merge` | P2 | 只支持 Netcatty 格式；ssh_config/CSV 需新写解析器 |
| `host_notes_get` / `host_notes_set` | `Host.notes` | P2 | |
| `vault_groups_list` / `create` / `update` / `delete` | `groupTree` / `addGroup` / `renameGroup` / `deleteGroup` | P2 | |
| `vault_identities_list` | `VaultStore.identities` | P2 | 只返回 `label/username/authMethod/keyId` |
| `vault_proxy_profiles_list` | 无（代理只是每台主机的 `ProxyConfig`） | 不做 | 无“代理配置列表”模型 |
| `vault_notes_*`（list/get/create/update/delete/import） | 无笔记模型 | 不做 | 等 Metcatty 有笔记功能再加 |

#### 5.2.5 片段与脚本

| 工具 | Metcatty 对应 | 优先级 | 说明 |
|---|---|---|---|
| `snippets_list` / `snippets_get` | `VaultStore.snippets` | P1 | |
| `snippets_run` | `Snippet.command` → `terminal_execute` 同一执行器 | P1 | 不要复用 `AppModel.sendSnippet`：它调 `session.send(...)`，开广播时会发到所有广播标签页（与 D-08 同源）。【Metcatty】AppModel.swift:299-305 |
| `snippets_create` / `update` / `delete` | `upsert(_ snippet:)` / `deleteSnippet` | P2 | |
| `scripts_*`（list/get/create/update/delete/run/reference/runs_list/run_stop/pause/resume/targets_set） | 无脚本 DSL | 不做 | 依赖 Netcatty 脚本引擎 |
| `host_connect_scripts_list` / `set` | 部分：`Host.startupCommand` | 不做 | 语义不同（单条启动命令 vs 脚本列表） |

#### 5.2.6 端口转发

| 工具 | Metcatty 对应 | 优先级 | 说明 |
|---|---|---|---|
| `portforward_rules_list` | `VaultStore.portForwardingRules` | P1 | |
| `portforward_tunnels_list` | `PortForwardManager.states`（`active/connecting/error`） | P1 | |
| `portforward_start` / `portforward_stop` | `PortForwardManager.start(_:)` / `stop(_:)` | P1 | `start` 是异步建连，工具需等到 `active` 或 `error`（加超时） |
| `portforward_rules_create` / `update` / `duplicate` / `delete` | `upsert` / `duplicateRule` / `deleteRule` | P2 | 用 `PortForwardingRule.validate()` 校验 |

#### 5.2.7 Harness 本地工具

| 工具 | Metcatty 对应 | 优先级 | 说明 |
|---|---|---|---|
| `tool_output_read` | 无 | P0 | 新增 `ToolOutputStore`（§5.3），与结果裁剪同时上线 |
| `url_fetch` | `URLSession` | P2 | 只允许 https，限长 |
| `web_search` | 无搜索配置 | P2 | 需要设置页配置 provider |
| `remote_desktop_read_screen` / `remote_desktop_act` | 无 VNC/RDP | 不做 | Metcatty 不支持远程桌面会话 |

**汇总**：P0 共 4 个（`get_environment`、`terminal_execute`、`terminal_read_context`、`tool_output_read`）；暂不做 23 个（`remote_desktop_*` 2、`scripts_*` 12、`host_connect_scripts_*` 2、`vault_notes_*` 6、`vault_proxy_profiles_list` 1）；其余 50 个分到 P1/P2。

### 5.3 新增 Swift 接口草案

只到协议/签名级别，不是最终代码。命名可调整。

**① 工具注册与调度**（对应 `createCatalogTool` + `cattyToolSpecs.json`）

```swift
/// 单个工具的静态描述（从 cattyToolSpecs.json 生成或手写）。
struct AgentToolSpec: Sendable {
    let name: String                 // 例如 "terminal_execute"
    let capabilityId: String         // 例如 "terminal.execute"
    let description: String
    let inputSchema: JSONSchema      // 只含 string / number，§2.0-1
    let policy: ToolPolicy
}

struct ToolPolicy: Sendable {
    var write: Bool
    var sensitiveRead: Bool
    var longRunning: Bool
    var bypassesObserverBlock: Bool
    var bypassesApproval: Bool
    var bypassesChatCancel: Bool
}

/// 一次调用的上下文：聊天 id、取消、权限模式、输出上限等。
struct ToolContext: Sendable {
    let chatSessionId: String
    let permissionMode: PermissionMode       // observer / confirm / auto（附录 D）
    let toolOutputMaxChars: Int              // 默认 24_000，范围 2_000–200_000
    let outputStore: ToolOutputStore
    let dedup: ToolResultDedup
}

protocol AgentTool: Sendable {
    var spec: AgentToolSpec { get }
    /// 返回值序列化为 JSON 文本交给模型（§2.0-4）。错误也是正常返回，形状见 §4.4。
    func execute(_ args: [String: JSONValue], context: ToolContext) async -> JSONValue
}

@MainActor
final class AgentToolRegistry {
    func register(_ tool: any AgentTool)
    func tools(for scope: AgentScope) -> [any AgentTool]   // 按会话类型/设置过滤（§1.1 注册条件）
    func openAIToolsJSON(for scope: AgentScope) -> [[String: Any]]
}
```

**② 会话串行队列**（对应 `sessionExecutionQueue.ts`，§3.6）

```swift
actor SessionExecutionQueue {
    struct Slot: Sendable {
        let ready: Task<Void, Never>
        let release: @Sendable () -> Void   // 幂等
    }
    /// 同步占位：调用顺序 = 模型输出顺序。
    nonisolated func reserve(key: String) -> Slot
    /// 键规则：只读 harness 工具 → nil；有 sessionId → "\(chat):\(sessionId)"；否则 "\(chat):\(toolName)"。
    static func key(for spec: AgentToolSpec, args: [String: JSONValue], chatSessionId: String) -> String?
}
```

Metcatty 现在是 `for call in calls { await handle(call) }` 全串行，功能上已经安全；改成并发 + 队列后，不同会话的调用可并行，审批可同时弹出。

**③ 会话注册表**（给模型稳定的 `sessionId`，§5.2.1）

```swift
@MainActor
protocol AgentSessionRegistry: AnyObject {
    func environment(chatSessionId: String) -> AgentEnvironment       // get_environment
    func session(id: String) -> TerminalSession?
    func scopeContains(_ sessionId: String, chatSessionId: String) -> Bool
}

struct AgentSessionInfo: Codable, Sendable {
    let sessionId: String        // TerminalSession.id.uuidString
    let label: String
    let hostname: String?
    let username: String?
    let protocolName: String     // "ssh" / "local"
    let os: String?
    let shellType: String?       // 探测后填入
    let connected: Bool          // SessionStatus == .connected
    let currentDirectory: String?
}
```

**④ 终端执行**（核心，细节见 §5.4）

```swift
struct TerminalExecResult: Sendable {
    var stdout: String            // PTY 路径 stdout+stderr 合并
    var stderr: String            // PTY 路径恒为 ""
    var exitCode: Int?            // 无法获得时 nil（raw 设备）或 -1
    var error: String?
    var code: TerminalExecCode?   // .shellNotReady / .readinessUnknown / .promptPending / .notAuthorized
    var timedOut: Bool
    var cancelled: Bool
    var outputTruncated: Bool     // 采集缓冲丢过头部
}

@MainActor
protocol TerminalCommandExecuting: AnyObject {
    /// 在用户可见的 PTY 中执行；遵守 §3.3 就绪检测、§3.4 marker、§3.7 超时。
    func execute(_ command: String,
                 in session: TerminalSession,
                 options: TerminalExecOptions) async -> TerminalExecResult
    /// 取消本聊天所有进行中的执行（发送 ^C，§3.9）。
    func cancelAll(chatSessionId: String)
}

struct TerminalExecOptions: Sendable {
    var chatSessionId: String
    var inactivityTimeout: Duration = .seconds(60)   // 设置“命令超时”
    var startupTimeout: Duration? = nil              // nil = 同 inactivityTimeout
    var promptWaitBudget: Duration = .seconds(30)
    var captureLimitChars: Int = 1 << 20
    var background: Bool = false                     // true = terminal_start 模式
}

@MainActor
protocol BackgroundJobManaging: AnyObject {
    func start(_ command: String, in session: TerminalSession, chatSessionId: String) async -> BackgroundJobSnapshot
    func poll(jobId: String, offset: Int, chatSessionId: String) -> BackgroundJobSnapshot?
    func stop(jobId: String, chatSessionId: String) -> BackgroundJobSnapshot?
}
```

**⑤ 结果处理**（对应 §4）

```swift
actor ToolOutputStore {
    struct Handle: Sendable { let id: String; let totalChars: Int; let preview: String }
    func store(chatSessionId: String, capabilityId: String, content: String, sessionId: String?) -> Handle
    func read(handleId: String, chatSessionId: String, mode: ReadMode, maxChars: Int, offset: Int?, query: String?) -> ToolOutputReadResult?
    func pendingHandles(chatSessionId: String) -> [Handle]
    func deleteSession(_ chatSessionId: String)
    // 上限同 Netcatty：单句柄 4M、每聊天 64 个/8M、全局 256 个/32M、TTL 30 分钟，仅内存
}

enum ToolResultFitter {
    /// 逐字符串字段：脱敏 → (终端类) compressVerboseText → 头尾截断 → 外存 + 句柄说明（§4.1）
    static func fit(_ value: JSONValue, capabilityId: String, maxStringChars: Int,
                    normalize: Bool, store: ToolOutputStore, chatSessionId: String,
                    terminalSessionId: String?) async -> JSONValue
    static func compressVerboseText(_ s: String) -> String                 // §2.0-6
    static func truncateHeadTail(_ s: String, max: Int) -> String          // §2.0-7，20% 头 / 80% 尾
}

final class ToolResultDedup {            // 每轮新建（§4.2）
    func check(_ fingerprint: String) -> String?   // 命中返回 "[cached] same as turn N for <tool>"
    func remember(tool: String, fingerprint: String, preview: String)
}
```

**⑥ 业务服务**（薄封装现有模块，工具层只做参数解析和结果整形）

```swift
@MainActor
protocol AgentSFTPService {
    func backend(for sessionId: String) async throws -> any FileBackend   // 借用 SSHSession.connection 的 openSFTP()
}

@MainActor
protocol AgentVaultService {
    func listHosts(query: String?) -> [SanitizedHost]
    func host(id: String) -> SanitizedHost?
    func snippets() -> [Snippet]
    // P2：upsert/delete hosts、groups、snippets、notes
}

@MainActor
protocol AgentPortForwardService {
    func rules() -> [PortForwardingRule]
    func tunnels() -> [(ruleId: String, state: PortForwardManager.State)]
    func start(ruleId: String, timeout: Duration) async -> PortForwardManager.State
    func stop(ruleId: String)
}
```

### 5.4 终端执行实现建议（SwiftTerm + Citadel）

**总体方向**：与 Netcatty 一致，**在用户可见的 PTY 里执行**，用随机 marker 判断开始、结束和退出码。现有的“单独开进程 / 单独开 exec 通道”只作为兜底，并按 D-06/D-07 修好。

理由：

- 用户能看到 AI 在自己的终端里做了什么，与 Netcatty 体验一致。
- 命令运行在用户已登录的那个 shell 环境里（同样的 `sudo` 缓存、`PATH`、跳板机），本地和 SSH 走**同一套代码**。
- 不新开进程/通道，不会出现 D-06 的“后台子进程占住管道”和 D-07 的“取消后通道泄漏”。

**数据通路**（只改 `TerminalSession`，SSH/本地都受益）：

```mermaid
flowchart LR
  A[PTYCommandRunner] -- deliverInput 只发本会话 --> B[transmit]
  B --> C[SSH withPTY 写端 / LocalProcess]
  C -- 字节 --> D[TerminalSession.receive]
  D -- 解码后 UTF-8 --> E[OutputTap 观察者]
  E --> A
  D -- 过滤 marker 行后 --> F[view.feed 显示]
```

1. **输入**：一律用 `deliverInput(_:)`，**不用** `send(_:)`。`send` 经 SwiftTerm 回到 `send(source:data:)`，开广播时会扇出到所有广播标签页。这就是 D-08 的修法；“键入终端”按钮也改用 `deliverInput`。【Metcatty】TerminalSession.swift:110-118,331-337；AIAgentModel.swift:159
2. **输出旁路**：在 `receive(_:)` 里、字符集解码之后加一个观察者回调（例如 `var outputTaps: [UUID: (ArraySlice<UInt8>) -> Void]`）。这样拿到的永远是 UTF-8，会话字符集（GBK 等）由现有 `IconvStream` 处理，修掉 D-06/D-07 的编码问题。多字节字符跨块用类似 `SessionLogTextChunker` 的方式缓冲。【Metcatty】TerminalSession.swift:98-108；Sources/MetcattyCore/SessionLogTextChunker.swift:11
3. **回显隐藏**：同样在 `receive` 里、`view.feed` 之前，按行过滤含当前 marker 的行（逻辑参照 Netcatty `preload.cjs` 的 `filterMcpChunk`：跨块拼接、`_I/_Q` 开始隐藏、`_S/_E/_R` 结束隐藏、单行缓冲上限 64 KiB）。然后 `view.feed(text:)` 一条合成回显（原始命令，`\n`→`\r\n`）。注意过滤要放在会话日志之后还是之前需要决定：建议**之前**，日志里也不出现 marker。【源码】electron/preload.cjs:111-330；electron/bridges/ai/shellUtils.cjs:57-66

**执行步骤**（`PTYCommandRunner.execute`，对照 §3.3–§3.5）：

| 步骤 | 做法 | 依据 |
|---|---|---|
| 1 占锁 | 每个 `TerminalSession` 一个执行锁（exec 或 job），占用时直接返回 `Session already has …` | §3.6 |
| 2 状态检查 | `status != .connected` → 不发送，返回错误；`isAlternateScreenActive`（vim/less/htop 占屏）→ 按 busy 处理 | §3.11；TerminalSession.swift:207-210 |
| 3 提示符就绪 | 每 50 ms 用 `terminalContentSnapshot` 取光标所在行，匹配提示符白名单（`$ `、`# `、`% `、`> `、`PS …>` 等）；30 s 内认不出时：最后一行像密码提示 → `SHELL_NOT_READY`；否则 → `SHELL_READINESS_UNKNOWN`（命令不发） | §3.3；shellReadinessState.cjs:46-105 |
| 4 shell 类型 | SSH：首次用 Citadel `executeCommand` 开 exec 通道读 `$SHELL`（3 s 超时）；本地：`LocalSession.shell` 已知。需要时再发活体探针 | §3.3-5 |
| 5 清行 + 包装 | 先发 `\x0b\x15` 清掉用户半截输入；再发 §3.4 的 POSIX/fish 包装（子 shell、`trap ':' INT`、关分页器、命令 >350 字节分段）。大输入按 128 字符/30 ms 节流 | §3.4；ptyExecHelpers.cjs:274-449 |
| 6 等 `_S` | 启动超时（默认 = 命令超时）；只认**最后一个** `_S` 行之后的内容 | §3.4–§3.5 |
| 7 收输出 | 追加到 `output`（上限 1 MiB 字符，丢头保尾）；每收到数据重置无输出超时 | §3.5、§3.7 |
| 8 判完成 | 找 `<M>_E:<数字>` 得退出码；兜底：输出尾部等于提示符且 250 ms 不变 → 退出码 0 | §3.4 |
| 9 清洗 | 去 ANSI、去 `\r`、删本次 marker 行、去尾部提示符、trim | §3.5 |
| 10 释放 | 解除 tap、释放锁；返回 `TerminalExecResult` | — |

**取消与超时**（修 D-06“不可取消”、D-07“无超时”）：

- 用 `withTaskCancellationHandler` 包住整个执行；取消时 `deliverInput([0x03])`，150 ms 补一次，之后每 5 s 一次，30 s 强制结束并标注 “process may still be running”。还在等提示符时取消，直接结束，不写任何字节。【源码】ptyExec.cjs:345-395
- 无输出超时到期：发 ^C，返回 `Command timed out after <N>s without output`，`timedOut = true`。
- 用户点“停止”：`AIAgentModel.stop()` 除了取消 `runTask`，还要调 `TerminalCommandExecuting.cancelAll(chatSessionId:)`，并把审批中的卡片统一按拒绝处理（同时解决 D-03 的 continuation 竞态，见诊断报告）。

**兜底：不可见执行**（只在 PTY 不可用时，例如 SSH 连接还在但交互通道已关）

- **SSH（修 D-07）**：不用 `executeCommandStream` 的 `for try await` + `break`。改用能拿到 `Channel` 的接口（Citadel `executeCommandPair` 或底层 `createChannel`），自己持有 channel；超时/取消/截断时 `channel.close()`；stdout、stderr 各用一个 `ByteBuffer` 累积，结束后按会话字符集一次性解码；监听 `ExitStatus` 和 exit-signal，没收到 exit-status 时 `exitCode = nil` 而不是 0；输出硬上限 1 MiB 字节。【Metcatty】SSHSession.swift:170-188；Vendor/Citadel/Sources/Citadel/TTY/Client/TTY.swift:134-135,254,508
- **本地（修 D-06）**：不用 `Process` + `readDataToEndOfFile()`。改 `posix_spawn` 建新进程组（`POSIX_SPAWN_SETPGROUP`）；`readabilityHandler` 异步读并设上限；超时或取消时 `killpg(pgid, SIGTERM)`，宽限后 `SIGKILL`，并主动关读端；返回 `{exitCode, signal, timedOut}`；`cwd` 无效回退 `$HOME`；用 `-c` 而不是 `-lc`。【Metcatty】TerminalSession.swift:475-495
- 兜底路径对用户不可见，审批卡片上要写明“后台执行，不在终端显示”。

**与 D-06/D-07/D-08 的对应**：

| 缺陷 | 根因（诊断报告） | 本方案的修法 |
|---|---|---|
| D-06 本地 execute 卡死、不可取消、退出码不准、编码错 | `Process` + `readDataToEndOfFile`；`Task.detached` 不继承取消；信号当退出码；只按 UTF-8 解码 | 主路径改走 PTY（无新进程）；取消 = ^C；退出码来自 `_E:<rc>`；编码由 `receive` 里的 `IconvStream` 处理。兜底路径用 `posix_spawn` + `killpg` |
| D-07 SSH execute 无超时、通道泄漏、exit 0 误报、UTF-8 被切 | `executeCommandStream` 无 `onTermination`；`exitCode` 默认 0；逐块 `String(buffer:)` | 主路径不开 exec 通道；超时 + ^C；退出码来自 marker。兜底路径自持 channel 并 `close()`，缺 exit-status 报 nil，整块解码 |
| D-08 键入终端走广播 | `session.send` → SwiftTerm → `send(source:data:)` 扇出 | AI 所有输入都用 `deliverInput`；`sendSnippet` 若被 AI 复用也要改 |

**需要实测确认的点**：SwiftTerm 是否解析 OSC 133（若支持，可像 Netcatty 一样用 A/B/C/D 标记判断就绪和命令边界）【未确认】（Metcatty 源码只用到 OSC 7，未查 SwiftTerm 源码）；`terminalContentSnapshot` 在大量滚动输出时的性能【未确认】。

### 5.5 无法对应或暂不做的工具

| 工具 | 数量 | 原因 | 何时可做 |
|---|---|---|---|
| `remote_desktop_read_screen`、`remote_desktop_act` | 2 | Metcatty 没有 VNC/RDP 会话 | 不计划 |
| `scripts_list/get/create/update/delete/run/reference/runs_list/run_stop/run_pause/run_resume/targets_set` | 12 | 没有 Netcatty 脚本 DSL 与运行记录 | 有脚本功能后 |
| `host_connect_scripts_list`、`host_connect_scripts_set` | 2 | 只有单条 `startupCommand`，没有“连接后脚本”列表 | 有脚本功能后 |
| `vault_notes_list/get/create/update/delete/import` | 6 | 没有笔记模型 | 有笔记功能后 |
| `vault_proxy_profiles_list` | 1 | 代理是每台主机的 `ProxyConfig`，没有共享配置列表 | 有代理配置库后 |

另外几项能做但要先补前置：`list_attachments`/`read_attachment`（先做附件 UI）、`web_search`（先做搜索 provider 设置）、`session_recover`（先定义“卡住”的判定）、`vault_hosts_import` 的 ssh_config/CSV（先写解析器）。Telnet/Mosh/ET/Serial 会话目前都被建成 `LocalSession`，相关的 raw 执行（§3.10）暂无对应。【Metcatty】AppModel.swift:114-122

### 5.6 落地顺序

1. **P0（先让 Agent 可靠）**：`TerminalSession` 加输出旁路与 marker 过滤 → `PTYCommandRunner` → `terminal_execute`、`terminal_read_context` → `ToolResultFitter` + `ToolOutputStore` + `tool_output_read` → `get_environment`（含 `SessionRegistry`）。同时修 D-08（输入改 `deliverInput`）和停止逻辑。
2. **P1（常用运维）**：后台作业三件套 → SFTP 只读四件 + 写操作 → 片段 list/get/run → 端口转发 list/start/stop → `session_reconnect`/`session_close` → `workspace_get_*`、`vault_hosts_list`/`host_get`。
3. **P2（对齐）**：Vault 增删改、分组、备注、身份、片段增删改、端口转发规则增删改、`sftp_download/upload`、`url_fetch`、`web_search`、附件、`session_recover`。
4. 每加一个 write 工具，同步接入附录 D 的审批与 observer 规则。

## 6. 未确认事项汇总

全文共 83 处未确认标记（不含文首的约定说明），归并为下表 U-01 至 U-14；另加 1 条观察项 U-15。“位置”按小节给出；重复出现的同类问题合并为一行。

| # | 位置 | 问题 | 查过哪里 / 为什么没确认 |
|---|---|---|---|
| U-01 | §2.0-1 | AI SDK（`ai@^7` + `zod@^4.3.6`）把 zod schema 序列化成 JSON Schema 时，是否带 `$schema` 等额外键 | 查了 capabilityTools.ts:128-138、package.json；仓库没装 node_modules，无法运行或读 SDK 源码 |
| U-02 | §2.1 `list_attachments` | 返回字段 | mcpServerBridge.cjs:1151 `handleListAttachments` 只定位到入口，未逐行读 |
| U-03 | §2.1 `read_attachment` | 返回字段与单文件大小上限 | mcpServerBridge.cjs:1200 `handleReadAttachment` 同上 |
| U-04 | §2.1 `session_reconnect` / `session_recover` / `session_close`（3 处） | 结果对象字段 | electron/capabilities/services/sessionRecoveryService.cjs 只看了状态注释；`inspectRecovery` 部分见 mcpServerBridge.cjs:1960-1980，其他字段未读 |
| U-05 | §2.3 全部 11 个 SFTP 工具（21 处） | 主进程处理函数的具体位置；返回字段与错误文案 | 能力定义在 electron/capabilities/catalog/sftp.cjs；渲染端裁剪/外存逻辑已核实（capabilityTools.ts:1197-1251）；主进程 handler 未定位 |
| U-06 | §2.4 Vault 20 个工具、§2.5 片段/脚本 20 个工具、§2.6 端口转发 8 个工具（48 处） | 各工具返回字段与错误文案 | 只核实了分派入口 infrastructure/ai/vaultAgentBridgeClient.ts（portforward.* 在 :1574-1640）与主机脱敏 `sanitizeHostForAgent`（:85-147），没有逐个读每个 capability 分支 |
| U-07 | §2.5 `snippets_run` | `executeSnippetOrScriptRun` 的执行细节（是否走 terminal.execute 同一执行器、`wait=false` 时返回什么） | vaultAgentBridgeClient.ts:492 只定位到函数 |
| U-08 | §2.5 `scripts_run` | 脚本 DSL 运行与 `wait` 语义 | 同上；脚本引擎源码未读（Metcatty 也不移植，见 §5.5） |
| U-09 | §3.7 | AI SDK `timeout.toolMs` 到期后如何结束 `execute`：是否触发传入的 `abortSignal`，结果如何回传 | streamTimeouts.ts:19-49 只给出数值；SDK 源码不在仓库 |
| U-10 | §3.9 | 用户中止后，SDK 对仍在等待的 `execute` Promise 怎么处理，迟到的结果是否还写回 UI/历史 | cattyStreamProcessor.ts:185-210,605-722；SDK 内部行为未能查看 |
| U-11 | §3.9 | 主进程路径（会话不在 worker）里，中止后才从会话队列放行的 `terminal_execute` 会不会仍写入终端 | capabilityTools.ts:936-971 只在排队前检查一次 `aborted`；cattyExecHandlers.cjs:114-162 不查 `isChatSessionCancelled`；worker 路径有预热阶段检查（mcpServerBridge.cjs:1811-1945）。需要运行验证 |
| U-12 | §4.4 | 用户拒绝审批时，SDK 给模型的 tool-result 具体文本 | cattyStreamProcessor.ts:613-622,668-672 只处理 UI；审批拒绝文本由 SDK 生成，附录 D 可能有补充 |
| U-13 | §5.4 | SwiftTerm 是否解析 OSC 133（A/B/C/D 提示符标记），能否用于就绪检测和命令边界 | Metcatty 源码只用到 OSC 7（SFTPSidePanel.swift:88-90）；未查 SwiftTerm 源码 |
| U-14 | §5.4 | `terminalContentSnapshot(region:)` 在高频输出时每 50 ms 调用一次的性能 | TerminalSession.swift:214-232 只用于会话日志起始行；未做性能测量 |
| U-15 | §4.2 | `sftp_read_file` 去重指纹不含内容/mtime，同一轮内文件被改写后再读会命中缓存——这是否为 Netcatty 有意设计 | capabilityTools.ts:1197-1214 代码如此；未找到相关注释或测试说明 |

说明：U-01 至 U-14 对应正文的 83 处标记；U-15 是本节整理时补充的观察项，正文对应位置没有加标记。
