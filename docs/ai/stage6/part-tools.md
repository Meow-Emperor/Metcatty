# 阶段 6（P2）实施计划：工具部分（R1）

> 范围：主规格 `docs/ai/netcatty-catty-spec.md:445` 列出的 P2 工具，共 25 个：每个工具的 Netcatty 规格与实现、到 Metcatty 的映射、门禁与脱敏规则、批次划分、验收标准、风险。
> 不在本文范围（归 R2 `docs/ai/stage6/part-platform.md`）：Host.aiMode、隐私、作用域、上下文管理、网络搜索设置页、附件界面（输入框附件按钮、拖放、附件标签）、代码高亮和跳转。
> 证据写法：Netcatty 路径相对 `/Users/zzz/Desktop/mycode/Netcatty/Netcatty`，Metcatty 路径相对仓库根。标【已确认】的已读过代码；标【未确认】的没有读到实现，或者行为需要运行后才能确定。

---

## 0. 结论摘要

- 25 个工具的名称、capabilityId、policy、入参都已对照 Netcatty 生成文件 `infrastructure/ai/harness/generated/cattyToolSpecs.json` 核对过【已确认】（逐个行号见 §1）。实现时照 P1 的做法，**原样复制**到 Core。
- 返回字段：Vault、片段、端口转发规则（18 个）、附件（2 个）、`url_fetch`/`web_search`（2 个）、`session_recover`（1 个）都已从实现代码中确认。`sftp_download`/`sftp_upload` 只确认了外层 `{ok, transferId, ...result}`，`result` 里面有哪些字段【未确认】。
- 规格附录里有两处需要更正：
  1. `url_fetch`/`web_search` 的执行器在 `infrastructure/ai/shared/toolExecutors.ts:185-252`，附录写的 `harness/toolExecutors.ts` 不存在。
  2. `session_recover` 不是“发 Ctrl+C 恢复卡住的会话”（附录 §5.2.1 的猜测）。它是**断线会话的有界重连 + 状态检查**，见 `electron/capabilities/services/sessionRecoveryService.cjs:12-110`。
- Metcatty 数据层基本够用。需要新增的 API：
  - `VaultStore` 的组配置读写、组删除时连带删除主机、`customGroups`/`groupConfigs` 访问器；
  - `TransferQueue` 的单文件、指定目标路径、不弹冲突框、可等待的传输接口；
  - `SSHSession` 的恢复状态访问器；
  - Core 的 ssh_config/CSV 导入解析器、URL 抓取（含 SSRF 防护）、网络搜索提供商、附件读取。
- 批次：先做**批次 0（脚手架，串行，小）**，然后 **4 个并行批次**：A1 Vault（11 个）、A2 片段与端口转发规则（7 个）、B 传输与恢复（3 个）、C 联网与附件（4 个）。最后由整合员合并 zh-Hans 文案。各批次的文件归属不重叠（§4）。

---

## 1. P2 工具清单（Netcatty 侧）

### 1.1 总表

policy 列的写法：W=write、S=sensitiveRead、L=longRunning、BA=bypassesApproval、BC=bypassesChatCancel、RC=requiresChatSession（取自 `cattyToolSpecs.json` 的 `policy`，全部 `bypassesObserverBlock=false`）。“审批”列是 Netcatty confirm 模式下的行为：`write && !bypassesApproval` 需要审批。

| # | 工具 | capabilityId | policy | 审批（Netcatty） | 规格行（cattyToolSpecs.json） | 实现位置（Netcatty） |
|---|---|---|---|---|---|---|
| 1 | `vault_hosts_create` | `vault.hosts.create` | W | 需要 | :621 | `infrastructure/ai/vaultAgentBridgeClient.ts:884-954` |
| 2 | `vault_hosts_update` | `vault.host.update` | W | 需要 | :654 | 同上 `:955-1027` |
| 3 | `vault_hosts_delete` | `vault.host.delete` | W | 需要 | :817 | 同上 `:1028-1045`；`domain/vaultHostCreate.ts:900-926` |
| 4 | `vault_hosts_import` | `vault.host.import` | W | 需要 | :840 | 同上 `:1046-1165`；`domain/vaultImport.ts:1839`（格式识别） |
| 5 | `host_notes_get` | `vault.host.notes.get` | S BA BC | 免 | :883 | 同上 `:1166-1171` |
| 6 | `host_notes_set` | `vault.host.notes.set` | W | 需要 | :906 | 同上 `:1172-1179` |
| 7 | `vault_identities_list` | `vault.identity.list` | S BA BC | 免 | :1151 | 同上 `:1265-1276` |
| 8 | `vault_groups_list` | `vault.group.list` | BA BC | 免 | :1185 | 同上 `:1289-1299` |
| 9 | `vault_groups_create` | `vault.group.create` | W | 需要 | :1202 | 同上 `:1300-1340`；`domain/vaultGroupAgentOps.ts:221` |
| 10 | `vault_groups_update` | `vault.group.update` | W | 需要 | :1230 | 同上（与 create 同一分支） |
| 11 | `vault_groups_delete` | `vault.group.delete` | W | 需要 | :1263 | 同上 `:1341-1373`；`domain/vaultGroupAgentOps.ts:320` |
| 12 | `snippets_create` | `vault.snippets.create` | W | 需要 | :1369 | 同上 `:1386-1393`；`domain/snippetAgentOps.ts:168` |
| 13 | `snippets_update` | `vault.snippets.update` | W | 需要 | :1462 | 同上 `:1394-1410` |
| 14 | `snippets_delete` | `vault.snippets.delete` | W | 需要 | :1560 | 同上 `:1411-1418` |
| 15 | `portforward_rules_create` | `portforward.rules.create` | W | 需要 | :2052 | 同上 `:1580-1588`；`domain/portForwardingAgentOps.ts:100` |
| 16 | `portforward_rules_update` | `portforward.rules.update` | W | 需要 | :2115 | 同上 `:1589-1627`（:112） |
| 17 | `portforward_rules_duplicate` | `portforward.rules.duplicate` | W | 需要 | :2183 | 同上 `:1628-1637`（:132） |
| 18 | `portforward_rules_delete` | `portforward.rules.delete` | W | 需要 | :2206 | 同上 `:1638-1646` |
| 19 | `sftp_download` | `sftp.download` | W L RC | 需要 | :331 | `electron/bridges/mcpServerBridge/sftpHandlers.cjs:324-413` |
| 20 | `sftp_upload` | `sftp.upload` | W L RC | 需要 | :364 | 同上 `:415-505` |
| 21 | `url_fetch` | `harness.url.fetch` | RC BA BC | 免 | :2525 | `infrastructure/ai/shared/toolExecutors.ts:215-252`；SSRF 防护 `electron/bridges/aiBridge/providerHandlers.cjs:271-340` |
| 22 | `web_search` | `harness.web.search` | RC BA BC | 免（仅在已配置时注册） | :2497 | `infrastructure/ai/shared/toolExecutors.ts:185-206`；`infrastructure/ai/shared/webSearchProviders.ts:56-246`；`infrastructure/ai/types.ts:405-435` |
| 23 | `list_attachments` | `attachment.list` | RC BA BC | 免 | :21 | `electron/bridges/mcpServerBridge.cjs:1151-1160` |
| 24 | `read_attachment` | `attachment.read` | S RC BA BC | 免 | :38 | 同上 `:1177-1254` |
| 25 | `session_recover` | `session.recover` | W RC | 需要 | :89 | `electron/capabilities/services/sessionRecoveryService.cjs:12-110`；检查函数 `electron/bridges/mcpServerBridge.cjs:1960-1963` → `vaultAgentBridgeClient.ts:740-744` |

核对命令（只读）：`python3 -c "import json;…"` 遍历 `cattyToolSpecs.json`，筛出上面 25 个名字，打印 policy 和 inputShape【已确认】。

### 1.2 入参要点（全部是 string 或 number，数组和对象按 JSON 字符串传入）

| 工具 | 必填 | 可选（`:num` 表示 number） | 说明 |
|---|---|---|---|
| `vault_hosts_create` | `hosts` | `dryRun`, `skipDuplicates` | `hosts` 是主机对象的 JSON 数组。对象字段：hostname（必填，可写作 host/ip）、label（可写作 name）、port、username、password、keyPath/keypath、passphrase、group、tags、notes、protocol(ssh/telnet/local)、os。`skipDuplicates` 默认 true |
| `vault_hosts_update` | `hostId` | label, name, hostname, host, ip, port:num, username, password, savePassword, keyPath, keypath, passphrase, group, tags, notes, protocol, os, identityId, jumpHostIds, proxyProfileId, startupCommand, startupCommandRunMode, environmentVariables, moshEnabled, moshServerPath, etEnabled, etPort:num, serialConfig | 空字符串表示清除。至少要给一个字段，否则报 `At least one host field is required.`（`vaultAgentBridgeClient.ts:975-977`） |
| `vault_hosts_delete` | `hostId` | — | 主机仍被用作跳板机时拒绝（`domain/vaultHostCreate.ts:908-920`） |
| `vault_hosts_import` | `format`, `text` | `dryRun`, `skipDuplicates`, `fileName` | format 取值：csv/putty/mobaxterm/securecrt/finalshell/ssh_config/auto |
| `host_notes_get` | `hostId` | — | |
| `host_notes_set` | `hostId`, `notes` | — | |
| `vault_identities_list` | — | — | |
| `vault_groups_list` | — | — | |
| `vault_groups_create` | `path` | `defaults` | defaults 是 JSON 对象，可含：username, identityId, proxyProfileId, directProxy, jumpHostIds, startupCommand, environmentVariables, moshEnabled, moshServerPath, etEnabled, etPort |
| `vault_groups_update` | `path` | `newPath`, `defaults` | 给了 newPath 就是重命名或移动（子分组一起移） |
| `vault_groups_delete` | `path` | `deleteHosts` | Netcatty 默认把组内主机**移到根**；`deleteHosts=true` 删除这些主机 |
| `snippets_create` | `label`, `content` | kind, tags, targets, targetGroups, targetsAllHosts, package, shortkey, noAutoRun, multiLineRunMode, language, description, trigger, triggerPattern | `kind=script` 是 nct 脚本（Metcatty 没有） |
| `snippets_update` | `snippetId` | 与 create 相同的全部可选字段 | |
| `snippets_delete` | `snippetId` | — | |
| `portforward_rules_create` | `type`, `localPort:num`, `hostId` | label, bindAddress, remoteHost, remotePort:num, autoStart, autoReconnect | dynamic 类型以外，remoteHost 和 remotePort 必填 |
| `portforward_rules_update` | `ruleId` | 与 create 相同的全部字段（都可选） | |
| `portforward_rules_duplicate` / `_delete` | `ruleId` | — | |
| `sftp_download` | `sessionId`, `remotePath`, `localPath` | — | |
| `sftp_upload` | `sessionId`, `localPath`, `remotePath` | — | |
| `url_fetch` | `url` | `maxLength:num` | |
| `web_search` | `query` | `maxResults:num` | |
| `list_attachments` | — | — | |
| `read_attachment` | —（两者至少给一个） | `filePath`, `filename` | |
| `session_recover` | `sessionId` | — | |

### 1.3 返回字段（Netcatty）

所有 Vault 类 RPC 的错误统一改写成 `{error}`（附录 §2.0-3）。Metcatty 已有 `AIAgentRuntime.error(_:)`（`Sources/Metcatty/AI/AIAgentTools.swift:92`），P1 对 `ok:false` 的处理与之一致。

| 工具 | 成功返回 | 主要错误文案 | 状态 |
|---|---|---|---|
| `vault_hosts_create` | dryRun：`{ok, dryRun:true, parsedCount, validCount, issues, previewHosts}`；写入：`{ok, dryRun:false, parsedCount, validCount, addedCount, skippedExistingCount, issues, previewHosts}`（previewHosts 已去掉敏感字段） | `No valid hosts to create.`；`No new hosts were added (all duplicates or invalid).`（附 issues/skippedExistingCount） | 已确认 `vaultAgentBridgeClient.ts:884-954` |
| `vault_hosts_update` | `{ok, hostId, host}` | `hostId is required.`；`Host "<id>" was not found.`；`passphrase must be a string.`；`At least one host field is required.`；`A keyPath is required when passphrase is provided.` | 已确认 `:955-1027` |
| `vault_hosts_delete` | `{ok, hostId, deletedHost}` | `Host "<id>" was not found.`；`Host "<id>" is still used as a jump host.` / `... as a group jump host.` | 已确认 `:1028-1045`；`domain/vaultHostCreate.ts:900-926` |
| `vault_hosts_import` | dryRun：`{ok, dryRun:true, format, stats, issues, groups, previewHosts}`；写入：`{ok, dryRun:false, format, stats, issues, addedCount, skippedExistingCount, previewHosts(前 20 条)}` | `text is required.`；`Could not detect import format. Specify csv, putty, mobaxterm, securecrt, finalshell, or ssh_config.`；`No hosts were imported.` | 已确认 `:1046-1165`；`stats` 的内部字段【未确认】（在 `domain/vaultImport.ts`，未逐行读） |
| `host_notes_get` | `{ok, hostId, notes}` | `Host "<id>" was not found.` | 已确认 `:1166-1171` |
| `host_notes_set` | `{ok, hostId}` | 同上 | 已确认 `:1172-1179` |
| `vault_identities_list` | `{ok, identities:[{id, label, username, authMethod, keyId}]}` | — | 已确认 `:1265-1276` |
| `vault_groups_list` | `{ok, groups:[{path, defaults?}]}` | — | 已确认 `:1289-1299` |
| `vault_groups_create`/`update` | `{ok, group}`（经 `sanitizeGroupConfigForAgent`） | `The Vault changed while the group was being saved. Please retry.` 和 `upsertGroup` 的校验错误 | 已确认 `:1300-1340`；校验文案【未确认】（`domain/vaultGroupAgentOps.ts:221` 未逐行读） |
| `vault_groups_delete` | `{ok, path, deletedHosts}` | `deleteHosts must be true or false.` | 已确认 `:1341-1373` |
| `snippets_create`/`update` | `{ok, snippet}`（`serializeSnippetForAgentGet`） | `Snippet "<id>" was not found.` 和 draft 校验错误 | 已确认 `:1386-1410`；draft 校验文案【未确认】 |
| `snippets_delete` | `{ok, snippetId}` | `deleteSnippetFromVault` 的错误 | 已确认 `:1411-1418` |
| `portforward_rules_create`/`update`/`duplicate` | `{ok, rule}`（`sanitizePortForwardRuleForAgent`）。update 时如果连接相关字段变了，会先停隧道，返回的 rule 带 `status:'inactive'` | `Failed to stop port forwarding tunnel.` 和校验错误 | 已确认 `:1580-1637`；校验文案【未确认】（`domain/portForwardingAgentOps.ts:60-100`） |
| `portforward_rules_delete` | `{ok, ruleId}`（先停隧道再删除） | `Port forwarding rule "<id>" was not found.`；`Failed to stop port forwarding tunnel.` | 已确认 `:1638-1646` |
| `sftp_download`/`sftp_upload` | `{ok:true, transferId, ...result}`；取消时 `{ok:false, cancelled:true, transferId}` | `remotePath and localPath are required`（抛出）；`result.error` 抛出 | 外层已确认 `sftpHandlers.cjs:324-505`；`result` 的字段【未确认】（来自 transferBridge.startTransfer） |
| `url_fetch` | `{url, content, status}`（工具层把 `{ok,data}` 展开后交给模型） | `Invalid URL. Must start with https://`；`HTTP <status>`；`URL fetch failed: <msg>`；私网地址被 aiFetch 拒绝 | 已确认 `toolExecutors.ts:215-252`；`providerHandlers.cjs:307-340` |
| `web_search` | `{results:[{title, url, content}]}` | `Web search is not enabled. Please configure a search provider in Settings → AI.`；`Missing search query`；`Web search failed: <msg>` | 已确认 `toolExecutors.ts:185-206` |
| `list_attachments` | `{ok, attachments:[{filename, mediaType, filePath, sizeBytes}]}` | `chatSessionId is required.` | 已确认 `mcpServerBridge.cjs:1142-1160` |
| `read_attachment` | `{ok, filename, mediaType, filePath, sizeBytes, base64Data, text?}`（文本类才有 text） | `filePath or filename is required.`；`Attachment is not registered for this chat session.`；`Attachment exceeds the requested size limit.`；`Attachment content is unavailable.` | 已确认 `:1177-1254` |
| `session_recover` | `status` 取值：`ready`（`shellReady: true/false/null`，`nextAction: continue_task/inspect_shell`）、`pending`（`retryAfterMs:1000`, `nextAction:"session_recover"`）、`needs_input`（`nextAction:user_input`）、`busy`（`nextAction:inspect_job`）、`unavailable`（`nextAction:inspect_terminal`）；同时展开 inspect 状态里的其他字段 | `sessionId is required.`；`RECOVERY_CANCELLED`（用户主动停止）；`RECOVERY_LIMIT`（120 s 预算用完）；`RECONNECT_LIMIT`（3 次重连用完）；`Unknown terminal recovery state; inspect before retrying.` | 已确认 `sessionRecoveryService.cjs:9-110`；inspect 返回的完整字段（除 `status/connected/stopped/waitingForInput/busy/reconnecting/reconnectAllowed/shellReady`）【未确认】 |

### 1.4 Netcatty 关键行为（移植时要照做的细节）

- **主机脱敏**：`SENSITIVE_HOST_KEYS = password, telnetPassword, privateKey, passphrase, totp`，并删除 `proxyConfig.password`（`vaultAgentBridgeClient.ts:85-147`）【已确认】。Metcatty 的 `Host` 本身不存明文（密码在钥匙串），P1 的 `sanitizedHostJSON` 已按白名单输出（`Sources/Metcatty/AI/Tools/P1ToolHandlers.swift:1165-1185`）。
- **主机去重键**：`protocol|hostname(小写)|port|username(小写)`（`domain/vaultHostCreate.ts:203`）【已确认】。
- **端口规则 update**：连接相关字段变化且隧道在运行时，先停隧道，再写规则并标为 inactive（`vaultAgentBridgeClient.ts:1596-1624`）。**delete**：先停隧道再删除（`:1642-1644`）【已确认】。
- **url_fetch 的 SSRF 防护**（`providerHandlers.cjs:271-340`）【已确认】：`skipHostCheck=true` 时只允许 https，并按**主机名字面量**拒绝 localhost、`metadata.google.internal`、10/8、172.16/12、192.168/16、127/8、169.254/16、100.64/10、0/8、::1、::、fc00::/7、fe80::/10、`::ffff:` 映射地址。**没有做 DNS 解析后的 IP 检查**：一个公网域名解析到内网地址（DNS rebinding）可以绕过，重定向后的 Location 会再检查一次（`:493`）。
- **web_search**：`maxResults` 钳到 1–20，缺省取配置值，再缺省为 5。provider 返回后再截到 maxResults（`toolExecutors.ts:199-202`）。API Key 用占位符，由主进程替换（`webSearchProviders.ts:227-245`）。
- **session_recover**（`sessionRecoveryService.cjs`）【已确认】：
  - 每次调用最多 20 s，每个故障周期（incident）总预算 120 s；
  - 断线且允许重连时最多重连 3 次，退避 2 s / 5 s；
  - 用户主动停止的连接不重连；等待输入（密码提示）和忙碌（作业运行中）直接返回；
  - 从不新开标签页，从不键入或回放命令；
  - 同一会话的恢复在进行中时，再次调用直接返回 pending；
  - shellReady 只是建议值，不作为门槛。

---

## 2. 逐工具映射到 Metcatty

### 2.0 通用约定（所有 P2 工具）

| 项 | 做法 | 依据 |
|---|---|---|
| 规格位置 | Core 新文件按批次拆分（§4）。名称、描述、schema 原样照抄 `cattyToolSpecs.json`（描述里出现的 “Netcatty” 也保留，与 P1 一致，便于 diff） | `Sources/MetcattyCore/AI/CattyToolsP1.swift:1-5`；`CattyTools.schema` 在 `Sources/MetcattyCore/AI/CattyTools.swift:20-28` |
| ToolPolicy | 字段照 Netcatty 填写。`grantable` 是 Metcatty 新增字段，P2 写工具**一律 `grantable:false`**（不提供“始终允许”）。理由：这些工具不是命令，`PermissionGrants` 只能按 capabilityId+hostId 授权，粒度太粗 | `Sources/MetcattyCore/AI/AISafety.swift:36-55` |
| 门禁 | 只读工具不调用 `evaluateTool` 也可以，但为统一卡片状态，建议照 `vaultHostsList` 的写法直接返回 `fit(...)`；写工具一律走 `evaluateTool(call, spec:, ctx:, card:, targetLabel:, hostId:, sessionId:, forceApproval:, summary:)` | `Sources/Metcatty/AI/AIAgentTools.swift:351-450` |
| forceApproval | `forceApproval:true` 时：auto 模式也要审批，已有授权也不跳过，`canAlwaysAllow=false`（`AIAgentTools.swift:392-401`） | 同上 |
| observer | 写工具在 observer 模式下由 `evaluateTool` 直接拒绝（`:375-379`），不需要额外代码 | 同上 |
| 结果脱敏 | 所有结果经 `fit(_:_:_:)` → `ToolResultFitter.fit`：每个字符串做 `SecretRedactor.redact`，键名命中 `isSecretKey`（password/passphrase/token/secret/apikey/privatekey/credential…）的整值打码，超长字段外存 | `Sources/Metcatty/AI/AIAgentTools.swift:94-97`；`Sources/MetcattyCore/AI/ToolResultFitting.swift:347-367`；`Sources/MetcattyCore/AI/SecretRedactor.swift:65-85` |
| 卡片摘要 | `AIToolRunInfo.summary`（`Sources/MetcattyCore/AI/AIChatModels.swift:105-106`），用 `String(localized:)` 生成，文案要补到 zh-Hans | 卡片渲染 `Sources/Metcatty/AI/Messages/AIToolCallViews.swift:186-242` |
| 错误 | `Self.error("…")` 返回 `{error}`；英文文案照抄 Netcatty（模型可读），卡片 `detail` 用本地化文案 | `AIAgentTools.swift:92` |
| 参数解析 | `ToolArguments.string/int/rawString`；数组或对象字段用 `rawString` 再 `JSONDecoder` 解析（兼容模型直接传 JSON 对象的情况） | `Sources/MetcattyCore/AI/CattyTools.swift:96-145` |
| 布尔字符串 | 新增 Core 辅助 `ToolArguments.bool(_:)`：接受 `true/false/"true"/"false"/"1"/"0"`，其他值返回 nil（照 Netcatty `parseOptionalBoolean`） | 新增，放批次 0 |

**审批卡片的参数原文问题（需要整合员决定）**：卡片会显示 `call.arguments` 原文（`AIToolCallViews.swift:71`），原文也会随聊天持久化到 `~/Library/Application Support/Metcatty/AIChats/<id>.json`。`vault_hosts_create`/`update` 的 `password`/`passphrase` 因此会以明文落盘。建议：处理器读取参数后，把持久化的 `AIChatToolCall.arguments` 改写为脱敏版本（`SecretRedactor.redact(JSONValue)`），卡片只显示 summary。这一改动会影响历史回放（模型后续看到的是 `[REDACTED]`），也可能与提供商的 continuation 签名冲突，所以标为【未确认】，要做一次 Anthropic/Responses 两轮回放测试（§5.3）。

### 2.1 批次 A1：Vault（11 个）

数据层：`VaultStore`（`Sources/MetcattyCore/VaultStore.swift`），通过 `appModel.vault` 访问（P1 已经这样用，例如 `P1ToolHandlers.swift:1188`）。

| 工具 | 现有 API（file:line） | 需新增的 API | 门禁 | 卡片 summary（zh 示例） | 脱敏与注意事项 |
|---|---|---|---|---|---|
| `vault_hosts_create` | `upsert(_ host:, password:)` `VaultStore.swift:72-79`；`Host.init` `Sources/MetcattyCore/Models.swift:145-165`；`addGroup` `:111-115` | Core `VaultHostDrafts.swift`：解析 drafts，校验 hostname/port/protocol，去重键照 Netcatty（§1.4），返回 `(hosts, issues, credentialHosts)`；`VaultStore.addHosts(_:passwords:)` 批量写入（一次 `mutate` + 一次 save，避免 N 次落盘） | 普通审批。**任一 draft 带 password/passphrase/keyPath，或数量 > 5** 时 `forceApproval:true`。`dryRun=true` 仍走审批（与 Netcatty 一致） | `新建 3 台主机：web-1 (10.0.0.5)、…；含凭据 2 台`（最多列 5 个 label，其余写“等 N 台”）。**不显示密码** | `previewHosts` 用 `sanitizedHostJSON`。`passphrase` 配 `keyPath`：Metcatty 按路径加载的私钥不使用口令（`Sources/Metcatty/SSH/SSHConnector.swift:285-292` 传 `passphrase: nil`），所以**不保存**，在 issues 里加一条 warning。protocol 只接受 ssh/telnet/local/serial（`HostProtocol` `Models.swift:35`），os 原样写入 |
| `vault_hosts_update` | `host(id:)` `:70`；`upsert(_:password:)` `:72`；`setHostSecret(_:_:)` `:98-101`；`identity(id:)` `:179` | Core `VaultHostPatch.swift`：按字段把补丁应用到 `Host`，空字符串清除字段；`jumpHostIds` → `HostChainConfig`；`environmentVariables` → `[EnvVar]`。Metcatty 不支持的字段（proxyProfileId、mosh*、et*、serialConfig、startupCommandRunMode）收进 `ignoredFields` 返回 | 普通审批；**补丁里有 password、passphrase、keyPath、identityId、username 之一时 `forceApproval:true`**（凭据和身份变更） | `修改主机 web-1：hostname、port、password（已隐藏）` | 返回 `{ok, hostId, host: sanitizedHostJSON, ignoredFields?}`。password 为 `""` 时调用 `setHostSecret("", .hostPassword)` 清除（`SecretStore` 的 set 空串语义要核对，见 §6 U-T05）。跳板链不能指向自己，也不能形成环（照 Netcatty 的 jump graph 校验，简化为 DFS） |
| `vault_hosts_delete` | `deleteHost(id:)` `:81-95`（会顺带清理其他主机的跳板链和钥匙串） | 删除前检查：主机仍被其他 `Host.hostChain` 或 `GroupConfig.hostChain` 引用时拒绝。注意：`deleteHost` 自身会**静默**从跳板链中移除该主机，所以必须在调用前检查，和 Netcatty 一样报 `still used as a jump host` | **`forceApproval:true`**（不可逆，同时删除钥匙串密码、TOTP、代理密码） | `永久删除主机 web-1 (root@10.0.0.5:22)，同时删除其保存的密码` | 主机有打开的会话时仍允许删除（会话持有 Host 副本），在卡片 warning 里提示 |
| `vault_hosts_import` | `merge(_ result:)` `:275-300`（按 id 合并，不适合文本导入）；`NetcattyImporter` 只支持 Netcatty 备份格式（`Sources/MetcattyCore/NetcattyImporter.swift:151-155`） | Core `VaultTextImport.swift`：P2 实现 **`ssh_config`** 和 **`csv`** 两种格式加 `auto` 识别；putty/mobaxterm/securecrt/finalshell 返回 `Format "<x>" is not supported in Metcatty yet. Extract the hosts yourself and call vault_hosts_create.`。导入结果复用 A1 的 `addHosts` | **`forceApproval:true`**（批量写入，可能带凭据） | `从 ssh_config 导入 12 台主机（跳过重复 3 台），写入分组：imported` | `stats` 字段名照 Netcatty（`parsed/…`），具体字段【未确认】，先输出 `{parsed, valid, duplicates}`。CSV 里的密码列走 `addHosts(passwords:)` |
| `host_notes_get` | `host(id:)` → `Host.notes` `Models.swift:139` | — | 只读，不需要审批 | — | 返回 `{ok, hostId, notes}`，notes 经 `fit` 脱敏（P1 的 `vault_hosts_list` 已对 notes 做 `SecretRedactor.redact`：`P1ToolHandlers.swift:1181`） |
| `host_notes_set` | `upsert(_:)`（修改 notes 后写回） | — | 普通审批 | `修改主机 web-1 的备注（412 字），预览：…`（预览 240 字，复用 `sftpPreview`） | 内容原样写入，不脱敏（是用户数据） |
| `vault_identities_list` | `identities` `VaultStore.swift:16`；`Identity` `Models.swift:283-290` | — | 只读 | — | 返回 `{ok, identities:[{id,label,username,authMethod,keyId}]}`。`Identity` 没有明文字段，密码在钥匙串 `identityPassword` |
| `vault_groups_list` | `snapshot.customGroups`、`snapshot.groupConfigs`（`snapshot` 是 `public private(set)`：`VaultStore.swift:9`）；`groupTree` `:19` | `VaultStore.customGroups` / `groupConfigs` 只读访问器（可选，直接读 snapshot 也行）；Core `sanitizeGroupConfigForAgent`：输出 path、username、port、identityId、identityFileId、authMethod、jumpHostIds、startupCommand、agentForwarding；**notes 经 redact** | 只读 | — | 分组来源 = `customGroups` ∪ 各主机的 `group` 路径（`GroupTree.build` 的口径，`Sources/MetcattyCore/GroupTree.swift`），否则只有显式建过的组会被列出 |
| `vault_groups_create` | `addGroup(_:)` `:111-115` | `VaultStore.upsertGroupConfig(_ config: GroupConfig)`（按 path 替换或新增，`GroupConfig` 在 `Models.swift:345-355`）；defaults 映射：username、identityId、jumpHostIds→hostChain、startupCommand；proxyProfileId/directProxy/environmentVariables/mosh*/et* 收进 `ignoredFields` | 普通审批 | `新建分组 prod/web（默认用户 deploy）` | 路径已存在时报错（Netcatty `create:true` 语义）；路径用 `GroupTree.normalize`（`GroupTree.swift:18`） |
| `vault_groups_update` | `renameGroup(_:to:)` `:118-138`（会一并迁移主机、子组和组配置）；`upsertGroupConfig`（新增） | 同上 | 普通审批 | `重命名分组 prod/web → prod/frontend；修改默认：startupCommand` | `renameGroup` 遇到非法路径会静默 return，调用前先校验（新路径为空、与旧路径相同、是旧路径的子路径时报错） |
| `vault_groups_delete` | `deleteGroup(_:)` `:143-158`：主机**移到父组**，返回移动数量 | `VaultStore.deleteGroup(_:deleteHosts:)`：`deleteHosts=true` 时删除组内全部主机（逐个走 `deleteHost` 的钥匙串清理） | **`forceApproval:true`**；组内主机数 > 0 时卡片 warning 写出数量；`deleteHosts=true` 用红色 warning | `删除分组 prod（含 3 个子组、14 台主机，主机将移到上一级）` / `…并永久删除 14 台主机` | **行为差异**：Netcatty 把主机移到根，Metcatty 现有 API 移到父组。建议保持 Metcatty 的行为（与 UI 一致），并在工具结果里写 `movedTo:"<parent>"` 让模型知道 |

### 2.2 批次 A2：片段与端口转发规则（7 个）

| 工具 | 现有 API（file:line） | 需新增 | 门禁 | 卡片 summary | 注意事项 |
|---|---|---|---|---|---|
| `snippets_create` | `upsert(_ snippet:)` `VaultStore.swift:205-209`；`Snippet` `Models.swift:313-321`（label、command、tags、package、noAutoRun、description、order） | Core `SnippetAgentDraft.swift`：content→command；tags 接受 JSON 数组或逗号分隔；`kind=script` 时报 `Scripts (kind=script) are not supported in Metcatty; create a text snippet instead.`；targets/targetGroups/targetsAllHosts/shortkey/multiLineRunMode/language/trigger/triggerPattern 收进 `ignoredFields` | 普通审批。content 命中 `CommandBlocklist.check` 时不拦截（只是保存），但在卡片 `warning` 写出规则（运行时 `snippets_run` 还会再过一次门禁：`P1ToolHandlers.swift:824-925`） | `新建片段 "重启 nginx"：sudo systemctl restart nginx`（命令预览 240 字） | 返回 `{ok, snippet}`，snippet 用 P1 的 `snippetJSON`（`P1ToolHandlers.swift:801`）。label 重复时 Netcatty 的行为【未确认】，Metcatty 允许重复 |
| `snippets_update` | 同上 | 同上（补丁语义：未给的字段保留） | 普通审批 | `修改片段 "重启 nginx"：command、tags` | |
| `snippets_delete` | `deleteSnippet(id:)` `:211` | 删除前检查 id 是否存在（`deleteSnippet` 对不存在的 id 静默成功） | 普通审批（单个、可从 UI 重建） | `删除片段 "重启 nginx"` | 返回 `{ok, snippetId}` |
| `portforward_rules_create` | `upsert(_ rule:)` `:236-244`；`PortForwardingRule.init` `Sources/MetcattyCore/PortForwarding.swift:49-71`；`validate()` `:134-153` | Core `PortForwardRuleDraft.swift`：解析 type/端口/布尔值，hostId 必须存在于 vault，`validate()` 不通过时报错（英文文案给模型，本地化文案给卡片） | 普通审批；**bindAddress 不是回环地址（不是 127.0.0.1/::1/localhost）时 `forceApproval:true`，并在卡片加 warning “端口将对局域网开放”** | `新建端口转发 L 8080 → db.internal:5432 经 jump-1（绑定 127.0.0.1）` | 返回 `{ok, rule}`，rule 用 P1 的 `ruleJSON`（`P1ToolHandlers.swift:928-938`）。`autoStart=true` 只写入规则，不立即启动（与 Netcatty 一致） |
| `portforward_rules_update` | `rule(id:)` `:234`；`upsert` `:236`；`PortForwardManager.isRunning/stop` `Sources/Metcatty/PortForwarding/PortForwardManager.swift:50,66` | 连接相关字段（type、localPort、bindAddress、remoteHost、remotePort、hostId）有变化且 `isRunning` 时，先 `stop(ruleId)` 再 `upsert`，结果写 `status:"inactive"`（照 Netcatty `:1596-1624`） | 普通审批；bindAddress 规则同上；隧道正在运行时卡片 warning 写“将断开正在运行的隧道” | `修改端口转发 "db"：localPort 8080→8081（隧道运行中，将先停止）` | |
| `portforward_rules_duplicate` | `duplicateRule(id:)` `:251-260`（新 id、label 加 “ (Copy)”、插在原规则后面） | — | 普通审批 | `复制端口转发 "db"` | Netcatty 复制时 label 也是 `"<label> (Copy)"`（`domain/portForwardingAgentOps.ts:145`），一致 |
| `portforward_rules_delete` | `deleteRule(id:)` `:246`；`PortForwardManager.stop` | 先 `stop` 再 `deleteRule`；不存在时报 `Port forwarding rule "<id>" was not found.` | 普通审批 | `删除端口转发 "db"（隧道运行中，将先停止）` | `stop` 是同步调用（`PortForwardManager.swift:66-71`），之后立即删除即可 |

### 2.3 批次 B：传输与会话恢复（3 个）

#### `sftp_download` / `sftp_upload`

| 项 | 方案 |
|---|---|
| 现有能力 | `TransferQueue.enqueue(_ sources:[FileEntry], from:, to targetDir:, on:, move:, onFinished:)`（`Sources/Metcatty/SFTP/TransferQueue.swift:77-105`）只能复制到**目录**，保留原文件名。冲突时通过 `conflict` 弹窗询问用户（`:128-148`）。实际复制逻辑 `copy` 是 256 KiB 分块、可取消（`:227-244`）。队列实例是 `AppModel.transfers`（`Sources/Metcatty/App/AppModel.swift:55`）。会话的 SFTP 后端由 P1 的 `sftpBackend(for:)` 打开（`P1ToolHandlers.swift:448-458`），但 `withSFTP` 在 body 返回后会关闭后端（`:466-469`），传输期间不能被关闭 |
| 需新增 | `TransferQueue.enqueueAgentFile(source: FileEntry, from: any FileBackend, toPath: String, on: any FileBackend, overwrite: Bool) -> TransferItem`：单文件，目标是**完整文件路径**，不弹冲突框（目标已存在且 `overwrite=false` 时直接失败）。返回 `TransferItem`，调用方可以 `await`（新增 `TransferItem.waitUntilFinished() async`，或在 `onFinished` 里 resume continuation）。传输项出现在现有传输面板里（用户可见、可取消，与 Netcatty 的 `origin:"agent"` 事件对应）。目录传输 P2 不支持：源是目录时报 `Directory transfers are not supported; transfer files one by one or use terminal_execute with tar.` |
| 后端生命周期 | 处理器自己打开 SFTP 后端，**持有到传输结束**再 close（不走 `withSFTP`）。后端在 `defer` 中关闭，并通过 `onFinished` 回调确认 |
| 路径规则 | `localPath` 必须是绝对路径或以 `~/` 开头（展开到 `NSHomeDirectory()`），否则报错。`remotePath` 可以用 `~`（复用 `resolveSFTPPath`：`P1ToolHandlers.swift:475-482`）。download 的目标父目录必须存在，目标是已存在的目录时，拼上远端文件名 |
| 敏感路径（新增 Core `LocalPathPolicy.swift`） | download 禁止写入：`~/.ssh/`、`~/Library/Keychains/`、`~/Library/Application Support/Metcatty/`（vault 与聊天）、`~/.zshrc`/`.bashrc`/`.profile` 等 shell 初始化文件、`/etc`、`/System`、`/usr`（`/usr/local` 除外）、`/Library/LaunchDaemons`、`~/Library/LaunchAgents`。upload 禁止读取：`~/.ssh/id_*`（`.pub` 除外）、`~/.ssh/config`、`~/Library/Keychains/`、`~/Library/Application Support/Metcatty/`、`~/.aws/credentials`、`~/.netrc`、`~/.gnupg/`。远端目标复用 P1 的 `sensitiveSFTPBlock`（`P1ToolHandlers.swift:714-737`） |
| 门禁 | **两者都 `forceApproval:true`**。download 写本机磁盘，upload 会把本机文件外传（可能泄露数据），与阶段 5 “本地会话写工具强制审批”的口径一致（`docs/ai/PROGRESS.md:46`）。download 目标已存在时 summary 写“将覆盖”，并且需要模型显式确认：P2 规则是目标存在时直接报错（不覆盖），让模型改用新路径或请用户处理（Netcatty 的冲突行为【未确认】） |
| 卡片 summary | download：`下载 web-1:/var/log/app.log（12.3 MB）→ 本机 ~/Downloads/app.log`；upload：`上传本机 ~/build/app.tar.gz（48.0 MB）→ web-1:/tmp/app.tar.gz`。大小在审批前用 `stat` 获取 |
| 进度与取消 | 处理器等待传输完成。期间：用户在传输面板取消 → 返回 `{ok:false, cancelled:true, transferId}`；聊天停止或删除（`engine.isCurrent(turn)` 为 false）→ 取消 `item.task`，返回同样的结果。spec 的 `bypassesChatCancel=false`，说明 Netcatty 聊天取消会中断传输 |
| 超时 | 不设总超时（大文件可能很慢）。加**无进度超时**：120 s 内 `transferred` 没有变化 → 取消并报 `Transfer stalled for 120s` |
| 返回 | `{ok:true, transferId, direction:"download"/"upload", sessionId, remotePath, localPath, bytes, durationMs}`。字段名是 Metcatty 自定（Netcatty 的 `result` 字段【未确认】）。失败时 `{error}` |
| 会话类型 | 只支持 SSH 会话；本地会话报 `sftp_download/sftp_upload need an SSH session; for local files use terminal_execute.`（本地到本地复制没有意义，而且会绕开路径策略） |

#### `session_recover`

Metcatty 现状（`Sources/Metcatty/SSH/SSHSession.swift`）【已确认】：

- 自动重连：传输断开时按 2/4/8/16/30 s 退避，最多 `settings.autoReconnectAttempts` 次，期间 `status = .connecting("Connection lost. Reconnecting in …")`（`:133-158`）；
- 用户关闭时 `userClosed = true`（`:48-58`），之后不会再重连；
- 手动 `reconnect()` 会清零计数并调用 `start()`（`:42-46`）；
- 认证失败会落到 `status = .failed(message)`，message 来自 `describe`，可能包含 “Authentication failed”（`:161-168`）。

| 项 | 方案 |
|---|---|
| 需新增（`SSHSession.swift`） | 只读访问器：`var isUserClosed: Bool`、`var isAutoReconnecting: Bool`（`reconnectTask != nil` 且未完成）、`var lastFailureKind: FailureKind?`（`.authentication/.network/.other`，在 `catch` 分支里按错误类型赋值，不靠解析文案） |
| 新增（Core `SessionRecovery.swift`，纯逻辑、可单测） | `SessionRecoveryPolicy`：每个会话一个 incident（开始时间、尝试次数、下次时间），每次调用 20 s 预算、incident 120 s 预算、最多 3 次重连、退避 2 s/5 s，同一会话并发调用直接返回 pending。数值照 `sessionRecoveryService.cjs:26-70`。用可注入的 `now/sleep` 便于 core-checks 测试 |
| 状态映射 | `.connected` → 用 `ShellReadiness.observe(session.readinessInput())` 得到 shellReady（ready→true、busy→false、unknown→null），返回 `status:"ready"`，`nextAction` 为 `continue_task` 或 `inspect_shell`；`aiExecActive` 或有后台作业 → `busy`（`inspect_job`）；光标行像密码提示 → `needs_input`（`user_input`）；`isUserClosed` → `RECOVERY_CANCELLED`；`.connecting` 或 `isAutoReconnecting` → 等待（不重复发起重连）；`.failed` 且 `lastFailureKind == .authentication` → 停止，`{ok:false, code:"RECOVERY_AUTH", error:"Authentication failed; ask the user to fix credentials."}`（Metcatty 新增码，Netcatty 对认证失败的码【未确认】）；`.failed/.closed` 其他情况 → `reconnect()`，计入 attempts |
| 本地会话 | `LocalSession` 没有重连概念：已连接就按 ready 判断，已退出返回 `status:"unavailable"`, `nextAction:"inspect_terminal"` |
| 门禁 | 普通审批（Netcatty write、需要审批），`grantable:false`，不强制。会话已连接时（只是检查）不出审批卡片，直接返回 ready（Metcatty 优化：不会产生副作用。是否与 Netcatty 一致【未确认】，Netcatty 在 capability 层统一审批） |
| 卡片 summary | `恢复会话 web-1（最多 20 秒，必要时重连，不会键入命令）` |
| 取消 | 每次 sleep 后检查 `engine.isCurrent(turn)` 和 `Task.isCancelled`（相当于 Netcatty 每秒 `validate()`），取消时返回 `AIToolHistory.cancelledBeforeApproval` 风格的取消文本 |
| 与 `session_reconnect` 的区别 | `session_reconnect`（P1，`P1ToolHandlers.swift:1040-1064`）只发起重连、立即返回；`session_recover` 会等待并报告结果。system prompt 不需要改 |

### 2.4 批次 C：联网与附件（4 个）

#### `url_fetch`

| 项 | 方案 |
|---|---|
| 实现 | Core 新文件 `Sources/MetcattyCore/AI/AIURLFetch.swift`：`URLSession`（ephemeral 配置，不带 cookie 和缓存），GET，`User-Agent: Metcatty-AI/1.0`，Accept 头照 Netcatty（`toolExecutors.ts:233-236`）；`maxLength` 钳到 1–200 000，默认 50 000，超出截断并追加 `\n\n[Content truncated]`；之后照常经过 `fit`（默认 24 000，超出外存） |
| SSRF（必须比 Netcatty 更严） | ① 只接受 `https://`，拒绝带 userinfo 的 URL；② 主机名字面量黑名单照 Netcatty（§1.4）；③ **额外做解析后 IP 检查**：用 `getaddrinfo` 解析主机名，任一地址落在私网、回环、链路本地、CGNAT、组播、保留段就拒绝（防 DNS rebinding。`URLSession` 建连时会再解析一次，仍有很小的 TOCTOU 窗口，见 §6）；④ 重定向通过 `URLSessionTaskDelegate.willPerformHTTPRedirection` 逐跳执行 ①②③，最多 5 跳；⑤ 端口只允许 443 和 8443？——先只允许默认端口和显式 443，其他端口拒绝（Metcatty 决定，【待整合员确认】）；⑥ 响应体上限 5 MB（流式读取，超出停止并截断）；⑦ 总超时 30 s |
| 内容处理 | 只解码 `text/*`、`application/json`、`application/xml`、`application/xhtml+xml`；其他 MIME 返回 `{error:"Unsupported content type <x>"}`。HTML 原样返回（Netcatty 也不做 HTML→文本转换）。字符集按响应头，没有就按 UTF-8，失败时用 Latin-1 |
| 门禁 | 只读、免审批（照 Netcatty）。**风险**：模型可以把会话里读到的秘密拼进 URL 发出去（数据外泄）。缓解办法：发请求前对 URL 做 `SecretRedactor.redact`，如果结果和原 URL 不同就拒绝（`URL appears to contain a credential; refusing to fetch.`）。是否改成需要审批由整合员决定（§6 U-T09） |
| 去重 | 同一轮同一 URL 返回 `[cached] same as turn N for url_fetch`（`ctx.run.dedup.check`，P0 已有：`AIAgentTools.swift:104`） |
| 返回 | `{url, content, status}`（照 Netcatty）；错误文案照抄 |
| ATS | 只发 https 请求，不受 D-23 影响 |

#### `web_search`

| 项 | 方案（契约已发到看板 #2） |
|---|---|
| Core（按看板 #3 的拆分） | **平台设置批次（R2）拥有** `Sources/MetcattyCore/AI/WebSearchConfig.swift`：`WebSearchProviderId`（tavily/exa/bocha/deepseek/zhipu/searxng）、`WebSearchConfig {providerId, apiHost?, enabled, maxResults?}`、`WebSearchPreset {defaultApiHost, requiresApiKey}`（照 `infrastructure/ai/types.ts:405-422`）、`static isReady(_:hasKey:)`（照 `types.ts:425-435`）。**批次 C 拥有** `Sources/MetcattyCore/AI/WebSearch.swift`：只放 6 个提供商的请求构造和归一化（照 `webSearchProviders.ts:56-212`：端点、鉴权头、body 字段、结果映射）和 DeepSeek 查询 1–128 字符的校验（`:143-146`），入参是 `WebSearchConfig` + apiKey 字符串 |
| 设置 | UserDefaults 键 `ai.webSearch`（JSON）；Key 存钥匙串 `SecretKey.webSearchKey(providerId:)` → `ai.webSearch.<providerId>.apiKey`（按提供商分别存，切换提供商不丢 Key，这是有意偏离 Netcatty）。`SecretStore.swift` 的新 case、`AISettingsStore.webSearch: AIWebSearchSettings` 子对象、设置页都归 R2。批次 C 运行时只读：`app.aiSettings.webSearch.config` / `.hasKey(providerId)` / `.isReady`，Key 通过钥匙串读取 |
| 注册条件 | Netcatty 只在 `isWebSearchReady` 时注册（附录 §1.1）。Metcatty 现在 `AIClient.defaultTools` 是静态全集（`Sources/MetcattyCore/AIClient.swift:258`），运行时在 `Sources/Metcatty/AI/Runtime/AIAgentRuntime.swift:288` 使用它，`:600`/`:623` 估算预算时用 `CattyTools.all`。**方案**：Core 提供 `CattyTools.available(webSearchReady: Bool) -> [AgentToolSpec]`；运行时这三处改为按设置过滤，并把 `CattyPromptContext.webSearchEnabled`（`Sources/MetcattyCore/AI/CattySystemPrompt.swift:42,120`）设为同一个值。`AIAgentRuntime.swift` 的改动归属见 §4（交给 R2 的平台批次，或在 R2 未接手时由批次 C 做最小改动） |
| SSRF | 提供商端点用 `apiHost`（用户在设置里填写）。SearXNG 常是内网自建，所以 web_search **不走** url_fetch 的私网拦截，只要求 http(s)，且主机必须等于配置的 apiHost（照 Netcatty “search API hosts 加入允许列表”：`webSearchProviders.ts:46`） |
| 门禁 | 只读、免审批。查询词同样做 `SecretRedactor` 检查（同 url_fetch） |
| 返回 | `{results:[{title,url,content}]}`；`maxResults` 钳到 1–20，缺省用配置值，再缺省 5；错误文案照抄 |
| 超时 | 20 s；聊天取消时取消请求（`bypassesChatCancel=true`，Netcatty 中取消聊天不会中断它，Metcatty 取消也没有副作用） |

#### `list_attachments` / `read_attachment`

| 项 | 方案（契约已发到看板 #2） |
|---|---|
| 数据模型（按看板 #3） | 类型定义 `Sources/MetcattyCore/AI/AIChatAttachment.swift` **归 R2 平台附件批次**：`AIChatAttachment {id, filename, mediaType, filePath?, sizeBytes?, terminalSelection?, lineCount?, previewText?, inlineText?}`（终端选区是内联文本，不落文件，正文在 `inlineText`），以及 `AIWireAttachment`。`AIChatMessage.attachments: [AIChatAttachment]?`（`Sources/MetcattyCore/AI/AIChatModels.swift:181-202`）也归 R2。**批次 C 拥有** `Sources/MetcattyCore/AI/AIAttachments.swift`：只放 Reader、文本判定、大小上限、“本聊天附件并集”查询 |
| 内联附件 | `filePath == nil && inlineText != nil`（终端选区）：list 时 `filePath` 省略，加 `terminalSelection:true, lineCount`；read 时直接返回 `text = inlineText`，`mediaType:"text/plain"`，`sizeBytes` 为 UTF-8 字节数 |
| 隐私模式 | R2 的可逆假名隐私开启时，非文本附件（以及 url_fetch 的非文本响应）一律报 `AI privacy protection cannot inspect this attachment. Use a text attachment instead.`（Netcatty `modelPrivacy.ts:31`）；此时 `ToolResultFitter` 跳过 `SecretRedactor`，由隐私层统一替换 |
| 历史回放 | 旧附件在回放时只是占位文本（R2 照 Netcatty `cattyHistoryReplay.ts:44-71`），所以模型要再看旧附件只能调用 `read_attachment`。工具描述不改（原样照抄） |
| 存储 | 添加附件时复制到 `~/Library/Application Support/Metcatty/AIChats/attachments/<chatId>/<id>-<filename>`，删除聊天时一起删（`Sources/MetcattyCore/AI/AIChatPersistence.swift` 的删除路径，归 R2）。工具只读这个目录里的副本，**不读用户原路径**（防止模型借 filePath 读任意本机文件：Netcatty 的 `findRegisteredAttachment` 只匹配已登记的附件，Metcatty 同样只匹配登记表） |
| 作用域 | 本聊天所有 user 消息 attachments 的并集（与 Netcatty `scopedAttachments.get(chatSessionId)` 一致）。按 `filePath`（标准化后）或 `filename` 精确匹配，重名时取最新的 |
| 文本判定 | 照 `mcpServerBridge.cjs:1162-1175` 的扩展名表和 MIME 规则 |
| 大小 | `read_attachment`：文本类返回 `text`，超过 `toolOutputMaxChars` 由 `fit` 外存（`tool_output_read` 可读回）。**非文本类**只返回元数据和 `base64Data`，上限 256 KiB，超过报 `Attachment is binary and larger than 256 KiB; ask the user for a text export.`（Metcatty 决定，Netcatty 没有默认上限）。图片作为多模态输入发给模型属于 R2 的范围 |
| 门禁 | 都是只读、免审批（`read_attachment` 是 S：sensitiveRead） |
| 返回 | 照 Netcatty（§1.3）。`filePath` 返回应用内副本路径 |
| 脱敏 | `text` 经 `fit` → `SecretRedactor`（用户附件里的密钥也会被打码，和 Netcatty 的 `redactSecretsForModel` 一致） |

---

## 3. 门禁与审批总表

| 工具 | Metcatty policy（write/sens/long/BA/BC/grantable） | auto 模式 | forceApproval 条件 | 可“始终允许” |
|---|---|---|---|---|
| vault_hosts_create | W / – / – / F / F / F | 无凭据且 ≤5 台时免审批 | 带 password/passphrase/keyPath，或 >5 台 | 否 |
| vault_hosts_update | W / – / – / F / F / F | 不涉及凭据和身份时免审批 | 补丁含 password/passphrase/keyPath/identityId/username | 否 |
| vault_hosts_delete | W / – / – / F / F / F | 仍要审批 | 总是 | 否 |
| vault_hosts_import | W / – / – / F / F / F | 仍要审批 | 总是 | 否 |
| host_notes_get | R / S / – / T / T / F | — | — | — |
| host_notes_set | W / – / – / F / F / F | 免审批 | — | 否 |
| vault_identities_list | R / S / – / T / T / F | — | — | — |
| vault_groups_list | R / – / – / T / T / F | — | — | — |
| vault_groups_create/update | W / – / – / F / F / F | 免审批 | — | 否 |
| vault_groups_delete | W / – / – / F / F / F | 仍要审批 | 总是 | 否 |
| snippets_create/update/delete | W / – / – / F / F / F | 免审批 | — | 否 |
| portforward_rules_create/update | W / – / – / F / F / F | 回环地址时免审批 | bindAddress 不是回环地址 | 否 |
| portforward_rules_duplicate/delete | W / – / – / F / F / F | 免审批 | — | 否 |
| sftp_download / sftp_upload | W / – / L / F / F / F | 仍要审批 | 总是 | 否 |
| url_fetch / web_search | R / – / – / T / T / F | — | —（URL 或查询词含秘密时拒绝） | — |
| list_attachments | R / – / – / T / T / F | — | — | — |
| read_attachment | R / S / – / T / T / F | — | — | — |
| session_recover | W / – / – / F / F / F | 免审批 | —（会话已连接时不出卡片） | 否 |

说明：

- 主机级 `Host.aiMode` 只能收紧权限（R2 负责，看板 #3）。R2 会让 `evaluateTool` 内部改用 `AIAgentRuntime.effectivePermissionMode(hostId:)`（= `stricter(global, host.aiMode ?? global)`），所以 P2 工具只要传对 `hostId`：
  - 针对某台已有主机的 vault 写工具（`vault_hosts_update/delete`、`host_notes_set`）传该主机 id。这样主机设为 observer 时，AI 也不能改它的 vault 记录；
  - 端口规则工具传 `rule.hostId`（与 P1 `portforward_start` 一致）；`sftp_*`、`session_recover` 传会话的 hostId；
  - 新建类（`vault_hosts_create/import`、分组、片段）传 nil，使用全局模式。
- **`aiMode` 必须排除在可写字段之外**：`vault_hosts_create`/`update`/`import` 的字段白名单（A1 的 `VaultHostDrafts.swift`）不得包含 `aiMode`，防止 AI 自己放宽权限。即使模型传了这个字段也忽略，并放进 `ignoredFields`。A1 的 core-checks 要加一条断言：补丁 `{"aiMode":"auto"}` 不改变 `Host.aiMode`。
- observer 模式下，以上所有写工具都由 `evaluateTool` 拒绝（`AIAgentTools.swift:375-379`）。

---

## 4. 批次划分与文件归属

### 4.1 依赖关系

```mermaid
flowchart LR
  Z[批次 0 脚手架<br/>串行 0.5 天] --> A1[批次 A1 Vault 11 个]
  Z --> A2[批次 A2 片段+端口规则 7 个]
  Z --> B[批次 B 传输+恢复 3 个]
  Z --> C[批次 C 联网+附件 4 个]
  A1 --> M[合并：zh-Hans 文案 + 全量回归]
  A2 --> M
  B --> M
  C --> M
  R2[R2 平台批次：AIChatMessage.attachments / AISettingsStore.webSearch / 运行时过滤] -.契约.-> C
```

- A1、A2、B、C 之间**没有代码依赖**。A2 复用 P1 的 `ruleJSON`/`snippetJSON`，B 复用 `sftpBackend`/`resolveSFTPPath`/`sensitiveSFTPBlock`。这些 helper 的可见性由批次 0 统一放开。
- C 与 R2 有**编译依赖**：`WebSearch.swift` 依赖 `WebSearchConfig`，`AIAttachments.swift` 依赖 `AIChatAttachment`，这两个类型都归 R2。为了让 C 能和 R2 的批次并行，建议**合并后的 B0**按看板 #3 的契约先建出这两个文件的类型定义（只有类型、预设表和 `isReady`，没有存储和 UI），之后所有权交给 R2 对应的批次。附件的端到端测试要等 R2 的 UI 和 `AIChatMessage.attachments` 落地；web_search 的设置读取通过 `app.aiSettings.webSearch`（B0 声明的空子对象 `AIWebSearchSettings`，R2 填充）。

### 4.2 批次 0：脚手架（必须先完成，单人串行）

| 文件 | 改动 |
|---|---|
| `Sources/MetcattyCore/AI/CattyTools.swift` | `all = p0 + p1 + p2`；新增 `available(webSearchReady:)`；`ToolArguments.bool(_:)` |
| 新建 `Sources/MetcattyCore/AI/CattyToolsP2.swift` | `static let p2: [AgentToolSpec] = p2Vault + p2SnippetsPortForward + p2TransferRecover + p2HarnessAttachments`（固定顺序：Vault → 片段/端口 → 传输/恢复 → 联网/附件，保证请求前缀稳定，便于提示缓存命中） |
| 新建 4 个占位文件（之后归各批次） | `Sources/MetcattyCore/AI/CattyToolsP2Vault.swift`（`p2Vault: [AgentToolSpec] = []`）、`CattyToolsP2Snippets.swift`、`CattyToolsP2Transfer.swift`、`CattyToolsP2Harness.swift` |
| 新建 `Sources/Metcatty/AI/Tools/P2ToolHandlers.swift`（与 R2 看板 #3 的 B0 文件同名同职责：两边的骨架批次合并为同一个 B0） | `handleP2(_:args:ctx:) async -> JSONValue?`：依次调用 `handleP2Vault`、`handleP2Snippets`、`handleP2Transfer`、`handleP2Harness`，第一个非 nil 的结果胜出。B0 之后这个文件不再改动 |
| `Resources/Localization/zh-Hans.lproj/Localizable.strings` | 文件末尾按批次加分段注释（`/* === Stage 6 · A1 Vault === */`、`A2`、`B`、`C`，以及 R2 各批次的段），各批次只往自己的段里追加（采纳 R2 看板 #3） |
| 新建 4 个占位处理器文件（之后归各批次） | `Sources/Metcatty/AI/Tools/P2VaultHandlers.swift`、`P2SnippetPortForwardHandlers.swift`、`P2TransferRecoverHandlers.swift`、`P2HarnessHandlers.swift`，各自只有一个返回 nil 的 `handleP2Xxx` |
| `Sources/Metcatty/AI/AIAgentTools.swift:86` | `if let p1 = …` 后面加 `if let p2 = await handleP2(call, args: args, ctx: ctx) { return p2.jsonString }` |
| `Sources/Metcatty/AI/Tools/P1ToolHandlers.swift` | 以下 helper 从 `private` 改为 internal（不改逻辑）：`hostIdOf` :299、`sessionError` :303、`errorJSON` :308、`gateResult` :313、`sftpBackend` :448、`resolveSFTPPath` :475、`sftpPreview` :494、`localFileApprovalSummary` :499、`sensitiveSFTPBlock` :714、`snippetJSON` :801、`ruleJSON` :928、`statusName` :964、`sanitizedHostJSON` :1165 |
| `Tests/CoreChecks/AIExecChecks.swift:386-388` | 批次 0 不改这里的数量断言（否则每个批次都要改同一行）。`CattyTools.p2.count == 25` 等数量断言放到合并阶段（§5.1） |
| 新建 4 个 core-checks 占位文件 + `Tests/CoreChecks/main.swift` | `AIP2VaultChecks.swift`、`AIP2SnippetChecks.swift`、`AIP2TransferChecks.swift`、`AIP2HarnessChecks.swift`，各有一个空的 `runAIP2XxxChecks()`；`main.swift`（约 `:939-944`）调用这 4 个函数 |
| `scripts/ai-fake-endpoint.py` | 新增通用场景 `calltool`：最后一条 user 消息以 `CALL ` 开头时，解析其后的 JSON `{"tool": "...", "args": {...}}` 并发出这个工具调用；收到 tool 结果后回答 `RESULT: <tool 结果原文前 2000 字>`。之后各批次只写测试，不改假端点 |
| `Sources/Metcatty/AI/Runtime/AIChatSelfTest.swift` | 新增 `func runP2() async`，调用各批次文件里的 `selfTestP2Vault()` 等（占位），以及辅助函数 `callTool(_ name:, args:, approve: Bool) async -> String`：发送 `CALL …`，自动批准或拒绝审批（经 `run.approvals`），返回工具结果文本 |
| 新建 4 个自测占位文件 | `Sources/Metcatty/AI/Runtime/AIChatSelfTestP2Vault.swift` 等（`#if DEBUG`） |
| （与 R2 的 B0 合并）新建 `Sources/MetcattyCore/AI/WebSearchConfig.swift`、`Sources/MetcattyCore/AI/AIChatAttachment.swift` | 只放看板 #3 约定的类型定义，建好后归 R2；同时按 R2 的要求把 `AISettingsStore.Keys`/`write` 改为 internal，并声明空的 `AIWebSearchSettings`/`AIPrivacySettings` 子对象（详见 `docs/ai/stage6/part-platform.md`） |

### 4.3 并行批次的文件归属（互不重叠）

| 批次 | 工具 | 独占的文件（新建 / 修改） |
|---|---|---|
| **A1 Vault** | vault_hosts_create/update/delete/import、host_notes_get/set、vault_identities_list、vault_groups_list/create/update/delete（11） | 修改：`Sources/MetcattyCore/VaultStore.swift`（`addHosts`、`upsertGroupConfig`、`deleteGroup(_:deleteHosts:)`、访问器）、`Sources/MetcattyCore/AI/CattyToolsP2Vault.swift`、`Sources/Metcatty/AI/Tools/P2VaultHandlers.swift`、`Tests/CoreChecks/AIP2VaultChecks.swift`、`Sources/Metcatty/AI/Runtime/AIChatSelfTestP2Vault.swift`；新建：`Sources/MetcattyCore/AI/VaultHostDrafts.swift`（drafts、补丁、去重、跳板环检查）、`Sources/MetcattyCore/VaultTextImport.swift`（ssh_config/CSV） |
| **A2 片段+端口规则** | snippets_create/update/delete、portforward_rules_create/update/duplicate/delete（7） | 修改：`Sources/MetcattyCore/AI/CattyToolsP2Snippets.swift`、`Sources/Metcatty/AI/Tools/P2SnippetPortForwardHandlers.swift`、`Tests/CoreChecks/AIP2SnippetChecks.swift`、`Sources/Metcatty/AI/Runtime/AIChatSelfTestP2Snippets.swift`；新建：`Sources/MetcattyCore/AI/SnippetPortForwardDrafts.swift`（片段草稿、端口规则草稿、连接字段 diff、回环判定）。**不改** `VaultStore.swift`（现有 API 够用）和 `PortForwardManager.swift` |
| **B 传输+恢复** | sftp_download、sftp_upload、session_recover（3） | 修改：`Sources/Metcatty/SFTP/TransferQueue.swift`（`enqueueAgentFile`、`waitUntilFinished`）、`Sources/Metcatty/SSH/SSHSession.swift`（3 个只读访问器 + `lastFailureKind` 赋值）、`Sources/MetcattyCore/AI/CattyToolsP2Transfer.swift`、`Sources/Metcatty/AI/Tools/P2TransferRecoverHandlers.swift`、`Tests/CoreChecks/AIP2TransferChecks.swift`、`Sources/Metcatty/AI/Runtime/AIChatSelfTestP2Transfer.swift`；新建：`Sources/MetcattyCore/AI/LocalPathPolicy.swift`、`Sources/MetcattyCore/AI/SessionRecovery.swift` |
| **C 联网+附件** | url_fetch、web_search、list_attachments、read_attachment（4） | 修改：`Sources/MetcattyCore/AI/CattyToolsP2Harness.swift`、`Sources/Metcatty/AI/Tools/P2HarnessHandlers.swift`、`Tests/CoreChecks/AIP2HarnessChecks.swift`、`Sources/Metcatty/AI/Runtime/AIChatSelfTestP2Harness.swift`；新建：`Sources/MetcattyCore/AI/AIURLFetch.swift`、`Sources/MetcattyCore/AI/WebSearch.swift`、`Sources/MetcattyCore/AI/AIAttachments.swift`、`Sources/MetcattyCore/AI/NetworkAddressPolicy.swift`（私网/保留地址判定，url_fetch 用）。**不改** `SecretStore.swift`、`WebSearchConfig.swift`、`AIChatAttachment.swift`（都归 R2） |

### 4.4 共享文件的唯一拥有者

| 共享文件 | 拥有者 | 其他批次怎么办 |
|---|---|---|
| `Sources/MetcattyCore/AI/CattyTools.swift`、`CattyToolsP2.swift` | 批次 0 | 不改；各批次只填自己的 `CattyToolsP2Xxx.swift` 数组 |
| `Sources/MetcattyCore/AIClient.swift`（`defaultTools` :258） | 不需要改（它引用 `CattyTools.all`） | 条件注册改在运行时（见下一行） |
| `Sources/Metcatty/AI/Runtime/AIAgentRuntime.swift`（:288/:600/:623 改用 `CattyTools.available(webSearchReady: app.aiSettings.webSearch.isReady)`，并把 `webSearchEnabled` 传给 `CattyPromptContext`） | **R2 的平台批次**（他们改这个文件做隐私钩子和 `effectivePermissionMode`） | 批次 C 不改；已在看板请 R2 接手这 3 处，若未接手由合并阶段做 |
| `Sources/Metcatty/AI/AIAgentTools.swift` | 批次 0（只加 1 行） | 不改 |
| `Sources/Metcatty/AI/Tools/P1ToolHandlers.swift` | 批次 0（只放开可见性） | 不改；需要新 helper 时写在自己的文件里 |
| `Sources/MetcattyCore/AI/AIChatModels.swift`（`attachments` 字段）、`Sources/Metcatty/AI/Model/AISettingsStore.swift`（webSearch 属性）、设置页 | R2 | 批次 C 按看板 #2 的契约编码 |
| `Resources/Localization/zh-Hans.lproj/Localizable.strings` | B0 建分段注释；之后**每个批次只写自己的段**（R2 看板 #3） | 合并阶段检查重复键，并跑 `plutil -lint` |
| `Sources/MetcattyCore/AI/WebSearchConfig.swift`、`Sources/MetcattyCore/SecretStore.swift`、`Sources/MetcattyCore/AI/AIChatAttachment.swift`、`Sources/MetcattyCore/Models.swift`（`Host.aiMode`） | R2 | 批次 A1、C 只读取，不修改 |
| `Tests/CoreChecks/main.swift`、`scripts/ai-fake-endpoint.py`、`AIChatSelfTest.swift` | 批次 0 | 不改，只写各自的占位文件 |
| `Tests/CoreChecks/AIExecChecks.swift`（工具数量断言） | 合并阶段 | — |
| `docs/ai/PROGRESS.md` | 合并阶段 | — |

---

## 5. 验收标准

### 5.1 core-checks 新增断言（`swift run core-checks`）

| 组 | 断言 | 所属文件 |
|---|---|---|
| 目录（合并阶段） | `CattyTools.p2.count == 25`；`CattyTools.all.count == 54`（4+25+25）；名称集合与 §1.1 一致且无重复；`AIClient.defaultTools.map(\.name) == CattyTools.all.map(\.name)`（保留 `AIExecChecks.swift:387`）；`CattyTools.available(webSearchReady:false)` 不含 `web_search`，为 true 时含 | `Tests/CoreChecks/AIExecChecks.swift` |
| schema | 每个 P2 spec：`additionalProperties == false`；`required` 与 §1.2 一致；数值字段 type 为 number（`port`、`etPort`、`localPort`、`remotePort`、`maxResults`、`maxLength`），其余为 string；抽 3 个描述做 `hasPrefix` 比对（例如 `vault_hosts_create` 以 “Create vault hosts from structured host objects.” 开头） | 各批次自己的 checks 文件 |
| policy | 18 个写工具 `write && !bypassesApproval && !grantable`；`host_notes_get`、`vault_identities_list`、`read_attachment` 的 `sensitiveRead == true`；`sftp_download/upload` 的 `longRunning == true`；`url_fetch/web_search/list_attachments` 的 `bypassesApproval && bypassesChatCancel` | 各批次 |
| A1 逻辑 | drafts 解析（JSON 字符串和对象两种形式；hostname 别名 host/ip；端口 0/70000 报错；protocol 非法报错）；去重键（大小写、默认端口）；`skipDuplicates=false`；补丁空串清除；跳板环检测；被跳板引用时 delete 拒绝；`deleteGroup(deleteHosts:true)` 同时删除主机和钥匙串（用 `InMemorySecretStore` 验证）；ssh_config：`Host *` 跳过、多别名、`HostName/User/Port/IdentityFile/ProxyJump`、`Include` 不支持时进 issues；CSV：表头别名、引号转义；previewHosts 里没有 password/passphrase 键 | `AIP2VaultChecks.swift` |
| A2 逻辑 | `kind=script` 拒绝；tags 两种格式；`ignoredFields`；端口规则 `validate` 错误透传；回环判定（127.0.0.1、::1、localhost 为真；0.0.0.0、空串、192.168.x 为假）；连接字段 diff（只改 label 时不停隧道） | `AIP2SnippetChecks.swift` |
| B 逻辑 | `LocalPathPolicy`：`~` 展开、相对路径拒绝、download 黑名单（`~/.ssh/config`、`~/Library/Application Support/Metcatty/vault.json`、`/etc/hosts`）、upload 黑名单（`~/.ssh/id_ed25519` 拒绝、`id_ed25519.pub` 允许）、`..` 归一化后再判断（`~/Downloads/../.ssh/x` 拒绝）、符号链接用 `realpath` 后再判断；`SessionRecoveryPolicy`（注入时钟）：20 s 预算、3 次上限、2 s/5 s 退避、120 s incident、并发返回 pending、用户关闭返回 RECOVERY_CANCELLED、认证失败停止 | `AIP2TransferChecks.swift` |
| C 逻辑 | `NetworkAddressPolicy`：IPv4/IPv6 私网、回环、链路本地、CGNAT、`::ffff:10.0.0.1`、`0.0.0.0`、十进制和十六进制 IP 写法（`https://2130706433/`、`https://0x7f000001/`）都拒绝；`http://`、`file://`、带 userinfo 的 URL 拒绝；`maxLength` 钳制与 `[Content truncated]`；URL 含 `token=ghp_…` 时拒绝；`WebSearchConfig.isReady` 各分支（需要 key 的提供商没有 key、searxng 没有 apiHost、apiHost 非法）；6 个提供商的请求构造（URL、头、body）与响应归一化（用固定 JSON 样本，不联网）；`maxResults` 钳到 1–20；附件文本判定表；按 filename/filePath 查找；非文本超过 256 KiB 报错 | `AIP2HarnessChecks.swift` |
| 脱敏 | 对 A1 的结果 JSON 跑一遍 `ToolResultFitter.fit`：`notes` 里的 `password=abc` 变成 `[REDACTED]`；对象键 `password` 整值打码；`vault_hosts_create` 的结果不包含输入里的密码原文（字符串搜索） | 各批次 |

### 5.2 `scripts/ai-chat-selftest.sh`（假端点 + 真实运行时 + 隔离 vault）

自测已经使用独立的 vault 文件和内存钥匙串（`Sources/Metcatty/AI/Runtime/AIChatSelfTest.swift:22-31`），所以 Vault 类写工具可以端到端测试，不会碰用户数据。用批次 0 的 `calltool` 场景和 `callTool(name:args:approve:)` 辅助函数。

| 场景 | 预期 | 批次 |
|---|---|---|
| `vault_hosts_create`（无凭据，批准）→ `vault_hosts_list` | vault 文件里多出主机；结果有 `addedCount` | A1 |
| `vault_hosts_create` 带 password（auto 模式） | 仍出现审批卡片（forceApproval）；批准后 `InMemorySecretStore` 里有 hostPassword；工具结果和落盘的聊天 JSON 里都**没有**密码原文（若采纳 §2.0 的参数改写） | A1 |
| `vault_hosts_create` 拒绝 | 结果是拒绝文本，vault 没有变化 | A1 |
| observer 模式下 `host_notes_set` | 被拒绝，卡片状态 blocked | A1 |
| `vault_hosts_import` ssh_config dryRun | 返回 previewHosts，vault 没有变化 | A1 |
| `vault_groups_delete` deleteHosts=true | 强制审批，主机被删除 | A1 |
| `snippets_create` → `snippets_list` → `snippets_delete` | 往返一致 | A2 |
| `portforward_rules_create` bindAddress=0.0.0.0 | auto 模式也出审批卡片，卡片有 warning | A2 |
| `portforward_rules_update/duplicate/delete` | 规则变化正确（不启动隧道，自测里没有 SSH） | A2 |
| `url_fetch https://127.0.0.1/`、`https://localhost/`、`http://example.com` | 全部报错，**不发出网络请求**（自测不能依赖外网） | C |
| `web_search` 未配置 | 工具不在请求的 tools 列表里（检查假端点日志里的 tools 名称），或者返回 not enabled 错误（取决于运行时过滤是否已落地） | C |
| `web_search` 指向假端点 | 假端点新增 `/search` 路由，返回 searxng 格式 JSON（需要批次 0 一并加入，或由批次 C 在 `ai-fake-endpoint.py` 中追加独立函数——**归批次 0**，避免共享冲突），配置 `searxng` + apiHost=127.0.0.1 → 结果归一化正确 | 批次 0 + C |
| `list_attachments`/`read_attachment` | 测试在消息上直接写入 `attachments`（R2 的字段落地后）→ 列表和文本读取正确；读未登记的路径报错 | C（依赖 R2） |
| `session_recover` 无会话 | 报 session not in scope | B |

### 5.3 必须手动或真机核对（GUI 或真实网络/SSH）

| 项 | 原因 |
|---|---|
| `sftp_download`/`sftp_upload` 真实传输：小文件、≥1 GB 大文件、传输面板显示和取消、聊天停止时中断、无进度 120 s 超时、目标已存在时报错 | 需要真实 SSH（阶段 3 用过的本机临时 sshd `127.0.0.1:22622` 方案，经用户同意后执行） |
| `session_recover`：手动断网或 kill sshd → 自动重连进行中 → 调用工具；认证失败（修改密码）；用户点关闭后调用 | 需要真实 SSH 和网络故障注入 |
| 审批卡片 summary 和 warning 的中文显示、红色 warning（删除主机、0.0.0.0、deleteHosts）、forceApproval 卡片没有“始终允许”菜单 | GUI |
| 传输面板里出现 agent 传输项 | GUI |
| `url_fetch` 真实 https 页面（重定向到内网被拦截、302 跳转链、5 MB 上限、非文本 MIME） | 需要外网 |
| `web_search` 6 个提供商至少实测 1 个（Tavily 或 SearXNG） | 需要 Key 或自建实例 |
| 参数改写后的多轮回放：Anthropic（thinking 签名）、OpenAI Responses、DeepSeek 各跑两轮 | 需要真实提供商（§6 U-T01） |

### 5.4 回归命令（每个批次完成后都跑，合并后再跑一遍）

`swift build`、`swift build -c release`、`swift run core-checks`、`scripts/ai-e2e.sh`、`scripts/ai-chat-selftest.sh`；合并阶段再加 `plutil -lint Resources/Localization/zh-Hans.lproj/Localizable.strings`。

---

## 6. 风险与未确认项

| # | 项 | 说明 / 建议 |
|---|---|---|
| U-T01 | 凭据参数明文落盘 | `vault_hosts_create/update` 的 password 会出现在 `AIChatToolCall.arguments` 中，随聊天持久化。建议改写为脱敏版本，但对提供商 continuation 的影响【未确认】，需要做 §5.3 的回放测试；如果冲突，退一步只在 UI 隐藏，并在文档中注明 |
| U-T02 | `sftp_download/upload` 的 Netcatty 返回字段 | 来自 transferBridge，【未确认】。Metcatty 自定字段（§2.3） |
| U-T03 | 本地目标已存在时 Netcatty 的冲突策略 | 【未确认】。Metcatty 选择报错、不覆盖 |
| U-T04 | `session_recover` 中 inspect 返回的完整字段、Netcatty 对认证失败用什么码 | 【未确认】。Metcatty 新增 `RECOVERY_AUTH` |
| U-T05 | `SecretStore.set("")` 的语义 | `VaultStore.setHostSecret` 注释说 `""` 表示清除（`VaultStore.swift:97-101`），`KeychainSecretStore.set` 对空串的处理【未确认】（`Sources/MetcattyCore/SecretStore.swift:96`），批次 A1 要先读清楚 |
| U-T06 | `vault_hosts_import` 只实现 ssh_config/CSV | 其他 4 种格式返回“不支持”，让模型改用 `vault_hosts_create`（Netcatty 的描述本身就引导模型这样做）。CSV 的列名表要参照 `domain/vaultImport.ts`【未逐行读】 |
| U-T07 | 组删除的主机去向不同 | Netcatty 移到根，Metcatty 移到父组；结果里写 `movedTo` |
| U-T08 | `passphrase` + `keyPath` 无法保存 | Metcatty 按路径加载的私钥不使用口令（`SSHConnector.swift:292`）；返回 warning。可选的后续工作：给 `Host` 增加路径口令（不在 P2 范围） |
| U-T09 | `url_fetch`/`web_search` 免审批带来的外泄风险 | Netcatty 免审批；Metcatty 增加 URL/查询词的秘密检测。是否在 confirm 模式改为需要审批，由整合员和用户决定 |
| U-T10 | SSRF 的 TOCTOU | 先解析检查、`URLSession` 再解析连接，中间存在窗口。彻底的做法是自定义 `Network.framework` 连接并固定解析结果的 IP，工作量大，P2 先接受这个残余风险 |
| U-T11 | url_fetch 端口白名单 | 方案只允许 443（Metcatty 决定），可能挡掉合法的 `https://host:8443/`，待确认 |
| U-T12 | web_search 的提供商依赖 | 6 个提供商都需要 Key 或自建实例，自测只能覆盖 SearXNG 格式（假端点）；DeepSeek 搜索接口路径 `/v1/tools/search` 照 Netcatty，未实测 |
| U-T13 | 附件格式与上限 | 非文本 256 KiB 上限、图片多模态由 R2 决定；附件复制到应用目录的磁盘占用和清理策略归 R2 |
| U-T14 | 大文件传输的内存 | `TransferQueue.copy` 是 256 KiB 分块流式复制（`TransferQueue.swift:232`），内存没有问题；SFTP 通道和终端共用同一个 SSH 连接，大传输可能让终端变慢（P1 的 sftp 工具也是这样） |
| U-T15 | 审批参数显示 | 卡片的参数原文（`AIToolCallViews.swift:71`）对 vault 写工具很长（`hosts` JSON），建议这类工具默认折叠参数、只显示 summary（UI 归 R2，本文提出需求） |
| U-T16 | `vault_hosts_create` dryRun 也要审批 | 照 Netcatty（policy 是 write），体验上偏重；可以改为 dryRun 免审批（不写入），待整合员决定 |
| U-T17 | 运行时工具过滤（web_search 条件注册）由谁改 `AIAgentRuntime.swift` | 已请 R2 接手（看板），否则在合并阶段做 |
